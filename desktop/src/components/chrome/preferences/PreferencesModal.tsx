import React, { useEffect, useMemo, useState } from "react";
import {
  Cloud,
  FileSearch,
  FileText,
  KeyRound,
  Keyboard,
  RefreshCw,
  ShieldAlert,
  ShieldCheck,
  SlidersHorizontal,
  Sparkles,
  SquareTerminal,
  X,
} from "lucide-react";
import { Backend, isTauriRuntime } from "../../../api";
import { useI18n } from "../../../i18n";
import type {
  SystemEnvironmentInfo,
  WorkbenchSettings,
} from "../../../types";
import { CommandAuditSettingsSection } from "./AuditAndDiagSheets";
import {
  CloudSyncSettingsSection,
  SecuritySshVaultSettingsSection,
} from "./CloudSyncSettingsSection";
import {
  DiagnosticsSettingsSection,
  SoftwareUpdateSettingsSection,
} from "./DiagnosticsAndUpdateSections";
import {
  GeneralSettingsSection,
  ShortcutsSettingsSection,
  TerminalSettingsSection,
} from "./GeneralTerminalShortcutsSections";
import {
  buildDefaultShortcuts,
  DEFAULT_TERMINAL_COLORS,
  dispatchTerminalAppearanceEvent,
  parseShortcutsJson,
  parseTerminalColorsJson,
  serializeTerminalColorsJson,
  type SettingsSectionId,
  type TerminalColorScheme,
} from "./preferencesData";
import {
  AiSettingsSection,
  ConfigurationSettingsSection,
} from "./SecurityAndAiSections";
import { McpGatewaySettingsSection } from "../McpGatewaySettingsSection";

export type { SettingsSectionId } from "./preferencesData";

/* ============================================================================
   1:1 SETTINGS WINDOW (TerminalSettingsView.swift — 820×500)
   常规 | 终端外观 | 快捷键 | AI | 诊断 | 命令审计 | 配置 | 软件更新
   ============================================================================ */

export const PreferencesModal: React.FC<{
  settings: WorkbenchSettings;
  initialSection?: SettingsSectionId;
  onChange: (next: WorkbenchSettings) => void;
  onSave: (next: WorkbenchSettings, apiKey?: string) => Promise<void>;
  onClose: () => void;
}> = ({
  settings,
  initialSection = "general",
  onChange,
  onSave,
  onClose,
}) => {
  const { t, platform } = useI18n();
  const modLabel = platform === "macos" ? "⌘" : "Ctrl+";

  const [section, setSection] = useState<SettingsSectionId>(initialSection);
  const [envInfo, setEnvInfo] = useState<SystemEnvironmentInfo | null>(null);

  const initialParsedColors = useMemo(
    () => parseTerminalColorsJson(settings.terminalColorsJson),
    [settings.terminalColorsJson]
  );

  const [draft, setDraft] = useState<WorkbenchSettings>(() => ({
    ...settings,
    terminalFontFamily: settings.terminalFontFamily || "system",
    terminalScrollback: settings.terminalScrollback ?? 10000,
    aiEnabled: settings.aiEnabled ?? false,
    diagnosticsEnabled: settings.diagnosticsEnabled ?? false,
    autoUpdateCheck: settings.autoUpdateCheck ?? true,
  }));
  const [scrollbackText, setScrollbackText] = useState(
    String(settings.terminalScrollback ?? 10000)
  );
  const [colors, setColors] = useState<TerminalColorScheme>(
    initialParsedColors.scheme
  );
  const [colorsCustomized, setColorsCustomized] = useState<boolean>(
    initialParsedColors.customized
  );

  const [shortcuts, setShortcuts] = useState<Record<string, string>>(() =>
    parseShortcutsJson(settings.shortcutsJson, modLabel)
  );
  const [recordingKey, setRecordingKey] = useState<string | null>(null);

  useEffect(() => {
    if (!isTauriRuntime()) return;
    void Backend.getSystemEnvironmentInfo()
      .then(setEnvInfo)
      .catch(() => {});
  }, []);

  const handleUpdateShortcuts = (nextMap: Record<string, string>) => {
    setShortcuts(nextMap);
    const json = JSON.stringify(nextMap);
    setDraft((prev) => ({ ...prev, shortcutsJson: json }));
  };

  const handleReloadedFromDisk = (reloaded: WorkbenchSettings) => {
    const parsedCol = parseTerminalColorsJson(reloaded.terminalColorsJson);
    const parsedShort = parseShortcutsJson(reloaded.shortcutsJson, modLabel);
    setDraft({
      ...reloaded,
      terminalFontFamily: reloaded.terminalFontFamily || "system",
      terminalScrollback: reloaded.terminalScrollback ?? 10000,
    });
    setScrollbackText(String(reloaded.terminalScrollback ?? 10000));
    setColors(parsedCol.scheme);
    setColorsCustomized(parsedCol.customized);
    setShortcuts(parsedShort);
    onChange(reloaded);
    dispatchTerminalAppearanceEvent(
      reloaded,
      parsedCol.scheme,
      parsedCol.customized
    );
  };

  const hasEdits = useMemo(() => {
    const sb = Number(scrollbackText);
    return (
      draft.theme !== settings.theme ||
      draft.language !== settings.language ||
      draft.terminalFontSize !== settings.terminalFontSize ||
      (draft.terminalFontFamily || "system") !==
        (settings.terminalFontFamily || "system") ||
      sb !== (settings.terminalScrollback ?? 10000) ||
      draft.defaultShell !== settings.defaultShell ||
      (draft.terminalColorsJson || "") !== (settings.terminalColorsJson || "") ||
      (draft.shortcutsJson || "") !== (settings.shortcutsJson || "")
    );
  }, [draft, settings, scrollbackText]);

  const scrollbackNum = Number(scrollbackText);
  const validationIssue =
    !Number.isInteger(scrollbackNum) ||
    scrollbackNum < 0 ||
    scrollbackNum > 20000
      ? t("请输入 0 到 20,000 之间的整数。")
      : draft.terminalFontSize < 8 || draft.terminalFontSize > 32
      ? t("终端字号需在 8 到 32 点之间。")
      : null;

  const sections: {
    id: SettingsSectionId;
    navTitle: string;
    headerTitle: string;
    icon: React.ReactNode;
  }[] = [
    {
      id: "general",
      navTitle: t("常规"),
      headerTitle: t("常规"),
      icon: <SlidersHorizontal size={12} />,
    },
    {
      id: "terminal",
      navTitle: t("终端外观"),
      headerTitle: t("终端外观"),
      icon: <SquareTerminal size={12} />,
    },
    {
      id: "shortcuts",
      navTitle: t("快捷键"),
      headerTitle: t("快捷键"),
      icon: <Keyboard size={12} />,
    },
    {
      id: "security",
      navTitle: t("sshVault.title"),
      headerTitle: t("sshVault.title"),
      icon: <KeyRound size={12} />,
    },
    {
      id: "sync",
      navTitle: t("sync.navTitle"),
      headerTitle: t("sync.headerTitle"),
      icon: <Cloud size={12} />,
    },
    {
      id: "ai",
      navTitle: "AI",
      headerTitle: "AI",
      icon: <Sparkles size={12} />,
    },
    {
      id: "mcp",
      navTitle: "MCP & CLI",
      headerTitle: "MCP & CLI 零信任网关",
      icon: <ShieldCheck size={12} />,
    },
    {
      id: "diagnostics",
      navTitle: t("诊断"),
      headerTitle: t("诊断"),
      icon: <FileSearch size={12} />,
    },
    {
      id: "audit",
      navTitle: t("命令审计"),
      headerTitle: t("终端命令审计"),
      icon: <ShieldAlert size={12} />,
    },
    {
      id: "configuration",
      navTitle: t("配置"),
      headerTitle: t("配置文件"),
      icon: <FileText size={12} />,
    },
    {
      id: "updates",
      navTitle: t("软件更新"),
      headerTitle: t("软件更新"),
      icon: <RefreshCw size={12} />,
    },
  ];

  const currentSec = sections.find((s) => s.id === section) ?? sections[0];
  const showFooter =
    section === "general" ||
    section === "terminal" ||
    section === "shortcuts" ||
    section === "configuration";

  const handleSaveSettings = async () => {
    if (validationIssue) return;
    const colorsJson = serializeTerminalColorsJson(colors, colorsCustomized);
    const shortcutsJson = JSON.stringify(shortcuts);
    const next: WorkbenchSettings = {
      ...draft,
      terminalScrollback: scrollbackNum,
      terminalColorsJson: colorsJson,
      shortcutsJson,
    };
    setDraft(next);
    onChange(next);
    await onSave(next);
    dispatchTerminalAppearanceEvent(next, colors, colorsCustomized);
    if (isTauriRuntime()) {
      void Backend.getSystemEnvironmentInfo()
        .then(setEnvInfo)
        .catch(() => {});
    }
  };

  const handleResetDefaults = () => {
    const defShortcuts = buildDefaultShortcuts(modLabel);
    const def: WorkbenchSettings = {
      ...draft,
      theme: "dark",
      language: "zh-Hans",
      terminalFontSize: 13,
      terminalFontFamily: "system",
      terminalScrollback: 10000,
      defaultShell: "",
      terminalColorsJson: "",
      shortcutsJson: JSON.stringify(defShortcuts),
    };
    setDraft(def);
    setScrollbackText("10000");
    setColors({ ...DEFAULT_TERMINAL_COLORS });
    setColorsCustomized(false);
    setShortcuts(defShortcuts);
    dispatchTerminalAppearanceEvent(def, DEFAULT_TERMINAL_COLORS, false);
  };

  return (
    <div className="fs-modal-backdrop">
      <div
        className="fs-modal"
        style={{
          width: 820,
          height: 500,
          display: "flex",
          flexDirection: "row",
          overflow: "hidden",
        }}
        onClick={(e) => e.stopPropagation()}
      >
        {/* Left 170px Navigation Sidebar */}
        <aside
          style={{
            width: 170,
            flexShrink: 0,
            background: "var(--fs-listing)",
            borderRight: "1px solid var(--fs-track)",
            padding: "14px 8px 10px",
            display: "flex",
            flexDirection: "column",
            gap: 3,
          }}
        >
          {sections.map((item) => {
            const selected = item.id === section;
            return (
              <button
                key={item.id}
                type="button"
                onClick={() => {
                  setRecordingKey(null);
                  setSection(item.id);
                }}
                style={{
                  position: "relative",
                  height: 29,
                  padding: "0 9px",
                  borderRadius: 4,
                  border: "none",
                  background: selected ? "var(--fs-selected)" : "transparent",
                  color: selected ? "var(--fs-ink)" : "var(--fs-muted)",
                  fontSize: 12,
                  fontWeight: selected ? 600 : 500,
                  display: "flex",
                  alignItems: "center",
                  gap: 8,
                  cursor: "pointer",
                  textAlign: "left",
                }}
              >
                {selected && (
                  <span
                    style={{
                      position: "absolute",
                      left: 0,
                      top: 5,
                      bottom: 5,
                      width: 2,
                      background: "var(--fs-accent)",
                    }}
                  />
                )}
                <span
                  style={{
                    width: 16,
                    display: "inline-flex",
                    justifyContent: "center",
                    color: "var(--fs-accent)",
                  }}
                >
                  {item.icon}
                </span>
                <span>{item.navTitle}</span>
              </button>
            );
          })}
          <div style={{ flex: 1 }} />
        </aside>

        {/* Right Content Column */}
        <div
          style={{
            flex: 1,
            minWidth: 0,
            display: "flex",
            flexDirection: "column",
            background: "var(--fs-surface)",
          }}
        >
          {/* 43px Section Header */}
          <div
            style={{
              height: 43,
              minHeight: 43,
              padding: "0 16px 0 20px",
              borderBottom: "1px solid var(--fs-track)",
              display: "flex",
              alignItems: "center",
              justifyContent: "space-between",
            }}
          >
            <span style={{ fontSize: 16, fontWeight: 600 }}>
              {currentSec.headerTitle}
            </span>
            <button
              type="button"
              className="fs-btn-icon sm"
              title={t("common.close")}
              onClick={onClose}
            >
              <X size={14} />
            </button>
          </div>

          {/* Scrollable Section Body */}
          <div
            style={{
              flex: 1,
              minHeight: 0,
              overflowY: "auto",
              padding: "16px 20px",
            }}
          >
            {section === "general" && (
              <GeneralSettingsSection
                draft={draft}
                setDraft={setDraft}
                onChange={onChange}
                envInfo={envInfo}
              />
            )}

            {section === "terminal" && (
              <TerminalSettingsSection
                draft={draft}
                setDraft={setDraft}
                scrollbackText={scrollbackText}
                setScrollbackText={setScrollbackText}
                colors={colors}
                setColors={setColors}
                colorsCustomized={colorsCustomized}
                setColorsCustomized={setColorsCustomized}
                envInfo={envInfo}
              />
            )}

            {section === "shortcuts" && (
              <ShortcutsSettingsSection
                shortcuts={shortcuts}
                onUpdateShortcuts={handleUpdateShortcuts}
                recordingKey={recordingKey}
                setRecordingKey={setRecordingKey}
              />
            )}

            {section === "security" && <SecuritySshVaultSettingsSection />}

            {section === "sync" && <CloudSyncSettingsSection />}

            {section === "ai" && (
              <AiSettingsSection
                draft={draft}
                setDraft={setDraft}
                onChange={onChange}
                onSave={onSave}
              />
            )}

            {section === "mcp" && <McpGatewaySettingsSection />}

            {section === "diagnostics" && (
              <DiagnosticsSettingsSection
                draft={draft}
                setDraft={setDraft}
                onChange={onChange}
                onSave={onSave}
                onJumpToAudit={() => setSection("audit")}
              />
            )}

            {section === "audit" && (
              <CommandAuditSettingsSection envInfo={envInfo} />
            )}

            {section === "configuration" && (
              <ConfigurationSettingsSection
                envInfo={envInfo}
                onReloadedSettings={handleReloadedFromDisk}
                onSaveSettings={handleSaveSettings}
              />
            )}

            {section === "updates" && (
              <SoftwareUpdateSettingsSection
                draft={draft}
                setDraft={setDraft}
                onChange={onChange}
                onSave={onSave}
              />
            )}
          </div>

          {showFooter && (
            <div
              style={{
                minHeight: 46,
                padding: "8px 14px",
                background: "var(--fs-listing)",
                borderTop: "1px solid var(--fs-track)",
                display: "flex",
                alignItems: "center",
                gap: 8,
                fontSize: 11,
              }}
            >
              {validationIssue ? (
                <span style={{ color: "var(--fs-warning)" }}>
                  {validationIssue}
                </span>
              ) : (
                <span style={{ color: "var(--fs-muted)" }}>
                  {hasEdits ? t("有未保存的更改") : t("无未保存的更改")}
                </span>
              )}
              <div style={{ flex: 1 }} />
              <button
                type="button"
                className="fs-btn"
                onClick={handleResetDefaults}
              >
                {t("恢复默认值")}
              </button>
              <button
                type="button"
                className="fs-btn fs-btn-primary"
                disabled={!hasEdits || Boolean(validationIssue)}
                onClick={() => void handleSaveSettings()}
              >
                {t("存储设置")}
              </button>
            </div>
          )}
        </div>
      </div>
    </div>
  );
};
