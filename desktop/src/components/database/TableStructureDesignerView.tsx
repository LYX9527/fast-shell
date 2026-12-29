import React, { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  DbObjectEntry,
  DbSessionSummary,
  DbTableStructure,
} from "../../types";
import { WorkbenchConfirmAlert } from "../WorkbenchChrome";
import {
  buildOpenSheetTableDraft,
  commonTypesForEngine,
  type TableMaintAction,
} from "./dbUtils";
import { TableColumnsDesignerGrid } from "./TableColumnsDesignerGrid";
import {
  type InlineIndexDraftItem,
  TableForeignKeysTabContent,
  TableIndexesTabContent,
} from "./TableIndexesAndForeignKeysTabs";
import {
  type DesignerSubTab,
  NewTableMetadataStrip,
  TableDdlPreviewTab,
  TableDesignerTopToolbar,
  TableStructureStagedCommitBar,
} from "./TableStructureDesignerChrome";
import {
  COLUMN_FIELD_ORDER,
  type ColumnCellField,
  computeExistingTableStagedPlan,
  computeNewTableCreateDraft,
  type InlineColumnDraftItem,
  isUntouchedNewColumn,
  makeColumnDraftFromExisting,
} from "./tableStructureDdlHelpers";

export interface TableStructureDesignerViewProps {
  session: DbSessionSummary;
  engine: string;
  targetObject?: DbObjectEntry;
  isNewTable?: boolean;
  initialAppendColumn?: boolean;
  allObjects: DbObjectEntry[];
  readOnlyLocked: boolean;
  openTableMaint?: (
    action: TableMaintAction,
    rawTarget?: string,
    colName?: string
  ) => void;
  onCreatedTable?: (createdTableName: string) => Promise<void>;
  onDbError: (err: unknown) => void;
  onStatusMessage: (msg: string) => void;
}

export const TableStructureDesignerView: React.FC<
  TableStructureDesignerViewProps
> = ({
  session,
  engine,
  targetObject,
  isNewTable = false,
  initialAppendColumn = false,
  allObjects,
  readOnlyLocked,
  onCreatedTable,
  onDbError,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [subTab, setSubTab] = useState<DesignerSubTab>("columns");
  const [structure, setStructure] = useState<DbTableStructure | null>(null);
  const [ddlText, setDdlText] = useState("");
  const [loading, setLoading] = useState(false);
  const [saving, setSaving] = useState(false);
  const [showDdlPreview, setShowDdlPreview] = useState(false);

  const [newTableName, setNewTableName] = useState("");
  const [newTableSchema, setNewTableSchema] = useState(() =>
    engine === "postgres" || engine === "kingbase"
      ? "public"
      : engine === "sqlserver"
      ? "dbo"
      : ""
  );
  const [newTableComment, setNewTableComment] = useState("");

  const [colDrafts, setColDrafts] = useState<InlineColumnDraftItem[]>([]);
  const [indexDrafts, setIndexDrafts] = useState<InlineIndexDraftItem[]>([]);
  const [focusedCell, setFocusedCell] = useState<{
    rowId: string;
    field: ColumnCellField;
  } | null>(null);
  const [focusedIndexId, setFocusedIndexId] = useState<string | null>(null);
  const snapshotBeforeFocusRef = useRef<{
    rowId: string;
    draft: InlineColumnDraftItem;
  } | null>(null);
  const nullableBtnRef = useRef<HTMLButtonElement | null>(null);
  const handledInitialAppendRef = useRef(false);

  const [addingFk, setAddingFk] = useState(false);
  const [pendingDropFk, setPendingDropFk] = useState<string | null>(null);

  const canMutate =
    !readOnlyLocked && !saving && (isNewTable || engine !== "clickhouse");
  const typeChoices = useMemo(() => commonTypesForEngine(engine), [engine]);

  const appendNewColumnRow = useCallback(() => {
    if (!canMutate) return;
    const fallbackType =
      typeChoices.find(
        (tp) =>
          tp.toLowerCase().includes("255") ||
          tp.toLowerCase().includes("char") ||
          tp === "TEXT" ||
          tp === "String"
      ) || "varchar(255)";
    const id = `col-new-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`;
    const created: InlineColumnDraftItem = {
      id,
      isNew: true,
      markedForDrop: false,
      name: "",
      dataType: fallbackType,
      primaryKey: false,
      autoIncrement: false,
      nullable: true,
      defaultValue: "",
      comment: "",
    };
    setColDrafts((prev) => [...prev, created]);
    snapshotBeforeFocusRef.current = { rowId: id, draft: created };
    setFocusedCell({ rowId: id, field: "name" });
  }, [canMutate, typeChoices]);

  const initNewTableDraft = useCallback(() => {
    const starter = buildOpenSheetTableDraft(engine);
    setNewTableSchema(starter.schema);
    setNewTableName("");
    setNewTableComment("");
    setColDrafts(
      starter.columns.map((c, idx) => ({
        id: `new-starter-${idx}`,
        isNew: true,
        markedForDrop: false,
        name: c.name,
        dataType: c.dataType,
        primaryKey: c.primaryKey,
        autoIncrement: c.autoIncrement,
        nullable: c.primaryKey ? false : c.nullable,
        defaultValue: c.defaultExpr,
        comment: c.comment,
      }))
    );
    setIndexDrafts([]);
  }, [engine]);

  const loadStructure = useCallback(async () => {
    if (isNewTable || !targetObject) return;
    setLoading(true);
    try {
      const [st, ddl] = await Promise.all([
        Backend.dbGetTableStructure({
          sessionId: session.sessionId,
          handle: targetObject.handle,
          schema: targetObject.schema || "",
          table: targetObject.name,
        }),
        Backend.dbGetDdl(session.sessionId, targetObject.handle).catch(
          () => null
        ),
      ]);
      setStructure(st);
      setDdlText(st.ddl || ddl?.ddl || "");
      setColDrafts(
        (st.columns || []).map((c, i) => makeColumnDraftFromExisting(c, i))
      );
      setIndexDrafts(
        (st.indexes || []).map((ix, i) => ({
          id: `idx-orig-${i}-${ix.name}`,
          isNew: false,
          markedForDrop: false,
          primary: Boolean(ix.primary),
          name: ix.name,
          columns: ix.columns || [],
          unique: Boolean(ix.unique),
          indexType: ix.indexType || "BTREE",
        }))
      );
      setFocusedCell(null);
      setFocusedIndexId(null);
    } catch (err) {
      onDbError(err);
    } finally {
      setLoading(false);
    }
  }, [isNewTable, targetObject, session.sessionId, onDbError]);

  useEffect(() => {
    if (isNewTable) {
      initNewTableDraft();
    } else {
      void loadStructure();
    }
  }, [isNewTable, initNewTableDraft, loadStructure]);

  useEffect(() => {
    if (
      initialAppendColumn &&
      !handledInitialAppendRef.current &&
      !loading &&
      (isNewTable || structure != null)
    ) {
      handledInitialAppendRef.current = true;
      setSubTab("columns");
      appendNewColumnRow();
    }
  }, [initialAppendColumn, loading, isNewTable, structure, appendNewColumnRow]);

  useEffect(() => {
    if (focusedCell?.field === "nullable") {
      requestAnimationFrame(() => nullableBtnRef.current?.focus());
    }
  }, [focusedCell]);

  const availableColumnNames = useMemo(
    () =>
      colDrafts
        .filter((c) => !c.markedForDrop && c.name.trim().length > 0)
        .map((c) => c.name.trim()),
    [colDrafts]
  );

  const existingTablePlan = useMemo(
    () =>
      computeExistingTableStagedPlan({
        isNewTable,
        targetObject,
        database: session.database || "",
        structure,
        engine,
        colDrafts,
        indexDrafts,
      }),
    [
      isNewTable,
      targetObject,
      session.database,
      structure,
      engine,
      colDrafts,
      indexDrafts,
    ]
  );

  const newTableCreateDraft = useMemo(
    () =>
      computeNewTableCreateDraft({
        isNewTable,
        newTableName,
        newTableSchema,
        newTableComment,
        colDrafts,
        indexDrafts,
        database: session.database || "",
        engine,
      }),
    [
      isNewTable,
      newTableName,
      newTableSchema,
      newTableComment,
      colDrafts,
      indexDrafts,
      session.database,
      engine,
    ]
  );

  const applyStagedStructureChanges = useCallback(async () => {
    if (!canMutate) return;
    setFocusedCell(null);
    if (isNewTable) {
      if (!newTableCreateDraft.draft) return;
      setSaving(true);
      try {
        await Backend.dbCreateTable(
          session.sessionId,
          newTableCreateDraft.draft,
          true
        );
        onStatusMessage(
          `${t("已创建数据表")} ${newTableCreateDraft.draft.tableName}`
        );
        await onCreatedTable?.(newTableCreateDraft.draft.tableName);
      } catch (err) {
        onDbError(err);
      } finally {
        setSaving(false);
      }
      return;
    }

    if (
      !targetObject ||
      existingTablePlan.changeCount === 0 ||
      existingTablePlan.hasInvalid
    ) {
      return;
    }
    const sch = structure?.schema ?? targetObject.schema ?? "";
    const tbl = structure?.table ?? targetObject.name;

    setSaving(true);
    try {
      for (const ix of existingTablePlan.dropIndexes) {
        await Backend.dbManageIndexOrFk(session.sessionId, {
          action: "dropIndex",
          schema: sch,
          table: tbl,
          name: ix.name,
          apply: true,
        });
      }
      for (const sql of existingTablePlan.colSqlList) {
        await Backend.dbExecuteSql(session.sessionId, sql);
      }
      for (const ix of existingTablePlan.createIndexes) {
        await Backend.dbManageIndexOrFk(session.sessionId, {
          action: "createIndex",
          schema: sch,
          table: tbl,
          name: ix.name.trim(),
          columns: ix.columns,
          unique: ix.unique,
          indexType: ix.indexType || "BTREE",
          apply: true,
        });
      }
      onStatusMessage(`已保存 ${existingTablePlan.changeCount} 项表结构变更`);
      await loadStructure();
    } catch (err) {
      onDbError(err);
    } finally {
      setSaving(false);
    }
  }, [
    canMutate,
    isNewTable,
    newTableCreateDraft,
    session.sessionId,
    onStatusMessage,
    t,
    onCreatedTable,
    onDbError,
    targetObject,
    existingTablePlan,
    structure,
    loadStructure,
  ]);

  const discardStagedStructureChanges = () => {
    setFocusedCell(null);
    setFocusedIndexId(null);
    if (isNewTable) {
      initNewTableDraft();
      return;
    }
    if (structure) {
      setColDrafts(
        (structure.columns || []).map((c, i) =>
          makeColumnDraftFromExisting(c, i)
        )
      );
      setIndexDrafts(
        (structure.indexes || []).map((ix, i) => ({
          id: `idx-orig-${i}-${ix.name}`,
          isNew: false,
          markedForDrop: false,
          primary: Boolean(ix.primary),
          name: ix.name,
          columns: ix.columns || [],
          unique: Boolean(ix.unique),
          indexType: ix.indexType || "BTREE",
        }))
      );
    }
  };

  const activateField = (rowId: string, field: ColumnCellField) => {
    if (!canMutate) return;
    const row = colDrafts.find((c) => c.id === rowId);
    if (!row || row.markedForDrop) return;
    if (!isNewTable && !row.isNew && engine === "sqlite" && field !== "name")
      return;
    if (field === "nullable" && row.primaryKey) return;
    if (field === "comment" && engine === "sqlserver") return;
    snapshotBeforeFocusRef.current = { rowId, draft: { ...row } };
    setFocusedCell({ rowId, field });
  };

  const cancelCellEdit = (rowId: string) => {
    const snap = snapshotBeforeFocusRef.current;
    if (snap && snap.rowId === rowId) {
      setColDrafts((prev) => {
        const current = prev.find((c) => c.id === rowId);
        if (
          current &&
          isUntouchedNewColumn(current) &&
          isUntouchedNewColumn(snap.draft)
        ) {
          return prev.filter((c) => c.id !== rowId);
        }
        return prev.map((c) => (c.id === rowId ? snap.draft : c));
      });
    }
    snapshotBeforeFocusRef.current = null;
    setFocusedCell(null);
  };

  const stepCellTab = (
    rowId: string,
    field: ColumnCellField,
    reverse: boolean
  ) => {
    const rowIdx = colDrafts.findIndex((c) => c.id === rowId);
    if (rowIdx < 0) return;
    const row = colDrafts[rowIdx];
    const allowedFields = COLUMN_FIELD_ORDER.filter((f) => {
      if (!isNewTable && !row.isNew && engine === "sqlite" && f !== "name")
        return false;
      if (f === "nullable" && row.primaryKey) return false;
      if (f === "comment" && engine === "sqlserver") return false;
      return true;
    });
    const pos = allowedFields.indexOf(field);
    const nextPos = pos + (reverse ? -1 : 1);
    if (nextPos >= 0 && nextPos < allowedFields.length) {
      activateField(rowId, allowedFields[nextPos]);
      return;
    }
    let nextRowIdx = rowIdx + (reverse ? -1 : 1);
    while (nextRowIdx >= 0 && nextRowIdx < colDrafts.length) {
      const candidate = colDrafts[nextRowIdx];
      if (!candidate.markedForDrop) {
        const targetField: ColumnCellField = reverse
          ? engine === "sqlserver" ||
            (!isNewTable && !candidate.isNew && engine === "sqlite")
            ? "name"
            : "comment"
          : "name";
        activateField(candidate.id, targetField);
        return;
      }
      nextRowIdx += reverse ? -1 : 1;
    }
    setFocusedCell(null);
  };

  const qualifiedTarget = isNewTable
    ? newTableName.trim() || t("新建数据表")
    : targetObject?.schema
    ? `${targetObject.schema}.${targetObject.name}`
    : targetObject?.name || "";

  const foreignKeys = structure?.foreignKeys || [];
  const activeColCount = colDrafts.filter(
    (c) => !c.markedForDrop && !isUntouchedNewColumn(c)
  ).length;
  const activeIdxCount = indexDrafts.filter((ix) => !ix.markedForDrop).length;

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        flex: 1,
        minHeight: 0,
        background: "var(--fs-surface)",
      }}
      onKeyDown={(e) => {
        if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "s") {
          e.preventDefault();
          void applyStagedStructureChanges();
        }
      }}
    >
      <TableDesignerTopToolbar
        isNewTable={isNewTable}
        qualifiedTarget={qualifiedTarget}
        subTab={subTab}
        onChangeSubTab={setSubTab}
        activeColCount={activeColCount}
        activeIdxCount={activeIdxCount}
        foreignKeyCount={foreignKeys.length}
        canMutate={canMutate}
        readOnlyLocked={readOnlyLocked}
        engine={engine}
        loading={loading}
        saving={saving}
        onAppendNewColumn={appendNewColumnRow}
        onAppendNewIndex={() => {
          const tbl = isNewTable
            ? newTableName.trim() || "tbl"
            : targetObject?.name || "tbl";
          const id = `idx-new-${Date.now()}`;
          const firstCol = availableColumnNames[0];
          setIndexDrafts((prev) => [
            ...prev,
            {
              id,
              isNew: true,
              markedForDrop: false,
              primary: false,
              name: `idx_${tbl}_${prev.length + 1}`,
              columns: firstCol ? [firstCol] : [],
              unique: false,
              indexType: "BTREE",
            },
          ]);
          setFocusedIndexId(id);
        }}
        onStartAddFk={() => setAddingFk(true)}
        onRefresh={() => void loadStructure()}
      />

      {isNewTable && (
        <NewTableMetadataStrip
          engine={engine}
          newTableSchema={newTableSchema}
          onChangeSchema={setNewTableSchema}
          newTableName={newTableName}
          onChangeName={setNewTableName}
          newTableComment={newTableComment}
          onChangeComment={setNewTableComment}
        />
      )}

      {(isNewTable || existingTablePlan.changeCount > 0) && (
        <TableStructureStagedCommitBar
          isNewTable={isNewTable}
          activeColCount={activeColCount}
          existingTablePlan={existingTablePlan}
          newTableCreateDraft={newTableCreateDraft}
          canMutate={canMutate}
          saving={saving}
          showDdlPreview={showDdlPreview}
          onToggleDdlPreview={() => setShowDdlPreview((v) => !v)}
          onApply={() => void applyStagedStructureChanges()}
          onDiscard={discardStagedStructureChanges}
        />
      )}

      {(loading || saving) && <div className="fs-activity-line" />}

      <div
        style={{
          flex: 1,
          minHeight: 0,
          overflowY: "auto",
          padding: 12,
          display: "flex",
          flexDirection: "column",
          gap: 10,
        }}
      >
        {subTab === "columns" && (
          <TableColumnsDesignerGrid
            colDrafts={colDrafts}
            setColDrafts={setColDrafts}
            isNewTable={isNewTable}
            engine={engine}
            canMutate={canMutate}
            typeChoices={typeChoices}
            focusedCell={focusedCell}
            setFocusedCell={setFocusedCell}
            nullableBtnRef={nullableBtnRef}
            onActivateField={activateField}
            onCancelCellEdit={cancelCellEdit}
            onStepCellTab={stepCellTab}
          />
        )}

        {subTab === "indexes" && (
          <TableIndexesTabContent
            availableColumns={availableColumnNames}
            indexDrafts={indexDrafts}
            setIndexDrafts={setIndexDrafts}
            focusedIndexId={focusedIndexId}
            setFocusedIndexId={setFocusedIndexId}
            readOnlyLocked={!canMutate}
          />
        )}

        {subTab === "foreignKeys" && !isNewTable && targetObject && (
          <TableForeignKeysTabContent
            sessionId={session.sessionId}
            cols={structure?.columns || []}
            foreignKeys={foreignKeys}
            allObjects={allObjects}
            addingFk={addingFk}
            setAddingFk={setAddingFk}
            defaultFkName={`fk_${targetObject.name}_${foreignKeys.length + 1}`}
            readOnlyLocked={readOnlyLocked}
            onRequestDropFk={(name) => setPendingDropFk(name)}
            onCreateFk={async ({
              name,
              localCol,
              refTable,
              refCol,
              onDelete,
              onUpdate,
            }) => {
              if (readOnlyLocked) {
                onDbError(t("db.readOnlyInterceptMsg"));
                return;
              }
              const refObj = allObjects.find((o) => o.name === refTable);
              setLoading(true);
              try {
                await Backend.dbManageIndexOrFk(session.sessionId, {
                  action: "addForeignKey",
                  schema: targetObject.schema || "",
                  table: targetObject.name,
                  name,
                  columns: [localCol],
                  refSchema: refObj?.schema || targetObject.schema || "",
                  refTable,
                  refColumns: [refCol],
                  onDelete,
                  onUpdate,
                  apply: true,
                });
                setAddingFk(false);
                await loadStructure();
                onStatusMessage(t("common.done"));
              } catch (err) {
                onDbError(err);
              } finally {
                setLoading(false);
              }
            }}
          />
        )}

        {subTab === "ddl" && (
          <TableDdlPreviewTab
            isNewTable={isNewTable}
            newTableDdl={newTableCreateDraft.ddl}
            ddlText={ddlText}
            onStatusMessage={onStatusMessage}
          />
        )}
      </div>

      {pendingDropFk && targetObject && (
        <WorkbenchConfirmAlert
          title={`${t("db.dropForeignKey")} "${pendingDropFk}"?`}
          confirmLabel={t("common.delete")}
          danger
          onCancel={() => setPendingDropFk(null)}
          onConfirm={async () => {
            const fkName = pendingDropFk;
            setPendingDropFk(null);
            setLoading(true);
            try {
              await Backend.dbManageIndexOrFk(session.sessionId, {
                action: "dropForeignKey",
                schema: targetObject.schema || "",
                table: targetObject.name,
                name: fkName,
                apply: true,
              });
              await loadStructure();
              onStatusMessage(t("common.done"));
            } catch (err) {
              onDbError(err);
            } finally {
              setLoading(false);
            }
          }}
        />
      )}
    </div>
  );
};
