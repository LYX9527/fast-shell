import React, { useEffect, useMemo, useRef, useState } from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import {
  ArrowDownToLine,
  ArrowUpDown,
  ArrowUpToLine,
  Columns2,
  Eye,
  EyeOff,
  Laptop,
  Server,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  RemoteTextSnapshot,
  SftpDirListing,
  SftpEntry,
  WorkspaceTab,
} from "../../types";
import { WorkbenchMenuButton } from "../WorkbenchChrome";
import {
  useSftpHideHiddenFiles,
  useSftpOSFileDropZone,
} from "./sftpDropHooks";
import {
  SftpSortablePane,
  type SftpSortColumn,
  type SftpSortSpec,
  sortAndFilterSftpEntries,
} from "./SftpDualPaneTablePane";
import {
  parentOfLocalPath,
  parentOfRemotePath,
  sftpTransferQueue,
} from "./sftpTransferQueue";

interface PointerDragState {
  origin: "local" | "remote";
  entries: SftpEntry[];
  startX: number;
  startY: number;
  curX: number;
  curY: number;
  active: boolean;
  hoveredZone: "local" | "remote" | null;
}

export interface SftpDualPaneManagerModalProps {
  open: boolean;
  hasChildDialogOpen: boolean;
  sshSessionId?: number;
  activeTab?: WorkspaceTab;
  activeProfile?: ConnectionProfile;
  remoteDir: SftpDirListing | null;
  localDir: SftpDirListing | null;
  sftpLoading: boolean;
  onSetLocalDir: (dir: SftpDirListing | null) => void;
  onLoadRemotePath: (path: string, appendCursor?: string | null) => Promise<void>;
  onCancelRemoteLoading: () => Promise<void>;
  onOpenRemoteMkdir: () => void;
  onOpenLocalMkdir: () => void;
  onUploadEntriesToRemote: (entries: SftpEntry[]) => void;
  onDownloadEntriesToLocal: (entries: SftpEntry[], localTargetDir: string) => void;
  onOpenRemoteText: (snap: RemoteTextSnapshot) => void;
  onRequestOpenRemoteFile?: (remotePath: string) => Promise<void>;
  onClose: () => void;
  onToast: (msg: string) => void;
}

export const SftpDualPaneManagerModal: React.FC<SftpDualPaneManagerModalProps> = ({
  open,
  hasChildDialogOpen,
  sshSessionId,
  activeTab,
  activeProfile,
  remoteDir,
  localDir,
  sftpLoading,
  onSetLocalDir,
  onLoadRemotePath,
  onCancelRemoteLoading,
  onOpenRemoteMkdir,
  onOpenLocalMkdir,
  onUploadEntriesToRemote,
  onDownloadEntriesToLocal,
  onOpenRemoteText,
  onRequestOpenRemoteFile,
  onClose,
  onToast,
}) => {
  const { t, hostLabel } = useI18n();
  const [hideHidden, setHideHidden] = useSftpHideHiddenFiles();

  const [localPathInput, setLocalPathInput] = useState("");
  const [remotePathInput, setRemotePathInput] = useState("");
  const [localFilter, setLocalFilter] = useState("");
  const [remoteFilter, setRemoteFilter] = useState("");
  const [localSort, setLocalSort] = useState<SftpSortSpec>({
    col: "name",
    asc: true,
  });
  const [remoteSort, setRemoteSort] = useState<SftpSortSpec>({
    col: "name",
    asc: true,
  });

  const [localBatch, setLocalBatch] = useState(false);
  const [remoteBatch, setRemoteBatch] = useState(false);
  const [localSelected, setLocalSelected] = useState<Set<string>>(
    () => new Set()
  );
  const [remoteSelected, setRemoteSelected] = useState<Set<string>>(
    () => new Set()
  );
  const [pointerDrag, setPointerDrag] = useState<PointerDragState | null>(null);
  const [activeTransferCount, setActiveTransferCount] = useState(0);

  const localZoneRef = useRef<HTMLDivElement | null>(null);
  const remoteZoneRef = useRef<HTMLDivElement | null>(null);

  useEffect(() => {
    setLocalPathInput(localDir?.canonicalPath || "");
    setLocalSelected(new Set());
  }, [localDir?.canonicalPath]);

  useEffect(() => {
    setRemotePathInput(remoteDir?.canonicalPath || "");
    setRemoteSelected(new Set());
  }, [remoteDir?.canonicalPath]);

  useEffect(() => {
    if (!open) return;
    const syncCount = () => {
      const cnt = sftpTransferQueue
        .getJobs()
        .filter((j) => j.state === "running" || j.state === "queued").length;
      setActiveTransferCount(cnt);
    };
    syncCount();
    return sftpTransferQueue.subscribe(syncCount);
  }, [open]);

  // Escape closes ONLY when no child dialog is open; backdrop clicks NEVER close!
  useEffect(() => {
    if (!open) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape" && !hasChildDialogOpen && !pointerDrag) {
        e.preventDefault();
        onClose();
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [open, hasChildDialogOpen, pointerDrag, onClose]);

  const { isDropHovering: isOsDropHoverRemote, html5Handlers: remoteHtml5Drop } =
    useSftpOSFileDropZone({
      enabled: Boolean(open && sshSessionId && remoteDir),
      zoneKind: "remote",
      zoneRef: remoteZoneRef,
      onDropEntries: onUploadEntriesToRemote,
      onInvalidDrop: onToast,
    });

  // Pointer / mouse drag-and-drop between Local Pane and Remote Pane (≥ 6px threshold)
  useEffect(() => {
    if (!pointerDrag) return;
    const onMove = (ev: MouseEvent) => {
      setPointerDrag((prev) => {
        if (!prev) return null;
        const dist = Math.hypot(
          ev.clientX - prev.startX,
          ev.clientY - prev.startY
        );
        const active = prev.active || dist >= 6;
        let hoveredZone: "local" | "remote" | null = null;
        if (active) {
          const hit = document
            .elementFromPoint(ev.clientX, ev.clientY)
            ?.closest("[data-sftp-drop-zone]") as HTMLElement | null;
          const attr = hit?.getAttribute("data-sftp-drop-zone");
          if (attr === "local" || attr === "remote") {
            hoveredZone = attr;
          }
        }
        return {
          ...prev,
          curX: ev.clientX,
          curY: ev.clientY,
          active,
          hoveredZone,
        };
      });
    };

    const onUp = () => {
      setPointerDrag((prev) => {
        if (prev && prev.active && prev.entries.length > 0) {
          if (prev.origin === "local" && prev.hoveredZone === "remote") {
            onUploadEntriesToRemote(prev.entries);
          } else if (
            prev.origin === "remote" &&
            prev.hoveredZone === "local" &&
            localDir?.canonicalPath
          ) {
            onDownloadEntriesToLocal(prev.entries, localDir.canonicalPath);
          }
        }
        return null;
      });
    };

    window.addEventListener("mousemove", onMove);
    window.addEventListener("mouseup", onUp);
    return () => {
      window.removeEventListener("mousemove", onMove);
      window.removeEventListener("mouseup", onUp);
    };
  }, [pointerDrag !== null, localDir?.canonicalPath]);

  const localRows = useMemo(
    () =>
      sortAndFilterSftpEntries(
        localDir?.entries ?? [],
        localSort,
        hideHidden,
        localFilter
      ),
    [localDir?.entries, localSort, hideHidden, localFilter]
  );

  const remoteRows = useMemo(
    () =>
      sortAndFilterSftpEntries(
        remoteDir?.entries ?? [],
        remoteSort,
        hideHidden,
        remoteFilter
      ),
    [remoteDir?.entries, remoteSort, hideHidden, remoteFilter]
  );

  if (!open) return null;

  const selectedLocalEntries = localRows.filter(
    (e) => localSelected.has(e.path) && e.kind !== "symlink"
  );
  const selectedRemoteEntries = remoteRows.filter(
    (e) => remoteSelected.has(e.path) && e.kind !== "symlink"
  );

  const navigateLocal = async (path?: string) => {
    try {
      onSetLocalDir(await Backend.listLocalDir(path));
    } catch (err) {
      onToast(String(err));
    }
  };

  const toggleSort = (
    setter: React.Dispatch<React.SetStateAction<SftpSortSpec>>,
    col: SftpSortColumn
  ) => {
    setter((prev) =>
      prev.col === col ? { col, asc: !prev.asc } : { col, asc: true }
    );
  };

  const toggleSelection = (
    setter: React.Dispatch<React.SetStateAction<Set<string>>>,
    entry: SftpEntry,
    additive: boolean
  ) => {
    if (!additive) {
      setter(new Set([entry.path]));
      return;
    }
    setter((prev) => {
      const next = new Set(prev);
      if (next.has(entry.path)) next.delete(entry.path);
      else next.add(entry.path);
      return next;
    });
  };

  const beginRowPointerDrag = (
    e: React.MouseEvent,
    origin: "local" | "remote",
    entry: SftpEntry
  ) => {
    if (e.button !== 0 || entry.kind === "symlink") return;
    if ((e.target as HTMLElement).closest("button, [role='checkbox']")) return;
    const pool =
      origin === "local" ? selectedLocalEntries : selectedRemoteEntries;
    const selSet = origin === "local" ? localSelected : remoteSelected;
    const entries = selSet.has(entry.path) && pool.length > 0 ? pool : [entry];
    setPointerDrag({
      origin,
      entries,
      startX: e.clientX,
      startY: e.clientY,
      curX: e.clientX,
      curY: e.clientY,
      active: false,
      hoveredZone: null,
    });
  };

  const remoteDropActive =
    isOsDropHoverRemote ||
    Boolean(
      pointerDrag?.active &&
        pointerDrag.origin === "local" &&
        pointerDrag.hoveredZone === "remote"
    );
  const localDropActive = Boolean(
    pointerDrag?.active &&
      pointerDrag.origin === "remote" &&
      pointerDrag.hoveredZone === "local"
  );

  return (
    <div
      className="fs-modal-backdrop"
      onClick={(e) => e.stopPropagation()}
    >
      <div
        className="fs-modal"
        style={{
          width: 980,
          height: 610,
          maxWidth: "96vw",
          maxHeight: "92vh",
          display: "flex",
          flexDirection: "column",
        }}
      >
        {/* 44px+ Modal Header */}
        <div
          style={{
            minHeight: 46,
            padding: "0 14px",
            display: "flex",
            alignItems: "center",
            gap: 10,
            borderBottom: "1px solid var(--fs-track)",
          }}
        >
          <Columns2 size={16} color="var(--fs-accent)" />
          <div style={{ display: "flex", flexDirection: "column", gap: 1 }}>
            <span style={{ fontSize: 14, fontWeight: 600 }}>
              {t("SFTP 文件管理")}
            </span>
            <span style={{ fontSize: 10.5, color: "var(--fs-muted)" }}>
              {activeProfile
                ? `${activeProfile.name} (${activeProfile.user}@${activeProfile.host})`
                : activeTab?.title || "SSH"}
            </span>
          </div>

          <div style={{ flex: 1 }} />

          {activeTransferCount > 0 && (
            <span className="fs-badge fs-badge-selected fs-mono">
              <ArrowUpDown size={11} />
              <span>{`${activeTransferCount} ${t("项传输中")}`}</span>
            </span>
          )}

          <WorkbenchMenuButton
            ariaLabel={t("SFTP 显示选项")}
            align="right"
            className="fs-btn-icon sm"
            items={[
              {
                label: t("隐藏文件和文件夹"),
                icon: <EyeOff size={12} />,
                checked: hideHidden,
                onClick: () => setHideHidden(!hideHidden),
              },
            ]}
          >
            <Eye size={13} />
          </WorkbenchMenuButton>

          <button type="button" className="fs-btn compact" onClick={onClose}>
            {t("common.close")}
          </button>
        </div>

        {/* Symmetric Local & Remote Panes */}
        <div
          style={{
            flex: 1,
            minHeight: 0,
            display: "grid",
            gridTemplateColumns: "1fr 1fr",
          }}
        >
          <SftpSortablePane
            zoneKind="local"
            zoneRef={localZoneRef}
            icon={<Laptop size={13} color="var(--fs-accent)" />}
            title={hostLabel}
            subtitle={t("本机")}
            borderRight
            canonicalPath={localDir?.canonicalPath || ""}
            parentPath={
              localDir ? parentOfLocalPath(localDir.canonicalPath) : null
            }
            pathInput={localPathInput}
            onChangePathInput={setLocalPathInput}
            onNavigatePath={(p) => void navigateLocal(p)}
            onNavigateHome={() => void navigateLocal()}
            onRefresh={() => void navigateLocal(localDir?.canonicalPath)}
            onChooseFolder={async () => {
              const picked = await openFileDialog({
                directory: true,
                multiple: false,
              });
              if (typeof picked === "string") await navigateLocal(picked);
            }}
            onOpenMkdir={onOpenLocalMkdir}
            filterText={localFilter}
            onChangeFilterText={setLocalFilter}
            actionButtonLabel={t("上传到服务器 →")}
            actionDisabled={
              !sshSessionId || !remoteDir || selectedLocalEntries.length === 0
            }
            onTriggerAction={() =>
              onUploadEntriesToRemote(selectedLocalEntries)
            }
            batchMode={localBatch}
            onToggleBatchMode={() => {
              setLocalBatch((v) => !v);
              setLocalSelected(new Set());
            }}
            selectedPaths={localSelected}
            onToggleRowSelection={(entry, add) =>
              toggleSelection(setLocalSelected, entry, add)
            }
            onRowPointerDown={(e, entry) =>
              beginRowPointerDrag(e, "local", entry)
            }
            sort={localSort}
            onSortCol={(col) => toggleSort(setLocalSort, col)}
            rows={localRows}
            dropActive={localDropActive}
            dropBadgeLabel={t("松开下载到本机当前目录")}
          />

          <SftpSortablePane
            zoneKind="remote"
            zoneRef={remoteZoneRef}
            icon={<Server size={13} color="var(--fs-accent)" />}
            title={activeProfile?.name || "SSH"}
            subtitle={t("服务器")}
            canonicalPath={remoteDir?.canonicalPath || ""}
            parentPath={
              remoteDir ? parentOfRemotePath(remoteDir.canonicalPath) : null
            }
            pathInput={remotePathInput}
            onChangePathInput={setRemotePathInput}
            onNavigatePath={(p) => void onLoadRemotePath(p)}
            onNavigateHome={() => void onLoadRemotePath("")}
            onRefresh={() =>
              void onLoadRemotePath(remoteDir?.canonicalPath || "")
            }
            onOpenMkdir={onOpenRemoteMkdir}
            loading={sftpLoading}
            onCancelLoading={() => void onCancelRemoteLoading()}
            filterText={remoteFilter}
            onChangeFilterText={setRemoteFilter}
            actionButtonLabel={t("下载到本机 ←")}
            actionDisabled={
              !sshSessionId ||
              !localDir?.canonicalPath ||
              selectedRemoteEntries.length === 0
            }
            onTriggerAction={() => {
              if (localDir?.canonicalPath) {
                onDownloadEntriesToLocal(
                  selectedRemoteEntries,
                  localDir.canonicalPath
                );
              }
            }}
            batchMode={remoteBatch}
            onToggleBatchMode={() => {
              setRemoteBatch((v) => !v);
              setRemoteSelected(new Set());
            }}
            selectedPaths={remoteSelected}
            onToggleRowSelection={(entry, add) =>
              toggleSelection(setRemoteSelected, entry, add)
            }
            onDoubleClickFile={async (entry) => {
              if (!sshSessionId) return;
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
              } catch (err) {
                onToast(t(String(err).replace(/^Error:\s*/i, "").trim()));
              }
            }}
            onRowPointerDown={(e, entry) =>
              beginRowPointerDrag(e, "remote", entry)
            }
            sort={remoteSort}
            onSortCol={(col) => toggleSort(setRemoteSort, col)}
            rows={remoteRows}
            nextCursor={remoteDir?.nextCursor}
            onLoadMore={() => {
              if (remoteDir?.nextCursor) {
                void onLoadRemotePath(
                  remoteDir.canonicalPath,
                  remoteDir.nextCursor
                );
              }
            }}
            dropActive={remoteDropActive}
            dropBadgeLabel={t("松开上传到当前目录")}
            html5DropHandlers={remoteHtml5Drop}
          />
        </div>

        <div
          style={{
            height: 32,
            padding: "0 14px",
            borderTop: "1px solid var(--fs-track)",
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            fontSize: 11,
            color: "var(--fs-muted)",
          }}
        >
          <span>
            {t("文件和文件夹可在双栏间拖放，也可从系统资源管理器拖入上传。")}
          </span>
          <span className="fs-mono">
            {`${localRows.length} / ${remoteRows.length} ${t("项")}`}
          </span>
        </div>
      </div>

      {pointerDrag?.active && (
        <div
          className="fs-drag-ghost-pill"
          style={{ left: pointerDrag.curX + 12, top: pointerDrag.curY + 12 }}
        >
          {pointerDrag.origin === "local" ? (
            <ArrowUpToLine size={12} color="var(--fs-accent)" />
          ) : (
            <ArrowDownToLine size={12} color="var(--fs-accent)" />
          )}
          <span>
            {pointerDrag.entries.length === 1
              ? pointerDrag.entries[0].name
              : `${pointerDrag.entries.length} ${t("项")}`}
          </span>
        </div>
      )}
    </div>
  );
};
