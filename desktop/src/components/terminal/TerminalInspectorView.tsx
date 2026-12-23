import React, { useEffect, useState } from "react";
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
import {
  TerminalConnectionToolsPanel,
  type ForwardTemplateItem,
} from "./TerminalConnectionToolsPanel";
import {
  TerminalSftpAndForwardModals,
  type SftpNameEditModalState,
} from "./TerminalSftpAndForwardModals";
import {
  TerminalSftpBrowserPanel,
  type SftpContextMenuState,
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
  onToast,
}) => {
  const { t } = useI18n();
  const [topTab, setTopTab] = useState<"details" | "forwards">("details");

  const isConnectedSsh = Boolean(
    activeTab &&
      activeTab.kind === "ssh" &&
      activeTab.connected &&
      activeTab.terminalSessionId
  );
  const sshSessionId = isConnectedSsh ? activeTab?.terminalSessionId : undefined;

  // 1:1 default split ratio: 0.64 when connected SSH, 0.50 otherwise (WorkbenchInspector.swift)
  const [toolsRatio, setToolsRatio] = useState(0.5);
  useEffect(() => {
    setToolsRatio(isConnectedSsh ? 0.64 : 0.5);
  }, [isConnectedSsh]);

  // Previewed saved profile secret reveal state
  const [revealedSecret, setRevealedSecret] = useState<string | null>(null);
  const [hasSavedSecret, setHasSavedSecret] = useState(false);

  // Metrics pause toggle
  const [metricsPaused, setMetricsPaused] = useState(false);

  // Port forwarding state & 1:1 ForwardEditor modal (width: 400px)
  const [forwards, setForwards] = useState<ForwardRuleInfo[]>([]);
  const [forwardTemplates, setForwardTemplates] = useState<
    ForwardTemplateItem[]
  >([]);
  const [showForwardModal, setShowForwardModal] = useState(false);
  const [fwdKind, setFwdKind] = useState<"local" | "remote" | "dynamic">(
    "local"
  );
  const [fwdIpv6, setFwdIpv6] = useState<"127.0.0.1" | "::1">("127.0.0.1");
  const [fwdLocalPort, setFwdLocalPort] = useState("");
  const [fwdRemotePort, setFwdRemotePort] = useState("");
  const [fwdTemplateName, setFwdTemplateName] = useState("");
  const [fwdErr, setFwdErr] = useState<string | null>(null);

  // SFTP browser state & 1:1 sheets (RemotePanels.swift)
  const [remoteDir, setRemoteDir] = useState<SftpDirListing | null>(null);
  const [localDir, setLocalDir] = useState<SftpDirListing | null>(null);
  const [sftpLoading, setSftpLoading] = useState(false);
  const [selectedEntry, setSelectedEntry] = useState<SftpEntry | null>(null);
  const [editingRemoteText, setEditingRemoteText] =
    useState<RemoteTextSnapshot | null>(null);
  const [nameEditModal, setNameEditModal] =
    useState<SftpNameEditModalState | null>(null);
  const [goToPathModal, setGoToPathModal] = useState<string | null>(null);
  const [confirmDeleteEntry, setConfirmDeleteEntry] =
    useState<SftpEntry | null>(null);
  const [sftpCtxMenu, setSftpCtxMenu] = useState<SftpContextMenuState | null>(
    null
  );
  const [expandedSftp, setExpandedSftp] = useState(false);
  const [remoteFilter, setRemoteFilter] = useState("");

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

  const loadRemotePath = async (path: string) => {
    if (!sshSessionId) return;
    setSftpLoading(true);
    try {
      const dir = await Backend.sftpListDir(sshSessionId, path);
      setRemoteDir(dir);
      setSelectedEntry(null);
    } catch (e) {
      onToast(String(e));
    } finally {
      setSftpLoading(false);
    }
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

  const handleUpload = async () => {
    if (!sshSessionId || !remoteDir) return;
    const picked = await openFileDialog({ multiple: true });
    const files = Array.isArray(picked)
      ? picked
      : typeof picked === "string"
      ? [picked]
      : [];
    for (const localPath of files) {
      const baseName = localPath.split(/[\\/]/).pop() || "upload.bin";
      const remotePath =
        remoteDir.canonicalPath === "/"
          ? `/${baseName}`
          : `${remoteDir.canonicalPath}/${baseName}`;
      const jobId = `tr-${Date.now()}-${Math.random()}`;
      const hostName = activeProfile?.name || activeTab?.title || "SSH";
      const profileId = activeProfile?.id || "";
      onRecordTransfer({
        id: jobId,
        profileId,
        hostName,
        name: baseName,
        remotePath,
        localPath,
        direction: "upload",
        state: "running",
        startedAt: Date.now(),
      });
      try {
        await Backend.sftpUpload(sshSessionId, localPath, remotePath);
        onRecordTransfer({
          id: jobId,
          profileId,
          hostName,
          name: baseName,
          remotePath,
          localPath,
          direction: "upload",
          state: "completed",
          startedAt: Date.now(),
        });
      } catch (e) {
        onRecordTransfer({
          id: jobId,
          profileId,
          hostName,
          name: baseName,
          remotePath,
          localPath,
          direction: "upload",
          state: "failed",
          error: String(e),
          startedAt: Date.now(),
        });
      }
    }
    if (files.length > 0) {
      await loadRemotePath(remoteDir.canonicalPath);
      onToast(t("文件上传完成"));
    }
  };

  const handleDownload = async (entry: SftpEntry) => {
    if (!sshSessionId || entry.kind !== "file") return;
    const saveTo = await saveFileDialog({ defaultPath: entry.name });
    if (!saveTo) return;
    const jobId = `tr-${Date.now()}`;
    const hostName = activeProfile?.name || activeTab?.title || "SSH";
    const profileId = activeProfile?.id || "";
    onRecordTransfer({
      id: jobId,
      profileId,
      hostName,
      name: entry.name,
      remotePath: entry.path,
      localPath: saveTo,
      direction: "download",
      state: "running",
      startedAt: Date.now(),
    });
    try {
      await Backend.sftpDownload(sshSessionId, entry.path, saveTo);
      onRecordTransfer({
        id: jobId,
        profileId,
        hostName,
        name: entry.name,
        remotePath: entry.path,
        localPath: saveTo,
        direction: "download",
        state: "completed",
        startedAt: Date.now(),
      });
      onToast(t("文件下载完成"));
    } catch (e) {
      onRecordTransfer({
        id: jobId,
        profileId,
        hostName,
        name: entry.name,
        remotePath: entry.path,
        localPath: saveTo,
        direction: "download",
        state: "failed",
        error: String(e),
        startedAt: Date.now(),
      });
      onToast(String(e));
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
          showSftp={showSftp}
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
          onSetForwards={setForwards}
          forwardTemplates={forwardTemplates}
          onDeleteForwardTemplate={(id) =>
            setForwardTemplates((prev) => prev.filter((x) => x.id !== id))
          }
          onOpenNewForwardModal={() => {
            setFwdErr(null);
            setShowForwardModal(true);
          }}
          onFillForwardTemplate={(tpl) => {
            setFwdKind("local");
            setFwdIpv6(tpl.ipv6 ? "::1" : "127.0.0.1");
            setFwdLocalPort(tpl.localPort);
            setFwdRemotePort(tpl.remotePort);
            setFwdTemplateName(tpl.name);
            setShowForwardModal(true);
          }}
          onCloseTools={onCloseTools}
          onConnectPreview={onConnectPreview}
          onEditProfile={onEditProfile}
          onReconnectTab={onReconnectTab}
          onCloseTab={onCloseTab}
          onToast={onToast}
        />
      )}

      {showTools && showSftp && (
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

      {showSftp && (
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
          onLoadRemotePath={loadRemotePath}
          onOpenGoToPath={setGoToPathModal}
          onOpenMkdir={() => setNameEditModal({ mode: "mkdir", value: "" })}
          onOpenRename={(entry) =>
            setNameEditModal({ mode: "rename", entry, value: entry.name })
          }
          onConfirmDelete={setConfirmDeleteEntry}
          onUpload={handleUpload}
          onDownload={handleDownload}
          onOpenRemoteText={setEditingRemoteText}
          onOpenExpandedSftp={() => {
            setExpandedSftp(true);
            void Backend.listLocalDir()
              .then(setLocalDir)
              .catch(() => {});
          }}
          onToast={onToast}
        />
      )}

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
        fwdRemotePort={fwdRemotePort}
        onChangeFwdRemotePort={setFwdRemotePort}
        fwdTemplateName={fwdTemplateName}
        onChangeFwdTemplateName={setFwdTemplateName}
        fwdErr={fwdErr}
        onSetFwdErr={setFwdErr}
        onSaveForwardTemplate={(tpl) =>
          setForwardTemplates((prev) => [...prev, tpl])
        }
        onSetForwards={setForwards}
        remoteDir={remoteDir}
        localDir={localDir}
        onSetLocalDir={setLocalDir}
        goToPathModal={goToPathModal}
        onSetGoToPathModal={setGoToPathModal}
        nameEditModal={nameEditModal}
        onSetNameEditModal={setNameEditModal}
        confirmDeleteEntry={confirmDeleteEntry}
        onSetConfirmDeleteEntry={setConfirmDeleteEntry}
        editingRemoteText={editingRemoteText}
        onSetEditingRemoteText={setEditingRemoteText}
        expandedSftp={expandedSftp}
        onSetExpandedSftp={setExpandedSftp}
        remoteFilter={remoteFilter}
        onSetRemoteFilter={setRemoteFilter}
        onLoadRemotePath={loadRemotePath}
        onDownload={handleDownload}
        onToast={onToast}
      />
    </div>
  );
};

export const TerminalInspectorPane = TerminalInspectorView;
