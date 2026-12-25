import { useEffect } from "react";
import { Backend } from "../../api";
import { createEmptyApiRequest } from "../ApiWorkbenchPane";
import { defaultIconForProfile } from "../WorkbenchChrome";
import type {
  ConnectionProfile,
  PaneSlot,
  SavedWorkspaceLayout,
  WorkbenchLayoutMode,
  WorkspaceTab,
} from "../../types";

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
  for (const entry of ws.entries) {
    let pane: PaneSlot = ws.mode === "single" ? "left" : entry.pane;
    if (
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
        connected: true,
      });
    } else if (entry.kind === "plugins") {
      restored.push({
        id: "tab-plugins",
        title: t("wb.pluginManager"),
        kind: "plugins",
        pane,
        driverCategory: "database",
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
  for (const p of [
    "left",
    "right",
    "bottomLeft",
    "bottomRight",
  ] as PaneSlot[]) {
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
