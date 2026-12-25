import React from "react";
import { ArrowRightLeft, X } from "lucide-react";
import { useI18n } from "../../i18n";
import type {
  ConnectionGroup,
  ConnectionProfile,
  EnvTierKind,
  WorkspaceTab,
} from "../../types";
import { ENV_TIER_META, resolveProfileEnvTier } from "./envContextHelpers";

export interface ProjectEnvReplacementPair {
  tabId: string;
  pane: string;
  fromProfile: ConnectionProfile;
  toProfile: ConnectionProfile;
  projectName: string;
  roleKey: string;
}

export interface ProjectEnvSwitchProposal {
  targetEnv: Exclude<EnvTierKind, "">;
  projectName: string;
  pairs: ProjectEnvReplacementPair[];
}

function findProjectRootGroup(
  profile: ConnectionProfile,
  byId: Map<string, ConnectionGroup>
): ConnectionGroup | null {
  if (!profile.groupId) return null;
  let cur = byId.get(profile.groupId);
  let topGroup: ConnectionGroup | null = null;
  const seen = new Set<string>();
  while (cur && !seen.has(cur.id)) {
    seen.add(cur.id);
    if (cur.isProjectGroup) return cur;
    topGroup = cur;
    cur = cur.parentId ? byId.get(cur.parentId) : undefined;
  }
  return topGroup;
}

function inferRoleSignature(p: ConnectionProfile): string {
  const explicit = (p.options?.projectRole || "").trim().toLowerCase();
  if (explicit) return explicit;
  // Fallback smart role key by connection kind + engine + normalized service token
  const strippedName = p.name
    .toLowerCase()
    .replace(/\b(prod|production|staging|pre|uat|dev|test|local)\b/g, "")
    .replace(/生产|线上|预发|测试|开发|本地/g, "")
    .replace(/[-_\s()[\]]+/g, "")
    .trim();
  return `${p.kind}:${p.engine || ""}:${strippedName || p.kind}`;
}

export function computeProjectEnvSwitchProposal(params: {
  targetEnv: EnvTierKind;
  tabs: WorkspaceTab[];
  profiles: ConnectionProfile[];
  groups: ConnectionGroup[];
}): ProjectEnvSwitchProposal | null {
  const { targetEnv, tabs, profiles, groups } = params;
  if (!targetEnv) return null;

  const groupById = new Map(groups.map((g) => [g.id, g]));
  const profileById = new Map(profiles.map((p) => [p.id, p]));

  const pairs: ProjectEnvReplacementPair[] = [];

  for (const tab of tabs) {
    if (!tab.profileId) continue;
    const curProf = profileById.get(tab.profileId);
    if (!curProf) continue;
    const curTier = resolveProfileEnvTier(curProf, groups);
    if (curTier === targetEnv) continue;

    const projGroup = findProjectRootGroup(curProf, groupById);
    const hasExplicitRole = Boolean(curProf.options?.projectRole?.trim());
    if (!projGroup?.isProjectGroup && !hasExplicitRole) continue;

    const roleSig = inferRoleSignature(curProf);
    const candidate = profiles.find((cand) => {
      if (cand.id === curProf.id) return false;
      if (cand.kind !== curProf.kind) return false;
      if (resolveProfileEnvTier(cand, groups) !== targetEnv) return false;
      const candProj = findProjectRootGroup(cand, groupById);
      if (projGroup && candProj && projGroup.id !== candProj.id) return false;
      return inferRoleSignature(cand) === roleSig;
    });

    if (candidate) {
      pairs.push({
        tabId: tab.id,
        pane: tab.pane,
        fromProfile: curProf,
        toProfile: candidate,
        projectName: projGroup?.name || "Project",
        roleKey: roleSig,
      });
    }
  }

  if (pairs.length === 0) return null;
  return {
    targetEnv,
    projectName: pairs[0].projectName,
    pairs,
  };
}

export const ProjectEnvSwitchBanner: React.FC<{
  proposal: ProjectEnvSwitchProposal;
  onConfirmSwitch: (proposal: ProjectEnvSwitchProposal) => void;
  onDismiss: () => void;
}> = ({ proposal, onConfirmSwitch, onDismiss }) => {
  const { t } = useI18n();
  const meta = ENV_TIER_META[proposal.targetEnv];

  return (
    <div
      style={{
        display: "flex",
        alignItems: "center",
        justifyContent: "space-between",
        gap: 10,
        padding: "5px 12px",
        background: meta.bgColor,
        borderBottom: `1px solid ${meta.borderColor}`,
        fontSize: 11.5,
        color: "var(--fs-ink)",
        flexShrink: 0,
      }}
    >
      <div style={{ display: "flex", alignItems: "center", gap: 8, minWidth: 0 }}>
        <ArrowRightLeft size={13} color={meta.color} style={{ flexShrink: 0 }} />
        <span className={`fs-env-badge ${meta.badgeClass}`}>
          {meta.badgeLabel}
        </span>
        <span
          style={{
            overflow: "hidden",
            textOverflow: "ellipsis",
            whiteSpace: "nowrap",
          }}
        >
          {t(
            "env.matrixSwitchBanner",
            proposal.pairs.length,
            proposal.projectName,
            meta.badgeLabel
          )}
        </span>
      </div>

      <div style={{ display: "flex", alignItems: "center", gap: 6, flexShrink: 0 }}>
        <button
          type="button"
          className={`fs-btn compact ${
            proposal.targetEnv === "prod" ? "fs-btn-danger" : "fs-btn-primary"
          }`}
          onClick={() => onConfirmSwitch(proposal)}
        >
          {t("env.matrixSwitchNow")}
        </button>
        <button type="button" className="fs-btn compact" onClick={onDismiss}>
          {t("env.matrixKeepCurrent")}
        </button>
        <button
          type="button"
          className="fs-btn-icon sm"
          title={t("common.close")}
          onClick={onDismiss}
        >
          <X size={12} />
        </button>
      </div>
    </div>
  );
};
