import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Backend, callBackend, isTauriRuntime } from "../../api";
import { createEmptyApiRequest } from "../ApiWorkbenchPane";
import { defaultIconForProfile } from "../WorkbenchChrome";
import type {
  ApiRequestModel,
  ConnectionProfile,
  LogStreamSourceSpec,
  PaneSlot,
  SavedWorkspaceLayout,
  SplitDirection,
  SplitNode,
  WorkbenchLayoutMode,
  WorkbenchTopologyPreset,
  WorkspaceTab,
} from "../../types";
import {
  closeLeafPane,
  createTopologySplitTree,
  getTreePaneLabel,
  inferLayoutModeFromTree,
  listLeafPaneIds,
  splitLeafPane,
  updateSplitRatio,
} from "./splitTreeModel";
import type {
  WorkbenchConfirmAlertState,
  WorkbenchContextMenuItem,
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

const RECENT_PROFILES_STORAGE_KEY = "fastshell.recentProfileIds";
const MAX_RECENT_PROFILES = 8;

function loadStoredRecentProfileIds(): string[] {
  if (typeof window === "undefined") return [];
  try {
    const raw = window.localStorage.getItem(RECENT_PROFILES_STORAGE_KEY);
    if (!raw) return [];
    const parsed = JSON.parse(raw);
    if (Array.isArray(parsed)) {
      return parsed
        .filter((x): x is string => typeof x === "string" && x.length > 0)
        .slice(0, MAX_RECENT_PROFILES);
    }
  } catch {
    // ignore
  }
  return [];
}

function saveStoredRecentProfileIds(ids: string[]): void {
  if (typeof window === "undefined") return;
  try {
    window.localStorage.setItem(
      RECENT_PROFILES_STORAGE_KEY,
      JSON.stringify(ids.slice(0, MAX_RECENT_PROFILES))
    );
  } catch {
    // ignore
  }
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
  onCloseTabIds?: (ids: string[]) => void;
  onToast: (msg: string) => void;
}) {
  const latestRef = useRef(params);
  latestRef.current = params;

  const [splitTree, setSplitTree] = useState<SplitNode>(() =>
    createTopologySplitTree("single")
  );
  const [focusedPane, setFocusedPane] = useState<PaneSlot>("left");
  const [colSplitRatio, setColSplitRatio] = useState(0.5);
  const [rowSplitRatio, setRowSplitRatio] = useState(0.5);

  const [tabs, setTabs] = useState<WorkspaceTab[]>([]);
  const [activeTabByPane, setActiveTabByPane] = useState<Record<string, string>>(
    { left: "" }
  );
  const [recentItem, setRecentItem] = useState<{
    title: string;
    profileId?: string;
    local?: boolean;
  } | null>(null);
  const [recentProfileIds, setRecentProfileIds] = useState<string[]>(() =>
    loadStoredRecentProfileIds()
  );
  const [draggingTab, setDraggingTab] = useState<DraggingTabState | null>(null);

  const leafPanes = useMemo(() => listLeafPaneIds(splitTree), [splitTree]);
  const layoutMode = useMemo(
    () => inferLayoutModeFromTree(splitTree),
    [splitTree]
  );

  const recordRecentProfile = useCallback((profileId: string) => {
    setRecentProfileIds((prev) => {
      const next = [
        profileId,
        ...prev.filter((existing) => existing !== profileId),
      ].slice(0, MAX_RECENT_PROFILES);
      saveStoredRecentProfileIds(next);
      return next;
    });
  }, []);

  const getPaneTabs = useCallback(
    (pane: PaneSlot, allTabs: WorkspaceTab[] = tabs): WorkspaceTab[] =>
      leafPanes.length <= 1 ? allTabs : allTabs.filter((x) => x.pane === pane),
    [tabs, leafPanes.length]
  );

  const getActiveTabInPane = useCallback(
    (pane: PaneSlot): WorkspaceTab | undefined => {
      const paneTabs = getPaneTabs(pane);
      const wantedId = activeTabByPane[pane];
      return paneTabs.find((x) => x.id === wantedId) ?? paneTabs[0];
    },
    [getPaneTabs, activeTabByPane]
  );

  const effectiveFocusedPane = leafPanes.includes(focusedPane)
    ? focusedPane
    : leafPanes[0] || "left";
  const focusedTab = getActiveTabInPane(effectiveFocusedPane);

  const applySplitPreset = useCallback(
    (preset: WorkbenchTopologyPreset | WorkbenchLayoutMode) => {
      const nextTree = createTopologySplitTree(preset);
      const nextLeaves = listLeafPaneIds(nextTree);
      const fallback = nextLeaves[0] || "left";
      const curActiveId = focusedTab?.id;

      setSplitTree(nextTree);
      setTabs((prev) =>
        prev.map((tb) =>
          nextLeaves.includes(tb.pane) ? tb : { ...tb, pane: fallback }
        )
      );
      if (!nextLeaves.includes(focusedPane)) {
        setFocusedPane(fallback);
      }
      if (nextLeaves.length === 1 && curActiveId) {
        setActiveTabByPane((prev) => ({ ...prev, [fallback]: curActiveId }));
      }
    },
    [focusedPane, focusedTab?.id]
  );

  const changeLayoutMode = useCallback(
    (nextMode: WorkbenchLayoutMode) => applySplitPreset(nextMode),
    [applySplitPreset]
  );

  const splitPaneInDirection = useCallback(
    (paneId: PaneSlot, direction: SplitDirection) => {
      const { tree, newPaneId } = splitLeafPane(splitTree, paneId, direction);
      setSplitTree(tree);
      setFocusedPane(newPaneId);
      return newPaneId;
    },
    [splitTree]
  );

  const closePaneInTree = useCallback(
    (paneId: PaneSlot) => {
      const { tree, fallbackPaneId } = closeLeafPane(splitTree, paneId);
      setSplitTree(tree);
      setTabs((prev) =>
        prev.map((tb) =>
          tb.pane === paneId ? { ...tb, pane: fallbackPaneId } : tb
        )
      );
      if (focusedPane === paneId) {
        setFocusedPane(fallbackPaneId);
      }
    },
    [splitTree, focusedPane]
  );

  const handleUpdateTreeRatio = useCallback((splitId: string, ratio: number) => {
    setSplitTree((prev) => updateSplitRatio(prev, splitId, ratio));
  }, []);

  const activateTab = useCallback(
    (tab: WorkspaceTab) => {
      const targetPane =
        leafPanes.length <= 1
          ? leafPanes[0] || "left"
          : leafPanes.includes(tab.pane)
          ? tab.pane
          : leafPanes[0] || "left";
      setFocusedPane(targetPane);
      setActiveTabByPane((prev) => ({ ...prev, [targetPane]: tab.id }));
      if (tab.connected) {
        latestRef.current.onSetPreviewedProfileId(null);
      }
    },
    [leafPanes]
  );

  const appendTabToPane = useCallback(
    (newTab: WorkspaceTab, forcePreset?: WorkbenchTopologyPreset) => {
      let destPane = newTab.pane;
      if (forcePreset) {
        const tree = createTopologySplitTree(forcePreset);
        const leaves = listLeafPaneIds(tree);
        setSplitTree(tree);
        if (!leaves.includes(destPane)) destPane = leaves[1] || leaves[0];
      } else if (!leafPanes.includes(destPane)) {
        destPane = effectiveFocusedPane;
      }
      const normalized = { ...newTab, pane: destPane };
      setTabs((prev) => [...prev, normalized]);
      setFocusedPane(destPane);
      setActiveTabByPane((prev) => ({ ...prev, [destPane]: normalized.id }));
    },
    [leafPanes, effectiveFocusedPane]
  );

function decodeDetachedTabPayload(raw: string): WorkspaceTab | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;
  if (trimmed.startsWith("{")) {
    return JSON.parse(trimmed) as WorkspaceTab;
  }
  const stdB64 = trimmed.replace(/-/g, "+").replace(/_/g, "/");
  const padLen = (4 - (stdB64.length % 4)) % 4;
  const padded = stdB64 + "=".repeat(padLen);
  const binary = atob(padded);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i);
  }
  const jsonText = new TextDecoder("utf-8").decode(bytes);
  return JSON.parse(jsonText) as WorkspaceTab;
}

// Hydrate torn-off tab payload in detached window on startup (`?detached=<URL_SAFE_BASE64>`)
  useEffect(() => {
    if (typeof window === "undefined") return;
    try {
      const paramsUrl = new URLSearchParams(window.location.search);
      const encoded =
        paramsUrl.get("detached") ||
        paramsUrl.get("detachedTab") ||
        (
          window as unknown as {
            __FASTSHELL_DETACHED_TAB__?: string;
          }
        ).__FASTSHELL_DETACHED_TAB__;
      if (!encoded) return;
      const parsed = decodeDetachedTabPayload(encoded);
      if (parsed && parsed.kind) {
        const restoredId = `tab-detached-${Date.now()}`;
        const immediateConnected =
          parsed.kind === "localTerminal" ||
          parsed.kind === "api" ||
          parsed.kind === "plugins" ||
          parsed.kind === "logStream" ||
          parsed.kind === "fileSql";
        setTabs([
          {
            ...parsed,
            id: restoredId,
            pane: "left",
            terminalSessionId: undefined,
            dbSession: undefined,
            unconfirmedRestore: false,
            connected: immediateConnected,
          },
        ]);
        setFocusedPane("left");
        setActiveTabByPane({ left: restoredId });
      }
    } catch {
      // ignore invalid URL payload
    }
  }, []);

  const openLocalTerminalTab = useCallback(
    (targetPane?: PaneSlot, shellOverride?: string) => {
      const { t, onSetPreviewedProfileId } = latestRef.current;
      const pane = targetPane || effectiveFocusedPane;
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
    [effectiveFocusedPane, appendTabToPane]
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
        pane: effectiveFocusedPane,
        driverCategory: category,
        connected: true,
      });
    },
    [tabs, effectiveFocusedPane, activateTab, appendTabToPane]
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
        pane: effectiveFocusedPane,
        apiRequest: requestModel,
        connected: true,
      });
    },
    [tabs, effectiveFocusedPane, activateTab, appendTabToPane]
  );

  const openLogStreamTab = useCallback(
    (source: LogStreamSourceSpec) => {
      latestRef.current.onSetPreviewedProfileId(null);
      const id = `tab-log-${Date.now()}-${Math.floor(Math.random() * 1000)}`;
      appendTabToPane({
        id,
        title: source.title,
        kind: "logStream",
        pane: effectiveFocusedPane,
        icon: "activity",
        logStreamSource: source,
        connected: true,
      });
      return id;
    },
    [effectiveFocusedPane, appendTabToPane]
  );

  const openFileSqlTab = useCallback(
    (filePaths?: string[]) => {
      const { t, onSetPreviewedProfileId } = latestRef.current;
      onSetPreviewedProfileId(null);
      const existing = tabs.find((x) => x.kind === "fileSql");
      if (existing) {
        if (filePaths && filePaths.length > 0) {
          setTabs((prev) =>
            prev.map((x) =>
              x.id === existing.id
                ? {
                    ...x,
                    initialFilePaths: Array.from(
                      new Set([...(x.initialFilePaths || []), ...filePaths])
                    ),
                  }
                : x
            )
          );
        }
        activateTab(existing);
        return existing.id;
      }
      const id = `tab-filesql-${Date.now()}`;
      appendTabToPane({
        id,
        title:
          filePaths && filePaths.length === 1
            ? `FileSQL · ${filePaths[0].split(/[\\/]/).pop()}`
            : t("filesql.title"),
        kind: "fileSql",
        pane: effectiveFocusedPane,
        icon: "database",
        initialFilePaths: filePaths,
        connected: true,
      });
      return id;
    },
    [tabs, setTabs, activateTab, effectiveFocusedPane, appendTabToPane]
  );

  const openProfileTab = useCallback(
    (
      profile: ConnectionProfile,
      targetPane?: PaneSlot,
      opts?: { openInNewSplit?: boolean; forceDuplicateSession?: boolean }
    ) => {
      const {
        onSelectSidebarId,
        onSetPreviewedProfileId,
        onSetExpandedConnections,
      } = latestRef.current;
      onSelectSidebarId(profile.id);
      setRecentItem({ title: profile.name, profileId: profile.id });
      recordRecentProfile(profile.id);

      const forceSplit = Boolean(opts?.openInNewSplit);
      const forceDup = Boolean(opts?.forceDuplicateSession);

      if (!forceSplit && !forceDup) {
        const existingInFocused = tabs.find(
          (x) =>
            x.profileId === profile.id &&
            (leafPanes.length <= 1 || x.pane === effectiveFocusedPane) &&
            (x.kind !== "ssh" || !x.connected || targetPane === undefined)
        );
        const existing =
          existingInFocused ??
          tabs.find(
            (x) =>
              x.profileId === profile.id &&
              (x.kind !== "ssh" || !x.connected || targetPane === undefined)
          );
        if (existing) {
          onSetPreviewedProfileId(existing.connected ? null : profile.id);
          activateTab(existing);
          if (profile.kind === "database") {
            onSetExpandedConnections((prev) => ({ ...prev, [profile.id]: true }));
          }
          return existing.id;
        }
      }

      onSetPreviewedProfileId(profile.id);
      const existingSameCount = tabs.filter(
        (x) => x.profileId === profile.id
      ).length;
      const secondaryIndex =
        existingSameCount >= 1 ? existingSameCount + 1 : undefined;

      const pane: PaneSlot =
        targetPane ||
        (forceSplit
          ? leafPanes.length <= 1
            ? "right"
            : leafPanes.find((p) => p !== effectiveFocusedPane) || "right"
          : effectiveFocusedPane);

      const id = `tab-${profile.id}-${Date.now()}-${Math.floor(
        Math.random() * 1000
      )}`;
      appendTabToPane(
        {
          id,
          title: profile.name,
          kind: profile.kind,
          pane,
          profileId: profile.id,
          icon: profile.icon || defaultIconForProfile(profile.kind),
          secondaryIndex,
          connected: false,
        },
        forceSplit && leafPanes.length <= 1 ? "split" : undefined
      );
      if (profile.kind === "database") {
        onSetExpandedConnections((prev) => ({ ...prev, [profile.id]: true }));
      }
      return id;
    },
    [
      tabs,
      leafPanes,
      effectiveFocusedPane,
      activateTab,
      appendTabToPane,
      recordRecentProfile,
    ]
  );

  const forceCloseTabsByIds = useCallback(
    (idsToClose: string[], preserveEphemeralProfile = false) => {
      if (idsToClose.length === 0) return;
      latestRef.current.onCloseTabIds?.(idsToClose);
      const closeSet = new Set(idsToClose);
      const closingTabs = tabs.filter((x) => closeSet.has(x.id));
      const remaining = tabs.filter((x) => !closeSet.has(x.id));
      setTabs(remaining);
      setActiveTabByPane((prev) => {
        const next = { ...prev };
        for (const p of leafPanes) {
          if (closeSet.has(next[p])) {
            const pTabs =
              leafPanes.length <= 1
                ? remaining
                : remaining.filter((x) => x.pane === p);
            next[p] = pTabs[pTabs.length - 1]?.id ?? "";
          }
        }
        return next;
      });

      // Auto-purge ephemeral ad-hoc QuickConnect profiles once their last tab closes
      if (!preserveEphemeralProfile && isTauriRuntime()) {
        const { profiles } = latestRef.current;
        const ephemeralToPurge = new Set<string>();
        for (const ct of closingTabs) {
          if (!ct.profileId) continue;
          const stillOpen = remaining.some((r) => r.profileId === ct.profileId);
          if (stillOpen) continue;
          const prof = profiles.find((p) => p.id === ct.profileId);
          if (prof?.options?.ephemeral === "true") {
            ephemeralToPurge.add(prof.id);
          }
        }
        if (ephemeralToPurge.size > 0) {
          void (async () => {
            for (const pid of ephemeralToPurge) {
              await Backend.deleteProfile(pid).catch(() => {});
            }
            window.dispatchEvent(new CustomEvent("fastshell:profiles-mutated"));
          })();
        }
      }
    },
    [tabs, leafPanes]
  );

  const closeTabsByIds = useCallback(
    (idsToClose: string[]) => {
      if (idsToClose.length === 0) return;
      const closeSet = new Set(idsToClose);
      const dbCandidates = isTauriRuntime()
        ? tabs.filter(
            (x) =>
              closeSet.has(x.id) &&
              x.kind === "database" &&
              x.connected &&
              (x.dbSession?.sessionId != null || Boolean(x.profileId))
          )
        : [];
      if (dbCandidates.length === 0) {
        forceCloseTabsByIds(idsToClose);
        return;
      }

      void (async () => {
        let hasActiveTx = false;
        let txTabTitle = "";
        for (const dt of dbCandidates) {
          const active = await callBackend<boolean>(
            "db_has_active_transaction",
            {
              sessionId: dt.dbSession?.sessionId ?? null,
              profileId: dt.profileId ?? null,
            }
          ).catch(() => false);
          if (active) {
            hasActiveTx = true;
            txTabTitle = dt.title;
            break;
          }
        }
        if (!hasActiveTx) {
          forceCloseTabsByIds(idsToClose);
          return;
        }
        const { t, onSetConfirmAlert } = latestRef.current;
        onSetConfirmAlert({
          title: t("存在未提交的数据库事务"),
          message: `${txTabTitle} ${t(
            "当前有未提交的手动事务，关闭标签页将断开连接并自动回滚该事务，确定仍要关闭吗？"
          )}`,
          confirmLabel: t("common.close"),
          danger: true,
          run: () => forceCloseTabsByIds(idsToClose),
        });
      })();
    },
    [tabs, forceCloseTabsByIds]
  );

  const closeTab = useCallback((id: string) => closeTabsByIds([id]), [closeTabsByIds]);

  const moveOrSplitTabToPane = useCallback(
    (
      tabId: string,
      destPane: PaneSlot,
      requestedLayout?: "split" | "splitVertical" | "grid"
    ) => {
      if (requestedLayout && !leafPanes.includes(destPane)) {
        setSplitTree(createTopologySplitTree(requestedLayout));
      } else if (leafPanes.length <= 1 && destPane !== leafPanes[0]) {
        setSplitTree(createTopologySplitTree("split"));
      }
      setTabs((prev) =>
        prev.map((x) => (x.id === tabId ? { ...x, pane: destPane } : x))
      );
      setFocusedPane(destPane);
      setActiveTabByPane((prev) => ({ ...prev, [destPane]: tabId }));
    },
    [leafPanes]
  );

  const reorderTab = useCallback(
    (dragTabId: string, targetTabId: string, destPane: PaneSlot, after: boolean) => {
      if (dragTabId === targetTabId) return;
      setTabs((prev) => {
        const moving = prev.find((x) => x.id !== undefined && x.id === dragTabId);
        if (!moving) return prev;
        const without = prev.filter((x) => x.id !== dragTabId);
        const targetIdx = without.findIndex((x) => x.id === targetTabId);
        if (targetIdx < 0) return prev;
        const insertAt = after ? targetIdx + 1 : targetIdx;
        return [
          ...without.slice(0, insertAt),
          { ...moving, pane: leafPanes.length <= 1 ? "left" : destPane },
          ...without.slice(insertAt),
        ];
      });
      setFocusedPane(destPane);
      setActiveTabByPane((prev) => ({ ...prev, [destPane]: dragTabId }));
    },
    [leafPanes.length]
  );

  const detachTabToNewWindow = useCallback(
    async (tab: WorkspaceTab) => {
      const { t, onToast } = latestRef.current;
      if (!isTauriRuntime()) return;
      try {
        await Backend.openDetachedWindow({
          tabPayloadJson: JSON.stringify(tab),
        });
        forceCloseTabsByIds([tab.id], true);
        onToast(t("tab.detachedToast"));
      } catch (err) {
        onToast(String(err));
      }
    },
    [forceCloseTabsByIds]
  );

  const buildTabContextMenuItems = useCallback(
    (tab: WorkspaceTab): WorkbenchContextMenuItem[] => {
      const { profiles, t, onSetConfirmAlert } = latestRef.current;
      const paneTabs = getPaneTabs(tab.pane);
      const idx = paneTabs.findIndex((x) => x.id === tab.id);
      const leftIds = idx > 0 ? paneTabs.slice(0, idx).map((x) => x.id) : [];
      const rightIds =
        idx >= 0 && idx < paneTabs.length - 1
          ? paneTabs.slice(idx + 1).map((x) => x.id)
          : [];
      const otherIds = paneTabs.filter((x) => x.id !== tab.id).map((x) => x.id);

      const moveItems: WorkbenchContextMenuItem[] =
        leafPanes.length <= 1
          ? [
              {
                label: t("layout.splitRight"),
                run: () => moveOrSplitTabToPane(tab.id, "right", "split"),
              },
              {
                label: t("layout.splitDown"),
                run: () =>
                  moveOrSplitTabToPane(tab.id, "right", "splitVertical"),
              },
            ]
          : leafPanes
              .filter((p) => p !== tab.pane)
              .map((p) => ({
                label: t(
                  "wb.moveToPane",
                  getTreePaneLabel(p, splitTree, layoutMode, t)
                ),
                run: () => moveOrSplitTabToPane(tab.id, p),
              }));

      const extraActions: WorkbenchContextMenuItem[] = [];
      if (tab.kind === "ssh" && tab.profileId) {
        const prof = profiles.find((p) => p.id === tab.profileId);
        if (prof) {
          extraActions.push({
            label: t("tab.openParallelSshInPane"),
            separatorBefore: true,
            run: () =>
              openProfileTab(prof, tab.pane, { forceDuplicateSession: true }),
          });
        }
      }
      extraActions.push({
        label: t("tab.moveToNewWindow"),
        separatorBefore: extraActions.length === 0,
        run: () => void detachTabToNewWindow(tab),
      });

      return [
        ...moveItems,
        ...extraActions,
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
    [
      leafPanes,
      splitTree,
      layoutMode,
      getPaneTabs,
      moveOrSplitTabToPane,
      openProfileTab,
      detachTabToNewWindow,
      closeTab,
      closeTabsByIds,
    ]
  );

  const restoreSavedWorkspace = useCallback((ws: SavedWorkspaceLayout) => {
    const { profiles, t, onSetPreviewedProfileId } = latestRef.current;
    onSetPreviewedProfileId(null);
    const nextTree = ws.splitTree || createTopologySplitTree(ws.mode);
    setSplitTree(nextTree);
    const { restored, nextActive } = buildRestoredWorkspaceTabs(ws, profiles, t);
    setTabs(restored);
    setActiveTabByPane(nextActive);
    setFocusedPane(ws.activePane || "left");
  }, []);

  useWorkbenchSessionEvents({
    layoutMode,
    focusedPane: effectiveFocusedPane,
    setTabs,
    appendTabToPane,
    onToast: (msg) => latestRef.current.onToast(msg),
  });

  const switchTabByIndexInFocusedPane = useCallback(
    (indexZeroBased: number) => {
      const paneTabs = getPaneTabs(effectiveFocusedPane);
      if (paneTabs.length === 0) return;
      const chosen =
        indexZeroBased === 8 && paneTabs.length > 9
          ? paneTabs[paneTabs.length - 1]
          : paneTabs[indexZeroBased];
      if (chosen) activateTab(chosen);
    },
    [effectiveFocusedPane, getPaneTabs, activateTab]
  );

  const focusAdjacentPane = useCallback(
    (delta: -1 | 1) => {
      if (leafPanes.length <= 1) return;
      const curIdx = Math.max(0, leafPanes.indexOf(effectiveFocusedPane));
      const nextIdx = (curIdx + delta + leafPanes.length) % leafPanes.length;
      setFocusedPane(leafPanes[nextIdx]);
    },
    [leafPanes, effectiveFocusedPane]
  );

  return {
    splitTree,
    leafPanes,
    layoutMode,
    changeLayoutMode,
    applySplitPreset,
    splitPaneInDirection,
    closePaneInTree,
    updateTreeSplitRatio: handleUpdateTreeRatio,
    focusedPane: effectiveFocusedPane,
    setFocusedPane,
    colSplitRatio,
    setColSplitRatio,
    rowSplitRatio,
    setRowSplitRatio,
    tabs,
    setTabs,
    activeTabByPane,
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
  };
}
