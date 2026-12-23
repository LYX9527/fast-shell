/* ============================================================================
   PREFERENCES SHARED TYPES & CONSTANTS (TerminalSettingsView.swift)
   ============================================================================ */

export type SettingsSectionId =
  | "general"
  | "terminal"
  | "shortcuts"
  | "ai"
  | "diagnostics"
  | "configuration"
  | "updates";

export interface TerminalColorScheme {
  background: string;
  foreground: string;
  cursor: string;
  cursorText: string;
  selection: string;
  selectionText: string;
}

export const DEFAULT_TERMINAL_COLORS: TerminalColorScheme = {
  background: "#1b1b1e",
  foreground: "#ece9ee",
  cursor: "#f39c75",
  cursorText: "#1b1b1e",
  selection: "#3b334b",
  selectionText: "#ece9ee",
};

export const ANSI_STRIP_COLORS = [
  "#1e1e22",
  "#e06c75",
  "#98c379",
  "#e5c07b",
  "#61afef",
  "#c678dd",
  "#56b6c2",
  "#abb2bf",
  "#5c6370",
  "#f6a49c",
  "#87cbb0",
  "#f2cb8e",
  "#97bfd9",
  "#b8a7d9",
  "#7fd4e0",
  "#ece9ee",
];

export interface AiProviderPreset {
  id: string;
  name: string;
  base: string;
  recommended: boolean;
}

export const AI_PROVIDERS: AiProviderPreset[] = [
  { id: "deepseek", name: "DeepSeek", base: "https://api.deepseek.com/v1", recommended: true },
  { id: "qwen", name: "Qwen", base: "https://dashscope.aliyuncs.com/compatible-mode/v1", recommended: true },
  { id: "glm", name: "智谱 GLM", base: "https://open.bigmodel.cn/api/paas/v4", recommended: true },
  { id: "openai", name: "OpenAI", base: "https://api.openai.com/v1", recommended: false },
  { id: "anthropic", name: "Anthropic", base: "https://api.anthropic.com/v1", recommended: false },
  { id: "compatible", name: "兼容服务", base: "https://api.openai.com/v1", recommended: false },
];

export interface ShortcutActionSpec {
  id: string;
  titleKey: string;
  defaultSuffix: string;
}

export const SHORTCUT_ACTION_SPECS: ShortcutActionSpec[] = [
  { id: "quickConnect", titleKey: "wb.quickConnectFull", defaultSuffix: "Shift+K" },
  { id: "newLocal", titleKey: "wb.newLocalTerminal", defaultSuffix: "T" },
  { id: "splitHorizontal", titleKey: "wb.splitHorizontal", defaultSuffix: "D" },
  { id: "splitGrid", titleKey: "wb.splitGrid", defaultSuffix: "Shift+D" },
  { id: "toggleSidebar", titleKey: "wb.toggleSidebar", defaultSuffix: "B" },
  { id: "toggleInspector", titleKey: "wb.toggleInspector", defaultSuffix: "I" },
];

export function buildDefaultShortcuts(modLabel: string): Record<string, string> {
  const out: Record<string, string> = {};
  for (const item of SHORTCUT_ACTION_SPECS) {
    out[item.id] = `${modLabel}${item.defaultSuffix}`;
  }
  return out;
}

export const RELEASE_HISTORY_META = {
  currentVersion: "0.10.15",
  buildNumber: "1015",
  releaseDate: "2026-12-23",
  defaultCheckedAt: "2026-12-23 08:30",
  releasesUrl: "https://github.com/LYX9527/fast-shell/releases",
  currentTagUrl: "https://github.com/LYX9527/fast-shell/releases/tag/v0.10.15",
} as const;
