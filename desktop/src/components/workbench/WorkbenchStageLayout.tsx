import React from "react";
import { Plus } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ApiLibraryState,
  ApiRequestModel,
  CommandSnippet,
  ConnectionGroup,
  ConnectionProfile,
  DbObjectEntry,
  PaneSlot,
  PluginStatusItem,
  WorkbenchSettings,
  WorkspaceTab,
} from "../../types";
import {
  ApiWorkbenchPane,
  createEmptyApiRequest,
} from "../ApiWorkbenchPane";
import { DatabasePane, type DatabasePaneProps } from "../DatabasePane";
import { PluginCenterPane } from "../PluginCenterPane";
import {
  KafkaWorkbenchPane,
  MqttWorkbenchPane,
  RedisWorkbenchPane,
} from "../ServicesPane";
import { TerminalPane } from "../TerminalPane";
import {
  RemoteDesktopPane,
  VectorDbWorkbenchPane,
  type VectorInspectedCollection,
} from "../VectorApiDesktopPanes";
import { TerminalWelcomeView } from "../WorkbenchChrome";
import type { DraggingTabState } from "./useWorkbenchTabsAndSplits";
import {
  StageDropZoneOverlay,
  UnconfirmedWorkspaceRestoreCard,
} from "./WorkbenchStageOverlays";
import {
  WorkbenchTabDragGhost,
  WorkbenchTabPill,
  WorkbenchTitleBarTabs,
} from "./WorkbenchTabStrip";
import {
  getWorkbenchPaneTitle,
  type DbTabCatalogState,
  type WorkbenchContextMenuItem,
  type WorkbenchContextMenuState,
} from "./workbenchHelpers";

export { WorkbenchTitleBarTabs };

export interface WorkbenchStageLayoutProps {
  layoutMode: "single" | "split" | "grid";
  focusedPane: PaneSlot;
  onFocusPane: (pane: PaneSlot) => void;
  colSplitRatio: number;
  onChangeColSplitRatio: (ratio: number) => void;
  rowSplitRatio: number;
  onChangeRowSplitRatio: (ratio: number) => void;
  tabs: WorkspaceTab[];
  onSetTabs: React.Dispatch<React.SetStateAction<WorkspaceTab[]>>;
  focusedTab?: WorkspaceTab;
  getActiveTabInPane: (pane: PaneSlot) => WorkspaceTab | undefined;
  profiles: ConnectionProfile[];
  groups: ConnectionGroup[];
  settings: WorkbenchSettings;
  snippets: CommandSnippet[];
  onSetSnippets: React.Dispatch<React.SetStateAction<CommandSnippet[]>>;
  plugins: PluginStatusItem[];
  onSetPlugins: React.Dispatch<React.SetStateAction<PluginStatusItem[]>>;
  apiLibrary: ApiLibraryState;
  onSetApiLibrary: React.Dispatch<React.SetStateAction<ApiLibraryState>>;
  recentItem: { title: string; profileId?: string; local?: boolean } | null;
  showTerminalTools: boolean;
  onCloseTerminalTools: () => void;
  dbCatalogByTab: Record<string, DbTabCatalogState>;
  onSetDbCatalogByTab: React.Dispatch<
    React.SetStateAction<Record<string, DbTabCatalogState>>
  >;
  onSetExpandedDatabases: React.Dispatch<
    React.SetStateAction<Record<string, boolean>>
  >;
  redisJumpKey: { key: string; nonce: number } | null;
  onInspectVdbCollection: (detail: VectorInspectedCollection | null) => void;
  onSelectDbObjectForInspector: (
    sessionId: number | null,
    obj: DbObjectEntry | null
  ) => Promise<void>;
  draggingTab: DraggingTabState | null;
  onSetDraggingTab: React.Dispatch<
    React.SetStateAction<DraggingTabState | null>
  >;
  onActivateTab: (tab: WorkspaceTab) => void;
  onCloseTab: (id: string) => void;
  onMoveOrSplitTab: (
    tabId: string,
    destPane: PaneSlot,
    requestedLayout?: "split" | "grid"
  ) => void;
  onReorderTab: (
    dragTabId: string,
    targetTabId: string,
    destPane: PaneSlot,
    after: boolean
  ) => void;
  buildTabContextMenuItems: (tab: WorkspaceTab) => WorkbenchContextMenuItem[];
  onOpenLocalTerminalTab: (pane?: PaneSlot) => void;
  onOpenProfileTab: (profile: ConnectionProfile, pane?: PaneSlot) => string;
  onOpenApiRequestTab: (req?: ApiRequestModel) => void;
  onOpenPluginManagerTab: (category?: "database" | "messaging") => void;
  onNewConnection: () => void;
  onOpenQuickPalette: () => void;
  onCrossPaneFilterSql: (val: string) => void;
  onCrossPaneLocateRedis: (key: string) => void;
  onSetCtxMenu: (menu: WorkbenchContextMenuState | null) => void;
  onShowToast: (msg: string) => void;
}

export const WorkbenchStageLayout: React.FC<WorkbenchStageLayoutProps> = ({
  layoutMode,
  focusedPane,
  onFocusPane,
  colSplitRatio,
  onChangeColSplitRatio,
  rowSplitRatio,
  onChangeRowSplitRatio,
  tabs,
  onSetTabs,
  focusedTab,
  getActiveTabInPane,
  profiles,
  groups,
  settings,
  snippets,
  onSetSnippets,
  plugins,
  onSetPlugins,
  apiLibrary,
  onSetApiLibrary,
  recentItem,
  showTerminalTools,
  onCloseTerminalTools,
  dbCatalogByTab,
  onSetDbCatalogByTab,
  onSetExpandedDatabases,
  redisJumpKey,
  onInspectVdbCollection,
  onSelectDbObjectForInspector,
  draggingTab,
  onSetDraggingTab,
  onActivateTab,
  onCloseTab,
  onMoveOrSplitTab,
  onReorderTab,
  buildTabContextMenuItems,
  onOpenLocalTerminalTab,
  onOpenProfileTab,
  onOpenApiRequestTab,
  onOpenPluginManagerTab,
  onNewConnection,
  onOpenQuickPalette,
  onCrossPaneFilterSql,
  onCrossPaneLocateRedis,
  onSetCtxMenu,
  onShowToast,
}) => {
  const { t } = useI18n();

  const startColResize = (e: React.MouseEvent<HTMLDivElement>) => {
    const startX = e.clientX;
    const startR = colSplitRatio;
    const totalW =
      e.currentTarget.parentElement?.getBoundingClientRect().width || 800;
    const onMove = (ev: MouseEvent) => {
      onChangeColSplitRatio(
        Math.min(0.8, Math.max(0.2, startR + (ev.clientX - startX) / totalW))
      );
    };
    const onUp = () => {
      window.removeEventListener("mousemove", onMove);
      window.removeEventListener("mouseup", onUp);
    };
    window.addEventListener("mousemove", onMove);
    window.addEventListener("mouseup", onUp);
  };

  const startRowResize = (e: React.MouseEvent<HTMLDivElement>) => {
    const startY = e.clientY;
    const startR = rowSplitRatio;
    const totalH =
      e.currentTarget.parentElement?.getBoundingClientRect().height || 600;
    const onMove = (ev: MouseEvent) => {
      onChangeRowSplitRatio(
        Math.min(0.8, Math.max(0.2, startR + (ev.clientY - startY) / totalH))
      );
    };
    const onUp = () => {
      window.removeEventListener("mousemove", onMove);
      window.removeEventListener("mouseup", onUp);
    };
    window.addEventListener("mousemove", onMove);
    window.addEventListener("mouseup", onUp);
  };

  const renderTabBody = (tab: WorkspaceTab | undefined, pane: PaneSlot) => {
    if (!tab) {
      return (
        <TerminalWelcomeView
          isSplit={layoutMode !== "single"}
          isGrid={layoutMode === "grid"}
          paneTitle={getWorkbenchPaneTitle(pane, layoutMode, t)}
          savedProfiles={profiles}
          groups={groups}
          recentTitle={recentItem?.title}
          onReopenRecent={
            recentItem
              ? () => {
                  if (recentItem.local) onOpenLocalTerminalTab(pane);
                  else if (recentItem.profileId) {
                    const p = profiles.find(
                      (x) => x.id === recentItem.profileId
                    );
                    if (p) onOpenProfileTab(p, pane);
                  }
                }
              : undefined
          }
          onNewConnection={onNewConnection}
          onQuickConnect={onOpenQuickPalette}
          onOpenLocalTerminal={() => onOpenLocalTerminalTab(pane)}
          onConnectProfile={(p) => onOpenProfileTab(p, pane)}
        />
      );
    }

    const profile = tab.profileId
      ? profiles.find((p) => p.id === tab.profileId)
      : undefined;

    if (tab.unconfirmedRestore) {
      return (
        <UnconfirmedWorkspaceRestoreCard
          tab={tab}
          profile={profile}
          onCloseTab={() => onCloseTab(tab.id)}
          onConfirmConnect={() =>
            onSetTabs((prev) =>
              prev.map((x) =>
                x.id === tab.id ? { ...x, unconfirmedRestore: false } : x
              )
            )
          }
        />
      );
    }

    if (
      tab.kind === "localTerminal" ||
      tab.kind === "ssh" ||
      tab.kind === "dockerExec" ||
      tab.kind === "mosh" ||
      tab.kind === "telnet" ||
      tab.kind === "serial"
    ) {
      return (
        <TerminalPane
          key={tab.id}
          tab={tab}
          profile={profile}
          settings={settings}
          focused={layoutMode === "single" || focusedPane === pane}
          allRemoteTabs={tabs.filter((x) => x.kind === "ssh" && x.connected)}
          snippets={snippets}
          showTerminalTools={showTerminalTools && focusedTab?.id === tab.id}
          onCloseTerminalTools={onCloseTerminalTools}
          onSaveSnippets={(next) => {
            onSetSnippets(next);
            void Backend.saveSnippets(next);
          }}
          onUpdateTab={(patch) =>
            onSetTabs((prev) =>
              prev.map((x) => (x.id === tab.id ? { ...x, ...patch } : x))
            )
          }
          onCrossPaneFilterSql={onCrossPaneFilterSql}
          onCrossPaneLocateRedis={onCrossPaneLocateRedis}
          onStatusMessage={onShowToast}
        />
      );
    }

    if (tab.kind === "plugins") {
      return (
        <PluginCenterPane
          plugins={plugins}
          initialCategory={tab.driverCategory}
          onBack={() => onCloseTab(tab.id)}
          onPluginsChanged={onSetPlugins}
          onStatusMessage={onShowToast}
        />
      );
    }

    if (tab.kind === "api") {
      const apiReq = tab.apiRequest || createEmptyApiRequest(t("未命名请求"));
      return (
        <ApiWorkbenchPane
          key={tab.id}
          request={apiReq}
          library={apiLibrary}
          onUpdateRequest={(nextReq) =>
            onSetTabs((prev) =>
              prev.map((x) =>
                x.id === tab.id
                  ? {
                      ...x,
                      title: nextReq.name || t("未命名请求"),
                      apiRequest: nextReq,
                    }
                  : x
              )
            )
          }
          onOpenRequestInTab={(req) => onOpenApiRequestTab(req)}
          onUpdateLibrary={(nextLib) => {
            onSetApiLibrary(nextLib);
            void Backend.saveApiLibrary(nextLib);
          }}
          onRunningChange={(running) =>
            onSetTabs((prev) =>
              prev.map((x) =>
                x.id === tab.id ? { ...x, apiRunning: running } : x
              )
            )
          }
          onCrossPaneFilterSql={onCrossPaneFilterSql}
          onCrossPaneLocateRedis={onCrossPaneLocateRedis}
          onToast={onShowToast}
        />
      );
    }

    if (!profile) return null;

    if (tab.kind === "database") {
      const cat = dbCatalogByTab[tab.id];
      return (
        <DatabasePane
          key={tab.id}
          profile={profile}
          plugins={plugins}
          externalSwitchDatabase={cat?.switchDatabase}
          externalOpenObject={cat?.openObject}
          externalAction={cat?.action as DatabasePaneProps["externalAction"]}
          onPluginsChanged={onSetPlugins}
          onSessionChanged={(session, databases, objects, activeDb) => {
            onSetDbCatalogByTab((prev) => {
              const prevEntry = prev[tab.id];
              const nextMap = { ...(prevEntry?.objectsByDb || {}) };
              const dbKey =
                activeDb ||
                session?.database ||
                (profile.engine === "sqlite" ? "main" : "");
              if (dbKey) nextMap[dbKey] = objects;
              return {
                ...prev,
                [tab.id]: {
                  ...prevEntry,
                  session,
                  databases,
                  objectsByDb: nextMap,
                },
              };
            });
            onSetTabs((prev) =>
              prev.map((x) =>
                x.id === tab.id
                  ? {
                      ...x,
                      connected: Boolean(session),
                      dbSession: session ?? undefined,
                    }
                  : x
              )
            );
            if (session?.database) {
              onSetExpandedDatabases((prev) => ({
                ...prev,
                [`${profile.id}::${session.database}`]: true,
              }));
            }
          }}
          onSelectObjectForInspector={onSelectDbObjectForInspector}
          onOpenPluginCenter={() => onOpenPluginManagerTab("database")}
          onStatusMessage={onShowToast}
        />
      );
    }

    if (tab.kind === "kafka") {
      return (
        <KafkaWorkbenchPane
          key={tab.id}
          profile={profile}
          plugins={plugins}
          onPluginsChanged={onSetPlugins}
          onOpenPluginCenter={() => onOpenPluginManagerTab("messaging")}
          onStatusMessage={onShowToast}
        />
      );
    }

    if (tab.kind === "redis") {
      return (
        <RedisWorkbenchPane
          key={tab.id}
          profile={profile}
          externalSearchKey={redisJumpKey}
          onStatusMessage={onShowToast}
        />
      );
    }

    if (tab.kind === "mqtt") {
      return (
        <MqttWorkbenchPane
          key={tab.id}
          profile={profile}
          onStatusMessage={onShowToast}
        />
      );
    }

    if (tab.kind === "vectordb") {
      return (
        <VectorDbWorkbenchPane
          key={tab.id}
          profile={profile}
          onInspectCollection={onInspectVdbCollection}
          onStatusMessage={onShowToast}
        />
      );
    }

    if (tab.kind === "rdp" || tab.kind === "vnc") {
      return (
        <RemoteDesktopPane
          key={tab.id}
          profile={profile}
          onStatusMessage={onShowToast}
        />
      );
    }

    return null;
  };

  const renderSplitPaneCell = (pane: PaneSlot) => {
    const paneTabs = tabs.filter((x) => x.pane === pane);
    const activeInPane = getActiveTabInPane(pane);
    const isFocused = focusedPane === pane;

    return (
      <div
        key={pane}
        className="fs-stage-pane"
        onMouseDown={() => onFocusPane(pane)}
      >
        <div className={`fs-pane-tabstrip ${isFocused ? "focused" : ""}`}>
          <span className="fs-pane-badge">
            {getWorkbenchPaneTitle(pane, layoutMode, t)}
          </span>
          {paneTabs.map((pt) => (
            <WorkbenchTabPill
              key={pt.id}
              tab={pt}
              pane={pane}
              activeId={activeInPane?.id}
              layoutMode={layoutMode}
              draggingTab={draggingTab}
              onSetDraggingTab={onSetDraggingTab}
              onActivateTab={onActivateTab}
              onCloseTab={onCloseTab}
              onMoveOrSplitTab={onMoveOrSplitTab}
              onReorderTab={onReorderTab}
              buildTabContextMenuItems={buildTabContextMenuItems}
              onSetCtxMenu={onSetCtxMenu}
            />
          ))}
          <button
            className="fs-btn-icon sm"
            title={t("wb.newLocalTerminal")}
            onClick={() => onOpenLocalTerminalTab(pane)}
          >
            <Plus size={13} />
          </button>
        </div>
        {paneTabs.length === 0
          ? renderTabBody(undefined, pane)
          : paneTabs.map((pt) => (
              <div
                key={pt.id}
                style={{
                  display: pt.id === activeInPane?.id ? "flex" : "none",
                  flex: 1,
                  flexDirection: "column",
                  minWidth: 0,
                  minHeight: 0,
                  overflow: "hidden",
                }}
              >
                {renderTabBody(pt, pane)}
              </div>
            ))}
      </div>
    );
  };

  const colFlexBasis = `0 0 calc(${Math.round(colSplitRatio * 100)}% - 3.5px)`;
  const rowFlexBasis = `0 0 calc(${Math.round(rowSplitRatio * 100)}% - 3.5px)`;

  return (
    <main className="fs-stage-wrap" style={{ position: "relative" }}>
      {layoutMode === "single" ? (
        <div className="fs-stage-pane">
          {tabs.length === 0
            ? renderTabBody(undefined, "left")
            : tabs.map((tb) => (
                <div
                  key={tb.id}
                  style={{
                    display: tb.id === focusedTab?.id ? "flex" : "none",
                    flex: 1,
                    flexDirection: "column",
                    minWidth: 0,
                    minHeight: 0,
                    overflow: "hidden",
                  }}
                >
                  {renderTabBody(tb, "left")}
                </div>
              ))}
        </div>
      ) : layoutMode === "split" ? (
        <div className="fs-split-row">
          <div
            style={{
              flex: colFlexBasis,
              display: "flex",
              minWidth: 180,
              minHeight: 0,
            }}
          >
            {renderSplitPaneCell("left")}
          </div>
          <div
            className="fs-pane-divider"
            onDoubleClick={() => onChangeColSplitRatio(0.5)}
            onMouseDown={startColResize}
          />
          <div
            style={{ flex: 1, display: "flex", minWidth: 180, minHeight: 0 }}
          >
            {renderSplitPaneCell("right")}
          </div>
        </div>
      ) : (
        <>
          <div
            className="fs-split-row"
            style={{ flex: rowFlexBasis, minHeight: 150 }}
          >
            <div style={{ flex: colFlexBasis, display: "flex", minWidth: 180 }}>
              {renderSplitPaneCell("left")}
            </div>
            <div
              className="fs-pane-divider"
              onDoubleClick={() => onChangeColSplitRatio(0.5)}
              onMouseDown={startColResize}
            />
            <div style={{ flex: 1, display: "flex", minWidth: 180 }}>
              {renderSplitPaneCell("right")}
            </div>
          </div>
          <div
            className="fs-row-divider"
            onDoubleClick={() => onChangeRowSplitRatio(0.5)}
            onMouseDown={startRowResize}
          />
          <div className="fs-split-row" style={{ flex: 1, minHeight: 150 }}>
            <div style={{ flex: colFlexBasis, display: "flex", minWidth: 180 }}>
              {renderSplitPaneCell("bottomLeft")}
            </div>
            <div
              className="fs-pane-divider"
              onDoubleClick={() => onChangeColSplitRatio(0.5)}
              onMouseDown={startColResize}
            />
            <div style={{ flex: 1, display: "flex", minWidth: 180 }}>
              {renderSplitPaneCell("bottomRight")}
            </div>
          </div>
        </>
      )}

      <StageDropZoneOverlay layoutMode={layoutMode} draggingTab={draggingTab} />
      <WorkbenchTabDragGhost draggingTab={draggingTab} />
    </main>
  );
};
