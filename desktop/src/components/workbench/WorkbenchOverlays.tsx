import React from "react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ApiLibraryState,
  ApiRequestModel,
  CommandSnippet,
  ConnectionGroup,
  ConnectionProfile,
  DbSavedQueryItem,
  EnvTierKind,
  PaneSlot,
  PluginStatusItem,
  SavedWorkspaceLayout,
  SplitNode,
  TransferJobItem,
  WorkbenchLayoutMode,
  WorkbenchSettings,
  WorkbenchTopologyPreset,
  WorkspaceTab,
} from "../../types";
import { ConnectionModal } from "../ConnectionModal";
import { SshKeyVaultModal } from "../terminal/SshKeyVaultModal";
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
} from "../WorkbenchChrome";
import {
  buildSavedWorkspaceLayout,
  mergeImportedGroups,
  type WorkbenchConfirmAlertState,
} from "./workbenchHelpers";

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
  onOpenMigrationModal: () => void;
  showSshKeyVault: boolean;
  onCloseSshKeyVault: () => void;
  onOpenSshKeyVault: () => void;
  preferencesSection: SettingsSectionId | null;
  onClosePreferences: () => void;
  onOpenPreferencesSection: (sec: SettingsSectionId) => void;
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
  apiLibrary: ApiLibraryState;
  snippets: CommandSnippet[];
  tabs: WorkspaceTab[];
  layoutMode: WorkbenchLayoutMode;
  splitTree?: SplitNode;
  colSplitRatio: number;
  rowSplitRatio: number;
  focusedPane: PaneSlot;
  onRestoreWorkspace: (ws: SavedWorkspaceLayout) => void;
  settings: WorkbenchSettings;
  onSetSettings: React.Dispatch<React.SetStateAction<WorkbenchSettings>>;
  onOpenLocalTerminal: () => void;
  onNewConnection: () => void;
  onOpenProfileTab: (profile: ConnectionProfile) => void;
  onActivateTab: (tab: WorkspaceTab) => void;
  onOpenApiRequestTab: (req: ApiRequestModel) => void;
  onOpenSavedSqlQuery: (item: DbSavedQueryItem) => void;
  onRunSnippetFromPalette: (snip: CommandSnippet) => void;
  onToggleTheme: () => void;
  onSwitchGlobalEnv?: (tier: EnvTierKind) => void;
  onApplySplitPreset?: (preset: WorkbenchTopologyPreset) => void;
  onOpenNetDiag?: () => void;
  onOpenIncidentPinboard?: () => void;
  onOpenFileSql?: () => void;
  onOpenPluginManagerTab: (cat: "database" | "messaging") => void;
  onCopySavedPassword: (profileId: string) => Promise<boolean>;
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
  onOpenMigrationModal,
  showSshKeyVault,
  onCloseSshKeyVault,
  onOpenSshKeyVault,
  preferencesSection,
  onClosePreferences,
  onOpenPreferencesSection,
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
  apiLibrary,
  snippets,
  tabs,
  layoutMode,
  splitTree,
  colSplitRatio,
  rowSplitRatio,
  focusedPane,
  onRestoreWorkspace,
  settings,
  onSetSettings,
  onOpenLocalTerminal,
  onNewConnection,
  onOpenProfileTab,
  onActivateTab,
  onOpenApiRequestTab,
  onOpenSavedSqlQuery,
  onRunSnippetFromPalette,
  onToggleTheme,
  onSwitchGlobalEnv,
  onApplySplitPreset,
  onOpenNetDiag,
  onOpenIncidentPinboard,
  onOpenFileSql,
  onOpenPluginManagerTab,
  onCopySavedPassword,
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
          k8sProfiles={profiles.filter((p) => p.kind === "kubernetes")}
          plugins={plugins}
          onOpenPlugins={(cat) => onOpenPluginManagerTab(cat)}
          onPluginsChanged={onSetPlugins}
          onCopySavedPassword={onCopySavedPassword}
          onClose={onCloseConnModal}
          onSave={async (profile, password, passphrase, connectNow) => {
            const updated = await Backend.saveProfile(
              profile,
              password,
              passphrase
            );
            onSetProfiles(updated);
            onToast(t("已保存连接配置"));
            if (connectNow) {
              const saved =
                updated.find((p) => p.id === profile.id) || profile;
              onOpenProfileTab(saved);
            }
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
          openTabs={tabs}
          workspaces={workspaces}
          apiLibrary={apiLibrary}
          snippets={snippets}
          onClose={onCloseQuickPalette}
          onOpenLocal={onOpenLocalTerminal}
          onNewConnection={onNewConnection}
          onSelectProfile={onOpenProfileTab}
          onActivateTab={onActivateTab}
          onRestoreWorkspace={onRestoreWorkspace}
          onOpenApiRequest={onOpenApiRequestTab}
          onOpenSavedSqlQuery={onOpenSavedSqlQuery}
          onRunSnippet={onRunSnippetFromPalette}
          onOpenSshKeyVault={onOpenSshKeyVault}
          onOpenMigrationCenter={onOpenMigrationModal}
          onOpenCloudSyncSettings={() => onOpenPreferencesSection("sync")}
          onToggleTheme={onToggleTheme}
          onSwitchGlobalEnv={onSwitchGlobalEnv}
          onApplySplitPreset={onApplySplitPreset}
          onOpenNetDiag={onOpenNetDiag}
          onOpenIncidentPinboard={onOpenIncidentPinboard}
          onOpenFileSql={onOpenFileSql}
        />
      )}

      <SshKeyVaultModal
        open={showSshKeyVault}
        profiles={profiles}
        openTabs={tabs}
        onClose={onCloseSshKeyVault}
        onStatusMessage={onToast}
      />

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
            const next = [
              buildSavedWorkspaceLayout(name, layoutMode, tabs, {
                splitTree,
                colSplitRatio,
                rowSplitRatio,
                activePane: focusedPane,
              }),
              ...workspaces,
            ];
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
          existingProfiles={profiles}
          onProfilesSynced={(nextProfiles, incomingGroups) => {
            onSetProfiles(nextProfiles);
            if (incomingGroups && incomingGroups.length > 0) {
              const mergedGroups = mergeImportedGroups(groups, incomingGroups);
              onSetGroups(mergedGroups);
              void Backend.saveGroups(mergedGroups);
            }
            onToast(t("已导入连接配置"));
          }}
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
