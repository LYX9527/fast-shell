import React, { useEffect, useMemo, useRef, useState } from "react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  DbColumnInfo,
  DbFilterRule,
  DbObjectEntry,
  DbSessionSummary,
  DbSortRule,
  DbTablePage,
} from "../../types";
import { DatabaseCellEditorPopover } from "./DatabaseCellEditorPopover";
import { DatabaseColumnHeaderContextMenu } from "./DatabaseGridMenus";
import { DatabaseInlineNewRow } from "./DatabaseInlineNewRow";
import {
  DatabaseGridFindAndColumnsBar,
  DatabaseTableGridHeader,
  useDatabaseGridKeyboardCapture,
} from "./DatabaseTableGridChrome";
import {
  DatabaseRulesEditor,
  DatabaseTableFooter,
  DatabaseTableToolbar,
} from "./DatabaseTableRulesAndFooter";
import {
  type ActiveCellEditState,
  type CellSelectionBox,
  type InlineRowDraftState,
  type NormalizedSelectionBox,
  sampleGridColumnWidths,
  type StagedGridBatchEditState,
  type TableMaintAction,
} from "./dbUtils";

export interface ForeignKeyJumpTarget {
  refSchema: string;
  refTable: string;
  refColumn: string;
  columns?: string[];
  refColumns?: string[];
}

export interface DatabaseTableGridViewProps {
  session: DbSessionSummary;
  activeObject: DbObjectEntry;
  tablePage: DbTablePage | null;
  tableColumns: DbColumnInfo[];
  pageLoading: boolean;
  mutationBusy: boolean;
  readOnlyLocked?: boolean;
  fkByColumn?: Record<string, ForeignKeyJumpTarget>;
  onJumpForeignKey?: (fk: ForeignKeyJumpTarget, rowIndex: number) => void;
  showValueInspector?: boolean;
  onToggleValueInspector?: () => void;
  onInspectCell?: (rowIndex: number, colIndex: number) => void;
  onOpenDesignTable?: () => void;
  onOpenExportTable?: () => void;
  onOpenImportTable?: () => void;
  pageOffset: number;
  pageSize: number;
  setPageOffset: (offset: number) => void;
  setPageSize: (size: number) => void;
  showFilterBar: boolean;
  setShowFilterBar: React.Dispatch<React.SetStateAction<boolean>>;
  filters: DbFilterRule[];
  setFilters: (next: DbFilterRule[]) => void;
  sorts: DbSortRule[];
  setSorts: (next: DbSortRule[]) => void;
  matchAny: boolean;
  setMatchAny: (next: boolean) => void;
  selBox: CellSelectionBox | null;
  setSelBox: (next: CellSelectionBox | null) => void;
  normalizedBox: NormalizedSelectionBox | null;
  isDraggingSel: boolean;
  setIsDraggingSel: (v: boolean) => void;
  inlineEdit: ActiveCellEditState | null;
  setInlineEdit: React.Dispatch<
    React.SetStateAction<ActiveCellEditState | null>
  >;
  stagedBatchEdit: StagedGridBatchEditState | null;
  onStageSelectionEdit: (val: string, isNull: boolean) => void;
  hasPendingInlineChanges: boolean;
  onCommitInlineChanges: () => Promise<void>;
  onDiscardInlineChanges: () => void;
  setGridCtxMenu: (
    pos: { x: number; y: number; r?: number; c?: number } | null
  ) => void;
  inlineRowDraft: InlineRowDraftState | null;
  activeInsertCol: number;
  setActiveInsertCol: (col: number) => void;
  onUpdateInsertField: (
    colIdx: number,
    mode: "default" | "value" | "null",
    val: string
  ) => void;
  selectedCellCoords: { r: number; c: number }[];
  selectedRowIndices: number[];
  copySelectionToClipboard: (includeHeader?: boolean) => Promise<void>;
  handleSmartPaste: () => Promise<void>;
  onStartInsertRowDraft: () => void;
  onRequestDeleteRows: () => void;
  openTableMaint: (
    action: TableMaintAction,
    rawTarget?: string,
    colName?: string
  ) => void;
  loadActiveTablePage: () => Promise<void>;
  onDbError: (err: unknown) => void;
  onStatusMessage: (msg: string) => void;
}

export const DatabaseTableGridView: React.FC<DatabaseTableGridViewProps> = ({
  session,
  activeObject,
  tablePage,
  tableColumns,
  pageLoading,
  mutationBusy,
  readOnlyLocked = false,
  fkByColumn = {},
  onJumpForeignKey,
  showValueInspector = false,
  onToggleValueInspector,
  onInspectCell,
  onOpenDesignTable,
  onOpenExportTable,
  onOpenImportTable,
  pageOffset,
  pageSize,
  setPageOffset,
  setPageSize,
  showFilterBar,
  setShowFilterBar,
  filters,
  setFilters,
  sorts,
  setSorts,
  matchAny,
  setMatchAny,
  selBox,
  setSelBox,
  normalizedBox,
  isDraggingSel,
  setIsDraggingSel,
  inlineEdit,
  setInlineEdit,
  stagedBatchEdit,
  onStageSelectionEdit,
  hasPendingInlineChanges,
  onCommitInlineChanges,
  onDiscardInlineChanges,
  setGridCtxMenu,
  inlineRowDraft,
  activeInsertCol,
  setActiveInsertCol,
  onUpdateInsertField,
  selectedCellCoords,
  selectedRowIndices,
  copySelectionToClipboard,
  handleSmartPaste,
  onStartInsertRowDraft,
  onRequestDeleteRows,
  openTableMaint,
  loadActiveTablePage,
  onDbError,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const gridContainerRef = useRef<HTMLDivElement | null>(null);
  const captureInputRef = useRef<HTMLInputElement | null>(null);
  const [colWidths, setColWidths] = useState<Record<number, number>>({});
  const [hiddenCols, setHiddenCols] = useState<Record<number, boolean>>({});
  const [showGridFind, setShowGridFind] = useState(false);
  const [gridFindQuery, setGridFindQuery] = useState("");
  const gridFindInputRef = useRef<HTMLInputElement | null>(null);
  const [headerCtxMenu, setHeaderCtxMenu] = useState<{
    x: number;
    y: number;
    colIdx: number;
  } | null>(null);

  useEffect(() => {
    setColWidths({});
    setHiddenCols({});
    setHeaderCtxMenu(null);
  }, [activeObject.handle, activeObject.name]);

  useEffect(() => {
    if (!headerCtxMenu) return;
    const close = () => setHeaderCtxMenu(null);
    window.addEventListener("mousedown", close);
    return () => window.removeEventListener("mousedown", close);
  }, [headerCtxMenu]);

  const sampledWidths = useMemo(
    () =>
      tablePage && tablePage.columns.length > 0
        ? sampleGridColumnWidths(
            tablePage.columns,
            tablePage.rows,
            tableColumns
          )
        : [],
    [tablePage, tableColumns]
  );

  const colMetaByIndex = useMemo(() => {
    if (!tablePage || tableColumns.length === 0) return [];
    return tablePage.columns.map(
      (name, idx) =>
        tableColumns.find((c) => c.name === name) ?? tableColumns[idx]
    );
  }, [tablePage, tableColumns]);

  const hasAnyColumnComment = useMemo(
    () => colMetaByIndex.some((c) => Boolean(c?.comment?.trim())),
    [colMetaByIndex]
  );

  const stickyPkLeftByCol = useMemo(() => {
    const map: Record<number, number> = {};
    if (!tablePage) return map;
    let runningLeft = 44; // width of sticky `#` row-number column
    tablePage.columns.forEach((_, cIdx) => {
      if (hiddenCols[cIdx]) return;
      const meta = colMetaByIndex[cIdx];
      const isPk =
        Boolean(meta?.isPrimaryKey || meta?.primaryKey) ||
        ((tablePage.insertColumnFlags[cIdx] ?? 0) & 4) !== 0;
      if (isPk) {
        map[cIdx] = runningLeft;
        runningLeft += colWidths[cIdx] ?? sampledWidths[cIdx] ?? 136;
      }
    });
    return map;
  }, [tablePage, colMetaByIndex, hiddenCols, colWidths, sampledWidths]);

  const stagedKeySet = useMemo(() => {
    const s = new Set<string>();
    if (stagedBatchEdit) {
      for (const item of stagedBatchEdit.coords) {
        s.add(`${item.r}-${item.c}`);
      }
    }
    return s;
  }, [stagedBatchEdit]);

  const dirtyRowSet = useMemo(() => {
    const s = new Set<number>();
    if (stagedBatchEdit) {
      for (const item of stagedBatchEdit.coords) {
        s.add(item.r);
      }
    }
    if (inlineEdit) {
      s.add(inlineEdit.r);
    }
    return s;
  }, [stagedBatchEdit, inlineEdit]);

  const shouldCaptureSelectionInput =
    Boolean(selBox) &&
    !readOnlyLocked &&
    !inlineEdit &&
    inlineRowDraft?.kind !== "insert" &&
    !mutationBusy;

  const openCellEditor = (
    r: number,
    c: number,
    forceExpand = false,
    anchorEl?: HTMLElement | null
  ) => {
    if (!tablePage || mutationBusy || readOnlyLocked) return;
    const canEdit = tablePage.editableCells[r]?.[c] ?? false;
    if (!canEdit) return;
    const cell = tablePage.rows[r]?.[c];
    if (!cell || cell.kind === 4) return;
    const rawVal = cell.kind === 2 ? "" : cell.value;
    const isMultilineOrLong =
      rawVal.includes("\n") || rawVal.includes("\r") || rawVal.length >= 96;
    const rect = anchorEl?.getBoundingClientRect();
    setInlineEdit({
      r,
      c,
      val: rawVal,
      isNull: cell.kind === 2,
      expanded: forceExpand || isMultilineOrLong,
      saving: false,
      error: null,
      anchorRect: rect
        ? {
            left: rect.left,
            top: rect.top,
            width: rect.width,
            height: rect.height,
          }
        : null,
    });
  };

  const {
    captureInputPos,
    focusSelectionCapture,
    handleGridNavigationOrShortcut,
  } = useDatabaseGridKeyboardCapture({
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
  });

  const commitCellEdit = async (val: string, isNull: boolean) => {
    if (!inlineEdit || !tablePage) return;
    setInlineEdit((prev) =>
      prev ? { ...prev, saving: true, error: null } : prev
    );
    try {
      await Backend.dbMutateCell({
        sessionId: session.sessionId,
        snapshotId: tablePage.snapshotId,
        rowIndex: inlineEdit.r,
        colIndex: inlineEdit.c,
        isNull,
        value: isNull ? "" : val,
        apply: true,
      });
      setInlineEdit(null);
      onStatusMessage(t("db.savedCellsCount", 1));
      await loadActiveTablePage();
      focusSelectionCapture();
    } catch (err) {
      const errStr = String(err);
      setInlineEdit((prev) =>
        prev
          ? {
              ...prev,
              saving: false,
              expanded: true,
              error: errStr,
            }
          : prev
      );
      onDbError(err);
    }
  };

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        flex: 1,
        minHeight: 0,
      }}
    >
      <DatabaseTableToolbar
        activeObject={activeObject}
        tablePage={tablePage}
        selectedCellCount={selectedCellCoords.length}
        showFilterBar={showFilterBar}
        setShowFilterBar={setShowFilterBar}
        readOnlyLocked={readOnlyLocked}
        showValueInspector={showValueInspector}
        onToggleValueInspector={onToggleValueInspector}
        onOpenDesignTable={onOpenDesignTable}
        onOpenExportTable={onOpenExportTable}
        onOpenImportTable={onOpenImportTable}
        copySelectionToClipboard={copySelectionToClipboard}
        openTableMaint={openTableMaint}
        loadActiveTablePage={loadActiveTablePage}
      />

      {showFilterBar && tablePage && (
        <DatabaseRulesEditor
          tablePage={tablePage}
          matchAny={matchAny}
          setMatchAny={setMatchAny}
          filters={filters}
          setFilters={setFilters}
          sorts={sorts}
          setSorts={setSorts}
          setPageOffset={setPageOffset}
          loadActiveTablePage={loadActiveTablePage}
        />
      )}

      {(pageLoading || mutationBusy) && <div className="fs-activity-line" />}

      <DatabaseGridFindAndColumnsBar
        tablePage={tablePage}
        captureInputRef={captureInputRef}
        captureInputPos={captureInputPos}
        shouldCaptureSelectionInput={shouldCaptureSelectionInput}
        stagedBatchEdit={stagedBatchEdit}
        onStageSelectionEdit={onStageSelectionEdit}
        handleGridNavigationOrShortcut={handleGridNavigationOrShortcut}
        showGridFind={showGridFind}
        setShowGridFind={setShowGridFind}
        gridFindQuery={gridFindQuery}
        setGridFindQuery={setGridFindQuery}
        gridFindInputRef={gridFindInputRef}
        hiddenCols={hiddenCols}
        setHiddenCols={setHiddenCols}
      />

      <div
        ref={gridContainerRef}
        className="fs-grid-container"
        tabIndex={0}
        style={{ outline: "none" }}
        onFocus={() => {
          if (shouldCaptureSelectionInput) {
            captureInputRef.current?.focus({ preventScroll: true });
          }
        }}
        onKeyDown={(e) => {
          if (inlineEdit || inlineRowDraft?.kind === "insert") return;
          const target = e.target as HTMLElement | null;
          if (
            target &&
            target !== captureInputRef.current &&
            (target.tagName === "INPUT" || target.tagName === "TEXTAREA")
          ) {
            return;
          }
          if (handleGridNavigationOrShortcut(e)) return;
          // Belt-and-suspenders: never drop a first printable keystroke if container had focus
          if (
            shouldCaptureSelectionInput &&
            e.key.length === 1 &&
            !e.ctrlKey &&
            !e.metaKey &&
            !e.altKey
          ) {
            e.preventDefault();
            const base =
              stagedBatchEdit &&
              !stagedBatchEdit.isNull &&
              !stagedBatchEdit.cellOverrides
                ? stagedBatchEdit.value
                : "";
            onStageSelectionEdit(base + e.key, false);
            focusSelectionCapture();
          }
        }}
      >
        {!tablePage || tablePage.columns.length === 0 ? (
          <div
            style={{
              padding: 48,
              textAlign: "center",
              color: "var(--fs-dim)",
            }}
          >
            {pageLoading ? t("正在读取数据…") : t("db.noRows")}
          </div>
        ) : (
          <table className="fs-grid-table">
            <DatabaseTableGridHeader
              tablePage={tablePage}
              hiddenCols={hiddenCols}
              sorts={sorts}
              setSorts={setSorts}
              colWidths={colWidths}
              setColWidths={setColWidths}
              sampledWidths={sampledWidths}
              colMetaByIndex={colMetaByIndex}
              hasAnyColumnComment={hasAnyColumnComment}
              stickyPkLeftByCol={stickyPkLeftByCol}
              normalizedBox={normalizedBox}
              selBox={selBox}
              setSelBox={setSelBox}
              inlineRowDraft={inlineRowDraft}
              activeInsertCol={activeInsertCol}
              stagedBatchEdit={stagedBatchEdit}
              hasPendingInlineChanges={hasPendingInlineChanges}
              onDiscardInlineChanges={onDiscardInlineChanges}
              setInlineEdit={setInlineEdit}
              setGridCtxMenu={setGridCtxMenu}
              setHeaderCtxMenu={setHeaderCtxMenu}
              focusSelectionCapture={focusSelectionCapture}
              loadActiveTablePage={loadActiveTablePage}
            />
            <tbody>
              {tablePage.rows.map((row, rIdx) => {
                const isDirtyRow = dirtyRowSet.has(rIdx);
                const rowSelected =
                  normalizedBox != null &&
                  rIdx >= normalizedBox.minR &&
                  rIdx <= normalizedBox.maxR;

                return (
                  <tr key={rIdx}>
                    <td
                      className="fs-rownum"
                      style={{
                        position: "sticky",
                        left: 0,
                        zIndex: 2,
                        width: 44,
                        minWidth: 44,
                        color: isDirtyRow ? "var(--fs-accent)" : undefined,
                        background: rowSelected
                          ? "var(--fs-selected)"
                          : "var(--fs-surface)",
                        boxShadow: isDirtyRow
                          ? "inset 2.5px 0 0 var(--fs-accent)"
                          : undefined,
                      }}
                      onClick={(e) => {
                        if (stagedBatchEdit) onDiscardInlineChanges();
                        if (inlineRowDraft?.kind === "insert")
                          onDiscardInlineChanges();
                        if (e.shiftKey && selBox) {
                          setSelBox({
                            ...selBox,
                            r2: rIdx,
                            c2: Math.max(0, tablePage.columns.length - 1),
                          });
                        } else {
                          setSelBox({
                            r1: rIdx,
                            c1: 0,
                            r2: rIdx,
                            c2: Math.max(0, tablePage.columns.length - 1),
                          });
                        }
                        focusSelectionCapture();
                      }}
                    >
                      {pageOffset + rIdx + 1}
                    </td>

                    {row.map((cell, cIdx) => {
                      if (hiddenCols[cIdx]) return null;
                      const w = colWidths[cIdx] ?? sampledWidths[cIdx] ?? 136;
                      const stickyLeft = stickyPkLeftByCol[cIdx];
                      const isSelected =
                        normalizedBox != null &&
                        rIdx >= normalizedBox.minR &&
                        rIdx <= normalizedBox.maxR &&
                        cIdx >= normalizedBox.minC &&
                        cIdx <= normalizedBox.maxC;
                      const isActiveEnd =
                        selBox?.r2 === rIdx && selBox?.c2 === cIdx;
                      const isEditing =
                        inlineEdit?.r === rIdx && inlineEdit?.c === cIdx;
                      const cellKey = `${rIdx}-${cIdx}`;
                      const isStaged = stagedKeySet.has(cellKey);
                      const overrideItem =
                        stagedBatchEdit?.cellOverrides?.[cellKey];

                      const effectiveNull = isStaged
                        ? overrideItem
                          ? overrideItem.isNull
                          : Boolean(stagedBatchEdit?.isNull)
                        : cell.kind === 2;
                      const effectiveText = isStaged
                        ? overrideItem
                          ? overrideItem.isNull
                            ? "NULL"
                            : overrideItem.value
                          : stagedBatchEdit?.isNull
                          ? "NULL"
                          : stagedBatchEdit?.value ?? ""
                        : cell.kind === 2
                        ? "NULL"
                        : cell.kind === 4 && !cell.value
                        ? "[BLOB]"
                        : cell.kind === 4
                        ? `${cell.value}…`
                        : cell.value;

                      const isFindHit =
                        Boolean(gridFindQuery.trim()) &&
                        !effectiveNull &&
                        effectiveText
                          .toLowerCase()
                          .includes(gridFindQuery.trim().toLowerCase());

                      return (
                        <td
                          key={cIdx}
                          data-grid-cell={`${rIdx}-${cIdx}`}
                          style={{
                            width: w,
                            minWidth: w,
                            maxWidth: w,
                            position:
                              stickyLeft !== undefined ? "sticky" : undefined,
                            left: stickyLeft,
                            zIndex: stickyLeft !== undefined ? 1 : undefined,
                            borderRight:
                              stickyLeft !== undefined
                                ? "1px solid rgba(184, 167, 217, 0.35)"
                                : undefined,
                            background: isStaged
                              ? "rgba(122, 162, 247, 0.28)"
                              : isFindHit
                              ? "rgba(251, 191, 36, 0.24)"
                              : stickyLeft !== undefined
                              ? isSelected
                                ? "var(--fs-selected)"
                                : "var(--fs-listing)"
                              : undefined,
                            boxShadow:
                              isActiveEnd && !isEditing
                                ? "inset 0 0 0 1.5px var(--fs-accent)"
                                : undefined,
                            fontWeight: isStaged ? 500 : undefined,
                          }}
                          className={`${isSelected ? "selected" : ""} ${
                            effectiveNull
                              ? "null-cell"
                              : !isStaged && cell.kind === 1
                              ? "num-cell"
                              : ""
                          }`}
                          onMouseDown={(e) => {
                            if (e.button !== 0 || isEditing) return;
                            e.preventDefault();
                            if (stagedBatchEdit) onDiscardInlineChanges();
                            if (inlineRowDraft?.kind === "insert")
                              onDiscardInlineChanges();
                            if (e.shiftKey && selBox) {
                              setSelBox({ ...selBox, r2: rIdx, c2: cIdx });
                            } else {
                              setSelBox({
                                r1: rIdx,
                                c1: cIdx,
                                r2: rIdx,
                                c2: cIdx,
                              });
                              setIsDraggingSel(true);
                            }
                            onInspectCell?.(rIdx, cIdx);
                            focusSelectionCapture();
                          }}
                          onMouseEnter={() => {
                            if (isDraggingSel && selBox && !inlineEdit) {
                              setSelBox({ ...selBox, r2: rIdx, c2: cIdx });
                            }
                          }}
                          onContextMenu={(e) => {
                            e.preventDefault();
                            setHeaderCtxMenu(null);
                            if (!isSelected) {
                              if (stagedBatchEdit) onDiscardInlineChanges();
                              setSelBox({
                                r1: rIdx,
                                c1: cIdx,
                                r2: rIdx,
                                c2: cIdx,
                              });
                            }
                            setGridCtxMenu({
                              x: e.clientX,
                              y: e.clientY,
                              r: rIdx,
                              c: cIdx,
                            });
                          }}
                          onDoubleClick={(e) => {
                            if (stagedBatchEdit) onDiscardInlineChanges();
                            openCellEditor(rIdx, cIdx, false, e.currentTarget);
                          }}
                        >
                          {isEditing && inlineEdit ? (
                            <DatabaseCellEditorPopover
                              inlineEdit={inlineEdit}
                              setInlineEdit={setInlineEdit}
                              colName={
                                tablePage.columns[cIdx] ?? `col_${cIdx}`
                              }
                              colInfo={colMetaByIndex[cIdx]}
                              rowDisplayNum={pageOffset + rIdx + 1}
                              onCommit={commitCellEdit}
                            />
                          ) : (
                            <>
                              <span>{effectiveText}</span>
                              {!effectiveNull &&
                                effectiveText &&
                                onJumpForeignKey &&
                                (() => {
                                  const colKey = tablePage.columns[cIdx] || "";
                                  const fk =
                                    fkByColumn[colKey] ||
                                    fkByColumn[colKey.toLowerCase()];
                                  if (!fk) return null;
                                  return (
                                    <button
                                      type="button"
                                      className="fs-fk-jump-btn"
                                      title={t(
                                        "db.fkJumpTooltip",
                                        fk.refTable,
                                        fk.refColumn,
                                        effectiveText
                                      )}
                                      onMouseDown={(ev) => ev.stopPropagation()}
                                      onClick={(ev) => {
                                        ev.stopPropagation();
                                        onJumpForeignKey(fk, rIdx);
                                      }}
                                    >
                                      ↗
                                    </button>
                                  );
                                })()}
                            </>
                          )}
                        </td>
                      );
                    })}
                  </tr>
                );
              })}

              {inlineRowDraft?.kind === "insert" && (
                <DatabaseInlineNewRow
                  tablePage={tablePage}
                  colWidths={colWidths}
                  sampledWidths={sampledWidths}
                  draft={inlineRowDraft}
                  saving={mutationBusy}
                  activeCol={activeInsertCol}
                  setActiveCol={setActiveInsertCol}
                  onUpdateField={onUpdateInsertField}
                  onCommit={onCommitInlineChanges}
                  onCancel={onDiscardInlineChanges}
                />
              )}

              {tablePage.rows.length === 0 &&
                inlineRowDraft?.kind !== "insert" && (
                  <tr>
                    <td
                      colSpan={tablePage.columns.length + 1}
                      style={{
                        padding: "24px 16px",
                        color: "var(--fs-muted)",
                        fontSize: 12,
                        textAlign: "left",
                      }}
                    >
                      {pageLoading
                        ? t("正在读取数据…")
                        : t("db.zeroRowsHint")}
                    </td>
                  </tr>
                )}
            </tbody>
          </table>
        )}
      </div>

      <DatabaseTableFooter
        tablePage={
          readOnlyLocked && tablePage
            ? { ...tablePage, canInsert: false, snapshotId: 0 }
            : tablePage
        }
        pageOffset={pageOffset}
        pageSize={pageSize}
        setPageOffset={setPageOffset}
        setPageSize={setPageSize}
        busy={pageLoading || mutationBusy}
        hasPendingInlineChanges={hasPendingInlineChanges}
        hasInlineInsert={inlineRowDraft?.kind === "insert"}
        selectedRowIndices={selectedRowIndices}
        onStartInsertRowDraft={onStartInsertRowDraft}
        onRequestDeleteRows={onRequestDeleteRows}
        onCommitInlineChanges={() => void onCommitInlineChanges()}
        onDiscardInlineChanges={onDiscardInlineChanges}
        onRefresh={() => void loadActiveTablePage()}
      />

      {headerCtxMenu && tablePage && (
        <DatabaseColumnHeaderContextMenu
          menu={headerCtxMenu}
          onClose={() => setHeaderCtxMenu(null)}
          activeObject={activeObject}
          tablePage={tablePage}
          sorts={sorts}
          setSorts={setSorts}
          filters={filters}
          setFilters={setFilters}
          setShowFilterBar={setShowFilterBar}
          setPageOffset={setPageOffset}
          loadActiveTablePage={loadActiveTablePage}
          openTableMaint={openTableMaint}
          onStatusMessage={onStatusMessage}
        />
      )}
    </div>
  );
};
