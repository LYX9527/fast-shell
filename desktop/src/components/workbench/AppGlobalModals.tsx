import React, { useEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { KeyRound, ShieldAlert } from "lucide-react";
import { Backend, isTauriRuntime } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  ServerMetricsSnapshot,
  SshChallengePayload,
} from "../../types";
import { IncidentPinboardDrawer } from "../incident/IncidentPinboardDrawer";
import { NetworkTlsDiagModal } from "../netdiag/NetworkTlsDiagModal";
import { HostDeepOpsDrawer } from "../terminal/ops/HostDeepOpsDrawer";
import { WorkbenchCheckbox } from "../WorkbenchChrome";
import {
  WorkbenchOverlays,
  type WorkbenchOverlaysProps,
} from "./WorkbenchStatusBar";

interface HeadlessSshChallengeState {
  sessionId: number;
  challenge: SshChallengePayload & {
    headless?: boolean;
    profileId?: string;
  };
}

export interface AppGlobalModalsProps extends WorkbenchOverlaysProps {
  focusedProfile: ConnectionProfile | undefined;
  hostOpsSession: { sshSessionId: number; hostName: string } | null;
  onCloseHostOps: () => void;
  sshMetrics: ServerMetricsSnapshot | null;
  sshFacts: Record<string, string>;
  showNetDiag: boolean;
  onCloseNetDiag: () => void;
  showIncidentPinboard: boolean;
  onCloseIncidentPinboard: () => void;
}

export const AppGlobalModals: React.FC<AppGlobalModalsProps> = ({
  focusedProfile,
  hostOpsSession,
  onCloseHostOps,
  sshMetrics,
  sshFacts,
  showNetDiag,
  onCloseNetDiag,
  showIncidentPinboard,
  onCloseIncidentPinboard,
  ...overlayProps
}) => {
  const { tabs, profiles, onSetProfiles, onToast } = overlayProps;
  const { t, lang } = useI18n();

  const tabsRef = useRef(tabs);
  tabsRef.current = tabs;
  const profilesRef = useRef(profiles);
  profilesRef.current = profiles;

  const [headlessQueue, setHeadlessQueue] = useState<
    HeadlessSshChallengeState[]
  >([]);
  const [secret, setSecret] = useState("");
  const [keyPath, setKeyPath] = useState("");
  const [passphrase, setPassphrase] = useState("");
  const [answers, setAnswers] = useState<string[]>([]);
  const [rememberPw, setRememberPw] = useState(false);
  const [submitting, setSubmitting] = useState(false);
  const [submitErr, setSubmitErr] = useState<string | null>(null);

  const activeHeadless = headlessQueue[0] ?? null;

  useEffect(() => {
    if (!activeHeadless) return;
    const ch = activeHeadless.challenge;
    const prof = ch.profileId
      ? profilesRef.current.find((p) => p.id === ch.profileId)
      : undefined;
    setSecret("");
    setPassphrase("");
    setKeyPath(
      ch.hop < (prof?.sshHops?.length ?? 0)
        ? prof?.sshHops[ch.hop]?.privateKeyPath ?? ""
        : prof?.filePath ?? ""
    );
    setAnswers((ch.questions || []).map(() => ""));
    setRememberPw(false);
    setSubmitErr(null);
  }, [activeHeadless?.sessionId, activeHeadless?.challenge.id]);

  // Global listener for headless SSH tunnel TOFU / 2FA OTP / Password / Key challenges
  // (`open_ephemeral_tunnel` / `acquire_ssh_socks5_proxy` / background `deploy_public_key`)
  useEffect(() => {
    if (!isTauriRuntime()) return;
    let unlisten: (() => void) | null = null;
    const timers = new Set<number>();

    void Backend.onTerminalEvent((ev) => {
      if (
        ev.kind === "started" ||
        ev.kind === "exited" ||
        ev.kind === "cancelled" ||
        ev.kind === "failed"
      ) {
        setHeadlessQueue((prev) =>
          prev.filter((item) => item.sessionId !== ev.sessionId)
        );
        return;
      }
      if (ev.kind !== "challenge" || !ev.challenge) return;
      const extChallenge = ev.challenge as SshChallengePayload & {
        headless?: boolean;
        profileId?: string;
      };

      const enqueueIfUnclaimed = () => {
        const claimedByMountedTab = tabsRef.current.some(
          (tb) => tb.terminalSessionId === ev.sessionId
        );
        if (claimedByMountedTab && !extChallenge.headless) return;
        setHeadlessQueue((prev) => {
          const filtered = prev.filter(
            (x) =>
              !(
                x.sessionId === ev.sessionId &&
                x.challenge.id === extChallenge.id
              )
          );
          return [
            ...filtered,
            { sessionId: ev.sessionId, challenge: extChallenge },
          ];
        });
      };

      if (extChallenge.headless) {
        enqueueIfUnclaimed();
      } else {
        // Allow 120ms for an opening interactive TerminalSessionView tab to register its `terminalSessionId`
        const tid = window.setTimeout(() => {
          timers.delete(tid);
          enqueueIfUnclaimed();
        }, 120);
        timers.add(tid);
      }
    }).then((fn) => {
      unlisten = fn;
    });

    return () => {
      for (const tid of timers) window.clearTimeout(tid);
      timers.clear();
      unlisten?.();
    };
  }, []);

  const dismissAndAbortHeadless = async (sessionId: number) => {
    setHeadlessQueue((prev) => prev.filter((x) => x.sessionId !== sessionId));
    await Backend.closeTerminal(sessionId).catch(() => {});
  };

  const submitHeadlessChallenge = async (rememberHost = true) => {
    if (!activeHeadless || submitting) return;
    setSubmitting(true);
    setSubmitErr(null);
    const { sessionId, challenge } = activeHeadless;
    try {
      if (
        challenge.prompt === "password" &&
        rememberPw &&
        challenge.profileId &&
        secret
      ) {
        const prof = profiles.find((p) => p.id === challenge.profileId);
        if (prof) {
          const updated = await Backend.saveProfile(prof, secret);
          onSetProfiles(updated);
        }
      }
      await Backend.replySshChallenge({
        sessionId,
        challengeId: challenge.id,
        hop: challenge.hop,
        prompt: challenge.prompt,
        secret,
        keyPath,
        passphrase,
        responses: answers,
        rememberHost,
        fingerprint: challenge.fingerprint,
      });
      setHeadlessQueue((prev) =>
        prev.filter(
          (x) => !(x.sessionId === sessionId && x.challenge.id === challenge.id)
        )
      );
    } catch (err) {
      setSubmitErr(String(err));
    } finally {
      setSubmitting(false);
    }
  };

  const tunnelProfile = activeHeadless?.challenge.profileId
    ? profiles.find((p) => p.id === activeHeadless.challenge.profileId)
    : undefined;

  return (
    <>
      <WorkbenchOverlays {...overlayProps} />

      <HostDeepOpsDrawer
        open={hostOpsSession !== null}
        sshSessionId={hostOpsSession?.sshSessionId}
        hostName={hostOpsSession?.hostName || ""}
        metrics={sshMetrics}
        facts={sshFacts}
        onClose={onCloseHostOps}
        onToast={onToast}
      />

      <NetworkTlsDiagModal
        open={showNetDiag}
        initialHost={focusedProfile?.host || ""}
        initialPort={focusedProfile?.port || 443}
        activeSshTabs={tabs.filter((x) => x.kind === "ssh" && x.connected)}
        profiles={profiles}
        onProfileCaUpdated={(updated) =>
          onSetProfiles((prev) =>
            prev.map((p) => (p.id === updated.id ? updated : p))
          )
        }
        onClose={onCloseNetDiag}
        onToast={onToast}
      />

      <IncidentPinboardDrawer
        open={showIncidentPinboard}
        onClose={onCloseIncidentPinboard}
        onToast={onToast}
      />

      {activeHeadless &&
        createPortal(
          <div
            className="fs-modal-backdrop"
            style={{ zIndex: 430 }}
            onClick={() => void dismissAndAbortHeadless(activeHeadless.sessionId)}
          >
            <div
              className="fs-modal"
              style={{
                width: 440,
                padding: 18,
                display: "flex",
                flexDirection: "column",
                gap: 12,
              }}
              onClick={(e) => e.stopPropagation()}
            >
              <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
                {activeHeadless.challenge.prompt === "hostKey" ? (
                  <ShieldAlert size={17} color="var(--fs-warning)" />
                ) : (
                  <KeyRound size={17} color="var(--fs-accent)" />
                )}
                <div style={{ flex: 1, minWidth: 0 }}>
                  <div style={{ fontSize: 15, fontWeight: 600 }}>
                    {activeHeadless.challenge.prompt === "hostKey"
                      ? t("核对主机指纹")
                      : activeHeadless.challenge.prompt ===
                        "keyboardInteractive"
                      ? lang === "en"
                        ? "SSH Tunnel 2FA / Verification"
                        : "SSH 跳板隧道双因子 / 动态口令验证"
                      : lang === "en"
                      ? "SSH Tunnel Authentication"
                      : "SSH 跳板隧道身份验证"}
                  </div>
                  <div
                    className="fs-mono"
                    style={{ fontSize: 11, color: "var(--fs-muted)" }}
                  >
                    {tunnelProfile ? `${tunnelProfile.name} · ` : ""}
                    {activeHeadless.challenge.hostLabel}
                  </div>
                </div>
                <span className="fs-badge fs-badge-selected">
                  {`SSH Tunnel · Hop ${activeHeadless.challenge.hop + 1}`}
                </span>
              </div>

              {submitErr && (
                <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>
                  {submitErr}
                </div>
              )}

              {activeHeadless.challenge.prompt === "hostKey" && (
                <>
                  <div
                    style={{
                      fontSize: 11.5,
                      color: activeHeadless.challenge.previousFingerprint
                        ? "var(--fs-warning)"
                        : "var(--fs-muted)",
                      lineHeight: 1.45,
                    }}
                  >
                    {activeHeadless.challenge.previousFingerprint
                      ? t(
                          "主机密钥变更可能是服务器重装，也可能是第三方冒充。请先通过可信渠道核对新指纹。"
                        )
                      : t(
                          "请通过可信渠道核对此主机的完整指纹。FastShell 不读取系统 known_hosts。"
                        )}
                  </div>
                  <div
                    className="fs-mono"
                    style={{
                      padding: 9,
                      borderRadius: 5,
                      background: "var(--fs-field)",
                      border: "1px solid var(--fs-track)",
                      fontSize: 11.5,
                      wordBreak: "break-all",
                      userSelect: "text",
                    }}
                  >
                    {activeHeadless.challenge.fingerprint}
                  </div>
                  <div
                    style={{
                      display: "flex",
                      justifyContent: "flex-end",
                      gap: 7,
                    }}
                  >
                    <button
                      type="button"
                      className="fs-btn"
                      disabled={submitting}
                      onClick={() =>
                        void dismissAndAbortHeadless(activeHeadless.sessionId)
                      }
                    >
                      {t("common.cancel")}
                    </button>
                    <button
                      type="button"
                      className="fs-btn"
                      disabled={submitting}
                      onClick={() => void submitHeadlessChallenge(false)}
                    >
                      {t("仅本次信任")}
                    </button>
                    <button
                      type="button"
                      className="fs-btn fs-btn-primary"
                      disabled={submitting}
                      onClick={() => void submitHeadlessChallenge(true)}
                    >
                      {t("保存信任并连接")}
                    </button>
                  </div>
                </>
              )}

              {activeHeadless.challenge.prompt === "password" && (
                <>
                  <input
                    autoFocus
                    type="password"
                    className="fs-input"
                    placeholder={t("输入 SSH 密码")}
                    value={secret}
                    onChange={(e) => setSecret(e.target.value)}
                    onKeyDown={(e) => {
                      if (e.key === "Enter") void submitHeadlessChallenge(true);
                    }}
                  />
                  {tunnelProfile && (
                    <WorkbenchCheckbox
                      checked={rememberPw}
                      onChange={setRememberPw}
                      label={t("登录后在本机加密保存密码")}
                    />
                  )}
                  <div
                    style={{
                      display: "flex",
                      justifyContent: "flex-end",
                      gap: 7,
                    }}
                  >
                    <button
                      type="button"
                      className="fs-btn"
                      disabled={submitting}
                      onClick={() =>
                        void dismissAndAbortHeadless(activeHeadless.sessionId)
                      }
                    >
                      {t("取消连接")}
                    </button>
                    <button
                      type="button"
                      className="fs-btn fs-btn-primary"
                      disabled={submitting}
                      onClick={() => void submitHeadlessChallenge(true)}
                    >
                      {t("登录")}
                    </button>
                  </div>
                </>
              )}

              {activeHeadless.challenge.prompt === "privateKey" && (
                <>
                  <div style={{ display: "flex", gap: 6 }}>
                    <input
                      className="fs-input fs-mono"
                      style={{ flex: 1 }}
                      placeholder={t("OpenSSH 私钥文件")}
                      value={keyPath}
                      onChange={(e) => setKeyPath(e.target.value)}
                    />
                    <button
                      type="button"
                      className="fs-btn compact"
                      onClick={async () => {
                        const picked = await openFileDialog({ multiple: false });
                        if (typeof picked === "string") setKeyPath(picked);
                      }}
                    >
                      {t("选择文件…")}
                    </button>
                  </div>
                  <input
                    autoFocus
                    type="password"
                    className="fs-input"
                    placeholder={t("私钥口令（无口令可留空）")}
                    value={passphrase}
                    onChange={(e) => setPassphrase(e.target.value)}
                    onKeyDown={(e) => {
                      if (e.key === "Enter") void submitHeadlessChallenge(true);
                    }}
                  />
                  <div
                    style={{
                      display: "flex",
                      justifyContent: "flex-end",
                      gap: 7,
                    }}
                  >
                    <button
                      type="button"
                      className="fs-btn"
                      disabled={submitting}
                      onClick={() =>
                        void dismissAndAbortHeadless(activeHeadless.sessionId)
                      }
                    >
                      {t("common.cancel")}
                    </button>
                    <button
                      type="button"
                      className="fs-btn fs-btn-primary"
                      disabled={submitting}
                      onClick={() => void submitHeadlessChallenge(true)}
                    >
                      {t("登录")}
                    </button>
                  </div>
                </>
              )}

              {activeHeadless.challenge.prompt === "agent" && (
                <>
                  <input
                    autoFocus
                    className="fs-input fs-mono"
                    placeholder="SSH_AUTH_SOCK"
                    value={secret}
                    onChange={(e) => setSecret(e.target.value)}
                  />
                  <div
                    style={{
                      display: "flex",
                      justifyContent: "flex-end",
                      gap: 7,
                    }}
                  >
                    <button
                      type="button"
                      className="fs-btn"
                      disabled={submitting}
                      onClick={() =>
                        void dismissAndAbortHeadless(activeHeadless.sessionId)
                      }
                    >
                      {t("common.cancel")}
                    </button>
                    <button
                      type="button"
                      className="fs-btn fs-btn-primary"
                      disabled={submitting}
                      onClick={() => void submitHeadlessChallenge(true)}
                    >
                      {t("使用此套接字")}
                    </button>
                  </div>
                </>
              )}

              {activeHeadless.challenge.prompt === "keyboardInteractive" && (
                <>
                  {activeHeadless.challenge.instructions && (
                    <div
                      style={{
                        fontSize: 11.5,
                        color: "var(--fs-muted)",
                        whiteSpace: "pre-wrap",
                      }}
                    >
                      {activeHeadless.challenge.instructions}
                    </div>
                  )}
                  {activeHeadless.challenge.questions.map((q, idx) => (
                    <label key={idx} className="fs-field-label">
                      <span>{q.prompt}</span>
                      <input
                        autoFocus={idx === 0}
                        type={q.echo ? "text" : "password"}
                        className="fs-input"
                        value={answers[idx] ?? ""}
                        onChange={(e) => {
                          const next = [...answers];
                          next[idx] = e.target.value;
                          setAnswers(next);
                        }}
                        onKeyDown={(e) => {
                          if (
                            e.key === "Enter" &&
                            idx ===
                              activeHeadless.challenge.questions.length - 1
                          ) {
                            void submitHeadlessChallenge(true);
                          }
                        }}
                      />
                    </label>
                  ))}
                  <div
                    style={{
                      display: "flex",
                      justifyContent: "flex-end",
                      gap: 7,
                    }}
                  >
                    <button
                      type="button"
                      className="fs-btn"
                      disabled={submitting}
                      onClick={() =>
                        void dismissAndAbortHeadless(activeHeadless.sessionId)
                      }
                    >
                      {t("common.cancel")}
                    </button>
                    <button
                      type="button"
                      className="fs-btn fs-btn-primary"
                      disabled={submitting}
                      onClick={() => void submitHeadlessChallenge(true)}
                    >
                      {t("提交回答")}
                    </button>
                  </div>
                </>
              )}
            </div>
          </div>,
          document.body
        )}
    </>
  );
};
