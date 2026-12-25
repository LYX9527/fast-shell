import React from "react";
import { AlertTriangle } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { DbSessionSummary } from "../../types";
import { WorkbenchDropdown } from "../WorkbenchChrome";
import {
  type DbAdminModalState,
  MYSQL_CHARSETS,
  quoteIdent,
} from "./dbUtils";

export interface CatalogAdminModalProps {
  session: DbSessionSummary;
  engine: string;
  dbAdminModal: DbAdminModalState;
  setDbAdminModal: (next: DbAdminModalState | null) => void;
  reloadCatalog: (sid: number) => Promise<void>;
}

/**
 * MODAL 4: 1:1 DatabaseCatalogSheetView (Create / Edit / Drop, 480px)
 * DatabaseCatalogAndTableCRUD.swift:201-643
 */
export const CatalogAdminModal: React.FC<CatalogAdminModalProps> = ({
  session,
  engine,
  dbAdminModal,
  setDbAdminModal,
  reloadCatalog,
}) => {
  const { t } = useI18n();
  const supportsCatalogRename = [
    "postgres",
    "kingbase",
    "sqlserver",
    "clickhouse",
  ].includes(engine);
  const isPgLike = engine === "postgres" || engine === "kingbase";

  const effectiveNewName = (dbAdminModal.newName || "").trim();
  const hasRenameChange =
    dbAdminModal.action === "alter" &&
    supportsCatalogRename &&
    effectiveNewName.length > 0 &&
    effectiveNewName !== dbAdminModal.dbName;

  const buildPreviewSql = (): string => {
    const cleanDb = dbAdminModal.dbName.trim();
    const cleanOwner = dbAdminModal.owner.trim();
    if (dbAdminModal.action === "create") {
      if (engine === "mysql" || engine === "mariadb") {
        return `CREATE DATABASE ${quoteIdent(cleanDb, engine)} CHARACTER SET ${
          dbAdminModal.charset
        } COLLATE ${dbAdminModal.collation};`;
      }
      if (engine === "dm") {
        return `CREATE SCHEMA ${quoteIdent(cleanDb, engine)};`;
      }
      if (isPgLike) {
        const ownerClause = cleanOwner
          ? ` OWNER ${quoteIdent(cleanOwner, engine)}`
          : "";
        const encClause = dbAdminModal.charset
          ? ` ENCODING '${dbAdminModal.charset}'`
          : "";
        return `CREATE DATABASE ${quoteIdent(
          cleanDb,
          engine
        )}${ownerClause}${encClause};`;
      }
      return `CREATE DATABASE ${quoteIdent(cleanDb, engine)};`;
    }

    // action === "alter"
    if (engine === "mysql" || engine === "mariadb") {
      return `ALTER DATABASE ${quoteIdent(cleanDb, engine)} CHARACTER SET ${
        dbAdminModal.charset
      } COLLATE ${dbAdminModal.collation};`;
    }
    if (engine === "clickhouse") {
      const dst = hasRenameChange ? effectiveNewName : cleanDb;
      return `RENAME DATABASE ${quoteIdent(cleanDb, engine)} TO ${quoteIdent(
        dst,
        engine
      )};`;
    }
    if (engine === "sqlserver") {
      const dst = hasRenameChange ? effectiveNewName : cleanDb;
      return `ALTER DATABASE ${quoteIdent(
        cleanDb,
        engine
      )} MODIFY NAME = ${quoteIdent(dst, engine)};`;
    }
    if (isPgLike) {
      const stmts: string[] = [];
      if (hasRenameChange) {
        stmts.push(
          `ALTER DATABASE ${quoteIdent(cleanDb, engine)} RENAME TO ${quoteIdent(
            effectiveNewName,
            engine
          )};`
        );
      }
      if (cleanOwner) {
        const targetAfterRename = hasRenameChange ? effectiveNewName : cleanDb;
        stmts.push(
          `ALTER DATABASE ${quoteIdent(
            targetAfterRename,
            engine
          )} OWNER TO ${quoteIdent(cleanOwner, engine)};`
        );
      }
      return (
        stmts.join("\n") ||
        `ALTER DATABASE ${quoteIdent(cleanDb, engine)} RENAME TO ${quoteIdent(
          effectiveNewName || cleanDb,
          engine
        )};`
      );
    }
    return `ALTER DATABASE ${quoteIdent(cleanDb, engine)};`;
  };

  return (
    <div
      className="fs-modal-backdrop"
      onClick={() => setDbAdminModal(null)}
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
        {dbAdminModal.action === "drop" ? (
          <>
            <div
              style={{
                fontSize: 15,
                fontWeight: 600,
                color: "var(--fs-error)",
              }}
            >
              {`${
                engine === "dm" ? t("删除模式") : t("删除数据库")
              }「${dbAdminModal.dbName}」？`}
            </div>
            <div
              style={{
                display: "flex",
                alignItems: "flex-start",
                gap: 6,
                fontSize: 11,
                color: "var(--fs-warning)",
                lineHeight: 1.4,
              }}
            >
              <AlertTriangle
                size={13}
                style={{ flexShrink: 0, marginTop: 1 }}
              />
              <span>
                {t(
                  "此操作不可撤销！该数据库下的所有数据表、视图及全部业务数据都会被永久清除。"
                )}
              </span>
            </div>
            <pre
              className="fs-mono"
              style={{
                margin: 0,
                padding: 8,
                borderRadius: 5,
                background: "var(--fs-listing)",
                color: "var(--fs-accent)",
                fontSize: 11,
              }}
            >
              {engine === "dm"
                ? `DROP SCHEMA ${quoteIdent(
                    dbAdminModal.dbName,
                    engine
                  )} CASCADE;`
                : `DROP DATABASE ${quoteIdent(dbAdminModal.dbName, engine)};`}
            </pre>
            <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
              <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {`${t("请输入数据库名称")}「${dbAdminModal.dbName}」${t(
                  "以确认删除"
                )}`}
              </span>
              <input
                autoFocus
                className="fs-input fs-mono"
                placeholder={dbAdminModal.dbName}
                value={dbAdminModal.confirmInput}
                onChange={(e) =>
                  setDbAdminModal({
                    ...dbAdminModal,
                    confirmInput: e.target.value,
                  })
                }
              />
            </div>
            {dbAdminModal.error && (
              <div style={{ fontSize: 11, color: "var(--fs-error)" }}>
                {dbAdminModal.error}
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
                onClick={() => setDbAdminModal(null)}
              >
                {t("common.cancel")}
              </button>
              <button
                type="button"
                className="fs-btn fs-btn-danger"
                disabled={
                  dbAdminModal.confirmInput.trim() !== dbAdminModal.dbName
                }
                onClick={async () => {
                  try {
                    await Backend.dbAdminDatabase({
                      sessionId: session.sessionId,
                      action: "drop",
                      dbName: dbAdminModal.dbName,
                      charset: "",
                      collation: "",
                      apply: true,
                    });
                    setDbAdminModal(null);
                    await reloadCatalog(session.sessionId);
                  } catch (err) {
                    setDbAdminModal({
                      ...dbAdminModal,
                      error: String(err),
                    });
                  }
                }}
              >
                {t("确认永久删除")}
              </button>
            </div>
          </>
        ) : (
          /* Create or Edit Catalog Dialog */
          <>
            <div>
              <div style={{ fontSize: 15, fontWeight: 600 }}>
                {dbAdminModal.action === "alter"
                  ? t("数据库属性与编辑")
                  : engine === "dm"
                  ? t("新建模式 (Schema)")
                  : t("新建数据库")}
              </div>
              {dbAdminModal.action === "alter" && (
                <div
                  className="fs-mono"
                  style={{
                    fontSize: 12,
                    color: "var(--fs-accent)",
                    marginTop: 2,
                  }}
                >
                  {dbAdminModal.dbName}
                </div>
              )}
            </div>

            {dbAdminModal.action === "alter" && supportsCatalogRename && (
              <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
                <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                  {t("db.newDbName")}
                </span>
                <input
                  autoFocus
                  className="fs-input fs-mono"
                  placeholder={dbAdminModal.dbName}
                  value={dbAdminModal.newName}
                  onChange={(e) =>
                    setDbAdminModal({
                      ...dbAdminModal,
                      newName: e.target.value,
                    })
                  }
                />
              </div>
            )}

            {dbAdminModal.action === "create" && (
              <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
                <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                  {engine === "dm" ? t("模式名称") : t("数据库名称")}
                </span>
                <input
                  autoFocus
                  className="fs-input fs-mono"
                  placeholder={t("例如 app_production")}
                  value={dbAdminModal.dbName}
                  onChange={(e) =>
                    setDbAdminModal({
                      ...dbAdminModal,
                      dbName: e.target.value,
                    })
                  }
                />
              </div>
            )}

            {(engine === "mysql" || engine === "mariadb") && (
              <div
                style={{
                  display: "grid",
                  gridTemplateColumns: "1fr 1fr",
                  gap: 10,
                }}
              >
                <div
                  style={{
                    display: "flex",
                    flexDirection: "column",
                    gap: 4,
                  }}
                >
                  <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                    {t("字符集")}
                  </span>
                  <WorkbenchDropdown
                    value={dbAdminModal.charset}
                    choices={MYSQL_CHARSETS.map((c) => ({
                      value: c.charset,
                      label: c.charset,
                    }))}
                    onChange={(cs) => {
                      const cols =
                        MYSQL_CHARSETS.find((x) => x.charset === cs)
                          ?.collations || [];
                      const avail =
                        engine === "mariadb"
                          ? cols.filter((x) => !x.includes("0900"))
                          : cols;
                      setDbAdminModal({
                        ...dbAdminModal,
                        charset: cs,
                        collation: avail[0] || "",
                      });
                    }}
                  />
                </div>
                <div
                  style={{
                    display: "flex",
                    flexDirection: "column",
                    gap: 4,
                  }}
                >
                  <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                    {t("排序规则")}
                  </span>
                  <WorkbenchDropdown
                    value={dbAdminModal.collation}
                    choices={(
                      MYSQL_CHARSETS.find(
                        (x) => x.charset === dbAdminModal.charset
                      )?.collations || [dbAdminModal.collation]
                    )
                      .filter(
                        (x) => engine !== "mariadb" || !x.includes("0900")
                      )
                      .map((c) => ({ value: c, label: c }))}
                    onChange={(col) =>
                      setDbAdminModal({ ...dbAdminModal, collation: col })
                    }
                  />
                </div>
              </div>
            )}

            {isPgLike && (
              <div
                style={{
                  display: "grid",
                  gridTemplateColumns:
                    dbAdminModal.action === "create" ? "1fr 1fr" : "1fr",
                  gap: 10,
                }}
              >
                {dbAdminModal.action === "create" && (
                  <div
                    style={{
                      display: "flex",
                      flexDirection: "column",
                      gap: 4,
                    }}
                  >
                    <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                      {t("字符编码")}
                    </span>
                    <WorkbenchDropdown
                      value={dbAdminModal.charset}
                      choices={[
                        "UTF8",
                        "SQL_ASCII",
                        "LATIN1",
                        "EUC_CN",
                        "GB18030",
                      ].map((c) => ({ value: c, label: c }))}
                      onChange={(cs) =>
                        setDbAdminModal({ ...dbAdminModal, charset: cs })
                      }
                    />
                  </div>
                )}
                <div
                  style={{
                    display: "flex",
                    flexDirection: "column",
                    gap: 4,
                  }}
                >
                  <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                    {t("所有者（可选）")}
                  </span>
                  <input
                    className="fs-input fs-mono"
                    placeholder={
                      dbAdminModal.action === "alter"
                        ? t("留空保持不变")
                        : t("留空使用当前登录用户")
                    }
                    value={dbAdminModal.owner}
                    onChange={(e) =>
                      setDbAdminModal({
                        ...dbAdminModal,
                        owner: e.target.value,
                      })
                    }
                  />
                </div>
              </div>
            )}

            {dbAdminModal.dbName.trim() && (
              <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
                <span
                  style={{
                    fontSize: 11,
                    fontWeight: 500,
                    color: "var(--fs-muted)",
                  }}
                >
                  {t("SQL 预览")}
                </span>
                <pre
                  className="fs-mono"
                  style={{
                    margin: 0,
                    padding: 8,
                    borderRadius: 5,
                    background: "var(--fs-listing)",
                    color: "var(--fs-accent)",
                    fontSize: 11,
                    whiteSpace: "pre-wrap",
                  }}
                >
                  {buildPreviewSql()}
                </pre>
              </div>
            )}

            {dbAdminModal.error && (
              <div style={{ fontSize: 11, color: "var(--fs-error)" }}>
                {dbAdminModal.error}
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
                onClick={() => setDbAdminModal(null)}
              >
                {dbAdminModal.action === "alter"
                  ? t("common.close")
                  : t("common.cancel")}
              </button>
              <button
                type="button"
                className="fs-btn fs-btn-primary"
                disabled={
                  !dbAdminModal.dbName.trim() ||
                  (dbAdminModal.action === "alter" &&
                    supportsCatalogRename &&
                    !effectiveNewName &&
                    !dbAdminModal.owner.trim()) ||
                  (dbAdminModal.action === "alter" &&
                    !["mysql", "mariadb"].includes(engine) &&
                    !hasRenameChange &&
                    !(isPgLike && dbAdminModal.owner.trim()))
                }
                onClick={async () => {
                  try {
                    await Backend.dbAdminDatabase({
                      sessionId: session.sessionId,
                      action: dbAdminModal.action,
                      dbName: dbAdminModal.dbName.trim(),
                      charset: dbAdminModal.charset,
                      collation: dbAdminModal.collation,
                      owner: dbAdminModal.owner.trim() || undefined,
                      newName: hasRenameChange ? effectiveNewName : undefined,
                      apply: true,
                    });
                    setDbAdminModal(null);
                    await reloadCatalog(session.sessionId);
                  } catch (err) {
                    setDbAdminModal({
                      ...dbAdminModal,
                      error: String(err),
                    });
                  }
                }}
              >
                {dbAdminModal.action === "alter"
                  ? t("保存修改")
                  : t("创建并打开")}
              </button>
            </div>
          </>
        )}
      </div>
    </div>
  );
};
