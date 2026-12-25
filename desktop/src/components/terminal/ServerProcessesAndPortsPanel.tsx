import React, { useCallback, useEffect, useMemo, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { ArrowLeftRight, RefreshCw, Search, Skull, Square } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  RemoteListeningPortItem,
  RemoteProcessItem,
} from "../../types";
import {
  WorkbenchConfirmAlert,
  WorkbenchSegmented,
} from "../WorkbenchChrome";

export const ServerProcessesPanel: React.FC<{
  sshSessionId?: number;
  onToast?: (msg: string) => void;
}> = ({ sshSessionId, onToast }) => {
  const { t } = useI18n();
  const [sortBy, setSortBy] = useState<"cpu" | "mem">("cpu");
  const [items, setItems] = useState<RemoteProcessItem[]>([]);
  const [filter, setFilter] = useState("");
  const [loading, setLoading] = useState(false);
  const [confirmKill, setConfirmKill] = useState<{
    proc: RemoteProcessItem;
    signal: "SIGTERM" | "SIGKILL";
  } | null>(null);

  const loadProcesses = useCallback(async () => {
    if (!sshSessionId) return;
    setLoading(true);
    try {
      const list = await Backend.sshServerProcesses(sshSessionId, sortBy);
      setItems(Array.isArray(list) ? list : []);
    } catch (err) {
      onToast?.(String(err));
    } finally {
      setLoading(false);
    }
  }, [sshSessionId, sortBy, onToast]);

  useEffect(() => {
    void loadProcesses();
  }, [loadProcesses]);

  const filtered = useMemo(() => {
    const q = filter.trim().toLowerCase();
    if (!q) return items;
    return items.filter(
      (p) =>
        String(p.pid).includes(q) ||
        p.user.toLowerCase().includes(q) ||
        p.command.toLowerCase().includes(q)
    );
  }, [items, filter]);

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 7 }}>
      <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
        <div className="fs-field-box" style={{ flex: 1, height: 25 }}>
          <Search size={11} color="var(--fs-accent)" />
          <input
            placeholder={t("mon.searchProc")}
            value={filter}
            onChange={(e) => setFilter(e.target.value)}
          />
        </div>
        <WorkbenchSegmented
          value={sortBy}
          onChange={setSortBy}
          options={[
            { value: "cpu", label: t("mon.sortByCpu") },
            { value: "mem", label: t("mon.sortByMem") },
          ]}
        />
        <button
          type="button"
          className="fs-btn-icon sm"
          disabled={loading || !sshSessionId}
          onClick={() => void loadProcesses()}
        >
          <RefreshCw size={11} />
        </button>
      </div>

      {loading && <div className="fs-activity-line" />}

      <div
        style={{
          maxHeight: 290,
          overflowY: "auto",
          borderRadius: 6,
          background: "var(--fs-listing)",
          border: "1px solid var(--fs-track)",
        }}
      >
        {filtered.length === 0 && !loading ? (
          <div style={{ padding: 12, color: "var(--fs-muted)", fontSize: 11 }}>
            —
          </div>
        ) : (
          filtered.map((p) => (
            <div
              key={p.pid}
              style={{
                padding: "5px 7px",
                borderBottom: "1px solid var(--fs-track)",
                display: "flex",
                flexDirection: "column",
                gap: 3,
              }}
            >
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 6,
                  fontSize: 10.5,
                }}
              >
                <span className="fs-mono" style={{ fontWeight: 600 }}>
                  #{p.pid}
                </span>
                <span style={{ color: "var(--fs-muted)" }}>{p.user}</span>
                <span className="fs-badge fs-badge-selected fs-mono">
                  {`CPU ${p.cpuPercent.toFixed(1)}%`}
                </span>
                <span className="fs-badge fs-badge-info fs-mono">
                  {`MEM ${p.memPercent.toFixed(1)}%`}
                </span>
                <div style={{ flex: 1 }} />
                <button
                  type="button"
                  className="fs-btn compact"
                  style={{ height: 20, padding: "0 5px", fontSize: 10 }}
                  title={t("mon.killTerm")}
                  onClick={() => setConfirmKill({ proc: p, signal: "SIGTERM" })}
                >
                  <Square size={9} />
                  <span>TERM</span>
                </button>
                <button
                  type="button"
                  className="fs-btn fs-btn-danger compact"
                  style={{ height: 20, padding: "0 5px", fontSize: 10 }}
                  title={t("mon.killForce")}
                  onClick={() => setConfirmKill({ proc: p, signal: "SIGKILL" })}
                >
                  <Skull size={9} />
                  <span>KILL</span>
                </button>
              </div>
              <div
                className="fs-mono"
                title={p.command}
                style={{
                  fontSize: 10,
                  color: "var(--fs-muted)",
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                }}
              >
                {p.command}
              </div>
            </div>
          ))
        )}
      </div>

      {confirmKill && sshSessionId && (
        <WorkbenchConfirmAlert
          title={t("mon.killConfirmTitle", confirmKill.signal)}
          message={`PID ${confirmKill.proc.pid} (${confirmKill.proc.user})\n${confirmKill.proc.command}`}
          confirmLabel={confirmKill.signal}
          danger
          onCancel={() => setConfirmKill(null)}
          onConfirm={async () => {
            const target = confirmKill;
            setConfirmKill(null);
            try {
              await Backend.sshServerKill(
                sshSessionId,
                target.proc.pid,
                target.signal
              );
              onToast?.(
                t("mon.killSentToast", target.proc.pid, target.signal)
              );
              await loadProcesses();
            } catch (err) {
              onToast?.(String(err));
            }
          }}
        />
      )}
    </div>
  );
};

export const ServerListeningPortsPanel: React.FC<{
  sshSessionId?: number;
  onToast?: (msg: string) => void;
}> = ({ sshSessionId, onToast }) => {
  const { t } = useI18n();
  const [ports, setPorts] = useState<RemoteListeningPortItem[]>([]);
  const [filter, setFilter] = useState("");
  const [loading, setLoading] = useState(false);
  const [forwardingKey, setForwardingKey] = useState<string | null>(null);

  const loadPorts = useCallback(async () => {
    if (!sshSessionId) return;
    setLoading(true);
    try {
      const list = await Backend.sshServerPorts(sshSessionId);
      setPorts(Array.isArray(list) ? list : []);
    } catch (err) {
      onToast?.(String(err));
    } finally {
      setLoading(false);
    }
  }, [sshSessionId, onToast]);

  useEffect(() => {
    void loadPorts();
  }, [loadPorts]);

  const filtered = useMemo(() => {
    const q = filter.trim().toLowerCase();
    if (!q) return ports;
    return ports.filter(
      (pt) =>
        String(pt.localPort).includes(q) ||
        pt.proto.toLowerCase().includes(q) ||
        pt.localAddr.toLowerCase().includes(q) ||
        (pt.process || "").toLowerCase().includes(q)
    );
  }, [ports, filter]);

  const handleOneClickForward = async (pt: RemoteListeningPortItem) => {
    if (!sshSessionId || forwardingKey) return;
    const key = `${pt.proto}-${pt.localAddr}-${pt.localPort}`;
    setForwardingKey(key);
    try {
      const rawAddr = (pt.localAddr || "127.0.0.1").replace(/^\[|\]$/g, "");
      const isV6Only = rawAddr === "::1";
      const targetHost =
        rawAddr === "0.0.0.0" || rawAddr === "*" || rawAddr === "::"
          ? "127.0.0.1"
          : rawAddr;
      const created = await Backend.startForward(
        sshSessionId,
        "local",
        0,
        targetHost,
        pt.localPort,
        isV6Only
      );
      const localEndpoint = `${isV6Only ? "[::1]" : "127.0.0.1"}:${
        created.listenPort
      }`;
      await writeText(localEndpoint).catch(() => {});
      onToast?.(
        t("mon.forwardedToast", created.listenPort, targetHost, pt.localPort)
      );
    } catch (err) {
      onToast?.(String(err));
    } finally {
      setForwardingKey(null);
    }
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 7 }}>
      <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
        <div className="fs-field-box" style={{ flex: 1, height: 25 }}>
          <Search size={11} color="var(--fs-accent)" />
          <input
            placeholder={t("mon.searchPorts")}
            value={filter}
            onChange={(e) => setFilter(e.target.value)}
          />
        </div>
        <button
          type="button"
          className="fs-btn-icon sm"
          disabled={loading || !sshSessionId}
          onClick={() => void loadPorts()}
        >
          <RefreshCw size={11} />
        </button>
      </div>

      {loading && <div className="fs-activity-line" />}

      <div
        style={{
          maxHeight: 290,
          overflowY: "auto",
          borderRadius: 6,
          background: "var(--fs-listing)",
          border: "1px solid var(--fs-track)",
        }}
      >
        {filtered.length === 0 && !loading ? (
          <div style={{ padding: 12, color: "var(--fs-muted)", fontSize: 11 }}>
            —
          </div>
        ) : (
          filtered.map((pt, idx) => {
            const key = `${pt.proto}-${pt.localAddr}-${pt.localPort}-${idx}`;
            const isTcp = pt.proto.toLowerCase().startsWith("tcp");
            return (
              <div
                key={key}
                style={{
                  padding: "6px 7px",
                  borderBottom: "1px solid var(--fs-track)",
                  display: "flex",
                  alignItems: "center",
                  gap: 6,
                  fontSize: 10.5,
                }}
              >
                <span className="fs-badge fs-badge-info fs-mono">
                  {pt.proto.toUpperCase()}
                </span>
                <div style={{ flex: 1, minWidth: 0 }}>
                  <div className="fs-mono" style={{ fontWeight: 600 }}>
                    {`${pt.localAddr}:${pt.localPort}`}
                  </div>
                  {(pt.process || pt.pid) && (
                    <div
                      className="fs-mono"
                      style={{
                        fontSize: 10,
                        color: "var(--fs-muted)",
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      {`${pt.process || ""}${pt.pid ? ` (PID ${pt.pid})` : ""}`}
                    </div>
                  )}
                </div>
                {isTcp && (
                  <button
                    type="button"
                    className="fs-btn compact"
                    style={{ height: 21, padding: "0 6px", fontSize: 10 }}
                    disabled={Boolean(forwardingKey)}
                    onClick={() => void handleOneClickForward(pt)}
                  >
                    <ArrowLeftRight size={10} />
                    <span>{t("mon.forwardToLocal")}</span>
                  </button>
                )}
              </div>
            );
          })
        )}
      </div>
    </div>
  );
};
