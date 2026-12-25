import React, { useState } from "react";
import { ChevronDown, ChevronRight, Star } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionGroup,
  ConnectionProfile,
  DbObjectEntry,
  PaneSlot,
  TcpLatencyProbeItem,
  WorkspaceTab,
} from "../../types";
import {
  defaultIconForProfile,
  formatProfileAddress,
  ServerIconBadge,
} from "../WorkbenchChrome";
import { ENV_TIER_META, resolveProfileEnvTier } from "./envContextHelpers";
import { SidebarDatabaseBranch } from "./SidebarDatabaseBranch";
import {
  isProfilePinned,
  parseProfileTags,
  SidebarLatencyBadge,
} from "./SidebarTopSectionsAndBatchBar";
import type { SidebarPointerDragState } from "./useSidebarPointerDrag";
import type {
  DbTabCatalogState,
  WorkbenchConfirmAlertState,
  WorkbenchContextMenuItem,
  WorkbenchContextMenuState,
} from "./workbenchHelpers";

export interface SidebarProfileRowProps {
  prof: ConnectionProfile;
  groups?: ConnectionGroup[];
  depth: number;
  tabs: WorkspaceTab[];
  focusedTab?: WorkspaceTab;
  selectedSidebarId: string;
  isMultiSelected?: boolean;
  latencyProbe?: TcpLatencyProbeItem;
  dragState: SidebarPointerDragState | null;
  suppressClickRef: React.MutableRefObject<boolean>;
  expandedConnections: Record<string, boolean>;
  onSetExpandedConnections: React.Dispatch<
    React.SetStateAction<Record<string, boolean>>
  >;
  expandedDatabases: Record<string, boolean>;
  onSetExpandedDatabases: React.Dispatch<
    React.SetStateAction<Record<string, boolean>>
  >;
  foldedObjectFolders: Record<string, boolean>;
  onSetFoldedObjectFolders: React.Dispatch<
    React.SetStateAction<Record<string, boolean>>
  >;
  dbObjectFilter: Record<string, string>;
  onSetDbObjectFilter: React.Dispatch<
    React.SetStateAction<Record<string, string>>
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
  onSelectSidebarId: (id: string) => void;
  onMultiSelectClick?: (prof: ConnectionProfile, e: React.MouseEvent) => boolean;
  onTogglePinProfile?: (prof: ConnectionProfile) => void;
  onSetPreviewedProfileId: (id: string | null) => void;
  onActivateTab: (tab: WorkspaceTab) => void;
  onOpenProfileTab: (
    profile: ConnectionProfile,
    targetPane?: PaneSlot,
    opts?: { openInNewSplit?: boolean; forceDuplicateSession?: boolean }
  ) => string;
  onOpenConnModal: (state: {
    initial?: ConnectionProfile | null;
    groupId?: string | null;
    kind?: ConnectionProfile["kind"] | null;
  }) => void;
  onSetProfiles: React.Dispatch<React.SetStateAction<ConnectionProfile[]>>;
  onDuplicateProfile: (prof: ConnectionProfile) => Promise<void>;
  onCopySavedPassword: (profileId: string) => Promise<boolean>;
  onSetConfirmAlert: (alert: WorkbenchConfirmAlertState | null) => void;
  onSetCtxMenu: (menu: WorkbenchContextMenuState | null) => void;
  onStartPointerDrag: (
    e: React.MouseEvent,
    init: Omit<SidebarPointerDragState, "x" | "y" | "dropTarget">
  ) => void;
}

export const SidebarProfileRow: React.FC<SidebarProfileRowProps> = ({
  prof,
  groups = [],
  depth,
  tabs,
  focusedTab,
  selectedSidebarId,
  isMultiSelected = false,
  latencyProbe,
  dragState,
  suppressClickRef,
  expandedConnections,
  onSetExpandedConnections,
  expandedDatabases,
  onSetExpandedDatabases,
  foldedObjectFolders,
  onSetFoldedObjectFolders,
  dbObjectFilter,
  onSetDbObjectFilter,
  dbCatalogByTab,
  onSetDbCatalogByTab,
  inspectedDbObject,
  onSelectDbObjectForInspector,
  onSelectSidebarId,
  onMultiSelectClick,
  onTogglePinProfile,
  onSetPreviewedProfileId,
  onActivateTab,
  onOpenProfileTab,
  onOpenConnModal,
  onSetProfiles,
  onDuplicateProfile,
  onCopySavedPassword,
  onSetConfirmAlert,
  onSetCtxMenu,
  onStartPointerDrag,
}) => {
  const { t } = useI18n();
  const [hovered, setHovered] = useState(false);

  const openDbTab =
    (focusedTab?.profileId === prof.id && focusedTab.kind === "database"
      ? focusedTab
      : undefined) ??
    tabs.find((x) => x.profileId === prof.id && x.kind === "database");
  const dbCatalog = openDbTab ? dbCatalogByTab[openDbTab.id] : undefined;
  const isConnected =
    prof.kind === "database"
      ? Boolean(dbCatalog?.session)
      : tabs.some((x) => x.profileId === prof.id && x.connected);
  const isSelected =
    isMultiSelected ||
    selectedSidebarId === prof.id ||
    focusedTab?.profileId === prof.id;
  const markClass = prof.kind === "ssh" ? "copper-mark" : "accent-mark";
  const expandedConn = Boolean(expandedConnections[prof.id]);
  const supportsSecretCopy =
    prof.kind !== "serial" &&
    !(prof.kind === "database" && prof.engine === "sqlite");
  const resolvedTier = resolveProfileEnvTier(prof, groups);
  const pinned = isProfilePinned(prof);
  const tags = parseProfileTags(prof);

  return (
    <>
      <div
        className={`fs-tree-row ${isSelected ? `selected ${markClass}` : ""}`}
        style={{
          paddingLeft: 6 + depth * 12,
          opacity:
            dragState?.kind === "profile" && dragState.id === prof.id
              ? 0.55
              : 1,
          outline: isMultiSelected ? "1px solid var(--fs-accent)" : undefined,
        }}
        title={formatProfileAddress(prof)}
        onMouseEnter={() => setHovered(true)}
        onMouseLeave={() => setHovered(false)}
        onMouseDown={(e) => {
          if (e.ctrlKey || e.metaKey || e.shiftKey) return;
          onStartPointerDrag(e, {
            kind: "profile",
            id: prof.id,
            label: prof.name,
            iconPreset: prof.icon || defaultIconForProfile(prof.kind),
          });
        }}
        onClick={(e) => {
          if (suppressClickRef.current) return;
          if (onMultiSelectClick?.(prof, e)) return;
          onSelectSidebarId(prof.id);
          onSetPreviewedProfileId(isConnected ? null : prof.id);
          onOpenProfileTab(prof);
        }}
        onContextMenu={(e) => {
          e.preventDefault();
          e.stopPropagation();
          const items: WorkbenchContextMenuItem[] = [
            {
              label: t("common.connect"),
              run: () => onOpenProfileTab(prof),
            },
            {
              label: t("wb.openInRightOrNewSplit"),
              run: () =>
                onOpenProfileTab(prof, undefined, { openInNewSplit: true }),
            },
          ];
          if (prof.kind === "ssh") {
            items.push({
              label: t("tab.openParallelSshInPane"),
              run: () =>
                onOpenProfileTab(prof, undefined, {
                  forceDuplicateSession: true,
                }),
            });
          }
          if (onTogglePinProfile) {
            items.push({
              label: pinned ? t("sb.unpinConn") : t("sb.pinConn"),
              separatorBefore: true,
              run: () => onTogglePinProfile(prof),
            });
          }
          items.push(
            {
              label: `${t("wb.editConnection")}…`,
              separatorBefore: !onTogglePinProfile,
              run: () => onOpenConnModal({ initial: prof }),
            },
            {
              label: t("复制连接"),
              run: () => void onDuplicateProfile(prof),
            }
          );
          if (supportsSecretCopy) {
            items.push({
              label: t("复制已保存密码"),
              run: () => void onCopySavedPassword(prof.id),
            });
          }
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
            label: `${t("删除连接")}…`,
            danger: true,
            separatorBefore: true,
            run: () => {
              onSetConfirmAlert({
                title: `${t("删除连接")}「${prof.name}」？`,
                message: t("将移除此连接配置及其保存在本机的凭据。"),
                confirmLabel: t("common.delete"),
                danger: true,
                run: async () => {
                  void Backend.recordSyncTombstone({
                    id: prof.id,
                    kind: "profile",
                  }).catch(() => {});
                  const next = await Backend.deleteProfile(prof.id);
                  onSetProfiles(next);
                },
              });
            },
          });
          onSetCtxMenu({
            x: e.clientX,
            y: e.clientY,
            title: prof.name,
            items,
          });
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

        {tags.length > 0 && (
          <span
            className="fs-mono"
            style={{
              fontSize: 9.5,
              padding: "0 4px",
              borderRadius: 4,
              background: "var(--fs-field)",
              color: "var(--fs-accent)",
              flexShrink: 0,
            }}
          >
            #{tags[0]}
          </span>
        )}

        <SidebarLatencyBadge probe={latencyProbe} />

        {(pinned || hovered) && onTogglePinProfile && (
          <span
            role="button"
            title={pinned ? t("sb.unpinConn") : t("sb.pinConn")}
            onClick={(e) => {
              e.stopPropagation();
              onTogglePinProfile(prof);
            }}
            style={{
              display: "inline-flex",
              alignItems: "center",
              cursor: "pointer",
              flexShrink: 0,
            }}
          >
            <Star
              size={11}
              color={pinned ? "var(--fs-copper, #F39C75)" : "var(--fs-muted)"}
              fill={pinned ? "var(--fs-copper, #F39C75)" : "none"}
            />
          </span>
        )}

        {resolvedTier && (
          <span
            className={`fs-env-badge ${ENV_TIER_META[resolvedTier].badgeClass}`}
          >
            {ENV_TIER_META[resolvedTier].shortLabel}
          </span>
        )}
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
            onSetFoldedObjectFolders={onSetFoldedObjectFolders}
            dbObjectFilter={dbObjectFilter}
            onSetDbObjectFilter={onSetDbObjectFilter}
            onActivateTab={onActivateTab}
            onSetDbCatalogByTab={onSetDbCatalogByTab}
            onSelectDbObjectForInspector={onSelectDbObjectForInspector}
            onSetCtxMenu={onSetCtxMenu}
          />
        )}
    </>
  );
};
