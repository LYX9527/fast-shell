import { useCallback, useRef, useState } from "react";
import { createEmptyApiRequest } from "../ApiWorkbenchPane";
import { defaultIconForProfile } from "../WorkbenchChrome";
import type {
  ApiRequestModel,
  ConnectionProfile,
  PaneSlot,
  SavedWorkspaceLayout,
  WorkspaceTab,
} from "../../types";
import {
  getWorkbenchPaneSlots,
  getWorkbenchPaneTitle,
  type WorkbenchConfirmAlertState,
  type WorkbenchContextMenuItem,
} from "./workbenchHelpers";
import {
  buildRestoredWorkspaceTabs,
  useWorkbenchSessionEvents,
} from "./workbenchSessionEvents";

export interface DraggingTabState {
  tab: WorkspaceTab;
  x: number;
  y: number;
  stageDrop: {
    pane: PaneSlot;
    upgradeToGrid: boolean;
  } | null;
  reorderOver: {
    tabId: string;
    pane: PaneSlot;
    after: boolean;
  } | null;
}

export function useWorkbenchTabsAndSplits(params: {
  profiles: ConnectionProfile[];
  t: (key: string, ...args: Array<string | number>) => string;
  onSelectSidebarId: (id: string) => void;
  onSetPreviewedProfileId: (id: string | null) => void;
  onSetExpandedConnections: React.Dispatch<
    React.SetStateAction<Record<string, boolean>>
  >;
  onSetConfirmAlert: (alert: WorkbenchConfirmAlertState | null) => void;
  onToast: (msg: string) => void;
}) {
  const latestRef = useRef(params);
  latestRef.current = params;

  const [layoutMode, setLayoutModeState] = useState<
    "single" | "split" | "grid"
  >("single");
  const [focusedPane, setFocusedPane] = useState<PaneSlot>("left");
  const [colSplitRatio, setColSplitRatio] = useState(0.5);
  const [rowSplitRatio, setRowSplitRatio] = useState(0.5);

  const [tabs, setTabs] = useState<WorkspaceTab[]>([]);
  const [activeTabByPane, setActiveTabByPane] = useState<
    Record<PaneSlot, string>
  >({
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

  const [draggingTab, setDraggingTab] = useState<DraggingTabState | null>(null);

  const getPaneTabs = useCallback(
    (
      pane: PaneSlot,
      allTabs: WorkspaceTab[] = tabs,
      mode: "single" | "split" | "grid" = layoutMode
    ): WorkspaceTab[] =>
      mode === "single" ? allTabs : allTabs.filter((x) => x.pane === pane),
    [tabs, layoutMode]
  );

  const getActiveTabInPane = useCallback(
    (pane: PaneSlot): WorkspaceTab | undefined => {
      const paneTabs = getPaneTabs(pane);
      const wantedId = activeTabByPane[pane];
      return paneTabs.find((x) => x.id === wantedId) ?? paneTabs[0];
    },
    [getPaneTabs, activeTabByPane]
  );

  const focusedTab = getActiveTabInPane(
    layoutMode === "single" ? "left" : focusedPane
  );

  const changeLayoutMode = useCallback(
    (nextMode: "single" | "split" | "grid") => {
      setLayoutModeState((prevMode) => {
        if (prevMode === nextMode) return prevMode;
        if (prevMode === "grid" && nextMode === "split") {
          setTabs((prevTabs) =>
            prevTabs.map((tb) =>
              tb.pane === "bottomLeft"
                ? { ...tb, pane: "left" }
                : tb.pane === "bottomRight"
                ? { ...tb, pane: "right" }
                : tb
            )
          );
          setFocusedPane((fp) =>
            fp === "bottomLeft"
              ? "left"
              : fp === "bottomRight"
              ? "right"
              : fp
          );
        } else if (nextMode === "single") {
          const curActiveId = focusedTab?.id;
          setTabs((prevTabs) =>
            prevTabs.map((tb) => ({ ...tb, pane: "left" }))
          );
          setFocusedPane("left");
          if (curActiveId) {
            setActiveTabByPane((prev) => ({ ...prev, left: curActiveId }));
          }
        }
        return nextMode;
      });
    },
    [focusedTab?.id]
  );

  const activateTab = useCallback(
    (tab: WorkspaceTab) => {
      const targetPane = layoutMode === "single" ? "left" : tab.pane;
      setFocusedPane(targetPane);
      setActiveTabByPane((prev) => ({ ...prev, [targetPane]: tab.id }));
      if (tab.connected) {
        latestRef.current.onSetPreviewedProfileId(null);
      }
    },
    [layoutMode]
  );

  const appendTabToPane = useCallback(
    (newTab: WorkspaceTab, forceMode?: "single" | "split" | "grid") => {
      const effMode = forceMode ?? layoutMode;
      if (forceMode && forceMode !== layoutMode) {
        setLayoutModeState(forceMode);
      }
      setTabs((prev) => [...prev, newTab]);
      const targetPane = effMode === "single" ? "left" : newTab.pane;
      setFocusedPane(targetPane);
      setActiveTabByPane((prev) => ({ ...prev, [targetPane]: newTab.id }));
    },
    [layoutMode]
  );

  const openLocalTerminalTab = useCallback(
    (targetPane?: PaneSlot, shellOverride?: string) => {
      const { t, onSetPreviewedProfileId } = latestRef.current;
      const pane =
        targetPane || (layoutMode === "single" ? "left" : focusedPane);
      const id = `tab-local-${Date.now()}-${Math.floor(Math.random() * 1000)}`;
      onSetPreviewedProfileId(null);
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
    },
    [layoutMode, focusedPane, appendTabToPane]
  );

  const openPluginManagerTab = useCallback(
    (category: "database" | "messaging" = "database") => {
      const { t, onSetPreviewedProfileId } = latestRef.current;
      onSetPreviewedProfileId(null);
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
    },
    [tabs, layoutMode, focusedPane, activateTab, appendTabToPane]
  );

  const openApiRequestTab = useCallback(
    (req?: ApiRequestModel) => {
      const { t, onSetPreviewedProfileId } = latestRef.current;
      onSetPreviewedProfileId(null);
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
    },
    [tabs, layoutMode, focusedPane, activateTab, appendTabToPane]
  );

  const openProfileTab = useCallback(
    (
      profile: ConnectionProfile,
      targetPane?: PaneSlot,
      opts?: { openInNewSplit?: boolean }
    ) => {
      const {
        onSelectSidebarId,
        onSetPreviewedProfileId,
        onSetExpandedConnections,
      } = latestRef.current;
      onSelectSidebarId(profile.id);
      setRecentItem({ title: profile.name, profileId: profile.id });

      const forceSplit = Boolean(opts?.openInNewSplit);
      const nextMode =
        forceSplit && layoutMode === "single" ? "split" : layoutMode;

      const existing = !forceSplit
        ? tabs.find(
            (x) =>
              x.profileId === profile.id &&
              (x.kind !== "ssh" || !x.connected || targetPane === undefined)
          )
        : tabs.find((x) => x.profileId === profile.id && x.kind !== "ssh");

      if (existing && !forceSplit) {
        onSetPreviewedProfileId(existing.connected ? null : profile.id);
        activateTab(existing);
        if (profile.kind === "database") {
          onSetExpandedConnections((prev) => ({ ...prev, [profile.id]: true }));
        }
        return existing.id;
      }

      if (existing && forceSplit) {
        const destPane: PaneSlot =
          targetPane ||
          (layoutMode === "single"
            ? "right"
            : focusedPane === "left"
            ? "right"
            : "left");
        if (layoutMode === "single") setLayoutModeState("split");
        setTabs((prev) =>
          prev.map((x) =>
            x.id === existing.id ? { ...x, pane: destPane } : x
          )
        );
        setFocusedPane(destPane);
        setActiveTabByPane((prev) => ({ ...prev, [destPane]: existing.id }));
        return existing.id;
      }

      onSetPreviewedProfileId(profile.id);
      const pane: PaneSlot =
        targetPane ||
        (forceSplit
          ? layoutMode === "single"
            ? "right"
            : focusedPane === "left"
            ? "right"
            : "left"
          : nextMode === "single"
          ? "left"
          : focusedPane);

      const id = `tab-${profile.id}-${Date.now()}`;
      appendTabToPane(
        {
          id,
          title: profile.name,
          kind: profile.kind,
          pane,
          profileId: profile.id,
          icon: profile.icon || defaultIconForProfile(profile.kind),
          connected: false,
        },
        forceSplit && layoutMode === "single" ? "split" : undefined
      );
      if (profile.kind === "database") {
        onSetExpandedConnections((prev) => ({ ...prev, [profile.id]: true }));
      }
      return id;
    },
    [tabs, layoutMode, focusedPane, activateTab, appendTabToPane]
  );

  const closeTabsByIds = useCallback(
    (idsToClose: string[]) => {
      if (idsToClose.length === 0) return;
      const closeSet = new Set(idsToClose);
      const remaining = tabs.filter((x) => !closeSet.has(x.id));
      setTabs(remaining);

      setActiveTabByPane((prev) => {
        const next = { ...prev };
        for (const pane of [
          "left",
          "right",
          "bottomLeft",
          "bottomRight",
        ] as PaneSlot[]) {
          if (closeSet.has(next[pane])) {
            const pTabs =
              layoutMode === "single"
                ? remaining
                : remaining.filter((x) => x.pane === pane);
            next[pane] = pTabs[pTabs.length - 1]?.id ?? "";
          }
        }
        return next;
      });

      if (layoutMode === "split") {
        const rightRemaining = remaining.filter((x) => x.pane === "right");
        const leftRemaining = remaining.filter((x) => x.pane === "left");
        if (rightRemaining.length === 0 && leftRemaining.length > 0) {
          setLayoutModeState("single");
          setFocusedPane("left");
        }
      }
    },
    [tabs, layoutMode]
  );

  const closeTab = useCallback(
    (id: string) => closeTabsByIds([id]),
    [closeTabsByIds]
  );

  const moveOrSplitTabToPane = useCallback(
    (
      tabId: string,
      destPane: PaneSlot,
      requestedLayout?: "split" | "grid"
    ) => {
      let nextLayout = layoutMode;
      if (
        requestedLayout === "grid" ||
        destPane === "bottomLeft" ||
        destPane === "bottomRight"
      ) {
        nextLayout = "grid";
      } else if (layoutMode === "single" || requestedLayout === "split") {
        if (layoutMode === "single") nextLayout = "split";
      }
      if (nextLayout !== layoutMode) {
        setLayoutModeState(nextLayout);
      }

      setTabs((prev) => {
        const next = prev.map((x) =>
          x.id === tabId ? { ...x, pane: destPane } : x
        );
        if (nextLayout === "split" && layoutMode === "split") {
          const rightCount = next.filter((x) => x.pane === "right").length;
          const leftCount = next.filter((x) => x.pane === "left").length;
          if (rightCount === 0 && leftCount > 0) {
            setLayoutModeState("single");
            setFocusedPane("left");
            return next.map((x) => ({ ...x, pane: "left" }));
          }
        }
        return next;
      });
      setFocusedPane(destPane);
      setActiveTabByPane((prev) => ({ ...prev, [destPane]: tabId }));
    },
    [layoutMode]
  );

  const reorderTab = useCallback(
    (dragTabId: string, targetTabId: string, destPane: PaneSlot, after: boolean) => {
      if (dragTabId === targetTabId) return;
      setTabs((prev) => {
        const moving = prev.find((x) => x.id === dragTabId);
        if (!moving) return prev;
        const without = prev.filter((x) => x.id !== dragTabId);
        const targetIdx = without.findIndex((x) => x.id === targetTabId);
        if (targetIdx < 0) return prev;
        const updatedMoving: WorkspaceTab = {
          ...moving,
          pane: layoutMode === "single" ? "left" : destPane,
        };
        const insertAt = after ? targetIdx + 1 : targetIdx;
        return [
          ...without.slice(0, insertAt),
          updatedMoving,
          ...without.slice(insertAt),
        ];
      });
      const targetPane = layoutMode === "single" ? "left" : destPane;
      setFocusedPane(targetPane);
      setActiveTabByPane((prev) => ({ ...prev, [targetPane]: dragTabId }));
    },
    [layoutMode]
  );

  const buildTabContextMenuItems = useCallback(
    (tab: WorkspaceTab): WorkbenchContextMenuItem[] => {
      const { t, onSetConfirmAlert } = latestRef.current;
      const paneTabs = getPaneTabs(tab.pane);
      const idx = paneTabs.findIndex((x) => x.id === tab.id);
      const leftIds = idx > 0 ? paneTabs.slice(0, idx).map((x) => x.id) : [];
      const rightIds =
        idx >= 0 && idx < paneTabs.length - 1
          ? paneTabs.slice(idx + 1).map((x) => x.id)
          : [];
      const otherIds = paneTabs
        .filter((x) => x.id !== tab.id)
        .map((x) => x.id);

      const moveItems: WorkbenchContextMenuItem[] =
        layoutMode === "single"
          ? [
              {
                label: t("拆分到左栏"),
                run: () => moveOrSplitTabToPane(tab.id, "left", "split"),
              },
              {
                label: t("拆分到右栏"),
                run: () => moveOrSplitTabToPane(tab.id, "right", "split"),
              },
            ]
          : getWorkbenchPaneSlots(layoutMode)
              .filter((p) => p !== tab.pane)
              .map((p) => ({
                label: t(
                  "wb.moveToPane",
                  getWorkbenchPaneTitle(p, layoutMode, t)
                ),
                run: () => moveOrSplitTabToPane(tab.id, p),
              }));

      return [
        ...moveItems,
        {
          label: t("关闭此标签"),
          separatorBefore: true,
          run: () => closeTab(tab.id),
        },
        {
          label: t("关闭其他标签"),
          disabled: otherIds.length === 0,
          run: () => closeTabsByIds(otherIds),
        },
        {
          label: t("关闭左侧标签"),
          disabled: leftIds.length === 0,
          run: () => closeTabsByIds(leftIds),
        },
        {
          label: t("关闭右侧标签"),
          disabled: rightIds.length === 0,
          run: () => closeTabsByIds(rightIds),
        },
        {
          label: t("关闭全部标签…"),
          danger: true,
          separatorBefore: true,
          disabled: paneTabs.length === 0,
          run: () => {
            const allIds = paneTabs.map((x) => x.id);
            onSetConfirmAlert({
              title: t("关闭全部标签？"),
              message: t("将关闭当前栏内的全部会话标签。"),
              confirmLabel: t("common.close"),
              danger: true,
              run: () => closeTabsByIds(allIds),
            });
          },
        },
      ];
    },
    [layoutMode, getPaneTabs, moveOrSplitTabToPane, closeTab, closeTabsByIds]
  );

  const restoreSavedWorkspace = useCallback((ws: SavedWorkspaceLayout) => {
    const { profiles, t, onSetPreviewedProfileId } = latestRef.current;
    onSetPreviewedProfileId(null);
    setLayoutModeState(ws.mode);
    const { restored, nextActive } = buildRestoredWorkspaceTabs(ws, profiles, t);
    setTabs(restored);
    setActiveTabByPane(nextActive);
    setFocusedPane("left");
  }, []);

  useWorkbenchSessionEvents({
    layoutMode,
    focusedPane,
    setTabs,
    appendTabToPane,
    onToast: (msg) => latestRef.current.onToast(msg),
  });

  const switchTabByIndexInFocusedPane = useCallback(
    (indexZeroBased: number) => {
      const targetPane = layoutMode === "single" ? "left" : focusedPane;
      const paneTabs = getPaneTabs(targetPane);
      if (paneTabs.length === 0) return;
      const chosen =
        indexZeroBased === 8 && paneTabs.length > 9
          ? paneTabs[paneTabs.length - 1]
          : paneTabs[indexZeroBased];
      if (chosen) activateTab(chosen);
    },
    [layoutMode, focusedPane, getPaneTabs, activateTab]
  );

  const focusAdjacentPane = useCallback(
    (delta: -1 | 1) => {
      const slots = getWorkbenchPaneSlots(layoutMode);
      if (slots.length <= 1) return;
      const curIdx = Math.max(0, slots.indexOf(focusedPane));
      const nextIdx = (curIdx + delta + slots.length) % slots.length;
      setFocusedPane(slots[nextIdx]);
    },
    [layoutMode, focusedPane]
  );

  return {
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
    activeTabByPane,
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
  };
}
