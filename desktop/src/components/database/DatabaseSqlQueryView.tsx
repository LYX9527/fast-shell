import React from "react";
import { Play, Sparkles } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  DbObjectEntry,
  DbQueryResult,
  DbSessionSummary,
} from "../../types";
import { LineNumberedCodeEditor } from "../WorkbenchChrome";
import type { DatabaseSubDoc } from "./dbUtils";

export interface DatabaseSqlQueryViewProps {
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
  aiPrompt: string;
  setAiPrompt: (v: string) => void;
  aiLoading: boolean;
  setAiLoading: (v: boolean) => void;
  onStatusMessage: (msg: string) => void;
}

/** 3C. SQL QUERY EDITOR & RESULTS (DatabaseSQLEditor.swift) */
export const DatabaseSqlQueryView: React.FC<DatabaseSqlQueryViewProps> = ({
  session,
  activeDoc,
  objects,
  sqlByDoc,
  setSqlByDoc,
  queryResultByDoc,
  setQueryResultByDoc,
  queryRunning,
  setQueryRunning,
  aiPrompt,
  setAiPrompt,
  aiLoading,
  setAiLoading,
  onStatusMessage,
}) => {
  const { t } = useI18n();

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
        <button
          type="button"
          className="fs-btn fs-btn-primary compact"
          disabled={queryRunning}
          onClick={async () => {
            const sql = sqlByDoc[activeDoc.id] ?? "";
            setQueryRunning(true);
            try {
              const res = await Backend.dbExecuteSql(session.sessionId, sql);
              setQueryResultByDoc((prev) => ({
                ...prev,
                [activeDoc.id]: res,
              }));
            } catch (err) {
              onStatusMessage(String(err));
            } finally {
              setQueryRunning(false);
            }
          }}
        >
          <Play size={11} /> {t("db.runSql")}
        </button>

        <div
          style={{
            display: "flex",
            flex: 1,
            gap: 6,
            alignItems: "center",
          }}
        >
          <Sparkles size={13} color="var(--fs-accent)" />
          <input
            className="fs-input"
            style={{ height: 26 }}
            placeholder={t("db.aiPromptPlaceholder")}
            value={aiPrompt}
            onChange={(e) => setAiPrompt(e.target.value)}
            onKeyDown={async (e) => {
              if (e.key === "Enter" && aiPrompt.trim()) {
                setAiLoading(true);
                try {
                  const schemaCtx = objects
                    .slice(0, 40)
                    .map(
                      (o) =>
                        `${o.schema ? o.schema + "." : ""}${o.name} (${
                          o.objectType
                        })`
                    )
                    .join("\n");
                  const drafted = await Backend.aiDraftQuery(
                    session.engine,
                    schemaCtx,
                    aiPrompt
                  );
                  setSqlByDoc((prev) => ({
                    ...prev,
                    [activeDoc.id]: drafted,
                  }));
                } catch (err) {
                  onStatusMessage(String(err));
                } finally {
                  setAiLoading(false);
                }
              }
            }}
          />
          <button
            type="button"
            className="fs-btn compact"
            disabled={aiLoading || !aiPrompt.trim()}
            onClick={async () => {
              setAiLoading(true);
              try {
                const schemaCtx = objects
                  .slice(0, 40)
                  .map(
                    (o) =>
                      `${o.schema ? o.schema + "." : ""}${o.name} (${
                        o.objectType
                      })`
                  )
                  .join("\n");
                const drafted = await Backend.aiDraftQuery(
                  session.engine,
                  schemaCtx,
                  aiPrompt
                );
                setSqlByDoc((prev) => ({
                  ...prev,
                  [activeDoc.id]: drafted,
                }));
              } catch (err) {
                onStatusMessage(String(err));
              } finally {
                setAiLoading(false);
              }
            }}
          >
            {t("db.aiAssistant")}
          </button>
        </div>
      </div>

      <div style={{ height: 195, display: "flex", padding: "6px 8px" }}>
        <LineNumberedCodeEditor
          minHeight={180}
          value={sqlByDoc[activeDoc.id] ?? ""}
          onChange={(val) =>
            setSqlByDoc((prev) => ({ ...prev, [activeDoc.id]: val }))
          }
          onKeyDown={async (e) => {
            if ((e.metaKey || e.ctrlKey) && e.key === "Enter") {
              e.preventDefault();
              const sql = sqlByDoc[activeDoc.id] ?? "";
              setQueryRunning(true);
              try {
                const res = await Backend.dbExecuteSql(session.sessionId, sql);
                setQueryResultByDoc((prev) => ({
                  ...prev,
                  [activeDoc.id]: res,
                }));
              } catch (err) {
                onStatusMessage(String(err));
              } finally {
                setQueryRunning(false);
              }
            }
          }}
        />
      </div>

      {/* 29px Query Results Header (DatabaseSQLEditor.swift:120-145) */}
      <div
        style={{
          height: 29,
          minHeight: 29,
          padding: "0 10px",
          borderTop: "1px solid var(--fs-track)",
          borderBottom: "1px solid var(--fs-track)",
          background: "var(--fs-surface)",
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
          fontSize: 11,
        }}
      >
        <span style={{ fontWeight: 600 }}>{t("查询结果")}</span>
        {queryResultByDoc[activeDoc.id] && (
          <span className="fs-mono" style={{ color: "var(--fs-muted)" }}>
            {queryResultByDoc[activeDoc.id].columns.length > 0
              ? `${queryResultByDoc[activeDoc.id].rows.length} ${t("行")}`
              : `${t("影响")} ${Math.max(
                  0,
                  queryResultByDoc[activeDoc.id].updates
                )} ${t("行")}`}
          </span>
        )}
      </div>

      {queryRunning && <div className="fs-activity-line" />}

      <div className="fs-grid-container">
        {(() => {
          const res = queryResultByDoc[activeDoc.id];
          if (!res) {
            return (
              <div
                style={{
                  padding: 28,
                  color: "var(--fs-muted)",
                  fontSize: 12,
                }}
              >
                {t("运行 SQL 后在此查看结果。")}
              </div>
            );
          }
          if (res.columns.length === 0) {
            return (
              <div
                style={{
                  padding: 20,
                  color: "var(--fs-good)",
                  fontSize: 12,
                }}
              >
                {`${t("操作完成，影响")} ${
                  res.updates >= 0 ? res.updates : 0
                } ${t("行")}`}
              </div>
            );
          }
          return (
            <table className="fs-grid-table">
              <thead>
                <tr>
                  <th className="fs-rownum-hdr">#</th>
                  {res.columns.map((c, idx) => (
                    <th key={idx}>{c}</th>
                  ))}
                </tr>
              </thead>
              <tbody>
                {res.rows.map((r, ri) => (
                  <tr key={ri}>
                    <td className="fs-rownum">{ri + 1}</td>
                    {r.map((cell, ci) => (
                      <td
                        key={ci}
                        className={
                          cell.kind === 2
                            ? "null-cell"
                            : cell.kind === 1
                            ? "num-cell"
                            : ""
                        }
                      >
                        {cell.kind === 2 ? "NULL" : cell.value}
                      </td>
                    ))}
                  </tr>
                ))}
              </tbody>
            </table>
          );
        })()}
      </div>
    </div>
  );
};
