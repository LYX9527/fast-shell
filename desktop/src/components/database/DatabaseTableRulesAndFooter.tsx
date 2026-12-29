import React, { useRef, useState } from "react";
import { createPortal } from "react-dom";
import {
  AlertTriangle,
  ArrowDownToLine,
  ArrowUpToLine,
  Check,
  ChevronDown,
  ChevronLeft,
  ChevronRight,
  Copy,
  Database,
  Edit3,
  Eye,
  Filter,
  MessageSquare,
  Minus,
  Plus,
  RefreshCw,
  SlidersHorizontal,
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
import { mountDbCellsToFederatedSql } from "../filesql/federatedSqlBus";
import type { TableMaintAction } from "./dbUtils";

export interface DatabaseTableToolbarProps {
  activeObject: DbObjectEntry;
  tablePage: DbTablePage | null;
  selectedCellCount: number;
  showFilterBar: boolean;
  setShowFilterBar: React.Dispatch<React.SetStateAction<boolean>>;
  readOnlyLocked?: boolean;
  showValueInspector?: boolean;
  onToggleValueInspector?: () => void;
  onOpenDesignTable?: () => void;
  onOpenExportTable?: () => void;
  onOpenImportTable?: () => void;
  onStartInsertRowDraft?: () => void;
  copySelectionToClipboard: (includeHeader?: boolean) => Promise<void>;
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
  readOnlyLocked = false,
  showValueInspector = false,
  onToggleValueInspector,
  onOpenDesignTable,
  onOpenExportTable,
  onOpenImportTable,
  onStartInsertRowDraft,
  copySelectionToClipboard,
  openTableMaint,
  loadActiveTablePage,
}) => {
  const { t } = useI18n();
  const isView = activeObject.objectType.toUpperCase().includes("VIEW");

  return (
    <div
      className="fs-pane-bar"
      style={{ height: 34, minHeight: 34, background: "var(--fs-surface)" }}
    >
      <div style={{ display: "flex", alignItems: "center", gap: 7 }}>
        <TableIcon size={13} color="var(--fs-accent)" />
        <strong style={{ fontSize: 12 }}>{activeObject.name}</strong>

        {!isView && onStartInsertRowDraft && (
          <button
            type="button"
            className="fs-btn compact"
            disabled={readOnlyLocked || !tablePage?.canInsert}
            onClick={onStartInsertRowDraft}
          >
            <Plus size={11} />
            <span>新增行</span>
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
      </div>

      <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
        {!isView && onOpenDesignTable && (
          <button
            type="button"
            className="fs-btn compact"
            onClick={onOpenDesignTable}
          >
            <SlidersHorizontal size={11} />
            <span>{t("db.designTable")}</span>
          </button>
        )}

        {!isView && onOpenImportTable && (
          <button
            type="button"
            className="fs-btn compact"
            disabled={readOnlyLocked}
            onClick={onOpenImportTable}
          >
            <ArrowUpToLine size={11} />
            <span>{t("db.importDataBtn")}</span>
          </button>
        )}

        {onOpenExportTable && (
          <button
            type="button"
            className="fs-btn compact"
            onClick={onOpenExportTable}
          >
            <ArrowDownToLine size={11} />
            <span>{t("db.exportDataBtn")}</span>
          </button>
        )}

        {tablePage && tablePage.columns.length > 0 && (
          <button
            type="button"
            className="fs-btn compact"
            title={t("将当前数据表结果集一键送入 DuckDB 联邦分析会话 (db_*)")}
            onClick={() =>
              void mountDbCellsToFederatedSql({
                name: activeObject.name,
                columns: tablePage.columns,
                rows: tablePage.rows,
                displaySource: `DB Table · ${activeObject.name}`,
              })
            }
          >
            <Database size={11} />
            <span>{t("送入联邦 SQL (DuckDB)")}</span>
          </button>
        )}

        {!isView && (
          <WorkbenchMenuButton
            ariaLabel={t("表结构与维护")}
            align="right"
            className="fs-btn compact"
            disabled={readOnlyLocked}
            items={[
              ...(onOpenDesignTable
                ? [
                    {
                      label: t("db.designTableMenu"),
                      icon: <SlidersHorizontal size={11} />,
                      onClick: onOpenDesignTable,
                    },
                  ]
                : []),
              {
                label: "新增字段",
                icon: <Plus size={11} />,
                separatorBefore: Boolean(onOpenDesignTable),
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
        )}

        <button
          type="button"
          className={`fs-btn compact ${showFilterBar ? "fs-btn-primary" : ""}`}
          onClick={() => setShowFilterBar((v) => !v)}
        >
          <Filter size={11} /> {t("db.filterAndSort")}
        </button>

        {onToggleValueInspector && (
          <button
            type="button"
            className={`fs-btn compact ${
              showValueInspector ? "fs-btn-primary" : ""
            }`}
            onClick={onToggleValueInspector}
          >
            <Eye size={11} /> {t("db.valueInspector")}
          </button>
        )}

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
              { value: 12, label: t("db.opNotLike") },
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
            style={{ width: 146 }}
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
  busy: boolean;
  hasPendingInlineChanges: boolean;
  hasInlineInsert: boolean;
  selectedRowIndices: number[];
  onStartInsertRowDraft: () => void;
  onRequestDeleteRows: () => void;
  onCommitInlineChanges: () => void;
  onDiscardInlineChanges: () => void;
  onRefresh: () => void;
}

export const DatabaseTableFooter: React.FC<DatabaseTableFooterProps> = ({
  tablePage,
  pageOffset,
  pageSize,
  setPageOffset,
  setPageSize,
  busy,
  hasPendingInlineChanges,
  hasInlineInsert,
  selectedRowIndices,
  onStartInsertRowDraft,
  onRequestDeleteRows,
  onCommitInlineChanges,
  onDiscardInlineChanges,
  onRefresh,
}) => {
  const { t } = useI18n();
  const sqlRef = useRef<HTMLElement | null>(null);
  const [sqlTipRect, setSqlTipRect] = useState<{
    left: number;
    bottom: number;
  } | null>(null);

  const canDeleteExisting =
    !busy &&
    Boolean(tablePage && tablePage.snapshotId !== 0) &&
    selectedRowIndices.length > 0;
  const canDelete = canDeleteExisting || (!busy && hasInlineInsert);

  return (
    <div
      className="fs-pane-bar"
      style={{
        height: 34,
        minHeight: 34,
        padding: "0 9px",
        borderTop: "1px solid var(--fs-track)",
        gap: 8,
      }}
    >
      {/* Bottom Left Action Group: Add / Delete / Commit / Discard / Refresh */}
      <div
        style={{
          display: "flex",
          alignItems: "center",
          gap: 4,
          flexShrink: 0,
        }}
      >
        <button
          type="button"
          className="fs-btn-icon sm"
          disabled={busy || !tablePage?.canInsert}
          title={`${t("db.insertRow")} (Ctrl+N)`}
          onClick={onStartInsertRowDraft}
        >
          <Plus size={14} />
        </button>

        <button
          type="button"
          className="fs-btn-icon sm"
          disabled={!canDelete}
          title={t("db.deleteRows")}
          onClick={onRequestDeleteRows}
        >
          <Minus size={14} />
        </button>

        <div
          style={{
            width: 1,
            height: 14,
            background: "var(--fs-track)",
            margin: "0 3px",
          }}
        />

        <button
          type="button"
          className="fs-btn-icon sm"
          disabled={busy || !hasPendingInlineChanges}
          title={`${t("db.saveChanges")} (Enter / Ctrl+S)`}
          style={
            hasPendingInlineChanges
              ? {
                  color: "var(--fs-good)",
                  background: "rgba(115, 218, 202, 0.14)",
                }
              : undefined
          }
          onClick={onCommitInlineChanges}
        >
          <Check size={14} strokeWidth={2.4} />
        </button>

        <button
          type="button"
          className="fs-btn-icon sm"
          disabled={busy || !hasPendingInlineChanges}
          title={`${t("db.discardChanges")} (Esc)`}
          style={
            hasPendingInlineChanges
              ? {
                  color: "var(--fs-error)",
                  background: "rgba(235, 87, 87, 0.14)",
                }
              : undefined
          }
          onClick={onDiscardInlineChanges}
        >
          <X size={14} strokeWidth={2.2} />
        </button>

        <button
          type="button"
          className="fs-btn-icon sm"
          disabled={busy || hasPendingInlineChanges}
          title={t("db.refresh")}
          onClick={onRefresh}
        >
          <RefreshCw size={12} />
        </button>
      </div>

      {/* Left-aligned Executed SQL with full-SQL hover preview */}
      <div
        style={{
          flex: 1,
          minWidth: 0,
          display: "flex",
          alignItems: "center",
          gap: 8,
        }}
      >
        {tablePage?.executedSql && (
          <>
            <div
              style={{
                width: 1,
                height: 14,
                background: "var(--fs-track)",
                flexShrink: 0,
              }}
            />
            <code
              ref={sqlRef}
              className="fs-mono"
              title={tablePage.executedSql}
              onMouseEnter={() => {
                const el = sqlRef.current;
                if (!el) return;
                const r = el.getBoundingClientRect();
                setSqlTipRect({
                  left: Math.max(8, Math.min(r.left, window.innerWidth - 520)),
                  bottom: Math.max(8, window.innerHeight - r.top + 6),
                });
              }}
              onMouseLeave={() => setSqlTipRect(null)}
              style={{
                flex: 1,
                minWidth: 0,
                textAlign: "left",
                fontSize: 10.5,
                color: sqlTipRect ? "var(--fs-ink)" : "var(--fs-muted)",
                overflow: "hidden",
                textOverflow: "ellipsis",
                whiteSpace: "nowrap",
                padding: "3px 0",
              }}
            >
              {tablePage.executedSql}
            </code>
          </>
        )}
      </div>

      {/* Right Record Range + Pagination */}
      <div
        style={{
          display: "flex",
          alignItems: "center",
          gap: 7,
          flexShrink: 0,
        }}
      >
        {tablePage && (
          <>
            <div
              style={{
                width: 1,
                height: 14,
                background: "var(--fs-track)",
                flexShrink: 0,
              }}
            />
            <span
              className="fs-mono"
              style={{
                color: "var(--fs-muted)",
                fontSize: 11,
                whiteSpace: "nowrap",
              }}
            >
              {tablePage.rows.length === 0
                ? t("db.zeroRecords")
                : t(
                    "db.rowsRange",
                    pageOffset + 1,
                    pageOffset + tablePage.rows.length
                  )}
            </span>
          </>
        )}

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
            if (hasPendingInlineChanges) return;
            setPageSize(nextSize);
            setPageOffset(0);
          }}
          style={{ width: 74 }}
        />
        <button
          type="button"
          className="fs-btn-icon sm"
          disabled={busy || hasPendingInlineChanges || pageOffset === 0}
          onClick={() => setPageOffset(Math.max(0, pageOffset - pageSize))}
        >
          <ChevronLeft size={14} />
        </button>
        <button
          type="button"
          className="fs-btn-icon sm"
          disabled={busy || hasPendingInlineChanges || !tablePage?.more}
          onClick={() => setPageOffset(pageOffset + pageSize)}
        >
          <ChevronRight size={14} />
        </button>
      </div>

      {sqlTipRect &&
        tablePage?.executedSql &&
        createPortal(
          <div
            className="fs-mono"
            style={{
              position: "fixed",
              left: sqlTipRect.left,
              bottom: sqlTipRect.bottom,
              maxWidth: "min(680px, calc(100vw - 24px))",
              zIndex: 900,
              padding: "8px 11px",
              borderRadius: 6,
              background: "var(--fs-popup)",
              border: "1px solid var(--fs-edge)",
              boxShadow: "0 8px 24px rgba(0, 0, 0, 0.36)",
              color: "var(--fs-ink)",
              fontSize: 11,
              lineHeight: 1.45,
              whiteSpace: "pre-wrap",
              wordBreak: "break-word",
              pointerEvents: "none",
            }}
          >
            {tablePage.executedSql}
          </div>,
          document.body
        )}
    </div>
  );
};
