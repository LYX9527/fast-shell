import React, { useEffect, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { Copy, Cpu, Database, MoreHorizontal } from "lucide-react";
import { useI18n } from "../../i18n";
import type {
  ConnectionGroup,
  ConnectionProfile,
  DbColumnInfo,
  DbDdlInfo,
  DbObjectEntry,
  ServerMetricsSnapshot,
  TransferJobItem,
  WorkspaceTab,
} from "../../types";
import { TerminalInspectorPane } from "../TerminalInspectorPane";
import type { VectorInspectedCollection } from "../VectorApiDesktopPanes";
import { WorkbenchMenuButton } from "../WorkbenchChrome";
import { ENGINE_TITLES, type DbTabCatalogState } from "./workbenchHelpers";

export interface WorkbenchRightInspectorProps {
  effectiveShowInspector: boolean;
  inspectorWidth: number;
  onChangeInspectorWidth: (width: number) => void;
  focusedTab?: WorkspaceTab;
  focusedProfile?: ConnectionProfile;
  previewedProfile: ConnectionProfile | null;
  groups: ConnectionGroup[];
  showInspectorTools: boolean;
  showInspectorSftp: boolean;
  onCloseInspectorTools: () => void;
  sshMetrics: ServerMetricsSnapshot | null;
  sshFacts: Record<string, string>;
  onConnectPreview: (profile: ConnectionProfile) => void;
  onEditProfile: (profile: ConnectionProfile) => void;
  onReconnectTab: (tab: WorkspaceTab) => void;
  onCloseTab: (tabId: string) => void;
  onRecordTransfer: (job: TransferJobItem) => void;
  inspectedDbObject: DbObjectEntry | null;
  inspectorColumns: DbColumnInfo[];
  inspectorDdl: DbDdlInfo | null;
  dbCatalogByTab: Record<string, DbTabCatalogState>;
  onSetDbCatalogByTab: React.Dispatch<
    React.SetStateAction<Record<string, DbTabCatalogState>>
  >;
  inspectedVdb: VectorInspectedCollection | null;
  onToast: (msg: string) => void;
}

const InspectorField: React.FC<{
  label: string;
  mono?: boolean;
  fontSize?: number;
  children: React.ReactNode;
}> = ({ label, mono, fontSize, children }) => (
  <div>
    <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>{label}</div>
    <div className={mono ? "fs-mono" : undefined} style={fontSize ? { fontSize } : undefined}>
      {children}
    </div>
  </div>
);

const CODE_PRE_STYLE: React.CSSProperties = {
  margin: 0,
  padding: 9,
  fontSize: 11,
  whiteSpace: "pre-wrap",
  wordBreak: "break-word",
};

export const WorkbenchRightInspector: React.FC<WorkbenchRightInspectorProps> = ({
  effectiveShowInspector,
  inspectorWidth,
  onChangeInspectorWidth,
  focusedTab,
  focusedProfile,
  previewedProfile,
  groups,
  showInspectorTools,
  showInspectorSftp,
  onCloseInspectorTools,
  sshMetrics,
  sshFacts,
  onConnectPreview,
  onEditProfile,
  onReconnectTab,
  onCloseTab,
  onRecordTransfer,
  inspectedDbObject,
  inspectorColumns,
  inspectorDdl,
  dbCatalogByTab,
  onSetDbCatalogByTab,
  inspectedVdb,
  onToast,
}) => {
  const { t } = useI18n();
  const [dbInspectorMode, setDbInspectorMode] = useState<"columns" | "ddl">("columns");
  const [vdbInspectorTab, setVdbInspectorTab] = useState<
    "schema" | "indexes" | "entity" | "json"
  >("schema");

  useEffect(() => {
    if (inspectedVdb?.selectedPoint) setVdbInspectorTab("entity");
  }, [inspectedVdb]);

  if (!effectiveShowInspector) return null;

  const qualifiedInspectedDbName = inspectedDbObject
    ? inspectedDbObject.schema
      ? `${inspectedDbObject.schema}.${inspectedDbObject.name}`
      : inspectedDbObject.name
    : "";

  return (
    <>
      <div
        className="fs-pane-divider"
        onDoubleClick={() => onChangeInspectorWidth(271)}
        onMouseDown={(e) => {
          const startX = e.clientX;
          const startW = inspectorWidth;
          const onMove = (ev: MouseEvent) => {
            onChangeInspectorWidth(
              Math.min(560, Math.max(232, startW - (ev.clientX - startX)))
            );
          };
          const onUp = () => {
            window.removeEventListener("mousemove", onMove);
            window.removeEventListener("mouseup", onUp);
          };
          window.addEventListener("mousemove", onMove);
          window.addEventListener("mouseup", onUp);
        }}
      />

      <aside className="fs-inspector" style={{ width: inspectorWidth }}>
        {!focusedTab ||
        focusedTab.kind === "localTerminal" ||
        focusedTab.kind === "ssh" ? (
          <TerminalInspectorPane
            activeTab={focusedTab}
            activeProfile={focusedProfile}
            previewedProfile={previewedProfile}
            groups={groups}
            showTools={showInspectorTools}
            showSftp={showInspectorSftp}
            sshMetrics={sshMetrics}
            sshFacts={sshFacts}
            onCloseTools={onCloseInspectorTools}
            onConnectPreview={onConnectPreview}
            onEditProfile={onEditProfile}
            onReconnectTab={onReconnectTab}
            onCloseTab={onCloseTab}
            onRecordTransfer={onRecordTransfer}
            onToast={onToast}
          />
        ) : focusedTab.kind === "database" ? (
          <div style={{ display: "flex", flexDirection: "column", flex: 1, minHeight: 0 }}>
            <div className="fs-inspector-hdr">
              <Database size={13} color="var(--fs-accent)" />
              <span>{inspectedDbObject ? t("db.objectDetails") : t("db.connectionInfo")}</span>
            </div>

            {inspectedDbObject ? (
              <>
                <div
                  style={{
                    padding: 9,
                    borderBottom: "1px solid var(--fs-track)",
                    display: "flex",
                    flexDirection: "column",
                    gap: 5,
                  }}
                >
                  <div style={{ fontSize: 13, fontWeight: 600 }}>{inspectedDbObject.name}</div>
                  {inspectedDbObject.schema && (
                    <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                      {inspectedDbObject.schema}
                    </div>
                  )}
                  <div style={{ display: "flex", alignItems: "center", gap: 5 }}>
                    <button
                      className={`fs-inspector-tab ${dbInspectorMode === "columns" ? "active" : ""}`}
                      onClick={() => setDbInspectorMode("columns")}
                    >
                      {t("db.columnsTab")}
                    </button>
                    <button
                      className={`fs-inspector-tab ${dbInspectorMode === "ddl" ? "active" : ""}`}
                      onClick={() => setDbInspectorMode("ddl")}
                    >
                      {t("db.ddlTab")}
                    </button>
                    <div style={{ flex: 1 }} />
                    {dbInspectorMode === "ddl" && inspectorDdl && (
                      <button
                        className="fs-btn compact"
                        onClick={async () => {
                          await writeText(inspectorDdl.ddl);
                          onToast(t("已复制 DDL"));
                        }}
                      >
                        <Copy size={11} /> {t("复制 DDL")}
                      </button>
                    )}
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
                  {dbInspectorMode === "columns" ? (
                    inspectorColumns.map((col, idx) => (
                      <div
                        key={idx}
                        style={{
                          display: "flex",
                          alignItems: "flex-start",
                          gap: 8,
                          padding: "6px 8px",
                          background: idx % 2 === 0 ? "var(--fs-listing)" : "var(--fs-surface)",
                        }}
                      >
                        <span
                          className="fs-mono"
                          style={{
                            width: 21,
                            textAlign: "right",
                            fontSize: 10,
                            color: "var(--fs-muted)",
                          }}
                        >
                          {col.position || idx + 1}
                        </span>
                        <div
                          style={{
                            flex: 1,
                            minWidth: 0,
                            display: "flex",
                            flexDirection: "column",
                            gap: 3,
                          }}
                        >
                          <span className="fs-mono" style={{ fontSize: 11, fontWeight: 500 }}>
                            {col.name}
                          </span>
                          <span className="fs-mono" style={{ fontSize: 10, color: "var(--fs-accent)" }}>
                            {col.dataType}
                          </span>
                          {col.comment && (
                            <span style={{ fontSize: 10, color: "var(--fs-muted)" }}>
                              {col.comment}
                            </span>
                          )}
                        </div>
                        {!col.nullable && (
                          <span
                            className="fs-mono"
                            style={{
                              fontSize: 8.5,
                              padding: "2px 4px",
                              borderRadius: 3,
                              background: "var(--fs-track)",
                              color: "var(--fs-muted)",
                            }}
                          >
                            NOT NULL
                          </span>
                        )}
                        {inspectedDbObject.objectType.toLowerCase() === "table" && (
                          <WorkbenchMenuButton
                            ariaLabel={t("字段操作")}
                            align="right"
                            className="fs-btn-icon sm"
                            style={{ width: 18, height: 18 }}
                            items={[
                              {
                                label: t("重命名字段…"),
                                onClick: () =>
                                  onSetDbCatalogByTab((prev) => ({
                                    ...prev,
                                    [focusedTab.id]: {
                                      ...prev[focusedTab.id],
                                      action: {
                                        kind: "renameColumn",
                                        payload: `${qualifiedInspectedDbName}::${col.name}`,
                                        nonce: Date.now(),
                                      },
                                    },
                                  })),
                              },
                              {
                                label: t("删除字段…"),
                                danger: true,
                                separatorBefore: true,
                                onClick: () =>
                                  onSetDbCatalogByTab((prev) => ({
                                    ...prev,
                                    [focusedTab.id]: {
                                      ...prev[focusedTab.id],
                                      action: {
                                        kind: "dropColumn",
                                        payload: `${qualifiedInspectedDbName}::${col.name}`,
                                        nonce: Date.now(),
                                      },
                                    },
                                  })),
                              },
                            ]}
                          >
                            <MoreHorizontal size={11} />
                          </WorkbenchMenuButton>
                        )}
                      </div>
                    ))
                  ) : (
                    <pre className="fs-mono" style={CODE_PRE_STYLE}>
                      {inspectorDdl?.ddl || t("没有可显示的定义。")}
                    </pre>
                  )}
                </div>
              </>
            ) : (
              <div
                style={{
                  padding: 9,
                  display: "flex",
                  flexDirection: "column",
                  gap: 9,
                  overflowY: "auto",
                }}
              >
                {focusedProfile && (
                  <>
                    <InspectorField label={t("类型")} fontSize={12}>
                      {t(ENGINE_TITLES[focusedProfile.engine] || focusedProfile.engine.toUpperCase())}
                      {focusedProfile.engine !== "sqlite" ? ` ${t("服务器")}` : ""}
                    </InspectorField>
                    <InspectorField label={t("连接")} fontSize={12}>
                      {focusedProfile.name}
                    </InspectorField>
                    {focusedProfile.engine !== "sqlite" && (
                      <>
                        <InspectorField label={t("地址")} mono fontSize={12}>
                          {focusedProfile.host}:{focusedProfile.port}
                        </InspectorField>
                        {focusedProfile.user && (
                          <InspectorField label={t("用户名")} mono fontSize={12}>
                            {focusedProfile.user}
                          </InspectorField>
                        )}
                        <InspectorField label="TLS" fontSize={12}>
                          {focusedProfile.tlsMode === "automatic"
                            ? t("自动（默认）")
                            : focusedProfile.tlsMode}
                        </InspectorField>
                      </>
                    )}
                    {dbCatalogByTab[focusedTab.id]?.session?.database && (
                      <InspectorField label={t("数据库")} fontSize={12}>
                        {dbCatalogByTab[focusedTab.id]?.session?.database}
                      </InspectorField>
                    )}
                    <div style={{ fontSize: 12, color: "var(--fs-muted)", paddingTop: 4 }}>
                      {t("db.selectObjectHint")}
                    </div>
                  </>
                )}
              </div>
            )}
          </div>
        ) : (
          <div style={{ display: "flex", flexDirection: "column", flex: 1, minHeight: 0 }}>
            <div className="fs-inspector-hdr">
              <Cpu size={13} color="var(--fs-accent)" />
              <span>{inspectedVdb ? t("Collection 详情") : t("db.connectionInfo")}</span>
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
                  {inspectedVdb.count != null && (
                    <div className="fs-mono" style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                      {inspectedVdb.count} {t("条")}
                    </div>
                  )}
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
                        className={`fs-inspector-tab ${vdbInspectorTab === tb.id ? "active" : ""}`}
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
                    [
                      { name: inspectedVdb.primaryField, type: "Int64 / VarChar", pk: true, dim: undefined },
                      { name: inspectedVdb.vectorField, type: "FloatVector", pk: false, dim: inspectedVdb.dimension },
                      { name: "payload / metadata", type: "JSON", pk: false, dim: undefined },
                    ].map((fld, idx) => (
                      <div
                        key={fld.name}
                        style={{
                          padding: "7px 9px",
                          background: idx % 2 === 0 ? "var(--fs-listing)" : "var(--fs-surface)",
                          display: "flex",
                          flexDirection: "column",
                          gap: 4,
                        }}
                      >
                        <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between" }}>
                          <span className="fs-mono" style={{ fontSize: 11, fontWeight: 500 }}>
                            {fld.name}
                          </span>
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
                              PK · AUTO
                            </span>
                          )}
                          {fld.dim && (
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
                              {fld.dim}D
                            </span>
                          )}
                        </div>
                        <span
                          className="fs-mono"
                          style={{ fontSize: 10, color: fld.dim ? "var(--fs-accent)" : "var(--fs-muted)" }}
                        >
                          {fld.type}
                        </span>
                      </div>
                    ))}

                  {vdbInspectorTab === "indexes" && (
                    <div style={{ padding: 9 }}>
                      <div
                        style={{
                          padding: 8,
                          borderRadius: 5,
                          background: "var(--fs-surface)",
                          display: "flex",
                          flexDirection: "column",
                          gap: 4,
                        }}
                      >
                        <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center" }}>
                          <strong className="fs-mono">{inspectedVdb.vectorField}</strong>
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
                            {inspectedVdb.distance}
                          </span>
                        </div>
                        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                          {t("索引类型")}：HNSW / AUTOINDEX
                        </div>
                      </div>
                    </div>
                  )}

                  {vdbInspectorTab === "entity" && (
                    <div style={{ padding: 9 }}>
                      {inspectedVdb.selectedPoint ? (
                        <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
                          {inspectedVdb.selectedPoint.score != null && (
                            <div style={{ display: "flex", justifyContent: "space-between" }}>
                              <span style={{ color: "var(--fs-muted)" }}>{t("相似度 / 距离")}</span>
                              <strong className="fs-mono" style={{ color: "var(--fs-good)" }}>
                                {inspectedVdb.selectedPoint.score.toFixed(6)}
                              </strong>
                            </div>
                          )}
                          <pre
                            className="fs-mono"
                            style={{ margin: 0, fontSize: 11, whiteSpace: "pre-wrap", wordBreak: "break-word" }}
                          >
                            {inspectedVdb.selectedPoint.payloadJson}
                          </pre>
                        </div>
                      ) : (
                        <div style={{ color: "var(--fs-muted)" }}>
                          {t("在数据或检索结果表格中选中一行，即可在此查看完整 Payload 与向量 JSON。")}
                        </div>
                      )}
                    </div>
                  )}

                  {vdbInspectorTab === "json" && (
                    <pre className="fs-mono" style={CODE_PRE_STYLE}>
                      {JSON.stringify(
                        {
                          name: inspectedVdb.name,
                          dimension: inspectedVdb.dimension,
                          distance: inspectedVdb.distance,
                          count: inspectedVdb.count,
                          status: inspectedVdb.status,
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
                <div style={{ padding: 9, display: "flex", flexDirection: "column", gap: 9 }}>
                  <InspectorField label={t("引擎")}>
                    {focusedProfile.engine.toUpperCase()}
                  </InspectorField>
                  <InspectorField label={t("名称")}>{focusedProfile.name}</InspectorField>
                  <InspectorField label={t("地址")} mono>
                    {focusedProfile.host}:{focusedProfile.port}
                  </InspectorField>
                  <div style={{ fontSize: 12, color: "var(--fs-muted)", paddingTop: 4 }}>
                    {t("点击左侧 Collection 查看字段 Schema、向量维度和索引详情。")}
                  </div>
                </div>
              )
            )}
          </div>
        )}
      </aside>
    </>
  );
};
