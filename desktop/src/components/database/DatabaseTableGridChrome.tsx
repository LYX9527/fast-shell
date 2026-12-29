import React, { useCallback, useEffect, useState } from "react";
import {
  ArrowDown,
  ArrowUp,
  ArrowUpDown,
  Columns3,
  Search,
  X,
} from "lucide-react";
import { useI18n } from "../../i18n";
import type {
  DbColumnInfo,
  DbSortRule,
  DbTablePage,
} from "../../types";
import { WorkbenchMenuButton } from "../common/WorkbenchControls";
import {
  type ActiveCellEditState,
  type CellSelectionBox,
  columnTypeBadgeSymbol,
  type InlineRowDraftState,
  type NormalizedSelectionBox,
  type StagedGridBatchEditState,
} from "./dbUtils";

export interface UseDatabaseGridKeyboardCaptureOptions {
  tablePage: DbTablePage | null;
  gridContainerRef: React.RefObject<HTMLDivElement>;
  captureInputRef: React.RefObject<HTMLInputElement>;
  gridFindInputRef: React.RefObject<HTMLInputElement>;
  shouldCaptureSelectionInput: boolean;
  selBox: CellSelectionBox | null;
  setSelBox: (next: CellSelectionBox | null) => void;
  selectedCellCoords: { r: number; c: number }[];
  isDraggingSel: boolean;
  setIsDraggingSel: (v: boolean) => void;
  inlineRowDraft: InlineRowDraftState | null;
  stagedBatchEdit: StagedGridBatchEditState | null;
  hasPendingInlineChanges: boolean;
  onStageSelectionEdit: (val: string, isNull: boolean) => void;
  onCommitInlineChanges: () => Promise<void>;
  onDiscardInlineChanges: () => void;
  onStartInsertRowDraft: () => void;
  copySelectionToClipboard: (includeHeader?: boolean) => Promise<void>;
  handleSmartPaste: () => Promise<void>;
  openCellEditor: (
    r: number,
    c: number,
    forceExpand?: boolean,
    anchorEl?: HTMLElement | null
  ) => void;
  setShowGridFind: React.Dispatch<React.SetStateAction<boolean>>;
  setGridCtxMenu: (
    pos: { x: number; y: number; r?: number; c?: number } | null
  ) => void;
  setHeaderCtxMenu: React.Dispatch<
    React.SetStateAction<{ x: number; y: number; colIdx: number } | null>
  >;
}

export function useDatabaseGridKeyboardCapture({
  tablePage,
  gridContainerRef,
  captureInputRef,
  gridFindInputRef,
  shouldCaptureSelectionInput,
  selBox,
  setSelBox,
  selectedCellCoords,
  isDraggingSel,
  setIsDraggingSel,
  inlineRowDraft,
  stagedBatchEdit,
  hasPendingInlineChanges,
  onStageSelectionEdit,
  onCommitInlineChanges,
  onDiscardInlineChanges,
  onStartInsertRowDraft,
  copySelectionToClipboard,
  handleSmartPaste,
  openCellEditor,
  setShowGridFind,
  setGridCtxMenu,
  setHeaderCtxMenu,
}: UseDatabaseGridKeyboardCaptureOptions) {
  const [captureInputPos, setCaptureInputPos] = useState<{
    left: number;
    top: number;
  }>({ left: 16, top: 16 });

  const focusSelectionCapture = useCallback(() => {
    requestAnimationFrame(() => {
      if (captureInputRef.current) {
        captureInputRef.current.focus({ preventScroll: true });
      } else {
        gridContainerRef.current?.focus({ preventScroll: true });
      }
    });
  }, [captureInputRef, gridContainerRef]);

  // Position invisible IME capture input at active selection cell and ensure focus after click or drag mouseup
  useEffect(() => {
    if (!shouldCaptureSelectionInput || !selBox) return;
    const td = gridContainerRef.current?.querySelector(
      `td[data-grid-cell="${selBox.r2}-${selBox.c2}"]`
    ) as HTMLElement | null;
    if (td) {
      const rect = td.getBoundingClientRect();
      setCaptureInputPos({
        left: Math.max(8, Math.min(rect.left, window.innerWidth - 40)),
        top: Math.max(8, Math.min(rect.bottom - 2, window.innerHeight - 30)),
      });
    }
    focusSelectionCapture();
  }, [
    shouldCaptureSelectionInput,
    selBox?.r1,
    selBox?.c1,
    selBox?.r2,
    selBox?.c2,
    isDraggingSel,
    gridContainerRef,
    focusSelectionCapture,
  ]);

  useEffect(() => {
    if (!isDraggingSel) return;
    const onGlobalUp = () => {
      setIsDraggingSel(false);
      focusSelectionCapture();
    };
    window.addEventListener("mouseup", onGlobalUp);
    return () => window.removeEventListener("mouseup", onGlobalUp);
  }, [isDraggingSel, setIsDraggingSel, focusSelectionCapture]);

  // Scroll inline new row into view when opened
  useEffect(() => {
    if (inlineRowDraft?.kind !== "insert") return;
    requestAnimationFrame(() => {
      const tr = gridContainerRef.current?.querySelector(
        `tr[data-inline-new-row="true"]`
      );
      tr?.scrollIntoView({ block: "nearest" });
    });
  }, [inlineRowDraft?.kind, gridContainerRef]);

  const scrollCellIntoView = (r: number, c: number) => {
    requestAnimationFrame(() => {
      const cellEl = gridContainerRef.current?.querySelector(
        `td[data-grid-cell="${r}-${c}"]`
      );
      cellEl?.scrollIntoView({ block: "nearest", inline: "nearest" });
    });
  };

  const handleGridNavigationOrShortcut = (
    e: React.KeyboardEvent<HTMLElement>
  ): boolean => {
    if (e.nativeEvent.isComposing) return false;
    if (!tablePage || tablePage.columns.length === 0) return false;

    const rowCount = tablePage.rows.length;
    const colCount = tablePage.columns.length;
    const mod = e.metaKey || e.ctrlKey;

    if (mod && e.key.toLowerCase() === "f") {
      e.preventDefault();
      setShowGridFind(true);
      requestAnimationFrame(() => gridFindInputRef.current?.focus());
      return true;
    }
    if (mod && e.key.toLowerCase() === "s" && hasPendingInlineChanges) {
      e.preventDefault();
      void onCommitInlineChanges();
      return true;
    }
    if (mod && e.key.toLowerCase() === "n" && tablePage.canInsert) {
      e.preventDefault();
      onStartInsertRowDraft();
      return true;
    }
    if (mod && e.key.toLowerCase() === "a" && rowCount > 0) {
      e.preventDefault();
      setSelBox({ r1: 0, c1: 0, r2: rowCount - 1, c2: colCount - 1 });
      return true;
    }
    if (mod && e.key.toLowerCase() === "c" && selBox) {
      e.preventDefault();
      void copySelectionToClipboard(e.shiftKey);
      return true;
    }
    if (mod && e.key.toLowerCase() === "v") {
      e.preventDefault();
      void handleSmartPaste();
      return true;
    }
    if (e.key === "Escape") {
      e.preventDefault();
      setSelBox(null);
      setGridCtxMenu(null);
      setHeaderCtxMenu(null);
      return true;
    }
    if (e.key === "Enter") {
      if (selBox && selectedCellCoords.length === 1) {
        e.preventDefault();
        const { r, c } = selectedCellCoords[0];
        const tdEl = gridContainerRef.current?.querySelector(
          `td[data-grid-cell="${r}-${c}"]`
        ) as HTMLElement | null;
        openCellEditor(r, c, false, tdEl);
        return true;
      }
      return false;
    }
    if (e.key === "Tab" && selBox && rowCount > 0) {
      e.preventDefault();
      const step = e.shiftKey ? -1 : 1;
      let nextR = selBox.r2;
      let nextC = selBox.c2 + step;
      if (nextC < 0) {
        nextR = Math.max(0, nextR - 1);
        nextC = colCount - 1;
      } else if (nextC >= colCount) {
        nextR = Math.min(rowCount - 1, nextR + 1);
        nextC = 0;
      }
      setSelBox({ r1: nextR, c1: nextC, r2: nextR, c2: nextC });
      scrollCellIntoView(nextR, nextC);
      return true;
    }
    if (e.key === "F2" && selBox && selectedCellCoords.length === 1) {
      e.preventDefault();
      const { r, c } = selectedCellCoords[0];
      const tdEl = gridContainerRef.current?.querySelector(
        `td[data-grid-cell="${r}-${c}"]`
      ) as HTMLElement | null;
      openCellEditor(r, c, false, tdEl);
      return true;
    }
    if (
      e.key === "Delete" &&
      !stagedBatchEdit &&
      selBox &&
      tablePage.snapshotId !== 0
    ) {
      e.preventDefault();
      onStageSelectionEdit("", true);
      return true;
    }
    if (
      e.key === "Backspace" &&
      !stagedBatchEdit &&
      !mod &&
      selBox &&
      tablePage.snapshotId !== 0
    ) {
      e.preventDefault();
      onStageSelectionEdit("", false);
      return true;
    }
    if (
      ["ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight"].includes(e.key) &&
      rowCount > 0
    ) {
      e.preventDefault();
      const dr = e.key === "ArrowUp" ? -1 : e.key === "ArrowDown" ? 1 : 0;
      const dc = e.key === "ArrowLeft" ? -1 : e.key === "ArrowRight" ? 1 : 0;
      if (!selBox) {
        setSelBox({ r1: 0, c1: 0, r2: 0, c2: 0 });
        scrollCellIntoView(0, 0);
        return true;
      }
      const nextR = Math.max(0, Math.min(rowCount - 1, selBox.r2 + dr));
      const nextC = Math.max(0, Math.min(colCount - 1, selBox.c2 + dc));
      if (e.shiftKey) {
        setSelBox({ ...selBox, r2: nextR, c2: nextC });
      } else {
        setSelBox({ r1: nextR, c1: nextC, r2: nextR, c2: nextC });
      }
      scrollCellIntoView(nextR, nextC);
      return true;
    }
    return false;
  };

  return {
    captureInputPos,
    focusSelectionCapture,
    handleGridNavigationOrShortcut,
  };
}

export interface DatabaseGridFindAndColumnsBarProps {
  tablePage: DbTablePage | null;
  captureInputRef: React.RefObject<HTMLInputElement>;
  captureInputPos: { left: number; top: number };
  shouldCaptureSelectionInput: boolean;
  stagedBatchEdit: StagedGridBatchEditState | null;
  onStageSelectionEdit: (val: string, isNull: boolean) => void;
  handleGridNavigationOrShortcut: (
    e: React.KeyboardEvent<HTMLElement>
  ) => boolean;
  showGridFind: boolean;
  setShowGridFind: React.Dispatch<React.SetStateAction<boolean>>;
  gridFindQuery: string;
  setGridFindQuery: React.Dispatch<React.SetStateAction<string>>;
  gridFindInputRef: React.RefObject<HTMLInputElement>;
  hiddenCols: Record<number, boolean>;
  setHiddenCols: React.Dispatch<React.SetStateAction<Record<number, boolean>>>;
}

export const DatabaseGridFindAndColumnsBar: React.FC<
  DatabaseGridFindAndColumnsBarProps
> = ({
  tablePage,
  captureInputRef,
  captureInputPos,
  shouldCaptureSelectionInput,
  stagedBatchEdit,
  onStageSelectionEdit,
  handleGridNavigationOrShortcut,
  showGridFind,
  setShowGridFind,
  gridFindQuery,
  setGridFindQuery,
  gridFindInputRef,
  hiddenCols,
  setHiddenCols,
}) => {
  const { t } = useI18n();
  if (!tablePage) return null;

  return (
    <>
      {/* Always-mounted active-cell-anchored input for direct keyboard & Chinese Pinyin IME inline multi-cell typing */}
      <input
        ref={captureInputRef}
        type="text"
        aria-hidden="true"
        tabIndex={-1}
        readOnly={!shouldCaptureSelectionInput}
        value={
          stagedBatchEdit &&
          !stagedBatchEdit.isNull &&
          !stagedBatchEdit.cellOverrides
            ? stagedBatchEdit.value
            : ""
        }
        onChange={(e) => {
          if (!shouldCaptureSelectionInput) return;
          onStageSelectionEdit(e.target.value, false);
        }}
        onKeyDown={(e) => {
          if (handleGridNavigationOrShortcut(e)) {
            e.stopPropagation();
          }
        }}
        style={{
          position: "fixed",
          left: captureInputPos.left,
          top: captureInputPos.top,
          width: 2,
          height: 2,
          opacity: 0,
          pointerEvents: "none",
          border: "none",
          padding: 0,
          margin: 0,
          zIndex: -1,
        }}
      />

      {tablePage.columns.length > 0 && (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            gap: 6,
            padding: "3px 8px",
            borderBottom: "1px solid var(--fs-track)",
            background: "var(--fs-surface)",
            fontSize: 11,
          }}
        >
          <div
            style={{ display: "flex", alignItems: "center", gap: 6, flex: 1 }}
          >
            <button
              type="button"
              className={`fs-btn compact ${
                showGridFind ? "fs-btn-primary" : ""
              }`}
              onClick={() => {
                setShowGridFind((v) => !v);
                requestAnimationFrame(() => gridFindInputRef.current?.focus());
              }}
            >
              <Search size={11} />
              <span>Ctrl+F</span>
            </button>
            {showGridFind && (
              <div
                className="fs-field-box"
                style={{ height: 23, width: 220, padding: "0 6px", gap: 4 }}
              >
                <input
                  ref={gridFindInputRef}
                  value={gridFindQuery}
                  placeholder={t("db.gridSearchPlaceholder")}
                  onChange={(e) => setGridFindQuery(e.target.value)}
                  onKeyDown={(e) => {
                    if (e.key === "Escape") {
                      setGridFindQuery("");
                      setShowGridFind(false);
                    }
                  }}
                  style={{ fontSize: 11 }}
                />
                {gridFindQuery && (
                  <button
                    type="button"
                    className="fs-btn-icon sm"
                    style={{ width: 15, height: 15 }}
                    onClick={() => setGridFindQuery("")}
                  >
                    <X size={10} />
                  </button>
                )}
              </div>
            )}
          </div>

          <WorkbenchMenuButton
            ariaLabel={t("db.columnVisibility")}
            align="right"
            className="fs-btn compact"
            items={tablePage.columns.map((col, idx) => ({
              label: col,
              checked: !hiddenCols[idx],
              keepOpen: true,
              onClick: () =>
                setHiddenCols((prev) => ({ ...prev, [idx]: !prev[idx] })),
            }))}
          >
            <Columns3 size={11} />
            <span>{t("db.columnVisibility")}</span>
          </WorkbenchMenuButton>
        </div>
      )}
    </>
  );
};

export interface DatabaseTableGridHeaderProps {
  tablePage: DbTablePage;
  hiddenCols: Record<number, boolean>;
  sorts: DbSortRule[];
  setSorts: (next: DbSortRule[]) => void;
  colWidths: Record<number, number>;
  setColWidths: React.Dispatch<React.SetStateAction<Record<number, number>>>;
  sampledWidths: number[];
  colMetaByIndex: Array<DbColumnInfo | undefined>;
  hasAnyColumnComment: boolean;
  stickyPkLeftByCol: Record<number, number>;
  normalizedBox: NormalizedSelectionBox | null;
  selBox: CellSelectionBox | null;
  setSelBox: (next: CellSelectionBox | null) => void;
  inlineRowDraft: InlineRowDraftState | null;
  activeInsertCol: number;
  stagedBatchEdit: StagedGridBatchEditState | null;
  hasPendingInlineChanges: boolean;
  onDiscardInlineChanges: () => void;
  setInlineEdit: React.Dispatch<
    React.SetStateAction<ActiveCellEditState | null>
  >;
  setGridCtxMenu: (
    pos: { x: number; y: number; r?: number; c?: number } | null
  ) => void;
  setHeaderCtxMenu: React.Dispatch<
    React.SetStateAction<{ x: number; y: number; colIdx: number } | null>
  >;
  focusSelectionCapture: () => void;
  loadActiveTablePage: () => Promise<void>;
}

export const DatabaseTableGridHeader: React.FC<
  DatabaseTableGridHeaderProps
> = ({
  tablePage,
  hiddenCols,
  sorts,
  setSorts,
  colWidths,
  setColWidths,
  sampledWidths,
  colMetaByIndex,
  hasAnyColumnComment,
  stickyPkLeftByCol,
  normalizedBox,
  selBox,
  setSelBox,
  inlineRowDraft,
  activeInsertCol,
  stagedBatchEdit,
  hasPendingInlineChanges,
  onDiscardInlineChanges,
  setInlineEdit,
  setGridCtxMenu,
  setHeaderCtxMenu,
  focusSelectionCapture,
  loadActiveTablePage,
}) => {
  const { t } = useI18n();

  return (
    <thead>
      <tr>
        <th
          className="fs-rownum-hdr"
          style={{
            verticalAlign: "middle",
            position: "sticky",
            left: 0,
            zIndex: 5,
            width: 44,
            minWidth: 44,
            background: "var(--fs-surface)",
          }}
        >
          #
        </th>
        {tablePage.columns.map((colName, cIdx) => {
          if (hiddenCols[cIdx]) return null;
          const activeSort = sorts.find((s) => s.column === cIdx);
          const w = colWidths[cIdx] ?? sampledWidths[cIdx] ?? 136;
          const meta = colMetaByIndex[cIdx];
          const stickyLeft = stickyPkLeftByCol[cIdx];
          const colSelected =
            (normalizedBox != null &&
              cIdx >= normalizedBox.minC &&
              cIdx <= normalizedBox.maxC) ||
            (inlineRowDraft?.kind === "insert" && activeInsertCol === cIdx);

          return (
            <th
              key={cIdx}
              style={{
                width: w,
                minWidth: w,
                maxWidth: w,
                position: "sticky",
                left: stickyLeft,
                zIndex: stickyLeft !== undefined ? 4 : 2,
                paddingTop: meta ? 5 : undefined,
                paddingBottom: meta ? 5 : undefined,
                paddingRight: 8,
                overflow: "hidden",
                textOverflow: "ellipsis",
                background: colSelected
                  ? "var(--fs-selected)"
                  : "var(--fs-surface)",
                borderRight:
                  stickyLeft !== undefined
                    ? "1px solid var(--fs-accent)"
                    : undefined,
                boxShadow: colSelected
                  ? "inset 0 -2px 0 var(--fs-accent)"
                  : undefined,
              }}
              title={
                meta
                  ? meta.comment
                    ? `${colName} (${meta.dataType})\n${meta.comment}`
                    : `${colName} (${meta.dataType})`
                  : colName
              }
              onMouseDown={(e) => {
                if (e.button !== 0) return;
                e.preventDefault();
              }}
              onClick={(e) => {
                if (tablePage.rows.length === 0) return;
                setInlineEdit(null);
                const anchorCol = e.shiftKey && selBox ? selBox.c1 : cIdx;
                setSelBox({
                  r1: 0,
                  c1: anchorCol,
                  r2: tablePage.rows.length - 1,
                  c2: cIdx,
                });
                focusSelectionCapture();
              }}
              onContextMenu={(e) => {
                e.preventDefault();
                e.stopPropagation();
                setGridCtxMenu(null);
                setHeaderCtxMenu({
                  x: e.clientX,
                  y: e.clientY,
                  colIdx: cIdx,
                });
              }}
            >
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 4,
                  minWidth: 0,
                }}
              >
                <div
                  style={{
                    flex: 1,
                    display: "flex",
                    flexDirection: "column",
                    gap: 2,
                    minWidth: 0,
                  }}
                >
                  <div
                    style={{
                      fontWeight: 600,
                      color: activeSort ? "var(--fs-accent)" : "var(--fs-ink)",
                      overflow: "hidden",
                      textOverflow: "ellipsis",
                      whiteSpace: "nowrap",
                    }}
                  >
                    {colName}
                  </div>

                  {meta && (
                    <div
                      className="fs-mono"
                      style={{
                        fontSize: 10,
                        fontWeight: 500,
                        color: "var(--fs-accent)",
                        opacity: 0.9,
                        display: "flex",
                        alignItems: "center",
                        gap: 4,
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      <span style={{ fontWeight: 700, fontSize: 9.5 }}>
                        {columnTypeBadgeSymbol(meta.dataType)}
                      </span>
                      <span
                        style={{
                          overflow: "hidden",
                          textOverflow: "ellipsis",
                        }}
                      >
                        {meta.dataType}
                      </span>
                    </div>
                  )}

                  {hasAnyColumnComment && (
                    <div
                      style={{
                        fontSize: 10,
                        fontWeight: 400,
                        color: "var(--fs-muted)",
                        minHeight: 13,
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      {meta?.comment || "\u00A0"}
                    </div>
                  )}
                </div>

                <button
                  type="button"
                  className="fs-btn-icon sm"
                  title={t("按此列排序")}
                  onMouseDown={(ev) => {
                    ev.stopPropagation();
                    ev.preventDefault();
                  }}
                  onClick={(ev) => {
                    ev.stopPropagation();
                    if (hasPendingInlineChanges) return;
                    const nextSorts: DbSortRule[] = !activeSort
                      ? [{ column: cIdx, ascending: true }]
                      : activeSort.ascending
                      ? [{ column: cIdx, ascending: false }]
                      : [];
                    setSorts(nextSorts);
                    setTimeout(() => void loadActiveTablePage(), 0);
                  }}
                  style={{
                    width: 22,
                    height: 22,
                    flexShrink: 0,
                    color: activeSort ? "var(--fs-accent)" : "var(--fs-muted)",
                    background: activeSort
                      ? "rgba(122, 162, 247, 0.14)"
                      : "transparent",
                  }}
                >
                  {!activeSort ? (
                    <ArrowUpDown size={11} />
                  ) : activeSort.ascending ? (
                    <ArrowUp size={11} strokeWidth={2.4} />
                  ) : (
                    <ArrowDown size={11} strokeWidth={2.4} />
                  )}
                </button>
              </div>

              <span
                title={t("拖动调整列宽，双击重置")}
                onClick={(ev) => ev.stopPropagation()}
                onDoubleClick={(ev) => {
                  ev.stopPropagation();
                  setColWidths((prev) => {
                    const next = { ...prev };
                    delete next[cIdx];
                    return next;
                  });
                }}
                onMouseDown={(ev) => {
                  ev.stopPropagation();
                  ev.preventDefault();
                  const startX = ev.clientX;
                  const startW = w;
                  const onMove = (me: MouseEvent) => {
                    const nw = Math.max(
                      64,
                      Math.min(680, startW + (me.clientX - startX))
                    );
                    setColWidths((prev) => ({
                      ...prev,
                      [cIdx]: nw,
                    }));
                  };
                  const onUp = () => {
                    window.removeEventListener("mousemove", onMove);
                    window.removeEventListener("mouseup", onUp);
                  };
                  window.addEventListener("mousemove", onMove);
                  window.addEventListener("mouseup", onUp);
                }}
                style={{
                  position: "absolute",
                  top: 0,
                  right: 0,
                  bottom: 0,
                  width: 5,
                  cursor: "col-resize",
                }}
              />
            </th>
          );
        })}
      </tr>
    </thead>
  );
};
