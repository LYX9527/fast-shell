import React, { useEffect, useRef, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  CheckCircle2,
  Copy,
  CornerDownLeft,
  Play,
  Plus,
  ShieldAlert,
  ShieldCheck,
  Sparkles,
  Terminal as TerminalIcon,
  X,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  WorkbenchSettings,
  WorkspaceTab,
} from "../../types";
import { WorkbenchSegmented, WorkbenchSwitch } from "../WorkbenchChrome";
import { AiProviderBrandIcon } from "../common/VendorBrandIcons";
import { parseAiProfilesStore } from "../chrome/preferences/preferencesData";
import { workbenchSplitContextStore } from "../workbench/envContextHelpers";
import {
  type AiApprovalMode,
  type AssistantTurn,
  buildTerminalAiPrompts,
  classifyDiagRisk,
  parseAssistantModelResponse,
  type ProposedDiagCommand,
  splitCommandToArgv,
} from "./terminalAiHelpers";

export interface TerminalAiAssistantDockProps {
  visible: boolean;
  sideDock: boolean;
  tab: WorkspaceTab;
  profile?: ConnectionProfile;
  settings: WorkbenchSettings;
  getSessionId: () => number | null;
  getTerminalExcerpt: () => string;
  onInsertCommand: (cmd: string) => void;
  onClose: () => void;
  onStatusMessage: (msg: string) => void;
}

export const TerminalAiAssistantDock: React.FC<TerminalAiAssistantDockProps> = ({
  visible,
  sideDock,
  tab,
  profile,
  settings,
  getSessionId,
  getTerminalExcerpt,
  onInsertCommand,
  onClose,
  onStatusMessage,
}) => {
  const { t, lang, platform } = useI18n();
  const [turns, setTurns] = useState<AssistantTurn[]>([]);
  const [prompt, setPrompt] = useState("");
  const [includeExcerpt, setIncludeExcerpt] = useState(true);
  const [includeSplitContext, setIncludeSplitContext] = useState(false);
  const [approvalMode, setApprovalMode] = useState<AiApprovalMode>("ask");
  const [busy, setBusy] = useState(false);
  const scrollEndRef = useRef<HTMLDivElement | null>(null);

  useEffect(() => {
    scrollEndRef.current?.scrollIntoView({ behavior: "smooth" });
  }, [turns.length, busy]);

  if (!visible) return null;

  const activeAiProfile = (() => {
    const store = parseAiProfilesStore(settings);
    return (
      store.profiles.find((p) => p.id === store.preferredId) ??
      store.profiles[0] ??
      null
    );
  })();

  const isSsh = tab.kind === "ssh";
  const scopeLabel = isSsh
    ? profile
      ? `SSH ${profile.user}@${profile.host}`
      : `SSH ${tab.title}`
    : tab.kind === "dockerExec"
    ? `Docker ${tab.title}`
    : t("wb.localTerminal");

  const runDiagnosticAction = async (
    turnId: string,
    cmd: ProposedDiagCommand,
    autoApproved: boolean
  ) => {
    setTurns((prev) =>
      prev.map((tr) =>
        tr.id === turnId
          ? {
              ...tr,
              execRunning: true,
              approvalStatus: autoApproved ? "autoApproved" : "approved",
            }
          : tr
      )
    );
    const startMs = Date.now();
    try {
      const sid = getSessionId();
      const out =
        isSsh && sid != null
          ? await Backend.sshAgentExec(sid, cmd.argv)
          : await Backend.localAgentExec(cmd.argv);
      const elapsedMs = Date.now() - startMs;

      await Backend.auditRecord({
        id: `aud-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`,
        timestampMs: Date.now(),
        scope: scopeLabel,
        command: cmd.display,
        purpose: cmd.purpose || "Terminal AI diagnostic check",
        decision: autoApproved ? "allow" : "ask",
        risk: cmd.risk,
        userChoice: autoApproved ? "auto-approved" : "approved",
        exitCode: out.exitCode,
        stdoutPreview: out.stdout.slice(0, 500),
        stderrPreview: out.stderr.slice(0, 500),
        elapsedMs,
      }).catch(() => {});

      setTurns((prev) =>
        prev.map((tr) =>
          tr.id === turnId
            ? { ...tr, execRunning: false, execOutput: out }
            : tr
        )
      );
    } catch (err) {
      setTurns((prev) =>
        prev.map((tr) =>
          tr.id === turnId
            ? { ...tr, execRunning: false, error: String(err) }
            : tr
        )
      );
    }
  };

  const rejectDiagnosticAction = async (
    turnId: string,
    cmd: ProposedDiagCommand
  ) => {
    setTurns((prev) =>
      prev.map((tr) =>
        tr.id === turnId ? { ...tr, approvalStatus: "rejected" } : tr
      )
    );
    await Backend.auditRecord({
      id: `aud-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`,
      timestampMs: Date.now(),
      scope: scopeLabel,
      command: cmd.display,
      purpose: cmd.purpose || "Terminal AI diagnostic check",
      decision: "deny",
      risk: cmd.risk,
      userChoice: "rejected",
      exitCode: null,
      stdoutPreview: "",
      stderrPreview: "",
      elapsedMs: 0,
    }).catch(() => {});
  };

  const submitPrompt = async () => {
    const clean = prompt.trim();
    if (!clean || busy) return;
    setPrompt("");
    setBusy(true);

    const localExcerpt = includeExcerpt ? getTerminalExcerpt() : "";
    const crossPaneDigest = includeSplitContext
      ? workbenchSplitContextStore.buildRedactedCrossStackDigest(tab.id)
      : "";
    const excerpt = [
      localExcerpt,
      crossPaneDigest
        ? `[Cross-Pane Split Troubleshooting Context (Redacted)]\n${crossPaneDigest}`
        : "",
    ]
      .filter(Boolean)
      .join("\n\n===\n\n");
    const turnId = `turn-${Date.now()}`;
    const { systemPrompt, userPrompt } = buildTerminalAiPrompts({
      lang,
      scopeLabel,
      isSsh,
      platform,
      approvalMode,
      turns,
      excerpt,
      userQuestion: clean,
    });

    try {
      let rawReply = "";
      const resolvedProvider =
        settings.aiProvider ||
        (() => {
          const store = parseAiProfilesStore(settings);
          return (
            store.profiles.find((p) => p.id === store.preferredId)?.provider ||
            store.profiles[0]?.provider
          );
        })();
      try {
        rawReply = await Backend.aiAssistantChat({
          provider: resolvedProvider,
          endpoint: settings.aiEndpoint,
          model: settings.aiModel,
          systemPrompt,
          userPrompt,
        });
      } catch {
        const fallbackCmd = await Backend.aiDraftQuery("shell", excerpt, clean);
        rawReply = JSON.stringify({
          answer: t("已为你生成建议命令："),
          drafts: fallbackCmd ? [fallbackCmd.trim()] : [],
          action: null,
        });
      }

      const parsed = parseAssistantModelResponse(rawReply);
      let action = approvalMode === "suggest" ? null : parsed.proposedAction;
      if (
        !action &&
        approvalMode !== "suggest" &&
        parsed.drafts.length === 1 &&
        !/[|;&><`$()]/.test(parsed.drafts[0])
      ) {
        const argv = splitCommandToArgv(parsed.drafts[0]);
        if (classifyDiagRisk(argv) === "low") {
          action = {
            argv,
            display: argv.join(" "),
            purpose: t("执行只读诊断命令收集环境信息"),
            risk: "low",
          };
        }
      }

      const canAutoRun =
        Boolean(action) &&
        approvalMode === "auto" &&
        action?.risk === "low" &&
        tab.kind !== "dockerExec";

      const newTurn: AssistantTurn = {
        id: turnId,
        userPrompt: clean,
        usedExcerpt: Boolean(excerpt),
        answer: parsed.answer,
        drafts: parsed.drafts,
        proposedAction: action,
        approvalStatus: !action
          ? "none"
          : canAutoRun
          ? "autoApproved"
          : "pending",
      };

      setTurns((prev) => [...prev, newTurn]);
      if (action && canAutoRun) {
        void runDiagnosticAction(turnId, action, true);
      }
    } catch (err) {
      onStatusMessage(String(err));
      setTurns((prev) => [
        ...prev,
        {
          id: turnId,
          userPrompt: clean,
          usedExcerpt: Boolean(excerpt),
          answer: "",
          drafts: [],
          proposedAction: null,
          approvalStatus: "none",
          error: String(err),
        },
      ]);
    } finally {
      setBusy(false);
    }
  };

  return (
    <div
      style={{
        width: sideDock ? 348 : "100%",
        height: sideDock ? "100%" : 258,
        flexShrink: 0,
        borderLeft: sideDock ? "1px solid var(--fs-track)" : undefined,
        borderTop: !sideDock ? "1px solid var(--fs-track)" : undefined,
        background: "var(--fs-surface)",
        display: "flex",
        flexDirection: "column",
        minHeight: 0,
      }}
    >
      <div
        style={{
          padding: "7px 10px",
          borderBottom: "1px solid var(--fs-track)",
          display: "flex",
          flexDirection: "column",
          gap: 6,
        }}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
          <AiProviderBrandIcon
            provider={activeAiProfile?.provider || settings.aiProvider}
            endpoint={activeAiProfile?.endpoint || settings.aiEndpoint}
            size={17}
          />
          <strong style={{ fontSize: 12.5 }}>{t("终端助手")}</strong>
          <span
            className="fs-mono"
            style={{
              fontSize: 10,
              color: "var(--fs-muted)",
              overflow: "hidden",
              textOverflow: "ellipsis",
              whiteSpace: "nowrap",
              flex: 1,
            }}
          >
            {scopeLabel}
          </span>
          <button
            type="button"
            className="fs-btn-icon sm"
            title={t("新对话")}
            onClick={() => setTurns([])}
          >
            <Plus size={12} />
          </button>
          <button
            type="button"
            className="fs-btn-icon sm"
            title={t("common.close")}
            onClick={onClose}
          >
            <X size={12} />
          </button>
        </div>

        <WorkbenchSegmented
          value={approvalMode}
          options={[
            { value: "suggest", label: t("仅建议") },
            { value: "ask", label: t("请求批准") },
            { value: "auto", label: t("帮我批准") },
          ]}
          onChange={setApprovalMode}
          style={{ width: "100%" }}
        />
      </div>

      <div
        style={{
          flex: 1,
          minHeight: 0,
          overflowY: "auto",
          padding: 10,
          background: "var(--fs-listing)",
          display: "flex",
          flexDirection: "column",
          gap: 10,
          fontSize: 11.5,
        }}
      >
        {turns.length === 0 && !busy && (
          <div style={{ color: "var(--fs-muted)", lineHeight: 1.45 }}>
            {t(
              "描述你遇到的问题或需要的 Shell 命令。助手可根据终端上下文生成命令，或在获准后在独立通道执行诊断检查。"
            )}
          </div>
        )}

        {turns.map((tr) => (
          <div
            key={tr.id}
            style={{ display: "flex", flexDirection: "column", gap: 6 }}
          >
            <div
              style={{
                padding: "6px 9px",
                borderRadius: 5,
                background: "var(--fs-selected)",
                userSelect: "text",
              }}
            >
              <div>{tr.userPrompt}</div>
              {tr.usedExcerpt && (
                <div
                  style={{ fontSize: 10, color: "var(--fs-muted)", marginTop: 2 }}
                >
                  {t("已附带最近终端输出")}
                </div>
              )}
            </div>

            {tr.answer && (
              <div
                style={{
                  lineHeight: 1.48,
                  whiteSpace: "pre-wrap",
                  userSelect: "text",
                }}
              >
                {tr.answer}
              </div>
            )}

            {tr.drafts.map((cmd, idx) => (
              <div
                key={idx}
                style={{
                  padding: 7,
                  borderRadius: 5,
                  background: "var(--fs-surface)",
                  border: "1px solid var(--fs-track)",
                  display: "flex",
                  flexDirection: "column",
                  gap: 5,
                }}
              >
                <pre
                  className="fs-mono"
                  style={{
                    margin: 0,
                    fontSize: 11,
                    whiteSpace: "pre-wrap",
                    wordBreak: "break-all",
                    userSelect: "text",
                  }}
                >
                  {cmd}
                </pre>
                <div
                  style={{ display: "flex", justifyContent: "flex-end", gap: 5 }}
                >
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={() => {
                      void writeText(cmd);
                      onStatusMessage(t("common.copied"));
                    }}
                  >
                    <Copy size={10} />
                    <span>{t("common.copy")}</span>
                  </button>
                  <button
                    type="button"
                    className="fs-btn fs-btn-primary compact"
                    onClick={() => onInsertCommand(cmd)}
                  >
                    <TerminalIcon size={10} />
                    <span>{t("term.insertToTerminal")}</span>
                  </button>
                </div>
              </div>
            ))}

            {tr.proposedAction && (
              <div
                style={{
                  padding: 8,
                  borderRadius: 5,
                  background: "var(--fs-surface)",
                  border: `1px solid ${
                    tr.approvalStatus === "pending"
                      ? "var(--fs-accent)"
                      : "var(--fs-track)"
                  }`,
                  display: "flex",
                  flexDirection: "column",
                  gap: 5,
                }}
              >
                <div
                  style={{
                    display: "flex",
                    alignItems: "center",
                    gap: 5,
                    fontSize: 10.5,
                    fontWeight: 600,
                    color:
                      tr.approvalStatus === "autoApproved"
                        ? "var(--fs-good)"
                        : tr.proposedAction.risk === "elevated"
                        ? "var(--fs-warning)"
                        : "var(--fs-accent)",
                  }}
                >
                  {tr.approvalStatus === "autoApproved" ? (
                    <>
                      <ShieldCheck size={12} />
                      <span>{t("审查已放行 · 自动执行")}</span>
                    </>
                  ) : tr.approvalStatus === "approved" ? (
                    <>
                      <CheckCircle2 size={12} color="var(--fs-good)" />
                      <span>{t("已批准诊断执行")}</span>
                    </>
                  ) : tr.approvalStatus === "rejected" ? (
                    <span>{t("已拒绝执行")}</span>
                  ) : (
                    <>
                      <ShieldAlert size={12} />
                      <span>{t("等待你的批准")}</span>
                    </>
                  )}
                </div>

                {tr.proposedAction.purpose && (
                  <div style={{ fontSize: 10.5, color: "var(--fs-muted)" }}>
                    {tr.proposedAction.purpose}
                  </div>
                )}

                <code
                  className="fs-mono"
                  style={{
                    padding: "4px 6px",
                    borderRadius: 4,
                    background: "var(--fs-listing)",
                    fontSize: 11,
                    userSelect: "text",
                  }}
                >
                  {tr.proposedAction.display}
                </code>

                {tr.approvalStatus === "pending" && (
                  <div
                    style={{
                      display: "flex",
                      justifyContent: "flex-end",
                      gap: 5,
                    }}
                  >
                    <button
                      type="button"
                      className="fs-btn compact"
                      onClick={() =>
                        void rejectDiagnosticAction(tr.id, tr.proposedAction!)
                      }
                    >
                      {t("拒绝")}
                    </button>
                    <button
                      type="button"
                      className="fs-btn compact"
                      onClick={() => onInsertCommand(tr.proposedAction!.display)}
                    >
                      {t("term.insertToTerminal")}
                    </button>
                    <button
                      type="button"
                      className="fs-btn fs-btn-primary compact"
                      disabled={tab.kind === "dockerExec"}
                      onClick={() =>
                        void runDiagnosticAction(
                          tr.id,
                          tr.proposedAction!,
                          false
                        )
                      }
                    >
                      <Play size={10} />
                      <span>{t("批准并执行")}</span>
                    </button>
                  </div>
                )}

                {tr.execRunning && <div className="fs-activity-line" />}

                {tr.execOutput && (
                  <div
                    style={{ display: "flex", flexDirection: "column", gap: 3 }}
                  >
                    <div
                      className="fs-mono"
                      style={{
                        fontSize: 10,
                        color:
                          tr.execOutput.exitCode === 0
                            ? "var(--fs-good)"
                            : "var(--fs-warning)",
                      }}
                    >
                      {`exit ${tr.execOutput.exitCode}${
                        tr.execOutput.truncated ? ` (${t("已截断")})` : ""
                      }`}
                    </div>
                    {(tr.execOutput.stdout || tr.execOutput.stderr) && (
                      <pre
                        className="fs-mono"
                        style={{
                          margin: 0,
                          padding: 6,
                          maxHeight: 140,
                          overflow: "auto",
                          borderRadius: 4,
                          background: "var(--fs-listing)",
                          fontSize: 10.5,
                          whiteSpace: "pre-wrap",
                          wordBreak: "break-word",
                          userSelect: "text",
                        }}
                      >
                        {`${tr.execOutput.stdout}${
                          tr.execOutput.stderr ? `\n${tr.execOutput.stderr}` : ""
                        }`.trim()}
                      </pre>
                    )}
                  </div>
                )}
              </div>
            )}

            {tr.error && (
              <div style={{ color: "var(--fs-error)", fontSize: 11 }}>
                {tr.error}
              </div>
            )}
          </div>
        ))}

        {busy && <div className="fs-activity-line" />}
        <div ref={scrollEndRef} />
      </div>

      <div
        style={{
          padding: 8,
          borderTop: "1px solid var(--fs-track)",
          display: "flex",
          flexDirection: "column",
          gap: 6,
        }}
      >
        <WorkbenchSwitch
          checked={includeExcerpt}
          onChange={setIncludeExcerpt}
          label={<span style={{ fontSize: 11 }}>{t("附带最近终端输出")}</span>}
        />
        <WorkbenchSwitch
          checked={includeSplitContext}
          onChange={setIncludeSplitContext}
          label={
            <span style={{ fontSize: 11 }}>{t("ai.includeSplitContext")}</span>
          }
        />

        <div style={{ display: "flex", gap: 6 }}>
          <input
            className="fs-input"
            placeholder={t("询问终端问题或生成命令…")}
            value={prompt}
            onChange={(e) => setPrompt(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter" && !e.shiftKey) {
                e.preventDefault();
                void submitPrompt();
              }
            }}
          />
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            style={{ height: 28 }}
            disabled={busy || !prompt.trim()}
            onClick={() => void submitPrompt()}
          >
            <CornerDownLeft size={12} />
          </button>
        </div>
      </div>
    </div>
  );
};
