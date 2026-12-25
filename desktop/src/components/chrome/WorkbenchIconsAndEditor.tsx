import React, { useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { createPortal } from "react-dom";
import {
  Activity,
  Archive,
  Briefcase,
  Cable,
  Castle,
  Check,
  ChevronDown,
  Cloud,
  Code2,
  Container,
  Cpu,
  Database,
  Folder,
  HardDrive,
  KeyRound,
  Layers,
  LockKeyhole,
  Monitor,
  Network,
  RadioTower,
  Router,
  SatelliteDish,
  Server,
  ShieldCheck,
  SquareTerminal,
  Star,
  Workflow,
} from "lucide-react";
import { useI18n } from "../../i18n";
import type {
  ConnectionGroup,
  ConnectionProfile,
  GroupIconKind,
  ServerIconPreset,
} from "../../types";

import { SyntaxCodeEditor } from "./SyntaxCodeEditor";
import type { SyntaxLanguage } from "./syntaxTokenizer";

/* ============================================================================
   SERVER ICONS, GROUP ICONS & CODE EDITOR
   ============================================================================ */

export const SERVER_ICON_PRESETS: {
  id: ServerIconPreset;
  titleKey: string;
}[] = [
  { id: "terminal", titleKey: "终端" },
  { id: "server", titleKey: "服务器" },
  { id: "database", titleKey: "数据库" },
  { id: "cloud", titleKey: "云主机" },
  { id: "container", titleKey: "容器" },
  { id: "cpu", titleKey: "计算节点" },
  { id: "hardDrive", titleKey: "存储" },
  { id: "network", titleKey: "网络" },
  { id: "router", titleKey: "网关" },
  { id: "bastion", titleKey: "堡垒机" },
  { id: "shieldCheck", titleKey: "安全节点" },
  { id: "lockKeyhole", titleKey: "隧道" },
  { id: "keyRound", titleKey: "密钥主机" },
  { id: "layers", titleKey: "集群" },
  { id: "workflow", titleKey: "流水线" },
  { id: "activity", titleKey: "监控" },
  { id: "squareCode", titleKey: "开发环境" },
  { id: "radioTower", titleKey: "边缘节点" },
  { id: "satelliteDish", titleKey: "中继" },
  { id: "cable", titleKey: "串口 / 专线" },
  { id: "desktop", titleKey: "远程桌面" },
];

export function defaultIconForProfile(
  kind:
    | ConnectionProfile["kind"]
    | "plugins"
    | "dockerExec"
    | "logStream"
    | "fileSql"
): ServerIconPreset {
  switch (kind) {
    case "dockerExec":
    case "kubernetes":
      return "container";
    case "database":
    case "mongodb":
    case "fileSql":
      return "database";
    case "s3":
      return "hardDrive";
    case "logStream":
      return "activity";
    case "redis":
    case "kafka":
    case "mqtt":
      return "layers";
    case "vectordb":
      return "cpu";
    case "rdp":
    case "vnc":
      return "desktop";
    case "serial":
      return "cable";
    case "mosh":
      return "radioTower";
    case "ssh":
      return "server";
    default:
      return "terminal";
  }
}

export const ServerIconGlyph: React.FC<{
  preset?: ServerIconPreset | string;
  size?: number;
}> = ({ preset = "terminal", size = 13 }) => {
  switch (preset) {
    case "server":
      return <Server size={size} />;
    case "database":
      return <Database size={size} />;
    case "cloud":
      return <Cloud size={size} />;
    case "container":
      return <Container size={size} />;
    case "cpu":
      return <Cpu size={size} />;
    case "hardDrive":
      return <HardDrive size={size} />;
    case "keyRound":
      return <KeyRound size={size} />;
    case "layers":
      return <Layers size={size} />;
    case "lockKeyhole":
      return <LockKeyhole size={size} />;
    case "network":
      return <Network size={size} />;
    case "radioTower":
      return <RadioTower size={size} />;
    case "router":
      return <Router size={size} />;
    case "satelliteDish":
      return <SatelliteDish size={size} />;
    case "shieldCheck":
      return <ShieldCheck size={size} />;
    case "squareCode":
      return <Code2 size={size} />;
    case "workflow":
      return <Workflow size={size} />;
    case "activity":
      return <Activity size={size} />;
    case "bastion":
      return <Castle size={size} />;
    case "cable":
      return <Cable size={size} />;
    case "desktop":
      return <Monitor size={size} />;
    default:
      return <SquareTerminal size={size} />;
  }
};

export const ServerIconBadge: React.FC<{
  preset?: ServerIconPreset | string | null;
}> = ({ preset }) => {
  const cls =
    preset === "terminal"
      ? "p-terminal"
      : preset === "database"
      ? "p-database"
      : preset === "server"
      ? "p-server"
      : preset
      ? "p-accent"
      : "p-muted";
  return (
    <span className={`fs-icon-badge ${cls}`} aria-hidden="true">
      <ServerIconGlyph preset={preset || "terminal"} size={12} />
    </span>
  );
};

export const GroupIconGlyph: React.FC<{
  icon?: GroupIconKind;
  size?: number;
}> = ({ icon = "folder", size = 12 }) => {
  switch (icon) {
    case "work":
      return <Briefcase size={size} color="var(--fs-accent)" />;
    case "network":
      return <Network size={size} color="var(--fs-accent)" />;
    case "archive":
      return <Archive size={size} color="var(--fs-accent)" />;
    case "favorite":
      return <Star size={size} color="var(--fs-accent)" />;
    case "filled":
      return (
        <Folder
          size={size}
          color="var(--fs-accent)"
          fill="var(--fs-accent)"
        />
      );
    default:
      return <Folder size={size} color="var(--fs-accent)" />;
  }
};

/** 1:1 ServerIconPicker with 5-column popover tray (ServerIconPicker.swift:38-144) */
export const ServerIconPicker: React.FC<{
  value: ServerIconPreset;
  onChange: (next: ServerIconPreset) => void;
}> = ({ value, onChange }) => {
  const { t } = useI18n();
  const [open, setOpen] = useState(false);
  const [pos, setPos] = useState<{ left: number; top: number } | null>(null);
  const btnRef = useRef<HTMLButtonElement | null>(null);
  const trayRef = useRef<HTMLDivElement | null>(null);
  const currentTitle =
    SERVER_ICON_PRESETS.find((p) => p.id === value)?.titleKey ?? "终端";

  useLayoutEffect(() => {
    if (!open || !btnRef.current) return;
    const update = () => {
      if (!btnRef.current) return;
      const rect = btnRef.current.getBoundingClientRect();
      const trayRect = trayRef.current?.getBoundingClientRect();
      const w = trayRect && trayRect.width > 0 ? trayRect.width : 348;
      const h = trayRect && trayRect.height > 0 ? trayRect.height : 318;
      const left = Math.max(8, Math.min(rect.left, window.innerWidth - w - 8));
      const spaceBelow = window.innerHeight - rect.bottom - 12;
      const openBelow = spaceBelow >= h || spaceBelow >= rect.top - 12;
      const top = openBelow
        ? Math.min(rect.bottom + 4, Math.max(8, window.innerHeight - h - 8))
        : Math.max(8, rect.top - h - 4);
      setPos({ left, top });
    };
    update();
    const raf = requestAnimationFrame(update);
    return () => cancelAnimationFrame(raf);
  }, [open]);

  useEffect(() => {
    if (!open) return;
    const onDown = (ev: MouseEvent) => {
      const target = ev.target as Node | null;
      if (
        target &&
        (btnRef.current?.contains(target) || trayRef.current?.contains(target))
      ) {
        return;
      }
      setOpen(false);
    };
    window.addEventListener("mousedown", onDown, true);
    return () => window.removeEventListener("mousedown", onDown, true);
  }, [open]);

  return (
    <>
      <button
        ref={btnRef}
        type="button"
        aria-label={t("连接图标")}
        className={`fs-dropdown-trigger ${open ? "open" : ""}`}
        onClick={() => setOpen((v) => !v)}
      >
        <ServerIconBadge preset={value} />
        <span className="fs-dropdown-label">{t(currentTitle)}</span>
        <ChevronDown size={11} color="var(--fs-accent)" strokeWidth={2.4} />
      </button>

      {open &&
        pos &&
        createPortal(
          <div
            ref={trayRef}
            style={{
              position: "fixed",
              left: pos.left,
              top: pos.top,
              zIndex: 430,
              padding: 12,
              background: "var(--fs-popup)",
              border: "1px solid var(--fs-edge)",
              borderRadius: 8,
              boxShadow: "var(--fs-shadow)",
              width: 348,
            }}
            onClick={(e) => e.stopPropagation()}
          >
            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 8,
                marginBottom: 9,
              }}
            >
              <ServerIconBadge preset={value} />
              <div style={{ flex: 1, lineHeight: 1.2 }}>
                <div style={{ fontSize: 10, color: "var(--fs-muted)" }}>
                  {t("侧栏预览")}
                </div>
                <div style={{ fontSize: 12, fontWeight: 600 }}>
                  {t(currentTitle)}
                </div>
              </div>
              <button
                type="button"
                className="fs-btn compact"
                onClick={() => setOpen(false)}
              >
                {t("common.done")}
              </button>
            </div>
            <div
              style={{
                display: "grid",
                gridTemplateColumns: "repeat(5, 1fr)",
                gap: 1,
                padding: 1,
                background: "var(--fs-track)",
                borderRadius: 6,
                overflow: "hidden",
              }}
            >
              {SERVER_ICON_PRESETS.map((item) => {
                const selected = item.id === value;
                return (
                  <button
                    key={item.id}
                    type="button"
                    onClick={() => {
                      onChange(item.id);
                      setOpen(false);
                    }}
                    style={{
                      position: "relative",
                      display: "flex",
                      flexDirection: "column",
                      alignItems: "center",
                      justifyContent: "center",
                      gap: 4,
                      height: 54,
                      border: selected
                        ? "1px solid var(--fs-accent)"
                        : "1px solid transparent",
                      background: selected
                        ? "var(--fs-selected)"
                        : "var(--fs-field)",
                      color: selected ? "var(--fs-ink)" : "var(--fs-muted)",
                      fontSize: 10.5,
                      fontWeight: selected ? 600 : 400,
                      cursor: "pointer",
                    }}
                  >
                    {selected && (
                      <span
                        style={{
                          position: "absolute",
                          top: 3,
                          right: 4,
                          color: "var(--fs-accent)",
                        }}
                      >
                        <Check size={9} />
                      </span>
                    )}
                    <ServerIconGlyph preset={item.id} size={18} />
                    <span>{t(item.titleKey)}</span>
                  </button>
                );
              })}
            </div>
          </div>,
          document.body
        )}
    </>
  );
};

export function buildGroupChoices(
  groups: ConnectionGroup[],
  excludeGroupId?: string
): { id: string; label: string; depth: number }[] {
  const byParent = new Map<string, ConnectionGroup[]>();
  for (const g of groups) {
    const key = g.parentId || "";
    const arr = byParent.get(key) || [];
    arr.push(g);
    byParent.set(key, arr);
  }
  for (const arr of byParent.values()) {
    arr.sort((a, b) => a.name.localeCompare(b.name));
  }
  const out: { id: string; label: string; depth: number }[] = [];
  const visit = (parentId: string, prefix: string, depth: number) => {
    if (depth >= 8) return;
    for (const g of byParent.get(parentId) || []) {
      if (g.id === excludeGroupId) continue;
      const path = prefix ? `${prefix} / ${g.name}` : g.name;
      out.push({ id: g.id, label: path, depth });
      visit(g.id, path, depth + 1);
    }
  };
  visit("", "", 0);
  return out;
}

export const LineNumberedCodeEditor: React.FC<{
  value: string;
  onChange?: (next: string) => void;
  language?: SyntaxLanguage;
  readOnly?: boolean;
  enableFolding?: boolean;
  foldCommand?: { action: "collapseAll" | "expandAll"; seq: number } | null;
  kafkaJsonLiterals?: boolean;
  placeholder?: string;
  minHeight?: number;
  maxHeight?: number;
  style?: React.CSSProperties;
  textareaRef?: React.RefObject<HTMLTextAreaElement | null>;
  onKeyDown?: (e: React.KeyboardEvent<HTMLTextAreaElement>) => void;
  onContextMenu?: (e: React.MouseEvent<HTMLElement>) => void;
  onCursorChange?: (info: {
    line: number;
    column: number;
    totalLines: number;
    selectionStart: number;
    selectionEnd: number;
  }) => void;
}> = (props) => <SyntaxCodeEditor {...props} />;
