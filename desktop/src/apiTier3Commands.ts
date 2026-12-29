import { createTier3CloudCommands } from "./apiTier3CloudCommands";
import type {
  CloudSyncStatusInfo,
  CrontabOpsResult,
  DbDumpDatabaseResult,
  DbExplainQueryResult,
  DbExtendedObjectItem,
  DbExtendedObjectKind,
  DbFullLobPayload,
  DbSchemaDiffResult,
  FileSqlQueryResult,
  FirewallMatrixResult,
  MigrationCommitResponse,
  MigrationPreviewResponse,
  NetworkDiagMode,
  NetworkDiagnosticResult,
  NetworkDiagVantage,
  SftpSliceChunk,
  SystemdOpsResult,
  TcpLatencyProbeItem,
} from "./types";

type CallBackendFn = <T>(
  cmd: string,
  args?: Record<string, unknown>
) => Promise<T>;

export function createTier3BackendCommands(callBackend: CallBackendFn) {
  // Window & Probe
  const open_detached_window = (params: { tabPayloadJson: string }) =>
    callBackend<void>("open_detached_window", params);
  const probe_tcp_latency = (params: { profileIds: string[] }) =>
    callBackend<TcpLatencyProbeItem[]>("probe_tcp_latency", params);

  // Migration & Sync
  const detect_and_preview_migration = (params: { paths: string[] }) =>
    callBackend<MigrationPreviewResponse>(
      "detect_and_preview_migration",
      params
    );
  const commit_migration_preview = (params: {
    previewToken: string;
    selectedProfileIds: string[];
    destinationGroupId?: string | null;
  }) =>
    callBackend<MigrationCommitResponse>("commit_migration_preview", {
      previewToken: params.previewToken,
      selectedProfileIds: params.selectedProfileIds,
      destinationGroupId: params.destinationGroupId ?? null,
    });
  const record_sync_tombstone = (params: { id: string; kind: string }) =>
    callBackend<void>("record_sync_tombstone", params);
  const get_sync_status = () =>
    callBackend<CloudSyncStatusInfo>("get_sync_status");

  // SSH / SFTP / Deep Ops
  const ssh_probe_cwd = (params: { sessionId: number }) =>
    callBackend<string | null>("ssh_probe_cwd", params);
  const sftp_stat_and_slice = (params: {
    sessionId: number;
    remotePath: string;
    mode?: "tail" | "range" | "head" | string;
    offset?: number;
    maxBytes?: number;
  }) =>
    callBackend<SftpSliceChunk>("sftp_stat_and_slice", {
      sessionId: params.sessionId,
      remotePath: params.remotePath,
      mode: params.mode ?? "tail",
      offset: params.offset ?? null,
      maxBytes: params.maxBytes ?? 65536,
    });
  const ssh_systemd_ops = (params: {
    sessionId: number;
    action: "list" | "start" | "stop" | "restart" | "reload" | "logs" | string;
    unit?: string | null;
  }) =>
    callBackend<SystemdOpsResult>("ssh_systemd_ops", {
      sessionId: params.sessionId,
      action: params.action,
      unit: params.unit ?? null,
    });
  const ssh_crontab_ops = (params: {
    sessionId: number;
    action: "get" | "set" | string;
    content?: string | null;
  }) =>
    callBackend<CrontabOpsResult>("ssh_crontab_ops", {
      sessionId: params.sessionId,
      action: params.action,
      content: params.content ?? null,
    });
  const ssh_firewall_matrix = (params: { sessionId: number }) =>
    callBackend<FirewallMatrixResult>("ssh_firewall_matrix", params);

  // Dual-Vantage Network & TLS Diagnostics
  const run_network_diagnostic = (params: {
    vantage: NetworkDiagVantage;
    sshSessionId?: number | null;
    mode: NetworkDiagMode;
    host: string;
    port?: number | null;
    sni?: string | null;
  }) =>
    callBackend<NetworkDiagnosticResult>("run_network_diagnostic", {
      vantage: params.vantage,
      sshSessionId: params.sshSessionId ?? null,
      mode: params.mode,
      host: params.host,
      port: params.port ?? null,
      sni: params.sni ?? null,
    });

  // Database Op 38..42 + FileSQL
  const db_fetch_full_lob = (params: {
    profileId?: string | null;
    sessionId?: number | null;
    database: string;
    schema: string;
    table: string;
    column: string;
    pkColumns: string[];
    pkValues: string[];
  }) =>
    callBackend<DbFullLobPayload>("db_fetch_full_lob", {
      profileId: params.profileId ?? null,
      sessionId: params.sessionId ?? null,
      database: params.database,
      schema: params.schema,
      table: params.table,
      column: params.column,
      pkColumns: params.pkColumns,
      pkValues: params.pkValues,
    });
  const db_list_extended_objects = (params: {
    profileId?: string | null;
    sessionId?: number | null;
    database: string;
    schema?: string | null;
    kind: DbExtendedObjectKind | string;
    refreshMatView?: string | null;
  }) =>
    callBackend<DbExtendedObjectItem[]>("db_list_extended_objects", {
      profileId: params.profileId ?? null,
      sessionId: params.sessionId ?? null,
      database: params.database,
      schema: params.schema ?? null,
      kind: params.kind,
      refreshMatView: params.refreshMatView ?? null,
    });
  const db_explain_query = (params: {
    profileId?: string | null;
    sessionId?: number | null;
    database: string;
    sql: string;
  }) =>
    callBackend<DbExplainQueryResult>("db_explain_query", {
      profileId: params.profileId ?? null,
      sessionId: params.sessionId ?? null,
      database: params.database,
      sql: params.sql,
    });
  const db_dump_database = (params: {
    profileId?: string | null;
    sessionId?: number | null;
    database: string;
    schema?: string | null;
    tables?: string[] | null;
    includeDrop: boolean;
    includeData: boolean;
    outputPath: string;
  }) =>
    callBackend<DbDumpDatabaseResult>("db_dump_database", {
      profileId: params.profileId ?? null,
      sessionId: params.sessionId ?? null,
      database: params.database,
      schema: params.schema ?? null,
      tables: params.tables ?? null,
      includeDrop: params.includeDrop,
      includeData: params.includeData,
      outputPath: params.outputPath,
    });
  const db_diff_schemas = (params: {
    sourceProfileId: string;
    sourceDatabase: string;
    sourceSchema?: string | null;
    targetProfileId: string;
    targetDatabase: string;
    targetSchema?: string | null;
  }) =>
    callBackend<DbSchemaDiffResult>("db_diff_schemas", {
      sourceProfileId: params.sourceProfileId,
      sourceDatabase: params.sourceDatabase,
      sourceSchema: params.sourceSchema ?? null,
      targetProfileId: params.targetProfileId,
      targetDatabase: params.targetDatabase,
      targetSchema: params.targetSchema ?? null,
    });
  const db_has_active_transaction = (params: {
    profileId?: string | null;
    sessionId?: number | string | null;
  }) =>
    callBackend<boolean>("db_has_active_transaction", {
      profileId: params.profileId ?? null,
      sessionId: params.sessionId ?? null,
    });
  const filesql_query = (params: {
    filePaths: string[];
    sql: string;
    limit?: number | null;
  }) =>
    callBackend<FileSqlQueryResult>("filesql_query", {
      filePaths: params.filePaths,
      sql: params.sql,
      limit: params.limit ?? 500,
    });
  const filesql_export_sftp_and_open = (params: {
    sshSessionId: number;
    remotePath: string;
  }) => callBackend<string>("filesql_export_sftp_and_open", params);

  // Kafka & MongoDB
  const kafka_search_records = <T = unknown>(params: {
    profileId: string;
    params: Record<string, unknown>;
  }) => callBackend<T>("kafka_search_records", params);
  const kafka_replay_record = <T = unknown>(params: {
    profileId: string;
    params: Record<string, unknown>;
  }) => callBackend<T>("kafka_replay_record", params);
  const kafka_decode_payload = (params: {
    profileId: string;
    params: Record<string, unknown>;
  }) => callBackend<string>("kafka_decode_payload", params);
  const mongo_execute = <T = unknown>(params: {
    profileId: string;
    op: string;
    params?: Record<string, unknown>;
  }) =>
    callBackend<T>("mongo_execute", {
      profileId: params.profileId,
      op: params.op,
      params: params.params ?? {},
    });

  // VectorDB Embedding Vault
  const save_embedding_api_key = (params: { apiKey: string }) =>
    callBackend<void>("save_embedding_api_key", params);
  const has_embedding_api_key = () =>
    callBackend<boolean>("has_embedding_api_key");

  return {
    open_detached_window,
    openDetachedWindow: open_detached_window,
    probe_tcp_latency,
    probeTcpLatency: probe_tcp_latency,
    detect_and_preview_migration,
    detectAndPreviewMigration: detect_and_preview_migration,
    commit_migration_preview,
    commitMigrationPreview: commit_migration_preview,
    record_sync_tombstone,
    recordSyncTombstone: record_sync_tombstone,
    get_sync_status,
    getSyncStatus: get_sync_status,
    ssh_probe_cwd,
    sshProbeCwd: ssh_probe_cwd,
    sftp_stat_and_slice,
    sftpStatAndSlice: sftp_stat_and_slice,
    ssh_systemd_ops,
    sshSystemdOps: ssh_systemd_ops,
    ssh_crontab_ops,
    sshCrontabOps: ssh_crontab_ops,
    ssh_firewall_matrix,
    sshFirewallMatrix: ssh_firewall_matrix,
    run_network_diagnostic,
    runNetworkDiagnostic: run_network_diagnostic,
    db_fetch_full_lob,
    dbFetchFullLob: db_fetch_full_lob,
    db_list_extended_objects,
    dbListExtendedObjects: db_list_extended_objects,
    db_explain_query,
    dbExplainQuery: db_explain_query,
    db_dump_database,
    dbDumpDatabase: db_dump_database,
    db_diff_schemas,
    dbDiffSchemas: db_diff_schemas,
    db_has_active_transaction,
    dbHasActiveTransaction: db_has_active_transaction,
    filesql_query,
    filesqlQuery: filesql_query,
    filesql_export_sftp_and_open,
    filesqlExportSftpAndOpen: filesql_export_sftp_and_open,
    kafka_search_records,
    kafkaSearchRecords: kafka_search_records,
    kafka_replay_record,
    kafkaReplayRecord: kafka_replay_record,
    kafka_decode_payload,
    kafkaDecodePayload: kafka_decode_payload,
    mongo_execute,
    mongoExecute: mongo_execute,
    save_embedding_api_key,
    saveEmbeddingApiKey: save_embedding_api_key,
    has_embedding_api_key,
    hasEmbeddingApiKey: has_embedding_api_key,
    ...createTier3CloudCommands(callBackend),
  };
}
