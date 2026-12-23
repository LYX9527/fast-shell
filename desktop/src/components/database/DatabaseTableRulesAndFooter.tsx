import React from "react";
import { ChevronLeft, ChevronRight, Plus, Trash2, X } from "lucide-react";
import { useI18n } from "../../i18n";
import type {
  DbFilterRule,
  DbSortRule,
  DbTablePage,
} from "../../types";
import { WorkbenchDropdown } from "../WorkbenchChrome";
import type { InlineRowDraftState } from "./dbUtils";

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
  selectedRowIndices: number[];
  setInlineRowDraft: (next: InlineRowDraftState | null) => void;
}

export const DatabaseTableFooter: React.FC<DatabaseTableFooterProps> = ({
  tablePage,
  pageOffset,
  pageSize,
  setPageOffset,
  setPageSize,
  showExecutedSql,
  setShowExecutedSql,
  selectedRowIndices,
  setInlineRowDraft,
}) => {
  const { t } = useI18n();

  return (
    <>
      {/* Executed SQL Collapsible Footer */}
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

      {/* 36px Grid Action & Pagination Footer (`+` `-` `第 1–100 行` ... `每页 [100 ▾] < >`) */}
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
            onClick={() => {
              if (!tablePage) return;
              const fields: Record<
                number,
                { mode: "default" | "value" | "null"; val: string }
              > = {};
              tablePage.columns.forEach((_, idx) => {
                const flags = tablePage.insertColumnFlags[idx] ?? 7;
                fields[idx] = {
                  mode: (flags & 4) !== 0 ? "default" : "value",
                  val: "",
                };
              });
              setInlineRowDraft({
                kind: "insert",
                fields,
                previewSql: null,
              });
            }}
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
          {tablePage && (
            <span
              className="fs-mono"
              style={{ color: "var(--fs-muted)", fontSize: 11 }}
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
