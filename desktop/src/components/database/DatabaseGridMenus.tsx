import React from "react";
import { createPortal } from "react-dom";
import { useI18n } from "../../i18n";
import type {
  DbFilterRule,
  DbObjectEntry,
  DbSortRule,
  DbTablePage,
} from "../../types";
import type { InlineRowDraftState, TableMaintAction } from "./dbUtils";

export interface DatabaseColumnHeaderContextMenuProps {
  menu: { x: number; y: number; colIdx: number };
  onClose: () => void;
  activeObject: DbObjectEntry;
  tablePage: DbTablePage;
  sorts: DbSortRule[];
  setSorts: (next: DbSortRule[]) => void;
  filters: DbFilterRule[];
  setFilters: (next: DbFilterRule[]) => void;
  setShowFilterBar: (v: boolean) => void;
  setPageOffset: (offset: number) => void;
  loadActiveTablePage: () => Promise<void>;
  openTableMaint: (
    action: TableMaintAction,
    rawTarget?: string,
    colName?: string
  ) => void;
  onStatusMessage: (msg: string) => void;
}

export const DatabaseColumnHeaderContextMenu: React.FC<
  DatabaseColumnHeaderContextMenuProps
> = ({
  menu,
  onClose,
  activeObject,
  tablePage,
  sorts,
  setSorts,
  filters,
  setFilters,
  setShowFilterBar,
  setPageOffset,
  loadActiveTablePage,
  openTableMaint,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const colName = tablePage.columns[menu.colIdx] ?? "";
  const isTable = !activeObject.objectType.toUpperCase().includes("VIEW");

  return createPortal(
    <div
      className="fs-ctx-menu"
      style={{
        left: Math.min(menu.x, window.innerWidth - 220),
        top: Math.min(menu.y, window.innerHeight - 230),
      }}
      onClick={(e) => e.stopPropagation()}
      onMouseDown={(e) => e.stopPropagation()}
    >
      <button
        type="button"
        className="fs-ctx-item"
        onClick={async () => {
          await navigator.clipboard.writeText(colName);
          onStatusMessage(t("common.copied"));
          onClose();
        }}
      >
        <span>{t("复制列名")}</span>
      </button>
      <div className="fs-ctx-sep" />
      <button
        type="button"
        className="fs-ctx-item"
        onClick={() => {
          setSorts([{ column: menu.colIdx, ascending: true }]);
          setPageOffset(0);
          onClose();
          setTimeout(() => void loadActiveTablePage(), 0);
        }}
      >
        <span>{t("按此列升序排序")}</span>
      </button>
      <button
        type="button"
        className="fs-ctx-item"
        onClick={() => {
          setSorts([{ column: menu.colIdx, ascending: false }]);
          setPageOffset(0);
          onClose();
          setTimeout(() => void loadActiveTablePage(), 0);
        }}
      >
        <span>{t("按此列降序排序")}</span>
      </button>
      <button
        type="button"
        className="fs-ctx-item"
        disabled={sorts.length === 0}
        onClick={() => {
          setSorts([]);
          setPageOffset(0);
          onClose();
          setTimeout(() => void loadActiveTablePage(), 0);
        }}
      >
        <span>{t("清除排序")}</span>
      </button>
      <div className="fs-ctx-sep" />
      <button
        type="button"
        className="fs-ctx-item"
        onClick={() => {
          setShowFilterBar(true);
          const exists = filters.some((f) => f.column === menu.colIdx);
          if (!exists) {
            setFilters([
              ...filters,
              { column: menu.colIdx, op: 6, first: "", second: "" },
            ]);
          }
          onClose();
        }}
      >
        <span>{t("按此列筛选…")}</span>
      </button>
      {isTable && colName && (
        <>
          <div className="fs-ctx-sep" />
          <button
            type="button"
            className="fs-ctx-item"
            onClick={() => {
              openTableMaint("editColumn", undefined, colName);
              onClose();
            }}
          >
            <span>{t("编辑字段…")}</span>
          </button>
        </>
      )}
    </div>,
    document.body
  );
};

export interface DatabaseGridContextMenuProps {
  gridCtxMenu: { x: number; y: number; r?: number; c?: number };
  tablePage: DbTablePage;
  selectedCellCoords: { r: number; c: number }[];
  selectedRowIndices: number[];
  onEditSingleCell: (r: number, c: number, expandPopover: boolean) => void;
  openBatchEditModal: () => void;
  openBatchSetNullConfirm: () => void;
  copySingleCell: (r: number, c: number) => Promise<void>;
  copySelectionToClipboard: (includeHeader?: boolean) => Promise<void>;
  openPasteFromClipboardModal: () => Promise<void>;
  onStartInsertRowDraft: () => void;
  setInlineRowDraft: (next: InlineRowDraftState | null) => void;
  setGridCtxMenu: (
    pos: { x: number; y: number; r?: number; c?: number } | null
  ) => void;
}

export const DatabaseGridContextMenu: React.FC<
  DatabaseGridContextMenuProps
> = ({
  gridCtxMenu,
  tablePage,
  selectedCellCoords,
  selectedRowIndices,
  onEditSingleCell,
  openBatchEditModal,
  openBatchSetNullConfirm,
  copySingleCell,
  copySelectionToClipboard,
  openPasteFromClipboardModal,
  onStartInsertRowDraft,
  setInlineRowDraft,
  setGridCtxMenu,
}) => {
  const { t } = useI18n();

  const targetR = gridCtxMenu.r ?? selectedCellCoords[0]?.r ?? 0;
  const targetC = gridCtxMenu.c ?? selectedCellCoords[0]?.c ?? 0;
  const canEditSingle =
    tablePage.snapshotId !== 0 &&
    (tablePage.editableCells[targetR]?.[targetC] ?? false);
  const cellCount = selectedCellCoords.length;
  const canMutateSnapshot = tablePage.snapshotId !== 0 && cellCount > 0;

  return createPortal(
    <div
      className="fs-ctx-menu"
      style={{
        left: Math.min(gridCtxMenu.x, window.innerWidth - 245),
        top: Math.min(gridCtxMenu.y, window.innerHeight - 310),
      }}
      onClick={(e) => e.stopPropagation()}
      onMouseDown={(e) => e.stopPropagation()}
    >
      {canEditSingle && (
        <button
          type="button"
          className="fs-ctx-item"
          onClick={() => {
            onEditSingleCell(targetR, targetC, true);
            setGridCtxMenu(null);
          }}
        >
          <span>{t("编辑单元格…")}</span>
          <span
            className="fs-mono"
            style={{ fontSize: 10, color: "var(--fs-muted)" }}
          >
            ↩
          </span>
        </button>
      )}

      {cellCount > 1 && tablePage.snapshotId !== 0 && (
        <button
          type="button"
          className="fs-ctx-item"
          onClick={() => {
            openBatchEditModal();
            setGridCtxMenu(null);
          }}
        >
          <span>{t("db.batchEditCells", cellCount)}</span>
        </button>
      )}

      {canMutateSnapshot && (
        <button
          type="button"
          className="fs-ctx-item"
          onClick={() => {
            openBatchSetNullConfirm();
            setGridCtxMenu(null);
          }}
        >
          <span>{`${t("将选中")} ${cellCount} ${t("格设为 NULL…")}`}</span>
        </button>
      )}

      {(canEditSingle || canMutateSnapshot) && <div className="fs-ctx-sep" />}

      <button
        type="button"
        className="fs-ctx-item"
        onClick={() => {
          void copySingleCell(targetR, targetC);
          setGridCtxMenu(null);
        }}
      >
        <span>{t("复制单元格")}</span>
      </button>

      <button
        type="button"
        className="fs-ctx-item"
        onClick={() => {
          void copySelectionToClipboard(false);
          setGridCtxMenu(null);
        }}
      >
        <span>{t("复制选中内容 (TSV)")}</span>
        <span
          className="fs-mono"
          style={{ fontSize: 10, color: "var(--fs-muted)" }}
        >
          ⌘C
        </span>
      </button>

      <button
        type="button"
        className="fs-ctx-item"
        onClick={() => {
          void copySelectionToClipboard(true);
          setGridCtxMenu(null);
        }}
      >
        <span>{t("复制选中内容（含表头）")}</span>
      </button>

      {(tablePage.canInsert ||
        (selectedRowIndices.length > 0 && tablePage.snapshotId !== 0)) && (
        <div className="fs-ctx-sep" />
      )}

      {tablePage.canInsert && (
        <>
          <button
            type="button"
            className="fs-ctx-item"
            onClick={async () => {
              await openPasteFromClipboardModal();
              setGridCtxMenu(null);
            }}
          >
            <span>{t("db.pasteRows")}</span>
            <span
              className="fs-mono"
              style={{ fontSize: 10, color: "var(--fs-muted)" }}
            >
              ⌘V
            </span>
          </button>
          <button
            type="button"
            className="fs-ctx-item"
            onClick={() => {
              onStartInsertRowDraft();
              setGridCtxMenu(null);
            }}
          >
            <span>{t("db.insertRow")}</span>
          </button>
        </>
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
            <span>{t("db.deleteRows")}</span>
          </button>
        </>
      )}
    </div>,
    document.body
  );
};
