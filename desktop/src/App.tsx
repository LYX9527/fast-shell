import React, { useEffect, useMemo, useState } from "react";
import { Backend, isTauriRuntime } from "./api";
import {
  createDefaultApiLibrary,
  createEmptyApiRequest,
} from "./components/ApiWorkbenchPane";
import type { VectorInspectedCollection } from "./components/VectorApiDesktopPanes";
import {
  defaultIconForProfile,
  type SettingsSectionId,
  useWorkbenchWindowFrame,
  WorkbenchTitleBar,
  WorkbenchWindowResizeHandles,
} from "./components/WorkbenchChrome";
import { WorkbenchConnectionSidebar } from "./components/workbench/WorkbenchConnectionSidebar";
import { WorkbenchRightInspector } from "./components/workbench/WorkbenchRightInspector";
import {
  WorkbenchStageLayout,
  WorkbenchTitleBarTabs,
} from "./components/workbench/WorkbenchStageLayout";
import {
  WorkbenchOverlays,
  WorkbenchStatusBar,
  WorkbenchTitleBarActions,
  WorkbenchTitleBarBrand,
} from "./components/workbench/WorkbenchStatusBar";
import {
  canToggleWorkbenchInspector,
  migrateLegacyProfileGroups,
  normalizeBootstrapApiLibrary,
  useSshInspectorTelemetry,
  useWorkbenchShortcuts,
  useWorkbenchThemeSync,
  type DbTabCatalogState,
  type WorkbenchConfirmAlertState,
  type WorkbenchContextMenuState,
} from "./components/workbench/workbenchHelpers";
import { formatLocalized, I18nContext } from "./i18n";
import type {
  ApiLibraryState,
  ApiRequestModel,
  CommandSnippet,
  ConnectionGroup,
  ConnectionProfile,
  DbColumnInfo,
  DbDdlInfo,
  DbObjectEntry,
  PaneSlot,
  PluginStatusItem,
  SavedWorkspaceLayout,
  TransferJobItem,
  WorkbenchSettings,
  WorkspaceTab,
} from "./types";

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

  // 1:1 Layout & Resizable Chrome State (WorkbenchView.swift)
  const [showSidebar, setShowSidebar] = useState(true);
  const [sidebarWidth, setSidebarWidth] = useState(205);
  const [showInspector, setShowInspector] = useState(true);
  const [inspectorWidth, setInspectorWidth] = useState(271);
  const [showInspectorTools, setShowInspectorTools] = useState(true);
  const [showInspectorSftp, setShowInspectorSftp] = useState(true);

  const [layoutMode, setLayoutMode] = useState<"single" | "split" | "grid">("single");
  const [focusedPane, setFocusedPane] = useState<PaneSlot>("left");
  const [colSplitRatio, setColSplitRatio] = useState(0.5);
  const [rowSplitRatio, setRowSplitRatio] = useState(0.5);
  const [showTerminalTools, setShowTerminalTools] = useState(false);

  // Tabs state — Starts EMPTY (`[]`) on launch to show the 1:1 FastShell Homepage!
  const [tabs, setTabs] = useState<WorkspaceTab[]>([]);
  const [activeTabByPane, setActiveTabByPane] = useState<Record<PaneSlot, string>>({
    left: "",
    right: "",
    bottomLeft: "",
    bottomRight: "",
  });
  const [recentItem, setRecentItem] = useState<{
    title: string;
    profileId?: string;
    local?: boolean;
  } | null>(null);

  // Shared Left Sidebar Expansion & Selection State
  const [expandedConnections, setExpandedConnections] = useState<Record<string, boolean>>({});
  const [expandedDatabases, setExpandedDatabases] = useState<Record<string, boolean>>({});
  const [selectedSidebarId, setSelectedSidebarId] = useState<string>("");
  const [previewedProfileId, setPreviewedProfileId] = useState<string | null>(null);

  // Per-Database-Tab Live Multi-Catalog State & Cross-Pane Redis Jump
  const [dbCatalogByTab, setDbCatalogByTab] = useState<Record<string, DbTabCatalogState>>({});
  const [redisJumpKey, setRedisJumpKey] = useState<{ key: string; nonce: number } | null>(null);

  // Right Inspector Selected Metadata State
  const [inspectedDbObject, setInspectedDbObject] = useState<DbObjectEntry | null>(null);
  const [inspectorColumns, setInspectorColumns] = useState<DbColumnInfo[]>([]);
  const [inspectorDdl, setInspectorDdl] = useState<DbDdlInfo | null>(null);
  const [inspectedVdb, setInspectedVdb] = useState<VectorInspectedCollection | null>(null);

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
  const [preferencesSection, setPreferencesSection] = useState<SettingsSectionId | null>(null);
  const [showAboutModal, setShowAboutModal] = useState(false);
  const [confirmAlert, setConfirmAlert] = useState<WorkbenchConfirmAlertState | null>(null);
  const [ctxMenu, setCtxMenu] = useState<WorkbenchContextMenuState | null>(null);
  const [toastText, setToastText] = useState<string | null>(null);

  const showToast = (msg: string) => setToastText(msg);

  useEffect(() => {
    if (!toastText) return;
    const timer = setTimeout(() => setToastText(null), 2600);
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

  // Bootstrap from Tauri Rust Host
  useEffect(() => {
    if (!isTauriRuntime()) return;
    void Backend.bootstrap()
      .then((boot) => {
        setPlatform(boot.platform);
        setSettings(boot.settings);
        setSnippets(boot.snippets);
        setPlugins(boot.plugins);
        const migrated = migrateLegacyProfileGroups(boot.groups, boot.profiles);
        setGroups(migrated.groups);
        setProfiles(migrated.profiles);
        if (boot.workspaces) setWorkspaces(boot.workspaces);
        const loadedApiLib = normalizeBootstrapApiLibrary(boot);
        if (loadedApiLib) setApiLibrary(loadedApiLib);
      })
      .catch((e) => showToast(String(e)));
  }, []);

  useWorkbenchThemeSync(settings.theme);

  const getActiveTabInPane = (pane: PaneSlot): WorkspaceTab | undefined => {
    const paneTabs =
      layoutMode === "single" ? tabs : tabs.filter((x) => x.pane === pane);
    const wantedId = activeTabByPane[pane];
    return paneTabs.find((x) => x.id === wantedId) ?? paneTabs[0];
  };

  const focusedTab = getActiveTabInPane(
    layoutMode === "single" ? "left" : focusedPane
  );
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
    [focusedTab?.kind]
  );
  const effectiveShowInspector = showInspector && canToggleInspector;

  const canUseTerminalTools = Boolean(
    focusedTab && focusedTab.kind === "ssh" && focusedTab.connected
  );

  useEffect(() => {
    if (!canUseTerminalTools && showTerminalTools) {
      setShowTerminalTools(false);
    }
  }, [canUseTerminalTools, showTerminalTools]);

  const { sshMetrics, sshFacts } = useSshInspectorTelemetry(
    focusedTab,
    effectiveShowInspector
  );

  const activateTab = (tab: WorkspaceTab) => {
    const targetPane = layoutMode === "single" ? "left" : tab.pane;
    setFocusedPane(targetPane);
    setActiveTabByPane((prev) => ({ ...prev, [targetPane]: tab.id }));
    setPreviewedProfileId(null);
  };

  const appendTabToPane = (newTab: WorkspaceTab) => {
    setTabs((prev) => [...prev, newTab]);
    const targetPane = layoutMode === "single" ? "left" : newTab.pane;
    setFocusedPane(targetPane);
    setActiveTabByPane((prev) => ({ ...prev, [targetPane]: newTab.id }));
    setPreviewedProfileId(null);
  };

  const openLocalTerminalTab = (
    targetPane?: PaneSlot,
    shellOverride?: string
  ) => {
    const pane =
      targetPane || (layoutMode === "single" ? "left" : focusedPane);
    const id = `tab-local-${Date.now()}-${Math.floor(Math.random() * 1000)}`;
    appendTabToPane({
      id,
      title: shellOverride || t("wb.localTerminal"),
      kind: "localTerminal",
      pane,
      icon: "terminal",
      shellOverride,
      connected: true,
    });
    setRecentItem({ title: t("wb.localTerminal"), local: true });
  };

  useWorkbenchShortcuts({
    onToggleQuickPalette: () => setShowQuickPalette((v) => !v),
    onOpenLocalTerminal: () => openLocalTerminalTab(),
    onTogglePreferences: () => setPreferencesSection((prev) => (prev ? null : "general")),
  });

  const openPluginManagerTab = (
    category: "database" | "messaging" = "database"
  ) => {
    const existing = tabs.find((x) => x.kind === "plugins");
    if (existing) {
      setTabs((prev) =>
        prev.map((x) =>
          x.id === existing.id ? { ...x, driverCategory: category } : x
        )
      );
      activateTab(existing);
      return;
    }
    appendTabToPane({
      id: "tab-plugins",
      title: t("wb.pluginManager"),
      kind: "plugins",
      pane: layoutMode === "single" ? "left" : focusedPane,
      driverCategory: category,
      connected: true,
    });
  };

  const openApiRequestTab = (req?: ApiRequestModel) => {
    const requestModel = req
      ? { ...req }
      : createEmptyApiRequest(t("未命名请求"));
    const existing = tabs.find(
      (x) => x.kind === "api" && x.apiRequest?.id === requestModel.id
    );
    if (existing) {
      activateTab(existing);
      return;
    }
    appendTabToPane({
      id: `tab-api-${requestModel.id}`,
      title: requestModel.name || t("未命名请求"),
      kind: "api",
      pane: layoutMode === "single" ? "left" : focusedPane,
      apiRequest: requestModel,
      connected: true,
    });
  };

  const openProfileTab = (
    profile: ConnectionProfile,
    targetPane?: PaneSlot
  ) => {
    setSelectedSidebarId(profile.id);
    setPreviewedProfileId(null);
    setRecentItem({ title: profile.name, profileId: profile.id });

    const existing = tabs.find(
      (x) => x.profileId === profile.id && x.kind !== "ssh"
    );
    if (existing) {
      activateTab(existing);
      if (profile.kind === "database") {
        setExpandedConnections((prev) => ({ ...prev, [profile.id]: true }));
      }
      return existing.id;
    }

    const pane =
      targetPane || (layoutMode === "single" ? "left" : focusedPane);
    const id = `tab-${profile.id}-${Date.now()}`;
    appendTabToPane({
      id,
      title: profile.name,
      kind: profile.kind,
      pane,
      profileId: profile.id,
      icon: profile.icon || defaultIconForProfile(profile.kind),
      connected: false,
    });
    if (profile.kind === "database") {
      setExpandedConnections((prev) => ({ ...prev, [profile.id]: true }));
    }
    return id;
  };

  const closeTab = (id: string) => {
    const closing = tabs.find((x) => x.id === id);
    const remaining = tabs.filter((x) => x.id !== id);
    setTabs(remaining);
    if (closing) {
      const paneTabs = remaining.filter((x) => x.pane === closing.pane);
      setActiveTabByPane((prev) => ({
        ...prev,
        [closing.pane]:
          prev[closing.pane] === id
            ? paneTabs[paneTabs.length - 1]?.id ?? remaining[0]?.id ?? ""
            : prev[closing.pane],
      }));
    }
  };

  const moveTabToPane = (tabId: string, destPane: PaneSlot) => {
    setTabs((prev) =>
      prev.map((x) => (x.id === tabId ? { ...x, pane: destPane } : x))
    );
    setFocusedPane(destPane);
    setActiveTabByPane((prev) => ({ ...prev, [destPane]: tabId }));
  };

  const handleSelectDbObjectForInspector = async (
    sessionId: number | null,
    obj: DbObjectEntry | null
  ) => {
    setInspectedDbObject(obj);
    if (!sessionId || !obj) {
      setInspectorColumns([]);
      setInspectorDdl(null);
      return;
    }
    try {
      const [cols, ddl] = await Promise.all([
        Backend.dbGetColumns(sessionId, obj.handle).catch(() => []),
        Backend.dbGetDdl(sessionId, obj.handle).catch(() => null),
      ]);
      setInspectorColumns(cols);
      setInspectorDdl(ddl);
    } catch {
      // ignore transient metadata error
    }
  };

  const handleCrossPaneFilterSql = (val: string) => {
    const dbTab = tabs.find((x) => x.kind === "database");
    if (!dbTab) {
      showToast(t("请先打开一个数据库表标签页"));
      return;
    }
    activateTab(dbTab);
    setDbCatalogByTab((prev) => ({
      ...prev,
      [dbTab.id]: {
        ...(prev[dbTab.id] ?? {
          session: null,
          databases: [],
          objectsByDb: {},
        }),
        action: { kind: "filterValue", payload: val, nonce: Date.now() },
      },
    }));
  };

  const handleCrossPaneLocateRedis = (key: string) => {
    const redisTab = tabs.find((x) => x.kind === "redis");
    if (!redisTab) {
      showToast(t("请先打开一个 Redis 连接标签页"));
      return;
    }
    activateTab(redisTab);
    setRedisJumpKey({ key, nonce: Date.now() });
  };

  const recordingTab = useMemo(() => tabs.find((x) => x.recording), [tabs]);

  return (
    <I18nContext.Provider
      value={{ lang: settings.language, platform, t, hostLabel }}
    >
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

        {/* 1. 1:1 UNIFIED CUSTOM WINDOW TOP BAR (WorkbenchTitleBar — 42px) */}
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
              focusedTabId={focusedTab?.id}
              onActivateTab={activateTab}
              onCloseTab={closeTab}
              onMoveTabToPane={moveTabToPane}
              onOpenLocalTerminalTab={(pane) => openLocalTerminalTab(pane)}
              onSetCtxMenu={setCtxMenu}
            />
          }
          actions={
            <WorkbenchTitleBarActions
              showSidebar={showSidebar}
              onToggleSidebar={() => setShowSidebar((v) => !v)}
              onOpenQuickPalette={() => setShowQuickPalette(true)}
              canUseTerminalTools={canUseTerminalTools}
              showTerminalTools={showTerminalTools}
              onToggleTerminalTools={() => setShowTerminalTools((v) => !v)}
              hasActiveTransfers={transferJobs.some(
                (j) => j.state === "running" || j.state === "queued"
              )}
              onOpenTransferCenter={() => setShowTransferCenter(true)}
              onOpenWorkspaces={() => setShowWorkspacesModal(true)}
              layoutMode={layoutMode}
              onChangeLayoutMode={setLayoutMode}
              focusedTab={focusedTab}
              canToggleInspector={canToggleInspector}
              effectiveShowInspector={effectiveShowInspector}
              showInspector={showInspector}
              showInspectorTools={showInspectorTools}
              showInspectorSftp={showInspectorSftp}
              onToggleInspector={() => setShowInspector((v) => !v)}
              onToggleInspectorTools={() => {
                setShowInspector(true);
                setShowInspectorTools((v) => (!showInspectorSftp ? true : !v));
              }}
              onToggleInspectorSftp={() => {
                setShowInspector(true);
                setShowInspectorSftp((v) => (!showInspectorTools ? true : !v));
              }}
              onResetLayout={() => {
                setShowSidebar(true);
                setSidebarWidth(205);
                setShowInspector(true);
                setInspectorWidth(271);
                setShowInspectorTools(true);
                setShowInspectorSftp(true);
              }}
            />
          }
        />

        {/* 2. MAIN 3-PANE BODY (Sidebar | Center WorkArea | Inspector) */}
        <div className="fs-body">
          <WorkbenchConnectionSidebar
            showSidebar={showSidebar}
            sidebarWidth={sidebarWidth}
            onChangeSidebarWidth={setSidebarWidth}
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
            onOpenPluginManagerTab={openPluginManagerTab}
            onOpenConnModal={setConnModalState}
            onOpenGroupModal={setGroupModalState}
            onOpenMigrationModal={() => setShowMigrationModal(true)}
            onSetConfirmAlert={setConfirmAlert}
            onSetCtxMenu={setCtxMenu}
          />

          <WorkbenchStageLayout
            layoutMode={layoutMode}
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
            showTerminalTools={showTerminalTools}
            onCloseTerminalTools={() => setShowTerminalTools(false)}
            dbCatalogByTab={dbCatalogByTab}
            onSetDbCatalogByTab={setDbCatalogByTab}
            onSetExpandedDatabases={setExpandedDatabases}
            redisJumpKey={redisJumpKey}
            onInspectVdbCollection={setInspectedVdb}
            onSelectDbObjectForInspector={handleSelectDbObjectForInspector}
            onActivateTab={activateTab}
            onCloseTab={closeTab}
            onMoveTabToPane={moveTabToPane}
            onOpenLocalTerminalTab={(pane) => openLocalTerminalTab(pane)}
            onOpenProfileTab={openProfileTab}
            onOpenApiRequestTab={openApiRequestTab}
            onOpenPluginManagerTab={openPluginManagerTab}
            onNewConnection={() =>
              setConnModalState({ initial: null, groupId: null })
            }
            onOpenQuickPalette={() => setShowQuickPalette(true)}
            onCrossPaneFilterSql={handleCrossPaneFilterSql}
            onCrossPaneLocateRedis={handleCrossPaneLocateRedis}
            onSetCtxMenu={setCtxMenu}
            onShowToast={showToast}
          />

          <WorkbenchRightInspector
            effectiveShowInspector={effectiveShowInspector}
            inspectorWidth={inspectorWidth}
            onChangeInspectorWidth={setInspectorWidth}
            focusedTab={focusedTab}
            focusedProfile={focusedProfile}
            previewedProfile={previewedProfile}
            groups={groups}
            showInspectorTools={showInspectorTools}
            showInspectorSftp={showInspectorSftp}
            onCloseInspectorTools={() => setShowInspectorTools(false)}
            sshMetrics={sshMetrics}
            sshFacts={sshFacts}
            onConnectPreview={(p) => openProfileTab(p)}
            onEditProfile={(p) => setConnModalState({ initial: p })}
            onReconnectTab={(tb) => {
              closeTab(tb.id);
              if (tb.kind === "localTerminal") openLocalTerminalTab();
              else if (tb.profileId) {
                const p = profiles.find((x) => x.id === tb.profileId);
                if (p) openProfileTab(p);
              }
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
            inspectedDbObject={inspectedDbObject}
            inspectorColumns={inspectorColumns}
            inspectorDdl={inspectorDdl}
            dbCatalogByTab={dbCatalogByTab}
            onSetDbCatalogByTab={setDbCatalogByTab}
            inspectedVdb={inspectedVdb}
            onToast={showToast}
          />
        </div>

        {/* 3. 1:1 BOTTOM STATUS BAR, CONTEXT MENU & TOAST */}
        <WorkbenchStatusBar
          focusedTab={focusedTab}
          focusedProfile={focusedProfile}
          dbCatalogByTab={dbCatalogByTab}
          recordingTab={recordingTab}
          onActivateRecordingTab={(tb) => {
            activateTab(tb);
            setShowTerminalTools(true);
          }}
          ctxMenu={ctxMenu}
          onCloseCtxMenu={() => setCtxMenu(null)}
          toastText={toastText}
        />

        {/* 4. TOP-LEVEL WORKBENCH MODALS & ALERTS */}
        <WorkbenchOverlays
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
          preferencesSection={preferencesSection}
          onClosePreferences={() => setPreferencesSection(null)}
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
          tabs={tabs}
          layoutMode={layoutMode}
          onRestoreWorkspace={(ws) => {
            setLayoutMode(ws.mode);
            for (const entry of ws.entries) {
              if (entry.kind === "localTerminal") {
                openLocalTerminalTab(entry.pane);
              } else if (entry.kind === "plugins") {
                openPluginManagerTab("database");
              } else if (entry.kind === "api") {
                openApiRequestTab();
              } else if (entry.profileId) {
                const found = profiles.find((p) => p.id === entry.profileId);
                if (found) openProfileTab(found, entry.pane);
              }
            }
          }}
          settings={settings}
          onSetSettings={setSettings}
          onOpenLocalTerminal={() => openLocalTerminalTab()}
          onNewConnection={() =>
            setConnModalState({ initial: null, groupId: null })
          }
          onOpenProfileTab={(p) => openProfileTab(p)}
          onOpenPluginManagerTab={(cat) => openPluginManagerTab(cat)}
          onToast={showToast}
        />
      </div>
    </I18nContext.Provider>
  );
};
