import React from "react";
import {
  ArrowDownToLine,
  CheckCircle2,
  ChevronDown,
  Database,
  Eye,
  MessageSquare,
  Table as TableIcon,
  XCircle,
} from "lucide-react";
import { useI18n } from "../../i18n";
import type { DbCell, DbQueryResult } from "../../types";
import { mountDbCellsToFederatedSql } from "../filesql/federatedSqlBus";
import { DatabaseSqlResultGrid } from "./DatabaseSqlResultGrid";
import type { InspectedCellTarget } from "./DatabaseValueInspectorDrawer";

export interface SqlStatementExecutionItem {
  index: number;
  sql: string;
  elapsedMs: number;
  result?: DbQueryResult;
  error?: string;
  loadingMore?: boolean;
}

export interface MultiStatementRunState {
  activeSubTab: string; // "messages" | "res-0" | "res-1" ...
  statements: SqlStatementExecutionItem[];
  totalElapsedMs: number;
}

export interface DatabaseMultiResultPaneProps {
  tabId?: string;
  sessionId?: number;
  readOnlyLocked?: boolean;
  engine: string;
  database: string;
  runState: MultiStatementRunState | undefined;
  legacyResult: DbQueryResult | undefined;
  queryRunning: boolean;
  showValueInspector: boolean;
  onToggleValueInspector: () => void;
  onSelectSubTab: (subTabId: string) => void;
  onLoadMoreRows: (stmtIdx: number) => Promise<void>;
  onExportResultSql: (sql: string) => void;
  onInspectCell: (target: InspectedCellTarget) => void;
  onStatusMessage: (msg: string) => void;
}

export const DatabaseMultiResultPane: React.FC<
  DatabaseMultiResultPaneProps
> = ({
  tabId,
  sessionId,
  readOnlyLocked = false,
  engine,
  database,
  runState,
  legacyResult,
  queryRunning,
  showValueInspector,
  onToggleValueInspector,
  onSelectSubTab,
  onLoadMoreRows,
  onExportResultSql,
  onInspectCell,
  onStatusMessage,
}) => {
  const { t } = useI18n();

  if (!runState || runState.statements.length === 0) {
    return (
      <DatabaseSqlResultGrid
        tabId={tabId}
        sessionId={sessionId}
        readOnlyLocked={readOnlyLocked}
        engine={engine}
        database={database}
        res={legacyResult}
        elapsedMs={undefined}
        queryRunning={queryRunning}
        showValueInspector={showValueInspector}
        onToggleValueInspector={onToggleValueInspector}
        onExportSql={
          legacyResult?.executedSql
            ? () => onExportResultSql(legacyResult.executedSql)
            : undefined
        }
        onInspectCell={(r, c, cell: DbCell, colName: string) =>
          onInspectCell({
            source: "query",
            rowIndex: r,
            rowDisplayNum: r + 1,
            colIndex: c,
            colName,
            cell,
            editable: false,
          })
        }
        onStatusMessage={onStatusMessage}
      />
    );
  }

  const resultStatements = runState.statements
    .map((st, idx) => ({ st, idx }))
    .filter(({ st }) => Boolean(st.result && st.result.columns.length > 0));

  const activeSubTab = runState.activeSubTab || "messages";
  const activeResultIdx = activeSubTab.startsWith("res-")
    ? Number(activeSubTab.slice(4))
    : -1;
  const activeStmt =
    activeResultIdx >= 0 ? runState.statements[activeResultIdx] : undefined;

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        flex: 1,
        minHeight: 0,
      }}
    >
      {/* Multi-Result Sub-Tab Strip: [消息] [结果 1] [结果 2] ... */}
      <div
        style={{
          height: 31,
          minHeight: 31,
          padding: "0 8px",
          borderBottom: "1px solid var(--fs-track)",
          background: "var(--fs-surface)",
          display: "flex",
          alignItems: "center",
          gap: 4,
          overflowX: "auto",
        }}
      >
        <button
          type="button"
          className={`fs-pill ${activeSubTab === "messages" ? "active" : ""}`}
          onClick={() => onSelectSubTab("messages")}
        >
          <MessageSquare size={11} />
          <span>{t("db.messagesTab")}</span>
        </button>

        {resultStatements.map(({ st, idx }, orderIdx) => (
          <button
            key={`res-${idx}`}
            type="button"
            className={`fs-pill ${
              activeSubTab === `res-${idx}` ? "active" : ""
            }`}
            onClick={() => onSelectSubTab(`res-${idx}`)}
          >
            <TableIcon size={11} />
            <span>{t("db.resultTabN", orderIdx + 1)}</span>
            <span
              className="fs-mono"
              style={{ fontSize: 10, color: "var(--fs-muted)" }}
            >
              ({st.result!.rows.length}
              {st.result!.more ? "+" : ""})
            </span>
          </button>
        ))}

        <div style={{ flex: 1 }} />

        {activeStmt?.result && (
          <>
            {activeStmt.result.more && (
              <button
                type="button"
                className="fs-btn fs-btn-primary compact"
                style={{ height: 23 }}
                disabled={Boolean(activeStmt.loadingMore) || queryRunning}
                onClick={() => void onLoadMoreRows(activeResultIdx)}
              >
                <ChevronDown size={11} />
                <span>
                  {activeStmt.loadingMore
                    ? t("db.loadingMore")
                    : t("db.loadMore1000")}
                </span>
              </button>
            )}

            <button
              type="button"
              className="fs-btn compact"
              style={{ height: 23 }}
              onClick={() =>
                onExportResultSql(
                  activeStmt.result?.executedSql || activeStmt.sql
                )
              }
            >
              <ArrowDownToLine size={11} />
              <span>{t("db.exportDataBtn")}</span>
            </button>
            {activeStmt.result.columns.length > 0 && (
              <button
                type="button"
                className="fs-btn compact"
                style={{ height: 23 }}
                onClick={() =>
                  void mountDbCellsToFederatedSql({
                    name: database
                      ? `${database}_res_${activeResultIdx + 1}`
                      : `result_${activeResultIdx + 1}`,
                    columns: activeStmt.result!.columns,
                    rows: activeStmt.result!.rows,
                    displaySource: `${engine.toUpperCase()} · ${database || "Query"}`,
                    onToast: onStatusMessage,
                  }).catch((e) => onStatusMessage(String(e)))
                }
              >
                <Database size={11} />
                <span>{t("送入联邦 SQL (DuckDB)")}</span>
              </button>
            )}
          </>
        )}

        <button
          type="button"
          className={`fs-btn compact ${
            showValueInspector ? "fs-btn-primary" : ""
          }`}
          style={{ height: 23 }}
          onClick={onToggleValueInspector}
        >
          <Eye size={11} />
          <span>{t("db.valueInspector")}</span>
        </button>
      </div>

      {activeSubTab === "messages" || !activeStmt?.result ? (
        <div
          style={{
            flex: 1,
            overflowY: "auto",
            padding: 12,
            background: "var(--fs-listing)",
            display: "flex",
            flexDirection: "column",
            gap: 8,
            fontSize: 11.5,
          }}
        >
          {queryRunning && <div className="fs-activity-line" />}
          {runState.statements.map((st, idx) => (
            <div
              key={idx}
              style={{
                padding: "8px 10px",
                borderRadius: 5,
                background: "var(--fs-surface)",
                border: `1px solid ${
                  st.error ? "var(--fs-error)" : "var(--fs-track)"
                }`,
                display: "flex",
                flexDirection: "column",
                gap: 4,
              }}
            >
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 6,
                  fontWeight: 600,
                  color: st.error ? "var(--fs-error)" : "var(--fs-good)",
                }}
              >
                {st.error ? <XCircle size={13} /> : <CheckCircle2 size={13} />}
                <span>
                  {st.error
                    ? t("db.stmtFailed", idx + 1, st.error)
                    : st.result && st.result.columns.length > 0
                    ? t(
                        "db.stmtSucceededRows",
                        idx + 1,
                        st.result.rows.length,
                        st.elapsedMs
                      )
                    : t(
                        "db.stmtSucceededUpdates",
                        idx + 1,
                        Math.max(0, st.result?.updates ?? 0),
                        st.elapsedMs
                      )}
                </span>
              </div>
              <code
                className="fs-mono"
                style={{
                  fontSize: 11,
                  color: "var(--fs-muted)",
                  whiteSpace: "pre-wrap",
                  wordBreak: "break-word",
                  userSelect: "text",
                }}
              >
                {st.sql}
              </code>
            </div>
          ))}
        </div>
      ) : (
        <DatabaseSqlResultGrid
          tabId={tabId}
          sessionId={sessionId}
          readOnlyLocked={readOnlyLocked}
          engine={engine}
          database={database}
          res={activeStmt.result}
          elapsedMs={activeStmt.elapsedMs}
          queryRunning={queryRunning || Boolean(activeStmt.loadingMore)}
          onLoadMore={
            activeStmt.result.more
              ? () => void onLoadMoreRows(activeResultIdx)
              : undefined
          }
          loadingMore={Boolean(activeStmt.loadingMore)}
          onInspectCell={(r, c, cell: DbCell, colName: string) =>
            onInspectCell({
              source: "query",
              rowIndex: r,
              rowDisplayNum: r + 1,
              colIndex: c,
              colName,
              cell,
              editable: false,
            })
          }
          onStatusMessage={onStatusMessage}
        />
      )}
    </div>
  );
};
