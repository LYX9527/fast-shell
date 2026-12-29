import React from "react";
import { Columns2, Plus, Rows2, X } from "lucide-react";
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
  SplitNode,
  WorkbenchLayoutMode,
  WorkbenchSettings,
  WorkspaceTab,
} from "../../types";
import type { VectorInspectedCollection } from "../VectorApiDesktopPanes";
import { resolveTabEnvTier } from "./envContextHelpers";
import type { DraggingTabState } from "./useWorkbenchTabsAndSplits";
import { StageDropZoneOverlay } from "./WorkbenchStageOverlays";
import { WorkbenchTabBodyRouter } from "./WorkbenchTabBodyRouter";
import {
  WorkbenchTabDragGhost,
  WorkbenchTabPill,
  WorkbenchTitleBarTabs,
} from "./WorkbenchTabStrip";
import {
  type DbTabCatalogState,
  getWorkbenchPaneTitle,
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

  const renderTabBody = (tab: WorkspaceTab | undefined, pane: PaneSlot) => (
    <WorkbenchTabBodyRouter
      tab={tab}
      pane={pane}
      layoutMode={layoutMode}
      focusedPane={focusedPane}
      focusedTab={focusedTab}
      tabs={tabs}
      onSetTabs={onSetTabs}
      profiles={profiles}
      groups={groups}
      settings={settings}
      snippets={snippets}
      onSetSnippets={onSetSnippets}
      plugins={plugins}
      onSetPlugins={onSetPlugins}
      apiLibrary={apiLibrary}
      onSetApiLibrary={onSetApiLibrary}
      recentItem={recentItem}
      recentProfileIds={recentProfileIds}
      showTerminalTools={showTerminalTools}
      onCloseTerminalTools={onCloseTerminalTools}
      dbCatalogByTab={dbCatalogByTab}
      onSetDbCatalogByTab={onSetDbCatalogByTab}
      onSetExpandedDatabases={onSetExpandedDatabases}
      redisJumpByTab={redisJumpByTab}
      kafkaJumpByTab={kafkaJumpByTab}
      onInspectVdbCollection={onInspectVdbCollection}
      onSelectDbObjectForInspector={onSelectDbObjectForInspector}
      onCloseTab={onCloseTab}
      onOpenLocalTerminalTab={onOpenLocalTerminalTab}
      onOpenProfileTab={onOpenProfileTab}
      onOpenApiRequestTab={onOpenApiRequestTab}
      onOpenLogStreamTab={onOpenLogStreamTab}
      onOpenNetDiag={onOpenNetDiag}
      onOpenPluginManagerTab={onOpenPluginManagerTab}
      onNewConnection={onNewConnection}
      onEditProfile={onEditProfile}
      onOpenQuickPalette={onOpenQuickPalette}
      onCrossPaneFilterSql={onCrossPaneFilterSql}
      onCrossPaneLocateRedis={onCrossPaneLocateRedis}
      onShowToast={onShowToast}
    />
  );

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
      ) : layoutMode === "single" ||
        (splitTree && splitTree.kind === "leaf") ? (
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
