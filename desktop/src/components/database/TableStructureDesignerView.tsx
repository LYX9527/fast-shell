import React, { useCallback, useEffect, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  Copy,
  Edit3,
  KeyRound,
  Plus,
  RefreshCw,
  Trash2,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  DbObjectEntry,
  DbSessionSummary,
  DbTableStructure,
} from "../../types";
import {
  SyntaxCodeEditor,
  WorkbenchConfirmAlert,
  WorkbenchSegmented,
} from "../WorkbenchChrome";
import type { TableMaintAction } from "./dbUtils";
import {
  TableForeignKeysTabContent,
  TableIndexesTabContent,
} from "./TableIndexesAndForeignKeysTabs";

export interface TableStructureDesignerViewProps {
  session: DbSessionSummary;
  engine: string;
  targetObject: DbObjectEntry;
  allObjects: DbObjectEntry[];
  readOnlyLocked: boolean;
  openTableMaint: (
    action: TableMaintAction,
    rawTarget?: string,
    colName?: string
  ) => void;
  onDbError: (err: unknown) => void;
  onStatusMessage: (msg: string) => void;
}

export const TableStructureDesignerView: React.FC<
  TableStructureDesignerViewProps
> = ({
  session,
  engine,
  targetObject,
  allObjects,
  readOnlyLocked,
  openTableMaint,
  onDbError,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [subTab, setSubTab] = useState<
    "columns" | "indexes" | "foreignKeys" | "ddl"
  >("columns");
  const [structure, setStructure] = useState<DbTableStructure | null>(null);
  const [ddlText, setDdlText] = useState("");
  const [loading, setLoading] = useState(false);
  const [addingIndex, setAddingIndex] = useState(false);
  const [addingFk, setAddingFk] = useState(false);
  const [pendingDrop, setPendingDrop] = useState<{
    action: "dropIndex" | "dropForeignKey";
    name: string;
  } | null>(null);

  const loadStructure = useCallback(async () => {
    setLoading(true);
    try {
      const [st, ddl] = await Promise.all([
        Backend.dbGetTableStructure({
          sessionId: session.sessionId,
          handle: targetObject.handle,
          schema: targetObject.schema || "",
          table: targetObject.name,
        }),
        Backend.dbGetDdl(session.sessionId, targetObject.handle).catch(
          () => null
        ),
      ]);
      setStructure(st);
      setDdlText(st.ddl || ddl?.ddl || "");
    } catch (err) {
      onDbError(err);
    } finally {
      setLoading(false);
    }
  }, [
    session.sessionId,
    targetObject.handle,
    targetObject.schema,
    targetObject.name,
    onDbError,
  ]);

  useEffect(() => {
    void loadStructure();
  }, [loadStructure]);

  const qualifiedTarget = targetObject.schema
    ? `${targetObject.schema}.${targetObject.name}`
    : targetObject.name;

  const cols = structure?.columns || [];
  const indexes = structure?.indexes || [];
  const foreignKeys = structure?.foreignKeys || [];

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
      <div
        className="fs-pane-bar"
        style={{ height: 36, minHeight: 36, gap: 10 }}
      >
        <strong style={{ fontSize: 12.5 }}>
          {`${t("db.designTable")} · ${qualifiedTarget}`}
        </strong>
        <WorkbenchSegmented
          value={subTab}
          onChange={setSubTab}
          items={[
            { value: "columns", label: `${t("db.tabColumns")} (${cols.length})` },
            { value: "indexes", label: `${t("db.tabIndexes")} (${indexes.length})` },
            {
              value: "foreignKeys",
              label: `${t("db.tabForeignKeys")} (${foreignKeys.length})`,
            },
            { value: "ddl", label: t("db.tabDdl") },
          ]}
        />
        <div style={{ flex: 1 }} />
        {subTab === "columns" && (
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            disabled={readOnlyLocked}
            onClick={() => openTableMaint("addColumn", qualifiedTarget)}
          >
            <Plus size={11} />
            <span>{t("添加字段")}</span>
          </button>
        )}
        {subTab === "indexes" && (
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            disabled={readOnlyLocked}
            onClick={() => setAddingIndex(true)}
          >
            <Plus size={11} />
            <span>{t("db.addIndex")}</span>
          </button>
        )}
        {subTab === "foreignKeys" && engine !== "clickhouse" && (
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            disabled={readOnlyLocked}
            onClick={() => setAddingFk(true)}
          >
            <Plus size={11} />
            <span>{t("db.addForeignKey")}</span>
          </button>
        )}
        <button
          type="button"
          className="fs-btn compact"
          disabled={loading}
          onClick={() => void loadStructure()}
        >
          <RefreshCw size={11} />
          <span>{t("db.refresh")}</span>
        </button>
      </div>

      {loading && <div className="fs-activity-line" />}

      <div
        style={{
          flex: 1,
          minHeight: 0,
          overflowY: "auto",
          padding: 12,
          display: "flex",
          flexDirection: "column",
          gap: 10,
        }}
      >
        {subTab === "columns" && (
          <table className="fs-grid-table">
            <thead>
              <tr>
                <th style={{ width: 44 }}>#</th>
                <th>{t("字段名")}</th>
                <th>{t("数据类型")}</th>
                <th style={{ width: 66 }}>{t("主键")}</th>
                <th style={{ width: 66 }}>{t("可空")}</th>
                <th>{t("默认值")}</th>
                <th>{t("备注")}</th>
                <th style={{ width: 96 }}>{t("操作")}</th>
              </tr>
            </thead>
            <tbody>
              {cols.map((c, idx) => {
                const isPk = Boolean(c.primaryKey || c.isPrimaryKey);
                return (
                  <tr key={c.name}>
                    <td className="fs-rownum">{idx + 1}</td>
                    <td className="fs-mono" style={{ fontWeight: 600 }}>
                      {c.name}
                    </td>
                    <td className="fs-mono" style={{ color: "var(--fs-accent)" }}>
                      {c.dataType}
                    </td>
                    <td>
                      {isPk ? (
                        <KeyRound size={12} color="var(--fs-warning)" />
                      ) : (
                        "—"
                      )}
                    </td>
                    <td>{c.nullable ? "YES" : "NO"}</td>
                    <td className="fs-mono">
                      {c.defaultValue ?? c.defaultExpr ?? "—"}
                    </td>
                    <td style={{ color: "var(--fs-muted)" }}>
                      {c.comment || "—"}
                    </td>
                    <td>
                      <div style={{ display: "flex", gap: 4 }}>
                        <button
                          type="button"
                          className="fs-btn-icon sm"
                          disabled={readOnlyLocked}
                          title={t("common.edit")}
                          onClick={() =>
                            openTableMaint("editColumn", qualifiedTarget, c.name)
                          }
                        >
                          <Edit3 size={11} />
                        </button>
                        <button
                          type="button"
                          className="fs-btn-icon sm"
                          disabled={readOnlyLocked || cols.length <= 1}
                          title={t("common.delete")}
                          onClick={() =>
                            openTableMaint("dropColumn", qualifiedTarget, c.name)
                          }
                        >
                          <Trash2 size={11} />
                        </button>
                      </div>
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        )}

        {subTab === "indexes" && (
          <TableIndexesTabContent
            cols={cols}
            indexes={indexes}
            addingIndex={addingIndex}
            setAddingIndex={setAddingIndex}
            defaultIndexName={`idx_${targetObject.name}_${indexes.length + 1}`}
            readOnlyLocked={readOnlyLocked}
            onRequestDropIndex={(name) =>
              setPendingDrop({ action: "dropIndex", name })
            }
            onCreateIndex={async ({ name, columns, unique, indexType }) => {
              if (readOnlyLocked) {
                onDbError(t("db.readOnlyInterceptMsg"));
                return;
              }
              setLoading(true);
              try {
                await Backend.dbManageIndexOrFk(session.sessionId, {
                  action: "createIndex",
                  schema: targetObject.schema || "",
                  table: targetObject.name,
                  name,
                  columns,
                  unique,
                  indexType,
                  apply: true,
                });
                setAddingIndex(false);
                await loadStructure();
                onStatusMessage(t("common.done"));
              } catch (err) {
                onDbError(err);
              } finally {
                setLoading(false);
              }
            }}
          />
        )}

        {subTab === "foreignKeys" && (
          <TableForeignKeysTabContent
            sessionId={session.sessionId}
            cols={cols}
            foreignKeys={foreignKeys}
            allObjects={allObjects}
            addingFk={addingFk}
            setAddingFk={setAddingFk}
            defaultFkName={`fk_${targetObject.name}_${foreignKeys.length + 1}`}
            readOnlyLocked={readOnlyLocked}
            onRequestDropFk={(name) =>
              setPendingDrop({ action: "dropForeignKey", name })
            }
            onCreateFk={async ({
              name,
              localCol,
              refTable,
              refCol,
              onDelete,
              onUpdate,
            }) => {
              if (readOnlyLocked) {
                onDbError(t("db.readOnlyInterceptMsg"));
                return;
              }
              const refObj = allObjects.find((o) => o.name === refTable);
              setLoading(true);
              try {
                await Backend.dbManageIndexOrFk(session.sessionId, {
                  action: "addForeignKey",
                  schema: targetObject.schema || "",
                  table: targetObject.name,
                  name,
                  columns: [localCol],
                  refSchema: refObj?.schema || targetObject.schema || "",
                  refTable,
                  refColumns: [refCol],
                  onDelete,
                  onUpdate,
                  apply: true,
                });
                setAddingFk(false);
                await loadStructure();
                onStatusMessage(t("common.done"));
              } catch (err) {
                onDbError(err);
              } finally {
                setLoading(false);
              }
            }}
          />
        )}

        {subTab === "ddl" && (
          <div
            style={{
              display: "flex",
              flexDirection: "column",
              gap: 8,
              flex: 1,
              minHeight: 0,
            }}
          >
            <div style={{ display: "flex", justifyContent: "flex-end" }}>
              <button
                type="button"
                className="fs-btn compact"
                disabled={!ddlText}
                onClick={async () => {
                  await writeText(ddlText);
                  onStatusMessage(t("common.copied"));
                }}
              >
                <Copy size={11} />
                <span>{t("复制 SQL")}</span>
              </button>
            </div>
            <SyntaxCodeEditor
              readOnly
              language="sql"
              value={ddlText || "--"}
              style={{ flex: 1, minHeight: 240 }}
            />
          </div>
        )}
      </div>

      {pendingDrop && (
        <WorkbenchConfirmAlert
          title={`${
            pendingDrop.action === "dropIndex"
              ? t("db.dropIndex")
              : t("db.dropForeignKey")
          } "${pendingDrop.name}"?`}
          confirmLabel={t("common.delete")}
          danger
          onCancel={() => setPendingDrop(null)}
          onConfirm={async () => {
            const act = pendingDrop;
            setPendingDrop(null);
            setLoading(true);
            try {
              await Backend.dbManageIndexOrFk(session.sessionId, {
                action: act.action,
                schema: targetObject.schema || "",
                table: targetObject.name,
                name: act.name,
                apply: true,
              });
              await loadStructure();
              onStatusMessage(t("common.done"));
            } catch (err) {
              onDbError(err);
            } finally {
              setLoading(false);
            }
          }}
        />
      )}
    </div>
  );
};
