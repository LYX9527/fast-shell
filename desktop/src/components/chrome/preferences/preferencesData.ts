import type { WorkbenchSettings } from "../../../types";

/* ============================================================================
   PREFERENCES SHARED TYPES, 22-ROLE TERMINAL PALETTE, .ITERMCOLORS PARSER,
   SHORTCUT CONFLICT DETECTOR & MULTI-PROFILE AI STORE
   ============================================================================ */

export type SettingsSectionId =
  | "general"
  | "terminal"
  | "shortcuts"
  | "security"
  | "sync"
  | "ai"
  | "mcp"
  | "diagnostics"
  | "audit"
  | "configuration"
  | "updates";

export interface TerminalColorScheme {
  background: string;
  foreground: string;
  cursor: string;
  cursorText: string;
  selection: string;
  selectionText: string;
  black: string;
  red: string;
  green: string;
  yellow: string;
  blue: string;
  magenta: string;
  cyan: string;
  white: string;
  brightBlack: string;
  brightRed: string;
  brightGreen: string;
  brightYellow: string;
  brightBlue: string;
  brightMagenta: string;
  brightCyan: string;
  brightWhite: string;
}

export type TerminalColorKey = keyof TerminalColorScheme;

export interface TerminalColorRoleMeta {
  key: TerminalColorKey;
  vscodeKey: string;
  itermKey: string;
  labelKey: string;
  ansiIndex?: number;
}

export const CHROME_COLOR_ROLES: TerminalColorRoleMeta[] = [
  { key: "background", vscodeKey: "terminal.background", itermKey: "Background Color", labelKey: "背景" },
  { key: "foreground", vscodeKey: "terminal.foreground", itermKey: "Foreground Color", labelKey: "前景" },
  { key: "cursor", vscodeKey: "terminalCursor.foreground", itermKey: "Cursor Color", labelKey: "光标" },
  { key: "cursorText", vscodeKey: "terminalCursor.background", itermKey: "Cursor Text Color", labelKey: "光标文字" },
  { key: "selection", vscodeKey: "terminal.selectionBackground", itermKey: "Selection Color", labelKey: "选区" },
  { key: "selectionText", vscodeKey: "terminal.selectionForeground", itermKey: "Selected Text Color", labelKey: "选中文字" },
];

export const ANSI_COLOR_ROLES: TerminalColorRoleMeta[] = [
  { key: "black", vscodeKey: "terminal.ansiBlack", itermKey: "Ansi 0 Color", labelKey: "ANSI 0 · 黑", ansiIndex: 0 },
  { key: "red", vscodeKey: "terminal.ansiRed", itermKey: "Ansi 1 Color", labelKey: "ANSI 1 · 红", ansiIndex: 1 },
  { key: "green", vscodeKey: "terminal.ansiGreen", itermKey: "Ansi 2 Color", labelKey: "ANSI 2 · 绿", ansiIndex: 2 },
  { key: "yellow", vscodeKey: "terminal.ansiYellow", itermKey: "Ansi 3 Color", labelKey: "ANSI 3 · 黄", ansiIndex: 3 },
  { key: "blue", vscodeKey: "terminal.ansiBlue", itermKey: "Ansi 4 Color", labelKey: "ANSI 4 · 蓝", ansiIndex: 4 },
  { key: "magenta", vscodeKey: "terminal.ansiMagenta", itermKey: "Ansi 5 Color", labelKey: "ANSI 5 · 洋红", ansiIndex: 5 },
  { key: "cyan", vscodeKey: "terminal.ansiCyan", itermKey: "Ansi 6 Color", labelKey: "ANSI 6 · 青", ansiIndex: 6 },
  { key: "white", vscodeKey: "terminal.ansiWhite", itermKey: "Ansi 7 Color", labelKey: "ANSI 7 · 白", ansiIndex: 7 },
  { key: "brightBlack", vscodeKey: "terminal.ansiBrightBlack", itermKey: "Ansi 8 Color", labelKey: "ANSI 8 · 亮黑", ansiIndex: 8 },
  { key: "brightRed", vscodeKey: "terminal.ansiBrightRed", itermKey: "Ansi 9 Color", labelKey: "ANSI 9 · 亮红", ansiIndex: 9 },
  { key: "brightGreen", vscodeKey: "terminal.ansiBrightGreen", itermKey: "Ansi 10 Color", labelKey: "ANSI 10 · 亮绿", ansiIndex: 10 },
  { key: "brightYellow", vscodeKey: "terminal.ansiBrightYellow", itermKey: "Ansi 11 Color", labelKey: "ANSI 11 · 亮黄", ansiIndex: 11 },
  { key: "brightBlue", vscodeKey: "terminal.ansiBrightBlue", itermKey: "Ansi 12 Color", labelKey: "ANSI 12 · 亮蓝", ansiIndex: 12 },
  { key: "brightMagenta", vscodeKey: "terminal.ansiBrightMagenta", itermKey: "Ansi 13 Color", labelKey: "ANSI 13 · 亮洋红", ansiIndex: 13 },
  { key: "brightCyan", vscodeKey: "terminal.ansiBrightCyan", itermKey: "Ansi 14 Color", labelKey: "ANSI 14 · 亮青", ansiIndex: 14 },
  { key: "brightWhite", vscodeKey: "terminal.ansiBrightWhite", itermKey: "Ansi 15 Color", labelKey: "ANSI 15 · 亮白", ansiIndex: 15 },
];

export const ALL_TERMINAL_COLOR_ROLES: TerminalColorRoleMeta[] = [
  ...CHROME_COLOR_ROLES,
  ...ANSI_COLOR_ROLES,
];

export const DEFAULT_TERMINAL_COLORS: TerminalColorScheme = {
  background: "#212125",
  foreground: "#ece9ee",
  cursor: "#d2bef2",
  cursorText: "#212125",
  selection: "#423653",
  selectionText: "#ece9ee",
  black: "#26242c",
  red: "#e6989b",
  green: "#9acbb6",
  yellow: "#e6bd93",
  blue: "#9db6df",
  magenta: "#c4abe4",
  cyan: "#9ccacb",
  white: "#d9d3df",
  brightBlack: "#a39bab",
  brightRed: "#ffb1b3",
  brightGreen: "#b2dec9",
  brightYellow: "#ffd3a6",
  brightBlue: "#b5ccf3",
  brightMagenta: "#dcc7f6",
  brightCyan: "#b8e0df",
  brightWhite: "#f2edf4",
};

function isValidHexColor(val: unknown): val is string {
  return typeof val === "string" && /^#[0-9a-fA-F]{6}$/.test(val.trim());
}

export function parseTerminalColorsJson(raw?: string): {
  scheme: TerminalColorScheme;
  customized: boolean;
} {
  const scheme: TerminalColorScheme = { ...DEFAULT_TERMINAL_COLORS };
  if (!raw || !raw.trim()) {
    return { scheme, customized: false };
  }
  try {
    const obj = JSON.parse(raw) as Record<string, unknown>;
    if (!obj || typeof obj !== "object") {
      return { scheme, customized: false };
    }
    let customized = false;
    for (const meta of ALL_TERMINAL_COLOR_ROLES) {
      const candidate =
        obj[meta.key] ??
        obj[meta.vscodeKey] ??
        (meta.ansiIndex !== undefined ? obj[`ansi${meta.ansiIndex}`] : undefined);
      if (isValidHexColor(candidate)) {
        const normalized = candidate.trim().toLowerCase();
        scheme[meta.key] = normalized;
        if (normalized !== DEFAULT_TERMINAL_COLORS[meta.key]) {
          customized = true;
        }
      }
    }
    if (obj.customized === true) customized = true;
    return { scheme, customized };
  } catch {
    return { scheme, customized: false };
  }
}

export function serializeTerminalColorsJson(
  scheme: TerminalColorScheme,
  customized: boolean
): string {
  if (!customized) return "";
  const out: Record<string, string | boolean> = {
    customized: true,
    cursorAccent: scheme.cursorText.toLowerCase(),
    selectionBackground: scheme.selection.toLowerCase(),
    selectionForeground: scheme.selectionText.toLowerCase(),
  };
  for (const meta of ALL_TERMINAL_COLOR_ROLES) {
    const hex = scheme[meta.key].toLowerCase();
    out[meta.key] = hex;
    out[meta.vscodeKey] = hex;
  }
  return JSON.stringify(out);
}

/**
 * Parses an iTerm2 `.itermcolors` Apple XML Plist into a `Partial<TerminalColorScheme>`.
 */
export function parseItermColorsXml(
  xmlText: string
): Partial<TerminalColorScheme> {
  const parser = new DOMParser();
  const doc = parser.parseFromString(xmlText, "text/xml");
  if (doc.querySelector("parsererror")) {
    throw new Error("Invalid .itermcolors XML plist format");
  }
  const rootDict = doc.querySelector("plist > dict") ?? doc.querySelector("dict");
  if (!rootDict) {
    throw new Error("Missing root <dict> in .itermcolors plist");
  }

  const itermMap = new Map<string, TerminalColorKey>();
  for (const meta of ALL_TERMINAL_COLOR_ROLES) {
    itermMap.set(meta.itermKey, meta.key);
  }

  const extractRgbFromDict = (dictEl: Element): string | null => {
    let r: number | null = null;
    let g: number | null = null;
    let b: number | null = null;
    const children = Array.from(dictEl.children);
    for (let i = 0; i < children.length - 1; i++) {
      const kEl = children[i];
      const vEl = children[i + 1];
      if (kEl.tagName !== "key") continue;
      const keyName = (kEl.textContent || "").trim();
      if (
        (vEl.tagName === "real" || vEl.tagName === "integer") &&
        (keyName === "Red Component" ||
          keyName === "Green Component" ||
          keyName === "Blue Component")
      ) {
        const num = Number((vEl.textContent || "").trim());
        if (!Number.isFinite(num)) continue;
        const byte = Math.round(Math.min(1, Math.max(0, num)) * 255);
        if (keyName === "Red Component") r = byte;
        else if (keyName === "Green Component") g = byte;
        else if (keyName === "Blue Component") b = byte;
      }
    }
    if (r === null || g === null || b === null) return null;
    const toHex = (n: number) => n.toString(16).padStart(2, "0");
    return `#${toHex(r)}${toHex(g)}${toHex(b)}`;
  };

  const result: Partial<TerminalColorScheme> = {};
  const topChildren = Array.from(rootDict.children);
  let matchedCount = 0;
  for (let i = 0; i < topChildren.length - 1; i++) {
    const kEl = topChildren[i];
    const vEl = topChildren[i + 1];
    if (kEl.tagName !== "key" || vEl.tagName !== "dict") continue;
    const roleKey = itermMap.get((kEl.textContent || "").trim());
    if (!roleKey) continue;
    const hex = extractRgbFromDict(vEl);
    if (hex) {
      result[roleKey] = hex;
      matchedCount += 1;
    }
  }

  if (matchedCount === 0) {
    throw new Error("No recognized iTerm2 color roles found in file");
  }
  return result;
}

export function dispatchTerminalAppearanceEvent(
  settings: WorkbenchSettings,
  scheme: TerminalColorScheme,
  customized: boolean
): void {
  if (typeof window === "undefined") return;
  window.dispatchEvent(
    new CustomEvent("fastshell:terminal-appearance", {
      detail: {
        ...settings,
        colors: customized ? scheme : null,
        palette: scheme,
        customized,
      },
    })
  );
}

export interface AiProviderPreset {
  id: string;
  name: string;
  base: string;
  recommended: boolean;
  defaultModel: string;
}

export const AI_PROVIDERS: AiProviderPreset[] = [
  {
    id: "deepseek",
    name: "DeepSeek",
    base: "https://api.deepseek.com/v1",
    recommended: true,
    defaultModel: "deepseek-chat",
  },
  {
    id: "openai",
    name: "OpenAI",
    base: "https://api.openai.com/v1",
    recommended: true,
    defaultModel: "gpt-4o-mini",
  },
  {
    id: "anthropic",
    name: "Anthropic Claude",
    base: "https://api.anthropic.com/v1",
    recommended: true,
    defaultModel: "claude-3-5-sonnet-latest",
  },
  {
    id: "gemini",
    name: "Google Gemini",
    base: "https://generativelanguage.googleapis.com/v1beta/openai",
    recommended: false,
    defaultModel: "gemini-2.0-flash",
  },
  {
    id: "moonshot",
    name: "Kimi (Moonshot)",
    base: "https://api.moonshot.cn/v1",
    recommended: false,
    defaultModel: "moonshot-v1-8k",
  },
  {
    id: "glm",
    name: "智谱 GLM",
    base: "https://open.bigmodel.cn/api/paas/v4",
    recommended: false,
    defaultModel: "glm-4-flash",
  },
  {
    id: "ollama",
    name: "Ollama Local",
    base: "http://127.0.0.1:11434/v1",
    recommended: false,
    defaultModel: "qwen2.5-coder:7b",
  },
  {
    id: "compatible",
    name: "OpenAI Compatible",
    base: "https://api.openai.com/v1",
    recommended: false,
    defaultModel: "gpt-4o-mini",
  },
];

export interface AiServiceProfile {
  id: string;
  name: string;
  provider: string;
  endpoint: string;
  model: string;
  hasKey?: boolean;
  models?: string[];
}

export interface AiProfilesStoreData {
  preferredId: string | null;
  profiles: AiServiceProfile[];
}

export function parseAiProfilesStore(
  settings: WorkbenchSettings
): AiProfilesStoreData {
  if (settings.aiProfilesJson && settings.aiProfilesJson.trim()) {
    try {
      const parsed = JSON.parse(settings.aiProfilesJson) as Partial<AiProfilesStoreData>;
      if (parsed && Array.isArray(parsed.profiles)) {
        return {
          preferredId: parsed.preferredId ?? parsed.profiles[0]?.id ?? null,
          profiles: parsed.profiles,
        };
      }
    } catch {
      // fall through to migration
    }
  }
  const ep = settings.aiEndpoint || "https://api.deepseek.com/v1";
  const epLower = ep.toLowerCase();
  const matched =
    AI_PROVIDERS.find((p) => p.id !== "compatible" && epLower.includes(p.id)) ??
    (epLower.includes("bigmodel.cn")
      ? AI_PROVIDERS.find((p) => p.id === "glm")!
      : epLower.includes("11434")
      ? AI_PROVIDERS.find((p) => p.id === "ollama")!
      : AI_PROVIDERS.find((p) => p.id === "compatible")!);
  const initialProfile: AiServiceProfile = {
    id: "ai-default",
    name: matched.name,
    provider: matched.id,
    endpoint: ep,
    model: settings.aiModel || matched.defaultModel,
  };
  return {
    preferredId: initialProfile.id,
    profiles: [initialProfile],
  };
}

export function serializeAiProfilesStore(store: AiProfilesStoreData): string {
  return JSON.stringify(store);
}

export interface ShortcutActionSpec {
  id: string;
  titleKey: string;
  macSuffix: string;
  winSuffix: string;
}

export const SHORTCUT_ACTION_SPECS: ShortcutActionSpec[] = [
  { id: "quickConnect", titleKey: "wb.quickConnectFull", macSuffix: "Shift+K", winSuffix: "Shift+K" },
  { id: "newLocal", titleKey: "wb.newLocalTerminal", macSuffix: "T", winSuffix: "Shift+T" },
  { id: "newConnection", titleKey: "wb.newConnection", macSuffix: "Shift+N", winSuffix: "Shift+N" },
  { id: "preferences", titleKey: "wb.preferences", macSuffix: ",", winSuffix: "," },
  { id: "closeTab", titleKey: "关闭当前标签", macSuffix: "W", winSuffix: "Shift+W" },
  { id: "toggleSplit", titleKey: "wb.splitHorizontal", macSuffix: "\\", winSuffix: "Shift+D" },
  { id: "splitGrid", titleKey: "wb.splitGrid", macSuffix: "Shift+D", winSuffix: "Alt+D" },
  { id: "focusPrevPane", titleKey: "聚焦上一分栏", macSuffix: "Alt+ArrowLeft", winSuffix: "Alt+ArrowLeft" },
  { id: "focusNextPane", titleKey: "聚焦下一分栏", macSuffix: "Alt+ArrowRight", winSuffix: "Alt+ArrowRight" },
  { id: "toggleSidebar", titleKey: "wb.toggleSidebar", macSuffix: "B", winSuffix: "Shift+B" },
  { id: "toggleInspector", titleKey: "wb.toggleInspector", macSuffix: "I", winSuffix: "Shift+I" },
  { id: "terminalFind", titleKey: "term.findShortcutTitle", macSuffix: "F", winSuffix: "Shift+F" },
];

export function buildDefaultShortcuts(modLabel: string): Record<string, string> {
  const isMac = modLabel === "⌘";
  const out: Record<string, string> = {};
  for (const item of SHORTCUT_ACTION_SPECS) {
    out[item.id] = `${modLabel}${isMac ? item.macSuffix : item.winSuffix}`;
  }
  return out;
}

const LEGACY_WIN_UNSHIFTED: Record<string, string> = {
  newLocal: "CTRL+T",
  closeTab: "CTRL+W",
  toggleSidebar: "CTRL+B",
  toggleInspector: "CTRL+I",
};

export function parseShortcutsJson(
  raw: string | undefined,
  modLabel: string
): Record<string, string> {
  const defaults = buildDefaultShortcuts(modLabel);
  if (!raw || !raw.trim()) return defaults;
  try {
    const parsed = JSON.parse(raw) as Record<string, string>;
    if (parsed && typeof parsed === "object") {
      const merged = { ...defaults, ...parsed };
      if (modLabel !== "⌘") {
        for (const [k, legacyCombo] of Object.entries(LEGACY_WIN_UNSHIFTED)) {
          if ((merged[k] || "").trim().toUpperCase() === legacyCombo) {
            merged[k] = defaults[k];
          }
        }
      }
      return merged;
    }
  } catch {
    // ignore malformed JSON
  }
  return defaults;
}

export function findShortcutConflicts(
  shortcuts: Record<string, string>
): Record<string, string[]> {
  const byCombo = new Map<string, string[]>();
  for (const spec of SHORTCUT_ACTION_SPECS) {
    const val = (shortcuts[spec.id] || "").trim().toUpperCase();
    if (!val) continue;
    const list = byCombo.get(val) || [];
    list.push(spec.id);
    byCombo.set(val, list);
  }
  const conflicts: Record<string, string[]> = {};
  for (const ids of byCombo.values()) {
    if (ids.length > 1) {
      for (const id of ids) {
        conflicts[id] = ids.filter((x) => x !== id);
      }
    }
  }
  return conflicts;
}

export const RELEASE_HISTORY_META = {
  currentVersion: "1.0.0",
  buildNumber: "1015",
  releasesUrl: "https://github.com/LYX9527/fast-shell/releases",
} as const;
