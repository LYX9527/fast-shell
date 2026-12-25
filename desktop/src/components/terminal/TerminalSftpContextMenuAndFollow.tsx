import React, { useRef, useState } from "react";
import { createPortal } from "react-dom";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  Activity,
  ArrowDownToLine,
  ClipboardPaste,
  Copy,
  Database,
  Edit3,
  FolderPlus,
  FolderSync,
  Link2,
  RefreshCw,
  Shield,
  Trash2,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  RemoteTextSnapshot,
  SftpDirListing,
  SftpEntry,
} from "../../types";
import {
  WorkbenchFloatingContextMenu,
  WorkbenchSwitch,
} from "../WorkbenchChrome";
import type { SftpContextMenuState } from "./TerminalSftpBrowserPanel";

export const SftpPathFollowControl: React.FC<{
  terminalCwd: string | null;
  autoFollowCwd: boolean;
  onChangeAutoFollow: (next: boolean) => void;
  onJumpToCwd: () => void;
}> = ({
  terminalCwd,
  autoFollowCwd,
  onChangeAutoFollow,
  onJumpToCwd,
}) => {
  const { t } = useI18n();
  const [visible, setVisible] = useState(false);
  const [pos, setPos] = useState<{ left: number; top: number } | null>(null);
  const btnRef = useRef<HTMLButtonElement | null>(null);
  const timerRef = useRef<number | null>(null);

  const openPopover = () => {
    if (timerRef.current != null) {
      window.clearTimeout(timerRef.current);
      timerRef.current = null;
    }
    if (btnRef.current) {
      const r = btnRef.current.getBoundingClientRect();
      const width = 236;
      const estH = 108;
      const left = Math.max(
        8,
        Math.min(r.right - width, window.innerWidth - width - 8)
      );
      const top =
        r.bottom + 5 + estH <= window.innerHeight - 8
          ? r.bottom + 5
          : Math.max(8, r.top - estH - 5);
      setPos({ left, top });
    }
    setVisible(true);
  };

  const scheduleClose = () => {
    if (timerRef.current != null) {
      window.clearTimeout(timerRef.current);
    }
    timerRef.current = window.setTimeout(() => {
      setVisible(false);
      timerRef.current = null;
    }, 150);
  };

  return (
    <>
      <button
        ref={btnRef}
        type="button"
        className={`fs-btn-icon sm ${autoFollowCwd ? "active" : ""}`}
        title={t("跳转到终端当前目录")}
        onMouseEnter={openPopover}
        onMouseLeave={scheduleClose}
        onClick={onJumpToCwd}
      >
        <FolderSync size={12} />
      </button>

      {visible &&
        pos &&
        createPortal(
          <div
            onMouseEnter={openPopover}
            onMouseLeave={scheduleClose}
            style={{
              position: "fixed",
              left: pos.left,
              top: pos.top,
              zIndex: 430,
              width: 236,
              padding: 10,
              borderRadius: 7,
              background: "var(--fs-popup)",
              border: "1px solid var(--fs-edge)",
              boxShadow: "var(--fs-shadow)",
              display: "flex",
              flexDirection: "column",
              gap: 7,
              fontSize: 11,
            }}
          >
            <div
              className="fs-mono"
              style={{
                padding: "4px 7px",
                borderRadius: 4,
                background: "var(--fs-listing)",
                color: terminalCwd ? "var(--fs-ink)" : "var(--fs-muted)",
                fontSize: 10.5,
                overflow: "hidden",
                textOverflow: "ellipsis",
                whiteSpace: "nowrap",
              }}
              title={terminalCwd || undefined}
            >
              {terminalCwd || t("等待终端上报目录…")}
            </div>
            <WorkbenchSwitch
              checked={autoFollowCwd}
              onChange={onChangeAutoFollow}
              label={t("自动跟随终端目录")}
            />
            <div style={{ fontSize: 10, color: "var(--fs-muted)" }}>
              {t("仅当前 Shell · 无法识别时可手动跳转")}
            </div>
          </div>,
          document.body
        )}
    </>
  );
};

export const SftpBrowserContextMenu: React.FC<{
  menu: SftpContextMenuState;
  sshSessionId?: number;
  remoteDir: SftpDirListing | null;
  canPasteHere: boolean;
  onClose: () => void;
  onLoadRemotePath: (path: string) => Promise<void>;
  onDownload: (entry: SftpEntry) => Promise<void>;
  onBatchDownload: (entries: SftpEntry[]) => Promise<void>;
  onCopyEntries: (entries: SftpEntry[]) => void;
  onPasteToDir: (targetDir: string) => Promise<void>;
  onOpenRename: (entry: SftpEntry) => void;
  onOpenChmod?: (entry: SftpEntry) => void;
  onOpenMkdir: () => void;
  onConfirmDelete: (entries: SftpEntry[]) => void;
  onOpenRemoteText: (snap: RemoteTextSnapshot) => void;
  onRequestOpenRemoteFile?: (remotePath: string) => Promise<void>;
  onToast: (msg: string) => void;
}> = ({
  menu,
  sshSessionId,
  remoteDir,
  canPasteHere,
  onClose,
  onLoadRemotePath,
  onDownload,
  onBatchDownload,
  onCopyEntries,
  onPasteToDir,
  onOpenRename,
  onOpenChmod,
  onOpenMkdir,
  onConfirmDelete,
  onOpenRemoteText,
  onRequestOpenRemoteFile,
  onToast,
}) => {
  const { t } = useI18n();

  return (
    <WorkbenchFloatingContextMenu x={menu.x} y={menu.y} onClose={onClose}>
      {menu.entry ? (
        <>
          {menu.entry.kind === "dir" ? (
            <>
              <button
                type="button"
                className="fs-ctx-item"
                onClick={() => {
                  const p = menu.entry!.path;
                  onClose();
                  void onLoadRemotePath(p);
                }}
              >
                <span>{t("打开文件夹")}</span>
              </button>
              <button
                type="button"
                className="fs-ctx-item"
                onClick={() => {
                  const target = menu.entry!;
                  onClose();
                  void onBatchDownload([target]);
                }}
              >
                <span>{t("下载文件夹")}</span>
                <ArrowDownToLine size={11} color="var(--fs-accent)" />
              </button>
            </>
          ) : menu.entry.kind === "file" ? (
            <>
              <button
                type="button"
                className="fs-ctx-item"
                onClick={async () => {
                  const target = menu.entry!;
                  onClose();
                  if (!sshSessionId) return;
                  if (onRequestOpenRemoteFile) {
                    await onRequestOpenRemoteFile(target.path);
                    return;
                  }
                  try {
                    const snap = await Backend.sftpReadText(
                      sshSessionId,
                      target.path
                    );
                    onOpenRemoteText(snap);
                  } catch (e) {
                    onToast(t(String(e).replace(/^Error:\s*/i, "").trim()));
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
                  const target = menu.entry!;
                  onClose();
                  void onDownload(target);
                }}
              >
                <span>{t("下载")}</span>
                <ArrowDownToLine size={11} color="var(--fs-accent)" />
              </button>
              <button
                type="button"
                className="fs-ctx-item"
                onClick={() => {
                  const target = menu.entry!;
                  onClose();
                  if (!sshSessionId) return;
                  window.dispatchEvent(
                    new CustomEvent("fastshell:open-logstream", {
                      detail: {
                        sourceKind: "sftp",
                        title: `Tail · ${target.name}`,
                        sshSessionId,
                        remotePath: target.path,
                      },
                    })
                  );
                }}
              >
                <span>{t("sftp.liveTailLog")}</span>
                <Activity size={11} color="var(--fs-copper, #F39C75)" />
              </button>
              {/\.(parquet|csv|tsv|jsonl|ndjson)$/i.test(menu.entry.name) && (
                <button
                  type="button"
                  className="fs-ctx-item"
                  onClick={() => {
                    const target = menu.entry!;
                    onClose();
                    if (!sshSessionId) return;
                    window.dispatchEvent(
                      new CustomEvent("fastshell:open-filesql-sftp", {
                        detail: {
                          sshSessionId,
                          remotePath: target.path,
                        },
                      })
                    );
                  }}
                >
                  <span>{t("sftp.analyzeWithFileSql")}</span>
                  <Database size={11} color="var(--fs-accent)" />
                </button>
              )}
            </>
          ) : null}

          {menu.entry.kind !== "symlink" && (
            <button
              type="button"
              className="fs-ctx-item"
              onClick={() => {
                const target = menu.entry!;
                onClose();
                onCopyEntries([target]);
              }}
            >
              <span>{t("common.copy")}</span>
              <Copy size={11} color="var(--fs-accent)" />
            </button>
          )}

          {canPasteHere && (
            <button
              type="button"
              className="fs-ctx-item"
              onClick={() => {
                const targetDir =
                  menu.entry?.kind === "dir"
                    ? menu.entry.path
                    : remoteDir?.canonicalPath || "/";
                onClose();
                void onPasteToDir(targetDir);
              }}
            >
              <span>{t("粘贴")}</span>
              <ClipboardPaste size={11} color="var(--fs-accent)" />
            </button>
          )}

          <button
            type="button"
            className="fs-ctx-item"
            onClick={() => {
              const target = menu.entry!;
              onClose();
              onOpenRename(target);
            }}
          >
            <span>{t("重命名")}</span>
          </button>
          {menu.entry.kind !== "symlink" && onOpenChmod && (
            <button
              type="button"
              className="fs-ctx-item"
              onClick={() => {
                const target = menu.entry!;
                onClose();
                onOpenChmod(target);
              }}
            >
              <span>{t("sftp.chmodMenu")}</span>
              <Shield size={11} color="var(--fs-accent)" />
            </button>
          )}
          <button
            type="button"
            className="fs-ctx-item"
            onClick={async () => {
              const p = menu.entry!.path;
              onClose();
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
              const target = menu.entry!;
              onClose();
              onConfirmDelete([target]);
            }}
          >
            <span>{t("删除…")}</span>
            <Trash2 size={11} />
          </button>
        </>
      ) : (
        <>
          <button
            type="button"
            className="fs-ctx-item"
            disabled={!canPasteHere || !remoteDir}
            onClick={() => {
              onClose();
              if (remoteDir) void onPasteToDir(remoteDir.canonicalPath);
            }}
          >
            <span>{t("粘贴")}</span>
            <ClipboardPaste size={11} color="var(--fs-accent)" />
          </button>
          <button
            type="button"
            className="fs-ctx-item"
            onClick={() => {
              onClose();
              onOpenMkdir();
            }}
          >
            <span>{t("新建文件夹")}</span>
            <FolderPlus size={11} color="var(--fs-accent)" />
          </button>
          <button
            type="button"
            className="fs-ctx-item"
            onClick={() => {
              onClose();
              void onLoadRemotePath(remoteDir?.canonicalPath || "");
            }}
          >
            <span>{t("刷新目录")}</span>
            <RefreshCw size={11} color="var(--fs-accent)" />
          </button>
        </>
      )}
    </WorkbenchFloatingContextMenu>
  );
};
