import type {
  ApiEnvironmentModel,
  ConnectionGroup,
  ConnectionProfile,
  EnvTierKind,
  WorkspaceTab,
} from "../../types";

export interface EnvTierVisualMeta {
  tier: Exclude<EnvTierKind, "">;
  badgeLabel: string;
  shortLabel: string;
  badgeClass: string;
  color: string;
  dotColor: string;
  bgColor: string;
  borderColor: string;
}

export const ENV_TIER_META: Record<
  Exclude<EnvTierKind, "">,
  EnvTierVisualMeta
> = {
  local: {
    tier: "local",
    badgeLabel: "LOCAL",
    shortLabel: "LOCAL",
    badgeClass: "tier-local",
    color: "#34d399",
    dotColor: "#34d399",
    bgColor: "rgba(52, 211, 153, 0.14)",
    borderColor: "rgba(52, 211, 153, 0.45)",
  },
  dev: {
    tier: "dev",
    badgeLabel: "DEV",
    shortLabel: "DEV",
    badgeClass: "tier-dev",
    color: "#38bdf8",
    dotColor: "#38bdf8",
    bgColor: "rgba(56, 189, 248, 0.14)",
    borderColor: "rgba(56, 189, 248, 0.45)",
  },
  staging: {
    tier: "staging",
    badgeLabel: "STAGING",
    shortLabel: "STAGING",
    badgeClass: "tier-staging",
    color: "#fbbf24",
    dotColor: "#fbbf24",
    bgColor: "rgba(251, 191, 36, 0.15)",
    borderColor: "rgba(251, 191, 36, 0.48)",
  },
  prod: {
    tier: "prod",
    badgeLabel: "PROD",
    shortLabel: "PROD",
    badgeClass: "tier-prod",
    color: "#f87171",
    dotColor: "#f87171",
    bgColor: "rgba(248, 113, 113, 0.16)",
    borderColor: "rgba(248, 113, 113, 0.62)",
  },
};

export function normalizeEnvTier(raw?: string | null): EnvTierKind {
  const clean = (raw || "").trim().toLowerCase();
  if (
    clean === "local" ||
    clean === "dev" ||
    clean === "staging" ||
    clean === "prod"
  ) {
    return clean;
  }
  return "";
}

export function resolveProfileEnvTier(
  profile: ConnectionProfile | undefined | null,
  groups: ConnectionGroup[] = []
): EnvTierKind {
  if (!profile) return "";
  const direct = normalizeEnvTier(profile.options?.envTier);
  if (direct) return direct;

  if (profile.groupId && groups.length > 0) {
    const byId = new Map(groups.map((g) => [g.id, g]));
    let cur = byId.get(profile.groupId);
    const seen = new Set<string>();
    while (cur && !seen.has(cur.id)) {
      seen.add(cur.id);
      const grpTier = normalizeEnvTier(cur.envTier);
      if (grpTier) return grpTier;
      cur = cur.parentId ? byId.get(cur.parentId) : undefined;
    }
  }
  return "";
}

export function resolveProfileLinkedApiEnvId(
  profile: ConnectionProfile | undefined | null,
  groups: ConnectionGroup[] = []
): string | null {
  if (!profile) return null;
  if (profile.options?.linkedApiEnvId) {
    return profile.options.linkedApiEnvId;
  }
  if (profile.groupId && groups.length > 0) {
    const byId = new Map(groups.map((g) => [g.id, g]));
    let cur = byId.get(profile.groupId);
    const seen = new Set<string>();
    while (cur && !seen.has(cur.id)) {
      seen.add(cur.id);
      if (cur.linkedApiEnvId) return cur.linkedApiEnvId;
      cur = cur.parentId ? byId.get(cur.parentId) : undefined;
    }
  }
  return null;
}

export function inferApiEnvTier(
  env: ApiEnvironmentModel | undefined | null
): EnvTierKind {
  if (!env) return "";
  const n = env.name.trim().toLowerCase();
  if (/\bprod\b|production|生产|线上|正式/.test(n)) return "prod";
  if (/\bstaging\b|\buata?\b|\bpre\b|预发|准生产/.test(n)) return "staging";
  if (/\bdev\b|develop|开发|测试|\btest\b|\bqa\b/.test(n)) return "dev";
  if (/\blocal\b|localhost|本机|本地/.test(n)) return "local";
  return "";
}

export function resolveTabEnvTier(
  tab: WorkspaceTab | undefined | null,
  profiles: ConnectionProfile[],
  groups: ConnectionGroup[],
  apiEnvironments: ApiEnvironmentModel[] = []
): EnvTierKind {
  if (!tab) return "";
  if (tab.kind === "api") {
    const envId = tab.apiRequest?.environmentId;
    if (envId) {
      const env = apiEnvironments.find((e) => e.id === envId);
      return inferApiEnvTier(env);
    }
    return "";
  }
  if (tab.profileId) {
    const prof = profiles.find((p) => p.id === tab.profileId);
    return resolveProfileEnvTier(prof, groups);
  }
  return "";
}

const DANGEROUS_SHELL_PATTERNS: Array<{ re: RegExp; label: string }> = [
  { re: /(?:^|[;&|\s])(?:sudo\s+)?rm\s+-[A-Za-z]*r[A-Za-z]*f\b|(?:^|[;&|\s])(?:sudo\s+)?rm\s+-[A-Za-z]*f[A-Za-z]*r\b/i, label: "rm -rf" },
  { re: /(?:^|[;&|\s])(?:sudo\s+)?mkfs(?:\.[A-Za-z0-9_]+)?\b/i, label: "mkfs" },
  { re: /(?:^|[;&|\s])(?:sudo\s+)?reboot\b/i, label: "reboot" },
  { re: /(?:^|[;&|\s])(?:sudo\s+)?shutdown\b/i, label: "shutdown" },
  { re: /(?:^|[;&|\s])(?:sudo\s+)?iptables\s+-F\b/i, label: "iptables -F" },
  { re: /(?:^|[;&|\s])(?:sudo\s+)?dd\s+if=/i, label: "dd if=" },
];

export function detectDangerousShellCommand(raw: string): string | null {
  if (!raw || !raw.trim()) return null;
  for (const item of DANGEROUS_SHELL_PATTERNS) {
    if (item.re.test(raw)) {
      return item.label;
    }
  }
  return null;
}

export function isProdApiWriteMethod(method: string): boolean {
  const m = (method || "GET").trim().toUpperCase();
  return m === "POST" || m === "PUT" || m === "DELETE" || m === "PATCH";
}

/**
 * Local zero-trust regex redactor for Cross-Pane Troubleshooting AI Copilot.
 * Masks Authorization, Bearer tokens, passwords, secrets, and API keys locally.
 */
export function redactSensitiveText(input: string): string {
  if (!input) return "";
  return input
    .replace(
      /\b(Authorization|Proxy-Authorization|X-API-Key|Api-Key|X-Auth-Token)\s*:\s*([^\r\n"']+)/gi,
      "$1: [REDACTED]"
    )
    .replace(/\bBearer\s+[A-Za-z0-9\-._~+/]+=*/gi, "Bearer [REDACTED]")
    .replace(/\bBasic\s+[A-Za-z0-9+/]{8,}=*/gi, "Basic [REDACTED]")
    .replace(
      /("?(?:password|passwd|pwd|secret|api_key|apiKey|access_token|refresh_token|private_key|client_secret)"?\s*[:=]\s*)(?:"[^"]*"|'[^']*'|[^\s,&;}\r\n]+)/gi,
      "$1\"[REDACTED]\""
    )
    .replace(
      /([?&](?:password|token|access_token|api_key|secret)=)[^&\s#]+/gi,
      "$1[REDACTED]"
    );
}

/* ============================================================================
   Cross-Pane Split-Screen Context Bus (for Cross-Stack AI Troubleshooting)
   ============================================================================ */

export interface SplitApiTelemetrySnapshot {
  method: string;
  url: string;
  status: number;
  elapsedMs: number;
  requestBodyExcerpt: string;
  responseBodyExcerpt: string;
  updatedAt: number;
}

export interface SplitTerminalTelemetrySnapshot {
  tabId: string;
  title: string;
  recentLines: string;
  updatedAt: number;
}

export interface SplitDbTelemetrySnapshot {
  tabId: string;
  engine: string;
  database: string;
  tableName: string;
  columnsSummary: string;
  ddlExcerpt: string;
  updatedAt: number;
}

class WorkbenchSplitContextStore {
  private lastApi: SplitApiTelemetrySnapshot | null = null;
  private terminals = new Map<string, SplitTerminalTelemetrySnapshot>();
  private databases = new Map<string, SplitDbTelemetrySnapshot>();

  recordApiExchange(snap: SplitApiTelemetrySnapshot): void {
    this.lastApi = {
      ...snap,
      url: redactSensitiveText(snap.url),
      requestBodyExcerpt: redactSensitiveText(
        snap.requestBodyExcerpt.slice(0, 1200)
      ),
      responseBodyExcerpt: redactSensitiveText(
        snap.responseBodyExcerpt.slice(0, 1600)
      ),
    };
  }

  recordTerminalLines(tabId: string, title: string, rawText: string): void {
    const lines = rawText
      .split(/\r?\n/)
      .filter((l) => l.trim().length > 0)
      .slice(-60)
      .join("\n");
    if (!lines) return;
    this.terminals.set(tabId, {
      tabId,
      title,
      recentLines: redactSensitiveText(lines),
      updatedAt: Date.now(),
    });
  }

  recordDbSchema(snap: SplitDbTelemetrySnapshot): void {
    this.databases.set(snap.tabId, {
      ...snap,
      ddlExcerpt: redactSensitiveText(snap.ddlExcerpt.slice(0, 1600)),
    });
  }

  removeTab(tabId: string): void {
    this.terminals.delete(tabId);
    this.databases.delete(tabId);
  }

  buildRedactedCrossStackDigest(excludeTabId?: string): string {
    const sections: string[] = [];
    if (this.lastApi) {
      const a = this.lastApi;
      sections.push(
        [
          `[API Recent Exchange] ${a.method} ${a.url} -> HTTP ${a.status} (${a.elapsedMs} ms)`,
          a.requestBodyExcerpt ? `Request Body:\n${a.requestBodyExcerpt}` : "",
          a.responseBodyExcerpt ? `Response Body:\n${a.responseBodyExcerpt}` : "",
        ]
          .filter(Boolean)
          .join("\n")
      );
    }

    const termList = Array.from(this.terminals.values())
      .filter((t) => t.tabId !== excludeTabId)
      .sort((a, b) => b.updatedAt - a.updatedAt)
      .slice(0, 2);
    for (const tm of termList) {
      sections.push(
        `[Terminal Pane: ${tm.title} (Last 60 Lines)]\n${tm.recentLines}`
      );
    }

    const dbList = Array.from(this.databases.values())
      .filter((d) => d.tabId !== excludeTabId)
      .sort((a, b) => b.updatedAt - a.updatedAt)
      .slice(0, 2);
    for (const db of dbList) {
      sections.push(
        [
          `[Database Pane: ${db.engine.toUpperCase()} / ${db.database}${
            db.tableName ? ` · Table ${db.tableName}` : ""
          }]`,
          db.columnsSummary ? `Columns: ${db.columnsSummary}` : "",
          db.ddlExcerpt ? `DDL:\n${db.ddlExcerpt}` : "",
        ]
          .filter(Boolean)
          .join("\n")
      );
    }

    return redactSensitiveText(sections.join("\n\n---\n\n"));
  }
}

export const workbenchSplitContextStore = new WorkbenchSplitContextStore();
