import type { AgentExecOutput } from "../../types";

export type AiApprovalMode = "suggest" | "ask" | "auto";

export interface ProposedDiagCommand {
  argv: string[];
  display: string;
  purpose: string;
  risk: "low" | "elevated";
}

export interface AssistantTurn {
  id: string;
  userPrompt: string;
  usedExcerpt: boolean;
  answer: string;
  drafts: string[];
  proposedAction: ProposedDiagCommand | null;
  approvalStatus: "none" | "pending" | "approved" | "autoApproved" | "rejected";
  execOutput?: AgentExecOutput | null;
  execRunning?: boolean;
  error?: string | null;
}

const SAFE_READONLY_BINS = new Set([
  "uname",
  "hostname",
  "uptime",
  "whoami",
  "id",
  "pwd",
  "date",
  "df",
  "du",
  "free",
  "vm_stat",
  "ls",
  "stat",
  "wc",
  "head",
  "tail",
  "ps",
  "lsof",
  "ss",
  "netstat",
  "ip",
  "ifconfig",
  "docker",
  "systemctl",
  "journalctl",
  "which",
  "sw_vers",
]);

const MUTATING_SUBCOMMANDS = new Set([
  "rm",
  "rmi",
  "stop",
  "kill",
  "restart",
  "start",
  "exec",
  "run",
  "prune",
  "delete",
  "disable",
  "enable",
  "reload",
  "mask",
]);

export function splitCommandToArgv(cmd: string): string[] {
  const out: string[] = [];
  let cur = "";
  let quote: "'" | '"' | null = null;
  for (let i = 0; i < cmd.length; i++) {
    const ch = cmd[i];
    if (quote) {
      if (ch === quote) quote = null;
      else cur += ch;
    } else if (ch === "'" || ch === '"') {
      quote = ch;
    } else if (/\s/.test(ch)) {
      if (cur) {
        out.push(cur);
        cur = "";
      }
    } else {
      cur += ch;
    }
  }
  if (cur) out.push(cur);
  return out;
}

export function classifyDiagRisk(argv: string[]): "low" | "elevated" {
  if (argv.length === 0) return "elevated";
  const joined = argv.join(" ");
  if (/[|;&><`$()]/.test(joined)) return "elevated";
  const bin = argv[0].split(/[\\/]/).pop()?.toLowerCase() || "";
  if (!SAFE_READONLY_BINS.has(bin)) return "elevated";
  if (
    (bin === "docker" || bin === "systemctl") &&
    argv[1] &&
    MUTATING_SUBCOMMANDS.has(argv[1].toLowerCase())
  ) {
    return "elevated";
  }
  if (bin === "tail" && argv.some((a) => a === "-f" || a === "--follow")) {
    return "elevated";
  }
  return "low";
}

export function parseAssistantModelResponse(raw: string): {
  answer: string;
  drafts: string[];
  proposedAction: ProposedDiagCommand | null;
} {
  const trimmed = raw.trim();
  const fenced = /^```(?:json)?\s*([\s\S]*?)\s*```$/i.exec(trimmed);
  const candidate = fenced ? fenced[1].trim() : trimmed;

  try {
    const obj = JSON.parse(candidate) as {
      answer?: string;
      drafts?: string[];
      action?: { kind?: string; argv?: string[]; purpose?: string } | null;
    };
    if (obj && typeof obj === "object" && typeof obj.answer === "string") {
      const drafts = Array.isArray(obj.drafts)
        ? obj.drafts.filter(
            (d): d is string => typeof d === "string" && d.trim().length > 0
          )
        : [];
      let proposedAction: ProposedDiagCommand | null = null;
      if (
        obj.action &&
        typeof obj.action === "object" &&
        Array.isArray(obj.action.argv) &&
        obj.action.argv.length > 0
      ) {
        const argv = obj.action.argv.map(String).filter(Boolean);
        proposedAction = {
          argv,
          display: argv.join(" "),
          purpose: obj.action.purpose || "",
          risk: classifyDiagRisk(argv),
        };
      }
      return { answer: obj.answer, drafts, proposedAction };
    }
  } catch {
    // Fallback for plain text or fenced bash response
  }

  const drafts: string[] = [];
  const codeBlockRegex = /```(?:bash|sh|zsh|shell|powershell)?\s*([\s\S]*?)```/gi;
  let m: RegExpExecArray | null;
  while ((m = codeBlockRegex.exec(trimmed)) !== null) {
    const line = m[1]
      .split("\n")
      .map((l) => l.trim())
      .find((l) => l && !l.startsWith("#"));
    if (line) drafts.push(line);
  }
  if (drafts.length === 0 && !trimmed.includes("\n") && trimmed.length < 220) {
    drafts.push(trimmed);
  }
  return { answer: trimmed, drafts, proposedAction: null };
}

export function buildTerminalAiPrompts(params: {
  lang: string;
  scopeLabel: string;
  isSsh: boolean;
  platform: string;
  approvalMode: AiApprovalMode;
  turns: AssistantTurn[];
  excerpt: string;
  userQuestion: string;
}): { systemPrompt: string; userPrompt: string } {
  const {
    lang,
    scopeLabel,
    isSsh,
    platform,
    approvalMode,
    turns,
    excerpt,
    userQuestion,
  } = params;

  const systemPrompt = [
    "You are FastShell's collaborative terminal troubleshooting and shell command assistant.",
    `Respond in ${lang === "en" ? "English" : "Simplified Chinese"}.`,
    `Target scope: ${scopeLabel} (host OS: ${isSsh ? "remote POSIX/Linux" : platform}).`,
    'Return strictly one JSON object: {"answer":"concise explanation","drafts":["single-line shell command for manual insertion"],"action":null_or_object}.',
    approvalMode === "suggest"
      ? 'Approval mode is suggest-only: ALWAYS set "action": null and provide helpful command(s) in "drafts".'
      : 'When an isolated read-only diagnostic check helps answer the user, set "action": {"kind":"command","argv":["executable","arg1"],"purpose":"why this check is needed"} using direct executable argv without shell operators (no sh -c, pipes, redirects, or sudo). Put manual/mutating commands in "drafts".',
  ].join("\n");

  const historySummary = turns
    .slice(-4)
    .map((tr) => {
      const obs = tr.execOutput
        ? `\nObserved (${tr.proposedAction?.display}, exit ${tr.execOutput.exitCode}):\n${tr.execOutput.stdout.slice(0, 800)}`
        : "";
      return `User: ${tr.userPrompt}\nAssistant: ${tr.answer}${obs}`;
    })
    .join("\n---\n");

  const userPrompt = [
    historySummary ? `Prior conversation:\n${historySummary}\n` : "",
    excerpt ? `Recent terminal output:\n\`\`\`\n${excerpt}\n\`\`\`\n` : "",
    `User question: ${userQuestion}`,
  ]
    .filter(Boolean)
    .join("\n");

  return { systemPrompt, userPrompt };
}
