import React from "react";
import {
  ArrowDownToLine,
  Check,
  ChevronDown,
  ChevronRight,
  Copy,
  Database,
  Eye,
  Layers,
  RotateCcw,
} from "lucide-react";
import { useI18n } from "../../i18n";
import type { DbCell, DbQueryResult } from "../../types";
import { mountDbCellsToFederatedSql } from "../filesql/federatedSqlBus";
import { WorkbenchFloatingContextMenu } from "../WorkbenchChrome";
import { SmartEntityLensFloatingItems } from "../workbench/smartEntityLens";
import { qualifiedRelation, quoteIdent, quoteLiteral } from "./dbUtils";
import {
  buildCopyAsSqlInsert,
  buildCopyAsSqlUpdate,
} from "./sqlStatementSplitter";

export interface ResultCellOverride {
  value: string;
  isNull: boolean;
}

export interface NormalizedResultSelectionBox {
  minR: number;
  maxR: number;
  minC: number;
  maxC: number;
}

export function inferSingleTableFromSql(
  sql?: string
): { schema: string; table: string } | null {
  if (!sql) return null;
  const upper = sql.toUpperCase();
  if (
    upper.includes(" JOIN ") ||
    upper.includes(" UNION ") ||
    upper.includes(" GROUP BY ")
  ) {
    return null;
  }
  const match = /\bFROM\s+([`"\[\]A-Za-z0-9_.]+)/i.exec(sql);
  if (!match) return null;
  const clean = match[1].replace(/[`"\[\]]/g, "");
  const parts = clean.split(".").filter(Boolean);
  if (parts.length === 2) return { schema: parts[0], table: parts[1] };
  if (parts.length === 1) return { schema: "", table: parts[0] };
  return null;
}

export function buildResultGeneratedUpdateStatements(params: {
  res: DbQueryResult | undefined;
  stagedOverrides: Record<string, ResultCellOverride>;
  inferredTable: { schema: string; table: string } | null;
  database: string;
  engine: string;
}): string[] {
  const { res, stagedOverrides, inferredTable, database, engine } = params;
  const keys = Object.keys(stagedOverrides);
  if (!res || keys.length === 0 || res.columns.length === 0) return [];
  const targetRel = inferredTable
    ? qualifiedRelation(
        database,
        inferredTable.schema,
        inferredTable.table,
        engine
      )
    : quoteIdent("query_result", engine);

  const byRow: Record<number, Record<number, ResultCellOverride>> = {};
  for (const [k, ov] of Object.entries(stagedOverrides)) {
    const [rs, cs] = k.split("-");
    const r = Number(rs);
    const c = Number(cs);
    if (!byRow[r]) byRow[r] = {};
    byRow[r][c] = ov;
  }

  const idIdx = res.columns.findIndex((c) => c.toLowerCase() === "id");
  const stmts: string[] = [];

  for (const rStr of Object.keys(byRow)) {
    const r = Number(rStr);
    const origRow = res.rows[r];
    if (!origRow) continue;
    const colMap = byRow[r];
    const setParts = Object.entries(colMap).map(([cStr, ov]) => {
      const c = Number(cStr);
      const qCol = quoteIdent(res.columns[c] ?? `col_${c}`, engine);
      if (ov.isNull) return `${qCol} = NULL`;
      const origKind = origRow[c]?.kind;
      if (origKind === 1 && /^-?\d+(\.\d+)?$/.test(ov.value)) {
        return `${qCol} = ${ov.value}`;
      }
      return `${qCol} = ${quoteLiteral(ov.value)}`;
    });

    const whereCols =
      idIdx >= 0
        ? [idIdx]
        : res.columns
            .map((_, idx) => idx)
            .filter(
              (idx) =>
                origRow[idx] &&
                origRow[idx].kind !== 3 &&
                origRow[idx].kind !== 4
            );
    const whereParts = whereCols.map((c) => {
      const qCol = quoteIdent(res.columns[c] ?? `col_${c}`, engine);
      const orig = origRow[c];
      if (!orig || orig.kind === 2) return `${qCol} IS NULL`;
      if (orig.kind === 1 && /^-?\d+(\.\d+)?$/.test(orig.value)) {
        return `${qCol} = ${orig.value}`;
      }
      return `${qCol} = ${quoteLiteral(orig.value)}`;
    });

    if (setParts.length > 0 && whereParts.length > 0) {
      stmts.push(
        `UPDATE ${targetRel} SET ${setParts.join(", ")} WHERE ${whereParts.join(
          " AND "
        )};`
      );
    }
  }
  return stmts;
}

export const DatabaseSqlResultHeaderBar: React.FC<{
  res: DbQueryResult | undefined;
  elapsedMs: number | undefined;
  engine: string;
  database: string;
  hasSelection: boolean;
  showValueInspector?: boolean;
  loadingMore: boolean;
  onCopyWithHeaders: () => void;
  onExportSql?: () => void;
  onLoadMore?: () => void;
  onToggleValueInspector?: () => void;
  onStatusMessage: (msg: string) => void;
}> = ({
  res,
  elapsedMs,
  engine,
  database,
  hasSelection,
  showValueInspector,
  loadingMore,
  onCopyWithHeaders,
  onExportSql,
  onLoadMore,
  onToggleValueInspector,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  return (
    <div
      style={{
        height: 29,
        minHeight: 29,
        padding: "0 10px",
        borderBottom: "1px solid var(--fs-track)",
        background: "var(--fs-surface)",
        display: "flex",
        alignItems: "center",
        justifyContent: "space-between",
        fontSize: 11,
      }}
    >
      <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
        <span style={{ fontWeight: 600 }}>{t("查询结果")}</span>
        {hasSelection && res && res.columns.length > 0 && (
          <button
            type="button"
            className="fs-btn compact"
            style={{ height: 21 }}
            onClick={onCopyWithHeaders}
          >
            <Copy size={10} />
            <span>{t("复制选中内容（含表头）")}</span>
          </button>
        )}
        {res && res.columns.length > 0 && onExportSql && (
          <button
            type="button"
            className="fs-btn compact"
            style={{ height: 21 }}
            onClick={onExportSql}
          >
            <ArrowDownToLine size={10} />
            <span>{t("db.exportDataBtn")}</span>
          </button>
        )}
        {res && res.columns.length > 0 && (
          <button
            type="button"
            className="fs-btn compact"
            style={{ height: 21 }}
            title={t("将当前查询结果集送入内嵌 DuckDB 联邦分析会话 (db_*)")}
            onClick={() =>
              void mountDbCellsToFederatedSql({
                name: database ? `${database}_query` : "query_result",
                columns: res.columns,
                rows: res.rows,
                displaySource: `${engine.toUpperCase()} · ${
                  database || "Query"
                }`,
                onToast: onStatusMessage,
              }).catch((e) => onStatusMessage(String(e)))
            }
          >
            <Database size={10} />
            <span>{t("送入联邦 SQL (DuckDB)")}</span>
          </button>
        )}
        {res?.more && onLoadMore && (
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            style={{ height: 21 }}
            disabled={loadingMore}
            onClick={onLoadMore}
          >
            <ChevronDown size={10} />
            <span>
              {loadingMore ? t("db.loadingMore") : t("db.loadMore1000")}
            </span>
          </button>
        )}
        {onToggleValueInspector && (
          <button
            type="button"
            className={`fs-btn compact ${
              showValueInspector ? "fs-btn-primary" : ""
            }`}
            style={{ height: 21 }}
            onClick={onToggleValueInspector}
          >
            <Eye size={10} />
            <span>{t("db.valueInspector")}</span>
          </button>
        )}
      </div>
      {res && (
        <div
          className="fs-mono"
          style={{
            display: "flex",
            alignItems: "center",
            gap: 10,
            color: "var(--fs-muted)",
          }}
        >
          <span>
            {res.columns.length > 0
              ? `${res.rows.length}${res.more ? "+" : ""} ${t("行")}`
              : `${t("影响")} ${Math.max(0, res.updates)} ${t("行")}`}
          </span>
          {res.updates > 0 && res.columns.length > 0 && (
            <span>{`${t("影响")} ${res.updates} ${t("行")}`}</span>
          )}
          {elapsedMs !== undefined && <span>{`${elapsedMs} ms`}</span>}
        </div>
      )}
    </div>
  );
};

export const DatabaseSqlResultStagedBar: React.FC<{
  stagedCount: number;
  canCommitDirect: boolean;
  committing: boolean;
  generatedUpdateStatements: string[];
  showSqlPreview: boolean;
  onToggleSqlPreview: () => void;
  onCommit: () => void;
  onDiscardAll: () => void;
  onStatusMessage: (msg: string) => void;
}> = ({
  stagedCount,
  canCommitDirect,
  committing,
  generatedUpdateStatements,
  showSqlPreview,
  onToggleSqlPreview,
  onCommit,
  onDiscardAll,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  return (
    <div
      style={{
        borderBottom: "1px solid var(--fs-track)",
        background: "var(--fs-selected)",
        display: "flex",
        flexDirection: "column",
        fontSize: 11.5,
      }}
    >
      <div
        style={{
          padding: "5px 10px",
          display: "flex",
          alignItems: "center",
          gap: 8,
        }}
      >
        <Layers size={12} color="var(--fs-accent)" />
        <strong>{`待提交变更：修改 ${stagedCount} 处`}</strong>
        <div style={{ flex: 1 }} />
        {canCommitDirect && (
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            disabled={committing}
            onClick={onCommit}
          >
            <Check size={11} />
            <span>{committing ? "正在提交…" : "提交更改 (⌘S)"}</span>
          </button>
        )}
        <button
          type="button"
          className="fs-btn compact"
          disabled={generatedUpdateStatements.length === 0}
          onClick={onToggleSqlPreview}
        >
          <Eye size={11} />
          <span>{showSqlPreview ? "收起 SQL" : "预览 SQL"}</span>
        </button>
        <button
          type="button"
          className="fs-btn compact"
          disabled={generatedUpdateStatements.length === 0}
          onClick={async () => {
            await navigator.clipboard.writeText(
              generatedUpdateStatements.join("\n")
            );
            onStatusMessage(t("common.copied"));
          }}
        >
          <Copy size={11} />
          <span>复制 UPDATE</span>
        </button>
        <button
          type="button"
          className="fs-btn compact"
          disabled={committing}
          onClick={onDiscardAll}
        >
          <RotateCcw size={11} />
          <span>撤销全部</span>
        </button>
      </div>
      {showSqlPreview && generatedUpdateStatements.length > 0 && (
        <pre
          className="fs-mono"
          style={{
            margin: 0,
            padding: "6px 10px",
            borderTop: "1px solid var(--fs-track)",
            background: "var(--fs-listing)",
            color: "var(--fs-accent)",
            fontSize: 11,
            maxHeight: 84,
            overflow: "auto",
          }}
        >
          {generatedUpdateStatements.join("\n")}
        </pre>
      )}
    </div>
  );
};

export const DatabaseSqlResultExecutedStrip: React.FC<{
  res: DbQueryResult;
  elapsedMs: number | undefined;
  showExecSql: boolean;
  onToggleShowExecSql: () => void;
}> = ({ res, elapsedMs, showExecSql, onToggleShowExecSql }) => {
  const { t } = useI18n();
  if (!res.executedSql) return null;
  return (
    <div
      style={{
        padding: "5px 10px",
        borderTop: "1px solid var(--fs-track)",
        background: "var(--fs-surface)",
        fontSize: 11,
        color: "var(--fs-muted)",
        display: "flex",
        alignItems: "flex-start",
        justifyContent: "space-between",
        gap: 10,
        cursor: "pointer",
      }}
      onClick={onToggleShowExecSql}
    >
      <div
        style={{
          display: "flex",
          alignItems: "flex-start",
          gap: 6,
          minWidth: 0,
          flex: 1,
        }}
      >
        <strong
          style={{
            whiteSpace: "nowrap",
            flexShrink: 0,
            display: "inline-flex",
            alignItems: "center",
            gap: 3,
          }}
        >
          {showExecSql ? <ChevronDown size={12} /> : <ChevronRight size={12} />}
          <span>{t("db.executedSql")}</span>
        </strong>
        <code
          className="fs-mono"
          style={{
            overflow: "hidden",
            textOverflow: "ellipsis",
            whiteSpace: showExecSql ? "pre-wrap" : "nowrap",
            color: "var(--fs-accent)",
            maxHeight: showExecSql ? 84 : 18,
          }}
        >
          {res.executedSql}
        </code>
      </div>
      <div
        className="fs-mono"
        style={{
          display: "flex",
          alignItems: "center",
          gap: 10,
          flexShrink: 0,
          color: "var(--fs-dim)",
        }}
      >
        {res.columns.length > 0 && (
          <span>{`${t("返回")} ${res.rows.length} ${t("行")}`}</span>
        )}
        <span>{`${t("影响")} ${Math.max(0, res.updates)} ${t("行")}`}</span>
        {elapsedMs !== undefined && <span>{`${elapsedMs} ms`}</span>}
      </div>
    </div>
  );
};

export const DatabaseSqlResultContextMenu: React.FC<{
  resCtxMenu: { x: number; y: number; r: number; c: number };
  res: DbQueryResult;
  tabId?: string;
  readOnlyLocked: boolean;
  engine: string;
  database: string;
  inferredTable: { schema: string; table: string } | null;
  normalizedResBox: NormalizedResultSelectionBox | null;
  resolveCell: (r: number, c: number) => DbCell | undefined;
  onOpenCellEditor: (r: number, c: number) => void;
  onStageCellOverride: (
    r: number,
    c: number,
    val: string,
    isNull: boolean
  ) => void;
  onCopyTsv: (includeHeader: boolean) => void;
  onCopyJson: () => void;
  onClose: () => void;
  onStatusMessage: (msg: string) => void;
}> = ({
  resCtxMenu,
  res,
  tabId,
  readOnlyLocked,
  engine,
  database,
  inferredTable,
  normalizedResBox,
  resolveCell,
  onOpenCellEditor,
  onStageCellOverride,
  onCopyTsv,
  onCopyJson,
  onClose,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const clickedCell = resolveCell(resCtxMenu.r, resCtxMenu.c);
  const lensValue =
    clickedCell && clickedCell.kind !== 2 ? clickedCell.value.trim() : "";

  return (
    <WorkbenchFloatingContextMenu
      x={resCtxMenu.x}
      y={resCtxMenu.y}
      minWidth={210}
      onMouseDown={(e) => e.stopPropagation()}
    >
      {!readOnlyLocked && (
        <>
          <button
            type="button"
            className="fs-ctx-item"
            onClick={() => {
              onOpenCellEditor(resCtxMenu.r, resCtxMenu.c);
              onClose();
            }}
          >
            <span>原位编辑单元格</span>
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
              if (normalizedResBox) {
                for (
                  let r = normalizedResBox.minR;
                  r <= normalizedResBox.maxR;
                  r++
                ) {
                  for (
                    let c = normalizedResBox.minC;
                    c <= normalizedResBox.maxC;
                    c++
                  ) {
                    onStageCellOverride(r, c, "", true);
                  }
                }
              } else {
                onStageCellOverride(resCtxMenu.r, resCtxMenu.c, "", true);
              }
              onClose();
            }}
          >
            <span>{t("db.setNull")}</span>
          </button>
          <div className="fs-ctx-sep" />
        </>
      )}
      <button
        type="button"
        className="fs-ctx-item"
        onClick={async () => {
          const cell = resolveCell(resCtxMenu.r, resCtxMenu.c);
          await navigator.clipboard.writeText(
            !cell || cell.kind === 2 ? "NULL" : cell.value
          );
          onStatusMessage(t("common.copied"));
          onClose();
        }}
      >
        <span>{t("复制单元格")}</span>
      </button>
      <button
        type="button"
        className="fs-ctx-item"
        onClick={() => {
          onCopyTsv(false);
          onClose();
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
          onCopyTsv(true);
          onClose();
        }}
      >
        <span>{t("复制选中内容（含表头）")}</span>
      </button>
      <div className="fs-ctx-sep" />
      <button
        type="button"
        className="fs-ctx-item"
        onClick={() => {
          onCopyJson();
          onClose();
        }}
      >
        <span>{t("复制为 JSON")}</span>
      </button>
      {normalizedResBox && (
        <>
          <button
            type="button"
            className="fs-ctx-item"
            onClick={async () => {
              const sql = buildCopyAsSqlInsert({
                tableName: inferredTable?.table || "query_result",
                engine,
                database,
                schema: inferredTable?.schema || "",
                columns: res.columns,
                rows: res.rows,
                box: normalizedResBox,
              });
              await navigator.clipboard.writeText(sql);
              onStatusMessage(t("common.copied"));
              onClose();
            }}
          >
            <span>{t("db.copyAsSqlInsert")}</span>
          </button>
          <button
            type="button"
            className="fs-ctx-item"
            onClick={async () => {
              const sql = buildCopyAsSqlUpdate({
                tableName: inferredTable?.table || "query_result",
                engine,
                database,
                schema: inferredTable?.schema || "",
                columns: res.columns,
                rows: res.rows,
                box: normalizedResBox,
              });
              await navigator.clipboard.writeText(sql);
              onStatusMessage(t("common.copied"));
              onClose();
            }}
          >
            <span>{t("db.copyAsSqlUpdate")}</span>
          </button>
        </>
      )}
      {lensValue ? (
        <SmartEntityLensFloatingItems
          value={lensValue}
          fieldHint={res.columns[resCtxMenu.c]}
          sourceTabId={tabId}
          onAfterSelect={onClose}
        />
      ) : null}
    </WorkbenchFloatingContextMenu>
  );
};
