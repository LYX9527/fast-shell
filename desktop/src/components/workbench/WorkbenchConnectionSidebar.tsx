import React, { useMemo, useRef, useState } from "react";
import {
  Cable,
  ChevronDown,
  ChevronRight,
  Cpu,
  Database,
  Download,
  FolderPlus,
  Layers,
  ListFilter,
  Monitor,
  Package,
  Plus,
  Radio,
  RadioTower,
  Server,
  SquareTerminal,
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
  PaneSlot,
  WorkspaceTab,
} from "../../types";
import {
  defaultIconForProfile,
  GroupIconGlyph,
  ServerIconBadge,
  WorkbenchMenuButton,
} from "../WorkbenchChrome";
import { SidebarDatabaseBranch } from "./SidebarDatabaseBranch";
import {
  buildGroupChildrenMap,
  countProfilesInGroupTree,
  filterConnectionProfiles,
  getUngroupedProfiles,
  type DbTabCatalogState,
  type WorkbenchConfirmAlertState,
  type WorkbenchContextMenuItem,
  type WorkbenchContextMenuState,
} from "./workbenchHelpers";

export interface WorkbenchConnectionSidebarProps {
  showSidebar: boolean;
  sidebarWidth: number;
  onChangeSidebarWidth: (width: number) => void;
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
    sessionId: number | null,
    obj: DbObjectEntry | null
  ) => Promise<void>;
  onActivateTab: (tab: WorkspaceTab) => void;
  onOpenProfileTab: (profile: ConnectionProfile, targetPane?: PaneSlot) => string;
  onOpenLocalTerminalTab: (
    targetPane?: PaneSlot,
    shellOverride?: string
  ) => void;
  onOpenApiRequestTab: (req?: ApiRequestModel) => void;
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
  onSetConfirmAlert: (alert: WorkbenchConfirmAlertState | null) => void;
  onSetCtxMenu: (menu: WorkbenchContextMenuState | null) => void;
}

export const WorkbenchConnectionSidebar: React.FC<
  WorkbenchConnectionSidebarProps
> = ({
  showSidebar,
  sidebarWidth,
  onChangeSidebarWidth,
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
  onOpenPluginManagerTab,
  onOpenConnModal,
  onOpenGroupModal,
  onOpenMigrationModal,
  onSetConfirmAlert,
  onSetCtxMenu,
}) => {
  const { t, hostLabel } = useI18n();
  const sidebarTreeRef = useRef<HTMLDivElement | null>(null);

  const [connectionFilters, setConnectionFilters] = useState<
    ConnectionFilterValue[]
  >([]);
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

  const filteredProfiles = useMemo(
    () => filterConnectionProfiles(profiles, connectionFilters),
    [profiles, connectionFilters]
  );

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

  if (!showSidebar) return null;

  const renderProfileRow = (prof: ConnectionProfile, depth: number) => {
    const openDbTab = tabs.find(
      (x) => x.profileId === prof.id && x.kind === "database"
    );
    const dbCatalog = openDbTab ? dbCatalogByTab[openDbTab.id] : undefined;
    const isConnected =
      prof.kind === "database"
        ? Boolean(dbCatalog?.session)
        : tabs.some((x) => x.profileId === prof.id && x.connected);
    const isSelected =
      selectedSidebarId === prof.id || focusedTab?.profileId === prof.id;
    const markClass = prof.kind === "ssh" ? "copper-mark" : "accent-mark";
    const expandedConn = Boolean(expandedConnections[prof.id]);

    return (
      <React.Fragment key={prof.id}>
        <div
          className={`fs-tree-row ${isSelected ? `selected ${markClass}` : ""}`}
          style={{ paddingLeft: 6 + depth * 12 }}
          onClick={() => {
            onSelectSidebarId(prof.id);
            if (prof.kind === "ssh" && !focusedTab) {
              onSetPreviewedProfileId(prof.id);
            } else if (prof.kind === "database" && openDbTab) {
              onActivateTab(openDbTab);
            } else {
              onSetPreviewedProfileId(prof.id);
            }
          }}
          onDoubleClick={() => onOpenProfileTab(prof)}
          onContextMenu={(e) => {
            e.preventDefault();
            e.stopPropagation();
            const items: WorkbenchContextMenuItem[] = [
              {
                label: t("打开连接"),
                run: () => onOpenProfileTab(prof),
              },
              {
                label: t("wb.editConnection"),
                run: () => onOpenConnModal({ initial: prof }),
              },
            ];
            if (prof.kind === "database" && openDbTab && dbCatalog?.session) {
              items.push(
                {
                  label: t("db.newDatabase"),
                  separatorBefore: true,
                  run: () => {
                    onActivateTab(openDbTab);
                    onSetDbCatalogByTab((prev) => ({
                      ...prev,
                      [openDbTab.id]: {
                        ...prev[openDbTab.id],
                        action: { kind: "newDb", nonce: Date.now() },
                      },
                    }));
                  },
                },
                {
                  label: t("db.userManagement"),
                  run: () => {
                    onActivateTab(openDbTab);
                    onSetDbCatalogByTab((prev) => ({
                      ...prev,
                      [openDbTab.id]: {
                        ...prev[openDbTab.id],
                        action: { kind: "users", nonce: Date.now() },
                      },
                    }));
                  },
                }
              );
            }
            items.push({
              label: t("删除…"),
              danger: true,
              separatorBefore: true,
              run: () => {
                onSetConfirmAlert({
                  title: `${t("删除连接")}「${prof.name}」？`,
                  message: t("将移除此连接配置及其保存在本机的凭据。"),
                  confirmLabel: t("common.delete"),
                  danger: true,
                  run: async () => {
                    const next = await Backend.deleteProfile(prof.id);
                    onSetProfiles(next);
                  },
                });
              },
            });
            onSetCtxMenu({ x: e.clientX, y: e.clientY, items });
          }}
        >
          {prof.kind === "database" && dbCatalog?.session ? (
            <span
              onClick={(e) => {
                e.stopPropagation();
                onSetExpandedConnections((prev) => ({
                  ...prev,
                  [prof.id]: !prev[prof.id],
                }));
              }}
              style={{ display: "inline-flex", color: "var(--fs-muted)" }}
            >
              {expandedConn ? (
                <ChevronDown size={11} />
              ) : (
                <ChevronRight size={11} />
              )}
            </span>
          ) : (
            <span style={{ width: 11, flexShrink: 0 }} />
          )}

          <ServerIconBadge
            preset={prof.icon || defaultIconForProfile(prof.kind)}
          />
          <span
            style={{
              flex: 1,
              overflow: "hidden",
              textOverflow: "ellipsis",
              whiteSpace: "nowrap",
            }}
          >
            {prof.name}
          </span>
          {isConnected && <span className="fs-online-dot" />}
        </div>

        {prof.kind === "database" &&
          openDbTab &&
          dbCatalog?.session &&
          expandedConn && (
            <SidebarDatabaseBranch
              profile={prof}
              depth={depth}
              openDbTab={openDbTab}
              dbCatalog={dbCatalog}
              inspectedDbObject={inspectedDbObject}
              expandedDatabases={expandedDatabases}
              onSetExpandedDatabases={onSetExpandedDatabases}
              foldedObjectFolders={foldedObjectFolders}
              onSetFoldedObjectFolders={setFoldedObjectFolders}
              dbObjectFilter={dbObjectFilter}
              onSetDbObjectFilter={setDbObjectFilter}
              onActivateTab={onActivateTab}
              onSetDbCatalogByTab={onSetDbCatalogByTab}
              onSelectDbObjectForInspector={onSelectDbObjectForInspector}
              onSetCtxMenu={onSetCtxMenu}
            />
          )}
      </React.Fragment>
    );
  };

  const renderGroupBranch = (
    group: ConnectionGroup,
    depth: number
  ): React.ReactNode => {
    const collapsed = Boolean(collapsedGroups[group.id]);
    const childGroups = groupChildrenMap.get(group.id) || [];
    const directProfiles = filteredProfiles.filter(
      (p) => p.groupId === group.id
    );
    const totalCount = countProfilesInGroupTree(
      group.id,
      filteredProfiles,
      groupChildrenMap
    );

    if (connectionFilters.length > 0 && totalCount === 0) return null;

    return (
      <React.Fragment key={group.id}>
        <div
          className="fs-tree-group"
          style={{ paddingLeft: 6 + depth * 12 }}
          onClick={() =>
            setCollapsedGroups((prev) => ({
              ...prev,
              [group.id]: !prev[group.id],
            }))
          }
          onContextMenu={(e) => {
            e.preventDefault();
            e.stopPropagation();
            onSetCtxMenu({
              x: e.clientX,
              y: e.clientY,
              items: [
                {
                  label: t("wb.newConnInGroup"),
                  run: () =>
                    onOpenConnModal({ initial: null, groupId: group.id }),
                },
                {
                  label: t("wb.newSubGroup"),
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

  const filterChoices: {
    id: ConnectionFilterValue;
    label: string;
    icon: React.ReactNode;
    sep?: boolean;
  }[] = [
    { id: "ssh", label: t("SSH 服务器"), icon: <SquareTerminal size={12} />, sep: true },
    { id: "rdp", label: t("远程桌面 (RDP)"), icon: <Monitor size={12} /> },
    { id: "postgres", label: "PostgreSQL", icon: <Database size={12} /> },
    { id: "mysql", label: "MySQL", icon: <Database size={12} /> },
    { id: "mariadb", label: "MariaDB", icon: <Database size={12} /> },
    { id: "sqlite", label: "SQLite", icon: <Database size={12} /> },
    { id: "sqlserver", label: "SQL Server", icon: <Database size={12} /> },
    { id: "oracle", label: "Oracle", icon: <Database size={12} /> },
    { id: "clickhouse", label: "ClickHouse", icon: <Database size={12} /> },
    { id: "dm", label: t("达梦 DM8"), icon: <Database size={12} /> },
    { id: "kingbase", label: t("人大金仓 KingbaseES"), icon: <Database size={12} /> },
    { id: "vdb:milvus", label: `Milvus（${t("向量库")}）`, icon: <Cpu size={12} /> },
    { id: "vdb:qdrant", label: `Qdrant（${t("向量库")}）`, icon: <Cpu size={12} /> },
    { id: "vdb:weaviate", label: `Weaviate（${t("向量库")}）`, icon: <Cpu size={12} /> },
    { id: "vdb:pgvector", label: `pgvector（${t("向量库")}）`, icon: <Cpu size={12} /> },
    { id: "vdb:elasticsearch", label: `Elasticsearch（${t("向量库")}）`, icon: <Cpu size={12} /> },
    { id: "redis", label: "Redis", icon: <Server size={12} /> },
    { id: "mqtt", label: "MQTT", icon: <Radio size={12} /> },
    { id: "kafka", label: "Kafka", icon: <Layers size={12} /> },
    { id: "telnet", label: "Telnet", icon: <SquareTerminal size={12} /> },
    { id: "serial", label: t("串口"), icon: <Cable size={12} /> },
    { id: "mosh", label: "Mosh", icon: <RadioTower size={12} /> },
    { id: "vnc", label: "VNC", icon: <Monitor size={12} /> },
  ];

  return (
    <>
      <aside className="fs-sidebar" style={{ width: sidebarWidth }}>
        <div className="fs-sidebar-hdr">
          <span>{t("wb.connections")}</span>
          <div style={{ display: "flex", alignItems: "center", gap: 3 }}>
            {/* '+' Menu: 新建连接 | 新建 API 请求 */}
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
              ]}
            >
              <Plus size={14} />
            </WorkbenchMenuButton>

            {/* 新建分组 */}
            <button
              className="fs-btn-icon sm"
              title={t("wb.newGroup")}
              onClick={() => onOpenGroupModal({ mode: "create" })}
            >
              <FolderPlus size={13} />
            </button>

            {/* 配置导入与导出 */}
            <button
              className="fs-btn-icon sm"
              title={t("wb.importExport")}
              onClick={onOpenMigrationModal}
            >
              <Download size={13} />
            </button>

            {/* 筛选连接 Multi-Select Popup Menu (WorkbenchSidebar.swift:121-144) */}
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

        {/* Clean Nested Connection Tree (WorkbenchSidebar.swift:28-72) */}
        <div ref={sidebarTreeRef} className="fs-tree">
          {/* 1. Built-in Local Host Group Row: `> 📁 此电脑  0` (`此 Mac  0` on macOS) */}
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

          {/* 2. Nested User Connection Groups */}
          {(groupChildrenMap.get("") || []).map((g) => renderGroupBranch(g, 0))}

          {/* 3. Expandable "未分组" Group (WorkbenchSidebar.swift:204-207) */}
          {ungroupedProfiles.length > 0 && (
            <>
              <div
                className="fs-tree-group"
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
              {!ungroupedCollapsed &&
                ungroupedProfiles.map((p) => renderProfileRow(p, 1))}
            </>
          )}

          {connectionFilters.length > 0 && filteredProfiles.length === 0 && (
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

        {/* Sidebar Footer (WorkbenchSidebar.swift:269-280) */}
        <div className="fs-sidebar-footer">
          <span>{t("wb.savedConnectionsCount", profiles.length)}</span>
          <button
            type="button"
            style={{
              background: "transparent",
              border: "none",
              color: "var(--fs-accent)",
              cursor: "pointer",
              fontSize: 10,
              padding: "2px 4px",
            }}
            onClick={() => {
              onSetExpandedConnections({});
              onSetExpandedDatabases({});
              setLocalGroupExpanded(false);
              sidebarTreeRef.current?.scrollTo({ top: 0 });
            }}
          >
            ↑ {t("wb.collapseTop")}
          </button>
        </div>
      </aside>

      {/* Resizable Left Sidebar Divider */}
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
    </>
  );
};
