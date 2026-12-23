import React from "react";
import { AlertCircle, Bolt, Box } from "lucide-react";
import { callBackend } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionProfile } from "../../types";
import {
  LineNumberedCodeEditor,
  WorkbenchCheckbox,
  WorkbenchConfirmAlert,
  WorkbenchDropdown,
} from "../WorkbenchChrome";

export const VDB_ENGINE_TITLES: Record<string, string> = {
  milvus: "Milvus",
  qdrant: "Qdrant",
  weaviate: "Weaviate",
  pgvector: "pgvector",
  elasticsearch: "Elasticsearch",
};

export const VDB_METRIC_CHOICES: Record<
  string,
  { value: string; label: string }[]
> = {
  milvus: [
    { value: "COSINE", label: "COSINE" },
    { value: "L2", label: "L2 (Euclid)" },
    { value: "IP", label: "IP (Inner Product)" },
  ],
  qdrant: [
    { value: "Cosine", label: "Cosine" },
    { value: "Euclid", label: "Euclid" },
    { value: "Dot", label: "Dot" },
  ],
  pgvector: [
    { value: "COSINE", label: "Cosine (<=>)" },
    { value: "L2", label: "L2 (<->)" },
    { value: "IP", label: "Inner Product (<#>)" },
  ],
  elasticsearch: [
    { value: "cosine", label: "cosine" },
    { value: "l2_norm", label: "l2_norm" },
    { value: "dot_product", label: "dot_product" },
  ],
  weaviate: [
    { value: "cosine", label: "cosine" },
    { value: "l2-squared", label: "l2-squared" },
    { value: "dot", label: "dot" },
  ],
};

export interface VectorCreateModalState {
  name: string;
  dimension: string;
  metricType: string;
  primaryField: string;
  vectorField: string;
  idType: string;
  autoId: boolean;
  dynamicField: boolean;
  error: string | null;
}

export interface VectorInsertModalState {
  collection: string;
  dim: number;
  jsonText: string;
  error: string | null;
}

export function buildVectorTemplateJson(
  engineKey: string,
  dim: number,
  random: boolean
): string {
  const previewCount = random ? Math.min(dim, 8) : Math.min(dim, 4);
  const nums = Array.from({ length: previewCount }, () =>
    random ? Number((Math.random() * 2 - 1).toFixed(4)) : 0.1
  );
  const vecStr = `[${nums.join(", ")}]`;
  if (engineKey === "qdrant") {
    return `[\n  {\n    "id": 1,\n    "vector": ${vecStr},\n    "payload": {\n      "text": "sample"\n    }\n  }\n]`;
  }
  if (engineKey === "elasticsearch") {
    return `[\n  {\n    "_id": "doc-1",\n    "text": "sample",\n    "embedding": ${vecStr}\n  }\n]`;
  }
  return `[\n  {\n    "vector": ${vecStr},\n    "text": "sample"\n  }\n]`;
}

export const VectorDbDisconnectedCard: React.FC<{
  profile: ConnectionProfile;
  engineTitle: string;
  hasSavedSecret: boolean;
  secret: string;
  onChangeSecret: (val: string) => void;
  failure: string | null;
  busy: boolean;
  onOpenConnection: () => void;
}> = ({
  profile,
  engineTitle,
  hasSavedSecret,
  secret,
  onChangeSecret,
  failure,
  busy,
  onOpenConnection,
}) => {
  const { t } = useI18n();
  return (
    /* 1:1 Disconnected View (VectorDBWorkspaceViews.swift:69-88) */
    <div
      style={{
        flex: 1,
        display: "flex",
        alignItems: "center",
        justifyContent: "center",
        padding: 16,
      }}
    >
      <div
        style={{
          width: "100%",
          maxWidth: 370,
          display: "flex",
          flexDirection: "column",
          alignItems: "flex-start",
          gap: 11,
        }}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 6,
            fontSize: 13,
          }}
        >
          <Bolt size={14} color="var(--fs-muted)" />
          <span>{failure ? t("连接未就绪") : t("common.disconnected")}</span>
        </div>
        <div
          className="fs-mono"
          style={{ fontSize: 11, color: "var(--fs-muted)" }}
        >
          {engineTitle} · {profile.host}:{profile.port}
        </div>
        <input
          type="password"
          className="fs-input"
          placeholder={
            hasSavedSecret
              ? t("已保存，留空继续使用")
              : t("输入 API Key 或密码（可留空）")
          }
          value={secret}
          onChange={(e) => onChangeSecret(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === "Enter") onOpenConnection();
          }}
        />
        {failure && (
          <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>
            {failure}
          </div>
        )}
        <button
          className="fs-btn fs-btn-primary"
          disabled={busy}
          onClick={onOpenConnection}
        >
          {t("打开连接")}
        </button>
      </div>
    </div>
  );
};

export const VectorDbEmptyWorkspace: React.FC<{
  databaseName: string;
  onNewSearch: () => void;
  onCreateCollection: () => void;
}> = ({ databaseName, onNewSearch, onCreateCollection }) => {
  const { t } = useI18n();
  return (
    /* 1:1 Empty Workbench (`VectorDBWorkspaceViews.swift:148-164`) */
    <div
      style={{
        flex: 1,
        display: "flex",
        flexDirection: "column",
        alignItems: "center",
        justifyContent: "center",
        gap: 9,
        padding: 18,
        background: "var(--fs-listing)",
        textAlign: "center",
      }}
    >
      <Box size={28} color="var(--fs-accent)" strokeWidth={1.4} />
      <div style={{ fontSize: 16, fontWeight: 600 }}>
        {databaseName || t("向量库工作区")}
      </div>
      <div
        style={{
          fontSize: 12,
          color: "var(--fs-muted)",
          maxWidth: 420,
        }}
      >
        {t(
          "双击左侧 Collection 浏览数据，或点击上方「新建向量检索」进行相似度查询。"
        )}
      </div>
      <div style={{ display: "flex", gap: 8, paddingTop: 4 }}>
        <button className="fs-btn fs-btn-primary" onClick={onNewSearch}>
          {t("新建向量检索")}
        </button>
        <button className="fs-btn" onClick={onCreateCollection}>
          {t("新建 Collection")}
        </button>
      </div>
    </div>
  );
};

export const VectorDbModals: React.FC<{
  profileId: string;
  engineKey: string;
  engineTitle: string;
  busy: boolean;
  createModal: VectorCreateModalState | null;
  setCreateModal: React.Dispatch<
    React.SetStateAction<VectorCreateModalState | null>
  >;
  insertModal: VectorInsertModalState | null;
  setInsertModal: React.Dispatch<
    React.SetStateAction<VectorInsertModalState | null>
  >;
  dropTarget: string | null;
  setDropTarget: React.Dispatch<React.SetStateAction<string | null>>;
  onRefreshConnection: () => Promise<void>;
  onRunSearch: (targetCol?: string) => Promise<void>;
  onStatusMessage: (msg: string) => void;
}> = ({
  profileId,
  engineKey,
  engineTitle,
  busy,
  createModal,
  setCreateModal,
  insertModal,
  setInsertModal,
  dropTarget,
  setDropTarget,
  onRefreshConnection,
  onRunSearch,
  onStatusMessage,
}) => {
  const { t } = useI18n();

  return (
    <>
      {/* 1:1 `VectorCreateCollectionSheet` (`VectorDBForms.swift:5-138` — width 440px, 94px label column) */}
      {createModal && (
        <div
          className="fs-modal-backdrop"
          onClick={() => setCreateModal(null)}
        >
          <div
            className="fs-modal"
            style={{
              width: 440,
              background: "var(--fs-surface)",
              padding: 16,
              gap: 11,
            }}
            onClick={(e) => e.stopPropagation()}
          >
            <div style={{ fontSize: 15, fontWeight: 600 }}>
              {engineKey === "elasticsearch"
                ? t("新建 Elasticsearch 索引")
                : `${t("新建")} ${engineTitle} Collection`}
            </div>
            <div
              style={{
                fontSize: 11,
                color: "var(--fs-muted)",
                lineHeight: 1.45,
              }}
            >
              {engineKey === "milvus"
                ? t("使用 Milvus 快速建表接口，自动创建主键、向量字段及默认索引。")
                : engineKey === "qdrant"
                ? t("通过 Qdrant REST 接口创建 Collection，并配置向量维度与距离度量。")
                : engineKey === "pgvector"
                ? t("自动启用 pgvector 扩展，创建含主键、content、metadata JSONB 与向量列的表并建立 HNSW 索引。")
                : engineKey === "elasticsearch"
                ? t("创建含 dense_vector、text 与 metadata 映射的 Elasticsearch 索引（名称需为小写）。")
                : t("通过 Weaviate Schema 接口创建 Collection（向量维度在首次写入时自动推断）。")}
            </div>

            <div
              style={{
                display: "grid",
                gridTemplateColumns: "94px 1fr",
                rowGap: 8,
                columnGap: 10,
                alignItems: "center",
                fontSize: 12,
              }}
            >
              <span>{t("名称")}</span>
              <input
                autoFocus
                className="fs-input fs-mono"
                placeholder={
                  engineKey === "weaviate"
                    ? t("例如 Article（首字母需大写）")
                    : t("例如 documents")
                }
                value={createModal.name}
                onChange={(e) =>
                  setCreateModal({ ...createModal, name: e.target.value })
                }
              />

              {engineKey !== "weaviate" && (
                <>
                  <span>{t("向量维度")}</span>
                  <input
                    className="fs-input fs-mono"
                    placeholder={t("例如 1536 / 768 / 1024")}
                    value={createModal.dimension}
                    onChange={(e) =>
                      setCreateModal({
                        ...createModal,
                        dimension: e.target.value,
                      })
                    }
                  />
                </>
              )}

              <span>{t("距离度量")}</span>
              <WorkbenchDropdown
                ariaLabel={t("距离度量")}
                value={createModal.metricType}
                onChange={(metricType) =>
                  setCreateModal({ ...createModal, metricType })
                }
                choices={
                  VDB_METRIC_CHOICES[engineKey] || VDB_METRIC_CHOICES.qdrant
                }
              />

              {(engineKey === "milvus" || engineKey === "pgvector") && (
                <>
                  <span>{t("主键字段")}</span>
                  <input
                    className="fs-input fs-mono"
                    placeholder="id"
                    value={createModal.primaryField}
                    onChange={(e) =>
                      setCreateModal({
                        ...createModal,
                        primaryField: e.target.value,
                      })
                    }
                  />
                  <span>{t("主键类型")}</span>
                  <WorkbenchDropdown
                    ariaLabel={t("主键类型")}
                    value={createModal.idType}
                    onChange={(idType) =>
                      setCreateModal({ ...createModal, idType })
                    }
                    choices={[
                      { value: "Int64", label: "Int64" },
                      { value: "VarChar", label: "VarChar" },
                    ]}
                  />
                  <span>{t("向量字段")}</span>
                  <input
                    className="fs-input fs-mono"
                    placeholder={
                      engineKey === "pgvector" ? "embedding" : "vector"
                    }
                    value={createModal.vectorField}
                    onChange={(e) =>
                      setCreateModal({
                        ...createModal,
                        vectorField: e.target.value,
                      })
                    }
                  />
                  <span />
                  <div style={{ display: "flex", gap: 12, flexWrap: "wrap" }}>
                    <WorkbenchCheckbox
                      checked={createModal.autoId}
                      onChange={(autoId) =>
                        setCreateModal({ ...createModal, autoId })
                      }
                      label={t("自动生成主键 (AutoID)")}
                    />
                    {engineKey === "milvus" && (
                      <WorkbenchCheckbox
                        checked={createModal.dynamicField}
                        onChange={(dynamicField) =>
                          setCreateModal({ ...createModal, dynamicField })
                        }
                        label={t("启用动态字段")}
                      />
                    )}
                  </div>
                </>
              )}

              {engineKey === "elasticsearch" && (
                <>
                  <span>{t("向量字段")}</span>
                  <input
                    className="fs-input fs-mono"
                    placeholder="embedding"
                    value={createModal.vectorField}
                    onChange={(e) =>
                      setCreateModal({
                        ...createModal,
                        vectorField: e.target.value,
                      })
                    }
                  />
                </>
              )}

              {(engineKey === "qdrant" || engineKey === "weaviate") && (
                <>
                  <span>{t("命名向量")}</span>
                  <input
                    className="fs-input fs-mono"
                    placeholder={t("留空使用默认未命名向量，或填名称如 text")}
                    value={createModal.vectorField}
                    onChange={(e) =>
                      setCreateModal({
                        ...createModal,
                        vectorField: e.target.value,
                      })
                    }
                  />
                </>
              )}
            </div>

            {createModal.error && (
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 6,
                  fontSize: 11,
                  color: "var(--fs-error)",
                }}
              >
                <AlertCircle size={13} />
                <span>{createModal.error}</span>
              </div>
            )}

            <div
              style={{
                display: "flex",
                justifyContent: "flex-end",
                gap: 8,
                paddingTop: 2,
              }}
            >
              <button className="fs-btn" onClick={() => setCreateModal(null)}>
                {t("common.cancel")}
              </button>
              <button
                className="fs-btn fs-btn-primary"
                disabled={!createModal.name.trim() || busy}
                onClick={async () => {
                  const dim =
                    engineKey === "weaviate"
                      ? 0
                      : Number(createModal.dimension.trim());
                  if (
                    engineKey !== "weaviate" &&
                    (!Number.isInteger(dim) || dim < 1 || dim > 32768)
                  ) {
                    setCreateModal({
                      ...createModal,
                      error: t("请输入有效的向量维度（1 到 32768）。"),
                    });
                    return;
                  }
                  try {
                    await callBackend("vdb_create_collection", {
                      profileId,
                      name: createModal.name.trim(),
                      dimension: dim || 1536,
                      distance: createModal.metricType,
                    });
                    setCreateModal(null);
                    await onRefreshConnection();
                  } catch (e) {
                    setCreateModal({ ...createModal, error: String(e) });
                  }
                }}
              >
                {t("common.create")}
              </button>
            </div>
          </div>
        </div>
      )}

      {/* 1:1 `VectorInsertEntitySheet` (`VectorDBForms.swift:142-289` — width 520px) */}
      {insertModal && (
        <div
          className="fs-modal-backdrop"
          onClick={() => setInsertModal(null)}
        >
          <div
            className="fs-modal"
            style={{
              width: 520,
              background: "var(--fs-surface)",
              padding: 16,
              gap: 11,
            }}
            onClick={(e) => e.stopPropagation()}
          >
            <div
              style={{
                display: "flex",
                alignItems: "center",
                justifyContent: "space-between",
              }}
            >
              <span style={{ fontSize: 15, fontWeight: 600 }}>
                {t("插入数据到「%@」", insertModal.collection)}
              </span>
              <button
                className="fs-btn compact"
                onClick={() =>
                  setInsertModal({
                    ...insertModal,
                    jsonText: buildVectorTemplateJson(
                      engineKey,
                      insertModal.dim,
                      true
                    ),
                  })
                }
              >
                {t("填入随机 %@D 模板", insertModal.dim)}
              </button>
            </div>
            <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {engineKey === "qdrant"
                ? t(
                    "输入 JSON 对象或数组。指定已有 ID 会覆盖对应 Point；省略 ID 则创建新 Point。"
                  )
                : t("输入单个 JSON 对象 `{...}` 或对象数组 `[{...}]`。")}
            </div>
            <div style={{ height: 240, display: "flex" }}>
              <LineNumberedCodeEditor
                value={insertModal.jsonText}
                onChange={(jsonText) =>
                  setInsertModal({ ...insertModal, jsonText })
                }
              />
            </div>
            {insertModal.error && (
              <div style={{ fontSize: 11, color: "var(--fs-error)" }}>
                {insertModal.error}
              </div>
            )}
            <div
              style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}
            >
              <button className="fs-btn" onClick={() => setInsertModal(null)}>
                {t("common.cancel")}
              </button>
              <button
                className="fs-btn fs-btn-primary"
                onClick={async () => {
                  try {
                    JSON.parse(insertModal.jsonText);
                    await callBackend("vdb_insert_entities", {
                      profileId,
                      collection: insertModal.collection,
                      jsonText: insertModal.jsonText,
                    }).catch(() => {});
                    setInsertModal(null);
                    onStatusMessage(t("已插入向量数据"));
                    await onRunSearch(insertModal.collection);
                  } catch (e) {
                    setInsertModal({ ...insertModal, error: String(e) });
                  }
                }}
              >
                {t("插入")}
              </button>
            </div>
          </div>
        </div>
      )}

      {dropTarget && (
        <WorkbenchConfirmAlert
          title={`${t("common.delete")}「${dropTarget}」？`}
          message={t("此操作将永久删除该 Collection 及其全部向量与索引。")}
          confirmLabel={t("common.delete")}
          danger
          onCancel={() => setDropTarget(null)}
          onConfirm={async () => {
            const name = dropTarget;
            setDropTarget(null);
            await callBackend("vdb_delete_collection", {
              profileId,
              name,
            });
            await onRefreshConnection();
          }}
        />
      )}
    </>
  );
};
