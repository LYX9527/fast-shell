import type {
  BatchCellEditItem,
  ConnectionProfile,
  CreateTableDraft,
  DbColumnInfo,
  DbDdlInfo,
  DbExportDataResult,
  DbFilterRule,
  DbImportDataResult,
  DbManageIndexOrFkRequest,
  DbObjectEntry,
  DbProcessItem,
  DbQueryResult,
  DbRunSqlFileResult,
  DbSessionSummary,
  DbSortRule,
  DbTablePage,
  DbTableStructure,
  DbTxControlResult,
  DbUserAccount,
  InsertColumnAssignment,
} from "../types";
import { callBackend, callBackendWithFallback } from "./transport";

export function createDatabaseBackendCommands() {
  return {
    // Database
    dbConnect: (profileId: string, passwordOverride?: string) =>
      callBackend<DbSessionSummary>("db_connect", {
        profileId,
        passwordOverride: passwordOverride ?? null,
      }),
    dbTestConnection: (
      profile: ConnectionProfile,
      passwordOverride?: string
    ) =>
      callBackend<string>("db_test_connection", {
        profile,
        passwordOverride: passwordOverride ?? null,
      }),
    dbDisconnect: (sessionId: number) =>
      callBackend<void>("db_disconnect", { sessionId }),
    dbToggleSqliteWritable: (sessionId: number, writable: boolean) =>
      callBackend<DbSessionSummary>("db_toggle_sqlite_writable", {
        sessionId,
        writable,
      }),
    dbSwitchDatabase: (sessionId: number, database: string) =>
      callBackend<DbSessionSummary>("db_switch_database", {
        sessionId,
        database,
      }),
    dbListDatabases: (sessionId: number) =>
      callBackend<string[]>("db_list_databases", { sessionId }),
    dbListObjects: (sessionId: number) =>
      callBackend<DbObjectEntry[]>("db_list_objects", { sessionId }),
    dbGetColumns: (sessionId: number, handle: number) =>
      callBackend<DbColumnInfo[]>("db_get_columns", { sessionId, handle }),
    dbGetDdl: (sessionId: number, handle: number) =>
      callBackend<DbDdlInfo>("db_get_ddl", { sessionId, handle }),
    dbFetchTableData: (params: {
      sessionId: number;
      handle: number;
      offset: number;
      limit: number;
      matchAny: boolean;
      filters: DbFilterRule[];
      sorts: DbSortRule[];
    }) => callBackend<DbTablePage>("db_fetch_table_data", params),
    dbExecuteSql: (sessionId: number, sql: string) =>
      callBackend<DbQueryResult>("db_execute_sql", { sessionId, sql }),
    dbExecuteSqlEx: (params: {
      sessionId: number;
      sql: string;
      maxRows: number;
      offset: number;
    }) =>
      callBackendWithFallback<DbQueryResult>(
        "db_execute_sql_ex",
        "db_execute_sql",
        params
      ),
    dbTxControl: (
      sessionId: number,
      action: "begin" | "commit" | "rollback" | "status"
    ) =>
      callBackend<DbTxControlResult>("db_tx_control", { sessionId, action }),
    dbExportData: (params: {
      sessionId: number;
      destPath: string;
      format: "csv" | "json" | "ndjson" | "sql" | "xlsx";
      tableSchema?: string | null;
      tableName?: string | null;
      sql?: string | null;
      maxRows?: number | null;
    }) =>
      callBackend<DbExportDataResult>("db_export_data", {
        sessionId: params.sessionId,
        destPath: params.destPath,
        format: params.format,
        tableSchema: params.tableSchema ?? null,
        tableName: params.tableName ?? null,
        sql: params.sql ?? null,
        maxRows: params.maxRows ?? null,
      }),
    dbRunSqlFile: (params: {
      sessionId: number;
      filePath: string;
      continueOnError: boolean;
    }) => callBackend<DbRunSqlFileResult>("db_run_sql_file", params),
    dbImportData: (params: {
      sessionId: number;
      filePath: string;
      format: "csv" | "json";
      schema: string;
      table: string;
      hasHeader: boolean;
      nullTokens: string[];
    }) => callBackend<DbImportDataResult>("db_import_data", params),
    dbGetTableStructure: (params: {
      sessionId: number;
      handle?: number | null;
      schema: string;
      table: string;
    }) =>
      callBackend<DbTableStructure>("db_get_table_structure", {
        sessionId: params.sessionId,
        handle: params.handle ?? null,
        schema: params.schema,
        table: params.table,
      }),
    dbManageIndexOrFk: (sessionId: number, req: DbManageIndexOrFkRequest) =>
      callBackend<string>("db_manage_index_or_fk", {
        sessionId,
        req: { ...req, kind: req.kind ?? req.action },
      }),
    dbListProcesses: (sessionId: number) =>
      callBackend<DbProcessItem[]>("db_list_processes", { sessionId }),
    dbKillProcess: (sessionId: number, id: string, queryOnly = true) =>
      callBackend<{ ok: boolean }>("db_kill_process", {
        sessionId,
        id,
        queryOnly,
      }),
    dbAiSchemaUniversal: (sessionId: number) =>
      callBackend<unknown>("db_ai_schema_universal", { sessionId }),
    dbAiSampleUniversal: (params: {
      sessionId: number;
      schema: string;
      table: string;
      columns: string[];
      sampleLimit: number;
    }) => callBackend<unknown>("db_ai_sample_universal", params),
    dbCancelQuery: (sessionId: number) =>
      callBackend<void>("db_cancel_query", { sessionId }),
    dbMutateCell: (params: {
      sessionId: number;
      snapshotId: number;
      rowIndex: number;
      colIndex: number;
      isNull: boolean;
      value: string;
      apply: boolean;
    }) => callBackend<[string, number]>("db_mutate_cell", params),
    dbMutateBatchEdit: (params: {
      sessionId: number;
      snapshotId: number;
      edits: BatchCellEditItem[];
      apply: boolean;
    }) => callBackend<[string, number]>("db_mutate_batch_edit", params),
    dbMutateInsert: (params: {
      sessionId: number;
      handle: number;
      cols: InsertColumnAssignment[];
      apply: boolean;
    }) => callBackend<[string, number]>("db_mutate_insert", params),
    dbMutateBatchInsert: (params: {
      sessionId: number;
      handle: number;
      rows: InsertColumnAssignment[][];
      apply: boolean;
    }) => callBackend<[string, number]>("db_mutate_batch_insert", params),
    dbMutateDelete: (params: {
      sessionId: number;
      snapshotId: number;
      rowIndices: number[];
      apply: boolean;
    }) => callBackend<[string, number]>("db_mutate_delete", params),
    dbAdminDatabase: (params: {
      sessionId: number;
      action: "create" | "alter" | "drop";
      dbName: string;
      charset: string;
      collation: string;
      owner?: string;
      newName?: string;
      apply: boolean;
    }) =>
      callBackendWithFallback<string>(
        "db_catalog_admin",
        "db_admin_database",
        params
      ),
    dbListUsers: (sessionId: number) =>
      callBackend<DbUserAccount[]>("db_list_users", { sessionId }),
    dbAdminUser: (params: {
      sessionId: number;
      action: "create" | "password" | "grant" | "revoke" | "drop";
      username: string;
      host: string;
      password: string;
      privilege: string;
      targetDb: string;
      superuser?: boolean;
      createdb?: boolean;
      createrole?: boolean;
      withGrantOption?: boolean;
      apply: boolean;
    }) =>
      params.action === "create"
        ? callBackendWithFallback<string>(
            "db_create_user",
            "db_admin_user",
            params
          )
        : callBackend<string>("db_admin_user", params),
    dbCreateTable: (
      sessionId: number,
      draft: CreateTableDraft,
      apply: boolean
    ) => callBackend<string>("db_create_table", { sessionId, draft, apply }),
    dbAdminTable: (params: {
      sessionId: number;
      action:
        | "dropTable"
        | "truncateTable"
        | "renameTable"
        | "addColumn"
        | "dropColumn";
      schema: string;
      tableName: string;
      extra: string;
      colType: string;
      nullable: boolean;
      apply: boolean;
    }) => callBackend<string>("db_admin_table", params),
  };
}
