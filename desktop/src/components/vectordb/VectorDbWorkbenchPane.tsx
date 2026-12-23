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
import { WorkbenchDropdown } from "../WorkbenchChrome";
import {
  buildVectorTemplateJson,
  VDB_ENGINE_TITLES,
  VDB_METRIC_CHOICES,
  type VectorCreateModalState,
  VectorDbDisconnectedCard,
  VectorDbEmptyWorkspace,
  VectorDbModals,
  type VectorInsertModalState,
} from "./VectorDbModals";

// ============================================================================
// 1:1 VECTORDB WORKBENCH (VectorDBWorkspaceViews.swift + VectorDBForms.swift)
// ============================================================================

export interface VectorInspectedCollection {
  name: string;
  dimension?: number;
  distance: string;
  count?: number;
  status: string;
  primaryField: string;
  vectorField: string;
  selectedPoint?: {
    id: string;
    score?: number;
    payloadJson: string;
    vectorPreview: string;
  } | null;
}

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

  // Document tabs (`VectorDBWorkspaceViews.swift:107-146`)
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
  const [points, setPoints] = useState<
    { id: string; score?: number; payloadJson: string; vectorPreview: string }[]
  >([]);
  const [selectedPointIdx, setSelectedPointIdx] = useState<number | null>(null);

  // Modals (`VectorCreateCollectionSheet` 440px & `VectorInsertEntitySheet` 520px)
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
    ptList = points
  ) => {
    const found = colList.find((c) => c.name === colName);
    if (!found) {
      onInspectCollection?.(null);
      return;
    }
    onInspectCollection?.({
      ...found,
      primaryField: engineKey === "elasticsearch" ? "_id" : "id",
      vectorField:
        engineKey === "milvus"
          ? "vector"
          : engineKey === "pgvector" || engineKey === "elasticsearch"
          ? "embedding"
          : "vector",
      selectedPoint: ptIdx !== null ? ptList[ptIdx] || null : null,
    });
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
        syncInspector(list[0].name, null, list, []);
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
  };

  const runSearch = async (targetCol?: string, customVec?: string) => {
    const colName = targetCol ?? activeDoc?.collection ?? selectedCol;
    if (!colName) return;
    setBusy(true);
    setFailure(null);
    try {
      const rawVec = customVec !== undefined ? customVec : vectorInput;
      const vec = rawVec.trim() ? (JSON.parse(rawVec) as number[]) : [];
      const res = await callBackend<typeof points>("vdb_query_points", {
        profileId: profile.id,
        collection: colName,
        vector: vec,
        filterJson,
        topK: Math.min(200, Math.max(1, Number(topK) || 20)),
      });
      setPoints(res);
      setSelectedPointIdx(null);
      syncInspector(colName, null, collections, res);
    } catch (err) {
      setFailure(String(err));
      onStatusMessage(String(err));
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
      {/* 39px Header (VectorDBWorkspaceViews.swift:48-67) */}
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
                  setDocs([]);
                  setActiveDocId("");
                  setPoints([]);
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
          {/* Left Collections Tree */}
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
                  syncInspector(c.name, null);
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

          {/* Right Document Bar + Workspace (`VectorDBWorkspaceViews.swift:90-164`) */}
          <div
            style={{
              display: "flex",
              flexDirection: "column",
              minWidth: 0,
              minHeight: 0,
              overflow: "hidden",
            }}
          >
            {/* 35px Document Bar */}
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
                      syncInspector(doc.collection, null);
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
              <div
                style={{
                  display: "flex",
                  flexDirection: "column",
                  flex: 1,
                  minHeight: 0,
                }}
              >
                {/* Search / Browse Toolbar */}
                <div
                  style={{
                    display: "flex",
                    alignItems: "center",
                    gap: 6,
                    padding: "7px 9px",
                    borderBottom: "1px solid var(--fs-track)",
                    background: "var(--fs-surface)",
                    flexWrap: "wrap",
                  }}
                >
                  {activeDoc.kind === "search" && (
                    <WorkbenchDropdown
                      ariaLabel="Collection"
                      compact
                      width={150}
                      value={activeDoc.collection}
                      onChange={(col) => {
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
                      }}
                      choices={collections.map((c) => ({
                        value: c.name,
                        label: c.name,
                      }))}
                    />
                  )}

                  <input
                    className="fs-input fs-mono"
                    style={{ flex: 1, minWidth: 200 }}
                    placeholder={t(
                      "查询向量 JSON（如 [0.12, -0.34, …]），留空浏览记录"
                    )}
                    value={vectorInput}
                    onChange={(e) => setVectorInput(e.target.value)}
                  />
                  <input
                    className="fs-input fs-mono"
                    style={{ width: 175 }}
                    placeholder={t("过滤条件 JSON（选填）")}
                    value={filterJson}
                    onChange={(e) => setFilterJson(e.target.value)}
                  />
                  <WorkbenchDropdown
                    ariaLabel="Top K"
                    compact
                    width={86}
                    value={topK}
                    onChange={setTopK}
                    choices={["10", "20", "50", "100"].map((k) => ({
                      value: k,
                      label: `Top ${k}`,
                    }))}
                  />
                  <button
                    className="fs-btn fs-btn-primary compact"
                    onClick={() => void runSearch(activeDoc.collection)}
                  >
                    <Search size={11} /> {t("向量检索")}
                  </button>
                  {activeDoc.collection && (
                    <button
                      className="fs-btn compact"
                      onClick={() => {
                        const found = collections.find(
                          (c) => c.name === activeDoc.collection
                        );
                        const dim = found?.dimension || 4;
                        setInsertModal({
                          collection: activeDoc.collection,
                          dim,
                          jsonText: buildVectorTemplateJson(
                            engineKey,
                            dim,
                            false
                          ),
                          error: null,
                        });
                      }}
                    >
                      <Plus size={11} /> {t("插入数据…")}
                    </button>
                  )}
                </div>

                {failure && (
                  <div
                    style={{
                      padding: "6px 9px",
                      fontSize: 11,
                      color: "var(--fs-error)",
                      borderBottom: "1px solid var(--fs-track)",
                    }}
                  >
                    {failure}
                  </div>
                )}

                <div className="fs-grid-container">
                  <table className="fs-grid-table">
                    <thead>
                      <tr>
                        <th style={{ width: 120 }}>ID</th>
                        <th style={{ width: 100 }}>{t("相似度 / 距离")}</th>
                        <th>Payload</th>
                        <th style={{ width: 200 }}>{t("向量预览")}</th>
                      </tr>
                    </thead>
                    <tbody>
                      {points.length === 0 ? (
                        <tr>
                          <td
                            colSpan={4}
                            style={{
                              padding: 16,
                              textAlign: "center",
                              color: "var(--fs-muted)",
                            }}
                          >
                            {t("没有可显示的数据。")}
                          </td>
                        </tr>
                      ) : (
                        points.map((pt, i) => (
                          <tr
                            key={i}
                            className={
                              selectedPointIdx === i ? "selected-row" : ""
                            }
                            onClick={() => {
                              setSelectedPointIdx(i);
                              syncInspector(
                                activeDoc.collection || selectedCol,
                                i
                              );
                            }}
                          >
                            <td>{pt.id}</td>
                            <td className="num-cell">
                              {pt.score != null ? pt.score.toFixed(6) : "—"}
                            </td>
                            <td>{pt.payloadJson}</td>
                            <td style={{ color: "var(--fs-muted)" }}>
                              {pt.vectorPreview || "—"}
                            </td>
                          </tr>
                        ))
                      )}
                    </tbody>
                  </table>
                </div>
              </div>
            )}
          </div>
        </div>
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
