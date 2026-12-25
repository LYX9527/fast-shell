import React, { useCallback } from "react";
import { Backend } from "../../api";
import type {
  ApiLibraryState,
  CommandSnippet,
  ConnectionGroup,
  ConnectionProfile,
  DbSavedQueryItem,
  EnvTierKind,
  PaneSlot,
  WorkbenchLayoutMode,
  WorkbenchSettings,
  WorkspaceTab,
} from "../../types";
import type { SettingsSectionId } from "../WorkbenchChrome";
import { inferApiEnvTier } from "./envContextHelpers";
import {
  computeProjectEnvSwitchProposal,
  type ProjectEnvSwitchProposal,
} from "./ProjectEnvSwitchBanner";
import {
  useWorkbenchShortcuts,
  type DbTabCatalogState,
} from "./workbenchHelpers";

export function useAppShortcutsAndPalette({
  settings,
  platform,
  layoutMode,
  changeLayoutMode,
  tabs,
  setTabs,
  focusedTab,
  profiles,
  groups,
  apiLibrary,
  canToggleInspector,
  canUseTerminalTools,
  setShowQuickPalette,
  setConnModalState,
  setPreferencesSection,
  setShowSidebar,
  setShowInspector,
  setShowTerminalTools,
  setGlobalEnvFilter,
  setEnvSwitchProposal,
  setDbCatalogByTab,
  openLocalTerminalTab,
  openProfileTab,
  activateTab,
  closeTab,
  switchTabByIndexInFocusedPane,
  focusAdjacentPane,
  showToast,
  t,
}: {
  settings: WorkbenchSettings;
  platform: "windows" | "macos" | "linux";
  layoutMode: WorkbenchLayoutMode;
  changeLayoutMode: (mode: WorkbenchLayoutMode) => void;
  tabs: WorkspaceTab[];
  setTabs: React.Dispatch<React.SetStateAction<WorkspaceTab[]>>;
  focusedTab: WorkspaceTab | undefined;
  profiles: ConnectionProfile[];
  groups: ConnectionGroup[];
  apiLibrary: ApiLibraryState;
  canToggleInspector: boolean;
  canUseTerminalTools: boolean;
  setShowQuickPalette: React.Dispatch<React.SetStateAction<boolean>>;
  setConnModalState: React.Dispatch<
    React.SetStateAction<{
      initial?: ConnectionProfile | null;
      groupId?: string | null;
      kind?: ConnectionProfile["kind"] | null;
    } | null>
  >;
  setPreferencesSection: React.Dispatch<
    React.SetStateAction<SettingsSectionId | null>
  >;
  setShowSidebar: React.Dispatch<React.SetStateAction<boolean>>;
  setShowInspector: React.Dispatch<React.SetStateAction<boolean>>;
  setShowTerminalTools: React.Dispatch<React.SetStateAction<boolean>>;
  setGlobalEnvFilter: React.Dispatch<React.SetStateAction<EnvTierKind>>;
  setEnvSwitchProposal: React.Dispatch<
    React.SetStateAction<ProjectEnvSwitchProposal | null>
  >;
  setDbCatalogByTab: React.Dispatch<
    React.SetStateAction<Record<string, DbTabCatalogState>>
  >;
  openLocalTerminalTab: (pane?: PaneSlot) => void;
  openProfileTab: (profile: ConnectionProfile) => string;
  activateTab: (tab: WorkspaceTab) => void;
  closeTab: (tabId: string) => void;
  switchTabByIndexInFocusedPane: (index: number) => void;
  focusAdjacentPane: (delta: -1 | 1) => void;
  showToast: (msg: string) => void;
  t: (key: string, ...args: Array<string | number>) => string;
}) {
  useWorkbenchShortcuts({
    shortcutsJson: settings.shortcutsJson,
    platform,
    onToggleQuickPalette: () => setShowQuickPalette((v) => !v),
    onOpenLocalTerminal: () => openLocalTerminalTab(),
    onNewConnection: () => setConnModalState({ initial: null, groupId: null }),
    onOpenNewWindow: () => {
      void Backend.openDetachedWindow({ tabPayloadJson: "" }).catch((e) =>
        showToast(String(e))
      );
    },
    onTogglePreferences: () =>
      setPreferencesSection((prev) => (prev ? null : "general")),
    onCloseFocusedTab: () => {
      if (focusedTab) closeTab(focusedTab.id);
    },
    onSwitchTabIndex: switchTabByIndexInFocusedPane,
    onToggleSplit: () =>
      changeLayoutMode(layoutMode === "single" ? "split" : "single"),
    onToggleGrid: () =>
      changeLayoutMode(layoutMode === "grid" ? "split" : "grid"),
    onFocusAdjacentPane: focusAdjacentPane,
    onToggleSidebar: () => setShowSidebar((v) => !v),
    onToggleInspector: () => {
      if (canToggleInspector) setShowInspector((v) => !v);
    },
  });

  // CRITICAL FIX: Topbar Global ENV Switcher NEVER mutates profile.options.envTier on disk!
  // Instead it filters Sidebar, syncs linked API Environment, and checks Project Environment Matrix counterparts.
  const handleChangeGlobalEnvFilter = useCallback(
    (tier: EnvTierKind) => {
      setGlobalEnvFilter(tier);
      if (tier && apiLibrary.environments.length > 0) {
        const matchedApiEnv = apiLibrary.environments.find(
          (env) => inferApiEnvTier(env) === tier
        );
        if (matchedApiEnv) {
          setTabs((prev) =>
            prev.map((tb) =>
              tb.kind === "api" && tb.apiRequest
                ? {
                    ...tb,
                    apiRequest: {
                      ...tb.apiRequest,
                      environmentId: matchedApiEnv.id,
                    },
                  }
                : tb
            )
          );
        }
      }
      const proposal = computeProjectEnvSwitchProposal({
        targetEnv: tier,
        tabs,
        profiles,
        groups,
      });
      setEnvSwitchProposal(proposal);
    },
    [
      apiLibrary.environments,
      tabs,
      profiles,
      groups,
      setTabs,
      setGlobalEnvFilter,
      setEnvSwitchProposal,
    ]
  );

  const handleConfirmProjectEnvSwitch = useCallback(
    (proposal: ProjectEnvSwitchProposal) => {
      const mapByTab = new Map(
        proposal.pairs.map((p) => [p.tabId, p.toProfile])
      );
      setTabs((prev) =>
        prev.map((tb) => {
          const nextProf = mapByTab.get(tb.id);
          if (!nextProf) return tb;
          return {
            ...tb,
            profileId: nextProf.id,
            title: nextProf.name,
            icon: nextProf.icon,
            connected: false,
            terminalSessionId: undefined,
            dbSession: undefined,
            reconnectNonce: (tb.reconnectNonce || 0) + 1,
          };
        })
      );
      setEnvSwitchProposal(null);
      showToast(
        t(
          "env.matrixSwitchedToast",
          proposal.pairs.length,
          proposal.targetEnv.toUpperCase()
        )
      );
    },
    [setTabs, setEnvSwitchProposal, showToast, t]
  );

  const handleQuickChangeApiEnv = useCallback(
    (envId: string) => {
      if (!focusedTab || focusedTab.kind !== "api" || !focusedTab.apiRequest) {
        return;
      }
      setTabs((prev) =>
        prev.map((tb) =>
          tb.id === focusedTab.id && tb.apiRequest
            ? {
                ...tb,
                apiRequest: { ...tb.apiRequest, environmentId: envId },
              }
            : tb
        )
      );
    },
    [focusedTab, setTabs]
  );

  const handleOpenSavedSqlQueryFromPalette = useCallback(
    (item: DbSavedQueryItem) => {
      const targetTab =
        (item.profileId
          ? tabs.find(
              (tb) => tb.kind === "database" && tb.profileId === item.profileId
            )
          : undefined) ?? tabs.find((tb) => tb.kind === "database");

      let targetTabId = targetTab?.id || "";
      if (targetTab) {
        activateTab(targetTab);
      } else if (item.profileId) {
        const prof = profiles.find((p) => p.id === item.profileId);
        if (prof) {
          targetTabId = openProfileTab(prof);
        }
      }
      if (!targetTabId) {
        showToast(t("lens.noOpenDbTab"));
        return;
      }
      setDbCatalogByTab((prev) => ({
        ...prev,
        [targetTabId]: {
          ...(prev[targetTabId] ?? {
            session: null,
            databases: [],
            objectsByDb: {},
          }),
          action: {
            kind: "openSavedQuery",
            payload: item.sql,
            fieldHint: item.name,
            nonce: Date.now(),
          },
        },
      }));
    },
    [
      tabs,
      profiles,
      activateTab,
      openProfileTab,
      setDbCatalogByTab,
      showToast,
      t,
    ]
  );

  const handleRunSnippetFromPalette = useCallback(
    (snip: CommandSnippet) => {
      const hasParams = /\{\{\s*[^}]+\s*\}\}/.test(snip.command);
      if (
        focusedTab &&
        focusedTab.terminalSessionId &&
        focusedTab.connected &&
        !hasParams
      ) {
        void Backend.writeTerminal(
          focusedTab.terminalSessionId,
          snip.command.endsWith("\n") ? snip.command : `${snip.command}\r`
        );
      } else if (canUseTerminalTools) {
        setShowTerminalTools(true);
      } else {
        void navigator.clipboard.writeText(snip.command);
        showToast(t("common.copied"));
      }
    },
    [focusedTab, canUseTerminalTools, setShowTerminalTools, showToast, t]
  );

  return {
    handleChangeGlobalEnvFilter,
    handleConfirmProjectEnvSwitch,
    handleQuickChangeApiEnv,
    handleOpenSavedSqlQueryFromPalette,
    handleRunSnippetFromPalette,
  };
}
