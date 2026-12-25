import React, { useEffect, useState } from "react";
import {
  Bookmark,
  ChevronDown,
  ChevronRight,
  Code2,
  Hash,
  Layers,
  Zap,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  DbExtendedObjectItem,
  DbExtendedObjectKind,
  DbSavedQueryItem,
  WorkspaceTab,
} from "../../types";
import { loadSavedQueries } from "../database/dbQueryStorage";
import type {
  DbTabCatalogState,
  WorkbenchContextMenuState,
} from "./workbenchHelpers";

const EXTENDED_SPECS: Array<{
  kind: DbExtendedObjectKind;
  labelKey: string;
  icon: React.ReactNode;
}> = [
  {
    kind: "functions",
    labelKey: "db.functionsFolder",
    icon: <Code2 size={11} color="var(--fs-accent)" />,
  },
  {
    kind: "procedures",
    labelKey: "db.proceduresFolder",
    icon: <Code2 size={11} color="var(--fs-copper, #F39C75)" />,
  },
  {
    kind: "triggers",
    labelKey: "db.triggersFolder",
    icon: <Zap size={11} color="var(--fs-warning)" />,
  },
  {
    kind: "sequences",
    labelKey: "db.sequencesFolder",
    icon: <Hash size={11} color="var(--fs-info)" />,
  },
  {
    kind: "matviews",
    labelKey: "db.matViewsFolder",
    icon: <Layers size={11} color="var(--fs-good)" />,
  },
];

export const SidebarDbExtendedFolders: React.FC<{
  profile: ConnectionProfile;
  dbName: string;
  dbKey: string;
  depth: number;
  sessionId: number;
  filterTerm: string;
  openDbTab: WorkspaceTab;
  foldedObjectFolders: Record<string, boolean>;
  onSetFoldedObjectFolders: React.Dispatch<
    React.SetStateAction<Record<string, boolean>>
  >;
  onActivateTab: (tab: WorkspaceTab) => void;
  onSetDbCatalogByTab: React.Dispatch<
    React.SetStateAction<Record<string, DbTabCatalogState>>
  >;
  onSetCtxMenu: (menu: WorkbenchContextMenuState | null) => void;
}> = ({
  profile,
  dbName,
  dbKey,
  depth,
  sessionId,
  filterTerm,
  openDbTab,
  foldedObjectFolders,
  onSetFoldedObjectFolders,
  onActivateTab,
  onSetDbCatalogByTab,
  onSetCtxMenu,
}) => {
  const { t } = useI18n();
  const [savedQueries, setSavedQueries] = useState<DbSavedQueryItem[]>([]);
  const [extObjects, setExtObjects] = useState<
    Record<string, DbExtendedObjectItem[]>
  >({});

  const queriesKey = `${dbKey}::queries`;
  const queriesOpen = !foldedObjectFolders[queriesKey];

  useEffect(() => {
    void loadSavedQueries().then((list) => {
      setSavedQueries(
        list.filter(
          (q) =>
            (!q.profileId || q.profileId === profile.id) &&
            (!q.database || q.database === dbName)
        )
      );
    });
  }, [profile.id, dbName]);

  const loadExtendedKind = async (
    kind: DbExtendedObjectKind,
    refreshMatView?: string
  ) => {
    try {
      const rows = await Backend.dbListExtendedObjects({
        profileId: profile.id,
        sessionId,
        database: dbName,
        kind,
        refreshMatView: refreshMatView ?? null,
      });
      setExtObjects((prev) => ({ ...prev, [kind]: rows }));
    } catch {
      setExtObjects((prev) => ({ ...prev, [kind]: prev[kind] || [] }));
    }
  };

  const openSqlSnippetInTab = (title: string, sql: string) => {
    onActivateTab(openDbTab);
    onSetDbCatalogByTab((prev) => ({
      ...prev,
      [openDbTab.id]: {
        ...prev[openDbTab.id],
        action: {
          kind: "openSavedQuery",
          payload: sql,
          fieldHint: title,
          nonce: Date.now(),
        },
      },
    }));
  };

  const visibleQueries = filterTerm
    ? savedQueries.filter((q) => q.name.toLowerCase().includes(filterTerm))
    : savedQueries;

  return (
    <>
      {/* Queries (Saved Queries) Folder */}
      <div
        className="fs-tree-group"
        style={{ paddingLeft: 30 + depth * 12 }}
        onClick={() =>
          onSetFoldedObjectFolders((prev) => ({
            ...prev,
            [queriesKey]: !prev[queriesKey],
          }))
        }
      >
        {queriesOpen ? <ChevronDown size={10} /> : <ChevronRight size={10} />}
        <Bookmark size={11} color="var(--fs-accent)" />
        <span>{t("db.savedQueriesFolder")}</span>
        <span className="fs-tree-count">{visibleQueries.length}</span>
      </div>

      {queriesOpen &&
        visibleQueries.map((sq) => (
          <div
            key={sq.id}
            className="fs-tree-row"
            style={{ paddingLeft: 44 + depth * 12 }}
            onClick={() => openSqlSnippetInTab(sq.name, sq.sql)}
          >
            <Bookmark size={11} color="var(--fs-accent)" />
            <span
              style={{
                flex: 1,
                overflow: "hidden",
                textOverflow: "ellipsis",
                whiteSpace: "nowrap",
              }}
            >
              {sq.name}
            </span>
          </div>
        ))}

      {/* Extended Object Folders (Functions, Procedures, Triggers, Sequences, MatViews) */}
      {profile.engine !== "sqlite" &&
        EXTENDED_SPECS.map((spec) => {
          const folderKey = `${dbKey}::ext::${spec.kind}`;
          const isOpen = Boolean(foldedObjectFolders[folderKey]);
          const list = (extObjects[spec.kind] || []).filter(
            (item) =>
              !filterTerm || item.name.toLowerCase().includes(filterTerm)
          );

          return (
            <React.Fragment key={spec.kind}>
              <div
                className="fs-tree-group"
                style={{ paddingLeft: 30 + depth * 12 }}
                onClick={() => {
                  const nextOpen = !isOpen;
                  onSetFoldedObjectFolders((prev) => ({
                    ...prev,
                    [folderKey]: nextOpen,
                  }));
                  if (nextOpen && !extObjects[spec.kind]) {
                    void loadExtendedKind(spec.kind);
                  }
                }}
              >
                {isOpen ? (
                  <ChevronDown size={10} />
                ) : (
                  <ChevronRight size={10} />
                )}
                {spec.icon}
                <span>{t(spec.labelKey)}</span>
                {extObjects[spec.kind] && (
                  <span className="fs-tree-count">{list.length}</span>
                )}
              </div>

              {isOpen &&
                list.map((obj) => (
                  <div
                    key={`${spec.kind}-${obj.schema}-${obj.name}`}
                    className="fs-tree-row"
                    style={{ paddingLeft: 44 + depth * 12 }}
                    onDoubleClick={() => {
                      const defSql =
                        obj.definition ||
                        `-- ${spec.kind.toUpperCase()}: ${
                          obj.schema ? `${obj.schema}.` : ""
                        }${obj.name}\nSELECT * FROM ${
                          obj.schema ? `${obj.schema}.` : ""
                        }${obj.name} LIMIT 100;`;
                      openSqlSnippetInTab(obj.name, defSql);
                    }}
                    onContextMenu={(e) => {
                      if (spec.kind !== "matviews") return;
                      e.preventDefault();
                      e.stopPropagation();
                      onSetCtxMenu({
                        x: e.clientX,
                        y: e.clientY,
                        title: obj.name,
                        items: [
                          {
                            label: t("db.refreshMatView"),
                            run: () =>
                              void loadExtendedKind(
                                "matviews",
                                obj.schema
                                  ? `${obj.schema}.${obj.name}`
                                  : obj.name
                              ),
                          },
                        ],
                      });
                    }}
                  >
                    {spec.icon}
                    <span
                      style={{
                        flex: 1,
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      {obj.name}
                    </span>
                  </div>
                ))}
            </React.Fragment>
          );
        })}
    </>
  );
};
