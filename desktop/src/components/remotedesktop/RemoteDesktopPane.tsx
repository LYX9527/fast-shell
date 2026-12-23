import React, { useEffect, useMemo, useRef, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  AlertCircle,
  ExternalLink,
  Lock,
  LockOpen,
  Monitor,
  ShieldAlert,
} from "lucide-react";
import { Backend, callBackend } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionProfile, RemoteDesktopEventPayload } from "../../types";
import { WorkbenchCheckbox } from "../WorkbenchChrome";
import {
  type CertChallengeInfo,
  dispatchRemoteKeyCombo,
  formatByteRate,
  type LiveStatsDisplay,
  RdpCertificateVerifyCard,
  RdpDesktopToolbar,
  type RemoteKeyComboKind,
} from "./RdpCertAndClipboardViews";
import {
  RdpEmbeddedCanvas,
  type RdpEmbeddedCanvasHandle,
} from "./RdpEmbeddedCanvas";

interface ExtendedRemoteDesktopEvent
  extends Omit<RemoteDesktopEventPayload, "kind"> {
  kind:
    | RemoteDesktopEventPayload["kind"]
    | "frame"
    | "clipboard"
    | "cert_challenge";
  rgbaBase64?: string;
  pngBase64?: string;
  x?: number;
  y?: number;
  fullWidth?: number;
  fullHeight?: number;
  subject?: string;
  issuer?: string;
  validFrom?: string;
  validUntil?: string;
  fingerprintSha256?: string;
  previousFingerprint?: string;
}

export const RemoteDesktopPane: React.FC<{
  profile: ConnectionProfile;
  onStatusMessage: (msg: string) => void;
}> = ({ profile, onStatusMessage }) => {
  const { t } = useI18n();
  const isVnc = profile.kind === "vnc";

  const containerRef = useRef<HTMLDivElement | null>(null);
  const canvasHandleRef = useRef<RdpEmbeddedCanvasHandle | null>(null);
  const activeSessionRef = useRef<number | null>(null);
  const connectingFlagRef = useRef<boolean>(false);
  const prevStatsRef = useRef<{
    ts: number;
    rx: number;
    tx: number;
    frames: number;
  } | null>(null);

  const [sessionId, setSessionId] = useState<number | null>(null);
  const [phase, setPhase] = useState<string>("disconnected");
  const [hasFrame, setHasFrame] = useState(false);
  const [password, setPassword] = useState("");
  const [rememberPwd, setRememberPwd] = useState(true);
  const [hasSavedPwd, setHasSavedPwd] = useState(false);
  const [failure, setFailure] = useState<string | null>(null);
  const [certChallenge, setCertChallenge] = useState<CertChallengeInfo | null>(
    null
  );
  const [liveStats, setLiveStats] = useState<LiveStatsDisplay | null>(null);
  const [isFullscreen, setIsFullscreen] = useState(false);
  const [showClipboardPopover, setShowClipboardPopover] = useState(false);

  useEffect(() => {
    void Backend.getProfileSecret(profile.id, "password")
      .then((s) => setHasSavedPwd(Boolean(s)))
      .catch(() => {});
  }, [profile.id]);

  useEffect(() => {
    const onFsChange = () => {
      setIsFullscreen(Boolean(document.fullscreenElement));
    };
    document.addEventListener("fullscreenchange", onFsChange);
    return () => document.removeEventListener("fullscreenchange", onFsChange);
  }, []);

  useEffect(() => {
    let unlisten: (() => void) | null = null;
    void Backend.onRemoteDesktopEvent((rawEv) => {
      const ev = rawEv as ExtendedRemoteDesktopEvent;
      if (
        activeSessionRef.current !== null &&
        ev.sessionId !== activeSessionRef.current
      ) {
        return;
      }
      if (activeSessionRef.current === null && connectingFlagRef.current) {
        activeSessionRef.current = ev.sessionId;
        setSessionId(ev.sessionId);
      }
      if (ev.sessionId !== activeSessionRef.current) return;

      if (ev.kind === "rect" && ev.rect) {
        setHasFrame(true);
        setPhase("connected");
        canvasHandleRef.current?.paintFrame({
          x: ev.rect.x,
          y: ev.rect.y,
          width: ev.rect.w,
          height: ev.rect.h,
          fullWidth: ev.width || ev.rect.w,
          fullHeight: ev.height || ev.rect.h,
          rgbaBase64: ev.rect.rgbaBase64,
        });
        setLiveStats((prev) => ({
          rxRate: prev?.rxRate || "—",
          txRate: prev?.txRate || "—",
          fps: prev?.fps || 0,
          width: ev.width || ev.rect?.w || prev?.width || 0,
          height: ev.height || ev.rect?.h || prev?.height || 0,
        }));
      } else if (ev.kind === "frame") {
        setHasFrame(true);
        setPhase("connected");
        canvasHandleRef.current?.paintFrame({
          x: ev.x ?? 0,
          y: ev.y ?? 0,
          width: ev.width,
          height: ev.height,
          fullWidth: ev.fullWidth ?? ev.width,
          fullHeight: ev.fullHeight ?? ev.height,
          rgbaBase64: ev.rgbaBase64,
          pngBase64: ev.pngBase64,
        });
      } else if (ev.kind === "connected") {
        setPhase("connected");
        setCertChallenge(null);
        setLiveStats((prev) => ({
          rxRate: prev?.rxRate || "0 B/s",
          txRate: prev?.txRate || "0 B/s",
          fps: prev?.fps || 0,
          width: ev.width || prev?.width || 0,
          height: ev.height || prev?.height || 0,
        }));
      } else if (ev.kind === "phase") {
        const msg = ev.message || "connecting";
        if (msg === "active") {
          setPhase("connected");
          setCertChallenge(null);
        } else {
          setPhase(msg);
        }
      } else if (ev.kind === "certChallenge" || ev.kind === "cert_challenge") {
        const fp = (ev.fingerprintSha256 || ev.fingerprint || "").trim();
        const savedFp =
          ev.previousFingerprint ||
          profile.options?.pinnedFingerprint?.trim() ||
          null;
        setPhase("confirmCertificate");
        setCertChallenge({
          fingerprint: fp,
          previousFingerprint:
            savedFp && savedFp.toLowerCase() !== fp.toLowerCase()
              ? savedFp
              : null,
          subject: ev.subject || `CN=${profile.host}:${profile.port || 3389}`,
          issuer: ev.issuer || t("远程桌面 TLS 自签名 / 终端服务器证书"),
          validFrom: ev.validFrom || t("握手签名已校验"),
          validUntil: ev.validUntil || "TLS 1.2 / 1.3 (CredSSP)",
        });
      } else if (ev.kind === "stats" && ev.stats) {
        const now = performance.now();
        const prev = prevStatsRef.current;
        let rxBps = 0;
        let txBps = 0;
        let fps = 0;
        if (prev && now > prev.ts) {
          const dt = (now - prev.ts) / 1000;
          rxBps = Math.max(0, (ev.stats.receivedBytes - prev.rx) / dt);
          txBps = Math.max(0, (ev.stats.sentBytes - prev.tx) / dt);
          fps = Math.max(
            0,
            Math.round((ev.stats.publishedFrames - prev.frames) / dt)
          );
        }
        prevStatsRef.current = {
          ts: now,
          rx: ev.stats.receivedBytes,
          tx: ev.stats.sentBytes,
          frames: ev.stats.publishedFrames,
        };
        setLiveStats({
          rxRate: formatByteRate(rxBps),
          txRate: formatByteRate(txBps),
          fps,
          width: ev.stats.width || ev.width,
          height: ev.stats.height || ev.height,
        });
      } else if (ev.kind === "clipboard" && ev.message) {
        void writeText(ev.message).catch(() => {});
        onStatusMessage(t("已同步远程桌面剪贴板文本"));
      } else if (ev.kind === "disconnected") {
        activeSessionRef.current = null;
        setSessionId(null);
        setPhase("disconnected");
        setHasFrame(false);
        setCertChallenge(null);
      } else if (ev.kind === "error") {
        activeSessionRef.current = null;
        setSessionId(null);
        setPhase("disconnected");
        setHasFrame(false);
        setCertChallenge(null);
        setFailure(ev.message || t("远程桌面连接失败"));
      }
    }).then((u) => {
      unlisten = u;
    });

    return () => {
      if (unlisten) unlisten();
      if (activeSessionRef.current !== null) {
        const sid = activeSessionRef.current;
        activeSessionRef.current = null;
        if (isVnc) {
          void callBackend("vnc_disconnect", { sessionId: sid }).catch(
            () => {}
          );
        } else {
          void Backend.rdpDisconnect(sid).catch(() => {});
        }
      }
    };
  }, [isVnc, profile.id]);

  const handleConnect = async () => {
    setFailure(null);
    setCertChallenge(null);
    setHasFrame(false);
    setLiveStats(null);
    prevStatsRef.current = null;
    setPhase("connecting");
    connectingFlagRef.current = true;

    try {
      const pwdToUse = password;
      if (pwdToUse && rememberPwd) {
        await Backend.saveProfile(profile, pwdToUse);
        setPassword("");
        setHasSavedPwd(true);
      }
      if (isVnc) {
        const sid = await callBackend<number>("vnc_connect", {
          profileId: profile.id,
        });
        activeSessionRef.current = sid;
        setSessionId(sid);
        setPhase("connected");
      } else {
        const sid = await Backend.rdpConnect(
          profile.id,
          pwdToUse || undefined
        );
        activeSessionRef.current = sid;
        setSessionId(sid);
      }
    } catch (err) {
      activeSessionRef.current = null;
      setSessionId(null);
      setPhase("disconnected");
      setFailure(String(err));
    } finally {
      connectingFlagRef.current = false;
    }
  };

  const handleDisconnect = async () => {
    const sid = activeSessionRef.current ?? sessionId;
    activeSessionRef.current = null;
    setSessionId(null);
    setPhase("disconnected");
    setHasFrame(false);
    setCertChallenge(null);
    setShowClipboardPopover(false);
    if (sid !== null) {
      if (isVnc) {
        await callBackend("vnc_disconnect", { sessionId: sid }).catch(() => {});
      } else {
        await Backend.rdpDisconnect(sid).catch(() => {});
      }
    }
  };

  const handleTrustCertificate = async () => {
    if (!certChallenge || sessionId === null) return;
    try {
      await Backend.rdpConfirmCert(sessionId, certChallenge.fingerprint);
      const updatedProfile: ConnectionProfile = {
        ...profile,
        options: {
          ...profile.options,
          pinnedFingerprint: certChallenge.fingerprint.toLowerCase(),
        },
      };
      await Backend.saveProfile(updatedProfile).catch(() => {});
      setCertChallenge(null);
      setPhase("authenticating");
    } catch (err) {
      setFailure(String(err));
    }
  };

  const handleSendKeyCombo = async (combo: RemoteKeyComboKind) => {
    if (sessionId === null) return;
    await dispatchRemoteKeyCombo(isVnc, sessionId, combo);
    canvasHandleRef.current?.focus();
  };

  const toggleFullscreen = async () => {
    try {
      if (document.fullscreenElement) {
        await document.exitFullscreen();
      } else if (containerRef.current) {
        await containerRef.current.requestFullscreen();
      }
    } catch {
      setIsFullscreen((v) => !v);
    }
  };

  const phaseLabel = useMemo(() => {
    switch (phase) {
      case "connecting":
        return t("正在连接…");
      case "negotiating":
      case "handshaking":
        return t("正在协商 TLS / CredSSP…");
      case "verifying":
        return t("正在校验证书…");
      case "authenticating":
        return t("正在验证凭据…");
      case "confirmCertificate":
        return t("核对远程桌面证书");
      case "connected":
        return t("common.connected");
      default:
        return isVnc ? t("VNC 远程桌面") : t("远程桌面 (RDP)");
    }
  }, [phase, isVnc, t]);

  const isConnectedActive = sessionId !== null && phase === "connected";
  const isConnectingInProgress =
    phase === "connecting" ||
    phase === "negotiating" ||
    phase === "handshaking" ||
    phase === "verifying" ||
    phase === "authenticating";

  const requiresVncTls =
    profile.tlsMode === "verify" || profile.tlsMode === "encryptOnly";

  return (
    <div
      ref={containerRef}
      style={{
        display: "flex",
        flexDirection: "column",
        flex: 1,
        minHeight: 0,
        background: "var(--fs-surface)",
        position: "relative",
      }}
      onClick={() => setShowClipboardPopover(false)}
    >
      <RdpDesktopToolbar
        profile={profile}
        isVnc={isVnc}
        sessionId={sessionId}
        isConnectedActive={isConnectedActive}
        isConnectingInProgress={isConnectingInProgress}
        liveStats={liveStats}
        isFullscreen={isFullscreen}
        showClipboardPopover={showClipboardPopover}
        onToggleClipboardPopover={() => setShowClipboardPopover((v) => !v)}
        onCloseClipboardPopover={() => setShowClipboardPopover(false)}
        onSendKeyCombo={(combo) => void handleSendKeyCombo(combo)}
        onToggleFullscreen={() => void toggleFullscreen()}
        onDisconnect={() => void handleDisconnect()}
        onFailure={setFailure}
        onStatusMessage={onStatusMessage}
      />

      {isVnc && (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 6,
            padding: "5px 12px",
            fontSize: 11,
            color: requiresVncTls ? "var(--fs-muted)" : "var(--fs-warning)",
            borderBottom: "1px solid var(--fs-track)",
          }}
        >
          {requiresVncTls ? <Lock size={12} /> : <LockOpen size={12} />}
          <span>
            {requiresVncTls
              ? isConnectedActive
                ? t("VNC 已使用经验证的 TLS 加密。")
                : t("VNC 要求 TLS 并验证服务器证书。")
              : t("VNC 连接未加密。请仅通过可信网络或加密隧道使用。")}
          </span>
        </div>
      )}

      {isConnectedActive && sessionId !== null ? (
        <RdpEmbeddedCanvas
          ref={canvasHandleRef}
          protocol={isVnc ? "vnc" : "rdp"}
          sessionId={sessionId}
          hasFrame={hasFrame}
          waitingLabel={t("等待远程画面…")}
        />
      ) : (
        <div
          style={{
            flex: 1,
            display: "flex",
            alignItems: "center",
            justifyContent: "center",
            padding: 20,
            overflowY: "auto",
          }}
        >
          <div
            style={{
              maxWidth: certChallenge ? 540 : 450,
              width: "100%",
              display: "flex",
              flexDirection: "column",
              alignItems: "center",
              gap: 13,
              textAlign: "center",
            }}
          >
            {certChallenge ? (
              <ShieldAlert
                size={30}
                color="var(--fs-warning)"
                strokeWidth={1.6}
              />
            ) : (
              <Monitor size={30} color="var(--fs-muted)" strokeWidth={1.6} />
            )}

            <div style={{ fontSize: 15, fontWeight: 600 }}>{phaseLabel}</div>
            <div
              className="fs-mono"
              style={{ fontSize: 12, color: "var(--fs-muted)" }}
            >
              {profile.user ? `${profile.user}@` : ""}
              {profile.host}:{profile.port || (isVnc ? 5900 : 3389)}
            </div>

            {certChallenge ? (
              <RdpCertificateVerifyCard
                certChallenge={certChallenge}
                onDisconnect={() => void handleDisconnect()}
                onTrustAndConnect={() => void handleTrustCertificate()}
              />
            ) : isConnectingInProgress ? (
              <div
                style={{
                  display: "flex",
                  flexDirection: "column",
                  alignItems: "center",
                  gap: 10,
                  width: 240,
                }}
              >
                <div className="fs-activity-line" style={{ width: "100%" }} />
                <button
                  type="button"
                  className="fs-btn"
                  onClick={() => void handleDisconnect()}
                >
                  {t("common.cancel")}
                </button>
              </div>
            ) : (
              <>
                <input
                  type="password"
                  className="fs-input"
                  style={{ maxWidth: 280 }}
                  placeholder={
                    hasSavedPwd
                      ? t("已保存密码，留空沿用")
                      : isVnc
                      ? t("VNC 密码")
                      : t("Windows 密码")
                  }
                  value={password}
                  onChange={(e) => setPassword(e.target.value)}
                  onKeyDown={(e) => {
                    if (e.key === "Enter") void handleConnect();
                  }}
                />

                {(!hasSavedPwd || password.length > 0) && (
                  <WorkbenchCheckbox
                    checked={rememberPwd}
                    onChange={setRememberPwd}
                    label={t("登录成功后在本机加密保存密码")}
                  />
                )}

                {failure && (
                  <div
                    style={{
                      display: "flex",
                      alignItems: "center",
                      gap: 6,
                      fontSize: 11.5,
                      color: "var(--fs-error)",
                      maxWidth: 400,
                    }}
                  >
                    <AlertCircle size={14} style={{ flexShrink: 0 }} />
                    <span>{failure}</span>
                  </div>
                )}

                <div
                  style={{
                    display: "flex",
                    gap: 8,
                    flexWrap: "wrap",
                    justifyContent: "center",
                  }}
                >
                  <button
                    type="button"
                    className="fs-btn fs-btn-primary"
                    disabled={!isVnc && !password && !hasSavedPwd}
                    onClick={() => void handleConnect()}
                  >
                    {failure ? t("重新连接") : t("common.connect")}
                  </button>

                  {!isVnc && (
                    <button
                      type="button"
                      className="fs-btn"
                      onClick={async () => {
                        try {
                          await Backend.rdpOpenSystemClient(profile.id);
                          onStatusMessage(
                            `${t("已启动远程桌面会话")} ${profile.host}`
                          );
                        } catch (err) {
                          setFailure(String(err));
                        }
                      }}
                    >
                      <ExternalLink size={12} /> {t("使用系统 mstsc 打开")}
                    </button>
                  )}
                </div>

                <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                  {hasSavedPwd
                    ? t("可在连接编辑器中复制或移除已保存的密码。")
                    : t("只有成功登录后才会保存。")}
                </div>
              </>
            )}
          </div>
        </div>
      )}
    </div>
  );
};
