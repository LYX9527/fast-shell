import React from "react";
import {
  AlertCircle,
  ArrowUpDown,
  CheckCircle2,
  ChevronDown,
  ChevronRight,
  Clock,
  Download,
  FileText,
  Folder,
  FolderOpen,
  Inbox,
  PauseCircle,
  RotateCcw,
  Search,
  Server,
  Upload,
  XCircle,
} from "lucide-react";
import { useI18n } from "../../i18n";
import type { TransferJobItem } from "../../types";
import { formatBytesHuman, formatRateHuman } from "./sftpTransferQueue";

export type TransferPhaseKey =
  | "running"
  | "queued"
  | "completed"
  | "failed"
  | "cancelled";

export function normalizeTransferPhase(
  state: TransferJobItem["state"]
): TransferPhaseKey {
  return state === "skipped" ? "failed" : state;
}

export const TransferSummaryCard: React.FC<{
  runningCount: number;
  queuedCount: number;
  paused: boolean;
  allRunningKnownTotal: boolean;
  totalCopiedRunning: number;
  totalBytesRunning: number;
  aggregateFraction: number | null;
  aggregateSpeed: number;
  pendingCount: number;
  onTogglePause: () => void;
  onRequestCancelAll: () => void;
}> = ({
  runningCount,
  queuedCount,
  paused,
  allRunningKnownTotal,
  totalCopiedRunning,
  totalBytesRunning,
  aggregateFraction,
  aggregateSpeed,
  pendingCount,
  onTogglePause,
  onRequestCancelAll,
}) => {
  const { t, lang } = useI18n();
  return (
    <div style={{ padding: "0 18px 14px" }}>
      <div
        style={{
          padding: 12,
          borderRadius: 7,
          background: "var(--fs-listing)",
          border: "1px solid var(--fs-track)",
          display: "flex",
          alignItems: "center",
          gap: 18,
        }}
      >
        <div style={{ width: 215, flexShrink: 0 }}>
          <div
            style={{
              fontSize: 13,
              fontWeight: 600,
              fontVariantNumeric: "tabular-nums",
            }}
          >
            {`${runningCount} ${t("项传输中")} · ${queuedCount} ${t("项排队")}`}
          </div>
          <div
            className="fs-mono"
            style={{ fontSize: 11, color: "var(--fs-muted)", marginTop: 3 }}
          >
            {runningCount === 0
              ? paused
                ? t("队列已暂停，当前没有运行的任务")
                : t("没有正在传输的任务")
              : allRunningKnownTotal
              ? `${formatBytesHuman(totalCopiedRunning)} / ${formatBytesHuman(
                  totalBytesRunning
                )}`
              : totalCopiedRunning > 0
              ? `${t("已传输")} ${formatBytesHuman(totalCopiedRunning)}`
              : t("正在传输文件…")}
          </div>
        </div>

        <div
          style={{ flex: 1, display: "flex", flexDirection: "column", gap: 6 }}
        >
          <div
            className="fs-mono"
            style={{
              display: "flex",
              justifyContent: "space-between",
              fontSize: 11,
              fontWeight: 500,
            }}
          >
            <span>
              {aggregateFraction != null
                ? `${Math.round(aggregateFraction * 100)}%`
                : runningCount > 0
                ? t("传输中")
                : "—"}
            </span>
            <span>
              {aggregateSpeed > 0 ? formatRateHuman(aggregateSpeed) : "—"}
            </span>
          </div>
          <div className="fs-transfer-meter">
            <div
              className="fs-transfer-meter-fill"
              style={{
                width:
                  aggregateFraction != null
                    ? `${Math.round(aggregateFraction * 100)}%`
                    : runningCount > 0
                    ? "35%"
                    : "0%",
              }}
            />
          </div>
        </div>

        <div style={{ display: "flex", gap: 7, flexShrink: 0 }}>
          <button
            type="button"
            className="fs-btn compact"
            onClick={onTogglePause}
          >
            {paused ? t("继续队列") : t("暂停队列")}
          </button>
          <button
            type="button"
            className="fs-btn compact"
            disabled={pendingCount === 0}
            onClick={onRequestCancelAll}
          >
            {t("取消全部")}
          </button>
        </div>
      </div>
    </div>
  );
};

export const TransferCenterRowList: React.FC<{
  totalJobCount: number;
  filtered: TransferJobItem[];
  paused: boolean;
  collapsed: Record<string, boolean>;
  onToggleCollapse: (phase: TransferPhaseKey) => void;
  onCancelRow: (job: TransferJobItem) => void;
  onRetryRow: (job: TransferJobItem) => void;
  onRevealRow: (job: TransferJobItem) => void;
  onRemoveRow: (jobId: string) => void;
}> = ({
  totalJobCount,
  filtered,
  paused,
  collapsed,
  onToggleCollapse,
  onCancelRow,
  onRetryRow,
  onRevealRow,
  onRemoveRow,
}) => {
  const { t, lang } = useI18n();

  const phaseOrder: {
    id: TransferPhaseKey;
    title: string;
    icon: React.ReactNode;
  }[] = [
    {
      id: "running",
      title: t("传输中"),
      icon: <ArrowUpDown size={13} color="var(--fs-accent)" />,
    },
    {
      id: "queued",
      title: t("排队"),
      icon: <Clock size={13} color="var(--fs-muted)" />,
    },
    {
      id: "completed",
      title: t("已完成"),
      icon: <CheckCircle2 size={13} color="var(--fs-good)" />,
    },
    {
      id: "failed",
      title: t("失败／跳过"),
      icon: <AlertCircle size={13} color="var(--fs-warning)" />,
    },
    {
      id: "cancelled",
      title: t("已取消"),
      icon: <XCircle size={13} color="var(--fs-muted)" />,
    },
  ];

  const formatEtaText = (job: TransferJobItem): string | null => {
    if (
      job.state !== "running" ||
      !job.bytesPerSec ||
      job.bytesPerSec <= 0 ||
      !job.sizeBytes ||
      job.copiedBytes == null ||
      job.sizeBytes <= job.copiedBytes
    ) {
      return null;
    }
    const secs = Math.ceil((job.sizeBytes - job.copiedBytes) / job.bytesPerSec);
    if (!Number.isFinite(secs) || secs <= 0 || secs > 86400) return null;
    if (secs >= 60) {
      return `${t("剩余")} ${Math.floor(secs / 60)}m ${secs % 60}s`;
    }
    return `${t("剩余")} ${secs}s`;
  };

  if (filtered.length === 0) {
    return (
      <div
        style={{
          flex: 1,
          display: "flex",
          flexDirection: "column",
          alignItems: "center",
          justifyContent: "center",
          gap: 7,
        }}
      >
        {totalJobCount === 0 ? (
          <Inbox size={24} strokeWidth={1.5} color="var(--fs-accent)" />
        ) : (
          <Search size={22} strokeWidth={1.5} color="var(--fs-accent)" />
        )}
        <div style={{ fontSize: 14, fontWeight: 600 }}>
          {totalJobCount === 0 ? t("还没有传输任务") : t("没有匹配的任务")}
        </div>
        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {totalJobCount === 0
            ? t("在 SFTP 选择文件上传或下载，即可在这里查看。")
            : t("试试调整筛选条件或更换文件名关键词。")}
        </div>
      </div>
    );
  }

  return (
    <div style={{ padding: "0 18px 9px" }}>
      {phaseOrder.map((ph) => {
        const items = filtered.filter(
          (j) => normalizeTransferPhase(j.state) === ph.id
        );
        if (items.length === 0) return null;
        const isCol = Boolean(collapsed[ph.id]);
        return (
          <React.Fragment key={ph.id}>
            <button
              type="button"
              onClick={() => onToggleCollapse(ph.id)}
              style={{
                width: "100%",
                height: 32,
                padding: "0 6px",
                border: "none",
                background: "transparent",
                color: "var(--fs-ink)",
                display: "flex",
                alignItems: "center",
                gap: 8,
                cursor: "pointer",
              }}
            >
              {isCol ? (
                <ChevronRight size={11} color="var(--fs-muted)" />
              ) : (
                <ChevronDown size={11} color="var(--fs-muted)" />
              )}
              {ph.icon}
              <span style={{ fontSize: 12, fontWeight: 600 }}>{ph.title}</span>
              <span
                className="fs-mono"
                style={{ fontSize: 11, color: "var(--fs-muted)" }}
              >
                {items.length}
              </span>
            </button>

            {!isCol &&
              items.map((job) => {
                const pct =
                  job.sizeBytes && job.sizeBytes > 0 && job.copiedBytes != null
                    ? Math.min(
                        100,
                        Math.round((job.copiedBytes / job.sizeBytes) * 100)
                      )
                    : null;
                const eta = formatEtaText(job);
                const canRetry = Boolean(
                  (job.state === "failed" || job.state === "cancelled") &&
                    job.localPath &&
                    job.remotePath &&
                    job.sessionId != null
                );
                const canReveal = Boolean(
                  job.state === "completed" && job.localPath
                );

                return (
                  <div
                    key={job.id}
                    style={{
                      minHeight: 50,
                      padding: "6px",
                      borderBottom: "1px solid var(--fs-track)",
                      display: "flex",
                      alignItems: "center",
                      gap: 11,
                    }}
                  >
                    <div
                      style={{
                        flex: 1,
                        minWidth: 155,
                        display: "flex",
                        alignItems: "center",
                        gap: 8,
                      }}
                    >
                      {job.isDirectory ? (
                        <Folder size={14} color="var(--fs-accent)" />
                      ) : (
                        <FileText size={14} color="var(--fs-accent)" />
                      )}
                      <div style={{ minWidth: 0, flex: 1 }}>
                        <div
                          title={`${job.localPath} ⇄ ${job.remotePath}`}
                          style={{
                            fontSize: 12,
                            fontWeight: 500,
                            overflow: "hidden",
                            textOverflow: "ellipsis",
                            whiteSpace: "nowrap",
                          }}
                        >
                          {job.name}
                        </div>
                        <div
                          style={{
                            fontSize: 10,
                            color: "var(--fs-muted)",
                            display: "flex",
                            alignItems: "center",
                            gap: 4,
                          }}
                        >
                          <Server size={10} />
                          <span>{job.hostName}</span>
                        </div>
                      </div>
                    </div>

                    <div
                      style={{
                        width: 58,
                        fontSize: 11,
                        color: "var(--fs-muted)",
                        display: "flex",
                        alignItems: "center",
                        gap: 4,
                      }}
                    >
                      {job.direction === "upload" ? (
                        <Upload size={11} />
                      ) : (
                        <Download size={11} />
                      )}
                      <span>
                        {job.direction === "upload" ? t("上传") : t("下载")}
                      </span>
                    </div>

                    <div style={{ width: 196 }}>
                      {job.state === "running" ? (
                        <div
                          style={{
                            display: "flex",
                            flexDirection: "column",
                            gap: 4,
                          }}
                        >
                          <div
                            className="fs-mono"
                            style={{
                              display: "flex",
                              justifyContent: "space-between",
                              fontSize: 10.5,
                            }}
                          >
                            <span>
                              {job.sizeBytes && job.sizeBytes > 0
                                ? `${formatBytesHuman(
                                    job.copiedBytes || 0
                                  )} / ${formatBytesHuman(job.sizeBytes)}`
                                : job.copiedBytes
                                ? `${t("已传输")} ${formatBytesHuman(
                                    job.copiedBytes
                                  )}`
                                : t("正在传输…")}
                            </span>
                            {pct != null && <span>{pct}%</span>}
                          </div>
                          <div className="fs-transfer-meter">
                            <div
                              className="fs-transfer-meter-fill"
                              style={{ width: pct != null ? `${pct}%` : "40%" }}
                            />
                          </div>
                        </div>
                      ) : (
                        <>
                          <div
                            style={{
                              fontSize: 11,
                              display: "flex",
                              alignItems: "center",
                              gap: 5,
                              color:
                                job.state === "completed"
                                  ? "var(--fs-good)"
                                  : job.state === "failed"
                                  ? "var(--fs-error)"
                                  : "var(--fs-ink)",
                            }}
                          >
                            {job.state === "queued" && paused && (
                              <PauseCircle size={11} color="var(--fs-muted)" />
                            )}
                            <span>
                              {job.state === "completed"
                                ? t("已完成")
                                : job.state === "failed"
                                ? t("失败")
                                : job.state === "skipped"
                                ? t("已跳过")
                                : job.state === "cancelled"
                                ? t("已取消")
                                : paused
                                ? t("队列已暂停")
                                : t("等待传输")}
                            </span>
                          </div>
                          {(job.error || job.sizeBytes || job.copiedBytes) && (
                            <div
                              title={job.error}
                              style={{
                                fontSize: 10,
                                color: "var(--fs-muted)",
                                overflow: "hidden",
                                textOverflow: "ellipsis",
                                whiteSpace: "nowrap",
                              }}
                            >
                              {job.error ||
                                formatBytesHuman(
                                  job.sizeBytes || job.copiedBytes
                                )}
                            </div>
                          )}
                        </>
                      )}
                    </div>

                    <div
                      className="fs-mono"
                      style={{
                        width: 96,
                        fontSize: 10.5,
                        color: "var(--fs-muted)",
                        display: "flex",
                        flexDirection: "column",
                        gap: 2,
                      }}
                    >
                      {job.state === "running" ? (
                        <>
                          <span style={{ color: "var(--fs-ink)" }}>
                            {job.bytesPerSec && job.bytesPerSec > 0
                              ? formatRateHuman(job.bytesPerSec)
                              : "—"}
                          </span>
                          {eta && <span style={{ fontSize: 10 }}>{eta}</span>}
                        </>
                      ) : job.state === "completed" &&
                        job.completedAt &&
                        job.startedAt ? (
                        <span>
                          {`${t("用时")} ${Math.max(
                            1,
                            Math.round((job.completedAt - job.startedAt) / 1000)
                          )}s`}
                        </span>
                      ) : null}
                    </div>

                    <div
                      style={{
                        minWidth: 185,
                        display: "flex",
                        justifyContent: "flex-end",
                        gap: 5,
                      }}
                    >
                      {(job.state === "running" || job.state === "queued") && (
                        <button
                          type="button"
                          className="fs-btn compact"
                          onClick={() => onCancelRow(job)}
                        >
                          {t("common.cancel")}
                        </button>
                      )}
                      {canReveal && (
                        <button
                          type="button"
                          className="fs-btn compact"
                          title={job.localPath}
                          onClick={() => onRevealRow(job)}
                        >
                          <FolderOpen size={11} />
                          <span>{t("在资源管理器中显示")}</span>
                        </button>
                      )}
                      {canRetry && (
                        <button
                          type="button"
                          className="fs-btn compact"
                          onClick={() => onRetryRow(job)}
                        >
                          <RotateCcw size={11} />
                          <span>
                            {job.direction === "download" &&
                            !job.isDirectory &&
                            (job.copiedBytes ?? 0) > 0
                              ? lang === "en"
                                ? "Resume"
                                : "断点续传"
                              : t("重试")}
                          </span>
                        </button>
                      )}
                      {job.state !== "running" && job.state !== "queued" && (
                        <button
                          type="button"
                          className="fs-btn compact"
                          onClick={() => onRemoveRow(job.id)}
                        >
                          {t("移除")}
                        </button>
                      )}
                    </div>
                  </div>
                );
              })}
          </React.Fragment>
        );
      })}
    </div>
  );
};
