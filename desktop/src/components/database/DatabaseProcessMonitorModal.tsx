import React, { useCallback, useEffect, useMemo, useState } from "react";
import { createPortal } from "react-dom";
import { Activity, RefreshCw, Search, Square, Trash2, X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { DbProcessItem } from "../../types";
import { WorkbenchConfirmAlert, WorkbenchSwitch } from "../WorkbenchChrome";

export const DatabaseProcessMonitorModal: React.FC<{
  open: boolean;
  sessionId: number;
  profileName: string;
  isProd?: boolean;
  onClose: () => void;
  onStatusMessage: (msg: string) => void;
}> = ({
  open,
  sessionId,
  profileName,
  isProd = false,
  onClose,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [processes, setProcesses] = useState<DbProcessItem[]>([]);
  const [loading, setLoading] = useState(false);
  const [autoRefresh, setAutoRefresh] = useState(false);
  const [filter, setFilter] = useState("");
  const [err, setErr] = useState<string | null>(null);
  const [confirmKill, setConfirmKill] = useState<{
    proc: DbProcessItem;
    queryOnly: boolean;
  } | null>(null);

  const fetchList = useCallback(async () => {
    setLoading(true);
    setErr(null);
    try {
      const list = await Backend.dbListProcesses(sessionId);
      setProcesses(Array.isArray(list) ? list : []);
    } catch (e) {
      setErr(String(e));
    } finally {
      setLoading(false);
    }
  }, [sessionId]);

  useEffect(() => {
    if (!open) return;
    void fetchList();
  }, [open, fetchList]);

  useEffect(() => {
    if (!open || !autoRefresh) return;
    const timer = window.setInterval(() => void fetchList(), 3000);
    return () => window.clearInterval(timer);
  }, [open, autoRefresh, fetchList]);

  const filtered = useMemo(() => {
    const q = filter.trim().toLowerCase();
    if (!q) return processes;
    return processes.filter(
      (p) =>
        String(p.id).toLowerCase().includes(q) ||
        (p.user || "").toLowerCase().includes(q) ||
        (p.host || "").toLowerCase().includes(q) ||
        (p.database || "").toLowerCase().includes(q) ||
        (p.state || "").toLowerCase().includes(q) ||
        (p.sql || "").toLowerCase().includes(q)
    );
  }, [processes, filter]);

  if (!open) return null;

  const executeKill = async (proc: DbProcessItem, queryOnly: boolean) => {
    setConfirmKill(null);
    try {
      await Backend.dbKillProcess(sessionId, String(proc.id), queryOnly);
      onStatusMessage(t("db.processKilledToast", String(proc.id)));
      await fetchList();
    } catch (e) {
      setErr(String(e));
    }
  };

  const requestKill = (proc: DbProcessItem, queryOnly: boolean) => {
    if (isProd || !queryOnly) {
      setConfirmKill({ proc, queryOnly });
    } else {
      void executeKill(proc, queryOnly);
    }
  };

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{ width: 820, maxHeight: "86vh", padding: 16, gap: 10 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <Activity size={15} color="var(--fs-accent)" />
            <strong style={{ fontSize: 15 }}>
              {`${t("db.sessionMonitorTitle")} · ${profileName}`}
            </strong>
          </div>
          <div style={{ display: "flex", alignItems: "center", gap: 10 }}>
            <WorkbenchSwitch
              checked={autoRefresh}
              onChange={setAutoRefresh}
              label={t("db.autoRefresh3s")}
            />
            <button
              type="button"
              className="fs-btn compact"
              disabled={loading}
              onClick={() => void fetchList()}
            >
              <RefreshCw size={11} />
              <span>{t("db.refresh")}</span>
            </button>
            <button type="button" className="fs-btn-icon sm" onClick={onClose}>
              <X size={14} />
            </button>
          </div>
        </div>

        <div className="fs-field-box">
          <Search size={12} color="var(--fs-accent)" />
          <input
            autoFocus
            placeholder={t("db.filterQueriesPlaceholder")}
            value={filter}
            onChange={(e) => setFilter(e.target.value)}
          />
        </div>

        {loading && <div className="fs-activity-line" />}
        {err && (
          <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>{err}</div>
        )}

        <div
          className="fs-grid-container"
          style={{
            minHeight: 240,
            maxHeight: 420,
            borderRadius: 5,
            border: "1px solid var(--fs-track)",
          }}
        >
          <table className="fs-grid-table">
            <thead>
              <tr>
                <th style={{ width: 72 }}>ID</th>
                <th style={{ width: 96 }}>{t("用户名")}</th>
                <th style={{ width: 120 }}>{t("主机")}</th>
                <th style={{ width: 96 }}>{t("数据库")}</th>
                <th style={{ width: 88 }}>State</th>
                <th style={{ width: 66 }}>Time(s)</th>
                <th>SQL</th>
                <th style={{ width: 148 }}>{t("操作")}</th>
              </tr>
            </thead>
            <tbody>
              {filtered.length === 0 ? (
                <tr>
                  <td
                    colSpan={8}
                    style={{
                      padding: 18,
                      textAlign: "center",
                      color: "var(--fs-muted)",
                    }}
                  >
                    {t("db.noActiveProcesses")}
                  </td>
                </tr>
              ) : (
                filtered.map((p) => (
                  <tr key={p.id}>
                    <td className="fs-mono">{p.id}</td>
                    <td className="fs-mono">{p.user || "—"}</td>
                    <td className="fs-mono">{p.host || "—"}</td>
                    <td className="fs-mono">{p.database || "—"}</td>
                    <td>{p.state || p.command || "—"}</td>
                    <td
                      className="num-cell"
                      style={{
                        color:
                          p.timeSeconds >= 10
                            ? "var(--fs-warning)"
                            : undefined,
                        fontWeight: p.timeSeconds >= 10 ? 600 : undefined,
                      }}
                    >
                      {p.timeSeconds ?? 0}
                    </td>
                    <td
                      className="fs-mono"
                      title={p.sql}
                      style={{
                        maxWidth: 260,
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      {p.sql || "—"}
                    </td>
                    <td>
                      <div style={{ display: "flex", gap: 4 }}>
                        <button
                          type="button"
                          className="fs-btn compact"
                          style={{ height: 22, padding: "0 6px" }}
                          onClick={() => requestKill(p, true)}
                        >
                          <Square size={9} />
                          <span>{t("db.killQuery")}</span>
                        </button>
                        <button
                          type="button"
                          className="fs-btn fs-btn-danger compact"
                          style={{ height: 22, padding: "0 6px" }}
                          onClick={() => requestKill(p, false)}
                        >
                          <Trash2 size={10} />
                          <span>{t("db.killConnection")}</span>
                        </button>
                      </div>
                    </td>
                  </tr>
                ))
              )}
            </tbody>
          </table>
        </div>

        {confirmKill && (
          <WorkbenchConfirmAlert
            title={
              confirmKill.queryOnly
                ? `${t("db.killQuery")} #${confirmKill.proc.id}?`
                : `${t("db.killConnection")} #${confirmKill.proc.id}?`
            }
            message={`User: ${confirmKill.proc.user} · DB: ${
              confirmKill.proc.database
            }\nSQL: ${confirmKill.proc.sql || "—"}`}
            confirmLabel={
              confirmKill.queryOnly
                ? t("db.killQuery")
                : t("db.killConnection")
            }
            danger
            onCancel={() => setConfirmKill(null)}
            onConfirm={() =>
              void executeKill(confirmKill.proc, confirmKill.queryOnly)
            }
          />
        )}
      </div>
    </div>,
    document.body
  );
};
