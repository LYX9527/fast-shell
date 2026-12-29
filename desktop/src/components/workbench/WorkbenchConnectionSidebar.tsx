import React, { useMemo, useRef, useState } from "react";
import { createPortal } from "react-dom";
import {
  Activity,
  ArrowUpToLine,
  ChevronDown,
  ChevronRight,
  Download,
  FileSpreadsheet,
  FolderPlus,
  ListFilter,
  Package,
  Plus,
  Search,
  Server,
  X,
  Zap,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ApiRequestModel,
  ConnectionFilterValue,
  ConnectionGroup,
  ConnectionProfile,
  DbObjectEntry,
  EnvTierKind,
  PaneSlot,
  WorkspaceTab,
} from "../../types";
import {
  GroupIconGlyph,
  ServerIconBadge,
  WorkbenchMenuButton,
} from "../WorkbenchChrome";
import { ENV_TIER_META, resolveProfileEnvTier } from "./envContextHelpers";
import { SidebarProfileRow } from "./SidebarProfileRow";
import {
  isProfilePinned,
  parseProfileTags,
  SidebarMultiSelectBatchBar,
  SidebarPinnedAndRecentsSections,
  useSidebarTcpLatencyProbe,
} from "./SidebarTopSectionsAndBatchBar";
import {
  buildSidebarFilterChoices,
  useSidebarPointerDrag,
} from "./useSidebarPointerDrag";
import {
  buildGroupChildrenMap,
  countProfilesInGroupTree,
  filterConnectionProfiles,
  getUngroupedProfiles,
  type DbTabCatalogState,
  type WorkbenchConfirmAlertState,
  type WorkbenchContextMenuState,
} from "./workbenchHelpers";

export interface WorkbenchConnectionSidebarProps {
  showSidebar: boolean;
  sidebarWidth: number;
  onChangeSidebarWidth: (width: number) => void;
  globalEnvFilter?: EnvTierKind;
  recentProfileIds?: string[];
  isWindowFocused?: boolean;
  profiles: ConnectionProfile[];
  onSetProfiles: React.Dispatch<React.SetStateAction<ConnectionProfile[]>>;
  groups: ConnectionGroup[];
  onSetGroups: React.Dispatch<React.SetStateAction<ConnectionGroup[]>>;
  tabs: WorkspaceTab[];
  focusedTab?: WorkspaceTab;
  selectedSidebarId: string;
  onSelectSidebarId: (id: string) => void;
  onSetPreviewedProfileId: (id: string | null) => void;
  expandedConnections: Record<string, boolean>;
  onSetExpandedConnections: React.Dispatch<
    React.SetStateAction<Record<string, boolean>>
  >;
  expandedDatabases: Record<string, boolean>;
  onSetExpandedDatabases: React.Dispatch<
    React.SetStateAction<Record<string, boolean>>
  >;
  dbCatalogByTab: Record<string, DbTabCatalogState>;
  onSetDbCatalogByTab: React.Dispatch<
    React.SetStateAction<Record<string, DbTabCatalogState>>
  >;
  inspectedDbObject: DbObjectEntry | null;
  onSelectDbObjectForInspector: (
    tabId: string,
    sessionId: number | null,
    obj: DbObjectEntry | null
  ) => Promise<void>;
  onActivateTab: (tab: WorkspaceTab) => void;
  onOpenProfileTab: (
    profile: ConnectionProfile,
    targetPane?: PaneSlot,
    opts?: { openInNewSplit?: boolean }
  ) => string;
  onOpenLocalTerminalTab: (
    targetPane?: PaneSlot,
    shellOverride?: string
  ) => void;
  onOpenApiRequestTab: (req?: ApiRequestModel) => void;
  onOpenFileSqlTab?: () => void;
  onOpenPluginManagerTab: (category?: "database" | "messaging") => void;
  onOpenConnModal: (state: {
    initial?: ConnectionProfile | null;
    groupId?: string | null;
    kind?: ConnectionProfile["kind"] | null;
  }) => void;
  onOpenGroupModal: (state: {
    mode: "create" | "subgroup" | "edit";
    group?: ConnectionGroup | null;
    parentId?: string | null;
  }) => void;
  onOpenMigrationModal: () => void;
  onCopySavedPassword: (profileId: string) => Promise<boolean>;
  onToast: (msg: string) => void;
  onSetConfirmAlert: (alert: WorkbenchConfirmAlertState | null) => void;
  onSetCtxMenu: (menu: WorkbenchContextMenuState | null) => void;
}

export const WorkbenchConnectionSidebar: React.FC<
  WorkbenchConnectionSidebarProps
> = ({
  showSidebar,
  sidebarWidth,
  onChangeSidebarWidth,
  globalEnvFilter = "",
  recentProfileIds = [],
  isWindowFocused = true,
  profiles,
  onSetProfiles,
  groups,
  onSetGroups,
  tabs,
  focusedTab,
  selectedSidebarId,
  onSelectSidebarId,
  onSetPreviewedProfileId,
  expandedConnections,
  onSetExpandedConnections,
  expandedDatabases,
  onSetExpandedDatabases,
  dbCatalogByTab,
  onSetDbCatalogByTab,
  inspectedDbObject,
  onSelectDbObjectForInspector,
  onActivateTab,
  onOpenProfileTab,
  onOpenLocalTerminalTab,
  onOpenApiRequestTab,
  onOpenFileSqlTab,
  onOpenPluginManagerTab,
  onOpenConnModal,
  onOpenGroupModal,
  onOpenMigrationModal,
  onCopySavedPassword,
  onToast,
  onSetConfirmAlert,
  onSetCtxMenu,
}) => {
  const { t, hostLabel } = useI18n();
  const sidebarTreeRef = useRef<HTMLDivElement | null>(null);

  const [connectionFilters, setConnectionFilters] = useState<
    ConnectionFilterValue[]
  >([]);
  const [searchQuery, setSearchQuery] = useState("");
  const [localGroupExpanded, setLocalGroupExpanded] = useState(false);
  const [ungroupedCollapsed, setUngroupedCollapsed] = useState(false);
  const [collapsedGroups, setCollapsedGroups] = useState<
    Record<string, boolean>
  >({});
  const [foldedObjectFolders, setFoldedObjectFolders] = useState<
    Record<string, boolean>
  >({});
  const [dbObjectFilter, setDbObjectFilter] = useState<Record<string, string>>(
    {}
  );
  const [latencyEnabled, setLatencyEnabled] = useState(false);
  const [multiSelectedIds, setMultiSelectedIds] = useState<string[]>([]);

  const persistentProfiles = useMemo(
    () => profiles.filter((p) => p.options?.ephemeral !== "true"),
    [profiles]
  );

  const { latencyById, probing, runProbe } = useSidebarTcpLatencyProbe(
    persistentProfiles,
    latencyEnabled && showSidebar && isWindowFocused
  );

  const { dragState, suppressClickRef, startPointerDrag } =
    useSidebarPointerDrag({
      profiles: persistentProfiles,
      groups,
      onSetProfiles,
      onSetGroups,
      onRevealGroup: (gid) =>
        setCollapsedGroups((prev) => ({ ...prev, [gid]: false })),
      onToast,
    });

  const typeFilteredProfiles = useMemo(
    () => filterConnectionProfiles(persistentProfiles, connectionFilters),
    [persistentProfiles, connectionFilters]
  );

  const normalizedSearch = searchQuery.trim().toLowerCase();

  const groupAncestrySearchText = useMemo(() => {
    const byId = new Map(groups.map((g) => [g.id, g]));
    const map = new Map<string, string>();
    for (const g of groups) {
      const parts: string[] = [];
      let cur: ConnectionGroup | undefined = g;
      const visited = new Set<string>();
      while (cur && !visited.has(cur.id)) {
        visited.add(cur.id);
        parts.push(cur.name);
        cur = cur.parentId ? byId.get(cur.parentId) : undefined;
      }
      map.set(g.id, parts.join(" ").toLowerCase());
    }
    return map;
  }, [groups]);

  const filteredProfiles = useMemo(() => {
    const envFiltered = globalEnvFilter
      ? typeFilteredProfiles.filter(
          (p) => resolveProfileEnvTier(p, groups) === globalEnvFilter
        )
      : typeFilteredProfiles;

    if (!normalizedSearch) return envFiltered;

    if (normalizedSearch.startsWith("#")) {
      const tagNeedle = normalizedSearch.replace(/^#+/, "");
      return envFiltered.filter((p) =>
        parseProfileTags(p).some((tg) => tg.toLowerCase().includes(tagNeedle))
      );
    }

    return envFiltered.filter((p) => {
      const grpText = p.groupId
        ? groupAncestrySearchText.get(p.groupId) || ""
        : (p.group || "").toLowerCase();
      const tagText = parseProfileTags(p).join(" ").toLowerCase();
      return (
        p.name.toLowerCase().includes(normalizedSearch) ||
        p.host.toLowerCase().includes(normalizedSearch) ||
        p.filePath.toLowerCase().includes(normalizedSearch) ||
        p.database.toLowerCase().includes(normalizedSearch) ||
        tagText.includes(normalizedSearch) ||
        grpText.includes(normalizedSearch)
      );
    });
  }, [
    typeFilteredProfiles,
    globalEnvFilter,
    groups,
    normalizedSearch,
    groupAncestrySearchText,
  ]);

  const pinnedProfiles = useMemo(
    () => filteredProfiles.filter((p) => isProfilePinned(p)),
    [filteredProfiles]
  );

  const recentTop5Profiles = useMemo(() => {
    const byId = new Map(filteredProfiles.map((p) => [p.id, p]));
    const out: ConnectionProfile[] = [];
    for (const id of recentProfileIds) {
      const p = byId.get(id);
      if (p) out.push(p);
      if (out.length >= 5) break;
    }
    return out;
  }, [filteredProfiles, recentProfileIds]);

  const togglePinProfile = async (prof: ConnectionProfile) => {
    const nextPinned = isProfilePinned(prof) ? "" : "1";
    const updatedProf: ConnectionProfile = {
      ...prof,
      options: { ...(prof.options || {}), pinned: nextPinned },
    };
    onSetProfiles((prev) =>
      prev.map((x) => (x.id === prof.id ? updatedProf : x))
    );
    try {
      const saved = await Backend.saveProfile(updatedProf);
      onSetProfiles(saved);
    } catch {
      // keep optimistic state
    }
  };

  const handleMultiSelectClick = (
    prof: ConnectionProfile,
    e: React.MouseEvent
  ): boolean => {
    if (e.ctrlKey || e.metaKey) {
      e.preventDefault();
      setMultiSelectedIds((prev) => {
        const base =
          prev.length === 0 && selectedSidebarId
            ? [selectedSidebarId]
            : prev;
        return base.includes(prof.id)
          ? base.filter((x) => x !== prof.id)
          : [...base, prof.id];
      });
      onSelectSidebarId(prof.id);
      return true;
    }
    if (e.shiftKey && selectedSidebarId) {
      e.preventDefault();
      const ids = filteredProfiles.map((x) => x.id);
      const a = ids.indexOf(selectedSidebarId);
      const b = ids.indexOf(prof.id);
      if (a >= 0 && b >= 0) {
        const [lo, hi] = a <= b ? [a, b] : [b, a];
        setMultiSelectedIds(ids.slice(lo, hi + 1));
        return true;
      }
    }
    if (multiSelectedIds.length > 0) {
      setMultiSelectedIds([]);
    }
    return false;
  };
  const localTerminalTabs = useMemo(
    () => tabs.filter((x) => x.kind === "localTerminal"),
    [tabs]
  );
  const groupChildrenMap = useMemo(
    () => buildGroupChildrenMap(groups),
    [groups]
  );
  const ungroupedProfiles = useMemo(
    () => getUngroupedProfiles(filteredProfiles, groups),
    [filteredProfiles, groups]
  );
  const filterChoices = useMemo(() => buildSidebarFilterChoices(t), [t]);

  const duplicateProfile = async (prof: ConnectionProfile) => {
    try {
      const dup: ConnectionProfile = {
        ...prof,
        id: `conn-${Date.now()}-${Math.floor(Math.random() * 1000)}`,
        name: `${prof.name} (${t("副本")})`,
        updatedAt: Math.floor(Date.now() / 1000),
      };
      const [pw, pp] = await Promise.all([
        Backend.getProfileSecret(prof.id, "password").catch(() => null),
        Backend.getProfileSecret(prof.id, "passphrase").catch(() => null),
      ]);
      const next = await Backend.saveProfile(
        dup,
        pw ?? undefined,
        pp ?? undefined
      );
      onSetProfiles(next);
      onToast(`${t("已复制连接")}：${dup.name}`);
    } catch (err) {
      onToast(String(err));
    }
  };

  const renderProfileRow = (prof: ConnectionProfile, depth: number) => (
    <SidebarProfileRow
      key={prof.id}
      prof={prof}
      groups={groups}
      depth={depth}
      tabs={tabs}
      focusedTab={focusedTab}
      selectedSidebarId={selectedSidebarId}
      isMultiSelected={multiSelectedIds.includes(prof.id)}
      latencyProbe={latencyEnabled ? latencyById[prof.id] : undefined}
      dragState={dragState}
      suppressClickRef={suppressClickRef}
      expandedConnections={expandedConnections}
      onSetExpandedConnections={onSetExpandedConnections}
      expandedDatabases={expandedDatabases}
      onSetExpandedDatabases={onSetExpandedDatabases}
      foldedObjectFolders={foldedObjectFolders}
      onSetFoldedObjectFolders={setFoldedObjectFolders}
      dbObjectFilter={dbObjectFilter}
      onSetDbObjectFilter={setDbObjectFilter}
      dbCatalogByTab={dbCatalogByTab}
      onSetDbCatalogByTab={onSetDbCatalogByTab}
      inspectedDbObject={inspectedDbObject}
      onSelectDbObjectForInspector={onSelectDbObjectForInspector}
      onSelectSidebarId={onSelectSidebarId}
      onMultiSelectClick={handleMultiSelectClick}
      onTogglePinProfile={(p) => void togglePinProfile(p)}
      onSetPreviewedProfileId={onSetPreviewedProfileId}
      onActivateTab={onActivateTab}
      onOpenProfileTab={onOpenProfileTab}
      onOpenConnModal={onOpenConnModal}
      onSetProfiles={onSetProfiles}
      onDuplicateProfile={duplicateProfile}
      onCopySavedPassword={onCopySavedPassword}
      onSetConfirmAlert={onSetConfirmAlert}
      onSetCtxMenu={onSetCtxMenu}
      onStartPointerDrag={startPointerDrag}
    />
  );

  const renderGroupBranch = (
    group: ConnectionGroup,
    depth: number
  ): React.ReactNode => {
    const collapsed = normalizedSearch
      ? false
      : Boolean(collapsedGroups[group.id]);
    const childGroups = groupChildrenMap.get(group.id) || [];
    const directProfiles = filteredProfiles.filter(
      (p) => p.groupId === group.id
    );
    const totalCount = countProfilesInGroupTree(
      group.id,
      filteredProfiles,
      groupChildrenMap
    );

    if (
      (connectionFilters.length > 0 || normalizedSearch.length > 0) &&
      totalCount === 0
    ) {
      return null;
    }

    const isDropOver =
      dragState?.dropTarget?.kind === "group" &&
      dragState.dropTarget.groupId === group.id;

    return (
      <React.Fragment key={group.id}>
        <div
          data-sidebar-drop-kind="group"
          data-sidebar-drop-id={group.id}
          className={`fs-tree-group ${isDropOver ? "fs-drop-zone-active" : ""}`}
          style={{
            paddingLeft: 6 + depth * 12,
            opacity:
              dragState?.kind === "group" && dragState.id === group.id
                ? 0.55
                : 1,
          }}
          onMouseDown={(e) =>
            startPointerDrag(e, {
              kind: "group",
              id: group.id,
              label: group.name,
              groupIcon: group.icon,
            })
          }
          onClick={() => {
            if (suppressClickRef.current) return;
            setCollapsedGroups((prev) => ({
              ...prev,
              [group.id]: !prev[group.id],
            }));
          }}
          onContextMenu={(e) => {
            e.preventDefault();
            e.stopPropagation();
            onSetCtxMenu({
              x: e.clientX,
              y: e.clientY,
              title: group.name,
              items: [
                {
                  label: t("wb.newConnInGroup"),
                  run: () =>
                    onOpenConnModal({ initial: null, groupId: group.id }),
                },
                {
                  label: t("wb.newSubGroup"),
                  disabled: depth + 1 >= 8,
                  run: () =>
                    onOpenGroupModal({
                      mode: "subgroup",
                      parentId: group.id,
                    }),
                },
                {
                  label: t("wb.editGroup"),
                  separatorBefore: true,
                  run: () => onOpenGroupModal({ mode: "edit", group }),
                },
                {
                  label: t("删除分组…"),
                  danger: true,
                  separatorBefore: true,
                  disabled: childGroups.length > 0,
                  run: () => {
                    onSetConfirmAlert({
                      title: `${t("wb.deleteGroup")}「${group.name}」？`,
                      message: t(
                        "组内连接将移至上层或未分组，不会删除连接配置。"
                      ),
                      confirmLabel: t("common.delete"),
                      danger: true,
                      run: async () => {
                        void Backend.recordSyncTombstone({
                          id: group.id,
                          kind: "group",
                        }).catch(() => {});
                        const nextGroups = groups
                          .filter((g) => g.id !== group.id)
                          .map((g) =>
                            g.parentId === group.id
                              ? { ...g, parentId: group.parentId ?? null }
                              : g
                          );
                        onSetGroups(nextGroups);
                        await Backend.saveGroups(nextGroups);
                      },
                    });
                  },
                },
              ],
            });
          }}
        >
          {collapsed ? <ChevronRight size={11} /> : <ChevronDown size={11} />}
          <GroupIconGlyph icon={group.icon} size={12} />
          <span
            style={{
              flex: 1,
              overflow: "hidden",
              textOverflow: "ellipsis",
              whiteSpace: "nowrap",
              color: "var(--fs-ink)",
            }}
          >
            {group.name}
          </span>
          {group.envTier && (
            <span
              className={`fs-env-badge ${ENV_TIER_META[group.envTier].badgeClass}`}
            >
              {ENV_TIER_META[group.envTier].shortLabel}
            </span>
          )}
          <span className="fs-tree-count">{totalCount}</span>
        </div>

        {!collapsed && (
          <>
            {childGroups.map((cg) => renderGroupBranch(cg, depth + 1))}
            {directProfiles.map((p) => renderProfileRow(p, depth + 1))}
          </>
        )}
      </React.Fragment>
    );
  };

  const isUngroupedDropOver = dragState?.dropTarget?.kind === "ungrouped";
  const isTopDropOver = dragState?.dropTarget?.kind === "top";

  return (
    <>
      <aside
        className="fs-sidebar fs-collapsible-pane"
        style={
          showSidebar
            ? { width: sidebarWidth }
            : {
                width: 0,
                minWidth: 0,
                opacity: 0,
                overflow: "hidden",
                pointerEvents: "none",
              }
        }
      >
        <div className="fs-sidebar-hdr">
          <span>{t("wb.connections")}</span>
          <div style={{ display: "flex", alignItems: "center", gap: 3 }}>
            <WorkbenchMenuButton
              ariaLabel={t("新建")}
              style={{ color: "var(--fs-accent)" }}
              items={[
                {
                  label: t("wb.newConnection"),
                  icon: <Server size={12} />,
                  onClick: () =>
                    onOpenConnModal({ initial: null, groupId: null }),
                },
                {
                  label: t("wb.newApiRequest"),
                  icon: <Zap size={12} />,
                  onClick: () => onOpenApiRequestTab(),
                },
                ...(onOpenFileSqlTab
                  ? [
                      {
                        label: t("filesql.title"),
                        icon: <FileSpreadsheet size={12} />,
                        onClick: onOpenFileSqlTab,
                      },
                    ]
                  : []),
              ]}
            >
              <Plus size={14} />
            </WorkbenchMenuButton>

            <button
              className={`fs-btn-icon sm ${latencyEnabled ? "active" : ""}`}
              title={t("sb.probeLatency")}
              disabled={probing}
              onClick={() => {
                setLatencyEnabled((v) => {
                  const next = !v;
                  if (next) void runProbe();
                  return next;
                });
              }}
            >
              <Activity size={12} />
            </button>

            <button
              className="fs-btn-icon sm"
              title={t("wb.newGroup")}
              onClick={() => onOpenGroupModal({ mode: "create" })}
            >
              <FolderPlus size={13} />
            </button>

            <button
              className="fs-btn-icon sm"
              title={t("wb.importExport")}
              onClick={onOpenMigrationModal}
            >
              <Download size={13} />
            </button>

            <WorkbenchMenuButton
              ariaLabel={t("wb.filterConnections")}
              align="right"
              className={`fs-btn-icon sm ${
                connectionFilters.length > 0 ? "active" : ""
              }`}
              items={[
                {
                  label: t("wb.allConnections"),
                  icon: <ListFilter size={12} />,
                  checked: connectionFilters.length === 0,
                  onClick: () => setConnectionFilters([]),
                },
                ...filterChoices.map((opt) => ({
                  label: opt.label,
                  icon: opt.icon,
                  checked: connectionFilters.includes(opt.id),
                  separatorBefore: opt.sep,
                  keepOpen: true,
                  onClick: () =>
                    setConnectionFilters((prev) =>
                      prev.includes(opt.id)
                        ? prev.filter((x) => x !== opt.id)
                        : [...prev, opt.id]
                    ),
                })),
                {
                  label: t("wb.pluginManager"),
                  icon: <Package size={12} />,
                  separatorBefore: true,
                  onClick: () => onOpenPluginManagerTab("database"),
                },
              ]}
            >
              <ListFilter size={13} />
            </WorkbenchMenuButton>
          </div>
        </div>

        <div
          style={{
            padding: "5px 7px",
            borderBottom: "1px solid var(--fs-track)",
            background: "var(--fs-surface)",
          }}
        >
          <div
            className="fs-field-box"
            style={{
              height: 25,
              padding: "0 6px",
              gap: 5,
            }}
          >
            <Search
              size={11}
              color="var(--fs-muted)"
              style={{ flexShrink: 0 }}
            />
            <input
              type="text"
              value={searchQuery}
              onChange={(e) => setSearchQuery(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === "Escape" && searchQuery) {
                  e.preventDefault();
                  setSearchQuery("");
                }
              }}
              placeholder={t("sb.searchHintTag")}
              style={{
                fontSize: 11,
                height: "100%",
              }}
            />
            {searchQuery && (
              <button
                type="button"
                className="fs-btn-icon sm"
                style={{ width: 16, height: 16 }}
                title={t("wb.clearSearch")}
                onClick={() => setSearchQuery("")}
              >
                <X size={10} />
              </button>
            )}
          </div>
        </div>

        <div ref={sidebarTreeRef} className="fs-tree">
          <div
            className="fs-tree-group"
            onClick={() => setLocalGroupExpanded((v) => !v)}
            onDoubleClick={() => onOpenLocalTerminalTab()}
            onContextMenu={(e) => {
              e.preventDefault();
              e.stopPropagation();
              onSetCtxMenu({
                x: e.clientX,
                y: e.clientY,
                items: [
                  {
                    label: t("wb.newLocalTerminal"),
                    run: () => onOpenLocalTerminalTab(),
                  },
                ],
              });
            }}
          >
            {localGroupExpanded ? (
              <ChevronDown size={11} />
            ) : (
              <ChevronRight size={11} />
            )}
            <GroupIconGlyph icon="folder" size={13} />
            <span style={{ color: "var(--fs-ink)" }}>{hostLabel}</span>
            <span className="fs-tree-count">{localTerminalTabs.length}</span>
          </div>

            {localGroupExpanded &&
            localTerminalTabs.map((lt) => (
              <div
                key={lt.id}
                className={`fs-tree-row ${
                  focusedTab?.id === lt.id ? "selected copper-mark" : ""
                }`}
                style={{ paddingLeft: 20 }}
                onClick={() => onActivateTab(lt)}
              >
                <ServerIconBadge preset="terminal" />
                <span
                  style={{
                    flex: 1,
                    overflow: "hidden",
                    textOverflow: "ellipsis",
                    whiteSpace: "nowrap",
                  }}
                >
                  {lt.title}
                </span>
                <span className="fs-online-dot" />
              </div>
            ))}

          {!normalizedSearch && !globalEnvFilter && (
            <SidebarPinnedAndRecentsSections
              pinnedProfiles={pinnedProfiles}
              recentProfiles={recentTop5Profiles}
              renderRow={(p, d) => renderProfileRow(p, d)}
            />
          )}

          {(groupChildrenMap.get("") || []).map((g) => renderGroupBranch(g, 0))}

          {(ungroupedProfiles.length > 0 || dragState?.kind === "profile") && (
            <>
              <div
                data-sidebar-drop-kind="ungrouped"
                className={`fs-tree-group ${
                  isUngroupedDropOver ? "fs-drop-zone-active" : ""
                }`}
                onClick={() => setUngroupedCollapsed((v) => !v)}
              >
                {ungroupedCollapsed ? (
                  <ChevronRight size={11} />
                ) : (
                  <ChevronDown size={11} />
                )}
                <GroupIconGlyph icon="folder" size={13} />
                <span style={{ color: "var(--fs-ink)" }}>
                  {t("wb.ungrouped")}
                </span>
                <span className="fs-tree-count">
                  {ungroupedProfiles.length}
                </span>
              </div>
              {(!ungroupedCollapsed || normalizedSearch.length > 0) &&
                ungroupedProfiles.map((p) => renderProfileRow(p, 1))}
            </>
          )}

          {(connectionFilters.length > 0 || normalizedSearch.length > 0) &&
            filteredProfiles.length === 0 && (
            <div
              style={{
                padding: "6px 5px",
                fontSize: 11,
                color: "var(--fs-dim)",
              }}
            >
              {t("没有符合筛选条件的连接")}
            </div>
          )}
        </div>

        <SidebarMultiSelectBatchBar
          selectedIds={multiSelectedIds}
          groups={groups}
          onClearSelection={() => setMultiSelectedIds([])}
          onMoveToGroup={async (gid) => {
            const grpName = gid
              ? groups.find((g) => g.id === gid)?.name || ""
              : "";
            let latest = profiles;
            for (const pid of multiSelectedIds) {
              const cur = latest.find((p) => p.id === pid);
              if (cur) {
                latest = await Backend.saveProfile({
                  ...cur,
                  groupId: gid,
                  group: grpName,
                });
              }
            }
            onSetProfiles(latest);
            setMultiSelectedIds([]);
          }}
          onSetEnvTier={async (tier) => {
            let latest = profiles;
            for (const pid of multiSelectedIds) {
              const cur = latest.find((p) => p.id === pid);
              if (cur) {
                latest = await Backend.saveProfile({
                  ...cur,
                  options: { ...(cur.options || {}), envTier: tier },
                });
              }
            }
            onSetProfiles(latest);
            setMultiSelectedIds([]);
          }}
          onDeleteSelected={() => {
            onSetConfirmAlert({
              title: t("sb.batchConfirmDeleteTitle", multiSelectedIds.length),
              message: t("将移除此连接配置及其保存在本机的凭据。"),
              confirmLabel: t("common.delete"),
              danger: true,
              run: async () => {
                let latest = profiles;
                for (const pid of multiSelectedIds) {
                  void Backend.recordSyncTombstone({
                    id: pid,
                    kind: "profile",
                  }).catch(() => {});
                  latest = await Backend.deleteProfile(pid);
                }
                onSetProfiles(latest);
                setMultiSelectedIds([]);
              },
            });
          }}
        />

        <div
          data-sidebar-drop-kind="top"
          className={`fs-sidebar-footer ${
            isTopDropOver ? "fs-drop-zone-active" : ""
          }`}
        >
          <span>{t("wb.savedConnectionsCount", profiles.length)}</span>
          <button
            type="button"
            data-sidebar-drop-kind="top"
            style={{
              background: "transparent",
              border: "none",
              color: "var(--fs-accent)",
              cursor: "pointer",
              fontSize: 10,
              padding: "2px 4px",
              display: "inline-flex",
              alignItems: "center",
              gap: 3,
            }}
            onClick={() => {
              onSetExpandedConnections({});
              onSetExpandedDatabases({});
              setLocalGroupExpanded(false);
              sidebarTreeRef.current?.scrollTo({ top: 0 });
            }}
          >
            <ArrowUpToLine size={10} />
            <span>{t("wb.collapseTop")}</span>
          </button>
        </div>
      </aside>

      {showSidebar && (
        <div
          className="fs-pane-divider"
          onDoubleClick={() => onChangeSidebarWidth(205)}
          onMouseDown={(e) => {
            const startX = e.clientX;
            const startW = sidebarWidth;
            const onMove = (ev: MouseEvent) => {
              onChangeSidebarWidth(
                Math.min(460, Math.max(150, startW + (ev.clientX - startX)))
              );
            };
            const onUp = () => {
              window.removeEventListener("mousemove", onMove);
              window.removeEventListener("mouseup", onUp);
            };
            window.addEventListener("mousemove", onMove);
            window.addEventListener("mouseup", onUp);
          }}
        />
      )}

      {dragState &&
        createPortal(
          <div
            className="fs-drag-ghost-pill"
            style={{ left: dragState.x + 12, top: dragState.y + 12 }}
          >
            {dragState.kind === "group" ? (
              <GroupIconGlyph icon={dragState.groupIcon || "folder"} size={12} />
            ) : (
              <ServerIconBadge preset={dragState.iconPreset || "server"} />
            )}
            <span>{dragState.label}</span>
          </div>,
          document.body
        )}
    </>
  );
};
