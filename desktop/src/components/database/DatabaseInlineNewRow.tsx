import React, { useEffect, useMemo, useRef, useState } from "react";
import { useI18n } from "../../i18n";
import type { DbTablePage } from "../../types";
import { WorkbenchFloatingContextMenu } from "../WorkbenchChrome";
import type { StagedInsertRowItem } from "./dbUtils";

export interface DatabaseInlineNewRowProps {
  tablePage: DbTablePage;
  hiddenCols?: Record<number, boolean>;
  colWidths: Record<number, number>;
  sampledWidths: number[];
  rowItem: StagedInsertRowItem;
  allRows: StagedInsertRowItem[];
  isRowFocused: boolean;
  saving: boolean;
  activeCol: number;
  setActiveCol: (col: number) => void;
  onFocusRow: (rowId: string | null, colIdx?: number) => void;
  onUpdateField: (
    colIdx: number,
    mode: "default" | "value" | "null",
    val: string,
    rowId?: string
  ) => void;
  onRemoveRow: (rowId: string) => void;
  onCommitAll: () => Promise<void>;
}

/**
 * Multi-row staged inline new row (`NEW`) rendered directly inside `<table className="fs-grid-table">`.
 * Supports `(Default)` / `NULL` placeholders, `Tab` / `Shift+Tab` across columns & multiple NEW rows,
 * `Enter` confirm cell (keeping row staged), `Esc` unfocus/remove blank, and right-click actions.
 */
export const DatabaseInlineNewRow: React.FC<DatabaseInlineNewRowProps> = ({
  tablePage,
  hiddenCols = {},
  colWidths,
  sampledWidths,
  rowItem,
  allRows,
  isRowFocused,
  saving,
  activeCol,
  setActiveCol,
  onFocusRow,
  onUpdateField,
  onRemoveRow,
  onCommitAll,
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
      if (hiddenCols[idx]) return;
      const flags = tablePage.insertColumnFlags[idx] ?? 7;
      if ((flags & 1) !== 0) out.push(idx);
    });
    return out;
  }, [tablePage.columns, tablePage.insertColumnFlags, hiddenCols]);

  const isUntouchedBlank = useMemo(() => {
    return Object.values(rowItem.fields).every(
      (f) => f.mode === "default" || (f.mode === "value" && f.val === "")
    );
  }, [rowItem.fields]);

  useEffect(() => {
    if (!isRowFocused) return;
    requestAnimationFrame(() => {
      inputRef.current?.focus();
    });
  }, [isRowFocused, activeCol]);

  return (
    <>
      <tr
        data-inline-new-row="true"
        style={{
          background: "rgba(115, 218, 202, 0.10)",
        }}
      >
        <td
          className="fs-rownum"
          style={{
            position: "sticky",
            left: 0,
            zIndex: 2,
            color: "var(--fs-good)",
            fontWeight: 700,
            fontSize: 9.5,
            boxShadow: "inset 2.5px 0 0 var(--fs-good)",
            background: isRowFocused
              ? "var(--fs-selected)"
              : "var(--fs-surface)",
          }}
          title="右键可移除此新增草稿行"
          onContextMenu={(e) => {
            e.preventDefault();
            e.stopPropagation();
            setCtxMenu({ x: e.clientX, y: e.clientY, colIdx: writableCols[0] ?? 0 });
          }}
        >
          NEW
        </td>

        {tablePage.columns.map((_, cIdx) => {
          if (hiddenCols[cIdx]) return null;
          const w = colWidths[cIdx] ?? sampledWidths[cIdx] ?? 136;
          const flags = tablePage.insertColumnFlags[cIdx] ?? 7;
          const writable = (flags & 1) !== 0;
          const nullable = (flags & 2) !== 0;
          const omittable = (flags & 4) !== 0;
          const field = rowItem.fields[cIdx] ?? {
            mode: omittable ? "default" : "value",
            val: "",
          };
          const isFocused = isRowFocused && writable && activeCol === cIdx;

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
                  : "rgba(115, 218, 202, 0.08)",
                boxShadow: isFocused
                  ? "inset 0 0 0 1.5px var(--fs-accent)"
                  : undefined,
              }}
              onMouseDown={(e) => {
                if (e.button !== 0) return;
                e.stopPropagation();
                if (writable) {
                  setActiveCol(cIdx);
                  onFocusRow(rowItem.id, cIdx);
                }
              }}
              onContextMenu={(e) => {
                e.preventDefault();
                e.stopPropagation();
                if (writable) {
                  setActiveCol(cIdx);
                  onFocusRow(rowItem.id, cIdx);
                }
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
                    onUpdateField(cIdx, "value", e.target.value, rowItem.id)
                  }
                  onKeyDown={(e) => {
                    e.stopPropagation();
                    if (e.nativeEvent.isComposing) return;
                    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "s") {
                      e.preventDefault();
                      void onCommitAll();
                    } else if (e.key === "Enter") {
                      e.preventDefault();
                      onFocusRow(null);
                    } else if (e.key === "Escape") {
                      e.preventDefault();
                      if (isUntouchedBlank) {
                        onRemoveRow(rowItem.id);
                      } else {
                        onFocusRow(null);
                      }
                    } else if (e.key === "Tab") {
                      e.preventDefault();
                      if (writableCols.length === 0) return;
                      const pos = writableCols.indexOf(cIdx);
                      const nextPos = pos + (e.shiftKey ? -1 : 1);
                      if (nextPos >= 0 && nextPos < writableCols.length) {
                        setActiveCol(writableCols[nextPos]);
                        onFocusRow(rowItem.id, writableCols[nextPos]);
                      } else {
                        const rowIdx = allRows.findIndex((r) => r.id === rowItem.id);
                        const nextRowIdx = rowIdx + (e.shiftKey ? -1 : 1);
                        if (nextRowIdx >= 0 && nextRowIdx < allRows.length) {
                          const targetCol = e.shiftKey
                            ? writableCols[writableCols.length - 1]
                            : writableCols[0];
                          setActiveCol(targetCol);
                          onFocusRow(allRows[nextRowIdx].id, targetCol);
                        } else {
                          onFocusRow(null);
                        }
                      }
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
              void onCommitAll();
            }}
          >
            <span>提交全部更改</span>
            <span
              className="fs-mono"
              style={{ fontSize: 10, color: "var(--fs-muted)" }}
            >
              ⌘S
            </span>
          </button>
          <button
            type="button"
            className="fs-ctx-item"
            disabled={saving}
            onClick={() => {
              setCtxMenu(null);
              onRemoveRow(rowItem.id);
            }}
          >
            <span>移除此新增行</span>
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
                      onUpdateField(ctxMenu.colIdx, "default", "", rowItem.id);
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
                      onUpdateField(ctxMenu.colIdx, "null", "", rowItem.id);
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
