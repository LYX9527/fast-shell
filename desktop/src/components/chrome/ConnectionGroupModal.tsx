import React, { useMemo, useState } from "react";
import { useI18n } from "../../i18n";
import type { ConnectionGroup, EnvTierKind, GroupIconKind } from "../../types";
import {
  buildEnvTierChoices,
  readStoredApiEnvironments,
} from "../connection/ConnectionEnvTierRow";
import {
  type DropdownChoice,
  WorkbenchDropdown,
  WorkbenchSwitch,
} from "./WorkbenchControls";
import { buildGroupChoices, GroupIconGlyph } from "./WorkbenchIconsAndEditor";

/* ============================================================================
   1:1 CONNECTION GROUP EDITOR (WorkbenchConnectionEditors.swift:19-83)
   width: 340px, padding: 16px, background: PanelPalette.popup
   ============================================================================ */

export const ConnectionGroupModal: React.FC<{
  mode: "create" | "subgroup" | "edit";
  initialGroup?: ConnectionGroup | null;
  initialParentId?: string | null;
  groups: ConnectionGroup[];
  onClose: () => void;
  onSave: (group: ConnectionGroup) => Promise<void>;
}> = ({
  mode,
  initialGroup,
  initialParentId,
  groups,
  onClose,
  onSave,
}) => {
  const { t } = useI18n();
  const [name, setName] = useState(initialGroup?.name ?? "");
  const [parentId, setParentId] = useState<string>(
    initialGroup?.parentId ?? initialParentId ?? ""
  );
  const [icon, setIcon] = useState<GroupIconKind>(
    initialGroup?.icon ?? "folder"
  );
  const [envTier, setEnvTier] = useState<EnvTierKind>(
    initialGroup?.envTier ?? ""
  );
  const [linkedApiEnvId, setLinkedApiEnvId] = useState<string>(
    initialGroup?.linkedApiEnvId ?? ""
  );
  const [isProjectGroup, setIsProjectGroup] = useState<boolean>(
    Boolean(initialGroup?.isProjectGroup)
  );
  const [saving, setSaving] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  const envTierChoices = useMemo(() => buildEnvTierChoices(t), [t]);
  const apiEnvChoices = useMemo<DropdownChoice<string>[]>(
    () => [
      { value: "", label: t("env.noLinkedApiEnv") },
      ...readStoredApiEnvironments().map((e) => ({
        value: e.id,
        label: e.name,
      })),
    ],
    [t]
  );

  const parentChoices = useMemo<DropdownChoice<string>[]>(
    () => [
      { value: "", label: t("wb.collapseTop") },
      ...buildGroupChoices(groups, initialGroup?.id).map((c) => ({
        value: c.id,
        label: c.label,
      })),
    ],
    [groups, initialGroup?.id, t]
  );

  const iconChoices = useMemo<DropdownChoice<GroupIconKind>[]>(
    () => [
      {
        value: "folder",
        label: t("文件夹"),
        icon: <GroupIconGlyph icon="folder" size={13} />,
      },
      {
        value: "filled",
        label: t("实心文件夹"),
        icon: <GroupIconGlyph icon="filled" size={13} />,
      },
      {
        value: "work",
        label: t("工作"),
        icon: <GroupIconGlyph icon="work" size={13} />,
      },
      {
        value: "network",
        label: t("网络"),
        icon: <GroupIconGlyph icon="network" size={13} />,
      },
      {
        value: "archive",
        label: t("归档"),
        icon: <GroupIconGlyph icon="archive" size={13} />,
      },
      {
        value: "favorite",
        label: t("收藏"),
        icon: <GroupIconGlyph icon="favorite" size={13} />,
      },
    ],
    [t]
  );

  const handleSubmit = async () => {
    const trimmed = name.trim();
    if (!trimmed || saving) return;
    if (trimmed === t("wb.ungrouped")) {
      setErr(t("请使用其他分组名称。"));
      return;
    }
    setSaving(true);
    setErr(null);
    try {
      await onSave({
        id: initialGroup?.id ?? `grp-${Date.now()}`,
        name: trimmed,
        parentId: parentId || null,
        icon,
        envTier,
        linkedApiEnvId: linkedApiEnvId || null,
        isProjectGroup,
      });
      onClose();
    } catch (e) {
      setErr(String(e));
    } finally {
      setSaving(false);
    }
  };

  return (
    <div className="fs-modal-backdrop">
      <div
        className="fs-modal"
        style={{
          width: 340,
          padding: 16,
          background: "var(--fs-popup)",
          gap: 12,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ fontSize: 15, fontWeight: 600 }}>
          {mode === "edit"
            ? t("wb.editGroup")
            : mode === "subgroup"
            ? t("wb.newSubGroup")
            : t("wb.newGroup")}
        </div>

        <div
          style={{
            display: "grid",
            gridTemplateColumns: "56px 1fr",
            alignItems: "center",
            gap: "9px 12px",
            fontSize: 12,
          }}
        >
          <span>{t("名称")}</span>
          <input
            autoFocus
            className="fs-input"
            disabled={saving}
            placeholder={t("例如：生产环境")}
            value={name}
            onChange={(e) => setName(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter") void handleSubmit();
              else if (e.key === "Escape") onClose();
            }}
          />

          <span>{t("父分组")}</span>
          <WorkbenchDropdown
            value={parentId}
            choices={parentChoices}
            disabled={saving}
            onChange={setParentId}
            ariaLabel={t("父分组")}
          />

          <span>{t("图标")}</span>
          <WorkbenchDropdown
            value={icon}
            choices={iconChoices}
            disabled={saving}
            leading={<GroupIconGlyph icon={icon} size={13} />}
            onChange={setIcon}
            ariaLabel={t("图标")}
          />

          <span>{t("env.label")}</span>
          <WorkbenchDropdown
            value={envTier}
            choices={envTierChoices}
            disabled={saving}
            onChange={setEnvTier}
            ariaLabel={t("env.label")}
          />

          {apiEnvChoices.length > 1 && (
            <>
              <span>{t("env.linkedApiEnv")}</span>
              <WorkbenchDropdown
                value={linkedApiEnvId}
                choices={apiEnvChoices}
                disabled={saving}
                onChange={setLinkedApiEnvId}
                ariaLabel={t("env.linkedApiEnv")}
              />
            </>
          )}
        </div>

        <div
          style={{
            padding: "7px 9px",
            borderRadius: 6,
            background: "var(--fs-listing)",
            border: "1px solid var(--fs-track)",
            fontSize: 11.5,
          }}
        >
          <WorkbenchSwitch
            checked={isProjectGroup}
            disabled={saving}
            onChange={setIsProjectGroup}
            label={t("env.projectGroupToggle")}
          />
        </div>

        {err && (
          <div style={{ color: "var(--fs-error)", fontSize: 11 }}>{err}</div>
        )}

        <div
          style={{
            display: "flex",
            justifyContent: "flex-end",
            gap: 8,
            paddingTop: 2,
          }}
        >
          <button
            type="button"
            className="fs-btn"
            disabled={saving}
            onClick={onClose}
          >
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            disabled={saving || !name.trim()}
            onClick={() => void handleSubmit()}
          >
            {mode === "edit" ? t("保存分组") : t("wb.newGroup")}
          </button>
        </div>
      </div>
    </div>
  );
};
