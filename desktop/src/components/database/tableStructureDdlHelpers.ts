import type {
  CreateTableDraft,
  DbObjectEntry,
  DbStructureColumnInfo,
  DbTableStructure,
} from "../../types";
import { qualifiedRelation, quoteIdent, quoteLiteral } from "./dbUtils";
import type { InlineIndexDraftItem } from "./TableIndexesAndForeignKeysTabs";

export type ColumnCellField =
  | "name"
  | "dataType"
  | "nullable"
  | "defaultValue"
  | "comment";

export const COLUMN_FIELD_ORDER: ColumnCellField[] = [
  "name",
  "dataType",
  "nullable",
  "defaultValue",
  "comment",
];

export interface InlineColumnDraftItem {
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

export interface ExistingTableStagedPlan {
  changeCount: number;
  colSqlList: string[];
  dropIndexes: InlineIndexDraftItem[];
  createIndexes: InlineIndexDraftItem[];
  previewLines: string[];
  hasInvalid: boolean;
}

export function makeColumnDraftFromExisting(
  col: DbStructureColumnInfo,
  idx: number
): InlineColumnDraftItem {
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

export function isColumnFieldModified(
  item: InlineColumnDraftItem,
  field: ColumnCellField
): boolean {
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

export function isColumnDraftModified(item: InlineColumnDraftItem): boolean {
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

export function isUntouchedNewColumn(item: InlineColumnDraftItem): boolean {
  return (
    item.isNew &&
    !item.name.trim() &&
    !item.defaultValue.trim() &&
    !item.comment.trim() &&
    !item.primaryKey &&
    !item.autoIncrement
  );
}

export function buildAlterColumnSqlList(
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
      if (newCmt) {
        out.push(`COMMENT ON COLUMN ${rel}.${qNew} IS ${quoteLiteral(newCmt)}`);
      }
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
    return renamed
      ? [`ALTER TABLE ${rel} RENAME COLUMN ${qOld} TO ${qNew}`]
      : [];
  }

  if (["mysql", "mariadb"].includes(engine)) {
    if (
      !renamed &&
      !typeChanged &&
      !nullChanged &&
      !autoChanged &&
      !defChanged &&
      !cmtChanged
    ) {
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
    if (renamed) {
      out.push(`ALTER TABLE ${rel} RENAME COLUMN ${qOld} TO ${qNew}`);
    }
    if (typeChanged) {
      out.push(`ALTER TABLE ${rel} ALTER COLUMN ${qNew} TYPE ${newType}`);
    }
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
      const path = schema
        ? `${schema}.${table}.${orig.name}`
        : `${table}.${orig.name}`;
      out.push(
        `EXEC sp_rename ${quoteLiteral(path)}, ${quoteLiteral(
          newName
        )}, 'COLUMN'`
      );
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

export function computeExistingTableStagedPlan(params: {
  isNewTable: boolean;
  targetObject?: DbObjectEntry;
  database: string;
  structure: DbTableStructure | null;
  engine: string;
  colDrafts: InlineColumnDraftItem[];
  indexDrafts: InlineIndexDraftItem[];
}): ExistingTableStagedPlan {
  const {
    isNewTable,
    targetObject,
    database,
    structure,
    engine,
    colDrafts,
    indexDrafts,
  } = params;
  if (isNewTable || !targetObject) {
    return {
      changeCount: 0,
      colSqlList: [],
      dropIndexes: [],
      createIndexes: [],
      previewLines: [],
      hasInvalid: false,
    };
  }
  const sch = structure?.schema ?? targetObject.schema ?? "";
  const tbl = structure?.table ?? targetObject.name;
  const rel = qualifiedRelation(database, sch, tbl, engine);

  let changeCount = 0;
  let hasInvalid = false;
  const colSqlList: string[] = [];
  const previewLines: string[] = [];

  const dropIndexes = indexDrafts.filter(
    (ix) => !ix.isNew && ix.markedForDrop && !ix.primary
  );
  for (const ix of dropIndexes) {
    changeCount++;
    previewLines.push(
      `DROP INDEX ${quoteIdent(ix.name, engine)} /* ON ${rel} */`
    );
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
      const stmts = buildAlterColumnSqlList(engine, database, sch, tbl, col);
      if (stmts.length === 0) hasInvalid = true;
      else {
        colSqlList.push(...stmts);
        previewLines.push(...stmts);
      }
    } else if (col.isNew && !isUntouchedNewColumn(col)) {
      changeCount++;
      const stmts = buildAlterColumnSqlList(engine, database, sch, tbl, col);
      if (stmts.length === 0) hasInvalid = true;
      else {
        colSqlList.push(...stmts);
        previewLines.push(...stmts);
      }
    }
  }

  const createIndexes = indexDrafts.filter(
    (ix) =>
      ix.isNew &&
      !ix.markedForDrop &&
      (ix.name.trim() || ix.columns.length > 0)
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
}

export function computeNewTableCreateDraft(params: {
  isNewTable: boolean;
  newTableName: string;
  newTableSchema: string;
  newTableComment: string;
  colDrafts: InlineColumnDraftItem[];
  indexDrafts: InlineIndexDraftItem[];
  database: string;
  engine: string;
}): { draft: CreateTableDraft | null; ddl: string | null } {
  const {
    isNewTable,
    newTableName,
    newTableSchema,
    newTableComment,
    colDrafts,
    indexDrafts,
    database,
    engine,
  } = params;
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
      .filter(
        (ix) => !ix.markedForDrop && ix.name.trim() && ix.columns.length > 0
      )
      .map((ix) => ({
        name: ix.name.trim(),
        columns: ix.columns,
        unique: ix.unique,
      })),
  };

  const qual = qualifiedRelation(database, draft.schema, tbl, engine);
  const pkCols = draft.columns.filter((c) => c.primaryKey);
  const lines = draft.columns.map((c) => {
    const parts = [quoteIdent(c.name, engine), c.dataType];
    if (!c.nullable && engine !== "clickhouse") parts.push("NOT NULL");
    if (c.defaultExpr && !c.autoIncrement) parts.push(`DEFAULT ${c.defaultExpr}`);
    if (c.autoIncrement && ["mysql", "mariadb"].includes(engine)) {
      parts.push("AUTO_INCREMENT");
    }
    if (c.comment && ["mysql", "mariadb", "clickhouse"].includes(engine)) {
      parts.push(`COMMENT ${quoteLiteral(c.comment)}`);
    }
    return `  ${parts.join(" ")}`;
  });
  if (pkCols.length > 0 && engine !== "clickhouse") {
    lines.push(
      `  PRIMARY KEY (${pkCols.map((c) => quoteIdent(c.name, engine)).join(", ")})`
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
}
