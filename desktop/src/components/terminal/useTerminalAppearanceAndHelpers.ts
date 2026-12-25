import React, { useEffect } from "react";
import type { Terminal } from "@xterm/xterm";
import type { FitAddon } from "@xterm/addon-fit";
import { Backend } from "../../api";
import type {
  ConnectionProfile,
  SshAutoForwardRule,
  WorkbenchSettings,
  WorkspaceTab,
} from "../../types";
import { buildXtermTheme, DEFAULT_MONO_FONT } from "./TerminalSessionChrome";

export async function startSshAutoForwards(
  currentSid: number,
  autoForwardsJson: string | undefined,
  onStatusMessage: (msg: string) => void,
  t: (key: string, ...args: Array<string | number>) => string
): Promise<void> {
  if (!autoForwardsJson) return;
  try {
    const rules = JSON.parse(autoForwardsJson || "[]") as SshAutoForwardRule[];
    if (!Array.isArray(rules) || rules.length === 0) return;
    let startedCount = 0;
    for (const r of rules) {
      if (r.autoStart === false || r.enabled === false) continue;
      await Backend.startForward(
        currentSid,
        r.kind,
        r.localPort || 0,
        r.targetHost || "127.0.0.1",
        r.targetPort || r.remotePort || 0,
        Boolean(r.ipv6)
      ).catch(() => null);
      startedCount += 1;
    }
    if (startedCount > 0) {
      onStatusMessage(t("fwd.autoStartedToast", startedCount));
    }
  } catch {
    // ignore malformed autoForwardsJson
  }
}

export async function openBackendTerminalSession({
  tab,
  profile,
  settings,
  reconnectSeq,
  rows,
  cols,
  setShellOpened,
  t,
}: {
  tab: WorkspaceTab;
  profile: ConnectionProfile | undefined;
  settings: WorkbenchSettings;
  reconnectSeq: number;
  rows: number;
  cols: number;
  setShellOpened: React.Dispatch<React.SetStateAction<boolean>>;
  t: (key: string, ...args: Array<string | number>) => string;
}): Promise<{ sid: number; openedImmediately: boolean }> {
  const preOpenedDockerStream =
    tab.kind === "dockerExec"
      ? (tab as WorkspaceTab & { dockerStreamId?: number }).dockerStreamId ??
        (reconnectSeq === 0 ? tab.terminalSessionId : undefined)
      : undefined;

  let sid: number;
  let openedImmediately = false;
  if (tab.kind === "dockerExec") {
    if (preOpenedDockerStream != null) {
      sid = preOpenedDockerStream;
    } else if (tab.dockerParentSessionId && tab.dockerContainerId) {
      sid = await Backend.dockerOpenStream(
        tab.dockerParentSessionId,
        tab.dockerContainerId,
        tab.dockerSocket || "system",
        true,
        rows,
        cols
      );
    } else {
      throw new Error(t("缺少容器会话参数"));
    }
    setShellOpened(true);
    openedImmediately = true;
  } else if (tab.kind === "ssh") {
    if (!tab.profileId) {
      throw new Error(t("term.missingProfile"));
    }
    setShellOpened(false);
    sid = await Backend.openSshTerminal(tab.profileId, rows, cols);
  } else if (tab.kind === "telnet") {
    if (!profile) {
      throw new Error(t("term.missingProfile"));
    }
    setShellOpened(false);
    sid = await Backend.openTelnetTerminal(profile, rows, cols);
    setShellOpened(true);
    openedImmediately = true;
  } else if (tab.kind === "serial") {
    if (!profile) {
      throw new Error(t("term.missingProfile"));
    }
    setShellOpened(false);
    sid = await Backend.openSerialTerminal(profile, rows, cols);
    setShellOpened(true);
    openedImmediately = true;
  } else if (tab.kind === "mosh") {
    if (!profile) {
      throw new Error(t("term.missingProfile"));
    }
    setShellOpened(false);
    sid = await Backend.openMoshTerminal(profile, rows, cols);
    setShellOpened(true);
    openedImmediately = true;
  } else if (tab.kind === "localTerminal" || (!tab.profileId && !profile)) {
    sid = await Backend.openLocalTerminal(
      rows,
      cols,
      tab.shellOverride || settings.defaultShell
    );
    setShellOpened(true);
    openedImmediately = true;
  } else {
    throw new Error(t("term.missingProfile"));
  }

  return { sid, openedImmediately };
}

export function useTerminalAppearanceAndEvents({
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
}: {
  termRef: React.RefObject<Terminal | null>;
  fitRef: React.RefObject<FitAddon | null>;
  sessionIdRef: React.RefObject<number | null>;
  settings: WorkbenchSettings;
  isSplitLayout: boolean;
  shellOpened: boolean;
  focused: boolean;
  showTerminalTools: boolean;
  showFindBar: boolean;
  showAiDock: boolean;
  disconnected: boolean;
  setShowFindBar: React.Dispatch<React.SetStateAction<boolean>>;
}) {
  // Live Terminal Appearance Sync without reopening tabs
  useEffect(() => {
    const applyAppearance = (override?: Partial<WorkbenchSettings>) => {
      const term = termRef.current;
      if (!term) return;
      const merged = override ? { ...settings, ...override } : settings;
      term.options.fontFamily = merged.terminalFontFamily?.trim()
        ? `${merged.terminalFontFamily}, ${DEFAULT_MONO_FONT}`
        : DEFAULT_MONO_FONT;
      term.options.fontSize = merged.terminalFontSize || 13;
      term.options.scrollback = merged.terminalScrollback || 10000;
      term.options.cursorStyle = merged.terminalCursorStyle || "block";
      term.options.cursorBlink = merged.terminalCursorBlink ?? true;
      term.options.theme = buildXtermTheme(merged);
      try {
        fitRef.current?.fit();
        if (sessionIdRef.current != null && term.rows > 0 && term.cols > 0) {
          void Backend.resizeTerminal(
            sessionIdRef.current,
            term.rows,
            term.cols
          );
        }
      } catch {
        // ignore
      }
    };

    applyAppearance();

    const onCustomAppearance = (ev: Event) => {
      const detail = (ev as CustomEvent<Partial<WorkbenchSettings>>).detail;
      applyAppearance(detail);
    };
    window.addEventListener("fastshell:terminal-appearance", onCustomAppearance);
    return () =>
      window.removeEventListener(
        "fastshell:terminal-appearance",
        onCustomAppearance
      );
  }, [
    termRef,
    fitRef,
    sessionIdRef,
    settings.theme,
    settings.terminalFontFamily,
    settings.terminalFontSize,
    settings.terminalScrollback,
    settings.terminalColorsJson,
    settings.terminalCursorStyle,
    settings.terminalCursorBlink,
  ]);

  useEffect(() => {
    if (!isSplitLayout) return;
    const onBookmark = (ev: Event) => {
      const detail = (
        ev as CustomEvent<{
          timeLabel?: string;
          method?: string;
          path?: string;
          status?: number;
          elapsedMs?: number;
        }>
      ).detail;
      if (!termRef.current || !shellOpened || !detail) return;
      // Guard TUI alternate buffer (vim / htop / tmux) from inline visual markers!
      if (termRef.current.buffer.active.type === "alternate") return;
      const color =
        detail.status && detail.status >= 400
          ? "\x1b[38;5;203m"
          : "\x1b[38;5;111m";
      // Pure local xterm visual marker — NEVER sent to backend PTY!
      termRef.current.writeln(
        `\r\n${color}━━ [${detail.timeLabel || ""}] API ${
          detail.method || "HTTP"
        } ${detail.path || "/"} → ${detail.status ?? 0} (${
          detail.elapsedMs ?? 0
        }ms) ━━\x1b[0m`
      );
    };
    window.addEventListener("fastshell:terminal-bookmark", onBookmark);
    return () =>
      window.removeEventListener("fastshell:terminal-bookmark", onBookmark);
  }, [termRef, isSplitLayout, shellOpened]);

  useEffect(() => {
    if (!focused) return;
    const onGlobalFind = () => {
      setShowFindBar(true);
    };
    window.addEventListener("fastshell:terminal-find", onGlobalFind);
    return () =>
      window.removeEventListener("fastshell:terminal-find", onGlobalFind);
  }, [focused, setShowFindBar]);

  useEffect(() => {
    const id = setTimeout(() => {
      try {
        fitRef.current?.fit();
        if (sessionIdRef.current != null && termRef.current) {
          void Backend.resizeTerminal(
            sessionIdRef.current,
            termRef.current.rows,
            termRef.current.cols
          );
        }
      } catch {
        // ignore
      }
    }, 50);
    return () => clearTimeout(id);
  }, [
    fitRef,
    sessionIdRef,
    termRef,
    showTerminalTools,
    showFindBar,
    showAiDock,
    shellOpened,
    disconnected,
  ]);
}
