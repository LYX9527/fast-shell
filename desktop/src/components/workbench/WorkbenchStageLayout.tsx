import React from "react";
import { AlertTriangle, Columns2, Plus, Rows2, X, Zap } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import { resolveTabEnvTier } from "./envContextHelpers";
import type {
  ApiLibraryState,
  ApiRequestModel,
  CommandSnippet,
  ConnectionGroup,
  ConnectionProfile,
  DbObjectEntry,
  LogStreamSourceSpec,
  PaneSlot,
  PluginStatusItem,
  SplitNode,
  WorkbenchLayoutMode,
  WorkbenchSettings,
  WorkspaceTab,
} from "../../types";
import {
  ApiWorkbenchPane,
  createEmptyApiRequest,
} from "../ApiWorkbenchPane";
import { DatabasePane, type DatabasePaneProps } from "../DatabasePane";
import { FileSqlWorkbenchPane } from "../filesql/FileSqlWorkbenchPane";
import { K8sWorkbenchPane } from "../k8s/K8sWorkbenchPane";
import { LiveLogStreamWorkbenchPane } from "../logstream/LiveLogStreamWorkbenchPane";
import { MongoWorkbenchPane } from "../mongodb/MongoWorkbenchPane";
import { PluginCenterPane } from "../PluginCenterPane";
import { S3WorkbenchPane } from "../s3/S3WorkbenchPane";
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
  layoutMode: WorkbenchLayoutMode;
  splitTree?: SplitNode;
  leafPanes?: PaneSlot[];
  onUpdateTreeSplitRatio?: (splitId: string, ratio: number) => void;
  onSplitPane?: (pane: PaneSlot, direction: "row" | "col") => void;
  onCloseSplitPane?: (pane: PaneSlot) => void;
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
  recentProfileIds: string[];
  showTerminalTools: boolean;
  onCloseTerminalTools: () => void;
  dbCatalogByTab: Record<string, DbTabCatalogState>;
  onSetDbCatalogByTab: React.Dispatch<
    React.SetStateAction<Record<string, DbTabCatalogState>>
  >;
  onSetExpandedDatabases: React.Dispatch<
    React.SetStateAction<Record<string, boolean>>
  >;
  redisJumpByTab: Record<string, { key: string; nonce: number }>;
  kafkaJumpByTab: Record<
    string,
    { value: string; fieldHint?: string; nonce: number }
  >;
  onInspectVdbCollection: (
    tabId: string,
    detail: VectorInspectedCollection | null
  ) => void;
  onSelectDbObjectForInspector: (
    tabId: string,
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
    requestedLayout?: "split" | "splitVertical" | "grid"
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
  onOpenLogStreamTab?: (source: LogStreamSourceSpec) => void;
  onOpenNetDiag?: () => void;
  onOpenPluginManagerTab: (category?: "database" | "messaging") => void;
  onNewConnection: () => void;
  onEditProfile: (profile: ConnectionProfile) => void;
  onOpenQuickPalette: () => void;
  onCrossPaneFilterSql: (val: string) => void;
  onCrossPaneLocateRedis: (key: string) => void;
  onSetCtxMenu: (menu: WorkbenchContextMenuState | null) => void;
  onShowToast: (msg: string) => void;
}

export const WorkbenchStageLayout: React.FC<WorkbenchStageLayoutProps> = ({
  layoutMode,
  splitTree,
  leafPanes = ["left"],
  onUpdateTreeSplitRatio,
  onSplitPane,
  onCloseSplitPane,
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
  recentProfileIds,
  showTerminalTools,
  onCloseTerminalTools,
  dbCatalogByTab,
  onSetDbCatalogByTab,
  onSetExpandedDatabases,
  redisJumpByTab,
  kafkaJumpByTab,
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
  onOpenLogStreamTab,
  onOpenNetDiag,
  onOpenPluginManagerTab,
  onNewConnection,
  onEditProfile,
  onOpenQuickPalette,
  onCrossPaneFilterSql,
  onCrossPaneLocateRedis,
  onSetCtxMenu,
  onShowToast,
}) => {
  const { t, lang } = useI18n();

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
          recentProfileIds={recentProfileIds}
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
    const tabEnvTier = resolveTabEnvTier(
      tab,
      profiles,
      groups,
      apiLibrary.environments
    );
    const isEphemeralAdhoc = profile?.options?.ephemeral === "true";
    const promoteEphemeralProfile = async () => {
      if (!profile) return;
      const nextOpts = { ...profile.options };
      delete nextOpts.ephemeral;
      const cleanName =
        profile.name.includes("Ad-hoc") || profile.id.startsWith("adhoc-")
          ? `${profile.user ? `${profile.user}@` : ""}${
              profile.host || profile.kind.toUpperCase()
            }${profile.port ? `:${profile.port}` : ""}`
          : profile.name;
      const promoted: ConnectionProfile = {
        ...profile,
        name: cleanName,
        options: nextOpts,
      };
      try {
        await Backend.saveProfile(promoted);
        window.dispatchEvent(new CustomEvent("fastshell:profiles-mutated"));
        onShowToast(t("已保存连接配置"));
        onEditProfile(promoted);
      } catch (err) {
        onShowToast(String(err));
      }
    };

    const wrapWithProdGuardrail = (body: React.ReactNode) => {
      if (tabEnvTier !== "prod" && !isEphemeralAdhoc) return body;
      return (
        <div
          style={{
            display: "flex",
            flexDirection: "column",
            flex: 1,
            minWidth: 0,
            minHeight: 0,
            overflow: "hidden",
          }}
        >
          {tabEnvTier === "prod" && (
            <div className="fs-prod-guardrail-bar">
              <AlertTriangle size={12} />
              <span className="fs-env-badge tier-prod">PROD</span>
              <span>{t("env.prodBannerText")}</span>
            </div>
          )}
          {isEphemeralAdhoc && (
            <div
              style={{
                display: "flex",
                alignItems: "center",
                justifyContent: "space-between",
                gap: 8,
                padding: "4px 10px",
                background: "rgba(243, 156, 117, 0.12)",
                borderBottom: "1px solid rgba(243, 156, 117, 0.35)",
                fontSize: 11,
                color: "var(--fs-ink)",
              }}
            >
              <span
                style={{
                  display: "inline-flex",
                  alignItems: "center",
                  gap: 6,
                }}
              >
                <Zap size={12} color="var(--fs-warning)" />
                <span>
                  {lang === "en"
                    ? "Temporary Quick-Connect session (auto-cleaned when closed)"
                    : "临时直连会话（关闭标签页后自动清理，不污染侧边栏）"}
                </span>
              </span>
              <button
                type="button"
                className="fs-btn fs-btn-primary compact"
                style={{ height: 21, padding: "0 8px", fontSize: 10.5 }}
                onClick={() => void promoteEphemeralProfile()}
              >
                {lang === "en" ? "Save Connection…" : "保存为正式连接…"}
              </button>
            </div>
          )}
          <div
            style={{
              display: "flex",
              flexDirection: "column",
              flex: 1,
              minWidth: 0,
              minHeight: 0,
              overflow: "hidden",
            }}
          >
            {body}
          </div>
        </div>
      );
    };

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
      return wrapWithProdGuardrail(
        <TerminalPane
          key={tab.id}
          tab={tab}
          profile={profile}
          profiles={profiles}
          groups={groups}
          envTier={tabEnvTier}
          isSplitLayout={layoutMode !== "single"}
          settings={settings}
          focused={layoutMode === "single" || focusedPane === pane}
          allRemoteTabs={tabs.filter(
            (x) =>
              (x.kind === "ssh" ||
                x.kind === "localTerminal" ||
                x.kind === "dockerExec" ||
                x.kind === "mosh" ||
                x.kind === "telnet" ||
                x.kind === "serial") &&
              x.connected
          )}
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
          onEditProfile={onEditProfile}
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
      return wrapWithProdGuardrail(
        <ApiWorkbenchPane
          key={tab.id}
          request={apiReq}
          library={apiLibrary}
          sshProfiles={profiles.filter((p) => p.kind === "ssh")}
          profiles={profiles}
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
          onDirtyChange={(dirty) =>
            onSetTabs((prev) =>
              prev.map((x) =>
                x.id === tab.id ? { ...x, apiDirty: dirty } : x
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

    if (tab.kind === "logStream") {
      return (
        <LiveLogStreamWorkbenchPane
          key={tab.id}
          source={
            tab.logStreamSource || {
              sourceKind: "sftp",
              title: tab.title,
            }
          }
          onStatusMessage={onShowToast}
        />
      );
    }

    if (tab.kind === "fileSql") {
      return (
        <FileSqlWorkbenchPane
          key={tab.id}
          initialFiles={tab.initialFilePaths || []}
          activeSshTabs={tabs.filter((x) => x.kind === "ssh" && x.connected)}
          plugins={plugins}
          onOpenPluginCenter={() => onOpenPluginManagerTab("database")}
          onChangeFiles={(paths) =>
            onSetTabs((prev) =>
              prev.map((x) =>
                x.id === tab.id ? { ...x, initialFilePaths: paths } : x
              )
            )
          }
          onToast={onShowToast}
        />
      );
    }

    if (!profile) return null;

    if (tab.kind === "kubernetes") {
      return wrapWithProdGuardrail(
        <K8sWorkbenchPane
          key={tab.id}
          profile={profile}
          onOpenLogStream={onOpenLogStreamTab}
          onToast={onShowToast}
        />
      );
    }

    if (tab.kind === "mongodb") {
      return wrapWithProdGuardrail(
        <MongoWorkbenchPane
          key={tab.id}
          profile={profile}
          plugins={plugins}
          onOpenPlugins={() => onOpenPluginManagerTab("database")}
          onToast={onShowToast}
        />
      );
    }

    if (tab.kind === "s3") {
      return wrapWithProdGuardrail(
        <S3WorkbenchPane
          key={tab.id}
          profile={profile}
          activeSshTabs={tabs.filter((x) => x.kind === "ssh" && x.connected)}
          onOpenApiRequest={(req) => onOpenApiRequestTab(req)}
          onToast={onShowToast}
        />
      );
    }

    if (tab.kind === "database") {
      const cat = dbCatalogByTab[tab.id];
      return wrapWithProdGuardrail(
        <DatabasePane
          key={tab.id}
          tabId={tab.id}
          profile={profile}
          allProfiles={profiles}
          envTier={tabEnvTier}
          plugins={plugins}
          onOpenNetDiag={onOpenNetDiag}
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
          onSelectObjectForInspector={(sid, obj) =>
            void onSelectDbObjectForInspector(tab.id, sid, obj)
          }
          onOpenPluginCenter={() => onOpenPluginManagerTab("database")}
          onStatusMessage={onShowToast}
        />
      );
    }

    if (tab.kind === "kafka") {
      return wrapWithProdGuardrail(
        <KafkaWorkbenchPane
          key={tab.id}
          tabId={tab.id}
          profile={profile}
          envTier={tabEnvTier}
          plugins={plugins}
          externalFilter={kafkaJumpByTab[tab.id] ?? null}
          onPluginsChanged={onSetPlugins}
          onOpenPluginCenter={() => onOpenPluginManagerTab("messaging")}
          onStatusMessage={onShowToast}
        />
      );
    }

    if (tab.kind === "redis") {
      return wrapWithProdGuardrail(
        <RedisWorkbenchPane
          key={tab.id}
          tabId={tab.id}
          profile={profile}
          envTier={tabEnvTier}
          externalSearchKey={redisJumpByTab[tab.id] ?? null}
          onStatusMessage={onShowToast}
        />
      );
    }

    if (tab.kind === "mqtt") {
      return wrapWithProdGuardrail(
        <MqttWorkbenchPane
          key={tab.id}
          profile={profile}
          onStatusMessage={onShowToast}
        />
      );
    }

    if (tab.kind === "vectordb") {
      return wrapWithProdGuardrail(
        <VectorDbWorkbenchPane
          key={tab.id}
          profile={profile}
          onInspectCollection={(detail) =>
            onInspectVdbCollection(tab.id, detail)
          }
          onStatusMessage={onShowToast}
        />
      );
    }

    if (tab.kind === "rdp" || tab.kind === "vnc") {
      return wrapWithProdGuardrail(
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
              envTier={resolveTabEnvTier(
                pt,
                profiles,
                groups,
                apiLibrary.environments
              )}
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
          <div style={{ flex: 1 }} />
          {onSplitPane && (
            <>
              <button
                type="button"
                className="fs-btn-icon sm"
                title={t("layout.splitRight")}
                onClick={(e) => {
                  e.stopPropagation();
                  onSplitPane(pane, "row");
                }}
              >
                <Columns2 size={11} />
              </button>
              <button
                type="button"
                className="fs-btn-icon sm"
                title={t("layout.splitDown")}
                onClick={(e) => {
                  e.stopPropagation();
                  onSplitPane(pane, "col");
                }}
              >
                <Rows2 size={11} />
              </button>
            </>
          )}
          {onCloseSplitPane && leafPanes.length > 1 && (
            <button
              type="button"
              className="fs-btn-icon sm"
              title={t("layout.closePane")}
              onClick={(e) => {
                e.stopPropagation();
                onCloseSplitPane(pane);
              }}
            >
              <X size={11} />
            </button>
          )}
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

  const renderRecursiveSplitNode = (node: SplitNode): React.ReactNode => {
    if (node.kind === "leaf") {
      return renderSplitPaneCell(node.paneId);
    }
    const isRow = node.direction === "row";
    const firstBasis = `0 0 calc(${Math.round(node.ratio * 100)}% - 3.5px)`;
    const startTreeResize = (e: React.MouseEvent<HTMLDivElement>) => {
      const startCoord = isRow ? e.clientX : e.clientY;
      const startRatio = node.ratio;
      const rect = e.currentTarget.parentElement?.getBoundingClientRect();
      const totalSize = (isRow ? rect?.width : rect?.height) || 700;
      const onMove = (ev: MouseEvent) => {
        const curCoord = isRow ? ev.clientX : ev.clientY;
        const nextR = Math.min(
          0.84,
          Math.max(0.16, startRatio + (curCoord - startCoord) / totalSize)
        );
        onUpdateTreeSplitRatio?.(node.id, nextR);
      };
      const onUp = () => {
        window.removeEventListener("mousemove", onMove);
        window.removeEventListener("mouseup", onUp);
      };
      window.addEventListener("mousemove", onMove);
      window.addEventListener("mouseup", onUp);
    };

    return (
      <div
        key={node.id}
        className={isRow ? "fs-split-row" : undefined}
        style={
          isRow
            ? { flex: 1, minWidth: 0, minHeight: 0 }
            : {
                display: "flex",
                flexDirection: "column",
                flex: 1,
                minWidth: 0,
                minHeight: 0,
              }
        }
      >
        <div
          style={{
            flex: firstBasis,
            display: "flex",
            minWidth: isRow ? 160 : 0,
            minHeight: isRow ? 0 : 120,
            overflow: "hidden",
          }}
        >
          {renderRecursiveSplitNode(node.first)}
        </div>
        <div
          className={isRow ? "fs-pane-divider" : "fs-row-divider"}
          onDoubleClick={() => onUpdateTreeSplitRatio?.(node.id, 0.5)}
          onMouseDown={startTreeResize}
        />
        <div
          style={{
            flex: 1,
            display: "flex",
            minWidth: isRow ? 160 : 0,
            minHeight: isRow ? 0 : 120,
            overflow: "hidden",
          }}
        >
          {renderRecursiveSplitNode(node.second)}
        </div>
      </div>
    );
  };

  const colFlexBasis = `0 0 calc(${Math.round(colSplitRatio * 100)}% - 3.5px)`;
  const rowFlexBasis = `0 0 calc(${Math.round(rowSplitRatio * 100)}% - 3.5px)`;

  return (
    <main className="fs-stage-wrap" style={{ position: "relative" }}>
      {splitTree && splitTree.kind === "split" ? (
        renderRecursiveSplitNode(splitTree)
      ) : layoutMode === "single" || (splitTree && splitTree.kind === "leaf") ? (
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
      ) : layoutMode === "splitVertical" ? (
        <div
          style={{
            display: "flex",
            flexDirection: "column",
            flex: 1,
            minWidth: 0,
            minHeight: 0,
          }}
        >
          <div
            style={{
              flex: rowFlexBasis,
              display: "flex",
              minHeight: 140,
              minWidth: 0,
            }}
          >
            {renderSplitPaneCell("left")}
          </div>
          <div
            className="fs-row-divider"
            onDoubleClick={() => onChangeRowSplitRatio(0.5)}
            onMouseDown={startRowResize}
          />
          <div
            style={{
              flex: 1,
              display: "flex",
              minHeight: 140,
              minWidth: 0,
            }}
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
