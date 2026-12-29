import React from "react";
import { ArrowRightLeft, X } from "lucide-react";
import { useI18n } from "../../i18n";
import type {
  ApiEnvironmentModel,
  ConnectionGroup,
  ConnectionProfile,
  EnvTierKind,
  WorkspaceTab,
} from "../../types";
import {
  ENV_TIER_META,
  inferApiEnvTier,
  normalizeEnvTier,
  resolveProfileEnvTier,
  resolveProfileLinkedApiEnvId,
} from "./envContextHelpers";

export interface ProjectEnvReplacementPair {
  tabId: string;
  pane: string;
  fromProfile: ConnectionProfile;
  toProfile: ConnectionProfile;
  projectName: string;
  roleKey: string;
}

export interface ApiTabEnvReplacement {
  tabId: string;
  pane: string;
  fromEnvironmentId: string | null;
  toEnvironmentId: string;
  projectName: string;
}

export interface ProjectEnvSwitchProposal {
  targetEnv: Exclude<EnvTierKind, "">;
  projectName: string;
  pairs: ProjectEnvReplacementPair[];
  apiTabReplacements?: ApiTabEnvReplacement[];
}

function findGroupRootProject(
  groupId: string | null | undefined,
  byId: Map<string, ConnectionGroup>
): ConnectionGroup | null {
  if (!groupId) return null;
  let cur = byId.get(groupId);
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

function findProjectRootGroup(
  profile: ConnectionProfile,
  byId: Map<string, ConnectionGroup>
): ConnectionGroup | null {
  return findGroupRootProject(profile.groupId, byId);
}

function inferRoleSignature(p: ConnectionProfile): string {
  const explicit = (p.options?.projectRole || "").trim().toLowerCase();
  if (explicit) return explicit;
  const strippedName = p.name
    .toLowerCase()
    .replace(/\b(prod|production|staging|pre|uat|dev|test|local)\b/g, "")
    .replace(/生产|线上|预发|测试|开发|本地/g, "")
    .replace(/[-_\s()[\]]+/g, "")
    .trim();
  return `${p.kind}:${p.engine || ""}:${strippedName || p.kind}`;
}

export function buildProjectLinkedApiEnvIndex(
  profiles: ConnectionProfile[],
  groups: ConnectionGroup[]
): {
  byProjectId: Map<string, Set<string>>;
  allLinkedIds: Set<string>;
} {
  const groupById = new Map(groups.map((g) => [g.id, g]));
  const byProjectId = new Map<string, Set<string>>();
  const allLinkedIds = new Set<string>();

  const record = (projId: string, envId: string) => {
    allLinkedIds.add(envId);
    let set = byProjectId.get(projId);
    if (!set) {
      set = new Set<string>();
      byProjectId.set(projId, set);
    }
    set.add(envId);
  };

  for (const p of profiles) {
    const lid = resolveProfileLinkedApiEnvId(p, groups);
    if (lid) {
      const root = findProjectRootGroup(p, groupById);
      record(root?.id || "__ungrouped__", lid);
    }
  }
  for (const g of groups) {
    if (g.linkedApiEnvId) {
      const root = findGroupRootProject(g.id, groupById);
      record(root?.id || g.id, g.linkedApiEnvId);
    }
  }
  return { byProjectId, allLinkedIds };
}

/**
 * Determines whether an open API tab's environment should be synced automatically
 * when switching project/global environment tiers — protecting unrelated custom environments.
 */
export function isApiTabEligibleForEnvAutoSwitch(params: {
  currentEnvId: string | null | undefined;
  targetEnvId: string;
  sameProjectLinkedIds: Set<string>;
  allLinkedIds: Set<string>;
  apiEnvironments: ApiEnvironmentModel[];
}): boolean {
  const {
    currentEnvId,
    targetEnvId,
    sameProjectLinkedIds,
    allLinkedIds,
    apiEnvironments,
  } = params;
  if (!targetEnvId) return false;
  const curId = (currentEnvId || "").trim();
  if (curId === targetEnvId) return false;
  if (!curId) return true;
  if (sameProjectLinkedIds.has(curId)) return true;

  // Linked explicitly to a different project/group -> do NOT overwrite!
  if (allLinkedIds.has(curId)) return false;

  if (apiEnvironments.length === 0) return true;
  const curEnv = apiEnvironments.find((e) => e.id === curId);
  if (!curEnv) return true;

  // Custom tierless environment (e.g. "Third-Party Stripe Mock") -> do NOT overwrite!
  return inferApiEnvTier(curEnv) !== "";
}

/**
 * Resolves the preferred API Environment ID for `targetEnv` by prioritizing
 * `resolveProfileLinkedApiEnvId(profile, groups)` from the active project/group context.
 */
export function resolvePreferredLinkedApiEnvForTier(params: {
  targetEnv: Exclude<EnvTierKind, "">;
  focusedTab?: WorkspaceTab;
  tabs: WorkspaceTab[];
  profiles: ConnectionProfile[];
  groups: ConnectionGroup[];
  apiEnvironments: ApiEnvironmentModel[];
  candidateTargetProfiles?: ConnectionProfile[];
}): {
  targetApiEnvId: string | null;
  activeProjectId: string | null;
  activeProjectName: string;
  sameProjectLinkedIds: Set<string>;
  allLinkedIds: Set<string>;
} {
  const {
    targetEnv,
    focusedTab,
    tabs,
    profiles,
    groups,
    apiEnvironments,
    candidateTargetProfiles = [],
  } = params;
  const groupById = new Map(groups.map((g) => [g.id, g]));
  const profileById = new Map(profiles.map((p) => [p.id, p]));
  const { byProjectId, allLinkedIds } = buildProjectLinkedApiEnvIndex(
    profiles,
    groups
  );
  const envExists = (id: string | null | undefined): id is string =>
    Boolean(
      id &&
        (apiEnvironments.length === 0 ||
          apiEnvironments.some((e) => e.id === id))
    );

  // 1. Direct candidate target profiles from Project Matrix switch pairs
  for (const cand of candidateTargetProfiles) {
    const lid = resolveProfileLinkedApiEnvId(cand, groups);
    if (envExists(lid)) {
      const root = findProjectRootGroup(cand, groupById);
      const projId = root?.id || "__ungrouped__";
      return {
        targetApiEnvId: lid,
        activeProjectId: projId,
        activeProjectName: root?.name || "Project",
        sameProjectLinkedIds: byProjectId.get(projId) || new Set([lid]),
        allLinkedIds,
      };
    }
  }

  // 2. Determine active project root from focused tab or open tabs
  let activeProjGroup: ConnectionGroup | null = null;
  const orderedTabs = focusedTab
    ? [focusedTab, ...tabs.filter((t) => t.id !== focusedTab.id)]
    : tabs;

  for (const tb of orderedTabs) {
    if (tb.profileId) {
      const prof = profileById.get(tb.profileId);
      if (prof) {
        // If focused/open profile itself is already in `targetEnv` and has a linked API env
        if (resolveProfileEnvTier(prof, groups) === targetEnv) {
          const directLid = resolveProfileLinkedApiEnvId(prof, groups);
          if (envExists(directLid)) {
            const root = findProjectRootGroup(prof, groupById);
            const projId = root?.id || "__ungrouped__";
            return {
              targetApiEnvId: directLid,
              activeProjectId: projId,
              activeProjectName: root?.name || prof.group || "Project",
              sameProjectLinkedIds:
                byProjectId.get(projId) || new Set([directLid]),
              allLinkedIds,
            };
          }
        }
        const root = findProjectRootGroup(prof, groupById);
        if (root) {
          activeProjGroup = root;
          break;
        }
      }
    } else if (tb.kind === "api" && tb.apiRequest?.environmentId) {
      const curApiEnvId = tb.apiRequest.environmentId;
      for (const [projId, set] of byProjectId.entries()) {
        if (set.has(curApiEnvId) && projId !== "__ungrouped__") {
          activeProjGroup = groupById.get(projId) || null;
          if (activeProjGroup) break;
        }
      }
      if (activeProjGroup) break;
    }
  }

  // 3. Look up targetEnv's `resolveProfileLinkedApiEnvId` inside activeProjGroup (or across groups if single project)
  const searchProfiles = activeProjGroup
    ? profiles.filter(
        (p) => findProjectRootGroup(p, groupById)?.id === activeProjGroup!.id
      )
    : profiles;

  for (const p of searchProfiles) {
    if (resolveProfileEnvTier(p, groups) === targetEnv) {
      const lid = resolveProfileLinkedApiEnvId(p, groups);
      if (envExists(lid)) {
        const root = activeProjGroup || findProjectRootGroup(p, groupById);
        const projId = root?.id || "__ungrouped__";
        return {
          targetApiEnvId: lid,
          activeProjectId: projId,
          activeProjectName: root?.name || "Project",
          sameProjectLinkedIds: byProjectId.get(projId) || new Set([lid]),
          allLinkedIds,
        };
      }
    }
  }

  for (const g of groups) {
    if (normalizeEnvTier(g.envTier) === targetEnv && envExists(g.linkedApiEnvId)) {
      const root = findGroupRootProject(g.id, groupById);
      if (!activeProjGroup || root?.id === activeProjGroup.id) {
        const projId = root?.id || g.id;
        return {
          targetApiEnvId: g.linkedApiEnvId,
          activeProjectId: projId,
          activeProjectName: root?.name || g.name,
          sameProjectLinkedIds:
            byProjectId.get(projId) || new Set([g.linkedApiEnvId]),
          allLinkedIds,
        };
      }
    }
  }

  const projId = activeProjGroup?.id || null;
  return {
    targetApiEnvId: null,
    activeProjectId: projId,
    activeProjectName: activeProjGroup?.name || "Project",
    sameProjectLinkedIds: (projId && byProjectId.get(projId)) || new Set(),
    allLinkedIds,
  };
}

export function computeProjectEnvSwitchProposal(params: {
  targetEnv: EnvTierKind;
  tabs: WorkspaceTab[];
  profiles: ConnectionProfile[];
  groups: ConnectionGroup[];
  apiEnvironments?: ApiEnvironmentModel[];
}): ProjectEnvSwitchProposal | null {
  const { targetEnv, tabs, profiles, groups, apiEnvironments = [] } = params;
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

  // B-02: Resolve linked API Environment via `resolveProfileLinkedApiEnvId` for open API tabs!
  const linkedCtx = resolvePreferredLinkedApiEnvForTier({
    targetEnv,
    tabs,
    profiles,
    groups,
    apiEnvironments,
    candidateTargetProfiles: pairs.map((p) => p.toProfile),
  });

  const apiTabReplacements: ApiTabEnvReplacement[] = [];
  if (linkedCtx.targetApiEnvId) {
    for (const tab of tabs) {
      if (tab.kind !== "api" || !tab.apiRequest) continue;
      if (
        isApiTabEligibleForEnvAutoSwitch({
          currentEnvId: tab.apiRequest.environmentId,
          targetEnvId: linkedCtx.targetApiEnvId,
          sameProjectLinkedIds: linkedCtx.sameProjectLinkedIds,
          allLinkedIds: linkedCtx.allLinkedIds,
          apiEnvironments,
        })
      ) {
        apiTabReplacements.push({
          tabId: tab.id,
          pane: tab.pane,
          fromEnvironmentId: tab.apiRequest.environmentId || null,
          toEnvironmentId: linkedCtx.targetApiEnvId,
          projectName: pairs[0]?.projectName || linkedCtx.activeProjectName,
        });
      }
    }
  }

  if (pairs.length === 0 && apiTabReplacements.length === 0) return null;
  return {
    targetEnv,
    projectName:
      pairs[0]?.projectName ||
      apiTabReplacements[0]?.projectName ||
      linkedCtx.activeProjectName,
    pairs,
    apiTabReplacements,
  };
}

export const ProjectEnvSwitchBanner: React.FC<{
  proposal: ProjectEnvSwitchProposal;
  onConfirmSwitch: (proposal: ProjectEnvSwitchProposal) => void;
  onDismiss: () => void;
}> = ({ proposal, onConfirmSwitch, onDismiss }) => {
  const { t } = useI18n();
  const meta = ENV_TIER_META[proposal.targetEnv];
  const totalCount =
    proposal.pairs.length + (proposal.apiTabReplacements?.length || 0);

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
            totalCount,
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
