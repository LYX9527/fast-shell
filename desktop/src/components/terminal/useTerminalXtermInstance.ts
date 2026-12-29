import React, { useEffect } from "react";
import { Terminal } from "@xterm/xterm";
import { FitAddon } from "@xterm/addon-fit";
import { SearchAddon } from "@xterm/addon-search";
import { WebLinksAddon } from "@xterm/addon-web-links";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { Backend } from "../../api";
import type { WorkbenchSettings, WorkspaceTab } from "../../types";
import {
  detectDangerousShellCommand,
  workbenchSplitContextStore,
} from "../workbench/envContextHelpers";
import {
  attachTerminalWorkbenchKeyGuard,
  extractCurrentPromptInfoFromXterm,
  type PendingProdRiskCommand,
} from "./TerminalGuardAndBanners";
import { buildXtermTheme, DEFAULT_MONO_FONT } from "./TerminalSessionChrome";
import { registerTerminalOscHandlers } from "./terminalOutputEnhancer";
import { liveBroadcastStore } from "./TerminalSnippetParamAndUploadModals";

export function useTerminalXtermInstance(params: {
  tab: WorkspaceTab;
  settings: WorkbenchSettings;
  settingsRef: React.MutableRefObject<WorkbenchSettings>;
  stageWrapRef: React.MutableRefObject<HTMLDivElement | null>;
  containerRef: React.MutableRefObject<HTMLDivElement | null>;
  termRef: React.MutableRefObject<Terminal | null>;
  fitRef: React.MutableRefObject<FitAddon | null>;
  searchRef: React.MutableRefObject<SearchAddon | null>;
  sessionIdRef: React.MutableRefObject<number | null>;
  disconnectedRef: React.MutableRefObject<boolean>;
  isProdRef: React.MutableRefObject<boolean>;
  inputLineBufRef: React.MutableRefObject<string>;
  lineUsedHistoryOrTabRef: React.MutableRefObject<boolean>;
  cwdProbeTimerRef: React.MutableRefObject<number | null>;
  setStageWidth: React.Dispatch<React.SetStateAction<number>>;
  setShowFindBar: React.Dispatch<React.SetStateAction<boolean>>;
  setFindMatchInfo: React.Dispatch<
    React.SetStateAction<{ resultIndex: number; resultCount: number } | null>
  >;
  setPendingProdRiskCmd: React.Dispatch<
    React.SetStateAction<PendingProdRiskCommand | null>
  >;
  publishDetectedCwd: (cwd: string) => void;
  triggerInPlaceReconnect: () => void;
  hasProdBroadcastTarget: () => boolean;
  recordHumanTerminalAudit: (params: {
    rawCommand: string;
    purpose: string;
    decision: "allow" | "ask" | "deny";
    risk: string;
    userChoice: string;
  }) => void;
}) {
  const {
    tab,
    settings,
    settingsRef,
    stageWrapRef,
    containerRef,
    termRef,
    fitRef,
    searchRef,
    sessionIdRef,
    disconnectedRef,
    isProdRef,
    inputLineBufRef,
    lineUsedHistoryOrTabRef,
    cwdProbeTimerRef,
    setStageWidth,
    setShowFindBar,
    setFindMatchInfo,
    setPendingProdRiskCmd,
    publishDetectedCwd,
    triggerInPlaceReconnect,
    hasProdBroadcastTarget,
    recordHumanTerminalAudit,
  } = params;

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

    attachTerminalWorkbenchKeyGuard(term, () => setShowFindBar(true));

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
}
