import React, { useEffect, useRef, useState } from "react";
import { ArrowDown, ArrowUp, Maximize2, Pause, Play, RefreshCw } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { ServerMetricsSnapshot } from "../../types";
import { WorkbenchSegmented } from "../WorkbenchChrome";
import {
  ServerListeningPortsPanel,
  ServerProcessesPanel,
} from "./ServerProcessesAndPortsPanel";
import { formatBytesHuman, formatRateHuman } from "./sftpTransferQueue";

/* ============================================================================
   1:1 Server & Network Bandwidth Monitor (RemoteResourceSampler + ServerResourcesPanel)
   Real delta CPU %, 2x hysteresis NIC selection, Rx/Tx bars & sparkline, 6 Facts
   ============================================================================ */

interface ComputedMetricsFrame {
  cpuPercent: number | null;
  memUsedBytes: number | null;
  memTotalBytes: number | null;
  diskUsedBytes: number | null;
  diskTotalBytes: number | null;
  loadAvg: [number, number, number] | null;
  swapUsedBytes: number | null;
  swapTotalBytes: number | null;
  mounts: {
    mountpoint: string;
    usedBytes: number;
    totalBytes: number;
    fstype: string;
  }[];
  activeNic: string | null;
  rxPerSec: number;
  txPerSec: number;
  cumRxBytes: number;
  cumTxBytes: number;
  updatedTimeLabel: string;
}

interface BaselineState {
  cpuCounters: number[];
  uptimeSec: number | null;
  wallMs: number;
  activeNic: string | null;
  nicMap: Map<string, { rx: number; tx: number }>;
  history: { rx: number; tx: number }[];
}

export interface ServerMonitorSectionProps {
  sshSessionId?: number;
  hostName: string;
  incomingMetrics: ServerMetricsSnapshot | null;
  incomingFacts: Record<string, string>;
  paused: boolean;
  onTogglePaused: () => void;
  showFacts?: boolean;
  compact?: boolean;
  onToast?: (msg: string) => void;
}

function formatGiB(bytes?: number | null): string {
  if (!bytes || bytes <= 0) return "0.0";
  return (bytes / (1024 * 1024 * 1024)).toFixed(1);
}

function nowTimeHHMMSS(): string {
  const d = new Date();
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
}

export const ServerMonitorSection: React.FC<ServerMonitorSectionProps> = ({
  sshSessionId,
  hostName,
  incomingMetrics,
  incomingFacts,
  paused,
  onTogglePaused,
  showFacts = true,
  compact = false,
  onToast,
}) => {
  const { t } = useI18n();
  const [monTab, setMonTab] = useState<"overview" | "processes" | "ports">(
    "overview"
  );
  const [frame, setFrame] = useState<ComputedMetricsFrame | null>(null);
  const [localFacts, setLocalFacts] = useState<Record<string, string>>({});
  const [refreshing, setRefreshing] = useState(false);
  const [history, setHistory] = useState<{ rx: number; tx: number }[]>([]);
  const baselineRef = useRef<BaselineState | null>(null);
  const quickSecondProbeDoneRef = useRef<number | null>(null);

  const facts =
    Object.keys(localFacts).length > 0 ? { ...incomingFacts, ...localFacts } : incomingFacts;

  // Reset baseline only when switching to a different SSH session
  useEffect(() => {
    baselineRef.current = null;
    quickSecondProbeDoneRef.current = null;
    setFrame(null);
    setHistory([]);
    setLocalFacts({});
  }, [sshSessionId]);

  const ingestSnapshot = (snap: ServerMetricsSnapshot) => {
    const nowWall = performance.now();
    const uptimeParsed = snap.uptimeSeconds ? parseFloat(snap.uptimeSeconds) : NaN;
    const uptimeSec = Number.isFinite(uptimeParsed) && uptimeParsed >= 0 ? uptimeParsed : null;

    const prev = baselineRef.current;

    // 1. Delta CPU % from /proc/stat counters: [user, nice, system, idle, iowait, irq, softirq, steal]
    let cpuPercent: number | null = null;
    if (
      prev &&
      snap.cpuCounters.length >= 4 &&
      prev.cpuCounters.length === snap.cpuCounters.length
    ) {
      let deltaTotal = 0;
      let deltaIdle = 0;
      let valid = true;
      for (let i = 0; i < snap.cpuCounters.length; i++) {
        const diff = snap.cpuCounters[i] - prev.cpuCounters[i];
        if (diff < 0) {
          valid = false;
          break;
        }
        deltaTotal += diff;
        if (i === 3 || i === 4) {
          deltaIdle += diff;
        }
      }
      if (valid && deltaTotal > 0) {
        cpuPercent = Math.min(
          100,
          Math.max(0, 100 * (1 - deltaIdle / Math.max(1, deltaTotal)))
        );
      }
    }

    // 2. Network interfaces & 2x hysteresis active NIC selection
    const curNicMap = new Map<string, { rx: number; tx: number }>();
    for (const [ifName, rx, tx] of snap.netInterfaces || []) {
      if (!ifName || ifName === "lo") continue;
      curNicMap.set(ifName, { rx, tx });
    }

    let dt = 0;
    if (prev) {
      if (uptimeSec != null && prev.uptimeSec != null && uptimeSec > prev.uptimeSec) {
        dt = uptimeSec - prev.uptimeSec;
      } else {
        dt = (nowWall - prev.wallMs) / 1000;
      }
    }

    const ratesByNic = new Map<string, { rxRate: number; txRate: number }>();
    if (prev && dt >= 0.05) {
      for (const [name, cur] of curNicMap.entries()) {
        const old = prev.nicMap.get(name);
        if (old && cur.rx >= old.rx && cur.tx >= old.tx) {
          ratesByNic.set(name, {
            rxRate: (cur.rx - old.rx) / dt,
            txRate: (cur.tx - old.tx) / dt,
          });
        }
      }
    }

    let chosenNic: string | null = prev?.activeNic ?? null;
    if (!chosenNic || !curNicMap.has(chosenNic)) {
      if (snap.preferredNic && curNicMap.has(snap.preferredNic)) {
        chosenNic = snap.preferredNic;
      } else {
        let bestBytes = -1;
        for (const [name, c] of curNicMap.entries()) {
          if (c.rx + c.tx > bestBytes) {
            bestBytes = c.rx + c.tx;
            chosenNic = name;
          }
        }
      }
    } else if (ratesByNic.size > 0) {
      // 2x throughput hysteresis before switching active NIC
      const curRates = ratesByNic.get(chosenNic) ?? { rxRate: 0, txRate: 0 };
      const curSum = curRates.rxRate + curRates.txRate;
      let bestCandidate = chosenNic;
      let bestSum = curSum;
      for (const [name, r] of ratesByNic.entries()) {
        const sum = r.rxRate + r.txRate;
        if (sum > Math.max(1024, curSum * 2) && sum > bestSum) {
          bestSum = sum;
          bestCandidate = name;
        }
      }
      chosenNic = bestCandidate;
    }

    const activeRate = chosenNic ? ratesByNic.get(chosenNic) : undefined;
    const activeTotals = chosenNic ? curNicMap.get(chosenNic) : undefined;

    const rxPerSec = activeRate?.rxRate ?? 0;
    const txPerSec = activeRate?.txRate ?? 0;
    const nextHistory = prev
      ? [...prev.history, { rx: rxPerSec, tx: txPerSec }].slice(-22)
      : [];

    baselineRef.current = {
      cpuCounters: snap.cpuCounters,
      uptimeSec,
      wallMs: nowWall,
      activeNic: chosenNic,
      nicMap: curNicMap,
      history: nextHistory,
    };

    setHistory(nextHistory);
    setFrame((old) => ({
      cpuPercent: cpuPercent ?? old?.cpuPercent ?? null,
      memUsedBytes: snap.memUsedBytes ?? old?.memUsedBytes ?? null,
      memTotalBytes: snap.memTotalBytes ?? old?.memTotalBytes ?? null,
      diskUsedBytes: snap.diskUsedBytes ?? old?.diskUsedBytes ?? null,
      diskTotalBytes: snap.diskTotalBytes ?? old?.diskTotalBytes ?? null,
      loadAvg: snap.loadAvg ?? old?.loadAvg ?? null,
      swapUsedBytes: snap.swapUsedBytes ?? old?.swapUsedBytes ?? null,
      swapTotalBytes: snap.swapTotalBytes ?? old?.swapTotalBytes ?? null,
      mounts:
        snap.mounts && snap.mounts.length > 0
          ? snap.mounts
          : old?.mounts ?? [],
      activeNic: chosenNic ?? old?.activeNic ?? null,
      rxPerSec: activeRate ? rxPerSec : old?.rxPerSec ?? 0,
      txPerSec: activeRate ? txPerSec : old?.txPerSec ?? 0,
      cumRxBytes: activeTotals?.rx ?? old?.cumRxBytes ?? 0,
      cumTxBytes: activeTotals?.tx ?? old?.cumTxBytes ?? 0,
      updatedTimeLabel: nowTimeHHMMSS(),
    }));
  };

  // Ingest incoming parent poll ONLY when NOT paused
  useEffect(() => {
    if (!incomingMetrics || paused) return;
    ingestSnapshot(incomingMetrics);

    // Take an immediate follow-up sample 750ms after the first baseline so delta CPU% and Net B/s appear right away
    if (
      sshSessionId &&
      quickSecondProbeDoneRef.current !== sshSessionId
    ) {
      quickSecondProbeDoneRef.current = sshSessionId;
      const timer = window.setTimeout(() => {
        if (paused) return;
        void Backend.probeMetrics(sshSessionId)
          .then((snap) => {
            if (!paused) ingestSnapshot(snap);
          })
          .catch(() => {});
      }, 750);
      return () => window.clearTimeout(timer);
    }
  }, [incomingMetrics, paused, sshSessionId]);

  const handleManualRefresh = async () => {
    if (!sshSessionId || refreshing) return;
    setRefreshing(true);
    try {
      const [snap, f] = await Promise.all([
        Backend.probeMetrics(sshSessionId),
        Object.keys(facts).length === 0
          ? Backend.probeFacts(sshSessionId).catch(() => null)
          : Promise.resolve(null),
      ]);
      if (f?.fields) setLocalFacts(f.fields);
      ingestSnapshot(snap);
    } catch (err) {
      onToast?.(String(err));
    } finally {
      setRefreshing(false);
    }
  };

  const memPct =
    frame?.memTotalBytes && frame.memTotalBytes > 0
      ? Math.min(
          100,
          Math.round(((frame.memUsedBytes || 0) / frame.memTotalBytes) * 100)
        )
      : 0;
  const diskPct =
    frame?.diskTotalBytes && frame.diskTotalBytes > 0
      ? Math.min(
          100,
          Math.round(((frame.diskUsedBytes || 0) / frame.diskTotalBytes) * 100)
        )
      : 0;
  const cpuPct = frame?.cpuPercent != null ? Math.round(frame.cpuPercent) : null;

  // Dynamic scale for dual Rx/Tx bars & sparkline (min 64 KiB/s ceiling so tiny background traffic doesn't peg 100%)
  const peakRate = Math.max(
    64 * 1024,
    frame?.rxPerSec ?? 0,
    frame?.txPerSec ?? 0,
    ...history.map((h) => Math.max(h.rx, h.tx))
  );
  const rxBarPct = Math.min(100, Math.round(((frame?.rxPerSec ?? 0) / peakRate) * 100));
  const txBarPct = Math.min(100, Math.round(((frame?.txPerSec ?? 0) / peakRate) * 100));

  const buildSparkPoints = (key: "rx" | "tx"): string => {
    if (history.length < 2) return "";
    const w = 220;
    const h = 24;
    return history
      .map((pt, idx) => {
        const x = (idx / (history.length - 1)) * w;
        const y = h - Math.min(1, pt[key] / peakRate) * (h - 3) - 1.5;
        return `${x.toFixed(1)},${y.toFixed(1)}`;
      })
      .join(" ");
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 7 }}>
      {/* 6 Server Facts Section */}
      {showFacts && !compact && (
        <>
          <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
            <div style={{ fontSize: 11, fontWeight: 600 }}>{t("系统信息")}</div>
            <div
              style={{
                display: "grid",
                gridTemplateColumns: "68px 1fr",
                gap: "3px 8px",
                fontSize: 10.5,
              }}
            >
              <span style={{ color: "var(--fs-muted)" }}>{t("操作系统")}</span>
              <span
                title={facts.os || facts.PRETTY_NAME}
                style={{ overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}
              >
                {facts.os || facts.PRETTY_NAME || "—"}
              </span>

              <span style={{ color: "var(--fs-muted)" }}>{t("内核")}</span>
              <span
                className="fs-mono"
                style={{ overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}
              >
                {facts.kernel || "—"}
              </span>

              <span style={{ color: "var(--fs-muted)" }}>OpenSSL</span>
              <span
                className="fs-mono"
                style={{ overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}
              >
                {facts.openssl || "—"}
              </span>

              <span style={{ color: "var(--fs-muted)" }}>{t("主机名")}</span>
              <span
                className="fs-mono"
                style={{ overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}
              >
                {facts.hostname || "—"}
              </span>

              <span style={{ color: "var(--fs-muted)" }}>{t("架构")}</span>
              <span className="fs-mono">
                {facts.architecture || facts.arch || "—"}
              </span>

              <span style={{ color: "var(--fs-muted)" }}>{t("逻辑 CPU")}</span>
              <span className="fs-mono">
                {facts.cpus || facts.logicalCPUs || "—"}
              </span>
            </div>
          </div>
          <div className="fs-rule" style={{ margin: "2px 0" }} />
        </>
      )}

      {/* Server Resource Header + Sub-tabs + Refresh + Pause/Resume */}
      {!compact && (
        <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
          <WorkbenchSegmented
            value={monTab}
            onChange={setMonTab}
            options={[
              { value: "overview", label: t("mon.tabOverview") },
              { value: "processes", label: t("mon.tabProcesses") },
              { value: "ports", label: t("mon.tabPorts") },
            ]}
          />
          {sshSessionId && (
            <button
              type="button"
              className="fs-btn compact"
              style={{ justifyContent: "center", width: "100%" }}
              onClick={() =>
                window.dispatchEvent(
                  new CustomEvent("fastshell:open-host-deep-ops", {
                    detail: { sshSessionId, hostName },
                  })
                )
              }
            >
              <Maximize2 size={11} color="var(--fs-copper, #F39C75)" />
              <span>⤢ {t("ops.expandBtn")}</span>
            </button>
          )}
        </div>
      )}

      {!compact && monTab === "processes" ? (
        <ServerProcessesPanel sshSessionId={sshSessionId} onToast={onToast} />
      ) : !compact && monTab === "ports" ? (
        <ServerListeningPortsPanel
          sshSessionId={sshSessionId}
          onToast={onToast}
        />
      ) : (
        <>
          <div
            style={{
              display: "flex",
              alignItems: "center",
              gap: 6,
            }}
          >
            <span style={{ fontSize: 12, fontWeight: 600 }}>
              {t("服务器资源")}
            </span>
            {paused && (
              <span
                className="fs-badge"
                style={{
                  background: "var(--fs-hover)",
                  color: "var(--fs-warning)",
                  fontSize: 10,
                }}
              >
                {t("已暂停")}
              </span>
            )}
            <div style={{ flex: 1 }} />
            <button
              type="button"
              className="fs-btn-icon sm"
              title={t("刷新资源")}
              disabled={!sshSessionId || refreshing}
              onClick={() => void handleManualRefresh()}
            >
              <RefreshCw size={11} />
            </button>
            <button
              type="button"
              className="fs-btn-icon sm"
              title={paused ? t("继续采集") : t("暂停采集")}
              onClick={onTogglePaused}
            >
              {paused ? <Play size={11} /> : <Pause size={11} />}
            </button>
          </div>

          <div
            style={{
              display: "flex",
              alignItems: "center",
              justifyContent: "space-between",
              fontSize: 10,
              color: "var(--fs-muted)",
            }}
          >
            <span
              style={{
                overflow: "hidden",
                textOverflow: "ellipsis",
                whiteSpace: "nowrap",
              }}
            >
              {hostName}
            </span>
            {frame?.updatedTimeLabel && (
              <span className="fs-mono" style={{ flexShrink: 0 }}>
                {`${t("最后更新")} ${frame.updatedTimeLabel}`}
              </span>
            )}
          </div>

          {!compact && frame?.loadAvg && (
            <div
              style={{
                display: "flex",
                justifyContent: "space-between",
                fontSize: 10.5,
              }}
            >
              <span style={{ color: "var(--fs-muted)" }}>
                {t("mon.loadAvg")}
              </span>
              <span className="fs-mono">
                {frame.loadAvg.map((v) => Number(v).toFixed(2)).join(" / ")}
              </span>
            </div>
          )}

          {/* CPU Meter */}
          <div>
            <div
              style={{
                display: "flex",
                justifyContent: "space-between",
                marginBottom: 3,
                fontSize: 11,
              }}
            >
              <span>CPU</span>
              <span className="fs-mono" style={{ color: "var(--fs-muted)" }}>
                {cpuPct != null ? `${cpuPct}%` : "…"}
              </span>
            </div>
            <div className="fs-transfer-meter">
              <div
                className="fs-transfer-meter-fill"
                style={{ width: `${cpuPct ?? 0}%` }}
              />
            </div>
          </div>

          {/* Memory Meter */}
          <div>
            <div
              style={{
                display: "flex",
                justifyContent: "space-between",
                marginBottom: 3,
                fontSize: 11,
              }}
            >
              <span>{t("内存")}</span>
              <span className="fs-mono" style={{ color: "var(--fs-muted)" }}>
                {frame?.memTotalBytes
                  ? `${formatGiB(frame.memUsedBytes)} / ${formatGiB(
                      frame.memTotalBytes
                    )} GiB · ${memPct}%`
                  : "—"}
              </span>
            </div>
            <div className="fs-transfer-meter">
              <div
                className="fs-transfer-meter-fill"
                style={{ width: `${memPct}%` }}
              />
            </div>
          </div>

          {/* Swap Meter */}
          {!compact && frame?.swapTotalBytes && frame.swapTotalBytes > 0 ? (
            <div>
              {(() => {
                const swapPct = Math.min(
                  100,
                  Math.round(
                    ((frame.swapUsedBytes || 0) / frame.swapTotalBytes) * 100
                  )
                );
                return (
                  <>
                    <div
                      style={{
                        display: "flex",
                        justifyContent: "space-between",
                        marginBottom: 3,
                        fontSize: 11,
                      }}
                    >
                      <span>{t("mon.swap")}</span>
                      <span
                        className="fs-mono"
                        style={{ color: "var(--fs-muted)" }}
                      >
                        {`${formatGiB(frame.swapUsedBytes)} / ${formatGiB(
                          frame.swapTotalBytes
                        )} GiB · ${swapPct}%`}
                      </span>
                    </div>
                    <div className="fs-transfer-meter">
                      <div
                        className="fs-transfer-meter-fill"
                        style={{ width: `${swapPct}%` }}
                      />
                    </div>
                  </>
                );
              })()}
            </div>
          ) : null}

          {/* Disk Mounts Meter */}
          {!compact &&
            (frame?.mounts && frame.mounts.length > 0 ? (
              frame.mounts.slice(0, 5).map((m) => {
                const mPct =
                  m.totalBytes > 0
                    ? Math.min(
                        100,
                        Math.round((m.usedBytes / m.totalBytes) * 100)
                      )
                    : 0;
                return (
                  <div key={m.mountpoint}>
                    <div
                      style={{
                        display: "flex",
                        justifyContent: "space-between",
                        marginBottom: 3,
                        fontSize: 11,
                      }}
                    >
                      <span
                        className="fs-mono"
                        style={{
                          overflow: "hidden",
                          textOverflow: "ellipsis",
                          whiteSpace: "nowrap",
                          maxWidth: 120,
                        }}
                        title={`${m.mountpoint} (${m.fstype})`}
                      >
                        {m.mountpoint}
                      </span>
                      <span
                        className="fs-mono"
                        style={{ color: "var(--fs-muted)" }}
                      >
                        {`${formatGiB(m.usedBytes)} / ${formatGiB(
                          m.totalBytes
                        )} GiB · ${mPct}%`}
                      </span>
                    </div>
                    <div className="fs-transfer-meter">
                      <div
                        className="fs-transfer-meter-fill"
                        style={{ width: `${mPct}%` }}
                      />
                    </div>
                  </div>
                );
              })
            ) : (
              <div>
                <div
                  style={{
                    display: "flex",
                    justifyContent: "space-between",
                    marginBottom: 3,
                    fontSize: 11,
                  }}
                >
                  <span>{t("磁盘 /")}</span>
                  <span
                    className="fs-mono"
                    style={{ color: "var(--fs-muted)" }}
                  >
                    {frame?.diskTotalBytes
                      ? `${formatGiB(frame.diskUsedBytes)} / ${formatGiB(
                          frame.diskTotalBytes
                        )} GiB · ${diskPct}%`
                      : "—"}
                  </span>
                </div>
                <div className="fs-transfer-meter">
                  <div
                    className="fs-transfer-meter-fill"
                    style={{ width: `${diskPct}%` }}
                  />
                </div>
              </div>
            ))}

          <div className="fs-rule" style={{ margin: "2px 0" }} />

          {/* Live Network Bandwidth Section */}
          <div style={{ display: "flex", flexDirection: "column", gap: 5 }}>
            <div
              style={{
                display: "flex",
                alignItems: "center",
                justifyContent: "space-between",
                fontSize: 11,
              }}
            >
              <span style={{ fontWeight: 600 }}>{t("网络")}</span>
              {frame?.activeNic && (
                <span
                  className="fs-mono"
                  style={{
                    fontSize: 10,
                    padding: "1px 6px",
                    borderRadius: 4,
                    background: "var(--fs-selected)",
                    color: "var(--fs-accent)",
                  }}
                >
                  {frame.activeNic}
                </span>
              )}
            </div>

            {/* Rx (下行 --fs-good) */}
            <div>
              <div
                className="fs-mono"
                style={{
                  display: "flex",
                  justifyContent: "space-between",
                  fontSize: 10.5,
                  marginBottom: 2,
                }}
              >
                <span
                  style={{
                    display: "inline-flex",
                    alignItems: "center",
                    gap: 3,
                    color: "var(--fs-good)",
                  }}
                >
                  <ArrowDown size={11} />
                  <span>{t("下行")}</span>
                </span>
                <span>{formatRateHuman(frame?.rxPerSec ?? 0)}</span>
              </div>
              <div className="fs-transfer-meter" style={{ height: 4 }}>
                <div
                  className="fs-transfer-meter-fill"
                  style={{
                    width: `${rxBarPct}%`,
                    background: "var(--fs-good)",
                  }}
                />
              </div>
            </div>

            {/* Tx (上行 --fs-accent) */}
            <div>
              <div
                className="fs-mono"
                style={{
                  display: "flex",
                  justifyContent: "space-between",
                  fontSize: 10.5,
                  marginBottom: 2,
                }}
              >
                <span
                  style={{
                    display: "inline-flex",
                    alignItems: "center",
                    gap: 3,
                    color: "var(--fs-accent)",
                  }}
                >
                  <ArrowUp size={11} />
                  <span>{t("上行")}</span>
                </span>
                <span>{formatRateHuman(frame?.txPerSec ?? 0)}</span>
              </div>
              <div className="fs-transfer-meter" style={{ height: 4 }}>
                <div
                  className="fs-transfer-meter-fill"
                  style={{
                    width: `${txBarPct}%`,
                    background: "var(--fs-accent)",
                  }}
                />
              </div>
            </div>

            {/* Mini Dual Sparkline + Cumulative Totals */}
            {history.length >= 2 && (
              <svg
                viewBox="0 0 220 24"
                preserveAspectRatio="none"
                style={{
                  width: "100%",
                  height: 24,
                  borderRadius: 4,
                  background: "var(--fs-listing)",
                  border: "1px solid var(--fs-track)",
                }}
              >
                <polyline
                  fill="none"
                  stroke="var(--fs-good)"
                  strokeWidth="1.4"
                  points={buildSparkPoints("rx")}
                />
                <polyline
                  fill="none"
                  stroke="var(--fs-accent)"
                  strokeWidth="1.4"
                  points={buildSparkPoints("tx")}
                />
              </svg>
            )}

            <div
              className="fs-mono"
              style={{
                display: "flex",
                justifyContent: "space-between",
                fontSize: 10,
                color: "var(--fs-muted)",
              }}
            >
              <span>{`↓ ${formatBytesHuman(frame?.cumRxBytes ?? 0)}`}</span>
              <span>{`↑ ${formatBytesHuman(frame?.cumTxBytes ?? 0)}`}</span>
            </div>
          </div>
        </>
      )}
    </div>
  );
};
