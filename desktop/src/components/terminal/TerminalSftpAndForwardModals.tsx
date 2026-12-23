import React from "react";
import {
  File as FileIcon,
  Folder,
  FolderPlus,
  Info,
  Server,
  X,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  ForwardRuleInfo,
  RemoteTextSnapshot,
  SftpDirListing,
  SftpEntry,
  WorkspaceTab,
} from "../../types";
import {
  LineNumberedCodeEditor,
  WorkbenchConfirmAlert,
  WorkbenchDropdown,
  WorkbenchSegmented,
} from "../WorkbenchChrome";
import {
  formatBytes,
  type ForwardTemplateItem,
} from "./TerminalConnectionToolsPanel";

export interface SftpNameEditModalState {
  mode: "mkdir" | "rename";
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
  fwdRemotePort: string;
  onChangeFwdRemotePort: (val: string) => void;
  fwdTemplateName: string;
  onChangeFwdTemplateName: (val: string) => void;
  fwdErr: string | null;
  onSetFwdErr: (err: string | null) => void;
  onSaveForwardTemplate: (tpl: ForwardTemplateItem) => void;
  onSetForwards: (next: ForwardRuleInfo[]) => void;
  remoteDir: SftpDirListing | null;
  localDir: SftpDirListing | null;
  onSetLocalDir: (dir: SftpDirListing | null) => void;
  goToPathModal: string | null;
  onSetGoToPathModal: (val: string | null) => void;
  nameEditModal: SftpNameEditModalState | null;
  onSetNameEditModal: (val: SftpNameEditModalState | null) => void;
  confirmDeleteEntry: SftpEntry | null;
  onSetConfirmDeleteEntry: (entry: SftpEntry | null) => void;
  editingRemoteText: RemoteTextSnapshot | null;
  onSetEditingRemoteText: (snap: RemoteTextSnapshot | null) => void;
  expandedSftp: boolean;
  onSetExpandedSftp: (open: boolean) => void;
  remoteFilter: string;
  onSetRemoteFilter: (val: string) => void;
  onLoadRemotePath: (path: string) => Promise<void>;
  onDownload: (entry: SftpEntry) => Promise<void>;
  onToast: (msg: string) => void;
}

const PANE_BAR_STYLE: React.CSSProperties = {
  height: 32,
  padding: "0 10px",
  display: "flex",
  alignItems: "center",
  gap: 6,
  borderBottom: "1px solid var(--fs-track)",
  background: "var(--fs-toolbar)",
  fontSize: 11,
};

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
    fwdRemotePort,
    onChangeFwdRemotePort,
    fwdTemplateName,
    onChangeFwdTemplateName,
    fwdErr,
    onSetFwdErr,
    onSaveForwardTemplate,
    onSetForwards,
    remoteDir,
    localDir,
    onSetLocalDir,
    goToPathModal,
    onSetGoToPathModal,
    nameEditModal,
    onSetNameEditModal,
    confirmDeleteEntry,
    onSetConfirmDeleteEntry,
    editingRemoteText,
    onSetEditingRemoteText,
    expandedSftp,
    onSetExpandedSftp,
    remoteFilter,
    onSetRemoteFilter,
    onLoadRemotePath,
    onDownload,
    onToast,
  } = props;
  const { t, hostLabel, platform } = useI18n();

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
            style={{ width: 400, padding: 16, display: "flex", flexDirection: "column", gap: 12 }}
            onClick={(e) => e.stopPropagation()}
          >
            <div style={{ fontSize: 15, fontWeight: 600 }}>{t("SSH 端口转发")}</div>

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

            <div style={{ display: "flex", alignItems: "center", gap: 6, fontSize: 12, color: "var(--fs-muted)" }}>
              <Server size={13} color="var(--fs-accent)" />
              <span>{`${t("目标")}：${activeProfile?.name || activeTab?.title || "SSH"}`}</span>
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
              {fwdKind !== "dynamic" && (
                <>
                  <span>{fwdKind === "remote" ? t("远端监听端口") : t("远端端口")}</span>
                  <input
                    autoFocus
                    className="fs-input fs-mono"
                    placeholder={fwdKind === "remote" ? t("留空自动分配") : "1–65535"}
                    value={fwdRemotePort}
                    onChange={(e) => onChangeFwdRemotePort(e.target.value)}
                  />
                </>
              )}

              <span>{fwdKind === "remote" ? t("回环地址族") : t("本机地址")}</span>
              <WorkbenchDropdown
                value={fwdIpv6}
                choices={[
                  { value: "127.0.0.1", label: "127.0.0.1" },
                  { value: "::1", label: "::1" },
                ]}
                onChange={onChangeFwdIpv6}
              />

              <span>{fwdKind === "remote" ? t("本机目标端口") : t("本机端口")}</span>
              <input
                className="fs-input fs-mono"
                placeholder={fwdKind === "remote" ? "1–65535" : t("留空自动分配")}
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

            <div style={{ display: "flex", alignItems: "flex-start", gap: 6, fontSize: 11, color: "var(--fs-muted)", lineHeight: 1.4 }}>
              <Info size={13} style={{ flexShrink: 0, marginTop: 1 }} />
              <span>{forwardSafetyNote}</span>
            </div>

            {fwdErr && <div style={{ fontSize: 11, color: "var(--fs-warning)" }}>{fwdErr}</div>}

            <div style={MODAL_FOOTER_STYLE}>
              <button type="button" className="fs-btn" onClick={onCloseForwardModal}>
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
                    await Backend.startForward(
                      sshSessionId,
                      fwdKind,
                      Number(fwdLocalPort) || 0,
                      fwdIpv6,
                      Number(fwdRemotePort) || 0
                    );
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

      {/* MODAL 2: 1:1 SFTP 前往远端目录 (width: 360px, RemotePanels.swift:126-141) */}
      {goToPathModal !== null && (
        <div className="fs-modal-backdrop" onClick={() => onSetGoToPathModal(null)}>
          <div
            className="fs-modal"
            style={{ width: 360, padding: 16, display: "flex", flexDirection: "column", gap: 10 }}
            onClick={(e) => e.stopPropagation()}
          >
            <div style={{ fontSize: 15, fontWeight: 600 }}>{t("前往远端目录")}</div>
            <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>{t("输入服务器上的绝对路径。")}</div>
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
              <button type="button" className="fs-btn" onClick={() => onSetGoToPathModal(null)}>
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

      {/* MODAL 3: 1:1 SFTP 新建文件夹 / 重命名 (width: 340px, RemotePanels.swift:520-541) */}
      {nameEditModal !== null && remoteDir && (
        <div className="fs-modal-backdrop" onClick={() => onSetNameEditModal(null)}>
          <div
            className="fs-modal"
            style={{ width: 340, padding: 16, display: "flex", flexDirection: "column", gap: 10 }}
            onClick={(e) => e.stopPropagation()}
          >
            <div style={{ fontSize: 15, fontWeight: 600 }}>
              {nameEditModal.mode === "mkdir" ? t("新建文件夹") : t("重命名")}
            </div>
            <input
              autoFocus
              className="fs-input"
              placeholder={nameEditModal.mode === "mkdir" ? t("文件夹名称") : t("新文件名")}
              value={nameEditModal.value}
              onChange={(e) => onSetNameEditModal({ ...nameEditModal, value: e.target.value })}
            />
            <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("只输入名称，不要输入路径。不会覆盖现有条目。")}
            </div>
            <div style={MODAL_FOOTER_STYLE}>
              <button type="button" className="fs-btn" onClick={() => onSetNameEditModal(null)}>
                {t("common.cancel")}
              </button>
              <button
                type="button"
                className="fs-btn fs-btn-primary"
                disabled={
                  !sshSessionId ||
                  !nameEditModal.value.trim() ||
                  nameEditModal.value.includes("/") ||
                  nameEditModal.value.includes("\\") ||
                  (nameEditModal.mode === "rename" &&
                    nameEditModal.entry?.name === nameEditModal.value.trim())
                }
                onClick={async () => {
                  if (!sshSessionId) return;
                  const clean = nameEditModal.value.trim();
                  const dest =
                    remoteDir.canonicalPath === "/"
                      ? `/${clean}`
                      : `${remoteDir.canonicalPath}/${clean}`;
                  if (nameEditModal.mode === "mkdir") {
                    await Backend.sftpMkdir(sshSessionId, dest);
                  } else if (nameEditModal.entry) {
                    await Backend.sftpRename(sshSessionId, nameEditModal.entry.path, dest);
                  }
                  onSetNameEditModal(null);
                  await onLoadRemotePath(remoteDir.canonicalPath);
                }}
              >
                {nameEditModal.mode === "mkdir" ? t("common.create") : t("重命名")}
              </button>
            </div>
          </div>
        </div>
      )}

      {/* SFTP Delete Confirm Alert */}
      {confirmDeleteEntry && sshSessionId && remoteDir && (
        <WorkbenchConfirmAlert
          title={`${t("删除")}「${confirmDeleteEntry.name}」？`}
          message={t("远端文件删除后不会进入回收站，请确认后再执行。")}
          confirmLabel={t("common.delete")}
          danger
          onCancel={() => onSetConfirmDeleteEntry(null)}
          onConfirm={async () => {
            const target = confirmDeleteEntry;
            onSetConfirmDeleteEntry(null);
            await Backend.sftpDelete(sshSessionId, target.path);
            await onLoadRemotePath(remoteDir.canonicalPath);
          }}
        />
      )}

      {/* MODAL 4: 1:1 Remote Text Editor (SFTPTextEditor.swift) */}
      {editingRemoteText && (
        <div className="fs-modal-backdrop" onClick={() => onSetEditingRemoteText(null)}>
          <div className="fs-modal fs-modal-lg" onClick={(e) => e.stopPropagation()}>
            <div className="fs-modal-hdr">
              <div style={{ display: "flex", flexDirection: "column", gap: 2 }}>
                <span>{editingRemoteText.path.split("/").pop() || editingRemoteText.path}</span>
                <span className="fs-mono" style={{ fontSize: 11, fontWeight: 400, color: "var(--fs-muted)" }}>
                  {editingRemoteText.path} · UTF-8
                </span>
              </div>
              <button type="button" className="fs-btn-icon sm" onClick={() => onSetEditingRemoteText(null)}>
                <X size={14} />
              </button>
            </div>
            <div className="fs-modal-body">
              <LineNumberedCodeEditor
                minHeight={360}
                value={editingRemoteText.content}
                onChange={(next) => onSetEditingRemoteText({ ...editingRemoteText, content: next })}
              />
            </div>
            <div className="fs-modal-ftr">
              <span style={{ fontSize: 11, color: "var(--fs-muted)", marginRight: "auto" }}>
                {t("保存前会自动校验远端文件 SHA-256 摘要，防止覆盖他人并发修改。")}
              </span>
              <button type="button" className="fs-btn" onClick={() => onSetEditingRemoteText(null)}>
                {t("common.cancel")}
              </button>
              <button
                type="button"
                className="fs-btn fs-btn-primary"
                disabled={!sshSessionId}
                onClick={async () => {
                  if (!sshSessionId) return;
                  try {
                    const digest = await Backend.sftpSaveText(
                      sshSessionId,
                      editingRemoteText.path,
                      editingRemoteText.digest,
                      editingRemoteText.content
                    );
                    onSetEditingRemoteText({ ...editingRemoteText, digest });
                    onToast(t("远端文件已保存"));
                  } catch (e) {
                    onToast(String(e));
                  }
                }}
              >
                {t("common.save")}
              </button>
            </div>
          </div>
        </div>
      )}

      {/* MODAL 5: 1:1 Expanded Dual-Pane SFTP File Manager (940×580, SFTPFileManager.swift) */}
      {expandedSftp && (
        <div className="fs-modal-backdrop" onClick={() => onSetExpandedSftp(false)}>
          <div className="fs-modal" style={{ width: 940, height: 580 }} onClick={(e) => e.stopPropagation()}>
            <div
              style={{
                height: 44,
                padding: "0 14px",
                display: "flex",
                alignItems: "center",
                gap: 10,
                borderBottom: "1px solid var(--fs-track)",
              }}
            >
              <span style={{ fontSize: 15, fontWeight: 600 }}>
                SFTP · {activeProfile?.name || activeTab?.title || "SSH"}
              </span>
              <div style={{ flex: 1 }} />
              <input
                className="fs-input"
                style={{ width: 190, height: 26 }}
                placeholder={t("筛选远端文件名…")}
                value={remoteFilter}
                onChange={(e) => onSetRemoteFilter(e.target.value)}
              />
              <button type="button" className="fs-btn compact" onClick={() => onSetExpandedSftp(false)}>
                {t("common.close")}
              </button>
            </div>

            <div style={{ flex: 1, minHeight: 0, display: "grid", gridTemplateColumns: "1fr 1fr" }}>
              {/* Local Pane */}
              <div style={{ display: "flex", flexDirection: "column", minHeight: 0, borderRight: "1px solid var(--fs-track)" }}>
                <div style={PANE_BAR_STYLE}>
                  <strong>{hostLabel}</strong>
                  <span
                    className="fs-mono"
                    style={{ color: "var(--fs-muted)", overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}
                  >
                    {localDir?.canonicalPath || ""}
                  </span>
                </div>
                <div style={{ flex: 1, overflowY: "auto", padding: 6, background: "var(--fs-listing)" }}>
                  {localDir?.entries.map((entry) => (
                    <div
                      key={entry.path}
                      className="fs-tree-row"
                      onDoubleClick={async () => {
                        if (entry.kind === "dir") {
                          onSetLocalDir(await Backend.listLocalDir(entry.path));
                        } else if (remoteDir && sshSessionId) {
                          const dest =
                            remoteDir.canonicalPath === "/"
                              ? `/${entry.name}`
                              : `${remoteDir.canonicalPath}/${entry.name}`;
                          await Backend.sftpUpload(sshSessionId, entry.path, dest);
                          await onLoadRemotePath(remoteDir.canonicalPath);
                          onToast(t("文件上传完成"));
                        }
                      }}
                    >
                      {entry.kind === "dir" ? (
                        <Folder size={13} color="var(--fs-accent)" />
                      ) : (
                        <FileIcon size={12} color="var(--fs-muted)" />
                      )}
                      <span style={{ flex: 1 }}>{entry.name}</span>
                      {entry.kind === "file" && entry.size != null && (
                        <span className="fs-mono" style={{ fontSize: 10, color: "var(--fs-muted)" }}>
                          {formatBytes(entry.size)}
                        </span>
                      )}
                    </div>
                  ))}
                </div>
              </div>

              {/* Remote Pane */}
              <div style={{ display: "flex", flexDirection: "column", minHeight: 0 }}>
                <div style={PANE_BAR_STYLE}>
                  <strong>{activeProfile?.name || "SSH"}</strong>
                  <span
                    className="fs-mono"
                    style={{ flex: 1, color: "var(--fs-muted)", overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}
                  >
                    {remoteDir?.canonicalPath || ""}
                  </span>
                  <button
                    type="button"
                    className="fs-btn-icon sm"
                    title={t("新建文件夹")}
                    onClick={() => onSetNameEditModal({ mode: "mkdir", value: "" })}
                  >
                    <FolderPlus size={12} />
                  </button>
                </div>
                <div style={{ flex: 1, overflowY: "auto", padding: 6, background: "var(--fs-listing)" }}>
                  {remoteDir?.entries
                    .filter(
                      (e) =>
                        !remoteFilter.trim() ||
                        e.name.toLowerCase().includes(remoteFilter.trim().toLowerCase())
                    )
                    .map((entry) => (
                      <div
                        key={entry.path}
                        className="fs-tree-row"
                        onDoubleClick={async () => {
                          if (entry.kind === "dir") {
                            await onLoadRemotePath(entry.path);
                          } else if (entry.kind === "file") {
                            await onDownload(entry);
                          }
                        }}
                      >
                        {entry.kind === "dir" ? (
                          <Folder size={13} color="var(--fs-accent)" />
                        ) : (
                          <FileIcon size={12} color="var(--fs-muted)" />
                        )}
                        <span style={{ flex: 1 }}>{entry.name}</span>
                        {entry.size != null && (
                          <span className="fs-mono" style={{ fontSize: 10, color: "var(--fs-muted)" }}>
                            {formatBytes(entry.size)}
                          </span>
                        )}
                      </div>
                    ))}
                </div>
              </div>
            </div>
          </div>
        </div>
      )}
    </>
  );
};
