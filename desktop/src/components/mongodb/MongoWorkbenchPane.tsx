import React, { useCallback, useEffect, useMemo, useState } from "react";
import {
  AlertTriangle,
  Database,
  Loader2,
  Plus,
  RefreshCw,
  Search,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionProfile, PluginStatusItem } from "../../types";
import { mountMongoDocsToFederatedSql } from "../filesql/federatedSqlBus";
import { WorkbenchSegmented } from "../common/WorkbenchControls";
import {
  MongoDocModals,
  MongoDocumentsResultView,
  type MongoEditorModalState,
} from "./MongoDocEditorModalAndGrid";
import {
  MongoAggregationPipelineView,
  MongoIndexManagerView,
} from "./MongoPipelineAndIndexViews";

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
  const [activeDb, setActiveDb] = useState<string>(profile.database || "test");
  const [collections, setCollections] = useState<string[]>([]);
  const [activeCol, setActiveCol] = useState<string>("");

  const [mainTab, setMainTab] = useState<"docs" | "agg" | "indexes">("docs");
  const [viewMode, setViewMode] = useState<"tree" | "table">("tree");
  const [filterJson, setFilterJson] = useState("{}");
  const [sortJson, setSortJson] = useState('{"_id": -1}');
  const [projJson, setProjJson] = useState("{}");
  const [docs, setDocs] = useState<Array<Record<string, unknown>>>([]);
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
      const dbRes = await Backend.mongoExecute<{ databases?: string[] } | string[]>({
        profileId: profile.id,
        op: "listDatabases",
      });
      const dbList = Array.isArray(dbRes) ? dbRes : dbRes?.databases || [];
      if (dbList.length > 0) {
        setDatabases(dbList);
        const chosenDb = dbList.includes(activeDb) ? activeDb : dbList[0];
        setActiveDb(chosenDb);
        const colRes = await Backend.mongoExecute<{ collections?: string[] } | string[]>({
          profileId: profile.id,
          op: "listCollections",
          params: { database: chosenDb },
        });
        const colList = Array.isArray(colRes) ? colRes : colRes?.collections || [];
        setCollections(colList);
        if (colList.length > 0 && !colList.includes(activeCol)) {
          setActiveCol(colList[0]);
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
        { documents?: Array<Record<string, unknown>> } | Array<Record<string, unknown>>
      >({
        profileId: profile.id,
        op: "find",
        params: {
          database: activeDb,
          collection: activeCol,
          filter,
          sort,
          projection,
          limit: 100,
        },
      });
      setDocs(Array.isArray(res) ? res : res?.documents || []);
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
            {databases.map((db) => (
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
                    const colRes = await Backend.mongoExecute<
                      { collections?: string[] } | string[]
                    >({
                      profileId: profile.id,
                      op: "listCollections",
                      params: { database: db },
                    }).catch(() => []);
                    const list = Array.isArray(colRes)
                      ? colRes
                      : colRes?.collections || [];
                    setCollections(list);
                    if (list[0]) setActiveCol(list[0]);
                  }}
                >
                  <Database size={11} />
                  <span>{db}</span>
                </button>
                {db === activeDb && (
                  <div style={{ paddingLeft: 12, marginTop: 3, display: "flex", flexDirection: "column", gap: 2 }}>
                    {collections.map((col) => (
                      <button
                        key={col}
                        type="button"
                        className={`fs-pill ${col === activeCol ? "active" : ""}`}
                        style={{ textAlign: "left", justifyContent: "flex-start" }}
                        onClick={() => setActiveCol(col)}
                      >
                        {col}
                      </button>
                    ))}
                  </div>
                )}
              </div>
            ))}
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
                    <span>送入联邦 SQL (DuckDB)</span>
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
