import React, { useMemo, useState } from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { Minus, Plus } from "lucide-react";
import { Backend, isTauriRuntime } from "../../../api";
import { useI18n } from "../../../i18n";
import type {
  SystemEnvironmentInfo,
  WorkbenchSettings,
} from "../../../types";
import {
  type DropdownChoice,
  WorkbenchDisclosure,
  WorkbenchDropdown,
  WorkbenchSegmented,
  WorkbenchSwitch,
} from "../WorkbenchControls";
import {
  ANSI_COLOR_ROLES,
  CHROME_COLOR_ROLES,
  DEFAULT_TERMINAL_COLORS,
  dispatchTerminalAppearanceEvent,
  parseItermColorsXml,
  serializeTerminalColorsJson,
  type TerminalColorScheme,
} from "./preferencesData";

export { ShortcutsSettingsSection } from "./ShortcutsSettingsSection";

function formatShellDisplayName(shellPath: string): string {
  const lower = shellPath.toLowerCase();
  if (lower === "pwsh.exe" || lower.endsWith("\\pwsh.exe") || lower.endsWith("/pwsh")) {
    return `PowerShell 7 (${shellPath})`;
  }
  if (lower === "powershell.exe" || lower.endsWith("\\powershell.exe")) {
    return `Windows PowerShell (${shellPath})`;
  }
  if (lower === "cmd.exe" || lower.endsWith("\\cmd.exe")) {
    return `Command Prompt (${shellPath})`;
  }
  if (lower === "wsl.exe" || lower.endsWith("\\wsl.exe")) {
    return `WSL (${shellPath})`;
  }
  if (lower.endsWith("/zsh")) return `zsh (${shellPath})`;
  if (lower.endsWith("/bash") || lower.endsWith("\\bash.exe")) {
    return `bash (${shellPath})`;
  }
  if (lower.endsWith("/fish")) return `fish (${shellPath})`;
  return shellPath;
}

export const GeneralSettingsSection: React.FC<{
  draft: WorkbenchSettings;
  setDraft: React.Dispatch<React.SetStateAction<WorkbenchSettings>>;
  onChange: (next: WorkbenchSettings) => void;
  envInfo: SystemEnvironmentInfo | null;
}> = ({ draft, setDraft, onChange, envInfo }) => {
  const { t, platform } = useI18n();

  const shellChoices = useMemo<DropdownChoice<string>[]>(() => {
    const discovered =
      envInfo && envInfo.availableShells.length > 0
        ? envInfo.availableShells
        : platform === "macos"
        ? ["/bin/zsh", "/bin/bash"]
        : ["pwsh.exe", "powershell.exe", "cmd.exe", "wsl.exe"];
    const out: DropdownChoice<string>[] = [
      { value: "", label: t("使用系统登录 Shell") },
      ...discovered.map((sh) => ({
        value: sh,
        label: formatShellDisplayName(sh),
      })),
    ];
    if (
      draft.defaultShell &&
      !out.some((c) => c.value === draft.defaultShell)
    ) {
      out.push({
        value: draft.defaultShell,
        label: `${draft.defaultShell} (${t("自定义")})`,
      });
    }
    return out;
  }, [envInfo, platform, draft.defaultShell, t]);

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 12 }}>
      <div
        style={{
          display: "flex",
          alignItems: "flex-start",
          justifyContent: "space-between",
          gap: 13,
        }}
      >
        <div style={{ flex: 1 }}>
          <div style={{ fontWeight: 500 }}>{t("界面外观")}</div>
          <div style={{ fontSize: 11, color: "var(--fs-muted)", marginTop: 4 }}>
            {t("立即应用到 FastShell 窗口和未自定义配色的终端。")}
          </div>
        </div>
        <div style={{ width: 225 }}>
          <WorkbenchDropdown
            value={draft.theme}
            choices={[
              { value: "system", label: t("跟随系统") },
              { value: "dark", label: t("深色") },
              { value: "light", label: t("浅色") },
            ]}
            onChange={(theme) => {
              const next = { ...draft, theme };
              setDraft(next);
              onChange(next);
            }}
          />
        </div>
      </div>

      <div className="fs-rule" />

      <div
        style={{
          display: "flex",
          alignItems: "flex-start",
          justifyContent: "space-between",
          gap: 13,
        }}
      >
        <div style={{ flex: 1 }}>
          <div style={{ fontWeight: 500 }}>{t("界面语言")}</div>
          <div style={{ fontSize: 11, color: "var(--fs-muted)", marginTop: 4 }}>
            {t("已翻译的界面随设置立即更新。")}
          </div>
        </div>
        <div style={{ width: 225 }}>
          <WorkbenchDropdown
            value={draft.language}
            choices={[
              { value: "zh-Hans", label: "简体中文" },
              { value: "en", label: "English" },
            ]}
            onChange={(language) => {
              const next = { ...draft, language };
              setDraft(next);
              onChange(next);
            }}
          />
        </div>
      </div>

      <div className="fs-rule" />

      <div
        style={{
          display: "flex",
          alignItems: "flex-start",
          justifyContent: "space-between",
          gap: 13,
        }}
      >
        <div style={{ flex: 1 }}>
          <div style={{ fontWeight: 500 }}>{t("默认 Shell")}</div>
          <div style={{ fontSize: 11, color: "var(--fs-muted)", marginTop: 4 }}>
            {t("只影响新建的本地终端，不会更改系统登录 Shell 或远端 Shell。")}
          </div>
        </div>
        <div style={{ width: 225 }}>
          <WorkbenchDropdown
            value={draft.defaultShell || ""}
            choices={shellChoices}
            onChange={(defaultShell) => setDraft({ ...draft, defaultShell })}
          />
        </div>
      </div>
    </div>
  );
};

export const TerminalSettingsSection: React.FC<{
  draft: WorkbenchSettings;
  setDraft: React.Dispatch<React.SetStateAction<WorkbenchSettings>>;
  scrollbackText: string;
  setScrollbackText: React.Dispatch<React.SetStateAction<string>>;
  colors: TerminalColorScheme;
  setColors: React.Dispatch<React.SetStateAction<TerminalColorScheme>>;
  colorsCustomized: boolean;
  setColorsCustomized: React.Dispatch<React.SetStateAction<boolean>>;
  envInfo: SystemEnvironmentInfo | null;
}> = ({
  draft,
  setDraft,
  scrollbackText,
  setScrollbackText,
  colors,
  setColors,
  colorsCustomized,
  setColorsCustomized,
  envInfo,
}) => {
  const { t } = useI18n();
  const [showAnsiRoles, setShowAnsiRoles] = useState(false);
  const [importNotice, setImportNotice] = useState<{
    ok: boolean;
    text: string;
  } | null>(null);

  const fontChoices = useMemo<DropdownChoice<string>[]>(() => {
    const installed =
      envInfo && envInfo.monospaceFonts.length > 0
        ? envInfo.monospaceFonts
        : ["JetBrains Mono", "Cascadia Mono", "Consolas", "SF Mono", "Menlo"];
    const out: DropdownChoice<string>[] = [
      { value: "system", label: t("系统等宽字体") },
      ...installed.map((f) => ({ value: f, label: f })),
    ];
    const current = draft.terminalFontFamily || "system";
    if (current !== "system" && !out.some((c) => c.value === current)) {
      out.push({ value: current, label: `${current} (${t("回退等宽")})` });
    }
    return out;
  }, [envInfo, draft.terminalFontFamily, t]);

  const applyColorScheme = (
    nextScheme: TerminalColorScheme,
    customized: boolean
  ) => {
    setColors(nextScheme);
    setColorsCustomized(customized);
    const json = serializeTerminalColorsJson(nextScheme, customized);
    const nextDraft = { ...draft, terminalColorsJson: json };
    setDraft(nextDraft);
    dispatchTerminalAppearanceEvent(nextDraft, nextScheme, customized);
  };

  const handleImportItermColors = async () => {
    setImportNotice(null);
    try {
      const picked = await openFileDialog({
        multiple: false,
        filters: [
          {
            name: "iTerm2 Colors",
            extensions: ["itermcolors", "plist", "xml"],
          },
        ],
      });
      if (typeof picked !== "string" || !picked || !isTauriRuntime()) return;
      const xmlText = await Backend.readLocalTextFile(picked);
      const imported = parseItermColorsXml(xmlText);
      const merged: TerminalColorScheme = { ...colors, ...imported };
      applyColorScheme(merged, true);
      setImportNotice({
        ok: true,
        text: `${t("已导入 iTerm2 配色")}（${Object.keys(imported).length} ${t("项")}）`,
      });
    } catch (e) {
      setImportNotice({ ok: false, text: String(e) });
    }
  };

  return (
    <div
      style={{
        display: "grid",
        gridTemplateColumns: "1fr 1.25fr",
        gap: 20,
        alignItems: "start",
      }}
    >
      <div style={{ display: "flex", flexDirection: "column", gap: 10 }}>
        <div style={{ fontWeight: 600 }}>{t("字体和历史记录")}</div>
        <WorkbenchDropdown
          value={draft.terminalFontFamily || "system"}
          choices={fontChoices}
          onChange={(terminalFontFamily) => {
            const next = { ...draft, terminalFontFamily };
            setDraft(next);
            dispatchTerminalAppearanceEvent(next, colors, colorsCustomized);
          }}
        />

        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            minHeight: 29,
          }}
        >
          <span style={{ fontWeight: 500 }}>{t("字号")} (8–32)</span>
          <div
            style={{
              width: 112,
              height: 28,
              borderRadius: 5,
              background: "var(--fs-listing)",
              border: "1px solid var(--fs-track)",
              display: "flex",
              alignItems: "center",
              padding: "0 2px",
            }}
          >
            <button
              type="button"
              className="fs-btn-icon sm"
              style={{ color: "var(--fs-accent)" }}
              disabled={draft.terminalFontSize <= 8}
              onClick={() => {
                const next = {
                  ...draft,
                  terminalFontSize: Math.max(8, draft.terminalFontSize - 1),
                };
                setDraft(next);
                dispatchTerminalAppearanceEvent(next, colors, colorsCustomized);
              }}
            >
              <Minus size={11} />
            </button>
            <span
              className="fs-mono"
              style={{ flex: 1, textAlign: "center", fontSize: 12 }}
            >
              {`${draft.terminalFontSize} ${t("点")}`}
            </span>
            <button
              type="button"
              className="fs-btn-icon sm"
              style={{ color: "var(--fs-accent)" }}
              disabled={draft.terminalFontSize >= 32}
              onClick={() => {
                const next = {
                  ...draft,
                  terminalFontSize: Math.min(32, draft.terminalFontSize + 1),
                };
                setDraft(next);
                dispatchTerminalAppearanceEvent(next, colors, colorsCustomized);
              }}
            >
              <Plus size={11} />
            </button>
          </div>
        </div>

        <div className="fs-rule" />

        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <span style={{ fontWeight: 500 }}>{t("滚动历史行数")}</span>
          <input
            className="fs-input fs-mono"
            style={{ width: 92 }}
            value={scrollbackText}
            onChange={(e) => setScrollbackText(e.target.value)}
          />
        </div>
        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t("范围 0–20,000 行。滚动历史上限仅对新终端生效；设为 0 将禁用滚动历史。")}
        </div>

        <div className="fs-rule" />

        <WorkbenchSwitch
          checked={draft.terminalCopyOnSelect ?? true}
          onChange={(terminalCopyOnSelect) =>
            setDraft({ ...draft, terminalCopyOnSelect })
          }
          label={t("term.copyOnSelect")}
        />
        <WorkbenchSwitch
          checked={Boolean(draft.terminalRightClickPaste)}
          onChange={(terminalRightClickPaste) =>
            setDraft({ ...draft, terminalRightClickPaste })
          }
          label={t("term.rightClickPaste")}
        />
        <WorkbenchSwitch
          checked={draft.terminalKeywordHighlight ?? true}
          onChange={(terminalKeywordHighlight) =>
            setDraft({ ...draft, terminalKeywordHighlight })
          }
          label={t("term.keywordHighlight")}
        />
        <WorkbenchSwitch
          checked={draft.terminalCursorBlink ?? true}
          onChange={(terminalCursorBlink) => {
            const next = { ...draft, terminalCursorBlink };
            setDraft(next);
            dispatchTerminalAppearanceEvent(next, colors, colorsCustomized);
          }}
          label={t("term.cursorBlink")}
        />
        <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
          <span style={{ fontSize: 11.5, fontWeight: 500 }}>
            {t("term.cursorStyle")}
          </span>
          <WorkbenchSegmented
            value={draft.terminalCursorStyle || "block"}
            onChange={(terminalCursorStyle) => {
              const next = { ...draft, terminalCursorStyle };
              setDraft(next);
              dispatchTerminalAppearanceEvent(next, colors, colorsCustomized);
            }}
            options={[
              { value: "block", label: "Block" },
              { value: "bar", label: "Bar" },
              { value: "underline", label: "Underline" },
            ]}
          />
        </div>
      </div>

      <div style={{ display: "flex", flexDirection: "column", gap: 9 }}>
        <div style={{ fontWeight: 600 }}>{t("配色")} (22 Roles)</div>

        <div
          className="fs-mono"
          style={{
            padding: 10,
            borderRadius: 5,
            background: colors.background,
            border: "1px solid var(--fs-track)",
            fontSize: Math.min(16, Math.max(11, draft.terminalFontSize)),
            display: "flex",
            flexDirection: "column",
            gap: 5,
          }}
        >
          <div style={{ display: "flex", alignItems: "center" }}>
            <span style={{ color: colors.green }}>fastshell</span>
            <span style={{ color: colors.foreground }}>:</span>
            <span style={{ color: colors.blue }}>~</span>
            <span style={{ color: colors.foreground }}>
              {"$ printf 'hello\\n'"}
            </span>
            <span
              style={{
                display: "inline-block",
                width: 7,
                height: Math.min(16, Math.max(11, draft.terminalFontSize)),
                background: colors.cursor,
                color: colors.cursorText,
                marginLeft: 3,
              }}
            />
          </div>
          <div>
            <span
              style={{
                background: colors.selection,
                color: colors.selectionText,
                padding: "0 3px",
              }}
            >
              hello
            </span>
          </div>
          <div
            style={{
              display: "flex",
              height: 5,
              borderRadius: 2,
              overflow: "hidden",
            }}
          >
            {ANSI_COLOR_ROLES.map((meta) => (
              <span
                key={meta.key}
                title={meta.labelKey}
                style={{ flex: 1, background: colors[meta.key] }}
              />
            ))}
          </div>
        </div>

        <div
          style={{
            display: "grid",
            gridTemplateColumns: "1fr 1fr",
            gap: "4px 14px",
          }}
        >
          {CHROME_COLOR_ROLES.map((sw) => (
            <label
              key={sw.key}
              style={{
                display: "flex",
                alignItems: "center",
                justifyContent: "space-between",
                minHeight: 23,
                fontSize: 12,
                color: "var(--fs-muted)",
                cursor: "pointer",
              }}
            >
              <span>{t(sw.labelKey)}</span>
              <input
                type="color"
                value={colors[sw.key]}
                onChange={(e) =>
                  applyColorScheme({ ...colors, [sw.key]: e.target.value }, true)
                }
                style={{
                  width: 24,
                  height: 18,
                  padding: 0,
                  border: "1px solid var(--fs-edge)",
                  borderRadius: 3,
                  background: "transparent",
                  cursor: "pointer",
                }}
              />
            </label>
          ))}
        </div>

        <WorkbenchDisclosure
          open={showAnsiRoles}
          onToggle={() => setShowAnsiRoles((v) => !v)}
          title={t("16 色 ANSI 调色板（标准 0–7 与高亮 8–15）")}
        >
          <div
            style={{
              display: "grid",
              gridTemplateColumns: "1fr 1fr",
              gap: "4px 12px",
              paddingTop: 4,
            }}
          >
            {ANSI_COLOR_ROLES.map((sw) => (
              <label
                key={sw.key}
                style={{
                  display: "flex",
                  alignItems: "center",
                  justifyContent: "space-between",
                  minHeight: 22,
                  fontSize: 11,
                  color: "var(--fs-muted)",
                  cursor: "pointer",
                }}
              >
                <span>{t(sw.labelKey)}</span>
                <input
                  type="color"
                  value={colors[sw.key]}
                  onChange={(e) =>
                    applyColorScheme(
                      { ...colors, [sw.key]: e.target.value },
                      true
                    )
                  }
                  style={{
                    width: 22,
                    height: 16,
                    padding: 0,
                    border: "1px solid var(--fs-edge)",
                    borderRadius: 3,
                    background: "transparent",
                    cursor: "pointer",
                  }}
                />
              </label>
            ))}
          </div>
        </WorkbenchDisclosure>

        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {colorsCustomized
            ? t("自定义配色已锁定，不会随界面深浅外观自动切换。")
            : t("终端配色跟随界面外观。")}
        </div>

        <div className="fs-rule" />

        <div style={{ display: "flex", gap: 8, flexWrap: "wrap" }}>
          <button
            type="button"
            className="fs-btn compact"
            onClick={() => void handleImportItermColors()}
          >
            {t("导入 iTerm2 配色…")}
          </button>
          <button
            type="button"
            className="fs-btn compact"
            disabled={!colorsCustomized}
            onClick={() =>
              applyColorScheme({ ...DEFAULT_TERMINAL_COLORS }, false)
            }
          >
            {t("恢复跟随界面外观")}
          </button>
        </div>

        {importNotice && (
          <div
            style={{
              fontSize: 11,
              color: importNotice.ok ? "var(--fs-good)" : "var(--fs-warning)",
            }}
          >
            {importNotice.text}
          </div>
        )}
      </div>
    </div>
  );
};
