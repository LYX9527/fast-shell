import React, { useEffect, useMemo, useRef, useState } from "react";
import { useI18n } from "../../i18n";
import type { DbTablePage } from "../../types";
import { WorkbenchFloatingContextMenu } from "../WorkbenchChrome";
import type { InlineRowDraftState } from "./dbUtils";

export interface DatabaseInlineNewRowProps {
  tablePage: DbTablePage;
  colWidths: Record<number, number>;
  sampledWidths: number[];
  draft: Extract<InlineRowDraftState, { kind: "insert" }>;
  saving: boolean;
  activeCol: number;
  setActiveCol: (col: number) => void;
  onUpdateField: (
    colIdx: number,
    mode: "default" | "value" | "null",
    val: string
  ) => void;
  onCommit: () => Promise<void>;
  onCancel: () => void;
}

/**
 * Navicat-style inline new row (`+`) rendered directly inside `<table className="fs-grid-table">`.
 * Supports `(Default)` / `NULL` placeholders, `Tab` / `Shift+Tab` column navigation,
 * `Enter` immediate save, `Esc` discard, and right-click mode toggles.
 */
export const DatabaseInlineNewRow: React.FC<DatabaseInlineNewRowProps> = ({
  tablePage,
  colWidths,
  sampledWidths,
  draft,
  saving,
  activeCol,
  setActiveCol,
  onUpdateField,
  onCommit,
  onCancel,
}) => {
  const { t } = useI18n();
  const inputRef = useRef<HTMLInputElement | null>(null);
  const [ctxMenu, setCtxMenu] = useState<{
    x: number;
    y: number;
    colIdx: number;
  } | null>(null);

  const writableCols = useMemo(() => {
    const out: number[] = [];
    tablePage.columns.forEach((_, idx) => {
      const flags = tablePage.insertColumnFlags[idx] ?? 7;
      if ((flags & 1) !== 0) out.push(idx);
    });
    return out;
  }, [tablePage.columns, tablePage.insertColumnFlags]);

  useEffect(() => {
    requestAnimationFrame(() => {
      inputRef.current?.focus();
    });
  }, [activeCol]);

  return (
    <>
      <tr
        data-inline-new-row="true"
        style={{
          background: "rgba(122, 162, 247, 0.12)",
        }}
      >
        <td
          className="fs-rownum"
          style={{
            color: "var(--fs-accent)",
            fontWeight: 700,
            boxShadow: "inset 2.5px 0 0 var(--fs-accent)",
            background: "var(--fs-selected)",
          }}
        >
          +
        </td>

        {tablePage.columns.map((_, cIdx) => {
          const w = colWidths[cIdx] ?? sampledWidths[cIdx] ?? 136;
          const flags = tablePage.insertColumnFlags[cIdx] ?? 7;
          const writable = (flags & 1) !== 0;
          const nullable = (flags & 2) !== 0;
          const omittable = (flags & 4) !== 0;
          const field = draft.fields[cIdx] ?? {
            mode: omittable ? "default" : "value",
            val: "",
          };
          const isFocused = writable && activeCol === cIdx;

          const displayLabel =
            field.mode === "default"
              ? "(Default)"
              : field.mode === "null"
              ? "NULL"
              : field.val === "" && omittable
              ? "(Default)"
              : field.val;
          const isPlaceholder =
            field.mode !== "value" || (field.val === "" && omittable);

          return (
            <td
              key={cIdx}
              style={{
                width: w,
                minWidth: w,
                maxWidth: w,
                padding: isFocused ? "1px 3px" : undefined,
                background: isFocused
                  ? "var(--fs-surface)"
                  : "rgba(122, 162, 247, 0.10)",
                boxShadow: isFocused
                  ? "inset 0 0 0 1.5px var(--fs-accent)"
                  : undefined,
              }}
              onMouseDown={(e) => {
                if (e.button !== 0) return;
                e.stopPropagation();
                if (writable && activeCol !== cIdx) {
                  setActiveCol(cIdx);
                }
              }}
              onContextMenu={(e) => {
                e.preventDefault();
                e.stopPropagation();
                if (writable) setActiveCol(cIdx);
                setCtxMenu({ x: e.clientX, y: e.clientY, colIdx: cIdx });
              }}
            >
              {isFocused ? (
                <input
                  ref={inputRef}
                  className="fs-input fs-mono"
                  disabled={saving}
                  style={{
                    height: 20,
                    padding: "0 4px",
                    border: "none",
                    background: "transparent",
                    width: "100%",
                    outline: "none",
                    boxShadow: "none",
                  }}
                  placeholder={
                    field.mode === "null"
                      ? "NULL"
                      : omittable
                      ? "(Default)"
                      : ""
                  }
                  value={field.mode === "value" ? field.val : ""}
                  onChange={(e) =>
                    onUpdateField(cIdx, "value", e.target.value)
                  }
                  onKeyDown={(e) => {
                    e.stopPropagation();
                    if (e.nativeEvent.isComposing) return;
                    if (e.key === "Enter") {
                      e.preventDefault();
                      void onCommit();
                    } else if (e.key === "Escape") {
                      e.preventDefault();
                      onCancel();
                    } else if (e.key === "Tab") {
                      e.preventDefault();
                      if (writableCols.length === 0) return;
                      const pos = writableCols.indexOf(cIdx);
                      const nextPos = e.shiftKey
                        ? (pos - 1 + writableCols.length) % writableCols.length
                        : (pos + 1) % writableCols.length;
                      setActiveCol(writableCols[nextPos]);
                    }
                  }}
                />
              ) : (
                <span
                  style={{
                    color: isPlaceholder ? "var(--fs-muted)" : "var(--fs-ink)",
                    fontStyle: isPlaceholder ? "italic" : "normal",
                  }}
                >
                  {displayLabel}
                </span>
              )}
            </td>
          );
        })}
      </tr>

      {ctxMenu && (
        <WorkbenchFloatingContextMenu
          x={ctxMenu.x}
          y={ctxMenu.y}
          onClose={() => setCtxMenu(null)}
        >
          <button
            type="button"
            className="fs-ctx-item"
            disabled={saving}
            onClick={() => {
              setCtxMenu(null);
              void onCommit();
            }}
          >
            <span>{t("db.saveChanges")}</span>
            <span
              className="fs-mono"
              style={{ fontSize: 10, color: "var(--fs-muted)" }}
            >
              ↩
            </span>
          </button>
          <button
            type="button"
            className="fs-ctx-item"
            disabled={saving}
            onClick={() => {
              setCtxMenu(null);
              onCancel();
            }}
          >
            <span>{t("db.discardChanges")}</span>
            <span
              className="fs-mono"
              style={{ fontSize: 10, color: "var(--fs-muted)" }}
            >
              Esc
            </span>
          </button>
          {(() => {
            const flags = tablePage.insertColumnFlags[ctxMenu.colIdx] ?? 7;
            const writable = (flags & 1) !== 0;
            const nullable = (flags & 2) !== 0;
            const omittable = (flags & 4) !== 0;
            if (!writable || (!nullable && !omittable)) return null;
            return (
              <>
                <div className="fs-ctx-sep" />
                {omittable && (
                  <button
                    type="button"
                    className="fs-ctx-item"
                    onClick={() => {
                      onUpdateField(ctxMenu.colIdx, "default", "");
                      setCtxMenu(null);
                    }}
                  >
                    <span>{t("db.setDefault")}</span>
                  </button>
                )}
                {nullable && (
                  <button
                    type="button"
                    className="fs-ctx-item"
                    onClick={() => {
                      onUpdateField(ctxMenu.colIdx, "null", "");
                      setCtxMenu(null);
                    }}
                  >
                    <span>{t("db.setNull")}</span>
                  </button>
                )}
              </>
            );
          })()}
        </WorkbenchFloatingContextMenu>
      )}
    </>
  );
};
