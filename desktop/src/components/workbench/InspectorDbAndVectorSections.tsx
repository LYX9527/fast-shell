import React, { useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  AlertTriangle,
  Copy,
  Database,
  MoreHorizontal,
  Plus,
} from "lucide-react";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  DbColumnInfo,
  DbDdlInfo,
  DbObjectEntry,
  WorkspaceTab,
} from "../../types";
import { SyntaxCodeEditor, WorkbenchMenuButton } from "../WorkbenchChrome";
import { ENGINE_TITLES, type DbTabCatalogState } from "./workbenchHelpers";

export { VectorDbRightInspectorSection } from "./InspectorVectorDbSection";

export const InspectorField: React.FC<{
  label: string;
  mono?: boolean;
  fontSize?: number;
  children: React.ReactNode;
}> = ({ label, mono, fontSize, children }) => (
  <div>
    <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>{label}</div>
    <div
      className={mono ? "fs-mono" : undefined}
      style={fontSize ? { fontSize } : undefined}
    >
      {children}
    </div>
  </div>
);

export const DatabaseRightInspectorSection: React.FC<{
  focusedTab: WorkspaceTab;
  focusedProfile?: ConnectionProfile;
  inspectedDbObject: DbObjectEntry | null;
  inspectorColumns: DbColumnInfo[];
  inspectorDdl: DbDdlInfo | null;
  dbCatalogByTab: Record<string, DbTabCatalogState>;
  onSetDbCatalogByTab: React.Dispatch<
    React.SetStateAction<Record<string, DbTabCatalogState>>
  >;
  renderSavedSecretBox: (profile: ConnectionProfile) => React.ReactNode;
  onToast: (msg: string) => void;
}> = ({
  focusedTab,
  focusedProfile,
  inspectedDbObject,
  inspectorColumns,
  inspectorDdl,
  dbCatalogByTab,
  onSetDbCatalogByTab,
  renderSavedSecretBox,
  onToast,
}) => {
  const { t } = useI18n();
  const [dbInspectorMode, setDbInspectorMode] = useState<"columns" | "ddl">(
    "columns"
  );

  const qualifiedInspectedDbName = inspectedDbObject
    ? inspectedDbObject.schema
      ? `${inspectedDbObject.schema}.${inspectedDbObject.name}`
      : inspectedDbObject.name
    : "";

  const isEditableTable = Boolean(
    inspectedDbObject &&
      !inspectedDbObject.objectType.toUpperCase().includes("VIEW")
  );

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
        <Database size={13} color="var(--fs-accent)" />
        <span>
          {inspectedDbObject ? t("db.objectDetails") : t("db.connectionInfo")}
        </span>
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
            <div style={{ fontSize: 13, fontWeight: 600 }}>
              {inspectedDbObject.name}
            </div>
            {inspectedDbObject.schema && (
              <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {inspectedDbObject.schema}
              </div>
            )}
            <div style={{ display: "flex", alignItems: "center", gap: 5 }}>
              <button
                className={`fs-inspector-tab ${
                  dbInspectorMode === "columns" ? "active" : ""
                }`}
                onClick={() => setDbInspectorMode("columns")}
              >
                {t("db.columnsTab")}
              </button>
              <button
                className={`fs-inspector-tab ${
                  dbInspectorMode === "ddl" ? "active" : ""
                }`}
                onClick={() => setDbInspectorMode("ddl")}
              >
                {t("db.ddlTab")}
              </button>
              <div style={{ flex: 1 }} />
              {dbInspectorMode === "columns" && isEditableTable && (
                <button
                  type="button"
                  className="fs-btn compact"
                  onClick={() =>
                    onSetDbCatalogByTab((prev) => ({
                      ...prev,
                      [focusedTab.id]: {
                        ...prev[focusedTab.id],
                        action: {
                          kind: "addColumn",
                          payload: qualifiedInspectedDbName,
                          nonce: Date.now(),
                        },
                      },
                    }))
                  }
                >
                  <Plus size={11} />
                  <span>{t("新增字段")}</span>
                </button>
              )}
              {dbInspectorMode === "ddl" && inspectorDdl && (
                <button
                  className="fs-btn compact"
                  onClick={async () => {
                    await writeText(inspectorDdl.ddl);
                    onToast(
                      inspectorDdl.truncated
                        ? t("已复制当前显示的 DDL（已截断）")
                        : t("已复制 DDL")
                    );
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
              display: "flex",
              flexDirection: "column",
              minHeight: 0,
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
                    background:
                      idx % 2 === 0 ? "var(--fs-listing)" : "var(--fs-surface)",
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
                    <span
                      className="fs-mono"
                      style={{ fontSize: 11, fontWeight: 500 }}
                    >
                      {col.name}
                    </span>
                    <span
                      className="fs-mono"
                      style={{ fontSize: 10, color: "var(--fs-accent)" }}
                    >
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
                  {isEditableTable && (
                    <WorkbenchMenuButton
                      ariaLabel={t("字段操作")}
                      align="right"
                      className="fs-btn-icon sm"
                      style={{ width: 18, height: 18 }}
                      items={[
                        {
                          label: t("编辑字段…"),
                          onClick: () =>
                            onSetDbCatalogByTab((prev) => ({
                              ...prev,
                              [focusedTab.id]: {
                                ...prev[focusedTab.id],
                                action: {
                                  kind: "editColumn",
                                  payload: `${qualifiedInspectedDbName}::${col.name}`,
                                  nonce: Date.now(),
                                },
                              },
                            })),
                        },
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
            ) : inspectorDdl ? (
              <div
                style={{
                  display: "flex",
                  flexDirection: "column",
                  flex: 1,
                  minHeight: 0,
                }}
              >
                {(inspectorDdl.approximate || inspectorDdl.truncated) && (
                  <div
                    style={{
                      display: "flex",
                      alignItems: "center",
                      gap: 6,
                      padding: "7px 9px",
                      fontSize: 11,
                      color: "var(--fs-warning)",
                      background: "var(--fs-surface)",
                      borderBottom: "1px solid var(--fs-track)",
                    }}
                  >
                    <AlertTriangle size={12} />
                    <span>
                      {inspectorDdl.approximate
                        ? inspectorDdl.truncated
                          ? t("按元数据重建，已截断")
                          : t("按元数据重建，不是完整备份")
                        : t("定义过长，已截断")}
                    </span>
                  </div>
                )}
                <SyntaxCodeEditor
                  language="sql"
                  value={inspectorDdl.ddl}
                  readOnly
                  style={{ border: "none", borderRadius: 0, flex: 1 }}
                />
              </div>
            ) : (
              <div
                style={{ padding: 9, fontSize: 12, color: "var(--fs-muted)" }}
              >
                {t("没有可显示的定义。")}
              </div>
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
                {t(
                  ENGINE_TITLES[focusedProfile.engine] ||
                    focusedProfile.engine.toUpperCase()
                )}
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
                  {renderSavedSecretBox(focusedProfile)}
                </>
              )}
              {dbCatalogByTab[focusedTab.id]?.session?.database && (
                <InspectorField label={t("数据库")} fontSize={12}>
                  {dbCatalogByTab[focusedTab.id]?.session?.database}
                </InspectorField>
              )}
              <div
                style={{
                  fontSize: 12,
                  color: "var(--fs-muted)",
                  paddingTop: 4,
                }}
              >
                {t("db.selectObjectHint")}
              </div>
            </>
          )}
        </div>
      )}
    </div>
  );
};
