import React, { useCallback, useEffect, useMemo, useState } from "react";
import { Backend, isTauriRuntime } from "./api";
import { createDefaultApiLibrary } from "./components/ApiWorkbenchPane";
import type { VectorInspectedCollection } from "./components/VectorApiDesktopPanes";
import {
  type SettingsSectionId,
  useWorkbenchWindowFrame,
  WorkbenchTitleBar,
  WorkbenchWindowResizeHandles,
} from "./components/WorkbenchChrome";
import { AppGlobalModals } from "./components/workbench/AppGlobalModals";
import { resolveTabEnvTier } from "./components/workbench/envContextHelpers";
import {
  ProjectEnvSwitchBanner,
  type ProjectEnvSwitchProposal,
} from "./components/workbench/ProjectEnvSwitchBanner";
import { SmartEntityLensContext } from "./components/workbench/smartEntityLens";
import {
  useAppBootstrapAndEvents,
  useAppGlobalContextMenu,
  useAppSmartEntityLens,
} from "./components/workbench/useAppEffectsAndLens";
import { useAppShortcutsAndPalette } from "./components/workbench/useAppShortcutsAndPalette";
import { useCloudAutoSync } from "./components/workbench/useCloudAutoSync";
import { useConcealedClipboard } from "./components/workbench/useConcealedClipboard";
import { useWorkbenchTabsAndSplits } from "./components/workbench/useWorkbenchTabsAndSplits";
import { WorkbenchConnectionSidebar } from "./components/workbench/WorkbenchConnectionSidebar";
import { WorkbenchRightInspector } from "./components/workbench/WorkbenchRightInspector";
import {
  WorkbenchStageLayout,
  WorkbenchTitleBarTabs,
} from "./components/workbench/WorkbenchStageLayout";
import {
  WorkbenchStatusBar,
  WorkbenchTitleBarActions,
  WorkbenchTitleBarBrand,
} from "./components/workbench/WorkbenchStatusBar";
import {
  canToggleWorkbenchInspector,
  useSshInspectorTelemetry,
  useWorkbenchThemeSync,
  type DbTabCatalogState,
  type WorkbenchConfirmAlertState,
  type WorkbenchContextMenuState,
} from "./components/workbench/workbenchHelpers";
import { formatLocalized, I18nContext } from "./i18n";
import type {
  ApiLibraryState,
  CommandSnippet,
  ConnectionGroup,
  ConnectionProfile,
  DbColumnInfo,
  DbDdlInfo,
  DbObjectEntry,
  EnvTierKind,
  PluginStatusItem,
  SavedWorkspaceLayout,
  TransferJobItem,
  WorkbenchSettings,
} from "./types";

const TOAST_AUTO_DISMISS_MS = 1750;

export const App: React.FC = () => {
  const winFrame = useWorkbenchWindowFrame();
  const [platform, setPlatform] = useState<"windows" | "macos" | "linux">("windows");
  const [settings, setSettings] = useState<WorkbenchSettings>({
    theme: "dark",
    language: "zh-Hans",
    terminalFontSize: 13,
    defaultShell: "",
    aiEndpoint: "https://api.openai.com/v1",
    aiModel: "gpt-4o-mini",
  });

  const [profiles, setProfiles] = useState<ConnectionProfile[]>([]);
  const [groups, setGroups] = useState<ConnectionGroup[]>([]);
  const [workspaces, setWorkspaces] = useState<SavedWorkspaceLayout[]>([]);
  const [snippets, setSnippets] = useState<CommandSnippet[]>([]);
  const [plugins, setPlugins] = useState<PluginStatusItem[]>([]);
  const [apiLibrary, setApiLibrary] = useState<ApiLibraryState>(() =>
    createDefaultApiLibrary("我的请求")
  );
  const [transferJobs, setTransferJobs] = useState<TransferJobItem[]>([]);

  // 1:1 Layout & Resizable Chrome State
  const [showSidebar, setShowSidebar] = useState(true);
  const [sidebarWidth, setSidebarWidth] = useState(205);
  const [showInspector, setShowInspector] = useState(true);
  const [inspectorWidth, setInspectorWidth] = useState(271);
  const [showInspectorTools, setShowInspectorTools] = useState(true);
  const [showInspectorSftp, setShowInspectorSftp] = useState(true);
  const [showTerminalTools, setShowTerminalTools] = useState(false);

  // Shared Left Sidebar Expansion & Selection State
  const [expandedConnections, setExpandedConnections] = useState<
    Record<string, boolean>
  >({});
  const [expandedDatabases, setExpandedDatabases] = useState<
    Record<string, boolean>
  >({});
  const [selectedSidebarId, setSelectedSidebarId] = useState<string>("");
  const [previewedProfileId, setPreviewedProfileId] = useState<string | null>(
    null
  );

  // Per-Tab Live Multi-Catalog State & Cross-Pane Jump Targets
  const [dbCatalogByTab, setDbCatalogByTab] = useState<
    Record<string, DbTabCatalogState>
  >({});
  const [redisJumpByTab, setRedisJumpByTab] = useState<
    Record<string, { key: string; nonce: number }>
  >({});
  const [kafkaJumpByTab, setKafkaJumpByTab] = useState<
    Record<string, { value: string; fieldHint?: string; nonce: number }>
  >({});

  // Per-Tab Isolated Right Inspector Metadata State (eliminates split-screen cross-talk!)
  const [inspectedDbByTab, setInspectedDbByTab] = useState<
    Record<
      string,
      {
        object: DbObjectEntry | null;
        columns: DbColumnInfo[];
        ddl: DbDdlInfo | null;
      }
    >
  >({});
  const [inspectedVdbByTab, setInspectedVdbByTab] = useState<
    Record<string, VectorInspectedCollection | null>
  >({});

  // Modals, Context Menus & Toast
  const [connModalState, setConnModalState] = useState<{
    initial?: ConnectionProfile | null;
    groupId?: string | null;
    kind?: ConnectionProfile["kind"] | null;
  } | null>(null);
  const [groupModalState, setGroupModalState] = useState<{
    mode: "create" | "subgroup" | "edit";
    group?: ConnectionGroup | null;
    parentId?: string | null;
  } | null>(null);
  const [showQuickPalette, setShowQuickPalette] = useState(false);
  const [showTransferCenter, setShowTransferCenter] = useState(false);
  const [showWorkspacesModal, setShowWorkspacesModal] = useState(false);
  const [showMigrationModal, setShowMigrationModal] = useState(false);
  const [showSshKeyVault, setShowSshKeyVault] = useState(false);
  const [preferencesSection, setPreferencesSection] =
    useState<SettingsSectionId | null>(null);
  const [showAboutModal, setShowAboutModal] = useState(false);
  const [globalEnvFilter, setGlobalEnvFilter] = useState<EnvTierKind>("");
  const [envSwitchProposal, setEnvSwitchProposal] =
    useState<ProjectEnvSwitchProposal | null>(null);
  const [showNetDiag, setShowNetDiag] = useState(false);
  const [showIncidentPinboard, setShowIncidentPinboard] = useState(false);
  const [hostOpsSession, setHostOpsSession] = useState<{
    sshSessionId: number;
    hostName: string;
  } | null>(null);
  const [inspectorTopTab, setInspectorTopTab] = useState<
    "details" | "forwards" | "docker"
  >("details");
  const [confirmAlert, setConfirmAlert] =
    useState<WorkbenchConfirmAlertState | null>(null);
  const [ctxMenu, setCtxMenu] = useState<WorkbenchContextMenuState | null>(
    null
  );
  const [toastText, setToastText] = useState<string | null>(null);

  const showToast = useCallback((msg: string) => setToastText(msg), []);

  useEffect(() => {
    if (!toastText) return;
    const timer = setTimeout(() => setToastText(null), TOAST_AUTO_DISMISS_MS);
    return () => clearTimeout(timer);
  }, [toastText]);

  const t = useMemo(
    () => (key: string, ...args: Array<string | number>) =>
      formatLocalized(settings.language, key, ...args),
    [settings.language]
  );

  const hostLabel = useMemo(
    () => t(platform === "macos" ? "wb.thisMac" : "wb.thisPc"),
    [platform, t]
  );

  const { copySavedProfilePassword } = useConcealedClipboard({
    t,
    onToast: showToast,
  });

  const handleClosedTabIds = useCallback((closedIds: string[]) => {
    if (closedIds.length === 0) return;
    const removeKeys = <T,>(prev: Record<string, T>): Record<string, T> => {
      let changed = false;
      const next = { ...prev };
      for (const id of closedIds) {
        if (id in next) {
          delete next[id];
          changed = true;
        }
      }
      return changed ? next : prev;
    };
    setInspectedDbByTab(removeKeys);
    setInspectedVdbByTab(removeKeys);
    setDbCatalogByTab(removeKeys);
    setRedisJumpByTab(removeKeys);
    setKafkaJumpByTab(removeKeys);
  }, []);

  const {
    splitTree,
    leafPanes,
    layoutMode,
    changeLayoutMode,
    applySplitPreset,
    splitPaneInDirection,
    closePaneInTree,
    updateTreeSplitRatio,
    focusedPane,
    setFocusedPane,
    colSplitRatio,
    setColSplitRatio,
    rowSplitRatio,
    setRowSplitRatio,
    tabs,
    setTabs,
    recentItem,
    recentProfileIds,
    focusedTab,
    getActiveTabInPane,
    activateTab,
    openLocalTerminalTab,
    openPluginManagerTab,
    openApiRequestTab,
    openLogStreamTab,
    openFileSqlTab,
    openProfileTab,
    closeTab,
    moveOrSplitTabToPane,
    reorderTab,
    buildTabContextMenuItems,
    restoreSavedWorkspace,
    switchTabByIndexInFocusedPane,
    focusAdjacentPane,
    draggingTab,
    setDraggingTab,
  } = useWorkbenchTabsAndSplits({
    profiles,
    t,
    onSelectSidebarId: setSelectedSidebarId,
    onSetPreviewedProfileId: setPreviewedProfileId,
    onSetExpandedConnections: setExpandedConnections,
    onSetConfirmAlert: setConfirmAlert,
    onCloseTabIds: handleClosedTabIds,
    onToast: showToast,
  });

  // Persist inspector & SFTP visibility/hidden-files settings changes
  const persistSettingsPatch = useCallback(
    (patch: Partial<WorkbenchSettings>) => {
      setSettings((prev) => {
        const next = { ...prev, ...patch };
        if (isTauriRuntime()) {
          void Backend.saveSettings(next).catch(() => {});
        }
        return next;
      });
    },
    []
  );

  useAppGlobalContextMenu({
    platform,
    t,
    showToast,
    setCtxMenu,
  });

  useAppBootstrapAndEvents({
    apiLibrary,
    workspaces,
    focusedTab,
    setPlatform,
    setSettings,
    setShowInspectorTools,
    setShowInspectorSftp,
    setSnippets,
    setPlugins,
    setGroups,
    setProfiles,
    setWorkspaces,
    setApiLibrary,
    setHostOpsSession,
    setShowIncidentPinboard,
    setShowNetDiag,
    persistSettingsPatch,
    openApiRequestTab,
    openLogStreamTab,
    openFileSqlTab,
    showToast,
    t,
  });

  // Clear previewedProfileId automatically once its tab connects
  useEffect(() => {
    if (
      previewedProfileId &&
      focusedTab?.profileId === previewedProfileId &&
      focusedTab.connected
    ) {
      setPreviewedProfileId(null);
    }
  }, [previewedProfileId, focusedTab?.profileId, focusedTab?.connected]);

  useWorkbenchThemeSync(settings.theme);

  const focusedProfile = useMemo(
    () =>
      focusedTab?.profileId
        ? profiles.find((p) => p.id === focusedTab.profileId)
        : undefined,
    [focusedTab?.profileId, profiles]
  );
  const previewedProfile = useMemo(
    () =>
      previewedProfileId
        ? profiles.find((p) => p.id === previewedProfileId) ?? null
        : null,
    [previewedProfileId, profiles]
  );

  const canToggleInspector = useMemo(
    () => canToggleWorkbenchInspector(focusedTab),
    [focusedTab]
  );
  const effectiveShowInspector = showInspector && canToggleInspector;

  const canUseTerminalTools = Boolean(
    focusedTab &&
      (focusedTab.kind === "ssh" ||
        focusedTab.kind === "localTerminal" ||
        focusedTab.kind === "dockerExec" ||
        focusedTab.kind === "mosh" ||
        focusedTab.kind === "telnet" ||
        focusedTab.kind === "serial") &&
      focusedTab.connected
  );

  useEffect(() => {
    if (!canUseTerminalTools && showTerminalTools) {
      setShowTerminalTools(false);
    }
  }, [canUseTerminalTools, showTerminalTools]);

  const shouldPollSshTelemetry =
    (effectiveShowInspector &&
      showInspectorTools &&
      inspectorTopTab === "details") ||
    Boolean(hostOpsSession);

  const { sshMetrics, sshFacts } = useSshInspectorTelemetry(
    focusedTab,
    shouldPollSshTelemetry
  );

  const {
    handleChangeGlobalEnvFilter,
    handleConfirmProjectEnvSwitch,
    handleQuickChangeApiEnv,
    handleOpenSavedSqlQueryFromPalette,
    handleRunSnippetFromPalette,
  } = useAppShortcutsAndPalette({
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
  });

  const activeDbInspector = focusedTab?.id
    ? inspectedDbByTab[focusedTab.id]
    : undefined;
  const inspectedDbObject = activeDbInspector?.object ?? null;
  const inspectorColumns = activeDbInspector?.columns ?? [];
  const inspectorDdl = activeDbInspector?.ddl ?? null;
  const inspectedVdb = focusedTab?.id
    ? inspectedVdbByTab[focusedTab.id] ?? null
    : null;

  const handleInspectVdbCollection = useCallback(
    (tabId: string, detail: VectorInspectedCollection | null) => {
      setInspectedVdbByTab((prev) => ({
        ...prev,
        [tabId]: detail,
      }));
    },
    []
  );

  const handleSelectDbObjectForInspector = useCallback(
    async (
      tabId: string,
      sessionId: number | null,
      obj: DbObjectEntry | null
    ) => {
      if (!tabId) return;
      if (!sessionId || !obj) {
        setInspectedDbByTab((prev) => ({
          ...prev,
          [tabId]: { object: obj, columns: [], ddl: null },
        }));
        return;
      }
      setInspectedDbByTab((prev) => ({
        ...prev,
        [tabId]: {
          object: obj,
          columns:
            prev[tabId]?.object?.handle === obj.handle
              ? prev[tabId]?.columns ?? []
              : [],
          ddl:
            prev[tabId]?.object?.handle === obj.handle
              ? prev[tabId]?.ddl ?? null
              : null,
        },
      }));
      try {
        const [cols, ddl] = await Promise.all([
          Backend.dbGetColumns(sessionId, obj.handle).catch(() => []),
          Backend.dbGetDdl(sessionId, obj.handle).catch(() => null),
        ]);
        setInspectedDbByTab((prev) => {
          if (prev[tabId]?.object?.handle !== obj.handle) return prev;
          return {
            ...prev,
            [tabId]: { object: obj, columns: cols, ddl },
          };
        });
      } catch {
        // ignore transient metadata error
      }
    },
    []
  );

  const { probeInSql, locateInRedis, smartLensValue } = useAppSmartEntityLens({
    tabs,
    setTabs,
    focusedTab,
    layoutMode,
    apiLibrary,
    setApiLibrary,
    dbCatalogByTab,
    setDbCatalogByTab,
    setRedisJumpByTab,
    setKafkaJumpByTab,
    activateTab,
    showToast,
    t,
  });

  const handleCrossPaneFilterSql = (val: string) =>
    probeInSql({ value: val });

  const handleCrossPaneLocateRedis = (key: string) =>
    locateInRedis({ value: key });

  const activeEnvTier = useMemo(
    () =>
      resolveTabEnvTier(
        focusedTab,
        profiles,
        groups,
        apiLibrary.environments
      ),
    [focusedTab, profiles, groups, apiLibrary.environments]
  );

  const syncMutationFingerprint = useMemo(
    () =>
      `${profiles.length}:${profiles.map((p) => p.updatedAt).join(",")}|${
        groups.length
      }|${snippets.length}|${workspaces.length}|${
        apiLibrary.collections.length
      }:${apiLibrary.environments.length}`,
    [profiles, groups.length, snippets.length, workspaces.length, apiLibrary]
  );

  const { syncState } = useCloudAutoSync({
    mutationFingerprint: syncMutationFingerprint,
    buildExtraStateJson: () =>
      JSON.stringify({ apiLibrary, workspaces }),
    onPulledState: () => {
      window.dispatchEvent(new CustomEvent("fastshell:extra-state-restored"));
    },
  });

  const recordingTab = useMemo(() => tabs.find((x) => x.recording), [tabs]);

  return (
    <I18nContext.Provider
      value={{ lang: settings.language, platform, t, hostLabel }}
    >
      <SmartEntityLensContext.Provider value={smartLensValue}>
        <div
          className={`fs-workbench is-frameless ${
            winFrame.isMaximized ? "is-maximized" : ""
          } ${winFrame.isWindowFocused ? "" : "is-window-blurred"}`}
          onClick={() => setCtxMenu(null)}
        >
          <WorkbenchWindowResizeHandles
            isMaximized={winFrame.isMaximized}
            onStartResize={winFrame.startResize}
          />

          <WorkbenchTitleBar
            isMaximized={winFrame.isMaximized}
            onMinimize={winFrame.minimize}
            onToggleMaximize={winFrame.toggleMaximize}
            onClose={winFrame.close}
            brand={
              <WorkbenchTitleBarBrand
                showSidebar={showSidebar}
                sidebarWidth={sidebarWidth}
                onShowAbout={() => setShowAboutModal(true)}
                onOpenPreferences={() => setPreferencesSection("general")}
                onNewConnection={() =>
                  setConnModalState({ initial: null, groupId: null })
                }
                onNewLocalTerminal={() => openLocalTerminalTab()}
                onOpenPluginManager={() => openPluginManagerTab("database")}
              />
            }
            tabs={
              <WorkbenchTitleBarTabs
                layoutMode={layoutMode}
                tabs={tabs}
                profiles={profiles}
                groups={groups}
                apiEnvironments={apiLibrary.environments}
                focusedTabId={focusedTab?.id}
                draggingTab={draggingTab}
                onSetDraggingTab={setDraggingTab}
                onActivateTab={activateTab}
                onCloseTab={closeTab}
                onMoveOrSplitTab={moveOrSplitTabToPane}
                onReorderTab={reorderTab}
                buildTabContextMenuItems={buildTabContextMenuItems}
                onOpenLocalTerminalTab={(pane) => openLocalTerminalTab(pane)}
                onSetCtxMenu={setCtxMenu}
              />
            }
            actions={
              <WorkbenchTitleBarActions
                windowWidth={winFrame.windowWidth}
                showSidebar={showSidebar}
                onToggleSidebar={() => setShowSidebar((v) => !v)}
                onOpenQuickPalette={() => setShowQuickPalette(true)}
                globalEnvFilter={globalEnvFilter}
                onChangeGlobalEnvFilter={handleChangeGlobalEnvFilter}
                activeEnvTier={activeEnvTier}
                focusedProfile={focusedProfile}
                apiEnvironments={apiLibrary.environments}
                onQuickChangeApiEnv={handleQuickChangeApiEnv}
                canUseTerminalTools={canUseTerminalTools}
                showTerminalTools={showTerminalTools}
                onToggleTerminalTools={() => setShowTerminalTools((v) => !v)}
                hasActiveTransfers={transferJobs.some(
                  (j) => j.state === "running" || j.state === "queued"
                )}
                onOpenTransferCenter={() => setShowTransferCenter(true)}
                onOpenWorkspaces={() => setShowWorkspacesModal(true)}
                onOpenNetDiag={() => setShowNetDiag(true)}
                onOpenIncidentPinboard={() => setShowIncidentPinboard(true)}
                layoutMode={layoutMode}
                paneCount={leafPanes.length}
                onChangeLayoutMode={changeLayoutMode}
                onSelectSplitPreset={applySplitPreset}
                onSplitFocusedPane={(dir) =>
                  splitPaneInDirection(focusedPane, dir)
                }
                onCloseFocusedPane={() => closePaneInTree(focusedPane)}
                focusedTab={focusedTab}
                canToggleInspector={canToggleInspector}
                effectiveShowInspector={effectiveShowInspector}
                showInspector={showInspector}
                showInspectorTools={showInspectorTools}
                showInspectorSftp={showInspectorSftp}
                onToggleInspector={() => setShowInspector((v) => !v)}
                onToggleInspectorTools={() => {
                  setShowInspector(true);
                  setShowInspectorTools((v) => {
                    const next = !showInspectorSftp ? true : !v;
                    persistSettingsPatch({ inspectorToolsEnabled: next });
                    return next;
                  });
                }}
                onToggleInspectorSftp={() => {
                  setShowInspector(true);
                  setShowInspectorSftp((v) => {
                    const next = !showInspectorTools ? true : !v;
                    persistSettingsPatch({ inspectorSftpEnabled: next });
                    return next;
                  });
                }}
                onResetLayout={() => {
                  setShowSidebar(true);
                  setSidebarWidth(205);
                  setShowInspector(true);
                  setInspectorWidth(271);
                  setShowInspectorTools(true);
                  setShowInspectorSftp(true);
                  persistSettingsPatch({
                    inspectorToolsEnabled: true,
                    inspectorSftpEnabled: true,
                  });
                }}
              />
            }
          />

          {envSwitchProposal && (
            <ProjectEnvSwitchBanner
              proposal={envSwitchProposal}
              onConfirmSwitch={handleConfirmProjectEnvSwitch}
              onDismiss={() => setEnvSwitchProposal(null)}
            />
          )}

          <div className="fs-body">
            <WorkbenchConnectionSidebar
              showSidebar={showSidebar}
              sidebarWidth={sidebarWidth}
              onChangeSidebarWidth={setSidebarWidth}
              globalEnvFilter={globalEnvFilter}
              recentProfileIds={recentProfileIds}
              isWindowFocused={winFrame.isWindowFocused}
              profiles={profiles}
              onSetProfiles={setProfiles}
              groups={groups}
              onSetGroups={setGroups}
              tabs={tabs}
              focusedTab={focusedTab}
              selectedSidebarId={selectedSidebarId}
              onSelectSidebarId={setSelectedSidebarId}
              onSetPreviewedProfileId={setPreviewedProfileId}
              expandedConnections={expandedConnections}
              onSetExpandedConnections={setExpandedConnections}
              expandedDatabases={expandedDatabases}
              onSetExpandedDatabases={setExpandedDatabases}
              dbCatalogByTab={dbCatalogByTab}
              onSetDbCatalogByTab={setDbCatalogByTab}
              inspectedDbObject={inspectedDbObject}
              onSelectDbObjectForInspector={handleSelectDbObjectForInspector}
              onActivateTab={activateTab}
              onOpenProfileTab={openProfileTab}
              onOpenLocalTerminalTab={openLocalTerminalTab}
              onOpenApiRequestTab={openApiRequestTab}
              onOpenFileSqlTab={() => openFileSqlTab([])}
              onOpenPluginManagerTab={openPluginManagerTab}
              onOpenConnModal={setConnModalState}
              onOpenGroupModal={setGroupModalState}
              onOpenMigrationModal={() => setShowMigrationModal(true)}
              onCopySavedPassword={copySavedProfilePassword}
              onToast={showToast}
              onSetConfirmAlert={setConfirmAlert}
              onSetCtxMenu={setCtxMenu}
            />

            <WorkbenchStageLayout
              layoutMode={layoutMode}
              splitTree={splitTree}
              leafPanes={leafPanes}
              onUpdateTreeSplitRatio={updateTreeSplitRatio}
              onSplitPane={splitPaneInDirection}
              onCloseSplitPane={closePaneInTree}
              focusedPane={focusedPane}
              onFocusPane={setFocusedPane}
              colSplitRatio={colSplitRatio}
              onChangeColSplitRatio={setColSplitRatio}
              rowSplitRatio={rowSplitRatio}
              onChangeRowSplitRatio={setRowSplitRatio}
              tabs={tabs}
              onSetTabs={setTabs}
              focusedTab={focusedTab}
              getActiveTabInPane={getActiveTabInPane}
              profiles={profiles}
              groups={groups}
              settings={settings}
              snippets={snippets}
              onSetSnippets={setSnippets}
              plugins={plugins}
              onSetPlugins={setPlugins}
              apiLibrary={apiLibrary}
              onSetApiLibrary={setApiLibrary}
              recentItem={recentItem}
              recentProfileIds={recentProfileIds}
              showTerminalTools={showTerminalTools}
              onCloseTerminalTools={() => setShowTerminalTools(false)}
              dbCatalogByTab={dbCatalogByTab}
              onSetDbCatalogByTab={setDbCatalogByTab}
              onSetExpandedDatabases={setExpandedDatabases}
              redisJumpByTab={redisJumpByTab}
              kafkaJumpByTab={kafkaJumpByTab}
              onInspectVdbCollection={handleInspectVdbCollection}
              onSelectDbObjectForInspector={handleSelectDbObjectForInspector}
              draggingTab={draggingTab}
              onSetDraggingTab={setDraggingTab}
              onActivateTab={activateTab}
              onCloseTab={closeTab}
              onMoveOrSplitTab={moveOrSplitTabToPane}
              onReorderTab={reorderTab}
              buildTabContextMenuItems={buildTabContextMenuItems}
              onOpenLocalTerminalTab={(pane) => openLocalTerminalTab(pane)}
              onOpenProfileTab={openProfileTab}
              onOpenApiRequestTab={openApiRequestTab}
              onOpenLogStreamTab={openLogStreamTab}
              onOpenNetDiag={() => setShowNetDiag(true)}
              onOpenPluginManagerTab={openPluginManagerTab}
              onNewConnection={() =>
                setConnModalState({ initial: null, groupId: null })
              }
              onEditProfile={(p) => setConnModalState({ initial: p })}
              onOpenQuickPalette={() => setShowQuickPalette(true)}
              onCrossPaneFilterSql={handleCrossPaneFilterSql}
              onCrossPaneLocateRedis={handleCrossPaneLocateRedis}
              onSetCtxMenu={setCtxMenu}
              onShowToast={showToast}
            />

            <WorkbenchRightInspector
              effectiveShowInspector={effectiveShowInspector}
              isOverlayMode={winFrame.windowWidth < 840}
              onCloseOverlay={() => setShowInspector(false)}
              inspectorWidth={inspectorWidth}
              onChangeInspectorWidth={setInspectorWidth}
              focusedTab={focusedTab}
              focusedProfile={focusedProfile}
              previewedProfile={previewedProfile}
              groups={groups}
              showInspectorTools={showInspectorTools}
              showInspectorSftp={showInspectorSftp}
              onCloseInspectorTools={() => {
                setShowInspectorTools(false);
                persistSettingsPatch({ inspectorToolsEnabled: false });
              }}
              sshMetrics={sshMetrics}
              sshFacts={sshFacts}
              onConnectPreview={(p) => openProfileTab(p)}
              onEditProfile={(p) => setConnModalState({ initial: p })}
              onReconnectTab={(tb) => {
                setTabs((prev) =>
                  prev.map((x) =>
                    x.id === tb.id
                      ? {
                          ...x,
                          connected: false,
                          reconnectNonce: (x.reconnectNonce || 0) + 1,
                        }
                      : x
                  )
                );
              }}
              onCloseTab={closeTab}
              onRecordTransfer={(job) =>
                setTransferJobs((prev) => {
                  const exists = prev.some((x) => x.id === job.id);
                  return exists
                    ? prev.map((x) => (x.id === job.id ? job : x))
                    : [job, ...prev];
                })
              }
              onInspectorTopTabChange={setInspectorTopTab}
              onCopySavedPassword={copySavedProfilePassword}
              inspectedDbObject={inspectedDbObject}
              inspectorColumns={inspectorColumns}
              inspectorDdl={inspectorDdl}
              dbCatalogByTab={dbCatalogByTab}
              onSetDbCatalogByTab={setDbCatalogByTab}
              inspectedVdb={inspectedVdb}
              onToast={showToast}
            />
          </div>

          <WorkbenchStatusBar
            focusedTab={focusedTab}
            focusedProfile={focusedProfile}
            dbCatalogByTab={dbCatalogByTab}
            recordingTab={recordingTab}
            onActivateRecordingTab={(tb) => {
              activateTab(tb);
              setShowTerminalTools(true);
            }}
            syncState={syncState}
            onOpenCloudSyncSettings={() => setPreferencesSection("sync")}
            ctxMenu={ctxMenu}
            onCloseCtxMenu={() => setCtxMenu(null)}
            toastText={toastText}
          />

          <AppGlobalModals
            focusedProfile={focusedProfile}
            hostOpsSession={hostOpsSession}
            onCloseHostOps={() => setHostOpsSession(null)}
            sshMetrics={sshMetrics}
            sshFacts={sshFacts}
            showNetDiag={showNetDiag}
            onCloseNetDiag={() => setShowNetDiag(false)}
            showIncidentPinboard={showIncidentPinboard}
            onCloseIncidentPinboard={() => setShowIncidentPinboard(false)}
            connModalState={connModalState}
            onCloseConnModal={() => setConnModalState(null)}
            groupModalState={groupModalState}
            onCloseGroupModal={() => setGroupModalState(null)}
            showQuickPalette={showQuickPalette}
            onCloseQuickPalette={() => setShowQuickPalette(false)}
            showTransferCenter={showTransferCenter}
            onCloseTransferCenter={() => setShowTransferCenter(false)}
            showWorkspacesModal={showWorkspacesModal}
            onCloseWorkspacesModal={() => setShowWorkspacesModal(false)}
            showMigrationModal={showMigrationModal}
            onCloseMigrationModal={() => setShowMigrationModal(false)}
            onOpenMigrationModal={() => setShowMigrationModal(true)}
            showSshKeyVault={showSshKeyVault}
            onCloseSshKeyVault={() => setShowSshKeyVault(false)}
            onOpenSshKeyVault={() => setShowSshKeyVault(true)}
            preferencesSection={preferencesSection}
            onClosePreferences={() => setPreferencesSection(null)}
            onOpenPreferencesSection={(sec) => setPreferencesSection(sec)}
            showAboutModal={showAboutModal}
            onCloseAboutModal={() => setShowAboutModal(false)}
            confirmAlert={confirmAlert}
            onCloseConfirmAlert={() => setConfirmAlert(null)}
            profiles={profiles}
            onSetProfiles={setProfiles}
            groups={groups}
            onSetGroups={setGroups}
            plugins={plugins}
            onSetPlugins={setPlugins}
            transferJobs={transferJobs}
            onSetTransferJobs={setTransferJobs}
            workspaces={workspaces}
            onSetWorkspaces={setWorkspaces}
            apiLibrary={apiLibrary}
            snippets={snippets}
            tabs={tabs}
            layoutMode={layoutMode}
            splitTree={splitTree}
            colSplitRatio={colSplitRatio}
            rowSplitRatio={rowSplitRatio}
            focusedPane={focusedPane}
            onRestoreWorkspace={restoreSavedWorkspace}
            settings={settings}
            onSetSettings={setSettings}
            onOpenLocalTerminal={() => openLocalTerminalTab()}
            onNewConnection={() =>
              setConnModalState({ initial: null, groupId: null })
            }
            onOpenProfileTab={(p) => openProfileTab(p)}
            onActivateTab={activateTab}
            onOpenApiRequestTab={(req) => openApiRequestTab(req)}
            onOpenSavedSqlQuery={handleOpenSavedSqlQueryFromPalette}
            onRunSnippetFromPalette={handleRunSnippetFromPalette}
            onToggleTheme={() =>
              persistSettingsPatch({
                theme: settings.theme === "light" ? "dark" : "light",
              })
            }
            onSwitchGlobalEnv={handleChangeGlobalEnvFilter}
            onApplySplitPreset={applySplitPreset}
            onOpenNetDiag={() => setShowNetDiag(true)}
            onOpenIncidentPinboard={() => setShowIncidentPinboard(true)}
            onOpenFileSql={() => openFileSqlTab([])}
            onOpenPluginManagerTab={(cat) => openPluginManagerTab(cat)}
            onCopySavedPassword={copySavedProfilePassword}
            onToast={showToast}
          />
        </div>
      </SmartEntityLensContext.Provider>
    </I18nContext.Provider>
  );
};
