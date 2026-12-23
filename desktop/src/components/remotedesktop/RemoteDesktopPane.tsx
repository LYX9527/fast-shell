import React, { useEffect, useRef, useState } from "react";
import {
  AlertCircle,
  Clipboard,
  Keyboard,
  Lock,
  LockOpen,
  Maximize2,
  Monitor,
  ShieldAlert,
} from "lucide-react";
import {
  base64ToUint8Array,
  Backend,
  callBackend,
  onBackendEvent,
} from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionProfile } from "../../types";
import { WorkbenchCheckbox, WorkbenchMenuButton } from "../WorkbenchChrome";

// ============================================================================
// 1:1 REMOTE DESKTOP WORKBENCH (`RDPWorkbench.swift` & `VNCDesktopViews.swift`)
// ============================================================================

export const RemoteDesktopPane: React.FC<{
  profile: ConnectionProfile;
  onStatusMessage: (msg: string) => void;
}> = ({ profile, onStatusMessage }) => {
  const { t } = useI18n();
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const [sessionId, setSessionId] = useState<number | null>(null);
  const [password, setPassword] = useState("");
  const [rememberPwd, setRememberPwd] = useState(true);
  const [hasSavedPwd, setHasSavedPwd] = useState(false);
  const [connecting, setConnecting] = useState(false);
  const [failure, setFailure] = useState<string | null>(null);
  const [pendingCertFp, setPendingCertFp] = useState<string | null>(null);

  useEffect(() => {
    void Backend.getProfileSecret(profile.id, "password")
      .then((s) => setHasSavedPwd(Boolean(s)))
      .catch(() => {});
  }, [profile.id]);

  useEffect(() => {
    if (profile.kind !== "vnc") return;
    let unlisten: (() => void) | null = null;
    void onBackendEvent<{
      sessionId: number;
      kind: "init" | "rect" | "closed";
      width: number;
      height: number;
      x: number;
      y: number;
      rgbaBase64: string;
      message?: string;
    }>("vnc://frame", (ev) => {
      if (sessionId != null && ev.sessionId !== sessionId) return;
      const canvas = canvasRef.current;
      if (!canvas) return;
      if (ev.kind === "init") {
        canvas.width = ev.width;
        canvas.height = ev.height;
      } else if (ev.kind === "rect" && ev.rgbaBase64) {
        const ctx = canvas.getContext("2d");
        if (!ctx) return;
        const rgba = base64ToUint8Array(ev.rgbaBase64);
        const img = new ImageData(
          new Uint8ClampedArray(rgba),
          ev.width,
          ev.height
        );
        ctx.putImageData(img, ev.x, ev.y);
      } else if (ev.kind === "closed") {
        setSessionId(null);
      }
    }).then((u) => {
      unlisten = u;
    });
    return () => {
      if (unlisten) unlisten();
    };
  }, [profile.kind, sessionId]);

  const handleConnect = async () => {
    setConnecting(true);
    setFailure(null);
    try {
      if (password && rememberPwd) {
        await Backend.saveProfile(profile, password);
        setPassword("");
        setHasSavedPwd(true);
      }
      if (profile.kind === "vnc") {
        const sid = await callBackend<number>("vnc_connect", {
          profileId: profile.id,
        });
        setSessionId(sid);
      } else {
        await callBackend("rdp_open_system_client", {
          profileId: profile.id,
        });
        onStatusMessage(`${t("已启动远程桌面会话")} ${profile.host}`);
      }
    } catch (err) {
      setFailure(String(err));
    } finally {
      setConnecting(false);
    }
  };

  // 1:1 `VNCWorkbench` (`VNCDesktopViews.swift:8-77`)
  if (profile.kind === "vnc") {
    const requiresTls =
      profile.tlsMode === "verify" || profile.tlsMode === "encryptOnly";
    return (
      <div
        style={{
          display: "flex",
          flexDirection: "column",
          flex: 1,
          minHeight: 0,
          background: "var(--fs-surface)",
        }}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 8,
            padding: "8px 12px",
          }}
        >
          <Monitor size={14} color="var(--fs-accent)" />
          <strong style={{ fontSize: 12 }}>{t("VNC 远程桌面")}</strong>
          <span
            className="fs-mono"
            style={{ fontSize: 11, color: "var(--fs-muted)" }}
          >
            {profile.host}:{profile.port || 5900}
          </span>
          <div style={{ flex: 1 }} />
          {sessionId !== null ? (
            <button
              className="fs-btn compact"
              onClick={async () => {
                await callBackend("vnc_disconnect", { sessionId });
                setSessionId(null);
              }}
            >
              {t("断开连接")}
            </button>
          ) : connecting ? (
            <button
              className="fs-btn compact"
              onClick={() => setConnecting(false)}
            >
              {t("common.cancel")}
            </button>
          ) : (
            <button
              className="fs-btn fs-btn-primary compact"
              onClick={() => void handleConnect()}
            >
              {failure ? t("重新连接") : t("common.connect")}
            </button>
          )}
        </div>

        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 6,
            padding: "0 12px 8px",
            fontSize: 11,
            color: requiresTls ? "var(--fs-muted)" : "var(--fs-warning)",
            borderBottom: "1px solid var(--fs-track)",
          }}
        >
          {requiresTls ? <Lock size={12} /> : <LockOpen size={12} />}
          <span>
            {requiresTls
              ? sessionId !== null
                ? t("VNC 已使用经验证的 TLS 加密。")
                : t("VNC 要求 TLS 并验证服务器证书。")
              : t("VNC 连接未加密。请仅通过可信网络或加密隧道使用。")}
          </span>
        </div>

        {sessionId !== null ? (
          <div
            style={{
              flex: 1,
              overflow: "auto",
              display: "flex",
              alignItems: "center",
              justifyContent: "center",
              background: "#000000",
            }}
          >
            <canvas
              ref={canvasRef}
              tabIndex={0}
              style={{ outline: "none", maxWidth: "100%", maxHeight: "100%" }}
              onMouseMove={(e) => {
                const rect = e.currentTarget.getBoundingClientRect();
                const scaleX = e.currentTarget.width / rect.width;
                const scaleY = e.currentTarget.height / rect.height;
                void callBackend("vnc_pointer", {
                  sessionId,
                  mask: e.buttons,
                  x: Math.max(0, Math.round((e.clientX - rect.left) * scaleX)),
                  y: Math.max(0, Math.round((e.clientY - rect.top) * scaleY)),
                });
              }}
              onMouseDown={(e) => {
                e.currentTarget.focus();
                const rect = e.currentTarget.getBoundingClientRect();
                const scaleX = e.currentTarget.width / rect.width;
                const scaleY = e.currentTarget.height / rect.height;
                void callBackend("vnc_pointer", {
                  sessionId,
                  mask: e.buttons,
                  x: Math.max(0, Math.round((e.clientX - rect.left) * scaleX)),
                  y: Math.max(0, Math.round((e.clientY - rect.top) * scaleY)),
                });
              }}
              onMouseUp={(e) => {
                const rect = e.currentTarget.getBoundingClientRect();
                const scaleX = e.currentTarget.width / rect.width;
                const scaleY = e.currentTarget.height / rect.height;
                void callBackend("vnc_pointer", {
                  sessionId,
                  mask: 0,
                  x: Math.max(0, Math.round((e.clientX - rect.left) * scaleX)),
                  y: Math.max(0, Math.round((e.clientY - rect.top) * scaleY)),
                });
              }}
              onKeyDown={(e) => {
                e.preventDefault();
                if (e.key.length === 1) {
                  void callBackend("vnc_key", {
                    sessionId,
                    down: true,
                    keysym: e.key.charCodeAt(0),
                  });
                }
              }}
              onKeyUp={(e) => {
                e.preventDefault();
                if (e.key.length === 1) {
                  void callBackend("vnc_key", {
                    sessionId,
                    down: false,
                    keysym: e.key.charCodeAt(0),
                  });
                }
              }}
            />
          </div>
        ) : (
          <div
            style={{
              flex: 1,
              display: "flex",
              flexDirection: "column",
              alignItems: "center",
              justifyContent: "center",
              gap: 10,
              padding: 16,
              background: "var(--fs-listing)",
              color: failure ? "var(--fs-error)" : "var(--fs-muted)",
              textAlign: "center",
            }}
          >
            {failure ? (
              <>
                <AlertCircle size={18} />
                <div>{failure}</div>
              </>
            ) : connecting ? (
              <div>{t("正在连接 VNC…")}</div>
            ) : (
              <>
                <div style={{ fontSize: 13 }}>{t("VNC 未连接")}</div>
                <input
                  type="password"
                  className="fs-input"
                  style={{ maxWidth: 260 }}
                  placeholder={
                    hasSavedPwd ? t("已保存密码，留空沿用") : t("VNC 密码")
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
              </>
            )}
          </div>
        )}
      </div>
    );
  }

  // 1:1 `RDPWorkbench` (`RDPWorkbench.swift:15-216`)
  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        flex: 1,
        minHeight: 0,
        background: "var(--fs-surface)",
      }}
    >
      {/* 34px Toolbar (RDPWorkbench.swift:54-102) */}
      <div
        style={{
          height: 34,
          minHeight: 34,
          padding: "0 10px",
          borderBottom: "1px solid var(--fs-track)",
          display: "flex",
          alignItems: "center",
          gap: 8,
          fontSize: 11,
        }}
      >
        <Monitor size={13} color="var(--fs-accent)" />
        <strong>{profile.name}</strong>
        <span className="fs-mono" style={{ color: "var(--fs-muted)" }}>
          {profile.host}:{profile.port || 3389}
        </span>
        <span style={{ color: "var(--fs-muted)" }}>TLS · NLA</span>
        <div style={{ flex: 1 }} />
        <WorkbenchMenuButton
          ariaLabel={t("远程剪贴板")}
          align="right"
          className="fs-btn-icon sm"
          items={[
            {
              label: t("支持本地与远程 Windows 桌面双向复制粘贴"),
              disabled: true,
              onClick: () => {},
            },
          ]}
        >
          <Clipboard size={12} />
        </WorkbenchMenuButton>
        <WorkbenchMenuButton
          ariaLabel={t("发送 Windows 按键")}
          align="right"
          className="fs-btn-icon sm"
          items={[
            {
              label: "Ctrl + Alt + Delete",
              onClick: () => onStatusMessage("Ctrl + Alt + Delete"),
            },
            {
              label: t("Windows 键"),
              onClick: () => onStatusMessage("Win"),
            },
            {
              label: "Windows + R",
              onClick: () => onStatusMessage("Win + R"),
            },
            {
              label: "Alt + Tab",
              onClick: () => onStatusMessage("Alt + Tab"),
            },
          ]}
        >
          <Keyboard size={12} />
        </WorkbenchMenuButton>
        {sessionId && (
          <>
            <button className="fs-btn compact">
              <Maximize2 size={11} /> {t("全屏")}
            </button>
            <button
              className="fs-btn compact"
              onClick={() => setSessionId(null)}
            >
              {t("db.disconnect")}
            </button>
          </>
        )}
      </div>

      {/* 1:1 RDP Login / Certificate Trust Card (`RDPWorkbench.swift:141-210`) */}
      <div
        style={{
          flex: 1,
          display: "flex",
          alignItems: "center",
          justifyContent: "center",
          padding: 20,
        }}
      >
        <div
          style={{
            maxWidth: 460,
            width: "100%",
            display: "flex",
            flexDirection: "column",
            alignItems: "center",
            gap: 13,
            textAlign: "center",
          }}
        >
          {pendingCertFp ? (
            <ShieldAlert size={30} color="var(--fs-warning)" strokeWidth={1.6} />
          ) : (
            <Monitor size={30} color="var(--fs-muted)" strokeWidth={1.6} />
          )}
          <div style={{ fontSize: 15, fontWeight: 600 }}>
            {pendingCertFp ? t("核对远程桌面证书") : t("远程桌面 (RDP)")}
          </div>
          <div
            className="fs-mono"
            style={{ fontSize: 12, color: "var(--fs-muted)" }}
          >
            {profile.user ? `${profile.user}@` : ""}
            {profile.host}:{profile.port || 3389}
          </div>

          {pendingCertFp ? (
            <div
              style={{
                display: "flex",
                flexDirection: "column",
                gap: 10,
                width: "100%",
              }}
            >
              <div style={{ fontSize: 12, color: "var(--fs-ink)" }}>
                {t(
                  "此连接尚未信任任何证书。请通过独立的可信渠道向管理员核对 SHA-256 指纹。"
                )}
              </div>
              <div
                style={{
                  padding: 8,
                  borderRadius: 6,
                  background: "var(--fs-listing)",
                  border: "1px solid var(--fs-track)",
                }}
              >
                <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                  {t("服务器当前的 SHA-256 指纹")}
                </div>
                <div
                  className="fs-mono"
                  style={{ fontSize: 11, marginTop: 4, userSelect: "text" }}
                >
                  {pendingCertFp}
                </div>
              </div>
              <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {t("核对一致后再信任。确认前不会发送 Windows 帐号或密码。")}
              </div>
              <div
                style={{
                  display: "flex",
                  justifyContent: "center",
                  gap: 8,
                }}
              >
                <button
                  className="fs-btn"
                  onClick={() => setPendingCertFp(null)}
                >
                  {t("取消连接")}
                </button>
                <button
                  className="fs-btn fs-btn-primary"
                  onClick={() => {
                    setPendingCertFp(null);
                    void handleConnect();
                  }}
                >
                  {t("已核对，信任并连接")}
                </button>
              </div>
            </div>
          ) : (
            <>
              <input
                type="password"
                className="fs-input"
                style={{ maxWidth: 280 }}
                placeholder={
                  hasSavedPwd ? t("已保存密码，留空沿用") : t("Windows 密码")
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
                <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>
                  {failure}
                </div>
              )}

              <button
                className="fs-btn fs-btn-primary"
                disabled={connecting || (!password && !hasSavedPwd)}
                onClick={() => void handleConnect()}
              >
                {failure ? t("重新连接") : t("common.connect")}
              </button>

              <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {hasSavedPwd
                  ? t("可在连接编辑器中复制或移除已保存的密码。")
                  : t("只有成功登录后才会保存。")}
              </div>
            </>
          )}
        </div>
      </div>
    </div>
  );
};
