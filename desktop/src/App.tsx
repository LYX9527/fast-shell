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
import { useConcealedClipboard } from "./components/workbench/useConcealedClipboard";
import { useWorkbenchTabsAndSplits } from "./components/workbench/useWorkbenchTabsAndSplits";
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
  CommandSnippet,
  ConnectionGroup,
  ConnectionProfile,
  DbColumnInfo,
  DbDdlInfo,
  DbObjectEntry,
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

  // Per-Database-Tab Live Multi-Catalog State & Cross-Pane Redis Jump
  const [dbCatalogByTab, setDbCatalogByTab] = useState<
    Record<string, DbTabCatalogState>
  >({});
  const [redisJumpKey, setRedisJumpKey] = useState<{
    key: string;
    nonce: number;
  } | null>(null);

  // Right Inspector Selected Metadata State
  const [inspectedDbObject, setInspectedDbObject] =
    useState<DbObjectEntry | null>(null);
  const [inspectorColumns, setInspectorColumns] = useState<DbColumnInfo[]>([]);
  const [inspectorDdl, setInspectorDdl] = useState<DbDdlInfo | null>(null);
  const [inspectedVdb, setInspectedVdb] =
    useState<VectorInspectedCollection | null>(null);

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
  const [preferencesSection, setPreferencesSection] =
    useState<SettingsSectionId | null>(null);
  const [showAboutModal, setShowAboutModal] = useState(false);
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

  const {
    layoutMode,
    changeLayoutMode,
    focusedPane,
    setFocusedPane,
    colSplitRatio,
    setColSplitRatio,
    rowSplitRatio,
    setRowSplitRatio,
    tabs,
    setTabs,
    recentItem,
    focusedTab,
    getActiveTabInPane,
    activateTab,
    openLocalTerminalTab,
    openPluginManagerTab,
    openApiRequestTab,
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
    onToast: showToast,
  });

  // Bootstrap from Tauri Rust Host
  useEffect(() => {
    if (!isTauriRuntime()) return;
    void Backend.bootstrap()
      .then((boot) => {
        setPlatform(boot.platform);
        setSettings(boot.settings);
        setShowInspectorTools(boot.settings.inspectorToolsEnabled ?? true);
        setShowInspectorSftp(boot.settings.inspectorSftpEnabled ?? true);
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
  }, [showToast]);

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

  useEffect(() => {
    const onSftpSettingsChange = (ev: Event) => {
      const detail = (ev as CustomEvent).detail as
        | {
            sftpHideHiddenFiles?: boolean;
            hideHiddenFiles?: boolean;
            showInspectorTools?: boolean;
            showInspectorSftp?: boolean;
          }
        | undefined;
      if (!detail) return;
      const patch: Partial<WorkbenchSettings> = {};
      if (detail.sftpHideHiddenFiles !== undefined) {
        patch.sftpHideHiddenFiles = detail.sftpHideHiddenFiles;
      } else if (detail.hideHiddenFiles !== undefined) {
        patch.sftpHideHiddenFiles = detail.hideHiddenFiles;
      }
      if (detail.showInspectorTools !== undefined) {
        setShowInspectorTools(detail.showInspectorTools);
        patch.inspectorToolsEnabled = detail.showInspectorTools;
      }
      if (detail.showInspectorSftp !== undefined) {
        setShowInspectorSftp(detail.showInspectorSftp);
        patch.inspectorSftpEnabled = detail.showInspectorSftp;
      }
      if (Object.keys(patch).length > 0) {
        persistSettingsPatch(patch);
      }
    };
    window.addEventListener(
      "fastshell:sftp-settings-change",
      onSftpSettingsChange
    );
    return () =>
      window.removeEventListener(
        "fastshell:sftp-settings-change",
        onSftpSettingsChange
      );
  }, [persistSettingsPatch]);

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

  useWorkbenchShortcuts({
    shortcutsJson: settings.shortcutsJson,
    platform,
    onToggleQuickPalette: () => setShowQuickPalette((v) => !v),
    onOpenLocalTerminal: () => openLocalTerminalTab(),
    onNewConnection: () => setConnModalState({ initial: null, groupId: null }),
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
              onChangeLayoutMode={changeLayoutMode}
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
            onCopySavedPassword={copySavedProfilePassword}
            onToast={showToast}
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
            onCloseInspectorTools={() => {
              setShowInspectorTools(false);
              persistSettingsPatch({ inspectorToolsEnabled: false });
            }}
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
          ctxMenu={ctxMenu}
          onCloseCtxMenu={() => setCtxMenu(null)}
          toastText={toastText}
        />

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
          onRestoreWorkspace={restoreSavedWorkspace}
          settings={settings}
          onSetSettings={setSettings}
          onOpenLocalTerminal={() => openLocalTerminalTab()}
          onNewConnection={() =>
            setConnModalState({ initial: null, groupId: null })
          }
          onOpenProfileTab={(p) => openProfileTab(p)}
          onOpenPluginManagerTab={(cat) => openPluginManagerTab(cat)}
          onCopySavedPassword={copySavedProfilePassword}
          onToast={showToast}
        />
      </div>
    </I18nContext.Provider>
  );
};
