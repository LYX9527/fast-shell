import React, { useEffect, useMemo, useRef, useState } from "react";
import { ArrowDownToLine, ChevronDown, Copy, Database, Eye } from "lucide-react";
import { useI18n } from "../../i18n";
import { mountDbCellsToFederatedSql } from "../filesql/federatedSqlBus";
import { WorkbenchFloatingContextMenu } from "../WorkbenchChrome";
import { SmartEntityLensFloatingItems } from "../workbench/smartEntityLens";
import type { DbCell, DbQueryResult } from "../../types";
import {
  type CellSelectionBox,
  formatSelectionAsJson,
  formatTsvCell,
  sampleGridColumnWidths,
} from "./dbUtils";
import {
  buildCopyAsSqlInsert,
  buildCopyAsSqlUpdate,
} from "./sqlStatementSplitter";

export interface DatabaseSqlResultGridProps {
  tabId?: string;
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

/**
 * Interactive SQL Query Result Grid & Collapsible Executed SQL Strip
 * Supports single/multi-cell click & Shift-click selection, keyboard arrow navigation,
 * draggable 5px column resize handles, and TSV / Header-TSV / JSON copy context menu.
 */
export const DatabaseSqlResultGrid: React.FC<DatabaseSqlResultGridProps> = ({
  tabId,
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

  useEffect(() => {
    setResSelBox(null);
    setResColWidths({});
    setResCtxMenu(null);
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
        const cell = row[c];
        cells.push(!cell || cell.kind === 2 ? "" : formatTsvCell(cell.value));
      }
      lines.push(cells.join("\t"));
    }
    await navigator.clipboard.writeText(lines.join("\n"));
    onStatusMessage(t("common.copied"));
  };

  const copyResultSelectionJson = async () => {
    if (!res || !normalizedResBox) return;
    const json = formatSelectionAsJson(res.columns, res.rows, normalizedResBox);
    await navigator.clipboard.writeText(json);
    onStatusMessage(t("common.copied"));
  };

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

      {queryRunning && <div className="fs-activity-line" />}

      {/* Interactive Result Grid */}
      <div
        ref={gridContainerRef}
        className="fs-grid-container"
        tabIndex={0}
        style={{ outline: "none" }}
        onKeyDown={(e) => {
          if (!res || res.columns.length === 0 || res.rows.length === 0) return;
          if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "a") {
            e.preventDefault();
            setResSelBox({
              r1: 0,
              c1: 0,
              r2: res.rows.length - 1,
              c2: res.columns.length - 1,
            });
          } else if (
            (e.metaKey || e.ctrlKey) &&
            e.key.toLowerCase() === "c" &&
            normalizedResBox
          ) {
            e.preventDefault();
            void copyResultSelectionTsv(e.shiftKey);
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
                  {r.map((cell, ci) => {
                    const w = resColWidths[ci] ?? sampledWidths[ci] ?? 132;
                    const isSelected =
                      normalizedResBox != null &&
                      ri >= normalizedResBox.minR &&
                      ri <= normalizedResBox.maxR &&
                      ci >= normalizedResBox.minC &&
                      ci <= normalizedResBox.maxC;
                    return (
                      <td
                        key={ci}
                        style={{ width: w, minWidth: w, maxWidth: w }}
                        className={`${isSelected ? "selected" : ""} ${
                          cell.kind === 2
                            ? "null-cell"
                            : cell.kind === 1
                            ? "num-cell"
                            : ""
                        }`}
                        onMouseDown={(e) => {
                          if (e.button !== 0) return;
                          e.preventDefault();
                          if (e.shiftKey && resSelBox) {
                            setResSelBox({ ...resSelBox, r2: ri, c2: ci });
                          } else {
                            setResSelBox({ r1: ri, c1: ci, r2: ri, c2: ci });
                            setIsDraggingResSel(true);
                          }
                          onInspectCell?.(ri, ci, cell, res.columns[ci] ?? "");
                          gridContainerRef.current?.focus();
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
                        {cell.kind === 2 ? "NULL" : cell.value}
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
              gap: 8,
              minWidth: 0,
              flex: 1,
            }}
          >
            <strong style={{ whiteSpace: "nowrap", flexShrink: 0 }}>
              {showExecSql ? "▾" : "▸"} {t("db.executedSql")}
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
          <button
            type="button"
            className="fs-ctx-item"
            onClick={async () => {
              const cell = res.rows[resCtxMenu.r]?.[resCtxMenu.c];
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
                    tableName: "query_result",
                    engine,
                    database,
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
                    tableName: "query_result",
                    engine,
                    database,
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
            const cell = res.rows[resCtxMenu.r]?.[resCtxMenu.c];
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
