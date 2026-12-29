import React, { useEffect, useRef, useState } from "react";
import { Terminal } from "@xterm/xterm";
import { FitAddon } from "@xterm/addon-fit";
import { SearchAddon } from "@xterm/addon-search";
import { WebLinksAddon } from "@xterm/addon-web-links";
import "@xterm/xterm/css/xterm.css";
import { save as saveFileDialog } from "@tauri-apps/plugin-dialog";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { Radio, RotateCw } from "lucide-react";
import { Backend, base64ToUint8Array } from "../../api";
import { useI18n } from "../../i18n";
import type {
  CommandSnippet,
  ConnectionGroup,
  ConnectionProfile,
  EnvTierKind,
  SshChallengePayload,
  WorkbenchSettings,
  WorkspaceTab,
} from "../../types";
import { WorkbenchConfirmAlert } from "../WorkbenchChrome";
import {
  detectDangerousShellCommand,
  resolveProfileEnvTier,
  workbenchSplitContextStore,
} from "../workbench/envContextHelpers";
import { recordSessionCwd } from "./sftpDropHooks";
import { redactShellAuditCommand } from "./terminalAiHelpers";
import { TerminalAiAssistantDock } from "./TerminalAiAssistantDock";
import {
  MultilinePasteConfirmModal,
  TerminalFindBar,
  type TerminalFindOptions,
  TerminalSshChallengeOverlay,
  TerminalToolsDrawer,
} from "./TerminalOverlaysAndWizard";
import {
  buildXtermTheme,
  DEFAULT_MONO_FONT,
  readRecentXtermExcerpt,
  resolveTerminalIsLight,
  SEARCH_DECORATIONS,
  TerminalContextMenuPopup,
  TerminalSessionRouteBar,
} from "./TerminalSessionChrome";
import {
  highlightTerminalLogChunk,
  registerTerminalOscHandlers,
} from "./terminalOutputEnhancer";
import {
  liveBroadcastStore,
  TerminalStreamUploadModal,
  useLiveBroadcastState,
} from "./TerminalSnippetParamAndUploadModals";
import {
  openBackendTerminalSession,
  startSshAutoForwards,
  useTerminalAppearanceAndEvents,
} from "./useTerminalAppearanceAndHelpers";

function extractCurrentPromptInfoFromXterm(term: Terminal | null): {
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

export interface TerminalPaneProps {
  tab: WorkspaceTab;
  profile?: ConnectionProfile;
  profiles?: ConnectionProfile[];
  groups?: ConnectionGroup[];
  envTier?: EnvTierKind;
  isSplitLayout?: boolean;
  settings: WorkbenchSettings;
  focused?: boolean;
  allRemoteTabs: WorkspaceTab[];
  snippets: CommandSnippet[];
  showTerminalTools: boolean;
  onCloseTerminalTools: () => void;
  onSaveSnippets: (next: CommandSnippet[]) => void;
  onUpdateTab: (patch: Partial<WorkspaceTab>) => void;
  onEditProfile?: (profile: ConnectionProfile) => void;
  onCrossPaneFilterSql?: (value: string) => void;
  onCrossPaneLocateRedis?: (key: string) => void;
  onStatusMessage: (msg: string) => void;
}

export const TerminalSessionView: React.FC<TerminalPaneProps> = ({
  tab,
  profile,
  profiles = [],
  groups = [],
  envTier,
  isSplitLayout = false,
  settings,
  focused = true,
  allRemoteTabs,
  snippets,
  showTerminalTools,
  onCloseTerminalTools,
  onSaveSnippets,
  onUpdateTab,
  onEditProfile,
  onCrossPaneFilterSql,
  onCrossPaneLocateRedis,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const stageWrapRef = useRef<HTMLDivElement | null>(null);
  const containerRef = useRef<HTMLDivElement | null>(null);
  const termRef = useRef<Terminal | null>(null);
  const fitRef = useRef<FitAddon | null>(null);
  const searchRef = useRef<SearchAddon | null>(null);
  const sessionIdRef = useRef<number | null>(tab.terminalSessionId ?? null);
  const rollingOutputRef = useRef<string>("");
  const lastCwdRef = useRef<string | null>(tab.lastRemoteDirectory ?? null);
  const autoForwardsStartedRef = useRef<number | null>(null);
  const inputLineBufRef = useRef<string>("");
  const lineUsedHistoryOrTabRef = useRef<boolean>(false);
  const lastSplitSyncAtRef = useRef<number>(0);
  const cwdProbeTimerRef = useRef<number | null>(null);
  const settingsRef = useRef(settings);
  settingsRef.current = settings;
  const liveTopologyRef = useRef({ profile, profiles, groups, allRemoteTabs });
  liveTopologyRef.current = { profile, profiles, groups, allRemoteTabs };

  const publishDetectedCwd = (cwd: string) => {
    if (!cwd || !cwd.startsWith("/") || cwd === lastCwdRef.current) return;
    lastCwdRef.current = cwd;
    if (sessionIdRef.current != null) {
      recordSessionCwd(sessionIdRef.current, cwd);
    }
    if (tab.kind === "ssh") {
      onUpdateTab({ lastRemoteDirectory: cwd });
    }
    window.dispatchEvent(
      new CustomEvent("fastshell:terminal-cwd", {
        detail: {
          tabId: tab.id,
          sessionId: sessionIdRef.current,
          cwd,
        },
      })
    );
  };

  const resolvedTier = envTier || resolveProfileEnvTier(profile, groups);
  const isProdHost = resolvedTier === "prod";
  const isProdRef = useRef(isProdHost);
  isProdRef.current = isProdHost;

  const liveBroadcast = useLiveBroadcastState();
  const isLiveBroadcastTarget =
    liveBroadcast.active &&
    liveBroadcast.masterTabId !== tab.id &&
    sessionIdRef.current != null &&
    liveBroadcast.targetSessionIds.includes(sessionIdRef.current);

  const [shellOpened, setShellOpened] = useState<boolean>(
    tab.kind === "localTerminal" || tab.kind === "dockerExec"
  );
  const [disconnected, setDisconnected] = useState<boolean>(false);
  const disconnectedRef = useRef<boolean>(false);
  disconnectedRef.current = disconnected;
  const [reconnectSeq, setReconnectSeq] = useState<number>(0);
  const [stageWidth, setStageWidth] = useState<number>(720);

  const [challenge, setChallenge] = useState<SshChallengePayload | null>(null);
  const [challengeSecret, setChallengeSecret] = useState("");
  const [challengeKeyPath, setChallengeKeyPath] = useState("");
  const [challengePassphrase, setChallengePassphrase] = useState("");
  const [challengeAnswers, setChallengeAnswers] = useState<string[]>([]);
  const [rememberSecret, setRememberSecret] = useState(false);
  const [statusError, setStatusError] = useState<string | null>(null);

  const [showFindBar, setShowFindBar] = useState(false);
  const [findQuery, setFindQuery] = useState("");
  const [findOpts, setFindOpts] = useState<TerminalFindOptions>({
    caseSensitive: false,
    regex: false,
    wholeWord: false,
  });
  const [findMatchInfo, setFindMatchInfo] = useState<{
    resultIndex: number;
    resultCount: number;
  } | null>(null);
  const [showAiDock, setShowAiDock] = useState(false);
  const [isRecording, setIsRecording] = useState(false);
  const [lastRecordingCast, setLastRecordingCast] = useState<string | null>(
    null
  );
  const [pendingMultilinePaste, setPendingMultilinePaste] = useState<
    string | null
  >(null);
  const [showStreamUpload, setShowStreamUpload] = useState(false);
  const [pendingProdRiskCmd, setPendingProdRiskCmd] = useState<{
    pattern: string;
    commandPreview: string;
    payloadToSend: string;
    mirrorSessions: number[];
    wasTypedInLine?: boolean;
  } | null>(null);

  const [ctxMenu, setCtxMenu] = useState<{
    x: number;
    y: number;
    selection: string;
  } | null>(null);

  const resolveAuditScopeLabel = (): string => {
    const curProf = liveTopologyRef.current.profile;
    if (tab.kind === "ssh") {
      return curProf ? `SSH ${curProf.user}@${curProf.host}` : `SSH ${tab.title}`;
    }
    if (tab.kind === "dockerExec") return `Docker ${tab.title}`;
    if (tab.kind === "localTerminal") return `Local (${tab.title})`;
    return `${tab.kind.toUpperCase()} ${tab.title}`;
  };

  const recordHumanTerminalAudit = (params: {
    rawCommand: string;
    purpose: string;
    decision: "allow" | "ask" | "deny";
    risk: string;
    userChoice: string;
  }) => {
    const redacted = redactShellAuditCommand(params.rawCommand);
    if (!redacted) return;
    void Backend.auditRecord({
      id: `aud-term-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`,
      timestampMs: Date.now(),
      scope: resolveAuditScopeLabel(),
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
  };

  const writePayloadWithLiveMirror = (payload: string) => {
    const sid = sessionIdRef.current;
    if (sid != null) {
      void Backend.writeTerminal(sid, payload);
    }
    const lb = liveBroadcastStore.getState();
    if (
      lb.active &&
      lb.masterTabId === tab.id &&
      lb.targetSessionIds.length > 0
    ) {
      const others = lb.targetSessionIds.filter((id) => id !== sid);
      if (others.length > 0) {
        void Backend.broadcastTerminal(others, payload);
      }
    }
  };

  const hasProdBroadcastTarget = () => {
    const lb = liveBroadcastStore.getState();
    if (!lb.active || lb.masterTabId !== tab.id) return false;
    const {
      allRemoteTabs: curTabs,
      profiles: curProfiles,
      groups: curGroups,
    } = liveTopologyRef.current;
    return curTabs.some((rt) => {
      if (
        !rt.terminalSessionId ||
        !lb.targetSessionIds.includes(rt.terminalSessionId)
      ) {
        return false;
      }
      const p = rt.profileId
        ? curProfiles.find((x) => x.id === rt.profileId)
        : undefined;
      return resolveProfileEnvTier(p, curGroups) === "prod";
    });
  };

  const requestPasteText = (rawText: string) => {
    if (!rawText) return;
    if (isProdRef.current || hasProdBroadcastTarget()) {
      const hit = detectDangerousShellCommand(rawText);
      if (hit) {
        const lb = liveBroadcastStore.getState();
        const others =
          lb.active && lb.masterTabId === tab.id
            ? lb.targetSessionIds.filter((id) => id !== sessionIdRef.current)
            : [];
        setPendingProdRiskCmd({
          pattern: hit,
          commandPreview: rawText.trim(),
          payloadToSend: rawText,
          mirrorSessions: others,
        });
        return;
      }
    }
    if (rawText.replace(/\r\n/g, "\n").includes("\n")) {
      setPendingMultilinePaste(rawText);
    } else {
      writePayloadWithLiveMirror(rawText);
    }
  };

  const triggerInPlaceReconnect = () => {
    setDisconnected(false);
    setStatusError(null);
    setChallenge(null);
    setReconnectSeq((n) => n + 1);
  };

  const runSearch = (
    query: string,
    opts: TerminalFindOptions,
    direction: "next" | "prev"
  ) => {
    const addon = searchRef.current;
    if (!addon) return;
    if (!query) {
      addon.clearDecorations();
      setFindMatchInfo(null);
      return;
    }
    const searchOptions = {
      caseSensitive: opts.caseSensitive,
      regex: opts.regex,
      wholeWord: opts.wholeWord,
      decorations: SEARCH_DECORATIONS,
    };
    if (direction === "prev") addon.findPrevious(query, searchOptions);
    else addon.findNext(query, searchOptions);
  };

  useEffect(() => {
    if (!containerRef.current) return;

    const fontFamily = settings.terminalFontFamily?.trim()
      ? `${settings.terminalFontFamily}, ${DEFAULT_MONO_FONT}`
      : DEFAULT_MONO_FONT;

    const term = new Terminal({
      cursorBlink: settings.terminalCursorBlink ?? true,
      cursorStyle: settings.terminalCursorStyle || "block",
      fontSize: settings.terminalFontSize || 13,
      fontFamily,
      scrollback: settings.terminalScrollback || 10000,
      allowProposedApi: true,
      theme: buildXtermTheme(settings),
    });
    const fitAddon = new FitAddon();
    const searchAddon = new SearchAddon();
    term.loadAddon(fitAddon);
    term.loadAddon(searchAddon);
    term.loadAddon(new WebLinksAddon());
    term.open(containerRef.current);
    if (
      containerRef.current.clientWidth > 0 &&
      containerRef.current.clientHeight > 0
    ) {
      try {
        fitAddon.fit();
      } catch {
        // wait for ResizeObserver
      }
    }
    termRef.current = term;
    fitRef.current = fitAddon;
    searchRef.current = searchAddon;

    term.attachCustomKeyEventHandler((ev) => {
      if (ev.type !== "keydown") return true;
      const lowerKey = ev.key.toLowerCase();

      // macOS: Cmd+F opens terminal find bar
      if (ev.metaKey && !ev.ctrlKey && !ev.altKey && lowerKey === "f") {
        ev.preventDefault();
        setShowFindBar(true);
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
        setShowFindBar(true);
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

    const resultsDisp = searchAddon.onDidChangeResults((info) => {
      setFindMatchInfo(info);
    });

    const oscDisposables = registerTerminalOscHandlers(term, publishDetectedCwd);

    const selDisp = term.onSelectionChange(() => {
      if (settingsRef.current.terminalCopyOnSelect === false) return;
      const sel = term.getSelection();
      if (sel) {
        void writeText(sel).catch(() => {
          void navigator.clipboard?.writeText(sel).catch(() => {});
        });
      }
    });

    const dataDisp = term.onData((data) => {
      if (disconnectedRef.current) {
        if (data === "\r" || data === "\n") {
          triggerInPlaceReconnect();
        }
        return;
      }

      // Schedule 350ms accurate CWD probe via `Backend.sshProbeCwd` (`op = 23`) after Enter in normal buffer
      if (
        (data === "\r" || data === "\n") &&
        tab.kind === "ssh" &&
        term.buffer.active.type !== "alternate"
      ) {
        if (cwdProbeTimerRef.current != null) {
          window.clearTimeout(cwdProbeTimerRef.current);
        }
        cwdProbeTimerRef.current = window.setTimeout(() => {
          const sid = sessionIdRef.current;
          if (sid != null) {
            void Backend.sshProbeCwd({ sessionId: sid })
              .then((probed) => {
                if (probed) publishDetectedCwd(probed);
              })
              .catch(() => {});
          }
        }, 350);
      }

      // Track line buffer + live xterm prompt line for PROD dangerous shell command interception & human command audit
      if (data === "\r" || data === "\n") {
        const typedBuf = inputLineBufRef.current.trim();
        const usedHistOrTab = lineUsedHistoryOrTabRef.current;
        inputLineBufRef.current = "";
        lineUsedHistoryOrTabRef.current = false;

        const promptInfo = extractCurrentPromptInfoFromXterm(term);
        const effectiveCmd =
          usedHistOrTab || !typedBuf
            ? promptInfo.commandPart || typedBuf
            : typedBuf;

        const lb = liveBroadcastStore.getState();
        const isMaster = lb.active && lb.masterTabId === tab.id;
        const hitsProd = isProdRef.current || hasProdBroadcastTarget();
        if (hitsProd && !promptInfo.isPasswordPrompt) {
          const risk =
            detectDangerousShellCommand(effectiveCmd) ||
            detectDangerousShellCommand(promptInfo.rawLine) ||
            detectDangerousShellCommand(typedBuf);
          if (risk) {
            const others = isMaster
              ? lb.targetSessionIds.filter((id) => id !== sessionIdRef.current)
              : [];
            setPendingProdRiskCmd({
              pattern: risk,
              commandPreview: (effectiveCmd || promptInfo.rawLine).trim(),
              payloadToSend: data,
              mirrorSessions: others,
              wasTypedInLine: true,
            });
            return;
          }
        }

        if (
          term.buffer.active.type !== "alternate" &&
          !promptInfo.isPasswordPrompt &&
          effectiveCmd
        ) {
          recordHumanTerminalAudit({
            rawCommand: effectiveCmd,
            purpose: isMaster
              ? "Interactive terminal command (live keystroke broadcast)"
              : "Interactive terminal command",
            decision: "allow",
            risk: hitsProd ? "prod-interactive" : "low",
            userChoice: "interactive-enter",
          });
        }
      } else if (data === "\x7f" || data === "\b") {
        inputLineBufRef.current = inputLineBufRef.current.slice(0, -1);
      } else if (data === "\x03" || data === "\x15") {
        inputLineBufRef.current = "";
        lineUsedHistoryOrTabRef.current = false;
      } else if (data === "\x17") {
        // Ctrl+W deletes previous word
        inputLineBufRef.current = inputLineBufRef.current.replace(/\S+\s*$/, "");
      } else if (
        data === "\t" ||
        data.startsWith("\x1b") ||
        data === "\x12" ||
        data === "\x10" ||
        data === "\x0e"
      ) {
        // Tab completion, Up/Down history arrows, or Ctrl+R/Ctrl+P/Ctrl+N altered the remote PTY prompt line
        lineUsedHistoryOrTabRef.current = true;
      } else if (data >= " ") {
        inputLineBufRef.current = (inputLineBufRef.current + data).slice(-512);
      }

      if (sessionIdRef.current != null) {
        void Backend.writeTerminal(sessionIdRef.current, data);
      }
      const lb = liveBroadcastStore.getState();
      if (
        lb.active &&
        lb.masterTabId === tab.id &&
        lb.targetSessionIds.length > 0
      ) {
        const others = lb.targetSessionIds.filter(
          (id) => id !== sessionIdRef.current
        );
        if (others.length > 0) {
          void Backend.broadcastTerminal(others, data);
        }
      }
    });

    const el = containerRef.current;
    const resizeObs = new ResizeObserver(() => {
      if (!el || el.clientWidth === 0 || el.clientHeight === 0) {
        return;
      }
      if (stageWrapRef.current) {
        setStageWidth(stageWrapRef.current.clientWidth);
      }
      try {
        fitAddon.fit();
        if (sessionIdRef.current != null && term.rows > 0 && term.cols > 0) {
          void Backend.resizeTerminal(
            sessionIdRef.current,
            term.rows,
            term.cols
          );
        }
      } catch {
        // ignore transient resize error
      }
    });
    resizeObs.observe(el);
    if (stageWrapRef.current) resizeObs.observe(stageWrapRef.current);

    return () => {
      if (cwdProbeTimerRef.current != null) {
        window.clearTimeout(cwdProbeTimerRef.current);
      }
      for (const d of oscDisposables) d.dispose();
      selDisp.dispose();
      resultsDisp.dispose();
      dataDisp.dispose();
      resizeObs.disconnect();
      workbenchSplitContextStore.removeTab(tab.id);
      requestAnimationFrame(() => {
        try {
          term.dispose();
        } catch {
          // ignore post-unmount xterm cleanup
        }
      });
    };
  }, [tab.id]);

  // Separate Session Effect: Reconnects IN-PLACE without EVER disposing xterm scrollback buffer!
  useEffect(() => {
    const term = termRef.current;
    if (!term) return;

    let cancelled = false;
    let unlisten: (() => void) | null = null;
    const textDecoder = new TextDecoder("utf-8");
    const isReconnect = reconnectSeq > 0 || Boolean(tab.reconnectNonce);

    if (isReconnect) {
      term.writeln(
        `\r\n\x1b[33m━━ ${t("term.reconnectingInPlace")} ━━\x1b[0m\r\n`
      );
    }

    const boot = async () => {
      unlisten = await Backend.onTerminalEvent((ev) => {
        if (ev.sessionId !== sessionIdRef.current) return;
        if (ev.kind === "started" || ev.kind === "inputReady") {
          setStatusError(null);
          setChallenge(null);
          setDisconnected(false);
          setShellOpened(true);
          onUpdateTab({ connected: true });
          if (tab.kind === "ssh" && sessionIdRef.current != null) {
            const sidNow = sessionIdRef.current;
            void Backend.sshProbeCwd({ sessionId: sidNow })
              .then((probed) => {
                if (probed) publishDetectedCwd(probed);
              })
              .catch(() => {});
          }
          if (
            tab.kind === "ssh" &&
            sessionIdRef.current != null &&
            autoForwardsStartedRef.current !== sessionIdRef.current &&
            profile?.options?.autoForwardsJson
          ) {
            autoForwardsStartedRef.current = sessionIdRef.current;
            void startSshAutoForwards(
              sessionIdRef.current,
              profile.options?.autoForwardsJson,
              onStatusMessage,
              t
            );
          }
        } else if (ev.kind === "output" && ev.dataBase64) {
          setShellOpened(true);
          setDisconnected(false);
          const bytes = base64ToUint8Array(ev.dataBase64);
          const decoded = textDecoder.decode(bytes, { stream: true });
          const isAlt = term.buffer.active.type === "alternate";
          if (
            !isAlt &&
            settingsRef.current.terminalKeywordHighlight !== false
          ) {
            term.write(highlightTerminalLogChunk(decoded));
          } else {
            term.write(bytes);
          }

          const nextRolling = (rollingOutputRef.current + decoded).slice(-2048);
          rollingOutputRef.current = nextRolling;
          const nowMs = Date.now();
          if (nowMs - lastSplitSyncAtRef.current > 1500) {
            lastSplitSyncAtRef.current = nowMs;
            workbenchSplitContextStore.recordTerminalLines(
              tab.id,
              tab.title,
              readRecentXtermExcerpt(term)
            );
          }
        } else if (ev.kind === "challenge" && ev.challenge) {
          setChallenge(ev.challenge);
          setChallengeSecret("");
          setChallengePassphrase("");
          setChallengeKeyPath(
            ev.challenge.hop < (profile?.sshHops?.length ?? 0)
              ? profile?.sshHops[ev.challenge.hop]?.privateKeyPath ?? ""
              : profile?.filePath ?? ""
          );
          setChallengeAnswers(ev.challenge.questions.map(() => ""));
        } else if (ev.kind === "exited" || ev.kind === "cancelled") {
          setDisconnected(true);
          onUpdateTab({ connected: false });
          term.writeln(
            `\r\n\x1b[90m[${t("会话已结束")} (${ev.exitCode ?? 0})]\x1b[0m`
          );
        } else if (ev.kind === "failed") {
          setDisconnected(true);
          onUpdateTab({ connected: false });
          setStatusError(ev.failure ?? t("连接失败"));
          term.writeln(
            `\r\n\x1b[31m[${ev.failure ?? t("连接失败")}]\x1b[0m`
          );
        }
      });

      if (cancelled) return;
      const rows = Math.max(term.rows, 24);
      const cols = Math.max(term.cols, 80);
      try {
        const { sid, openedImmediately } = await openBackendTerminalSession({
          tab,
          profile,
          settings,
          reconnectSeq,
          rows,
          cols,
          setShellOpened,
          t,
        });
        sessionIdRef.current = sid;
        onUpdateTab({
          terminalSessionId: sid,
          connected: openedImmediately,
        });
      } catch (err) {
        setDisconnected(true);
        onUpdateTab({ connected: false });
        setStatusError(String(err));
        term.writeln(`\x1b[31m${String(err)}\x1b[0m`);
      }
    };

    void boot();

    return () => {
      cancelled = true;
      if (unlisten) unlisten();
      if (sessionIdRef.current != null) {
        liveBroadcastStore.removeTargetSession(sessionIdRef.current);
        void Backend.closeTerminal(sessionIdRef.current);
        sessionIdRef.current = null;
      }
    };
  }, [tab.id, reconnectSeq, tab.reconnectNonce]);

  useTerminalAppearanceAndEvents({
    termRef,
    fitRef,
    sessionIdRef,
    settings,
    isSplitLayout,
    shellOpened,
    focused,
    showTerminalTools,
    showFindBar,
    showAiDock,
    disconnected,
    setShowFindBar,
  });

  const submitChallenge = async (rememberHost = true) => {
    if (!challenge || sessionIdRef.current == null) return;
    try {
      if (
        challenge.prompt === "password" &&
        rememberSecret &&
        profile &&
        challengeSecret
      ) {
        await Backend.saveProfile(profile, challengeSecret);
      }
      await Backend.replySshChallenge({
        sessionId: sessionIdRef.current,
        challengeId: challenge.id,
        hop: challenge.hop,
        prompt: challenge.prompt,
        secret: challengeSecret,
        keyPath: challengeKeyPath,
        passphrase: challengePassphrase,
        responses: challengeAnswers,
        rememberHost,
        fingerprint: challenge.fingerprint,
      });
      setChallenge(null);
    } catch (err) {
      setStatusError(String(err));
    }
  };

  const handleToggleRecording = async () => {
    if (!sessionIdRef.current || !termRef.current) return;
    try {
      if (!isRecording) {
        await Backend.startRecording(
          sessionIdRef.current,
          termRef.current.rows,
          termRef.current.cols
        );
        setIsRecording(true);
        onUpdateTab({ recording: true });
      } else {
        const castContent = await Backend.stopRecording(sessionIdRef.current);
        setIsRecording(false);
        setLastRecordingCast(castContent);
        onUpdateTab({ recording: false });
        const dest = await saveFileDialog({
          defaultPath: `FastShell-${Date.now()}.cast`,
          filters: [{ name: "Asciicast v2", extensions: ["cast"] }],
        });
        if (dest) {
          await Backend.writeLocalTextFile(dest, castContent);
          onStatusMessage(t("已保存终端录制文件"));
        }
      }
    } catch (err) {
      onStatusMessage(String(err));
    }
  };

  const isSideAiDock = stageWidth >= 580;

  return (
    <div
      className={isLiveBroadcastTarget ? "fs-live-broadcast-frame" : undefined}
      style={{
        display: "flex",
        flexDirection: "column",
        flex: 1,
        minHeight: 0,
        position: "relative",
        background: "var(--fs-surface)",
      }}
      onClick={() => setCtxMenu(null)}
    >
      {isLiveBroadcastTarget && sessionIdRef.current != null && (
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
            onClick={() => {
              if (sessionIdRef.current != null) {
                liveBroadcastStore.removeTargetSession(sessionIdRef.current);
              }
            }}
          >
            {t("term.stopLiveBroadcast")}
          </button>
        </div>
      )}

      <TerminalSessionRouteBar
        tab={tab}
        profile={profile}
        shellOpened={shellOpened}
        focused={focused}
        showAiDock={showAiDock}
        showFindBar={showFindBar}
        onToggleAiDock={() => setShowAiDock((v) => !v)}
        onToggleFindBar={() =>
          setShowFindBar((v) => {
            if (v) searchRef.current?.clearDecorations();
            return !v;
          })
        }
        onOpenStreamUpload={() => {
          if (termRef.current?.buffer.active.type === "alternate") {
            onStatusMessage(t("term.tuiGuardBlocked"));
            return;
          }
          setShowStreamUpload(true);
        }}
      />

      {disconnected && shellOpened && (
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
            onClick={triggerInPlaceReconnect}
          >
            <RotateCw size={11} />
            <span>{t("重新连接")}</span>
          </button>
        </div>
      )}

      <TerminalFindBar
        visible={showFindBar}
        findQuery={findQuery}
        options={findOpts}
        matchInfo={findMatchInfo}
        onChangeFindQuery={setFindQuery}
        onChangeOptions={setFindOpts}
        onFindNext={(q, opts) => runSearch(q, opts, "next")}
        onFindPrevious={(q, opts) => runSearch(q, opts, "prev")}
        onClose={() => {
          setShowFindBar(false);
          searchRef.current?.clearDecorations();
        }}
      />

      <TerminalSshChallengeOverlay
        tab={tab}
        profile={profile}
        shellOpened={shellOpened}
        challenge={challenge}
        statusError={statusError}
        challengeSecret={challengeSecret}
        onChangeChallengeSecret={setChallengeSecret}
        challengeKeyPath={challengeKeyPath}
        onChangeChallengeKeyPath={setChallengeKeyPath}
        challengePassphrase={challengePassphrase}
        onChangeChallengePassphrase={setChallengePassphrase}
        challengeAnswers={challengeAnswers}
        onChangeChallengeAnswers={setChallengeAnswers}
        rememberSecret={rememberSecret}
        onChangeRememberSecret={setRememberSecret}
        onCancelChallenge={() => setChallenge(null)}
        onSubmitChallenge={submitChallenge}
        onRetryConnect={triggerInPlaceReconnect}
        onEditProfile={
          profile && onEditProfile ? () => onEditProfile(profile) : undefined
        }
      />

      <div
        ref={stageWrapRef}
        style={{
          flex: 1,
          minHeight: 0,
          display: "flex",
          flexDirection: isSideAiDock ? "row" : "column",
          overflow: "hidden",
        }}
      >
        <div
          ref={containerRef}
          style={{
            flex: 1,
            minWidth: 0,
            minHeight: 0,
            padding: "4px 6px",
            background: "var(--fs-field)",
          }}
          onPasteCapture={(e) => {
            const pasted = e.clipboardData?.getData("text") ?? "";
            if (!pasted) return;
            if (isProdRef.current || hasProdBroadcastTarget()) {
              const hit = detectDangerousShellCommand(pasted);
              if (hit) {
                e.preventDefault();
                e.stopPropagation();
                requestPasteText(pasted);
                return;
              }
            }
            if (pasted.replace(/\r\n/g, "\n").includes("\n")) {
              e.preventDefault();
              e.stopPropagation();
              setPendingMultilinePaste(pasted);
            }
          }}
          onContextMenu={(e) => {
            e.preventDefault();
            e.stopPropagation();
            const sel = termRef.current?.getSelection() ?? "";
            if (settingsRef.current.terminalRightClickPaste && !e.shiftKey) {
              if (sel) {
                void writeText(sel).catch(() => {});
                termRef.current?.clearSelection();
                onStatusMessage(t("common.copied"));
              } else {
                void navigator.clipboard
                  .readText()
                  .then((clip) => {
                    if (clip) requestPasteText(clip);
                  })
                  .catch(() => {});
              }
              return;
            }
            const clampedX = Math.min(e.clientX, window.innerWidth - 210);
            const clampedY = Math.min(e.clientY, window.innerHeight - 180);
            setCtxMenu({ x: clampedX, y: clampedY, selection: sel });
          }}
        />

        <TerminalAiAssistantDock
          visible={showAiDock && shellOpened}
          sideDock={isSideAiDock}
          tab={tab}
          profile={profile}
          settings={settings}
          getSessionId={() => sessionIdRef.current}
          getTerminalExcerpt={() => readRecentXtermExcerpt(termRef.current)}
          onInsertCommand={(cmd) => requestPasteText(cmd)}
          onClose={() => setShowAiDock(false)}
          onStatusMessage={onStatusMessage}
        />
      </div>

      <TerminalToolsDrawer
        visible={Boolean(
          (tab.kind === "ssh" ||
            tab.kind === "localTerminal" ||
            tab.kind === "dockerExec" ||
            tab.kind === "mosh" ||
            tab.kind === "telnet" ||
            tab.kind === "serial") &&
            tab.connected &&
            showTerminalTools
        )}
        tabId={tab.id}
        tabKind={tab.kind}
        profiles={profiles}
        groups={groups}
        snippets={snippets}
        allRemoteTabs={allRemoteTabs}
        isRecording={isRecording}
        lastRecordingCast={lastRecordingCast}
        isLightTheme={resolveTerminalIsLight(settings.theme)}
        getSessionId={() => sessionIdRef.current}
        onOpenStreamUpload={() => {
          if (termRef.current?.buffer.active.type === "alternate") {
            onStatusMessage(t("term.tuiGuardBlocked"));
            return;
          }
          setShowStreamUpload(true);
        }}
        onSendSnippetPayload={(cmd) => requestPasteText(cmd)}
        onToggleRecording={handleToggleRecording}
        onSaveSnippets={onSaveSnippets}
        onCloseTerminalTools={onCloseTerminalTools}
        onStatusMessage={onStatusMessage}
      />

      {ctxMenu && (
        <TerminalContextMenuPopup
          x={ctxMenu.x}
          y={ctxMenu.y}
          selection={ctxMenu.selection}
          onClose={() => setCtxMenu(null)}
          onRequestPaste={requestPasteText}
          onSelectAll={() => termRef.current?.selectAll()}
          onClearScreen={() => termRef.current?.clear()}
          onCrossPaneFilterSql={onCrossPaneFilterSql}
          onCrossPaneLocateRedis={onCrossPaneLocateRedis}
        />
      )}

      {pendingMultilinePaste !== null && (
        <MultilinePasteConfirmModal
          text={pendingMultilinePaste}
          onCancel={() => setPendingMultilinePaste(null)}
          onConfirm={(finalText) => {
            setPendingMultilinePaste(null);
            recordHumanTerminalAudit({
              rawCommand: finalText,
              purpose: "Multiline terminal paste",
              decision: "ask",
              risk: isProdRef.current ? "prod-multiline" : "multiline",
              userChoice: "paste-confirmed",
            });
            writePayloadWithLiveMirror(finalText);
          }}
        />
      )}

      {pendingProdRiskCmd && (
        <WorkbenchConfirmAlert
          title={t("env.prodShellRiskTitle")}
          message={t(
            "env.prodShellRiskDesc",
            pendingProdRiskCmd.pattern,
            pendingProdRiskCmd.commandPreview
          )}
          confirmLabel={t("env.confirmExecuteProd")}
          danger
          onCancel={() => {
            const cancelled = pendingProdRiskCmd;
            setPendingProdRiskCmd(null);
            // Send Ctrl+U (`\x15`) immediately to wipe any dangerous characters already typed into the remote PTY!
            if (cancelled.wasTypedInLine) {
              if (sessionIdRef.current != null) {
                void Backend.writeTerminal(sessionIdRef.current, "\x15");
              }
              if (cancelled.mirrorSessions.length > 0) {
                void Backend.broadcastTerminal(
                  cancelled.mirrorSessions,
                  "\x15"
                );
              }
            }
            recordHumanTerminalAudit({
              rawCommand: cancelled.commandPreview,
              purpose: `PROD dangerous command guardrail (${cancelled.pattern})`,
              decision: "deny",
              risk: `elevated:${cancelled.pattern}`,
              userChoice: "cancelled",
            });
          }}
          onConfirm={() => {
            const act = pendingProdRiskCmd;
            setPendingProdRiskCmd(null);
            recordHumanTerminalAudit({
              rawCommand: act.commandPreview,
              purpose: `PROD dangerous command guardrail (${act.pattern})`,
              decision: "ask",
              risk: `elevated:${act.pattern}`,
              userChoice: "approved",
            });
            if (sessionIdRef.current != null) {
              void Backend.writeTerminal(
                sessionIdRef.current,
                act.payloadToSend
              );
            }
            if (act.mirrorSessions.length > 0) {
              void Backend.broadcastTerminal(
                act.mirrorSessions,
                act.payloadToSend
              );
            }
          }}
        />
      )}

      <TerminalStreamUploadModal
        open={showStreamUpload}
        sessionId={sessionIdRef.current}
        onClose={() => setShowStreamUpload(false)}
        onStatusMessage={onStatusMessage}
      />
    </div>
  );
};

export const TerminalPane = TerminalSessionView;
