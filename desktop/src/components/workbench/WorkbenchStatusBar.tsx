import React, { useEffect, useLayoutEffect, useRef, useState } from "react";
import {
  AlertTriangle,
  ArrowUpDown,
  Check,
  CheckCircle2,
  ChevronDown,
  ClipboardCheck,
  Columns2,
  Info,
  Layers,
  LayoutGrid,
  Package,
  PanelLeft,
  PanelRight,
  Search,
  Server,
  Settings,
  SquareTerminal,
  Video,
  Zap,
} from "lucide-react";
import appIconUrl from "../../assets/app-icon.png";
import { useI18n } from "../../i18n";
import type { ConnectionProfile, WorkspaceTab } from "../../types";
import { WorkbenchMenuButton } from "../WorkbenchChrome";
import {
  ENGINE_TITLES,
  type DbTabCatalogState,
  type WorkbenchContextMenuState,
} from "./workbenchHelpers";

export {
  WorkbenchOverlays,
  type WorkbenchOverlaysProps,
} from "./WorkbenchOverlays";

export interface WorkbenchTitleBarBrandProps {
  showSidebar: boolean;
  sidebarWidth: number;
  onShowAbout: () => void;
  onOpenPreferences: () => void;
  onNewConnection: () => void;
  onNewLocalTerminal: () => void;
  onOpenPluginManager: () => void;
}

export const WorkbenchTitleBarBrand: React.FC<WorkbenchTitleBarBrandProps> = ({
  showSidebar,
  sidebarWidth,
  onShowAbout,
  onOpenPreferences,
  onNewConnection,
  onNewLocalTerminal,
  onOpenPluginManager,
}) => {
  const { t, platform } = useI18n();
  return (
    <WorkbenchMenuButton
      ariaLabel="FastShell"
      className="fs-brand-box"
      style={{ width: showSidebar ? sidebarWidth - 1 : 154 }}
      items={[
        { label: t("关于 FastShell"), icon: <Info size={12} />, onClick: onShowAbout },
        {
          label: `${t("wb.preferences")}…`,
          icon: <Settings size={12} />,
          shortcutHint: platform === "macos" ? "⌘," : "Ctrl+,",
          separatorBefore: true,
          onClick: onOpenPreferences,
        },
        {
          label: t("wb.newConnection"),
          icon: <Server size={12} />,
          shortcutHint: platform === "macos" ? "⌘⇧N" : "Ctrl+Shift+N",
          separatorBefore: true,
          onClick: onNewConnection,
        },
        {
          label: t("wb.newLocalTerminal"),
          icon: <SquareTerminal size={12} />,
          shortcutHint: platform === "macos" ? "⌘T" : "Ctrl+T",
          onClick: onNewLocalTerminal,
        },
        {
          label: t("wb.pluginManager"),
          icon: <Package size={12} />,
          separatorBefore: true,
          onClick: onOpenPluginManager,
        },
      ]}
    >
      <img src={appIconUrl} alt="FastShell" className="fs-brand-icon" draggable={false} />
      <div className="fs-brand-title">
        <strong>FastShell</strong>
        <span>{t("wb.subtitle")}</span>
      </div>
    </WorkbenchMenuButton>
  );
};

export interface WorkbenchTitleBarActionsProps {
  showSidebar: boolean;
  onToggleSidebar: () => void;
  onOpenQuickPalette: () => void;
  canUseTerminalTools: boolean;
  showTerminalTools: boolean;
  onToggleTerminalTools: () => void;
  hasActiveTransfers: boolean;
  onOpenTransferCenter: () => void;
  onOpenWorkspaces: () => void;
  layoutMode: "single" | "split" | "grid";
  onChangeLayoutMode: (mode: "single" | "split" | "grid") => void;
  focusedTab?: WorkspaceTab;
  canToggleInspector: boolean;
  effectiveShowInspector: boolean;
  showInspector: boolean;
  showInspectorTools: boolean;
  showInspectorSftp: boolean;
  onToggleInspector: () => void;
  onToggleInspectorTools: () => void;
  onToggleInspectorSftp: () => void;
  onResetLayout: () => void;
}

export const WorkbenchTitleBarActions: React.FC<WorkbenchTitleBarActionsProps> = ({
  showSidebar,
  onToggleSidebar,
  onOpenQuickPalette,
  canUseTerminalTools,
  showTerminalTools,
  onToggleTerminalTools,
  hasActiveTransfers,
  onOpenTransferCenter,
  onOpenWorkspaces,
  layoutMode,
  onChangeLayoutMode,
  focusedTab,
  canToggleInspector,
  effectiveShowInspector,
  showInspector,
  showInspectorTools,
  showInspectorSftp,
  onToggleInspector,
  onToggleInspectorTools,
  onToggleInspectorSftp,
  onResetLayout,
}) => {
  const { t, platform } = useI18n();
  const quickHint = platform === "macos" ? "⌘⇧K" : "Ctrl+Shift+K";
  return (
    <div className="fs-topbar-actions">
      <button
        className={`fs-btn-icon ${showSidebar ? "active" : ""}`}
        title={t("wb.toggleSidebar")}
        onClick={onToggleSidebar}
      >
        <PanelLeft size={14} />
      </button>

      <button
        className="fs-toolbar-pill"
        title={`${t("wb.quickConnectFull")} (${quickHint})`}
        onClick={onOpenQuickPalette}
      >
        <Search size={13} />
        <span>{t("wb.quickConnect")}</span>
      </button>

      {canUseTerminalTools && (
        <button
          className={`fs-toolbar-pill ${showTerminalTools ? "active" : ""}`}
          onClick={onToggleTerminalTools}
        >
          <SquareTerminal size={13} />
          <span>{t("wb.terminalTools")}</span>
        </button>
      )}

      <button
        className={`fs-btn-icon ${hasActiveTransfers ? "active" : ""}`}
        title={t("wb.transferCenter")}
        onClick={onOpenTransferCenter}
      >
        <ArrowUpDown size={14} />
      </button>

      <button className="fs-btn-icon" title={t("wb.workspaces")} onClick={onOpenWorkspaces}>
        <Layers size={14} />
      </button>

      <button
        className={`fs-btn-icon ${layoutMode === "split" ? "active" : ""}`}
        title={t("wb.splitHorizontal")}
        onClick={() =>
          onChangeLayoutMode(layoutMode === "split" ? "single" : "split")
        }
      >
        <Columns2 size={14} />
      </button>

      <button
        className={`fs-btn-icon ${layoutMode === "grid" ? "active" : ""}`}
        title={t("wb.splitGrid")}
        onClick={() =>
          onChangeLayoutMode(layoutMode === "grid" ? "split" : "grid")
        }
      >
        <LayoutGrid size={14} />
      </button>

      <div style={{ display: "flex", alignItems: "center", gap: 1 }}>
        <button
          className={`fs-btn-icon ${effectiveShowInspector ? "active" : ""}`}
          disabled={!canToggleInspector}
          title={t("wb.toggleInspector")}
          onClick={onToggleInspector}
        >
          <PanelRight size={14} />
        </button>

        {(!focusedTab ||
          focusedTab.kind === "localTerminal" ||
          focusedTab.kind === "ssh" ||
          focusedTab.kind === "dockerExec") && (
          <WorkbenchMenuButton
            ariaLabel={t("右栏布局")}
            align="right"
            className="fs-btn-icon"
            style={{ width: 19, height: 27 }}
            items={[
              {
                label: t("wb.inspectorTools"),
                checked: showInspector && showInspectorTools,
                onClick: onToggleInspectorTools,
              },
              {
                label: t("wb.inspectorSftp"),
                checked: showInspector && showInspectorSftp,
                onClick: onToggleInspectorSftp,
              },
              {
                label: t("wb.resetLayout"),
                separatorBefore: true,
                onClick: onResetLayout,
              },
            ]}
          >
            <ChevronDown size={10} />
          </WorkbenchMenuButton>
        )}
      </div>
    </div>
  );
};

export interface WorkbenchStatusBarProps {
  focusedTab?: WorkspaceTab;
  focusedProfile?: ConnectionProfile;
  dbCatalogByTab: Record<string, DbTabCatalogState>;
  recordingTab?: WorkspaceTab;
  onActivateRecordingTab: (tab: WorkspaceTab) => void;
  ctxMenu: WorkbenchContextMenuState | null;
  onCloseCtxMenu: () => void;
  toastText: string | null;
}

export const WorkbenchStatusBar: React.FC<WorkbenchStatusBarProps> = ({
  focusedTab,
  focusedProfile,
  dbCatalogByTab,
  recordingTab,
  onActivateRecordingTab,
  ctxMenu,
  onCloseCtxMenu,
  toastText,
}) => {
  const { t, hostLabel } = useI18n();

  return (
    <>
      <footer className="fs-statusbar">
        <div className="fs-status-left">
          {!focusedTab ? (
            <>
              <span className="fs-status-dot" />
              <span>{t("无活动会话")}</span>
            </>
          ) : focusedTab.kind === "localTerminal" ||
            focusedTab.kind === "ssh" ||
            focusedTab.kind === "dockerExec" ? (
            <>
              <span
                className={`fs-status-dot ${focusedTab.connected ? "online" : ""}`}
              />
              <span>
                {focusedTab.connected
                  ? focusedTab.kind === "ssh"
                    ? t("common.connected")
                    : t("运行中")
                  : t("common.disconnected")}
              </span>
              <span
                className="fs-mono"
                style={{ fontSize: 10, color: "var(--fs-muted)" }}
              >
                {focusedTab.kind === "ssh" && focusedProfile
                  ? `${focusedProfile.user}@${focusedProfile.host}:${
                      focusedProfile.port || 22
                    } / UTF-8`
                  : focusedTab.kind === "dockerExec"
                  ? `${focusedTab.title} / UTF-8`
                  : `${hostLabel} / UTF-8`}
              </span>
            </>
          ) : focusedTab.kind === "database" ? (
            <>
              <span
                className={`fs-status-dot ${
                  dbCatalogByTab[focusedTab.id]?.session ? "online" : ""
                }`}
              />
              <span>
                {dbCatalogByTab[focusedTab.id]?.session
                  ? t("common.connected")
                  : t("common.disconnected")}
              </span>
              {focusedProfile && (
                <span>
                  {t(ENGINE_TITLES[focusedProfile.engine] || focusedProfile.engine)}
                </span>
              )}
              {dbCatalogByTab[focusedTab.id]?.session?.database && (
                <span>{dbCatalogByTab[focusedTab.id]?.session?.database}</span>
              )}
            </>
          ) : focusedTab.kind === "api" ? (
            <>
              <Zap size={12} color="var(--fs-accent)" />
              <span>
                {focusedTab.apiRunning ? t("API · 请求进行中") : t("API 工作台")}
              </span>
            </>
          ) : focusedTab.kind === "plugins" ? (
            <span>{t("wb.pluginManager")}</span>
          ) : (
            <>
              <span
                className={`fs-status-dot ${focusedTab.connected ? "online" : ""}`}
              />
              <span>
                {(focusedProfile?.kind || focusedTab.kind).toUpperCase()}
              </span>
              {focusedProfile && (
                <span className="fs-mono" style={{ fontSize: 10 }}>
                  {focusedProfile.host}:{focusedProfile.port}
                </span>
              )}
            </>
          )}
        </div>

        <div className="fs-status-right">
          {recordingTab && (
            <button
              type="button"
              style={{
                background: "transparent",
                border: "none",
                color: "var(--fs-warning)",
                display: "inline-flex",
                alignItems: "center",
                gap: 4,
                fontSize: 11,
                cursor: "pointer",
              }}
              onClick={() => onActivateRecordingTab(recordingTab)}
            >
              <Video size={11} />
              <span>{t("终端录制")}</span>
            </button>
          )}
          <span
            style={{
              width: 1,
              height: 12,
              background: "var(--fs-track)",
              display: "inline-block",
            }}
          />
          <span style={{ fontSize: 10, color: "var(--fs-accent)" }}>
            FastShell
          </span>
        </div>
      </footer>

      {ctxMenu && (
        <ClampedContextMenu ctxMenu={ctxMenu} onClose={onCloseCtxMenu} />
      )}

      {toastText && <WorkbenchCapsuleToast text={toastText} />}
    </>
  );
};

const ClampedContextMenu: React.FC<{
  ctxMenu: WorkbenchContextMenuState;
  onClose: () => void;
}> = ({ ctxMenu, onClose }) => {
  const menuRef = useRef<HTMLDivElement | null>(null);
  const [pos, setPos] = useState<{ left: number; top: number }>({
    left: ctxMenu.x,
    top: ctxMenu.y,
  });
  const [cursor, setCursor] = useState<number>(-1);

  useLayoutEffect(() => {
    const el = menuRef.current;
    if (!el) return;
    const rect = el.getBoundingClientRect();
    const vw = window.innerWidth;
    const vh = window.innerHeight;
    const left = Math.max(6, Math.min(ctxMenu.x, vw - rect.width - 6));
    const top = Math.max(6, Math.min(ctxMenu.y, vh - rect.height - 6));
    setPos({ left, top });
  }, [ctxMenu]);

  useEffect(() => {
    const onKey = (ev: KeyboardEvent) => {
      if (ev.key === "Escape") {
        ev.preventDefault();
        ev.stopPropagation();
        onClose();
      } else if (ev.key === "ArrowDown") {
        ev.preventDefault();
        setCursor((prev) => (prev + 1) % Math.max(1, ctxMenu.items.length));
      } else if (ev.key === "ArrowUp") {
        ev.preventDefault();
        setCursor((prev) => {
          const len = Math.max(1, ctxMenu.items.length);
          return (prev - 1 + len) % len;
        });
      } else if (ev.key === "Enter") {
        ev.preventDefault();
        const item = ctxMenu.items[cursor];
        if (item && !item.disabled) {
          onClose();
          item.run();
        }
      }
    };
    window.addEventListener("keydown", onKey, true);
    return () => window.removeEventListener("keydown", onKey, true);
  }, [ctxMenu.items, cursor, onClose]);

  return (
    <div
      ref={menuRef}
      className="fs-ctx-menu"
      style={{ left: pos.left, top: pos.top }}
      onClick={(e) => e.stopPropagation()}
    >
      {ctxMenu.title && (
        <>
          <div className="fs-popup-hdr">{ctxMenu.title}</div>
          <div className="fs-ctx-sep" />
        </>
      )}
      {ctxMenu.items.map((item, idx) => (
        <React.Fragment key={idx}>
          {item.separatorBefore && <div className="fs-ctx-sep" />}
          <button
            type="button"
            className={`fs-ctx-item ${item.danger ? "danger" : ""} ${
              cursor === idx ? "highlighted" : ""
            }`}
            disabled={item.disabled}
            onMouseEnter={() => setCursor(idx)}
            onClick={() => {
              onClose();
              item.run();
            }}
          >
            <span
              style={{
                display: "inline-flex",
                alignItems: "center",
                gap: 7,
                minWidth: 0,
                flex: 1,
              }}
            >
              {item.icon && (
                <span
                  style={{
                    width: 14,
                    display: "inline-flex",
                    justifyContent: "center",
                    color: item.danger ? "var(--fs-error)" : "var(--fs-accent)",
                    flexShrink: 0,
                  }}
                >
                  {item.icon}
                </span>
              )}
              <span
                style={{
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                }}
              >
                {item.label}
              </span>
            </span>
            {item.checked ? (
              <Check size={11} color="var(--fs-accent)" strokeWidth={2.5} />
            ) : item.shortcutHint ? (
              <span
                className="fs-mono"
                style={{ fontSize: 10, color: "var(--fs-muted)" }}
              >
                {item.shortcutHint}
              </span>
            ) : null}
          </button>
        </React.Fragment>
      ))}
    </div>
  );
};

const WorkbenchCapsuleToast: React.FC<{ text: string }> = ({ text }) => {
  const { t } = useI18n();
  const cleaned = text.replace(/^Error:\s*/i, "").trim();
  const display = t(cleaned);
  const probe = `${cleaned} ${display}`.toLowerCase();
  const isErr =
    /失败|错误|拒绝|超时|不存在|已存在|冲突|无法|不能|不支持|二进制|超过|上限|无效|异常|断开|未提供|繁忙/.test(
      display
    ) ||
    /\b(error|fail|failed|denied|refused|timeout|timed out|conflict|invalid|malformed|binary|cannot|unable|exceed|exceeds|unavailable|busy|closed|not found|incompatible|dropped)\b/.test(
      probe
    );
  const isClip =
    !isErr &&
    (/复制|粘贴|剪贴板/.test(display) ||
      /\b(copy|copied|paste|pasted|clipboard)\b/.test(probe));

  return (
    <div className={`fs-toast ${isErr ? "is-error" : ""}`} role="status">
      {isErr ? (
        <AlertTriangle size={12} color="var(--fs-error)" />
      ) : isClip ? (
        <ClipboardCheck size={12} color="var(--fs-accent)" />
      ) : (
        <CheckCircle2 size={12} color="var(--fs-good)" />
      )}
      <span>{display}</span>
    </div>
  );
};
