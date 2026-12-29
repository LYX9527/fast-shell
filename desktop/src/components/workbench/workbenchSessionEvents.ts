import { useEffect } from "react";
import { Backend } from "../../api";
import { createEmptyApiRequest } from "../ApiWorkbenchPane";
import { defaultIconForProfile } from "../WorkbenchChrome";
import type {
  ConnectionProfile,
  LogStreamSourceSpec,
  PaneSlot,
  SavedWorkspaceEntry,
  SavedWorkspaceLayout,
  WorkbenchLayoutMode,
  WorkspaceTab,
} from "../../types";

type ExtendedWorkspaceEntry = Omit<SavedWorkspaceEntry, "kind"> & {
  kind: WorkspaceTab["kind"];
  logStreamSource?: LogStreamSourceSpec;
  initialFilePaths?: string[];
  dockerContainerId?: string;
  dockerSocket?: string;
  shellOverride?: string;
  driverCategory?: "database" | "messaging";
};

export function buildRestoredWorkspaceTabs(
  ws: SavedWorkspaceLayout,
  profiles: ConnectionProfile[],
  t: (key: string, ...args: Array<string | number>) => string
): {
  restored: WorkspaceTab[];
  nextActive: Record<PaneSlot, string>;
} {
  const restored: WorkspaceTab[] = [];
  let seq = 0;
  for (const rawEntry of ws.entries) {
    const entry = rawEntry as unknown as ExtendedWorkspaceEntry;
    let pane: PaneSlot = ws.mode === "single" ? "left" : entry.pane;
    if (
      !ws.splitTree &&
      (ws.mode === "split" || ws.mode === "splitVertical") &&
      (pane === "bottomLeft" || pane === "bottomRight")
    ) {
      pane = "right";
    }
    const id = `tab-ws-${Date.now()}-${seq++}`;
    if (entry.kind === "localTerminal") {
      restored.push({
        id,
        title: entry.title || t("wb.localTerminal"),
        kind: "localTerminal",
        pane,
        icon: "terminal",
        shellOverride: entry.shellOverride,
        connected: true,
      });
    } else if (entry.kind === "plugins") {
      restored.push({
        id: "tab-plugins",
        title: t("wb.pluginManager"),
        kind: "plugins",
        pane,
        driverCategory: entry.driverCategory || "database",
        connected: true,
      });
    } else if (entry.kind === "api") {
      const baseReq = createEmptyApiRequest(entry.title || t("未命名请求"));
      const req = entry.apiRequest
        ? {
            ...baseReq,
            ...entry.apiRequest,
            id: entry.apiRequest.id || baseReq.id,
            name: entry.apiRequest.name || entry.title || t("未命名请求"),
          }
        : baseReq;
      restored.push({
        id: `tab-api-${req.id}-${seq}`,
        title: req.name || entry.title || t("未命名请求"),
        kind: "api",
        pane,
        apiRequest: req,
        connected: true,
      });
    } else if (entry.kind === "fileSql") {
      restored.push({
        id: `tab-filesql-${Date.now()}-${seq}`,
        title: entry.title || t("filesql.title"),
        kind: "fileSql",
        pane,
        icon: "database",
        initialFilePaths: entry.initialFilePaths || [],
        connected: true,
      });
    } else if (entry.kind === "logStream") {
      restored.push({
        id: `tab-log-${Date.now()}-${seq}`,
        title: entry.title || entry.logStreamSource?.title || "Log Stream",
        kind: "logStream",
        pane,
        icon: "activity",
        logStreamSource: entry.logStreamSource,
        connected: true,
      });
    } else if (entry.kind === "dockerExec") {
      const found = entry.profileId
        ? profiles.find((p) => p.id === entry.profileId)
        : undefined;
      restored.push({
        id: `tab-docker-${entry.dockerContainerId || "exec"}-${seq}`,
        title: entry.title || "Docker Exec",
        kind: "dockerExec",
        pane,
        profileId: found?.id ?? entry.profileId,
        icon: "container",
        dockerContainerId: entry.dockerContainerId,
        dockerSocket: entry.dockerSocket,
        connected: false,
        unconfirmedRestore: true,
      });
    } else if (entry.profileId) {
      const found = profiles.find((p) => p.id === entry.profileId);
      if (found) {
        restored.push({
          id,
          title: found.name,
          kind: found.kind,
          pane,
          profileId: found.id,
          icon: found.icon || defaultIconForProfile(found.kind),
          connected: false,
          unconfirmedRestore: true,
          lastRemoteDirectory: entry.remoteDirectory,
        });
      }
    }
  }

  const nextActive: Record<PaneSlot, string> = {
    left: "",
    right: "",
    bottomLeft: "",
    bottomRight: "",
  };
  const paneIds = new Set<PaneSlot>([
    "left",
    "right",
    "bottomLeft",
    "bottomRight",
    ...restored.map((x) => x.pane),
  ]);
  for (const p of paneIds) {
    const first =
      ws.mode === "single" ? restored[0] : restored.find((x) => x.pane === p);
    nextActive[p] = first?.id ?? "";
  }
  return { restored, nextActive };
}

export function useWorkbenchSessionEvents(params: {
  layoutMode: WorkbenchLayoutMode;
  focusedPane: PaneSlot;
  setTabs: React.Dispatch<React.SetStateAction<WorkspaceTab[]>>;
  appendTabToPane: (
    newTab: WorkspaceTab,
    forceMode?: WorkbenchLayoutMode
  ) => void;
  onToast: (msg: string) => void;
}) {
  const { layoutMode, focusedPane, setTabs, appendTabToPane, onToast } = params;

  useEffect(() => {
    const onTerminalCwd = (ev: Event) => {
      const detail = (ev as CustomEvent).detail as
        | {
            tabId?: string;
            sessionId?: number;
            cwd?: string;
            path?: string;
            remoteDirectory?: string;
          }
        | undefined;
      if (!detail) return;
      const dir = detail.cwd ?? detail.remoteDirectory ?? detail.path;
      if (!dir) return;
      setTabs((prev) =>
        prev.map((tb) =>
          (detail.tabId && tb.id === detail.tabId) ||
          (detail.sessionId !== undefined &&
            tb.terminalSessionId === detail.sessionId)
            ? { ...tb, lastRemoteDirectory: dir }
            : tb
        )
      );
    };

    const onOpenDockerExec = (ev: Event) => {
      const detail = (ev as CustomEvent).detail as
        | {
            sshSessionId?: number;
            sessionId?: number;
            parentSessionId?: number;
            containerId?: string;
            containerName?: string;
            socket?: string;
            streamId?: number;
            dockerStreamId?: number;
            profileId?: string;
          }
        | undefined;
      if (!detail || !detail.containerId) return;
      const sshSid =
        detail.sshSessionId ?? detail.sessionId ?? detail.parentSessionId;
      const containerId = detail.containerId;
      const containerName =
        detail.containerName || containerId.slice(0, 12) || "container";
      const socket = detail.socket || "system";

      const launch = async () => {
        try {
          let streamId = detail.streamId ?? detail.dockerStreamId;
          if (!streamId && sshSid) {
            streamId = await Backend.dockerOpenStream(
              sshSid,
              containerId,
              socket,
              true,
              28,
              100
            );
          }
          const pane = layoutMode === "single" ? "left" : focusedPane;
          appendTabToPane({
            id: `tab-docker-${containerId}-${Date.now()}`,
            title: `Docker Exec：${containerName}`,
            kind: "dockerExec",
            pane,
            profileId: detail.profileId,
            icon: "container",
            connected: true,
            terminalSessionId: streamId,
            dockerContainerId: containerId,
            dockerSocket: socket,
            dockerParentSessionId: sshSid,
          });
        } catch (err) {
          onToast(String(err));
        }
      };
      void launch();
    };

    window.addEventListener("fastshell:terminal-cwd", onTerminalCwd);
    window.addEventListener("fastshell:open-docker-exec", onOpenDockerExec);
    return () => {
      window.removeEventListener("fastshell:terminal-cwd", onTerminalCwd);
      window.removeEventListener(
        "fastshell:open-docker-exec",
        onOpenDockerExec
      );
    };
  }, [layoutMode, focusedPane, setTabs, appendTabToPane, onToast]);
}
