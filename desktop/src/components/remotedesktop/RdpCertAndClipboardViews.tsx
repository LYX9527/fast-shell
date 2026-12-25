import React, { useState } from "react";
import { readText } from "@tauri-apps/plugin-clipboard-manager";
import {
  ArrowDown,
  ArrowUp,
  Clipboard,
  ExternalLink,
  Keyboard,
  Maximize2,
  Minimize2,
  Monitor,
} from "lucide-react";
import { Backend, callBackend } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionProfile } from "../../types";
import { WorkbenchMenuButton } from "../WorkbenchChrome";

export interface CertChallengeInfo {
  fingerprint: string;
  previousFingerprint: string | null;
  subject: string;
  issuer: string;
  validFrom: string;
  validUntil: string;
}

export interface LiveStatsDisplay {
  rxRate: string;
  txRate: string;
  fps: number;
  width: number;
  height: number;
}

export type RemoteKeyComboKind = "cad" | "win" | "winR" | "altTab" | "altF4";

export function formatByteRate(bytesPerSec: number): string {
  if (!Number.isFinite(bytesPerSec) || bytesPerSec < 0) return "0 B/s";
  if (bytesPerSec < 1024) return `${Math.round(bytesPerSec)} B/s`;
  if (bytesPerSec >= 1048576) {
    return `${(bytesPerSec / 1048576).toFixed(1)} MiB/s`;
  }
  return `${(bytesPerSec / 1024).toFixed(1)} KiB/s`;
}

export function formatSha256HexBlock(fp: string): string {
  const clean = fp.replace(/[^0-9a-fA-F]/g, "").toUpperCase();
  if (clean.length < 32) return fp;
  const pairs: string[] = [];
  for (let i = 0; i < clean.length; i += 2) {
    pairs.push(clean.slice(i, i + 2));
  }
  if (pairs.length <= 16) return pairs.join(":");
  return `${pairs.slice(0, 16).join(":")}\n${pairs.slice(16).join(":")}`;
}

export async function dispatchRemoteKeyCombo(
  isVnc: boolean,
  sessionId: number,
  combo: RemoteKeyComboKind
): Promise<void> {
  if (!isVnc) {
    if (combo === "altF4") {
      for (const [code, flags] of [
        [0x38, 1],
        [0x3e, 1],
        [0x3e, 0],
        [0x38, 0],
      ] as const) {
        await Backend.rdpInput({
          sessionId,
          kind: 4,
          flags,
          code,
          x: 0,
          y: 0,
          delta: 0,
        }).catch(() => {});
      }
    } else {
      const shortcutId =
        combo === "cad" ? 1 : combo === "win" ? 2 : combo === "winR" ? 3 : 4;
      await Backend.rdpInput({
        sessionId,
        kind: 7,
        flags: 0,
        code: shortcutId,
        x: 0,
        y: 0,
        delta: 0,
      }).catch(() => {});
    }
    return;
  }

  const sendChord = async (keysyms: number[]) => {
    for (const k of keysyms) {
      await callBackend("vnc_key", { sessionId, down: true, keysym: k });
    }
    for (const k of [...keysyms].reverse()) {
      await callBackend("vnc_key", { sessionId, down: false, keysym: k });
    }
  };
  if (combo === "cad") await sendChord([0xffe3, 0xffe9, 0xffff]);
  else if (combo === "win") await sendChord([0xffeb]);
  else if (combo === "winR") await sendChord([0xffeb, 0x72]);
  else if (combo === "altTab") await sendChord([0xffe9, 0xff09]);
  else if (combo === "altF4") await sendChord([0xffe9, 0xffc1]);
}

export const RdpDesktopToolbar: React.FC<{
  profile: ConnectionProfile;
  isVnc: boolean;
  sessionId: number | null;
  isConnectedActive: boolean;
  isConnectingInProgress: boolean;
  liveStats: LiveStatsDisplay | null;
  isFullscreen: boolean;
  fitWindow?: boolean;
  onToggleFitWindow?: () => void;
  onSelectPresetResolution?: (width: number, height: number) => void;
  showClipboardPopover: boolean;
  onToggleClipboardPopover: () => void;
  onCloseClipboardPopover: () => void;
  onSendKeyCombo: (combo: RemoteKeyComboKind) => void;
  onToggleFullscreen: () => void;
  onDisconnect: () => void;
  onFailure: (err: string) => void;
  onStatusMessage: (msg: string) => void;
}> = ({
  profile,
  isVnc,
  sessionId,
  isConnectedActive,
  isConnectingInProgress,
  liveStats,
  isFullscreen,
  fitWindow = true,
  onToggleFitWindow,
  onSelectPresetResolution,
  showClipboardPopover,
  onToggleClipboardPopover,
  onCloseClipboardPopover,
  onSendKeyCombo,
  onToggleFullscreen,
  onDisconnect,
  onFailure,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [clipboardText, setClipboardText] = useState("");

  return (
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
        {profile.host}:{profile.port || (isVnc ? 5900 : 3389)}
      </span>
      {!isVnc && <span style={{ color: "var(--fs-muted)" }}>TLS · NLA</span>}

      {isConnectedActive && liveStats && (
        <div
          className="fs-mono"
          style={{
            display: "inline-flex",
            alignItems: "center",
            gap: 10,
            marginLeft: 6,
            color: "var(--fs-muted)",
          }}
        >
          {!isVnc && (
            <>
              <span
                style={{
                  display: "inline-flex",
                  alignItems: "center",
                  gap: 3,
                }}
                title={t("下载速度")}
              >
                <ArrowDown size={11} color="var(--fs-good)" />
                {liveStats.rxRate}
              </span>
              <span
                style={{
                  display: "inline-flex",
                  alignItems: "center",
                  gap: 3,
                }}
                title={t("上传速度")}
              >
                <ArrowUp size={11} color="var(--fs-accent)" />
                {liveStats.txRate}
              </span>
              <span>{liveStats.fps} FPS</span>
            </>
          )}
          {liveStats.width > 0 && liveStats.height > 0 && (
            <span>
              {liveStats.width}×{liveStats.height}
            </span>
          )}
        </div>
      )}

      <div style={{ flex: 1 }} />

      {!isVnc && onToggleFitWindow && (
        <WorkbenchMenuButton
          ariaLabel={t("rdp.resolutionMenu")}
          align="right"
          className={`fs-btn compact ${fitWindow ? "fs-btn-primary" : ""}`}
          disabled={!isConnectedActive}
          items={[
            {
              label: t("rdp.fitWindow"),
              checked: fitWindow,
              onClick: onToggleFitWindow,
            },
            ...(
              [
                [1920, 1080],
                [1600, 900],
                [1440, 900],
                [1280, 720],
                [2560, 1440],
              ] as const
            ).map(([w, h], idx) => ({
              label: `${w} × ${h}`,
              separatorBefore: idx === 0,
              onClick: () => onSelectPresetResolution?.(w, h),
            })),
          ]}
        >
          <Monitor size={11} />
          <span>{fitWindow ? t("rdp.fitWindow") : t("rdp.resolutionMenu")}</span>
        </WorkbenchMenuButton>
      )}

      <div style={{ position: "relative" }}>
        <button
          type="button"
          className="fs-btn compact"
          disabled={!isConnectedActive}
          onClick={(e) => {
            e.stopPropagation();
            onToggleClipboardPopover();
          }}
        >
          <Clipboard size={11} />{" "}
          {isVnc ? t("vnc.sendClipboard") : t("剪贴板同步")}
        </button>

        {showClipboardPopover && isConnectedActive && sessionId !== null && (
          <div
            onClick={(e) => e.stopPropagation()}
            style={{
              position: "absolute",
              top: 28,
              right: 0,
              width: 300,
              padding: 10,
              borderRadius: 6,
              background: "var(--fs-popup)",
              border: "1px solid var(--fs-popup-border)",
              boxShadow: "0 12px 28px rgba(0,0,0,0.5)",
              zIndex: 120,
              display: "flex",
              flexDirection: "column",
              gap: 7,
            }}
          >
            <div
              style={{
                display: "flex",
                alignItems: "center",
                justifyContent: "space-between",
              }}
            >
              <strong style={{ fontSize: 12 }}>
                {isVnc ? t("vnc.sendClipboard") : t("剪贴板同步")}
              </strong>
              <button
                type="button"
                className="fs-btn compact"
                onClick={async () => {
                  try {
                    const txt = (await readText()) || "";
                    setClipboardText(txt);
                    if (txt) {
                      if (isVnc) {
                        await Backend.vncClipboardSend(sessionId, txt);
                        onStatusMessage(t("vnc.clipboardSentToast"));
                      } else {
                        await Backend.rdpClipboardSend(sessionId, txt, false);
                        onStatusMessage(t("已发送本机剪贴板到远程桌面"));
                      }
                    }
                  } catch (e) {
                    onStatusMessage(String(e));
                  }
                }}
              >
                {t("读取本机剪贴板")}
              </button>
            </div>
            <textarea
              className="fs-textarea fs-mono"
              style={{ height: 70 }}
              placeholder={t("输入要同步到远程 Windows 的文本…")}
              value={clipboardText}
              onChange={(e) => setClipboardText(e.target.value)}
            />
            <div
              style={{
                display: "flex",
                justifyContent: "flex-end",
                gap: 6,
              }}
            >
              {isVnc ? (
                <button
                  type="button"
                  className="fs-btn fs-btn-primary compact"
                  disabled={!clipboardText}
                  onClick={async () => {
                    await Backend.vncClipboardSend(sessionId, clipboardText);
                    onCloseClipboardPopover();
                    onStatusMessage(t("vnc.clipboardSentToast"));
                  }}
                >
                  {t("vnc.sendClipboard")}
                </button>
              ) : (
                <>
                  <button
                    type="button"
                    className="fs-btn compact"
                    disabled={!clipboardText}
                    onClick={async () => {
                      await Backend.rdpClipboardSend(
                        sessionId,
                        clipboardText,
                        false
                      );
                      onCloseClipboardPopover();
                      onStatusMessage(t("已同步剪贴板"));
                    }}
                  >
                    {t("仅同步")}
                  </button>
                  <button
                    type="button"
                    className="fs-btn fs-btn-primary compact"
                    disabled={!clipboardText}
                    onClick={async () => {
                      await Backend.rdpClipboardSend(
                        sessionId,
                        clipboardText,
                        true
                      );
                      onCloseClipboardPopover();
                      onStatusMessage(t("已同步并发送粘贴 (Ctrl+V)"));
                    }}
                  >
                    {t("同步并粘贴")}
                  </button>
                </>
              )}
            </div>
          </div>
        )}
      </div>

      <WorkbenchMenuButton
        ariaLabel={t("发送组合键")}
        align="right"
        className="fs-btn compact"
        disabled={!isConnectedActive}
        items={[
          { label: "Ctrl + Alt + Del", onClick: () => onSendKeyCombo("cad") },
          { label: "Win", onClick: () => onSendKeyCombo("win") },
          { label: "Win + R", onClick: () => onSendKeyCombo("winR") },
          { label: "Alt + Tab", onClick: () => onSendKeyCombo("altTab") },
          {
            label: "Alt + F4",
            separatorBefore: true,
            onClick: () => onSendKeyCombo("altF4"),
          },
        ]}
      >
        <Keyboard size={11} />
        <span>{t("发送组合键")}</span>
      </WorkbenchMenuButton>

      {!isVnc && (
        <button
          type="button"
          className="fs-btn compact"
          title={t("使用系统远程桌面客户端打开")}
          onClick={async () => {
            try {
              await Backend.rdpOpenSystemClient(profile.id);
              onStatusMessage(`${t("已启动远程桌面会话")} ${profile.host}`);
            } catch (err) {
              onFailure(String(err));
            }
          }}
        >
          <ExternalLink size={11} /> {t("使用系统 mstsc 打开")}
        </button>
      )}

      {isConnectedActive && (
        <button
          type="button"
          className="fs-btn compact"
          onClick={onToggleFullscreen}
        >
          {isFullscreen ? <Minimize2 size={11} /> : <Maximize2 size={11} />}
          <span>{isFullscreen ? t("退出全屏") : t("全屏")}</span>
        </button>
      )}

      {sessionId !== null || isConnectingInProgress ? (
        <button type="button" className="fs-btn compact" onClick={onDisconnect}>
          {t("断开")}
        </button>
      ) : null}
    </div>
  );
};

export const RdpCertificateVerifyCard: React.FC<{
  certChallenge: CertChallengeInfo;
  onDisconnect: () => void;
  onTrustAndConnect: () => void;
}> = ({ certChallenge, onDisconnect, onTrustAndConnect }) => {
  const { t } = useI18n();
  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        gap: 10,
        width: "100%",
        textAlign: "left",
      }}
    >
      <div
        style={{
          fontSize: 12,
          color: certChallenge.previousFingerprint
            ? "var(--fs-warning)"
            : "var(--fs-ink)",
          textAlign: "center",
        }}
      >
        {certChallenge.previousFingerprint
          ? t(
              "服务器证书与已保存的证书不同。若未预期换证，请取消，并向管理员核实。"
            )
          : t(
              "此连接尚未信任任何证书。请通过独立的可信渠道向管理员核对 SHA-256 指纹。"
            )}
      </div>

      <div
        style={{
          padding: 10,
          borderRadius: 6,
          background: "var(--fs-listing)",
          border: "1px solid var(--fs-track)",
          display: "grid",
          gridTemplateColumns: "82px 1fr",
          rowGap: 5,
          columnGap: 8,
          fontSize: 11.5,
        }}
      >
        <span style={{ color: "var(--fs-muted)" }}>Subject</span>
        <span className="fs-mono">{certChallenge.subject}</span>
        <span style={{ color: "var(--fs-muted)" }}>Issuer</span>
        <span className="fs-mono">{certChallenge.issuer}</span>
        <span style={{ color: "var(--fs-muted)" }}>{t("有效期 / 协议")}</span>
        <span className="fs-mono">
          {certChallenge.validFrom} — {certChallenge.validUntil}
        </span>
      </div>

      <div
        style={{
          display: "grid",
          gridTemplateColumns: certChallenge.previousFingerprint
            ? "1fr 1fr"
            : "1fr",
          gap: 8,
        }}
      >
        {certChallenge.previousFingerprint && (
          <div
            style={{
              padding: 9,
              borderRadius: 6,
              background: "var(--fs-listing)",
              border: "1px solid var(--fs-track)",
            }}
          >
            <div
              style={{
                fontSize: 11,
                color: "var(--fs-muted)",
                marginBottom: 4,
              }}
            >
              {t("已保存的 SHA-256 指纹")}
            </div>
            <pre
              className="fs-mono"
              style={{
                margin: 0,
                fontSize: 10.5,
                whiteSpace: "pre-wrap",
                wordBreak: "break-all",
                userSelect: "text",
              }}
            >
              {formatSha256HexBlock(certChallenge.previousFingerprint)}
            </pre>
          </div>
        )}

        <div
          style={{
            padding: 9,
            borderRadius: 6,
            background: "var(--fs-listing)",
            border: "1px solid var(--fs-warning)",
          }}
        >
          <div
            style={{
              fontSize: 11,
              color: "var(--fs-warning)",
              fontWeight: 600,
              marginBottom: 4,
            }}
          >
            {t("服务器当前的 SHA-256 指纹")}
          </div>
          <pre
            className="fs-mono"
            style={{
              margin: 0,
              fontSize: 10.5,
              whiteSpace: "pre-wrap",
              wordBreak: "break-all",
              userSelect: "text",
            }}
          >
            {formatSha256HexBlock(certChallenge.fingerprint)}
          </pre>
        </div>
      </div>

      <div
        style={{
          fontSize: 11,
          color: "var(--fs-muted)",
          textAlign: "center",
        }}
      >
        {t("核对一致后再信任。确认前不会发送 Windows 帐号或密码。")}
      </div>

      <div
        style={{
          display: "flex",
          justifyContent: "center",
          gap: 8,
        }}
      >
        <button type="button" className="fs-btn" onClick={onDisconnect}>
          {t("断开")}
        </button>
        <button
          type="button"
          className="fs-btn fs-btn-primary"
          onClick={onTrustAndConnect}
        >
          {t("信任并连接")}
        </button>
      </div>
    </div>
  );
};
