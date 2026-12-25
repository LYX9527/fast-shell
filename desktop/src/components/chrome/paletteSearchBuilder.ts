import type {
  ApiCollectionModel,
  ApiLibraryState,
  ApiRequestModel,
  CommandSnippet,
  ConnectionGroup,
  ConnectionProfile,
  DbSavedQueryItem,
  EnvTierKind,
  SavedWorkspaceLayout,
  WorkspaceTab,
} from "../../types";
import { resolveProfileEnvTier, resolveTabEnvTier } from "../workbench/envContextHelpers";
import { buildGroupChoices, defaultIconForProfile } from "./WorkbenchIconsAndEditor";

export type PaletteItemCategory =
  | "all"
  | "tab"
  | "conn"
  | "workspace"
  | "api"
  | "sql"
  | "snippet"
  | "action";

export interface PaletteUnifiedItem {
  id: string;
  category: Exclude<PaletteItemCategory, "all">;
  title: string;
  subtitle: string;
  badgeText: string;
  envTier?: EnvTierKind;
  iconPreset?: string;
  actionKind?:
    | "newConn"
    | "localTerm"
    | "sshVault"
    | "migration"
    | "cloudSync"
    | "toggleTheme";
  tab?: WorkspaceTab;
  profile?: ConnectionProfile;
  workspace?: SavedWorkspaceLayout;
  apiRequest?: ApiRequestModel;
  savedSql?: DbSavedQueryItem;
  snippet?: CommandSnippet;
}

export function formatProfileAddress(p: ConnectionProfile): string {
  if (p.kind === "serial") return p.filePath || "COM1";
  if (p.kind === "database" && p.engine === "sqlite") {
    return p.filePath || "sqlite.db";
  }
  const hostPort = p.port ? `${p.host}:${p.port}` : p.host;
  return p.user && p.kind === "ssh" ? `${p.user}@${hostPort}` : hostPort;
}

function collectNestedApiRequests(
  cols: ApiCollectionModel[],
  prefix = ""
): { req: ApiRequestModel; folderPath: string }[] {
  const out: { req: ApiRequestModel; folderPath: string }[] = [];
  for (const col of cols) {
    const label = prefix ? `${prefix} / ${col.name}` : col.name;
    for (const r of col.requests) {
      out.push({ req: r, folderPath: label });
    }
    out.push(...collectNestedApiRequests(col.folders, label));
  }
  return out;
}

export function buildEverythingPaletteItems(params: {
  profiles: ConnectionProfile[];
  groups: ConnectionGroup[];
  openTabs: WorkspaceTab[];
  workspaces: SavedWorkspaceLayout[];
  apiLibrary?: ApiLibraryState;
  savedQueries: DbSavedQueryItem[];
  snippets: CommandSnippet[];
  t: (key: string, ...args: Array<string | number>) => string;
}): PaletteUnifiedItem[] {
  const {
    profiles,
    groups,
    openTabs,
    workspaces,
    apiLibrary,
    savedQueries,
    snippets,
    t,
  } = params;

  const groupPathMap = new Map<string, string>();
  for (const c of buildGroupChoices(groups)) {
    groupPathMap.set(c.id, c.label);
  }

  const items: PaletteUnifiedItem[] = [];

  // 1. Currently Open Tabs
  for (const tb of openTabs) {
    items.push({
      id: `tab:${tb.id}`,
      category: "tab",
      title: tb.title,
      subtitle: `${tb.kind.toUpperCase()}${tb.connected ? " · ●" : ""}`,
      badgeText: t("palette.cat.tab"),
      envTier: resolveTabEnvTier(
        tb,
        profiles,
        groups,
        apiLibrary?.environments || []
      ),
      iconPreset: tb.icon || defaultIconForProfile(tb.kind),
      tab: tb,
    });
  }

  // 2. Saved Connections
  const sortedProfiles = [...profiles].sort((a, b) =>
    a.name.localeCompare(b.name)
  );
  for (const p of sortedProfiles) {
    const grpName =
      (p.groupId && groupPathMap.get(p.groupId)) ||
      p.group ||
      t("wb.ungrouped");
    items.push({
      id: `conn:${p.id}`,
      category: "conn",
      title: p.name,
      subtitle: `${formatProfileAddress(p)} · ${grpName}`,
      badgeText: (p.engine || p.kind).toUpperCase(),
      envTier: resolveProfileEnvTier(p, groups),
      iconPreset: p.icon || defaultIconForProfile(p.kind),
      profile: p,
    });
  }

  // 3. Saved Split Workspaces
  for (const ws of workspaces) {
    items.push({
      id: `ws:${ws.id}`,
      category: "workspace",
      title: ws.name,
      subtitle: `${ws.mode} · ${ws.entries.length} tabs`,
      badgeText: t("palette.cat.workspace"),
      workspace: ws,
    });
  }

  // 4. Saved API Requests
  if (apiLibrary) {
    for (const { req, folderPath } of collectNestedApiRequests(
      apiLibrary.collections
    )) {
      items.push({
        id: `api:${req.id}`,
        category: "api",
        title: req.name || req.url,
        subtitle: `${req.method} ${req.url} · ${folderPath}`,
        badgeText: `API · ${req.method}`,
        apiRequest: req,
      });
    }
  }

  // 5. Saved SQL Queries
  for (const sq of savedQueries) {
    items.push({
      id: `sql:${sq.id}`,
      category: "sql",
      title: sq.name,
      subtitle: `${sq.engine.toUpperCase()}${
        sq.database ? ` / ${sq.database}` : ""
      } · ${sq.sql.replace(/\s+/g, " ").slice(0, 72)}`,
      badgeText: "SQL",
      savedSql: sq,
    });
  }

  // 6. Shell Command Snippets
  for (const sn of snippets) {
    items.push({
      id: `snip:${sn.id}`,
      category: "snippet",
      title: sn.name,
      subtitle: sn.command.replace(/\s+/g, " ").slice(0, 84),
      badgeText: t("palette.cat.snippet"),
      snippet: sn,
    });
  }

  // 7. Built-in Quick Actions
  const actions: Array<{
    key: NonNullable<PaletteUnifiedItem["actionKind"]>;
    title: string;
    subtitle: string;
  }> = [
    {
      key: "newConn",
      title: t("wb.newConnection"),
      subtitle: "SSH / Database / Redis / Kafka / VectorDB / RDP / VNC",
    },
    {
      key: "localTerm",
      title: t("wb.newLocalTerminal"),
      subtitle: "Shell / PowerShell / Zsh",
    },
    {
      key: "sshVault",
      title: t("palette.act.sshKeyVault"),
      subtitle: "Ed25519 / RSA / ssh-copy-id",
    },
    {
      key: "migration",
      title: t("palette.act.migration"),
      subtitle: "Navicat / Xshell / FinalShell / Termius / SecureCRT / DBeaver / .fsbackup",
    },
    {
      key: "cloudSync",
      title: t("palette.act.cloudSync"),
      subtitle: "iCloud / OneDrive / Git / WebDAV / S3",
    },
    {
      key: "toggleTheme",
      title: t("palette.act.toggleTheme"),
      subtitle: "Dark / Light",
    },
  ];

  for (const act of actions) {
    items.push({
      id: `act:${act.key}`,
      category: "action",
      title: act.title,
      subtitle: act.subtitle,
      badgeText: t("palette.cat.action"),
      actionKind: act.key,
    });
  }

  return items;
}
