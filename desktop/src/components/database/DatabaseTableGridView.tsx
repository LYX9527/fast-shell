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
import { DatabaseInlineRowDraftBar } from "./DatabaseInlineRowDraftBar";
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
  type TableMaintAction,
} from "./dbUtils";

export interface DatabaseTableGridViewProps {
  session: DbSessionSummary;
  activeObject: DbObjectEntry;
  tablePage: DbTablePage | null;
  tableColumns: DbColumnInfo[];
  pageLoading: boolean;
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
  showExecutedSql: boolean;
  setShowExecutedSql: React.Dispatch<React.SetStateAction<boolean>>;
  selBox: CellSelectionBox | null;
  setSelBox: (next: CellSelectionBox | null) => void;
  normalizedBox: NormalizedSelectionBox | null;
  isDraggingSel: boolean;
  setIsDraggingSel: (v: boolean) => void;
  inlineEdit: ActiveCellEditState | null;
  setInlineEdit: React.Dispatch<
    React.SetStateAction<ActiveCellEditState | null>
  >;
  setGridCtxMenu: (
    pos: { x: number; y: number; r?: number; c?: number } | null
  ) => void;
  inlineRowDraft: InlineRowDraftState | null;
  setInlineRowDraft: (next: InlineRowDraftState | null) => void;
  selectedCellCoords: { r: number; c: number }[];
  selectedRowIndices: number[];
  copySelectionToClipboard: (includeHeader?: boolean) => Promise<void>;
  openBatchEditModal: () => void;
  openPasteFromClipboardModal: () => Promise<void>;
  onStartInsertRowDraft: () => void;
  openTableMaint: (
    action: TableMaintAction,
    rawTarget?: string,
    colName?: string
  ) => void;
  loadActiveTablePage: () => Promise<void>;
  onStatusMessage: (msg: string) => void;
}

export const DatabaseTableGridView: React.FC<DatabaseTableGridViewProps> = ({
  session,
  activeObject,
  tablePage,
  tableColumns,
  pageLoading,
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
  showExecutedSql,
  setShowExecutedSql,
  selBox,
  setSelBox,
  normalizedBox,
  isDraggingSel,
  setIsDraggingSel,
  inlineEdit,
  setInlineEdit,
  setGridCtxMenu,
  inlineRowDraft,
  setInlineRowDraft,
  selectedCellCoords,
  selectedRowIndices,
  copySelectionToClipboard,
  openBatchEditModal,
  openPasteFromClipboardModal,
  onStartInsertRowDraft,
  openTableMaint,
  loadActiveTablePage,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const gridContainerRef = useRef<HTMLDivElement | null>(null);
  const [colWidths, setColWidths] = useState<Record<number, number>>({});
  const [headerCtxMenu, setHeaderCtxMenu] = useState<{
    x: number;
    y: number;
    colIdx: number;
  } | null>(null);

  useEffect(() => {
    setColWidths({});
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
        ? sampleGridColumnWidths(tablePage.columns, tablePage.rows)
        : [],
    [tablePage]
  );

  const openCellEditor = (
    r: number,
    c: number,
    forceExpand = false,
    anchorEl?: HTMLElement | null
  ) => {
    if (!tablePage) return;
    const canEdit = tablePage.editableCells[r]?.[c] ?? false;
    if (!canEdit) return;
    const cell = tablePage.rows[r]?.[c];
    if (!cell) return;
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
      await loadActiveTablePage();
      requestAnimationFrame(() => gridContainerRef.current?.focus());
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
      onStatusMessage(errStr);
    }
  };

  const scrollCellIntoView = (r: number, c: number) => {
    requestAnimationFrame(() => {
      const cellEl = gridContainerRef.current?.querySelector(
        `td[data-grid-cell="${r}-${c}"]`
      );
      cellEl?.scrollIntoView({ block: "nearest", inline: "nearest" });
    });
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
        openBatchEditModal={openBatchEditModal}
        copySelectionToClipboard={copySelectionToClipboard}
        openPasteFromClipboardModal={openPasteFromClipboardModal}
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

      {pageLoading && <div className="fs-activity-line" />}

      <div
        ref={gridContainerRef}
        className="fs-grid-container"
        tabIndex={0}
        style={{ outline: "none" }}
        onKeyDown={(e) => {
          if (inlineEdit) return;
          const targetTag = (e.target as HTMLElement | null)?.tagName;
          if (targetTag === "INPUT" || targetTag === "TEXTAREA") return;
          if (!tablePage || tablePage.columns.length === 0) return;

          const rowCount = tablePage.rows.length;
          const colCount = tablePage.columns.length;

          if (
            (e.metaKey || e.ctrlKey) &&
            e.key.toLowerCase() === "a" &&
            rowCount > 0
          ) {
            e.preventDefault();
            setSelBox({ r1: 0, c1: 0, r2: rowCount - 1, c2: colCount - 1 });
          } else if (
            (e.metaKey || e.ctrlKey) &&
            e.key.toLowerCase() === "c" &&
            selBox
          ) {
            e.preventDefault();
            void copySelectionToClipboard(e.shiftKey);
          } else if (
            (e.metaKey || e.ctrlKey) &&
            e.key.toLowerCase() === "v" &&
            tablePage.canInsert
          ) {
            e.preventDefault();
            void openPasteFromClipboardModal();
          } else if (e.key === "Escape") {
            e.preventDefault();
            if (inlineRowDraft) setInlineRowDraft(null);
            else setSelBox(null);
            setGridCtxMenu(null);
            setHeaderCtxMenu(null);
          } else if (
            ["ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight"].includes(
              e.key
            ) &&
            rowCount > 0
          ) {
            e.preventDefault();
            const dr =
              e.key === "ArrowUp" ? -1 : e.key === "ArrowDown" ? 1 : 0;
            const dc =
              e.key === "ArrowLeft" ? -1 : e.key === "ArrowRight" ? 1 : 0;
            if (!selBox) {
              setSelBox({ r1: 0, c1: 0, r2: 0, c2: 0 });
              scrollCellIntoView(0, 0);
              return;
            }
            const nextR = Math.max(0, Math.min(rowCount - 1, selBox.r2 + dr));
            const nextC = Math.max(0, Math.min(colCount - 1, selBox.c2 + dc));
            if (e.shiftKey) {
              setSelBox({ ...selBox, r2: nextR, c2: nextC });
            } else {
              setSelBox({ r1: nextR, c1: nextC, r2: nextR, c2: nextC });
            }
            scrollCellIntoView(nextR, nextC);
          } else if (e.key === "Enter" && selBox) {
            e.preventDefault();
            if (selectedCellCoords.length > 1 && tablePage.snapshotId !== 0) {
              openBatchEditModal();
            } else if (selectedCellCoords.length === 1) {
              const { r, c } = selectedCellCoords[0];
              const tdEl = gridContainerRef.current?.querySelector(
                `td[data-grid-cell="${r}-${c}"]`
              ) as HTMLElement | null;
              openCellEditor(r, c, false, tdEl);
            }
          }
        }}
      >
        {!tablePage || tablePage.rows.length === 0 ? (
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
            <thead>
              <tr>
                <th className="fs-rownum-hdr">#</th>
                {tablePage.columns.map((colName, cIdx) => {
                  const activeSort = sorts.find((s) => s.column === cIdx);
                  const w = colWidths[cIdx] ?? sampledWidths[cIdx] ?? 136;
                  return (
                    <th
                      key={cIdx}
                      style={{
                        width: w,
                        minWidth: w,
                        maxWidth: w,
                        position: "sticky",
                        paddingRight: 16,
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                      }}
                      onClick={() => {
                        const nextSorts: DbSortRule[] = !activeSort
                          ? [{ column: cIdx, ascending: true }]
                          : activeSort.ascending
                          ? [{ column: cIdx, ascending: false }]
                          : [];
                        setSorts(nextSorts);
                        setTimeout(() => void loadActiveTablePage(), 0);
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
                      <span>
                        {colName}{" "}
                        {activeSort ? (activeSort.ascending ? "▲" : "▼") : ""}
                      </span>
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
            <tbody>
              {tablePage.rows.map((row, rIdx) => (
                <tr key={rIdx}>
                  <td
                    className="fs-rownum"
                    onClick={(e) => {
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
                      gridContainerRef.current?.focus();
                    }}
                  >
                    {pageOffset + rIdx + 1}
                  </td>
                  {row.map((cell, cIdx) => {
                    const w = colWidths[cIdx] ?? sampledWidths[cIdx] ?? 136;
                    const isSelected =
                      normalizedBox != null &&
                      rIdx >= normalizedBox.minR &&
                      rIdx <= normalizedBox.maxR &&
                      cIdx >= normalizedBox.minC &&
                      cIdx <= normalizedBox.maxC;
                    const isEditing =
                      inlineEdit?.r === rIdx && inlineEdit?.c === cIdx;

                    return (
                      <td
                        key={cIdx}
                        data-grid-cell={`${rIdx}-${cIdx}`}
                        style={{ width: w, minWidth: w, maxWidth: w }}
                        className={`${isSelected ? "selected" : ""} ${
                          cell.kind === 2
                            ? "null-cell"
                            : cell.kind === 1
                            ? "num-cell"
                            : ""
                        }`}
                        onMouseDown={(e) => {
                          if (e.button !== 0 || isEditing) return;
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
                          gridContainerRef.current?.focus();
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
                          openCellEditor(rIdx, cIdx, false, e.currentTarget);
                        }}
                      >
                        {isEditing && inlineEdit ? (
                          <DatabaseCellEditorPopover
                            inlineEdit={inlineEdit}
                            setInlineEdit={setInlineEdit}
                            colName={tablePage.columns[cIdx] ?? `col_${cIdx}`}
                            colInfo={tableColumns.find(
                              (col) => col.name === tablePage.columns[cIdx]
                            )}
                            rowDisplayNum={pageOffset + rIdx + 1}
                            onCommit={commitCellEdit}
                          />
                        ) : cell.kind === 2 ? (
                          "NULL"
                        ) : (
                          cell.value
                        )}
                      </td>
                    );
                  })}
                </tr>
              ))}
            </tbody>
          </table>
        )}
      </div>

      {inlineRowDraft && tablePage && (
        <DatabaseInlineRowDraftBar
          session={session}
          activeObject={activeObject}
          tablePage={tablePage}
          pageOffset={pageOffset}
          inlineRowDraft={inlineRowDraft}
          setInlineRowDraft={setInlineRowDraft}
          loadActiveTablePage={loadActiveTablePage}
          onStatusMessage={onStatusMessage}
        />
      )}

      <DatabaseTableFooter
        tablePage={tablePage}
        pageOffset={pageOffset}
        pageSize={pageSize}
        setPageOffset={setPageOffset}
        setPageSize={setPageSize}
        showExecutedSql={showExecutedSql}
        setShowExecutedSql={setShowExecutedSql}
        selectedCellCount={selectedCellCoords.length}
        selectedRowIndices={selectedRowIndices}
        onStartInsertRowDraft={onStartInsertRowDraft}
        setInlineRowDraft={setInlineRowDraft}
        openBatchEditModal={openBatchEditModal}
        openPasteFromClipboardModal={openPasteFromClipboardModal}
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
