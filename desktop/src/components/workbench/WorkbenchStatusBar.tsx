import React from "react";
import {
  ArrowUpDown,
  ChevronDown,
  Columns2,
  Info,
  Layers,
  LayoutGrid,
  Package,
  PanelLeft,
  PanelRight,
  Search,
  Server,
  Settings,
  SquareTerminal,
  Video,
  Zap,
} from "lucide-react";
import appIconUrl from "../../assets/app-icon.png";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionGroup,
  ConnectionProfile,
  PluginStatusItem,
  SavedWorkspaceLayout,
  TransferJobItem,
  WorkbenchSettings,
  WorkspaceTab,
} from "../../types";
import { ConnectionModal } from "../ConnectionModal";
import {
  AboutFastShellModal,
  ConnectionGroupModal,
  ConnectionMigrationModal,
  PreferencesModal,
  type SettingsSectionId,
  QuickConnectPalette,
  SavedWorkspacesModal,
  TransferCenterModal,
  WorkbenchConfirmAlert,
  WorkbenchMenuButton,
} from "../WorkbenchChrome";
import {
  buildSavedWorkspaceLayout,
  ENGINE_TITLES,
  mergeImportedGroups,
  type DbTabCatalogState,
  type WorkbenchConfirmAlertState,
  type WorkbenchContextMenuState,
} from "./workbenchHelpers";

export interface WorkbenchTitleBarBrandProps {
  showSidebar: boolean;
  sidebarWidth: number;
  onShowAbout: () => void;
  onOpenPreferences: () => void;
  onNewConnection: () => void;
  onNewLocalTerminal: () => void;
  onOpenPluginManager: () => void;
}

export const WorkbenchTitleBarBrand: React.FC<WorkbenchTitleBarBrandProps> = ({
  showSidebar,
  sidebarWidth,
  onShowAbout,
  onOpenPreferences,
  onNewConnection,
  onNewLocalTerminal,
  onOpenPluginManager,
}) => {
  const { t, platform } = useI18n();
  return (
    <WorkbenchMenuButton
      ariaLabel="FastShell"
      className="fs-brand-box"
      style={{ width: showSidebar ? sidebarWidth - 1 : 154 }}
      items={[
        { label: t("关于 FastShell"), icon: <Info size={12} />, onClick: onShowAbout },
        {
          label: `${t("wb.preferences")}…`,
          icon: <Settings size={12} />,
          shortcutHint: platform === "macos" ? "⌘," : "Ctrl+,",
          separatorBefore: true,
          onClick: onOpenPreferences,
        },
        {
          label: t("wb.newConnection"),
          icon: <Server size={12} />,
          separatorBefore: true,
          onClick: onNewConnection,
        },
        {
          label: t("wb.newLocalTerminal"),
          icon: <SquareTerminal size={12} />,
          shortcutHint: platform === "macos" ? "⌘T" : "Ctrl+T",
          onClick: onNewLocalTerminal,
        },
        {
          label: t("wb.pluginManager"),
          icon: <Package size={12} />,
          separatorBefore: true,
          onClick: onOpenPluginManager,
        },
      ]}
    >
      <img src={appIconUrl} alt="FastShell" className="fs-brand-icon" draggable={false} />
      <div className="fs-brand-title">
        <strong>FastShell</strong>
        <span>{t("wb.subtitle")}</span>
      </div>
    </WorkbenchMenuButton>
  );
};

export interface WorkbenchTitleBarActionsProps {
  showSidebar: boolean;
  onToggleSidebar: () => void;
  onOpenQuickPalette: () => void;
  canUseTerminalTools: boolean;
  showTerminalTools: boolean;
  onToggleTerminalTools: () => void;
  hasActiveTransfers: boolean;
  onOpenTransferCenter: () => void;
  onOpenWorkspaces: () => void;
  layoutMode: "single" | "split" | "grid";
  onChangeLayoutMode: (mode: "single" | "split" | "grid") => void;
  focusedTab?: WorkspaceTab;
  canToggleInspector: boolean;
  effectiveShowInspector: boolean;
  showInspector: boolean;
  showInspectorTools: boolean;
  showInspectorSftp: boolean;
  onToggleInspector: () => void;
  onToggleInspectorTools: () => void;
  onToggleInspectorSftp: () => void;
  onResetLayout: () => void;
}

export const WorkbenchTitleBarActions: React.FC<WorkbenchTitleBarActionsProps> = ({
  showSidebar,
  onToggleSidebar,
  onOpenQuickPalette,
  canUseTerminalTools,
  showTerminalTools,
  onToggleTerminalTools,
  hasActiveTransfers,
  onOpenTransferCenter,
  onOpenWorkspaces,
  layoutMode,
  onChangeLayoutMode,
  focusedTab,
  canToggleInspector,
  effectiveShowInspector,
  showInspector,
  showInspectorTools,
  showInspectorSftp,
  onToggleInspector,
  onToggleInspectorTools,
  onToggleInspectorSftp,
  onResetLayout,
}) => {
  const { t } = useI18n();
  return (
    <div className="fs-topbar-actions">
      <button
        className={`fs-btn-icon ${showSidebar ? "active" : ""}`}
        title={t("wb.toggleSidebar")}
        onClick={onToggleSidebar}
      >
        <PanelLeft size={14} />
      </button>

      <button
        className="fs-toolbar-pill"
        title={t("wb.quickConnectFull")}
        onClick={onOpenQuickPalette}
      >
        <Search size={13} />
        <span>{t("wb.quickConnect")}</span>
      </button>

      {canUseTerminalTools && (
        <button
          className={`fs-toolbar-pill ${showTerminalTools ? "active" : ""}`}
          onClick={onToggleTerminalTools}
        >
          <SquareTerminal size={13} />
          <span>{t("wb.terminalTools")}</span>
        </button>
      )}

      <button
        className={`fs-btn-icon ${hasActiveTransfers ? "active" : ""}`}
        title={t("wb.transferCenter")}
        onClick={onOpenTransferCenter}
      >
        <ArrowUpDown size={14} />
      </button>

      <button className="fs-btn-icon" title={t("wb.workspaces")} onClick={onOpenWorkspaces}>
        <Layers size={14} />
      </button>

      <button
        className={`fs-btn-icon ${layoutMode === "split" ? "active" : ""}`}
        title={t("wb.splitHorizontal")}
        onClick={() => onChangeLayoutMode(layoutMode === "split" ? "single" : "split")}
      >
        <Columns2 size={14} />
      </button>

      <button
        className={`fs-btn-icon ${layoutMode === "grid" ? "active" : ""}`}
        title={t("wb.splitGrid")}
        onClick={() => onChangeLayoutMode(layoutMode === "grid" ? "single" : "grid")}
      >
        <LayoutGrid size={14} />
      </button>

      <div style={{ display: "flex", alignItems: "center", gap: 1 }}>
        <button
          className={`fs-btn-icon ${effectiveShowInspector ? "active" : ""}`}
          disabled={!canToggleInspector}
          title={t("wb.toggleInspector")}
          onClick={onToggleInspector}
        >
          <PanelRight size={14} />
        </button>

        {(!focusedTab ||
          focusedTab.kind === "localTerminal" ||
          focusedTab.kind === "ssh") && (
          <WorkbenchMenuButton
            ariaLabel={t("右栏布局")}
            align="right"
            className="fs-btn-icon"
            style={{ width: 19, height: 27 }}
            items={[
              {
                label: t("wb.inspectorTools"),
                checked: showInspector && showInspectorTools,
                onClick: onToggleInspectorTools,
              },
              {
                label: t("wb.inspectorSftp"),
                checked: showInspector && showInspectorSftp,
                onClick: onToggleInspectorSftp,
              },
              {
                label: t("wb.resetLayout"),
                separatorBefore: true,
                onClick: onResetLayout,
              },
            ]}
          >
            <ChevronDown size={10} />
          </WorkbenchMenuButton>
        )}
      </div>
    </div>
  );
};

export interface WorkbenchStatusBarProps {
  focusedTab?: WorkspaceTab;
  focusedProfile?: ConnectionProfile;
  dbCatalogByTab: Record<string, DbTabCatalogState>;
  recordingTab?: WorkspaceTab;
  onActivateRecordingTab: (tab: WorkspaceTab) => void;
  ctxMenu: WorkbenchContextMenuState | null;
  onCloseCtxMenu: () => void;
  toastText: string | null;
}

export const WorkbenchStatusBar: React.FC<WorkbenchStatusBarProps> = ({
  focusedTab,
  focusedProfile,
  dbCatalogByTab,
  recordingTab,
  onActivateRecordingTab,
  ctxMenu,
  onCloseCtxMenu,
  toastText,
}) => {
  const { t, hostLabel } = useI18n();

  return (
    <>
      <footer className="fs-statusbar">
        <div className="fs-status-left">
          {!focusedTab ? (
            <>
              <span className="fs-status-dot" />
              <span>{t("无活动会话")}</span>
            </>
          ) : focusedTab.kind === "localTerminal" || focusedTab.kind === "ssh" ? (
            <>
              <span className={`fs-status-dot ${focusedTab.connected ? "online" : ""}`} />
              <span>
                {focusedTab.connected
                  ? focusedTab.kind === "ssh"
                    ? t("common.connected")
                    : t("运行中")
                  : t("common.disconnected")}
              </span>
              <span className="fs-mono" style={{ fontSize: 10, color: "var(--fs-muted)" }}>
                {focusedTab.kind === "ssh" && focusedProfile
                  ? `${focusedProfile.user}@${focusedProfile.host}:${focusedProfile.port || 22} / UTF-8`
                  : `${hostLabel} / UTF-8`}
              </span>
            </>
          ) : focusedTab.kind === "database" ? (
            <>
              <span
                className={`fs-status-dot ${
                  dbCatalogByTab[focusedTab.id]?.session ? "online" : ""
                }`}
              />
              <span>
                {dbCatalogByTab[focusedTab.id]?.session
                  ? t("common.connected")
                  : t("common.disconnected")}
              </span>
              {focusedProfile && (
                <span>{t(ENGINE_TITLES[focusedProfile.engine] || focusedProfile.engine)}</span>
              )}
              {dbCatalogByTab[focusedTab.id]?.session?.database && (
                <span>{dbCatalogByTab[focusedTab.id]?.session?.database}</span>
              )}
            </>
          ) : focusedTab.kind === "api" ? (
            <>
              <Zap size={12} color="var(--fs-accent)" />
              <span>{focusedTab.apiRunning ? t("API · 请求进行中") : t("API 工作台")}</span>
            </>
          ) : focusedTab.kind === "plugins" ? (
            <span>{t("wb.pluginManager")}</span>
          ) : (
            <>
              <span className={`fs-status-dot ${focusedTab.connected ? "online" : ""}`} />
              <span>{(focusedProfile?.kind || focusedTab.kind).toUpperCase()}</span>
              {focusedProfile && (
                <span className="fs-mono" style={{ fontSize: 10 }}>
                  {focusedProfile.host}:{focusedProfile.port}
                </span>
              )}
            </>
          )}
        </div>

        <div className="fs-status-right">
          {recordingTab && (
            <button
              type="button"
              style={{
                background: "transparent",
                border: "none",
                color: "var(--fs-warning)",
                display: "inline-flex",
                alignItems: "center",
                gap: 4,
                fontSize: 11,
                cursor: "pointer",
              }}
              onClick={() => onActivateRecordingTab(recordingTab)}
            >
              <Video size={11} />
              <span>{t("终端录制")}</span>
            </button>
          )}
          <span
            style={{
              width: 1,
              height: 12,
              background: "var(--fs-track)",
              display: "inline-block",
            }}
          />
          <span style={{ fontSize: 10, color: "var(--fs-accent)" }}>FastShell</span>
        </div>
      </footer>

      {ctxMenu && (
        <div
          className="fs-ctx-menu"
          style={{ left: ctxMenu.x, top: ctxMenu.y }}
          onClick={(e) => e.stopPropagation()}
        >
          {ctxMenu.items.map((item, idx) => (
            <React.Fragment key={idx}>
              {item.separatorBefore && <div className="fs-ctx-sep" />}
              <button
                className={`fs-ctx-item ${item.danger ? "danger" : ""}`}
                disabled={item.disabled}
                onClick={() => {
                  onCloseCtxMenu();
                  item.run();
                }}
              >
                {item.label}
              </button>
            </React.Fragment>
          ))}
        </div>
      )}

      {toastText && <div className="fs-toast">{toastText}</div>}
    </>
  );
};

export interface WorkbenchOverlaysProps {
  connModalState: {
    initial?: ConnectionProfile | null;
    groupId?: string | null;
    kind?: ConnectionProfile["kind"] | null;
  } | null;
  onCloseConnModal: () => void;
  groupModalState: {
    mode: "create" | "subgroup" | "edit";
    group?: ConnectionGroup | null;
    parentId?: string | null;
  } | null;
  onCloseGroupModal: () => void;
  showQuickPalette: boolean;
  onCloseQuickPalette: () => void;
  showTransferCenter: boolean;
  onCloseTransferCenter: () => void;
  showWorkspacesModal: boolean;
  onCloseWorkspacesModal: () => void;
  showMigrationModal: boolean;
  onCloseMigrationModal: () => void;
  preferencesSection: SettingsSectionId | null;
  onClosePreferences: () => void;
  showAboutModal: boolean;
  onCloseAboutModal: () => void;
  confirmAlert: WorkbenchConfirmAlertState | null;
  onCloseConfirmAlert: () => void;
  profiles: ConnectionProfile[];
  onSetProfiles: React.Dispatch<React.SetStateAction<ConnectionProfile[]>>;
  groups: ConnectionGroup[];
  onSetGroups: React.Dispatch<React.SetStateAction<ConnectionGroup[]>>;
  plugins: PluginStatusItem[];
  onSetPlugins: React.Dispatch<React.SetStateAction<PluginStatusItem[]>>;
  transferJobs: TransferJobItem[];
  onSetTransferJobs: React.Dispatch<React.SetStateAction<TransferJobItem[]>>;
  workspaces: SavedWorkspaceLayout[];
  onSetWorkspaces: React.Dispatch<React.SetStateAction<SavedWorkspaceLayout[]>>;
  tabs: WorkspaceTab[];
  layoutMode: "single" | "split" | "grid";
  onRestoreWorkspace: (ws: SavedWorkspaceLayout) => void;
  settings: WorkbenchSettings;
  onSetSettings: React.Dispatch<React.SetStateAction<WorkbenchSettings>>;
  onOpenLocalTerminal: () => void;
  onNewConnection: () => void;
  onOpenProfileTab: (profile: ConnectionProfile) => void;
  onOpenPluginManagerTab: (cat: "database" | "messaging") => void;
  onToast: (msg: string) => void;
}

export const WorkbenchOverlays: React.FC<WorkbenchOverlaysProps> = ({
  connModalState,
  onCloseConnModal,
  groupModalState,
  onCloseGroupModal,
  showQuickPalette,
  onCloseQuickPalette,
  showTransferCenter,
  onCloseTransferCenter,
  showWorkspacesModal,
  onCloseWorkspacesModal,
  showMigrationModal,
  onCloseMigrationModal,
  preferencesSection,
  onClosePreferences,
  showAboutModal,
  onCloseAboutModal,
  confirmAlert,
  onCloseConfirmAlert,
  profiles,
  onSetProfiles,
  groups,
  onSetGroups,
  plugins,
  onSetPlugins,
  transferJobs,
  onSetTransferJobs,
  workspaces,
  onSetWorkspaces,
  tabs,
  layoutMode,
  onRestoreWorkspace,
  settings,
  onSetSettings,
  onOpenLocalTerminal,
  onNewConnection,
  onOpenProfileTab,
  onOpenPluginManagerTab,
  onToast,
}) => {
  const { t } = useI18n();
  return (
    <>
      {connModalState !== null && (
        <ConnectionModal
          initial={connModalState.initial}
          initialGroupId={connModalState.groupId}
          initialKind={connModalState.kind}
          groups={groups}
          sshProfiles={profiles.filter((p) => p.kind === "ssh")}
          plugins={plugins}
          onOpenPlugins={(cat) => onOpenPluginManagerTab(cat)}
          onPluginsChanged={onSetPlugins}
          onClose={onCloseConnModal}
          onSave={async (profile, password, passphrase) => {
            const updated = await Backend.saveProfile(profile, password, passphrase);
            onSetProfiles(updated);
            onOpenProfileTab(profile);
          }}
        />
      )}

      {groupModalState !== null && (
        <ConnectionGroupModal
          mode={groupModalState.mode}
          initialGroup={groupModalState.group}
          initialParentId={groupModalState.parentId}
          groups={groups}
          onClose={onCloseGroupModal}
          onSave={async (grp) => {
            const exists = groups.some((x) => x.id === grp.id);
            const next = exists
              ? groups.map((x) => (x.id === grp.id ? grp : x))
              : [...groups, grp];
            onSetGroups(next);
            await Backend.saveGroups(next);
          }}
        />
      )}

      {showQuickPalette && (
        <QuickConnectPalette
          profiles={profiles}
          groups={groups}
          onClose={onCloseQuickPalette}
          onOpenLocal={onOpenLocalTerminal}
          onNewConnection={onNewConnection}
          onSelectProfile={onOpenProfileTab}
        />
      )}

      {showTransferCenter && (
        <TransferCenterModal
          jobs={transferJobs}
          onClearHistory={() =>
            onSetTransferJobs((prev) =>
              prev.filter((j) => j.state === "running" || j.state === "queued")
            )
          }
          onCancelAll={() =>
            onSetTransferJobs((prev) =>
              prev.map((j) =>
                j.state === "running" || j.state === "queued"
                  ? { ...j, state: "cancelled" }
                  : j
              )
            )
          }
          onRemoveJob={(id) =>
            onSetTransferJobs((prev) => prev.filter((j) => j.id !== id))
          }
          onClose={onCloseTransferCenter}
        />
      )}

      {showWorkspacesModal && (
        <SavedWorkspacesModal
          workspaces={workspaces}
          onSaveCurrent={async (name) => {
            const next = [buildSavedWorkspaceLayout(name, layoutMode, tabs), ...workspaces];
            onSetWorkspaces(next);
            await Backend.saveWorkspaces(next);
          }}
          onRestore={onRestoreWorkspace}
          onDelete={async (id) => {
            const next = workspaces.filter((w) => w.id !== id);
            onSetWorkspaces(next);
            await Backend.saveWorkspaces(next);
          }}
          onClose={onCloseWorkspacesModal}
        />
      )}

      {showMigrationModal && (
        <ConnectionMigrationModal
          groups={groups}
          onImported={async (incomingProfiles, incomingGroups) => {
            if (incomingGroups && incomingGroups.length > 0) {
              const mergedGroups = mergeImportedGroups(groups, incomingGroups);
              onSetGroups(mergedGroups);
              await Backend.saveGroups(mergedGroups);
            }
            let latest = profiles;
            for (const p of incomingProfiles) {
              latest = await Backend.saveProfile(p);
            }
            onSetProfiles(latest);
            onToast(t("已导入连接配置"));
          }}
          onToast={onToast}
          onClose={onCloseMigrationModal}
        />
      )}

      {preferencesSection !== null && (
        <PreferencesModal
          settings={settings}
          initialSection={preferencesSection}
          onChange={onSetSettings}
          onSave={async (next, aiKey) => {
            onSetSettings(next);
            await Backend.saveSettings(next, aiKey);
          }}
          onClose={onClosePreferences}
        />
      )}

      {showAboutModal && <AboutFastShellModal onClose={onCloseAboutModal} />}

      {confirmAlert && (
        <WorkbenchConfirmAlert
          title={confirmAlert.title}
          message={confirmAlert.message}
          confirmLabel={confirmAlert.confirmLabel}
          danger={confirmAlert.danger}
          onCancel={onCloseConfirmAlert}
          onConfirm={() => {
            const fn = confirmAlert.run;
            onCloseConfirmAlert();
            fn();
          }}
        />
      )}
    </>
  );
};
