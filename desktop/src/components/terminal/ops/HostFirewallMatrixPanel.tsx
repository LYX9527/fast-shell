import React, { useEffect, useState } from "react";
import { RefreshCw, ShieldAlert, ShieldCheck } from "lucide-react";
import { Backend } from "../../../api";
import { useI18n } from "../../../i18n";
import type { FirewallMatrixResult } from "../../../types";

export const HostFirewallMatrixPanel: React.FC<{
  sessionId: number;
  onToast: (msg: string) => void;
}> = ({ sessionId, onToast }) => {
  const { t } = useI18n();
  const [matrix, setMatrix] = useState<FirewallMatrixResult | null>(null);
  const [loading, setLoading] = useState(false);

  const loadMatrix = async (isCancelled?: () => boolean) => {
    setLoading(true);
    try {
      const res = await Backend.sshFirewallMatrix({ sessionId });
      if (isCancelled?.()) return;
      setMatrix(res);
    } catch (e) {
      if (!isCancelled?.()) onToast(String(e));
    } finally {
      if (!isCancelled?.()) setLoading(false);
    }
  };

  useEffect(() => {
    let cancelled = false;
    void loadMatrix(() => cancelled);
    return () => {
      cancelled = true;
    };
  }, [sessionId]);

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 8, flex: 1, minHeight: 0 }}>
      <div
        style={{
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
          padding: "6px 10px",
          borderRadius: 6,
          background: "var(--fs-listing)",
          fontSize: 11.5,
        }}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          {matrix?.active ? (
            <ShieldCheck size={14} color="var(--fs-good)" />
          ) : (
            <ShieldAlert size={14} color="var(--fs-warning)" />
          )}
          <strong>
            {matrix ? `${matrix.engine.toUpperCase()}` : "UFW / Firewalld / iptables"}
          </strong>
          {matrix && (
            <span
              className={`fs-badge ${
                matrix.active ? "fs-badge-good" : "fs-badge-selected"
              }`}
            >
              {matrix.active ? "ACTIVE" : "INACTIVE / UNRESTRICTED"}
            </span>
          )}
        </div>
        <button
          type="button"
          className="fs-btn compact"
          disabled={loading}
          onClick={() => void loadMatrix()}
        >
          <RefreshCw size={11} />
          <span>{t("db.refresh")}</span>
        </button>
      </div>

      <div
        style={{
          flex: 1,
          minHeight: 190,
          overflowY: "auto",
          borderRadius: 6,
          background: "var(--fs-listing)",
          padding: 6,
          display: "flex",
          flexDirection: "column",
          gap: 4,
        }}
      >
        {(matrix?.portMatrix || []).map((row, idx) => {
          const exposed =
            row.publicBind &&
            (row.firewallExposure === "open" || !matrix?.active);
          return (
            <div
              key={idx}
              style={{
                display: "flex",
                alignItems: "center",
                justifyContent: "space-between",
                gap: 8,
                padding: "6px 9px",
                borderRadius: 5,
                background: "var(--fs-surface)",
                borderLeft: exposed
                  ? "3px solid var(--fs-error)"
                  : "3px solid var(--fs-good)",
                fontSize: 11.5,
              }}
            >
              <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
                <span className="fs-mono" style={{ fontWeight: 700 }}>
                  {row.proto.toUpperCase()} :{row.localPort}
                </span>
                <span className="fs-mono" style={{ color: "var(--fs-muted)" }}>
                  {row.localAddr}
                </span>
                {row.process && (
                  <span className="fs-badge fs-badge-selected">
                    {row.process}
                    {row.pid ? ` (${row.pid})` : ""}
                  </span>
                )}
              </div>

              <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
                {row.matchedRule && (
                  <span
                    className="fs-mono"
                    style={{ fontSize: 10.5, color: "var(--fs-muted)" }}
                  >
                    {row.matchedRule}
                  </span>
                )}
                <span
                  className={
                    exposed ? "fs-env-badge tier-prod" : "fs-badge fs-badge-good"
                  }
                >
                  {exposed ? t("ops.fwPublicExposed") : t("ops.fwRestricted")}
                </span>
              </div>
            </div>
          );
        })}

        {matrix?.rawSummary && (
          <pre
            className="fs-mono"
            style={{
              margin: "6px 0 0",
              padding: 8,
              borderRadius: 5,
              background: "var(--fs-field)",
              fontSize: 10.5,
              color: "var(--fs-muted)",
              whiteSpace: "pre-wrap",
            }}
          >
            {matrix.rawSummary}
          </pre>
        )}
      </div>
    </div>
  );
};
