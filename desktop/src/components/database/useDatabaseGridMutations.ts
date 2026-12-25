import React, { useCallback, useMemo } from "react";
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

      // Resolve lossless FK values for all composite columns (handling Kind=4 truncated cells)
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
            // use stripped prefix fallback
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
    return selectedCellCoords.filter(({ r, c }) => {
      const cell = tablePage.rows[r]?.[c];
      return (
        Boolean(tablePage.editableCells[r]?.[c]) &&
        cell != null &&
        cell.kind !== 3 &&
        cell.kind !== 4
      );
    });
  }, [tablePage, selectedCellCoords]);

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
    Boolean(stagedBatchEdit) ||
    inlineRowDraft?.kind === "insert";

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
    setStagedBatchEdit({
      coords,
      value: isNull ? "" : val,
      isNull,
    });
  };

  const commitInlineChanges = async () => {
    if (clientReadOnly) {
      setActiveError(t("db.readOnlyInterceptMsg"));
      return;
    }
    if (!session || !tablePage || mutationBusy) return;

    if (inlineEdit) {
      setInlineEdit((prev) =>
        prev ? { ...prev, saving: true, error: null } : prev
      );
      try {
        await Backend.dbMutateCell({
          sessionId: session.sessionId,
          snapshotId: tablePage.snapshotId,
          rowIndex: inlineEdit.r,
          colIndex: inlineEdit.c,
          isNull: inlineEdit.isNull,
          value: inlineEdit.isNull ? "" : inlineEdit.val,
          apply: true,
        });
        setInlineEdit(null);
        setActiveError(null);
        onStatusMessage(t("db.savedCellsCount", 1));
        await loadActiveTablePage();
      } catch (err) {
        setInlineEdit((prev) => (prev ? { ...prev, saving: false } : prev));
        reportDbError(err);
      }
      return;
    }

    if (stagedBatchEdit) {
      setMutationBusy(true);
      try {
        const edits = stagedBatchEdit.coords.map((coord) => {
          const ov = stagedBatchEdit.cellOverrides?.[`${coord.r}-${coord.c}`];
          const isNull = ov ? ov.isNull : stagedBatchEdit.isNull;
          const value = isNull ? "" : ov ? ov.value : stagedBatchEdit.value;
          return {
            rowIndex: coord.r,
            colIndex: coord.c,
            isNull,
            value,
          };
        });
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
        } else {
          await Backend.dbMutateBatchEdit({
            sessionId: session.sessionId,
            snapshotId: tablePage.snapshotId,
            edits,
            apply: true,
          });
        }
        setStagedBatchEdit(null);
        setActiveError(null);
        onStatusMessage(t("db.savedCellsCount", edits.length));
        await loadActiveTablePage();
      } catch (err) {
        reportDbError(err);
      } finally {
        setMutationBusy(false);
      }
      return;
    }

    if (inlineRowDraft?.kind === "insert" && activeDoc?.object) {
      setMutationBusy(true);
      try {
        const cols: InsertColumnAssignment[] = Object.entries(
          inlineRowDraft.fields
        )
          .filter(([, f]) => f.mode !== "default")
          .map(([idxStr, f]) => ({
            colIndex: Number(idxStr),
            isNull: f.mode === "null",
            value: f.mode === "null" ? "" : f.val,
          }));
        await Backend.dbMutateInsert({
          sessionId: session.sessionId,
          handle: activeDoc.object.handle,
          cols,
          apply: true,
        });
        setInlineRowDraft(null);
        setActiveError(null);
        onStatusMessage(t("db.insertedOneRow"));
        await loadActiveTablePage();
      } catch (err) {
        // Retain inline draft row so user can immediately fix the invalid cell and press Enter again!
        reportDbError(err);
      } finally {
        setMutationBusy(false);
      }
    }
  };

  const discardInlineChanges = () => {
    setInlineEdit(null);
    setStagedBatchEdit(null);
    if (inlineRowDraft?.kind === "insert") {
      setInlineRowDraft(null);
    }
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

    // Strip a single trailing newline emitted by terminal/spreadsheet copy before checking scalar vs TSV matrix
    let trimmedSingle = clip;
    if (trimmedSingle.endsWith("\r\n")) {
      trimmedSingle = trimmedSingle.slice(0, -2);
    } else if (trimmedSingle.endsWith("\n") || trimmedSingle.endsWith("\r")) {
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

    // Inline 2D cell-matrix overwrite preview when selection exists and pasted block fits inside current page rows
    if (
      !hasHeader &&
      normalizedBox &&
      tablePage.snapshotId !== 0 &&
      tablePage.rows.length > 0 &&
      normalizedBox.minR + dataRows.length <= tablePage.rows.length
    ) {
      const coords: { r: number; c: number }[] = [];
      const overrides: Record<string, { value: string; isNull: boolean }> = {};
      for (let rOff = 0; rOff < dataRows.length; rOff++) {
        const targetR = normalizedBox.minR + rOff;
        if (targetR >= tablePage.rows.length) break;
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
          coords.push({ r: targetR, c: targetC });
          overrides[`${targetR}-${targetC}`] = {
            value: wantsNull ? "" : rawVal,
            isNull: wantsNull,
          };
        }
      }
      if (coords.length > 0) {
        setInlineEdit(null);
        setInlineRowDraft(null);
        setActiveError(null);
        setStagedBatchEdit({
          coords,
          value: "",
          isNull: false,
          cellOverrides: overrides,
        });
        return;
      }
    }

    // Direct atomic batch row insert with zero confirmation modal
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
    setInlineEdit(null);
    setStagedBatchEdit(null);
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
    setActiveInsertCol(firstWritable);
    setInlineRowDraft({
      kind: "insert",
      fields,
      previewSql: null,
    });
  };

  const updateInsertField = (
    colIdx: number,
    mode: "default" | "value" | "null",
    val: string
  ) => {
    setInlineRowDraft((prev) => {
      if (!prev || prev.kind !== "insert") return prev;
      return {
        ...prev,
        fields: {
          ...prev.fields,
          [colIdx]: { mode, val },
        },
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
