import React, { useEffect, useMemo, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { Copy } from "lucide-react";
import { base64ToUint8Array } from "../../api";
import { useI18n } from "../../i18n";
import {
  formatJsonLossless,
  SyntaxCodeEditor,
  WorkbenchFloatingContextMenu,
  WorkbenchSegmented,
} from "../WorkbenchChrome";
import {
  inferJsonFieldHintFromText,
  SmartEntityLensFloatingItems,
} from "../workbench/smartEntityLens";
import { tryUnpackBinaryValue } from "./redisMsgpackAndPrefixTools";
import { bytesToBase64, bytesToHex } from "./ServicePageHeader";

export type RedisValueViewFormat =
  | "Unzipped"
  | "UTF-8"
  | "JSON"
  | "Hex"
  | "Base64";

export const RedisValueDetailViewer: React.FC<{
  title: string;
  rawValue: string;
  rawBase64?: string | null;
  decompressedText?: string | null;
  compressionFormat?: string | null;
  keyType: string;
  fieldHint?: string;
  sourceTabId?: string;
  onStatusMessage: (msg: string) => void;
}> = ({
  title,
  rawValue,
  rawBase64,
  decompressedText,
  compressionFormat,
  keyType,
  fieldHint,
  sourceTabId,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [clientUnpacked, setClientUnpacked] = useState<{
    format: string;
    text: string;
  } | null>(null);

  useEffect(() => {
    setClientUnpacked(null);
    if (decompressedText) return;
    let bytes: Uint8Array;
    if (rawBase64) {
      try {
        bytes = base64ToUint8Array(rawBase64);
      } catch {
        return;
      }
    } else {
      bytes = new TextEncoder().encode(rawValue);
    }
    void tryUnpackBinaryValue(bytes).then((res) => {
      if (res) setClientUnpacked(res);
    });
  }, [rawValue, rawBase64, decompressedText]);

  const effectiveDecompressed = decompressedText || clientUnpacked?.text || null;
  const effectiveCompressionFmt =
    compressionFormat || clientUnpacked?.format || null;

  const hasDecompressed = Boolean(
    effectiveDecompressed && effectiveDecompressed.length > 0
  );
  const [viewerFormat, setViewerFormat] = useState<RedisValueViewFormat>(
    hasDecompressed ? "Unzipped" : "UTF-8"
  );

  useEffect(() => {
    if (hasDecompressed) {
      setViewerFormat("Unzipped");
    } else if (viewerFormat === "Unzipped") {
      setViewerFormat("UTF-8");
    }
  }, [hasDecompressed, rawValue]);
  const [ctxMenu, setCtxMenu] = useState<{
    x: number;
    y: number;
    text: string;
  } | null>(null);

  const viewerFormatted = useMemo(() => {
    let bytes: Uint8Array;
    if (rawBase64) {
      try {
        bytes = base64ToUint8Array(rawBase64);
      } catch {
        bytes = new TextEncoder().encode(rawValue);
      }
    } else {
      bytes = new TextEncoder().encode(rawValue);
    }
    const effectiveText =
      viewerFormat === "Unzipped" && effectiveDecompressed
        ? effectiveDecompressed
        : rawValue;
    const jsonRes = formatJsonLossless(effectiveText);
    if (viewerFormat === "Unzipped" && effectiveDecompressed) {
      return {
        text: jsonRes.ok ? jsonRes.formatted : effectiveDecompressed,
        isJson: jsonRes.ok,
        jsonError: null,
        byteLen: bytes.length,
      };
    }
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
        text: rawBase64 ? rawBase64.trim() : bytesToBase64(bytes),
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
  }, [rawValue, rawBase64, effectiveDecompressed, viewerFormat, keyType]);

  const handleContextMenu = (e: React.MouseEvent<HTMLElement>) => {
    const sel = window.getSelection()?.toString().trim() || "";
    const fallback =
      viewerFormatted.text.trim().length > 0 &&
      viewerFormatted.text.trim().length <= 256
        ? viewerFormatted.text.trim()
        : "";
    const chosen = sel || fallback;
    if (!chosen) return;
    e.preventDefault();
    e.stopPropagation();
    setCtxMenu({ x: e.clientX, y: e.clientY, text: chosen });
  };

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
        {hasDecompressed && (
          <span className="fs-badge fs-badge-good">
            {t(
              "redis.decompressedBadge",
              (effectiveCompressionFmt || "GZIP").toUpperCase()
            )}
          </span>
        )}
        <div style={{ flex: 1 }} />
        <div style={{ width: hasDecompressed ? 286 : 224 }}>
          <WorkbenchSegmented
            value={viewerFormat}
            onChange={setViewerFormat}
            items={[
              ...(hasDecompressed
                ? ([
                    {
                      value: "Unzipped",
                      label: t("redis.viewDecompressed"),
                    },
                  ] as const)
                : []),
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
          onContextMenu={handleContextMenu}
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
          onContextMenu={handleContextMenu}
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

      {ctxMenu && (
        <WorkbenchFloatingContextMenu
          x={ctxMenu.x}
          y={ctxMenu.y}
          onClose={() => setCtxMenu(null)}
        >
          <button
            type="button"
            className="fs-ctx-item"
            onClick={async () => {
              await writeText(ctxMenu.text);
              onStatusMessage(t("common.copied"));
              setCtxMenu(null);
            }}
          >
            <span>{t("common.copy")}</span>
          </button>
          <SmartEntityLensFloatingItems
            value={ctxMenu.text}
            fieldHint={
              inferJsonFieldHintFromText(rawValue, ctxMenu.text) || fieldHint
            }
            sourceTabId={sourceTabId}
            onAfterSelect={() => setCtxMenu(null)}
          />
        </WorkbenchFloatingContextMenu>
      )}
    </div>
  );
};
