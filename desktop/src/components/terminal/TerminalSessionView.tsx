import React, { useEffect, useRef, useState } from "react";
import { Terminal } from "@xterm/xterm";
import { FitAddon } from "@xterm/addon-fit";
import { SearchAddon } from "@xterm/addon-search";
import { WebLinksAddon } from "@xterm/addon-web-links";
import "@xterm/xterm/css/xterm.css";
import { save as saveFileDialog } from "@tauri-apps/plugin-dialog";
import { RotateCw } from "lucide-react";
import { Backend, base64ToUint8Array } from "../../api";
import { useI18n } from "../../i18n";
import type {
  CommandSnippet,
  ConnectionProfile,
  SshChallengePayload,
  WorkbenchSettings,
  WorkspaceTab,
} from "../../types";
import { recordSessionCwd } from "./sftpDropHooks";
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
  extractCwdFromChunk,
  readRecentXtermExcerpt,
  resolveTerminalIsLight,
  SEARCH_DECORATIONS,
  TerminalContextMenuPopup,
  TerminalSessionRouteBar,
} from "./TerminalSessionChrome";

export interface TerminalPaneProps {
  tab: WorkspaceTab;
  profile?: ConnectionProfile;
  settings: WorkbenchSettings;
  focused?: boolean;
  allRemoteTabs: WorkspaceTab[];
  snippets: CommandSnippet[];
  showTerminalTools: boolean;
  onCloseTerminalTools: () => void;
  onSaveSnippets: (next: CommandSnippet[]) => void;
  onUpdateTab: (patch: Partial<WorkspaceTab>) => void;
  onCrossPaneFilterSql?: (value: string) => void;
  onCrossPaneLocateRedis?: (key: string) => void;
  onStatusMessage: (msg: string) => void;
}

export const TerminalSessionView: React.FC<TerminalPaneProps> = ({
  tab,
  profile,
  settings,
  focused = true,
  allRemoteTabs,
  snippets,
  showTerminalTools,
  onCloseTerminalTools,
  onSaveSnippets,
  onUpdateTab,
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

  const [ctxMenu, setCtxMenu] = useState<{
    x: number;
    y: number;
    selection: string;
  } | null>(null);

  const requestPasteText = (rawText: string) => {
    if (!rawText) return;
    if (rawText.replace(/\r\n/g, "\n").includes("\n")) {
      setPendingMultilinePaste(rawText);
    } else if (sessionIdRef.current != null) {
      void Backend.writeTerminal(sessionIdRef.current, rawText);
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
      cursorBlink: true,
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
      if (
        ev.type === "keydown" &&
        (ev.metaKey || ev.ctrlKey) &&
        !ev.altKey &&
        ev.key.toLowerCase() === "f"
      ) {
        ev.preventDefault();
        setShowFindBar(true);
        return false;
      }
      return true;
    });

    const resultsDisp = searchAddon.onDidChangeResults((info) => {
      setFindMatchInfo(info);
    });

    let cancelled = false;
    let unlisten: (() => void) | null = null;
    const textDecoder = new TextDecoder("utf-8");

    const boot = async () => {
      unlisten = await Backend.onTerminalEvent((ev) => {
        if (ev.sessionId !== sessionIdRef.current) return;
        if (ev.kind === "started" || ev.kind === "inputReady") {
          setStatusError(null);
          setChallenge(null);
          setDisconnected(false);
          setShellOpened(true);
          onUpdateTab({ connected: true });
        } else if (ev.kind === "output" && ev.dataBase64) {
          setShellOpened(true);
          setDisconnected(false);
          const bytes = base64ToUint8Array(ev.dataBase64);
          term.write(bytes);

          const decoded = textDecoder.decode(bytes, { stream: true });
          const nextRolling = (rollingOutputRef.current + decoded).slice(-2048);
          rollingOutputRef.current = nextRolling;
          const detectedCwd = extractCwdFromChunk(nextRolling);
          if (detectedCwd && detectedCwd !== lastCwdRef.current) {
            lastCwdRef.current = detectedCwd;
            if (sessionIdRef.current != null) {
              recordSessionCwd(sessionIdRef.current, detectedCwd);
            }
            if (tab.kind === "ssh") {
              onUpdateTab({ lastRemoteDirectory: detectedCwd });
            }
            window.dispatchEvent(
              new CustomEvent("fastshell:terminal-cwd", {
                detail: {
                  tabId: tab.id,
                  sessionId: sessionIdRef.current,
                  cwd: detectedCwd,
                },
              })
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
        const preOpenedDockerStream =
          tab.kind === "dockerExec"
            ? (tab as WorkspaceTab & { dockerStreamId?: number })
                .dockerStreamId ??
              (reconnectSeq === 0 ? tab.terminalSessionId : undefined)
            : undefined;

        let sid: number;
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
        } else if (tab.kind === "ssh" && tab.profileId) {
          setShellOpened(false);
          sid = await Backend.openSshTerminal(tab.profileId, rows, cols);
        } else {
          sid = await Backend.openLocalTerminal(
            rows,
            cols,
            tab.shellOverride || settings.defaultShell
          );
        }

        sessionIdRef.current = sid;
        onUpdateTab({
          terminalSessionId: sid,
          connected: tab.kind !== "ssh",
        });
      } catch (err) {
        setDisconnected(true);
        setStatusError(String(err));
        term.writeln(`\x1b[31m${String(err)}\x1b[0m`);
      }
    };

    void boot();

    const dataDisp = term.onData((data) => {
      if (disconnectedRef.current) {
        if (data === "\r" || data === "\n") {
          triggerInPlaceReconnect();
        }
        return;
      }
      if (sessionIdRef.current != null) {
        void Backend.writeTerminal(sessionIdRef.current, data);
      }
    });

    const el = containerRef.current;
    const resizeObs = new ResizeObserver(() => {
      if (cancelled || !el || el.clientWidth === 0 || el.clientHeight === 0) {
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
      cancelled = true;
      resultsDisp.dispose();
      dataDisp.dispose();
      resizeObs.disconnect();
      if (unlisten) unlisten();
      if (sessionIdRef.current != null) {
        void Backend.closeTerminal(sessionIdRef.current);
        sessionIdRef.current = null;
      }
      requestAnimationFrame(() => {
        try {
          term.dispose();
        } catch {
          // ignore post-unmount xterm cleanup
        }
      });
    };
  }, [tab.id, reconnectSeq]);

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
    settings.theme,
    settings.terminalFontFamily,
    settings.terminalFontSize,
    settings.terminalScrollback,
    settings.terminalColorsJson,
  ]);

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
  }, [showTerminalTools, showFindBar, showAiDock, shellOpened, disconnected]);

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
            if (pasted && pasted.replace(/\r\n/g, "\n").includes("\n")) {
              e.preventDefault();
              e.stopPropagation();
              setPendingMultilinePaste(pasted);
            }
          }}
          onContextMenu={(e) => {
            e.preventDefault();
            const sel = termRef.current?.getSelection() ?? "";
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
          tab.kind === "ssh" && tab.connected && showTerminalTools
        )}
        snippets={snippets}
        allRemoteTabs={allRemoteTabs}
        isRecording={isRecording}
        lastRecordingCast={lastRecordingCast}
        isLightTheme={resolveTerminalIsLight(settings.theme)}
        getSessionId={() => sessionIdRef.current}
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
            if (sessionIdRef.current != null) {
              void Backend.writeTerminal(sessionIdRef.current, finalText);
            }
          }}
        />
      )}
    </div>
  );
};

export const TerminalPane = TerminalSessionView;
