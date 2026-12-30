import React, { useCallback, useEffect, useState } from "react";
import { save as saveFileDialog } from "@tauri-apps/plugin-dialog";
import { Download, FolderOpen, RefreshCw, Trash2 } from "lucide-react";
import { Backend, isTauriRuntime } from "../../../api";
import { useI18n } from "../../../i18n";
import type {
  DiagnosticsEntry,
  DiagnosticsStatusInfo,
  WorkbenchSettings,
} from "../../../types";
import { WorkbenchConfirmAlert, WorkbenchSwitch } from "../WorkbenchControls";
import { RELEASE_HISTORY_META } from "./preferencesData";

export { SoftwareUpdateSettingsSection } from "./SoftwareUpdateSection";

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
            {t(
              "暂无诊断日志记录。开启开关后执行连接或操作即可在此实时查看最近 80 条 JSONL 记录。"
            )}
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
          message={t(
            "此操作无法撤销，不会更改诊断记录开关，也不会影响命令审计。"
          )}
          confirmLabel={t("清空日志")}
          danger
          onCancel={() => setConfirmClear(false)}
          onConfirm={() => void handleClear()}
        />
      )}
    </div>
  );
};
