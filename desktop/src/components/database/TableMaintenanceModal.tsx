import React, { useMemo, useState } from "react";
import { AlertTriangle, ChevronDown } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { DbObjectEntry, DbSessionSummary } from "../../types";
import { WorkbenchCheckbox, WorkbenchMenuButton } from "../WorkbenchChrome";
import {
  commonTypesForEngine,
  type DatabaseSubDoc,
  qualifiedRelation,
  quoteIdent,
  quoteLiteral,
  type TableMaintModalState,
} from "./dbUtils";

export interface TableMaintenanceModalProps {
  session: DbSessionSummary;
  engine: string;
  activeDoc: DatabaseSubDoc | undefined;
  objects: DbObjectEntry[];
  tableMaintModal: TableMaintModalState;
  setTableMaintModal: (next: TableMaintModalState | null) => void;
  reloadCatalog: (sid: number) => Promise<void>;
  loadActiveTablePage: () => Promise<void>;
  onSelectObjectForInspector: (
    sessionId: number | null,
    obj: DbObjectEntry | null
  ) => void;
}

function buildMaintenanceStatements(
  m: TableMaintModalState,
  database: string,
  engine: string
): string[] {
  const qual = qualifiedRelation(database, m.schema, m.tableName, engine);

  if (m.action === "addColumn") {
    const colName = m.inputName.trim();
    const colType = m.colType.trim();
    if (!colName || !colType) return [];
    const qCol = quoteIdent(colName, engine);
    const defPart = m.defaultExpr.trim()
      ? ` DEFAULT ${m.defaultExpr.trim()}`
      : "";
    const nullPart =
      !m.nullable && engine !== "clickhouse" ? " NOT NULL" : "";
    const cmt = m.comment.trim();

    if (["mysql", "mariadb", "clickhouse"].includes(engine)) {
      const cmtPart = cmt ? ` COMMENT ${quoteLiteral(cmt)}` : "";
      return [
        `ALTER TABLE ${qual} ADD COLUMN ${qCol} ${colType}${nullPart}${defPart}${cmtPart}`,
      ];
    }
    if (engine === "sqlserver") {
      return [
        `ALTER TABLE ${qual} ADD ${qCol} ${colType}${nullPart}${defPart}`,
      ];
    }
    if (engine === "oracle" || engine === "dm") {
      const stmts = [
        `ALTER TABLE ${qual} ADD (${qCol} ${colType}${defPart}${nullPart})`,
      ];
      if (cmt) {
        stmts.push(
          `COMMENT ON COLUMN ${qual}.${qCol} IS ${quoteLiteral(cmt)}`
        );
      }
      return stmts;
    }
    const stmts = [
      `ALTER TABLE ${qual} ADD COLUMN ${qCol} ${colType}${nullPart}${defPart}`,
    ];
    if (cmt && engine !== "sqlite") {
      stmts.push(`COMMENT ON COLUMN ${qual}.${qCol} IS ${quoteLiteral(cmt)}`);
    }
    return stmts;
  }

  if (m.action === "editColumn") {
    const oldName = (m.oldColName || "").trim();
    const newName = m.inputName.trim();
    const colType = m.colType.trim();
    if (!oldName || !newName || !colType) return [];
    const qOld = quoteIdent(oldName, engine);
    const qNew = quoteIdent(newName, engine);
    const renamed = newName !== oldName;
    const def = m.defaultExpr.trim();
    const cmt = m.comment.trim();

    if (engine === "mysql" || engine === "mariadb") {
      const nullSql = m.nullable ? " NULL" : " NOT NULL";
      const defSql = def ? ` DEFAULT ${def}` : "";
      const cmtSql = cmt ? ` COMMENT ${quoteLiteral(cmt)}` : "";
      if (renamed) {
        return [
          `ALTER TABLE ${qual} CHANGE COLUMN ${qOld} ${qNew} ${colType}${nullSql}${defSql}${cmtSql}`,
        ];
      }
      return [
        `ALTER TABLE ${qual} MODIFY COLUMN ${qNew} ${colType}${nullSql}${defSql}${cmtSql}`,
      ];
    }

    if (engine === "postgres" || engine === "kingbase") {
      const stmts: string[] = [];
      if (renamed) {
        stmts.push(`ALTER TABLE ${qual} RENAME COLUMN ${qOld} TO ${qNew}`);
      }
      if (!m.origColType || colType !== m.origColType) {
        stmts.push(`ALTER TABLE ${qual} ALTER COLUMN ${qNew} TYPE ${colType}`);
      }
      if (m.origNullable === undefined || m.nullable !== m.origNullable) {
        stmts.push(
          `ALTER TABLE ${qual} ALTER COLUMN ${qNew} ${
            m.nullable ? "DROP NOT NULL" : "SET NOT NULL"
          }`
        );
      }
      if (def) {
        stmts.push(`ALTER TABLE ${qual} ALTER COLUMN ${qNew} SET DEFAULT ${def}`);
      }
      if (cmt !== (m.origComment || "")) {
        stmts.push(`COMMENT ON COLUMN ${qual}.${qNew} IS ${quoteLiteral(cmt)}`);
      }
      if (stmts.length === 0) {
        stmts.push(`ALTER TABLE ${qual} ALTER COLUMN ${qNew} TYPE ${colType}`);
      }
      return stmts;
    }

    if (engine === "oracle" || engine === "dm") {
      const stmts: string[] = [];
      if (renamed) {
        stmts.push(`ALTER TABLE ${qual} RENAME COLUMN ${qOld} TO ${qNew}`);
      }
      const defSql = def ? ` DEFAULT ${def}` : "";
      const nullSql =
        m.origNullable !== undefined && m.nullable === m.origNullable
          ? ""
          : m.nullable
          ? " NULL"
          : " NOT NULL";
      stmts.push(
        `ALTER TABLE ${qual} MODIFY (${qNew} ${colType}${defSql}${nullSql})`
      );
      if (cmt !== (m.origComment || "")) {
        stmts.push(`COMMENT ON COLUMN ${qual}.${qNew} IS ${quoteLiteral(cmt)}`);
      }
      return stmts;
    }

    if (engine === "sqlserver") {
      const stmts: string[] = [];
      if (renamed) {
        const sch = m.schema || "dbo";
        stmts.push(
          `EXEC sp_rename ${quoteLiteral(
            `${sch}.${m.tableName}.${oldName}`
          )}, ${quoteLiteral(newName)}, 'COLUMN'`
        );
      }
      stmts.push(
        `ALTER TABLE ${qual} ALTER COLUMN ${qNew} ${colType} ${
          m.nullable ? "NULL" : "NOT NULL"
        }`
      );
      return stmts;
    }

    if (engine === "clickhouse") {
      const stmts: string[] = [];
      if (renamed) {
        stmts.push(`ALTER TABLE ${qual} RENAME COLUMN ${qOld} TO ${qNew}`);
      }
      const defSql = def ? ` DEFAULT ${def}` : "";
      const cmtSql = cmt ? ` COMMENT ${quoteLiteral(cmt)}` : "";
      stmts.push(
        `ALTER TABLE ${qual} MODIFY COLUMN ${qNew} ${colType}${defSql}${cmtSql}`
      );
      return stmts;
    }

    // sqlite: supports RENAME COLUMN directly
    if (renamed) {
      return [`ALTER TABLE ${qual} RENAME COLUMN ${qOld} TO ${qNew}`];
    }
    return [];
  }

  if (m.action === "renameColumn") {
    if (!m.oldColName || !m.inputName.trim() || m.inputName.trim() === m.oldColName)
      return [];
    if (engine === "sqlserver") {
      const sch = m.schema || "dbo";
      return [
        `EXEC sp_rename ${quoteLiteral(
          `${sch}.${m.tableName}.${m.oldColName}`
        )}, ${quoteLiteral(m.inputName.trim())}, 'COLUMN'`,
      ];
    }
    return [
      `ALTER TABLE ${qual} RENAME COLUMN ${quoteIdent(
        m.oldColName,
        engine
      )} TO ${quoteIdent(m.inputName.trim(), engine)}`,
    ];
  }

  if (m.action === "dropColumn") {
    if (!m.oldColName) return [];
    return [
      `ALTER TABLE ${qual} DROP COLUMN ${quoteIdent(m.oldColName, engine)}`,
    ];
  }

  if (m.action === "renameTable") {
    const nextTbl = m.inputName.trim();
    if (!nextTbl || nextTbl === m.tableName) return [];
    if (["mysql", "mariadb", "clickhouse"].includes(engine)) {
      return [
        `RENAME TABLE ${qual} TO ${qualifiedRelation(
          database,
          m.schema,
          nextTbl,
          engine
        )}`,
      ];
    }
    if (engine === "sqlserver") {
      const sch = m.schema || "dbo";
      return [
        `EXEC sp_rename ${quoteLiteral(
          `${sch}.${m.tableName}`
        )}, ${quoteLiteral(nextTbl)}`,
      ];
    }
    return [`ALTER TABLE ${qual} RENAME TO ${quoteIdent(nextTbl, engine)}`];
  }

  if (m.action === "commentTable") {
    const lit = quoteLiteral(m.comment);
    if (engine === "mysql" || engine === "mariadb") {
      return [`ALTER TABLE ${qual} COMMENT = ${lit}`];
    }
    if (engine === "clickhouse") {
      return [`ALTER TABLE ${qual} MODIFY COMMENT ${lit}`];
    }
    if (["postgres", "kingbase", "oracle", "dm"].includes(engine)) {
      return [`COMMENT ON TABLE ${qual} IS ${lit}`];
    }
    return [];
  }

  if (m.action === "duplicateTable") {
    const dstName = m.inputName.trim();
    if (!dstName || dstName === m.tableName) return [];
    const dst = qualifiedRelation(database, m.schema, dstName, engine);
    if (["mysql", "mariadb", "clickhouse"].includes(engine)) {
      const stmts = [`CREATE TABLE ${dst} LIKE ${qual}`];
      if (m.copyWithData) stmts.push(`INSERT INTO ${dst} SELECT * FROM ${qual}`);
      return stmts;
    }
    if (engine === "postgres" || engine === "kingbase") {
      const stmts = [`CREATE TABLE ${dst} (LIKE ${qual} INCLUDING ALL)`];
      if (m.copyWithData) stmts.push(`INSERT INTO ${dst} SELECT * FROM ${qual}`);
      return stmts;
    }
    if (engine === "sqlserver") {
      return [
        `SELECT * INTO ${dst} FROM ${qual}${m.copyWithData ? "" : " WHERE 1 = 0"}`,
      ];
    }
    return [
      `CREATE TABLE ${dst} AS SELECT * FROM ${qual}${
        m.copyWithData ? "" : " WHERE 1 = 0"
      }`,
    ];
  }

  if (m.action === "truncateTable") {
    return [
      engine === "sqlite" ? `DELETE FROM ${qual}` : `TRUNCATE TABLE ${qual}`,
    ];
  }

  if (m.action === "dropTable") {
    return [`DROP ${m.isView ? "VIEW" : "TABLE"} ${qual}`];
  }

  return [];
}

/**
 * MODAL 5: 1:1 QuickColumnAlterDialog & TableMaintenanceDialog (480px)
 */
export const TableMaintenanceModal: React.FC<TableMaintenanceModalProps> = ({
  session,
  engine,
  activeDoc,
  objects,
  tableMaintModal: m,
  setTableMaintModal,
  reloadCatalog,
  loadActiveTablePage,
  onSelectObjectForInspector,
}) => {
  const { t } = useI18n();
  const [busy, setBusy] = useState(false);

  const isDestructive =
    m.action === "dropTable" ||
    m.action === "truncateTable" ||
    m.action === "dropColumn";

  const title =
    m.action === "addColumn"
      ? t("新增表字段")
      : m.action === "editColumn"
      ? `${t("编辑字段")}「${m.oldColName}」`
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

  const statements = useMemo(
    () => buildMaintenanceStatements(m, session.database, engine),
    [m, session.database, engine]
  );
  const previewSql = statements.map((s) => `${s};`).join("\n");

  const commentUnsupported =
    m.action === "commentTable" &&
    (engine === "sqlite" || engine === "sqlserver");

  return (
    <div
      className="fs-modal-backdrop"
      onClick={() => !busy && setTableMaintModal(null)}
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
            {m.schema ? `${m.schema}.${m.tableName}` : m.tableName}
          </div>
        </div>

        {(m.action === "addColumn" || m.action === "editColumn") && (
          <>
            <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
              <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {m.action === "editColumn"
                  ? `${t("字段名")}（${t("原字段名")}：${m.oldColName}）`
                  : t("字段名")}
              </span>
              <input
                autoFocus
                className="fs-input fs-mono"
                placeholder="column_name"
                value={m.inputName}
                onChange={(e) =>
                  setTableMaintModal({
                    ...m,
                    inputName: e.target.value,
                  })
                }
              />
            </div>

            {!(m.action === "editColumn" && engine === "sqlite") && (
              <>
                <div
                  style={{ display: "flex", flexDirection: "column", gap: 4 }}
                >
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
                        onClick: () =>
                          setTableMaintModal({ ...m, colType: tp }),
                      }))}
                    >
                      <ChevronDown size={11} />
                    </WorkbenchMenuButton>
                  </div>
                </div>

                {engine !== "clickhouse" && (
                  <WorkbenchCheckbox
                    checked={m.nullable}
                    onChange={(nullable) =>
                      setTableMaintModal({ ...m, nullable })
                    }
                    label={t("允许 NULL")}
                  />
                )}

                <div
                  style={{ display: "flex", flexDirection: "column", gap: 4 }}
                >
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

                {engine !== "sqlite" && engine !== "sqlserver" && (
                  <div
                    style={{ display: "flex", flexDirection: "column", gap: 4 }}
                  >
                    <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                      {t("字段备注（可选）")}
                    </span>
                    <input
                      className="fs-input"
                      placeholder={t("留空无备注")}
                      value={m.comment}
                      onChange={(e) =>
                        setTableMaintModal({
                          ...m,
                          comment: e.target.value,
                        })
                      }
                    />
                  </div>
                )}
              </>
            )}

            {m.action === "editColumn" && engine === "sqlite" && (
              <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {t("SQLite 原生 ALTER TABLE 仅支持直接修改字段名称。")}
              </div>
            )}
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

        {m.action === "commentTable" && (
          <div style={{ display: "flex", flexDirection: "column", gap: 5 }}>
            <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("表注释")}
            </span>
            {commentUnsupported ? (
              <div style={{ fontSize: 11.5, color: "var(--fs-warning)" }}>
                {t("当前数据库引擎不支持直接通过 ALTER/COMMENT 语句修改表备注。")}
              </div>
            ) : (
              <textarea
                autoFocus
                className="fs-textarea"
                style={{ minHeight: 68, resize: "vertical" }}
                placeholder={t("输入表备注说明…")}
                value={m.comment}
                onChange={(e) =>
                  setTableMaintModal({
                    ...m,
                    comment: e.target.value,
                  })
                }
              />
            )}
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
              maxHeight: 130,
              overflow: "auto",
              whiteSpace: "pre-wrap",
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
            disabled={busy}
            onClick={() => setTableMaintModal(null)}
          >
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className={`fs-btn ${
              isDestructive ? "fs-btn-danger" : "fs-btn-primary"
            }`}
            disabled={busy || statements.length === 0}
            onClick={async () => {
              setBusy(true);
              try {
                for (const stmt of statements) {
                  await Backend.dbExecuteSql(session.sessionId, stmt);
                }
                setTableMaintModal(null);
                await reloadCatalog(session.sessionId);
                if (activeDoc?.kind === "table") {
                  await loadActiveTablePage();
                } else {
                  const matched = objects.find(
                    (o) => o.name === m.tableName && o.schema === m.schema
                  );
                  if (matched) {
                    onSelectObjectForInspector(session.sessionId, matched);
                  }
                }
              } catch (err) {
                setTableMaintModal({ ...m, error: String(err) });
              } finally {
                setBusy(false);
              }
            }}
          >
            {busy
              ? t("正在执行…")
              : isDestructive
              ? t("确认执行")
              : t("执行变更")}
          </button>
        </div>
      </div>
    </div>
  );
};
