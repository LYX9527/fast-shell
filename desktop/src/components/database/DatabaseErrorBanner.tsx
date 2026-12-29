import React from "react";
import { AlertTriangle, Copy, X, Zap } from "lucide-react";
import { useI18n } from "../../i18n";

export const DB_DISCONNECTED_PREFIX = "[DB_DISCONNECTED] ";

export function parseDatabaseError(raw: unknown): {
  message: string;
  disconnected: boolean;
} {
  let text = String(raw ?? "").trim();
  if (text.startsWith("Error: ")) {
    text = text.slice(7).trim();
  }
  let disconnected = false;
  if (text.startsWith(DB_DISCONNECTED_PREFIX)) {
    disconnected = true;
    text = text.slice(DB_DISCONNECTED_PREFIX.length).trim();
  } else {
    const lower = text.toLowerCase();
    if (
      lower.includes("database session is not connected") ||
      lower.includes("database connection lost") ||
      lower.includes("database session was closed") ||
      lower.includes("sql plugin process exited") ||
      lower.includes("failed to write to sql plugin")
    ) {
      disconnected = true;
    }
  }
  return {
    message: text || "Database operation failed",
    disconnected,
  };
}

export const DatabaseErrorBanner: React.FC<{
  message: string | null;
  host?: string;
  port?: number;
  onDismiss: () => void;
  onStatusMessage?: (msg: string) => void;
}> = ({ message, host, port, onDismiss, onStatusMessage }) => {
  const { t } = useI18n();
  if (!message) return null;
  const trimmedHost = (host || "").trim();

  return (
    <div
      style={{
        display: "flex",
        alignItems: "center",
        gap: 8,
        padding: "7px 10px",
        background: "rgba(235, 87, 87, 0.14)",
        borderBottom: "1px solid rgba(235, 87, 87, 0.36)",
        color: "var(--fs-ink)",
        fontSize: 12,
        flexShrink: 0,
      }}
    >
      <AlertTriangle
        size={14}
        color="var(--fs-error)"
        style={{ flexShrink: 0 }}
      />
      <div
        style={{
          flex: 1,
          minWidth: 0,
          lineHeight: 1.4,
          wordBreak: "break-word",
          userSelect: "text",
          WebkitUserSelect: "text",
        }}
      >
        {message}
      </div>
      {trimmedHost && (
        <button
          type="button"
          className="fs-btn compact"
          style={{ height: 22, flexShrink: 0 }}
          onClick={() => {
            window.dispatchEvent(
              new CustomEvent("fastshell:open-netdiag", {
                detail: {
                  host: trimmedHost,
                  port: port && port > 0 ? port : undefined,
                  mode: "tcpMatrix",
                },
              })
            );
          }}
        >
          <Zap size={11} color="var(--fs-warning)" />
          <span>{t("网络诊断")}</span>
        </button>
      )}
      <button
        type="button"
        className="fs-btn compact"
        style={{ height: 22, flexShrink: 0 }}
        onClick={async () => {
          await navigator.clipboard.writeText(message).catch(() => {});
          onStatusMessage?.(t("common.copied"));
        }}
      >
        <Copy size={11} />
        <span>{t("common.copy")}</span>
      </button>
      <button
        type="button"
        className="fs-btn-icon sm"
        title={t("common.close")}
        onClick={onDismiss}
      >
        <X size={13} />
      </button>
    </div>
  );
};
