import React from "react";
import type { ITheme, Terminal } from "@xterm/xterm";
import { readText, writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  ArrowRight,
  Box,
  Cable,
  Check,
  Lock,
  RadioTower,
  Search,
  Send,
  Sparkles,
  SquareTerminal,
  Upload,
} from "lucide-react";
import { useI18n } from "../../i18n";
import { WorkbenchFloatingContextMenu } from "../WorkbenchChrome";
import { SmartEntityLensFloatingItems } from "../workbench/smartEntityLens";
import type {
  ConnectionProfile,
  WorkbenchSettings,
  WorkspaceTab,
} from "../../types";

export const DEFAULT_MONO_FONT =
  '"JetBrains Mono", "Cascadia Mono", "SF Mono", Menlo, Consolas, "PingFang SC", monospace';

export const SEARCH_DECORATIONS = {
  matchBackground: "#524261",
  matchBorder: "#b8a7d9",
  matchOverviewRuler: "#b8a7d9",
  activeMatchBackground: "#f0af8b",
  activeMatchBorder: "#f39c75",
  activeMatchColorOverviewRuler: "#f39c75",
};

export function resolveTerminalIsLight(
  theme: WorkbenchSettings["theme"]
): boolean {
  return (
    theme === "light" ||
    (theme === "system" &&
      typeof window !== "undefined" &&
      window.matchMedia &&
      window.matchMedia("(prefers-color-scheme: light)").matches)
  );
}

export function buildXtermTheme(settings: WorkbenchSettings): ITheme {
  const isLight = resolveTerminalIsLight(settings.theme);
  const base: ITheme = isLight
    ? {
        background: "#f7f7fa",
        foreground: "#26232e",
        cursor: "#5e448e",
        selectionBackground: "#d9c9ee",
      }
    : {
        background: "#1e1e21",
        foreground: "#ece9ee",
        cursor: "#f39c75",
        selectionBackground: "#524261",
      };
  if (settings.terminalColorsJson) {
    try {
      const parsed = JSON.parse(settings.terminalColorsJson) as Partial<ITheme>;
      if (parsed && typeof parsed === "object") {
        return { ...base, ...parsed };
      }
    } catch {
      // ignore invalid JSON override
    }
  }
  return base;
}

export function extractCwdFromChunk(rolling: string): string | null {
  const osc7Regex = /\x1b\]7;file:\/\/[^/]*(\/[^\x07\x1b]*)(?:\x07|\x1b\\)/g;
  let lastOscPath: string | null = null;
  let m: RegExpExecArray | null;
  while ((m = osc7Regex.exec(rolling)) !== null) {
    try {
      let decoded = decodeURIComponent(m[1]);
      if (/^\/[A-Za-z]:\//.test(decoded)) {
        decoded = decoded.slice(1);
      }
      lastOscPath = decoded;
    } catch {
      lastOscPath = m[1];
    }
  }
  if (lastOscPath) return lastOscPath;

  const stripped = rolling
    .replace(/\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)/g, "")
    .replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
  const lines = stripped.split(/\r?\n/);
  for (let i = lines.length - 1; i >= Math.max(0, lines.length - 4); i--) {
    const ln = lines[i].trim();
    if (!ln) continue;
    const posix = /[\w.-]+@[\w.-]+[:\s]+(\/[^\s$#%\]>]+)\s*\]?\s*[$#%]/.exec(
      ln
    );
    if (posix?.[1]) return posix[1];
    const psWin = /PS\s+([A-Za-z]:\\[^>]+)>/.exec(ln);
    if (psWin?.[1]) return psWin[1].trim();
  }
  return null;
}

export function readRecentXtermExcerpt(term: Terminal | null): string {
  if (!term) return "";
  const buf = term.buffer.active;
  const total = buf.length;
  const lines: string[] = [];
  for (let i = Math.max(0, total - 80); i < total; i++) {
    const line = buf.getLine(i)?.translateToString(true) ?? "";
    if (line.trim()) lines.push(line);
  }
  return lines.slice(-40).join("\n");
}

export const TerminalSessionRouteBar: React.FC<{
  tab: WorkspaceTab;
  profile?: ConnectionProfile;
  shellOpened: boolean;
  focused: boolean;
  showAiDock: boolean;
  showFindBar: boolean;
  onToggleAiDock: () => void;
  onToggleFindBar: () => void;
  onOpenStreamUpload?: () => void;
}> = ({
  tab,
  profile,
  shellOpened,
  focused,
  showAiDock,
  showFindBar,
  onToggleAiDock,
  onToggleFindBar,
  onOpenStreamUpload,
}) => {
  const { t, hostLabel, platform } = useI18n();
  return (
    <div className="fs-session-route">
      <span
        style={{
          display: "inline-flex",
          alignItems: "center",
          gap: 5,
          flexShrink: 0,
        }}
      >
        <SquareTerminal size={12} />
        <span>{hostLabel}</span>
      </span>

      {tab.kind === "dockerExec" ? (
        <>
          <span
            style={{
              width: 15,
              height: 1,
              background: "var(--fs-info)",
              opacity: 0.55,
              flexShrink: 0,
            }}
          />
          <span
            style={{
              display: "inline-flex",
              alignItems: "center",
              gap: 5,
              height: 21,
              padding: "0 7px",
              borderRadius: 4,
              background: "var(--fs-info-badge)",
              color: "var(--fs-info)",
              fontWeight: 500,
            }}
          >
            <Box size={11} />
            <span>{tab.title}</span>
          </span>
        </>
      ) : tab.kind === "ssh" && profile ? (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 5,
            overflowX: "auto",
            minWidth: 0,
          }}
        >
          {(profile.sshHops || []).map((hop, idx) => (
            <React.Fragment key={idx}>
              <ArrowRight
                size={11}
                color="var(--fs-accent)"
                style={{ opacity: 0.65, flexShrink: 0 }}
              />
              <span
                title={`${hop.user}@${hop.host}:${hop.port || 22}`}
                style={{
                  display: "inline-flex",
                  alignItems: "center",
                  gap: 4,
                  height: 21,
                  padding: "0 7px",
                  borderRadius: 4,
                  background: "var(--fs-action)",
                  color: tab.connected ? "var(--fs-good)" : "var(--fs-muted)",
                  fontWeight: 500,
                  flexShrink: 0,
                }}
              >
                {tab.connected ? <Check size={10} /> : <Lock size={10} />}
                <span>{`${t("跳板")} ${idx + 1} (${hop.host})`}</span>
              </span>
            </React.Fragment>
          ))}

          <ArrowRight
            size={11}
            color="var(--fs-accent)"
            style={{ opacity: 0.65, flexShrink: 0 }}
          />
          <span
            title={`${profile.user}@${profile.host}:${profile.port || 22}`}
            style={{
              display: "inline-flex",
              alignItems: "center",
              gap: 4,
              height: 21,
              padding: "0 7px",
              borderRadius: 4,
              background: "var(--fs-action)",
              color: tab.connected ? "var(--fs-good)" : "var(--fs-muted)",
              fontWeight: 500,
              flexShrink: 0,
            }}
          >
            {tab.connected ? <Check size={10} /> : <Lock size={10} />}
            <span>{profile.name}</span>
          </span>
        </div>
      ) : (tab.kind === "mosh" ||
          tab.kind === "telnet" ||
          tab.kind === "serial") &&
        profile ? (
        <>
          <ArrowRight
            size={11}
            color="var(--fs-accent)"
            style={{ opacity: 0.65, flexShrink: 0 }}
          />
          <span
            title={
              tab.kind === "serial"
                ? `${profile.filePath} (${profile.options?.baud || "115200"})`
                : `${profile.user ? `${profile.user}@` : ""}${profile.host}:${
                    profile.port || (tab.kind === "telnet" ? 23 : 22)
                  }`
            }
            style={{
              display: "inline-flex",
              alignItems: "center",
              gap: 5,
              height: 21,
              padding: "0 7px",
              borderRadius: 4,
              background: "var(--fs-action)",
              color: tab.connected ? "var(--fs-good)" : "var(--fs-muted)",
              fontWeight: 500,
              flexShrink: 0,
            }}
          >
            {tab.kind === "serial" ? (
              <Cable size={11} />
            ) : tab.kind === "mosh" ? (
              <RadioTower size={11} />
            ) : (
              <SquareTerminal size={11} />
            )}
            <span>
              {tab.kind === "serial"
                ? `${profile.name} (${profile.filePath})`
                : `${tab.kind.toUpperCase()} · ${profile.name}`}
            </span>
          </span>
        </>
      ) : (
        <>
          <span
            style={{
              width: 15,
              height: 1,
              background: "var(--fs-accent)",
              opacity: 0.48,
              flexShrink: 0,
            }}
          />
          <span>{t("本地会话")}</span>
        </>
      )}

      <div style={{ flex: 1 }} />

      {shellOpened && focused && (
        <>
          {onOpenStreamUpload && (
            <button
              type="button"
              className="fs-btn-icon sm"
              title={t("term.streamUploadBtn")}
              onClick={onOpenStreamUpload}
            >
              <Upload size={13} />
            </button>
          )}
          <button
            className={`fs-btn-icon sm ${showAiDock ? "active" : ""}`}
            title={t("终端助手")}
            onClick={onToggleAiDock}
          >
            <Sparkles size={13} />
          </button>
          <button
            className={`fs-btn-icon sm ${showFindBar ? "active" : ""}`}
            title={`${t("在当前终端查找")} (${
              platform === "macos" ? "⌘F" : "Ctrl+Shift+F"
            })`}
            onClick={onToggleFindBar}
          >
            <Search size={13} />
          </button>
        </>
      )}
    </div>
  );
};

export const TerminalContextMenuPopup: React.FC<{
  x: number;
  y: number;
  selection: string;
  onClose: () => void;
  onRequestPaste: (text: string) => void;
  onSelectAll: () => void;
  onClearScreen: () => void;
  onCrossPaneFilterSql?: (value: string) => void;
  onCrossPaneLocateRedis?: (key: string) => void;
}> = ({
  x,
  y,
  selection,
  onClose,
  onRequestPaste,
  onSelectAll,
  onClearScreen,
  onCrossPaneFilterSql,
  onCrossPaneLocateRedis,
}) => {
  const { t } = useI18n();
  return (
    <WorkbenchFloatingContextMenu
      x={x}
      y={y}
      minWidth={170}
      onClick={(e) => e.stopPropagation()}
    >
      <button
        type="button"
        className="fs-ctx-item"
        disabled={!selection}
        onClick={() => {
          void writeText(selection);
          onClose();
        }}
      >
        <span>{t("common.copy")}</span>
      </button>

      <button
        type="button"
        className="fs-ctx-item"
        onClick={async () => {
          onClose();
          try {
            const clip = await readText();
            if (clip) onRequestPaste(clip);
          } catch {
            try {
              const navClip = await navigator.clipboard.readText();
              if (navClip) onRequestPaste(navClip);
            } catch {
              // ignore clipboard permission denial
            }
          }
        }}
      >
        <span>{t("粘贴")}</span>
      </button>

      <button
        type="button"
        className="fs-ctx-item"
        onClick={() => {
          onSelectAll();
          onClose();
        }}
      >
        <span>{t("全选")}</span>
      </button>

      <button
        type="button"
        className="fs-ctx-item"
        onClick={() => {
          onClearScreen();
          onClose();
        }}
      >
        <span>{t("清屏")}</span>
      </button>

      {selection.trim() && (
        <>
          <div className="fs-ctx-sep" />
          <button
            type="button"
            className="fs-ctx-item"
            onClick={() => {
              const rawText = selection.trim();
              onClose();
              window.dispatchEvent(
                new CustomEvent("fastshell:pin-incident-evidence", {
                  detail: {
                    kind: "terminal",
                    title: "Terminal Log Excerpt",
                    sourceLabel: "SSH / Terminal",
                    content: rawText,
                  },
                })
              );
            }}
          >
            <span>{t("inc.pinBtn")}</span>
          </button>
          <button
            type="button"
            className="fs-ctx-item"
            onClick={() => {
              const rawText = selection.trim();
              onClose();
              window.dispatchEvent(
                new CustomEvent("fastshell:replay-in-api", {
                  detail: { rawText },
                })
              );
            }}
          >
            <span>{t("api.replayFromLog")}</span>
            <Send size={11} color="var(--fs-accent)" />
          </button>
          <SmartEntityLensFloatingItems
            value={selection.trim()}
            onAfterSelect={onClose}
          />
        </>
      )}
    </WorkbenchFloatingContextMenu>
  );
};
