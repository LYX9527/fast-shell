import React, { useRef, useState } from "react";
import type { Terminal } from "@xterm/xterm";
import type { FitAddon } from "@xterm/addon-fit";
import type { SearchAddon } from "@xterm/addon-search";
import "@xterm/xterm/css/xterm.css";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { Backend } from "../../api";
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
import {
  detectDangerousShellCommand,
  resolveProfileEnvTier,
} from "../workbench/envContextHelpers";
import { recordSessionCwd } from "./sftpDropHooks";
import { TerminalAiAssistantDock } from "./TerminalAiAssistantDock";
import {
  type PendingProdRiskCommand,
  recordTerminalCommandAudit,
  resolveTerminalAuditScopeLabel,
  TerminalDisconnectedBanner,
  TerminalLiveBroadcastBanner,
  TerminalProdRiskConfirmModal,
} from "./TerminalGuardAndBanners";
import {
  MultilinePasteConfirmModal,
  TerminalFindBar,
  type TerminalFindOptions,
  TerminalSshChallengeOverlay,
  TerminalToolsDrawer,
} from "./TerminalOverlaysAndWizard";
import {
  readRecentXtermExcerpt,
  resolveTerminalIsLight,
  SEARCH_DECORATIONS,
  TerminalContextMenuPopup,
  TerminalSessionRouteBar,
} from "./TerminalSessionChrome";
import {
  liveBroadcastStore,
  TerminalStreamUploadModal,
  useLiveBroadcastState,
} from "./TerminalSnippetParamAndUploadModals";
import { useTerminalAppearanceAndEvents } from "./useTerminalAppearanceAndHelpers";
import { useTerminalBackendSession } from "./useTerminalBackendSession";
import { useTerminalXtermInstance } from "./useTerminalXtermInstance";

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
  const [pendingProdRiskCmd, setPendingProdRiskCmd] =
    useState<PendingProdRiskCommand | null>(null);

  const [ctxMenu, setCtxMenu] = useState<{
    x: number;
    y: number;
    selection: string;
  } | null>(null);

  const getAuditScopeLabel = (): string =>
    resolveTerminalAuditScopeLabel(tab, liveTopologyRef.current.profile);

  const recordHumanTerminalAudit = (params: {
    rawCommand: string;
    purpose: string;
    decision: "allow" | "ask" | "deny";
    risk: string;
    userChoice: string;
  }) =>
    recordTerminalCommandAudit({
      scopeLabel: getAuditScopeLabel(),
      ...params,
    });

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

  useTerminalXtermInstance({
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
  });

  const { submitChallenge, handleToggleRecording } = useTerminalBackendSession({
    tab,
    profile,
    settings,
    settingsRef,
    termRef,
    sessionIdRef,
    rollingOutputRef,
    autoForwardsStartedRef,
    lastSplitSyncAtRef,
    reconnectSeq,
    setShellOpened,
    setDisconnected,
    setStatusError,
    challenge,
    setChallenge,
    challengeSecret,
    setChallengeSecret,
    challengeKeyPath,
    setChallengeKeyPath,
    challengePassphrase,
    setChallengePassphrase,
    challengeAnswers,
    setChallengeAnswers,
    rememberSecret,
    isRecording,
    setIsRecording,
    setLastRecordingCast,
    publishDetectedCwd,
    onUpdateTab,
    onStatusMessage,
    t,
  });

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
        <TerminalLiveBroadcastBanner sessionId={sessionIdRef.current} />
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
        <TerminalDisconnectedBanner onReconnect={triggerInPlaceReconnect} />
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
        <TerminalProdRiskConfirmModal
          pending={pendingProdRiskCmd}
          sessionId={sessionIdRef.current}
          getAuditScopeLabel={getAuditScopeLabel}
          onClearPending={() => setPendingProdRiskCmd(null)}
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
