import React, { useCallback, useEffect, useMemo, useRef, useState } from "react";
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
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import { mountDbCellsToFederatedSql } from "../filesql/federatedSqlBus";
import { WorkbenchFloatingContextMenu } from "../WorkbenchChrome";
import { SmartEntityLensFloatingItems } from "../workbench/smartEntityLens";
import type { DbCell, DbQueryResult } from "../../types";
import {
  type CellSelectionBox,
  formatSelectionAsJson,
  formatTsvCell,
  qualifiedRelation,
  quoteIdent,
  quoteLiteral,
  sampleGridColumnWidths,
} from "./dbUtils";
import {
  buildCopyAsSqlInsert,
  buildCopyAsSqlUpdate,
} from "./sqlStatementSplitter";

export interface DatabaseSqlResultGridProps {
  tabId?: string;
  sessionId?: number;
  readOnlyLocked?: boolean;
  engine?: string;
  database?: string;
  res: DbQueryResult | undefined;
  elapsedMs: number | undefined;
  queryRunning: boolean;
  showValueInspector?: boolean;
  onToggleValueInspector?: () => void;
  onExportSql?: () => void;
  onLoadMore?: () => void;
  loadingMore?: boolean;
  onInspectCell?: (
    rowIndex: number,
    colIndex: number,
    cell: DbCell,
    colName: string
  ) => void;
  onStatusMessage: (msg: string) => void;
}

interface ResultCellOverride {
  value: string;
  isNull: boolean;
}

function inferSingleTableFromSql(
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

/**
 * Interactive SQL Query Result Grid & Collapsible Executed SQL Strip
 * Supports double-click / Enter inline cell editing, Tab / Shift+Tab cell navigation,
 * multi-cell staged changeset + Ctrl/Cmd+S commit, and TSV / JSON / SQL copy context menu.
 */
export const DatabaseSqlResultGrid: React.FC<DatabaseSqlResultGridProps> = ({
  tabId,
  sessionId,
  readOnlyLocked = false,
  engine = "mysql",
  database = "",
  res,
  elapsedMs,
  queryRunning,
  showValueInspector,
  onToggleValueInspector,
  onExportSql,
  onLoadMore,
  loadingMore = false,
  onInspectCell,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const gridContainerRef = useRef<HTMLDivElement | null>(null);
  const [resSelBox, setResSelBox] = useState<CellSelectionBox | null>(null);
  const [isDraggingResSel, setIsDraggingResSel] = useState(false);
  const [resColWidths, setResColWidths] = useState<Record<number, number>>({});
  const [showExecSql, setShowExecSql] = useState(true);
  const [resCtxMenu, setResCtxMenu] = useState<{
    x: number;
    y: number;
    r: number;
    c: number;
  } | null>(null);

  // Inline cell editing & staged changeset state
  const [editingCell, setEditingCell] = useState<{
    r: number;
    c: number;
    val: string;
    isNull: boolean;
  } | null>(null);
  const [stagedOverrides, setStagedOverrides] = useState<
    Record<string, ResultCellOverride>
  >({});
  const [showSqlPreview, setShowSqlPreview] = useState(false);
  const [committing, setCommitting] = useState(false);

  useEffect(() => {
    setResSelBox(null);
    setResColWidths({});
    setResCtxMenu(null);
    setEditingCell(null);
    setStagedOverrides({});
    setShowSqlPreview(false);
  }, [res]);

  useEffect(() => {
    if (!resCtxMenu) return;
    const close = () => setResCtxMenu(null);
    window.addEventListener("mousedown", close);
    return () => window.removeEventListener("mousedown", close);
  }, [resCtxMenu]);

  const sampledWidths = useMemo(
    () =>
      res && res.columns.length > 0
        ? sampleGridColumnWidths(res.columns, res.rows)
        : [],
    [res]
  );

  const normalizedResBox = useMemo(() => {
    if (!resSelBox) return null;
    return {
      minR: Math.min(resSelBox.r1, resSelBox.r2),
      maxR: Math.max(resSelBox.r1, resSelBox.r2),
      minC: Math.min(resSelBox.c1, resSelBox.c2),
      maxC: Math.max(resSelBox.c1, resSelBox.c2),
    };
  }, [resSelBox]);

  const inferredTable = useMemo(
    () => inferSingleTableFromSql(res?.executedSql),
    [res?.executedSql]
  );

  const resolveCell = useCallback(
    (r: number, c: number): DbCell | undefined => {
      const base = res?.rows[r]?.[c];
      if (!base) return undefined;
      const ov = stagedOverrides[`${r}-${c}`];
      if (!ov) return base;
      return ov.isNull ? { kind: 2, value: "" } : { kind: 0, value: ov.value };
    },
    [res, stagedOverrides]
  );

  const stageCellOverride = useCallback(
    (r: number, c: number, val: string, isNull: boolean) => {
      if (!res) return;
      const orig = res.rows[r]?.[c];
      if (!orig) return;
      const same = isNull
        ? orig.kind === 2
        : orig.kind !== 2 && orig.value === val;
      const key = `${r}-${c}`;
      setStagedOverrides((prev) => {
        const next = { ...prev };
        if (same) delete next[key];
        else next[key] = { value: isNull ? "" : val, isNull };
        return next;
      });
    },
    [res]
  );

  const openResultCellEditor = useCallback(
    (r: number, c: number) => {
      if (readOnlyLocked || !res) return;
      const base = res.rows[r]?.[c];
      if (!base || base.kind === 3 || base.kind === 4) return;
      const cur = resolveCell(r, c) ?? base;
      setEditingCell({
        r,
        c,
        val: cur.kind === 2 ? "" : cur.value,
        isNull: cur.kind === 2,
      });
    },
    [readOnlyLocked, res, resolveCell]
  );

  const generatedUpdateStatements = useMemo(() => {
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
              .filter((idx) => origRow[idx] && origRow[idx].kind !== 3 && origRow[idx].kind !== 4);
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
  }, [res, stagedOverrides, inferredTable, database, engine]);

  const commitResultUpdates = async () => {
    if (
      !sessionId ||
      readOnlyLocked ||
      !inferredTable ||
      generatedUpdateStatements.length === 0 ||
      committing
    ) {
      return;
    }
    setCommitting(true);
    try {
      for (const stmt of generatedUpdateStatements) {
        await Backend.dbExecuteSql(sessionId, stmt.replace(/;\s*$/, ""));
      }
      // Update displayed base cells in place and clear staged map
      if (res) {
        for (const [k, ov] of Object.entries(stagedOverrides)) {
          const [rs, cs] = k.split("-");
          const r = Number(rs);
          const c = Number(cs);
          if (res.rows[r]?.[c]) {
            res.rows[r][c] = ov.isNull
              ? { kind: 2, value: "" }
              : { kind: 0, value: ov.value };
          }
        }
      }
      const count = Object.keys(stagedOverrides).length;
      setStagedOverrides({});
      setShowSqlPreview(false);
      onStatusMessage(`已提交查询结果更改（修改 ${count} 处）`);
    } catch (err) {
      onStatusMessage(String(err));
    } finally {
      setCommitting(false);
    }
  };

  const copyResultSelectionTsv = async (includeHeader: boolean) => {
    if (!res || !normalizedResBox) return;
    const lines: string[] = [];
    if (includeHeader) {
      const hdrs: string[] = [];
      for (let c = normalizedResBox.minC; c <= normalizedResBox.maxC; c++) {
        hdrs.push(formatTsvCell(res.columns[c] ?? ""));
      }
      lines.push(hdrs.join("\t"));
    }
    for (let r = normalizedResBox.minR; r <= normalizedResBox.maxR; r++) {
      const row = res.rows[r];
      if (!row) continue;
      const cells: string[] = [];
      for (let c = normalizedResBox.minC; c <= normalizedResBox.maxC; c++) {
        const cell = resolveCell(r, c);
        cells.push(!cell || cell.kind === 2 ? "" : formatTsvCell(cell.value));
      }
      lines.push(cells.join("\t"));
    }
    await navigator.clipboard.writeText(lines.join("\n"));
    onStatusMessage(t("common.copied"));
  };

  const copyResultSelectionJson = async () => {
    if (!res || !normalizedResBox) return;
    const effectiveRows = res.rows.map((row, ri) =>
      row.map((cell, ci) => resolveCell(ri, ci) ?? cell)
    );
    const json = formatSelectionAsJson(res.columns, effectiveRows, normalizedResBox);
    await navigator.clipboard.writeText(json);
    onStatusMessage(t("common.copied"));
  };

  const stagedCount = Object.keys(stagedOverrides).length;

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        flex: 1,
        minHeight: 0,
      }}
      onMouseUp={() => setIsDraggingResSel(false)}
    >
      {/* 29px Query Results Header */}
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
          {normalizedResBox && res && res.columns.length > 0 && (
            <button
              type="button"
              className="fs-btn compact"
              style={{ height: 21 }}
              onClick={() => void copyResultSelectionTsv(true)}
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
              title="将当前查询结果集送入内嵌 DuckDB 联邦分析会话 (db_*)"
              onClick={() =>
                void mountDbCellsToFederatedSql({
                  name: database ? `${database}_query` : "query_result",
                  columns: res.columns,
                  rows: res.rows,
                  displaySource: `${engine.toUpperCase()} · ${database || "Query"}`,
                  onToast: onStatusMessage,
                }).catch((e) => onStatusMessage(String(e)))
              }
            >
              <Database size={10} />
              <span>送入联邦 SQL (DuckDB)</span>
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

      {/* Inline Staged Result Changeset Bar */}
      {stagedCount > 0 && (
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
            {sessionId != null && inferredTable && !readOnlyLocked && (
              <button
                type="button"
                className="fs-btn fs-btn-primary compact"
                disabled={committing}
                onClick={() => void commitResultUpdates()}
              >
                <Check size={11} />
                <span>{committing ? "正在提交…" : "提交更改 (⌘S)"}</span>
              </button>
            )}
            <button
              type="button"
              className="fs-btn compact"
              disabled={generatedUpdateStatements.length === 0}
              onClick={() => setShowSqlPreview((v) => !v)}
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
              onClick={() => {
                setEditingCell(null);
                setStagedOverrides({});
                setShowSqlPreview(false);
              }}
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
      )}

      {queryRunning && <div className="fs-activity-line" />}

      {/* Interactive Result Grid */}
      <div
        ref={gridContainerRef}
        className="fs-grid-container"
        tabIndex={0}
        style={{ outline: "none" }}
        onKeyDown={(e) => {
          if (editingCell) return;
          if (!res || res.columns.length === 0 || res.rows.length === 0) return;
          const mod = e.metaKey || e.ctrlKey;
          if (mod && e.key.toLowerCase() === "s" && stagedCount > 0) {
            e.preventDefault();
            void commitResultUpdates();
          } else if (mod && e.key.toLowerCase() === "a") {
            e.preventDefault();
            setResSelBox({
              r1: 0,
              c1: 0,
              r2: res.rows.length - 1,
              c2: res.columns.length - 1,
            });
          } else if (mod && e.key.toLowerCase() === "c" && normalizedResBox) {
            e.preventDefault();
            void copyResultSelectionTsv(e.shiftKey);
          } else if (
            e.key === "Enter" &&
            resSelBox &&
            resSelBox.r1 === resSelBox.r2 &&
            resSelBox.c1 === resSelBox.c2
          ) {
            e.preventDefault();
            openResultCellEditor(resSelBox.r1, resSelBox.c1);
          } else if (
            (e.key === "Delete" || (mod && e.key === "Backspace")) &&
            normalizedResBox &&
            !readOnlyLocked
          ) {
            e.preventDefault();
            for (let r = normalizedResBox.minR; r <= normalizedResBox.maxR; r++) {
              for (let c = normalizedResBox.minC; c <= normalizedResBox.maxC; c++) {
                stageCellOverride(r, c, "", true);
              }
            }
          } else if (e.key === "Escape") {
            setResSelBox(null);
            setResCtxMenu(null);
          } else if (
            ["ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight"].includes(e.key)
          ) {
            e.preventDefault();
            const dr =
              e.key === "ArrowUp" ? -1 : e.key === "ArrowDown" ? 1 : 0;
            const dc =
              e.key === "ArrowLeft" ? -1 : e.key === "ArrowRight" ? 1 : 0;
            const cur = resSelBox ?? { r1: 0, c1: 0, r2: 0, c2: 0 };
            const nextR = Math.max(
              0,
              Math.min(res.rows.length - 1, cur.r2 + dr)
            );
            const nextC = Math.max(
              0,
              Math.min(res.columns.length - 1, cur.c2 + dc)
            );
            setResSelBox(
              e.shiftKey
                ? { ...cur, r2: nextR, c2: nextC }
                : { r1: nextR, c1: nextC, r2: nextR, c2: nextC }
            );
          }
        }}
      >
        {!res ? (
          <div style={{ padding: 28, color: "var(--fs-muted)", fontSize: 12 }}>
            {t("运行 SQL 后在此查看结果。")}
          </div>
        ) : res.columns.length === 0 ? (
          <div style={{ padding: 20, color: "var(--fs-good)", fontSize: 12 }}>
            {`${t("操作完成，影响")} ${
              res.updates >= 0 ? res.updates : 0
            } ${t("行")}${elapsedMs ? ` (${elapsedMs} ms)` : ""}`}
          </div>
        ) : (
          <table className="fs-grid-table">
            <thead>
              <tr>
                <th className="fs-rownum-hdr">#</th>
                {res.columns.map((c, idx) => {
                  const w = resColWidths[idx] ?? sampledWidths[idx] ?? 132;
                  return (
                    <th
                      key={idx}
                      style={{
                        width: w,
                        minWidth: w,
                        maxWidth: w,
                        position: "sticky",
                        paddingRight: 14,
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        cursor: "pointer",
                        background:
                          normalizedResBox != null &&
                          idx >= normalizedResBox.minC &&
                          idx <= normalizedResBox.maxC
                            ? "var(--fs-selected)"
                            : undefined,
                      }}
                      onMouseDown={(e) => {
                        if (e.button === 0) e.preventDefault();
                      }}
                      onClick={(e) => {
                        if (res.rows.length === 0) return;
                        if (editingCell) {
                          stageCellOverride(
                            editingCell.r,
                            editingCell.c,
                            editingCell.val,
                            editingCell.isNull
                          );
                          setEditingCell(null);
                        }
                        const anchorC =
                          e.shiftKey && resSelBox ? resSelBox.c1 : idx;
                        setResSelBox({
                          r1: 0,
                          c1: anchorC,
                          r2: res.rows.length - 1,
                          c2: idx,
                        });
                        gridContainerRef.current?.focus();
                      }}
                    >
                      <span>{c}</span>
                      <span
                        title={t("拖动调整列宽，双击重置")}
                        onClick={(ev) => ev.stopPropagation()}
                        onDoubleClick={(ev) => {
                          ev.stopPropagation();
                          setResColWidths((prev) => {
                            const next = { ...prev };
                            delete next[idx];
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
                              Math.min(640, startW + (me.clientX - startX))
                            );
                            setResColWidths((prev) => ({
                              ...prev,
                              [idx]: nw,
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
              {res.rows.map((r, ri) => (
                <tr key={ri}>
                  <td
                    className="fs-rownum"
                    onClick={(e) => {
                      if (editingCell) {
                        stageCellOverride(
                          editingCell.r,
                          editingCell.c,
                          editingCell.val,
                          editingCell.isNull
                        );
                        setEditingCell(null);
                      }
                      if (e.shiftKey && resSelBox) {
                        setResSelBox({
                          ...resSelBox,
                          r2: ri,
                          c2: Math.max(0, res.columns.length - 1),
                        });
                      } else {
                        setResSelBox({
                          r1: ri,
                          c1: 0,
                          r2: ri,
                          c2: Math.max(0, res.columns.length - 1),
                        });
                      }
                      gridContainerRef.current?.focus();
                    }}
                  >
                    {ri + 1}
                  </td>
                  {r.map((baseCell, ci) => {
                    const w = resColWidths[ci] ?? sampledWidths[ci] ?? 132;
                    const cell = resolveCell(ri, ci) ?? baseCell;
                    const isStaged = Boolean(stagedOverrides[`${ri}-${ci}`]);
                    const isEditing =
                      editingCell?.r === ri && editingCell?.c === ci;
                    const isSelected =
                      normalizedResBox != null &&
                      ri >= normalizedResBox.minR &&
                      ri <= normalizedResBox.maxR &&
                      ci >= normalizedResBox.minC &&
                      ci <= normalizedResBox.maxC;

                    return (
                      <td
                        key={ci}
                        style={{
                          width: w,
                          minWidth: w,
                          maxWidth: w,
                          background: isStaged
                            ? "rgba(122, 162, 247, 0.26)"
                            : undefined,
                          fontWeight: isStaged ? 500 : undefined,
                        }}
                        className={`${isSelected ? "selected" : ""} ${
                          cell.kind === 2
                            ? "null-cell"
                            : cell.kind === 1
                            ? "num-cell"
                            : ""
                        }`}
                        onMouseDown={(e) => {
                          if (e.button !== 0 || isEditing) return;
                          e.preventDefault();
                          if (editingCell) {
                            stageCellOverride(
                              editingCell.r,
                              editingCell.c,
                              editingCell.val,
                              editingCell.isNull
                            );
                            setEditingCell(null);
                          }
                          if (e.shiftKey && resSelBox) {
                            setResSelBox({ ...resSelBox, r2: ri, c2: ci });
                          } else {
                            setResSelBox({ r1: ri, c1: ci, r2: ri, c2: ci });
                            setIsDraggingResSel(true);
                          }
                          onInspectCell?.(ri, ci, cell, res.columns[ci] ?? "");
                          gridContainerRef.current?.focus();
                        }}
                        onDoubleClick={() => {
                          openResultCellEditor(ri, ci);
                        }}
                        onMouseEnter={() => {
                          if (isDraggingResSel && resSelBox) {
                            setResSelBox({ ...resSelBox, r2: ri, c2: ci });
                          }
                        }}
                        onContextMenu={(e) => {
                          e.preventDefault();
                          if (!isSelected) {
                            setResSelBox({ r1: ri, c1: ci, r2: ri, c2: ci });
                          }
                          setResCtxMenu({
                            x: e.clientX,
                            y: e.clientY,
                            r: ri,
                            c: ci,
                          });
                        }}
                      >
                        {isEditing && editingCell ? (
                          <input
                            autoFocus
                            className="fs-input fs-mono"
                            style={{
                              height: 20,
                              padding: "0 4px",
                              width: "100%",
                              borderColor: "var(--fs-accent)",
                            }}
                            placeholder={editingCell.isNull ? "NULL" : ""}
                            value={editingCell.isNull ? "" : editingCell.val}
                            onChange={(ev) =>
                              setEditingCell({
                                ...editingCell,
                                isNull: false,
                                val: ev.target.value,
                              })
                            }
                            onBlur={() => {
                              stageCellOverride(
                                editingCell.r,
                                editingCell.c,
                                editingCell.val,
                                editingCell.isNull
                              );
                              setEditingCell(null);
                            }}
                            onKeyDown={(ev) => {
                              ev.stopPropagation();
                              if (ev.nativeEvent.isComposing) return;
                              if (ev.key === "Escape") {
                                ev.preventDefault();
                                setEditingCell(null);
                                gridContainerRef.current?.focus();
                              } else if (ev.key === "Enter") {
                                ev.preventDefault();
                                stageCellOverride(
                                  editingCell.r,
                                  editingCell.c,
                                  editingCell.val,
                                  editingCell.isNull
                                );
                                setEditingCell(null);
                                const nextR = Math.min(
                                  res.rows.length - 1,
                                  ri + 1
                                );
                                setResSelBox({
                                  r1: nextR,
                                  c1: ci,
                                  r2: nextR,
                                  c2: ci,
                                });
                                gridContainerRef.current?.focus();
                              } else if (ev.key === "Tab") {
                                ev.preventDefault();
                                stageCellOverride(
                                  editingCell.r,
                                  editingCell.c,
                                  editingCell.val,
                                  editingCell.isNull
                                );
                                let nextR = ri;
                                let nextC = ci + (ev.shiftKey ? -1 : 1);
                                if (nextC < 0) {
                                  nextR = Math.max(0, ri - 1);
                                  nextC = res.columns.length - 1;
                                } else if (nextC >= res.columns.length) {
                                  nextR = Math.min(res.rows.length - 1, ri + 1);
                                  nextC = 0;
                                }
                                setResSelBox({
                                  r1: nextR,
                                  c1: nextC,
                                  r2: nextR,
                                  c2: nextC,
                                });
                                openResultCellEditor(nextR, nextC);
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

      {/* Collapsible 已执行 SQL Strip */}
      {res?.executedSql && (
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
          onClick={() => setShowExecSql((v) => !v)}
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
              {showExecSql ? (
                <ChevronDown size={12} />
              ) : (
                <ChevronRight size={12} />
              )}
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
      )}

      {resCtxMenu && res && (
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
                  openResultCellEditor(resCtxMenu.r, resCtxMenu.c);
                  setResCtxMenu(null);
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
                        stageCellOverride(r, c, "", true);
                      }
                    }
                  } else {
                    stageCellOverride(resCtxMenu.r, resCtxMenu.c, "", true);
                  }
                  setResCtxMenu(null);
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
              setResCtxMenu(null);
            }}
          >
            <span>{t("复制单元格")}</span>
          </button>
          <button
            type="button"
            className="fs-ctx-item"
            onClick={() => {
              void copyResultSelectionTsv(false);
              setResCtxMenu(null);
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
              void copyResultSelectionTsv(true);
              setResCtxMenu(null);
            }}
          >
            <span>{t("复制选中内容（含表头）")}</span>
          </button>
          <div className="fs-ctx-sep" />
          <button
            type="button"
            className="fs-ctx-item"
            onClick={() => {
              void copyResultSelectionJson();
              setResCtxMenu(null);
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
                  setResCtxMenu(null);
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
                  setResCtxMenu(null);
                }}
              >
                <span>{t("db.copyAsSqlUpdate")}</span>
              </button>
            </>
          )}
          {(() => {
            const cell = resolveCell(resCtxMenu.r, resCtxMenu.c);
            const val = cell && cell.kind !== 2 ? cell.value.trim() : "";
            if (!val) return null;
            return (
              <SmartEntityLensFloatingItems
                value={val}
                fieldHint={res.columns[resCtxMenu.c]}
                sourceTabId={tabId}
                onAfterSelect={() => setResCtxMenu(null)}
              />
            );
          })()}
        </WorkbenchFloatingContextMenu>
      )}
    </div>
  );
};
