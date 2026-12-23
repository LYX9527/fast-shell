import React from "react";
import {
  AlertTriangle,
  ChevronDown,
  ChevronLeft,
  ChevronRight,
  ClipboardPaste,
  Copy,
  Edit3,
  Filter,
  MessageSquare,
  Plus,
  RefreshCw,
  Table as TableIcon,
  Trash2,
  X,
} from "lucide-react";
import { useI18n } from "../../i18n";
import type {
  DbFilterRule,
  DbObjectEntry,
  DbSortRule,
  DbTablePage,
} from "../../types";
import { WorkbenchDropdown, WorkbenchMenuButton } from "../WorkbenchChrome";
import type { InlineRowDraftState, TableMaintAction } from "./dbUtils";

export interface DatabaseTableToolbarProps {
  activeObject: DbObjectEntry;
  tablePage: DbTablePage | null;
  selectedCellCount: number;
  showFilterBar: boolean;
  setShowFilterBar: React.Dispatch<React.SetStateAction<boolean>>;
  openBatchEditModal: () => void;
  copySelectionToClipboard: (includeHeader?: boolean) => Promise<void>;
  openPasteFromClipboardModal: () => Promise<void>;
  openTableMaint: (
    action: TableMaintAction,
    rawTarget?: string,
    colName?: string
  ) => void;
  loadActiveTablePage: () => Promise<void>;
}

export const DatabaseTableToolbar: React.FC<DatabaseTableToolbarProps> = ({
  activeObject,
  tablePage,
  selectedCellCount,
  showFilterBar,
  setShowFilterBar,
  openBatchEditModal,
  copySelectionToClipboard,
  openPasteFromClipboardModal,
  openTableMaint,
  loadActiveTablePage,
}) => {
  const { t } = useI18n();

  return (
    <div
      className="fs-pane-bar"
      style={{ height: 34, minHeight: 34, background: "var(--fs-surface)" }}
    >
      <div style={{ display: "flex", alignItems: "center", gap: 7 }}>
        <TableIcon size={13} color="var(--fs-accent)" />
        <strong style={{ fontSize: 12 }}>{activeObject.name}</strong>

        {selectedCellCount > 1 && tablePage && tablePage.snapshotId !== 0 && (
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            onClick={openBatchEditModal}
          >
            <Edit3 size={11} />
            <span>{t("db.batchEditCells", selectedCellCount)}</span>
          </button>
        )}

        {selectedCellCount > 0 && (
          <button
            type="button"
            className="fs-btn compact"
            onClick={() => void copySelectionToClipboard(true)}
          >
            <Copy size={11} />
            <span>{t("db.copySelectedTsv")}</span>
          </button>
        )}

        {tablePage?.canInsert && (
          <button
            type="button"
            className="fs-btn compact"
            onClick={() => void openPasteFromClipboardModal()}
          >
            <ClipboardPaste size={11} />
            <span>{t("db.pasteRows")}</span>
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
              label: t("修改表备注…"),
              icon: <MessageSquare size={11} />,
              separatorBefore: true,
              onClick: () => openTableMaint("commentTable"),
            },
            {
              label: t("重命名表…"),
              icon: <Edit3 size={11} />,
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
          className={`fs-btn compact ${showFilterBar ? "fs-btn-primary" : ""}`}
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
  );
};

export interface DatabaseRulesEditorProps {
  tablePage: DbTablePage;
  matchAny: boolean;
  setMatchAny: (next: boolean) => void;
  filters: DbFilterRule[];
  setFilters: (next: DbFilterRule[]) => void;
  sorts: DbSortRule[];
  setSorts: (next: DbSortRule[]) => void;
  setPageOffset: (offset: number) => void;
  loadActiveTablePage: () => Promise<void>;
}

/** 1:1 DatabaseRulesEditor (DatabaseTableBrowser.swift:287-360) */
export const DatabaseRulesEditor: React.FC<DatabaseRulesEditorProps> = ({
  tablePage,
  matchAny,
  setMatchAny,
  filters,
  setFilters,
  sorts,
  setSorts,
  setPageOffset,
  loadActiveTablePage,
}) => {
  const { t } = useI18n();

  return (
    <div
      style={{
        padding: "8px 10px",
        background: "var(--fs-listing)",
        borderBottom: "1px solid var(--fs-track)",
        display: "flex",
        flexDirection: "column",
        gap: 6,
        fontSize: 11,
      }}
    >
      <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
        <span style={{ fontWeight: 600, color: "var(--fs-muted)" }}>
          {t("筛选条件")}
        </span>
        <WorkbenchDropdown
          compact
          value={matchAny ? "any" : "all"}
          choices={[
            { value: "all", label: t("满足全部") },
            { value: "any", label: t("满足任一") },
          ]}
          onChange={(v) => setMatchAny(v === "any")}
          style={{ width: 108 }}
        />
        <button
          type="button"
          className="fs-btn compact"
          onClick={() =>
            setFilters([
              ...filters,
              { column: 0, op: 0, first: "", second: "" },
            ])
          }
        >
          {t("添加条件")}
        </button>
        <div style={{ flex: 1 }} />
        <span style={{ fontWeight: 600, color: "var(--fs-muted)" }}>
          {t("排序")}
        </span>
        <button
          type="button"
          className="fs-btn compact"
          onClick={() => setSorts([...sorts, { column: 0, ascending: true }])}
        >
          {t("添加排序")}
        </button>
      </div>

      {filters.length === 0 && sorts.length === 0 && (
        <div style={{ color: "var(--fs-muted)" }}>
          {t("未添加筛选条件")}
        </div>
      )}

      {filters.map((f, idx) => (
        <div
          key={`f-${idx}`}
          style={{ display: "flex", gap: 6, alignItems: "center" }}
        >
          <WorkbenchDropdown
            compact
            value={f.column}
            choices={tablePage.columns.map((c, ci) => ({
              value: ci,
              label: c,
            }))}
            onChange={(col) => {
              const next = [...filters];
              next[idx] = { ...f, column: col };
              setFilters(next);
            }}
            style={{ width: 155 }}
          />
          <WorkbenchDropdown
            compact
            value={f.op}
            choices={[
              { value: 0, label: "=" },
              { value: 1, label: "<>" },
              { value: 2, label: "<" },
              { value: 3, label: "<=" },
              { value: 4, label: ">" },
              { value: 5, label: ">=" },
              { value: 6, label: "LIKE %…%" },
              { value: 7, label: t("开头为") },
              { value: 8, label: t("结尾为") },
              { value: 9, label: t("为空 (NULL)") },
              { value: 10, label: t("不为空") },
              { value: 11, label: t("介于") },
            ]}
            onChange={(op) => {
              const next = [...filters];
              next[idx] = { ...f, op };
              setFilters(next);
            }}
            style={{ width: 124 }}
          />
          {f.op !== 9 && f.op !== 10 && (
            <input
              className="fs-input"
              style={{ width: 180, height: 24 }}
              placeholder={t("筛选值")}
              value={f.first}
              onChange={(e) => {
                const next = [...filters];
                next[idx] = { ...f, first: e.target.value };
                setFilters(next);
              }}
              onKeyDown={(e) => {
                if (e.key === "Enter") {
                  setPageOffset(0);
                  void loadActiveTablePage();
                }
              }}
            />
          )}
          {f.op === 11 && (
            <input
              className="fs-input"
              style={{ width: 180, height: 24 }}
              placeholder={t("结束值")}
              value={f.second}
              onChange={(e) => {
                const next = [...filters];
                next[idx] = { ...f, second: e.target.value };
                setFilters(next);
              }}
            />
          )}
          <button
            type="button"
            className="fs-btn-icon sm"
            onClick={() => setFilters(filters.filter((_, i) => i !== idx))}
          >
            <X size={12} />
          </button>
        </div>
      ))}

      {sorts.map((s, idx) => (
        <div
          key={`s-${idx}`}
          style={{ display: "flex", gap: 6, alignItems: "center" }}
        >
          <WorkbenchDropdown
            compact
            value={s.column}
            choices={tablePage.columns.map((c, ci) => ({
              value: ci,
              label: c,
            }))}
            onChange={(col) => {
              const next = [...sorts];
              next[idx] = { ...s, column: col };
              setSorts(next);
            }}
            style={{ width: 155 }}
          />
          <WorkbenchDropdown
            compact
            value={s.ascending ? "asc" : "desc"}
            choices={[
              { value: "asc", label: `${t("升序")} (ASC)` },
              { value: "desc", label: `${t("降序")} (DESC)` },
            ]}
            onChange={(dir) => {
              const next = [...sorts];
              next[idx] = { ...s, ascending: dir === "asc" };
              setSorts(next);
            }}
            style={{ width: 124 }}
          />
          <button
            type="button"
            className="fs-btn-icon sm"
            onClick={() => setSorts(sorts.filter((_, i) => i !== idx))}
          >
            <X size={12} />
          </button>
        </div>
      ))}

      <div
        style={{
          display: "flex",
          justifyContent: "flex-end",
          gap: 6,
          paddingTop: 2,
        }}
      >
        <button
          type="button"
          className="fs-btn compact"
          onClick={() => {
            setFilters([]);
            setSorts([]);
            setPageOffset(0);
          }}
        >
          {t("清除")}
        </button>
        <button
          type="button"
          className="fs-btn fs-btn-primary compact"
          onClick={() => {
            setPageOffset(0);
            void loadActiveTablePage();
          }}
        >
          {t("应用")}
        </button>
      </div>
    </div>
  );
};

export interface DatabaseTableFooterProps {
  tablePage: DbTablePage | null;
  pageOffset: number;
  pageSize: number;
  setPageOffset: (offset: number) => void;
  setPageSize: (size: number) => void;
  showExecutedSql: boolean;
  setShowExecutedSql: React.Dispatch<React.SetStateAction<boolean>>;
  selectedCellCount: number;
  selectedRowIndices: number[];
  onStartInsertRowDraft: () => void;
  setInlineRowDraft: (next: InlineRowDraftState | null) => void;
  openBatchEditModal: () => void;
  openPasteFromClipboardModal: () => Promise<void>;
}

export const DatabaseTableFooter: React.FC<DatabaseTableFooterProps> = ({
  tablePage,
  pageOffset,
  pageSize,
  setPageOffset,
  setPageSize,
  showExecutedSql,
  setShowExecutedSql,
  selectedCellCount,
  selectedRowIndices,
  onStartInsertRowDraft,
  setInlineRowDraft,
  openBatchEditModal,
  openPasteFromClipboardModal,
}) => {
  const { t } = useI18n();

  return (
    <>
      {tablePage?.executedSql && (
        <div
          style={{
            padding: "4px 9px",
            borderTop: "1px solid var(--fs-track)",
            background: "var(--fs-listing)",
            fontSize: 11,
            color: "var(--fs-muted)",
            display: "flex",
            alignItems: "center",
            gap: 8,
            cursor: "pointer",
          }}
          onClick={() => setShowExecutedSql((v) => !v)}
        >
          <strong style={{ whiteSpace: "nowrap", flexShrink: 0 }}>
            {showExecutedSql ? "▾" : "▸"} {t("db.executedSql")}
          </strong>
          <code
            style={{
              overflow: "hidden",
              textOverflow: "ellipsis",
              whiteSpace: showExecutedSql ? "pre-wrap" : "nowrap",
              color: "var(--fs-dim)",
            }}
          >
            {tablePage.executedSql}
          </code>
        </div>
      )}

      <div
        className="fs-pane-bar"
        style={{ height: 36, minHeight: 36, padding: "0 9px" }}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
          <button
            type="button"
            className="fs-btn-icon sm"
            disabled={!tablePage?.canInsert}
            title={t("db.insertRow")}
            onClick={onStartInsertRowDraft}
          >
            <Plus size={14} />
          </button>
          <button
            type="button"
            className="fs-btn-icon sm"
            disabled={
              !tablePage ||
              tablePage.snapshotId === 0 ||
              selectedRowIndices.length === 0
            }
            title={t("db.deleteRows")}
            onClick={() => {
              if (selectedRowIndices.length === 0) return;
              setInlineRowDraft({
                kind: "delete",
                rowIndices: selectedRowIndices,
                previewSql: null,
              });
            }}
          >
            <Trash2 size={13} />
          </button>

          {tablePage?.canInsert && (
            <button
              type="button"
              className="fs-btn compact"
              onClick={() => void openPasteFromClipboardModal()}
            >
              <ClipboardPaste size={11} />
              <span>{t("db.pasteRows")}</span>
            </button>
          )}

          {selectedCellCount > 1 &&
            tablePage &&
            tablePage.snapshotId !== 0 && (
              <button
                type="button"
                className="fs-btn fs-btn-primary compact"
                onClick={openBatchEditModal}
              >
                <Edit3 size={11} />
                <span>{t("db.batchEditCells", selectedCellCount)}</span>
              </button>
            )}

          {tablePage && (
            <span
              className="fs-mono"
              style={{
                color: "var(--fs-muted)",
                fontSize: 11,
                marginLeft: 4,
              }}
            >
              {tablePage.rows.length === 0
                ? `0 ${t("行")}`
                : t(
                    "db.rowsRange",
                    pageOffset + 1,
                    pageOffset + tablePage.rows.length
                  )}
            </span>
          )}
        </div>

        <div style={{ display: "flex", alignItems: "center", gap: 7 }}>
          <span style={{ color: "var(--fs-muted)", fontSize: 11 }}>
            {t("db.perPage")}
          </span>
          <WorkbenchDropdown
            compact
            value={pageSize}
            choices={[
              { value: 50, label: "50" },
              { value: 100, label: "100" },
              { value: 200, label: "200" },
            ]}
            onChange={(nextSize) => {
              setPageSize(nextSize);
              setPageOffset(0);
            }}
            style={{ width: 74 }}
          />
          <button
            type="button"
            className="fs-btn-icon sm"
            disabled={pageOffset === 0}
            onClick={() => setPageOffset(Math.max(0, pageOffset - pageSize))}
          >
            <ChevronLeft size={14} />
          </button>
          <button
            type="button"
            className="fs-btn-icon sm"
            disabled={!tablePage?.more}
            onClick={() => setPageOffset(pageOffset + pageSize)}
          >
            <ChevronRight size={14} />
          </button>
        </div>
      </div>
    </>
  );
};
