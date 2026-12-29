import React, { useEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import {
  CheckCircle2,
  Loader2,
  Lock,
  Pin,
  Play,
  X,
  XCircle,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  NetworkDiagMode,
  NetworkDiagnosticResult,
  NetworkDiagVantage,
  WorkspaceTab,
} from "../../types";
import {
  WorkbenchDropdown,
  WorkbenchSegmented,
} from "../common/WorkbenchControls";
import { pinIncidentEvidence } from "../incident/incidentPinboardStore";
import { TlsCertChainCards } from "./TlsCertChainCards";

interface OpenNetDiagEventDetail {
  host?: string;
  port?: number | string | null;
  mode?: NetworkDiagMode;
}

export const NetworkTlsDiagModal: React.FC<{
  open: boolean;
  initialHost?: string;
  initialPort?: number;
  activeSshTabs: WorkspaceTab[];
  profiles: ConnectionProfile[];
  onProfileCaUpdated?: (updated: ConnectionProfile) => void;
  onClose: () => void;
  onToast: (msg: string) => void;
}> = ({
  open,
  initialHost = "",
  initialPort = 443,
  activeSshTabs,
  profiles,
  onProfileCaUpdated,
  onClose,
  onToast,
}) => {
  const { lang, t } = useI18n();
  const [vantage, setVantage] = useState<NetworkDiagVantage>("local");
  const [sshSessionId, setSshSessionId] = useState<string>("");
  const [mode, setMode] = useState<NetworkDiagMode>("tls");
  const [host, setHost] = useState(initialHost || "github.com");
  const [port, setPort] = useState(
    initialPort != null ? String(initialPort) : "443"
  );
  const [sni, setSni] = useState("");
  const [busy, setBusy] = useState(false);
  const [result, setResult] = useState<NetworkDiagnosticResult | null>(null);
  const [err, setErr] = useState<string | null>(null);
  const openedViaEventRef = useRef(false);
  const prevOpenRef = useRef(open);

  // B-03: Listen for `fastshell:open-netdiag` BEFORE `if (!open) return null;`
  useEffect(() => {
    const onOpenNetDiag = (ev: Event) => {
      const detail = (ev as CustomEvent<OpenNetDiagEventDetail | undefined>)
        .detail;
      if (
        detail &&
        (detail.host !== undefined ||
          detail.port !== undefined ||
          detail.mode !== undefined)
      ) {
        openedViaEventRef.current = true;
        if (typeof detail.host === "string" && detail.host.trim()) {
          setHost(detail.host.trim());
        }
        if (detail.port !== undefined) {
          setPort(
            detail.port === null || detail.port === ""
              ? ""
              : String(detail.port)
          );
        }
        if (detail.mode) {
          setMode(detail.mode);
        }
        setResult(null);
        setErr(null);
      }
    };
    window.addEventListener("fastshell:open-netdiag", onOpenNetDiag);
    return () =>
      window.removeEventListener("fastshell:open-netdiag", onOpenNetDiag);
  }, []);

  // Keep prop compatibility when opened directly from topbar/statusbar without event detail
  useEffect(() => {
    const justOpened = open && !prevOpenRef.current;
    prevOpenRef.current = open;
    if (justOpened) {
      if (openedViaEventRef.current) {
        openedViaEventRef.current = false;
        return;
      }
      if (initialHost) {
        setHost(initialHost);
        if (initialPort) setPort(String(initialPort));
      }
    } else if (!open && initialHost) {
      setHost(initialHost);
      if (initialPort) setPort(String(initialPort));
    }
  }, [open, initialHost, initialPort]);

  useEffect(() => {
    const firstSid = activeSshTabs.find(
      (tb) => tb.terminalSessionId
    )?.terminalSessionId;
    if (firstSid && !sshSessionId) {
      setSshSessionId(String(firstSid));
    }
  }, [activeSshTabs, sshSessionId]);

  if (!open) return null;

  const runDiag = async () => {
    if (!host.trim()) return;
    setBusy(true);
    setErr(null);
    const trimmedPort = port.trim();
    const parsedPort =
      trimmedPort === ""
        ? null
        : Number.isFinite(Number(trimmedPort)) && Number(trimmedPort) > 0
        ? Math.floor(Number(trimmedPort))
        : null;
    try {
      const res = await Backend.runNetworkDiagnostic({
        vantage,
        sshSessionId:
          vantage === "ssh" && sshSessionId ? Number(sshSessionId) : null,
        mode,
        host: host.trim(),
        port: parsedPort,
        sni: sni.trim() || null,
      });
      setResult(res);
    } catch (e) {
      setErr(String(e));
    } finally {
      setBusy(false);
    }
  };

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{ width: 760, padding: 16, gap: 11 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center" }}>
          <strong style={{ fontSize: 15 }}>
            <Lock size={14} style={{ marginRight: 6 }} />
            {t("netdiag.title")}
          </strong>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={14} />
          </button>
        </div>

        {/* Dual-Vantage Toggle + SSH Session Picker */}
        <div style={{ display: "flex", alignItems: "center", gap: 8, flexWrap: "wrap" }}>
          <WorkbenchSegmented
            value={vantage}
            onChange={setVantage}
            options={[
              { value: "local", label: t("netdiag.vantageLocal") },
              { value: "ssh", label: t("netdiag.vantageSsh") },
            ]}
          />
          {vantage === "ssh" && (
            <WorkbenchDropdown
              compact
              width={250}
              value={sshSessionId}
              onChange={setSshSessionId}
              choices={
                activeSshTabs.filter((tb) => tb.terminalSessionId).length === 0
                  ? [{ value: "", label: t("netdiag.noActiveSsh") }]
                  : activeSshTabs
                      .filter((tb) => tb.terminalSessionId)
                      .map((tb) => ({
                        value: String(tb.terminalSessionId),
                        label: `${tb.title} (#${tb.terminalSessionId})`,
                      }))
              }
            />
          )}
        </div>

        {/* Mode Selector & Target Host Bar */}
        <WorkbenchSegmented
          value={mode}
          onChange={setMode}
          options={[
            { value: "tls", label: t("netdiag.modeTls") },
            { value: "tcpMatrix", label: t("netdiag.modeTcp") },
            { value: "mtr", label: t("netdiag.modeMtr") },
            { value: "dns", label: t("netdiag.modeDns") },
          ]}
        />

        <div style={{ display: "flex", gap: 6 }}>
          <input
            className="fs-input fs-mono"
            style={{ flex: 1 }}
            placeholder={t("netdiag.hostPlaceholder")}
            value={host}
            onChange={(e) => setHost(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter") void runDiag();
            }}
          />
          {(mode === "tls" || mode === "tcpMatrix") && (
            <input
              type="number"
              className="fs-input fs-mono"
              style={{ width: 96 }}
              placeholder={
                mode === "tcpMatrix"
                  ? lang === "en"
                    ? "All (8)"
                    : "留空扫8口"
                  : "443"
              }
              title={
                mode === "tcpMatrix"
                  ? lang === "en"
                    ? "Leave blank to scan 8-port matrix (22, 80, 443, 3306, 5432, 6379, 8080, 9092)"
                    : "留空则并发扫描 8 端口矩阵 (22, 80, 443, 3306, 5432, 6379, 8080, 9092)"
                  : undefined
              }
              value={port}
              onChange={(e) => setPort(e.target.value)}
            />
          )}
          {mode === "tls" && (
            <input
              className="fs-input fs-mono"
              style={{ width: 155 }}
              placeholder={t("netdiag.sniPlaceholder")}
              value={sni}
              onChange={(e) => setSni(e.target.value)}
            />
          )}
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            disabled={busy || !host.trim() || (vantage === "ssh" && !sshSessionId)}
            onClick={() => void runDiag()}
          >
            {busy ? <Loader2 size={12} className="fs-spin" /> : <Play size={12} />}
            <span>{t("netdiag.runBtn")}</span>
          </button>
        </div>

        {err && <div style={{ color: "var(--fs-error)", fontSize: 11.5 }}>{err}</div>}

        {/* Results Viewer */}
        {result && (
          <div
            style={{
              maxHeight: 410,
              overflowY: "auto",
              display: "flex",
              flexDirection: "column",
              gap: 10,
              padding: 10,
              borderRadius: 6,
              background: "var(--fs-listing)",
              border: "1px solid var(--fs-edge)",
            }}
          >
            <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
              <strong style={{ fontSize: 12 }}>{result.summary}</strong>
              <span className="fs-mono" style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                ({result.elapsedMs} ms)
              </span>
              <div style={{ flex: 1 }} />
              <button
                type="button"
                className="fs-btn compact"
                onClick={() => {
                  const title = `NetDiag ${result.mode.toUpperCase()} · ${result.host}`;
                  pinIncidentEvidence({
                    kind: "terminal",
                    title,
                    sourceLabel: `${result.vantage.toUpperCase()} Vantage`,
                    content: `${result.summary}\n${result.rawOutput || JSON.stringify(result, null, 2)}`,
                  });
                  onToast(t("inc.pinnedToast", title));
                }}
              >
                <Pin size={11} />
                <span>{t("inc.pinBtn")}</span>
              </button>
            </div>

            {/* X.509 Certificate Chain Visualizer */}
            <TlsCertChainCards
              result={result}
              profiles={profiles}
              onProfileCaUpdated={onProfileCaUpdated}
              onToast={onToast}
            />

            {/* TCP Port Matrix */}
            {result.tcpRows && result.tcpRows.length > 0 && (
              <table className="fs-grid-table">
                <thead>
                  <tr>
                    <th>Host:Port</th>
                    <th>Status</th>
                    <th>Latency</th>
                    <th>Banner / Error</th>
                  </tr>
                </thead>
                <tbody>
                  {result.tcpRows.map((r, i) => (
                    <tr key={i}>
                      <td className="fs-mono">
                        {r.host}:{r.port}
                      </td>
                      <td style={{ color: r.reachable ? "var(--fs-good)" : "var(--fs-error)" }}>
                        {r.reachable ? (
                          <>
                            <CheckCircle2 size={11} /> Open
                          </>
                        ) : (
                          <>
                            <XCircle size={11} /> Closed
                          </>
                        )}
                      </td>
                      <td className="fs-mono">
                        {r.latencyMs != null ? `${r.latencyMs} ms` : "—"}
                      </td>
                      <td className="fs-mono">{r.bannerOrError || "—"}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            )}

            {/* DNS Records */}
            {result.dnsRecords && result.dnsRecords.length > 0 && (
              <table className="fs-grid-table">
                <thead>
                  <tr>
                    <th>Type</th>
                    <th>Value</th>
                    <th>TTL</th>
                  </tr>
                </thead>
                <tbody>
                  {result.dnsRecords.map((d, i) => (
                    <tr key={i}>
                      <td className="fs-mono">{d.recordType}</td>
                      <td className="fs-mono">{d.value}</td>
                      <td className="fs-mono">{d.ttl ?? "—"}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            )}

            {/* MTR Hops */}
            {result.mtrHops && result.mtrHops.length > 0 && (
              <table className="fs-grid-table">
                <thead>
                  <tr>
                    <th>Hop</th>
                    <th>Host</th>
                    <th>Loss %</th>
                    <th>Avg RTT</th>
                  </tr>
                </thead>
                <tbody>
                  {result.mtrHops.map((h) => (
                    <tr key={h.hop}>
                      <td className="fs-mono">{h.hop}</td>
                      <td className="fs-mono">{h.host}</td>
                      <td className="fs-mono">{h.lossPct}%</td>
                      <td className="fs-mono">{h.avgMs} ms</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            )}

            {result.rawOutput && (
              <pre
                className="fs-mono"
                style={{
                  margin: 0,
                  padding: 8,
                  borderRadius: 5,
                  background: "var(--fs-surface)",
                  fontSize: 11,
                  whiteSpace: "pre-wrap",
                }}
              >
                {result.rawOutput}
              </pre>
            )}
          </div>
        )}
      </div>
    </div>,
    document.body
  );
};
