import React from "react";
import { useI18n } from "../../i18n";
import { WorkbenchFloatingContextMenu } from "../WorkbenchChrome";
import { SmartEntityLensFloatingItems } from "../workbench/smartEntityLens";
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

  return (
    <WorkbenchFloatingContextMenu x={menu.x} y={menu.y} onClose={onClose}>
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
    </WorkbenchFloatingContextMenu>
  );
};

export interface DatabaseGridContextMenuProps {
  tabId?: string;
  gridCtxMenu: { x: number; y: number; r?: number; c?: number };
  tablePage: DbTablePage;
  hasStagedChanges: boolean;
  selectedCellCoords: { r: number; c: number }[];
  selectedRowIndices: number[];
  onEditSingleCell: (r: number, c: number, expandPopover: boolean) => void;
  onStageSetNull: () => void;
  onCommitInlineChanges: () => void;
  onDiscardInlineChanges: () => void;
  copySingleCell: (r: number, c: number) => Promise<void>;
  copySelectionToClipboard: (includeHeader?: boolean) => Promise<void>;
  copySelectionAsJson: () => Promise<void>;
  copySelectionAsSqlInsert?: () => Promise<void>;
  copySelectionAsSqlUpdate?: () => Promise<void>;
  onDirectPaste: () => Promise<void>;
  onStartInsertRowDraft: () => void;
  onRequestDeleteRows: (rowIndices: number[]) => void;
  setGridCtxMenu: (
    pos: { x: number; y: number; r?: number; c?: number } | null
  ) => void;
}

export const DatabaseGridContextMenu: React.FC<
  DatabaseGridContextMenuProps
> = ({
  tabId,
  gridCtxMenu,
  tablePage,
  hasStagedChanges,
  selectedCellCoords,
  selectedRowIndices,
  onEditSingleCell,
  onStageSetNull,
  onCommitInlineChanges,
  onDiscardInlineChanges,
  copySingleCell,
  copySelectionToClipboard,
  copySelectionAsJson,
  copySelectionAsSqlInsert,
  copySelectionAsSqlUpdate,
  onDirectPaste,
  onStartInsertRowDraft,
  onRequestDeleteRows,
  setGridCtxMenu,
}) => {
  const { t } = useI18n();

  const targetR = gridCtxMenu.r ?? selectedCellCoords[0]?.r ?? 0;
  const targetC = gridCtxMenu.c ?? selectedCellCoords[0]?.c ?? 0;
  const targetCell = tablePage.rows[targetR]?.[targetC];
  const targetColName = tablePage.columns[targetC];
  const probeCellValue =
    targetCell && targetCell.kind !== 2 ? targetCell.value.trim() : "";
  const canEditSingle =
    tablePage.snapshotId !== 0 &&
    (tablePage.editableCells[targetR]?.[targetC] ?? false);
  const cellCount = selectedCellCoords.length;
  const canMutateSnapshot = tablePage.snapshotId !== 0 && cellCount > 0;

  return (
    <WorkbenchFloatingContextMenu
      x={gridCtxMenu.x}
      y={gridCtxMenu.y}
      onClose={() => setGridCtxMenu(null)}
    >
      {hasStagedChanges && (
        <>
          <button
            type="button"
            className="fs-ctx-item"
            onClick={() => {
              onCommitInlineChanges();
              setGridCtxMenu(null);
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
            onClick={() => {
              onDiscardInlineChanges();
              setGridCtxMenu(null);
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
          <div className="fs-ctx-sep" />
        </>
      )}

      {canEditSingle && cellCount <= 1 && (
        <button
          type="button"
          className="fs-ctx-item"
          onClick={() => {
            onEditSingleCell(targetR, targetC, true);
            setGridCtxMenu(null);
          }}
        >
          <span>{t("编辑单元格…")}</span>
        </button>
      )}

      {canMutateSnapshot && (
        <button
          type="button"
          className="fs-ctx-item"
          onClick={() => {
            onStageSetNull();
            setGridCtxMenu(null);
          }}
        >
          <span>{t("db.setNull")}</span>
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
          Ctrl+C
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

      <button
        type="button"
        className="fs-ctx-item"
        onClick={() => {
          void copySelectionAsJson();
          setGridCtxMenu(null);
        }}
      >
        <span>{t("复制为 JSON")}</span>
      </button>

      {copySelectionAsSqlInsert && (
        <button
          type="button"
          className="fs-ctx-item"
          onClick={() => {
            void copySelectionAsSqlInsert();
            setGridCtxMenu(null);
          }}
        >
          <span>{t("db.copyAsSqlInsert")}</span>
        </button>
      )}

      {copySelectionAsSqlUpdate && (
        <button
          type="button"
          className="fs-ctx-item"
          onClick={() => {
            void copySelectionAsSqlUpdate();
            setGridCtxMenu(null);
          }}
        >
          <span>{t("db.copyAsSqlUpdate")}</span>
        </button>
      )}

      {probeCellValue && (
        <SmartEntityLensFloatingItems
          value={probeCellValue}
          fieldHint={targetColName}
          sourceTabId={tabId}
          onAfterSelect={() => setGridCtxMenu(null)}
        />
      )}

      {(tablePage.canInsert ||
        (selectedRowIndices.length > 0 && tablePage.snapshotId !== 0)) && (
        <div className="fs-ctx-sep" />
      )}

      {(tablePage.canInsert || tablePage.snapshotId !== 0) && (
        <button
          type="button"
          className="fs-ctx-item"
          onClick={async () => {
            await onDirectPaste();
            setGridCtxMenu(null);
          }}
        >
          <span>{t("粘贴")}</span>
          <span
            className="fs-mono"
            style={{ fontSize: 10, color: "var(--fs-muted)" }}
          >
            Ctrl+V
          </span>
        </button>
      )}

      {tablePage.canInsert && (
        <button
          type="button"
          className="fs-ctx-item"
          onClick={() => {
            onStartInsertRowDraft();
            setGridCtxMenu(null);
          }}
        >
          <span>{t("db.insertRow")}</span>
          <span
            className="fs-mono"
            style={{ fontSize: 10, color: "var(--fs-muted)" }}
          >
            Ctrl+N
          </span>
        </button>
      )}

      {selectedRowIndices.length > 0 && tablePage.snapshotId !== 0 && (
        <>
          <div className="fs-ctx-sep" />
          <button
            type="button"
            className="fs-ctx-item danger"
            onClick={() => {
              onRequestDeleteRows(selectedRowIndices);
              setGridCtxMenu(null);
            }}
          >
            <span>{t("db.deleteRows")}</span>
          </button>
        </>
      )}
    </WorkbenchFloatingContextMenu>
  );
};
