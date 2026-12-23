import React from "react";
import { ChevronDown, ChevronRight } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  DbObjectEntry,
  PaneSlot,
  WorkspaceTab,
} from "../../types";
import {
  defaultIconForProfile,
  formatProfileAddress,
  ServerIconBadge,
} from "../WorkbenchChrome";
import { SidebarDatabaseBranch } from "./SidebarDatabaseBranch";
import type { SidebarPointerDragState } from "./useSidebarPointerDrag";
import type {
  DbTabCatalogState,
  WorkbenchConfirmAlertState,
  WorkbenchContextMenuItem,
  WorkbenchContextMenuState,
} from "./workbenchHelpers";

export interface SidebarProfileRowProps {
  prof: ConnectionProfile;
  depth: number;
  tabs: WorkspaceTab[];
  focusedTab?: WorkspaceTab;
  selectedSidebarId: string;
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
    sessionId: number | null,
    obj: DbObjectEntry | null
  ) => Promise<void>;
  onSelectSidebarId: (id: string) => void;
  onSetPreviewedProfileId: (id: string | null) => void;
  onActivateTab: (tab: WorkspaceTab) => void;
  onOpenProfileTab: (
    profile: ConnectionProfile,
    targetPane?: PaneSlot,
    opts?: { openInNewSplit?: boolean }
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
  depth,
  tabs,
  focusedTab,
  selectedSidebarId,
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
  const supportsSecretCopy =
    prof.kind !== "serial" &&
    !(prof.kind === "database" && prof.engine === "sqlite");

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
        }}
        title={formatProfileAddress(prof)}
        onMouseDown={(e) =>
          onStartPointerDrag(e, {
            kind: "profile",
            id: prof.id,
            label: prof.name,
            iconPreset: prof.icon || defaultIconForProfile(prof.kind),
          })
        }
        onClick={() => {
          if (suppressClickRef.current) return;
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
              label: t("在新分栏打开"),
              run: () =>
                onOpenProfileTab(prof, undefined, { openInNewSplit: true }),
            },
            {
              label: `${t("wb.editConnection")}…`,
              separatorBefore: true,
              run: () => onOpenConnModal({ initial: prof }),
            },
            {
              label: t("复制连接"),
              run: () => void onDuplicateProfile(prof),
            },
          ];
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
