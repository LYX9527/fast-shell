import React from "react";
import type { Terminal } from "@xterm/xterm";
import { Radio, RotateCw } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionProfile, WorkspaceTab } from "../../types";
import { WorkbenchConfirmAlert } from "../WorkbenchChrome";
import { redactShellAuditCommand } from "./terminalAiHelpers";
import { liveBroadcastStore } from "./TerminalSnippetParamAndUploadModals";

export interface PendingProdRiskCommand {
  pattern: string;
  commandPreview: string;
  payloadToSend: string;
  mirrorSessions: number[];
  wasTypedInLine?: boolean;
}

export function extractCurrentPromptInfoFromXterm(term: Terminal | null): {
  rawLine: string;
  commandPart: string;
  isPasswordPrompt: boolean;
} {
  if (!term) return { rawLine: "", commandPart: "", isPasswordPrompt: false };
  try {
    const buf = term.buffer.active;
    if (buf.type === "alternate") {
      return { rawLine: "", commandPart: "", isPasswordPrompt: false };
    }
    let row = buf.baseY + buf.cursorY;
    const chunks: string[] = [];
    for (let guard = 0; guard < 6 && row >= 0; guard++) {
      const line = buf.getLine(row);
      if (!line) break;
      chunks.unshift(line.translateToString(true));
      if (!line.isWrapped) break;
      row -= 1;
    }
    const rawLine = chunks.join("").trimEnd();
    if (!rawLine) {
      return { rawLine: "", commandPart: "", isPasswordPrompt: false };
    }
    const isPasswordPrompt =
      /(?:password|passphrase|口令|密码|verification code|otp)[^:\r\n]{0,32}:\s*$/i.test(
        rawLine
      );
    // Strip common shell prompt prefixes (e.g. `root@prod:~# `, `[user@host dir]$ `, `PS C:\> `, `% `)
    const promptGlyphs = `#$%>${String.fromCharCode(10095, 10140)}`;
    const promptRe = new RegExp(
      `^(?:\\([^)]+\\)\\s*)?(?:\\[[^\\]]+\\]|[^\\s${promptGlyphs}]+@[^\\s${promptGlyphs}]+(?::[^\\s${promptGlyphs}]+)?|PS\\s+[A-Za-z]:[^\\r\\n>]*|[~./][^\\s${promptGlyphs}]*)?\\s*[${promptGlyphs}]\\s+`
    );
    const promptStripped = rawLine.replace(promptRe, "");
    return {
      rawLine,
      commandPart: promptStripped.trim(),
      isPasswordPrompt,
    };
  } catch {
    return { rawLine: "", commandPart: "", isPasswordPrompt: false };
  }
}

export function attachTerminalWorkbenchKeyGuard(
  term: Terminal,
  onOpenFindBar: () => void
): void {
  term.attachCustomKeyEventHandler((ev) => {
    if (ev.type !== "keydown") return true;
    const lowerKey = ev.key.toLowerCase();

    // macOS: Cmd+F opens terminal find bar
    if (ev.metaKey && !ev.ctrlKey && !ev.altKey && lowerKey === "f") {
      ev.preventDefault();
      onOpenFindBar();
      return false;
    }

    // Windows/Linux: Ctrl+Shift+F opens terminal find bar (plain Ctrl+F passes straight to shell!)
    if (
      !ev.metaKey &&
      ev.ctrlKey &&
      ev.shiftKey &&
      !ev.altKey &&
      lowerKey === "f"
    ) {
      ev.preventDefault();
      onOpenFindBar();
      return false;
    }

    // Prevent global workbench shortcuts (Ctrl+Shift+<Letter>, Ctrl+\, Ctrl+1..9) from feeding escape sequences into PTY
    if (
      (!ev.metaKey &&
        ev.ctrlKey &&
        ev.shiftKey &&
        !ev.altKey &&
        ["d", "w", "t", "b", "k", "n", "i"].includes(lowerKey)) ||
      (!ev.metaKey &&
        ev.ctrlKey &&
        !ev.altKey &&
        (ev.key === "\\" || ev.code === "Backslash")) ||
      ((ev.metaKey || ev.ctrlKey) &&
        !ev.shiftKey &&
        !ev.altKey &&
        ev.key >= "1" &&
        ev.key <= "9")
    ) {
      return false;
    }

    return true;
  });
}

export function resolveTerminalAuditScopeLabel(
  tab: WorkspaceTab,
  curProf?: ConnectionProfile
): string {
  if (tab.kind === "ssh") {
    return curProf ? `SSH ${curProf.user}@${curProf.host}` : `SSH ${tab.title}`;
  }
  if (tab.kind === "dockerExec") return `Docker ${tab.title}`;
  if (tab.kind === "localTerminal") return `Local (${tab.title})`;
  return `${tab.kind.toUpperCase()} ${tab.title}`;
}

export function recordTerminalCommandAudit(params: {
  scopeLabel: string;
  rawCommand: string;
  purpose: string;
  decision: "allow" | "ask" | "deny";
  risk: string;
  userChoice: string;
}): void {
  const redacted = redactShellAuditCommand(params.rawCommand);
  if (!redacted) return;
  void Backend.auditRecord({
    id: `aud-term-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`,
    timestampMs: Date.now(),
    scope: params.scopeLabel,
    command: redacted,
    purpose: params.purpose,
    decision: params.decision,
    risk: params.risk,
    userChoice: params.userChoice,
    exitCode: null,
    stdoutPreview: "",
    stderrPreview: "",
    elapsedMs: 0,
  }).catch(() => {});
}

export const TerminalLiveBroadcastBanner: React.FC<{
  sessionId: number;
}> = ({ sessionId }) => {
  const { t } = useI18n();
  return (
    <div
      style={{
        height: 25,
        padding: "0 10px",
        background: "rgba(245, 158, 11, 0.16)",
        borderBottom: "1px solid rgba(245, 158, 11, 0.45)",
        display: "flex",
        alignItems: "center",
        justifyContent: "space-between",
        fontSize: 11,
        color: "#fbbf24",
        fontWeight: 600,
      }}
    >
      <span style={{ display: "inline-flex", alignItems: "center", gap: 6 }}>
        <Radio size={12} />
        <span>{t("term.liveBroadcastBanner")}</span>
      </span>
      <button
        type="button"
        className="fs-btn compact"
        style={{ height: 19, padding: "0 7px", fontSize: 10.5 }}
        onClick={() => liveBroadcastStore.removeTargetSession(sessionId)}
      >
        {t("term.stopLiveBroadcast")}
      </button>
    </div>
  );
};

export const TerminalDisconnectedBanner: React.FC<{
  onReconnect: () => void;
}> = ({ onReconnect }) => {
  const { t } = useI18n();
  return (
    <div
      style={{
        padding: "5px 11px",
        background: "var(--fs-selected)",
        borderBottom: "1px solid var(--fs-track)",
        display: "flex",
        alignItems: "center",
        justifyContent: "space-between",
        gap: 10,
        fontSize: 11.5,
        color: "var(--fs-warning)",
      }}
    >
      <span>{t("连接已断开 · 按回车或点击重新连接")}</span>
      <button
        type="button"
        className="fs-btn fs-btn-primary compact"
        onClick={onReconnect}
      >
        <RotateCw size={11} />
        <span>{t("重新连接")}</span>
      </button>
    </div>
  );
};

export const TerminalProdRiskConfirmModal: React.FC<{
  pending: PendingProdRiskCommand;
  sessionId: number | null;
  getAuditScopeLabel: () => string;
  onClearPending: () => void;
}> = ({ pending, sessionId, getAuditScopeLabel, onClearPending }) => {
  const { t } = useI18n();
  return (
    <WorkbenchConfirmAlert
      title={t("env.prodShellRiskTitle")}
      message={t(
        "env.prodShellRiskDesc",
        pending.pattern,
        pending.commandPreview
      )}
      confirmLabel={t("env.confirmExecuteProd")}
      danger
      onCancel={() => {
        onClearPending();
        // Send Ctrl+U (`\x15`) immediately to wipe any dangerous characters already typed into the remote PTY!
        if (pending.wasTypedInLine) {
          if (sessionId != null) {
            void Backend.writeTerminal(sessionId, "\x15");
          }
          if (pending.mirrorSessions.length > 0) {
            void Backend.broadcastTerminal(pending.mirrorSessions, "\x15");
          }
        }
        recordTerminalCommandAudit({
          scopeLabel: getAuditScopeLabel(),
          rawCommand: pending.commandPreview,
          purpose: `PROD dangerous command guardrail (${pending.pattern})`,
          decision: "deny",
          risk: `elevated:${pending.pattern}`,
          userChoice: "cancelled",
        });
      }}
      onConfirm={() => {
        onClearPending();
        recordTerminalCommandAudit({
          scopeLabel: getAuditScopeLabel(),
          rawCommand: pending.commandPreview,
          purpose: `PROD dangerous command guardrail (${pending.pattern})`,
          decision: "ask",
          risk: `elevated:${pending.pattern}`,
          userChoice: "approved",
        });
        if (sessionId != null) {
          void Backend.writeTerminal(sessionId, pending.payloadToSend);
        }
        if (pending.mirrorSessions.length > 0) {
          void Backend.broadcastTerminal(
            pending.mirrorSessions,
            pending.payloadToSend
          );
        }
      }}
    />
  );
};
