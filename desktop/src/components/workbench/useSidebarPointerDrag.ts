import React, { useRef, useState } from "react";
import {
  Cable,
  Container,
  Cpu,
  Database,
  HardDrive,
  Layers,
  Monitor,
  Radio,
  RadioTower,
  Server,
  SquareTerminal,
} from "lucide-react";
import { Backend } from "../../api";
import type {
  ConnectionFilterValue,
  ConnectionGroup,
  ConnectionProfile,
} from "../../types";
import { canMoveGroupToParent } from "./workbenchHelpers";

export interface SidebarPointerDragState {
  kind: "profile" | "group";
  id: string;
  label: string;
  iconPreset?: string;
  groupIcon?: ConnectionGroup["icon"];
  x: number;
  y: number;
  dropTarget:
    | { kind: "group"; groupId: string }
    | { kind: "ungrouped" }
    | { kind: "top" }
    | null;
}

export function buildSidebarFilterChoices(
  t: (key: string, ...args: Array<string | number>) => string
): {
  id: ConnectionFilterValue;
  label: string;
  icon: React.ReactNode;
  sep?: boolean;
}[] {
  return [
    {
      id: "ssh",
      label: t("SSH 服务器"),
      icon: React.createElement(SquareTerminal, { size: 12 }),
      sep: true,
    },
    {
      id: "rdp",
      label: t("远程桌面 (RDP)"),
      icon: React.createElement(Monitor, { size: 12 }),
    },
    {
      id: "postgres",
      label: "PostgreSQL",
      icon: React.createElement(Database, { size: 12 }),
    },
    {
      id: "mysql",
      label: "MySQL",
      icon: React.createElement(Database, { size: 12 }),
    },
    {
      id: "mariadb",
      label: "MariaDB",
      icon: React.createElement(Database, { size: 12 }),
    },
    {
      id: "sqlite",
      label: "SQLite",
      icon: React.createElement(Database, { size: 12 }),
    },
    {
      id: "sqlserver",
      label: "SQL Server",
      icon: React.createElement(Database, { size: 12 }),
    },
    {
      id: "oracle",
      label: "Oracle",
      icon: React.createElement(Database, { size: 12 }),
    },
    {
      id: "clickhouse",
      label: "ClickHouse",
      icon: React.createElement(Database, { size: 12 }),
    },
    {
      id: "dm",
      label: t("达梦 DM8"),
      icon: React.createElement(Database, { size: 12 }),
    },
    {
      id: "kingbase",
      label: t("人大金仓 KingbaseES"),
      icon: React.createElement(Database, { size: 12 }),
    },
    {
      id: "mongodb",
      label: "MongoDB",
      icon: React.createElement(Database, { size: 12 }),
    },
    {
      id: "kubernetes",
      label: "Kubernetes",
      icon: React.createElement(Container, { size: 12 }),
      sep: true,
    },
    {
      id: "s3",
      label: t("s3.kindTitle"),
      icon: React.createElement(HardDrive, { size: 12 }),
    },
    {
      id: "vdb:milvus",
      label: `Milvus（${t("向量库")}）`,
      icon: React.createElement(Cpu, { size: 12 }),
    },
    {
      id: "vdb:qdrant",
      label: `Qdrant（${t("向量库")}）`,
      icon: React.createElement(Cpu, { size: 12 }),
    },
    {
      id: "vdb:weaviate",
      label: `Weaviate（${t("向量库")}）`,
      icon: React.createElement(Cpu, { size: 12 }),
    },
    {
      id: "vdb:pgvector",
      label: `pgvector（${t("向量库")}）`,
      icon: React.createElement(Cpu, { size: 12 }),
    },
    {
      id: "vdb:elasticsearch",
      label: `Elasticsearch（${t("向量库")}）`,
      icon: React.createElement(Cpu, { size: 12 }),
    },
    {
      id: "vdb:chroma",
      label: `Chroma（${t("向量库")}）`,
      icon: React.createElement(Cpu, { size: 12 }),
    },
    {
      id: "vdb:pinecone",
      label: `Pinecone（${t("向量库")}）`,
      icon: React.createElement(Cpu, { size: 12 }),
    },
    {
      id: "redis",
      label: "Redis",
      icon: React.createElement(Server, { size: 12 }),
    },
    {
      id: "mqtt",
      label: "MQTT",
      icon: React.createElement(Radio, { size: 12 }),
    },
    {
      id: "kafka",
      label: "Kafka",
      icon: React.createElement(Layers, { size: 12 }),
    },
    {
      id: "telnet",
      label: "Telnet",
      icon: React.createElement(SquareTerminal, { size: 12 }),
    },
    {
      id: "serial",
      label: t("串口"),
      icon: React.createElement(Cable, { size: 12 }),
    },
    {
      id: "mosh",
      label: "Mosh",
      icon: React.createElement(RadioTower, { size: 12 }),
    },
    {
      id: "vnc",
      label: "VNC",
      icon: React.createElement(Monitor, { size: 12 }),
    },
  ];
}

export function useSidebarPointerDrag(params: {
  profiles: ConnectionProfile[];
  groups: ConnectionGroup[];
  onSetProfiles: React.Dispatch<React.SetStateAction<ConnectionProfile[]>>;
  onSetGroups: React.Dispatch<React.SetStateAction<ConnectionGroup[]>>;
  onRevealGroup: (groupId: string) => void;
  onToast: (msg: string) => void;
}) {
  const {
    profiles,
    groups,
    onSetProfiles,
    onSetGroups,
    onRevealGroup,
    onToast,
  } = params;
  const suppressClickRef = useRef(false);
  const [dragState, setDragState] = useState<SidebarPointerDragState | null>(
    null
  );

  const isDropValid = (
    itemKind: "profile" | "group",
    itemId: string,
    target: SidebarPointerDragState["dropTarget"]
  ): boolean => {
    if (!target) return false;
    if (itemKind === "profile") {
      const prof = profiles.find((p) => p.id === itemId);
      if (!prof) return false;
      const curGroupId =
        prof.groupId && groups.some((g) => g.id === prof.groupId)
          ? prof.groupId
          : null;
      if (target.kind === "group") return curGroupId !== target.groupId;
      return curGroupId !== null;
    }
    if (target.kind === "ungrouped") return false;
    const targetParentId = target.kind === "group" ? target.groupId : null;
    return canMoveGroupToParent(groups, itemId, targetParentId, 8);
  };

  const commitSidebarDrop = async (finalDrag: SidebarPointerDragState) => {
    const target = finalDrag.dropTarget;
    if (!target || !isDropValid(finalDrag.kind, finalDrag.id, target)) return;
    try {
      if (finalDrag.kind === "profile") {
        const prof = profiles.find((p) => p.id === finalDrag.id);
        if (!prof) return;
        const nextGroupId = target.kind === "group" ? target.groupId : null;
        const nextGroupName = nextGroupId
          ? groups.find((g) => g.id === nextGroupId)?.name || ""
          : "";
        const updated: ConnectionProfile = {
          ...prof,
          groupId: nextGroupId,
          group: nextGroupName,
        };
        const nextList = await Backend.saveProfile(updated);
        onSetProfiles(nextList);
        if (nextGroupId) onRevealGroup(nextGroupId);
      } else {
        const nextParentId = target.kind === "group" ? target.groupId : null;
        const nextGroups = groups.map((g) =>
          g.id === finalDrag.id ? { ...g, parentId: nextParentId } : g
        );
        onSetGroups(nextGroups);
        await Backend.saveGroups(nextGroups);
        if (nextParentId) onRevealGroup(nextParentId);
      }
    } catch (err) {
      onToast(String(err));
    }
  };

  const startPointerDrag = (
    e: React.MouseEvent,
    init: Omit<SidebarPointerDragState, "x" | "y" | "dropTarget">
  ) => {
    if (e.button !== 0) return;
    const startX = e.clientX;
    const startY = e.clientY;
    let active = false;
    let latest: SidebarPointerDragState | null = null;

    const resolveDropTarget = (
      cx: number,
      cy: number
    ): SidebarPointerDragState["dropTarget"] => {
      const hit = document.elementFromPoint(cx, cy);
      const zone = hit?.closest(
        "[data-sidebar-drop-kind]"
      ) as HTMLElement | null;
      if (!zone) return null;
      const kind = zone.dataset.sidebarDropKind;
      let candidate: SidebarPointerDragState["dropTarget"] = null;
      if (kind === "group" && zone.dataset.sidebarDropId) {
        candidate = { kind: "group", groupId: zone.dataset.sidebarDropId };
      } else if (kind === "ungrouped") {
        candidate = { kind: "ungrouped" };
      } else if (kind === "top") {
        candidate = { kind: "top" };
      }
      return isDropValid(init.kind, init.id, candidate) ? candidate : null;
    };

    const onMove = (ev: MouseEvent) => {
      if (!active && Math.hypot(ev.clientX - startX, ev.clientY - startY) < 6) {
        return;
      }
      active = true;
      suppressClickRef.current = true;
      latest = {
        ...init,
        x: ev.clientX,
        y: ev.clientY,
        dropTarget: resolveDropTarget(ev.clientX, ev.clientY),
      };
      setDragState(latest);
    };

    const onUp = () => {
      window.removeEventListener("mousemove", onMove);
      window.removeEventListener("mouseup", onUp);
      if (active && latest) {
        setDragState(null);
        void commitSidebarDrop(latest);
        setTimeout(() => {
          suppressClickRef.current = false;
        }, 0);
      }
    };

    window.addEventListener("mousemove", onMove);
    window.addEventListener("mouseup", onUp);
  };

  return {
    dragState,
    suppressClickRef,
    startPointerDrag,
  };
}
