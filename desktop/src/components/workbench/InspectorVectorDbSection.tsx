import React, { useEffect, useState } from "react";
import { Cpu } from "lucide-react";
import { useI18n } from "../../i18n";
import type { ConnectionProfile } from "../../types";
import type { VectorInspectedCollection } from "../VectorApiDesktopPanes";

const CODE_PRE_STYLE: React.CSSProperties = {
  margin: 0,
  padding: 9,
  fontSize: 11,
  whiteSpace: "pre-wrap",
  wordBreak: "break-word",
};

const VdbField: React.FC<{
  label: string;
  mono?: boolean;
  children: React.ReactNode;
}> = ({ label, mono, children }) => (
  <div>
    <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>{label}</div>
    <div className={mono ? "fs-mono" : undefined}>{children}</div>
  </div>
);

export const VectorDbRightInspectorSection: React.FC<{
  focusedProfile?: ConnectionProfile;
  inspectedVdb: VectorInspectedCollection | null;
  renderSavedSecretBox: (profile: ConnectionProfile) => React.ReactNode;
}> = ({ focusedProfile, inspectedVdb, renderSavedSecretBox }) => {
  const { t } = useI18n();
  const [vdbInspectorTab, setVdbInspectorTab] = useState<
    "schema" | "indexes" | "entity" | "json"
  >("schema");

  useEffect(() => {
    if (inspectedVdb?.selectedPoint) setVdbInspectorTab("entity");
  }, [inspectedVdb]);

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        flex: 1,
        minHeight: 0,
      }}
    >
      <div className="fs-inspector-hdr">
        <Cpu size={13} color="var(--fs-accent)" />
        <span>
          {inspectedVdb ? t("Collection 详情") : t("db.connectionInfo")}
        </span>
      </div>

      {inspectedVdb ? (
        <>
          <div
            style={{
              padding: 9,
              borderBottom: "1px solid var(--fs-track)",
              display: "flex",
              flexDirection: "column",
              gap: 6,
            }}
          >
            <div
              style={{
                display: "flex",
                alignItems: "center",
                justifyContent: "space-between",
                gap: 6,
              }}
            >
              <strong style={{ fontSize: 13 }}>{inspectedVdb.name}</strong>
              <span
                style={{
                  fontSize: 10,
                  fontWeight: 500,
                  color: "var(--fs-good)",
                  padding: "2px 5px",
                  borderRadius: 3,
                  background: "rgba(115, 209, 138, 0.14)",
                }}
              >
                {inspectedVdb.status || "READY"}
              </span>
            </div>
            <div
              className="fs-mono"
              style={{
                display: "flex",
                alignItems: "center",
                gap: 8,
                flexWrap: "wrap",
                fontSize: 11,
                color: "var(--fs-muted)",
              }}
            >
              {inspectedVdb.count != null && (
                <span>
                  {inspectedVdb.count} {t("条")}
                </span>
              )}
              {inspectedVdb.dimension != null && (
                <span style={{ color: "var(--fs-accent)" }}>
                  {inspectedVdb.dimension}D
                </span>
              )}
              {inspectedVdb.distance && <span>{inspectedVdb.distance}</span>}
            </div>
            <div style={{ display: "flex", gap: 4 }}>
              {(
                [
                  { id: "schema", label: t("字段") },
                  { id: "indexes", label: t("索引") },
                  { id: "entity", label: t("记录") },
                  { id: "json", label: "JSON" },
                ] as const
              ).map((tb) => (
                <button
                  key={tb.id}
                  className={`fs-inspector-tab ${
                    vdbInspectorTab === tb.id ? "active" : ""
                  }`}
                  onClick={() => setVdbInspectorTab(tb.id)}
                >
                  {tb.label}
                </button>
              ))}
            </div>
          </div>

          <div
            style={{
              flex: 1,
              overflowY: "auto",
              background: "var(--fs-listing)",
              userSelect: "text",
            }}
          >
            {vdbInspectorTab === "schema" &&
              (() => {
                const realFields =
                  inspectedVdb.fields && inspectedVdb.fields.length > 0
                    ? inspectedVdb.fields
                    : [
                        {
                          name: inspectedVdb.primaryField || "id",
                          type: "PrimaryKey",
                          pk: true,
                        },
                        ...(inspectedVdb.vectorField
                          ? [
                              {
                                name: inspectedVdb.vectorField,
                                type: "Vector",
                                pk: false,
                                dimension: inspectedVdb.dimension,
                              },
                            ]
                          : []),
                      ];
                return realFields.map((fld, idx) => (
                  <div
                    key={`${fld.name}-${idx}`}
                    style={{
                      padding: "7px 9px",
                      background:
                        idx % 2 === 0
                          ? "var(--fs-listing)"
                          : "var(--fs-surface)",
                      display: "flex",
                      flexDirection: "column",
                      gap: 4,
                    }}
                  >
                    <div
                      style={{
                        display: "flex",
                        alignItems: "center",
                        justifyContent: "space-between",
                        gap: 6,
                      }}
                    >
                      <span
                        className="fs-mono"
                        style={{ fontSize: 11, fontWeight: 500 }}
                      >
                        {fld.name}
                      </span>
                      <div style={{ display: "flex", gap: 4 }}>
                        {fld.pk && (
                          <span
                            className="fs-mono"
                            style={{
                              fontSize: 9,
                              color: "var(--fs-good)",
                              padding: "2px 4px",
                              borderRadius: 3,
                              background: "rgba(115, 209, 138, 0.14)",
                            }}
                          >
                            {fld.autoId ? "PK · AUTO" : "PK"}
                          </span>
                        )}
                        {fld.dimension != null && (
                          <span
                            className="fs-mono"
                            style={{
                              fontSize: 9,
                              color: "var(--fs-accent)",
                              padding: "2px 4px",
                              borderRadius: 3,
                              background: "rgba(189, 147, 249, 0.14)",
                            }}
                          >
                            {fld.dimension}D
                          </span>
                        )}
                      </div>
                    </div>
                    <span
                      className="fs-mono"
                      style={{
                        fontSize: 10,
                        color:
                          fld.dimension != null
                            ? "var(--fs-accent)"
                            : "var(--fs-muted)",
                      }}
                    >
                      {fld.type}
                    </span>
                  </div>
                ));
              })()}

            {vdbInspectorTab === "indexes" && (
              <div
                style={{
                  padding: 9,
                  display: "flex",
                  flexDirection: "column",
                  gap: 7,
                }}
              >
                {(inspectedVdb.indexes && inspectedVdb.indexes.length > 0
                  ? inspectedVdb.indexes
                  : [
                      {
                        field: inspectedVdb.vectorField,
                        indexType: inspectedVdb.status || "DEFAULT",
                        metricType: inspectedVdb.distance,
                      },
                    ]
                ).map((ix, idx) => (
                  <div
                    key={`${ix.field}-${ix.indexType}-${idx}`}
                    style={{
                      padding: 8,
                      borderRadius: 5,
                      background: "var(--fs-surface)",
                      display: "flex",
                      flexDirection: "column",
                      gap: 4,
                    }}
                  >
                    <div
                      style={{
                        display: "flex",
                        justifyContent: "space-between",
                        alignItems: "center",
                        gap: 6,
                      }}
                    >
                      <strong className="fs-mono">{ix.field}</strong>
                      {ix.metricType && (
                        <span
                          className="fs-mono"
                          style={{
                            fontSize: 9,
                            color: "var(--fs-accent)",
                            padding: "2px 4px",
                            borderRadius: 3,
                            background: "rgba(189, 147, 249, 0.14)",
                          }}
                        >
                          {ix.metricType}
                        </span>
                      )}
                    </div>
                    <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                      {t("索引类型")}：{ix.indexType}
                    </div>
                  </div>
                ))}
              </div>
            )}

            {vdbInspectorTab === "entity" && (
              <div style={{ padding: 9 }}>
                {inspectedVdb.selectedPoint ? (
                  <div
                    style={{ display: "flex", flexDirection: "column", gap: 8 }}
                  >
                    <div
                      style={{
                        display: "flex",
                        justifyContent: "space-between",
                        fontSize: 11,
                      }}
                    >
                      <span style={{ color: "var(--fs-muted)" }}>ID</span>
                      <strong className="fs-mono">
                        {inspectedVdb.selectedPoint.id}
                      </strong>
                    </div>
                    {inspectedVdb.selectedPoint.score != null && (
                      <div
                        style={{
                          display: "flex",
                          justifyContent: "space-between",
                          fontSize: 11,
                        }}
                      >
                        <span style={{ color: "var(--fs-muted)" }}>
                          {t("相似度 / 距离")}
                        </span>
                        <strong
                          className="fs-mono"
                          style={{ color: "var(--fs-good)" }}
                        >
                          {inspectedVdb.selectedPoint.score.toFixed(6)}
                        </strong>
                      </div>
                    )}
                    <pre className="fs-mono" style={CODE_PRE_STYLE}>
                      {inspectedVdb.selectedPoint.payloadJson}
                    </pre>
                    {(Array.isArray(inspectedVdb.selectedPoint.vector) ||
                      inspectedVdb.selectedPoint.vectorPreview) && (
                      <div
                        style={{
                          display: "flex",
                          flexDirection: "column",
                          gap: 4,
                        }}
                      >
                        <div
                          className="fs-mono"
                          style={{ fontSize: 10.5, color: "var(--fs-muted)" }}
                        >
                          Vector
                          {Array.isArray(inspectedVdb.selectedPoint.vector)
                            ? ` (${inspectedVdb.selectedPoint.vector.length}D)`
                            : ""}
                        </div>
                        <pre className="fs-mono" style={CODE_PRE_STYLE}>
                          {Array.isArray(inspectedVdb.selectedPoint.vector)
                            ? `[${inspectedVdb.selectedPoint.vector.join(", ")}]`
                            : inspectedVdb.selectedPoint.vectorPreview}
                        </pre>
                      </div>
                    )}
                  </div>
                ) : (
                  <div style={{ color: "var(--fs-muted)" }}>
                    {t(
                      "在数据或检索结果表格中选中一行，即可在此查看完整 Payload 与向量 JSON。"
                    )}
                  </div>
                )}
              </div>
            )}

            {vdbInspectorTab === "json" && (
              <pre className="fs-mono" style={CODE_PRE_STYLE}>
                {JSON.stringify(
                  inspectedVdb.rawDescribe ?? {
                    name: inspectedVdb.name,
                    dimension: inspectedVdb.dimension,
                    distance: inspectedVdb.distance,
                    count: inspectedVdb.count,
                    status: inspectedVdb.status,
                    fields: inspectedVdb.fields,
                    indexes: inspectedVdb.indexes,
                  },
                  null,
                  2
                )}
              </pre>
            )}
          </div>
        </>
      ) : (
        focusedProfile && (
          <div
            style={{
              padding: 9,
              display: "flex",
              flexDirection: "column",
              gap: 9,
            }}
          >
            <VdbField label={t("引擎")}>
              {focusedProfile.engine.toUpperCase()}
            </VdbField>
            <VdbField label={t("名称")}>{focusedProfile.name}</VdbField>
            <VdbField label={t("地址")} mono>
              {focusedProfile.host}:{focusedProfile.port}
            </VdbField>
            {renderSavedSecretBox(focusedProfile)}
            <div
              style={{
                fontSize: 12,
                color: "var(--fs-muted)",
                paddingTop: 4,
              }}
            >
              {t("点击左侧 Collection 查看字段 Schema、向量维度和索引详情。")}
            </div>
          </div>
        )
      )}
    </div>
  );
};
