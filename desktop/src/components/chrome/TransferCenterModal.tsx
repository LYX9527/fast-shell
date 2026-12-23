import React, { useEffect, useMemo, useRef, useState } from "react";
import { ArrowUpDown, Search } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { TransferJobItem } from "../../types";
import { sftpTransferQueue } from "../terminal/sftpTransferQueue";
import {
  normalizeTransferPhase,
  TransferCenterRowList,
  type TransferPhaseKey,
  TransferSummaryCard,
} from "../terminal/TransferCenterRowList";
import {
  type DropdownChoice,
  WorkbenchConfirmAlert,
  WorkbenchDropdown,
} from "./WorkbenchControls";

/* ============================================================================
   1:1 TRANSFER CENTER (TransferCenter.swift:61-445)
   width: 930px, height: 610px, live progress, EWMA speed, ETA, Pause/Cancel/Retry
   ============================================================================ */

interface LiveSessionProgress {
  copiedBytes: number;
  totalBytes?: number;
  ewmaRate: number;
  lastSampleMs: number;
  lastCopied: number;
}

export interface TransferCenterModalProps {
  jobs: TransferJobItem[];
  onClearHistory: () => void;
  onCancelAll?: () => void;
  onCancelJob?: (job: TransferJobItem) => void;
  onRetryJob?: (job: TransferJobItem) => void;
  onRemoveJob?: (id: string) => void;
  onClose: () => void;
}

export const TransferCenterModal: React.FC<TransferCenterModalProps> = ({
  jobs,
  onClearHistory,
  onCancelAll,
  onCancelJob,
  onRetryJob,
  onRemoveJob,
  onClose,
}) => {
  const { t } = useI18n();
  const [section, setSection] = useState<TransferPhaseKey | "all">("all");
  const [profileFilter, setProfileFilter] = useState<string>("all");
  const [directionFilter, setDirectionFilter] = useState<string>("all");
  const [query, setQuery] = useState("");
  const [paused, setPaused] = useState<boolean>(() =>
    sftpTransferQueue.isPaused()
  );
  const [collapsed, setCollapsed] = useState<Record<string, boolean>>({});
  const [confirmCancelAll, setConfirmCancelAll] = useState(false);
  const [confirmClear, setConfirmClear] = useState(false);
  const [feedback, setFeedback] = useState<string | null>(null);
  const [liveTick, setLiveTick] = useState(0);
  const liveBySessionRef = useRef<Map<number, LiveSessionProgress>>(new Map());

  useEffect(() => {
    const unsubQueue = sftpTransferQueue.subscribe(() => {
      setPaused(sftpTransferQueue.isPaused());
      setLiveTick((n) => n + 1);
    });

    let unlisten: (() => void) | null = null;
    void Backend.onTerminalEvent((ev) => {
      if (ev.kind !== "toolProgress" || !ev.toolProgress) return;
      const now = performance.now();
      const prev = liveBySessionRef.current.get(ev.sessionId);
      const copied = ev.toolProgress.copiedBytes;
      const total = ev.toolProgress.totalBytes;
      let ewma = prev?.ewmaRate ?? 0;
      if (prev) {
        const dt = (now - prev.lastSampleMs) / 1000;
        if (dt >= 0.08 && copied >= prev.lastCopied) {
          const inst = (copied - prev.lastCopied) / dt;
          ewma = ewma > 0 ? 0.35 * inst + 0.65 * ewma : inst;
        }
      }
      liveBySessionRef.current.set(ev.sessionId, {
        copiedBytes: copied,
        totalBytes: total ?? prev?.totalBytes,
        ewmaRate: ewma,
        lastSampleMs: now,
        lastCopied: copied,
      });
      setLiveTick((n) => n + 1);
    }).then((fn) => {
      unlisten = fn;
    });

    return () => {
      unsubQueue();
      if (unlisten) unlisten();
    };
  }, []);

  const mergedJobs = useMemo<TransferJobItem[]>(() => {
    const queueJobs = sftpTransferQueue.getJobs();
    const seen = new Set<string>();
    const combined: TransferJobItem[] = [];

    const enrich = (job: TransferJobItem): TransferJobItem => {
      const overlay = sftpTransferQueue.getTaskOverlay(job.id);
      const base = overlay ? { ...job, ...overlay } : job;
      if (base.state === "running" && base.sessionId != null) {
        const live = liveBySessionRef.current.get(base.sessionId);
        if (live) {
          return {
            ...base,
            copiedBytes: live.copiedBytes ?? base.copiedBytes,
            sizeBytes: live.totalBytes ?? base.sizeBytes,
            bytesPerSec: live.ewmaRate > 0 ? live.ewmaRate : base.bytesPerSec,
          };
        }
      }
      return base;
    };

    for (const j of jobs) {
      seen.add(j.id);
      combined.push(enrich(j));
    }
    for (const qj of queueJobs) {
      if (!seen.has(qj.id)) {
        seen.add(qj.id);
        combined.push(enrich(qj));
      }
    }
    return combined;
  }, [jobs, paused, liveTick]);

  const hostChoices = useMemo<DropdownChoice<string>[]>(() => {
    const seen = new Map<string, string>();
    for (const j of mergedJobs) {
      if (j.profileId && j.hostName) seen.set(j.profileId, j.hostName);
    }
    return [
      { value: "all", label: t("所有连接") },
      ...Array.from(seen.entries()).map(([id, name]) => ({
        value: id,
        label: name,
      })),
    ];
  }, [mergedJobs, t]);

  const directionChoices = useMemo<DropdownChoice<string>[]>(
    () => [
      { value: "all", label: t("所有方向") },
      { value: "upload", label: t("上传") },
      { value: "download", label: t("下载") },
    ],
    [t]
  );

  const runningJobs = mergedJobs.filter((j) => j.state === "running");
  const queuedJobs = mergedJobs.filter((j) => j.state === "queued");
  const pendingCount = runningJobs.length + queuedJobs.length;
  const hasTerminalHistory = mergedJobs.some(
    (j) => j.state !== "running" && j.state !== "queued"
  );

  const countsByPhase: Record<TransferPhaseKey, number> = {
    running: runningJobs.length,
    queued: queuedJobs.length,
    completed: mergedJobs.filter((j) => j.state === "completed").length,
    failed: mergedJobs.filter(
      (j) => j.state === "failed" || j.state === "skipped"
    ).length,
    cancelled: mergedJobs.filter((j) => j.state === "cancelled").length,
  };

  const totalCopiedRunning = runningJobs.reduce(
    (acc, j) => acc + (j.copiedBytes || 0),
    0
  );
  const allRunningKnownTotal =
    runningJobs.length > 0 &&
    runningJobs.every((j) => j.sizeBytes != null && j.sizeBytes > 0);
  const totalBytesRunning = runningJobs.reduce(
    (acc, j) => acc + (j.sizeBytes || 0),
    0
  );
  const aggregateFraction =
    allRunningKnownTotal && totalBytesRunning > 0
      ? Math.min(1, totalCopiedRunning / totalBytesRunning)
      : null;
  const aggregateSpeed = runningJobs.reduce(
    (acc, j) => acc + (j.bytesPerSec || 0),
    0
  );

  const filtered = mergedJobs.filter((j) => {
    if (section !== "all" && normalizeTransferPhase(j.state) !== section) {
      return false;
    }
    if (profileFilter !== "all" && j.profileId !== profileFilter) return false;
    if (directionFilter !== "all" && j.direction !== directionFilter) {
      return false;
    }
    if (
      query.trim() &&
      !j.name.toLowerCase().includes(query.trim().toLowerCase())
    ) {
      return false;
    }
    return true;
  });

  const statusTabs: {
    id: TransferPhaseKey | "all";
    label: string;
    count: number;
  }[] = [
    { id: "all", label: t("全部"), count: mergedJobs.length },
    { id: "running", label: t("传输中"), count: countsByPhase.running },
    { id: "queued", label: t("排队"), count: countsByPhase.queued },
    { id: "completed", label: t("已完成"), count: countsByPhase.completed },
    { id: "failed", label: t("失败／跳过"), count: countsByPhase.failed },
    { id: "cancelled", label: t("已取消"), count: countsByPhase.cancelled },
  ];

  return (
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{
          width: 930,
          height: 610,
          display: "flex",
          flexDirection: "column",
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 10,
            padding: "14px 18px",
          }}
        >
          <div
            style={{
              width: 34,
              height: 34,
              borderRadius: 7,
              background: "var(--fs-selected)",
              display: "flex",
              alignItems: "center",
              justifyContent: "center",
              color: "var(--fs-accent)",
              flexShrink: 0,
            }}
          >
            <ArrowUpDown size={16} />
          </div>
          <div style={{ flex: 1 }}>
            <div style={{ fontSize: 20, fontWeight: 600 }}>
              {t("传输中心")}
            </div>
            <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("所有 SSH 连接的文件上传与下载")}
            </div>
          </div>
          <button type="button" className="fs-btn" onClick={onClose}>
            {t("common.close")}
          </button>
        </div>

        <TransferSummaryCard
          runningCount={runningJobs.length}
          queuedCount={queuedJobs.length}
          paused={paused}
          allRunningKnownTotal={allRunningKnownTotal}
          totalCopiedRunning={totalCopiedRunning}
          totalBytesRunning={totalBytesRunning}
          aggregateFraction={aggregateFraction}
          aggregateSpeed={aggregateSpeed}
          pendingCount={pendingCount}
          onTogglePause={() => {
            const next = !paused;
            sftpTransferQueue.setPaused(next);
            setPaused(next);
          }}
          onRequestCancelAll={() => setConfirmCancelAll(true)}
        />

        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 5,
            padding: "0 18px 8px",
          }}
        >
          {statusTabs.map((tab) => {
            const selected = section === tab.id;
            return (
              <button
                key={tab.id}
                type="button"
                onClick={() => setSection(tab.id)}
                style={{
                  height: 28,
                  padding: "0 8px",
                  borderRadius: 5,
                  border: "none",
                  background: selected ? "var(--fs-selected)" : "transparent",
                  color: selected ? "var(--fs-ink)" : "var(--fs-muted)",
                  fontSize: 11,
                  fontWeight: selected ? 600 : 500,
                  display: "inline-flex",
                  alignItems: "center",
                  gap: 5,
                  cursor: "pointer",
                }}
              >
                <span>{tab.label}</span>
                <span
                  className="fs-mono"
                  style={{
                    fontSize: 10,
                    padding: "1px 5px",
                    borderRadius: 99,
                    background: "var(--fs-hover)",
                  }}
                >
                  {tab.count}
                </span>
              </button>
            );
          })}
        </div>

        <div className="fs-rule" />

        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 8,
            padding: "10px 18px",
          }}
        >
          <WorkbenchDropdown
            value={profileFilter}
            choices={hostChoices}
            onChange={setProfileFilter}
            style={{ width: 152 }}
            ariaLabel={t("连接")}
          />
          <WorkbenchDropdown
            value={directionFilter}
            choices={directionChoices}
            onChange={setDirectionFilter}
            style={{ width: 110 }}
            ariaLabel={t("传输方向")}
          />
          <div className="fs-field-box" style={{ maxWidth: 290 }}>
            <Search size={13} color="var(--fs-accent)" />
            <input
              placeholder={t("搜索文件名")}
              value={query}
              onChange={(e) => setQuery(e.target.value)}
            />
          </div>
          <div style={{ flex: 1 }} />
          <button
            type="button"
            className="fs-btn compact"
            disabled={!hasTerminalHistory}
            onClick={() => setConfirmClear(true)}
          >
            {t("清除历史")}
          </button>
        </div>

        {feedback && (
          <div
            style={{
              padding: "0 18px 8px",
              fontSize: 11,
              color: "var(--fs-warning)",
            }}
          >
            {feedback}
          </div>
        )}

        <div
          style={{
            flex: 1,
            minHeight: 0,
            overflowY: "auto",
            background: "var(--fs-listing)",
            display: "flex",
            flexDirection: "column",
          }}
        >
          <TransferCenterRowList
            totalJobCount={mergedJobs.length}
            filtered={filtered}
            paused={paused}
            collapsed={collapsed}
            onToggleCollapse={(ph) =>
              setCollapsed((prev) => ({ ...prev, [ph]: !prev[ph] }))
            }
            onCancelRow={(job) => {
              void sftpTransferQueue.cancelJob(job);
              onCancelJob?.(job);
            }}
            onRetryRow={(job) => {
              if (onRetryJob) {
                onRetryJob(job);
              } else if (!sftpTransferQueue.retryJob(job)) {
                setFeedback(t("原 SSH 会话或路径信息缺失，请重新发起传输。"));
              } else {
                setFeedback(null);
              }
            }}
            onRevealRow={(job) => {
              if (!job.localPath) return;
              void Backend.revealPathInExplorer(job.localPath).catch((err) =>
                setFeedback(String(err))
              );
            }}
            onRemoveRow={(id) => {
              sftpTransferQueue.removeJob(id);
              onRemoveJob?.(id);
            }}
          />
        </div>

        <div className="fs-rule" />

        <div
          style={{
            height: 34,
            padding: "0 18px",
            display: "flex",
            alignItems: "center",
            fontSize: 11,
            color: "var(--fs-muted)",
          }}
        >
          {t("关闭面板不影响传输 · 记录仅保留在本次运行中")}
        </div>
      </div>

      {confirmCancelAll && (
        <WorkbenchConfirmAlert
          title={t("取消所有未完成的传输？")}
          message={t("将取消所有连接的进行中和排队任务。已完成的文件不会删除。")}
          confirmLabel={t("取消全部")}
          cancelLabel={t("保留任务")}
          danger
          onCancel={() => setConfirmCancelAll(false)}
          onConfirm={() => {
            setConfirmCancelAll(false);
            void sftpTransferQueue.cancelAll(mergedJobs);
            onCancelAll?.();
          }}
        />
      )}

      {confirmClear && (
        <WorkbenchConfirmAlert
          title={t("清除传输历史？")}
          message={t(
            "将移除已结束的记录及其保留的下载临时数据。已保存的文件和进行中的传输不受影响。"
          )}
          confirmLabel={t("清除历史")}
          cancelLabel={t("保留历史")}
          danger
          onCancel={() => setConfirmClear(false)}
          onConfirm={() => {
            setConfirmClear(false);
            sftpTransferQueue.clearHistory();
            onClearHistory();
          }}
        />
      )}
    </div>
  );
};
