import React from "react";
import {
  AlertTriangle,
  ChevronDown,
  ClipboardPaste,
  Copy,
  Edit3,
  Filter,
  Plus,
  RefreshCw,
  Table as TableIcon,
  Trash2,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  DbFilterRule,
  DbObjectEntry,
  DbSessionSummary,
  DbSortRule,
  DbTablePage,
} from "../../types";
import { WorkbenchMenuButton } from "../WorkbenchChrome";
import { DatabaseInlineRowDraftBar } from "./DatabaseInlineRowDraftBar";
import {
  DatabaseRulesEditor,
  DatabaseTableFooter,
} from "./DatabaseTableRulesAndFooter";
import type {
  CellSelectionBox,
  InlineRowDraftState,
  NormalizedSelectionBox,
  TableMaintAction,
} from "./dbUtils";

export interface DatabaseTableGridViewProps {
  session: DbSessionSummary;
  activeObject: DbObjectEntry;
  tablePage: DbTablePage | null;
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
  inlineEdit: { r: number; c: number; val: string } | null;
  setInlineEdit: (next: { r: number; c: number; val: string } | null) => void;
  setGridCtxMenu: (pos: { x: number; y: number } | null) => void;
  inlineRowDraft: InlineRowDraftState | null;
  setInlineRowDraft: (next: InlineRowDraftState | null) => void;
  selectedCellCoords: { r: number; c: number }[];
  selectedRowIndices: number[];
  copySelectionToClipboard: (includeHeader?: boolean) => Promise<void>;
  openBatchEditModal: () => void;
  openPasteFromClipboardModal: () => Promise<void>;
  setShowPasteModal: (v: boolean) => void;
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
  setShowPasteModal,
  openTableMaint,
  loadActiveTablePage,
  onStatusMessage,
}) => {
  const { t } = useI18n();

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        flex: 1,
        minHeight: 0,
      }}
      tabIndex={0}
      onKeyDown={(e) => {
        if (
          (e.metaKey || e.ctrlKey) &&
          e.key.toLowerCase() === "a" &&
          tablePage
        ) {
          e.preventDefault();
          if (tablePage.rows.length > 0 && tablePage.columns.length > 0) {
            setSelBox({
              r1: 0,
              c1: 0,
              r2: tablePage.rows.length - 1,
              c2: tablePage.columns.length - 1,
            });
          }
        } else if (
          (e.metaKey || e.ctrlKey) &&
          e.key.toLowerCase() === "c" &&
          selBox
        ) {
          e.preventDefault();
          void copySelectionToClipboard(false);
        } else if (
          (e.metaKey || e.ctrlKey) &&
          e.key.toLowerCase() === "v" &&
          tablePage?.canInsert
        ) {
          setShowPasteModal(true);
        }
      }}
    >
      {/* Table Sub-Toolbar */}
      <div
        className="fs-pane-bar"
        style={{ height: 34, minHeight: 34, background: "var(--fs-surface)" }}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 7 }}>
          <TableIcon size={13} color="var(--fs-accent)" />
          <strong style={{ fontSize: 12 }}>{activeObject.name}</strong>

          {selectedCellCoords.length > 1 &&
            tablePage &&
            tablePage.snapshotId !== 0 && (
              <button
                type="button"
                className="fs-btn fs-btn-primary compact"
                onClick={openBatchEditModal}
              >
                <Edit3 size={11} />{" "}
                {t("db.batchEditCells", selectedCellCoords.length)}
              </button>
            )}

          {selectedCellCoords.length > 0 && (
            <button
              type="button"
              className="fs-btn compact"
              onClick={() => void copySelectionToClipboard(true)}
            >
              <Copy size={11} /> {t("db.copySelectedTsv")}
            </button>
          )}

          {tablePage?.canInsert && (
            <button
              type="button"
              className="fs-btn compact"
              onClick={() => void openPasteFromClipboardModal()}
            >
              <ClipboardPaste size={11} /> {t("db.pasteRows")}
            </button>
          )}
        </div>

        <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
          <WorkbenchMenuButton
            ariaLabel={t("表结构与维护")}
            align="right"
            className="fs-btn compact"
            items={[
              {
                label: t("新增字段…"),
                icon: <Plus size={11} />,
                onClick: () => openTableMaint("addColumn"),
              },
              {
                label: t("重命名表…"),
                icon: <Edit3 size={11} />,
                separatorBefore: true,
                onClick: () => openTableMaint("renameTable"),
              },
              {
                label: t("复制数据表…"),
                icon: <Copy size={11} />,
                onClick: () => openTableMaint("duplicateTable"),
              },
              {
                label: t("清空表数据…"),
                icon: <AlertTriangle size={11} />,
                danger: true,
                separatorBefore: true,
                onClick: () => openTableMaint("truncateTable"),
              },
              {
                label: t("删除表…"),
                icon: <Trash2 size={11} />,
                danger: true,
                onClick: () => openTableMaint("dropTable"),
              },
            ]}
          >
            <span>{t("表维护")}</span>
            <ChevronDown size={10} />
          </WorkbenchMenuButton>

          <button
            type="button"
            className={`fs-btn compact ${
              showFilterBar ? "fs-btn-primary" : ""
            }`}
            onClick={() => setShowFilterBar((v) => !v)}
          >
            <Filter size={11} /> {t("db.filterAndSort")}
          </button>

          <button
            type="button"
            className="fs-btn-icon sm"
            title={t("db.refresh")}
            onClick={() => void loadActiveTablePage()}
          >
            <RefreshCw size={12} />
          </button>
        </div>
      </div>

      {/* 1:1 DatabaseRulesEditor (DatabaseTableBrowser.swift:287-360) */}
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

      {/* Data Grid Table */}
      <div className="fs-grid-container">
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
                  return (
                    <th
                      key={cIdx}
                      onClick={() => {
                        const nextSorts: DbSortRule[] = !activeSort
                          ? [{ column: cIdx, ascending: true }]
                          : activeSort.ascending
                          ? [{ column: cIdx, ascending: false }]
                          : [];
                        setSorts(nextSorts);
                        setTimeout(() => void loadActiveTablePage(), 0);
                      }}
                    >
                      {colName}{" "}
                      {activeSort ? (activeSort.ascending ? "▲" : "▼") : ""}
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
                    onClick={() =>
                      setSelBox({
                        r1: rIdx,
                        c1: 0,
                        r2: rIdx,
                        c2: Math.max(0, tablePage.columns.length - 1),
                      })
                    }
                  >
                    {pageOffset + rIdx + 1}
                  </td>
                  {row.map((cell, cIdx) => {
                    const isSelected =
                      normalizedBox != null &&
                      rIdx >= normalizedBox.minR &&
                      rIdx <= normalizedBox.maxR &&
                      cIdx >= normalizedBox.minC &&
                      cIdx <= normalizedBox.maxC;
                    const isEditing =
                      inlineEdit?.r === rIdx && inlineEdit?.c === cIdx;
                    const canEditCell =
                      tablePage.editableCells[rIdx]?.[cIdx] ?? false;

                    return (
                      <td
                        key={cIdx}
                        className={`${isSelected ? "selected" : ""} ${
                          cell.kind === 2
                            ? "null-cell"
                            : cell.kind === 1
                            ? "num-cell"
                            : ""
                        }`}
                        onMouseDown={(e) => {
                          if (e.button !== 0) return;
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
                        }}
                        onMouseEnter={() => {
                          if (isDraggingSel && selBox) {
                            setSelBox({ ...selBox, r2: rIdx, c2: cIdx });
                          }
                        }}
                        onContextMenu={(e) => {
                          e.preventDefault();
                          if (!isSelected) {
                            setSelBox({
                              r1: rIdx,
                              c1: cIdx,
                              r2: rIdx,
                              c2: cIdx,
                            });
                          }
                          setGridCtxMenu({ x: e.clientX, y: e.clientY });
                        }}
                        onDoubleClick={() => {
                          if (canEditCell) {
                            setInlineEdit({
                              r: rIdx,
                              c: cIdx,
                              val: cell.kind === 2 ? "" : cell.value,
                            });
                          }
                        }}
                      >
                        {isEditing ? (
                          <input
                            className="fs-input fs-mono"
                            style={{ height: 22, padding: "1px 4px" }}
                            autoFocus
                            value={inlineEdit.val}
                            onChange={(e) =>
                              setInlineEdit({
                                ...inlineEdit,
                                val: e.target.value,
                              })
                            }
                            onBlur={() => setInlineEdit(null)}
                            onKeyDown={async (e) => {
                              if (e.key === "Escape") {
                                setInlineEdit(null);
                              } else if (e.key === "Enter") {
                                e.preventDefault();
                                try {
                                  await Backend.dbMutateCell({
                                    sessionId: session.sessionId,
                                    snapshotId: tablePage.snapshotId,
                                    rowIndex: rIdx,
                                    colIndex: cIdx,
                                    isNull: false,
                                    value: inlineEdit.val,
                                    apply: true,
                                  });
                                  setInlineEdit(null);
                                  await loadActiveTablePage();
                                } catch (err) {
                                  onStatusMessage(String(err));
                                }
                              }
                            }}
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

      {/* 1:1 Inline Row Insert / Delete Draft Bar (DatabaseTableBrowser.swift:167-262) */}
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
        selectedRowIndices={selectedRowIndices}
        setInlineRowDraft={setInlineRowDraft}
      />
    </div>
  );
};

export interface DatabaseGridContextMenuProps {
  gridCtxMenu: { x: number; y: number };
  tablePage: DbTablePage;
  selectedCellCoords: { r: number; c: number }[];
  selectedRowIndices: number[];
  openBatchEditModal: () => void;
  copySelectionToClipboard: (includeHeader?: boolean) => Promise<void>;
  openPasteFromClipboardModal: () => Promise<void>;
  setInlineRowDraft: (next: InlineRowDraftState | null) => void;
  setGridCtxMenu: (pos: { x: number; y: number } | null) => void;
}

export const DatabaseGridContextMenu: React.FC<
  DatabaseGridContextMenuProps
> = ({
  gridCtxMenu,
  tablePage,
  selectedCellCoords,
  selectedRowIndices,
  openBatchEditModal,
  copySelectionToClipboard,
  openPasteFromClipboardModal,
  setInlineRowDraft,
  setGridCtxMenu,
}) => {
  const { t } = useI18n();

  return (
    <div
      className="fs-ctx-menu"
      style={{ left: gridCtxMenu.x, top: gridCtxMenu.y }}
      onClick={(e) => e.stopPropagation()}
    >
      {selectedCellCoords.length > 0 && tablePage.snapshotId !== 0 && (
        <button
          type="button"
          className="fs-ctx-item"
          onClick={() => {
            openBatchEditModal();
            setGridCtxMenu(null);
          }}
        >
          <span>{t("db.batchEditCells", selectedCellCoords.length)}</span>
        </button>
      )}
      <button
        type="button"
        className="fs-ctx-item"
        onClick={() => {
          void copySelectionToClipboard(true);
          setGridCtxMenu(null);
        }}
      >
        <span>{t("db.copySelectedTsv")}</span>
      </button>
      {tablePage.canInsert && (
        <button
          type="button"
          className="fs-ctx-item"
          onClick={async () => {
            await openPasteFromClipboardModal();
            setGridCtxMenu(null);
          }}
        >
          <span>{t("db.pasteRows")}</span>
        </button>
      )}
      {selectedRowIndices.length > 0 && tablePage.snapshotId !== 0 && (
        <>
          <div className="fs-ctx-sep" />
          <button
            type="button"
            className="fs-ctx-item danger"
            onClick={() => {
              setInlineRowDraft({
                kind: "delete",
                rowIndices: selectedRowIndices,
                previewSql: null,
              });
              setGridCtxMenu(null);
            }}
          >
            <span>
              {`${t("删除所选")} ${selectedRowIndices.length} ${t("行")}…`}
            </span>
          </button>
        </>
      )}
    </div>
  );
};
