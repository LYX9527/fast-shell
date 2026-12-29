import React, { useCallback, useEffect, useMemo, useState } from "react";
import { readText } from "@tauri-apps/plugin-clipboard-manager";
import { Backend } from "../../api";
import type {
  DbColumnInfo,
  DbFilterRule,
  DbObjectEntry,
  DbSessionSummary,
  DbSortRule,
  DbTablePage,
  InsertColumnAssignment,
} from "../../types";
import type { ForeignKeyJumpTarget } from "./DatabaseTableGridView";
import {
  buildCopyAsSqlInsert,
  buildCopyAsSqlUpdate,
} from "./sqlStatementSplitter";
import {
  type ActiveCellEditState,
  analyzeClipboardPaste,
  type CellSelectionBox,
  type DatabaseSubDoc,
  formatSelectionAsJson,
  formatTsvCell,
  type InlineRowDraftState,
  looksLikeClipboardHeaderRow,
  parseClipboardTsv,
  type StagedGridBatchEditState,
  type StagedInsertRowItem,
} from "./dbUtils";

export interface UseDatabaseGridMutationsOptions {
  profileId: string;
  engine: string;
  session: DbSessionSummary | null;
  activeDoc: DatabaseSubDoc | undefined;
  objects: DbObjectEntry[];
  tablePage: DbTablePage | null;
  tableColumns: DbColumnInfo[];
  clientReadOnly: boolean;
  mutationBusy: boolean;
  setMutationBusy: React.Dispatch<React.SetStateAction<boolean>>;
  selBox: CellSelectionBox | null;
  setSelBox: React.Dispatch<React.SetStateAction<CellSelectionBox | null>>;
  inlineEdit: ActiveCellEditState | null;
  setInlineEdit: React.Dispatch<
    React.SetStateAction<ActiveCellEditState | null>
  >;
  stagedBatchEdit: StagedGridBatchEditState | null;
  setStagedBatchEdit: React.Dispatch<
    React.SetStateAction<StagedGridBatchEditState | null>
  >;
  inlineRowDraft: InlineRowDraftState | null;
  setInlineRowDraft: React.Dispatch<
    React.SetStateAction<InlineRowDraftState | null>
  >;
  setActiveInsertCol: React.Dispatch<React.SetStateAction<number>>;
  setDeleteConfirmRows: React.Dispatch<React.SetStateAction<number[] | null>>;
  setActiveError: React.Dispatch<React.SetStateAction<string | null>>;
  setDocs: React.Dispatch<React.SetStateAction<DatabaseSubDoc[]>>;
  setActiveDocId: React.Dispatch<React.SetStateAction<string>>;
  setSorts: React.Dispatch<React.SetStateAction<DbSortRule[]>>;
  skipNextAutoTableLoadRef: React.MutableRefObject<boolean>;
  applyImmediateTableFilter: (
    targetObject: DbObjectEntry,
    nextFilters: DbFilterRule[],
    nextMatchAny: boolean
  ) => Promise<void>;
  loadActiveTablePage: () => Promise<void>;
  reportDbError: (err: unknown) => void;
  onStatusMessage: (msg: string) => void;
  t: (key: string, ...args: Array<string | number>) => string;
}

export function useDatabaseGridMutations({
  profileId,
  engine,
  session,
  activeDoc,
  objects,
  tablePage,
  tableColumns,
  clientReadOnly,
  mutationBusy,
  setMutationBusy,
  selBox,
  setSelBox,
  inlineEdit,
  setInlineEdit,
  stagedBatchEdit,
  setStagedBatchEdit,
  inlineRowDraft,
  setInlineRowDraft,
  setActiveInsertCol,
  setDeleteConfirmRows,
  setActiveError,
  setDocs,
  setActiveDocId,
  setSorts,
  skipNextAutoTableLoadRef,
  applyImmediateTableFilter,
  loadActiveTablePage,
  reportDbError,
  onStatusMessage,
  t,
}: UseDatabaseGridMutationsOptions) {
  const [stagedDeletedRows, setStagedDeletedRows] = useState<number[]>([]);

  // Reset staged deleted rows whenever page snapshot reloads
  useEffect(() => {
    setStagedDeletedRows([]);
  }, [tablePage?.snapshotId, activeDoc?.id]);

  const stagedInsertRows: StagedInsertRowItem[] = useMemo(() => {
    if (!inlineRowDraft || inlineRowDraft.kind !== "insert") return [];
    if (inlineRowDraft.rows && inlineRowDraft.rows.length > 0) {
      return inlineRowDraft.rows;
    }
    return [{ id: "insert-0", fields: inlineRowDraft.fields }];
  }, [inlineRowDraft]);

  const activeInsertRowId: string | null =
    inlineRowDraft?.kind === "insert"
      ? inlineRowDraft.activeRowId ?? stagedInsertRows[0]?.id ?? null
      : null;

  const extractRowPkTuple = useCallback(
    (rowIdx: number): { pkColumns: string[]; pkValues: string[] } => {
      if (!tablePage) return { pkColumns: [], pkValues: [] };
      const row = tablePage.rows[rowIdx];
      if (!row) return { pkColumns: [], pkValues: [] };
      const pkColumns: string[] = [];
      const pkValues: string[] = [];
      tablePage.columns.forEach((colName, idx) => {
        const meta = tableColumns.find((c) => c.name === colName);
        const isPk =
          Boolean(meta?.isPrimaryKey || meta?.primaryKey) ||
          ((tablePage.insertColumnFlags[idx] ?? 0) & 4) !== 0;
        if (isPk) {
          pkColumns.push(colName);
          pkValues.push(row[idx]?.value ?? "");
        }
      });
      if (pkColumns.length === 0 && tablePage.columns[0]) {
        pkColumns.push(tablePage.columns[0]);
        pkValues.push(row[0]?.value ?? "");
      }
      return { pkColumns, pkValues };
    },
    [tablePage, tableColumns]
  );

  const handleJumpForeignKey = useCallback(
    async (fk: ForeignKeyJumpTarget, rowIndex: number) => {
      if (!session || !tablePage) return;
      const row = tablePage.rows[rowIndex];
      if (!row) return;
      const refObj =
        objects.find(
          (o) =>
            o.name === fk.refTable &&
            (!fk.refSchema || !o.schema || o.schema === fk.refSchema)
        ) ??
        objects.find(
          (o) => o.name.toLowerCase() === fk.refTable.toLowerCase()
        );
      if (!refObj) return;

      const srcColNames =
        fk.columns && fk.columns.length > 0 ? fk.columns : [];
      const dstColNames =
        fk.refColumns && fk.refColumns.length > 0
          ? fk.refColumns
          : [fk.refColumn];
      const { pkColumns, pkValues } = extractRowPkTuple(rowIndex);

      const resolvedSrcValues: string[] = [];
      for (let i = 0; i < Math.max(1, srcColNames.length); i++) {
        const srcName = srcColNames[i];
        const colIdx = srcName
          ? tablePage.columns.findIndex(
              (c) => c.toLowerCase() === srcName.toLowerCase()
            )
          : -1;
        const cell = colIdx >= 0 ? row[colIdx] : undefined;
        let val = (cell?.value ?? "").replace(/…$/, "");
        if (cell?.kind === 4 && activeDoc?.object && srcName) {
          try {
            const full = await Backend.dbFetchFullLob({
              profileId,
              sessionId: session.sessionId,
              database: session.database || "",
              schema: activeDoc.object.schema || "",
              table: activeDoc.object.name,
              column: srcName,
              pkColumns,
              pkValues,
            });
            if (full.text != null) val = full.text;
          } catch {
            // fallback
          }
        }
        resolvedSrcValues.push(val);
      }

      const targetCols = await Backend.dbGetColumns(
        session.sessionId,
        refObj.handle
      ).catch(() => []);

      const nextFilters: DbFilterRule[] = dstColNames.map((refColName, i) => {
        const hitIdx = targetCols.findIndex(
          (c) => c.name.toLowerCase() === refColName.toLowerCase()
        );
        return {
          column: hitIdx >= 0 ? hitIdx : 0,
          op: 0,
          first: resolvedSrcValues[i] ?? resolvedSrcValues[0] ?? "",
          second: "",
        };
      });

      const docId = `obj-${session.database}-${refObj.schema}-${refObj.name}`;
      skipNextAutoTableLoadRef.current = true;
      setDocs((prev) => {
        const exists = prev.find((d) => d.id === docId);
        if (exists) {
          return prev.map((d) =>
            d.id === docId ? { ...d, object: refObj } : d
          );
        }
        return [
          ...prev,
          { id: docId, kind: "table", title: refObj.name, object: refObj },
        ];
      });
      setActiveDocId(docId);
      setSorts([]);
      setInlineRowDraft(null);
      setStagedDeletedRows([]);
      await applyImmediateTableFilter(refObj, nextFilters, false);
    },
    [
      session,
      tablePage,
      objects,
      activeDoc?.object,
      profileId,
      extractRowPkTuple,
      skipNextAutoTableLoadRef,
      setDocs,
      setActiveDocId,
      setSorts,
      setInlineRowDraft,
      applyImmediateTableFilter,
    ]
  );

  const normalizedBox = useMemo(() => {
    if (!selBox) return null;
    return {
      minR: Math.min(selBox.r1, selBox.r2),
      maxR: Math.max(selBox.r1, selBox.r2),
      minC: Math.min(selBox.c1, selBox.c2),
      maxC: Math.max(selBox.c1, selBox.c2),
    };
  }, [selBox]);

  const selectedCellCoords = useMemo(() => {
    if (!normalizedBox || !tablePage) return [];
    const list: { r: number; c: number }[] = [];
    for (let r = normalizedBox.minR; r <= normalizedBox.maxR; r++) {
      if (r >= tablePage.rows.length) continue;
      for (let c = normalizedBox.minC; c <= normalizedBox.maxC; c++) {
        if (c >= tablePage.columns.length) continue;
        list.push({ r, c });
      }
    }
    return list;
  }, [normalizedBox, tablePage]);

  const editableSelectedCoords = useMemo(() => {
    if (!tablePage || tablePage.snapshotId === 0) return [];
    const delSet = new Set(stagedDeletedRows);
    return selectedCellCoords.filter(({ r, c }) => {
      if (delSet.has(r)) return false;
      const cell = tablePage.rows[r]?.[c];
      return (
        Boolean(tablePage.editableCells[r]?.[c]) &&
        cell != null &&
        cell.kind !== 3 &&
        cell.kind !== 4
      );
    });
  }, [tablePage, selectedCellCoords, stagedDeletedRows]);

  const selectedRowIndices = useMemo(() => {
    if (!normalizedBox || !tablePage) return [];
    const out: number[] = [];
    for (let r = normalizedBox.minR; r <= normalizedBox.maxR; r++) {
      if (r < tablePage.rows.length) out.push(r);
    }
    return out;
  }, [normalizedBox, tablePage]);

  const hasPendingInlineChanges =
    Boolean(inlineEdit) ||
    Boolean(stagedBatchEdit && stagedBatchEdit.coords.length > 0) ||
    stagedInsertRows.length > 0 ||
    stagedDeletedRows.length > 0;

  // Merge cell edits into accumulative stagedBatchEdit (smart-diffed against original DB values)
  const mergeCoordsIntoStaged = useCallback(
    (
      updates: Array<{ r: number; c: number; value: string; isNull: boolean }>
    ) => {
      if (!tablePage || tablePage.snapshotId === 0 || updates.length === 0) {
        return;
      }
      setStagedBatchEdit((prev) => {
        const nextOverrides: Record<
          string,
          { value: string; isNull: boolean }
        > = {};
        if (prev) {
          for (const pt of prev.coords) {
            const key = `${pt.r}-${pt.c}`;
            const ov = prev.cellOverrides?.[key];
            nextOverrides[key] = ov
              ? ov
              : { value: prev.value, isNull: prev.isNull };
          }
        }
        for (const item of updates) {
          const orig = tablePage.rows[item.r]?.[item.c];
          const sameAsOrig = orig
            ? item.isNull
              ? orig.kind === 2
              : orig.kind !== 2 && orig.value === item.value
            : false;
          const key = `${item.r}-${item.c}`;
          if (sameAsOrig) {
            delete nextOverrides[key];
          } else {
            nextOverrides[key] = {
              value: item.isNull ? "" : item.value,
              isNull: item.isNull,
            };
          }
        }
        const entries = Object.entries(nextOverrides);
        if (entries.length === 0) return null;
        const coords = entries.map(([k]) => {
          const [rs, cs] = k.split("-");
          return { r: Number(rs), c: Number(cs) };
        });
        return {
          coords,
          value: "",
          isNull: false,
          cellOverrides: nextOverrides,
        };
      });
    },
    [tablePage, setStagedBatchEdit]
  );

  const stageSingleCellEdit = useCallback(
    (r: number, c: number, val: string, isNull: boolean) => {
      if (clientReadOnly) {
        setActiveError(t("db.readOnlyInterceptMsg"));
        return;
      }
      mergeCoordsIntoStaged([{ r, c, value: isNull ? "" : val, isNull }]);
      setInlineEdit(null);
      setActiveError(null);
    },
    [clientReadOnly, mergeCoordsIntoStaged, setInlineEdit, setActiveError, t]
  );

  const foldActiveInlineEdit = useCallback(() => {
    if (!inlineEdit) return;
    mergeCoordsIntoStaged([
      {
        r: inlineEdit.r,
        c: inlineEdit.c,
        value: inlineEdit.isNull ? "" : inlineEdit.val,
        isNull: inlineEdit.isNull,
      },
    ]);
    setInlineEdit(null);
  }, [inlineEdit, mergeCoordsIntoStaged, setInlineEdit]);

  const stageSelectionEdit = (val: string, isNull: boolean) => {
    if (clientReadOnly) {
      setActiveError(t("db.readOnlyInterceptMsg"));
      return;
    }
    if (
      !tablePage ||
      tablePage.snapshotId === 0 ||
      editableSelectedCoords.length === 0
    ) {
      return;
    }
    let coords = editableSelectedCoords;
    if (
      isNull &&
      tablePage.insertColumnFlags.length === tablePage.columns.length
    ) {
      coords = editableSelectedCoords.filter(
        ({ c }) => ((tablePage.insertColumnFlags[c] ?? 7) & 2) !== 0
      );
      if (coords.length === 0) {
        setActiveError(t("db.fieldNotNullable"));
        return;
      }
    }
    setActiveError(null);
    mergeCoordsIntoStaged(
      coords.map(({ r, c }) => ({
        r,
        c,
        value: isNull ? "" : val,
        isNull,
      }))
    );
  };

  const toggleMarkDeleteRows = useCallback(
    (rows: number[]) => {
      if (clientReadOnly) {
        setActiveError(t("db.readOnlyInterceptMsg"));
        return;
      }
      if (!tablePage || tablePage.snapshotId === 0 || rows.length === 0) return;
      foldActiveInlineEdit();
      setStagedDeletedRows((prev) => {
        const set = new Set(prev);
        const allMarked = rows.every((r) => set.has(r));
        for (const r of rows) {
          if (allMarked) set.delete(r);
          else set.add(r);
        }
        return Array.from(set).sort((a, b) => a - b);
      });
    },
    [clientReadOnly, tablePage, foldActiveInlineEdit, setActiveError, t]
  );

  const commitInlineChanges = async () => {
    if (clientReadOnly) {
      setActiveError(t("db.readOnlyInterceptMsg"));
      return;
    }
    if (!session || !tablePage || mutationBusy) return;

    // Fold any currently open single-cell editor into the batch first
    const nextOverrides: Record<string, { value: string; isNull: boolean }> =
      {};
    if (stagedBatchEdit) {
      for (const pt of stagedBatchEdit.coords) {
        const k = `${pt.r}-${pt.c}`;
        const ov = stagedBatchEdit.cellOverrides?.[k];
        nextOverrides[k] = ov
          ? ov
          : { value: stagedBatchEdit.value, isNull: stagedBatchEdit.isNull };
      }
    }
    if (inlineEdit) {
      const orig = tablePage.rows[inlineEdit.r]?.[inlineEdit.c];
      const sameAsOrig = orig
        ? inlineEdit.isNull
          ? orig.kind === 2
          : orig.kind !== 2 && orig.value === inlineEdit.val
        : false;
      const k = `${inlineEdit.r}-${inlineEdit.c}`;
      if (sameAsOrig) delete nextOverrides[k];
      else {
        nextOverrides[k] = {
          value: inlineEdit.isNull ? "" : inlineEdit.val,
          isNull: inlineEdit.isNull,
        };
      }
    }

    const delSet = new Set(stagedDeletedRows);
    const edits = Object.entries(nextOverrides)
      .map(([k, v]) => {
        const [rs, cs] = k.split("-");
        return {
          rowIndex: Number(rs),
          colIndex: Number(cs),
          isNull: v.isNull,
          value: v.isNull ? "" : v.value,
        };
      })
      .filter((e) => !delSet.has(e.rowIndex));

    const insertRowsPayload: InsertColumnAssignment[][] = stagedInsertRows.map(
      (row) =>
        Object.entries(row.fields)
          .filter(([, f]) => f.mode !== "default")
          .map(([idxStr, f]) => ({
            colIndex: Number(idxStr),
            isNull: f.mode === "null",
            value: f.mode === "null" ? "" : f.val,
          }))
    );

    const sortedDeletes = [...stagedDeletedRows].sort((a, b) => a - b);

    if (
      edits.length === 0 &&
      insertRowsPayload.length === 0 &&
      sortedDeletes.length === 0
    ) {
      setInlineEdit(null);
      setStagedBatchEdit(null);
      return;
    }

    setMutationBusy(true);
    try {
      if (edits.length === 1) {
        await Backend.dbMutateCell({
          sessionId: session.sessionId,
          snapshotId: tablePage.snapshotId,
          rowIndex: edits[0].rowIndex,
          colIndex: edits[0].colIndex,
          isNull: edits[0].isNull,
          value: edits[0].value,
          apply: true,
        });
      } else if (edits.length > 1) {
        await Backend.dbMutateBatchEdit({
          sessionId: session.sessionId,
          snapshotId: tablePage.snapshotId,
          edits,
          apply: true,
        });
      }

      if (insertRowsPayload.length > 0 && activeDoc?.object) {
        if (insertRowsPayload.length === 1) {
          await Backend.dbMutateInsert({
            sessionId: session.sessionId,
            handle: activeDoc.object.handle,
            cols: insertRowsPayload[0],
            apply: true,
          });
        } else {
          await Backend.dbMutateBatchInsert({
            sessionId: session.sessionId,
            handle: activeDoc.object.handle,
            rows: insertRowsPayload,
            apply: true,
          });
        }
      }

      if (sortedDeletes.length > 0) {
        await Backend.dbMutateDelete({
          sessionId: session.sessionId,
          snapshotId: tablePage.snapshotId,
          rowIndices: sortedDeletes,
          apply: true,
        });
      }

      setInlineEdit(null);
      setStagedBatchEdit(null);
      setInlineRowDraft(null);
      setStagedDeletedRows([]);
      setActiveError(null);
      onStatusMessage(
        `已提交变更（修改 ${edits.length} 处 · 新增 ${insertRowsPayload.length} 行 · 删除 ${sortedDeletes.length} 行）`
      );
      await loadActiveTablePage();
    } catch (err) {
      reportDbError(err);
    } finally {
      setMutationBusy(false);
    }
  };

  const discardInlineChanges = () => {
    setInlineEdit(null);
    setStagedBatchEdit(null);
    setInlineRowDraft(null);
    setStagedDeletedRows([]);
    setActiveError(null);
  };

  const executeConfirmedDelete = async (rowsToDelete: number[]) => {
    if (clientReadOnly) {
      setDeleteConfirmRows(null);
      setActiveError(t("db.readOnlyInterceptMsg"));
      return;
    }
    if (!session || !tablePage || rowsToDelete.length === 0 || mutationBusy)
      return;
    setDeleteConfirmRows(null);
    setMutationBusy(true);
    try {
      await Backend.dbMutateDelete({
        sessionId: session.sessionId,
        snapshotId: tablePage.snapshotId,
        rowIndices: rowsToDelete,
        apply: true,
      });
      setStagedDeletedRows((prev) =>
        prev.filter((r) => !rowsToDelete.includes(r))
      );
      setActiveError(null);
      onStatusMessage(t("db.deletedRowsCount", rowsToDelete.length));
      await loadActiveTablePage();
    } catch (err) {
      reportDbError(err);
    } finally {
      setMutationBusy(false);
    }
  };

  const copySingleCell = async (r: number, c: number) => {
    if (!tablePage) return;
    const cell = tablePage.rows[r]?.[c];
    await navigator.clipboard.writeText(
      !cell || cell.kind === 2 ? "NULL" : cell.value
    );
    onStatusMessage(t("common.copied"));
  };

  const copySelectionToClipboard = async (includeHeader = false) => {
    if (!normalizedBox || !tablePage) return;
    const lines: string[] = [];
    if (includeHeader) {
      const hdrs: string[] = [];
      for (let c = normalizedBox.minC; c <= normalizedBox.maxC; c++) {
        hdrs.push(formatTsvCell(tablePage.columns[c] ?? ""));
      }
      lines.push(hdrs.join("\t"));
    }
    for (let r = normalizedBox.minR; r <= normalizedBox.maxR; r++) {
      const row = tablePage.rows[r];
      if (!row) continue;
      const cells: string[] = [];
      for (let c = normalizedBox.minC; c <= normalizedBox.maxC; c++) {
        const cell = row[c];
        cells.push(!cell || cell.kind === 2 ? "" : formatTsvCell(cell.value));
      }
      lines.push(cells.join("\t"));
    }
    await navigator.clipboard.writeText(lines.join("\n"));
    onStatusMessage(t("common.copied"));
  };

  const copySelectionAsJson = async () => {
    if (!normalizedBox || !tablePage) return;
    const json = formatSelectionAsJson(
      tablePage.columns,
      tablePage.rows,
      normalizedBox
    );
    await navigator.clipboard.writeText(json);
    onStatusMessage(t("common.copied"));
  };

  const copySelectionAsSqlInsert = async () => {
    if (!normalizedBox || !tablePage) return;
    const sql = buildCopyAsSqlInsert({
      tableName: activeDoc?.object?.name || "table_name",
      engine,
      database: session?.database || "",
      schema: activeDoc?.object?.schema || "",
      columns: tablePage.columns,
      rows: tablePage.rows,
      box: normalizedBox,
    });
    if (!sql) return;
    await navigator.clipboard.writeText(sql);
    onStatusMessage(t("common.copied"));
  };

  const copySelectionAsSqlUpdate = async () => {
    if (!normalizedBox || !tablePage) return;
    const pkColIndices: number[] = [];
    tablePage.columns.forEach((colName, idx) => {
      const meta = tableColumns.find((c) => c.name === colName);
      if (
        meta?.isPrimaryKey ||
        ((tablePage.insertColumnFlags[idx] ?? 0) & 4) !== 0
      ) {
        pkColIndices.push(idx);
      }
    });
    const sql = buildCopyAsSqlUpdate({
      tableName: activeDoc?.object?.name || "table_name",
      engine,
      database: session?.database || "",
      schema: activeDoc?.object?.schema || "",
      columns: tablePage.columns,
      rows: tablePage.rows,
      box: normalizedBox,
      pkColIndices,
    });
    if (!sql) return;
    await navigator.clipboard.writeText(sql);
    onStatusMessage(t("common.copied"));
  };

  const handleSmartPaste = async () => {
    if (clientReadOnly) {
      setActiveError(t("db.readOnlyInterceptMsg"));
      return;
    }
    if (!session || !tablePage || mutationBusy) return;
    let clip = "";
    try {
      clip = (await readText()) ?? "";
    } catch {
      clip = await navigator.clipboard.readText().catch(() => "");
    }
    if (!clip) return;

    let trimmedSingle = clip;
    if (trimmedSingle.endsWith("\r\n")) {
      trimmedSingle = trimmedSingle.slice(0, -2);
    } else if (trimmedSingle.endsWith("\n") || trimmedSingle.endsWith("\r") ) {
      trimmedSingle = trimmedSingle.slice(0, -1);
    }

    if (
      !trimmedSingle.includes("\t") &&
      !trimmedSingle.includes("\n") &&
      !trimmedSingle.includes("\r") &&
      editableSelectedCoords.length > 0
    ) {
      stageSelectionEdit(trimmedSingle, false);
      return;
    }

    const matrix = parseClipboardTsv(clip).slice(0, 501);
    if (matrix.length === 0) return;

    if (
      matrix.length === 1 &&
      matrix[0].length === 1 &&
      editableSelectedCoords.length > 0
    ) {
      stageSelectionEdit(matrix[0][0], false);
      return;
    }

    const hasHeader =
      matrix.length > 1 &&
      looksLikeClipboardHeaderRow(matrix[0], tablePage.columns);
    const dataRows = hasHeader ? matrix.slice(1) : matrix;
    if (dataRows.length === 0) return;

    if (
      !hasHeader &&
      normalizedBox &&
      tablePage.snapshotId !== 0 &&
      tablePage.rows.length > 0 &&
      normalizedBox.minR + dataRows.length <= tablePage.rows.length
    ) {
      const delSet = new Set(stagedDeletedRows);
      const updates: Array<{
        r: number;
        c: number;
        value: string;
        isNull: boolean;
      }> = [];
      for (let rOff = 0; rOff < dataRows.length; rOff++) {
        const targetR = normalizedBox.minR + rOff;
        if (targetR >= tablePage.rows.length || delSet.has(targetR)) continue;
        const rVals = dataRows[rOff];
        for (let cOff = 0; cOff < rVals.length; cOff++) {
          const targetC = normalizedBox.minC + cOff;
          if (targetC >= tablePage.columns.length) break;
          const cell = tablePage.rows[targetR]?.[targetC];
          if (
            !tablePage.editableCells[targetR]?.[targetC] ||
            !cell ||
            cell.kind === 3 ||
            cell.kind === 4
          ) {
            continue;
          }
          const rawVal = rVals[cOff];
          const wantsNull = rawVal === "NULL" || rawVal === "\\N";
          const canNull =
            tablePage.insertColumnFlags.length === tablePage.columns.length
              ? ((tablePage.insertColumnFlags[targetC] ?? 7) & 2) !== 0
              : true;
          if (wantsNull && !canNull) continue;
          updates.push({
            r: targetR,
            c: targetC,
            value: wantsNull ? "" : rawVal,
            isNull: wantsNull,
          });
        }
      }
      if (updates.length > 0) {
        foldActiveInlineEdit();
        mergeCoordsIntoStaged(updates);
        setActiveError(null);
        return;
      }
    }

    if (!tablePage.canInsert || !activeDoc?.object) return;
    const hasAutoPk = tablePage.insertColumnFlags.some(
      (f) => (f & 1) === 0 && (f & 4) !== 0
    );
    const analysis = analyzeClipboardPaste(
      clip,
      "insertRows",
      hasHeader,
      true,
      hasAutoPk,
      tablePage,
      normalizedBox
    );
    if (analysis.insertBatch.length === 0) return;

    setMutationBusy(true);
    try {
      await Backend.dbMutateBatchInsert({
        sessionId: session.sessionId,
        handle: activeDoc.object.handle,
        rows: analysis.insertBatch,
        apply: true,
      });
      setActiveError(null);
      onStatusMessage(t("db.pastedRowsCount", analysis.insertBatch.length));
      await loadActiveTablePage();
    } catch (err) {
      reportDbError(err);
    } finally {
      setMutationBusy(false);
    }
  };

  const startInsertRowDraft = () => {
    if (clientReadOnly) {
      setActiveError(t("db.readOnlyInterceptMsg"));
      return;
    }
    if (!tablePage || !tablePage.canInsert) return;
    foldActiveInlineEdit();
    setSelBox(null);
    setActiveError(null);

    const fields: Record<
      number,
      { mode: "default" | "value" | "null"; val: string }
    > = {};
    let firstWritable = 0;
    let foundWritable = false;
    tablePage.columns.forEach((_, idx) => {
      const flags = tablePage.insertColumnFlags[idx] ?? 7;
      if (!foundWritable && (flags & 1) !== 0) {
        firstWritable = idx;
        foundWritable = true;
      }
      fields[idx] = {
        mode: (flags & 4) !== 0 ? "default" : "value",
        val: "",
      };
    });

    const newRowId = `ins-${Date.now()}-${Math.random().toString(36).slice(2, 5)}`;
    const newRowItem: StagedInsertRowItem = { id: newRowId, fields };

    setActiveInsertCol(firstWritable);
    setInlineRowDraft((prev) => {
      const prevRows =
        prev && prev.kind === "insert"
          ? prev.rows && prev.rows.length > 0
            ? prev.rows
            : [{ id: "insert-0", fields: prev.fields }]
          : [];
      return {
        kind: "insert",
        fields,
        rows: [...prevRows, newRowItem],
        activeRowId: newRowId,
        previewSql: null,
      };
    });
  };

  const setActiveInsertRowId = useCallback(
    (rowId: string | null) => {
      setInlineRowDraft((prev) => {
        if (!prev || prev.kind !== "insert") return prev;
        return { ...prev, activeRowId: rowId };
      });
    },
    [setInlineRowDraft]
  );

  const removeInsertRowDraft = useCallback(
    (rowId: string) => {
      setInlineRowDraft((prev) => {
        if (!prev || prev.kind !== "insert") return prev;
        const rows = (
          prev.rows && prev.rows.length > 0
            ? prev.rows
            : [{ id: "insert-0", fields: prev.fields }]
        ).filter((r) => r.id !== rowId);
        if (rows.length === 0) return null;
        return {
          ...prev,
          fields: rows[0].fields,
          rows,
          activeRowId:
            prev.activeRowId === rowId ? null : prev.activeRowId ?? null,
        };
      });
    },
    [setInlineRowDraft]
  );

  const updateInsertField = (
    colIdx: number,
    mode: "default" | "value" | "null",
    val: string,
    rowId?: string
  ) => {
    setInlineRowDraft((prev) => {
      if (!prev || prev.kind !== "insert") return prev;
      const targetId = rowId ?? prev.activeRowId ?? "insert-0";
      const baseRows =
        prev.rows && prev.rows.length > 0
          ? prev.rows
          : [{ id: "insert-0", fields: prev.fields }];
      const nextRows = baseRows.map((item) =>
        item.id === targetId
          ? {
              ...item,
              fields: {
                ...item.fields,
                [colIdx]: { mode, val },
              },
            }
          : item
      );
      return {
        ...prev,
        fields: nextRows[0]?.fields ?? prev.fields,
        rows: nextRows,
      };
    });
  };

  return {
    extractRowPkTuple,
    handleJumpForeignKey,
    normalizedBox,
    selectedCellCoords,
    editableSelectedCoords,
    selectedRowIndices,
    hasPendingInlineChanges,
    stagedInsertRows,
    activeInsertRowId,
    setActiveInsertRowId,
    removeInsertRowDraft,
    stagedDeletedRows,
    toggleMarkDeleteRows,
    stageSingleCellEdit,
    foldActiveInlineEdit,
    stageSelectionEdit,
    commitInlineChanges,
    discardInlineChanges,
    executeConfirmedDelete,
    copySingleCell,
    copySelectionToClipboard,
    copySelectionAsJson,
    copySelectionAsSqlInsert,
    copySelectionAsSqlUpdate,
    handleSmartPaste,
    startInsertRowDraft,
    updateInsertField,
  };
}
