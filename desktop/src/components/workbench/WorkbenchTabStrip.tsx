import React, { useRef } from "react";
import { createPortal } from "react-dom";
import { Columns2, Layers, LayoutGrid, Plus, Rows2, X, Zap } from "lucide-react";
import { useI18n } from "../../i18n";
import type {
  ApiEnvironmentModel,
  ConnectionGroup,
  ConnectionProfile,
  EnvTierKind,
  PaneSlot,
  WorkbenchLayoutMode,
  WorkspaceTab,
} from "../../types";
import { defaultIconForProfile, ServerIconBadge } from "../WorkbenchChrome";
import { ENV_TIER_META, resolveTabEnvTier } from "./envContextHelpers";
import type { DraggingTabState } from "./useWorkbenchTabsAndSplits";
import type {
  WorkbenchContextMenuItem,
  WorkbenchContextMenuState,
} from "./workbenchHelpers";

export interface WorkbenchTabPillProps {
  tab: WorkspaceTab;
  pane: PaneSlot;
  activeId?: string;
  envTier?: EnvTierKind;
  layoutMode: WorkbenchLayoutMode;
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
  onSetCtxMenu: (menu: WorkbenchContextMenuState | null) => void;
}

export const WorkbenchTabPill: React.FC<WorkbenchTabPillProps> = ({
  tab,
  pane,
  activeId,
  envTier = "",
  layoutMode,
  draggingTab,
  onSetDraggingTab,
  onActivateTab,
  onCloseTab,
  onMoveOrSplitTab,
  onReorderTab,
  buildTabContextMenuItems,
  onSetCtxMenu,
}) => {
  const active = tab.id === activeId;
  const suppressClickRef = useRef(false);

  const isReorderTarget =
    draggingTab?.reorderOver?.tabId === tab.id &&
    draggingTab.tab.id !== tab.id;
  const reorderAfter = Boolean(draggingTab?.reorderOver?.after);

  const computeDragHit = (
    clientX: number,
    clientY: number
  ): Pick<DraggingTabState, "stageDrop" | "reorderOver"> => {
    const hit = document.elementFromPoint(clientX, clientY);
    const pillEl = hit?.closest("[data-tab-pill-id]") as HTMLElement | null;
    if (pillEl && pillEl.dataset.tabPillId) {
      const rect = pillEl.getBoundingClientRect();
      const targetPane =
        (pillEl.dataset.tabPillPane as PaneSlot | undefined) || "left";
      return {
        stageDrop: null,
        reorderOver: {
          tabId: pillEl.dataset.tabPillId,
          pane: targetPane,
          after: clientX >= rect.left + rect.width / 2,
        },
      };
    }

    const inTabStrip = Boolean(hit?.closest(".fs-pane-tabstrip, .fs-tab-strip"));
    const stageEl = document.querySelector(
      ".fs-stage-wrap"
    ) as HTMLElement | null;
    if (!inTabStrip && stageEl) {
      const rect = stageEl.getBoundingClientRect();
      if (
        clientX >= rect.left &&
        clientX <= rect.right &&
        clientY >= rect.top &&
        clientY <= rect.bottom
      ) {
        const nx = (clientX - rect.left) / Math.max(1, rect.width);
        const ny = (clientY - rect.top) / Math.max(1, rect.height);
        if (layoutMode === "grid") {
          const destPane: PaneSlot =
            ny < 0.5
              ? nx < 0.5
                ? "left"
                : "right"
              : nx < 0.5
              ? "bottomLeft"
              : "bottomRight";
          return {
            stageDrop: { pane: destPane, upgradeToGrid: false },
            reorderOver: null,
          };
        }
        if (layoutMode === "splitVertical") {
          const destPane: PaneSlot = ny < 0.5 ? "left" : "right";
          return {
            stageDrop: { pane: destPane, upgradeToGrid: false },
            reorderOver: null,
          };
        }
        const gridThreshold = layoutMode === "split" ? 0.55 : 0.65;
        if (ny >= gridThreshold) {
          const destPane: PaneSlot = nx < 0.5 ? "bottomLeft" : "bottomRight";
          return {
            stageDrop: { pane: destPane, upgradeToGrid: true },
            reorderOver: null,
          };
        }
        const destPane: PaneSlot = nx < 0.5 ? "left" : "right";
        return {
          stageDrop: { pane: destPane, upgradeToGrid: false },
          reorderOver: null,
        };
      }
    }

    return { stageDrop: null, reorderOver: null };
  };

  const handleMouseDown = (e: React.MouseEvent<HTMLDivElement>) => {
    if (e.button !== 0) return;
    if ((e.target as HTMLElement).closest(".fs-tab-close")) return;

    const startX = e.clientX;
    const startY = e.clientY;
    let started = false;
    let latestState: DraggingTabState | null = null;

    const onMove = (ev: MouseEvent) => {
      const dist = Math.hypot(ev.clientX - startX, ev.clientY - startY);
      if (!started && dist < 6) return;
      started = true;
      suppressClickRef.current = true;
      const hitState = computeDragHit(ev.clientX, ev.clientY);
      latestState = {
        tab,
        x: ev.clientX,
        y: ev.clientY,
        ...hitState,
      };
      onSetDraggingTab(latestState);
    };

    const onUp = () => {
      window.removeEventListener("mousemove", onMove);
      window.removeEventListener("mouseup", onUp);
      if (started && latestState) {
        onSetDraggingTab(null);
        if (
          latestState.reorderOver &&
          latestState.reorderOver.tabId !== tab.id
        ) {
          onReorderTab(
            tab.id,
            latestState.reorderOver.tabId,
            latestState.reorderOver.pane,
            latestState.reorderOver.after
          );
        } else if (latestState.stageDrop) {
          onMoveOrSplitTab(
            tab.id,
            latestState.stageDrop.pane,
            latestState.stageDrop.upgradeToGrid
              ? "grid"
              : layoutMode === "splitVertical"
              ? "splitVertical"
              : "split"
          );
        }
        setTimeout(() => {
          suppressClickRef.current = false;
        }, 0);
      }
    };

    window.addEventListener("mousemove", onMove);
    window.addEventListener("mouseup", onUp);
  };

  const renderIcon = () =>
    tab.kind === "api" ? (
      <Zap size={13} color="var(--fs-accent)" />
    ) : tab.kind === "plugins" ? (
      <Layers size={13} color="var(--fs-accent)" />
    ) : (
      <ServerIconBadge preset={tab.icon || defaultIconForProfile(tab.kind)} />
    );

  return (
    <div
      data-tab-pill-id={tab.id}
      data-tab-pill-pane={pane}
      className={`fs-tab ${active ? "active" : ""} ${
        envTier === "prod" ? "is-prod-tab" : ""
      }`}
      title={tab.title}
      style={{
        opacity: draggingTab?.tab.id === tab.id ? 0.55 : 1,
        boxShadow: isReorderTarget
          ? reorderAfter
            ? "inset -2px 0 0 var(--fs-accent)"
            : "inset 2px 0 0 var(--fs-accent)"
          : undefined,
      }}
      onMouseDown={handleMouseDown}
      onClick={() => {
        if (suppressClickRef.current) return;
        onActivateTab(tab);
      }}
      onContextMenu={(e) => {
        e.preventDefault();
        e.stopPropagation();
        onSetCtxMenu({
          x: e.clientX,
          y: e.clientY,
          title: tab.title,
          items: buildTabContextMenuItems(tab),
        });
      }}
    >
      {renderIcon()}
      <span className="fs-tab-label">
        {tab.title}
        {tab.apiDirty ? " *" : ""}
      </span>
      {tab.secondaryIndex && tab.secondaryIndex > 1 && (
        <span
          className="fs-mono"
          style={{
            fontSize: 9.5,
            padding: "0 4px",
            borderRadius: 4,
            background: "rgba(243, 156, 117, 0.18)",
            color: "var(--fs-copper, #F39C75)",
            fontWeight: 600,
          }}
        >
          #{tab.secondaryIndex}
        </span>
      )}
      {envTier && (
        <span className={`fs-env-badge ${ENV_TIER_META[envTier].badgeClass}`}>
          {ENV_TIER_META[envTier].shortLabel}
        </span>
      )}
      <span
        className="fs-tab-close"
        onClick={(e) => {
          e.stopPropagation();
          onCloseTab(tab.id);
        }}
      >
        <X size={11} />
      </span>
    </div>
  );
};

export const WorkbenchTabDragGhost: React.FC<{
  draggingTab: DraggingTabState | null;
}> = ({ draggingTab }) => {
  if (!draggingTab) return null;
  const { tab, x, y } = draggingTab;
  return createPortal(
    <div
      className="fs-drag-ghost-pill"
      style={{ left: x + 12, top: y + 12 }}
    >
      {tab.kind === "api" ? (
        <Zap size={12} color="var(--fs-accent)" />
      ) : tab.kind === "plugins" ? (
        <Layers size={12} color="var(--fs-accent)" />
      ) : (
        <ServerIconBadge preset={tab.icon || defaultIconForProfile(tab.kind)} />
      )}
      <span>{tab.title}</span>
    </div>,
    document.body
  );
};

export interface WorkbenchTitleBarTabsProps {
  layoutMode: WorkbenchLayoutMode;
  tabs: WorkspaceTab[];
  profiles?: ConnectionProfile[];
  groups?: ConnectionGroup[];
  apiEnvironments?: ApiEnvironmentModel[];
  focusedTabId?: string;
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
  onOpenLocalTerminalTab: (pane: PaneSlot) => void;
  onSetCtxMenu: (menu: WorkbenchContextMenuState | null) => void;
}

export const WorkbenchTitleBarTabs: React.FC<WorkbenchTitleBarTabsProps> = ({
  layoutMode,
  tabs,
  profiles = [],
  groups = [],
  apiEnvironments = [],
  focusedTabId,
  draggingTab,
  onSetDraggingTab,
  onActivateTab,
  onCloseTab,
  onMoveOrSplitTab,
  onReorderTab,
  buildTabContextMenuItems,
  onOpenLocalTerminalTab,
  onSetCtxMenu,
}) => {
  const { t } = useI18n();

  if (layoutMode === "single") {
    return (
      <div className="fs-tab-strip">
        {tabs.map((tab) => (
          <WorkbenchTabPill
            key={tab.id}
            tab={tab}
            pane="left"
            activeId={focusedTabId}
            envTier={resolveTabEnvTier(tab, profiles, groups, apiEnvironments)}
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
          onClick={() => onOpenLocalTerminalTab("left")}
        >
          <Plus size={13} />
        </button>
      </div>
    );
  }

  return (
    <div className="fs-tab-strip">
      <span
        style={{
          fontSize: 11,
          fontWeight: 500,
          color: "var(--fs-muted)",
          paddingLeft: 4,
          display: "inline-flex",
          alignItems: "center",
          gap: 6,
        }}
      >
        {layoutMode === "grid" ? (
          <LayoutGrid size={12} />
        ) : layoutMode === "splitVertical" ? (
          <Rows2 size={12} />
        ) : (
          <Columns2 size={12} />
        )}
        {layoutMode === "grid"
          ? t("layout.grid2x2")
          : layoutMode === "left1Right2"
          ? t("layout.left1Right2")
          : layoutMode === "left2Right1"
          ? t("layout.left2Right1")
          : layoutMode === "splitVertical"
          ? t("layout.splitTb")
          : t("layout.splitLr")}
      </span>
    </div>
  );
};
