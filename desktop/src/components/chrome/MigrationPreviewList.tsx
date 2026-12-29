import React from "react";
import { KeyRound } from "lucide-react";
import { useI18n } from "../../i18n";
import type { ConnectionProfile } from "../../types";
import {
  type DropdownChoice,
  WorkbenchCheckbox,
  WorkbenchDropdown,
  WorkbenchSwitch,
} from "../common/WorkbenchControls";
import { formatProfileAddress } from "./paletteSearchBuilder";
import { defaultIconForProfile, ServerIconBadge } from "./WorkbenchIconsAndEditor";

export const MigrationPreviewList: React.FC<{
  profiles: ConnectionProfile[];
  detectedSources: string[];
  selectedIds: Record<string, boolean>;
  onToggleId: (id: string, next: boolean) => void;
  onToggleAll: (next: boolean) => void;
  destGroupId: string;
  groupChoices: DropdownChoice<string>[];
  onChangeDestGroupId: (gid: string) => void;
  hasEncryptedPasswords?: boolean;
  savePasswords?: boolean;
  onChangeSavePasswords?: (next: boolean) => void;
}> = ({
  profiles,
  detectedSources,
  selectedIds,
  onToggleId,
  onToggleAll,
  destGroupId,
  groupChoices,
  onChangeDestGroupId,
  hasEncryptedPasswords = false,
  savePasswords = true,
  onChangeSavePasswords,
}) => {
  const { t } = useI18n();
  const selectedCount = profiles.filter((p) => selectedIds[p.id]).length;
  const allChecked = profiles.length > 0 && selectedCount === profiles.length;

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
      <div
        style={{
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
          fontSize: 11,
          color: "var(--fs-muted)",
        }}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          <WorkbenchCheckbox
            checked={allChecked}
            onChange={onToggleAll}
            label={t("全选")}
          />
          {detectedSources.length > 0 && (
            <span className="fs-badge fs-badge-selected">
              {detectedSources.join(" · ").toUpperCase()}
            </span>
          )}
        </div>
        {hasEncryptedPasswords && (
          <span className="fs-badge fs-badge-good">
            <KeyRound size={11} />
            <span>{t("文件包含已加密密码")}</span>
          </span>
        )}
      </div>

      <div
        style={{
          minHeight: 155,
          maxHeight: 230,
          overflowY: "auto",
          padding: 7,
          borderRadius: 6,
          background: "var(--fs-listing)",
          display: "flex",
          flexDirection: "column",
          gap: 5,
        }}
      >
        {profiles.map((p) => {
          const rowHasPw =
            p.options?.ncxHasPassword === "true" ||
            p.options?.migHasPassword === "true";
          return (
            <div
              key={p.id}
              style={{
                display: "flex",
                alignItems: "center",
                gap: 8,
                padding: "6px 8px",
                borderRadius: 5,
                background: "var(--fs-surface)",
              }}
            >
              <WorkbenchCheckbox
                checked={Boolean(selectedIds[p.id])}
                onChange={(next) => onToggleId(p.id, next)}
              />
              <ServerIconBadge
                preset={p.icon || defaultIconForProfile(p.kind)}
              />
              <div style={{ flex: 1, minWidth: 0 }}>
                <div
                  style={{
                    display: "flex",
                    alignItems: "center",
                    justifyContent: "space-between",
                    gap: 8,
                  }}
                >
                  <span
                    style={{
                      fontSize: 12,
                      fontWeight: 600,
                      overflow: "hidden",
                      textOverflow: "ellipsis",
                      whiteSpace: "nowrap",
                    }}
                  >
                    {p.name}
                  </span>
                  <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
                    {rowHasPw && (
                      <span className="fs-badge fs-badge-selected">
                        <KeyRound size={10} />
                      </span>
                    )}
                    <span style={{ fontSize: 10.5, color: "var(--fs-muted)" }}>
                      {(p.engine || p.kind).toUpperCase()}
                    </span>
                  </div>
                </div>
                <div
                  className="fs-mono"
                  style={{
                    fontSize: 10.5,
                    color: "var(--fs-muted)",
                    overflow: "hidden",
                    textOverflow: "ellipsis",
                    whiteSpace: "nowrap",
                  }}
                >
                  {formatProfileAddress(p)}
                </div>
              </div>
            </div>
          );
        })}
      </div>

      <div
        style={{
          display: "flex",
          alignItems: "center",
          gap: 8,
          fontSize: 11.5,
          color: "var(--fs-muted)",
        }}
      >
        <span>{t("mig.destGroupLabel")}</span>
        <WorkbenchDropdown
          value={destGroupId}
          choices={groupChoices}
          onChange={onChangeDestGroupId}
          style={{ width: 220 }}
          ariaLabel={t("mig.destGroupLabel")}
        />
        <div style={{ flex: 1 }} />
        <span>
          {selectedCount} / {profiles.length}
        </span>
      </div>

      {hasEncryptedPasswords && onChangeSavePasswords && (
        <div
          style={{
            padding: "6px 10px",
            borderRadius: 5,
            background: "var(--fs-listing)",
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <WorkbenchSwitch
            checked={savePasswords}
            onChange={onChangeSavePasswords}
            label={t("解密并保存密码到系统凭据库")}
          />
          <span className="fs-badge fs-badge-good">AES-256-GCM</span>
        </div>
      )}
    </div>
  );
};
