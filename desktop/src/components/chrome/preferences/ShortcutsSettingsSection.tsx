import React, { useMemo } from "react";
import { AlertTriangle, Minus, MoreHorizontal, RotateCcw } from "lucide-react";
import { useI18n } from "../../../i18n";
import { WorkbenchMenuButton } from "../WorkbenchControls";
import {
  buildDefaultShortcuts,
  findShortcutConflicts,
  SHORTCUT_ACTION_SPECS,
} from "./preferencesData";

export const ShortcutsSettingsSection: React.FC<{
  shortcuts: Record<string, string>;
  onUpdateShortcuts: (next: Record<string, string>) => void;
  recordingKey: string | null;
  setRecordingKey: React.Dispatch<React.SetStateAction<string | null>>;
}> = ({ shortcuts, onUpdateShortcuts, recordingKey, setRecordingKey }) => {
  const { t, platform } = useI18n();
  const modLabel = platform === "macos" ? "⌘" : "Ctrl+";
  const conflicts = useMemo(
    () => findShortcutConflicts(shortcuts),
    [shortcuts]
  );
  const hasAnyConflict = Object.keys(conflicts).length > 0;

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 5 }}>
      <div
        style={{
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
          paddingBottom: 4,
        }}
      >
        <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t(
            platform === "macos"
              ? "点击快捷键按钮后按下组合键（如 ⌘⇧K、⌘T、⌘\\）。"
              : "点击快捷键按钮后按下组合键（如 Ctrl+Shift+K、Ctrl+T、Ctrl+\\）。"
          )}
        </span>
        <button
          type="button"
          className="fs-btn compact"
          onClick={() => {
            setRecordingKey(null);
            onUpdateShortcuts(buildDefaultShortcuts(modLabel));
          }}
        >
          <RotateCcw size={11} />
          <span>{t("恢复默认快捷键")}</span>
        </button>
      </div>

      {hasAnyConflict && (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 6,
            padding: "6px 9px",
            borderRadius: 5,
            background: "var(--fs-listing)",
            border: "1px solid rgba(242, 203, 142, 0.45)",
            color: "var(--fs-warning)",
            fontSize: 11,
          }}
        >
          <AlertTriangle size={12} />
          <span>{t("检测到快捷键冲突，请为高亮项设置不同的组合键。")}</span>
        </div>
      )}

      {SHORTCUT_ACTION_SPECS.map((spec, idx, arr) => {
        const defShortcut = `${modLabel}${spec.defaultSuffix}`;
        const isRec = recordingKey === spec.id;
        const rowConflicts = conflicts[spec.id];
        return (
          <React.Fragment key={spec.id}>
            <div
              style={{
                display: "flex",
                alignItems: "center",
                justifyContent: "space-between",
                minHeight: 30,
                gap: 8,
              }}
            >
              <div style={{ display: "flex", alignItems: "center", gap: 7 }}>
                <span style={{ fontWeight: 500 }}>{t(spec.titleKey)}</span>
                {rowConflicts && (
                  <span
                    className="fs-badge"
                    style={{
                      background: "rgba(242, 203, 142, 0.16)",
                      color: "var(--fs-warning)",
                    }}
                  >
                    {t("冲突")}
                  </span>
                )}
              </div>
              <div
                style={{
                  width: 210,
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
                    borderColor: isRec
                      ? "var(--fs-accent)"
                      : rowConflicts
                      ? "var(--fs-warning)"
                      : undefined,
                    background: isRec
                      ? "var(--fs-selected)"
                      : "var(--fs-listing)",
                  }}
                  onClick={() => setRecordingKey(isRec ? null : spec.id)}
                  onKeyDown={(e) => {
                    if (!isRec) return;
                    e.preventDefault();
                    e.stopPropagation();
                    if (e.key === "Escape") {
                      setRecordingKey(null);
                      return;
                    }
                    if (["Control", "Shift", "Alt", "Meta"].includes(e.key)) {
                      return;
                    }
                    if (!e.metaKey && !e.ctrlKey && !e.altKey) {
                      return;
                    }
                    const parts: string[] = [];
                    if (e.metaKey || e.ctrlKey) {
                      parts.push(platform === "macos" ? "⌘" : "Ctrl");
                    }
                    if (e.shiftKey) parts.push("Shift");
                    if (e.altKey) parts.push("Alt");
                    const keyLabel =
                      e.key.length === 1 ? e.key.toUpperCase() : e.key;
                    const combo =
                      platform === "macos" && parts[0] === "⌘"
                        ? `⌘${parts
                            .slice(1)
                            .concat(keyLabel)
                            .join("+")}`
                        : parts.concat(keyLabel).join("+");
                    onUpdateShortcuts({
                      ...shortcuts,
                      [spec.id]: combo,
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
                        onUpdateShortcuts({
                          ...shortcuts,
                          [spec.id]: defShortcut,
                        }),
                    },
                    {
                      label: t("停用快捷键"),
                      icon: <Minus size={11} />,
                      onClick: () =>
                        onUpdateShortcuts({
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
    </div>
  );
};
