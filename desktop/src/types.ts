import type { AppLanguage } from "./i18n";
import type {
  ApiPreRequestOAuthConfig,
  GrpcRequestConfig,
  K8sTunnelSpec,
  LogStreamSourceSpec,
  SplitNode,
  WorkbenchTopologyPreset,
} from "./types/tier3Types";

export * from "./types/tier3Types";

export type ConnectionKind =
  | "ssh"
  | "mosh"
  | "telnet"
  | "serial"
  | "localTerminal"
  | "database"
  | "mongodb"
  | "redis"
  | "kafka"
  | "mqtt"
  | "vectordb"
  | "kubernetes"
  | "s3"
  | "rdp"
  | "vnc"
  | "api";

export type SqlEngineKind =
  | "postgres"
  | "mysql"
  | "mariadb"
  | "sqlite"
  | "sqlserver"
  | "oracle"
  | "clickhouse"
  | "dm"
  | "kingbase";

export type ServerIconPreset =
  | "terminal"
  | "server"
  | "database"
  | "cloud"
  | "container"
  | "cpu"
  | "hardDrive"
  | "keyRound"
  | "layers"
  | "lockKeyhole"
  | "network"
  | "radioTower"
  | "router"
  | "satelliteDish"
  | "shieldCheck"
  | "squareCode"
  | "workflow"
  | "activity"
  | "bastion"
  | "cable"
  | "desktop";

export type GroupIconKind =
  | "folder"
  | "filled"
  | "work"
  | "network"
  | "archive"
  | "favorite";

export type EnvTierKind = "" | "local" | "dev" | "staging" | "prod";

export type ConnectionImportKind =
  | "openssh"
  | "navicat"
  | "fastshell"
  | "xshell"
  | "finalshell"
  | "termius"
  | "securecrt"
  | "dbeaver"
  | "ardm";

export interface ConnectionGroup {
  id: string;
  name: string;
  parentId?: string | null;
  icon: GroupIconKind;
  envTier?: EnvTierKind;
  linkedApiEnvId?: string | null;
  isProjectGroup?: boolean;
}

export interface SshHopConfig {
  host: string;
  port: number;
  user: string;
  authType: "password" | "privateKey" | "agent" | "keyboardInteractive";
  privateKeyPath: string;
  agentPath: string;
  secretId: string;
}

export interface ConnectionProfile {
  id: string;
  name: string;
  group: string;
  groupId?: string | null;
  icon?: ServerIconPreset | string;
  kind: ConnectionKind;
  engine: string;
  host: string;
  port: number;
  user: string;
  database: string;
  filePath: string;
  tlsMode: "automatic" | "verify" | "encryptOnly" | "plain";
  caPem: string;
  sshTunnelProfileId: string;
  sshHops: SshHopConfig[];
  authMode: string;
  options: Record<string, string>;
  updatedAt: number;
}

export interface SavedWorkspaceEntry {
  pane: PaneSlot;
  kind: ConnectionKind | "plugins";
  title: string;
  profileId?: string;
  remoteDirectory?: string;
  apiRequest?: ApiRequestModel;
}

export type WorkbenchLayoutMode =
  | "single"
  | "split"
  | "splitVertical"
  | "left1Right2"
  | "left2Right1"
  | "grid";

export interface SavedWorkspaceLayout {
  id: string;
  name: string;
  mode: WorkbenchLayoutMode | WorkbenchTopologyPreset;
  splitTree?: SplitNode;
  colSplitRatio?: number;
  rowSplitRatio?: number;
  activePane?: PaneSlot;
  entries: SavedWorkspaceEntry[];
  updatedAt: number;
}

export interface CommandSnippet {
  id: string;
  name: string;
  command: string;
  category: string;
}

export interface ApiSavedRequest {
  id: string;
  name: string;
  group: string;
  method: string;
  url: string;
  headers: [string, string][];
  body: string;
  expectedStatus?: number | null;
  expectedContains: string;
}

// Rich 1:1 API Workbench models matching APIModels.swift
export type ApiBodyKind =
  | "none"
  | "json"
  | "text"
  | "form"
  | "multipart"
  | "graphql";

export type ApiAuthKind =
  | "none"
  | "inherit"
  | "bearer"
  | "basic"
  | "apiKey";

export interface ApiFieldRow {
  id: string;
  enabled: boolean;
  key: string;
  value: string;
  note?: string;
  filePath?: string;
}

export interface ApiAuthConfig {
  kind: ApiAuthKind;
  username: string;
  key: string;
  inQuery: boolean;
  secretId?: string | null;
}

export interface ApiAssertionRule {
  id: string;
  enabled: boolean;
  kind:
    | "status"
    | "bodyContains"
    | "headerEquals"
    | "headerContains"
    | "jsonPathEquals"
    | "jsonPathExists"
    | "maxDurationMs"
    | "sqlEquals"
    | "sqlContains"
    | "redisExists"
    | "redisEquals";
  target: string;
  expected: string;
  profileId?: string;
}

export interface ApiExtractionRule {
  id: string;
  enabled: boolean;
  variable: string;
  source: "jsonPath" | "header";
  path: string;
}

export interface ApiRequestModel {
  id: string;
  name: string;
  method: string;
  url: string;
  query: ApiFieldRow[];
  headers: ApiFieldRow[];
  form: ApiFieldRow[];
  auth: ApiAuthConfig;
  bodyKind: ApiBodyKind;
  body: string;
  graphQLVariables: string;
  assertions: ApiAssertionRule[];
  extractions: ApiExtractionRule[];
  timeoutSec: number;
  followsRedirects: boolean;
  environmentId?: string | null;
  sshTunnelProfileId?: string;
  insecureSkipVerify?: boolean;
  caPem?: string;
  keepCookies?: boolean;
  cookieSessionId?: string | null;
  protocolMode?: "http" | "sse" | "ws" | "grpc";
  grpcConfig?: GrpcRequestConfig | null;
  preRequestAuth?: ApiPreRequestOAuthConfig | null;
  k8sTunnelSpec?: K8sTunnelSpec | null;
}

export interface ApiCollectionModel {
  id: string;
  name: string;
  auth: ApiAuthConfig;
  requests: ApiRequestModel[];
  folders: ApiCollectionModel[];
}

export interface ApiEnvVariable {
  id: string;
  enabled: boolean;
  key: string;
  value: string;
  secret: boolean;
}

export interface ApiEnvironmentModel {
  id: string;
  name: string;
  variables: ApiEnvVariable[];
}

export interface ApiHistoryEntry {
  id: string;
  method: string;
  url: string;
  name: string;
  status: number;
  elapsedMs: number;
  timestamp: number;
  snapshot?: ApiRequestModel;
}

export interface ApiLibraryState {
  collections: ApiCollectionModel[];
  environments: ApiEnvironmentModel[];
  history: ApiHistoryEntry[];
}

export interface WorkbenchSettings {
  theme: "dark" | "light" | "system";
  language: AppLanguage;
  terminalFontSize: number;
  terminalFontFamily?: string;
  terminalScrollback?: number;
  defaultShell: string;
  aiEnabled?: boolean;
  aiProvider?: string;
  aiEndpoint: string;
  aiModel: string;
  diagnosticsEnabled?: boolean;
  autoUpdateCheck?: boolean;
  inspectorToolsEnabled?: boolean;
  inspectorSftpEnabled?: boolean;
  sftpHideHiddenFiles?: boolean;
  terminalColorsJson?: string;
  shortcutsJson?: string;
  aiProfilesJson?: string;
  forwardTemplatesJson?: string;
  terminalCopyOnSelect?: boolean;
  terminalRightClickPaste?: boolean;
  terminalCursorStyle?: "block" | "bar" | "underline";
  terminalCursorBlink?: boolean;
  terminalKeywordHighlight?: boolean;
}

export interface PluginStatusItem {
  id: "sql" | "kafka" | "mongo" | string;
  installed: boolean;
  bundled: boolean;
  version: string;
  protocol: number;
  requiredProtocol: number;
  engines: string[];
  binaryPath: string;
  sizeBytes: number;
}

export interface WorkbenchBootstrap {
  platform: "windows" | "macos" | "linux";
  version: string;
  settings: WorkbenchSettings;
  profiles: ConnectionProfile[];
  groups?: ConnectionGroup[];
  workspaces?: SavedWorkspaceLayout[];
  snippets: CommandSnippet[];
  apiRequests: ApiSavedRequest[];
  apiLibrary?: ApiLibraryState | null;
  plugins: PluginStatusItem[];
}

export interface SshChallengePayload {
  id: number;
  hop: number;
  prompt: "hostKey" | "password" | "privateKey" | "keyboardInteractive" | "agent";
  hostLabel: string;
  fingerprint?: string;
  publicKey?: string;
  previousFingerprint?: string;
  instructions: string;
  questions: { prompt: string; echo: boolean }[];
}

export interface TerminalEventPayload {
  sessionId: number;
  kind:
    | "started"
    | "output"
    | "challenge"
    | "inputReady"
    | "exited"
    | "cancelled"
    | "failed"
    | "toolProgress";
  dataBase64?: string;
  challenge?: SshChallengePayload;
  exitCode?: number;
  failure?: string;
  toolProgress?: {
    id: number;
    copiedBytes: number;
    totalBytes?: number;
  };
}

export interface ForwardRuleInfo {
  id: number;
  kind: "local" | "dynamic" | "remote";
  listenPort: number;
  targetHost: string;
  targetPort: number;
  connections: number;
  lastError: number;
  stopping: boolean;
}

export interface SftpEntry {
  name: string;
  path: string;
  kind: "dir" | "file" | "symlink" | "other";
  size?: number | null;
  modified?: number | null;
  uid?: number | null;
  mode?: string;
}

export interface SftpDirListing {
  canonicalPath: string;
  entries: SftpEntry[];
  nextCursor?: string | null;
}

export interface RemoteTextSnapshot {
  path: string;
  digest: string;
  content: string;
  encoding?: string;
  lineEnding?: string;
  byteLength?: number;
}

export interface ServerMountMetric {
  mountpoint: string;
  usedBytes: number;
  totalBytes: number;
  fstype: string;
}

export interface ServerMetricsSnapshot {
  cpuCounters: number[];
  memUsedBytes?: number | null;
  memTotalBytes?: number | null;
  diskUsedBytes?: number | null;
  diskTotalBytes?: number | null;
  uptimeSeconds?: string | null;
  preferredNic?: string | null;
  netInterfaces: [string, number, number][];
  loadAvg?: [number, number, number];
  swapUsedBytes?: number | null;
  swapTotalBytes?: number | null;
  mounts?: ServerMountMetric[];
}

export interface SshVaultKeyItem {
  id: string;
  name: string;
  algorithm: string;
  fingerprint: string;
  publicKey: string;
  privateKeyPath: string;
  createdAt: number;
}

export interface SshAutoForwardRule {
  id: string;
  name?: string;
  kind: "local" | "dynamic" | "remote";
  localPort: number;
  targetHost: string;
  targetPort?: number;
  remotePort?: number;
  ipv6?: boolean;
  enabled?: boolean;
  autoStart?: boolean;
}

export interface RemoteProcessItem {
  pid: number;
  user: string;
  cpuPercent: number;
  memPercent: number;
  rssKb?: number;
  state?: string;
  elapsed?: string;
  command: string;
}

export interface RemoteListeningPortItem {
  proto: string;
  localAddr: string;
  localPort: number;
  pid?: number | string | null;
  process?: string | null;
  state?: string;
}

export interface DockerContainerStatItem {
  cpuPercent: string;
  memUsage: string;
  memPercent: string;
}

export interface DockerContainerItem {
  id: string;
  name: string;
  state: string;
  runningFor: string;
  status: string;
}

export interface DockerContainerPage {
  socket: string;
  containers: DockerContainerItem[];
  hasMore: boolean;
  nextOffset: number;
}

export interface AgentExecOutput {
  exitCode: number;
  stdout: string;
  stderr: string;
  truncated: boolean;
}

export interface SystemEnvironmentInfo {
  settingsPath: string;
  settingsExists: boolean;
  settingsSizeBytes: number;
  availableShells: string[];
  monospaceFonts: string[];
}

export interface DiagnosticsStatusInfo {
  usedBytes: number;
  maxBytes: number;
  fileCount: number;
  dirPath: string;
}

export interface DiagnosticsEntry {
  timestampMs: number;
  level: string;
  category: string;
  message: string;
}

export interface TerminalAuditRecord {
  id: string;
  timestampMs: number;
  scope: string;
  command: string;
  purpose: string;
  decision: "allow" | "ask" | "deny" | string;
  risk: string;
  userChoice: string;
  exitCode?: number | null;
  stdoutPreview: string;
  stderrPreview: string;
  elapsedMs?: number | null;
}

export interface GithubReleaseEntry {
  tagName: string;
  version: string;
  name: string;
  publishedAt: string;
  htmlUrl: string;
  body: string;
  prerelease: boolean;
}

export interface SoftwareUpdateStatus {
  currentVersion: string;
  latestVersion: string;
  updateAvailable: boolean;
  page: number;
  hasMore: boolean;
  releases: GithubReleaseEntry[];
}

export interface ApiStreamEventPayload {
  streamId: string;
  kind: "connected" | "event" | "message" | "closed" | "error";
  eventName?: string | null;
  eventId?: string | null;
  data: string;
  timestampMs: number;
}

export interface RemoteDesktopEventPayload {
  sessionId: number;
  kind: "phase" | "connected" | "rect" | "certChallenge" | "stats" | "disconnected" | "error";
  width: number;
  height: number;
  rect?: {
    x: number;
    y: number;
    w: number;
    h: number;
    rgbaBase64: string;
  } | null;
  message?: string | null;
  fingerprint?: string | null;
  stats?: {
    receivedBytes: number;
    sentBytes: number;
    publishedFrames: number;
    width: number;
    height: number;
  } | null;
}

export interface TransferJobItem {
  id: string;
  profileId: string;
  sessionId?: number;
  hostName: string;
  name: string;
  remotePath: string;
  localPath: string;
  isDirectory?: boolean;
  direction: "upload" | "download";
  state: "running" | "queued" | "completed" | "failed" | "cancelled" | "skipped";
  sizeBytes?: number;
  copiedBytes?: number;
  bytesPerSec?: number;
  error?: string;
  startedAt: number;
  completedAt?: number;
}

export interface DbSessionSummary {
  sessionId: number;
  profileId: string;
  engine: string;
  database: string;
  readOnly: boolean;
  writable?: boolean;
  tunneled: boolean;
  addressDisplay: string;
}

export interface DbObjectEntry {
  handle: number;
  catalog: string;
  schema: string;
  name: string;
  objectType: string;
  comment: string;
}

export interface DbCell {
  kind: number; // 0 text, 1 number, 2 null, 3 hex/blob, 4 truncated
  value: string;
}

export interface DbQueryResult {
  columns: string[];
  rows: DbCell[][];
  more: boolean;
  updates: number;
  executedSql: string;
}

export interface DbTablePage {
  snapshotId: number;
  editableColumns: boolean[];
  editableCells: boolean[][];
  canInsert: boolean;
  insertColumnFlags: number[];
  deletableRows: boolean[];
  executedSql: string;
  columns: string[];
  rows: DbCell[][];
  more: boolean;
}

export interface DbFilterRule {
  column: number;
  op: number;
  first: string;
  second: string;
}

export interface DbSortRule {
  column: number;
  ascending: boolean;
}

export interface DbColumnInfo {
  name: string;
  dataType: string;
  nullable: boolean;
  position: number;
  comment: string;
  isPrimaryKey?: boolean;
  primaryKey?: boolean;
}

export interface DbDdlInfo {
  ddl: string;
  approximate: boolean;
  truncated: boolean;
}

export interface BatchCellEditItem {
  rowIndex: number;
  colIndex: number;
  isNull: boolean;
  value: string;
}

export interface InsertColumnAssignment {
  colIndex: number;
  isNull: boolean;
  value: string;
}

export interface CreateTableColumnDraft {
  name: string;
  dataType: string;
  nullable: boolean;
  primaryKey: boolean;
  autoIncrement: boolean;
  defaultExpr: string;
  comment: string;
}

export interface CreateTableIndexDraft {
  name: string;
  columns: string[];
  unique: boolean;
}

export interface CreateTableDraft {
  schema: string;
  tableName: string;
  comment: string;
  columns: CreateTableColumnDraft[];
  indexes: CreateTableIndexDraft[];
}

export interface DbUserAccount {
  username: string;
  host: string;
  superuser: boolean;
  canLogin: boolean;
  rolesOrGrants: string;
}

export interface DbTxControlResult {
  inTransaction: boolean;
}

export interface DbExportDataResult {
  rowsExported: number;
  bytesWritten: number;
}

export interface DbRunSqlFileResult {
  totalStatements: number;
  succeeded: number;
  failed: number;
  durationMs: number;
  errors: string[];
}

export interface DbImportDataResult {
  rowsImported: number;
}

export interface DbStructureColumnInfo {
  name: string;
  dataType: string;
  nullable: boolean;
  primaryKey?: boolean;
  isPrimaryKey?: boolean;
  autoIncrement?: boolean;
  defaultValue?: string | null;
  defaultExpr?: string | null;
  comment?: string;
  position?: number;
}

export interface DbStructureIndexInfo {
  name: string;
  columns: string[];
  unique?: boolean;
  primary?: boolean;
  indexType?: string;
}

export interface DbStructureForeignKeyInfo {
  name: string;
  columns: string[];
  refSchema?: string;
  refTable: string;
  refColumns: string[];
  referencedSchema?: string;
  referencedTable?: string;
  referencedColumns?: string[];
  onUpdate?: string;
  onDelete?: string;
}

export type DbTableStructureColumn = DbStructureColumnInfo;
export type DbTableIndexItem = DbStructureIndexInfo;
export type DbTableForeignKeyItem = DbStructureForeignKeyInfo;

export interface DbTableStructure {
  catalog: string;
  schema: string;
  table: string;
  columns: DbStructureColumnInfo[];
  indexes: DbStructureIndexInfo[];
  foreignKeys: DbStructureForeignKeyInfo[];
  ddl?: string;
}

export interface DbManageIndexOrFkRequest {
  action: "createIndex" | "dropIndex" | "addForeignKey" | "dropForeignKey";
  kind?: "createIndex" | "dropIndex" | "addForeignKey" | "dropForeignKey";
  schema: string;
  table: string;
  name: string;
  columns?: string[];
  unique?: boolean;
  indexType?: string;
  refSchema?: string;
  refTable?: string;
  refColumns?: string[];
  onDelete?: string;
  onUpdate?: string;
  apply?: boolean;
}

export interface DbProcessItem {
  id: string;
  user: string;
  host: string;
  database: string;
  command: string;
  state: string;
  timeSeconds: number;
  sql: string;
}

export interface DbSavedQueryItem {
  id: string;
  name: string;
  profileId: string;
  database: string;
  engine: string;
  sql: string;
  updatedAt: number;
}

export interface DbQueryHistoryItem {
  id: string;
  profileId: string;
  profileName: string;
  database: string;
  sql: string;
  elapsedMs: number;
  status: "ok" | "error";
  rowCount?: number;
  errorMsg?: string;
  timestamp: number;
}

export interface RedisSlowlogItem {
  id: number | string;
  timestampSec: number;
  durationMicros: number;
  args: string[];
  clientAddr?: string;
  clientName?: string;
}

export interface RedisPubsubEventPayload {
  subId: string;
  channel: string;
  pattern?: string | null;
  payload: string;
  timestampMs?: number;
}

export type E2eeSyncProviderKind = "folder" | "webdav" | "s3";

export interface E2eeSyncConfig {
  provider: E2eeSyncProviderKind;
  folderPath?: string;
  endpoint?: string;
  username?: string;
  password?: string;
  bucket?: string;
  region?: string;
  accessKey?: string;
  secretKey?: string;
  objectKey?: string;
  lastSyncedAt?: number;
}

export interface EncryptedBackupImportResult {
  profilesImported: number;
  extraStateJson?: string | null;
}

export interface E2eeSyncPullResult {
  profilesImported?: number;
  extraStateJson?: string | null;
  syncedAt?: number;
}

export type PaneSlot = "left" | "right" | "bottomLeft" | "bottomRight" | string;

export type ConnectionFilterValue =
  | "all"
  | "ssh"
  | "mosh"
  | "telnet"
  | "serial"
  | "rdp"
  | "vnc"
  | "postgres"
  | "mysql"
  | "mariadb"
  | "sqlite"
  | "sqlserver"
  | "oracle"
  | "clickhouse"
  | "dm"
  | "kingbase"
  | "mongodb"
  | "kubernetes"
  | "s3"
  | "vectordb"
  | "vdb:milvus"
  | "vdb:qdrant"
  | "vdb:weaviate"
  | "vdb:pgvector"
  | "vdb:elasticsearch"
  | "vdb:chroma"
  | "vdb:pinecone"
  | "redis"
  | "mqtt"
  | "kafka";

export interface CrossPaneProbeRequest {
  value: string;
  fieldHint?: string;
  targetTabId?: string;
}

export interface WorkspaceTab {
  id: string;
  title: string;
  kind: ConnectionKind | "plugins" | "dockerExec" | "logStream" | "fileSql";
  pane: PaneSlot;
  profileId?: string;
  icon?: ServerIconPreset | string;
  shellOverride?: string;
  connected?: boolean;
  unconfirmedRestore?: boolean;
  lastRemoteDirectory?: string;
  dockerContainerId?: string;
  dockerSocket?: string;
  dockerParentSessionId?: number;
  recording?: boolean;
  apiRunning?: boolean;
  apiDirty?: boolean;
  apiRequest?: ApiRequestModel;
  driverCategory?: "database" | "messaging";
  terminalSessionId?: number;
  secondaryIndex?: number;
  reconnectNonce?: number;
  logStreamSource?: LogStreamSourceSpec;
  initialFilePaths?: string[];
  dbSession?: DbSessionSummary;
  selectedDbObject?: DbObjectEntry | null;
}
