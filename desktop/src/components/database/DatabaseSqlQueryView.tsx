import React, { useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  Activity,
  AlignLeft,
  Check,
  FileCode2,
  Play,
  RotateCcw,
  Save,
  Sparkles,
  Square,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  DbColumnInfo,
  DbObjectEntry,
  DbQueryResult,
  DbSessionSummary,
} from "../../types";
import {
  SyntaxCodeEditor,
  WorkbenchConfirmAlert,
} from "../WorkbenchChrome";
import { DatabaseAiSqlModal } from "./DatabaseAiSqlModal";
import { DatabaseExplainModal } from "./DatabaseExplainModal";
import type { DbExportWizardTarget } from "./DatabaseExportImportModal";
import {
  DatabaseMultiResultPane,
  type MultiStatementRunState,
  type SqlStatementExecutionItem,
} from "./DatabaseMultiResultPane";
import {
  RunSqlFileModal,
  SaveSqlQueryModal,
} from "./DatabaseSavedAndHistoryModals";
import { DatabaseSqlAutocomplete } from "./DatabaseSqlAutocomplete";
import type { InspectedCellTarget } from "./DatabaseValueInspectorDrawer";
import { appendQueryHistory, upsertSavedQuery } from "./dbQueryStorage";
import type { DatabaseSubDoc } from "./dbUtils";
import {
  buildSqlCompletionContext,
  type SqlCompletionChoice,
} from "./sqlCompletionUtils";
import {
  detectProdHighRiskSql,
  isWriteOrDdlSqlBatch,
  splitSqlStatements,
} from "./sqlStatementSplitter";
import { formatSqlQuery } from "./sqlFormatter";

const DEFAULT_SQL_PAGE_ROWS = 1000;

export interface DatabaseSqlQueryViewProps {
  tabId?: string;
  profileId: string;
  profileName: string;
  isProd?: boolean;
  readOnlyLocked?: boolean;
  session: DbSessionSummary;
  activeDoc: DatabaseSubDoc;
  objects: DbObjectEntry[];
  sqlByDoc: Record<string, string>;
  setSqlByDoc: React.Dispatch<React.SetStateAction<Record<string, string>>>;
  queryResultByDoc: Record<string, DbQueryResult>;
  setQueryResultByDoc: React.Dispatch<
    React.SetStateAction<Record<string, DbQueryResult>>
  >;
  queryRunning: boolean;
  setQueryRunning: (v: boolean) => void;
  inTransaction: boolean;
  setInTransaction: React.Dispatch<React.SetStateAction<boolean>>;
  manualTxMode: boolean;
  setManualTxMode: React.Dispatch<React.SetStateAction<boolean>>;
  onRefreshTransactionState?: () => Promise<boolean>;
  showValueInspector: boolean;
  onToggleValueInspector: () => void;
  onInspectCell: (target: InspectedCellTarget) => void;
  onRequestExportSql: (target: DbExportWizardTarget) => void;
  onRenameQueryDoc?: (docId: string, nextTitle: string, savedId: string) => void;
  onReloadCatalog?: () => Promise<void>;
  onDbError: (err: unknown) => void;
  onStatusMessage: (msg: string) => void;
}

export const DatabaseSqlQueryView: React.FC<DatabaseSqlQueryViewProps> = ({
  tabId,
  profileId,
  profileName,
  isProd = false,
  readOnlyLocked = false,
  session,
  activeDoc,
  objects,
  sqlByDoc,
  setSqlByDoc,
  queryResultByDoc,
  setQueryResultByDoc,
  queryRunning,
  setQueryRunning,
  inTransaction,
  setInTransaction,
  manualTxMode,
  setManualTxMode,
  onRefreshTransactionState,
  showValueInspector,
  onToggleValueInspector,
  onInspectCell,
  onRequestExportSql,
  onRenameQueryDoc,
  onReloadCatalog,
  onDbError,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const sqlTextareaRef = useRef<HTMLTextAreaElement | null>(null);

  const currentSql = sqlByDoc[activeDoc.id] ?? "";
  const engine = (session.engine || "mysql").toLowerCase();

  const [cursorInfo, setCursorInfo] = useState({
    line: 1,
    column: 1,
    selectionStart: 0,
    selectionEnd: 0,
  });
  const [editorHeight, setEditorHeight] = useState(208);

  const [columnsByHandle, setColumnsByHandle] = useState<
    Record<number, DbColumnInfo[]>
  >({});
  const inflightHandlesRef = useRef<Set<number>>(new Set());
  const [completionOpen, setCompletionOpen] = useState(false);
  const [completionIdx, setCompletionIdx] = useState(0);

  const [showAiModal, setShowAiModal] = useState(false);
  const [showExplainModal, setShowExplainModal] = useState(false);
  const [showSaveQueryModal, setShowSaveQueryModal] = useState(false);
  const [showRunSqlFileModal, setShowRunSqlFileModal] = useState(false);
  const [prodRiskConfirm, setProdRiskConfirm] = useState<{
    kind: "drop" | "noWhere";
    sql: string;
  } | null>(null);

  // Multi-statement execution state per query tab
  const [multiRunByDoc, setMultiRunByDoc] = useState<
    Record<string, MultiStatementRunState>
  >({});

  // Manual Transaction Control state (`db_tx_control`), shared with DatabaseHeaderAndTabs
  const [txBusy, setTxBusy] = useState(false);

  useEffect(() => {
    setColumnsByHandle({});
    inflightHandlesRef.current.clear();
  }, [session.sessionId, session.database]);

  const cacheColumns = useCallback((handle: number, cols: DbColumnInfo[]) => {
    setColumnsByHandle((prev) => ({ ...prev, [handle]: cols }));
  }, []);

  const completionContext = useMemo(() => {
    if (!completionOpen) return null;
    if (cursorInfo.selectionStart !== cursorInfo.selectionEnd) return null;
    return buildSqlCompletionContext({
      sql: currentSql,
      caret: cursorInfo.selectionStart,
      engine,
      objects,
      columnsByHandle,
      t,
    });
  }, [
    completionOpen,
    cursorInfo.selectionStart,
    cursorInfo.selectionEnd,
    currentSql,
    engine,
    objects,
    columnsByHandle,
    t,
  ]);

  useEffect(() => {
    if (!completionContext) return;
    for (const obj of completionContext.referencedObjects) {
      if (
        columnsByHandle[obj.handle] ||
        inflightHandlesRef.current.has(obj.handle)
      ) {
        continue;
      }
      inflightHandlesRef.current.add(obj.handle);
      void Backend.dbGetColumns(session.sessionId, obj.handle)
        .then((cols) => cacheColumns(obj.handle, cols))
        .catch(() => {})
        .finally(() => inflightHandlesRef.current.delete(obj.handle));
    }
  }, [completionContext, columnsByHandle, session.sessionId, cacheColumns]);

  useEffect(() => {
    setCompletionIdx(0);
  }, [completionContext?.prefix, completionContext?.qualifier]);

  const selectedSqlSubstring = useMemo(() => {
    const start = Math.min(cursorInfo.selectionStart, cursorInfo.selectionEnd);
    const end = Math.max(cursorInfo.selectionStart, cursorInfo.selectionEnd);
    return end > start ? currentSql.slice(start, end) : "";
  }, [currentSql, cursorInfo.selectionStart, cursorInfo.selectionEnd]);

  const hasSelectedSql = selectedSqlSubstring.trim().length > 0;

  const handleToggleTxMode = async () => {
    if (txBusy) return;
    if (!manualTxMode) {
      if (readOnlyLocked) {
        onStatusMessage(t("db.readOnlyInterceptMsg"));
        return;
      }
      setTxBusy(true);
      try {
        const res = await Backend.dbTxControl(session.sessionId, "begin");
        setManualTxMode(true);
        setInTransaction(res.inTransaction);
        onStatusMessage(t("db.txStartedToast"));
      } catch (err) {
        onDbError(err);
      } finally {
        setTxBusy(false);
      }
    } else {
      if (inTransaction) {
        setTxBusy(true);
        try {
          await Backend.dbTxControl(session.sessionId, "rollback");
          setInTransaction(false);
        } catch {
          // ignore
        } finally {
          setTxBusy(false);
        }
      }
      setManualTxMode(false);
    }
  };

  const handleCommitOrRollback = async (action: "commit" | "rollback") => {
    if (txBusy) return;
    setTxBusy(true);
    try {
      const res = await Backend.dbTxControl(session.sessionId, action);
      setInTransaction(res.inTransaction);
      onStatusMessage(
        action === "commit"
          ? t("db.txCommittedToast")
          : t("db.txRolledBackToast")
      );
      if (manualTxMode && !res.inTransaction) {
        const next = await Backend.dbTxControl(session.sessionId, "begin").catch(
          () => ({ inTransaction: false })
        );
        setInTransaction(next.inTransaction);
      }
    } catch (err) {
      onDbError(err);
    } finally {
      setTxBusy(false);
    }
  };

  const runBatchConfirmed = async (rawBatch: string) => {
    const statements = splitSqlStatements(rawBatch);
    if (statements.length === 0 || queryRunning) return;
    setCompletionOpen(false);
    setQueryRunning(true);

    if (manualTxMode && !inTransaction && !readOnlyLocked) {
      try {
        const st = await Backend.dbTxControl(session.sessionId, "begin");
        setInTransaction(st.inTransaction);
      } catch {
        // engine might auto-manage or not support explicit tx
      }
    }

    const docId = activeDoc.id;
    const executedItems: SqlStatementExecutionItem[] = [];
    const batchStart = performance.now();
    let firstResultTabId: string | null = null;

    try {
      for (let i = 0; i < statements.length; i++) {
        const stmt = statements[i];
        const t0 = performance.now();
        try {
          const res = await Backend.dbExecuteSqlEx({
            sessionId: session.sessionId,
            sql: stmt,
            maxRows: DEFAULT_SQL_PAGE_ROWS,
            offset: 0,
          });
          const ms = Math.max(1, Math.round(performance.now() - t0));
          const normalizedRes: DbQueryResult = {
            ...res,
            executedSql: res.executedSql || stmt,
          };
          executedItems.push({
            index: i,
            sql: stmt,
            elapsedMs: ms,
            result: normalizedRes,
          });
          if (normalizedRes.columns.length > 0 && !firstResultTabId) {
            firstResultTabId = `res-${i}`;
          }
          setQueryResultByDoc((prev) => ({ ...prev, [docId]: normalizedRes }));
          void appendQueryHistory({
            profileId,
            profileName,
            database: session.database || "",
            sql: stmt,
            elapsedMs: ms,
            status: "ok",
            rowCount: normalizedRes.rows.length,
          });
        } catch (err) {
          const ms = Math.max(1, Math.round(performance.now() - t0));
          const errStr = String(err);
          executedItems.push({
            index: i,
            sql: stmt,
            elapsedMs: ms,
            error: errStr,
          });
          void appendQueryHistory({
            profileId,
            profileName,
            database: session.database || "",
            sql: stmt,
            elapsedMs: ms,
            status: "error",
            errorMsg: errStr,
          });
          onDbError(err);
          break;
        }
      }

      const totalMs = Math.max(1, Math.round(performance.now() - batchStart));
      setMultiRunByDoc((prev) => ({
        ...prev,
        [docId]: {
          activeSubTab: firstResultTabId || "messages",
          statements: executedItems,
          totalElapsedMs: totalMs,
        },
      }));
    } finally {
      if (engine !== "clickhouse") {
        void onRefreshTransactionState?.();
      }
      setQueryRunning(false);
    }
  };

  const executeQuery = async (overrideSql?: string) => {
    const targetSql = (
      overrideSql ?? (hasSelectedSql ? selectedSqlSubstring : currentSql)
    ).trim();
    if (!targetSql || queryRunning) return;

    if (readOnlyLocked && isWriteOrDdlSqlBatch(targetSql)) {
      onDbError(t("db.readOnlyInterceptMsg"));
      return;
    }

    if (isProd) {
      const risk = detectProdHighRiskSql(targetSql);
      if (risk) {
        setProdRiskConfirm({ kind: risk, sql: targetSql });
        return;
      }
    }

    await runBatchConfirmed(targetSql);
  };

  const handleLoadMoreRows = async (stmtIdx: number) => {
    const docId = activeDoc.id;
    const curRun = multiRunByDoc[docId];
    const targetItem = curRun?.statements[stmtIdx];
    if (!curRun || !targetItem?.result || targetItem.loadingMore) return;

    const currentOffset = targetItem.result.rows.length;
    setMultiRunByDoc((prev) => {
      const st = prev[docId];
      if (!st) return prev;
      const nextStmts = [...st.statements];
      nextStmts[stmtIdx] = { ...nextStmts[stmtIdx], loadingMore: true };
      return { ...prev, [docId]: { ...st, statements: nextStmts } };
    });

    try {
      const moreRes = await Backend.dbExecuteSqlEx({
        sessionId: session.sessionId,
        sql: targetItem.sql,
        maxRows: DEFAULT_SQL_PAGE_ROWS,
        offset: currentOffset,
      });
      setMultiRunByDoc((prev) => {
        const st = prev[docId];
        if (!st) return prev;
        const nextStmts = [...st.statements];
        const prevRes = nextStmts[stmtIdx].result!;
        nextStmts[stmtIdx] = {
          ...nextStmts[stmtIdx],
          loadingMore: false,
          result: {
            ...prevRes,
            rows: [...prevRes.rows, ...moreRes.rows],
            more: moreRes.more,
          },
        };
        return { ...prev, [docId]: { ...st, statements: nextStmts } };
      });
    } catch (err) {
      setMultiRunByDoc((prev) => {
        const st = prev[docId];
        if (!st) return prev;
        const nextStmts = [...st.statements];
        nextStmts[stmtIdx] = { ...nextStmts[stmtIdx], loadingMore: false };
        return { ...prev, [docId]: { ...st, statements: nextStmts } };
      });
      onDbError(err);
    }
  };

  const handleQuickSaveQuery = async () => {
    if (!currentSql.trim()) return;
    if (activeDoc.savedQueryId) {
      const saved = await upsertSavedQuery({
        id: activeDoc.savedQueryId,
        name: activeDoc.title,
        profileId,
        database: session.database || "",
        engine,
        sql: currentSql,
      });
      onStatusMessage(t("db.querySavedToast", saved.name));
    } else {
      setShowSaveQueryModal(true);
    }
  };

  const acceptCompletion = (choice: SqlCompletionChoice) => {
    if (!completionContext) return;
    const before = currentSql.slice(0, completionContext.replaceStart);
    const after = currentSql.slice(completionContext.replaceEnd);
    const nextSql = `${before}${choice.insertText}${after}`;
    const nextCaret = before.length + choice.insertText.length;
    setSqlByDoc((prev) => ({ ...prev, [activeDoc.id]: nextSql }));
    setCompletionOpen(false);
    requestAnimationFrame(() => {
      const el = sqlTextareaRef.current;
      if (el) {
        el.focus();
        el.selectionStart = nextCaret;
        el.selectionEnd = nextCaret;
      }
    });
  };

  const insertGeneratedSqlNonDestructive = (draftSql: string) => {
    const trimmedExisting = currentSql.trim();
    if (!trimmedExisting) {
      setSqlByDoc((prev) => ({ ...prev, [activeDoc.id]: draftSql }));
      return;
    }
    const sep = currentSql.endsWith("\n\n")
      ? ""
      : currentSql.endsWith("\n")
      ? "\n"
      : "\n\n";
    setSqlByDoc((prev) => ({
      ...prev,
      [activeDoc.id]: `${currentSql}${sep}${draftSql}`,
    }));
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", flex: 1, minHeight: 0 }}>
      <div
        className="fs-pane-bar"
        style={{
          height: 36,
          minHeight: 36,
          background: "var(--fs-surface)",
          gap: 6,
          flexWrap: "nowrap",
          overflowX: "auto",
          overflowY: "hidden",
        }}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 5,
            flexWrap: "nowrap",
            flexShrink: 0,
          }}
        >
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            disabled={queryRunning || !currentSql.trim()}
            onClick={() => void executeQuery()}
          >
            <Play size={11} />
            <span>{hasSelectedSql ? t("运行选中 SQL") : t("db.runSql")}</span>
          </button>

          {queryRunning && (
            <button
              type="button"
              className="fs-btn fs-btn-danger compact"
              onClick={async () => {
                try {
                  await Backend.dbCancelQuery(session.sessionId);
                  onStatusMessage(t("db.queryCancelled"));
                } catch (err) {
                  onDbError(err);
                }
              }}
            >
              <Square size={10} />
              <span>{t("db.cancelQuery")}</span>
            </button>
          )}

          <button
            type="button"
            className="fs-btn compact"
            disabled={!currentSql.trim()}
            onClick={() => {
              const formatted = formatSqlQuery(currentSql);
              setSqlByDoc((prev) => ({ ...prev, [activeDoc.id]: formatted }));
            }}
          >
            <AlignLeft size={11} />
            <span>{t("db.formatSql")}</span>
          </button>

          <button
            type="button"
            className="fs-btn compact"
            disabled={!currentSql.trim()}
            onClick={() => setShowExplainModal(true)}
          >
            <Activity size={11} color="var(--fs-copper, #F39C75)" />
            <span>{t("db.explainBtn")}</span>
          </button>

          <button
            type="button"
            className="fs-btn compact"
            disabled={!currentSql.trim()}
            title="Ctrl/Cmd+S"
            onClick={() => void handleQuickSaveQuery()}
          >
            <Save size={11} />
            <span>{t("db.saveQueryBtn")}</span>
          </button>

          <button
            type="button"
            className="fs-btn compact"
            disabled={readOnlyLocked}
            onClick={() => setShowRunSqlFileModal(true)}
          >
            <FileCode2 size={11} />
            <span>{t("db.runSqlFileBtn")}</span>
          </button>

          {engine !== "clickhouse" && (
            <>
              <div className="fs-vsep" style={{ height: 16 }} />
              <button
                type="button"
                className={`fs-btn compact ${
                  manualTxMode ? "fs-btn-primary" : ""
                }`}
                disabled={txBusy}
                onClick={() => void handleToggleTxMode()}
              >
                <span>
                  {manualTxMode ? t("db.manualTx") : t("db.autoCommit")}
                </span>
              </button>
              {manualTxMode && (
                <>
                  <button
                    type="button"
                    className="fs-btn compact"
                    style={{ color: "var(--fs-good)" }}
                    disabled={txBusy || !inTransaction}
                    onClick={() => void handleCommitOrRollback("commit")}
                  >
                    <Check size={11} />
                    <span>{t("db.txCommit")}</span>
                  </button>
                  <button
                    type="button"
                    className="fs-btn compact"
                    style={{ color: "var(--fs-warning)" }}
                    disabled={txBusy || !inTransaction}
                    onClick={() => void handleCommitOrRollback("rollback")}
                  >
                    <RotateCcw size={11} />
                    <span>{t("db.txRollback")}</span>
                  </button>
                </>
              )}
            </>
          )}

          <button
            type="button"
            className="fs-btn compact"
            onClick={() => setShowAiModal(true)}
          >
            <Sparkles size={12} color="var(--fs-accent)" />
            <span>{t("数据库助手")}</span>
          </button>
        </div>

        <div
          className="fs-mono"
          style={{
            display: "flex",
            alignItems: "center",
            gap: 10,
            fontSize: 11,
            color: "var(--fs-muted)",
          }}
        >
          <span>{`${t("行")} ${cursorInfo.line}, ${t("列")} ${cursorInfo.column}`}</span>
          <span>Ctrl+Enter</span>
        </div>
      </div>

      <div
        style={{
          height: editorHeight,
          minHeight: 110,
          display: "flex",
          padding: "6px 8px 4px",
        }}
      >
        <SyntaxCodeEditor
          language="sql"
          textareaRef={sqlTextareaRef}
          minHeight={100}
          value={currentSql}
          placeholder={t("输入 SQL 查询语句，按 Ctrl/Cmd+Enter 运行…")}
          onCursorChange={(info) =>
            setCursorInfo({
              line: info.line,
              column: info.column,
              selectionStart: info.selectionStart,
              selectionEnd: info.selectionEnd,
            })
          }
          onChange={(val) => {
            setSqlByDoc((prev) => ({ ...prev, [activeDoc.id]: val }));
            setCompletionOpen(true);
          }}
          onKeyDown={(e) => {
            if ((e.metaKey || e.ctrlKey) && e.key === "Enter") {
              e.preventDefault();
              void executeQuery();
              return;
            }
            if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "s") {
              e.preventDefault();
              void handleQuickSaveQuery();
              return;
            }
            if ((e.ctrlKey || e.metaKey) && e.key === " ") {
              e.preventDefault();
              setCompletionOpen(true);
              return;
            }
            const activeChoices = completionContext?.choices ?? [];
            if (completionOpen && activeChoices.length > 0) {
              if (e.key === "ArrowDown") {
                e.preventDefault();
                setCompletionIdx((prev) => (prev + 1) % activeChoices.length);
              } else if (e.key === "ArrowUp") {
                e.preventDefault();
                setCompletionIdx(
                  (prev) =>
                    (prev - 1 + activeChoices.length) % activeChoices.length
                );
              } else if (
                (e.key === "Tab" || e.key === "Enter") &&
                !e.shiftKey &&
                !e.altKey &&
                !e.ctrlKey &&
                !e.metaKey
              ) {
                e.preventDefault();
                const picked =
                  activeChoices[
                    Math.max(0, Math.min(completionIdx, activeChoices.length - 1))
                  ];
                if (picked) acceptCompletion(picked);
              } else if (e.key === "Escape") {
                e.preventDefault();
                setCompletionOpen(false);
              }
            }
          }}
        />
        <DatabaseSqlAutocomplete
          textareaRef={sqlTextareaRef}
          context={completionContext}
          selectedIndex={completionIdx}
          onSelectIndex={setCompletionIdx}
          onAccept={acceptCompletion}
          onDismiss={() => setCompletionOpen(false)}
        />
      </div>

      <div
        className="fs-row-divider"
        onDoubleClick={() => setEditorHeight(208)}
        onMouseDown={(e) => {
          const startY = e.clientY;
          const startH = editorHeight;
          const onMove = (ev: MouseEvent) => {
            setEditorHeight(
              Math.max(110, Math.min(520, startH + (ev.clientY - startY)))
            );
          };
          const onUp = () => {
            window.removeEventListener("mousemove", onMove);
            window.removeEventListener("mouseup", onUp);
          };
          window.addEventListener("mousemove", onMove);
          window.addEventListener("mouseup", onUp);
        }}
      />

      <DatabaseMultiResultPane
        tabId={tabId}
        sessionId={session.sessionId}
        readOnlyLocked={readOnlyLocked}
        engine={engine}
        database={session.database}
        runState={multiRunByDoc[activeDoc.id]}
        legacyResult={queryResultByDoc[activeDoc.id]}
        queryRunning={queryRunning}
        showValueInspector={showValueInspector}
        onToggleValueInspector={onToggleValueInspector}
        onSelectSubTab={(subTabId) =>
          setMultiRunByDoc((prev) =>
            prev[activeDoc.id]
              ? {
                  ...prev,
                  [activeDoc.id]: {
                    ...prev[activeDoc.id],
                    activeSubTab: subTabId,
                  },
                }
              : prev
          )
        }
        onLoadMoreRows={handleLoadMoreRows}
        onExportResultSql={(sql) =>
          onRequestExportSql({
            kind: "sql",
            sql,
            defaultName: activeDoc.title.replace(/\s+/g, "_"),
          })
        }
        onInspectCell={onInspectCell}
        onStatusMessage={onStatusMessage}
      />

      <DatabaseExplainModal
        open={showExplainModal}
        profileId={profileId}
        session={session}
        sql={hasSelectedSql ? selectedSqlSubstring : currentSql}
        onClose={() => setShowExplainModal(false)}
        onStatusMessage={onStatusMessage}
      />

      <DatabaseAiSqlModal
        open={showAiModal}
        tabId={tabId}
        onClose={() => setShowAiModal(false)}
        profileName={profileName}
        session={session}
        objects={objects}
        columnsByHandle={columnsByHandle}
        onCacheColumns={cacheColumns}
        onInsertSql={insertGeneratedSqlNonDestructive}
        onStatusMessage={onStatusMessage}
      />

      <SaveSqlQueryModal
        open={showSaveQueryModal}
        initialName={activeDoc.title}
        onClose={() => setShowSaveQueryModal(false)}
        onSave={async (name) => {
          const saved = await upsertSavedQuery({
            id: activeDoc.savedQueryId,
            name,
            profileId,
            database: session.database || "",
            engine,
            sql: currentSql,
          });
          onRenameQueryDoc?.(activeDoc.id, saved.name, saved.id);
          onStatusMessage(t("db.querySavedToast", saved.name));
        }}
      />

      <RunSqlFileModal
        open={showRunSqlFileModal}
        sessionId={session.sessionId}
        readOnlyLocked={readOnlyLocked}
        onClose={() => setShowRunSqlFileModal(false)}
        onCompleted={async () => {
          await onReloadCatalog?.();
        }}
      />

      {prodRiskConfirm && (
        <WorkbenchConfirmAlert
          title={t("env.prodSqlRiskTitle")}
          message={`${
            prodRiskConfirm.kind === "drop"
              ? t("env.prodSqlRiskDrop")
              : t("env.prodSqlRiskNoWhere")
          }\n\n${prodRiskConfirm.sql.slice(0, 360)}`}
          confirmLabel={t("env.confirmExecuteProd")}
          danger
          onCancel={() => setProdRiskConfirm(null)}
          onConfirm={() => {
            const sql = prodRiskConfirm.sql;
            setProdRiskConfirm(null);
            void runBatchConfirmed(sql);
          }}
        />
      )}
    </div>
  );
};
