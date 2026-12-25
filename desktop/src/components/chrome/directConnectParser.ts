import type {
  ConnectionProfile,
  EnvTierKind,
  WorkbenchTopologyPreset,
} from "../../types";

export type DirectPaletteInstruction =
  | {
      kind: "tempConnect";
      label: string;
      subtitle: string;
      profile: ConnectionProfile;
      password?: string;
    }
  | {
      kind: "switchEnv";
      envTier: EnvTierKind;
      label: string;
      subtitle: string;
    }
  | {
      kind: "splitTopology";
      preset: WorkbenchTopologyPreset;
      label: string;
      subtitle: string;
    }
  | {
      kind: "openTool";
      tool: "netdiag" | "incident" | "filesql" | "newWindow";
      label: string;
      subtitle: string;
    };

function makeAdhocProfile(
  partial: Partial<ConnectionProfile> & Pick<ConnectionProfile, "kind" | "name">
): ConnectionProfile {
  return {
    id: `adhoc-${Date.now()}`,
    name: partial.name,
    group: "",
    groupId: null,
    kind: partial.kind,
    engine: partial.engine || "",
    host: partial.host || "127.0.0.1",
    port: partial.port || 22,
    user: partial.user || "",
    database: partial.database || "",
    filePath: partial.filePath || "",
    tlsMode: partial.tlsMode || "automatic",
    caPem: "",
    sshTunnelProfileId: "",
    sshHops: [],
    authMode: partial.authMode || "password",
    options: partial.options || {},
    updatedAt: Math.floor(Date.now() / 1000),
  };
}

export function parsePaletteDirectInput(
  rawInput: string,
  t: (key: string, ...args: Array<string | number>) => string
): DirectPaletteInstruction[] {
  const q = rawInput.trim();
  if (!q) return [];
  const out: DirectPaletteInstruction[] = [];

  // 1. `> ...` workbench slash/chevron commands
  if (q.startsWith(">")) {
    const cmd = q.slice(1).trim().toLowerCase();
    if (!cmd || "env".startsWith(cmd) || cmd.startsWith("env")) {
      const arg = cmd.replace(/^env\s*/, "").trim();
      const tiers: Array<{ tier: EnvTierKind; name: string }> = [
        { tier: "prod", name: "PROD" },
        { tier: "staging", name: "STAGING" },
        { tier: "dev", name: "DEV" },
        { tier: "local", name: "LOCAL" },
        { tier: "", name: "ALL" },
      ];
      for (const item of tiers) {
        if (!arg || item.name.toLowerCase().includes(arg)) {
          out.push({
            kind: "switchEnv",
            envTier: item.tier,
            label: t("palette.cmdEnvSwitch", item.name),
            subtitle: `> env ${item.name.toLowerCase()}`,
          });
        }
      }
    }
    if (!cmd || "split".includes(cmd) || cmd.startsWith("split") || cmd.startsWith("grid")) {
      const presets: Array<{ id: WorkbenchTopologyPreset; nameKey: string; hint: string }> = [
        { id: "split", nameKey: "layout.splitLr", hint: "> split" },
        { id: "splitVertical", nameKey: "layout.splitTb", hint: "> splitv" },
        { id: "left1Right2", nameKey: "layout.left1Right2", hint: "> split3" },
        { id: "grid", nameKey: "layout.grid2x2", hint: "> grid" },
        { id: "single", nameKey: "layout.single", hint: "> single" },
      ];
      for (const p of presets) {
        out.push({
          kind: "splitTopology",
          preset: p.id,
          label: t("palette.cmdSplit", t(p.nameKey)),
          subtitle: p.hint,
        });
      }
    }
    if (!cmd || "diag".includes(cmd) || "net".includes(cmd) || "tls".includes(cmd)) {
      out.push({
        kind: "openTool",
        tool: "netdiag",
        label: t("palette.cmdNetDiag"),
        subtitle: "> diag (TCP / MTR / DNS / X.509 TLS)",
      });
    }
    if (!cmd || "report".includes(cmd) || "incident".includes(cmd) || "postmortem".includes(cmd)) {
      out.push({
        kind: "openTool",
        tool: "incident",
        label: t("palette.cmdIncident"),
        subtitle: "> report (Zero-Trust Redacted Markdown / HTML)",
      });
    }
    if (!cmd || "filesql".includes(cmd) || "parquet".includes(cmd) || "csv".includes(cmd)) {
      out.push({
        kind: "openTool",
        tool: "filesql",
        label: t("palette.cmdFileSql"),
        subtitle: "> filesql (.parquet / .csv / .tsv / .jsonl)",
      });
    }
    return out;
  }

  // 2. Direct `ssh [user@]host[:port] [-p port]`
  const sshMatch = q.match(
    /^ssh\s+(?:-p\s+(\d+)\s+)?(?:([^@\s]+)@)?([A-Za-z0-9.-]+|\[[0-9a-fA-F:]+\])(?::(\d+))?(?:\s+-p\s+(\d+))?$/i
  );
  if (sshMatch) {
    const user = sshMatch[2] || "root";
    const host = sshMatch[3];
    const port = Number(sshMatch[1] || sshMatch[4] || sshMatch[5] || 22);
    const addr = `${user}@${host}:${port}`;
    out.push({
      kind: "tempConnect",
      label: t("palette.directSshTitle", addr),
      subtitle: "SSH Ad-hoc Quick Session",
      profile: makeAdhocProfile({
        kind: "ssh",
        name: `${user}@${host}`,
        host,
        port,
        user,
      }),
    });
    return out;
  }

  // 3. Direct Database / Middleware URIs: mysql://, postgres://, redis://, mongodb://, s3://
  const uriMatch = q.match(
    /^(mysql|mariadb|postgres|postgresql|clickhouse|redis|rediss|mongodb|kafka|s3):\/\/(.+)$/i
  );
  if (uriMatch) {
    try {
      const parsed = new URL(q);
      const scheme = uriMatch[1].toLowerCase();
      const host = parsed.hostname || "127.0.0.1";
      const user = decodeURIComponent(parsed.username || "");
      const password = decodeURIComponent(parsed.password || "");
      const dbName = parsed.pathname.replace(/^\/+/, "");

      if (scheme === "redis" || scheme === "rediss") {
        const port = Number(parsed.port || 6379);
        out.push({
          kind: "tempConnect",
          label: t("palette.directUriTitle", "Redis", `${host}:${port}`),
          subtitle: q.replace(/:([^:@/]+)@/, ":***@"),
          password: password || undefined,
          profile: makeAdhocProfile({
            kind: "redis",
            name: `Redis ${host}:${port}`,
            host,
            port,
            user,
            database: dbName || "0",
            tlsMode: scheme === "rediss" ? "automatic" : "plain",
          }),
        });
      } else if (scheme === "mongodb") {
        const port = Number(parsed.port || 27017);
        out.push({
          kind: "tempConnect",
          label: t("palette.directUriTitle", "MongoDB", `${host}:${port}`),
          subtitle: q.replace(/:([^:@/]+)@/, ":***@"),
          password: password || undefined,
          profile: makeAdhocProfile({
            kind: "mongodb",
            engine: "mongodb",
            name: `Mongo ${host}/${dbName || "admin"}`,
            host,
            port,
            user,
            database: dbName || "admin",
          }),
        });
      } else if (scheme === "s3") {
        out.push({
          kind: "tempConnect",
          label: t("palette.directUriTitle", "S3", host),
          subtitle: q,
          profile: makeAdhocProfile({
            kind: "s3",
            engine: "s3",
            name: `S3 ${host}`,
            host,
            port: 443,
            database: host,
          }),
        });
      } else if (scheme === "kafka") {
        const port = Number(parsed.port || 9092);
        out.push({
          kind: "tempConnect",
          label: t("palette.directUriTitle", "Kafka", `${host}:${port}`),
          subtitle: q,
          profile: makeAdhocProfile({
            kind: "kafka",
            name: `Kafka ${host}:${port}`,
            host,
            port,
          }),
        });
      } else {
        const engine =
          scheme === "postgresql" || scheme === "postgres"
            ? "postgres"
            : scheme;
        const defPort =
          engine === "postgres" ? 5432 : engine === "clickhouse" ? 8123 : 3306;
        const port = Number(parsed.port || defPort);
        out.push({
          kind: "tempConnect",
          label: t(
            "palette.directUriTitle",
            engine.toUpperCase(),
            `${host}:${port}/${dbName}`
          ),
          subtitle: q.replace(/:([^:@/]+)@/, ":***@"),
          password: password || undefined,
          profile: makeAdhocProfile({
            kind: "database",
            engine,
            name: `${engine.toUpperCase()} ${host}/${dbName || "default"}`,
            host,
            port,
            user,
            database: dbName,
          }),
        });
      }
    } catch {
      // ignore incomplete URL while user is still typing
    }
  }

  return out;
}
