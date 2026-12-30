export interface PluginStatusItem {
  id: "sql" | "kafka" | "mongo" | "duckdb" | string;
  installed: boolean;
  bundled: boolean;
  version: string;
  latestVersion: string;
  updateAvailable: boolean;
  protocol: number;
  requiredProtocol: number;
  engines: string[];
  binaryPath: string;
  sizeBytes: number;
}

export interface PluginDownloadProgressPayload {
  id: string;
  downloadedBytes: number;
  totalBytes: number;
  percent: number;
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
  canInAppUpdate?: boolean;
  installerAssetName?: string | null;
  installerSizeBytes?: number | null;
  page: number;
  hasMore: boolean;
  releases: GithubReleaseEntry[];
}

export interface AppUpdateProgressPayload {
  phase:
    | "checking"
    | "manifest"
    | "downloading"
    | "verifying"
    | "installing"
    | "saved"
    | string;
  downloadedBytes: number;
  totalBytes: number;
  percent: number;
  version: string;
}

export interface RemoteDesktopEventPayload {
  sessionId: number;
  kind:
    | "phase"
    | "connected"
    | "rect"
    | "certChallenge"
    | "stats"
    | "disconnected"
    | "error";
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
  state:
    | "running"
    | "queued"
    | "completed"
    | "failed"
    | "cancelled"
    | "skipped";
  sizeBytes?: number;
  copiedBytes?: number;
  bytesPerSec?: number;
  error?: string;
  startedAt: number;
  completedAt?: number;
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
