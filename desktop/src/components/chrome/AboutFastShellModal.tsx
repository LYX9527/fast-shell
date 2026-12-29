import React, { useEffect } from "react";
import { ExternalLink, Mail } from "lucide-react";
import appIconUrl from "../../assets/app-icon.png";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import { VendorBrandIcon } from "../common/VendorBrandIcons";

/* ============================================================================
   1:1 ABOUT FASTSHELL DIALOG (WorkbenchChrome.swift)
   ============================================================================ */

export const AboutFastShellModal: React.FC<{ onClose: () => void }> = ({
  onClose,
}) => {
  const { t } = useI18n();

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        onClose();
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [onClose]);

  return (
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{
          width: 348,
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
          style={{ width: 56, height: 56, borderRadius: 12 }}
        />
        <div style={{ fontSize: 17, fontWeight: 600 }}>FastShell</div>
        <div className="fs-mono" style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {`${t("版本")} 1.1.0`}
        </div>
        <div
          style={{
            fontSize: 12.5,
            fontWeight: 500,
            color: "var(--fs-ink)",
            lineHeight: 1.4,
          }}
        >
          {t("一个不止 Shell 的 Shell 工具")}
        </div>
        <div style={{ fontSize: 11.5, color: "var(--fs-muted)", lineHeight: 1.45 }}>
          {t("终端 / SSH + 数据库 / 消息 + API 联调同窗工作台")}
        </div>
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "center",
            gap: 8,
            marginTop: 2,
          }}
        >
          <button
            type="button"
            className="fs-btn compact"
            onClick={() =>
              void Backend.openSystemTarget("https://github.com/LYX9527")
            }
          >
            <VendorBrandIcon brand="github" size={13} />
            <span>GitHub</span>
            <ExternalLink size={10} color="var(--fs-muted)" />
          </button>
          <button
            type="button"
            className="fs-btn compact"
            onClick={() =>
              void Backend.openSystemTarget("mailto:fp4u5h7k@gmail.com")
            }
          >
            <Mail size={12} color="var(--fs-accent)" />
            <span>fp4u5h7k@gmail.com</span>
          </button>
        </div>
        <button
          type="button"
          className="fs-btn fs-btn-primary"
          style={{ marginTop: 6, minWidth: 92 }}
          onClick={onClose}
        >
          {t("common.close")}
        </button>
      </div>
    </div>
  );
};
