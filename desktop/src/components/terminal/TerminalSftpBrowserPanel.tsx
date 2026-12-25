import React, { useEffect, useMemo, useRef, useState } from "react";
import {
  ArrowDownToLine,
  ArrowUp,
  ArrowUpToLine,
  ChevronRight,
  Eye,
  EyeOff,
  File as FileIcon,
  Folder,
  FolderInput,
  FolderPlus,
  Home,
  Link2,
  ListChecks,
  Maximize2,
  RefreshCw,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  RemoteTextSnapshot,
  SftpDirListing,
  SftpEntry,
} from "../../types";
import { WorkbenchCheckbox, WorkbenchMenuButton } from "../WorkbenchChrome";
import {
  getLatestSessionCwd,
  useSftpHideHiddenFiles,
  useSftpOSFileDropZone,
} from "./sftpDropHooks";
import {
  formatBytesHuman,
  getRemoteClipboard,
  parentOfRemotePath,
  type RemoteClipboardState,
  setRemoteClipboard,
  subscribeRemoteClipboard,
} from "./sftpTransferQueue";
import {
  SftpBrowserContextMenu,
  SftpPathFollowControl,
} from "./TerminalSftpContextMenuAndFollow";
import { formatSftpModeBadge, SftpChmodModal } from "./SftpChmodModal";

export interface SftpContextMenuState {
  x: number;
  y: number;
  entry?: SftpEntry | null;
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
  onLoadRemotePath: (path: string, appendCursor?: string | null) => Promise<void>;
  onCancelRemoteLoading: () => Promise<void>;
  onOpenGoToPath: (initialPath: string) => void;
  onOpenMkdir: () => void;
  onOpenRename: (entry: SftpEntry) => void;
  onConfirmDelete: (entries: SftpEntry[]) => void;
  onUpload: () => Promise<void>;
  onDropUploadEntries: (entries: SftpEntry[]) => void;
  onDownload: (entry: SftpEntry) => Promise<void>;
  onBatchDownload: (entries: SftpEntry[]) => Promise<void>;
  onPasteRemoteClipboard: (targetDir: string) => Promise<void>;
  onOpenRemoteText: (snap: RemoteTextSnapshot) => void;
  onRequestOpenRemoteFile?: (remotePath: string) => Promise<void>;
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
  onCancelRemoteLoading,
  onOpenGoToPath,
  onOpenMkdir,
  onOpenRename,
  onConfirmDelete,
  onUpload,
  onDropUploadEntries,
  onDownload,
  onBatchDownload,
  onPasteRemoteClipboard,
  onOpenRemoteText,
  onRequestOpenRemoteFile,
  onOpenExpandedSftp,
  onToast,
}) => {
  const { t } = useI18n();
  const [hideHiddenFiles, setHideHiddenFiles] = useSftpHideHiddenFiles();
  const [batchMode, setBatchMode] = useState(false);
  const [batchPaths, setBatchPaths] = useState<Set<string>>(() => new Set());
  const [terminalCwd, setTerminalCwd] = useState<string | null>(() =>
    getLatestSessionCwd(sshSessionId)
  );
  const [autoFollowCwd, setAutoFollowCwd] = useState(false);
  const [chmodEntry, setChmodEntry] = useState<SftpEntry | null>(null);
  const [clipboard, setClipboardState] = useState<RemoteClipboardState | null>(
    () => getRemoteClipboard()
  );

  const dropZoneRef = useRef<HTMLDivElement | null>(null);
  const autoFollowRef = useRef(autoFollowCwd);
  autoFollowRef.current = autoFollowCwd;

  useEffect(() => {
    return subscribeRemoteClipboard(() => {
      setClipboardState(getRemoteClipboard());
    });
  }, []);

  useEffect(() => {
    setBatchPaths(new Set());
  }, [remoteDir?.canonicalPath, sshSessionId]);

  useEffect(() => {
    setTerminalCwd(getLatestSessionCwd(sshSessionId));
    if (!sshSessionId) return;
    const onCwd = (ev: Event) => {
      const detail = (
        ev as CustomEvent<{ sessionId?: number; cwd?: string }>
      ).detail;
      if (detail?.sessionId === sshSessionId && detail.cwd) {
        setTerminalCwd(detail.cwd);
        if (autoFollowRef.current && detail.cwd.startsWith("/")) {
          void onLoadRemotePath(detail.cwd);
        }
      }
    };
    window.addEventListener("fastshell:terminal-cwd", onCwd);
    return () => window.removeEventListener("fastshell:terminal-cwd", onCwd);
  }, [sshSessionId]);

  const { isDropHovering, html5Handlers } = useSftpOSFileDropZone({
    enabled: Boolean(isConnectedSsh && sshSessionId && remoteDir),
    zoneKind: "remote",
    zoneRef: dropZoneRef,
    onDropEntries: onDropUploadEntries,
    onInvalidDrop: onToast,
  });

  const visibleEntries = useMemo(() => {
    const all = remoteDir?.entries ?? [];
    return hideHiddenFiles ? all.filter((e) => !e.name.startsWith(".")) : all;
  }, [remoteDir?.entries, hideHiddenFiles]);

  const selectedBatchEntries = useMemo(
    () => visibleEntries.filter((e) => batchPaths.has(e.path)),
    [visibleEntries, batchPaths]
  );

  const toggleBatchItem = (entry: SftpEntry) => {
    if (entry.kind === "symlink") return;
    setBatchPaths((prev) => {
      const next = new Set(prev);
      if (next.has(entry.path)) next.delete(entry.path);
      else next.add(entry.path);
      return next;
    });
  };

  const copyEntriesToClipboard = (entries: SftpEntry[]) => {
    if (!sshSessionId || !remoteDir || entries.length === 0) return;
    const transferable = entries.filter(
      (e) => e.kind === "file" || e.kind === "dir"
    );
    if (transferable.length === 0) return;
    setRemoteClipboard({
      sessionId: sshSessionId,
      sourceDir: remoteDir.canonicalPath,
      items: transferable.map((e) => ({
        path: e.path,
        name: e.name,
        kind: e.kind,
      })),
    });
    onToast(`${t("已复制")} ${transferable.length} ${t("项")}`);
  };

  const canPasteHere = Boolean(
    sshSessionId &&
      clipboard &&
      clipboard.sessionId === sshSessionId &&
      clipboard.items.length > 0
  );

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
              <SftpPathFollowControl
                terminalCwd={terminalCwd}
                autoFollowCwd={autoFollowCwd}
                onChangeAutoFollow={(next) => {
                  setAutoFollowCwd(next);
                  if (next && terminalCwd && terminalCwd.startsWith("/")) {
                    void onLoadRemotePath(terminalCwd);
                  }
                }}
                onJumpToCwd={() => {
                  if (terminalCwd && terminalCwd.startsWith("/")) {
                    void onLoadRemotePath(terminalCwd);
                  } else {
                    onToast(t("等待终端上报目录…"));
                  }
                }}
              />

              <WorkbenchMenuButton
                ariaLabel={t("SFTP 显示选项")}
                align="right"
                className="fs-btn-icon sm"
                items={[
                  {
                    label: t("隐藏文件和文件夹"),
                    icon: <EyeOff size={12} />,
                    checked: hideHiddenFiles,
                    onClick: () => setHideHiddenFiles(!hideHiddenFiles),
                  },
                ]}
              >
                <Eye size={12} />
              </WorkbenchMenuButton>

              <button
                type="button"
                className={`fs-btn-icon sm ${batchMode ? "active" : ""}`}
                title={t("批量选择")}
                onClick={() => {
                  setBatchMode((v) => !v);
                  setBatchPaths(new Set());
                }}
              >
                <ListChecks size={12} />
              </button>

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
                disabled={
                  !selectedEntry ||
                  (selectedEntry.kind !== "file" && selectedEntry.kind !== "dir")
                }
                onClick={() => {
                  if (!selectedEntry) return;
                  if (selectedEntry.kind === "dir") {
                    void onBatchDownload([selectedEntry]);
                  } else {
                    void onDownload(selectedEntry);
                  }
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
                disabled={
                  !remoteDir ||
                  parentOfRemotePath(remoteDir.canonicalPath) == null
                }
                onClick={() => {
                  const p =
                    remoteDir && parentOfRemotePath(remoteDir.canonicalPath);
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
                onClick={() =>
                  void onLoadRemotePath(remoteDir?.canonicalPath || "")
                }
              >
                <RefreshCw size={11} />
              </button>
              <span
                className="fs-mono"
                style={{
                  flex: 1,
                  fontSize: 11,
                  color: "var(--fs-muted)",
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                  paddingLeft: 4,
                  cursor: "pointer",
                }}
                title={remoteDir?.canonicalPath}
                onClick={() => onOpenGoToPath(remoteDir?.canonicalPath || "/")}
              >
                {remoteDir?.canonicalPath || t("正在读取目录…")}
              </span>
              {sftpLoading && (
                <button
                  type="button"
                  className="fs-btn compact"
                  style={{ height: 20, padding: "0 6px", fontSize: 10 }}
                  onClick={() => void onCancelRemoteLoading()}
                >
                  {t("common.cancel")}
                </button>
              )}
            </div>

            {batchMode && (
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 4,
                  padding: "4px 7px",
                  background: "var(--fs-selected)",
                  borderBottom: "1px solid var(--fs-track)",
                  fontSize: 10.5,
                  flexWrap: "wrap",
                }}
              >
                <span
                  className="fs-mono"
                  style={{ fontWeight: 600, marginRight: "auto" }}
                >
                  {`${t("已选")} ${selectedBatchEntries.length} ${t("项")}`}
                </span>
                <button
                  type="button"
                  className="fs-btn compact"
                  style={{ height: 21, padding: "0 6px", fontSize: 10.5 }}
                  disabled={selectedBatchEntries.length === 0}
                  onClick={() => void onBatchDownload(selectedBatchEntries)}
                >
                  {t("下载")}
                </button>
                <button
                  type="button"
                  className="fs-btn compact"
                  style={{ height: 21, padding: "0 6px", fontSize: 10.5 }}
                  disabled={selectedBatchEntries.length === 0}
                  onClick={() => copyEntriesToClipboard(selectedBatchEntries)}
                >
                  {t("common.copy")}
                </button>
                <button
                  type="button"
                  className="fs-btn fs-btn-danger compact"
                  style={{ height: 21, padding: "0 6px", fontSize: 10.5 }}
                  disabled={selectedBatchEntries.length === 0}
                  onClick={() => onConfirmDelete(selectedBatchEntries)}
                >
                  {t("删除…")}
                </button>
                <button
                  type="button"
                  className="fs-btn compact"
                  style={{ height: 21, padding: "0 6px", fontSize: 10.5 }}
                  onClick={() => {
                    setBatchMode(false);
                    setBatchPaths(new Set());
                  }}
                >
                  {t("common.done")}
                </button>
              </div>
            )}

            {sftpLoading && <div className="fs-activity-line" />}

            <div
              ref={dropZoneRef}
              data-sftp-drop-zone="remote"
              className={isDropHovering ? "fs-drop-zone-active" : undefined}
              {...html5Handlers}
              onContextMenu={(e) => {
                e.preventDefault();
                onSetSftpCtxMenu({ x: e.clientX, y: e.clientY, entry: null });
              }}
              style={{
                position: "relative",
                flex: 1,
                overflowY: "auto",
                padding: 4,
                fontSize: 11,
              }}
            >
              {visibleEntries.map((entry) => {
                const isSymlink = entry.kind === "symlink";
                const checked = batchPaths.has(entry.path);
                const sel = batchMode
                  ? checked
                  : selectedEntry?.path === entry.path;

                return (
                  <div
                    key={entry.path}
                    className={`fs-tree-row ${sel ? "selected" : ""}`}
                    title={
                      isSymlink
                        ? `${entry.name} (${t("符号链接，不跟随")})`
                        : entry.path
                    }
                    style={
                      isSymlink
                        ? { opacity: 0.62, cursor: "not-allowed" }
                        : undefined
                    }
                    onClick={() => {
                      if (isSymlink) return;
                      if (batchMode) {
                        toggleBatchItem(entry);
                      } else if (entry.kind === "dir") {
                        void onLoadRemotePath(entry.path);
                      } else {
                        onSelectEntry(entry);
                      }
                    }}
                    onDoubleClick={async () => {
                      if (isSymlink || batchMode) return;
                      if (entry.kind === "file" && sshSessionId) {
                        if (onRequestOpenRemoteFile) {
                          await onRequestOpenRemoteFile(entry.path);
                          return;
                        }
                        try {
                          const snap = await Backend.sftpReadText(
                            sshSessionId,
                            entry.path
                          );
                          onOpenRemoteText(snap);
                        } catch (e) {
                          onToast(t(String(e).replace(/^Error:\s*/i, "").trim()));
                        }
                      }
                    }}
                    onContextMenu={(e) => {
                      e.preventDefault();
                      e.stopPropagation();
                      if (!isSymlink) onSelectEntry(entry);
                      onSetSftpCtxMenu({ x: e.clientX, y: e.clientY, entry });
                    }}
                  >
                    {batchMode && !isSymlink && (
                      <WorkbenchCheckbox
                        checked={checked}
                        onChange={() => toggleBatchItem(entry)}
                      />
                    )}
                    {entry.kind === "dir" ? (
                      <Folder size={13} color="var(--fs-accent)" />
                    ) : isSymlink ? (
                      <Link2 size={12} color="var(--fs-muted)" />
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
                    {!isSymlink && entry.mode && formatSftpModeBadge(entry.mode) && (
                      <span
                        className="fs-mono"
                        style={{
                          fontSize: 9.5,
                          color: "var(--fs-muted)",
                          padding: "0 4px",
                          borderRadius: 3,
                          background: "var(--fs-raised)",
                          flexShrink: 0,
                        }}
                      >
                        {formatSftpModeBadge(entry.mode)}
                      </span>
                    )}
                    {isSymlink ? (
                      <span
                        style={{
                          fontSize: 9.5,
                          color: "var(--fs-muted)",
                          flexShrink: 0,
                        }}
                      >
                        {t("符号链接，不跟随")}
                      </span>
                    ) : entry.kind === "file" && entry.size != null ? (
                      <span
                        className="fs-mono"
                        style={{ fontSize: 10, color: "var(--fs-muted)" }}
                      >
                        {formatBytesHuman(entry.size)}
                      </span>
                    ) : entry.kind === "dir" ? (
                      <ChevronRight size={10} color="var(--fs-muted)" />
                    ) : null}
                  </div>
                );
              })}

              {remoteDir?.nextCursor && (
                <div style={{ padding: "6px 4px", textAlign: "center" }}>
                  <button
                    type="button"
                    className="fs-btn compact"
                    disabled={sftpLoading}
                    onClick={() =>
                      void onLoadRemotePath(
                        remoteDir.canonicalPath,
                        remoteDir.nextCursor
                      )
                    }
                  >
                    {t("加载更多")}
                  </button>
                </div>
              )}

              {isDropHovering && (
                <div
                  style={{
                    position: "sticky",
                    bottom: 8,
                    left: 0,
                    right: 0,
                    display: "flex",
                    justifyContent: "center",
                    pointerEvents: "none",
                  }}
                >
                  <span
                    style={{
                      display: "inline-flex",
                      alignItems: "center",
                      gap: 6,
                      padding: "5px 11px",
                      borderRadius: 6,
                      background: "var(--fs-selected)",
                      border: "1px solid var(--fs-accent)",
                      boxShadow: "var(--fs-shadow)",
                      fontSize: 11,
                      fontWeight: 600,
                      color: "var(--fs-ink)",
                    }}
                  >
                    <ArrowUpToLine size={12} color="var(--fs-accent)" />
                    <span>{t("松开上传到当前目录")}</span>
                  </span>
                </div>
              )}
            </div>

            <div
              style={{
                minHeight: 32,
                padding: "6px 8px",
                borderTop: "1px solid var(--fs-track)",
                fontSize: 10.5,
                color: "var(--fs-muted)",
                display: "flex",
                alignItems: "center",
                justifyContent: "space-between",
                gap: 6,
              }}
            >
              <span
                style={{
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                }}
              >
                {t("单击打开文件夹 · 双击编辑文本 · 支持拖入上传")}
              </span>
              {remoteDir && (
                <span className="fs-mono" style={{ flexShrink: 0 }}>
                  {`${visibleEntries.length} ${t("项")}`}
                </span>
              )}
            </div>
          </>
        )}
      </div>

      {sftpCtxMenu && (
        <SftpBrowserContextMenu
          menu={sftpCtxMenu}
          sshSessionId={sshSessionId}
          remoteDir={remoteDir}
          canPasteHere={canPasteHere}
          onClose={() => onSetSftpCtxMenu(null)}
          onLoadRemotePath={(p) => onLoadRemotePath(p)}
          onDownload={onDownload}
          onBatchDownload={onBatchDownload}
          onCopyEntries={copyEntriesToClipboard}
          onPasteToDir={onPasteRemoteClipboard}
          onOpenRename={onOpenRename}
          onOpenChmod={(entry) => setChmodEntry(entry)}
          onOpenMkdir={onOpenMkdir}
          onConfirmDelete={onConfirmDelete}
          onOpenRemoteText={onOpenRemoteText}
          onRequestOpenRemoteFile={onRequestOpenRemoteFile}
          onToast={onToast}
        />
      )}

      <SftpChmodModal
        sessionId={sshSessionId}
        entry={chmodEntry}
        onClose={() => setChmodEntry(null)}
        onSaved={() => onLoadRemotePath(remoteDir?.canonicalPath || "")}
        onToast={onToast}
      />
    </>
  );
};
