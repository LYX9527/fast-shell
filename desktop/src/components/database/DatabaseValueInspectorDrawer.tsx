import React, { useEffect, useMemo, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { Check, Clock, Copy, Download, Eye, X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { DbCell } from "../../types";
import { ApiJsonOutlineTree } from "../api/ApiJsonOutlineTree";
import { bytesToHex } from "../services/ServicePageHeader";
import {
  formatJsonLossless,
  SyntaxCodeEditor,
  WorkbenchCheckbox,
  WorkbenchSegmented,
} from "../WorkbenchChrome";

export interface InspectedCellTarget {
  source: "table" | "query";
  rowIndex: number;
  rowDisplayNum: number;
  colIndex: number;
  colName: string;
  dataType?: string;
  cell: DbCell;
  editable: boolean;
  profileId?: string;
  sessionId?: number;
  database?: string;
  schema?: string;
  tableName?: string;
  pkColumns?: string[];
  pkValues?: string[];
}

export interface DatabaseValueInspectorDrawerProps {
  open: boolean;
  target: InspectedCellTarget | null;
  readOnlyLocked: boolean;
  saving?: boolean;
  onClose: () => void;
  onSaveCell?: (
    rowIndex: number,
    colIndex: number,
    value: string,
    isNull: boolean
  ) => Promise<void>;
  onStatusMessage: (msg: string) => void;
}

type InspectorTabMode = "json" | "text" | "hex" | "image";

function hexStringToBytes(rawHex: string): Uint8Array | null {
  const clean = rawHex.trim().replace(/^0x/i, "").replace(/[\s:-]+/g, "");
  if (!clean || clean.length % 2 !== 0 || !/^[0-9a-fA-F]+$/.test(clean)) {
    return null;
  }
  const out = new Uint8Array(clean.length / 2);
  for (let i = 0; i < clean.length; i += 2) {
    out[i / 2] = parseInt(clean.slice(i, i + 2), 16);
  }
  return out;
}

function detectImageMime(bytes: Uint8Array): string | null {
  if (bytes.length < 12) return null;
  if (
    bytes[0] === 0x89 &&
    bytes[1] === 0x50 &&
    bytes[2] === 0x4e &&
    bytes[3] === 0x47
  ) {
    return "image/png";
  }
  if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
    return "image/jpeg";
  }
  if (
    bytes[0] === 0x47 &&
    bytes[1] === 0x49 &&
    bytes[2] === 0x46 &&
    bytes[3] === 0x38
  ) {
    return "image/gif";
  }
  if (
    bytes[0] === 0x52 &&
    bytes[1] === 0x49 &&
    bytes[2] === 0x46 &&
    bytes[3] === 0x46 &&
    bytes[8] === 0x57 &&
    bytes[9] === 0x45 &&
    bytes[10] === 0x42 &&
    bytes[11] === 0x50
  ) {
    return "image/webp";
  }
  return null;
}

function bytesToBase64(bytes: Uint8Array): string {
  let binary = "";
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i]);
  }
  return btoa(binary);
}

export const DatabaseValueInspectorDrawer: React.FC<
  DatabaseValueInspectorDrawerProps
> = ({
  open,
  target,
  readOnlyLocked,
  saving = false,
  onClose,
  onSaveCell,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [mode, setMode] = useState<InspectorTabMode>("text");
  const [showOutlineTree, setShowOutlineTree] = useState(false);
  const [draftVal, setDraftVal] = useState("");
  const [draftNull, setDraftNull] = useState(false);
  const [loadedLobBytes, setLoadedLobBytes] = useState<Uint8Array | null>(null);
  const [loadingFullLob, setLoadingFullLob] = useState(false);

  const rawValue = target ? (target.cell.kind === 2 ? "" : target.cell.value) : "";

  const bytePayload = useMemo(() => {
    if (loadedLobBytes) {
      const mime = detectImageMime(loadedLobBytes);
      return {
        bytes: loadedLobBytes,
        length: loadedLobBytes.length,
        hex: bytesToHex(loadedLobBytes.slice(0, 8192), true),
        imageDataUrl: mime
          ? `data:${mime};base64,${bytesToBase64(loadedLobBytes)}`
          : null,
      };
    }
    // FIX: Kind === 3 from backend is ALREADY hex-encoded BLOB bytes — decode directly without double-hex!
    if (target?.cell.kind === 3) {
      const decoded = hexStringToBytes(rawValue);
      if (decoded) {
        const mime = detectImageMime(decoded);
        return {
          bytes: decoded,
          length: decoded.length,
          hex: bytesToHex(decoded.slice(0, 8192), true),
          imageDataUrl: mime
            ? `data:${mime};base64,${bytesToBase64(decoded)}`
            : null,
        };
      }
    }
    const utf8Bytes = new TextEncoder().encode(rawValue);
    return {
      bytes: utf8Bytes,
      length: utf8Bytes.length,
      hex: bytesToHex(utf8Bytes.slice(0, 4096), true),
      imageDataUrl: null,
    };
  }, [target?.cell.kind, rawValue, loadedLobBytes]);

  const losslessJson = useMemo(() => {
    if (!target || target.cell.kind === 2 || target.cell.kind === 3) return null;
    const candidate = draftVal || rawValue;
    const trimmed = candidate.trim();
    if (!trimmed.startsWith("{") && !trimmed.startsWith("[")) return null;
    const res = formatJsonLossless(candidate);
    return res.ok ? res.formatted : null;
  }, [target, rawValue, draftVal]);

  useEffect(() => {
    if (!target) return;
    setLoadedLobBytes(null);
    const isNull = target.cell.kind === 2;
    setDraftNull(isNull);
    const initJson =
      !isNull &&
      target.cell.kind !== 3 &&
      (target.cell.value.trim().startsWith("{") ||
        target.cell.value.trim().startsWith("["))
        ? formatJsonLossless(target.cell.value)
        : null;
    setDraftVal(
      isNull ? "" : initJson?.ok ? initJson.formatted : target.cell.value
    );
    if (bytePayload.imageDataUrl) {
      setMode("image");
    } else if (target.cell.kind === 3) {
      setMode("hex");
    } else if (initJson?.ok) {
      setMode("json");
    } else {
      setMode("text");
    }
  }, [
    target?.rowIndex,
    target?.colIndex,
    target?.colName,
    target?.cell.value,
    target?.cell.kind,
  ]);

  if (!open) return null;

  const canEdit = Boolean(
    target &&
      target.source === "table" &&
      target.editable &&
      !readOnlyLocked &&
      onSaveCell
  );

  const isDateLike = Boolean(
    target?.dataType &&
      /date|time|timestamp/i.test(target.dataType)
  );

  const handleLoadFullLob = async () => {
    if (!target || loadingFullLob || !target.tableName) return;
    setLoadingFullLob(true);
    try {
      const lob = await Backend.dbFetchFullLob({
        profileId: target.profileId ?? null,
        sessionId: target.sessionId ?? null,
        database: target.database || "",
        schema: target.schema || "",
        table: target.tableName,
        column: target.colName,
        pkColumns: target.pkColumns || [],
        pkValues: target.pkValues || [],
      });
      if (lob.text != null) {
        setDraftVal(lob.text);
        setDraftNull(false);
      } else if (lob.base64) {
        const bin = atob(lob.base64);
        const arr = new Uint8Array(bin.length);
        for (let i = 0; i < bin.length; i++) arr[i] = bin.charCodeAt(i);
        setLoadedLobBytes(arr);
        if (detectImageMime(arr)) setMode("image");
        else setMode("hex");
      }
    } catch (err) {
      onStatusMessage(String(err));
    } finally {
      setLoadingFullLob(false);
    }
  };

  const tabItems: Array<{ value: InspectorTabMode; label: string }> = [
    { value: "json", label: t("db.inspectorModeJson") },
    { value: "text", label: t("db.inspectorModeText") },
    { value: "hex", label: t("db.inspectorModeHex") },
  ];
  if (bytePayload.imageDataUrl) {
    tabItems.push({ value: "image", label: t("db.imagePreviewTab") });
  }

  return (
    <aside
      style={{
        width: 330,
        minWidth: 276,
        maxWidth: 430,
        borderLeft: "1px solid var(--fs-track)",
        background: "var(--fs-surface)",
        display: "flex",
        flexDirection: "column",
        minHeight: 0,
        flexShrink: 0,
      }}
    >
      <div
        style={{
          height: 34,
          minHeight: 34,
          padding: "0 10px",
          borderBottom: "1px solid var(--fs-track)",
          display: "flex",
          alignItems: "center",
          gap: 6,
        }}
      >
        <Eye size={13} color="var(--fs-accent)" />
        <strong style={{ fontSize: 12 }}>{t("db.valueInspector")}</strong>
        <div style={{ flex: 1 }} />
        <button
          type="button"
          className="fs-btn-icon sm"
          title={t("common.close")}
          onClick={onClose}
        >
          <X size={13} />
        </button>
      </div>

      {!target ? (
        <div
          style={{
            flex: 1,
            display: "flex",
            alignItems: "center",
            justifyContent: "center",
            padding: 18,
            fontSize: 11.5,
            color: "var(--fs-muted)",
            textAlign: "center",
          }}
        >
          {t("db.valueInspectorEmpty")}
        </div>
      ) : (
        <div
          style={{
            flex: 1,
            minHeight: 0,
            padding: 10,
            display: "flex",
            flexDirection: "column",
            gap: 8,
          }}
        >
          <div
            style={{
              display: "flex",
              alignItems: "center",
              justifyContent: "space-between",
              gap: 6,
            }}
          >
            <div style={{ minWidth: 0 }}>
              <div
                className="fs-mono"
                style={{
                  fontSize: 12,
                  fontWeight: 600,
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                }}
              >
                {target.colName}
              </div>
              <div
                className="fs-mono"
                style={{ fontSize: 10.5, color: "var(--fs-muted)" }}
              >
                {`${t("行")} #${target.rowDisplayNum}${
                  target.dataType ? ` · ${target.dataType}` : ""
                } · ${bytePayload.length} B`}
              </div>
            </div>
            <button
              type="button"
              className="fs-btn compact"
              onClick={async () => {
                const toCopy = draftNull
                  ? "NULL"
                  : mode === "hex"
                  ? bytePayload.hex
                  : draftVal;
                await writeText(toCopy);
                onStatusMessage(t("common.copied"));
              }}
            >
              <Copy size={11} />
              <span>{t("common.copy")}</span>
            </button>
          </div>

          {target.cell.kind === 4 && target.tableName && !loadedLobBytes && (
            <button
              type="button"
              className="fs-btn fs-btn-primary compact"
              disabled={loadingFullLob}
              onClick={() => void handleLoadFullLob()}
            >
              <Download size={11} />
              <span>
                {loadingFullLob ? t("处理中…") : t("db.fetchFullLob")}
              </span>
            </button>
          )}

          <div style={{ display: "flex", alignItems: "center", gap: 6, flexWrap: "wrap" }}>
            <WorkbenchSegmented
              value={mode}
              onChange={(m) => setMode(m)}
              style={{ flex: 1 }}
              items={tabItems}
            />
            {mode === "json" && losslessJson !== null && (
              <WorkbenchCheckbox
                checked={showOutlineTree}
                onChange={setShowOutlineTree}
                label={t("db.inspectorTreeToggle")}
              />
            )}
          </div>

          {canEdit && (
            <div
              style={{
                display: "flex",
                alignItems: "center",
                justifyContent: "space-between",
                gap: 6,
              }}
            >
              <WorkbenchCheckbox
                checked={draftNull}
                onChange={setDraftNull}
                label="NULL"
              />
              <div style={{ display: "flex", gap: 4 }}>
                {isDateLike && (
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={() => {
                      const iso = new Date()
                        .toISOString()
                        .replace("T", " ")
                        .slice(0, 19);
                      setDraftNull(false);
                      setDraftVal(iso);
                    }}
                  >
                    <Clock size={11} />
                    <span>NOW</span>
                  </button>
                )}
                {mode === "json" && !draftNull && (
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={() => {
                      const fmt = formatJsonLossless(draftVal);
                      if (fmt.ok) setDraftVal(fmt.formatted);
                    }}
                  >
                    {t("格式化")}
                  </button>
                )}
              </div>
            </div>
          )}

          <div
            style={{
              flex: 1,
              minHeight: 0,
              display: "flex",
              flexDirection: "column",
              overflow: "hidden",
            }}
          >
            {draftNull ? (
              <div
                className="fs-mono"
                style={{
                  flex: 1,
                  display: "flex",
                  alignItems: "center",
                  justifyContent: "center",
                  borderRadius: 5,
                  background: "var(--fs-listing)",
                  color: "var(--fs-muted)",
                  fontStyle: "italic",
                }}
              >
                NULL
              </div>
            ) : mode === "image" && bytePayload.imageDataUrl ? (
              <div
                style={{
                  flex: 1,
                  display: "flex",
                  alignItems: "center",
                  justifyContent: "center",
                  padding: 8,
                  borderRadius: 5,
                  background: "var(--fs-listing)",
                  overflow: "auto",
                }}
              >
                <img
                  src={bytePayload.imageDataUrl}
                  alt={target.colName}
                  style={{
                    maxWidth: "100%",
                    maxHeight: "100%",
                    objectFit: "contain",
                    borderRadius: 4,
                  }}
                />
              </div>
            ) : mode === "hex" ? (
              <pre
                className="fs-mono"
                style={{
                  flex: 1,
                  margin: 0,
                  padding: 8,
                  overflow: "auto",
                  borderRadius: 5,
                  background: "var(--fs-listing)",
                  fontSize: 11,
                  lineHeight: 1.5,
                  whiteSpace: "pre-wrap",
                  wordBreak: "break-all",
                }}
              >
                {bytePayload.hex || "—"}
              </pre>
            ) : mode === "json" && showOutlineTree && losslessJson !== null ? (
              <ApiJsonOutlineTree
                source={draftVal || rawValue}
                searchQuery=""
                onToast={onStatusMessage}
              />
            ) : mode === "json" ? (
              <SyntaxCodeEditor
                language="json"
                readOnly={!canEdit}
                enableFolding={!canEdit}
                value={draftVal}
                onChange={(v) => setDraftVal(v)}
                style={{ flex: 1, minHeight: 0 }}
              />
            ) : (
              <textarea
                className="fs-textarea fs-mono"
                readOnly={!canEdit}
                value={draftVal}
                onChange={(e) => setDraftVal(e.target.value)}
                style={{
                  flex: 1,
                  minHeight: 0,
                  resize: "none",
                  fontSize: 11.5,
                  lineHeight: 1.48,
                  background: "var(--fs-listing)",
                }}
              />
            )}
          </div>

          {canEdit && (
            <div style={{ display: "flex", justifyContent: "flex-end" }}>
              <button
                type="button"
                className="fs-btn fs-btn-primary compact"
                disabled={saving}
                onClick={() => {
                  if (!onSaveCell) return;
                  void onSaveCell(
                    target.rowIndex,
                    target.colIndex,
                    draftNull ? "" : draftVal,
                    draftNull
                  );
                }}
              >
                <Check size={11} />
                <span>{t("db.inspectorSaveCell")}</span>
              </button>
            </div>
          )}
        </div>
      )}
    </aside>
  );
};
