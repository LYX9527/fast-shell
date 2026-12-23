import type {
  BatchCellEditItem,
  ConnectionProfile,
  CreateTableDraft,
  DbObjectEntry,
  DbSessionSummary,
  DbTablePage,
  InsertColumnAssignment,
  PluginStatusItem,
} from "../../types";

export interface DatabaseSubDoc {
  id: string;
  kind: "table" | "query" | "users";
  title: string;
  object?: DbObjectEntry;
}

export interface CellSelectionBox {
  r1: number;
  c1: number;
  r2: number;
  c2: number;
}

export interface NormalizedSelectionBox {
  minR: number;
  maxR: number;
  minC: number;
  maxC: number;
}

export type InlineRowDraftState =
  | {
      kind: "insert";
      fields: Record<
        number,
        { mode: "default" | "value" | "null"; val: string }
      >;
      previewSql: string | null;
    }
  | {
      kind: "delete";
      rowIndices: number[];
      previewSql: string | null;
    };

export interface DbAdminModalState {
  action: "create" | "alter" | "drop";
  dbName: string;
  newName: string;
  charset: string;
  collation: string;
  owner: string;
  confirmInput: string;
  error?: string | null;
}

export type TableMaintAction =
  | "addColumn"
  | "renameColumn"
  | "dropColumn"
  | "renameTable"
  | "commentTable"
  | "duplicateTable"
  | "truncateTable"
  | "dropTable";

export interface TableMaintModalState {
  action: TableMaintAction;
  schema: string;
  tableName: string;
  isView?: boolean;
  oldColName?: string;
  inputName: string;
  colType: string;
  nullable: boolean;
  defaultExpr: string;
  comment: string;
  copyWithData: boolean;
  error?: string | null;
}

export type DbUserModalState =
  | {
      kind: "create";
      username: string;
      host: string;
      password: string;
      confirmPassword: string;
      grantPreset: "none" | "readOnly" | "readWrite" | "fullAdmin";
      targetDb: string;
      withGrantOption: boolean;
      pgSuperuser: boolean;
      pgCreateDb: boolean;
      pgCreateRole: boolean;
      error?: string | null;
    }
  | {
      kind: "password";
      username: string;
      host: string;
      password: string;
      confirmPassword: string;
      error?: string | null;
    }
  | {
      kind: "grant";
      username: string;
      host: string;
      isRevoke: boolean;
      targetDb: string;
      allPrivileges: boolean;
      selectedPrivileges: string[];
      error?: string | null;
    }
  | {
      kind: "drop";
      username: string;
      host: string;
      error?: string | null;
    };

export type DbExternalActionKind =
  | "newDb"
  | "editDb"
  | "dropDb"
  | "users"
  | "newTable"
  | "addColumn"
  | "renameColumn"
  | "dropColumn"
  | "renameTable"
  | "commentTable"
  | "duplicateTable"
  | "dropTable"
  | "truncateTable"
  | "filterValue";

export interface DatabasePaneProps {
  profile: ConnectionProfile;
  plugins: PluginStatusItem[];
  externalSwitchDatabase?: { database: string; nonce: number } | null;
  externalOpenObject?: {
    database?: string;
    object: DbObjectEntry;
    nonce: number;
  } | null;
  externalAction?: {
    kind: DbExternalActionKind;
    payload?: string;
    nonce: number;
  } | null;
  onPluginsChanged?: (next: PluginStatusItem[]) => void;
  onSessionChanged: (
    session: DbSessionSummary | null,
    databases: string[],
    objects: DbObjectEntry[],
    activeDb?: string
  ) => void;
  onSelectObjectForInspector: (
    sessionId: number | null,
    obj: DbObjectEntry | null
  ) => void;
  onOpenPluginCenter: () => void;
  onStatusMessage: (msg: string) => void;
}

export const MYSQL_CHARSETS: { charset: string; collations: string[] }[] = [
  {
    charset: "utf8mb4",
    collations: [
      "utf8mb4_0900_ai_ci",
      "utf8mb4_general_ci",
      "utf8mb4_unicode_ci",
      "utf8mb4_bin",
    ],
  },
  {
    charset: "utf8mb3",
    collations: ["utf8mb3_general_ci", "utf8mb3_unicode_ci", "utf8mb3_bin"],
  },
  { charset: "gb18030", collations: ["gb18030_chinese_ci", "gb18030_bin"] },
  { charset: "gbk", collations: ["gbk_chinese_ci", "gbk_bin"] },
  { charset: "latin1", collations: ["latin1_swedish_ci", "latin1_bin"] },
];

export const MYSQL_PRIVILEGE_ITEMS = [
  "SELECT",
  "INSERT",
  "UPDATE",
  "DELETE",
  "CREATE",
  "ALTER",
  "DROP",
  "INDEX",
  "REFERENCES",
  "CREATE VIEW",
  "SHOW VIEW",
  "EXECUTE",
];

export function commonTypesForEngine(engine: string): string[] {
  switch (engine) {
    case "postgres":
    case "kingbase":
      return [
        "bigserial",
        "bigint",
        "integer",
        "varchar(64)",
        "varchar(255)",
        "text",
        "numeric(10,2)",
        "boolean",
        "timestamptz",
        "timestamp",
        "date",
        "jsonb",
        "uuid",
      ];
    case "sqlite":
      return ["INTEGER", "TEXT", "REAL", "NUMERIC", "BLOB"];
    case "sqlserver":
      return [
        "bigint",
        "int",
        "nvarchar(64)",
        "nvarchar(255)",
        "nvarchar(max)",
        "decimal(10,2)",
        "bit",
        "datetime2",
        "date",
      ];
    case "oracle":
    case "dm":
      return [
        "NUMBER(19)",
        "NUMBER(10)",
        "NUMBER(10,2)",
        "VARCHAR2(64)",
        "VARCHAR2(255)",
        "CLOB",
        "TIMESTAMP",
        "DATE",
      ];
    case "clickhouse":
      return [
        "UInt64",
        "Int64",
        "Int32",
        "String",
        "Float64",
        "Decimal(10,2)",
        "DateTime",
        "Date",
        "UUID",
      ];
    default:
      return [
        "bigint",
        "int",
        "varchar(64)",
        "varchar(255)",
        "decimal(10,2)",
        "tinyint(1)",
        "datetime",
        "timestamp",
        "date",
        "text",
        "json",
      ];
  }
}

export function quoteIdent(name: string, engine: string): string {
  if (["mysql", "mariadb", "clickhouse"].includes(engine)) {
    return `\`${name.replace(/`/g, "``")}\``;
  }
  if (engine === "sqlserver") {
    return `[${name.replace(/]/g, "]]")}]`;
  }
  return `"${name.replace(/"/g, '""')}"`;
}

export function quoteLiteral(text: string): string {
  return `'${text.replace(/'/g, "''")}'`;
}

export function qualifiedRelation(
  database: string,
  schema: string,
  name: string,
  engine: string
): string {
  if (engine === "sqlite") return `"main".${quoteIdent(name, engine)}`;
  if (["mysql", "mariadb", "clickhouse"].includes(engine)) {
    return database
      ? `${quoteIdent(database, engine)}.${quoteIdent(name, engine)}`
      : quoteIdent(name, engine);
  }
  const sch =
    schema ||
    (engine === "sqlserver"
      ? "dbo"
      : engine === "postgres" || engine === "kingbase"
      ? "public"
      : database);
  return sch
    ? `${quoteIdent(sch, engine)}.${quoteIdent(name, engine)}`
    : quoteIdent(name, engine);
}

/** RFC-4180 compliant TSV / Tab-delimited clipboard parser supporting quoted multiline cells. */
export function parseClipboardTsv(raw: string): string[][] {
  const text = raw.replace(/\r\n/g, "\n").replace(/\r/g, "\n");
  const rows: string[][] = [];
  let row: string[] = [];
  let cell = "";
  let inQuotes = false;
  for (let i = 0; i < text.length; i++) {
    const ch = text[i];
    if (inQuotes) {
      if (ch === '"') {
        if (text[i + 1] === '"') {
          cell += '"';
          i++;
        } else {
          inQuotes = false;
        }
      } else {
        cell += ch;
      }
    } else if (ch === '"' && cell.length === 0) {
      inQuotes = true;
    } else if (ch === "\t") {
      row.push(cell);
      cell = "";
    } else if (ch === "\n") {
      row.push(cell);
      cell = "";
      if (row.length > 1 || row[0] !== "" || i < text.length - 1) {
        rows.push(row);
      }
      row = [];
    } else {
      cell += ch;
    }
  }
  if (cell.length > 0 || row.length > 0) {
    row.push(cell);
    rows.push(row);
  }
  return rows;
}

export function formatTsvCell(val: string): string {
  if (/[\t\n\r"]/.test(val)) {
    return `"${val.replace(/"/g, '""')}"`;
  }
  return val;
}

export function buildInitialTableDraft(profileEngine?: string): CreateTableDraft {
  return {
    schema:
      profileEngine === "postgres" || profileEngine === "kingbase"
        ? "public"
        : profileEngine === "sqlserver"
        ? "dbo"
        : "",
    tableName: "",
    comment: "",
    columns: [
      {
        name: "id",
        dataType:
          profileEngine === "postgres" || profileEngine === "kingbase"
            ? "bigserial"
            : profileEngine === "sqlite"
            ? "INTEGER"
            : "bigint",
        nullable: false,
        primaryKey: true,
        autoIncrement:
          profileEngine !== "postgres" &&
          profileEngine !== "kingbase" &&
          profileEngine !== "clickhouse",
        defaultExpr: "",
        comment: "ID",
      },
      {
        name: "name",
        dataType:
          profileEngine === "sqlite"
            ? "TEXT"
            : profileEngine === "clickhouse"
            ? "String"
            : "varchar(128)",
        nullable: false,
        primaryKey: false,
        autoIncrement: false,
        defaultExpr: "",
        comment: "",
      },
    ],
    indexes: [],
  };
}

export function buildOpenSheetTableDraft(engine: string): CreateTableDraft {
  return {
    schema:
      engine === "postgres" || engine === "kingbase"
        ? "public"
        : engine === "sqlserver"
        ? "dbo"
        : "",
    tableName: "",
    comment: "",
    columns: [
      {
        name: "id",
        dataType:
          engine === "postgres" || engine === "kingbase"
            ? "bigserial"
            : engine === "sqlite"
            ? "INTEGER"
            : engine === "oracle" || engine === "dm"
            ? "NUMBER(19)"
            : engine === "clickhouse"
            ? "UInt64"
            : "bigint",
        nullable: false,
        primaryKey: true,
        autoIncrement:
          engine !== "postgres" &&
          engine !== "kingbase" &&
          engine !== "clickhouse",
        defaultExpr: "",
        comment: "ID",
      },
      {
        name: "name",
        dataType:
          engine === "sqlite"
            ? "TEXT"
            : engine === "clickhouse"
            ? "String"
            : engine === "oracle" || engine === "dm"
            ? "VARCHAR2(128)"
            : engine === "sqlserver"
            ? "nvarchar(128)"
            : "varchar(128)",
        nullable: false,
        primaryKey: false,
        autoIncrement: false,
        defaultExpr: "",
        comment: "",
      },
    ],
    indexes: [],
  };
}

export interface PasteAnalysisResult {
  matrix: string[][];
  dataRows: string[][];
  mapping: { srcIdx: number; dstCol: number }[];
  insertBatch: InsertColumnAssignment[][];
  overwriteEdits: BatchCellEditItem[];
}

export function analyzeClipboardPaste(
  pasteRawText: string,
  pasteMode: "insertRows" | "overwriteSelection",
  pasteHasHeader: boolean,
  pasteTreatNullToken: boolean,
  pasteOmitAutoPk: boolean,
  tablePage: DbTablePage | null,
  normalizedBox: NormalizedSelectionBox | null
): PasteAnalysisResult {
  if (!pasteRawText.trim() || !tablePage) {
    return {
      matrix: [],
      dataRows: [],
      mapping: [],
      insertBatch: [],
      overwriteEdits: [],
    };
  }
  const matrix = parseClipboardTsv(pasteRawText);
  if (matrix.length === 0) {
    return {
      matrix,
      dataRows: [],
      mapping: [],
      insertBatch: [],
      overwriteEdits: [],
    };
  }

  const targetCols = tablePage.columns;
  const useHeader = pasteHasHeader && matrix.length > 1;
  const dataRows = useHeader ? matrix.slice(1) : matrix;
  const width = Math.max(0, ...dataRows.map((r) => r.length));

  const isAutoCol = (colIdx: number) => {
    const flags = tablePage.insertColumnFlags[colIdx] ?? 7;
    return (flags & 1) === 0 && (flags & 4) !== 0;
  };

  const mapping: { srcIdx: number; dstCol: number }[] = [];
  if (pasteMode === "overwriteSelection" && normalizedBox) {
    for (let off = 0; off < width; off++) {
      const dst = normalizedBox.minC + off;
      if (dst < targetCols.length) mapping.push({ srcIdx: off, dstCol: dst });
    }
  } else if (useHeader) {
    const used = new Set<number>();
    matrix[0].forEach((hdr, srcIdx) => {
      const clean = hdr.trim().toLowerCase();
      if (!clean) return;
      const dst = targetCols.findIndex((c) => c.toLowerCase() === clean);
      if (dst >= 0 && !used.has(dst)) {
        used.add(dst);
        if (pasteOmitAutoPk && isAutoCol(dst)) return;
        mapping.push({ srcIdx, dstCol: dst });
      }
    });
  }

  if (mapping.length === 0 && width > 0) {
    const startCol =
      normalizedBox && normalizedBox.minC + width <= targetCols.length
        ? normalizedBox.minC
        : 0;
    for (let off = 0; off < width; off++) {
      const dst = startCol + off;
      if (dst >= targetCols.length) break;
      if (pasteMode === "insertRows" && pasteOmitAutoPk && isAutoCol(dst)) {
        continue;
      }
      mapping.push({ srcIdx: off, dstCol: dst });
    }
  }

  const normalizeVal = (raw: string, dstCol: number) => {
    const flags = tablePage.insertColumnFlags[dstCol] ?? 7;
    const canNull = (flags & 2) !== 0;
    const tokenNull =
      pasteTreatNullToken && (raw === "NULL" || raw === "\\N");
    const emptyNull = raw === "" && canNull;
    const isNull = tokenNull || emptyNull;
    return { isNull, value: isNull ? "" : raw };
  };

  const insertBatch: InsertColumnAssignment[][] = dataRows.map((row) =>
    mapping.map((m) => {
      const raw = row[m.srcIdx] ?? "";
      const norm = normalizeVal(raw, m.dstCol);
      return {
        colIndex: m.dstCol,
        isNull: norm.isNull,
        value: norm.value,
      };
    })
  );

  const overwriteEdits: BatchCellEditItem[] = [];
  if (pasteMode === "overwriteSelection" && normalizedBox) {
    dataRows.forEach((row, rOff) => {
      const dstRow = normalizedBox.minR + rOff;
      if (dstRow >= tablePage.rows.length) return;
      mapping.forEach((m) => {
        const raw = row[m.srcIdx] ?? "";
        const norm = normalizeVal(raw, m.dstCol);
        overwriteEdits.push({
          rowIndex: dstRow,
          colIndex: m.dstCol,
          isNull: norm.isNull,
          value: norm.value,
        });
      });
    });
  }

  return { matrix, dataRows, mapping, insertBatch, overwriteEdits };
}
