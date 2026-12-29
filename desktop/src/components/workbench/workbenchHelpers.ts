import React, { useEffect, useRef, useState } from "react";
import { Backend } from "../../api";
import {
  createDefaultApiLibrary,
  createEmptyApiRequest,
} from "../ApiWorkbenchPane";
import type { DbExternalActionKind } from "../DatabasePane";
import { formatLocalized } from "../../i18n";
import type {
  ApiLibraryState,
  ConnectionFilterValue,
  ConnectionGroup,
  ConnectionProfile,
  DbObjectEntry,
  DbSessionSummary,
  PaneSlot,
  SavedWorkspaceEntry,
  SavedWorkspaceLayout,
  ServerMetricsSnapshot,
  WorkbenchLayoutMode,
  WorkbenchSettings,
  WorkspaceTab,
} from "../../types";

export const ENGINE_TITLES: Record<string, string> = {
  postgres: "PostgreSQL",
  mysql: "MySQL",
  mariadb: "MariaDB",
  sqlite: "SQLite",
  sqlserver: "SQL Server",
  oracle: "Oracle",
  clickhouse: "ClickHouse",
  dm: "达梦 DM8",
  kingbase: "KingbaseES",
};

export interface DbTabCatalogState {
  session: DbSessionSummary | null;
  databases: string[];
  objectsByDb: Record<string, DbObjectEntry[]>;
  switchDatabase?: { database: string; nonce: number } | null;
  openObject?: {
    database?: string;
    object: DbObjectEntry;
    nonce: number;
  } | null;
  action?: {
    kind: DbExternalActionKind | "editColumn";
    payload?: string;
    fieldHint?: string;
    nonce: number;
  } | null;
}

export interface WorkbenchContextMenuItem {
  label: string;
  icon?: React.ReactNode;
  checked?: boolean;
  shortcutHint?: string;
  danger?: boolean;
  separatorBefore?: boolean;
  disabled?: boolean;
  run: () => void;
}

export interface WorkbenchContextMenuState {
  x: number;
  y: number;
  title?: string;
  items: WorkbenchContextMenuItem[];
}

export interface WorkbenchConfirmAlertState {
  title: string;
  message: string;
  confirmLabel: string;
  danger?: boolean;
  run: () => void;
}

type BootstrapPayload = Awaited<ReturnType<typeof Backend.bootstrap>>;

const DB_FILTER_ENGINES = new Set([
  "postgres",
  "mysql",
  "mariadb",
  "sqlite",
  "sqlserver",
  "oracle",
  "clickhouse",
  "dm",
  "kingbase",
]);

export function migrateLegacyProfileGroups(
  rawGroups: ConnectionGroup[] | undefined,
  rawProfiles: ConnectionProfile[]
): { groups: ConnectionGroup[]; profiles: ConnectionProfile[] } {
  const loadedGroups = rawGroups ? [...rawGroups] : [];
  const loadedProfiles = rawProfiles.map((p) => ({ ...p }));
  for (const prof of loadedProfiles) {
    if (!prof.groupId && prof.group && prof.group.trim()) {
      let existing = loadedGroups.find(
        (g) => !g.parentId && g.name === prof.group.trim()
      );
      if (!existing) {
        existing = {
          id: `grp-migrated-${loadedGroups.length + 1}`,
          name: prof.group.trim(),
          parentId: null,
          icon: "folder",
        };
        loadedGroups.push(existing);
      }
      prof.groupId = existing.id;
    }
  }
  return { groups: loadedGroups, profiles: loadedProfiles };
}

export function normalizeBootstrapApiLibrary(
  boot: BootstrapPayload
): ApiLibraryState | null {
  if (
    boot.apiLibrary &&
    Array.isArray(boot.apiLibrary.collections) &&
    boot.apiLibrary.collections.length > 0
  ) {
    return boot.apiLibrary;
  }
  if (boot.apiRequests && boot.apiRequests.length > 0) {
    const defLib = createDefaultApiLibrary(
      formatLocalized(boot.settings.language, "我的请求")
    );
    defLib.collections[0].requests = boot.apiRequests.map((r) => ({
      ...createEmptyApiRequest(r.name),
      id: r.id,
      method: r.method,
      url: r.url,
      headers: r.headers.map(([k, v], i) => ({
        id: `h-${i}`,
        enabled: true,
        key: k,
        value: v,
      })),
      bodyKind: r.body ? "json" : "none",
      body: r.body,
    }));
    return defLib;
  }
  return null;
}

export function mergeImportedGroups(
  existingGroups: ConnectionGroup[],
  incomingGroups?: ConnectionGroup[]
): ConnectionGroup[] {
  if (!incomingGroups || incomingGroups.length === 0) return existingGroups;
  const merged = [...existingGroups];
  for (const g of incomingGroups) {
    if (!merged.some((eg) => eg.id === g.id)) {
      merged.push(g);
    }
  }
  return merged;
}

export function filterConnectionProfiles(
  profiles: ConnectionProfile[],
  connectionFilters: ConnectionFilterValue[]
): ConnectionProfile[] {
  if (connectionFilters.length === 0) return profiles;
  return profiles.filter((p) => {
    for (const f of connectionFilters) {
      if (f === "all") return true;
      if (DB_FILTER_ENGINES.has(f)) {
        if (p.kind === "database" && p.engine === f) return true;
      } else if (f.startsWith("vdb:")) {
        if (p.kind === "vectordb" && p.engine === f.slice(4)) return true;
      } else if (p.kind === f) {
        return true;
      }
    }
    return false;
  });
}

export function buildGroupChildrenMap(
  groups: ConnectionGroup[]
): Map<string, ConnectionGroup[]> {
  const map = new Map<string, ConnectionGroup[]>();
  for (const g of groups) {
    const key = g.parentId || "";
    const list = map.get(key) || [];
    list.push(g);
    map.set(key, list);
  }
  for (const list of map.values()) {
    list.sort((a, b) => a.name.localeCompare(b.name));
  }
  return map;
}

/**
 * Validates moving `dragGroupId` under `targetParentId` (`null` = top level):
 * rejects self-parenting, cycles, redundant no-op moves, and max tree depth > 8.
 */
export function canMoveGroupToParent(
  groups: ConnectionGroup[],
  dragGroupId: string,
  targetParentId: string | null,
  maxDepth = 8
): boolean {
  const byId = new Map<string, ConnectionGroup>();
  for (const g of groups) byId.set(g.id, g);
  const dragGroup = byId.get(dragGroupId);
  if (!dragGroup) return false;
  if ((dragGroup.parentId || null) === (targetParentId || null)) return false;
  if (targetParentId === dragGroupId) return false;

  // Walk up from targetParentId to check cycles and compute target depth (root = 0)
  let ancestorDepth = 0;
  let curId: string | null | undefined = targetParentId;
  const visited = new Set<string>();
  while (curId) {
    if (curId === dragGroupId || visited.has(curId)) return false;
    visited.add(curId);
    const cur = byId.get(curId);
    if (!cur) return false;
    ancestorDepth += 1;
    curId = cur.parentId || null;
  }

  // Compute height (number of levels) of dragGroupId's subtree (leaf = 1)
  const childrenMap = buildGroupChildrenMap(groups);
  const subtreeHeight = (gid: string, seen: Set<string>): number => {
    if (seen.has(gid)) return maxDepth + 1;
    const nextSeen = new Set(seen);
    nextSeen.add(gid);
    let best = 1;
    for (const child of childrenMap.get(gid) || []) {
      best = Math.max(best, 1 + subtreeHeight(child.id, nextSeen));
    }
    return best;
  };

  const totalDepth = ancestorDepth + subtreeHeight(dragGroupId, new Set());
  return totalDepth <= maxDepth;
}

export function countProfilesInGroupTree(
  groupId: string,
  filteredProfiles: ConnectionProfile[],
  groupChildrenMap: Map<string, ConnectionGroup[]>
): number {
  let total = filteredProfiles.filter((p) => p.groupId === groupId).length;
  for (const child of groupChildrenMap.get(groupId) || []) {
    total += countProfilesInGroupTree(
      child.id,
      filteredProfiles,
      groupChildrenMap
    );
  }
  return total;
}

export function getUngroupedProfiles(
  filteredProfiles: ConnectionProfile[],
  groups: ConnectionGroup[]
): ConnectionProfile[] {
  return filteredProfiles.filter(
    (p) => !p.groupId || !groups.some((g) => g.id === p.groupId)
  );
}

export function canToggleWorkbenchInspector(
  focusedTab?: WorkspaceTab
): boolean {
  if (!focusedTab) return true;
  return (
    focusedTab.kind === "localTerminal" ||
    focusedTab.kind === "ssh" ||
    focusedTab.kind === "mosh" ||
    focusedTab.kind === "telnet" ||
    focusedTab.kind === "serial" ||
    focusedTab.kind === "dockerExec" ||
    focusedTab.kind === "database" ||
    focusedTab.kind === "vectordb"
  );
}

export function getWorkbenchPaneSlots(
  layoutMode: WorkbenchLayoutMode
): PaneSlot[] {
  if (layoutMode === "single") return ["left"];
  if (layoutMode === "split" || layoutMode === "splitVertical") {
    return ["left", "right"];
  }
  return ["left", "right", "bottomLeft", "bottomRight"];
}

export function getWorkbenchPaneTitle(
  pane: PaneSlot,
  layoutMode: WorkbenchLayoutMode,
  t: (key: string, ...args: Array<string | number>) => string
): string {
  if (layoutMode === "splitVertical") {
    return pane === "left" ? t("wb.pane.top") : t("wb.pane.bottom");
  }
  if (layoutMode === "split" || layoutMode === "single") {
    return pane === "left" ? t("wb.pane.left") : t("wb.pane.right");
  }
  switch (pane) {
    case "left":
      return t("wb.pane.topLeft");
    case "right":
      return t("wb.pane.topRight");
    case "bottomLeft":
      return t("wb.pane.bottomLeft");
    case "bottomRight":
      return t("wb.pane.bottomRight");
    default: {
      const m = /^pane-(\d+)$/.exec(String(pane));
      return m ? t("layout.paneIndex", Number(m[1])) : String(pane);
    }
  }
}

export function buildSavedWorkspaceLayout(
  name: string,
  mode: WorkbenchLayoutMode,
  tabs: WorkspaceTab[],
  extras?: {
    colSplitRatio?: number;
    rowSplitRatio?: number;
    activePane?: PaneSlot;
    splitTree?: import("../../types").SplitNode;
  }
): SavedWorkspaceLayout {
  const entries = tabs.map((tb) => ({
    pane: mode === "single" ? "left" : tb.pane,
    kind: tb.kind,
    title: tb.title,
    profileId: tb.profileId,
    remoteDirectory: tb.lastRemoteDirectory,
    apiRequest:
      tb.kind === "api" && tb.apiRequest ? { ...tb.apiRequest } : undefined,
    logStreamSource:
      tb.kind === "logStream" && tb.logStreamSource
        ? { ...tb.logStreamSource }
        : undefined,
    initialFilePaths:
      tb.kind === "fileSql" && tb.initialFilePaths
        ? [...tb.initialFilePaths]
        : undefined,
    dockerContainerId:
      tb.kind === "dockerExec" ? tb.dockerContainerId : undefined,
    dockerSocket: tb.kind === "dockerExec" ? tb.dockerSocket : undefined,
    shellOverride: tb.shellOverride,
    driverCategory: tb.driverCategory,
  })) as unknown as SavedWorkspaceEntry[];
  return {
    id: `ws-${Date.now()}`,
    name,
    mode,
    splitTree: extras?.splitTree,
    colSplitRatio: extras?.colSplitRatio,
    rowSplitRatio: extras?.rowSplitRatio,
    activePane: mode === "single" ? "left" : extras?.activePane ?? "left",
    entries,
    updatedAt: Date.now(),
  };
}

export function useWorkbenchThemeSync(theme: WorkbenchSettings["theme"]): void {
  useEffect(() => {
    const apply = () => {
      const resolved =
        theme === "system"
          ? window.matchMedia("(prefers-color-scheme: light)").matches
            ? "light"
            : "dark"
          : theme;
      document.documentElement.setAttribute("data-theme", resolved);
    };
    apply();
    const mq = window.matchMedia("(prefers-color-scheme: light)");
    mq.addEventListener("change", apply);
    return () => mq.removeEventListener("change", apply);
  }, [theme]);
}

function normalizeKeyToken(raw: string): string {
  const upper = raw.trim().toUpperCase();
  if (upper === "ARROWLEFT" || upper === "LEFT" || upper === "←") return "ARROWLEFT";
  if (upper === "ARROWRIGHT" || upper === "RIGHT" || upper === "→") return "ARROWRIGHT";
  if (upper === "ARROWUP" || upper === "UP" || upper === "↑") return "ARROWUP";
  if (upper === "ARROWDOWN" || upper === "DOWN" || upper === "↓") return "ARROWDOWN";
  if (upper === "BACKSLASH" || upper === "|") return "\\";
  if (upper === "COMMA" || upper === "<") return ",";
  return upper;
}

export function matchesShortcutCombo(
  e: KeyboardEvent,
  combo: string | undefined
): boolean {
  if (!combo || !combo.trim()) return false;
  let rest = combo.trim();
  let wantMod = false;
  let wantShift = false;
  let wantAlt = false;

  if (rest.includes("⌘")) {
    wantMod = true;
    rest = rest.replace(/⌘/g, "+");
  }
  if (rest.includes("⇧")) {
    wantShift = true;
    rest = rest.replace(/⇧/g, "+");
  }
  if (rest.includes("⌥")) {
    wantAlt = true;
    rest = rest.replace(/⌥/g, "+");
  }

  const tokens = rest
    .split("+")
    .map((s) => s.trim())
    .filter(Boolean);
  let mainKey = "";
  for (const tok of tokens) {
    const up = tok.toUpperCase();
    if (up === "CTRL" || up === "CMD" || up === "COMMAND" || up === "META") {
      wantMod = true;
    } else if (up === "SHIFT") {
      wantShift = true;
    } else if (up === "ALT" || up === "OPT" || up === "OPTION") {
      wantAlt = true;
    } else {
      mainKey = normalizeKeyToken(tok);
    }
  }
  if (!mainKey) return false;

  const hasMod = Boolean(e.metaKey || e.ctrlKey);
  if (hasMod !== wantMod) return false;
  if (Boolean(e.shiftKey) !== wantShift) return false;
  if (Boolean(e.altKey) !== wantAlt) return false;

  const eventKey = normalizeKeyToken(e.key);
  if (eventKey === mainKey) return true;
  if (mainKey === "\\" && e.code === "Backslash") return true;
  if (mainKey === "," && e.code === "Comma") return true;
  if (mainKey.length === 1 && e.code === `Key${mainKey}`) return true;
  return false;
}

export function useWorkbenchShortcuts(params: {
  shortcutsJson?: string;
  platform: string;
  onToggleQuickPalette: () => void;
  onOpenLocalTerminal: () => void;
  onNewConnection: () => void;
  onOpenNewWindow?: () => void;
  onTogglePreferences: () => void;
  onCloseFocusedTab: () => void;
  onSwitchTabIndex: (indexZeroBased: number) => void;
  onToggleSplit: () => void;
  onToggleGrid: () => void;
  onFocusAdjacentPane: (delta: -1 | 1) => void;
  onToggleSidebar: () => void;
  onToggleInspector: () => void;
}): void {
  const latestRef = useRef(params);
  latestRef.current = params;

  useEffect(() => {
    const handler = (e: KeyboardEvent) => {
      const cur = latestRef.current;
      const isMac = cur.platform === "macos";
      const inXterm = Boolean(document.activeElement?.closest(".xterm"));

      // CRITICAL: Never hijack unshifted Ctrl+<Letter> shell control sequences inside xterm on Windows/Linux!
      if (inXterm && !e.metaKey && e.ctrlKey && !e.shiftKey && !e.altKey) {
        const lowerKey = e.key.toLowerCase();
        if (["d", "w", "b", "t", "f", "k", "n"].includes(lowerKey)) {
          return;
        }
      }

      const mod = isMac ? "⌘" : "Ctrl+";
      const defaults: Record<string, string> = isMac
        ? {
            quickConnect: `${mod}Shift+K`,
            newLocal: `${mod}T`,
            newConnection: `${mod}Shift+N`,
            preferences: `${mod},`,
            closeTab: `${mod}W`,
            toggleSplit: `${mod}\\`,
            splitHorizontal: `${mod}D`,
            splitGrid: `${mod}Shift+D`,
            focusPrevPane: `${mod}Alt+ArrowLeft`,
            focusNextPane: `${mod}Alt+ArrowRight`,
            toggleSidebar: `${mod}B`,
            toggleInspector: `${mod}I`,
            terminalFind: `${mod}F`,
          }
        : {
            quickConnect: "Ctrl+Shift+K",
            newLocal: "Ctrl+Shift+T",
            newConnection: "Ctrl+Shift+N",
            preferences: "Ctrl+,",
            closeTab: "Ctrl+Shift+W",
            toggleSplit: "Ctrl+Shift+D",
            splitHorizontal: "Ctrl+\\",
            splitGrid: "Ctrl+Alt+D",
            focusPrevPane: "Ctrl+Alt+ArrowLeft",
            focusNextPane: "Ctrl+Alt+ArrowRight",
            toggleSidebar: "Ctrl+Shift+B",
            toggleInspector: "Ctrl+Shift+I",
            terminalFind: "Ctrl+Shift+F",
          };
      let bindings = defaults;
      if (cur.shortcutsJson) {
        try {
          const parsed = JSON.parse(cur.shortcutsJson) as Record<string, string>;
          if (parsed && typeof parsed === "object") {
            bindings = { ...defaults, ...parsed };
          }
        } catch {
          // ignore malformed custom shortcuts JSON
        }
      }

      // Ctrl+1..9 / ⌘1..9 tab switching
      if ((e.metaKey || e.ctrlKey) && !e.shiftKey && !e.altKey) {
        if (e.key >= "1" && e.key <= "9") {
          e.preventDefault();
          cur.onSwitchTabIndex(Number(e.key) - 1);
          return;
        }
      }

      if (
        matchesShortcutCombo(e, bindings.quickConnect) ||
        matchesShortcutCombo(e, "Ctrl+Shift+K") ||
        matchesShortcutCombo(e, `${mod}K`)
      ) {
        e.preventDefault();
        cur.onToggleQuickPalette();
      } else if (
        matchesShortcutCombo(e, bindings.newLocal) ||
        matchesShortcutCombo(e, "Ctrl+Shift+T")
      ) {
        e.preventDefault();
        cur.onOpenLocalTerminal();
      } else if (
        matchesShortcutCombo(e, `${mod}N`) &&
        cur.onOpenNewWindow
      ) {
        e.preventDefault();
        cur.onOpenNewWindow();
      } else if (
        matchesShortcutCombo(e, bindings.newConnection) ||
        matchesShortcutCombo(e, "Ctrl+Shift+N")
      ) {
        e.preventDefault();
        cur.onNewConnection();
      } else if (matchesShortcutCombo(e, bindings.preferences)) {
        e.preventDefault();
        cur.onTogglePreferences();
      } else if (
        matchesShortcutCombo(e, bindings.closeTab) ||
        matchesShortcutCombo(e, "Ctrl+Shift+W")
      ) {
        e.preventDefault();
        cur.onCloseFocusedTab();
      } else if (
        matchesShortcutCombo(e, bindings.toggleSplit) ||
        matchesShortcutCombo(e, bindings.splitHorizontal) ||
        matchesShortcutCombo(e, "Ctrl+Shift+D") ||
        matchesShortcutCombo(e, "Ctrl+\\")
      ) {
        e.preventDefault();
        cur.onToggleSplit();
      } else if (matchesShortcutCombo(e, bindings.splitGrid)) {
        e.preventDefault();
        cur.onToggleGrid();
      } else if (matchesShortcutCombo(e, bindings.focusPrevPane)) {
        e.preventDefault();
        cur.onFocusAdjacentPane(-1);
      } else if (matchesShortcutCombo(e, bindings.focusNextPane)) {
        e.preventDefault();
        cur.onFocusAdjacentPane(1);
      } else if (
        matchesShortcutCombo(e, bindings.toggleSidebar) ||
        matchesShortcutCombo(e, "Ctrl+Shift+B")
      ) {
        e.preventDefault();
        cur.onToggleSidebar();
      } else if (
        matchesShortcutCombo(e, bindings.toggleInspector) ||
        matchesShortcutCombo(e, "Ctrl+Shift+I")
      ) {
        e.preventDefault();
        cur.onToggleInspector();
      } else if (
        matchesShortcutCombo(e, bindings.terminalFind) ||
        matchesShortcutCombo(e, "Ctrl+Shift+F")
      ) {
        e.preventDefault();
        window.dispatchEvent(new CustomEvent("fastshell:terminal-find"));
      }
    };
    window.addEventListener("keydown", handler);
    return () => window.removeEventListener("keydown", handler);
  }, []);
}

export function useSshInspectorTelemetry(
  focusedTab: WorkspaceTab | undefined,
  effectiveShowInspector: boolean
): {
  sshMetrics: ServerMetricsSnapshot | null;
  sshFacts: Record<string, string>;
} {
  const [sshMetrics, setSshMetrics] = useState<ServerMetricsSnapshot | null>(
    null
  );
  const [sshFacts, setSshFacts] = useState<Record<string, string>>({});

  useEffect(() => {
    if (
      !focusedTab ||
      focusedTab.kind !== "ssh" ||
      !focusedTab.connected ||
      !focusedTab.terminalSessionId
    ) {
      setSshMetrics(null);
      setSshFacts({});
      return;
    }
    if (!effectiveShowInspector) {
      return;
    }
    const sid = focusedTab.terminalSessionId;
    void Backend.probeFacts(sid)
      .then((r) => setSshFacts(r.fields))
      .catch(() => {});
    const poll = () => {
      void Backend.probeMetrics(sid)
        .then(setSshMetrics)
        .catch(() => {});
    };
    poll();
    const timer = setInterval(poll, 6000);
    return () => clearInterval(timer);
  }, [
    focusedTab?.id,
    focusedTab?.connected,
    focusedTab?.terminalSessionId,
    effectiveShowInspector,
  ]);

  return { sshMetrics, sshFacts };
}
