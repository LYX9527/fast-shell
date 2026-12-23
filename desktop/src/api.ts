import { invoke } from "@tauri-apps/api/core";
import { listen, type UnlistenFn } from "@tauri-apps/api/event";
import { getCurrentWindow } from "@tauri-apps/api/window";
import type {
  WorkbenchBootstrap,
  ConnectionProfile,
  ConnectionGroup,
  SavedWorkspaceLayout,
  WorkbenchSettings,
  CommandSnippet,
  ApiSavedRequest,
  ApiLibraryState,
  PluginStatusItem,
  TerminalEventPayload,
  ForwardRuleInfo,
  SftpEntry,
  SftpDirListing,
  RemoteTextSnapshot,
  ServerMetricsSnapshot,
  DockerContainerPage,
  AgentExecOutput,
  SystemEnvironmentInfo,
  DiagnosticsStatusInfo,
  DiagnosticsEntry,
  TerminalAuditRecord,
  SoftwareUpdateStatus,
  ApiStreamEventPayload,
  RemoteDesktopEventPayload,
  DbSessionSummary,
  DbObjectEntry,
  DbColumnInfo,
  DbDdlInfo,
  DbTablePage,
  DbFilterRule,
  DbSortRule,
  DbQueryResult,
  BatchCellEditItem,
  InsertColumnAssignment,
  CreateTableDraft,
  DbUserAccount,
} from "./types";

export function isTauriRuntime(): boolean {
  return typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;
}

export async function callBackend<T>(cmd: string, args?: Record<string, unknown>): Promise<T> {
  if (!isTauriRuntime()) {
    throw new Error(`Tauri runtime required for ${cmd}`);
  }
  return invoke<T>(cmd, args);
}

export async function onBackendEvent<T>(
  eventName: string,
  handler: (payload: T) => void
): Promise<UnlistenFn> {
  if (!isTauriRuntime()) {
    return () => {};
  }
  return listen<T>(eventName, (ev) => handler(ev.payload));
}

export function utf8ToBase64(str: string): string {
  const bytes = new TextEncoder().encode(str);
  let binary = "";
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i]);
  }
  return btoa(binary);
}

export function base64ToUint8Array(b64: string): Uint8Array {
  const binary = atob(b64);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    out[i] = binary.charCodeAt(i);
  }
  return out;
}

export const Backend = {
  bootstrap: () => callBackend<WorkbenchBootstrap>("workbench_bootstrap"),
  windowMinimize: () => callBackend<void>("window_minimize"),
  windowToggleMaximize: () => callBackend<boolean>("window_toggle_maximize"),
  windowIsMaximized: () => callBackend<boolean>("window_is_maximized"),
  windowStartDragging: () => callBackend<void>("window_start_dragging"),
  windowStartResizeDragging: async (
    direction: "n" | "s" | "e" | "w" | "ne" | "nw" | "se" | "sw"
  ) => {
    if (!isTauriRuntime()) return;
    const map = {
      n: "North",
      s: "South",
      e: "East",
      w: "West",
      ne: "NorthEast",
      nw: "NorthWest",
      se: "SouthEast",
      sw: "SouthWest",
    } as const;
    await getCurrentWindow().startResizeDragging(map[direction]);
  },
  windowClose: () => callBackend<void>("window_close"),
  saveProfile: (profile: ConnectionProfile, password?: string, passphrase?: string) =>
    callBackend<ConnectionProfile[]>("save_connection_profile", {
      profile,
      password: password ?? null,
      passphrase: passphrase ?? null,
    }),
  deleteProfile: (id: string) => callBackend<ConnectionProfile[]>("delete_connection_profile", { id }),
  getProfileSecret: (id: string, field: "password" | "passphrase") =>
    callBackend<string | null>("get_profile_secret", { id, field }),
  deleteProfileSecret: (id: string, field: "password" | "passphrase") =>
    callBackend<void>("delete_profile_secret", { id, field }),
  saveGroups: (groups: ConnectionGroup[]) =>
    callBackend<ConnectionGroup[]>("save_connection_groups", { groups }),
  saveWorkspaces: (workspaces: SavedWorkspaceLayout[]) =>
    callBackend<SavedWorkspaceLayout[]>("save_saved_workspaces", { workspaces }),
  saveSettings: (settings: WorkbenchSettings, aiApiKey?: string) =>
    callBackend<void>("save_workbench_settings", { settings, aiApiKey: aiApiKey ?? null }),
  saveSnippets: (snippets: CommandSnippet[]) =>
    callBackend<void>("save_command_snippets", { snippets }),
  saveApiRequests: (requests: ApiSavedRequest[]) =>
    callBackend<void>("save_api_requests", { requests }),
  saveApiLibrary: (library: ApiLibraryState) =>
    callBackend<void>("save_api_library", { library }),
  setApiSecret: (id: string, value: string) =>
    callBackend<void>("api_secret_set", { id, value }),
  getApiSecret: (id: string) =>
    callBackend<string | null>("api_secret_get", { id }),
  importConnections: (
    kind: "openssh" | "navicat" | "fastshell",
    filePath?: string,
    savePasswords = true
  ) =>
    callBackend<ConnectionProfile[]>("import_connections_file", {
      kind,
      filePath: filePath ?? null,
      savePasswords,
    }),
  previewConnections: (kind: "openssh" | "navicat" | "fastshell", filePath?: string) =>
    callBackend<{
      kind: "openssh" | "navicat" | "fastshell";
      version?: number;
      profiles: ConnectionProfile[];
      groups: ConnectionGroup[];
    }>("preview_connections_file", {
      kind,
      filePath: filePath ?? null,
    }),
  exportConnections: (filePath: string) =>
    callBackend<void>("export_connections_file", { filePath }),
  readLocalTextFile: (filePath: string) =>
    callBackend<String>("read_local_text_file", { filePath }) as Promise<string>,
  writeLocalTextFile: (filePath: string, content: string) =>
    callBackend<void>("write_local_text_file", { filePath, content }),
  writeLocalBinaryBase64: (filePath: string, dataBase64: string) =>
    callBackend<void>("write_local_binary_base64", { filePath, dataBase64 }),

  // System, Diagnostics, Command Audit & Software Updates
  getSystemEnvironmentInfo: () =>
    callBackend<SystemEnvironmentInfo>("sys_environment_info"),
  openSystemTarget: (target: string) =>
    callBackend<void>("sys_open_target", { target }),
  revealPathInExplorer: (filePath: string) =>
    callBackend<void>("sys_reveal_path", { filePath }),
  reloadSettingsFromDisk: () =>
    callBackend<WorkbenchSettings>("sys_reload_settings_disk"),
  diagStatus: () => callBackend<DiagnosticsStatusInfo>("diag_status"),
  diagRecord: (category: string, level: string, message: string) =>
    callBackend<void>("diag_record", { category, level, message }),
  diagPreview: () => callBackend<DiagnosticsEntry[]>("diag_preview"),
  diagClear: () => callBackend<DiagnosticsStatusInfo>("diag_clear"),
  auditRecord: (record: TerminalAuditRecord) =>
    callBackend<void>("audit_record", { record }),
  auditSearch: (keyword: string, decision: string, sinceEpochMs?: number | null) =>
    callBackend<TerminalAuditRecord[]>("audit_search", {
      keyword,
      decision,
      sinceEpochMs: sinceEpochMs ?? null,
    }),
  auditExport: (
    keyword: string,
    decision: string,
    filePath: string,
    sinceEpochMs?: number | null
  ) =>
    callBackend<number>("audit_export", {
      keyword,
      decision,
      sinceEpochMs: sinceEpochMs ?? null,
      filePath,
    }),
  checkSoftwareUpdates: (page = 1) =>
    callBackend<SoftwareUpdateStatus>("software_check_updates", { page }),

  // Plugins
  listPlugins: () => callBackend<PluginStatusItem[]>("plugin_list_statuses"),
  importPluginOffline: (path: string, expectedId?: string) =>
    callBackend<PluginStatusItem>("plugin_import_offline", {
      path,
      expectedId: expectedId ?? null,
    }),
  downloadPlugin: (id: "sql" | "kafka") =>
    callBackend<PluginStatusItem>("plugin_download_install", { id }),
  removePlugin: (id: "sql" | "kafka") =>
    callBackend<PluginStatusItem[]>("plugin_remove", { id }),

  // Terminal / SSH / SFTP
  onTerminalEvent: (cb: (ev: TerminalEventPayload) => void) =>
    onBackendEvent<TerminalEventPayload>("terminal://event", cb),
  openLocalTerminal: (rows: number, cols: number, shell?: string) =>
    callBackend<number>("term_open_local", { rows, cols, shell: shell || null }),
  openSshTerminal: (profileId: string, rows: number, cols: number) =>
    callBackend<number>("term_open_ssh", { profileId, rows, cols }),
  replySshChallenge: (params: {
    sessionId: number;
    challengeId: number;
    hop: number;
    prompt: string;
    secret?: string;
    keyPath?: string;
    passphrase?: string;
    responses?: string[];
    rememberHost: boolean;
    fingerprint?: string;
  }) => callBackend<void>("term_reply_challenge", params),
  writeTerminal: (sessionId: number, text: string) =>
    callBackend<void>("term_write", { sessionId, dataBase64: utf8ToBase64(text) }),
  broadcastTerminal: (sessionIds: number[], text: string) =>
    callBackend<number>("term_broadcast_write", { sessionIds, dataBase64: utf8ToBase64(text) }),
  resizeTerminal: (sessionId: number, rows: number, cols: number) =>
    callBackend<void>("term_resize", { sessionId, rows, cols }),
  closeTerminal: (sessionId: number) =>
    callBackend<void>("term_close", { sessionId }),
  startRecording: (sessionId: number, rows: number, cols: number) =>
    callBackend<void>("term_start_recording", { sessionId, rows, cols }),
  stopRecording: (sessionId: number) =>
    callBackend<string>("term_stop_recording", { sessionId }),

  startForward: (
    sessionId: number,
    kind: "local" | "dynamic" | "remote",
    localPort: number,
    targetHost: string,
    targetPort: number,
    ipv6 = false
  ) =>
    callBackend<ForwardRuleInfo>("ssh_start_forward", {
      sessionId,
      kind,
      localPort,
      targetHost,
      targetPort,
      ipv6,
    }),
  stopForward: (sessionId: number, forwardId: number) =>
    callBackend<void>("ssh_stop_forward", { sessionId, forwardId }),
  listForwards: (sessionId: number) =>
    callBackend<ForwardRuleInfo[]>("ssh_list_forwards", { sessionId }),
  probeMetrics: (sessionId: number) =>
    callBackend<ServerMetricsSnapshot>("ssh_probe_metrics", { sessionId }),
  probeFacts: (sessionId: number) =>
    callBackend<{ fields: Record<string, string> }>("ssh_probe_facts", { sessionId }),

  listLocalDir: (path?: string) =>
    callBackend<SftpDirListing>("local_fs_list_dir", { path: path || null }),
  statLocalPaths: (paths: string[]) =>
    callBackend<SftpEntry[]>("local_fs_stat_paths", { paths }),
  sftpListDir: (sessionId: number, path: string, cursor?: string | null) =>
    callBackend<SftpDirListing>("sftp_list_dir", {
      sessionId,
      path,
      cursor: cursor ?? null,
    }),
  sftpCancelActive: (sessionId: number) =>
    callBackend<number>("sftp_cancel_active", { sessionId }),
  sftpRemoteCopy: (sessionId: number, sourcePath: string, destPath: string) =>
    callBackend<void>("sftp_remote_copy", { sessionId, sourcePath, destPath }),
  sftpUploadDir: (sessionId: number, localDir: string, remoteParentDir: string) =>
    callBackend<number>("sftp_upload_dir", {
      sessionId,
      localDir,
      remoteParentDir,
    }),
  sftpDownloadDir: (sessionId: number, remoteDir: string, localParentDir: string) =>
    callBackend<number>("sftp_download_dir", {
      sessionId,
      remoteDir,
      localParentDir,
    }),
  sftpReadText: (sessionId: number, remotePath: string) =>
    callBackend<RemoteTextSnapshot>("sftp_read_text", { sessionId, remotePath }),
  sftpSaveText: (
    sessionId: number,
    remotePath: string,
    expectedDigest: string,
    content: string,
    encoding?: string,
    lineEnding?: string
  ) =>
    callBackend<string>("sftp_save_text", {
      sessionId,
      remotePath,
      expectedDigest,
      content,
      encoding: encoding ?? null,
      lineEnding: lineEnding ?? null,
    }),
  sftpMkdir: (sessionId: number, remotePath: string) =>
    callBackend<void>("sftp_mkdir", { sessionId, remotePath }),
  sftpRename: (sessionId: number, fromPath: string, toPath: string) =>
    callBackend<void>("sftp_rename", { sessionId, fromPath, toPath }),
  sftpDelete: (sessionId: number, remotePath: string) =>
    callBackend<void>("sftp_delete", { sessionId, remotePath }),
  sftpDownload: (sessionId: number, remotePath: string, localPath: string) =>
    callBackend<void>("sftp_download", { sessionId, remotePath, localPath }),
  sftpUpload: (sessionId: number, localPath: string, remotePath: string) =>
    callBackend<void>("sftp_upload", { sessionId, localPath, remotePath }),

  // SSH Docker Inspector, Logs & Exec + Isolated Agent Exec
  dockerProbe: (sessionId: number) =>
    callBackend<string | null>("ssh_docker_probe", { sessionId }),
  dockerList: (sessionId: number, socket: string, offset = 0) =>
    callBackend<DockerContainerPage>("ssh_docker_list", {
      sessionId,
      socket,
      offset,
    }),
  dockerInspect: (sessionId: number, socket: string, containerId: string) =>
    callBackend<Record<string, unknown>>("ssh_docker_inspect", {
      sessionId,
      socket,
      containerId,
    }),
  dockerAction: (
    sessionId: number,
    socket: string,
    containerId: string,
    action: "start" | "stop"
  ) =>
    callBackend<string>("ssh_docker_action", {
      sessionId,
      socket,
      containerId,
      action,
    }),
  dockerOpenStream: (
    sessionId: number,
    containerId: string,
    socket: string,
    interactive: boolean,
    rows: number,
    cols: number
  ) =>
    callBackend<number>("ssh_docker_open_stream", {
      sessionId,
      containerId,
      socket,
      interactive,
      rows,
      cols,
    }),
  sshAgentExec: (sessionId: number, argv: string[]) =>
    callBackend<AgentExecOutput>("ssh_agent_exec", { sessionId, argv }),
  localAgentExec: (argv: string[]) =>
    callBackend<AgentExecOutput>("local_agent_exec", { argv }),

  // Database
  dbConnect: (profileId: string, passwordOverride?: string) =>
    callBackend<DbSessionSummary>("db_connect", {
      profileId,
      passwordOverride: passwordOverride ?? null,
    }),
  dbTestConnection: (profile: ConnectionProfile, passwordOverride?: string) =>
    callBackend<string>("db_test_connection", {
      profile,
      passwordOverride: passwordOverride ?? null,
    }),
  dbDisconnect: (sessionId: number) =>
    callBackend<void>("db_disconnect", { sessionId }),
  dbToggleSqliteWritable: (sessionId: number, writable: boolean) =>
    callBackend<DbSessionSummary>("db_toggle_sqlite_writable", { sessionId, writable }),
  dbSwitchDatabase: (sessionId: number, database: string) =>
    callBackend<DbSessionSummary>("db_switch_database", { sessionId, database }),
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
    apply: boolean;
  }) => callBackend<string>("db_admin_database", params),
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
    apply: boolean;
  }) => callBackend<string>("db_admin_user", params),
  dbCreateTable: (sessionId: number, draft: CreateTableDraft, apply: boolean) =>
    callBackend<string>("db_create_table", { sessionId, draft, apply }),
  dbAdminTable: (params: {
    sessionId: number;
    action: "dropTable" | "truncateTable" | "renameTable" | "addColumn" | "dropColumn";
    schema: string;
    tableName: string;
    extra: string;
    colType: string;
    nullable: boolean;
    apply: boolean;
  }) => callBackend<string>("db_admin_table", params),

  // AI Assistant, API Streaming, VectorDB & Remote Desktop
  aiDraftQuery: (engine: string, schemaContext: string, prompt: string) =>
    callBackend<string>("ai_draft_query", { engine, schemaContext, prompt }),
  aiFetchModels: (provider: string, endpoint: string, apiKey?: string) =>
    callBackend<string[]>("ai_fetch_models", {
      provider,
      endpoint,
      apiKey: apiKey ?? null,
    }),
  aiProbeService: (provider: string, endpoint: string, apiKey?: string) =>
    callBackend<number>("ai_probe_service", {
      provider,
      endpoint,
      apiKey: apiKey ?? null,
    }),
  aiQueryBalance: (provider: string, endpoint: string, apiKey?: string) =>
    callBackend<string>("ai_query_balance", {
      provider,
      endpoint,
      apiKey: apiKey ?? null,
    }),
  aiAssistantChat: (params: {
    provider?: string;
    endpoint?: string;
    model?: string;
    apiKey?: string;
    systemPrompt: string;
    userPrompt: string;
  }) => callBackend<string>("ai_assistant_chat", params),

  apiCancelRequest: (requestId: string) =>
    callBackend<boolean>("api_cancel_request", { requestId }),
  apiSseConnect: (
    streamId: string,
    url: string,
    headers: [string, string][]
  ) => callBackend<void>("api_sse_connect", { streamId, url, headers }),
  apiSseDisconnect: (streamId: string) =>
    callBackend<void>("api_sse_disconnect", { streamId }),
  onApiStreamEvent: (cb: (ev: ApiStreamEventPayload) => void) =>
    onBackendEvent<ApiStreamEventPayload>("api_stream://event", cb),

  vdbDescribeCollection: (profileId: string, collection: string) =>
    callBackend<Record<string, unknown>>("vdb_describe_collection", {
      profileId,
      collection,
    }),
  vdbInsertEntities: (
    profileId: string,
    collection: string,
    payloadJson: string
  ) =>
    callBackend<number>("vdb_insert_entities", {
      profileId,
      collection,
      payloadJson,
    }),
  vdbDeleteEntities: (
    profileId: string,
    collection: string,
    ids: string[]
  ) =>
    callBackend<number>("vdb_delete_entities", {
      profileId,
      collection,
      ids,
    }),
  vdbCollectionMemory: (
    profileId: string,
    collection: string,
    action: "load" | "release"
  ) =>
    callBackend<void>("vdb_collection_memory", {
      profileId,
      collection,
      action,
    }),

  onRemoteDesktopEvent: (cb: (ev: RemoteDesktopEventPayload) => void) =>
    onBackendEvent<RemoteDesktopEventPayload>("remote_desktop://event", cb),
  rdpConnect: (profileId: string, passwordOverride?: string) =>
    callBackend<number>("rdp_connect", {
      profileId,
      passwordOverride: passwordOverride ?? null,
    }),
  rdpConfirmCert: (sessionId: number, fingerprint: string) =>
    callBackend<void>("rdp_confirm_cert", { sessionId, fingerprint }),
  rdpInput: (params: {
    sessionId: number;
    kind: number;
    flags: number;
    code: number;
    x: number;
    y: number;
    delta: number;
  }) => callBackend<void>("rdp_input", params),
  rdpClipboardSend: (sessionId: number, text: string, paste = false) =>
    callBackend<void>("rdp_clipboard_send", { sessionId, text, paste }),
  rdpDisconnect: (sessionId: number) =>
    callBackend<void>("rdp_disconnect", { sessionId }),
  rdpOpenSystemClient: (profileId: string) =>
    callBackend<void>("rdp_open_system_client", { profileId }),
};
