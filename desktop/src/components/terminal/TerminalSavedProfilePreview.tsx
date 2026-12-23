import React from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { Copy, Eye, EyeOff } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionGroup, ConnectionProfile } from "../../types";
import {
  buildGroupChoices,
  defaultIconForProfile,
  ServerIconBadge,
} from "../WorkbenchChrome";

export const TerminalSavedProfilePreview: React.FC<{
  previewedProfile: ConnectionProfile;
  groups: ConnectionGroup[];
  hasSavedSecret: boolean;
  revealedSecret: string | null;
  onSetRevealedSecret: (val: string | null) => void;
  onClearSavedSecret: () => void;
  onConnectPreview: (profile: ConnectionProfile) => void;
  onEditProfile: (profile: ConnectionProfile) => void;
  onToast: (msg: string) => void;
}> = ({
  previewedProfile,
  groups,
  hasSavedSecret,
  revealedSecret,
  onSetRevealedSecret,
  onClearSavedSecret,
  onConnectPreview,
  onEditProfile,
  onToast,
}) => {
  const { t } = useI18n();

  const groupPathFor = (profile: ConnectionProfile): string => {
    if (profile.groupId) {
      const found = buildGroupChoices(groups).find(
        (g) => g.id === profile.groupId
      );
      if (found) return found.label;
    }
    return profile.group || t("wb.ungrouped");
  };

  const authTitleFor = (mode: string): string => {
    switch (mode) {
      case "privateKey":
        return t("私钥");
      case "keyboardInteractive":
        return t("键盘交互");
      case "agent":
        return "SSH Agent";
      default:
        return t("密码");
    }
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 9 }}>
      <div style={{ display: "flex", alignItems: "center", gap: 7 }}>
        <ServerIconBadge
          preset={
            previewedProfile.icon ||
            defaultIconForProfile(previewedProfile.kind)
          }
        />
        <span
          style={{
            fontSize: 15,
            fontWeight: 600,
            overflow: "hidden",
            textOverflow: "ellipsis",
            whiteSpace: "nowrap",
          }}
        >
          {previewedProfile.name}
        </span>
      </div>

      <div style={{ color: "var(--fs-muted)" }}>{t("已保存的连接配置")}</div>

      <div
        style={{
          display: "grid",
          gridTemplateColumns: "68px 1fr",
          gap: "6px 12px",
        }}
      >
        <span style={{ color: "var(--fs-muted)" }}>{t("分组")}</span>
        <span>{groupPathFor(previewedProfile)}</span>

        <span style={{ color: "var(--fs-muted)" }}>{t("主机")}</span>
        <span className="fs-mono">
          {previewedProfile.host || previewedProfile.filePath}
        </span>

        {previewedProfile.port > 0 && (
          <>
            <span style={{ color: "var(--fs-muted)" }}>{t("端口")}</span>
            <span className="fs-mono">{previewedProfile.port}</span>
          </>
        )}

        {previewedProfile.user && (
          <>
            <span style={{ color: "var(--fs-muted)" }}>{t("用户名")}</span>
            <span className="fs-mono">{previewedProfile.user}</span>
          </>
        )}

        {previewedProfile.kind === "ssh" && (
          <>
            <span style={{ color: "var(--fs-muted)" }}>{t("认证方式")}</span>
            <span>{authTitleFor(previewedProfile.authMode || "password")}</span>
          </>
        )}
      </div>

      {(previewedProfile.kind !== "ssh" ||
        (previewedProfile.authMode || "password") === "password") && (
        <div style={{ display: "flex", flexDirection: "column", gap: 5 }}>
          <span style={{ color: "var(--fs-muted)" }}>{t("密码")}</span>
          {hasSavedSecret ? (
            <div
              className="fs-mono"
              style={{
                height: 30,
                padding: "0 3px 0 8px",
                borderRadius: 5,
                background: "var(--fs-field)",
                border: "1px solid var(--fs-edge)",
                display: "flex",
                alignItems: "center",
                gap: 5,
              }}
            >
              <span
                style={{
                  flex: 1,
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                }}
              >
                {revealedSecret ?? "••••••••"}
              </span>
              <button
                type="button"
                className="fs-btn-icon sm"
                style={{ color: "var(--fs-accent)" }}
                title={revealedSecret ? t("隐藏密码") : t("显示密码")}
                onClick={async () => {
                  if (revealedSecret) onSetRevealedSecret(null);
                  else {
                    const sec = await Backend.getProfileSecret(
                      previewedProfile.id,
                      "password"
                    );
                    onSetRevealedSecret(sec);
                  }
                }}
              >
                {revealedSecret ? <EyeOff size={12} /> : <Eye size={12} />}
              </button>
              <button
                type="button"
                className="fs-btn-icon sm"
                style={{ color: "var(--fs-accent)" }}
                title={t("复制密码")}
                onClick={async () => {
                  const sec = await Backend.getProfileSecret(
                    previewedProfile.id,
                    "password"
                  );
                  if (sec) {
                    await writeText(sec);
                    onToast(t("已复制密码"));
                  }
                }}
              >
                <Copy size={12} />
              </button>
            </div>
          ) : (
            <span style={{ color: "var(--fs-muted)" }}>{t("未保存")}</span>
          )}
        </div>
      )}

      <div style={{ display: "flex", gap: 6, paddingTop: 2 }}>
        <button
          type="button"
          className="fs-btn fs-btn-primary"
          onClick={() => onConnectPreview(previewedProfile)}
        >
          {t("common.connect")}
        </button>
        <button
          type="button"
          className="fs-btn"
          onClick={() => onEditProfile(previewedProfile)}
        >
          {t("common.edit")}
        </button>
        {hasSavedSecret && (
          <button
            type="button"
            className="fs-btn"
            onClick={async () => {
              await Backend.saveProfile(previewedProfile, "");
              onClearSavedSecret();
              onToast(t("已移除已保存的密码"));
            }}
          >
            {t("移除密码")}
          </button>
        )}
      </div>
    </div>
  );
};
