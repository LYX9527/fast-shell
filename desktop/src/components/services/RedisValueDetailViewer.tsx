import React, { useMemo, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { Copy } from "lucide-react";
import { useI18n } from "../../i18n";
import {
  formatJsonLossless,
  SyntaxCodeEditor,
  WorkbenchSegmented,
} from "../WorkbenchChrome";
import { bytesToBase64, bytesToHex } from "./ServicePageHeader";

export type RedisValueViewFormat = "UTF-8" | "JSON" | "Hex" | "Base64";

export const RedisValueDetailViewer: React.FC<{
  title: string;
  rawValue: string;
  keyType: string;
  onStatusMessage: (msg: string) => void;
}> = ({ title, rawValue, keyType, onStatusMessage }) => {
  const { t } = useI18n();
  const [viewerFormat, setViewerFormat] =
    useState<RedisValueViewFormat>("UTF-8");

  const viewerFormatted = useMemo(() => {
    const bytes = new TextEncoder().encode(rawValue);
    const jsonRes = formatJsonLossless(rawValue);
    if (viewerFormat === "JSON") {
      return {
        text: jsonRes.ok ? jsonRes.formatted : rawValue,
        isJson: jsonRes.ok,
        jsonError: jsonRes.ok ? null : jsonRes.error,
        byteLen: bytes.length,
      };
    }
    if (viewerFormat === "Hex") {
      return {
        text: bytesToHex(bytes, true),
        isJson: false,
        jsonError: null,
        byteLen: bytes.length,
      };
    }
    if (viewerFormat === "Base64") {
      return {
        text: bytesToBase64(bytes),
        isJson: false,
        jsonError: null,
        byteLen: bytes.length,
      };
    }
    return {
      text: rawValue,
      isJson: jsonRes.ok && keyType === "stream",
      jsonError: null,
      byteLen: bytes.length,
    };
  }, [rawValue, viewerFormat, keyType]);

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        gap: 6,
        paddingTop: 4,
      }}
    >
      <div
        style={{
          display: "flex",
          alignItems: "center",
          gap: 8,
          flexWrap: "wrap",
        }}
      >
        <strong style={{ fontSize: 11.5 }}>{title}</strong>
        <span
          className="fs-mono"
          style={{ fontSize: 11, color: "var(--fs-muted)" }}
        >
          {viewerFormatted.byteLen} {t("字节")}
        </span>
        <div style={{ flex: 1 }} />
        <div style={{ width: 224 }}>
          <WorkbenchSegmented
            value={viewerFormat}
            onChange={setViewerFormat}
            items={[
              { value: "UTF-8", label: "UTF-8" },
              { value: "JSON", label: "JSON" },
              { value: "Hex", label: "Hex" },
              { value: "Base64", label: "Base64" },
            ]}
          />
        </div>
        <button
          type="button"
          className="fs-btn compact"
          onClick={async () => {
            await writeText(viewerFormatted.text);
            onStatusMessage(t("common.copied"));
          }}
        >
          <Copy size={11} /> {t("common.copy")}
        </button>
      </div>

      {viewerFormat === "JSON" && viewerFormatted.jsonError && (
        <div style={{ fontSize: 11, color: "var(--fs-warning)" }}>
          {t("JSON 格式错误")}：{viewerFormatted.jsonError}
        </div>
      )}

      {viewerFormatted.isJson ? (
        <SyntaxCodeEditor
          readOnly
          enableFolding
          language="json"
          minHeight={90}
          maxHeight={210}
          value={
            viewerFormat === "JSON"
              ? viewerFormatted.text
              : (() => {
                  const j = formatJsonLossless(rawValue);
                  return j.ok ? j.formatted : viewerFormatted.text;
                })()
          }
        />
      ) : (
        <pre
          className="fs-mono"
          style={{
            margin: 0,
            padding: 8,
            minHeight: 78,
            maxHeight: 190,
            overflow: "auto",
            borderRadius: 4,
            background: "var(--fs-surface)",
            border: "1px solid var(--fs-track)",
            fontSize: 11.5,
            whiteSpace: "pre-wrap",
            wordBreak: "break-word",
            userSelect: "text",
          }}
        >
          {viewerFormatted.text}
        </pre>
      )}
    </div>
  );
};
