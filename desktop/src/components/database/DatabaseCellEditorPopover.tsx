import React, { useEffect, useLayoutEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { AlertCircle, Braces, Clock, Maximize2 } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  BatchCellEditItem,
  DbColumnInfo,
  DbSessionSummary,
  DbTablePage,
} from "../../types";
import { SyntaxCodeEditor } from "../WorkbenchChrome";
import type { ActiveCellEditState } from "./dbUtils";

export interface DatabaseInlineCellEditorProps {
  inlineEdit: ActiveCellEditState;
  setInlineEdit: React.Dispatch<
    React.SetStateAction<ActiveCellEditState | null>
  >;
  colName: string;
  colInfo?: DbColumnInfo;
  nullable?: boolean;
  rowDisplayNum: number;
  onCommit: (val: string, isNull: boolean) => Promise<void> | void;
  onStepTab?: (val: string, isNull: boolean, reverse: boolean) => void;
  onBlurSave?: (val: string, isNull: boolean) => void;
}

function isBooleanColumnType(colInfo?: DbColumnInfo): boolean {
  if (!colInfo?.dataType) return false;
  const t = colInfo.dataType.trim().toLowerCase();
  return (
    t === "bool" ||
    t === "boolean" ||
    t === "bit" ||
    t === "bit(1)" ||
    t === "tinyint(1)"
  );
}

function usesNumericBooleanLiteral(colInfo?: DbColumnInfo): boolean {
  if (!colInfo?.dataType) return false;
  const t = colInfo.dataType.trim().toLowerCase();
  return t === "tinyint(1)" || t === "bit" || t === "bit(1)";
}

function parseEnumChoices(colInfo?: DbColumnInfo): string[] {
  const raw = colInfo?.dataType?.trim() || "";
  if (!raw.toLowerCase().startsWith("enum(") || !raw.endsWith(")")) return [];
  const inner = raw.slice(5, -1);
  const out: string[] = [];
  let cur = "";
  let inQuote = false;
  for (let i = 0; i < inner.length; i++) {
    const ch = inner[i];
    if (inQuote) {
      if (ch === "'") {
        if (inner[i + 1] === "'") {
          cur += "'";
          i++;
        } else {
          inQuote = false;
        }
      } else {
        cur += ch;
      }
    } else if (ch === "'") {
      inQuote = true;
      cur = "";
    } else if (ch === ",") {
      out.push(cur);
      cur = "";
    }
  }
  if (cur.length > 0 || inner.endsWith("''")) out.push(cur);
  return out;
}

function isLargeOrJsonField(colInfo: DbColumnInfo | undefined, val: string): boolean {
  if (looksLikeJsonColumnOrValue(colInfo, val)) return true;
  const dt = (colInfo?.dataType || "").toLowerCase();
  if (dt.includes("text") || dt.includes("clob")) return true;
  return val.length >= 80 || val.includes("\n") || val.includes("\r");
}

function looksLikeJsonColumnOrValue(
  colInfo: DbColumnInfo | undefined,
  val: string
): boolean {
  if (colInfo && colInfo.dataType.toLowerCase().includes("json")) {
    return true;
  }
  const trimmed = val.trim();
  return (
    (trimmed.startsWith("{") && trimmed.endsWith("}")) ||
    (trimmed.startsWith("[") && trimmed.endsWith("]"))
  );
}

/**
 * Enhanced Inline + Expandable Multiline/JSON Cell Editor Popover.
 * Keeps draft text safe on DB constraint errors so users can fix and retry without retyping.
 */
export const DatabaseCellEditorPopover: React.FC<
  DatabaseInlineCellEditorProps
> = ({
  inlineEdit,
  setInlineEdit,
  colName,
  colInfo,
  nullable = true,
  rowDisplayNum,
  onCommit,
  onStepTab,
  onBlurSave,
}) => {
  const { t } = useI18n();
  const wrapperRef = useRef<HTMLDivElement | null>(null);
  const popoverRef = useRef<HTMLDivElement | null>(null);
  const textareaRef = useRef<HTMLTextAreaElement | null>(null);
  const [popPos, setPopPos] = useState<{ left: number; top: number } | null>(
    null
  );
  const [formatErr, setFormatErr] = useState<string | null>(null);

  const isJsonLike = looksLikeJsonColumnOrValue(colInfo, inlineEdit.val);
  const isDateLike = Boolean(
    colInfo && /date|time|timestamp/i.test(colInfo.dataType)
  );
  const isBoolCol = isBooleanColumnType(colInfo);
  const enumChoices = parseEnumChoices(colInfo);
  const showLargeExpand = isLargeOrJsonField(colInfo, inlineEdit.val);

  useLayoutEffect(() => {
    if (!inlineEdit.expanded) {
      setPopPos(null);
      return;
    }
    const updatePos = () => {
      const anchor =
        wrapperRef.current?.getBoundingClientRect() ?? inlineEdit.anchorRect;
      if (!anchor) return;
      const vw = window.innerWidth;
      const vh = window.innerHeight;
      const width = 428;
      const estHeight = 290;
      const below = vh - (anchor.top + anchor.height) - 10;
      const openBelow = below >= estHeight || below >= anchor.top - 10;
      const left = Math.max(8, Math.min(anchor.left, vw - width - 8));
      const top = openBelow
        ? anchor.top + anchor.height + 4
        : Math.max(8, anchor.top - estHeight - 4);
      setPopPos({ left, top });
    };
    updatePos();
    window.addEventListener("resize", updatePos);
    window.addEventListener("scroll", updatePos, true);
    return () => {
      window.removeEventListener("resize", updatePos);
      window.removeEventListener("scroll", updatePos, true);
    };
  }, [inlineEdit.expanded, inlineEdit.anchorRect]);

  useEffect(() => {
    if (!inlineEdit.expanded) return;
    requestAnimationFrame(() => {
      textareaRef.current?.focus();
    });
  }, [inlineEdit.expanded]);

  // Outside click closes popover ONLY when not currently saving and no active DB error is shown
  useEffect(() => {
    if (!inlineEdit.expanded) return;
    const onDown = (ev: MouseEvent) => {
      const target = ev.target as Node | null;
      if (
        target &&
        (popoverRef.current?.contains(target) ||
          wrapperRef.current?.contains(target))
      ) {
        return;
      }
      if (!inlineEdit.saving && !inlineEdit.error) {
        setInlineEdit(null);
      }
    };
    window.addEventListener("mousedown", onDown, true);
    return () => window.removeEventListener("mousedown", onDown, true);
  }, [
    inlineEdit.expanded,
    inlineEdit.saving,
    inlineEdit.error,
    setInlineEdit,
  ]);

  const handleFormatJson = () => {
    try {
      const parsed = JSON.parse(inlineEdit.val);
      const formatted = JSON.stringify(parsed, null, 2);
      setFormatErr(null);
      setInlineEdit((prev) =>
        prev ? { ...prev, isNull: false, val: formatted } : prev
      );
    } catch (e) {
      setFormatErr(`${t("JSON 格式无效")}：${String(e)}`);
    }
  };

  return (
    <div
      ref={wrapperRef}
      style={{
        display: "flex",
        alignItems: "center",
        gap: 3,
        width: "100%",
        minWidth: 0,
      }}
      onClick={(e) => e.stopPropagation()}
      onDoubleClick={(e) => e.stopPropagation()}
      onMouseDown={(e) => e.stopPropagation()}
    >
      {isBoolCol ? (
        (() => {
          const numeric = usesNumericBooleanLiteral(colInfo);
          const trueLit = numeric ? "1" : "true";
          const falseLit = numeric ? "0" : "false";
          const low = inlineEdit.val.toLowerCase();
          const isTrue = !inlineEdit.isNull && (low === "true" || low === "1" || low === "t");
          const isFalse = !inlineEdit.isNull && (low === "false" || low === "0" || low === "f");
          return (
            <div
              tabIndex={0}
              autoFocus
              style={{
                display: "flex",
                alignItems: "center",
                gap: 4,
                flex: 1,
                outline: "none",
              }}
              onKeyDown={(e) => {
                e.stopPropagation();
                if (e.key === " ") {
                  e.preventDefault();
                  const next = isTrue ? falseLit : trueLit;
                  setInlineEdit((prev) =>
                    prev ? { ...prev, isNull: false, val: next } : prev
                  );
                } else if (e.key === "Enter") {
                  e.preventDefault();
                  void onCommit(inlineEdit.val, inlineEdit.isNull);
                } else if (e.key === "Escape") {
                  e.preventDefault();
                  setInlineEdit(null);
                } else if (e.key === "Tab" && onStepTab) {
                  e.preventDefault();
                  onStepTab(inlineEdit.val, inlineEdit.isNull, e.shiftKey);
                }
              }}
            >
              <button
                type="button"
                className="fs-btn compact fs-mono"
                style={{
                  height: 18,
                  padding: "0 5px",
                  fontSize: 9.5,
                  fontWeight: 700,
                  color: isTrue ? "var(--fs-good)" : "var(--fs-muted)",
                }}
                onClick={() => void onCommit(trueLit, false)}
              >
                {trueLit}
              </button>
              <button
                type="button"
                className="fs-btn compact fs-mono"
                style={{
                  height: 18,
                  padding: "0 5px",
                  fontSize: 9.5,
                  fontWeight: 700,
                  color: isFalse ? "var(--fs-warning)" : "var(--fs-muted)",
                }}
                onClick={() => void onCommit(falseLit, false)}
              >
                {falseLit}
              </button>
              {nullable && (
                <button
                  type="button"
                  className="fs-btn compact fs-mono"
                  style={{
                    height: 18,
                    padding: "0 5px",
                    fontSize: 9.5,
                    color: inlineEdit.isNull ? "var(--fs-accent)" : "var(--fs-muted)",
                  }}
                  onClick={() => void onCommit("", true)}
                >
                  NULL
                </button>
              )}
            </div>
          );
        })()
      ) : enumChoices.length > 0 ? (
        <select
          autoFocus
          className="fs-input fs-mono"
          style={{ height: 21, padding: "0 4px", flex: 1, minWidth: 0 }}
          value={inlineEdit.isNull ? "__FS_NULL__" : inlineEdit.val}
          onChange={(e) => {
            const v = e.target.value;
            if (v === "__FS_NULL__") {
              void onCommit("", true);
            } else {
              void onCommit(v, false);
            }
          }}
          onKeyDown={(e) => {
            e.stopPropagation();
            if (e.key === "Escape") {
              e.preventDefault();
              setInlineEdit(null);
            } else if (e.key === "Tab" && onStepTab) {
              e.preventDefault();
              onStepTab(inlineEdit.val, inlineEdit.isNull, e.shiftKey);
            }
          }}
        >
          {enumChoices.map((opt) => (
            <option key={opt} value={opt}>
              {opt}
            </option>
          ))}
          {nullable && <option value="__FS_NULL__">NULL</option>}
        </select>
      ) : inlineEdit.isNull ? (
        <span
          className="fs-mono"
          style={{
            flex: 1,
            fontSize: 11,
            fontStyle: "italic",
            color: "var(--fs-muted)",
            padding: "0 4px",
          }}
          onClick={() =>
            setInlineEdit((prev) =>
              prev ? { ...prev, isNull: false, error: null } : prev
            )
          }
        >
          NULL
        </span>
      ) : (
        <input
          className="fs-input fs-mono"
          style={{
            height: 21,
            padding: "0 4px",
            flex: 1,
            minWidth: 0,
            borderColor: inlineEdit.error
              ? "var(--fs-error)"
              : "var(--fs-accent)",
          }}
          autoFocus={!inlineEdit.expanded}
          disabled={Boolean(inlineEdit.saving)}
          value={inlineEdit.val}
          onChange={(e) =>
            setInlineEdit((prev) =>
              prev
                ? {
                    ...prev,
                    isNull: false,
                    val: e.target.value,
                    error: null,
                  }
                : prev
            )
          }
          onBlur={() => {
            if (
              !inlineEdit.expanded &&
              !inlineEdit.saving &&
              !inlineEdit.error
            ) {
              if (onBlurSave) {
                onBlurSave(inlineEdit.val, inlineEdit.isNull);
              } else {
                setInlineEdit(null);
              }
            }
          }}
          onKeyDown={(e) => {
            e.stopPropagation();
            if (e.nativeEvent.isComposing) return;
            if (e.key === "Escape") {
              e.preventDefault();
              setInlineEdit(null);
            } else if (e.key === "Tab" && onStepTab) {
              e.preventDefault();
              onStepTab(inlineEdit.val, inlineEdit.isNull, e.shiftKey);
            } else if ((e.metaKey || e.ctrlKey) && e.key === "Backspace" && nullable) {
              e.preventDefault();
              setInlineEdit((prev) =>
                prev ? { ...prev, isNull: !prev.isNull, error: null } : prev
              );
            } else if (e.key === "Enter" && e.shiftKey && showLargeExpand) {
              e.preventDefault();
              setInlineEdit((prev) =>
                prev ? { ...prev, expanded: true } : prev
              );
            } else if (e.key === "Enter") {
              e.preventDefault();
              void onCommit(inlineEdit.val, inlineEdit.isNull);
            }
          }}
        />
      )}

      {nullable && !isBoolCol && enumChoices.length === 0 && (
        <button
          type="button"
          className="fs-btn compact fs-mono"
          style={{
            height: 18,
            padding: "0 4px",
            fontSize: 9,
            color: inlineEdit.isNull ? "var(--fs-accent)" : "var(--fs-muted)",
          }}
          title={inlineEdit.isNull ? "切换为文本输入" : "一键设为 NULL"}
          onMouseDown={(e) => {
            e.preventDefault();
            e.stopPropagation();
          }}
          onClick={() =>
            setInlineEdit((prev) =>
              prev ? { ...prev, isNull: !prev.isNull, error: null } : prev
            )
          }
        >
          NULL
        </button>
      )}

      {showLargeExpand && (
        <button
          type="button"
          className="fs-btn-icon sm"
          style={{ width: 19, height: 19 }}
          title={t("展开大字段查看器")}
          onMouseDown={(e) => {
            e.preventDefault();
            e.stopPropagation();
          }}
          onClick={() =>
            setInlineEdit((prev) =>
              prev ? { ...prev, expanded: !prev.expanded } : prev
            )
          }
        >
          <Maximize2 size={10} color="var(--fs-accent)" />
        </button>
      )}

      {inlineEdit.expanded &&
        popPos &&
        createPortal(
          <div
            ref={popoverRef}
            style={{
              position: "fixed",
              left: popPos.left,
              top: popPos.top,
              width: 428,
              maxWidth: "92vw",
              zIndex: 450,
              padding: 12,
              borderRadius: 8,
              background: "var(--fs-popup)",
              border: "1px solid var(--fs-edge)",
              boxShadow: "var(--fs-shadow)",
              display: "flex",
              flexDirection: "column",
              gap: 9,
            }}
            onClick={(e) => e.stopPropagation()}
            onMouseDown={(e) => e.stopPropagation()}
          >
            {/* Header */}
            <div
              style={{
                display: "flex",
                alignItems: "center",
                justifyContent: "space-between",
                gap: 8,
              }}
            >
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 6,
                  minWidth: 0,
                }}
              >
                <strong
                  className="fs-mono"
                  style={{
                    fontSize: 12,
                    overflow: "hidden",
                    textOverflow: "ellipsis",
                    whiteSpace: "nowrap",
                  }}
                >
                  {colName}
                </strong>
                {colInfo?.dataType && (
                  <span className="fs-badge fs-badge-selected">
                    {colInfo.dataType}
                  </span>
                )}
                {inlineEdit.isNull && (
                  <span className="fs-badge fs-badge-info">NULL</span>
                )}
              </div>
              <span
                className="fs-mono"
                style={{ fontSize: 11, color: "var(--fs-muted)" }}
              >
                {`#${rowDisplayNum}`}
              </span>
            </div>

            {/* Multiline / JSON Syntax Editor */}
            {inlineEdit.isNull ? (
              <div
                style={{
                  minHeight: 110,
                  borderRadius: 5,
                  border: "1px dashed var(--fs-track)",
                  background: "var(--fs-listing)",
                  display: "flex",
                  flexDirection: "column",
                  alignItems: "center",
                  justifyContent: "center",
                  gap: 6,
                  color: "var(--fs-muted)",
                  fontSize: 12,
                }}
              >
                <span className="fs-mono" style={{ fontStyle: "italic" }}>
                  NULL
                </span>
                <button
                  type="button"
                  className="fs-btn compact"
                  onClick={() =>
                    setInlineEdit((prev) =>
                      prev ? { ...prev, isNull: false, error: null } : prev
                    )
                  }
                >
                  {t("切换为文本值编辑")}
                </button>
              </div>
            ) : (
              <SyntaxCodeEditor
                textareaRef={textareaRef}
                language={isJsonLike ? "json" : "plain"}
                minHeight={136}
                maxHeight={230}
                value={inlineEdit.val}
                readOnly={Boolean(inlineEdit.saving)}
                onChange={(next) => {
                  setFormatErr(null);
                  setInlineEdit((prev) =>
                    prev
                      ? { ...prev, isNull: false, val: next, error: null }
                      : prev
                  );
                }}
                onKeyDown={(e) => {
                  e.stopPropagation();
                  if (e.key === "Escape") {
                    e.preventDefault();
                    if (!inlineEdit.saving) setInlineEdit(null);
                  } else if ((e.metaKey || e.ctrlKey) && e.key === "Enter") {
                    e.preventDefault();
                    void onCommit(inlineEdit.val, inlineEdit.isNull);
                  }
                }}
              />
            )}

            {(inlineEdit.error || formatErr) && (
              <div
                style={{
                  padding: "6px 8px",
                  borderRadius: 5,
                  background: "var(--fs-listing)",
                  border: "1px solid var(--fs-error)",
                  color: "var(--fs-error)",
                  fontSize: 11,
                  display: "flex",
                  alignItems: "flex-start",
                  gap: 6,
                  wordBreak: "break-word",
                }}
              >
                <AlertCircle
                  size={13}
                  style={{ flexShrink: 0, marginTop: 1 }}
                />
                <span>{inlineEdit.error || formatErr}</span>
              </div>
            )}

            {/* Footer Controls */}
            <div
              style={{
                display: "flex",
                alignItems: "center",
                justifyContent: "space-between",
                gap: 6,
              }}
            >
              <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
                <button
                  type="button"
                  className="fs-btn compact"
                  disabled={Boolean(inlineEdit.saving)}
                  onClick={() =>
                    setInlineEdit((prev) =>
                      prev
                        ? { ...prev, isNull: !prev.isNull, error: null }
                        : prev
                    )
                  }
                >
                  {inlineEdit.isNull ? t("输入文本") : t("db.setNull")}
                </button>
                {isDateLike && (
                  <button
                    type="button"
                    className="fs-btn compact"
                    disabled={Boolean(inlineEdit.saving)}
                    onClick={() => {
                      const nowStr = new Date()
                        .toISOString()
                        .replace("T", " ")
                        .slice(0, 19);
                      setInlineEdit((prev) =>
                        prev
                          ? { ...prev, isNull: false, val: nowStr, error: null }
                          : prev
                      );
                    }}
                  >
                    <Clock size={11} />
                    <span>{t("db.setNowBtn")}</span>
                  </button>
                )}
                {isJsonLike && !inlineEdit.isNull && (
                  <button
                    type="button"
                    className="fs-btn compact"
                    disabled={Boolean(inlineEdit.saving)}
                    onClick={handleFormatJson}
                  >
                    <Braces size={11} />
                    <span>{t("格式化 JSON")}</span>
                  </button>
                )}
              </div>

              <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
                <button
                  type="button"
                  className="fs-btn compact"
                  disabled={Boolean(inlineEdit.saving)}
                  onClick={() => setInlineEdit(null)}
                >
                  {`${t("common.cancel")} (Esc)`}
                </button>
                <button
                  type="button"
                  className="fs-btn fs-btn-primary compact"
                  disabled={Boolean(inlineEdit.saving)}
                  onClick={() =>
                    void onCommit(inlineEdit.val, inlineEdit.isNull)
                  }
                >
                  {inlineEdit.saving
                    ? t("正在保存…")
                    : `${t("common.save")} (Ctrl+Enter)`}
                </button>
              </div>
            </div>
          </div>,
          document.body
        )}
    </div>
  );
};

export interface BatchSetNullConfirmModalProps {
  open: boolean;
  onClose: () => void;
  session: DbSessionSummary;
  tablePage: DbTablePage;
  selectedCellCoords: { r: number; c: number }[];
  selectedColumnNames: string[];
  loadActiveTablePage: () => Promise<void>;
  onStatusMessage: (msg: string) => void;
}

/**
 * Direct Atomic Snapshot-Verified "将选中 N 格设为 NULL…" Confirmation Modal
 */
export const BatchSetNullConfirmModal: React.FC<
  BatchSetNullConfirmModalProps
> = ({
  open,
  onClose,
  session,
  tablePage,
  selectedCellCoords,
  selectedColumnNames,
  loadActiveTablePage,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [previewSql, setPreviewSql] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);

  const edits: BatchCellEditItem[] = selectedCellCoords.map((pt) => ({
    rowIndex: pt.r,
    colIndex: pt.c,
    isNull: true,
    value: "",
  }));

  useEffect(() => {
    if (!open || edits.length === 0) return;
    setError(null);
    setPreviewSql("");
    void Backend.dbMutateBatchEdit({
      sessionId: session.sessionId,
      snapshotId: tablePage.snapshotId,
      edits,
      apply: false,
    })
      .then(([sql]) => setPreviewSql(sql))
      .catch((e) => setError(String(e)));
  }, [open, session.sessionId, tablePage.snapshotId, selectedCellCoords.length]);

  if (!open) return null;

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{
          width: 460,
          padding: 16,
          display: "flex",
          flexDirection: "column",
          gap: 11,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ fontSize: 15, fontWeight: 600 }}>
          {`${t("将选中的")} ${selectedCellCoords.length} ${t("格设为 NULL")}？`}
        </div>
        <div style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
          {`${t("涉及字段")}：${selectedColumnNames.join(", ")}。${t(
            "将在同一事务中校验原始行快照并原子更新为 NULL。"
          )}`}
        </div>
        {previewSql && (
          <pre
            className="fs-mono"
            style={{
              margin: 0,
              padding: 8,
              borderRadius: 5,
              background: "var(--fs-listing)",
              color: "var(--fs-accent)",
              fontSize: 11,
              maxHeight: 140,
              overflow: "auto",
            }}
          >
            {previewSql}
          </pre>
        )}
        {error && (
          <div style={{ fontSize: 11, color: "var(--fs-error)" }}>{error}</div>
        )}
        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button
            type="button"
            className="fs-btn"
            disabled={busy}
            onClick={onClose}
          >
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            disabled={busy || edits.length === 0}
            onClick={async () => {
              setBusy(true);
              setError(null);
              try {
                await Backend.dbMutateBatchEdit({
                  sessionId: session.sessionId,
                  snapshotId: tablePage.snapshotId,
                  edits,
                  apply: true,
                });
                onClose();
                await loadActiveTablePage();
                onStatusMessage(t("已更新为 NULL"));
              } catch (e) {
                setError(String(e));
              } finally {
                setBusy(false);
              }
            }}
          >
            {busy ? t("正在执行…") : t("确认设为 NULL")}
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};
