import React, { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  Check,
  ChevronDown,
  Copy,
  Eye,
  KeyRound,
  Layers,
  Plus,
  RefreshCw,
  RotateCcw,
  Trash2,
  X,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  CreateTableDraft,
  DbObjectEntry,
  DbSessionSummary,
  DbStructureColumnInfo,
  DbTableStructure,
} from "../../types";
import {
  SyntaxCodeEditor,
  WorkbenchConfirmAlert,
  WorkbenchMenuButton,
  WorkbenchSegmented,
} from "../WorkbenchChrome";
import {
  buildOpenSheetTableDraft,
  commonTypesForEngine,
  qualifiedRelation,
  quoteIdent,
  quoteLiteral,
  type TableMaintAction,
} from "./dbUtils";
import {
  type InlineIndexDraftItem,
  TableForeignKeysTabContent,
  TableIndexesTabContent,
} from "./TableIndexesAndForeignKeysTabs";

type ColumnCellField = "name" | "dataType" | "nullable" | "defaultValue" | "comment";
const COLUMN_FIELD_ORDER: ColumnCellField[] = [
  "name",
  "dataType",
  "nullable",
  "defaultValue",
  "comment",
];

interface InlineColumnDraftItem {
  id: string;
  isNew: boolean;
  markedForDrop: boolean;
  original?: DbStructureColumnInfo;
  name: string;
  dataType: string;
  primaryKey: boolean;
  autoIncrement: boolean;
  nullable: boolean;
  defaultValue: string;
  comment: string;
}

function makeColumnDraftFromExisting(col: DbStructureColumnInfo, idx: number): InlineColumnDraftItem {
  const isPk = Boolean(col.primaryKey || col.isPrimaryKey);
  return {
    id: `col-orig-${idx}-${col.name}`,
    isNew: false,
    markedForDrop: false,
    original: col,
    name: col.name,
    dataType: col.dataType,
    primaryKey: isPk,
    autoIncrement: Boolean(col.autoIncrement),
    nullable: isPk ? false : Boolean(col.nullable),
    defaultValue: (col.defaultValue ?? col.defaultExpr ?? "") || "",
    comment: col.comment || "",
  };
}

function isColumnFieldModified(item: InlineColumnDraftItem, field: ColumnCellField): boolean {
  if (item.isNew) return true;
  const orig = item.original;
  if (!orig) return false;
  const origDef = ((orig.defaultValue ?? orig.defaultExpr ?? "") || "").trim();
  const origCmt = (orig.comment || "").trim();
  switch (field) {
    case "name":
      return item.name.trim() !== orig.name;
    case "dataType":
      return item.dataType.trim() !== orig.dataType;
    case "nullable":
      return item.nullable !== Boolean(orig.nullable);
    case "defaultValue":
      return item.defaultValue.trim() !== origDef;
    case "comment":
      return item.comment.trim() !== origCmt;
  }
}

function isColumnDraftModified(item: InlineColumnDraftItem): boolean {
  if (item.markedForDrop) return true;
  if (item.isNew) {
    return Boolean(
      item.name.trim() || item.defaultValue.trim() || item.comment.trim()
    );
  }
  const orig = item.original;
  if (!orig) return false;
  const origAuto = Boolean(orig.autoIncrement);
  return (
    COLUMN_FIELD_ORDER.some((f) => isColumnFieldModified(item, f)) ||
    item.autoIncrement !== origAuto
  );
}

function isUntouchedNewColumn(item: InlineColumnDraftItem): boolean {
  return (
    item.isNew &&
    !item.name.trim() &&
    !item.defaultValue.trim() &&
    !item.comment.trim() &&
    !item.primaryKey &&
    !item.autoIncrement
  );
}

function buildAlterColumnSqlList(
  engine: string,
  database: string,
  schema: string,
  table: string,
  item: InlineColumnDraftItem
): string[] {
  const newName = item.name.trim();
  const newType = item.dataType.trim();
  const newDef = item.defaultValue.trim();
  const newCmt = item.comment.trim();
  if (!newName || !newType) return [];
  const rel = qualifiedRelation(database, schema, table, engine);
  const qNew = quoteIdent(newName, engine);

  if (item.isNew) {
    let clause = `${qNew} ${newType}`;
    if ((!item.nullable || item.primaryKey) && engine !== "clickhouse") {
      clause += " NOT NULL";
    }
    if (newDef && !item.autoIncrement) {
      clause += ` DEFAULT ${newDef}`;
    }
    if (item.autoIncrement && ["mysql", "mariadb"].includes(engine)) {
      clause += " AUTO_INCREMENT";
    }
    if (item.primaryKey && engine !== "clickhouse") {
      clause += " PRIMARY KEY";
    }
    if (["mysql", "mariadb", "clickhouse"].includes(engine)) {
      if (newCmt) clause += ` COMMENT ${quoteLiteral(newCmt)}`;
      return [`ALTER TABLE ${rel} ADD COLUMN ${clause}`];
    }
    if (engine === "sqlserver") {
      return [`ALTER TABLE ${rel} ADD ${clause}`];
    }
    if (["oracle", "dm"].includes(engine)) {
      const out = [`ALTER TABLE ${rel} ADD (${clause})`];
      if (newCmt) out.push(`COMMENT ON COLUMN ${rel}.${qNew} IS ${quoteLiteral(newCmt)}`);
      return out;
    }
    const out = [`ALTER TABLE ${rel} ADD COLUMN ${clause}`];
    if (newCmt && engine !== "sqlite") {
      out.push(`COMMENT ON COLUMN ${rel}.${qNew} IS ${quoteLiteral(newCmt)}`);
    }
    return out;
  }

  const orig = item.original;
  if (!orig) return [];
  const qOld = quoteIdent(orig.name, engine);
  const origDef = ((orig.defaultValue ?? orig.defaultExpr ?? "") || "").trim();
  const origCmt = (orig.comment || "").trim();
  const renamed = newName !== orig.name;
  const typeChanged = newType !== orig.dataType;
  const nullChanged = item.nullable !== Boolean(orig.nullable);
  const autoChanged = item.autoIncrement !== Boolean(orig.autoIncrement);
  const defChanged = newDef !== origDef;
  const cmtChanged = newCmt !== origCmt;

  if (engine === "sqlite") {
    return renamed ? [`ALTER TABLE ${rel} RENAME COLUMN ${qOld} TO ${qNew}`] : [];
  }

  if (["mysql", "mariadb"].includes(engine)) {
    if (!renamed && !typeChanged && !nullChanged && !autoChanged && !defChanged && !cmtChanged) {
      return [];
    }
    let spec = `${newType} ${item.nullable ? "NULL" : "NOT NULL"}`;
    if (item.autoIncrement) spec += " AUTO_INCREMENT";
    if (newDef && !item.autoIncrement) spec += ` DEFAULT ${newDef}`;
    if (newCmt || cmtChanged) spec += ` COMMENT ${quoteLiteral(newCmt)}`;
    return renamed
      ? [`ALTER TABLE ${rel} CHANGE COLUMN ${qOld} ${qNew} ${spec}`]
      : [`ALTER TABLE ${rel} MODIFY COLUMN ${qNew} ${spec}`];
  }

  if (["postgres", "kingbase"].includes(engine)) {
    const out: string[] = [];
    if (renamed) out.push(`ALTER TABLE ${rel} RENAME COLUMN ${qOld} TO ${qNew}`);
    if (typeChanged) out.push(`ALTER TABLE ${rel} ALTER COLUMN ${qNew} TYPE ${newType}`);
    if (nullChanged) {
      out.push(
        `ALTER TABLE ${rel} ALTER COLUMN ${qNew} ${
          item.nullable ? "DROP NOT NULL" : "SET NOT NULL"
        }`
      );
    }
    if (defChanged) {
      out.push(
        newDef
          ? `ALTER TABLE ${rel} ALTER COLUMN ${qNew} SET DEFAULT ${newDef}`
          : `ALTER TABLE ${rel} ALTER COLUMN ${qNew} DROP DEFAULT`
      );
    }
    if (cmtChanged) {
      out.push(`COMMENT ON COLUMN ${rel}.${qNew} IS ${quoteLiteral(newCmt)}`);
    }
    return out;
  }

  if (engine === "sqlserver") {
    const out: string[] = [];
    if (renamed) {
      const path = schema ? `${schema}.${table}.${orig.name}` : `${table}.${orig.name}`;
      out.push(`EXEC sp_rename ${quoteLiteral(path)}, ${quoteLiteral(newName)}, 'COLUMN'`);
    }
    if (typeChanged || nullChanged) {
      out.push(
        `ALTER TABLE ${rel} ALTER COLUMN ${qNew} ${newType} ${
          item.nullable ? "NULL" : "NOT NULL"
        }`
      );
    }
    return out;
  }

  // Oracle / DM
  const out: string[] = [];
  if (renamed) out.push(`ALTER TABLE ${rel} RENAME COLUMN ${qOld} TO ${qNew}`);
  if (typeChanged || nullChanged || defChanged) {
    let spec = newType;
    if (defChanged && newDef) spec += ` DEFAULT ${newDef}`;
    if (nullChanged) spec += item.nullable ? " NULL" : " NOT NULL";
    out.push(`ALTER TABLE ${rel} MODIFY (${qNew} ${spec})`);
  }
  if (cmtChanged) {
    out.push(`COMMENT ON COLUMN ${rel}.${qNew} IS ${quoteLiteral(newCmt)}`);
  }
  return out;
}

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
  const [subTab, setSubTab] = useState<
    "columns" | "indexes" | "foreignKeys" | "ddl"
  >("columns");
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

  const canMutate = !readOnlyLocked && !saving && (isNewTable || engine !== "clickhouse");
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

  // Compute staged plan for existing table OR live CREATE TABLE draft
  const existingTablePlan = useMemo(() => {
    if (isNewTable || !targetObject) {
      return {
        changeCount: 0,
        colSqlList: [] as string[],
        dropIndexes: [] as InlineIndexDraftItem[],
        createIndexes: [] as InlineIndexDraftItem[],
        previewLines: [] as string[],
        hasInvalid: false,
      };
    }
    const dbName = session.database || "";
    const sch = structure?.schema ?? targetObject.schema ?? "";
    const tbl = structure?.table ?? targetObject.name;
    const rel = qualifiedRelation(dbName, sch, tbl, engine);

    let changeCount = 0;
    let hasInvalid = false;
    const colSqlList: string[] = [];
    const previewLines: string[] = [];

    const dropIndexes = indexDrafts.filter(
      (ix) => !ix.isNew && ix.markedForDrop && !ix.primary
    );
    for (const ix of dropIndexes) {
      changeCount++;
      previewLines.push(`DROP INDEX ${quoteIdent(ix.name, engine)} /* ON ${rel} */`);
    }

    for (const col of colDrafts) {
      if (!col.isNew && col.markedForDrop && col.original) {
        changeCount++;
        const sql = `ALTER TABLE ${rel} DROP COLUMN ${quoteIdent(
          col.original.name,
          engine
        )}`;
        colSqlList.push(sql);
        previewLines.push(sql);
      } else if (!col.isNew && isColumnDraftModified(col)) {
        changeCount++;
        const stmts = buildAlterColumnSqlList(engine, dbName, sch, tbl, col);
        if (stmts.length === 0) hasInvalid = true;
        else {
          colSqlList.push(...stmts);
          previewLines.push(...stmts);
        }
      } else if (col.isNew && !isUntouchedNewColumn(col)) {
        changeCount++;
        const stmts = buildAlterColumnSqlList(engine, dbName, sch, tbl, col);
        if (stmts.length === 0) hasInvalid = true;
        else {
          colSqlList.push(...stmts);
          previewLines.push(...stmts);
        }
      }
    }

    const createIndexes = indexDrafts.filter(
      (ix) => ix.isNew && !ix.markedForDrop && (ix.name.trim() || ix.columns.length > 0)
    );
    for (const ix of createIndexes) {
      changeCount++;
      if (!ix.name.trim() || ix.columns.length === 0) {
        hasInvalid = true;
      } else {
        previewLines.push(
          `CREATE ${ix.unique ? "UNIQUE " : ""}INDEX ${quoteIdent(
            ix.name.trim(),
            engine
          )} ON ${rel} (${ix.columns.map((c) => quoteIdent(c, engine)).join(", ")})`
        );
      }
    }

    return {
      changeCount,
      colSqlList,
      dropIndexes,
      createIndexes,
      previewLines,
      hasInvalid,
    };
  }, [isNewTable, targetObject, session.database, structure, engine, colDrafts, indexDrafts]);

  const newTableCreateDraft = useMemo((): {
    draft: CreateTableDraft | null;
    ddl: string | null;
  } => {
    if (!isNewTable) return { draft: null, ddl: null };
    const tbl = newTableName.trim();
    const activeCols = colDrafts.filter(
      (c) => !c.markedForDrop && !isUntouchedNewColumn(c)
    );
    if (!tbl || activeCols.length === 0) return { draft: null, ddl: null };
    for (const c of activeCols) {
      if (!c.name.trim() || !c.dataType.trim()) return { draft: null, ddl: null };
    }
    const draft: CreateTableDraft = {
      schema: newTableSchema.trim(),
      tableName: tbl,
      comment: newTableComment.trim(),
      columns: activeCols.map((c) => ({
        name: c.name.trim(),
        dataType: c.dataType.trim(),
        nullable: c.primaryKey ? false : c.nullable,
        primaryKey: c.primaryKey,
        autoIncrement: c.autoIncrement,
        defaultExpr: c.defaultValue.trim(),
        comment: c.comment.trim(),
      })),
      indexes: indexDrafts
        .filter((ix) => !ix.markedForDrop && ix.name.trim() && ix.columns.length > 0)
        .map((ix) => ({
          name: ix.name.trim(),
          columns: ix.columns,
          unique: ix.unique,
        })),
    };

    const dbName = session.database || "";
    const qual = qualifiedRelation(dbName, draft.schema, tbl, engine);
    const pkCols = draft.columns.filter((c) => c.primaryKey);
    const lines = draft.columns.map((c) => {
      const parts = [quoteIdent(c.name, engine), c.dataType];
      if (!c.nullable && engine !== "clickhouse") parts.push("NOT NULL");
      if (c.defaultExpr && !c.autoIncrement) parts.push(`DEFAULT ${c.defaultExpr}`);
      if (c.autoIncrement && ["mysql", "mariadb"].includes(engine)) parts.push("AUTO_INCREMENT");
      if (c.comment && ["mysql", "mariadb", "clickhouse"].includes(engine)) {
        parts.push(`COMMENT ${quoteLiteral(c.comment)}`);
      }
      return `  ${parts.join(" ")}`;
    });
    if (pkCols.length > 0 && engine !== "clickhouse") {
      lines.push(
        `  PRIMARY KEY (${pkCols
          .map((c) => quoteIdent(c.name, engine))
          .join(", ")})`
      );
    }
    let ddl = `CREATE TABLE ${qual} (\n${lines.join(",\n")}\n);`;
    for (const ix of draft.indexes) {
      ddl += `\nCREATE ${ix.unique ? "UNIQUE " : ""}INDEX ${quoteIdent(
        ix.name,
        engine
      )} ON ${qual} (${ix.columns.map((c) => quoteIdent(c, engine)).join(", ")});`;
    }
    return { draft, ddl };
  }, [isNewTable, newTableName, newTableSchema, newTableComment, colDrafts, indexDrafts, session.database, engine]);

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
        onStatusMessage(`${t("已创建数据表")} ${newTableCreateDraft.draft.tableName}`);
        await onCreatedTable?.(newTableCreateDraft.draft.tableName);
      } catch (err) {
        onDbError(err);
      } finally {
        setSaving(false);
      }
      return;
    }

    if (!targetObject || existingTablePlan.changeCount === 0 || existingTablePlan.hasInvalid) {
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
        (structure.columns || []).map((c, i) => makeColumnDraftFromExisting(c, i))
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
    if (!isNewTable && !row.isNew && engine === "sqlite" && field !== "name") return;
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
        if (current && isUntouchedNewColumn(current) && isUntouchedNewColumn(snap.draft)) {
          return prev.filter((c) => c.id !== rowId);
        }
        return prev.map((c) => (c.id === rowId ? snap.draft : c));
      });
    }
    snapshotBeforeFocusRef.current = null;
    setFocusedCell(null);
  };

  const stepCellTab = (rowId: string, field: ColumnCellField, reverse: boolean) => {
    const rowIdx = colDrafts.findIndex((c) => c.id === rowId);
    if (rowIdx < 0) return;
    const row = colDrafts[rowIdx];
    const allowedFields = COLUMN_FIELD_ORDER.filter((f) => {
      if (!isNewTable && !row.isNew && engine === "sqlite" && f !== "name") return false;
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
          ? engine === "sqlserver" || (!isNewTable && !candidate.isNew && engine === "sqlite")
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
      {/* Top Designer Toolbar */}
      <div
        className="fs-pane-bar"
        style={{ height: 36, minHeight: 36, gap: 10 }}
      >
        <strong style={{ fontSize: 12.5 }}>
          {isNewTable
            ? `${t("新建数据表")} · ${qualifiedTarget}`
            : `${t("db.designTable")} · ${qualifiedTarget}`}
        </strong>
        <WorkbenchSegmented
          value={subTab}
          onChange={setSubTab}
          items={[
            { value: "columns", label: `${t("db.tabColumns")} (${activeColCount})` },
            { value: "indexes", label: `${t("db.tabIndexes")} (${activeIdxCount})` },
            ...(!isNewTable
              ? [
                  {
                    value: "foreignKeys" as const,
                    label: `${t("db.tabForeignKeys")} (${foreignKeys.length})`,
                  },
                ]
              : []),
            { value: "ddl", label: t("db.tabDdl") },
          ]}
        />
        <div style={{ flex: 1 }} />
        {subTab === "columns" && (
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            disabled={!canMutate}
            onClick={appendNewColumnRow}
          >
            <Plus size={11} />
            <span>新增字段</span>
          </button>
        )}
        {subTab === "indexes" && (
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            disabled={!canMutate}
            onClick={() => {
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
          >
            <Plus size={11} />
            <span>新增索引</span>
          </button>
        )}
        {subTab === "foreignKeys" && !isNewTable && engine !== "clickhouse" && (
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            disabled={readOnlyLocked}
            onClick={() => setAddingFk(true)}
          >
            <Plus size={11} />
            <span>新增外键</span>
          </button>
        )}
        {!isNewTable && (
          <button
            type="button"
            className="fs-btn compact"
            disabled={loading || saving}
            onClick={() => void loadStructure()}
          >
            <RefreshCw size={11} />
            <span>{t("db.refresh")}</span>
          </button>
        )}
      </div>

      {/* Inline New Table Metadata Strip */}
      {isNewTable && (
        <div
          style={{
            padding: "7px 12px",
            borderBottom: "1px solid var(--fs-track)",
            background: "var(--fs-listing)",
            display: "flex",
            alignItems: "center",
            gap: 10,
            fontSize: 11.5,
          }}
        >
          {["postgres", "kingbase", "sqlserver"].includes(engine) && (
            <div style={{ display: "flex", alignItems: "center", gap: 5 }}>
              <span style={{ color: "var(--fs-muted)" }}>Schema</span>
              <input
                className="fs-input fs-mono"
                style={{ width: 104, height: 25 }}
                placeholder="public"
                value={newTableSchema}
                onChange={(e) => setNewTableSchema(e.target.value)}
              />
            </div>
          )}
          <div style={{ display: "flex", alignItems: "center", gap: 5 }}>
            <strong>{t("表名")}</strong>
            <input
              autoFocus
              className="fs-input fs-mono"
              style={{ width: 210, height: 25 }}
              placeholder="例如 user_orders"
              value={newTableName}
              onChange={(e) => setNewTableName(e.target.value)}
            />
          </div>
          {engine !== "sqlite" && engine !== "sqlserver" && (
            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 5,
                flex: 1,
                maxWidth: 320,
              }}
            >
              <span style={{ color: "var(--fs-muted)", whiteSpace: "nowrap" }}>
                表注释
              </span>
              <input
                className="fs-input"
                style={{ flex: 1, height: 25 }}
                placeholder="选填表用途说明"
                value={newTableComment}
                onChange={(e) => setNewTableComment(e.target.value)}
              />
            </div>
          )}
        </div>
      )}

      {/* Staged Structural Changes Commit Bar */}
      {(isNewTable || existingTablePlan.changeCount > 0) && (
        <div
          style={{
            borderBottom: "1px solid var(--fs-track)",
            background: "var(--fs-selected)",
            display: "flex",
            flexDirection: "column",
          }}
        >
          <div
            style={{
              padding: "6px 12px",
              display: "flex",
              alignItems: "center",
              gap: 8,
              fontSize: 11.5,
            }}
          >
            <Layers size={12} color="var(--fs-accent)" />
            <strong style={{ color: "var(--fs-ink)" }}>
              {isNewTable
                ? `新建表草稿 · ${activeColCount} 个字段`
                : `已暂存 ${existingTablePlan.changeCount} 项结构变更`}
            </strong>
            {!isNewTable && existingTablePlan.hasInvalid && (
              <span style={{ color: "var(--fs-warning)", fontSize: 11 }}>
                （请补全新增字段或索引名称）
              </span>
            )}
            <div style={{ flex: 1 }} />
            <button
              type="button"
              className="fs-btn fs-btn-primary compact"
              disabled={
                !canMutate ||
                (isNewTable
                  ? !newTableCreateDraft.draft
                  : existingTablePlan.hasInvalid ||
                    existingTablePlan.previewLines.length === 0)
              }
              onClick={() => void applyStagedStructureChanges()}
            >
              <Check size={11} />
              <span>
                {saving
                  ? "正在保存…"
                  : isNewTable
                  ? "创建数据表 (⌘S)"
                  : "保存修改 (⌘S)"}
              </span>
            </button>
            <button
              type="button"
              className="fs-btn compact"
              onClick={() => setShowDdlPreview((v) => !v)}
            >
              <Eye size={11} />
              <span>{showDdlPreview ? "收起 DDL" : "预览 DDL"}</span>
            </button>
            <button
              type="button"
              className="fs-btn compact"
              disabled={saving}
              onClick={discardStagedStructureChanges}
            >
              <RotateCcw size={11} />
              <span>{isNewTable ? "重置" : "放弃修改"}</span>
            </button>
          </div>

          {showDdlPreview && (
            <pre
              className="fs-mono"
              style={{
                margin: 0,
                padding: "8px 12px",
                borderTop: "1px solid var(--fs-track)",
                background: "var(--fs-listing)",
                color: "var(--fs-accent)",
                fontSize: 11,
                maxHeight: 112,
                overflow: "auto",
              }}
            >
              {isNewTable
                ? newTableCreateDraft.ddl || "-- 请先填写有效表名与字段定义"
                : existingTablePlan.previewLines.map((s) => `${s};`).join("\n")}
            </pre>
          )}
        </div>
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
          <table className="fs-grid-table">
            <thead>
              <tr>
                <th style={{ width: 48 }}>#</th>
                <th style={{ width: 170 }}>{t("字段名")}</th>
                <th style={{ width: 176 }}>{t("数据类型")}</th>
                <th style={{ width: 102 }}>键 / 属性</th>
                <th style={{ width: 64 }}>{t("可空")}</th>
                <th style={{ width: 152 }}>{t("默认值")}</th>
                <th>注释</th>
                {canMutate && <th style={{ width: 68 }}>{t("操作")}</th>}
              </tr>
            </thead>
            <tbody>
              {colDrafts.map((c, idx) => {
                const modified = isColumnDraftModified(c);
                const sqliteLocked =
                  !isNewTable && !c.isNew && engine === "sqlite";
                const canDropThis =
                  colDrafts.filter((x) => !x.markedForDrop).length > 1 &&
                  (isNewTable || c.isNew || !c.primaryKey);

                const updateThis = (patch: Partial<InlineColumnDraftItem>) => {
                  setColDrafts((prev) =>
                    prev.map((item) =>
                      item.id === c.id ? { ...item, ...patch } : item
                    )
                  );
                };

                const isEditingField = (field: ColumnCellField) =>
                  focusedCell?.rowId === c.id && focusedCell?.field === field;

                return (
                  <tr
                    key={c.id}
                    style={{
                      background: c.markedForDrop
                        ? "rgba(235, 87, 87, 0.10)"
                        : c.isNew
                        ? "rgba(115, 218, 202, 0.09)"
                        : modified
                        ? "rgba(122, 162, 247, 0.09)"
                        : undefined,
                      textDecoration: c.markedForDrop
                        ? "line-through"
                        : undefined,
                    }}
                  >
                    {/* # / Draft Status */}
                    <td className="fs-rownum">
                      {c.markedForDrop ? (
                        <span
                          style={{
                            color: "var(--fs-error)",
                            fontWeight: 700,
                            fontSize: 9.5,
                          }}
                        >
                          DEL
                        </span>
                      ) : c.isNew ? (
                        <span
                          style={{
                            color: "var(--fs-good)",
                            fontWeight: 700,
                            fontSize: 9.5,
                          }}
                        >
                          NEW
                        </span>
                      ) : modified ? (
                        <span
                          style={{
                            color: "var(--fs-accent)",
                            fontWeight: 700,
                            fontSize: 9.5,
                          }}
                        >
                          MOD
                        </span>
                      ) : (
                        idx + 1
                      )}
                    </td>

                    {/* 字段名 (Inline Click-to-Edit) */}
                    <td
                      className="fs-mono"
                      style={{
                        fontWeight: c.primaryKey ? 600 : 500,
                        cursor: canMutate && !c.markedForDrop ? "text" : "default",
                        background:
                          !c.isNew && isColumnFieldModified(c, "name")
                            ? "rgba(122, 162, 247, 0.16)"
                            : undefined,
                      }}
                      onClick={() => activateField(c.id, "name")}
                    >
                      {isEditingField("name") ? (
                        <input
                          autoFocus
                          className="fs-input fs-mono"
                          style={{
                            height: 22,
                            padding: "0 4px",
                            width: "100%",
                            borderColor: "var(--fs-accent)",
                          }}
                          placeholder="输入字段名"
                          value={c.name}
                          onChange={(e) => updateThis({ name: e.target.value })}
                          onBlur={() => {
                            if (isEditingField("name")) setFocusedCell(null);
                          }}
                          onKeyDown={(e) => {
                            e.stopPropagation();
                            if (e.nativeEvent.isComposing) return;
                            if (e.key === "Enter") {
                              e.preventDefault();
                              setFocusedCell(null);
                            } else if (e.key === "Escape") {
                              e.preventDefault();
                              cancelCellEdit(c.id);
                            } else if (e.key === "Tab") {
                              e.preventDefault();
                              stepCellTab(c.id, "name", e.shiftKey);
                            }
                          }}
                        />
                      ) : (
                        <div
                          style={{
                            display: "flex",
                            alignItems: "center",
                            gap: 5,
                          }}
                        >
                          {c.primaryKey && (
                            <KeyRound size={11} color="var(--fs-warning)" />
                          )}
                          <span
                            style={{
                              color: c.name.trim()
                                ? undefined
                                : "var(--fs-muted)",
                            }}
                          >
                            {c.name.trim() || "输入字段名"}
                          </span>
                        </div>
                      )}
                    </td>

                    {/* 数据类型 + 常用类型下拉 */}
                    <td
                      className="fs-mono"
                      style={{
                        color: "var(--fs-accent)",
                        cursor:
                          canMutate && !c.markedForDrop && !sqliteLocked
                            ? "text"
                            : "default",
                        background:
                          !c.isNew && isColumnFieldModified(c, "dataType")
                            ? "rgba(122, 162, 247, 0.16)"
                            : undefined,
                      }}
                    >
                      <div
                        style={{
                          display: "flex",
                          alignItems: "center",
                          gap: 3,
                        }}
                      >
                        <div
                          style={{ flex: 1, minWidth: 0 }}
                          onClick={() => activateField(c.id, "dataType")}
                        >
                          {isEditingField("dataType") ? (
                            <input
                              autoFocus
                              className="fs-input fs-mono"
                              style={{
                                height: 22,
                                padding: "0 4px",
                                width: "100%",
                                borderColor: "var(--fs-accent)",
                              }}
                              value={c.dataType}
                              onChange={(e) =>
                                updateThis({ dataType: e.target.value })
                              }
                              onBlur={() => {
                                if (isEditingField("dataType"))
                                  setFocusedCell(null);
                              }}
                              onKeyDown={(e) => {
                                e.stopPropagation();
                                if (e.nativeEvent.isComposing) return;
                                if (e.key === "Enter") {
                                  e.preventDefault();
                                  setFocusedCell(null);
                                } else if (e.key === "Escape") {
                                  e.preventDefault();
                                  cancelCellEdit(c.id);
                                } else if (e.key === "Tab") {
                                  e.preventDefault();
                                  stepCellTab(c.id, "dataType", e.shiftKey);
                                }
                              }}
                            />
                          ) : (
                            <span>{c.dataType}</span>
                          )}
                        </div>
                        {canMutate && !c.markedForDrop && !sqliteLocked && (
                          <WorkbenchMenuButton
                            ariaLabel="常用数据类型"
                            items={typeChoices.map((tp) => ({
                              label: tp,
                              checked:
                                c.dataType.toLowerCase() === tp.toLowerCase(),
                              onClick: () => updateThis({ dataType: tp }),
                            }))}
                          >
                            <ChevronDown size={10} />
                          </WorkbenchMenuButton>
                        )}
                      </div>
                    </td>

                    {/* 键 / 属性 (PK / AUTO 胶囊) */}
                    <td>
                      <div style={{ display: "flex", gap: 4 }}>
                        {(isNewTable || c.isNew) && canMutate && !c.markedForDrop ? (
                          <button
                            type="button"
                            className="fs-btn compact fs-mono"
                            style={{
                              height: 19,
                              padding: "0 5px",
                              fontSize: 9.5,
                              fontWeight: 700,
                              color: c.primaryKey
                                ? "var(--fs-warning)"
                                : "var(--fs-muted)",
                              borderColor: c.primaryKey
                                ? "rgba(251, 191, 36, 0.5)"
                                : "var(--fs-track)",
                            }}
                            onClick={() =>
                              updateThis({
                                primaryKey: !c.primaryKey,
                                nullable: !c.primaryKey ? false : c.nullable,
                              })
                            }
                          >
                            PK
                          </button>
                        ) : c.primaryKey ? (
                          <span
                            className="fs-badge"
                            style={{
                              color: "var(--fs-warning)",
                              fontSize: 9.5,
                            }}
                          >
                            PK
                          </span>
                        ) : null}

                        {canMutate &&
                        !c.markedForDrop &&
                        engine !== "clickhouse" &&
                        (isNewTable ||
                          c.isNew ||
                          ["mysql", "mariadb"].includes(engine)) ? (
                          <button
                            type="button"
                            className="fs-btn compact fs-mono"
                            style={{
                              height: 19,
                              padding: "0 5px",
                              fontSize: 9.5,
                              fontWeight: 700,
                              color: c.autoIncrement
                                ? "var(--fs-accent)"
                                : "var(--fs-muted)",
                              borderColor: c.autoIncrement
                                ? "var(--fs-accent)"
                                : "var(--fs-track)",
                            }}
                            onClick={() =>
                              updateThis({ autoIncrement: !c.autoIncrement })
                            }
                          >
                            AUTO
                          </button>
                        ) : c.autoIncrement ? (
                          <span className="fs-badge fs-badge-selected">
                            AUTO
                          </span>
                        ) : null}
                      </div>
                    </td>

                    {/* 可空 (一键切换 YES / NO，支持 Tab 聚焦与空格切换) */}
                    <td
                      style={{
                        background:
                          !c.isNew && isColumnFieldModified(c, "nullable")
                            ? "rgba(122, 162, 247, 0.16)"
                            : undefined,
                      }}
                    >
                      <button
                        ref={isEditingField("nullable") ? nullableBtnRef : undefined}
                        type="button"
                        className="fs-btn compact fs-mono"
                        disabled={
                          !canMutate ||
                          c.markedForDrop ||
                          c.primaryKey ||
                          sqliteLocked
                        }
                        style={{
                          height: 20,
                          padding: "0 7px",
                          fontSize: 10,
                          fontWeight: c.nullable ? 500 : 700,
                          color: c.nullable
                            ? "var(--fs-muted)"
                            : "var(--fs-ink)",
                          outline: isEditingField("nullable")
                            ? "1.5px solid var(--fs-accent)"
                            : undefined,
                        }}
                        onClick={() => updateThis({ nullable: !c.nullable })}
                        onKeyDown={(e) => {
                          if (!isEditingField("nullable")) return;
                          e.stopPropagation();
                          if (e.key === " ") {
                            e.preventDefault();
                            updateThis({ nullable: !c.nullable });
                          } else if (e.key === "Enter") {
                            e.preventDefault();
                            setFocusedCell(null);
                          } else if (e.key === "Escape") {
                            e.preventDefault();
                            cancelCellEdit(c.id);
                          } else if (e.key === "Tab") {
                            e.preventDefault();
                            stepCellTab(c.id, "nullable", e.shiftKey);
                          }
                        }}
                      >
                        {c.nullable ? "YES" : "NO"}
                      </button>
                    </td>

                    {/* 默认值 (原位输入 + 快捷菜单) */}
                    <td
                      className="fs-mono"
                      style={{
                        cursor:
                          canMutate && !c.markedForDrop && !sqliteLocked
                            ? "text"
                            : "default",
                        background:
                          !c.isNew && isColumnFieldModified(c, "defaultValue")
                            ? "rgba(122, 162, 247, 0.16)"
                            : undefined,
                      }}
                    >
                      <div
                        style={{
                          display: "flex",
                          alignItems: "center",
                          gap: 3,
                        }}
                      >
                        <div
                          style={{ flex: 1, minWidth: 0 }}
                          onClick={() => activateField(c.id, "defaultValue")}
                        >
                          {isEditingField("defaultValue") ? (
                            <input
                              autoFocus
                              className="fs-input fs-mono"
                              style={{
                                height: 22,
                                padding: "0 4px",
                                width: "100%",
                                borderColor: "var(--fs-accent)",
                              }}
                              placeholder="无默认值"
                              value={c.defaultValue}
                              onChange={(e) =>
                                updateThis({ defaultValue: e.target.value })
                              }
                              onBlur={() => {
                                if (isEditingField("defaultValue"))
                                  setFocusedCell(null);
                              }}
                              onKeyDown={(e) => {
                                e.stopPropagation();
                                if (e.nativeEvent.isComposing) return;
                                if (e.key === "Enter") {
                                  e.preventDefault();
                                  setFocusedCell(null);
                                } else if (e.key === "Escape") {
                                  e.preventDefault();
                                  cancelCellEdit(c.id);
                                } else if (e.key === "Tab") {
                                  e.preventDefault();
                                  stepCellTab(
                                    c.id,
                                    "defaultValue",
                                    e.shiftKey
                                  );
                                }
                              }}
                            />
                          ) : (
                            <span
                              style={{
                                color: c.defaultValue.trim()
                                  ? "var(--fs-ink)"
                                  : "var(--fs-muted)",
                              }}
                            >
                              {c.defaultValue.trim() || "—"}
                            </span>
                          )}
                        </div>
                        {canMutate && !c.markedForDrop && !sqliteLocked && (
                          <WorkbenchMenuButton
                            ariaLabel="默认值快捷预设"
                            items={[
                              {
                                label: "无默认值（置空）",
                                onClick: () => updateThis({ defaultValue: "" }),
                              },
                              {
                                label: "NULL",
                                onClick: () =>
                                  updateThis({ defaultValue: "NULL" }),
                              },
                              {
                                label: "CURRENT_TIMESTAMP",
                                onClick: () =>
                                  updateThis({
                                    defaultValue: "CURRENT_TIMESTAMP",
                                  }),
                              },
                              {
                                label: "0",
                                onClick: () =>
                                  updateThis({ defaultValue: "0" }),
                              },
                              {
                                label: "'' (空字符串)",
                                onClick: () =>
                                  updateThis({ defaultValue: "''" }),
                              },
                            ]}
                          >
                            <ChevronDown size={10} />
                          </WorkbenchMenuButton>
                        )}
                      </div>
                    </td>

                    {/* 注释 (红框重点！全单元格点击直接原位输入) */}
                    <td
                      style={{
                        cursor:
                          canMutate &&
                          !c.markedForDrop &&
                          !sqliteLocked &&
                          engine !== "sqlserver"
                            ? "text"
                            : "default",
                        background:
                          !c.isNew && isColumnFieldModified(c, "comment")
                            ? "rgba(122, 162, 247, 0.16)"
                            : undefined,
                      }}
                      onClick={() => activateField(c.id, "comment")}
                    >
                      {isEditingField("comment") ? (
                        <input
                          autoFocus
                          className="fs-input"
                          style={{
                            height: 22,
                            padding: "0 5px",
                            width: "100%",
                            borderColor: "var(--fs-accent)",
                          }}
                          placeholder="输入字段注释…"
                          value={c.comment}
                          onChange={(e) =>
                            updateThis({ comment: e.target.value })
                          }
                          onBlur={() => {
                            if (isEditingField("comment"))
                              setFocusedCell(null);
                          }}
                          onKeyDown={(e) => {
                            e.stopPropagation();
                            if (e.nativeEvent.isComposing) return;
                            if (e.key === "Enter") {
                              e.preventDefault();
                              setFocusedCell(null);
                            } else if (e.key === "Escape") {
                              e.preventDefault();
                              cancelCellEdit(c.id);
                            } else if (e.key === "Tab") {
                              e.preventDefault();
                              stepCellTab(c.id, "comment", e.shiftKey);
                            }
                          }}
                        />
                      ) : (
                        <span
                          style={{
                            display: "block",
                            width: "100%",
                            minHeight: 18,
                            color: c.comment
                              ? "var(--fs-ink)"
                              : "var(--fs-muted)",
                            opacity: c.comment ? 1 : 0.65,
                          }}
                        >
                          {c.comment || "点击添加注释…"}
                        </span>
                      )}
                    </td>

                    {/* 操作列：无 [编辑] 弹窗按钮，仅保留轻量 还原 / 标记删除 */}
                    {canMutate && (
                      <td>
                        <div style={{ display: "flex", gap: 4 }}>
                          {!c.isNew && modified && (
                            <button
                              type="button"
                              className="fs-btn-icon sm"
                              title="还原该行修改"
                              onClick={() => {
                                if (c.original) {
                                  setColDrafts((prev) =>
                                    prev.map((item, i) =>
                                      item.id === c.id
                                        ? makeColumnDraftFromExisting(
                                            c.original!,
                                            i
                                          )
                                        : item
                                    )
                                  );
                                }
                              }}
                            >
                              <RotateCcw size={11} />
                            </button>
                          )}
                          {c.isNew ? (
                            (!isNewTable || canDropThis) && (
                              <button
                                type="button"
                                className="fs-btn-icon sm"
                                title="移除新增字段草稿"
                                onClick={() =>
                                  setColDrafts((prev) =>
                                    prev.filter((item) => item.id !== c.id)
                                  )
                                }
                              >
                                <X size={11} />
                              </button>
                            )
                          ) : (
                            canDropThis &&
                            !c.markedForDrop && (
                              <button
                                type="button"
                                className="fs-btn-icon sm"
                                title="标记删除字段"
                                onClick={() =>
                                  updateThis({ markedForDrop: true })
                                }
                              >
                                <Trash2 size={11} />
                              </button>
                            )
                          )}
                        </div>
                      </td>
                    )}
                  </tr>
                );
              })}
            </tbody>
          </table>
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
          <div
            style={{
              display: "flex",
              flexDirection: "column",
              gap: 8,
              flex: 1,
              minHeight: 0,
            }}
          >
            <div style={{ display: "flex", justifyContent: "flex-end" }}>
              <button
                type="button"
                className="fs-btn compact"
                disabled={!(isNewTable ? newTableCreateDraft.ddl : ddlText)}
                onClick={async () => {
                  const text = isNewTable
                    ? newTableCreateDraft.ddl || ""
                    : ddlText;
                  if (text) {
                    await writeText(text);
                    onStatusMessage(t("common.copied"));
                  }
                }}
              >
                <Copy size={11} />
                <span>{t("复制 SQL")}</span>
              </button>
            </div>
            <SyntaxCodeEditor
              readOnly
              language="sql"
              value={
                isNewTable
                  ? newTableCreateDraft.ddl || "-- 请先填写有效表名与字段定义"
                  : ddlText || "--"
              }
              style={{ flex: 1, minHeight: 240 }}
            />
          </div>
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
