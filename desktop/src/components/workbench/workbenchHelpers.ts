import { useEffect, useRef, useState } from "react";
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
    kind: DbExternalActionKind;
    payload?: string;
    nonce: number;
  } | null;
}

export interface WorkbenchContextMenuItem {
  label: string;
  danger?: boolean;
  separatorBefore?: boolean;
  disabled?: boolean;
  run: () => void;
}

export interface WorkbenchContextMenuState {
  x: number;
  y: number;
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
    focusedTab.kind === "database" ||
    focusedTab.kind === "vectordb"
  );
}

export function getWorkbenchPaneSlots(
  layoutMode: "single" | "split" | "grid"
): PaneSlot[] {
  if (layoutMode === "single") return ["left"];
  if (layoutMode === "split") return ["left", "right"];
  return ["left", "right", "bottomLeft", "bottomRight"];
}

export function getWorkbenchPaneTitle(
  pane: PaneSlot,
  layoutMode: "single" | "split" | "grid",
  t: (key: string, ...args: Array<string | number>) => string
): string {
  if (layoutMode === "split") {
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
  }
}

export function buildSavedWorkspaceLayout(
  name: string,
  mode: "single" | "split" | "grid",
  tabs: WorkspaceTab[]
): SavedWorkspaceLayout {
  const entries: SavedWorkspaceEntry[] = tabs.map((tb) => ({
    pane: tb.pane,
    kind: tb.kind,
    title: tb.title,
    profileId: tb.profileId,
  }));
  return {
    id: `ws-${Date.now()}`,
    name,
    mode,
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

export function useWorkbenchShortcuts(params: {
  onToggleQuickPalette: () => void;
  onOpenLocalTerminal: () => void;
  onTogglePreferences: () => void;
}): void {
  const latestRef = useRef(params);
  latestRef.current = params;

  useEffect(() => {
    const handler = (e: KeyboardEvent) => {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "k") {
        e.preventDefault();
        latestRef.current.onToggleQuickPalette();
      } else if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "t") {
        e.preventDefault();
        latestRef.current.onOpenLocalTerminal();
      } else if ((e.metaKey || e.ctrlKey) && e.key === ",") {
        e.preventDefault();
        latestRef.current.onTogglePreferences();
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
      !effectiveShowInspector ||
      !focusedTab ||
      focusedTab.kind !== "ssh" ||
      !focusedTab.connected ||
      !focusedTab.terminalSessionId
    ) {
      setSshMetrics(null);
      setSshFacts({});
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
