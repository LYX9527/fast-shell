import React from "react";
import { AlertTriangle, Zap } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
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
import { resolveTabEnvTier } from "./envContextHelpers";
import { UnconfirmedWorkspaceRestoreCard } from "./WorkbenchStageOverlays";
import {
  type DbTabCatalogState,
  getWorkbenchPaneTitle,
} from "./workbenchHelpers";

export interface WorkbenchTabBodyRouterProps {
  tab: WorkspaceTab | undefined;
  pane: PaneSlot;
  layoutMode: WorkbenchLayoutMode;
  focusedPane: PaneSlot;
  focusedTab?: WorkspaceTab;
  tabs: WorkspaceTab[];
  onSetTabs: React.Dispatch<React.SetStateAction<WorkspaceTab[]>>;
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
  onCloseTab: (id: string) => void;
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
  onShowToast: (msg: string) => void;
}

export const WorkbenchTabBodyRouter: React.FC<WorkbenchTabBodyRouterProps> = ({
  tab,
  pane,
  layoutMode,
  focusedPane,
  focusedTab,
  tabs,
  onSetTabs,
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
  onCloseTab,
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
  onShowToast,
}) => {
  const { t, lang } = useI18n();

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
                  const p = profiles.find((x) => x.id === recentItem.profileId);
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

  const wrapWithProdGuardrail = (body: React.ReactElement) => {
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
            prev.map((x) => (x.id === tab.id ? { ...x, apiDirty: dirty } : x))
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
