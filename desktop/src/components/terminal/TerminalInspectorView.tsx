import React, { useEffect, useRef, useState } from "react";
import {
  open as openFileDialog,
  save as saveFileDialog,
} from "@tauri-apps/plugin-dialog";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionGroup,
  ConnectionProfile,
  ForwardRuleInfo,
  RemoteTextSnapshot,
  ServerMetricsSnapshot,
  SftpDirListing,
  SftpEntry,
  TransferJobItem,
  WorkspaceTab,
} from "../../types";
import { WorkbenchConfirmAlert } from "../WorkbenchChrome";
import {
  createRemoteEditorTabDoc,
  type RemoteEditorTabDoc,
  RemoteTextEditorHost,
} from "./RemoteTextEditorHost";
import { SftpDualPaneManagerModal } from "./SftpDualPaneManagerModal";
import {
  buildUniqueRemoteCopyDest,
  getRemoteClipboard,
  joinLocalPath,
  joinRemotePath,
  sftpTransferQueue,
} from "./sftpTransferQueue";
import {
  type ForwardTemplateItem,
  type InspectorTopTab,
  TerminalConnectionToolsPanel,
} from "./TerminalConnectionToolsPanel";
import {
  type SftpNameEditModalState,
  TerminalSftpAndForwardModals,
} from "./TerminalSftpAndForwardModals";
import {
  type SftpContextMenuState,
  TerminalSftpBrowserPanel,
} from "./TerminalSftpBrowserPanel";

export interface TerminalInspectorPaneProps {
  activeTab?: WorkspaceTab;
  activeProfile?: ConnectionProfile;
  previewedProfile?: ConnectionProfile | null;
  groups: ConnectionGroup[];
  showTools: boolean;
  showSftp: boolean;
  sshMetrics: ServerMetricsSnapshot | null;
  sshFacts: Record<string, string>;
  onCloseTools: () => void;
  onConnectPreview: (profile: ConnectionProfile) => void;
  onEditProfile: (profile: ConnectionProfile) => void;
  onReconnectTab: (tab: WorkspaceTab) => void;
  onCloseTab: (tabId: string) => void;
  onRecordTransfer: (job: TransferJobItem) => void;
  onTopTabChange?: (tab: InspectorTopTab) => void;
  onToast: (msg: string) => void;
}

export const TerminalInspectorView: React.FC<TerminalInspectorPaneProps> = ({
  activeTab,
  activeProfile,
  previewedProfile,
  groups,
  showTools,
  showSftp,
  sshMetrics,
  sshFacts,
  onCloseTools,
  onConnectPreview,
  onEditProfile,
  onReconnectTab,
  onCloseTab,
  onRecordTransfer,
  onTopTabChange,
  onToast,
}) => {
  const { t } = useI18n();
  const [topTab, setTopTab] = useState<InspectorTopTab>("details");

  useEffect(() => {
    onTopTabChange?.(topTab);
  }, [topTab, onTopTabChange]);

  const isConnectedSsh = Boolean(
    activeTab &&
      activeTab.kind === "ssh" &&
      activeTab.connected &&
      activeTab.terminalSessionId
  );
  const sshSessionId = isConnectedSsh ? activeTab?.terminalSessionId : undefined;

  // Bind App.tsx's transfer sink so live progress & queue operations update topbar + TransferCenter
  useEffect(() => {
    sftpTransferQueue.setExternalSink(onRecordTransfer);
  }, [onRecordTransfer]);

  // 1:1 default split ratio: 0.64 when connected SSH, 0.50 otherwise
  const [toolsRatio, setToolsRatio] = useState(0.5);
  useEffect(() => {
    setToolsRatio(isConnectedSsh ? 0.64 : 0.5);
  }, [isConnectedSsh]);

  // Previewed saved profile secret reveal state
  const [revealedSecret, setRevealedSecret] = useState<string | null>(null);
  const [hasSavedSecret, setHasSavedSecret] = useState(false);

  // Metrics pause toggle (persists last metrics & bars visible while paused)
  const [metricsPaused, setMetricsPaused] = useState(false);

  // Port forwarding state & ForwardEditor modal
  const [forwards, setForwards] = useState<ForwardRuleInfo[]>([]);
  const [remoteForwardLocalPorts, setRemoteForwardLocalPorts] = useState<
    Record<number, number>
  >({});
  const [forwardTemplates, setForwardTemplates] = useState<
    ForwardTemplateItem[]
  >([]);
  const [showForwardModal, setShowForwardModal] = useState(false);
  const [fwdKind, setFwdKind] = useState<"local" | "remote" | "dynamic">(
    "local"
  );
  const [fwdIpv6, setFwdIpv6] = useState<"127.0.0.1" | "::1">("127.0.0.1");
  const [fwdLocalPort, setFwdLocalPort] = useState("");
  const [fwdTargetHost, setFwdTargetHost] = useState("127.0.0.1");
  const [fwdRemotePort, setFwdRemotePort] = useState("");
  const [fwdTemplateName, setFwdTemplateName] = useState("");
  const [fwdErr, setFwdErr] = useState<string | null>(null);

  // SFTP browser state & multi-file RemoteTextEditorHost
  const [remoteDir, setRemoteDir] = useState<SftpDirListing | null>(null);
  const [localDir, setLocalDir] = useState<SftpDirListing | null>(null);
  const [sftpLoading, setSftpLoading] = useState(false);
  const [selectedEntry, setSelectedEntry] = useState<SftpEntry | null>(null);
  const [editorDocs, setEditorDocs] = useState<RemoteEditorTabDoc[]>([]);
  const [activeEditorId, setActiveEditorId] = useState<string | null>(null);
  const openingRemotePathsRef = useRef<Set<string>>(new Set());
  const [nameEditModal, setNameEditModal] =
    useState<SftpNameEditModalState | null>(null);
  const [goToPathModal, setGoToPathModal] = useState<string | null>(null);
  const [confirmDeleteEntries, setConfirmDeleteEntries] = useState<
    SftpEntry[] | null
  >(null);
  const [sftpCtxMenu, setSftpCtxMenu] = useState<SftpContextMenuState | null>(
    null
  );
  const [expandedSftp, setExpandedSftp] = useState(false);
  const [pendingOverwrite, setPendingOverwrite] = useState<{
    conflicts: string[];
    proceed: () => void;
  } | null>(null);

  const isSshScope = Boolean(
    previewedProfile
      ? previewedProfile.kind === "ssh"
      : !activeTab || activeTab.kind === "ssh"
  );
  const effectiveShowSftp = showSftp && isSshScope;
  const sftpVisibleInSplit =
    effectiveShowSftp && (!showTools || topTab === "details");

  useEffect(() => {
    setRevealedSecret(null);
    setHasSavedSecret(false);
    if (!previewedProfile) return;
    void Backend.getProfileSecret(previewedProfile.id, "password")
      .then((sec) => setHasSavedSecret(Boolean(sec)))
      .catch(() => {});
  }, [previewedProfile?.id]);

  useEffect(() => {
    if (!sshSessionId || topTab !== "forwards") {
      setForwards([]);
      return;
    }
    const load = () => {
      void Backend.listForwards(sshSessionId)
        .then(setForwards)
        .catch(() => {});
    };
    load();
    const timer = setInterval(load, 2000);
    return () => clearInterval(timer);
  }, [sshSessionId, topTab]);

  const loadRemotePath = async (
    path: string,
    appendCursor?: string | null,
    highlightFileName?: string
  ) => {
    if (!sshSessionId) return;
    setSftpLoading(true);
    try {
      const dir = await Backend.sftpListDir(sshSessionId, path, appendCursor);
      setRemoteDir((prev) => {
        if (appendCursor && prev && prev.canonicalPath === dir.canonicalPath) {
          const seen = new Set(prev.entries.map((e) => e.path));
          return {
            canonicalPath: dir.canonicalPath,
            entries: [
              ...prev.entries,
              ...dir.entries.filter((e) => !seen.has(e.path)),
            ],
            nextCursor: dir.nextCursor,
          };
        }
        return dir;
      });
      if (highlightFileName) {
        const match = dir.entries.find((e) => e.name === highlightFileName);
        setSelectedEntry(match ?? null);
      } else if (!appendCursor) {
        setSelectedEntry(null);
      }
    } catch (e) {
      const msg = String(e);
      if (!msg.toLowerCase().includes("cancelled")) {
        onToast(msg);
      }
    } finally {
      setSftpLoading(false);
    }
  };

  const handleCancelRemoteLoading = async () => {
    if (!sshSessionId) return;
    await Backend.sftpCancelActive(sshSessionId).catch(() => {});
    setSftpLoading(false);
  };

  useEffect(() => {
    if (!sshSessionId) {
      setRemoteDir(null);
      setSelectedEntry(null);
      return;
    }
    if (showSftp) {
      void loadRemotePath("");
    }
  }, [sshSessionId, showSftp]);

  const hostName = activeProfile?.name || activeTab?.title || "SSH";
  const hostUserAddr = activeProfile
    ? `${activeProfile.user}@${activeProfile.host}`
    : hostName;
  const profileId = activeProfile?.id || "";

  const enqueueUploadEntriesNow = (entries: SftpEntry[], overwrite = false) => {
    if (!sshSessionId || !remoteDir) return;
    const targetRemoteDir = remoteDir.canonicalPath;
    let enqueued = 0;
    for (const entry of entries) {
      if (entry.kind === "symlink" || (entry.kind !== "file" && entry.kind !== "dir")) {
        continue;
      }
      enqueued += 1;
      const destRemotePath = joinRemotePath(targetRemoteDir, entry.name);
      sftpTransferQueue.enqueue({
        sessionId: sshSessionId,
        profileId,
        hostName,
        name: entry.name,
        remotePath: destRemotePath,
        localPath: entry.path,
        isDirectory: entry.kind === "dir",
        direction: "upload",
        sizeBytes: entry.size ?? undefined,
        overwrite,
        onComplete: () => {
          void loadRemotePath(targetRemoteDir);
        },
      });
    }
    if (enqueued === 0 && entries.length > 0) {
      onToast(t("只能上传普通文件或文件夹，不支持符号链接。"));
    } else if (enqueued > 0) {
      onToast(`${t("已加入上传队列")} (${enqueued})`);
    }
  };

  const enqueueUploadEntries = (entries: SftpEntry[]) => {
    if (!sshSessionId || !remoteDir) return;
    const valid = entries.filter(
      (e) => e.kind === "file" || e.kind === "dir"
    );
    const existingNames = new Set(remoteDir.entries.map((e) => e.name));
    const conflicts = valid
      .filter((e) => existingNames.has(e.name))
      .map((e) => e.name);
    if (conflicts.length > 0) {
      setPendingOverwrite({
        conflicts,
        proceed: () => enqueueUploadEntriesNow(entries, true),
      });
      return;
    }
    enqueueUploadEntriesNow(entries);
  };

  const handleUploadPicker = async () => {
    if (!sshSessionId || !remoteDir) return;
    const picked = await openFileDialog({ multiple: true });
    const paths = Array.isArray(picked)
      ? picked
      : typeof picked === "string"
      ? [picked]
      : [];
    if (paths.length === 0) return;
    const stats = await Backend.statLocalPaths(paths);
    enqueueUploadEntries(stats);
  };

  const handleDownloadSingleFile = async (entry: SftpEntry) => {
    if (!sshSessionId || entry.kind !== "file") return;
    const saveTo = await saveFileDialog({ defaultPath: entry.name });
    if (!saveTo) return;
    sftpTransferQueue.enqueue({
      sessionId: sshSessionId,
      profileId,
      hostName,
      name: entry.name,
      remotePath: entry.path,
      localPath: saveTo,
      isDirectory: false,
      direction: "download",
      sizeBytes: entry.size ?? undefined,
      onComplete: () => {
        onToast(t("文件下载完成"));
      },
    });
  };

  const enqueueDownloadEntriesToLocalDirNow = (
    entries: SftpEntry[],
    targetLocalDir: string
  ) => {
    if (!sshSessionId || !targetLocalDir) return;
    let count = 0;
    for (const entry of entries) {
      if (entry.kind !== "file" && entry.kind !== "dir") continue;
      count += 1;
      const isDir = entry.kind === "dir";
      const localPath = isDir
        ? targetLocalDir
        : joinLocalPath(targetLocalDir, entry.name);
      sftpTransferQueue.enqueue({
        sessionId: sshSessionId,
        profileId,
        hostName,
        name: entry.name,
        remotePath: entry.path,
        localPath,
        isDirectory: isDir,
        direction: "download",
        sizeBytes: entry.size ?? undefined,
        onComplete: () => {
          if (expandedSftp) {
            void Backend.listLocalDir(targetLocalDir)
              .then(setLocalDir)
              .catch(() => {});
          }
        },
      });
    }
    if (count > 0) {
      onToast(`${t("已加入下载队列")} (${count})`);
    }
  };

  const enqueueDownloadEntriesToLocalDir = (
    entries: SftpEntry[],
    targetLocalDir: string
  ) => {
    if (!sshSessionId || !targetLocalDir) return;
    if (localDir && localDir.canonicalPath === targetLocalDir) {
      const existingNames = new Set(localDir.entries.map((e) => e.name));
      const conflicts = entries
        .filter(
          (e) =>
            (e.kind === "file" || e.kind === "dir") && existingNames.has(e.name)
        )
        .map((e) => e.name);
      if (conflicts.length > 0) {
        setPendingOverwrite({
          conflicts,
          proceed: () =>
            enqueueDownloadEntriesToLocalDirNow(entries, targetLocalDir),
        });
        return;
      }
    }
    enqueueDownloadEntriesToLocalDirNow(entries, targetLocalDir);
  };

  const handleBatchDownloadPicker = async (entries: SftpEntry[]) => {
    if (!sshSessionId || entries.length === 0) return;
    if (entries.length === 1 && entries[0].kind === "file") {
      await handleDownloadSingleFile(entries[0]);
      return;
    }
    const pickedDir = await openFileDialog({ directory: true, multiple: false });
    if (typeof pickedDir !== "string") return;
    enqueueDownloadEntriesToLocalDir(entries, pickedDir);
  };

  const handlePasteRemoteClipboard = async (targetDir: string) => {
    const clip = getRemoteClipboard();
    if (!sshSessionId || !clip || clip.sessionId !== sshSessionId) return;
    try {
      const targetListing =
        remoteDir?.canonicalPath === targetDir
          ? remoteDir
          : await Backend.sftpListDir(sshSessionId, targetDir);
      const existingNames = new Set(targetListing.entries.map((e) => e.name));
      const sameDir = clip.sourceDir === targetListing.canonicalPath;

      for (const item of clip.items) {
        const destPath = buildUniqueRemoteCopyDest(
          targetListing.canonicalPath,
          item.name,
          item.kind,
          existingNames,
          sameDir
        );
        const destName = destPath.split("/").pop() || item.name;
        existingNames.add(destName);
        await Backend.sftpRemoteCopy(sshSessionId, item.path, destPath);
      }
      await loadRemotePath(remoteDir?.canonicalPath || targetDir);
      onToast(t("远端复制完成"));
    } catch (err) {
      onToast(String(err));
    }
  };

  const handleOpenRemoteText = (snap: RemoteTextSnapshot) => {
    if (!sshSessionId) return;
    const docId = `${sshSessionId}::${snap.path}`;
    setEditorDocs((prev) => {
      if (prev.some((d) => d.id === docId)) {
        return prev;
      }
      return [
        ...prev,
        createRemoteEditorTabDoc({
          sessionId: sshSessionId,
          hostDisplay: hostUserAddr,
          snap,
        }),
      ];
    });
    setActiveEditorId(docId);
  };

  const handleRequestOpenRemoteFile = async (remotePath: string) => {
    if (!sshSessionId) return;
    const docId = `${sshSessionId}::${remotePath}`;
    if (editorDocs.some((d) => d.id === docId)) {
      setActiveEditorId(docId);
      return;
    }
    if (openingRemotePathsRef.current.has(docId)) {
      return;
    }
    openingRemotePathsRef.current.add(docId);
    setSftpLoading(true);
    try {
      const snap = await Backend.sftpReadText(sshSessionId, remotePath);
      handleOpenRemoteText(snap);
    } catch (err) {
      const raw = String(err).replace(/^Error:\s*/i, "").trim();
      onToast(t(raw));
    } finally {
      openingRemotePathsRef.current.delete(docId);
      setSftpLoading(false);
    }
  };

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        flex: 1,
        minHeight: 0,
        background: "var(--fs-surface)",
      }}
      onClick={() => setSftpCtxMenu(null)}
    >
      {showTools && (
        <TerminalConnectionToolsPanel
          activeTab={activeTab}
          activeProfile={activeProfile}
          previewedProfile={previewedProfile}
          groups={groups}
          showSftp={sftpVisibleInSplit}
          toolsRatio={toolsRatio}
          topTab={topTab}
          onChangeTopTab={setTopTab}
          isConnectedSsh={isConnectedSsh}
          sshSessionId={sshSessionId}
          sshMetrics={sshMetrics}
          sshFacts={sshFacts}
          metricsPaused={metricsPaused}
          onToggleMetricsPaused={() => setMetricsPaused((v) => !v)}
          hasSavedSecret={hasSavedSecret}
          revealedSecret={revealedSecret}
          onSetRevealedSecret={setRevealedSecret}
          onClearSavedSecret={() => {
            setHasSavedSecret(false);
            setRevealedSecret(null);
          }}
          forwards={forwards}
          remoteForwardLocalPorts={remoteForwardLocalPorts}
          onSetForwards={setForwards}
          forwardTemplates={forwardTemplates}
          onDeleteForwardTemplate={(id) =>
            setForwardTemplates((prev) => prev.filter((x) => x.id !== id))
          }
          onOpenNewForwardModal={() => {
            setFwdErr(null);
            setFwdTargetHost("127.0.0.1");
            setShowForwardModal(true);
          }}
          onFillForwardTemplate={(tpl) => {
            setFwdKind("local");
            setFwdIpv6(tpl.ipv6 ? "::1" : "127.0.0.1");
            setFwdLocalPort(tpl.localPort);
            setFwdTargetHost(tpl.targetHost || (tpl.ipv6 ? "::1" : "127.0.0.1"));
            setFwdRemotePort(tpl.remotePort);
            setFwdTemplateName(tpl.name);
            setShowForwardModal(true);
          }}
          onLocateInSftp={(directory, fileName) => {
            setTopTab("details");
            void loadRemotePath(directory, null, fileName);
          }}
          onCloseTools={onCloseTools}
          onConnectPreview={onConnectPreview}
          onEditProfile={onEditProfile}
          onReconnectTab={onReconnectTab}
          onCloseTab={onCloseTab}
          onToast={onToast}
        />
      )}

      {showTools && sftpVisibleInSplit && (
        <div
          className="fs-row-divider"
          onDoubleClick={() => setToolsRatio(isConnectedSsh ? 0.64 : 0.5)}
          onMouseDown={(e) => {
            const startY = e.clientY;
            const startRatio = toolsRatio;
            const parentH =
              e.currentTarget.parentElement?.getBoundingClientRect().height ||
              600;
            const onMove = (ev: MouseEvent) => {
              const delta = (ev.clientY - startY) / parentH;
              setToolsRatio(Math.min(0.78, Math.max(0.24, startRatio + delta)));
            };
            const onUp = () => {
              window.removeEventListener("mousemove", onMove);
              window.removeEventListener("mouseup", onUp);
            };
            window.addEventListener("mousemove", onMove);
            window.addEventListener("mouseup", onUp);
          }}
        />
      )}

      {effectiveShowSftp && (
        <div
          style={{
            display: sftpVisibleInSplit ? "flex" : "none",
            flexDirection: "column",
            flex: 1,
            minHeight: 0,
          }}
        >
          <TerminalSftpBrowserPanel
            isConnectedSsh={isConnectedSsh}
            sshSessionId={sshSessionId}
            activeProfile={activeProfile}
            remoteDir={remoteDir}
            sftpLoading={sftpLoading}
            selectedEntry={selectedEntry}
            sftpCtxMenu={sftpCtxMenu}
            onSelectEntry={setSelectedEntry}
            onSetSftpCtxMenu={setSftpCtxMenu}
            onLoadRemotePath={(p, cur) => loadRemotePath(p, cur)}
            onCancelRemoteLoading={handleCancelRemoteLoading}
            onOpenGoToPath={setGoToPathModal}
            onOpenMkdir={() => setNameEditModal({ mode: "mkdir", value: "" })}
            onOpenRename={(entry) =>
              setNameEditModal({ mode: "rename", entry, value: entry.name })
            }
            onConfirmDelete={setConfirmDeleteEntries}
            onUpload={handleUploadPicker}
            onDropUploadEntries={enqueueUploadEntries}
            onDownload={handleDownloadSingleFile}
            onBatchDownload={handleBatchDownloadPicker}
            onPasteRemoteClipboard={handlePasteRemoteClipboard}
            onOpenRemoteText={handleOpenRemoteText}
            onRequestOpenRemoteFile={handleRequestOpenRemoteFile}
            onOpenExpandedSftp={() => {
              setExpandedSftp(true);
              void Backend.listLocalDir()
                .then(setLocalDir)
                .catch(() => {});
            }}
            onToast={onToast}
          />
        </div>
      )}

      <SftpDualPaneManagerModal
        open={expandedSftp}
        hasChildDialogOpen={Boolean(
          nameEditModal ||
            goToPathModal ||
            confirmDeleteEntries ||
            pendingOverwrite ||
            editorDocs.length > 0
        )}
        sshSessionId={sshSessionId}
        activeTab={activeTab}
        activeProfile={activeProfile}
        remoteDir={remoteDir}
        localDir={localDir}
        sftpLoading={sftpLoading}
        onSetLocalDir={setLocalDir}
        onLoadRemotePath={(p, cur) => loadRemotePath(p, cur)}
        onCancelRemoteLoading={handleCancelRemoteLoading}
        onOpenRemoteMkdir={() => setNameEditModal({ mode: "mkdir", value: "" })}
        onOpenLocalMkdir={() =>
          setNameEditModal({ mode: "localMkdir", value: "" })
        }
        onUploadEntriesToRemote={enqueueUploadEntries}
        onDownloadEntriesToLocal={enqueueDownloadEntriesToLocalDir}
        onOpenRemoteText={handleOpenRemoteText}
        onRequestOpenRemoteFile={handleRequestOpenRemoteFile}
        onClose={() => setExpandedSftp(false)}
        onToast={onToast}
      />

      <RemoteTextEditorHost
        docs={editorDocs}
        activeDocId={activeEditorId}
        onSelectDoc={setActiveEditorId}
        onUpdateDoc={(id, patch) =>
          setEditorDocs((prev) =>
            prev.map((d) => (d.id === id ? { ...d, ...patch } : d))
          )
        }
        onCloseDoc={(id) =>
          setEditorDocs((prev) => {
            const next = prev.filter((d) => d.id !== id);
            if (activeEditorId === id) {
              setActiveEditorId(next[next.length - 1]?.id ?? null);
            }
            return next;
          })
        }
        onCloseAllDocs={() => {
          setEditorDocs([]);
          setActiveEditorId(null);
        }}
        onToast={onToast}
      />

      <TerminalSftpAndForwardModals
        sshSessionId={sshSessionId}
        activeTab={activeTab}
        activeProfile={activeProfile}
        showForwardModal={showForwardModal}
        onCloseForwardModal={() => setShowForwardModal(false)}
        fwdKind={fwdKind}
        onChangeFwdKind={setFwdKind}
        fwdIpv6={fwdIpv6}
        onChangeFwdIpv6={setFwdIpv6}
        fwdLocalPort={fwdLocalPort}
        onChangeFwdLocalPort={setFwdLocalPort}
        fwdTargetHost={fwdTargetHost}
        onChangeFwdTargetHost={setFwdTargetHost}
        fwdRemotePort={fwdRemotePort}
        onChangeFwdRemotePort={setFwdRemotePort}
        fwdTemplateName={fwdTemplateName}
        onChangeFwdTemplateName={setFwdTemplateName}
        fwdErr={fwdErr}
        onSetFwdErr={setFwdErr}
        onSaveForwardTemplate={(tpl) =>
          setForwardTemplates((prev) => [...prev, tpl])
        }
        onRecordRemoteForwardLocalPort={(fid, lport) =>
          setRemoteForwardLocalPorts((prev) => ({ ...prev, [fid]: lport }))
        }
        onSetForwards={setForwards}
        remoteDir={remoteDir}
        localDir={localDir}
        onSetLocalDir={setLocalDir}
        goToPathModal={goToPathModal}
        onSetGoToPathModal={setGoToPathModal}
        nameEditModal={nameEditModal}
        onSetNameEditModal={setNameEditModal}
        confirmDeleteEntries={confirmDeleteEntries}
        onSetConfirmDeleteEntries={setConfirmDeleteEntries}
        onLoadRemotePath={(p) => loadRemotePath(p)}
        onToast={onToast}
      />
      {pendingOverwrite && (
        <WorkbenchConfirmAlert
          title={t("sftp.overwriteConfirmTitle")}
          message={
            pendingOverwrite.conflicts.length === 1
              ? t("sftp.overwriteConfirmSingle", pendingOverwrite.conflicts[0])
              : t(
                  "sftp.overwriteConfirmMulti",
                  pendingOverwrite.conflicts[0],
                  pendingOverwrite.conflicts.length
                )
          }
          confirmLabel={t("sftp.overwriteConfirmBtn")}
          danger
          onCancel={() => setPendingOverwrite(null)}
          onConfirm={() => {
            const fn = pendingOverwrite.proceed;
            setPendingOverwrite(null);
            fn();
          }}
        />
      )}
    </div>
  );
};

export const TerminalInspectorPane = TerminalInspectorView;
