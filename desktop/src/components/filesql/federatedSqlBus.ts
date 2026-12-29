import { invoke } from "@tauri-apps/api/core";
import type {
  DbCell,
  FileSqlQueryResult,
  FileSqlTableMeta,
} from "../../types";

export const DEFAULT_FEDERATED_SESSION_ID = "federated-main";
export const FEDERATED_SQL_UPDATED_EVENT = "fastshell:federated-sql-updated";

export type FederatedOpPayload =
  | {
      op: "mountFile";
      sessionId?: string;
      path: string;
      preferredAlias?: string | null;
      sourceKind?: string | null;
      displaySource?: string | null;
      sheetName?: string | null;
      ownedTempFile?: boolean;
    }
  | {
      op: "mountS3Object";
      sessionId?: string;
      profileId: string;
      bucket: string;
      key: string;
      preferredAlias?: string | null;
    }
  | {
      op: "mountApiJson";
      sessionId?: string;
      name: string;
      jsonBody: string;
      displaySource?: string | null;
    }
  | {
      op: "mountDbResult";
      sessionId?: string;
      name: string;
      columns: Array<{ name: string; dataType?: string | null }>;
      rows: unknown[][];
      displaySource?: string | null;
    }
  | { op: "unmount"; sessionId?: string; alias: string }
  | { op: "clear"; sessionId?: string }
  | { op: "closeSession"; sessionId?: string }
  | { op: "listTables"; sessionId?: string }
  | { op: "listExcelSheets"; path: string }
  | {
      op: "query";
      sessionId?: string;
      sql: string;
      maxRows?: number;
      syncFiles?: string[] | null;
    };

export async function callFederatedSqlOp<T>(req: FederatedOpPayload): Promise<T> {
  return invoke<T>("filesql_federated_op", { req });
}

export function isS3KeyFederatedQueryable(key: string): boolean {
  const lower = key.trim().toLowerCase();
  return [
    ".parquet",
    ".pq",
    ".csv",
    ".tsv",
    ".tab",
    ".json",
    ".jsonl",
    ".ndjson",
    ".xlsx",
    ".xls",
    ".xlsm",
    ".xlsb",
    ".ods",
  ].some((ext) => lower.endsWith(ext));
}

export function openAndNotifyFederatedSqlTab(mounted?: FileSqlTableMeta): void {
  window.dispatchEvent(
    new CustomEvent("fastshell:open-filesql-sftp", {
      detail: { filePaths: [], reuseExisting: true },
    })
  );
  if (mounted) {
    setTimeout(() => {
      window.dispatchEvent(
        new CustomEvent(FEDERATED_SQL_UPDATED_EVENT, { detail: mounted })
      );
    }, 30);
  }
}

export async function mountS3ObjectToFederatedSql(params: {
  profileId: string;
  bucket: string;
  key: string;
  sessionId?: string;
  onToast?: (msg: string) => void;
}): Promise<FileSqlTableMeta> {
  const meta = await callFederatedSqlOp<FileSqlTableMeta>({
    op: "mountS3Object",
    sessionId: params.sessionId || DEFAULT_FEDERATED_SESSION_ID,
    profileId: params.profileId,
    bucket: params.bucket,
    key: params.key,
  });
  openAndNotifyFederatedSqlTab(meta);
  params.onToast?.(
    `DuckDB: s3://${params.bucket}/${params.key} → ${meta.alias} (${meta.rowCountHint ?? 0} rows)`
  );
  return meta;
}

export async function mountApiResponseToFederatedSql(params: {
  name?: string;
  jsonBody: string;
  displaySource?: string;
  sessionId?: string;
  onToast?: (msg: string) => void;
}): Promise<FileSqlTableMeta> {
  const meta = await callFederatedSqlOp<FileSqlTableMeta>({
    op: "mountApiJson",
    sessionId: params.sessionId || DEFAULT_FEDERATED_SESSION_ID,
    name: params.name?.trim() || "response",
    jsonBody: params.jsonBody,
    displaySource: params.displaySource || "API Workbench Response",
  });
  openAndNotifyFederatedSqlTab(meta);
  params.onToast?.(
    `DuckDB: API JSON → ${meta.alias} (${meta.rowCountHint ?? 0} rows)`
  );
  return meta;
}

export async function mountDbCellsToFederatedSql(params: {
  name: string;
  columns: string[];
  rows: DbCell[][];
  declaredTypes?: Record<string, string>;
  displaySource?: string;
  sessionId?: string;
  onToast?: (msg: string) => void;
}): Promise<FileSqlTableMeta> {
  const colDefs = params.columns.map((colName, idx) => {
    const explicit = params.declaredTypes?.[colName];
    if (explicit) return { name: colName, dataType: explicit };
    let sawVal = false;
    let allNum = true;
    for (const r of params.rows) {
      const c = r[idx];
      if (!c || c.kind === 2) continue;
      sawVal = true;
      if (c.kind !== 1) {
        allNum = false;
        break;
      }
    }
    return {
      name: colName,
      dataType: sawVal && allNum ? "NUMERIC" : null,
    };
  });

  const wireRows: unknown[][] = params.rows.map((r) =>
    params.columns.map((_, idx) => {
      const cell = r[idx];
      if (!cell || cell.kind === 2) return null;
      if (cell.kind === 1) {
        const parsed = Number(cell.value);
        if (
          Number.isFinite(parsed) &&
          (cell.value.includes(".") || Number.isSafeInteger(parsed))
        ) {
          return parsed;
        }
        return cell.value;
      }
      return cell.value;
    })
  );

  const meta = await callFederatedSqlOp<FileSqlTableMeta>({
    op: "mountDbResult",
    sessionId: params.sessionId || DEFAULT_FEDERATED_SESSION_ID,
    name: params.name || "query_result",
    columns: colDefs,
    rows: wireRows,
    displaySource: params.displaySource || `DB · ${params.name}`,
  });
  openAndNotifyFederatedSqlTab(meta);
  params.onToast?.(
    `DuckDB: DB Result → ${meta.alias} (${meta.rowCountHint ?? 0} rows)`
  );
  return meta;
}

export async function mountMongoDocsToFederatedSql(params: {
  collectionName: string;
  databaseName: string;
  docsJson: string;
  sessionId?: string;
  onToast?: (msg: string) => void;
}): Promise<FileSqlTableMeta> {
  const parsed = JSON.parse(params.docsJson);
  const arr: Array<Record<string, unknown>> = Array.isArray(parsed)
    ? (parsed as Array<Record<string, unknown>>)
    : [parsed as Record<string, unknown>];
  const keyOrder: string[] = [];
  const seen = new Set<string>();
  for (const doc of arr) {
    if (doc && typeof doc === "object") {
      for (const k of Object.keys(doc)) {
        if (!seen.has(k)) {
          seen.add(k);
          keyOrder.push(k);
        }
      }
    }
  }
  const cols = (keyOrder.length > 0 ? keyOrder : ["value"]).map((name) => ({
    name,
    dataType: null,
  }));
  const rows: unknown[][] = arr.map((doc) =>
    cols.map(({ name }) => {
      const val = doc?.[name];
      if (val === undefined || val === null) return null;
      if (
        typeof val === "number" ||
        typeof val === "boolean" ||
        typeof val === "string"
      ) {
        return val;
      }
      return JSON.stringify(val);
    })
  );
  const meta = await callFederatedSqlOp<FileSqlTableMeta>({
    op: "mountDbResult",
    sessionId: params.sessionId || DEFAULT_FEDERATED_SESSION_ID,
    name: params.collectionName || "mongo_docs",
    columns: cols,
    rows,
    displaySource: `MongoDB · ${params.databaseName}.${params.collectionName}`,
  });
  openAndNotifyFederatedSqlTab(meta);
  params.onToast?.(
    `DuckDB: MongoDB → ${meta.alias} (${meta.rowCountHint ?? 0} rows)`
  );
  return meta;
}

export async function queryFederatedDuckSession(params: {
  sql: string;
  maxRows?: number;
  sessionId?: string;
}): Promise<FileSqlQueryResult> {
  return callFederatedSqlOp<FileSqlQueryResult>({
    op: "query",
    sessionId: params.sessionId || DEFAULT_FEDERATED_SESSION_ID,
    sql: params.sql,
    maxRows: params.maxRows ?? 5000,
  });
}
