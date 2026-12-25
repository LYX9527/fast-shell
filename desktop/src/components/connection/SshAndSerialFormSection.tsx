import React, { useCallback, useEffect, useState } from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import {
  Cable,
  ChevronDown,
  KeyRound,
  Monitor,
  RadioTower,
  RefreshCw,
  SquareTerminal,
} from "lucide-react";
import { Backend, isTauriRuntime } from "../../api";
import { useI18n } from "../../i18n";
import type { ServerIconPreset } from "../../types";
import { SshKeyVaultModal } from "../terminal/SshKeyVaultModal";
import {
  ServerIconPicker,
  WorkbenchDropdown,
  WorkbenchMenuButton,
} from "../WorkbenchChrome";
import { ConnectionModalFooter } from "./ConnectionModalFooter";
import {
  type ConnectionFormSharedProps,
  renderConnectionFeedback,
  renderSwitchKindButton,
  SERIAL_BAUD_RATES,
} from "./connectionFormTypes";

/* ==========================================================================
   EDITOR 1: 1:1 SSH ProfileEditor (width: 440px)
   WorkbenchConnectionEditors.swift:401-561
   ========================================================================== */
export const SshFormSection: React.FC<ConnectionFormSharedProps> = (shared) => {
  const {
    initial,
    draft,
    setDraft,
    password,
    setPassword,
    passphrase,
    setPassphrase,
    busy,
    feedback,
    groupChoices,
    sshJumpChoices,
    onSwitchKind,
  } = shared;
  const { t, platform } = useI18n();
  const [showKeyVault, setShowKeyVault] = useState(false);
  const switchKindBtn = renderSwitchKindButton(
    initial,
    busy,
    onSwitchKind,
    t("更换连接类型")
  );

  return (
    <div className="fs-modal-backdrop">
      <div
        className="fs-modal"
        style={{
          width: 440,
          padding: 16,
          display: "flex",
          flexDirection: "column",
          gap: 12,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <span style={{ fontSize: 15, fontWeight: 600 }}>
            {initial ? t("wb.editConnection") : t("新建 SSH 连接")}
          </span>
          {switchKindBtn}
        </div>

        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t(
            platform === "macos" ? "wb.saveLocalNoteMac" : "wb.saveLocalNoteWin"
          )}
        </div>

        <div
          style={{
            display: "grid",
            gridTemplateColumns: "74px 1fr",
            alignItems: "center",
            gap: "9px 12px",
            fontSize: 12,
          }}
        >
          <span>{t("名称")}</span>
          <input
            autoFocus
            className="fs-input"
            placeholder={t("例如：开发服务器")}
            value={draft.name}
            onChange={(e) => setDraft({ ...draft, name: e.target.value })}
          />

          <span>{t("分组")}</span>
          <WorkbenchDropdown
            value={draft.groupId || ""}
            choices={groupChoices}
            onChange={(v) => setDraft({ ...draft, groupId: v || null })}
          />

          <span>{t("图标")}</span>
          <ServerIconPicker
            value={(draft.icon as ServerIconPreset) || "server"}
            onChange={(icon) => setDraft({ ...draft, icon })}
          />

          <span>{t("主机")}</span>
          <input
            className="fs-input fs-mono"
            placeholder={t("DNS 名称、IPv4 或 IPv6")}
            value={draft.host}
            onChange={(e) => setDraft({ ...draft, host: e.target.value })}
          />

          <span>{t("端口")}</span>
          <input
            className="fs-input fs-mono"
            placeholder="22"
            value={draft.port || ""}
            onChange={(e) =>
              setDraft({ ...draft, port: Number(e.target.value) || 0 })
            }
          />

          <span>{t("用户名")}</span>
          <input
            className="fs-input fs-mono"
            placeholder={t("SSH 用户名")}
            value={draft.user}
            onChange={(e) => setDraft({ ...draft, user: e.target.value })}
          />

          <span>{t("SSH 跳板")}</span>
          <WorkbenchDropdown
            value={draft.sshTunnelProfileId || ""}
            choices={sshJumpChoices}
            onChange={(v) => setDraft({ ...draft, sshTunnelProfileId: v })}
          />

          <span>{t("认证方式")}</span>
          <WorkbenchDropdown
            value={draft.authMode || "password"}
            choices={[
              { value: "password", label: t("密码") },
              { value: "privateKey", label: t("私钥") },
              { value: "keyboardInteractive", label: t("键盘交互") },
              { value: "agent", label: "SSH Agent" },
            ]}
            onChange={(authMode) => {
              setDraft({ ...draft, authMode });
              setPassword("");
              setPassphrase("");
            }}
          />

          {(draft.authMode || "password") === "password" && (
            <>
              <span>{t("密码")}</span>
              <input
                type="password"
                className="fs-input"
                placeholder={
                  initial ? t("留空则不更改密码") : t("可留空，连接时再输入")
                }
                value={password}
                onChange={(e) => setPassword(e.target.value)}
              />
            </>
          )}

          {draft.authMode === "privateKey" && (
            <>
              <span>{t("私钥文件")}</span>
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 8,
                  minHeight: 28,
                }}
              >
                <button
                  type="button"
                  className="fs-btn compact"
                  onClick={async () => {
                    const p = await openFileDialog({ multiple: false });
                    if (typeof p === "string") {
                      setDraft({ ...draft, filePath: p });
                    }
                  }}
                >
                  {draft.filePath ? t("更换文件…") : t("选择文件…")}
                </button>
                <button
                  type="button"
                  className="fs-btn compact"
                  onClick={() => setShowKeyVault(true)}
                >
                  <KeyRound size={11} />
                  <span>{t("sshVault.openBtn")}</span>
                </button>
                <span
                  style={{
                    fontSize: 12,
                    color: draft.filePath
                      ? "var(--fs-ink)"
                      : "var(--fs-muted)",
                    overflow: "hidden",
                    textOverflow: "ellipsis",
                    whiteSpace: "nowrap",
                  }}
                >
                  {draft.filePath
                    ? draft.filePath.split(/[\\/]/).pop()
                    : initial
                    ? t("未选择替换文件")
                    : t("未选择")}
                </span>
              </div>

              {draft.filePath && (
                <>
                  <span>{t("私钥口令")}</span>
                  <input
                    type="password"
                    className="fs-input"
                    placeholder={t("仅在私钥有口令时填写")}
                    value={passphrase}
                    onChange={(e) => setPassphrase(e.target.value)}
                  />
                </>
              )}
            </>
          )}
        </div>

        {draft.authMode === "privateKey" && (
          <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {t(
              "支持 OpenSSH 格式的 Ed25519、ECDSA 和 RSA 私钥（RSA 仅使用 SHA-2 签名）。"
            )}
          </div>
        )}
        {draft.authMode === "keyboardInteractive" && (
          <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {t(
              "核对主机后按提示输入密码或一次性验证码。不会读取已保存的密码，也不会保存本次回答。"
            )}
          </div>
        )}
        {draft.authMode === "agent" && (
          <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {t(
              "连接时可选择 SSH_AUTH_SOCK 或指定受信任的本机代理（如 1Password）。不会转发 Agent 或导出私钥。"
            )}
          </div>
        )}

        {renderConnectionFeedback(feedback)}

        <ConnectionModalFooter shared={shared} t={t} />
      </div>

      <SshKeyVaultModal
        open={showKeyVault}
        onSelectPrivateKey={(privateKeyPath) =>
          setDraft({ ...draft, filePath: privateKeyPath })
        }
        onClose={() => setShowKeyVault(false)}
        onStatusMessage={(msg) =>
          shared.setFeedback({ ok: true, text: msg })
        }
      />
    </div>
  );
};

/* ==========================================================================
   EDITOR 2: 1:1 ExternalConnectionEditor (Mosh / Telnet / Serial / VNC)
   width: 430px, ExternalConnection.swift:334-511
   ========================================================================== */
export const ExternalConnectionFormSection: React.FC<
  ConnectionFormSharedProps
> = (shared) => {
  const {
    initial,
    draft,
    setDraft,
    setOpt,
    password,
    setPassword,
    busy,
    feedback,
    groupChoices,
    sshJumpChoices,
    sshTunnelChoices,
    onSwitchKind,
  } = shared;
  const { t, platform } = useI18n();
  const [serialPorts, setSerialPorts] = useState<string[]>([]);
  const [loadingPorts, setLoadingPorts] = useState(false);

  const refreshSerialPorts = useCallback(async () => {
    if (!isTauriRuntime()) return;
    setLoadingPorts(true);
    try {
      const list = await Backend.listSerialPorts();
      setSerialPorts(Array.isArray(list) ? list : []);
    } catch {
      setSerialPorts([]);
    } finally {
      setLoadingPorts(false);
    }
  }, []);

  useEffect(() => {
    if (draft.kind === "serial") {
      void refreshSerialPorts();
    }
  }, [draft.kind, refreshSerialPorts]);

  const switchKindBtn = renderSwitchKindButton(
    initial,
    busy,
    onSwitchKind,
    t("更换连接类型")
  );

  const kindTitle =
    draft.kind === "mosh"
      ? "Mosh"
      : draft.kind === "telnet"
      ? "Telnet"
      : draft.kind === "serial"
      ? t("串口")
      : "VNC";
  const kindIcon =
    draft.kind === "mosh" ? (
      <RadioTower size={15} color="var(--fs-accent)" />
    ) : draft.kind === "serial" ? (
      <Cable size={15} color="var(--fs-accent)" />
    ) : draft.kind === "vnc" ? (
      <Monitor size={15} color="var(--fs-accent)" />
    ) : (
      <SquareTerminal size={15} color="var(--fs-accent)" />
    );
  const vncTls = draft.options.vncRequiresTLS !== "false";
  const guidance =
    draft.kind === "telnet"
      ? t("Telnet 不加密。密码不会自动发送；请勿用于传输敏感信息。")
      : draft.kind === "serial"
      ? t(
          platform === "macos"
            ? "直接打开本机 /dev/cu.* 设备。默认使用 8N1、无流控，串口没有连接密码。"
            : "直接打开本机 COM 串口设备。默认使用 8N1、无流控，串口没有连接密码。"
        )
      : draft.kind === "mosh"
      ? t(
          "SSH 跳板仅用于启动 Mosh。UDP 不经过跳板；本机必须能直接访问目标主机上 mosh-server 分配的端口（通常为 60000–61000）。"
        )
      : vncTls
      ? t(
          "服务端需启用 VeNCrypt 证书认证。证书须受系统信任，且与连接的主机名或 IP 匹配。"
        )
      : t("支持标准 VNC 密码认证。VNC 不加密，请使用可信网络或 SSH 隧道。");

  const supportsPwd =
    draft.kind !== "serial" &&
    (draft.kind !== "mosh" || (draft.authMode || "password") === "password");

  return (
    <div className="fs-modal-backdrop">
      <div
        className="fs-modal"
        style={{
          width: 430,
          padding: 16,
          display: "flex",
          flexDirection: "column",
          gap: 12,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          {kindIcon}
          <span style={{ fontSize: 15, fontWeight: 600, flex: 1 }}>
            {initial
              ? `${t("编辑")} ${kindTitle} ${t("连接")}`
              : `${t("新建")} ${kindTitle} ${t("连接")}`}
          </span>
          {switchKindBtn}
        </div>

        <div
          style={{ fontSize: 11, color: "var(--fs-muted)", lineHeight: 1.4 }}
        >
          {guidance}
        </div>

        <div
          style={{
            display: "grid",
            gridTemplateColumns: "74px 1fr",
            alignItems: "center",
            gap: "8px 12px",
            fontSize: 12,
          }}
        >
          <span>{t("名称")}</span>
          <input
            autoFocus
            className="fs-input"
            placeholder={kindTitle}
            value={draft.name}
            onChange={(e) => setDraft({ ...draft, name: e.target.value })}
          />

          <span>{t("分组")}</span>
          <WorkbenchDropdown
            value={draft.groupId || ""}
            choices={groupChoices}
            onChange={(v) => setDraft({ ...draft, groupId: v || null })}
          />

          {draft.kind === "serial" ? (
            <>
              <span>{t("串口设备")}</span>
              <div style={{ display: "flex", alignItems: "center", gap: 4 }}>
                <input
                  className="fs-input fs-mono"
                  style={{ flex: 1 }}
                  placeholder={
                    platform === "macos" ? "/dev/cu.usbserial-…" : "COM3"
                  }
                  value={draft.filePath}
                  onChange={(e) =>
                    setDraft({ ...draft, filePath: e.target.value })
                  }
                />
                <WorkbenchMenuButton
                  ariaLabel={t("serial.selectDetectedPort")}
                  align="right"
                  className="fs-btn compact"
                  style={{ height: 28, padding: "0 7px" }}
                  items={
                    serialPorts.length > 0
                      ? serialPorts.map((portPath) => ({
                          label: portPath,
                          checked: draft.filePath === portPath,
                          onClick: () => {
                            const autoPickEmpty =
                              !initial &&
                              (!draft.name.trim() ||
                                serialPorts.includes(draft.name.trim()));
                            setDraft({
                              ...draft,
                              filePath: portPath,
                              name: autoPickEmpty ? portPath : draft.name,
                            });
                          },
                        }))
                      : [
                          {
                            label: t("serial.noPortsFound"),
                            disabled: true,
                            onClick: () => {},
                          },
                        ]
                  }
                >
                  <ChevronDown size={12} />
                </WorkbenchMenuButton>
                <button
                  type="button"
                  className="fs-btn-icon sm"
                  style={{ width: 28, height: 28 }}
                  title={t("serial.refreshPorts")}
                  disabled={loadingPorts}
                  onClick={() => void refreshSerialPorts()}
                >
                  <RefreshCw size={12} />
                </button>
              </div>

              <span>{t("波特率")}</span>
              <WorkbenchDropdown
                value={draft.options.baud || "115200"}
                choices={SERIAL_BAUD_RATES.map((b) => ({
                  value: String(b),
                  label: String(b),
                }))}
                onChange={(v) => setOpt("baud", v)}
              />

              <span>{t("数据位")}</span>
              <WorkbenchDropdown
                value={draft.options.dataBits || "8"}
                choices={[
                  { value: "8", label: "8" },
                  { value: "7", label: "7" },
                ]}
                onChange={(v) => setOpt("dataBits", v)}
              />

              <span>{t("校验位")}</span>
              <WorkbenchDropdown
                value={draft.options.parity || "none"}
                choices={[
                  { value: "none", label: t("无") },
                  { value: "even", label: t("偶校验") },
                  { value: "odd", label: t("奇校验") },
                ]}
                onChange={(v) => setOpt("parity", v)}
              />

              <span>{t("停止位")}</span>
              <WorkbenchDropdown
                value={draft.options.stopBits || "1"}
                choices={[
                  { value: "1", label: "1" },
                  { value: "2", label: "2" },
                ]}
                onChange={(v) => setOpt("stopBits", v)}
              />

              <span>{t("流量控制")}</span>
              <WorkbenchDropdown
                value={draft.options.flowControl || "none"}
                choices={[
                  { value: "none", label: t("无") },
                  { value: "rtscts", label: "RTS/CTS" },
                  { value: "xonxoff", label: "XON/XOFF" },
                ]}
                onChange={(v) => setOpt("flowControl", v)}
              />
            </>
          ) : (
            <>
              {(draft.kind === "vnc" || draft.kind === "telnet") && (
                <>
                  <span>{t("conn.sshTunnelLabel")}</span>
                  <WorkbenchDropdown
                    value={draft.sshTunnelProfileId || ""}
                    choices={sshTunnelChoices}
                    onChange={(v) =>
                      setDraft({ ...draft, sshTunnelProfileId: v })
                    }
                  />
                </>
              )}

              <span>{t("主机")}</span>
              <input
                className="fs-input fs-mono"
                placeholder="host.example"
                value={draft.host}
                onChange={(e) => setDraft({ ...draft, host: e.target.value })}
              />

              <span>{t("端口")}</span>
              <input
                className="fs-input fs-mono"
                value={draft.port || ""}
                onChange={(e) =>
                  setDraft({ ...draft, port: Number(e.target.value) || 0 })
                }
              />

              {draft.kind === "vnc" ? (
                <>
                  <span>{t("连接安全")}</span>
                  <WorkbenchDropdown
                    value={vncTls ? "true" : "false"}
                    choices={[
                      { value: "true", label: t("要求 TLS（验证证书）") },
                      { value: "false", label: t("未加密（兼容旧服务器）") },
                    ]}
                    onChange={(v) => setOpt("vncRequiresTLS", v)}
                  />
                </>
              ) : (
                <>
                  <span>{t("用户名")}</span>
                  <input
                    className="fs-input fs-mono"
                    value={draft.user}
                    onChange={(e) =>
                      setDraft({ ...draft, user: e.target.value })
                    }
                  />
                </>
              )}

              {draft.kind === "mosh" && (
                <>
                  <span>{t("认证方式")}</span>
                  <WorkbenchDropdown
                    value={draft.authMode || "password"}
                    choices={[
                      { value: "password", label: t("密码") },
                      { value: "agent", label: "SSH Agent" },
                      { value: "keyboardInteractive", label: t("键盘交互") },
                    ]}
                    onChange={(authMode) => setDraft({ ...draft, authMode })}
                  />

                  <span>{t("SSH 跳板")}</span>
                  <WorkbenchDropdown
                    value={draft.sshTunnelProfileId || ""}
                    choices={sshJumpChoices}
                    onChange={(v) =>
                      setDraft({ ...draft, sshTunnelProfileId: v })
                    }
                  />
                </>
              )}

              {supportsPwd && (
                <>
                  <span>{t("密码")}</span>
                  <input
                    type="password"
                    className="fs-input"
                    placeholder={t("留空则不更改密码")}
                    value={password}
                    onChange={(e) => setPassword(e.target.value)}
                  />
                </>
              )}
            </>
          )}
        </div>

        {renderConnectionFeedback(feedback)}

        <ConnectionModalFooter shared={shared} t={t} />
      </div>
    </div>
  );
};
