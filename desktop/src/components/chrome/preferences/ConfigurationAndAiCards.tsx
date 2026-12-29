import React, { useState } from "react";
import {
  CheckCircle2,
  ExternalLink,
  FileText,
  RefreshCw,
} from "lucide-react";
import { Backend, isTauriRuntime } from "../../../api";
import { useI18n } from "../../../i18n";
import type {
  SystemEnvironmentInfo,
  WorkbenchSettings,
} from "../../../types";
import { AiProviderBrandIcon } from "../../common/VendorBrandIcons";
import {
  AI_PROVIDERS,
  type AiProfilesStoreData,
  type AiServiceProfile,
} from "./preferencesData";

export const SavedAiProfileCards: React.FC<{
  store: AiProfilesStoreData;
  creating: boolean;
  inspectorOpen: boolean;
  selectedId: string | null;
  onSetDefault: (prof: AiServiceProfile) => void;
  onSelectForEdit: (prof: AiServiceProfile) => void;
  onCollapseInspector: () => void;
}> = ({
  store,
  creating,
  inspectorOpen,
  selectedId,
  onSetDefault,
  onSelectForEdit,
  onCollapseInspector,
}) => {
  const { t } = useI18n();
  const providerLabel = (pid: string) =>
    AI_PROVIDERS.find((p) => p.id === pid)?.name || pid;

  if (store.profiles.length === 0 && !creating) {
    return (
      <div
        style={{
          padding: 10,
          borderRadius: 5,
          background: "var(--fs-listing)",
          fontSize: 11,
          color: "var(--fs-muted)",
        }}
      >
        {t("没有已保存的服务。点击右上角「添加供应商」创建模型配置。")}
      </div>
    );
  }

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
      {store.profiles.map((prof) => {
        const isDefault = store.preferredId === prof.id;
        const isManaging = !creating && inspectorOpen && selectedId === prof.id;
        return (
          <div
            key={prof.id}
            style={{
              padding: 8,
              borderRadius: 5,
              background: isDefault
                ? "var(--fs-selected)"
                : "var(--fs-listing)",
              border: `1px solid ${
                isDefault ? "rgba(184, 167, 217, 0.55)" : "var(--fs-track)"
              }`,
              display: "flex",
              alignItems: "center",
              gap: 8,
            }}
          >
            <AiProviderBrandIcon
              provider={prof.provider}
              endpoint={prof.endpoint}
              size={26}
            />
            <div style={{ flex: 1, minWidth: 0 }}>
              <div style={{ fontSize: 12, fontWeight: 600 }}>{prof.name}</div>
              <div
                style={{
                  fontSize: 11,
                  color: "var(--fs-muted)",
                  display: "flex",
                  gap: 5,
                  overflow: "hidden",
                }}
              >
                <span>{providerLabel(prof.provider)}</span>
                <span>·</span>
                <span className="fs-mono">
                  {prof.model || t("未选择模型")}
                </span>
              </div>
            </div>
            {isDefault ? (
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
            ) : (
              <button
                type="button"
                className="fs-btn compact"
                onClick={() => onSetDefault(prof)}
              >
                {t("设为默认")}
              </button>
            )}
            <button
              type="button"
              className="fs-btn compact"
              onClick={() => {
                if (isManaging) onCollapseInspector();
                else onSelectForEdit(prof);
              }}
            >
              {isManaging ? t("收起") : t("配置")}
            </button>
          </div>
        );
      })}
    </div>
  );
};

export const ConfigurationSettingsSection: React.FC<{
  envInfo: SystemEnvironmentInfo | null;
  onReloadedSettings: (reloaded: WorkbenchSettings) => void;
  onSaveSettings: () => Promise<void>;
}> = ({ envInfo, onReloadedSettings, onSaveSettings }) => {
  const { t, platform } = useI18n();
  const [notice, setNotice] = useState<{ ok: boolean; text: string } | null>(
    null
  );

  const displayPath =
    envInfo?.settingsPath ||
    (platform === "macos"
      ? "~/Library/Application Support/com.fastshell.workbench/desktop_settings.json"
      : "%APPDATA%\\com.fastshell.workbench\\desktop_settings.json");

  const handleOpenJson = async () => {
    setNotice(null);
    try {
      await onSaveSettings();
      if (isTauriRuntime() && envInfo?.settingsPath) {
        await Backend.openSystemTarget(envInfo.settingsPath);
      }
    } catch (e) {
      setNotice({ ok: false, text: String(e) });
    }
  };

  const handleReloadJson = async () => {
    setNotice(null);
    try {
      if (!isTauriRuntime()) return;
      const reloaded = await Backend.reloadSettingsFromDisk();
      onReloadedSettings(reloaded);
      setNotice({ ok: true, text: t("已从磁盘重新载入 JSON 设置。") });
    } catch (e) {
      setNotice({ ok: false, text: String(e) });
    }
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 12 }}>
      <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
        <FileText size={14} color="var(--fs-accent)" />
        <span className="fs-mono">
          {displayPath.split(/[\\/]/).pop() || "desktop_settings.json"}
        </span>
        {envInfo && (
          <span className="fs-badge fs-badge-selected">
            {`${envInfo.settingsSizeBytes.toLocaleString()} ${t("字节")}`}
          </span>
        )}
      </div>
      <div
        className="fs-mono"
        style={{
          fontSize: 11,
          color: "var(--fs-muted)",
          wordBreak: "break-all",
          userSelect: "text",
        }}
      >
        {displayPath}
      </div>
      <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
        {t("可在偏好设置界面编辑，也可在外部文本编辑器中修改 JSON 后点击重新载入。")}
      </div>
      <div style={{ display: "flex", gap: 8 }}>
        <button
          type="button"
          className="fs-btn"
          onClick={() => void handleOpenJson()}
        >
          <ExternalLink size={12} />
          <span>{t("打开 JSON")}</span>
        </button>
        <button
          type="button"
          className="fs-btn"
          onClick={() => void handleReloadJson()}
        >
          <RefreshCw size={12} />
          <span>{t("重新载入 JSON")}</span>
        </button>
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
    </div>
  );
};
