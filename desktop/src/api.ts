import { getCurrentWindow } from "@tauri-apps/api/window";
import { createAiApiServicesBackendCommands } from "./api/aiApiServicesCommands";
import { createDatabaseBackendCommands } from "./api/databaseCommands";
import { createTerminalSshBackendCommands } from "./api/terminalSshCommands";
import {
  base64ToUint8Array,
  callBackend,
  callBackendWithFallback,
  isTauriRuntime,
  onBackendEvent,
  utf8ToBase64,
} from "./api/transport";
import { createTier3BackendCommands } from "./apiTier3Commands";
import type {
  ApiLibraryState,
  ApiSavedRequest,
  CommandSnippet,
  ConnectionGroup,
  ConnectionImportKind,
  ConnectionProfile,
  DiagnosticsEntry,
  DiagnosticsStatusInfo,
  E2eeSyncConfig,
  E2eeSyncPullResult,
  EncryptedBackupImportResult,
  PluginStatusItem,
  SavedWorkspaceLayout,
  SoftwareUpdateStatus,
  SystemEnvironmentInfo,
  TerminalAuditRecord,
  WorkbenchBootstrap,
  WorkbenchSettings,
} from "./types";

export {
  isTauriRuntime,
  callBackend,
  callBackendWithFallback,
  onBackendEvent,
  utf8ToBase64,
  base64ToUint8Array,
};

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
  saveProfile: (
    profile: ConnectionProfile,
    password?: string,
    passphrase?: string
  ) =>
    callBackend<ConnectionProfile[]>("save_connection_profile", {
      profile,
      password: password ?? null,
      passphrase: passphrase ?? null,
    }),
  deleteProfile: (id: string) =>
    callBackend<ConnectionProfile[]>("delete_connection_profile", { id }),
  getProfileSecret: (id: string, field: "password" | "passphrase") =>
    callBackend<string | null>("get_profile_secret", { id, field }),
  deleteProfileSecret: (id: string, field: "password" | "passphrase") =>
    callBackend<void>("delete_profile_secret", { id, field }),
  saveGroups: (groups: ConnectionGroup[]) =>
    callBackend<ConnectionGroup[]>("save_connection_groups", { groups }),
  saveWorkspaces: (workspaces: SavedWorkspaceLayout[]) =>
    callBackend<SavedWorkspaceLayout[]>("save_saved_workspaces", {
      workspaces,
    }),
  saveSettings: (settings: WorkbenchSettings, aiApiKey?: string) =>
    callBackend<void>("save_workbench_settings", {
      settings,
      aiApiKey: aiApiKey ?? null,
    }),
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
  kvGet: async (key: string): Promise<string | null> => {
    if (!isTauriRuntime()) {
      try {
        return window.localStorage.getItem(`fastshell_kv:${key}`);
      } catch {
        return null;
      }
    }
    return callBackend<string | null>("kv_get", { key });
  },
  kvSet: async (key: string, value: string): Promise<void> => {
    if (!isTauriRuntime()) {
      try {
        window.localStorage.setItem(`fastshell_kv:${key}`, value);
      } catch {
        // ignore storage quota error
      }
      return;
    }
    return callBackend<void>("kv_set", { key, value });
  },
  importConnections: (
    kind: ConnectionImportKind,
    filePath?: string,
    savePasswords = true
  ) =>
    callBackend<ConnectionProfile[]>("import_connections_file", {
      kind,
      filePath: filePath ?? null,
      savePasswords,
    }),
  previewConnections: (kind: ConnectionImportKind, filePath?: string) =>
    callBackend<{
      kind: ConnectionImportKind;
      version?: number;
      profiles: ConnectionProfile[];
      groups: ConnectionGroup[];
    }>("preview_connections_file", {
      kind,
      filePath: filePath ?? null,
    }),
  exportConnections: (filePath: string) =>
    callBackend<void>("export_connections_file", { filePath }),
  exportEncryptedBackup: (params: {
    filePath: string;
    masterPassword: string;
    extraStateJson?: string | null;
  }) =>
    callBackend<void>("export_encrypted_backup", {
      filePath: params.filePath,
      masterPassword: params.masterPassword,
      extraStateJson: params.extraStateJson ?? null,
    }),
  importEncryptedBackup: (params: {
    filePath: string;
    masterPassword: string;
  }) =>
    callBackend<EncryptedBackupImportResult>("import_encrypted_backup", params),
  syncE2eePush: (params: {
    config: E2eeSyncConfig;
    masterPassword: string;
    extraStateJson?: string | null;
  }) =>
    callBackend<unknown>("sync_e2ee_push", {
      config: params.config,
      masterPassword: params.masterPassword,
      extraStateJson: params.extraStateJson ?? null,
    }),
  syncE2eePull: (params: {
    config: E2eeSyncConfig;
    masterPassword: string;
  }) => callBackend<E2eeSyncPullResult>("sync_e2ee_pull", params),
  readLocalTextFile: (filePath: string) =>
    callBackend<String>("read_local_text_file", {
      filePath,
    }) as Promise<string>,
  writeLocalTextFile: (filePath: string, content: string) =>
    callBackend<void>("write_local_text_file", { filePath, content }),
  writeLocalBinaryBase64: (filePath: string, dataBase64: string) =>
    callBackend<void>("write_local_binary_base64", { filePath, dataBase64 }),
  copyConcealedSecret: (text: string) =>
    callBackend<void>("copy_concealed_secret", { text }),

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
  auditSearch: (
    keyword: string,
    decision: string,
    sinceEpochMs?: number | null
  ) =>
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
  downloadAndInstallAppUpdate: () =>
    callBackend<string>("download_and_install_app_update"),
  saveAppUpdateInstaller: (destPath: string) =>
    callBackend<string>("save_app_update_installer", { destPath }),

  // Plugins
  listPlugins: () => callBackend<PluginStatusItem[]>("plugin_list_statuses"),
  checkPluginUpdates: () =>
    callBackend<PluginStatusItem[]>("check_plugin_updates"),
  importPluginOffline: (path: string, expectedId?: string) =>
    callBackend<PluginStatusItem>("plugin_import_offline", {
      path,
      expectedId: expectedId ?? null,
    }),
  downloadPlugin: (id: "sql" | "kafka" | "mongo" | "duckdb" | string) =>
    callBackend<PluginStatusItem>("plugin_download_install", { id }),
  removePlugin: (id: "sql" | "kafka" | "mongo" | "duckdb" | string) =>
    callBackend<PluginStatusItem[]>("plugin_remove", { id }),

  ...createTerminalSshBackendCommands(),
  ...createDatabaseBackendCommands(),
  ...createAiApiServicesBackendCommands(),
  ...createTier3BackendCommands(callBackend),
};
