import React, { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Play, Sparkles } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  DbColumnInfo,
  DbObjectEntry,
  DbQueryResult,
  DbSessionSummary,
} from "../../types";
import { SyntaxCodeEditor } from "../WorkbenchChrome";
import { DatabaseAiSqlModal } from "./DatabaseAiSqlModal";
import { DatabaseSqlAutocomplete } from "./DatabaseSqlAutocomplete";
import { DatabaseSqlResultGrid } from "./DatabaseSqlResultGrid";
import type { DatabaseSubDoc } from "./dbUtils";
import {
  buildSqlCompletionContext,
  type SqlCompletionChoice,
} from "./sqlCompletionUtils";

export interface DatabaseSqlQueryViewProps {
  profileName: string;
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
  onStatusMessage: (msg: string) => void;
}

/** 3C. 1:1 SQL QUERY EDITOR, AUTOCOMPLETE, AI MODAL & INTERACTIVE RESULT GRID */
export const DatabaseSqlQueryView: React.FC<DatabaseSqlQueryViewProps> = ({
  profileName,
  session,
  activeDoc,
  objects,
  sqlByDoc,
  setSqlByDoc,
  queryResultByDoc,
  setQueryResultByDoc,
  queryRunning,
  setQueryRunning,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const sqlTextareaRef = useRef<HTMLTextAreaElement | null>(null);

  const currentSql = sqlByDoc[activeDoc.id] ?? "";
  const engine = (session.engine || "mysql").toLowerCase();

  const [cursorInfo, setCursorInfo] = useState<{
    line: number;
    column: number;
    selectionStart: number;
    selectionEnd: number;
  }>({ line: 1, column: 1, selectionStart: 0, selectionEnd: 0 });

  const [editorHeight, setEditorHeight] = useState(208);

  const [columnsByHandle, setColumnsByHandle] = useState<
    Record<number, DbColumnInfo[]>
  >({});
  const inflightHandlesRef = useRef<Set<number>>(new Set());
  const [completionOpen, setCompletionOpen] = useState(false);
  const [completionIdx, setCompletionIdx] = useState(0);

  const [showAiModal, setShowAiModal] = useState(false);
  const [elapsedMsByDoc, setElapsedMsByDoc] = useState<Record<string, number>>(
    {}
  );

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
        .finally(() => {
          inflightHandlesRef.current.delete(obj.handle);
        });
    }
  }, [completionContext, columnsByHandle, session.sessionId, cacheColumns]);

  useEffect(() => {
    setCompletionIdx(0);
  }, [completionContext?.prefix, completionContext?.qualifier]);

  const selectedSqlSubstring = useMemo(() => {
    const start = Math.min(cursorInfo.selectionStart, cursorInfo.selectionEnd);
    const end = Math.max(cursorInfo.selectionStart, cursorInfo.selectionEnd);
    if (end <= start) return "";
    return currentSql.slice(start, end);
  }, [currentSql, cursorInfo.selectionStart, cursorInfo.selectionEnd]);

  const hasSelectedSql = selectedSqlSubstring.trim().length > 0;

  const executeQuery = async (overrideSql?: string) => {
    const targetSql = (
      overrideSql ??
      (hasSelectedSql ? selectedSqlSubstring : currentSql)
    ).trim();
    if (!targetSql || queryRunning) return;
    setCompletionOpen(false);
    setQueryRunning(true);
    const t0 = performance.now();
    try {
      const res = await Backend.dbExecuteSql(session.sessionId, targetSql);
      const ms = Math.max(1, Math.round(performance.now() - t0));
      setQueryResultByDoc((prev) => ({
        ...prev,
        [activeDoc.id]: {
          ...res,
          executedSql: res.executedSql || targetSql,
        },
      }));
      setElapsedMsByDoc((prev) => ({ ...prev, [activeDoc.id]: ms }));
    } catch (err) {
      onStatusMessage(String(err));
    } finally {
      setQueryRunning(false);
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
        setCursorInfo((prev) => ({
          ...prev,
          selectionStart: nextCaret,
          selectionEnd: nextCaret,
        }));
      }
    });
  };

  const insertGeneratedSqlNonDestructive = (draftSql: string) => {
    const trimmedExisting = currentSql.trim();
    if (!trimmedExisting) {
      setSqlByDoc((prev) => ({ ...prev, [activeDoc.id]: draftSql }));
      return;
    }
    const start = Math.min(
      currentSql.length,
      Math.max(0, cursorInfo.selectionStart)
    );
    const end = Math.min(
      currentSql.length,
      Math.max(start, cursorInfo.selectionEnd)
    );
    let nextSql: string;
    let nextPos: number;
    if (start < currentSql.length) {
      const prefix = currentSql.slice(0, start);
      const suffix = currentSql.slice(end);
      const leadSep =
        prefix.length === 0 || prefix.endsWith("\n\n")
          ? ""
          : prefix.endsWith("\n")
          ? "\n"
          : "\n\n";
      const trailSep =
        suffix.length === 0 || suffix.startsWith("\n") ? "" : "\n\n";
      nextSql = `${prefix}${leadSep}${draftSql}${trailSep}${suffix}`;
      nextPos = (prefix + leadSep + draftSql).length;
    } else {
      const sep = currentSql.endsWith("\n\n")
        ? ""
        : currentSql.endsWith("\n")
        ? "\n"
        : "\n\n";
      nextSql = `${currentSql}${sep}${draftSql}`;
      nextPos = nextSql.length;
    }
    setSqlByDoc((prev) => ({ ...prev, [activeDoc.id]: nextSql }));
    requestAnimationFrame(() => {
      const el = sqlTextareaRef.current;
      if (el) {
        el.focus();
        el.selectionStart = nextPos;
        el.selectionEnd = nextPos;
      }
    });
  };

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        flex: 1,
        minHeight: 0,
      }}
    >
      <div
        className="fs-pane-bar"
        style={{
          height: 36,
          minHeight: 36,
          background: "var(--fs-surface)",
          gap: 8,
        }}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            disabled={queryRunning || !currentSql.trim()}
            onClick={() => void executeQuery()}
          >
            <Play size={11} />
            <span>
              {hasSelectedSql ? t("运行选中 SQL") : t("db.runSql")}
            </span>
          </button>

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
          <span>{`${t("行")} ${cursorInfo.line}, ${t("列")} ${
            cursorInfo.column
          }`}</span>
          <span>⌘↩ / Ctrl+Enter</span>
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
          onCursorChange={(info) => {
            setCursorInfo({
              line: info.line,
              column: info.column,
              selectionStart: info.selectionStart,
              selectionEnd: info.selectionEnd,
            });
          }}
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
                return;
              }
              if (e.key === "ArrowUp") {
                e.preventDefault();
                setCompletionIdx(
                  (prev) =>
                    (prev - 1 + activeChoices.length) % activeChoices.length
                );
                return;
              }
              if (
                (e.key === "Tab" || e.key === "Enter") &&
                !e.shiftKey &&
                !e.altKey &&
                !e.ctrlKey &&
                !e.metaKey
              ) {
                e.preventDefault();
                const picked =
                  activeChoices[
                    Math.max(
                      0,
                      Math.min(completionIdx, activeChoices.length - 1)
                    )
                  ];
                if (picked) acceptCompletion(picked);
                return;
              }
              if (e.key === "Escape") {
                e.preventDefault();
                setCompletionOpen(false);
                return;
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

      <DatabaseSqlResultGrid
        res={queryResultByDoc[activeDoc.id]}
        elapsedMs={elapsedMsByDoc[activeDoc.id]}
        queryRunning={queryRunning}
        onStatusMessage={onStatusMessage}
      />

      <DatabaseAiSqlModal
        open={showAiModal}
        onClose={() => setShowAiModal(false)}
        profileName={profileName}
        session={session}
        objects={objects}
        columnsByHandle={columnsByHandle}
        onCacheColumns={cacheColumns}
        onInsertSql={insertGeneratedSqlNonDestructive}
        onStatusMessage={onStatusMessage}
      />
    </div>
  );
};
