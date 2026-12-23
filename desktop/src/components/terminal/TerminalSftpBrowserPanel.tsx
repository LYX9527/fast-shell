import React from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  ArrowDownToLine,
  ArrowUp,
  ArrowUpToLine,
  ChevronRight,
  Edit3,
  File as FileIcon,
  Folder,
  FolderInput,
  FolderPlus,
  Home,
  Link2,
  Maximize2,
  RefreshCw,
  Trash2,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  RemoteTextSnapshot,
  SftpDirListing,
  SftpEntry,
} from "../../types";
import { formatBytes, parentOfPath } from "./TerminalConnectionToolsPanel";

export interface SftpContextMenuState {
  x: number;
  y: number;
  entry: SftpEntry;
}

export interface TerminalSftpBrowserPanelProps {
  isConnectedSsh: boolean;
  sshSessionId?: number;
  activeProfile?: ConnectionProfile;
  remoteDir: SftpDirListing | null;
  sftpLoading: boolean;
  selectedEntry: SftpEntry | null;
  sftpCtxMenu: SftpContextMenuState | null;
  onSelectEntry: (entry: SftpEntry | null) => void;
  onSetSftpCtxMenu: (menu: SftpContextMenuState | null) => void;
  onLoadRemotePath: (path: string) => Promise<void>;
  onOpenGoToPath: (initialPath: string) => void;
  onOpenMkdir: () => void;
  onOpenRename: (entry: SftpEntry) => void;
  onConfirmDelete: (entry: SftpEntry) => void;
  onUpload: () => Promise<void>;
  onDownload: (entry: SftpEntry) => Promise<void>;
  onOpenRemoteText: (snap: RemoteTextSnapshot) => void;
  onOpenExpandedSftp: () => void;
  onToast: (msg: string) => void;
}

export const TerminalSftpBrowserPanel: React.FC<
  TerminalSftpBrowserPanelProps
> = ({
  isConnectedSsh,
  sshSessionId,
  activeProfile,
  remoteDir,
  sftpLoading,
  selectedEntry,
  sftpCtxMenu,
  onSelectEntry,
  onSetSftpCtxMenu,
  onLoadRemotePath,
  onOpenGoToPath,
  onOpenMkdir,
  onOpenRename,
  onConfirmDelete,
  onUpload,
  onDownload,
  onOpenRemoteText,
  onOpenExpandedSftp,
  onToast,
}) => {
  const { t } = useI18n();

  return (
    <>
      <div
        style={{
          display: "flex",
          flexDirection: "column",
          flex: 1,
          minHeight: 165,
          overflow: "hidden",
        }}
      >
        <div className="fs-inspector-hdr">
          <span>SFTP</span>
          {isConnectedSsh && activeProfile && (
            <span
              style={{
                fontSize: 10,
                fontWeight: 400,
                color: "var(--fs-muted)",
                overflow: "hidden",
                textOverflow: "ellipsis",
                whiteSpace: "nowrap",
              }}
            >
              {activeProfile.name}
            </span>
          )}
          <div style={{ flex: 1 }} />
          {isConnectedSsh && (
            <>
              <button
                type="button"
                className="fs-btn-icon sm"
                title={t("前往远端目录")}
                onClick={() => onOpenGoToPath(remoteDir?.canonicalPath || "/")}
              >
                <FolderInput size={12} />
              </button>
              <button
                type="button"
                className="fs-btn-icon sm"
                title={t("新建文件夹")}
                onClick={onOpenMkdir}
              >
                <FolderPlus size={12} />
              </button>
              <button
                type="button"
                className="fs-btn-icon sm"
                title={t("上传文件")}
                onClick={() => void onUpload()}
              >
                <ArrowUpToLine size={12} />
              </button>
              <button
                type="button"
                className="fs-btn-icon sm"
                title={t("下载所选文件")}
                disabled={!selectedEntry || selectedEntry.kind !== "file"}
                onClick={() => {
                  if (selectedEntry) void onDownload(selectedEntry);
                }}
              >
                <ArrowDownToLine size={12} />
              </button>
              <button
                type="button"
                className="fs-btn-icon sm"
                title={t("打开放大版 SFTP 文件管理器")}
                onClick={onOpenExpandedSftp}
              >
                <Maximize2 size={11} />
              </button>
            </>
          )}
        </div>

        {!isConnectedSsh ? (
          <div style={{ padding: 10, fontSize: 11, color: "var(--fs-muted)" }}>
            {t("连接 SSH 后可浏览远端文件。")}
          </div>
        ) : (
          <>
            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 2,
                height: 30,
                padding: "0 6px",
                borderBottom: "1px solid var(--fs-track)",
              }}
            >
              <button
                type="button"
                className="fs-btn-icon sm"
                title={t("上一级目录")}
                disabled={!remoteDir || parentOfPath(remoteDir.canonicalPath) == null}
                onClick={() => {
                  const p = remoteDir && parentOfPath(remoteDir.canonicalPath);
                  if (p) void onLoadRemotePath(p);
                }}
              >
                <ArrowUp size={12} />
              </button>
              <button
                type="button"
                className="fs-btn-icon sm"
                title={t("返回远端起始目录")}
                onClick={() => void onLoadRemotePath("")}
              >
                <Home size={12} />
              </button>
              <button
                type="button"
                className="fs-btn-icon sm"
                title={t("刷新目录")}
                onClick={() => void onLoadRemotePath(remoteDir?.canonicalPath || "")}
              >
                <RefreshCw size={11} />
              </button>
              <span
                className="fs-mono"
                style={{
                  fontSize: 11,
                  color: "var(--fs-muted)",
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                  paddingLeft: 4,
                  cursor: "pointer",
                }}
                title={remoteDir?.canonicalPath}
                onDoubleClick={() => onOpenGoToPath(remoteDir?.canonicalPath || "/")}
              >
                {remoteDir?.canonicalPath || t("正在读取目录…")}
              </span>
            </div>

            {sftpLoading && <div className="fs-activity-line" />}

            <div style={{ flex: 1, overflowY: "auto", padding: 4, fontSize: 11 }}>
              {remoteDir?.entries.map((entry) => {
                const sel = selectedEntry?.path === entry.path;
                return (
                  <div
                    key={entry.path}
                    className={`fs-tree-row ${sel ? "selected" : ""}`}
                    onClick={() => onSelectEntry(entry)}
                    onDoubleClick={async () => {
                      if (entry.kind === "dir") {
                        await onLoadRemotePath(entry.path);
                      } else if (entry.kind === "file" && sshSessionId) {
                        try {
                          const snap = await Backend.sftpReadText(
                            sshSessionId,
                            entry.path
                          );
                          onOpenRemoteText(snap);
                        } catch (e) {
                          onToast(String(e));
                        }
                      }
                    }}
                    onContextMenu={(e) => {
                      e.preventDefault();
                      e.stopPropagation();
                      onSelectEntry(entry);
                      onSetSftpCtxMenu({
                        x: e.clientX,
                        y: e.clientY,
                        entry,
                      });
                    }}
                  >
                    {entry.kind === "dir" ? (
                      <Folder size={13} color="var(--fs-accent)" />
                    ) : (
                      <FileIcon size={12} color="var(--fs-muted)" />
                    )}
                    <span
                      style={{
                        flex: 1,
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      {entry.name}
                    </span>
                    {entry.kind === "file" && entry.size != null ? (
                      <span
                        className="fs-mono"
                        style={{ fontSize: 10, color: "var(--fs-muted)" }}
                      >
                        {formatBytes(entry.size)}
                      </span>
                    ) : entry.kind === "dir" ? (
                      <ChevronRight size={10} color="var(--fs-muted)" />
                    ) : null}
                  </div>
                );
              })}
            </div>

            {/* 32px SFTP Footer (RemotePanels.swift:158 & 506) */}
            <div
              style={{
                minHeight: 32,
                padding: "6px 8px",
                borderTop: "1px solid var(--fs-track)",
                fontSize: 11,
                color: "var(--fs-muted)",
                display: "flex",
                alignItems: "center",
              }}
            >
              {t("右键点击普通文件可查看操作。")}
            </div>
          </>
        )}
      </div>

      {/* SFTP Context Menu */}
      {sftpCtxMenu && (
        <div
          className="fs-ctx-menu"
          style={{ left: sftpCtxMenu.x, top: sftpCtxMenu.y }}
          onClick={(e) => e.stopPropagation()}
        >
          {sftpCtxMenu.entry.kind === "dir" ? (
            <button
              type="button"
              className="fs-ctx-item"
              onClick={() => {
                const p = sftpCtxMenu.entry.path;
                onSetSftpCtxMenu(null);
                void onLoadRemotePath(p);
              }}
            >
              <span>{t("打开文件夹")}</span>
            </button>
          ) : (
            <>
              <button
                type="button"
                className="fs-ctx-item"
                onClick={async () => {
                  const target = sftpCtxMenu.entry;
                  onSetSftpCtxMenu(null);
                  if (!sshSessionId) return;
                  try {
                    const snap = await Backend.sftpReadText(
                      sshSessionId,
                      target.path
                    );
                    onOpenRemoteText(snap);
                  } catch (e) {
                    onToast(String(e));
                  }
                }}
              >
                <span>{t("以文本打开")}</span>
                <Edit3 size={11} color="var(--fs-accent)" />
              </button>
              <button
                type="button"
                className="fs-ctx-item"
                onClick={() => {
                  const target = sftpCtxMenu.entry;
                  onSetSftpCtxMenu(null);
                  void onDownload(target);
                }}
              >
                <span>{t("下载")}</span>
                <ArrowDownToLine size={11} color="var(--fs-accent)" />
              </button>
            </>
          )}
          <button
            type="button"
            className="fs-ctx-item"
            onClick={() => {
              const target = sftpCtxMenu.entry;
              onSetSftpCtxMenu(null);
              onOpenRename(target);
            }}
          >
            <span>{t("重命名")}</span>
          </button>
          <button
            type="button"
            className="fs-ctx-item"
            onClick={async () => {
              const p = sftpCtxMenu.entry.path;
              onSetSftpCtxMenu(null);
              await writeText(p);
              onToast(t("已复制路径"));
            }}
          >
            <span>{t("复制路径")}</span>
            <Link2 size={11} color="var(--fs-accent)" />
          </button>
          <div className="fs-ctx-sep" />
          <button
            type="button"
            className="fs-ctx-item danger"
            onClick={() => {
              const target = sftpCtxMenu.entry;
              onSetSftpCtxMenu(null);
              onConfirmDelete(target);
            }}
          >
            <span>{t("删除…")}</span>
            <Trash2 size={11} />
          </button>
        </div>
      )}
    </>
  );
};
