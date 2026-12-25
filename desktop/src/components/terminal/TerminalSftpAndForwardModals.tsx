import React, { useEffect, useState } from "react";
import { Info, Server } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  ForwardRuleInfo,
  SftpDirListing,
  SftpEntry,
  SshAutoForwardRule,
  WorkspaceTab,
} from "../../types";
import {
  WorkbenchCheckbox,
  WorkbenchConfirmAlert,
  WorkbenchDropdown,
  WorkbenchSegmented,
} from "../WorkbenchChrome";
import type { ForwardTemplateItem } from "./TerminalConnectionToolsPanel";
import { joinLocalPath, joinRemotePath } from "./sftpTransferQueue";

export interface SftpNameEditModalState {
  mode: "mkdir" | "localMkdir" | "rename";
  entry?: SftpEntry;
  value: string;
}

export interface TerminalSftpAndForwardModalsProps {
  sshSessionId?: number;
  activeTab?: WorkspaceTab;
  activeProfile?: ConnectionProfile;
  showForwardModal: boolean;
  onCloseForwardModal: () => void;
  fwdKind: "local" | "remote" | "dynamic";
  onChangeFwdKind: (kind: "local" | "remote" | "dynamic") => void;
  fwdIpv6: "127.0.0.1" | "::1";
  onChangeFwdIpv6: (addr: "127.0.0.1" | "::1") => void;
  fwdLocalPort: string;
  onChangeFwdLocalPort: (val: string) => void;
  fwdTargetHost: string;
  onChangeFwdTargetHost: (val: string) => void;
  fwdRemotePort: string;
  onChangeFwdRemotePort: (val: string) => void;
  fwdTemplateName: string;
  onChangeFwdTemplateName: (val: string) => void;
  fwdErr: string | null;
  onSetFwdErr: (err: string | null) => void;
  onSaveForwardTemplate: (tpl: ForwardTemplateItem) => void;
  onRecordRemoteForwardLocalPort: (forwardId: number, localPort: number) => void;
  onSetForwards: (next: ForwardRuleInfo[]) => void;
  remoteDir: SftpDirListing | null;
  localDir: SftpDirListing | null;
  onSetLocalDir: (dir: SftpDirListing | null) => void;
  goToPathModal: string | null;
  onSetGoToPathModal: (val: string | null) => void;
  nameEditModal: SftpNameEditModalState | null;
  onSetNameEditModal: (val: SftpNameEditModalState | null) => void;
  confirmDeleteEntries: SftpEntry[] | null;
  onSetConfirmDeleteEntries: (entries: SftpEntry[] | null) => void;
  onLoadRemotePath: (path: string) => Promise<void>;
  onToast: (msg: string) => void;
}

const MODAL_FOOTER_STYLE: React.CSSProperties = {
  display: "flex",
  justifyContent: "flex-end",
  gap: 8,
  paddingTop: 2,
};

export const TerminalSftpAndForwardModals: React.FC<
  TerminalSftpAndForwardModalsProps
> = (props) => {
  const {
    sshSessionId,
    activeTab,
    activeProfile,
    showForwardModal,
    onCloseForwardModal,
    fwdKind,
    onChangeFwdKind,
    fwdIpv6,
    onChangeFwdIpv6,
    fwdLocalPort,
    onChangeFwdLocalPort,
    fwdTargetHost,
    onChangeFwdTargetHost,
    fwdRemotePort,
    onChangeFwdRemotePort,
    fwdTemplateName,
    onChangeFwdTemplateName,
    fwdErr,
    onSetFwdErr,
    onSaveForwardTemplate,
    onRecordRemoteForwardLocalPort,
    onSetForwards,
    remoteDir,
    localDir,
    onSetLocalDir,
    goToPathModal,
    onSetGoToPathModal,
    nameEditModal,
    onSetNameEditModal,
    confirmDeleteEntries,
    onSetConfirmDeleteEntries,
    onLoadRemotePath,
    onToast,
  } = props;
  const { t, platform } = useI18n();
  const [autoStartOnConnect, setAutoStartOnConnect] = useState(false);

  useEffect(() => {
    if (showForwardModal) {
      setAutoStartOnConnect(false);
    }
  }, [showForwardModal]);

  const forwardSafetyNote =
    fwdKind === "local"
      ? t(
          platform === "macos"
            ? "端口只在本机回环监听。同一台 Mac 上的其他进程也能访问，远端服务仍需鉴权。"
            : "端口只在本机回环监听。同一台电脑上的其他进程也能访问，远端服务仍需鉴权。"
        )
      : fwdKind === "remote"
      ? t(
          "只请求在远端回环监听，但 SSH 服务器可以扩大监听范围。请仅在受信任的服务器上转发有鉴权的本机服务。"
        )
      : t(
          "无鉴权的 SOCKS5 仅在本机回环监听。其他本机进程可通过 SSH 服务器访问目标；仅支持 TCP。"
        );

  return (
    <>
      {/* MODAL 1: 1:1 ForwardEditor (width: 400px, ForwardingPanel.swift:229-315) */}
      {showForwardModal && (
        <div className="fs-modal-backdrop" onClick={onCloseForwardModal}>
          <div
            className="fs-modal"
            style={{
              width: 400,
              padding: 16,
              display: "flex",
              flexDirection: "column",
              gap: 12,
            }}
            onClick={(e) => e.stopPropagation()}
          >
            <div style={{ fontSize: 15, fontWeight: 600 }}>
              {t("SSH 端口转发")}
            </div>

            <WorkbenchSegmented
              value={fwdKind}
              options={[
                { value: "local", label: t("本地 (-L)") },
                { value: "remote", label: t("远端 (-R)") },
                { value: "dynamic", label: t("动态 (-D)") },
              ]}
              onChange={onChangeFwdKind}
              style={{ width: "100%" }}
            />

            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 6,
                fontSize: 12,
                color: "var(--fs-muted)",
              }}
            >
              <Server size={13} color="var(--fs-accent)" />
              <span>{`${t("目标")}：${
                activeProfile?.name || activeTab?.title || "SSH"
              }`}</span>
            </div>

            <div
              style={{
                display: "grid",
                gridTemplateColumns: "92px 1fr",
                alignItems: "center",
                gap: "8px 10px",
                fontSize: 12,
              }}
            >
              {fwdKind === "local" && (
                <>
                  <span>{t("目标主机")}</span>
                  <input
                    className="fs-input fs-mono"
                    placeholder={t("fwd.targetHostPlaceholder")}
                    value={fwdTargetHost}
                    onChange={(e) => onChangeFwdTargetHost(e.target.value)}
                  />
                </>
              )}

              {fwdKind !== "dynamic" && (
                <>
                  <span>
                    {fwdKind === "remote" ? t("远端监听端口") : t("远端端口")}
                  </span>
                  <input
                    autoFocus
                    className="fs-input fs-mono"
                    placeholder={
                      fwdKind === "remote" ? t("留空自动分配") : "1–65535"
                    }
                    value={fwdRemotePort}
                    onChange={(e) => onChangeFwdRemotePort(e.target.value)}
                  />
                </>
              )}

              <span>
                {fwdKind === "remote" ? t("回环地址族") : t("本机地址")}
              </span>
              <WorkbenchDropdown
                value={fwdIpv6}
                choices={[
                  { value: "127.0.0.1", label: "127.0.0.1" },
                  { value: "::1", label: "::1" },
                ]}
                onChange={onChangeFwdIpv6}
              />

              <span>
                {fwdKind === "remote" ? t("本机目标端口") : t("本机端口")}
              </span>
              <input
                className="fs-input fs-mono"
                placeholder={
                  fwdKind === "remote" ? "1–65535" : t("留空自动分配")
                }
                value={fwdLocalPort}
                onChange={(e) => onChangeFwdLocalPort(e.target.value)}
              />

              {fwdKind === "local" && (
                <>
                  <span>{t("模板名称")}</span>
                  <input
                    className="fs-input"
                    placeholder={t("可选，仅保存模板时需要")}
                    value={fwdTemplateName}
                    onChange={(e) => onChangeFwdTemplateName(e.target.value)}
                  />
                </>
              )}
            </div>

            {activeProfile && (
              <WorkbenchCheckbox
                checked={autoStartOnConnect}
                onChange={setAutoStartOnConnect}
                label={t("fwd.autoStartOnConnect")}
              />
            )}

            <div
              style={{
                display: "flex",
                alignItems: "flex-start",
                gap: 6,
                fontSize: 11,
                color: "var(--fs-muted)",
                lineHeight: 1.4,
              }}
            >
              <Info size={13} style={{ flexShrink: 0, marginTop: 1 }} />
              <span>{forwardSafetyNote}</span>
            </div>

            {fwdErr && (
              <div style={{ fontSize: 11, color: "var(--fs-warning)" }}>
                {fwdErr}
              </div>
            )}

            <div style={MODAL_FOOTER_STYLE}>
              <button
                type="button"
                className="fs-btn"
                onClick={onCloseForwardModal}
              >
                {t("common.cancel")}
              </button>
              {fwdKind === "local" && (
                <button
                  type="button"
                  className="fs-btn"
                  disabled={!fwdTemplateName.trim() || !fwdRemotePort.trim()}
                  onClick={() => {
                    onSaveForwardTemplate({
                      id: `ft-${Date.now()}`,
                      name: fwdTemplateName.trim(),
                      ipv6: fwdIpv6 === "::1",
                      localPort: fwdLocalPort,
                      targetHost: fwdTargetHost.trim() || "127.0.0.1",
                      remotePort: fwdRemotePort,
                    });
                    onCloseForwardModal();
                  }}
                >
                  {t("保存模板")}
                </button>
              )}
              <button
                type="button"
                className="fs-btn fs-btn-primary"
                disabled={
                  !sshSessionId ||
                  (fwdKind === "local" && !fwdRemotePort.trim()) ||
                  (fwdKind === "remote" && !fwdLocalPort.trim())
                }
                onClick={async () => {
                  if (!sshSessionId) return;
                  try {
                    const localPortNum = Number(fwdLocalPort) || 0;
                    const remotePortNum = Number(fwdRemotePort) || 0;
                    const effectiveTargetHost =
                      fwdKind === "local"
                        ? fwdTargetHost.trim() ||
                          (fwdIpv6 === "::1" ? "::1" : "127.0.0.1")
                        : fwdIpv6;
                    const created = await Backend.startForward(
                      sshSessionId,
                      fwdKind,
                      localPortNum,
                      effectiveTargetHost,
                      remotePortNum,
                      fwdIpv6 === "::1"
                    );
                    if (fwdKind === "remote" && localPortNum > 0) {
                      onRecordRemoteForwardLocalPort(created.id, localPortNum);
                    }
                    if (autoStartOnConnect && activeProfile) {
                      let existingRules: SshAutoForwardRule[] = [];
                      try {
                        existingRules = JSON.parse(
                          activeProfile.options?.autoForwardsJson || "[]"
                        ) as SshAutoForwardRule[];
                        if (!Array.isArray(existingRules)) existingRules = [];
                      } catch {
                        existingRules = [];
                      }
                      const newRule: SshAutoForwardRule = {
                        id: `af-${Date.now()}`,
                        name: fwdTemplateName.trim() || undefined,
                        kind: fwdKind,
                        ipv6: fwdIpv6 === "::1",
                        localPort: localPortNum,
                        targetHost: effectiveTargetHost,
                        remotePort: remotePortNum,
                        autoStart: true,
                      };
                      const nextProfile: ConnectionProfile = {
                        ...activeProfile,
                        options: {
                          ...(activeProfile.options || {}),
                          autoForwardsJson: JSON.stringify([
                            ...existingRules,
                            newRule,
                          ]),
                        },
                      };
                      await Backend.saveProfile(nextProfile);
                      window.dispatchEvent(
                        new CustomEvent("fastshell:profiles-mutated")
                      );
                    }
                    onSetForwards(await Backend.listForwards(sshSessionId));
                    onCloseForwardModal();
                  } catch (e) {
                    onSetFwdErr(String(e));
                  }
                }}
              >
                {t("启动转发")}
              </button>
            </div>
          </div>
        </div>
      )}

      {/* MODAL 2: 1:1 SFTP 前往远端目录 (width: 360px) */}
      {goToPathModal !== null && (
        <div
          className="fs-modal-backdrop"
          style={{ zIndex: 310 }}
          onClick={() => onSetGoToPathModal(null)}
        >
          <div
            className="fs-modal"
            style={{
              width: 360,
              padding: 16,
              display: "flex",
              flexDirection: "column",
              gap: 10,
            }}
            onClick={(e) => e.stopPropagation()}
          >
            <div style={{ fontSize: 15, fontWeight: 600 }}>
              {t("前往远端目录")}
            </div>
            <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("输入服务器上的绝对路径。")}
            </div>
            <input
              autoFocus
              className="fs-input fs-mono"
              placeholder="/path/to/folder"
              value={goToPathModal}
              onChange={(e) => onSetGoToPathModal(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === "Enter" && goToPathModal.startsWith("/")) {
                  const target = goToPathModal;
                  onSetGoToPathModal(null);
                  void onLoadRemotePath(target);
                }
              }}
            />
            <div style={MODAL_FOOTER_STYLE}>
              <button
                type="button"
                className="fs-btn"
                onClick={() => onSetGoToPathModal(null)}
              >
                {t("common.cancel")}
              </button>
              <button
                type="button"
                className="fs-btn fs-btn-primary"
                disabled={!goToPathModal.startsWith("/")}
                onClick={() => {
                  const target = goToPathModal;
                  onSetGoToPathModal(null);
                  void onLoadRemotePath(target);
                }}
              >
                {t("前往")}
              </button>
            </div>
          </div>
        </div>
      )}

      {/* MODAL 3: 1:1 SFTP 新建文件夹 (远端 / 本机) / 重命名 (width: 340px) */}
      {nameEditModal !== null && (
        <div
          className="fs-modal-backdrop"
          style={{ zIndex: 310 }}
          onClick={() => onSetNameEditModal(null)}
        >
          <div
            className="fs-modal"
            style={{
              width: 340,
              padding: 16,
              display: "flex",
              flexDirection: "column",
              gap: 10,
            }}
            onClick={(e) => e.stopPropagation()}
          >
            <div style={{ fontSize: 15, fontWeight: 600 }}>
              {nameEditModal.mode === "rename"
                ? t("重命名")
                : t("新建文件夹")}
            </div>
            <input
              autoFocus
              className="fs-input"
              placeholder={
                nameEditModal.mode === "rename"
                  ? t("新文件名")
                  : t("文件夹名称")
              }
              value={nameEditModal.value}
              onChange={(e) =>
                onSetNameEditModal({ ...nameEditModal, value: e.target.value })
              }
            />
            <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("只输入名称，不要输入路径。不会覆盖现有条目。")}
            </div>
            <div style={MODAL_FOOTER_STYLE}>
              <button
                type="button"
                className="fs-btn"
                onClick={() => onSetNameEditModal(null)}
              >
                {t("common.cancel")}
              </button>
              <button
                type="button"
                className="fs-btn fs-btn-primary"
                disabled={
                  !nameEditModal.value.trim() ||
                  nameEditModal.value.includes("/") ||
                  nameEditModal.value.includes("\\") ||
                  (nameEditModal.mode !== "localMkdir" &&
                    (!sshSessionId || !remoteDir)) ||
                  (nameEditModal.mode === "localMkdir" && !localDir) ||
                  (nameEditModal.mode === "rename" &&
                    nameEditModal.entry?.name === nameEditModal.value.trim())
                }
                onClick={async () => {
                  const clean = nameEditModal.value.trim();
                  try {
                    if (nameEditModal.mode === "localMkdir") {
                      if (!localDir) return;
                      const fullLocal = joinLocalPath(
                        localDir.canonicalPath,
                        clean
                      );
                      const argv =
                        platform === "windows"
                          ? ["cmd", "/d", "/s", "/c", "mkdir", fullLocal]
                          : ["mkdir", fullLocal];
                      const res = await Backend.localAgentExec(argv);
                      if (res.exitCode !== 0) {
                        throw new Error(res.stderr || "mkdir failed");
                      }
                      onSetNameEditModal(null);
                      onSetLocalDir(
                        await Backend.listLocalDir(localDir.canonicalPath)
                      );
                    } else if (sshSessionId && remoteDir) {
                      const dest = joinRemotePath(
                        remoteDir.canonicalPath,
                        clean
                      );
                      if (nameEditModal.mode === "mkdir") {
                        await Backend.sftpMkdir(sshSessionId, dest);
                      } else if (nameEditModal.entry) {
                        await Backend.sftpRename(
                          sshSessionId,
                          nameEditModal.entry.path,
                          dest
                        );
                      }
                      onSetNameEditModal(null);
                      await onLoadRemotePath(remoteDir.canonicalPath);
                    }
                  } catch (err) {
                    onToast(String(err));
                  }
                }}
              >
                {nameEditModal.mode === "rename"
                  ? t("重命名")
                  : t("common.create")}
              </button>
            </div>
          </div>
        </div>
      )}

      {/* SFTP Single / Batch Delete Confirm Alert */}
      {confirmDeleteEntries &&
        confirmDeleteEntries.length > 0 &&
        sshSessionId &&
        remoteDir && (
          <WorkbenchConfirmAlert
            title={
              confirmDeleteEntries.length === 1
                ? `${t("删除")}「${confirmDeleteEntries[0].name}」？`
                : `${t("删除所选")} ${confirmDeleteEntries.length} ${t("项")}？`
            }
            message={t("远端文件删除后不会进入回收站，请确认后再执行。")}
            confirmLabel={t("common.delete")}
            danger
            onCancel={() => onSetConfirmDeleteEntries(null)}
            onConfirm={async () => {
              const targets = confirmDeleteEntries;
              onSetConfirmDeleteEntries(null);
              try {
                for (const item of targets) {
                  await Backend.sftpDelete(sshSessionId, item.path);
                }
                await onLoadRemotePath(remoteDir.canonicalPath);
              } catch (err) {
                onToast(String(err));
              }
            }}
          />
        )}
    </>
  );
};
