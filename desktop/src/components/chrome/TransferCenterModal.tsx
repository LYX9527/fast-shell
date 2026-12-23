import React, { useMemo, useState } from "react";
import {
  AlertCircle,
  ArrowUpDown,
  CheckCircle2,
  ChevronDown,
  ChevronRight,
  Clock,
  Download,
  FileText,
  Inbox,
  Search,
  Server,
  Upload,
  XCircle,
} from "lucide-react";
import { useI18n } from "../../i18n";
import type { TransferJobItem } from "../../types";
import {
  type DropdownChoice,
  WorkbenchConfirmAlert,
  WorkbenchDropdown,
} from "./WorkbenchControls";

/* ============================================================================
   1:1 TRANSFER CENTER (TransferCenter.swift:61-445)
   width: 930px, height: 610px, 3-col summary, 6 status tabs, 3 filters
   ============================================================================ */

type TransferPhaseKey =
  | "running"
  | "queued"
  | "completed"
  | "failed"
  | "cancelled";

export const TransferCenterModal: React.FC<{
  jobs: TransferJobItem[];
  onClearHistory: () => void;
  onCancelAll?: () => void;
  onRemoveJob?: (id: string) => void;
  onClose: () => void;
}> = ({ jobs, onClearHistory, onCancelAll, onRemoveJob, onClose }) => {
  const { t } = useI18n();
  const [section, setSection] = useState<TransferPhaseKey | "all">("all");
  const [profileFilter, setProfileFilter] = useState<string>("all");
  const [directionFilter, setDirectionFilter] = useState<string>("all");
  const [query, setQuery] = useState("");
  const [paused, setPaused] = useState(false);
  const [collapsed, setCollapsed] = useState<Record<string, boolean>>({});
  const [confirmCancelAll, setConfirmCancelAll] = useState(false);
  const [confirmClear, setConfirmClear] = useState(false);

  const hostChoices = useMemo<DropdownChoice<string>[]>(() => {
    const seen = new Map<string, string>();
    for (const j of jobs) {
      if (j.profileId && j.hostName) seen.set(j.profileId, j.hostName);
    }
    return [
      { value: "all", label: t("所有连接") },
      ...Array.from(seen.entries()).map(([id, name]) => ({
        value: id,
        label: name,
      })),
    ];
  }, [jobs, t]);

  const directionChoices = useMemo<DropdownChoice<string>[]>(
    () => [
      { value: "all", label: t("所有方向") },
      { value: "upload", label: t("上传") },
      { value: "download", label: t("下载") },
    ],
    [t]
  );

  const runningJobs = jobs.filter((j) => j.state === "running");
  const queuedJobs = jobs.filter((j) => j.state === "queued");
  const pendingCount = runningJobs.length + queuedJobs.length;
  const hasTerminalHistory = jobs.some(
    (j) =>
      j.state === "completed" ||
      j.state === "failed" ||
      j.state === "cancelled"
  );

  const countsByPhase: Record<TransferPhaseKey, number> = {
    running: runningJobs.length,
    queued: queuedJobs.length,
    completed: jobs.filter((j) => j.state === "completed").length,
    failed: jobs.filter((j) => j.state === "failed").length,
    cancelled: jobs.filter((j) => j.state === "cancelled").length,
  };

  const filtered = jobs.filter((j) => {
    if (section !== "all" && j.state !== section) return false;
    if (profileFilter !== "all" && j.profileId !== profileFilter) return false;
    if (directionFilter !== "all" && j.direction !== directionFilter)
      return false;
    if (
      query.trim() &&
      !j.name.toLowerCase().includes(query.trim().toLowerCase())
    ) {
      return false;
    }
    return true;
  });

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

  const formatBytes = (n?: number) => {
    if (!n || n <= 0) return "";
    if (n >= 1024 * 1024) return `${(n / (1024 * 1024)).toFixed(1)} MB`;
    if (n >= 1024) return `${(n / 1024).toFixed(1)} KB`;
    return `${n} B`;
  };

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
        {/* Heading */}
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

        {/* 3-Column Summary Card */}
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
            <div style={{ width: 197, flexShrink: 0 }}>
              <div
                style={{
                  fontSize: 13,
                  fontWeight: 600,
                  fontVariantNumeric: "tabular-nums",
                }}
              >
                {`${runningJobs.length} ${t("项传输中")} · ${queuedJobs.length} ${t(
                  "项排队"
                )}`}
              </div>
              <div
                style={{
                  fontSize: 11,
                  color: "var(--fs-muted)",
                  marginTop: 3,
                }}
              >
                {runningJobs.length === 0
                  ? paused
                    ? t("排队已暂停，当前没有运行的任务")
                    : t("没有正在传输的任务")
                  : t("正在传输文件…")}
              </div>
            </div>

            <div
              style={{
                flex: 1,
                display: "flex",
                flexDirection: "column",
                gap: 6,
              }}
            >
              <div
                style={{
                  display: "flex",
                  justifyContent: "space-between",
                  fontSize: 11,
                  fontWeight: 500,
                  fontVariantNumeric: "tabular-nums",
                }}
              >
                <span>{runningJobs.length > 0 ? "50%" : "—"}</span>
                <span>—</span>
              </div>
              <div className="fs-transfer-meter">
                <div
                  className="fs-transfer-meter-fill"
                  style={{ width: runningJobs.length > 0 ? "50%" : "0%" }}
                />
              </div>
            </div>

            <div style={{ display: "flex", gap: 7, flexShrink: 0 }}>
              <button
                type="button"
                className="fs-btn compact"
                onClick={() => setPaused((v) => !v)}
              >
                {paused ? t("继续排队") : t("暂停排队")}
              </button>
              <button
                type="button"
                className="fs-btn compact"
                disabled={pendingCount === 0}
                onClick={() => setConfirmCancelAll(true)}
              >
                {t("取消全部")}
              </button>
            </div>
          </div>
        </div>

        {/* 6 Status Filter Tabs with Count Pills */}
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 5,
            padding: "0 18px 8px",
          }}
        >
          {(
            [
              { id: "all", label: t("全部"), count: jobs.length },
              ...phaseOrder.map((p) => ({
                id: p.id,
                label: p.title,
                count: countsByPhase[p.id],
              })),
            ] as { id: TransferPhaseKey | "all"; label: string; count: number }[]
          ).map((tab) => {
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

        {/* Filter Bar */}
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

        {/* Listing Area */}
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
          {filtered.length === 0 ? (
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
              {jobs.length === 0 ? (
                <Inbox size={24} strokeWidth={1.5} color="var(--fs-accent)" />
              ) : (
                <Search size={22} strokeWidth={1.5} color="var(--fs-accent)" />
              )}
              <div style={{ fontSize: 14, fontWeight: 600 }}>
                {jobs.length === 0
                  ? t("还没有传输任务")
                  : t("没有匹配的任务")}
              </div>
              <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {jobs.length === 0
                  ? t("在 SFTP 选择文件上传或下载，即可在这里查看。")
                  : t("试试调整筛选条件或更换文件名关键词。")}
              </div>
            </div>
          ) : (
            <div style={{ padding: "0 18px 9px" }}>
              {phaseOrder.map((ph) => {
                const items = filtered.filter((j) => j.state === ph.id);
                if (items.length === 0) return null;
                const isCol = Boolean(collapsed[ph.id]);
                return (
                  <React.Fragment key={ph.id}>
                    <button
                      type="button"
                      onClick={() =>
                        setCollapsed((prev) => ({
                          ...prev,
                          [ph.id]: !prev[ph.id],
                        }))
                      }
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
                      <span style={{ fontSize: 12, fontWeight: 600 }}>
                        {ph.title}
                      </span>
                      <span
                        className="fs-mono"
                        style={{ fontSize: 11, color: "var(--fs-muted)" }}
                      >
                        {items.length}
                      </span>
                    </button>

                    {!isCol &&
                      items.map((job) => (
                        <div
                          key={job.id}
                          style={{
                            minHeight: 48,
                            padding: "6px",
                            borderBottom: "1px solid var(--fs-track)",
                            display: "flex",
                            alignItems: "center",
                            gap: 11,
                          }}
                        >
                          {/* File Identity */}
                          <div
                            style={{
                              flex: 1,
                              minWidth: 155,
                              display: "flex",
                              alignItems: "center",
                              gap: 8,
                            }}
                          >
                            <FileText size={14} color="var(--fs-accent)" />
                            <div style={{ minWidth: 0, flex: 1 }}>
                              <div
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

                          {/* Direction */}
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
                              {job.direction === "upload"
                                ? t("上传")
                                : t("下载")}
                            </span>
                          </div>

                          {/* Details */}
                          <div style={{ width: 184 }}>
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
                              <span>
                                {job.state === "completed"
                                  ? t("已完成")
                                  : job.state === "failed"
                                  ? t("失败")
                                  : job.state === "cancelled"
                                  ? t("已取消")
                                  : job.state === "queued"
                                  ? t("等待传输")
                                  : t("正在传输…")}
                              </span>
                            </div>
                            {(job.error || job.sizeBytes) && (
                              <div
                                style={{
                                  fontSize: 10,
                                  color: "var(--fs-muted)",
                                  overflow: "hidden",
                                  textOverflow: "ellipsis",
                                  whiteSpace: "nowrap",
                                }}
                              >
                                {job.error || formatBytes(job.sizeBytes)}
                              </div>
                            )}
                          </div>

                          {/* Timing */}
                          <div
                            className="fs-mono"
                            style={{
                              width: 88,
                              fontSize: 11,
                              color: "var(--fs-muted)",
                            }}
                          >
                            {job.state === "completed" ? t("已完成") : ""}
                          </div>

                          {/* Row Actions */}
                          <div
                            style={{
                              width: 145,
                              display: "flex",
                              justifyContent: "flex-end",
                              gap: 5,
                            }}
                          >
                            {onRemoveJob && (
                              <button
                                type="button"
                                className="fs-btn compact"
                                onClick={() => onRemoveJob(job.id)}
                              >
                                {t("移除")}
                              </button>
                            )}
                          </div>
                        </div>
                      ))}
                  </React.Fragment>
                );
              })}
            </div>
          )}
        </div>

        <div className="fs-rule" />

        {/* Footer */}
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
            onClearHistory();
          }}
        />
      )}
    </div>
  );
};
