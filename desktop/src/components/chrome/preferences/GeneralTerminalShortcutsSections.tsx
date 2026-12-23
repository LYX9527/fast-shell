import React from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { Minus, MoreHorizontal, Plus, RotateCcw } from "lucide-react";
import { useI18n } from "../../../i18n";
import type { WorkbenchSettings } from "../../../types";
import { WorkbenchDropdown, WorkbenchMenuButton } from "../WorkbenchControls";
import {
  ANSI_STRIP_COLORS,
  DEFAULT_TERMINAL_COLORS,
  SHORTCUT_ACTION_SPECS,
  type TerminalColorScheme,
} from "./preferencesData";

export const GeneralSettingsSection: React.FC<{
  draft: WorkbenchSettings;
  setDraft: React.Dispatch<React.SetStateAction<WorkbenchSettings>>;
  onChange: (next: WorkbenchSettings) => void;
}> = ({ draft, setDraft, onChange }) => {
  const { t, platform } = useI18n();
  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 12 }}>
      {/* 界面外观 */}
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
          <div
            style={{
              fontSize: 11,
              color: "var(--fs-muted)",
              marginTop: 4,
            }}
          >
            {t("立即应用到 FastShell 窗口和未自定义配色的终端。")}
          </div>
        </div>
        <div style={{ width: 215 }}>
          <WorkbenchDropdown
            value={draft.theme}
            choices={[
              { value: "system", label: t("跟随系统") },
              { value: "dark", label: t("深色") },
              { value: "light", label: t("浅色") },
            ]}
            onChange={(theme) => {
              setDraft({ ...draft, theme });
              onChange({ ...draft, theme });
            }}
          />
        </div>
      </div>

      <div className="fs-rule" />

      {/* 界面语言 */}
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
          <div
            style={{
              fontSize: 11,
              color: "var(--fs-muted)",
              marginTop: 4,
            }}
          >
            {t("已翻译的界面随设置立即更新。")}
          </div>
        </div>
        <div style={{ width: 215 }}>
          <WorkbenchDropdown
            value={draft.language}
            choices={[
              { value: "zh-Hans", label: "简体中文" },
              { value: "en", label: "English" },
            ]}
            onChange={(language) => {
              setDraft({ ...draft, language });
              onChange({ ...draft, language });
            }}
          />
        </div>
      </div>

      <div className="fs-rule" />

      {/* 默认 Shell */}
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
          <div
            style={{
              fontSize: 11,
              color: "var(--fs-muted)",
              marginTop: 4,
            }}
          >
            {t("只影响新建的本地终端，不会更改系统登录 Shell 或远端 Shell。")}
          </div>
        </div>
        <div style={{ width: 215 }}>
          <WorkbenchDropdown
            value={draft.defaultShell || ""}
            choices={
              platform === "macos"
                ? [
                    { value: "", label: t("使用系统登录 Shell") },
                    { value: "/bin/zsh", label: "/bin/zsh" },
                    { value: "/bin/bash", label: "/bin/bash" },
                  ]
                : [
                    { value: "", label: t("使用系统登录 Shell") },
                    { value: "powershell.exe", label: "Windows PowerShell" },
                    { value: "pwsh.exe", label: "PowerShell 7 (pwsh)" },
                    { value: "cmd.exe", label: "Command Prompt (cmd.exe)" },
                    { value: "wsl.exe", label: "WSL (wsl.exe)" },
                  ]
            }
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
}> = ({
  draft,
  setDraft,
  scrollbackText,
  setScrollbackText,
  colors,
  setColors,
  colorsCustomized,
  setColorsCustomized,
}) => {
  const { t } = useI18n();
  return (
    <div
      style={{
        display: "grid",
        gridTemplateColumns: "1fr 1.15fr",
        gap: 22,
        alignItems: "start",
      }}
    >
      {/* Left Column: 字体和历史记录 */}
      <div style={{ display: "flex", flexDirection: "column", gap: 10 }}>
        <div style={{ fontWeight: 600 }}>{t("字体和历史记录")}</div>
        <WorkbenchDropdown
          value={draft.terminalFontFamily || "system"}
          choices={[
            { value: "system", label: t("系统等宽字体") },
            { value: "Cascadia Mono", label: "Cascadia Mono" },
            { value: "JetBrains Mono", label: "JetBrains Mono" },
            { value: "Consolas", label: "Consolas" },
            { value: "SF Mono", label: "SF Mono" },
          ]}
          onChange={(terminalFontFamily) =>
            setDraft({ ...draft, terminalFontFamily })
          }
        />

        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            minHeight: 29,
          }}
        >
          <span style={{ fontWeight: 500 }}>{t("字号")}</span>
          <div
            style={{
              width: 106,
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
              disabled={draft.terminalFontSize <= 10}
              onClick={() =>
                setDraft({
                  ...draft,
                  terminalFontSize: Math.max(10, draft.terminalFontSize - 1),
                })
              }
            >
              <Minus size={11} />
            </button>
            <span
              className="fs-mono"
              style={{
                flex: 1,
                textAlign: "center",
                fontSize: 12,
              }}
            >
              {`${draft.terminalFontSize} ${t("点")}`}
            </span>
            <button
              type="button"
              className="fs-btn-icon sm"
              style={{ color: "var(--fs-accent)" }}
              disabled={draft.terminalFontSize >= 24}
              onClick={() =>
                setDraft({
                  ...draft,
                  terminalFontSize: Math.min(24, draft.terminalFontSize + 1),
                })
              }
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
            style={{ width: 84 }}
            value={scrollbackText}
            onChange={(e) => setScrollbackText(e.target.value)}
          />
        </div>
        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t("滚动历史上限仅对新终端生效。设为 0 将禁用滚动历史。")}
        </div>
      </div>

      {/* Right Column: 配色 */}
      <div style={{ display: "flex", flexDirection: "column", gap: 10 }}>
        <div style={{ fontWeight: 600 }}>{t("配色")}</div>

        {/* Live Terminal Preview Box */}
        <div
          className="fs-mono"
          style={{
            padding: 11,
            borderRadius: 5,
            background: colors.background,
            border: "1px solid var(--fs-track)",
            fontSize: draft.terminalFontSize,
            display: "flex",
            flexDirection: "column",
            gap: 6,
          }}
        >
          <div style={{ display: "flex", alignItems: "center" }}>
            <span style={{ color: colors.foreground }}>
              {"$ printf 'hello\\n'"}
            </span>
            <span
              style={{
                display: "inline-block",
                width: 2,
                height: draft.terminalFontSize,
                background: colors.cursor,
                marginLeft: 3,
              }}
            />
          </div>
          <div>
            <span
              style={{
                background: colors.selection,
                color: colors.selectionText,
                padding: "0 2px",
              }}
            >
              hello
            </span>
          </div>
          <div
            style={{
              display: "flex",
              height: 4,
              borderRadius: 2,
              overflow: "hidden",
            }}
          >
            {ANSI_STRIP_COLORS.map((hex, idx) => (
              <span key={idx} style={{ flex: 1, background: hex }} />
            ))}
          </div>
        </div>

        {/* 2x3 Color Swatches */}
        <div
          style={{
            display: "grid",
            gridTemplateColumns: "1fr 1fr",
            gap: "5px 14px",
          }}
        >
          {(
            [
              { key: "background", label: t("背景") },
              { key: "foreground", label: t("前景") },
              { key: "cursor", label: t("光标") },
              { key: "cursorText", label: t("光标文字") },
              { key: "selection", label: t("选区") },
              { key: "selectionText", label: t("选中文字") },
            ] as { key: keyof TerminalColorScheme; label: string }[]
          ).map((sw) => (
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
              <span>{sw.label}</span>
              <input
                type="color"
                value={colors[sw.key]}
                onChange={(e) => {
                  setColors({ ...colors, [sw.key]: e.target.value });
                  setColorsCustomized(true);
                }}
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

        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {colorsCustomized
            ? t("自定义配色不会随界面外观切换。")
            : t("终端配色跟随界面外观。")}
        </div>

        <div className="fs-rule" />

        <div style={{ display: "flex", gap: 8 }}>
          <button
            type="button"
            className="fs-btn compact"
            onClick={async () => {
              await openFileDialog({
                multiple: false,
                filters: [
                  {
                    name: "iTerm2 Colors",
                    extensions: ["itermcolors"],
                  },
                ],
              });
            }}
          >
            {t("导入 iTerm2 配色…")}
          </button>
          <button
            type="button"
            className="fs-btn compact"
            disabled={!colorsCustomized}
            onClick={() => {
              setColors({ ...DEFAULT_TERMINAL_COLORS });
              setColorsCustomized(false);
            }}
          >
            {t("恢复跟随界面外观")}
          </button>
        </div>
        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t("仅导入颜色。可通过 JSON 修改 16 个 ANSI 颜色。")}
        </div>
      </div>
    </div>
  );
};

export const ShortcutsSettingsSection: React.FC<{
  shortcuts: Record<string, string>;
  setShortcuts: React.Dispatch<React.SetStateAction<Record<string, string>>>;
  recordingKey: string | null;
  setRecordingKey: React.Dispatch<React.SetStateAction<string | null>>;
}> = ({ shortcuts, setShortcuts, recordingKey, setRecordingKey }) => {
  const { t, platform } = useI18n();
  const modLabel = platform === "macos" ? "⌘" : "Ctrl+";

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 5 }}>
      {SHORTCUT_ACTION_SPECS.map((spec, idx, arr) => {
        const defShortcut = `${modLabel}${spec.defaultSuffix}`;
        const isRec = recordingKey === spec.id;
        return (
          <React.Fragment key={spec.id}>
            <div
              style={{
                display: "flex",
                alignItems: "center",
                justifyContent: "space-between",
                minHeight: 31,
              }}
            >
              <span style={{ fontWeight: 500 }}>{t(spec.titleKey)}</span>
              <div
                style={{
                  width: 196,
                  display: "flex",
                  alignItems: "center",
                  gap: 6,
                }}
              >
                <button
                  type="button"
                  className="fs-btn compact fs-mono"
                  style={{
                    flex: 1,
                    height: 27,
                    borderColor: isRec ? "var(--fs-accent)" : undefined,
                    background: isRec
                      ? "var(--fs-selected)"
                      : "var(--fs-listing)",
                  }}
                  onClick={() => setRecordingKey(isRec ? null : spec.id)}
                  onKeyDown={(e) => {
                    if (!isRec) return;
                    e.preventDefault();
                    if (e.key === "Escape") {
                      setRecordingKey(null);
                      return;
                    }
                    if (["Control", "Shift", "Alt", "Meta"].includes(e.key)) {
                      return;
                    }
                    const parts: string[] = [];
                    if (e.metaKey || e.ctrlKey) {
                      parts.push(modLabel.replace("+", ""));
                    }
                    if (e.shiftKey) parts.push("Shift");
                    if (e.altKey) parts.push("Alt");
                    parts.push(e.key.toUpperCase());
                    setShortcuts({
                      ...shortcuts,
                      [spec.id]: parts.join("+"),
                    });
                    setRecordingKey(null);
                  }}
                >
                  {isRec
                    ? t("按下快捷键…")
                    : shortcuts[spec.id] || t("已停用")}
                </button>

                <WorkbenchMenuButton
                  ariaLabel={t("快捷键操作")}
                  align="right"
                  items={[
                    {
                      label: t("恢复默认快捷键"),
                      icon: <RotateCcw size={11} />,
                      onClick: () =>
                        setShortcuts({
                          ...shortcuts,
                          [spec.id]: defShortcut,
                        }),
                    },
                    {
                      label: t("停用快捷键"),
                      icon: <Minus size={11} />,
                      onClick: () =>
                        setShortcuts({
                          ...shortcuts,
                          [spec.id]: "",
                        }),
                    },
                  ]}
                >
                  <MoreHorizontal size={13} />
                </WorkbenchMenuButton>
              </div>
            </div>
            {idx < arr.length - 1 && <div className="fs-rule" />}
          </React.Fragment>
        );
      })}

      <div
        style={{
          fontSize: 11,
          color: "var(--fs-muted)",
          paddingTop: 7,
        }}
      >
        {t(
          platform === "macos"
            ? "点击快捷键后按下含 ⌘ 的组合键。用右侧菜单恢复默认或停用。"
            : "点击快捷键后按下含 Ctrl 的组合键。用右侧菜单恢复默认或停用。"
        )}
      </div>
    </div>
  );
};
