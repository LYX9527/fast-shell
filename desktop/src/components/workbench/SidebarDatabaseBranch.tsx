import React from "react";
import {
  ChevronDown,
  ChevronRight,
  Database,
  Eye,
  Table as TableIcon,
} from "lucide-react";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  DbObjectEntry,
  WorkspaceTab,
} from "../../types";
import type {
  DbTabCatalogState,
  WorkbenchContextMenuState,
} from "./workbenchHelpers";
import { SidebarDbExtendedFolders } from "./SidebarDbExtendedFolders";

export interface SidebarDatabaseBranchProps {
  profile: ConnectionProfile;
  depth: number;
  openDbTab: WorkspaceTab;
  dbCatalog: DbTabCatalogState;
  inspectedDbObject: DbObjectEntry | null;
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
  onActivateTab: (tab: WorkspaceTab) => void;
  onSetDbCatalogByTab: React.Dispatch<
    React.SetStateAction<Record<string, DbTabCatalogState>>
  >;
  onSelectDbObjectForInspector: (
    tabId: string,
    sessionId: number | null,
    obj: DbObjectEntry | null
  ) => Promise<void>;
  onSetCtxMenu: (menu: WorkbenchContextMenuState | null) => void;
}

/**
 * 1:1 Inline Multi-Database Object Tree (`DatabaseConnectionBranches` in DatabaseWorkspaceViews.swift:304-420)
 */
export const SidebarDatabaseBranch: React.FC<SidebarDatabaseBranchProps> = ({
  profile,
  depth,
  openDbTab,
  dbCatalog,
  inspectedDbObject,
  expandedDatabases,
  onSetExpandedDatabases,
  foldedObjectFolders,
  onSetFoldedObjectFolders,
  dbObjectFilter,
  onSetDbObjectFilter,
  onActivateTab,
  onSetDbCatalogByTab,
  onSelectDbObjectForInspector,
  onSetCtxMenu,
}) => {
  const { t } = useI18n();

  if (!dbCatalog.session) return null;

  const databaseNames = (
    profile.engine === "sqlite"
      ? [dbCatalog.session.database || "main"]
      : dbCatalog.databases.length > 0
      ? dbCatalog.databases
      : [dbCatalog.session.database]
  ).filter(Boolean);

  return (
    <>
      {databaseNames.map((dbName) => {
        const dbKey = `${profile.id}::${dbName}`;
        const dbExpanded =
          profile.engine === "sqlite" || Boolean(expandedDatabases[dbKey]);
        const dbObjs = dbCatalog.objectsByDb[dbName] || [];
        const filterTerm = (dbObjectFilter[dbKey] || "").trim().toLowerCase();
        const visibleObjs = filterTerm
          ? dbObjs.filter((o) => o.name.toLowerCase().includes(filterTerm))
          : dbObjs;
        const tables = visibleObjs.filter(
          (o) => !o.objectType.toUpperCase().includes("VIEW")
        );
        const views = visibleObjs.filter((o) =>
          o.objectType.toUpperCase().includes("VIEW")
        );
        const tablesFolded = Boolean(foldedObjectFolders[`${dbKey}::tables`]);
        const viewsFolded = Boolean(foldedObjectFolders[`${dbKey}::views`]);

        const toggleExpandDatabase = () => {
          const nextState = !dbExpanded;
          onSetExpandedDatabases((prev) => ({
            ...prev,
            [dbKey]: nextState,
          }));
          onActivateTab(openDbTab);
          if (nextState && profile.engine !== "sqlite") {
            onSetDbCatalogByTab((prev) => ({
              ...prev,
              [openDbTab.id]: {
                ...prev[openDbTab.id],
                switchDatabase: { database: dbName, nonce: Date.now() },
              },
            }));
          }
        };

        return (
          <React.Fragment key={dbKey}>
            {/* Sticky Database Catalog Row */}
            <div
              className={`fs-tree-row ${
                dbCatalog.session?.database === dbName ? "selected" : ""
              }`}
              style={{
                paddingLeft: 18 + depth * 12,
                position: "sticky",
                top: 0,
                zIndex: 2,
                background:
                  dbCatalog.session?.database === dbName
                    ? "var(--fs-selected)"
                    : "var(--fs-listing)",
              }}
              onClick={toggleExpandDatabase}
              onContextMenu={(e) => {
                e.preventDefault();
                e.stopPropagation();
                onSetCtxMenu({
                  x: e.clientX,
                  y: e.clientY,
                  items: [
                    {
                      label: t("打开数据库"),
                      run: toggleExpandDatabase,
                    },
                    {
                      label: t("db.newTableModalBtn"),
                      run: () => {
                        onActivateTab(openDbTab);
                        onSetDbCatalogByTab((prev) => ({
                          ...prev,
                          [openDbTab.id]: {
                            ...prev[openDbTab.id],
                            switchDatabase: {
                              database: dbName,
                              nonce: Date.now(),
                            },
                            action: {
                              kind: "newTable",
                              nonce: Date.now(),
                            },
                          },
                        }));
                      },
                    },
                    ...(profile.engine !== "sqlite"
                      ? [
                          {
                            label: t("db.editDatabase"),
                            separatorBefore: true,
                            run: () => {
                              onActivateTab(openDbTab);
                              onSetDbCatalogByTab((prev) => ({
                                ...prev,
                                [openDbTab.id]: {
                                  ...prev[openDbTab.id],
                                  action: {
                                    kind: "editDb" as const,
                                    payload: dbName,
                                    nonce: Date.now(),
                                  },
                                },
                              }));
                            },
                          },
                          {
                            label: t("db.dropDatabase"),
                            danger: true,
                            run: () => {
                              onActivateTab(openDbTab);
                              onSetDbCatalogByTab((prev) => ({
                                ...prev,
                                [openDbTab.id]: {
                                  ...prev[openDbTab.id],
                                  action: {
                                    kind: "dropDb" as const,
                                    payload: dbName,
                                    nonce: Date.now(),
                                  },
                                },
                              }));
                            },
                          },
                        ]
                      : []),
                  ],
                });
              }}
            >
              {dbExpanded ? (
                <ChevronDown size={11} color="var(--fs-muted)" />
              ) : (
                <ChevronRight size={11} color="var(--fs-muted)" />
              )}
              <Database size={12} color="var(--fs-good)" />
              <span
                style={{
                  flex: 1,
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                }}
              >
                {dbName}
              </span>
            </div>

            {dbExpanded && (
              <>
                {(dbObjs.length >= 8 || filterTerm.length > 0) && (
                  <div
                    style={{
                      paddingLeft: 32 + depth * 12,
                      paddingRight: 4,
                      margin: "2px 0",
                    }}
                  >
                    <input
                      className="fs-input"
                      style={{
                        height: 22,
                        fontSize: 11,
                        background: "var(--fs-surface)",
                      }}
                      placeholder={t("筛选表或视图…")}
                      value={dbObjectFilter[dbKey] || ""}
                      onChange={(e) =>
                        onSetDbObjectFilter((prev) => ({
                          ...prev,
                          [dbKey]: e.target.value,
                        }))
                      }
                    />
                  </div>
                )}

                {/* 表 Folder */}
                <div
                  className="fs-tree-group"
                  style={{ paddingLeft: 30 + depth * 12 }}
                  onClick={() =>
                    onSetFoldedObjectFolders((prev) => ({
                      ...prev,
                      [`${dbKey}::tables`]: !tablesFolded,
                    }))
                  }
                >
                  {!tablesFolded ? (
                    <ChevronDown size={10} />
                  ) : (
                    <ChevronRight size={10} />
                  )}
                  <TableIcon size={11} color="var(--fs-accent)" />
                  <span>{t("db.tablesFolder")}</span>
                  <span className="fs-tree-count">{tables.length}</span>
                </div>

                {!tablesFolded &&
                  tables.map((tbl) => {
                    const qualifiedName = tbl.schema
                      ? `${tbl.schema}.${tbl.name}`
                      : tbl.name;
                    const dispatchTableAction = (
                      kind:
                        | "designTable"
                        | "addColumn"
                        | "renameTable"
                        | "duplicateTable"
                        | "truncateTable"
                        | "dropTable"
                    ) => {
                      onActivateTab(openDbTab);
                      onSetDbCatalogByTab((prev) => ({
                        ...prev,
                        [openDbTab.id]: {
                          ...prev[openDbTab.id],
                          action: {
                            kind,
                            payload: qualifiedName,
                            nonce: Date.now(),
                          },
                        },
                      }));
                    };

                    return (
                      <div
                        key={`${dbKey}-t-${tbl.handle}-${tbl.name}`}
                        className={`fs-tree-row ${
                          inspectedDbObject?.name === tbl.name &&
                          dbCatalog.session?.database === dbName
                            ? "selected"
                            : ""
                        }`}
                        style={{ paddingLeft: 44 + depth * 12 }}
                        onClick={() => {
                          onActivateTab(openDbTab);
                          if (dbCatalog.session) {
                            void onSelectDbObjectForInspector(
                              openDbTab.id,
                              dbCatalog.session.sessionId,
                              tbl
                            );
                          }
                        }}
                        onDoubleClick={() => {
                          onActivateTab(openDbTab);
                          onSetDbCatalogByTab((prev) => ({
                            ...prev,
                            [openDbTab.id]: {
                              ...prev[openDbTab.id],
                              openObject: {
                                database: dbName,
                                object: tbl,
                                nonce: Date.now(),
                              },
                            },
                          }));
                        }}
                        onContextMenu={(e) => {
                          e.preventDefault();
                          e.stopPropagation();
                          onSetCtxMenu({
                            x: e.clientX,
                            y: e.clientY,
                            items: [
                              {
                                label: t("打开数据表"),
                                run: () => {
                                  onActivateTab(openDbTab);
                                  onSetDbCatalogByTab((prev) => ({
                                    ...prev,
                                    [openDbTab.id]: {
                                      ...prev[openDbTab.id],
                                      openObject: {
                                        database: dbName,
                                        object: tbl,
                                        nonce: Date.now(),
                                      },
                                    },
                                  }));
                                },
                              },
                              {
                                label: t("db.designTableMenu"),
                                run: () => dispatchTableAction("designTable"),
                              },
                              {
                                label: t("新增字段…"),
                                separatorBefore: true,
                                run: () => dispatchTableAction("addColumn"),
                              },
                              {
                                label: t("重命名表…"),
                                run: () => dispatchTableAction("renameTable"),
                              },
                              {
                                label: t("复制数据表…"),
                                run: () =>
                                  dispatchTableAction("duplicateTable"),
                              },
                              {
                                label: t("清空表数据…"),
                                danger: true,
                                separatorBefore: true,
                                run: () => dispatchTableAction("truncateTable"),
                              },
                              {
                                label: t("删除表…"),
                                danger: true,
                                run: () => dispatchTableAction("dropTable"),
                              },
                            ],
                          });
                        }}
                      >
                        <TableIcon size={11} color="var(--fs-accent)" />
                        <span
                          style={{
                            flex: 1,
                            overflow: "hidden",
                            textOverflow: "ellipsis",
                            whiteSpace: "nowrap",
                          }}
                        >
                          {tbl.name}
                        </span>
                      </div>
                    );
                  })}

                {/* 视图 Folder */}
                {views.length > 0 && (
                  <>
                    <div
                      className="fs-tree-group"
                      style={{ paddingLeft: 30 + depth * 12 }}
                      onClick={() =>
                        onSetFoldedObjectFolders((prev) => ({
                          ...prev,
                          [`${dbKey}::views`]: !viewsFolded,
                        }))
                      }
                    >
                      {!viewsFolded ? (
                        <ChevronDown size={10} />
                      ) : (
                        <ChevronRight size={10} />
                      )}
                      <Eye size={11} color="var(--fs-info)" />
                      <span>{t("db.viewsFolder")}</span>
                      <span className="fs-tree-count">{views.length}</span>
                    </div>
                    {!viewsFolded &&
                      views.map((vw) => (
                        <div
                          key={`${dbKey}-v-${vw.handle}-${vw.name}`}
                          className="fs-tree-row"
                          style={{ paddingLeft: 44 + depth * 12 }}
                          onDoubleClick={() => {
                            onActivateTab(openDbTab);
                            onSetDbCatalogByTab((prev) => ({
                              ...prev,
                              [openDbTab.id]: {
                                ...prev[openDbTab.id],
                                openObject: {
                                  database: dbName,
                                  object: vw,
                                  nonce: Date.now(),
                                },
                              },
                            }));
                          }}
                        >
                          <Eye size={11} color="var(--fs-info)" />
                          <span
                            style={{
                              flex: 1,
                              overflow: "hidden",
                              textOverflow: "ellipsis",
                              whiteSpace: "nowrap",
                            }}
                          >
                            {vw.name}
                          </span>
                        </div>
                      ))}
                  </>
                )}

                {dbCatalog.session && (
                  <SidebarDbExtendedFolders
                    profile={profile}
                    dbName={dbName}
                    dbKey={dbKey}
                    depth={depth}
                    sessionId={dbCatalog.session.sessionId}
                    filterTerm={filterTerm}
                    openDbTab={openDbTab}
                    foldedObjectFolders={foldedObjectFolders}
                    onSetFoldedObjectFolders={onSetFoldedObjectFolders}
                    onActivateTab={onActivateTab}
                    onSetDbCatalogByTab={onSetDbCatalogByTab}
                    onSetCtxMenu={onSetCtxMenu}
                  />
                )}
              </>
            )}
          </React.Fragment>
        );
      })}
    </>
  );
};
