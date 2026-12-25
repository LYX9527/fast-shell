import React, { useMemo } from "react";
import { useI18n } from "../../i18n";
import type {
  ApiEnvironmentModel,
  ConnectionProfile,
  EnvTierKind,
} from "../../types";
import { type DropdownChoice, WorkbenchDropdown } from "../WorkbenchChrome";
import { ENV_TIER_META } from "../workbench/envContextHelpers";

export function readStoredApiEnvironments(): ApiEnvironmentModel[] {
  try {
    const raw = localStorage.getItem("fastshell.apiLibrary.v1");
    if (!raw) return [];
    const parsed = JSON.parse(raw) as { environments?: ApiEnvironmentModel[] };
    return Array.isArray(parsed?.environments) ? parsed.environments : [];
  } catch {
    return [];
  }
}

export function buildEnvTierChoices(
  t: (key: string, ...args: Array<string | number>) => string
): DropdownChoice<EnvTierKind>[] {
  return [
    { value: "", label: t("env.none") },
    {
      value: "local",
      label: t("env.local"),
      icon: (
        <span
          style={{
            width: 8,
            height: 8,
            borderRadius: "50%",
            background: ENV_TIER_META.local.dotColor,
          }}
        />
      ),
    },
    {
      value: "dev",
      label: t("env.dev"),
      icon: (
        <span
          style={{
            width: 8,
            height: 8,
            borderRadius: "50%",
            background: ENV_TIER_META.dev.dotColor,
          }}
        />
      ),
    },
    {
      value: "staging",
      label: t("env.staging"),
      icon: (
        <span
          style={{
            width: 8,
            height: 8,
            borderRadius: "50%",
            background: ENV_TIER_META.staging.dotColor,
          }}
        />
      ),
    },
    {
      value: "prod",
      label: t("env.prod"),
      icon: (
        <span
          style={{
            width: 8,
            height: 8,
            borderRadius: "50%",
            background: ENV_TIER_META.prod.dotColor,
          }}
        />
      ),
    },
  ];
}

export const ConnectionEnvTierRow: React.FC<{
  draft: ConnectionProfile;
  setOpt: (key: string, val: string) => void;
  disabled?: boolean;
}> = ({ draft, setOpt, disabled = false }) => {
  const { t } = useI18n();
  const apiEnvs = useMemo(() => readStoredApiEnvironments(), []);
  const tierChoices = useMemo(() => buildEnvTierChoices(t), [t]);
  const apiEnvChoices = useMemo<DropdownChoice<string>[]>(
    () => [
      { value: "", label: t("env.noLinkedApiEnv") },
      ...apiEnvs.map((e) => ({ value: e.id, label: e.name })),
    ],
    [apiEnvs, t]
  );

  const curTier = ((draft.options?.envTier || "") as EnvTierKind);
  const curApiEnv = draft.options?.linkedApiEnvId || "";
  const curTags = draft.options?.tags || "";
  const curProjectRole = draft.options?.projectRole || "";

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        gap: 7,
        padding: "7px 9px",
        borderRadius: 6,
        background: "var(--fs-listing)",
        border: "1px solid var(--fs-track)",
        fontSize: 11.5,
      }}
    >
      <div style={{ display: "flex", alignItems: "center", gap: 8, flexWrap: "wrap" }}>
        <span style={{ color: "var(--fs-muted)", fontWeight: 500 }}>
          {t("env.label")}
        </span>
        <WorkbenchDropdown
          compact
          width={156}
          disabled={disabled}
          value={curTier}
          choices={tierChoices}
          onChange={(next) => setOpt("envTier", next)}
        />
        {apiEnvs.length > 0 && (
          <>
            <span
              style={{
                color: "var(--fs-muted)",
                fontWeight: 500,
                marginLeft: 4,
              }}
            >
              {t("env.linkedApiEnv")}
            </span>
            <WorkbenchDropdown
              compact
              style={{ flex: 1, minWidth: 110 }}
              disabled={disabled}
              value={curApiEnv}
              choices={apiEnvChoices}
              onChange={(next) => setOpt("linkedApiEnvId", next)}
            />
          </>
        )}
      </div>

      <div style={{ display: "grid", gridTemplateColumns: "1fr 1fr", gap: 8 }}>
        <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
          <span style={{ color: "var(--fs-muted)", whiteSpace: "nowrap" }}>
            #Tag
          </span>
          <input
            className="fs-input"
            style={{ height: 24, fontSize: 11 }}
            disabled={disabled}
            value={curTags}
            placeholder={t("sb.tagsPlaceholder")}
            onChange={(e) => setOpt("tags", e.target.value)}
          />
        </div>
        <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
          <span
            style={{ color: "var(--fs-muted)", whiteSpace: "nowrap" }}
            title={t("env.projectRoleLabel")}
          >
            Role
          </span>
          <input
            className="fs-input"
            style={{ height: 24, fontSize: 11 }}
            disabled={disabled}
            value={curProjectRole}
            placeholder="order-db / cache-redis"
            onChange={(e) => setOpt("projectRole", e.target.value)}
          />
        </div>
      </div>
    </div>
  );
};
