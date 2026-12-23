import React, { useEffect, useMemo, useState } from "react";
import {
  Box,
  Cpu,
  Plus,
  RefreshCw,
  Search,
  Sparkles,
  Trash2,
  X,
} from "lucide-react";
import { Backend, callBackend } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionProfile } from "../../types";
import { WorkbenchConfirmAlert } from "../WorkbenchChrome";
import {
  buildExecutedRequestPreview,
  buildVectorTemplateJson,
  type ParsedDescribeMeta,
  parseDescribePayload,
  VDB_ENGINE_TITLES,
  VDB_METRIC_CHOICES,
  type VectorIndexInfo,
  type VectorInspectedCollection,
  type VectorPointRecord,
  type VectorSchemaFieldInfo,
} from "./vdbSchemaHelpers";
import {
  type VectorCreateModalState,
  VectorDbDisconnectedCard,
  VectorDbEmptyWorkspace,
  VectorDbModals,
  type VectorInsertModalState,
} from "./VectorDbModals";
import { VectorDbResultsGrid } from "./VectorDbResultsGrid";

export type {
  VectorIndexInfo,
  VectorInspectedCollection,
  VectorSchemaFieldInfo,
};

export const VectorDbWorkbenchPane: React.FC<{
  profile: ConnectionProfile;
  onInspectCollection?: (detail: VectorInspectedCollection | null) => void;
  onStatusMessage: (msg: string) => void;
}> = ({ profile, onInspectCollection, onStatusMessage }) => {
  const { t } = useI18n();
  const engineKey = (profile.engine || "qdrant").toLowerCase();
  const engineTitle = VDB_ENGINE_TITLES[engineKey] || profile.engine;

  const [connected, setConnected] = useState(false);
  const [busy, setBusy] = useState(false);
  const [secret, setSecret] = useState("");
  const [hasSavedSecret, setHasSavedSecret] = useState(false);
  const [failure, setFailure] = useState<string | null>(null);

  const [collections, setCollections] = useState<
    {
      name: string;
      dimension?: number;
      distance: string;
      count?: number;
      status: string;
    }[]
  >([]);
  const [describeByCol, setDescribeByCol] = useState<
    Record<string, ParsedDescribeMeta>
  >({});

  const [docs, setDocs] = useState<
    {
      id: string;
      kind: "collection" | "search";
      title: string;
      collection: string;
    }[]
  >([]);
  const [activeDocId, setActiveDocId] = useState<string>("");

  const [selectedCol, setSelectedCol] = useState("");
  const [vectorInput, setVectorInput] = useState("");
  const [filterJson, setFilterJson] = useState("");
  const [topK, setTopK] = useState("20");
  const [points, setPoints] = useState<VectorPointRecord[]>([]);
  const [selectedPointIdx, setSelectedPointIdx] = useState<number | null>(null);
  const [checkedRowIds, setCheckedRowIds] = useState<Set<string>>(
    () => new Set()
  );
  const [confirmDeleteIds, setConfirmDeleteIds] = useState<string[] | null>(
    null
  );

  const [executedQuery, setExecutedQuery] = useState<string>("");

  const [createModal, setCreateModal] = useState<VectorCreateModalState | null>(
    null
  );
  const [insertModal, setInsertModal] = useState<VectorInsertModalState | null>(
    null
  );
  const [dropTarget, setDropTarget] = useState<string | null>(null);

  useEffect(() => {
    void Backend.getProfileSecret(profile.id, "password")
      .then((s) => setHasSavedSecret(Boolean(s)))
      .catch(() => {});
  }, [profile.id]);

  const activeDoc = useMemo(
    () => docs.find((d) => d.id === activeDocId) || null,
    [docs, activeDocId]
  );

  const syncInspector = (
    colName: string,
    ptIdx: number | null,
    colList = collections,
    ptList = points,
    metaMap = describeByCol
  ) => {
    const found = colList.find((c) => c.name === colName);
    if (!found) {
      onInspectCollection?.(null);
      return;
    }
    const meta = metaMap[colName];
    const defaultVf =
      engineKey === "pgvector" || engineKey === "elasticsearch"
        ? "embedding"
        : "vector";
    onInspectCollection?.({
      name: found.name,
      dimension: meta?.dimension ?? found.dimension,
      distance: meta?.distance ?? found.distance,
      count: meta?.count ?? found.count,
      status: meta?.status ?? found.status,
      primaryField:
        meta?.primaryField ?? (engineKey === "elasticsearch" ? "_id" : "id"),
      vectorField: meta?.vectorField ?? defaultVf,
      fields: meta?.fields,
      indexes: meta?.indexes,
      rawDescribe: meta?.raw ?? null,
      selectedPoint: ptIdx !== null ? ptList[ptIdx] || null : null,
    });
  };

  const fetchCollectionDescribe = async (
    colName: string,
    ptIdx: number | null = selectedPointIdx,
    colList = collections,
    ptList = points
  ) => {
    if (!colName) return;
    try {
      const raw = await Backend.vdbDescribeCollection(profile.id, colName);
      const parsed = parseDescribePayload(engineKey, raw, colName);
      const nextMetaMap = { ...describeByCol, [colName]: parsed };
      setDescribeByCol(nextMetaMap);
      const patchedCols = colList.map((c) =>
        c.name === colName
          ? {
              ...c,
              dimension: parsed.dimension ?? c.dimension,
              distance: parsed.distance ?? c.distance,
              count: parsed.count ?? c.count,
              status: parsed.status ?? c.status,
            }
          : c
      );
      setCollections(patchedCols);
      syncInspector(colName, ptIdx, patchedCols, ptList, nextMetaMap);
    } catch {
      syncInspector(colName, ptIdx, colList, ptList, describeByCol);
    }
  };

  const openConnection = async () => {
    setBusy(true);
    setFailure(null);
    try {
      if (secret) {
        await Backend.saveProfile(profile, secret);
        setSecret("");
      }
      const list = await callBackend<typeof collections>(
        "vdb_list_collections",
        { profileId: profile.id }
      );
      setCollections(list);
      setConnected(true);
      if (list[0]) {
        setSelectedCol(list[0].name);
        void fetchCollectionDescribe(list[0].name, null, list, []);
      }
    } catch (e) {
      setFailure(String(e));
    } finally {
      setBusy(false);
    }
  };

  const openCollectionDoc = (colName: string) => {
    setSelectedCol(colName);
    setSelectedPointIdx(null);
    setCheckedRowIds(new Set());
    const existing = docs.find(
      (d) => d.kind === "collection" && d.collection === colName
    );
    if (existing) {
      setActiveDocId(existing.id);
    } else {
      const id = `vdoc-col-${colName}`;
      setDocs((prev) => [
        ...prev,
        { id, kind: "collection", title: colName, collection: colName },
      ]);
      setActiveDocId(id);
    }
    void fetchCollectionDescribe(colName, null);
    void runSearch(colName, "");
  };

  const openNewSearchDoc = () => {
    const target = selectedCol || collections[0]?.name || "";
    const id = `vdoc-search-${Date.now()}`;
    setDocs((prev) => [
      ...prev,
      {
        id,
        kind: "search",
        title: `${t("向量检索")} · ${target || engineTitle}`,
        collection: target,
      },
    ]);
    setActiveDocId(id);
    if (target) void fetchCollectionDescribe(target, null);
  };

  const runSearch = async (targetCol?: string, customVec?: string) => {
    const colName = targetCol ?? activeDoc?.collection ?? selectedCol;
    if (!colName) return;
    setBusy(true);
    setFailure(null);
    try {
      const rawVec = customVec !== undefined ? customVec : vectorInput;
      const vec = rawVec.trim() ? (JSON.parse(rawVec) as number[]) : [];
      const limit = Math.min(200, Math.max(1, Number(topK) || 20));
      const vf =
        describeByCol[colName]?.vectorField ||
        (engineKey === "elasticsearch" ? "embedding" : "vector");
      const previewStr = buildExecutedRequestPreview(
        engineKey,
        colName,
        vec,
        filterJson,
        limit,
        vf
      );

      const res = await callBackend<
        | VectorPointRecord[]
        | { points?: VectorPointRecord[]; executedQuery?: string }
      >("vdb_query_points", {
        profileId: profile.id,
        collection: colName,
        vector: vec,
        filterJson,
        topK: limit,
      });

      const list = Array.isArray(res) ? res : res.points || [];
      const execReq =
        !Array.isArray(res) && res.executedQuery
          ? res.executedQuery
          : previewStr;

      setExecutedQuery(execReq);
      setPoints(list);
      setSelectedPointIdx(null);
      setCheckedRowIds(new Set());
      syncInspector(colName, null, collections, list);
    } catch (err) {
      setFailure(String(err));
      onStatusMessage(String(err));
    } finally {
      setBusy(false);
    }
  };

  const handleMilvusMemory = async (action: "load" | "release") => {
    const colName = activeDoc?.collection || selectedCol;
    if (!colName) return;
    setBusy(true);
    setFailure(null);
    try {
      await Backend.vdbCollectionMemory(profile.id, colName, action);
      onStatusMessage(
        action === "load"
          ? `${t("已加载到内存")}：${colName}`
          : `${t("已释放内存")}：${colName}`
      );
      await fetchCollectionDescribe(colName);
    } catch (err) {
      setFailure(String(err));
    } finally {
      setBusy(false);
    }
  };

  const openCreateCollectionModal = () => {
    const metrics = VDB_METRIC_CHOICES[engineKey] || VDB_METRIC_CHOICES.qdrant;
    setCreateModal({
      name: "",
      dimension: "1536",
      metricType: metrics[0].value,
      primaryField: "id",
      vectorField:
        engineKey === "milvus"
          ? "vector"
          : engineKey === "pgvector" || engineKey === "elasticsearch"
          ? "embedding"
          : "",
      idType: "Int64",
      autoId: true,
      dynamicField: true,
      error: null,
    });
  };

  const activeColName = activeDoc?.collection || selectedCol;
  const activeColMeta = describeByCol[activeColName];
  const expectedSearchDim =
    activeColMeta?.dimension ??
    collections.find((c) => c.name === activeColName)?.dimension;

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        flex: 1,
        minHeight: 0,
        background: "var(--fs-surface)",
      }}
    >
      <div className="fs-pane-bar">
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          <Cpu size={14} color="var(--fs-accent)" />
          <strong style={{ fontSize: 12 }}>{profile.name}</strong>
          <span style={{ color: "var(--fs-muted)", fontSize: 11 }}>
            {engineTitle}
          </span>
        </div>
        <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
          {connected && (
            <>
              <button
                className="fs-btn compact"
                disabled={busy}
                onClick={openCreateCollectionModal}
              >
                {t("新建 Collection")}
              </button>
              <button
                className="fs-btn compact"
                onClick={() => {
                  setConnected(false);
                  setCollections([]);
                  setDescribeByCol({});
                  setDocs([]);
                  setActiveDocId("");
                  setPoints([]);
                  setCheckedRowIds(new Set());
                  onInspectCollection?.(null);
                }}
              >
                {t("db.disconnect")}
              </button>
            </>
          )}
        </div>
      </div>

      {busy && <div className="fs-activity-line" />}

      {!connected ? (
        <VectorDbDisconnectedCard
          profile={profile}
          engineTitle={engineTitle}
          hasSavedSecret={hasSavedSecret}
          secret={secret}
          onChangeSecret={setSecret}
          failure={failure}
          busy={busy}
          onOpenConnection={() => void openConnection()}
        />
      ) : (
        <div
          style={{
            display: "grid",
            gridTemplateColumns: "205px 1fr",
            flex: 1,
            minHeight: 0,
          }}
        >
          <div
            style={{
              borderRight: "1px solid var(--fs-track)",
              padding: 8,
              background: "var(--fs-listing)",
              display: "flex",
              flexDirection: "column",
              gap: 4,
              overflowY: "auto",
            }}
          >
            <div
              style={{
                display: "flex",
                justifyContent: "space-between",
                alignItems: "center",
                marginBottom: 4,
              }}
            >
              <span
                style={{
                  fontSize: 11,
                  fontWeight: 600,
                  color: "var(--fs-muted)",
                }}
              >
                Collections ({collections.length})
              </span>
              <div style={{ display: "flex", gap: 2 }}>
                <button
                  className="fs-btn-icon sm"
                  title={t("新建 Collection")}
                  onClick={openCreateCollectionModal}
                >
                  <Plus size={12} />
                </button>
                <button
                  className="fs-btn-icon sm"
                  title={t("db.refresh")}
                  onClick={() => void openConnection()}
                >
                  <RefreshCw size={12} />
                </button>
              </div>
            </div>

            {collections.map((c) => (
              <div
                key={c.name}
                className={`fs-tree-row ${
                  selectedCol === c.name ? "selected accent-mark" : ""
                }`}
                onClick={() => {
                  setSelectedCol(c.name);
                  void fetchCollectionDescribe(c.name, null);
                }}
                onDoubleClick={() => openCollectionDoc(c.name)}
              >
                <Box size={11} color="var(--fs-accent)" />
                <span
                  style={{
                    flex: 1,
                    overflow: "hidden",
                    textOverflow: "ellipsis",
                    whiteSpace: "nowrap",
                  }}
                >
                  {c.name}
                </span>
                {c.dimension ? (
                  <span
                    className="fs-mono"
                    style={{ fontSize: 9.5, color: "var(--fs-muted)" }}
                  >
                    {c.dimension}D
                  </span>
                ) : null}
                <button
                  className="fs-btn-icon sm"
                  style={{ width: 18, height: 18 }}
                  title={t("common.delete")}
                  onClick={(e) => {
                    e.stopPropagation();
                    setDropTarget(c.name);
                  }}
                >
                  <Trash2 size={10} />
                </button>
              </div>
            ))}
          </div>

          <div
            style={{
              display: "flex",
              flexDirection: "column",
              minWidth: 0,
              minHeight: 0,
              overflow: "hidden",
            }}
          >
            <div className="fs-doc-bar">
              <button
                type="button"
                className="fs-btn compact"
                style={{
                  background: "var(--fs-selected)",
                  borderColor: "transparent",
                  color: "var(--fs-accent)",
                  fontWeight: 500,
                }}
                onClick={openNewSearchDoc}
              >
                <Sparkles size={11} />
                <span>{t("新建向量检索")}</span>
              </button>

              {docs.map((doc) => (
                <div
                  key={doc.id}
                  className={`fs-doc-tab ${
                    activeDoc?.id === doc.id ? "active" : ""
                  }`}
                  onClick={() => {
                    setActiveDocId(doc.id);
                    if (doc.collection) {
                      setSelectedCol(doc.collection);
                      void fetchCollectionDescribe(doc.collection, null);
                    }
                  }}
                >
                  {doc.kind === "search" ? (
                    <Search size={11} color="var(--fs-accent)" />
                  ) : (
                    <Box size={11} color="var(--fs-accent)" />
                  )}
                  <span
                    style={{
                      maxWidth: 150,
                      overflow: "hidden",
                      textOverflow: "ellipsis",
                      whiteSpace: "nowrap",
                    }}
                  >
                    {doc.title}
                  </span>
                  <button
                    className="fs-btn-icon sm"
                    style={{ width: 16, height: 16 }}
                    onClick={(e) => {
                      e.stopPropagation();
                      const next = docs.filter((x) => x.id !== doc.id);
                      setDocs(next);
                      if (activeDocId === doc.id) {
                        setActiveDocId(next[0]?.id || "");
                      }
                    }}
                  >
                    <X size={10} />
                  </button>
                </div>
              ))}
            </div>

            {!activeDoc ? (
              <VectorDbEmptyWorkspace
                databaseName={profile.database}
                onNewSearch={openNewSearchDoc}
                onCreateCollection={openCreateCollectionModal}
              />
            ) : (
              <VectorDbResultsGrid
                engineKey={engineKey}
                busy={busy}
                failure={failure}
                activeDocKind={activeDoc.kind}
                activeCollection={activeDoc.collection}
                collections={collections}
                onSwitchSearchCollection={(col) => {
                  setDocs((prev) =>
                    prev.map((d) =>
                      d.id === activeDoc.id
                        ? {
                            ...d,
                            collection: col,
                            title: `${t("向量检索")} · ${col}`,
                          }
                        : d
                    )
                  );
                  setSelectedCol(col);
                  void fetchCollectionDescribe(col, null);
                }}
                vectorInput={vectorInput}
                setVectorInput={setVectorInput}
                expectedSearchDim={expectedSearchDim}
                filterJson={filterJson}
                setFilterJson={setFilterJson}
                topK={topK}
                setTopK={setTopK}
                onRunSearch={() => void runSearch(activeDoc.collection)}
                onOpenInsertModal={() => {
                  const dim = expectedSearchDim || 4;
                  const vf = activeColMeta?.vectorField;
                  setInsertModal({
                    collection: activeDoc.collection,
                    dim,
                    vectorField: vf,
                    jsonText: buildVectorTemplateJson(
                      engineKey,
                      dim,
                      false,
                      vf
                    ),
                    error: null,
                  });
                }}
                onMilvusMemory={(action) => void handleMilvusMemory(action)}
                points={points}
                selectedPointIdx={selectedPointIdx}
                onSelectPointIdx={(i) => {
                  setSelectedPointIdx(i);
                  syncInspector(activeDoc.collection || selectedCol, i);
                }}
                checkedRowIds={checkedRowIds}
                setCheckedRowIds={setCheckedRowIds}
                onRequestDeleteIds={setConfirmDeleteIds}
                executedQuery={executedQuery}
                onStatusMessage={onStatusMessage}
              />
            )}
          </div>
        </div>
      )}

      {confirmDeleteIds && (
        <WorkbenchConfirmAlert
          title={`${t("删除选中的")} ${confirmDeleteIds.length} ${t("条记录？")}`}
          message={t(
            "将根据主键从 Collection「%@」中删除所选记录，操作不可撤销。",
            activeColName
          )}
          confirmLabel={t("common.delete")}
          danger
          onCancel={() => setConfirmDeleteIds(null)}
          onConfirm={async () => {
            const ids = confirmDeleteIds;
            setConfirmDeleteIds(null);
            if (!activeColName || ids.length === 0) return;
            setBusy(true);
            try {
              const deleted = await Backend.vdbDeleteEntities(
                profile.id,
                activeColName,
                ids
              );
              onStatusMessage(`${t("已删除")} ${deleted} ${t("条记录")}`);
              await runSearch(activeColName);
              await fetchCollectionDescribe(activeColName, null);
            } catch (err) {
              setFailure(String(err));
            } finally {
              setBusy(false);
            }
          }}
        />
      )}

      <VectorDbModals
        profileId={profile.id}
        engineKey={engineKey}
        engineTitle={engineTitle}
        busy={busy}
        createModal={createModal}
        setCreateModal={setCreateModal}
        insertModal={insertModal}
        setInsertModal={setInsertModal}
        dropTarget={dropTarget}
        setDropTarget={setDropTarget}
        onRefreshConnection={openConnection}
        onRunSearch={(col) => runSearch(col)}
        onStatusMessage={onStatusMessage}
      />
    </div>
  );
};
