import React, { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { DbCell, DbQueryResult } from "../../types";
import {
  buildResultGeneratedUpdateStatements,
  DatabaseSqlResultContextMenu,
  DatabaseSqlResultExecutedStrip,
  DatabaseSqlResultHeaderBar,
  DatabaseSqlResultStagedBar,
  inferSingleTableFromSql,
  type NormalizedResultSelectionBox,
  type ResultCellOverride,
} from "./DatabaseSqlResultChromeAndMenu";
import {
  type CellSelectionBox,
  formatSelectionAsJson,
  formatTsvCell,
  sampleGridColumnWidths,
} from "./dbUtils";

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

  const normalizedResBox = useMemo<NormalizedResultSelectionBox | null>(() => {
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

  const generatedUpdateStatements = useMemo(
    () =>
      buildResultGeneratedUpdateStatements({
        res,
        stagedOverrides,
        inferredTable,
        database,
        engine,
      }),
    [res, stagedOverrides, inferredTable, database, engine]
  );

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
    const json = formatSelectionAsJson(
      res.columns,
      effectiveRows,
      normalizedResBox
    );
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
      <DatabaseSqlResultHeaderBar
        res={res}
        elapsedMs={elapsedMs}
        engine={engine}
        database={database}
        hasSelection={Boolean(normalizedResBox)}
        showValueInspector={showValueInspector}
        loadingMore={loadingMore}
        onCopyWithHeaders={() => void copyResultSelectionTsv(true)}
        onExportSql={onExportSql}
        onLoadMore={onLoadMore}
        onToggleValueInspector={onToggleValueInspector}
        onStatusMessage={onStatusMessage}
      />

      {stagedCount > 0 && (
        <DatabaseSqlResultStagedBar
          stagedCount={stagedCount}
          canCommitDirect={Boolean(
            sessionId != null && inferredTable && !readOnlyLocked
          )}
          committing={committing}
          generatedUpdateStatements={generatedUpdateStatements}
          showSqlPreview={showSqlPreview}
          onToggleSqlPreview={() => setShowSqlPreview((v) => !v)}
          onCommit={() => void commitResultUpdates()}
          onDiscardAll={() => {
            setEditingCell(null);
            setStagedOverrides({});
            setShowSqlPreview(false);
          }}
          onStatusMessage={onStatusMessage}
        />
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

      {res && (
        <DatabaseSqlResultExecutedStrip
          res={res}
          elapsedMs={elapsedMs}
          showExecSql={showExecSql}
          onToggleShowExecSql={() => setShowExecSql((v) => !v)}
        />
      )}

      {resCtxMenu && res && (
        <DatabaseSqlResultContextMenu
          resCtxMenu={resCtxMenu}
          res={res}
          tabId={tabId}
          readOnlyLocked={readOnlyLocked}
          engine={engine}
          database={database}
          inferredTable={inferredTable}
          normalizedResBox={normalizedResBox}
          resolveCell={resolveCell}
          onOpenCellEditor={openResultCellEditor}
          onStageCellOverride={stageCellOverride}
          onCopyTsv={(hdr) => void copyResultSelectionTsv(hdr)}
          onCopyJson={() => void copyResultSelectionJson()}
          onClose={() => setResCtxMenu(null)}
          onStatusMessage={onStatusMessage}
        />
      )}
    </div>
  );
};
