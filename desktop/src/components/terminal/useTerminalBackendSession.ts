import React, { useEffect } from "react";
import type { Terminal } from "@xterm/xterm";
import { save as saveFileDialog } from "@tauri-apps/plugin-dialog";
import { Backend, base64ToUint8Array } from "../../api";
import type { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  SshChallengePayload,
  WorkbenchSettings,
  WorkspaceTab,
} from "../../types";
import { workbenchSplitContextStore } from "../workbench/envContextHelpers";
import { readRecentXtermExcerpt } from "./TerminalSessionChrome";
import { highlightTerminalLogChunk } from "./terminalOutputEnhancer";
import { liveBroadcastStore } from "./TerminalSnippetParamAndUploadModals";
import {
  openBackendTerminalSession,
  startSshAutoForwards,
} from "./useTerminalAppearanceAndHelpers";

export function useTerminalBackendSession(params: {
  tab: WorkspaceTab;
  profile?: ConnectionProfile;
  settings: WorkbenchSettings;
  settingsRef: React.MutableRefObject<WorkbenchSettings>;
  termRef: React.MutableRefObject<Terminal | null>;
  sessionIdRef: React.MutableRefObject<number | null>;
  rollingOutputRef: React.MutableRefObject<string>;
  autoForwardsStartedRef: React.MutableRefObject<number | null>;
  lastSplitSyncAtRef: React.MutableRefObject<number>;
  reconnectSeq: number;
  setShellOpened: React.Dispatch<React.SetStateAction<boolean>>;
  setDisconnected: React.Dispatch<React.SetStateAction<boolean>>;
  setStatusError: React.Dispatch<React.SetStateAction<string | null>>;
  challenge: SshChallengePayload | null;
  setChallenge: React.Dispatch<
    React.SetStateAction<SshChallengePayload | null>
  >;
  challengeSecret: string;
  setChallengeSecret: React.Dispatch<React.SetStateAction<string>>;
  challengeKeyPath: string;
  setChallengeKeyPath: React.Dispatch<React.SetStateAction<string>>;
  challengePassphrase: string;
  setChallengePassphrase: React.Dispatch<React.SetStateAction<string>>;
  challengeAnswers: string[];
  setChallengeAnswers: React.Dispatch<React.SetStateAction<string[]>>;
  rememberSecret: boolean;
  isRecording: boolean;
  setIsRecording: React.Dispatch<React.SetStateAction<boolean>>;
  setLastRecordingCast: React.Dispatch<React.SetStateAction<string | null>>;
  publishDetectedCwd: (cwd: string) => void;
  onUpdateTab: (patch: Partial<WorkspaceTab>) => void;
  onStatusMessage: (msg: string) => void;
  t: ReturnType<typeof useI18n>["t"];
}) {
  const {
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
  } = params;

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

  return { submitChallenge, handleToggleRecording };
}
