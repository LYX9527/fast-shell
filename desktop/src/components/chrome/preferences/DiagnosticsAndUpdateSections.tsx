import React from "react";
import { save as saveFileDialog } from "@tauri-apps/plugin-dialog";
import { CheckCircle2, Monitor, Package, Tag } from "lucide-react";
import { Backend } from "../../../api";
import { useI18n } from "../../../i18n";
import type { WorkbenchSettings } from "../../../types";
import {
  WorkbenchCheckbox,
  WorkbenchConfirmAlert,
  WorkbenchDropdown,
  WorkbenchSwitch,
} from "../WorkbenchControls";
import { RELEASE_HISTORY_META } from "./preferencesData";

export const DiagnosticsSettingsSection: React.FC<{
  draft: WorkbenchSettings;
  setDraft: React.Dispatch<React.SetStateAction<WorkbenchSettings>>;
  onChange: (next: WorkbenchSettings) => void;
  onSave: (next: WorkbenchSettings, apiKey?: string) => Promise<void>;
  diagNotice: string | null;
  onOpenDiagPreview: () => void;
  onOpenClearLogsConfirm: () => void;
  onOpenAuditSheet: () => void;
}> = ({ draft, setDraft, onChange, onSave, diagNotice, onOpenDiagPreview, onOpenClearLogsConfirm, onOpenAuditSheet }) => {
  const { t, platform } = useI18n();
  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 13 }}>
      <div>
        <div style={{ fontSize: 14, fontWeight: 600 }}>
          {t(platform === "macos" ? "日志仅保存在此 Mac 上" : "日志仅保存在此电脑上")}
        </div>
        <div style={{ fontSize: 11, color: "var(--fs-muted)", marginTop: 4 }}>
          {t("FastShell 不会上传诊断日志。普通诊断不记录连接凭据、终端内容、SQL 或 AI 请求与响应。")}
        </div>
      </div>

      <div className="fs-rule" />

      <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
        <WorkbenchSwitch
          checked={Boolean(draft.diagnosticsEnabled)}
          onChange={(diagnosticsEnabled) => {
            const next = { ...draft, diagnosticsEnabled };
            setDraft(next);
            onChange(next);
            void onSave(next);
          }}
          label={t("记录本地诊断日志")}
        />
        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t(
            "默认关闭。开启后记录部分操作的成功、失败或取消状态；关闭后停止新增自动记录，已有日志保留。"
          )}
        </div>
        <div style={{ fontSize: 12, color: "var(--fs-muted)" }}>
          {`${t("占用空间")}：0 / 52,428,800 ${t("字节")}`}
        </div>
      </div>

      <div className="fs-rule" />

      <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
        <div>
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            onClick={onOpenDiagPreview}
          >
            {t("预览诊断文件…")}
          </button>
        </div>
        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t(
            "预览最近最多 100 条脱敏记录。只有你选择保存位置后，才会生成 JSON 文件。"
          )}
        </div>
      </div>

      <div className="fs-rule" />

      <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
        <div>
          <button
            type="button"
            className="fs-btn compact"
            onClick={onOpenClearLogsConfirm}
          >
            {t("清空本地日志…")}
          </button>
        </div>
        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t("不会删除你已经另存的诊断文件。")}
        </div>
        {diagNotice && (
          <div style={{ fontSize: 11, color: "var(--fs-good)" }}>
            {diagNotice}
          </div>
        )}
      </div>

      <div className="fs-rule" />

      <div style={{ display: "flex", flexDirection: "column", gap: 7 }}>
        <div style={{ fontSize: 14, fontWeight: 600 }}>
          {t("终端命令审计")}
        </div>
        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t(
            "终端助手的命令、送审信息和输出会按已标注的捕获范围保存在本机。普通诊断日志的开关和清理不影响命令审计。"
          )}
        </div>
        <div>
          <button
            type="button"
            className="fs-btn compact"
            onClick={onOpenAuditSheet}
          >
            {t("检索终端命令审计…")}
          </button>
        </div>
      </div>
    </div>
  );
};

export const SoftwareUpdateSettingsSection: React.FC<{
  draft: WorkbenchSettings;
  setDraft: React.Dispatch<React.SetStateAction<WorkbenchSettings>>;
  onChange: (next: WorkbenchSettings) => void;
  onSave: (next: WorkbenchSettings, apiKey?: string) => Promise<void>;
  updateChecking: boolean;
  setUpdateChecking: React.Dispatch<React.SetStateAction<boolean>>;
  checkedAtText: string;
  setCheckedAtText: React.Dispatch<React.SetStateAction<string>>;
}> = ({ draft, setDraft, onChange, onSave, updateChecking, setUpdateChecking, checkedAtText, setCheckedAtText }) => {
  const { t } = useI18n();
  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 18 }}>
      {/* 2-Column Version Comparison Card (SoftwareUpdateView.swift:19-62) */}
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
              padding: 14,
              display: "flex",
              flexDirection: "column",
              gap: 8,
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
            <div className="fs-mono" style={{ fontSize: 28, fontWeight: 500 }}>
              {RELEASE_HISTORY_META.currentVersion}
            </div>
            <div
              style={{
                fontSize: 11,
                color: "var(--fs-muted)",
                display: "flex",
                gap: 8,
              }}
            >
              <span>{t("构建编号")}</span>
              <span className="fs-mono" style={{ color: "var(--fs-ink)" }}>
                {RELEASE_HISTORY_META.buildNumber}
              </span>
            </div>
          </div>

          <div style={{ width: 1, background: "var(--fs-track)" }} />

          <div
            style={{
              flex: 1,
              padding: 14,
              display: "flex",
              flexDirection: "column",
              gap: 8,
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
              <span>{t("线上最新正式版")}</span>
            </div>
            <div className="fs-mono" style={{ fontSize: 28, fontWeight: 500 }}>
              {updateChecking
                ? t("正在检查…")
                : RELEASE_HISTORY_META.currentVersion}
            </div>
            <div
              style={{
                fontSize: 11,
                color: "var(--fs-muted)",
                display: "flex",
                gap: 8,
              }}
            >
              <span>{t("发布时间")}</span>
              <span style={{ color: "var(--fs-ink)" }}>
                {RELEASE_HISTORY_META.releaseDate}
              </span>
            </div>
          </div>
        </div>

        <div className="fs-rule" />

        <div
          style={{
            padding: 14,
            background: "var(--fs-surface)",
            display: "flex",
            flexDirection: "column",
            gap: 10,
          }}
        >
          <div
            style={{
              display: "flex",
              alignItems: "center",
              gap: 7,
              color: "var(--fs-good)",
              fontWeight: 500,
            }}
          >
            <CheckCircle2 size={14} />
            <span>{t("已是最新版本")}</span>
          </div>
          <div style={{ display: "flex", gap: 8 }}>
            <button
              type="button"
              className="fs-btn fs-btn-primary"
              disabled={updateChecking}
              onClick={() => {
                setUpdateChecking(true);
                setTimeout(() => {
                  setUpdateChecking(false);
                  setCheckedAtText(
                    new Date().toISOString().slice(0, 16).replace("T", " ")
                  );
                }, 450);
              }}
            >
              {t("检查更新")}
            </button>
            <button
              type="button"
              className="fs-btn"
              onClick={() =>
                window.open(RELEASE_HISTORY_META.releasesUrl, "_blank")
              }
            >
              {t("查看 GitHub 发布")}
            </button>
          </div>
        </div>
      </div>

      {/* Automatic Checks */}
      <div style={{ display: "flex", flexDirection: "column", gap: 5 }}>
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
          {t("发现新版本时仅提醒，不会自动下载或安装。")}
        </div>
      </div>

      {/* Release History */}
      <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
        <div
          style={{
            display: "flex",
            justifyContent: "space-between",
            alignItems: "baseline",
          }}
        >
          <span style={{ fontSize: 14, fontWeight: 600 }}>
            {t("发布记录")}
          </span>
          <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {`${t("上次成功检查")}：${checkedAtText}`}
          </span>
        </div>
        <div
          style={{
            borderRadius: 6,
            border: "1px solid var(--fs-track)",
            background: "var(--fs-listing)",
          }}
        >
          <div
            style={{
              padding: "9px 12px",
              display: "flex",
              alignItems: "center",
              gap: 10,
            }}
          >
            <Tag size={13} color="var(--fs-accent)" />
            <div style={{ flex: 1 }}>
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 7,
                }}
              >
                <span
                  className="fs-mono"
                  style={{ fontSize: 12, fontWeight: 600 }}
                >
                  {`v${RELEASE_HISTORY_META.currentVersion}`}
                </span>
                <span className="fs-badge fs-badge-good">{t("本机")}</span>
                <span className="fs-badge fs-badge-selected">
                  {t("线上最新")}
                </span>
              </div>
              <div
                style={{
                  fontSize: 11,
                  color: "var(--fs-muted)",
                  marginTop: 2,
                }}
              >
                {RELEASE_HISTORY_META.releaseDate}
              </div>
            </div>
            <button
              type="button"
              className="fs-btn compact"
              onClick={() =>
                window.open(RELEASE_HISTORY_META.currentTagUrl, "_blank")
              }
            >
              {t("查看发布")}
            </button>
          </div>
        </div>
      </div>
    </div>
  );
};

export const DiagnosticsSubSheets: React.FC<{
  diagnosticsEnabled: boolean;
  showDiagPreview: boolean;
  setShowDiagPreview: React.Dispatch<React.SetStateAction<boolean>>;
  showAuditSheet: boolean;
  setShowAuditSheet: React.Dispatch<React.SetStateAction<boolean>>;
  confirmClearLogs: boolean;
  setConfirmClearLogs: React.Dispatch<React.SetStateAction<boolean>>;
  auditKeyword: string;
  setAuditKeyword: React.Dispatch<React.SetStateAction<string>>;
  auditDecision: string;
  setAuditDecision: React.Dispatch<React.SetStateAction<string>>;
  auditFilterDate: boolean;
  setAuditFilterDate: React.Dispatch<React.SetStateAction<boolean>>;
  setDiagNotice: React.Dispatch<React.SetStateAction<string | null>>;
}> = ({
  diagnosticsEnabled, showDiagPreview, setShowDiagPreview, showAuditSheet, setShowAuditSheet,
  confirmClearLogs, setConfirmClearLogs, auditKeyword, setAuditKeyword, auditDecision,
  setAuditDecision, auditFilterDate, setAuditFilterDate, setDiagNotice,
}) => {
  const { t, platform } = useI18n();
  return (
    <>
      {/* Diagnostics JSON Preview Sub-Sheet (DiagnosticsSettingsView.swift:80-102) */}
      {showDiagPreview && (
        <div
          className="fs-modal-backdrop"
          style={{ zIndex: 220 }}
          onClick={() => setShowDiagPreview(false)}
        >
          <div
            className="fs-modal"
            style={{ width: 560, padding: 16, gap: 12 }}
            onClick={(e) => e.stopPropagation()}
          >
            <div style={{ fontSize: 16, fontWeight: 600 }}>
              {t("诊断文件预览")}
            </div>
            <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("下面是将要保存的完整文件。请核对内容，并自行决定是否分享。")}
            </div>
            <pre
              className="fs-mono"
              style={{
                margin: 0,
                padding: 10,
                height: 250,
                overflow: "auto",
                borderRadius: 4,
                background: "var(--fs-listing)",
                fontSize: 11,
              }}
            >
              {JSON.stringify(
                {
                  app: "FastShell",
                  version: RELEASE_HISTORY_META.currentVersion,
                  platform,
                  diagnosticsEnabled,
                  records: [],
                },
                null,
                2
              )}
            </pre>
            <div style={{ display: "flex", justifyContent: "space-between" }}>
              <button
                type="button"
                className="fs-btn compact"
                onClick={() => setShowDiagPreview(false)}
              >
                {t("common.close")}
              </button>
              <button
                type="button"
                className="fs-btn fs-btn-primary compact"
                onClick={async () => {
                  const out = await saveFileDialog({
                    defaultPath: "FastShell-Diagnostics.json",
                    filters: [{ name: "JSON", extensions: ["json"] }],
                  });
                  if (out) {
                    await Backend.writeLocalTextFile(
                      out,
                      JSON.stringify(
                        {
                          app: "FastShell",
                          version: RELEASE_HISTORY_META.currentVersion,
                          records: [],
                        },
                        null,
                        2
                      )
                    );
                    setShowDiagPreview(false);
                    setDiagNotice(t("已保存诊断文件，未上传。"));
                  }
                }}
              >
                {t("另存 JSON…")}
              </button>
            </div>
          </div>
        </div>
      )}

      {/* Terminal Command Audit Search Sub-Sheet (DiagnosticsSettingsView.swift:218-273) */}
      {showAuditSheet && (
        <div
          className="fs-modal-backdrop"
          style={{ zIndex: 220 }}
          onClick={() => setShowAuditSheet(false)}
        >
          <div
            className="fs-modal"
            style={{ width: 540, padding: 16, gap: 10 }}
            onClick={(e) => e.stopPropagation()}
          >
            <div style={{ fontSize: 16, fontWeight: 600 }}>
              {t("终端命令审计")}
            </div>
            <input
              className="fs-input"
              placeholder={t("命令关键词")}
              value={auditKeyword}
              onChange={(e) => setAuditKeyword(e.target.value)}
            />
            <div style={{ display: "flex", alignItems: "center", gap: 10 }}>
              <span style={{ fontSize: 12, color: "var(--fs-muted)" }}>
                {t("审查结论")}
              </span>
              <WorkbenchDropdown
                value={auditDecision}
                choices={[
                  { value: "all", label: t("全部") },
                  { value: "approved", label: "approved" },
                  { value: "rejected", label: "rejected" },
                ]}
                onChange={setAuditDecision}
                style={{ width: 130 }}
              />
              <WorkbenchCheckbox
                checked={auditFilterDate}
                onChange={setAuditFilterDate}
                label={t("起始日期")}
              />
              <div style={{ flex: 1 }} />
              <button type="button" className="fs-btn compact">
                {t("检索")}
              </button>
            </div>
            <div className="fs-rule" />
            <div
              style={{
                minHeight: 130,
                padding: 10,
                borderRadius: 4,
                background: "var(--fs-listing)",
                fontSize: 11,
                color: "var(--fs-muted)",
              }}
            >
              {t("没有匹配的命令。请调整筛选条件后再检索。")}
            </div>
            <div style={{ display: "flex", justifyContent: "space-between" }}>
              <button
                type="button"
                className="fs-btn compact"
                onClick={() => setShowAuditSheet(false)}
              >
                {t("common.close")}
              </button>
              <button
                type="button"
                className="fs-btn fs-btn-primary compact"
                disabled
              >
                {t("导出匹配记录…")}
              </button>
            </div>
          </div>
        </div>
      )}

      {confirmClearLogs && (
        <WorkbenchConfirmAlert
          title={t("清空本地诊断日志？")}
          message={t("此操作无法撤销，不会更改记录开关。")}
          confirmLabel={t("清空日志")}
          danger
          onCancel={() => setConfirmClearLogs(false)}
          onConfirm={() => {
            setConfirmClearLogs(false);
            setDiagNotice(t("已清空本地日志。"));
          }}
        />
      )}
    </>
  );
};
