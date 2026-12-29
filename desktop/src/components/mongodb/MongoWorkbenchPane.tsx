import React, { useCallback, useEffect, useMemo, useState } from "react";
import {
  AlertTriangle,
  Database,
  Loader2,
  Pin,
  Plus,
  RefreshCw,
  Search,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionProfile, PluginStatusItem } from "../../types";
import { mountMongoDocsToFederatedSql } from "../filesql/federatedSqlBus";
import { WorkbenchSegmented } from "../common/WorkbenchControls";
import { pinIncidentEvidence } from "../incident/incidentPinboardStore";
import {
  MongoDocModals,
  MongoDocumentsResultView,
  type MongoEditorModalState,
} from "./MongoDocEditorModalAndGrid";
import {
  MongoAggregationPipelineView,
  MongoIndexManagerView,
} from "./MongoPipelineAndIndexViews";

interface MongoDbMeta {
  sizeOnDisk?: number;
  empty?: boolean;
}

interface MongoColMeta {
  type?: string;
  count?: number;
  size?: number;
}

function formatCompactBytes(bytes?: number): string {
  if (typeof bytes !== "number" || !Number.isFinite(bytes) || bytes <= 0) {
    return "";
  }
  if (bytes < 1024) return `${bytes}B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(0)}K`;
  if (bytes < 1024 * 1024 * 1024) {
    return `${(bytes / (1024 * 1024)).toFixed(1)}M`;
  }
  return `${(bytes / (1024 * 1024 * 1024)).toFixed(1)}G`;
}

function unpackMongoDatabases(raw: unknown): {
  names: string[];
  meta: Record<string, MongoDbMeta>;
} {
  const list = Array.isArray(raw)
    ? raw
    : typeof raw === "object" &&
      raw !== null &&
      Array.isArray((raw as { databases?: unknown[] }).databases)
    ? (raw as { databases: unknown[] }).databases
    : [];
  const names: string[] = [];
  const meta: Record<string, MongoDbMeta> = {};
  const seen = new Set<string>();
  for (const item of list) {
    if (typeof item === "string") {
      const n = item.trim();
      if (n && !seen.has(n)) {
        seen.add(n);
        names.push(n);
      }
    } else if (typeof item === "object" && item !== null) {
      const rec = item as Record<string, unknown>;
      const n = typeof rec.name === "string" ? rec.name.trim() : "";
      if (n && !seen.has(n)) {
        seen.add(n);
        names.push(n);
        meta[n] = {
          sizeOnDisk:
            typeof rec.sizeOnDisk === "number" ? rec.sizeOnDisk : undefined,
          empty: typeof rec.empty === "boolean" ? rec.empty : undefined,
        };
      }
    }
  }
  return { names, meta };
}

function unpackMongoCollections(raw: unknown): {
  names: string[];
  meta: Record<string, MongoColMeta>;
} {
  const list = Array.isArray(raw)
    ? raw
    : typeof raw === "object" &&
      raw !== null &&
      Array.isArray((raw as { collections?: unknown[] }).collections)
    ? (raw as { collections: unknown[] }).collections
    : [];
  const names: string[] = [];
  const meta: Record<string, MongoColMeta> = {};
  const seen = new Set<string>();
  for (const item of list) {
    if (typeof item === "string") {
      const n = item.trim();
      if (n && !seen.has(n)) {
        seen.add(n);
        names.push(n);
      }
    } else if (typeof item === "object" && item !== null) {
      const rec = item as Record<string, unknown>;
      const n = typeof rec.name === "string" ? rec.name.trim() : "";
      if (n && !seen.has(n)) {
        seen.add(n);
        names.push(n);
        meta[n] = {
          type: typeof rec.type === "string" ? rec.type : undefined,
          count: typeof rec.count === "number" ? rec.count : undefined,
          size: typeof rec.size === "number" ? rec.size : undefined,
        };
      }
    }
  }
  return { names, meta };
}

export const MongoWorkbenchPane: React.FC<{
  profile: ConnectionProfile;
  plugins?: PluginStatusItem[];
  onOpenPlugins?: () => void;
  onToast: (msg: string) => void;
}> = ({ profile, plugins = [], onOpenPlugins, onToast }) => {
  const { t } = useI18n();
  const [databases, setDatabases] = useState<string[]>(
    profile.database ? [profile.database] : ["admin", "test"]
  );
  const [dbMetaByName, setDbMetaByName] = useState<
    Record<string, MongoDbMeta>
  >({});
  const [activeDb, setActiveDb] = useState<string>(profile.database || "test");
  const [collections, setCollections] = useState<string[]>([]);
  const [colMetaByName, setColMetaByName] = useState<
    Record<string, MongoColMeta>
  >({});
  const [activeCol, setActiveCol] = useState<string>("");

  const [mainTab, setMainTab] = useState<"docs" | "agg" | "indexes">("docs");
  const [viewMode, setViewMode] = useState<"tree" | "table">("tree");
  const [filterJson, setFilterJson] = useState("{}");
  const [sortJson, setSortJson] = useState('{"_id": -1}');
  const [projJson, setProjJson] = useState("{}");
  const [docs, setDocs] = useState<Array<Record<string, unknown>>>([]);
  const [totalCount, setTotalCount] = useState<number | null>(null);
  const [loading, setLoading] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  const [editorModal, setEditorModal] = useState<MongoEditorModalState | null>(
    null
  );
  const [deleteDocId, setDeleteDocId] = useState<unknown>(null);

  const mongoPluginMissing = useMemo(() => {
    if (plugins.length === 0) return false;
    const hit = plugins.find((p) => /mongo/i.test(p.id));
    return hit ? !hit.installed : false;
  }, [plugins]);

  const loadDatabasesAndCols = useCallback(async () => {
    setErr(null);
    try {
      const dbRes = await Backend.mongoExecute<unknown>({
        profileId: profile.id,
        op: "listDatabases",
      });
      const { names: dbList, meta: dbMeta } = unpackMongoDatabases(dbRes);
      if (dbList.length > 0) {
        setDatabases(dbList);
        setDbMetaByName(dbMeta);
        const chosenDb = dbList.includes(activeDb) ? activeDb : dbList[0];
        setActiveDb(chosenDb);
        const colRes = await Backend.mongoExecute<unknown>({
          profileId: profile.id,
          op: "listCollections",
          params: { db: chosenDb },
        });
        const { names: colList, meta: colMeta } =
          unpackMongoCollections(colRes);
        setCollections(colList);
        setColMetaByName(colMeta);
        if (colList.length > 0 && !colList.includes(activeCol)) {
          setActiveCol(colList[0]);
        } else if (colList.length === 0) {
          setActiveCol("");
        }
      }
    } catch (e) {
      setErr(String(e));
    }
  }, [profile.id, activeDb, activeCol]);

  const runFind = useCallback(async () => {
    if (!activeDb || !activeCol) return;
    setLoading(true);
    setErr(null);
    try {
      const filter = filterJson.trim() ? JSON.parse(filterJson) : {};
      const sort = sortJson.trim() ? JSON.parse(sortJson) : {};
      const projection = projJson.trim() ? JSON.parse(projJson) : {};
      const res = await Backend.mongoExecute<
        | {
            documents?: Array<Record<string, unknown>>;
            totalCount?: number;
          }
        | Array<Record<string, unknown>>
      >({
        profileId: profile.id,
        op: "find",
        params: {
          db: activeDb,
          collection: activeCol,
          filter,
          sort,
          projection,
          limit: 100,
        },
      });
      if (Array.isArray(res)) {
        setDocs(res);
        setTotalCount(res.length);
      } else {
        const list = Array.isArray(res?.documents) ? res.documents : [];
        setDocs(list);
        setTotalCount(
          typeof res?.totalCount === "number" ? res.totalCount : list.length
        );
      }
    } catch (e) {
      setErr(String(e));
    } finally {
      setLoading(false);
    }
  }, [profile.id, activeDb, activeCol, filterJson, sortJson, projJson]);

  useEffect(() => {
    void loadDatabasesAndCols();
  }, [profile.id]);

  useEffect(() => {
    if (activeDb && activeCol && mainTab === "docs") {
      void runFind();
    }
  }, [activeDb, activeCol, mainTab]);

  const flattenedColumns = useMemo(() => {
    const set = new Set<string>();
    for (const d of docs.slice(0, 50)) {
      for (const k of Object.keys(d)) set.add(k);
    }
    return Array.from(set);
  }, [docs]);

  return (
    <div
      style={{
        flex: 1,
        minWidth: 0,
        minHeight: 0,
        display: "flex",
        flexDirection: "column",
        background: "var(--fs-surface)",
      }}
    >
      {mongoPluginMissing && (
        <div
          style={{
            padding: "6px 12px",
            background: "rgba(243, 156, 117, 0.16)",
            borderBottom: "1px solid var(--fs-edge)",
            display: "flex",
            alignItems: "center",
            gap: 8,
            fontSize: 11.5,
          }}
        >
          <AlertTriangle size={13} color="var(--fs-warning)" />
          <span>{t("mongo.pluginMissingBanner")}</span>
          <div style={{ flex: 1 }} />
          {onOpenPlugins && (
            <button
              type="button"
              className="fs-btn compact"
              onClick={onOpenPlugins}
            >
              {t("mongo.openPluginCenter")}
            </button>
          )}
        </div>
      )}

      <div style={{ flex: 1, minHeight: 0, display: "flex" }}>
        {/* Left Database / Collection Sidebar */}
        <div
          style={{
            width: 210,
            borderRight: "1px solid var(--fs-track)",
            background: "var(--fs-listing)",
            display: "flex",
            flexDirection: "column",
            minHeight: 0,
          }}
        >
          <div
            style={{
              padding: "8px 10px",
              borderBottom: "1px solid var(--fs-track)",
              display: "flex",
              alignItems: "center",
              justifyContent: "space-between",
            }}
          >
            <strong style={{ fontSize: 11.5 }}>{t("mongo.collectionsTitle")}</strong>
            <button
              type="button"
              className="fs-btn-icon sm"
              onClick={() => void loadDatabasesAndCols()}
            >
              <RefreshCw size={11} />
            </button>
          </div>
          <div style={{ flex: 1, overflowY: "auto", padding: 6 }}>
            {databases.map((db) => {
              const szLabel = formatCompactBytes(dbMetaByName[db]?.sizeOnDisk);
              return (
                <div key={db} style={{ marginBottom: 6 }}>
                  <button
                    type="button"
                    className="fs-btn compact"
                    style={{
                      width: "100%",
                      justifyContent: "flex-start",
                      fontWeight: db === activeDb ? 700 : 500,
                    }}
                    onClick={async () => {
                      setActiveDb(db);
                      try {
                        const colRes = await Backend.mongoExecute<unknown>({
                          profileId: profile.id,
                          op: "listCollections",
                          params: { db },
                        });
                        const { names: list, meta } =
                          unpackMongoCollections(colRes);
                        setCollections(list);
                        setColMetaByName(meta);
                        setActiveCol(list[0] || "");
                        if (list.length === 0) {
                          setDocs([]);
                          setTotalCount(null);
                        }
                      } catch (e) {
                        setCollections([]);
                        setColMetaByName({});
                        setActiveCol("");
                        setErr(String(e));
                      }
                    }}
                  >
                    <Database size={11} />
                    <span
                      style={{
                        flex: 1,
                        textAlign: "left",
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      {db}
                    </span>
                    {szLabel && (
                      <span
                        className="fs-mono"
                        style={{ fontSize: 9.5, color: "var(--fs-muted)" }}
                      >
                        {szLabel}
                      </span>
                    )}
                  </button>
                  {db === activeDb && (
                    <div
                      style={{
                        paddingLeft: 12,
                        marginTop: 3,
                        display: "flex",
                        flexDirection: "column",
                        gap: 2,
                      }}
                    >
                      {collections.map((col) => {
                        const cm = colMetaByName[col];
                        const badgeText =
                          cm?.type === "view"
                            ? "view"
                            : typeof cm?.count === "number"
                            ? String(cm.count)
                            : "";
                        return (
                          <button
                            key={col}
                            type="button"
                            className={`fs-pill ${col === activeCol ? "active" : ""}`}
                            style={{
                              textAlign: "left",
                              justifyContent: "space-between",
                              gap: 4,
                            }}
                            onClick={() => setActiveCol(col)}
                          >
                            <span
                              style={{
                                overflow: "hidden",
                                textOverflow: "ellipsis",
                                whiteSpace: "nowrap",
                              }}
                            >
                              {col}
                            </span>
                            {badgeText && (
                              <span
                                className="fs-mono"
                                style={{
                                  fontSize: 9.5,
                                  color: "var(--fs-muted)",
                                  flexShrink: 0,
                                }}
                              >
                                {badgeText}
                              </span>
                            )}
                          </button>
                        );
                      })}
                    </div>
                  )}
                </div>
              );
            })}
          </div>
        </div>

        {/* Right Main Area */}
        <div style={{ flex: 1, minWidth: 0, minHeight: 0, display: "flex", flexDirection: "column" }}>
          <div
            style={{
              height: 37,
              minHeight: 37,
              padding: "0 10px",
              borderBottom: "1px solid var(--fs-track)",
              display: "flex",
              alignItems: "center",
              gap: 8,
            }}
          >
            <strong className="fs-mono" style={{ fontSize: 12 }}>
              {activeDb}.{activeCol || "—"}
            </strong>
            <WorkbenchSegmented
              value={mainTab}
              onChange={setMainTab}
              options={[
                { value: "docs", label: t("mongo.docsTab") },
                { value: "agg", label: t("mongo.aggTab") },
                { value: "indexes", label: t("mongo.indexesTab") },
              ]}
            />
            <div style={{ flex: 1 }} />
            {typeof totalCount === "number" && mainTab === "docs" && activeCol && (
              <span
                className="fs-mono"
                style={{ fontSize: 11, color: "var(--fs-muted)" }}
              >
                {docs.length}/{totalCount}
              </span>
            )}
            <button
              type="button"
              className="fs-btn compact"
              disabled={!activeCol}
              title={t("inc.pinBtn")}
              onClick={() => {
                const title = `MongoDB ${activeDb}.${activeCol || "query"}`;
                const sampleJson = JSON.stringify(
                  docs.slice(0, 10),
                  null,
                  2
                ).slice(0, 2400);
                pinIncidentEvidence({
                  kind: "sql",
                  title,
                  sourceLabel: `MongoDB / ${profile.name} (${activeDb}.${activeCol})`,
                  content: `Filter: ${filterJson}\nSort: ${sortJson}\nProjection: ${projJson}\nLoaded: ${docs.length}${
                    typeof totalCount === "number" ? ` / ${totalCount}` : ""
                  }\n\nSample Documents:\n${sampleJson}`,
                  tags: ["mongodb", activeDb, activeCol].filter(Boolean),
                });
                onToast(t("inc.pinnedToast", title));
              }}
            >
              <Pin size={11} />
              <span>{t("inc.pinBtn")}</span>
            </button>
            {mainTab === "docs" && (
              <>
                <WorkbenchSegmented
                  value={viewMode}
                  onChange={setViewMode}
                  options={[
                    { value: "tree", label: t("mongo.treeView") },
                    { value: "table", label: t("mongo.tableView") },
                  ]}
                />
                <button
                  type="button"
                  className="fs-btn fs-btn-primary compact"
                  disabled={!activeCol}
                  onClick={() =>
                    setEditorModal({
                      isNew: true,
                      jsonText: "{\n  \n}",
                    })
                  }
                >
                  <Plus size={11} />
                  <span>{t("mongo.insertDoc")}</span>
                </button>
                {docs.length > 0 && (
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={() =>
                      void mountMongoDocsToFederatedSql({
                        collectionName: activeCol,
                        databaseName: activeDb,
                        docsJson: JSON.stringify(docs),
                        onToast,
                      }).catch((e) => onToast(String(e)))
                    }
                  >
                    <Database size={11} />
                    <span>{t("送入联邦 SQL (DuckDB)")}</span>
                  </button>
                )}
              </>
            )}
          </div>

          {err && (
            <div style={{ padding: "5px 10px", color: "var(--fs-error)", fontSize: 11.5 }}>
              {err}
            </div>
          )}

          {mainTab === "agg" ? (
            <MongoAggregationPipelineView
              profileId={profile.id}
              database={activeDb}
              collection={activeCol}
              onToast={onToast}
            />
          ) : mainTab === "indexes" ? (
            <MongoIndexManagerView
              profileId={profile.id}
              database={activeDb}
              collection={activeCol}
              onToast={onToast}
            />
          ) : (
            <>
              {/* EJSON Filter / Sort / Projection Bar */}
              <div
                style={{
                  display: "grid",
                  gridTemplateColumns: "2fr 1fr 1fr auto",
                  gap: 6,
                  padding: 8,
                  borderBottom: "1px solid var(--fs-track)",
                  background: "var(--fs-listing)",
                }}
              >
                <input
                  className="fs-input fs-mono"
                  placeholder={t("mongo.filterPlaceholder")}
                  value={filterJson}
                  onChange={(e) => setFilterJson(e.target.value)}
                />
                <input
                  className="fs-input fs-mono"
                  placeholder={t("mongo.sortPlaceholder")}
                  value={sortJson}
                  onChange={(e) => setSortJson(e.target.value)}
                />
                <input
                  className="fs-input fs-mono"
                  placeholder={t("mongo.projPlaceholder")}
                  value={projJson}
                  onChange={(e) => setProjJson(e.target.value)}
                />
                <button
                  type="button"
                  className="fs-btn fs-btn-primary compact"
                  disabled={loading || !activeCol}
                  onClick={() => void runFind()}
                >
                  {loading ? (
                    <Loader2 size={11} className="fs-spin" />
                  ) : (
                    <Search size={11} />
                  )}
                  <span>{t("mongo.queryBtn")}</span>
                </button>
              </div>

              <div style={{ flex: 1, minHeight: 0, overflow: "auto", padding: 8 }}>
                <MongoDocumentsResultView
                  viewMode={viewMode}
                  docs={docs}
                  flattenedColumns={flattenedColumns}
                  onEditDoc={(doc) =>
                    setEditorModal({
                      isNew: false,
                      idValue: doc._id,
                      jsonText: JSON.stringify(doc, null, 2),
                    })
                  }
                  onRequestDeleteId={setDeleteDocId}
                />
              </div>
            </>
          )}
        </div>
      </div>

      <MongoDocModals
        profileId={profile.id}
        activeDb={activeDb}
        activeCol={activeCol}
        editorModal={editorModal}
        onSetEditorModal={setEditorModal}
        deleteDocId={deleteDocId}
        onSetDeleteDocId={setDeleteDocId}
        onSavedOrDeleted={() => void runFind()}
        onToast={onToast}
      />
    </div>
  );
};
