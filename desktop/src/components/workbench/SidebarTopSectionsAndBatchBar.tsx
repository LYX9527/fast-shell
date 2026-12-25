import React, { useCallback, useEffect, useState } from "react";
import {
  ChevronDown,
  ChevronRight,
  Clock,
  FolderInput,
  Star,
  Trash2,
  X,
} from "lucide-react";
import { Backend, isTauriRuntime } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionGroup,
  ConnectionProfile,
  EnvTierKind,
  TcpLatencyProbeItem,
} from "../../types";
import { WorkbenchMenuButton } from "../common/WorkbenchControls";
import { buildGroupChoices } from "../chrome/WorkbenchIconsAndEditor";
import { ENV_TIER_META } from "./envContextHelpers";

export function parseProfileTags(profile: ConnectionProfile): string[] {
  const raw = profile.options?.tags || "";
  if (!raw.trim()) return [];
  return raw
    .split(/[,;\s]+/)
    .map((x) => x.replace(/^#+/, "").trim())
    .filter(Boolean)
    .slice(0, 6);
}

export function isProfilePinned(profile: ConnectionProfile): boolean {
  return (
    profile.options?.pinned === "1" || profile.options?.pinned === "true"
  );
}

export function useSidebarTcpLatencyProbe(
  profiles: ConnectionProfile[],
  enabled: boolean
) {
  const [latencyById, setLatencyById] = useState<
    Record<string, TcpLatencyProbeItem>
  >({});
  const [probing, setProbing] = useState(false);

  const runProbe = useCallback(async () => {
    if (!isTauriRuntime() || profiles.length === 0) return;
    if (typeof document !== "undefined" && document.hidden) return;
    const candidates = profiles
      .filter((p) => Boolean(p.host && p.host.trim()))
      .slice(0, 40)
      .map((p) => p.id);
    if (candidates.length === 0) return;
    setProbing(true);
    try {
      const rows = await Backend.probeTcpLatency({ profileIds: candidates });
      const next: Record<string, TcpLatencyProbeItem> = {};
      for (const r of rows) next[r.profileId] = r;
      setLatencyById((prev) => ({ ...prev, ...next }));
    } catch {
      // ignore if command is offline
    } finally {
      setProbing(false);
    }
  }, [profiles]);

  useEffect(() => {
    if (!enabled) return;
    void runProbe();
    const timer = setInterval(() => {
      if (document.hasFocus() && !document.hidden) {
        void runProbe();
      }
    }, 25_000);
    return () => clearInterval(timer);
  }, [enabled, runProbe]);

  return { latencyById, probing, runProbe };
}

export const SidebarLatencyBadge: React.FC<{
  probe?: TcpLatencyProbeItem;
}> = ({ probe }) => {
  if (!probe) return null;
  if (!probe.reachable || probe.latencyMs == null) {
    return (
      <span
        className="fs-mono"
        title={probe.error || "Timeout"}
        style={{ fontSize: 9.5, color: "var(--fs-error)", flexShrink: 0 }}
      >
        ● --
      </span>
    );
  }
  const ms = Math.round(probe.latencyMs);
  const color =
    ms < 65
      ? "var(--fs-good)"
      : ms < 180
      ? "var(--fs-warning)"
      : "var(--fs-error)";
  return (
    <span
      className="fs-mono"
      style={{ fontSize: 9.5, color, flexShrink: 0 }}
      title={`TCP RTT: ${ms} ms`}
    >
      ● {ms}ms
    </span>
  );
};

export const SidebarPinnedAndRecentsSections: React.FC<{
  pinnedProfiles: ConnectionProfile[];
  recentProfiles: ConnectionProfile[];
  renderRow: (prof: ConnectionProfile, depth: number) => React.ReactNode;
}> = ({ pinnedProfiles, recentProfiles, renderRow }) => {
  const { t } = useI18n();
  const [pinnedOpen, setPinnedOpen] = useState(true);
  const [recentsOpen, setRecentsOpen] = useState(false);

  return (
    <>
      {pinnedProfiles.length > 0 && (
        <>
          <div
            className="fs-tree-group"
            onClick={() => setPinnedOpen((v) => !v)}
          >
            {pinnedOpen ? <ChevronDown size={11} /> : <ChevronRight size={11} />}
            <Star
              size={11}
              color="var(--fs-copper, #F39C75)"
              fill="var(--fs-copper, #F39C75)"
            />
            <span style={{ flex: 1, color: "var(--fs-ink)" }}>
              {t("sb.pinnedSection")}
            </span>
            <span className="fs-tree-count">{pinnedProfiles.length}</span>
          </div>
          {pinnedOpen && pinnedProfiles.map((p) => renderRow(p, 1))}
        </>
      )}

      {recentProfiles.length > 0 && (
        <>
          <div
            className="fs-tree-group"
            onClick={() => setRecentsOpen((v) => !v)}
          >
            {recentsOpen ? (
              <ChevronDown size={11} />
            ) : (
              <ChevronRight size={11} />
            )}
            <Clock size={11} color="var(--fs-accent)" />
            <span style={{ flex: 1, color: "var(--fs-ink)" }}>
              {t("sb.recentsSection")}
            </span>
            <span className="fs-tree-count">{recentProfiles.length}</span>
          </div>
          {recentsOpen && recentProfiles.map((p) => renderRow(p, 1))}
        </>
      )}
    </>
  );
};

export const SidebarMultiSelectBatchBar: React.FC<{
  selectedIds: string[];
  groups: ConnectionGroup[];
  onMoveToGroup: (groupId: string | null) => void;
  onSetEnvTier: (tier: EnvTierKind) => void;
  onDeleteSelected: () => void;
  onClearSelection: () => void;
}> = ({
  selectedIds,
  groups,
  onMoveToGroup,
  onSetEnvTier,
  onDeleteSelected,
  onClearSelection,
}) => {
  const { t } = useI18n();
  if (selectedIds.length < 2) return null;

  const groupItems = [
    { label: t("wb.ungrouped"), onClick: () => onMoveToGroup(null) },
    ...buildGroupChoices(groups).map((c) => ({
      label: c.label,
      onClick: () => onMoveToGroup(c.id),
    })),
  ];

  const envItems = (["local", "dev", "staging", "prod", ""] as EnvTierKind[]).map(
    (tier, idx) => ({
      label: tier ? ENV_TIER_META[tier].badgeLabel : t("env.none"),
      danger: tier === "prod",
      separatorBefore: idx === 4,
      onClick: () => onSetEnvTier(tier),
    })
  );

  return (
    <div
      style={{
        padding: "6px 7px",
        borderTop: "1px solid var(--fs-accent)",
        background: "var(--fs-popup)",
        display: "flex",
        alignItems: "center",
        justifyContent: "space-between",
        gap: 4,
        fontSize: 11,
      }}
    >
      <span style={{ fontWeight: 600, color: "var(--fs-accent)" }}>
        {t("sb.batchSelected", selectedIds.length)}
      </span>
      <div style={{ display: "flex", alignItems: "center", gap: 3 }}>
        <WorkbenchMenuButton
          className="fs-btn compact"
          ariaLabel={t("sb.batchMoveGroup")}
          items={groupItems}
        >
          <FolderInput size={11} />
        </WorkbenchMenuButton>
        <WorkbenchMenuButton
          className="fs-btn compact"
          ariaLabel={t("sb.batchSetEnv")}
          items={envItems}
        >
          <span>ENV</span>
        </WorkbenchMenuButton>
        <button
          type="button"
          className="fs-btn compact fs-btn-danger"
          title={t("sb.batchDelete")}
          onClick={onDeleteSelected}
        >
          <Trash2 size={11} />
        </button>
        <button
          type="button"
          className="fs-btn-icon sm"
          title={t("sb.batchClear")}
          onClick={onClearSelection}
        >
          <X size={11} />
        </button>
      </div>
    </div>
  );
};
