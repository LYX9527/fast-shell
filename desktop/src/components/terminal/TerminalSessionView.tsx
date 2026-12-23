import React, { useEffect, useRef, useState } from "react";
import { Terminal } from "@xterm/xterm";
import { FitAddon } from "@xterm/addon-fit";
import { SearchAddon } from "@xterm/addon-search";
import { WebLinksAddon } from "@xterm/addon-web-links";
import "@xterm/xterm/css/xterm.css";
import { save as saveFileDialog } from "@tauri-apps/plugin-dialog";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  Check,
  Lock,
  Search,
  Sparkles,
  SquareTerminal,
} from "lucide-react";
import { Backend, base64ToUint8Array } from "../../api";
import { useI18n } from "../../i18n";
import type {
  CommandSnippet,
  ConnectionProfile,
  SshChallengePayload,
  WorkbenchSettings,
  WorkspaceTab,
} from "../../types";
import {
  TerminalFindAndAiBars,
  TerminalSshChallengeOverlay,
  TerminalToolsDrawer,
} from "./TerminalOverlaysAndWizard";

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

/**
 * 1:1 port of `WorkbenchSplit.swift` (`terminalPane` + `sessionRoute`),
 * `WorkbenchTerminal.swift` (`sshSetup` inline card), and `TerminalOperations.swift` (`终端工具`)!
 */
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
  const { t, hostLabel } = useI18n();
  const containerRef = useRef<HTMLDivElement | null>(null);
  const termRef = useRef<Terminal | null>(null);
  const fitRef = useRef<FitAddon | null>(null);
  const searchRef = useRef<SearchAddon | null>(null);
  const sessionIdRef = useRef<number | null>(tab.terminalSessionId ?? null);

  // SSH setup / challenge state (rendered as 1:1 `sshSetup` card when connecting!)
  const [shellOpened, setShellOpened] = useState<boolean>(
    tab.kind === "localTerminal"
  );
  const [challenge, setChallenge] = useState<SshChallengePayload | null>(null);
  const [challengeSecret, setChallengeSecret] = useState("");
  const [challengeKeyPath, setChallengeKeyPath] = useState("");
  const [challengePassphrase, setChallengePassphrase] = useState("");
  const [challengeAnswers, setChallengeAnswers] = useState<string[]>([]);
  const [rememberSecret, setRememberSecret] = useState(false);
  const [statusError, setStatusError] = useState<string | null>(null);

  // Session Route Bar Tools: In-Terminal Find (`⌘F` / `Ctrl+F`) & AI Shell Assistant (`sparkles`)
  const [showFindBar, setShowFindBar] = useState(false);
  const [findQuery, setFindQuery] = useState("");
  const [showAiBar, setShowAiBar] = useState(false);
  const [isRecording, setIsRecording] = useState(false);

  // Context menu for terminal text selection (supports cross-pane SQL/Redis jump!)
  const [ctxMenu, setCtxMenu] = useState<{
    x: number;
    y: number;
    selection: string;
  } | null>(null);

  useEffect(() => {
    if (!containerRef.current) return;
    const isLight =
      settings.theme === "light" ||
      (settings.theme === "system" &&
        window.matchMedia &&
        window.matchMedia("(prefers-color-scheme: light)").matches);

    const term = new Terminal({
      cursorBlink: true,
      fontSize: settings.terminalFontSize || 13,
      fontFamily:
        '"JetBrains Mono", "Cascadia Mono", "SF Mono", Menlo, Consolas, "PingFang SC", monospace',
      scrollback: 10000,
      allowProposedApi: true,
      theme: isLight
        ? {
            background: "#f7f7fa",
            foreground: "#26232e",
            cursor: "#5e448e",
            selectionBackground: "#d9c9ee",
          }
        : {
            background: "#1e1e21",
            foreground: "#ece9ee",
            cursor: "#f39c75",
            selectionBackground: "#524261",
          },
    });
    const fitAddon = new FitAddon();
    const searchAddon = new SearchAddon();
    term.loadAddon(fitAddon);
    term.loadAddon(searchAddon);
    term.loadAddon(new WebLinksAddon());
    term.open(containerRef.current);
    fitAddon.fit();
    termRef.current = term;
    fitRef.current = fitAddon;
    searchRef.current = searchAddon;

    let cancelled = false;
    let unlisten: (() => void) | null = null;

    const boot = async () => {
      unlisten = await Backend.onTerminalEvent((ev) => {
        if (ev.sessionId !== sessionIdRef.current) return;
        if (ev.kind === "started" || ev.kind === "inputReady") {
          setStatusError(null);
          setChallenge(null);
          setShellOpened(true);
          onUpdateTab({ connected: true });
        } else if (ev.kind === "output" && ev.dataBase64) {
          setShellOpened(true);
          term.write(base64ToUint8Array(ev.dataBase64));
        } else if (ev.kind === "challenge" && ev.challenge) {
          setChallenge(ev.challenge);
          setChallengeSecret("");
          setChallengePassphrase("");
          setChallengeKeyPath(profile?.filePath ?? "");
          setChallengeAnswers(ev.challenge.questions.map(() => ""));
        } else if (ev.kind === "exited") {
          onUpdateTab({ connected: false });
          term.writeln(
            `\r\n\x1b[90m[${t("会话已结束")} (${ev.exitCode ?? 0})]\x1b[0m`
          );
        } else if (ev.kind === "failed") {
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
        const sid =
          tab.kind === "ssh" && tab.profileId
            ? await Backend.openSshTerminal(tab.profileId, rows, cols)
            : await Backend.openLocalTerminal(
                rows,
                cols,
                tab.shellOverride || settings.defaultShell
              );
        sessionIdRef.current = sid;
        onUpdateTab({
          terminalSessionId: sid,
          connected: tab.kind !== "ssh",
        });
      } catch (err) {
        setStatusError(String(err));
        term.writeln(`\x1b[31m${String(err)}\x1b[0m`);
      }
    };

    void boot();

    const dataDisp = term.onData((data) => {
      if (sessionIdRef.current != null) {
        void Backend.writeTerminal(sessionIdRef.current, data);
      }
    });

    const el = containerRef.current;
    const resizeObs = new ResizeObserver(() => {
      if (cancelled || !el || el.clientWidth === 0 || el.clientHeight === 0) {
        return;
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

    return () => {
      cancelled = true;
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
          // ignore post-unmount xterm viewport cleanup
        }
      });
    };
  }, [tab.id]);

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
  }, [showTerminalTools, showFindBar, showAiBar, shellOpened]);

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
      {/* 1:1 Session Route Bar (WorkbenchSplit.swift:335-401 — height 35px) */}
      <div className="fs-session-route">
        <span
          style={{
            display: "inline-flex",
            alignItems: "center",
            gap: 5,
            flexShrink: 0,
          }}
        >
          <SquareTerminal size={12} />
          <span>{hostLabel}</span>
        </span>
        <span
          style={{
            width: 15,
            height: 1,
            background: "var(--fs-accent)",
            opacity: 0.48,
            flexShrink: 0,
          }}
        />
        {tab.kind === "ssh" && profile ? (
          <span
            style={{
              display: "inline-flex",
              alignItems: "center",
              gap: 4,
              height: 21,
              padding: "0 7px",
              borderRadius: 4,
              background: "var(--fs-action)",
              color: tab.connected ? "var(--fs-good)" : "var(--fs-muted)",
              fontWeight: 500,
            }}
          >
            {tab.connected ? <Check size={10} /> : <Lock size={10} />}
            <span>{profile.name}</span>
          </span>
        ) : (
          <span>{t("本地会话")}</span>
        )}

        <div style={{ flex: 1 }} />

        {shellOpened && focused && (
          <>
            <button
              className={`fs-btn-icon sm ${showAiBar ? "active" : ""}`}
              title={t("终端助手")}
              onClick={() => setShowAiBar((v) => !v)}
            >
              <Sparkles size={13} />
            </button>
            <button
              className={`fs-btn-icon sm ${showFindBar ? "active" : ""}`}
              title={t("在当前终端查找")}
              onClick={() => setShowFindBar((v) => !v)}
            >
              <Search size={13} />
            </button>
          </>
        )}
      </div>

      <TerminalFindAndAiBars
        showFindBar={showFindBar}
        onCloseFindBar={() => setShowFindBar(false)}
        findQuery={findQuery}
        onChangeFindQuery={setFindQuery}
        onFindNext={(q) => searchRef.current?.findNext(q)}
        onFindPrevious={(q) => searchRef.current?.findPrevious(q)}
        showAiBar={showAiBar}
        onCloseAiBar={() => setShowAiBar(false)}
        getSessionId={() => sessionIdRef.current}
        onStatusMessage={onStatusMessage}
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

      {/* Main xterm.js Canvas */}
      <div
        ref={containerRef}
        style={{
          flex: 1,
          minHeight: 0,
          padding: "4px 6px",
          background: "var(--fs-field)",
        }}
        onContextMenu={(e) => {
          const sel = termRef.current?.getSelection()?.trim() ?? "";
          if (sel) {
            e.preventDefault();
            setCtxMenu({ x: e.clientX, y: e.clientY, selection: sel });
          }
        }}
      />

      {/* 1:1 Bottom Terminal Tools Drawer (TerminalOperations.swift) — STRICTLY ONLY for connected remote SSH! */}
      <TerminalToolsDrawer
        visible={Boolean(tab.kind === "ssh" && tab.connected && showTerminalTools)}
        snippets={snippets}
        allRemoteTabs={allRemoteTabs}
        isRecording={isRecording}
        getSessionId={() => sessionIdRef.current}
        onToggleRecording={handleToggleRecording}
        onSaveSnippets={onSaveSnippets}
        onCloseTerminalTools={onCloseTerminalTools}
      />

      {/* Selection Context Menu (Cross-Pane Workflow Bridge!) */}
      {ctxMenu && (
        <div
          className="fs-ctx-menu"
          style={{ left: ctxMenu.x, top: ctxMenu.y }}
          onClick={(e) => e.stopPropagation()}
        >
          <button
            className="fs-ctx-item"
            onClick={() => {
              void writeText(ctxMenu.selection);
              setCtxMenu(null);
            }}
          >
            {t("common.copy")}
          </button>
          {onCrossPaneFilterSql && (
            <button
              className="fs-ctx-item"
              onClick={() => {
                onCrossPaneFilterSql(ctxMenu.selection);
                setCtxMenu(null);
              }}
            >
              {t("term.filterInSql")}
            </button>
          )}
          {onCrossPaneLocateRedis && (
            <button
              className="fs-ctx-item"
              onClick={() => {
                onCrossPaneLocateRedis(ctxMenu.selection);
                setCtxMenu(null);
              }}
            >
              {t("term.locateInRedis")}
            </button>
          )}
        </div>
      )}
    </div>
  );
};

export const TerminalPane = TerminalSessionView;
