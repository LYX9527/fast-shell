import React, { useEffect, useState } from "react";
import { createPortal } from "react-dom";
import { AlertTriangle, FileText, Loader2, Sparkles, X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  DbExplainPlanNode,
  DbExplainQueryResult,
  DbSessionSummary,
} from "../../types";
import { WorkbenchSegmented } from "../common/WorkbenchControls";
import { pinIncidentEvidence } from "../incident/incidentPinboardStore";

export const DatabaseExplainModal: React.FC<{
  open: boolean;
  profileId: string;
  session: DbSessionSummary;
  sql: string;
  onClose: () => void;
  onStatusMessage: (msg: string) => void;
}> = ({ open, profileId, session, sql, onClose, onStatusMessage }) => {
  const { t } = useI18n();
  const [loading, setLoading] = useState(false);
  const [viewMode, setViewMode] = useState<"tree" | "raw">("tree");
  const [plan, setPlan] = useState<DbExplainQueryResult | null>(null);
  const [err, setErr] = useState<string | null>(null);
  const [aiBusy, setAiBusy] = useState(false);
  const [aiAdvice, setAiAdvice] = useState<string | null>(null);

  useEffect(() => {
    if (!open || !sql.trim()) return;
    setLoading(true);
    setErr(null);
    setAiAdvice(null);
    void Backend.dbExplainQuery({
      profileId,
      sessionId: session.sessionId,
      database: session.database || "",
      sql,
    })
      .then((res) => setPlan(res))
      .catch(async () => {
        // Graceful fallback via EXPLAIN SQL execution if plugin Op 40 is warming up
        try {
          const prefix =
            session.engine === "sqlite"
              ? "EXPLAIN QUERY PLAN "
              : "EXPLAIN ";
          const qr = await Backend.dbExecuteSql(
            session.sessionId,
            `${prefix}${sql}`
          );
          const lines = qr.rows.map((r) => r.map((c) => c.value).join(" | "));
          const nodes: DbExplainPlanNode[] = lines.map((line, idx) => ({
            id: `n-${idx}`,
            nodeType: line,
            isFullScan: /\b(ALL|Seq Scan|SCAN TABLE|TABLE ACCESS FULL)\b/i.test(
              line
            ),
          }));
          setPlan({
            engine: session.engine,
            rawText: lines.join("\n"),
            rootNodes: nodes,
          });
        } catch (fallbackErr) {
          setErr(String(fallbackErr));
        }
      })
      .finally(() => setLoading(false));
  }, [open, profileId, session.sessionId, session.database, session.engine, sql]);

  if (!open) return null;

  const requestAiIndexAdvice = async () => {
    if (!plan || aiBusy) return;
    setAiBusy(true);
    try {
      const advice = await Backend.aiAssistantChat({
        systemPrompt:
          "You are a senior database performance architect. Given a SQL query and its EXPLAIN execution plan, propose concise, exact CREATE INDEX statements and query rewrite advice.",
        userPrompt: `Engine: ${session.engine}\nDatabase: ${session.database}\nSQL:\n${sql}\n\nEXPLAIN:\n${plan.rawText}`,
      });
      setAiAdvice(advice);
    } catch (e) {
      onStatusMessage(String(e));
    } finally {
      setAiBusy(false);
    }
  };

  const renderNode = (node: DbExplainPlanNode, depth = 0): React.ReactNode => {
    const isFullScan =
      Boolean(node.isFullScan) ||
      /\b(Seq Scan|ALL|TABLE ACCESS FULL|SCAN TABLE)\b/i.test(node.nodeType);
    return (
      <React.Fragment key={node.id}>
        <div
          style={{
            marginLeft: depth * 18,
            padding: "7px 10px",
            borderRadius: 6,
            background: isFullScan
              ? "rgba(248, 113, 113, 0.13)"
              : "var(--fs-surface)",
            border: isFullScan
              ? "1px solid rgba(248, 113, 113, 0.55)"
              : "1px solid var(--fs-track)",
            display: "flex",
            flexDirection: "column",
            gap: 4,
          }}
        >
          <div
            style={{
              display: "flex",
              alignItems: "center",
              justifyContent: "space-between",
              gap: 8,
            }}
          >
            <div style={{ display: "flex", alignItems: "center", gap: 7 }}>
              <strong style={{ fontSize: 12 }}>{node.nodeType}</strong>
              {node.relation && (
                <span className="fs-badge fs-badge-selected">
                  {node.relation}
                </span>
              )}
              {node.indexName && (
                <span className="fs-badge fs-badge-good">
                  IDX: {node.indexName}
                </span>
              )}
              {isFullScan && (
                <span
                  className="fs-env-badge tier-prod"
                  style={{ display: "inline-flex", alignItems: "center", gap: 3 }}
                >
                  <AlertTriangle size={10} />
                  {t("db.explainFullScan")}
                </span>
              )}
            </div>
            <div
              className="fs-mono"
              style={{ fontSize: 10.5, color: "var(--fs-muted)" }}
            >
              {node.rows != null ? `rows=${node.rows} ` : ""}
              {node.cost != null ? `cost=${node.cost} ` : ""}
              {node.actualTimeMs != null ? `${node.actualTimeMs}ms` : ""}
            </div>
          </div>
          {(node.filter || node.extra) && (
            <div
              className="fs-mono"
              style={{ fontSize: 10.5, color: "var(--fs-muted)" }}
            >
              {node.filter ? `Filter: ${node.filter}` : node.extra}
            </div>
          )}
        </div>
        {(node.children || []).map((ch) => renderNode(ch, depth + 1))}
      </React.Fragment>
    );
  };

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{
          width: 680,
          maxHeight: "84vh",
          padding: 16,
          display: "flex",
          flexDirection: "column",
          gap: 10,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <strong style={{ fontSize: 15 }}>{t("db.explainTitle")}</strong>
          <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
            <WorkbenchSegmented
              value={viewMode}
              onChange={setViewMode}
              options={[
                { value: "tree", label: "Visual Tree" },
                { value: "raw", label: "Raw Plan" },
              ]}
            />
            <button
              type="button"
              className="fs-btn compact"
              disabled={!plan || aiBusy}
              onClick={() => void requestAiIndexAdvice()}
            >
              <Sparkles size={11} color="var(--fs-accent)" />
              <span>{t("db.explainAiIndexAdvice")}</span>
            </button>
            <button
              type="button"
              className="fs-btn compact"
              disabled={!plan}
              onClick={() => {
                if (!plan) return;
                pinIncidentEvidence({
                  kind: "explain",
                  title: `SQL EXPLAIN (${session.database})`,
                  sourceLabel: `${session.engine.toUpperCase()} / ${session.database}`,
                  content: `SQL:\n${sql}\n\nEXPLAIN:\n${plan.rawText}`,
                });
                onStatusMessage(t("inc.pinnedToast", "SQL EXPLAIN"));
              }}
            >
              <FileText size={11} />
              <span>{t("inc.pinBtn")}</span>
            </button>
            <button type="button" className="fs-btn-icon sm" onClick={onClose}>
              <X size={14} />
            </button>
          </div>
        </div>

        <div
          style={{
            flex: 1,
            minHeight: 220,
            maxHeight: 420,
            overflowY: "auto",
            padding: 10,
            borderRadius: 6,
            background: "var(--fs-listing)",
            display: "flex",
            flexDirection: "column",
            gap: 6,
          }}
        >
          {loading ? (
            <div
              style={{
                flex: 1,
                display: "flex",
                alignItems: "center",
                justifyContent: "center",
                gap: 8,
                color: "var(--fs-muted)",
              }}
            >
              <Loader2 size={15} className="fs-spin" />
              <span>EXPLAIN…</span>
            </div>
          ) : err ? (
            <div style={{ color: "var(--fs-error)", fontSize: 12 }}>{err}</div>
          ) : plan && viewMode === "tree" && plan.rootNodes?.length > 0 ? (
            plan.rootNodes.map((n) => renderNode(n, 0))
          ) : (
            <pre
              className="fs-mono"
              style={{ margin: 0, fontSize: 11, whiteSpace: "pre-wrap" }}
            >
              {plan?.rawText || "—"}
            </pre>
          )}
        </div>

        {aiAdvice && (
          <div
            style={{
              maxHeight: 170,
              overflowY: "auto",
              padding: 10,
              borderRadius: 6,
              background: "var(--fs-surface)",
              border: "1px solid var(--fs-accent)",
              fontSize: 11.5,
              whiteSpace: "pre-wrap",
            }}
          >
            {aiAdvice}
          </div>
        )}
      </div>
    </div>,
    document.body
  );
};
