import React from "react";
import {
  Check,
  CheckCircle2,
  FileText,
  Link2,
  Lock,
  Plus,
  Sparkles,
} from "lucide-react";
import { useI18n } from "../../../i18n";
import type { WorkbenchSettings } from "../../../types";
import { WorkbenchDisclosure, WorkbenchSwitch } from "../WorkbenchControls";
import { AI_PROVIDERS } from "./preferencesData";

export const AiSettingsSection: React.FC<{
  draft: WorkbenchSettings;
  setDraft: React.Dispatch<React.SetStateAction<WorkbenchSettings>>;
  onChange: (next: WorkbenchSettings) => void;
  onSave: (next: WorkbenchSettings, apiKey?: string) => Promise<void>;
  aiProvider: string;
  setAiProvider: React.Dispatch<React.SetStateAction<string>>;
  aiServiceName: string;
  setAiServiceName: React.Dispatch<React.SetStateAction<string>>;
  aiKey: string;
  setAiKey: React.Dispatch<React.SetStateAction<string>>;
  creatingAi: boolean;
  setCreatingAi: React.Dispatch<React.SetStateAction<boolean>>;
  configuringAi: boolean;
  setConfiguringAi: React.Dispatch<React.SetStateAction<boolean>>;
  manualModelOpen: boolean;
  setManualModelOpen: React.Dispatch<React.SetStateAction<boolean>>;
  editAiDetailsOpen: boolean;
  setEditAiDetailsOpen: React.Dispatch<React.SetStateAction<boolean>>;
  aiFeedback: string | null;
  setAiFeedback: React.Dispatch<React.SetStateAction<string | null>>;
}> = ({
  draft,
  setDraft,
  onChange,
  onSave,
  aiProvider,
  setAiProvider,
  aiServiceName,
  setAiServiceName,
  aiKey,
  setAiKey,
  creatingAi,
  setCreatingAi,
  configuringAi,
  setConfiguringAi,
  manualModelOpen,
  setManualModelOpen,
  editAiDetailsOpen,
  setEditAiDetailsOpen,
  aiFeedback,
  setAiFeedback,
}) => {
  const { t } = useI18n();
  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 13 }}>
      <div
        style={{
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
        }}
      >
        <WorkbenchSwitch
          checked={Boolean(draft.aiEnabled)}
          onChange={(aiEnabled) => {
            const next = { ...draft, aiEnabled };
            setDraft(next);
            onChange(next);
            void onSave(next);
          }}
          label={t("启用 AI 功能")}
        />
        <button
          type="button"
          className="fs-btn compact"
          style={{
            background: "var(--fs-selected)",
            fontWeight: 600,
            height: 26,
          }}
          disabled={creatingAi}
          onClick={() => setCreatingAi(true)}
        >
          <Plus size={12} />
          <span>{t("添加供应商")}</span>
        </button>
      </div>

      <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
        {t("开关控制终端助手和 AI 草稿。新建服务、保存和设为默认都不会联网。")}
      </div>

      <div
        style={{
          fontSize: 11,
          color: draft.aiEnabled ? "var(--fs-good)" : "var(--fs-warning)",
        }}
      >
        {draft.aiEnabled
          ? `${t("生成配置已就绪")}：${aiServiceName} · ${
              draft.aiModel || "deepseek-chat"
            }。`
          : t("AI 尚未启用。请在「设置 → AI」打开开关。")}
      </div>

      <div className="fs-rule" />

      <div style={{ fontSize: 13, fontWeight: 600 }}>
        {t("已保存的模型服务")}
      </div>

      {/* Saved AI Service Card */}
      <div
        style={{
          padding: 8,
          borderRadius: 5,
          background: "var(--fs-selected)",
          border: "1px solid rgba(184, 167, 217, 0.55)",
          display: "flex",
          alignItems: "center",
          gap: 8,
        }}
      >
        <Sparkles size={16} color="var(--fs-accent)" />
        <div style={{ flex: 1, minWidth: 0 }}>
          <div style={{ fontSize: 12, fontWeight: 600 }}>{aiServiceName}</div>
          <div
            style={{
              fontSize: 11,
              color: "var(--fs-muted)",
              display: "flex",
              gap: 5,
            }}
          >
            <span>{aiServiceName}</span>
            <span>·</span>
            <span className="fs-mono">
              {draft.aiModel || t("未选择模型")}
            </span>
          </div>
        </div>
        <span
          style={{
            fontSize: 11,
            color: "var(--fs-accent)",
            display: "inline-flex",
            alignItems: "center",
            gap: 4,
          }}
        >
          <CheckCircle2 size={12} />
          {t("默认服务")}
        </span>
        <button
          type="button"
          className="fs-btn compact"
          onClick={() => setConfiguringAi((v) => !v)}
        >
          {configuringAi ? t("收起") : t("配置")}
        </button>
      </div>

      {(configuringAi || creatingAi) && (
        <div
          style={{
            padding: 10,
            borderRadius: 5,
            background: "var(--fs-listing)",
            display: "flex",
            flexDirection: "column",
            gap: 9,
          }}
        >
          <div
            style={{
              display: "flex",
              justifyContent: "space-between",
              alignItems: "center",
            }}
          >
            <span style={{ fontSize: 13, fontWeight: 600 }}>
              {creatingAi
                ? t("新建模型服务")
                : `${t("配置")}「${aiServiceName}」`}
            </span>
            {creatingAi && (
              <button
                type="button"
                className="fs-btn compact"
                onClick={() => setCreatingAi(false)}
              >
                {t("取消新建")}
              </button>
            )}
          </div>

          <div
            style={{
              display: "flex",
              justifyContent: "space-between",
              alignItems: "center",
            }}
          >
            <span style={{ fontWeight: 500 }}>{t("生成模型")}</span>
            <button
              type="button"
              className="fs-btn compact"
              onClick={() =>
                setAiFeedback(
                  `${t("已保存模型")}：${draft.aiModel || "gpt-4o-mini"}`
                )
              }
            >
              {t("获取模型")}
            </button>
          </div>

          <WorkbenchDisclosure
            open={manualModelOpen}
            onToggle={() => setManualModelOpen((v) => !v)}
            title={t("手动填写模型 ID")}
          >
            <div
              style={{
                display: "flex",
                gap: 6,
                paddingTop: 4,
              }}
            >
              <input
                className="fs-input fs-mono"
                placeholder={t("模型 ID（生成时必填）")}
                value={draft.aiModel}
                onChange={(e) =>
                  setDraft({ ...draft, aiModel: e.target.value })
                }
              />
              <button
                type="button"
                className="fs-btn compact"
                onClick={async () => {
                  onChange(draft);
                  await onSave(draft);
                  setAiFeedback(`${t("已保存模型")}：${draft.aiModel}`);
                }}
              >
                {t("保存手填模型")}
              </button>
            </div>
          </WorkbenchDisclosure>

          <WorkbenchDisclosure
            open={creatingAi || editAiDetailsOpen}
            onToggle={() => setEditAiDetailsOpen((v) => !v)}
            title={t("编辑服务配置")}
          >
            <div
              style={{
                display: "flex",
                flexDirection: "column",
                gap: 8,
                paddingTop: 4,
              }}
            >
              <input
                className="fs-input"
                placeholder={t("服务名称")}
                value={aiServiceName}
                onChange={(e) => setAiServiceName(e.target.value)}
              />

              <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {t("推荐服务")}
              </div>
              <div
                style={{
                  display: "grid",
                  gridTemplateColumns: "repeat(3, 1fr)",
                  gap: 5,
                }}
              >
                {AI_PROVIDERS.filter((p) => p.recommended).map((p) => (
                  <button
                    key={p.id}
                    type="button"
                    className="fs-btn compact"
                    style={{
                      justifyContent: "space-between",
                      background:
                        aiProvider === p.id
                          ? "var(--fs-selected)"
                          : "var(--fs-surface)",
                    }}
                    onClick={() => {
                      setAiProvider(p.id);
                      setAiServiceName(p.name);
                      setDraft({ ...draft, aiEndpoint: p.base });
                    }}
                  >
                    <span>{p.name}</span>
                    {aiProvider === p.id && <Check size={11} />}
                  </button>
                ))}
              </div>

              <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {t("其他服务")}
              </div>
              <div
                style={{
                  display: "grid",
                  gridTemplateColumns: "repeat(3, 1fr)",
                  gap: 5,
                }}
              >
                {AI_PROVIDERS.filter((p) => !p.recommended).map((p) => (
                  <button
                    key={p.id}
                    type="button"
                    className="fs-btn compact"
                    style={{
                      justifyContent: "space-between",
                      background:
                        aiProvider === p.id
                          ? "var(--fs-selected)"
                          : "var(--fs-surface)",
                    }}
                    onClick={() => {
                      setAiProvider(p.id);
                      setAiServiceName(p.name);
                      setDraft({ ...draft, aiEndpoint: p.base });
                    }}
                  >
                    <span>{t(p.name)}</span>
                    {aiProvider === p.id && <Check size={11} />}
                  </button>
                ))}
              </div>

              <div className="fs-field-box">
                <Link2 size={13} color="var(--fs-accent)" />
                <input
                  className="fs-mono"
                  placeholder="https://example.com/v1"
                  value={draft.aiEndpoint}
                  onChange={(e) =>
                    setDraft({ ...draft, aiEndpoint: e.target.value })
                  }
                />
              </div>

              <div className="fs-field-box">
                <Lock size={13} color="var(--fs-accent)" />
                <input
                  type="password"
                  placeholder={t("输入 API 密钥")}
                  value={aiKey}
                  onChange={(e) => setAiKey(e.target.value)}
                />
              </div>

              <div style={{ display: "flex", gap: 6 }}>
                <button
                  type="button"
                  className="fs-btn fs-btn-primary compact"
                  onClick={async () => {
                    onChange(draft);
                    await onSave(draft, aiKey || undefined);
                    setAiKey("");
                    setCreatingAi(false);
                    setAiFeedback(t("模型服务已保存，未发送请求。"));
                  }}
                >
                  {creatingAi ? t("创建服务") : t("保存服务")}
                </button>
              </div>
            </div>
          </WorkbenchDisclosure>

          {aiFeedback && (
            <div style={{ fontSize: 11, color: "var(--fs-good)" }}>
              {aiFeedback}
            </div>
          )}
        </div>
      )}
    </div>
  );
};

export const ConfigurationSettingsSection: React.FC<{
  settings: WorkbenchSettings;
  setDraft: React.Dispatch<React.SetStateAction<WorkbenchSettings>>;
  setScrollbackText: React.Dispatch<React.SetStateAction<string>>;
  onSaveSettings: () => Promise<void>;
}> = ({ settings, setDraft, setScrollbackText, onSaveSettings }) => {
  const { t, platform } = useI18n();
  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 12 }}>
      <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
        <FileText size={14} color="var(--fs-accent)" />
        <span className="fs-mono">workbench-settings.json</span>
      </div>
      <div
        className="fs-mono"
        style={{ fontSize: 11, color: "var(--fs-muted)" }}
      >
        {platform === "macos"
          ? "~/Library/Application Support/com.fastshell.workbench"
          : "%APPDATA%\\com.fastshell.workbench"}
      </div>
      <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
        {t("可在这里编辑，也可在文本编辑器中修改 JSON 后重新载入。")}
      </div>
      <div style={{ display: "flex", gap: 8 }}>
        <button
          type="button"
          className="fs-btn"
          onClick={() => void onSaveSettings()}
        >
          {t("打开 JSON")}
        </button>
        <button
          type="button"
          className="fs-btn"
          onClick={() => {
            setDraft({ ...settings });
            setScrollbackText(String(settings.terminalScrollback ?? 10000));
          }}
        >
          {t("重新载入 JSON")}
        </button>
      </div>
    </div>
  );
};
