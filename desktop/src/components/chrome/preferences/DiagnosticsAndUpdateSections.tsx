import React, { useCallback, useEffect, useState } from "react";
import { save as saveFileDialog } from "@tauri-apps/plugin-dialog";
import {
  ArrowUpCircle,
  CheckCircle2,
  ChevronLeft,
  ChevronRight,
  Download,
  ExternalLink,
  FolderOpen,
  Monitor,
  Package,
  RefreshCw,
  Tag,
  Trash2,
} from "lucide-react";
import { Backend, isTauriRuntime } from "../../../api";
import { useI18n } from "../../../i18n";
import type {
  DiagnosticsEntry,
  DiagnosticsStatusInfo,
  SoftwareUpdateStatus,
  WorkbenchSettings,
} from "../../../types";
import { WorkbenchConfirmAlert, WorkbenchSwitch } from "../WorkbenchControls";
import { RELEASE_HISTORY_META } from "./preferencesData";

function formatDiagTime(ms: number): string {
  if (!ms) return "";
  const d = new Date(ms);
  return d.toISOString().replace("T", " ").slice(0, 19);
}

export const DiagnosticsSettingsSection: React.FC<{
  draft: WorkbenchSettings;
  setDraft: React.Dispatch<React.SetStateAction<WorkbenchSettings>>;
  onChange: (next: WorkbenchSettings) => void;
  onSave: (next: WorkbenchSettings, apiKey?: string) => Promise<void>;
  onJumpToAudit: () => void;
}> = ({ draft, setDraft, onChange, onSave, onJumpToAudit }) => {
  const { t, platform } = useI18n();
  const [status, setStatus] = useState<DiagnosticsStatusInfo>({
    usedBytes: 0,
    maxBytes: 50_000_000,
    fileCount: 0,
    dirPath: "",
  });
  const [entries, setEntries] = useState<DiagnosticsEntry[]>([]);
  const [loading, setLoading] = useState(false);
  const [confirmClear, setConfirmClear] = useState(false);
  const [notice, setNotice] = useState<{ ok: boolean; text: string } | null>(
    null
  );

  const refreshDiagnostics = useCallback(async () => {
    if (!isTauriRuntime()) return;
    setLoading(true);
    try {
      const [st, list] = await Promise.all([
        Backend.diagStatus(),
        Backend.diagPreview().catch(() => []),
      ]);
      setStatus(st);
      setEntries(list.slice(-80));
    } catch (e) {
      setNotice({ ok: false, text: String(e) });
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    void refreshDiagnostics();
  }, [refreshDiagnostics]);

  const handleToggleEnabled = async (diagnosticsEnabled: boolean) => {
    const next = { ...draft, diagnosticsEnabled };
    setDraft(next);
    onChange(next);
    await onSave(next);
    if (diagnosticsEnabled && isTauriRuntime()) {
      await Backend.diagRecord(
        "diagnostics",
        "info",
        "Local diagnostics ledger enabled"
      ).catch(() => {});
      void refreshDiagnostics();
    }
  };

  const handleExportJson = async () => {
    setNotice(null);
    try {
      const out = await saveFileDialog({
        defaultPath: "FastShell-Diagnostics.json",
        filters: [{ name: "JSON", extensions: ["json"] }],
      });
      if (!out || typeof out !== "string") return;
      await Backend.writeLocalTextFile(
        out,
        JSON.stringify(
          {
            app: "FastShell",
            version: RELEASE_HISTORY_META.currentVersion,
            platform,
            diagnosticsEnabled: Boolean(draft.diagnosticsEnabled),
            status,
            records: entries,
          },
          null,
          2
        )
      );
      setNotice({ ok: true, text: t("已导出脱敏诊断 JSON 文件。") });
    } catch (e) {
      setNotice({ ok: false, text: String(e) });
    }
  };

  const handleClear = async () => {
    setConfirmClear(false);
    setNotice(null);
    try {
      if (isTauriRuntime()) {
        const nextSt = await Backend.diagClear();
        setStatus(nextSt);
      }
      setEntries([]);
      setNotice({ ok: true, text: t("已清空本地诊断日志。") });
    } catch (e) {
      setNotice({ ok: false, text: String(e) });
    }
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 11 }}>
      <div>
        <div style={{ fontSize: 13, fontWeight: 600 }}>
          {t(
            platform === "macos"
              ? "日志仅保存在此 Mac 上 (Diagnostics-v1)"
              : "日志仅保存在此电脑上 (Diagnostics-v1)"
          )}
        </div>
        <div style={{ fontSize: 11, color: "var(--fs-muted)", marginTop: 3 }}>
          {t(
            "FastShell 不会上传诊断日志。普通诊断不记录连接凭据、终端内容、SQL 或 AI 请求与响应。"
          )}
        </div>
      </div>

      <div
        style={{
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
          gap: 10,
          flexWrap: "wrap",
        }}
      >
        <WorkbenchSwitch
          checked={Boolean(draft.diagnosticsEnabled)}
          onChange={(enabled) => void handleToggleEnabled(enabled)}
          label={t("记录本地诊断日志")}
        />
        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {`${t("占用空间")}：${status.usedBytes.toLocaleString()} / ${status.maxBytes.toLocaleString()} ${t(
            "字节"
          )} · ${status.fileCount} ${t("个分片")} · ${entries.length} ${t("条预览")}`}
        </div>
      </div>

      {/* Action Buttons */}
      <div style={{ display: "flex", alignItems: "center", gap: 7, flexWrap: "wrap" }}>
        <button
          type="button"
          className="fs-btn compact"
          disabled={loading}
          onClick={() => void refreshDiagnostics()}
        >
          <RefreshCw size={11} />
          <span>{t("刷新预览")}</span>
        </button>
        <button
          type="button"
          className="fs-btn compact"
          disabled={!status.dirPath}
          onClick={() => {
            if (status.dirPath) {
              void Backend.openSystemTarget(status.dirPath);
            }
          }}
        >
          <FolderOpen size={11} />
          <span>{t("打开日志目录")}</span>
        </button>
        <button
          type="button"
          className="fs-btn compact"
          onClick={() => void handleExportJson()}
        >
          <Download size={11} />
          <span>{t("另存 JSON…")}</span>
        </button>
        <button
          type="button"
          className="fs-btn fs-btn-danger compact"
          onClick={() => setConfirmClear(true)}
        >
          <Trash2 size={11} />
          <span>{t("清空诊断日志")}</span>
        </button>
        <div style={{ flex: 1 }} />
        <button
          type="button"
          className="fs-btn compact"
          onClick={onJumpToAudit}
        >
          <span>{t("检索终端命令审计…")}</span>
        </button>
      </div>

      {/* Live JSONL Tail Preview (up to 80 entries) */}
      <div
        className="fs-mono"
        style={{
          height: 195,
          overflowY: "auto",
          padding: 9,
          borderRadius: 6,
          background: "var(--fs-listing)",
          border: "1px solid var(--fs-track)",
          fontSize: 11,
          display: "flex",
          flexDirection: "column",
          gap: 4,
          userSelect: "text",
        }}
      >
        {entries.length === 0 ? (
          <div style={{ color: "var(--fs-muted)" }}>
            {t("暂无诊断日志记录。开启开关后执行连接或操作即可在此实时查看最近 80 条 JSONL 记录。")}
          </div>
        ) : (
          entries.map((ent, idx) => (
            <div
              key={`${ent.timestampMs}-${idx}`}
              style={{
                display: "flex",
                gap: 8,
                lineHeight: 1.4,
                wordBreak: "break-word",
              }}
            >
              <span style={{ color: "var(--fs-dim)", flexShrink: 0 }}>
                {formatDiagTime(ent.timestampMs)}
              </span>
              <span
                style={{
                  color:
                    ent.level === "error"
                      ? "var(--fs-error)"
                      : ent.level === "warn"
                      ? "var(--fs-warning)"
                      : "var(--fs-accent)",
                  flexShrink: 0,
                }}
              >
                [{ent.level.toUpperCase()}]
              </span>
              <span style={{ color: "var(--fs-info)", flexShrink: 0 }}>
                {ent.category}:
              </span>
              <span style={{ color: "var(--fs-ink)" }}>{ent.message}</span>
            </div>
          ))
        )}
      </div>

      {notice && (
        <div
          style={{
            fontSize: 11,
            color: notice.ok ? "var(--fs-good)" : "var(--fs-warning)",
          }}
        >
          {notice.text}
        </div>
      )}

      {confirmClear && (
        <WorkbenchConfirmAlert
          title={t("清空本地诊断日志？")}
          message={t("此操作无法撤销，不会更改诊断记录开关，也不会影响命令审计。")}
          confirmLabel={t("清空日志")}
          danger
          onCancel={() => setConfirmClear(false)}
          onConfirm={() => void handleClear()}
        />
      )}
    </div>
  );
};

export const SoftwareUpdateSettingsSection: React.FC<{
  draft: WorkbenchSettings;
  setDraft: React.Dispatch<React.SetStateAction<WorkbenchSettings>>;
  onChange: (next: WorkbenchSettings) => void;
  onSave: (next: WorkbenchSettings, apiKey?: string) => Promise<void>;
}> = ({ draft, setDraft, onChange, onSave }) => {
  const { t } = useI18n();
  const [status, setStatus] = useState<SoftwareUpdateStatus>({
    currentVersion: RELEASE_HISTORY_META.currentVersion,
    latestVersion: RELEASE_HISTORY_META.currentVersion,
    updateAvailable: false,
    page: 1,
    hasMore: false,
    releases: [],
  });
  const [checking, setChecking] = useState(false);
  const [checkedAt, setCheckedAt] = useState<string>("—");
  const [err, setErr] = useState<string | null>(null);
  const [expandedTag, setExpandedTag] = useState<string | null>(null);

  const checkUpdates = useCallback(async (page = 1) => {
    if (!isTauriRuntime()) return;
    setChecking(true);
    setErr(null);
    try {
      const res = await Backend.checkSoftwareUpdates(page);
      setStatus(res);
      setCheckedAt(new Date().toISOString().slice(0, 16).replace("T", " "));
      if (page === 1 && res.releases[0]) {
        setExpandedTag((prev) => prev ?? res.releases[0].tagName);
      }
    } catch (e) {
      setErr(String(e));
    } finally {
      setChecking(false);
    }
  }, []);

  useEffect(() => {
    if (draft.autoUpdateCheck !== false) {
      void checkUpdates(1);
    }
  }, []);

  const latestRelease = status.releases[0];
  const downloadUrl =
    latestRelease?.htmlUrl || RELEASE_HISTORY_META.releasesUrl;

  const openExternal = (url: string) => {
    if (isTauriRuntime()) {
      void Backend.openSystemTarget(url);
    } else {
      window.open(url, "_blank");
    }
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 15 }}>
      {/* Version Comparison Card */}
      <div
        style={{
          borderRadius: 8,
          border: "1px solid var(--fs-track)",
          background: "var(--fs-listing)",
          overflow: "hidden",
        }}
      >
        <div style={{ display: "flex" }}>
          <div
            style={{
              flex: 1,
              padding: 13,
              display: "flex",
              flexDirection: "column",
              gap: 6,
            }}
          >
            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 6,
                color: "var(--fs-muted)",
                fontWeight: 600,
              }}
            >
              <Monitor size={13} color="var(--fs-accent)" />
              <span>{t("本机运行版本")}</span>
            </div>
            <div className="fs-mono" style={{ fontSize: 24, fontWeight: 600 }}>
              v{status.currentVersion}
            </div>
          </div>

          <div style={{ width: 1, background: "var(--fs-track)" }} />

          <div
            style={{
              flex: 1,
              padding: 13,
              display: "flex",
              flexDirection: "column",
              gap: 6,
            }}
          >
            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 6,
                color: "var(--fs-muted)",
                fontWeight: 600,
              }}
            >
              <Package size={13} color="var(--fs-accent)" />
              <span>{t("线上最新版本")}</span>
            </div>
            <div className="fs-mono" style={{ fontSize: 24, fontWeight: 600 }}>
              {checking ? t("正在检查…") : `v${status.latestVersion}`}
            </div>
          </div>
        </div>

        <div className="fs-rule" />

        <div
          style={{
            padding: 12,
            background: "var(--fs-surface)",
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            gap: 10,
            flexWrap: "wrap",
          }}
        >
          <div
            style={{
              display: "flex",
              alignItems: "center",
              gap: 7,
              color: status.updateAvailable
                ? "var(--fs-accent)"
                : "var(--fs-good)",
              fontWeight: 600,
            }}
          >
            {status.updateAvailable ? (
              <>
                <ArrowUpCircle size={15} />
                <span>
                  {`${t("发现新版本")} v${status.latestVersion}`}
                </span>
              </>
            ) : (
              <>
                <CheckCircle2 size={15} />
                <span>{t("已是最新版本")}</span>
              </>
            )}
          </div>

          <div style={{ display: "flex", gap: 8 }}>
            <button
              type="button"
              className="fs-btn"
              disabled={checking}
              onClick={() => void checkUpdates(1)}
            >
              <RefreshCw size={12} />
              <span>{t("检查更新")}</span>
            </button>
            <button
              type="button"
              className={`fs-btn ${
                status.updateAvailable ? "fs-btn-primary" : ""
              }`}
              onClick={() => openExternal(downloadUrl)}
            >
              <ExternalLink size={12} />
              <span>
                {status.updateAvailable
                  ? t("前往下载")
                  : t("查看 GitHub 发布")}
              </span>
            </button>
          </div>
        </div>
      </div>

      {checking && <div className="fs-activity-line" />}
      {err && (
        <div style={{ fontSize: 11, color: "var(--fs-warning)" }}>{err}</div>
      )}

      {/* Auto Check Toggle */}
      <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
        <WorkbenchSwitch
          checked={Boolean(draft.autoUpdateCheck ?? true)}
          onChange={(autoUpdateCheck) => {
            const next = { ...draft, autoUpdateCheck };
            setDraft(next);
            onChange(next);
            void onSave(next);
          }}
          label={t("自动检查更新")}
        />
        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t("发现新版本时仅提醒，不会自动下载或覆盖安装。")}
        </div>
      </div>

      {/* Paginated Release Notes History */}
      <div style={{ display: "flex", flexDirection: "column", gap: 7 }}>
        <div
          style={{
            display: "flex",
            justifyContent: "space-between",
            alignItems: "center",
          }}
        >
          <span style={{ fontSize: 13, fontWeight: 600 }}>
            {t("发布记录")} ({t("第")} {status.page} {t("页")})
          </span>
          <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
            <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {`${t("上次检查")}：${checkedAt}`}
            </span>
            <button
              type="button"
              className="fs-btn-icon sm"
              disabled={checking || status.page <= 1}
              title={t("上一页")}
              onClick={() => void checkUpdates(Math.max(1, status.page - 1))}
            >
              <ChevronLeft size={13} />
            </button>
            <button
              type="button"
              className="fs-btn-icon sm"
              disabled={checking || !status.hasMore}
              title={t("下一页")}
              onClick={() => void checkUpdates(status.page + 1)}
            >
              <ChevronRight size={13} />
            </button>
          </div>
        </div>

        <div
          style={{
            display: "flex",
            flexDirection: "column",
            gap: 6,
          }}
        >
          {status.releases.length === 0 ? (
            <div
              style={{
                padding: 10,
                borderRadius: 6,
                border: "1px solid var(--fs-track)",
                background: "var(--fs-listing)",
                fontSize: 11,
                color: "var(--fs-muted)",
              }}
            >
              {t("点击「检查更新」从 GitHub Releases 获取版本与更新日志。")}
            </div>
          ) : (
            status.releases.map((rel) => {
              const isCurrent = rel.version === status.currentVersion;
              const isExpanded = expandedTag === rel.tagName;
              return (
                <div
                  key={rel.tagName}
                  style={{
                    borderRadius: 6,
                    border: "1px solid var(--fs-track)",
                    background: "var(--fs-listing)",
                    overflow: "hidden",
                  }}
                >
                  <div
                    style={{
                      padding: "8px 11px",
                      display: "flex",
                      alignItems: "center",
                      gap: 9,
                      cursor: "pointer",
                    }}
                    onClick={() =>
                      setExpandedTag(isExpanded ? null : rel.tagName)
                    }
                  >
                    <Tag size={12} color="var(--fs-accent)" />
                    <div style={{ flex: 1, minWidth: 0 }}>
                      <div
                        style={{
                          display: "flex",
                          alignItems: "center",
                          gap: 6,
                          flexWrap: "wrap",
                        }}
                      >
                        <span
                          className="fs-mono"
                          style={{ fontSize: 12, fontWeight: 600 }}
                        >
                          {rel.tagName || `v${rel.version}`}
                        </span>
                        {rel.name && rel.name !== rel.tagName && (
                          <span style={{ fontSize: 11.5 }}>{rel.name}</span>
                        )}
                        {isCurrent && (
                          <span className="fs-badge fs-badge-good">
                            {t("本机版本")}
                          </span>
                        )}
                        {rel.prerelease && (
                          <span className="fs-badge fs-badge-selected">
                            Pre-release
                          </span>
                        )}
                      </div>
                      {rel.publishedAt && (
                        <div
                          style={{
                            fontSize: 10.5,
                            color: "var(--fs-muted)",
                            marginTop: 2,
                          }}
                        >
                          {rel.publishedAt.slice(0, 10)}
                        </div>
                      )}
                    </div>
                    <button
                      type="button"
                      className="fs-btn compact"
                      onClick={(e) => {
                        e.stopPropagation();
                        openExternal(rel.htmlUrl);
                      }}
                    >
                      <ExternalLink size={11} />
                      <span>{t("前往下载")}</span>
                    </button>
                  </div>

                  {isExpanded && rel.body && (
                    <pre
                      style={{
                        margin: 0,
                        padding: "8px 12px 10px",
                        borderTop: "1px solid var(--fs-track)",
                        background: "var(--fs-surface)",
                        fontSize: 11,
                        whiteSpace: "pre-wrap",
                        wordBreak: "break-word",
                        maxHeight: 150,
                        overflowY: "auto",
                        userSelect: "text",
                        fontFamily: "inherit",
                      }}
                    >
                      {rel.body}
                    </pre>
                  )}
                </div>
              );
            })
          )}
        </div>
      </div>
    </div>
  );
};
