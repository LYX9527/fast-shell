import type { AppLanguage } from "./i18n";

export type ConnectionKind =
  | "ssh"
  | "mosh"
  | "telnet"
  | "serial"
  | "localTerminal"
  | "database"
  | "redis"
  | "kafka"
  | "mqtt"
  | "vectordb"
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

export interface ConnectionGroup {
  id: string;
  name: string;
  parentId?: string | null;
  icon: GroupIconKind;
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
}

export interface SavedWorkspaceLayout {
  id: string;
  name: string;
  mode: "single" | "split" | "grid";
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
    | "maxDurationMs";
  target: string;
  expected: string;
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
}

export interface PluginStatusItem {
  id: "sql" | "kafka";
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

export interface ServerMetricsSnapshot {
  cpuCounters: number[];
  memUsedBytes?: number | null;
  memTotalBytes?: number | null;
  diskUsedBytes?: number | null;
  diskTotalBytes?: number | null;
  uptimeSeconds?: string | null;
  preferredNic?: string | null;
  netInterfaces: [string, number, number][];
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
  kind: "connected" | "event" | "closed" | "error";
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

export type PaneSlot = "left" | "right" | "bottomLeft" | "bottomRight";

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
  | "vectordb"
  | "vdb:milvus"
  | "vdb:qdrant"
  | "vdb:weaviate"
  | "vdb:pgvector"
  | "vdb:elasticsearch"
  | "redis"
  | "mqtt"
  | "kafka";

export interface WorkspaceTab {
  id: string;
  title: string;
  kind: ConnectionKind | "plugins" | "dockerExec";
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
  apiRequest?: ApiRequestModel;
  driverCategory?: "database" | "messaging";
  terminalSessionId?: number;
  dbSession?: DbSessionSummary;
  selectedDbObject?: DbObjectEntry | null;
}
