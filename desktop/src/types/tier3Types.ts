import type { ConnectionGroup, ConnectionImportKind, ConnectionProfile } from "../types";

/* ============================================================================
   RECURSIVE BINARY-TREE SPLIT TOPOLOGY & PANE TYPES
   ============================================================================ */

export type SplitDirection = "row" | "col";

export type SplitNode =
  | {
      kind: "leaf";
      paneId: string;
    }
  | {
      kind: "split";
      id: string;
      direction: SplitDirection;
      ratio: number;
      first: SplitNode;
      second: SplitNode;
    };

export type WorkbenchTopologyPreset =
  | "single"
  | "split"
  | "splitVertical"
  | "left1Right2"
  | "left2Right1"
  | "grid";

/* ============================================================================
   MIGRATION, LATENCY PROBE & CLOUD SYNC V2
   ============================================================================ */

export interface TcpLatencyProbeItem {
  profileId: string;
  reachable: boolean;
  latencyMs?: number | null;
  error?: string | null;
}

export interface MigrationDetectedItem {
  id: string;
  sourceKind: ConnectionImportKind | string;
  sourceFile: string;
  profile: ConnectionProfile;
  duplicateOfId?: string | null;
}

export interface MigrationPreviewResponse {
  previewToken: string;
  detectedSources: string[];
  items?: MigrationDetectedItem[];
  profiles: ConnectionProfile[];
  groups: ConnectionGroup[];
  warnings?: string[];
}

export interface MigrationCommitResponse {
  profiles: ConnectionProfile[];
  groups: ConnectionGroup[];
  importedCount: number;
}

export interface CloudSyncStatusInfo {
  configured: boolean;
  provider?: string;
  lastSyncedAt?: number | null;
  pendingTombstones?: number;
  status?: "idle" | "syncing" | "ok" | "error" | string;
  lastError?: string | null;
}

/* ============================================================================
   SSH HOST DEEP OPS & SFTP STAT/SLICE
   ============================================================================ */

export interface SftpSliceChunk {
  totalSize: number;
  offset: number;
  nextOffset: number;
  text: string;
  truncated?: boolean;
}

export interface SystemdUnitItem {
  unit: string;
  loadState: string;
  activeState: string;
  subState: string;
  description: string;
}

export interface SystemdOpsResult {
  units?: SystemdUnitItem[];
  output?: string;
  logs?: string;
}

export interface CrontabOpsResult {
  content: string;
  user?: string;
  updated?: boolean;
}

export interface FirewallRuleEntry {
  chainOrZone: string;
  protocol: string;
  portSpec: string;
  source: string;
  action: string;
  raw: string;
}

export interface FirewallPortMatrixRow {
  proto: string;
  localAddr: string;
  localPort: number;
  pid?: string | number | null;
  process?: string | null;
  publicBind: boolean;
  firewallExposure: "open" | "restricted" | "blocked" | "unknown";
  matchedRule?: string | null;
}

export interface FirewallMatrixResult {
  engine: string;
  active: boolean;
  rawSummary: string;
  rules: FirewallRuleEntry[];
  portMatrix: FirewallPortMatrixRow[];
}

/* ============================================================================
   DUAL-VANTAGE NETWORK & X.509 TLS DIAGNOSTICS
   ============================================================================ */

export type NetworkDiagVantage = "local" | "ssh";
export type NetworkDiagMode = "tcpMatrix" | "mtr" | "dns" | "tls";

export interface TlsCertificateHop {
  depth: number;
  role: "leaf" | "intermediate" | "root" | string;
  subject: string;
  issuer: string;
  validFrom: string;
  validTo: string;
  daysRemaining: number;
  serialHex?: string;
  sha256Fingerprint: string;
  sanList: string[];
  pem: string;
  isSelfSigned?: boolean;
}

export interface TcpPortProbeRow {
  host: string;
  port: number;
  reachable: boolean;
  latencyMs?: number | null;
  bannerOrError?: string | null;
}

export interface NetworkDiagnosticResult {
  vantage: NetworkDiagVantage;
  mode: NetworkDiagMode;
  host: string;
  port?: number;
  elapsedMs: number;
  summary: string;
  rawOutput?: string;
  tcpRows?: TcpPortProbeRow[];
  dnsRecords?: Array<{ recordType: string; value: string; ttl?: number }>;
  mtrHops?: Array<{ hop: number; host: string; lossPct: number; avgMs: number }>;
  tlsProtocol?: string;
  tlsCipher?: string;
  tlsVerified?: boolean;
  certChain?: TlsCertificateHop[];
}

/* ============================================================================
   DATABASE OP 38..42 & FILESQL
   ============================================================================ */

export type DbExtendedObjectKind =
  | "functions"
  | "procedures"
  | "triggers"
  | "sequences"
  | "matviews";

export interface DbExtendedObjectItem {
  schema: string;
  name: string;
  kind: DbExtendedObjectKind | string;
  returnOrTarget?: string;
  definition?: string;
  comment?: string;
}

export interface DbFullLobPayload {
  kind: "text" | "binary" | string;
  text?: string | null;
  base64?: string | null;
  byteLength: number;
  mimeType?: string | null;
}

export interface DbExplainPlanNode {
  id: string;
  nodeType: string;
  relation?: string | null;
  alias?: string | null;
  indexName?: string | null;
  cost?: number | null;
  rows?: number | null;
  actualTimeMs?: number | null;
  filter?: string | null;
  isFullScan?: boolean;
  extra?: string | null;
  children?: DbExplainPlanNode[];
}

export interface DbExplainQueryResult {
  engine: string;
  rawText: string;
  rawJson?: string | null;
  rootNodes: DbExplainPlanNode[];
  warnings?: string[];
}

export interface DbDumpDatabaseResult {
  outputPath: string;
  tablesExported: number;
  rowsExported: number;
  bytesWritten: number;
  durationMs: number;
}

export interface DbSchemaDiffTableItem {
  tableName: string;
  status: "onlyInSource" | "onlyInTarget" | "modified" | "identical";
  columnDiffs: string[];
  indexDiffs: string[];
  forwardDdl: string;
  rollbackDdl: string;
}

export interface DbSchemaDiffResult {
  sourceLabel: string;
  targetLabel: string;
  summary: string;
  tables: DbSchemaDiffTableItem[];
  forwardSql: string;
  rollbackSql: string;
}

export interface FileSqlTableMeta {
  ordinal?: number;
  alias: string;
  fileAlias?: string;
  shortAlias?: string;
  aliases?: string[];
  sourceKind?: "local" | "sftp" | "s3" | "api" | "db" | string;
  filePath: string;
  displaySource?: string;
  format: string;
  columns: Array<{ name: string; dataType: string }>;
  rowCountHint?: number | null;
  sheets?: string[];
  activeSheet?: string | null;
}

export interface FileSqlQueryResult {
  columns: string[];
  columnTypes?: Array<{ name: string; dataType: string }>;
  rows: Array<Array<string | number | boolean | null>>;
  tables: FileSqlTableMeta[];
  elapsedMs: number;
  truncated: boolean;
  resultTruncated?: boolean;
}

export * from "./tier3CloudAndIncidentTypes";
