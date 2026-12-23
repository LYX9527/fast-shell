import React, { useMemo, useState } from "react";
import {
  FileSearch,
  FileText,
  Keyboard,
  RefreshCw,
  SlidersHorizontal,
  Sparkles,
  SquareTerminal,
  X,
} from "lucide-react";
import { useI18n } from "../../../i18n";
import type { WorkbenchSettings } from "../../../types";
import {
  DiagnosticsSettingsSection,
  DiagnosticsSubSheets,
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
  RELEASE_HISTORY_META,
  type SettingsSectionId,
  type TerminalColorScheme,
} from "./preferencesData";
import {
  AiSettingsSection,
  ConfigurationSettingsSection,
} from "./SecurityAndAiSections";

export type { SettingsSectionId } from "./preferencesData";

/* ============================================================================
   1:1 SETTINGS WINDOW (TerminalSettingsView.swift — 820×485, 7 Sections!)
   常规 | 终端外观 | 快捷键 | AI | 诊断 | 配置 | 软件更新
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
  const [section, setSection] = useState<SettingsSectionId>(initialSection);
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
  const [colors, setColors] = useState<TerminalColorScheme>({
    ...DEFAULT_TERMINAL_COLORS,
  });
  const [colorsCustomized, setColorsCustomized] = useState(false);

  // Shortcuts state
  const modLabel = platform === "macos" ? "⌘" : "Ctrl+";
  const [shortcuts, setShortcuts] = useState<Record<string, string>>(() =>
    buildDefaultShortcuts(modLabel)
  );
  const [recordingKey, setRecordingKey] = useState<string | null>(null);

  // AI Service section state
  const [aiProvider, setAiProvider] = useState<string>("deepseek");
  const [aiServiceName, setAiServiceName] = useState<string>("DeepSeek");
  const [aiKey, setAiKey] = useState("");
  const [creatingAi, setCreatingAi] = useState(false);
  const [configuringAi, setConfiguringAi] = useState(true);
  const [manualModelOpen, setManualModelOpen] = useState(false);
  const [editAiDetailsOpen, setEditAiDetailsOpen] = useState(false);
  const [aiFeedback, setAiFeedback] = useState<string | null>(null);

  // Diagnostics & Audit sub-sheets
  const [showDiagPreview, setShowDiagPreview] = useState(false);
  const [showAuditSheet, setShowAuditSheet] = useState(false);
  const [confirmClearLogs, setConfirmClearLogs] = useState(false);
  const [auditKeyword, setAuditKeyword] = useState("");
  const [auditDecision, setAuditDecision] = useState("all");
  const [auditFilterDate, setAuditFilterDate] = useState(false);
  const [diagNotice, setDiagNotice] = useState<string | null>(null);

  // Software Update state
  const [updateChecking, setUpdateChecking] = useState(false);
  const [checkedAtText, setCheckedAtText] = useState<string>(
    RELEASE_HISTORY_META.defaultCheckedAt
  );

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
      colorsCustomized
    );
  }, [draft, settings, scrollbackText, colorsCustomized]);

  const scrollbackNum = Number(scrollbackText);
  const validationIssue =
    !Number.isInteger(scrollbackNum) ||
    scrollbackNum < 0 ||
    scrollbackNum > 20000
      ? t("请输入 0 到 20,000 之间的整数。")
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
      id: "ai",
      navTitle: "AI",
      headerTitle: "AI",
      icon: <Sparkles size={12} />,
    },
    {
      id: "diagnostics",
      navTitle: t("诊断"),
      headerTitle: t("诊断"),
      icon: <FileSearch size={12} />,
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
    section !== "updates" && section !== "ai" && section !== "diagnostics";

  const handleSaveSettings = async () => {
    if (validationIssue) return;
    const next: WorkbenchSettings = {
      ...draft,
      terminalScrollback: scrollbackNum,
    };
    onChange(next);
    await onSave(next, aiKey || undefined);
  };

  const handleResetDefaults = () => {
    const def: WorkbenchSettings = {
      ...draft,
      theme: "dark",
      language: "zh-Hans",
      terminalFontSize: 13,
      terminalFontFamily: "system",
      terminalScrollback: 10000,
      defaultShell: "",
    };
    setDraft(def);
    setScrollbackText("10000");
    setColorsCustomized(false);
  };

  return (
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{
          width: 820,
          height: 485,
          display: "flex",
          flexDirection: "row",
          overflow: "hidden",
        }}
        onClick={(e) => e.stopPropagation()}
      >
        {/* Left 170px Navigation Sidebar (TerminalSettingsView.swift:134-169) */}
        <aside
          style={{
            width: 170,
            flexShrink: 0,
            background: "var(--fs-listing)",
            borderRight: "1px solid var(--fs-track)",
            padding: "15px 8px 10px",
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
              />
            )}

            {section === "shortcuts" && (
              <ShortcutsSettingsSection
                shortcuts={shortcuts}
                setShortcuts={setShortcuts}
                recordingKey={recordingKey}
                setRecordingKey={setRecordingKey}
              />
            )}

            {section === "ai" && (
              <AiSettingsSection
                draft={draft}
                setDraft={setDraft}
                onChange={onChange}
                onSave={onSave}
                aiProvider={aiProvider}
                setAiProvider={setAiProvider}
                aiServiceName={aiServiceName}
                setAiServiceName={setAiServiceName}
                aiKey={aiKey}
                setAiKey={setAiKey}
                creatingAi={creatingAi}
                setCreatingAi={setCreatingAi}
                configuringAi={configuringAi}
                setConfiguringAi={setConfiguringAi}
                manualModelOpen={manualModelOpen}
                setManualModelOpen={setManualModelOpen}
                editAiDetailsOpen={editAiDetailsOpen}
                setEditAiDetailsOpen={setEditAiDetailsOpen}
                aiFeedback={aiFeedback}
                setAiFeedback={setAiFeedback}
              />
            )}

            {section === "diagnostics" && (
              <DiagnosticsSettingsSection
                draft={draft}
                setDraft={setDraft}
                onChange={onChange}
                onSave={onSave}
                diagNotice={diagNotice}
                onOpenDiagPreview={() => setShowDiagPreview(true)}
                onOpenClearLogsConfirm={() => setConfirmClearLogs(true)}
                onOpenAuditSheet={() => setShowAuditSheet(true)}
              />
            )}

            {section === "configuration" && (
              <ConfigurationSettingsSection
                settings={settings}
                setDraft={setDraft}
                setScrollbackText={setScrollbackText}
                onSaveSettings={handleSaveSettings}
              />
            )}

            {section === "updates" && (
              <SoftwareUpdateSettingsSection
                draft={draft}
                setDraft={setDraft}
                onChange={onChange}
                onSave={onSave}
                updateChecking={updateChecking}
                setUpdateChecking={setUpdateChecking}
                checkedAtText={checkedAtText}
                setCheckedAtText={setCheckedAtText}
              />
            )}
          </div>

          {/* 46px Bottom Footer (TerminalSettingsView.swift:455-479) */}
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

      <DiagnosticsSubSheets
        diagnosticsEnabled={Boolean(draft.diagnosticsEnabled)}
        showDiagPreview={showDiagPreview}
        setShowDiagPreview={setShowDiagPreview}
        showAuditSheet={showAuditSheet}
        setShowAuditSheet={setShowAuditSheet}
        confirmClearLogs={confirmClearLogs}
        setConfirmClearLogs={setConfirmClearLogs}
        auditKeyword={auditKeyword}
        setAuditKeyword={setAuditKeyword}
        auditDecision={auditDecision}
        setAuditDecision={setAuditDecision}
        auditFilterDate={auditFilterDate}
        setAuditFilterDate={setAuditFilterDate}
        setDiagNotice={setDiagNotice}
      />
    </div>
  );
};
