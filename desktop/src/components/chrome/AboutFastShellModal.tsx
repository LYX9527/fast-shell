import React from "react";
import appIconUrl from "../../assets/app-icon.png";
import { useI18n } from "../../i18n";

/* ============================================================================
   ABOUT FASTSHELL DIALOG
   ============================================================================ */

export const AboutFastShellModal: React.FC<{ onClose: () => void }> = ({
  onClose,
}) => {
  const { t } = useI18n();
  return (
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{
          width: 340,
          padding: 20,
          background: "var(--fs-popup)",
          alignItems: "center",
          textAlign: "center",
          gap: 10,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <img
          src={appIconUrl}
          alt="FastShell"
          style={{ width: 54, height: 54, borderRadius: 12 }}
        />
        <div style={{ fontSize: 17, fontWeight: 600 }}>FastShell</div>
        <div className="fs-mono" style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {`${t("版本")} 0.10.15`}
        </div>
        <div style={{ fontSize: 12, color: "var(--fs-muted)", lineHeight: 1.45 }}>
          {t("终端 / SSH + 数据库 / 消息 + API 联调同窗工作台")}
        </div>
        <button
          type="button"
          className="fs-btn fs-btn-primary"
          style={{ marginTop: 4, minWidth: 88 }}
          onClick={onClose}
        >
          {t("common.close")}
        </button>
      </div>
    </div>
  );
};
