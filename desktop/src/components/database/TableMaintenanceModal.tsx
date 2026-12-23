import React from "react";
import { AlertTriangle, ChevronDown } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { DbSessionSummary } from "../../types";
import { WorkbenchCheckbox, WorkbenchMenuButton } from "../WorkbenchChrome";
import {
  commonTypesForEngine,
  type DatabaseSubDoc,
  qualifiedRelation,
  quoteIdent,
  type TableMaintModalState,
} from "./dbUtils";

export interface TableMaintenanceModalProps {
  session: DbSessionSummary;
  engine: string;
  activeDoc: DatabaseSubDoc | undefined;
  tableMaintModal: TableMaintModalState;
  setTableMaintModal: (next: TableMaintModalState | null) => void;
  reloadCatalog: (sid: number) => Promise<void>;
  loadActiveTablePage: () => Promise<void>;
}

/**
 * MODAL 5: 1:1 QuickColumnAlterDialog & TableMaintenanceDialog (480px)
 * DatabaseCatalogAndTableCRUD.swift:1056-1420
 */
export const TableMaintenanceModal: React.FC<TableMaintenanceModalProps> = ({
  session,
  engine,
  activeDoc,
  tableMaintModal: m,
  setTableMaintModal,
  reloadCatalog,
  loadActiveTablePage,
}) => {
  const { t } = useI18n();

  const qual = qualifiedRelation(
    session.database,
    m.schema,
    m.tableName,
    engine
  );
  const isDestructive =
    m.action === "dropTable" ||
    m.action === "truncateTable" ||
    m.action === "dropColumn";
  const title =
    m.action === "addColumn"
      ? t("新增表字段")
      : m.action === "renameColumn"
      ? t("重命名字段")
      : m.action === "dropColumn"
      ? t("删除表字段")
      : m.action === "renameTable"
      ? t("重命名数据表")
      : m.action === "commentTable"
      ? t("修改表备注")
      : m.action === "duplicateTable"
      ? t("复制数据表")
      : m.action === "truncateTable"
      ? `${t("清空数据表")}「${m.tableName}」？`
      : `${t("删除数据表")}「${m.tableName}」？`;

  const previewSql =
    m.action === "addColumn" && m.inputName.trim()
      ? `ALTER TABLE ${qual} ADD COLUMN ${quoteIdent(
          m.inputName.trim(),
          engine
        )} ${m.colType}${m.nullable ? "" : " NOT NULL"}${
          m.defaultExpr.trim() ? ` DEFAULT ${m.defaultExpr.trim()}` : ""
        };`
      : m.action === "renameColumn" && m.oldColName && m.inputName.trim()
      ? `ALTER TABLE ${qual} RENAME COLUMN ${quoteIdent(
          m.oldColName,
          engine
        )} TO ${quoteIdent(m.inputName.trim(), engine)};`
      : m.action === "dropColumn" && m.oldColName
      ? `ALTER TABLE ${qual} DROP COLUMN ${quoteIdent(m.oldColName, engine)};`
      : m.action === "renameTable" && m.inputName.trim()
      ? engine === "mysql" || engine === "mariadb"
        ? `RENAME TABLE ${qual} TO ${qualifiedRelation(
            session.database,
            m.schema,
            m.inputName.trim(),
            engine
          )};`
        : `ALTER TABLE ${qual} RENAME TO ${quoteIdent(
            m.inputName.trim(),
            engine
          )};`
      : m.action === "duplicateTable" && m.inputName.trim()
      ? `CREATE TABLE ${qualifiedRelation(
          session.database,
          m.schema,
          m.inputName.trim(),
          engine
        )} AS SELECT * FROM ${qual}${m.copyWithData ? "" : " WHERE 1 = 0"};`
      : m.action === "truncateTable"
      ? engine === "sqlite"
        ? `DELETE FROM ${qual};`
        : `TRUNCATE TABLE ${qual};`
      : m.action === "dropTable"
      ? `DROP TABLE ${qual};`
      : "";

  return (
    <div
      className="fs-modal-backdrop"
      onClick={() => setTableMaintModal(null)}
    >
      <div
        className="fs-modal"
        style={{
          width: 480,
          padding: 16,
          display: "flex",
          flexDirection: "column",
          gap: 12,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <div>
          <div
            style={{
              fontSize: 15,
              fontWeight: 600,
              color: isDestructive ? "var(--fs-error)" : "var(--fs-ink)",
            }}
          >
            {title}
          </div>
          <div
            className="fs-mono"
            style={{ fontSize: 11, color: "var(--fs-muted)" }}
          >
            {m.tableName}
          </div>
        </div>

        {m.action === "addColumn" && (
          <>
            <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
              <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {t("字段名")}
              </span>
              <input
                autoFocus
                className="fs-input fs-mono"
                placeholder="status"
                value={m.inputName}
                onChange={(e) =>
                  setTableMaintModal({
                    ...m,
                    inputName: e.target.value,
                  })
                }
              />
            </div>
            <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
              <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {t("数据类型")}
              </span>
              <div style={{ display: "flex", gap: 4 }}>
                <input
                  className="fs-input fs-mono"
                  value={m.colType}
                  onChange={(e) =>
                    setTableMaintModal({
                      ...m,
                      colType: e.target.value,
                    })
                  }
                />
                <WorkbenchMenuButton
                  ariaLabel={t("常用类型")}
                  items={commonTypesForEngine(engine).map((tp) => ({
                    label: tp,
                    onClick: () => setTableMaintModal({ ...m, colType: tp }),
                  }))}
                >
                  <ChevronDown size={11} />
                </WorkbenchMenuButton>
              </div>
            </div>
            <WorkbenchCheckbox
              checked={m.nullable}
              onChange={(nullable) => setTableMaintModal({ ...m, nullable })}
              label={t("允许 NULL")}
            />
            <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
              <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {t("默认值（可选）")}
              </span>
              <input
                className="fs-input fs-mono"
                placeholder={t("留空无默认值")}
                value={m.defaultExpr}
                onChange={(e) =>
                  setTableMaintModal({
                    ...m,
                    defaultExpr: e.target.value,
                  })
                }
              />
            </div>
          </>
        )}

        {m.action === "renameColumn" && (
          <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
            <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {`${t("原字段名")}：${m.oldColName}`}
            </span>
            <input
              autoFocus
              className="fs-input fs-mono"
              value={m.inputName}
              onChange={(e) =>
                setTableMaintModal({
                  ...m,
                  inputName: e.target.value,
                })
              }
            />
          </div>
        )}

        {(m.action === "renameTable" || m.action === "duplicateTable") && (
          <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
            <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("新表名")}
            </span>
            <input
              autoFocus
              className="fs-input fs-mono"
              value={m.inputName}
              onChange={(e) =>
                setTableMaintModal({
                  ...m,
                  inputName: e.target.value,
                })
              }
            />
            {m.action === "duplicateTable" && (
              <WorkbenchCheckbox
                checked={m.copyWithData}
                onChange={(copyWithData) =>
                  setTableMaintModal({ ...m, copyWithData })
                }
                label={t("同时复制表内现有数据")}
              />
            )}
          </div>
        )}

        {isDestructive && (
          <div
            style={{
              display: "flex",
              alignItems: "flex-start",
              gap: 6,
              fontSize: 11,
              color: "var(--fs-warning)",
            }}
          >
            <AlertTriangle
              size={13}
              style={{ flexShrink: 0, marginTop: 1 }}
            />
            <span>
              {m.action === "dropColumn"
                ? `${t("删除字段")}「${m.oldColName}」${t(
                    "将永久清除该列的所有数据，请核对 SQL 后确认。"
                  )}`
                : m.action === "truncateTable"
                ? t("清空操作将永久移除表内全部数据行，表结构与索引保留。")
                : t(
                    "删除数据表将永久清除该表结构及其全部业务数据，不可撤销。"
                  )}
            </span>
          </div>
        )}

        {previewSql && (
          <pre
            className="fs-mono"
            style={{
              margin: 0,
              padding: 8,
              borderRadius: 5,
              background: "var(--fs-listing)",
              color: "var(--fs-accent)",
              fontSize: 11,
              overflowX: "auto",
            }}
          >
            {previewSql}
          </pre>
        )}

        {m.error && (
          <div style={{ fontSize: 11, color: "var(--fs-error)" }}>
            {m.error}
          </div>
        )}

        <div
          style={{
            display: "flex",
            justifyContent: "flex-end",
            gap: 8,
          }}
        >
          <button
            type="button"
            className="fs-btn"
            onClick={() => setTableMaintModal(null)}
          >
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className={`fs-btn ${
              isDestructive ? "fs-btn-danger" : "fs-btn-primary"
            }`}
            disabled={!previewSql}
            onClick={async () => {
              try {
                if (
                  [
                    "dropTable",
                    "truncateTable",
                    "renameTable",
                    "addColumn",
                    "dropColumn",
                  ].includes(m.action)
                ) {
                  await Backend.dbAdminTable({
                    sessionId: session.sessionId,
                    action: m.action as
                      | "dropTable"
                      | "truncateTable"
                      | "renameTable"
                      | "addColumn"
                      | "dropColumn",
                    schema: m.schema,
                    tableName: m.tableName,
                    extra:
                      m.action === "dropColumn"
                        ? m.oldColName || ""
                        : m.inputName.trim(),
                    colType: m.colType,
                    nullable: m.nullable,
                    apply: true,
                  });
                } else {
                  await Backend.dbExecuteSql(session.sessionId, previewSql);
                }
                setTableMaintModal(null);
                await reloadCatalog(session.sessionId);
                if (activeDoc?.kind === "table") {
                  await loadActiveTablePage();
                }
              } catch (err) {
                setTableMaintModal({ ...m, error: String(err) });
              }
            }}
          >
            {isDestructive ? t("确认执行") : t("执行变更")}
          </button>
        </div>
      </div>
    </div>
  );
};
