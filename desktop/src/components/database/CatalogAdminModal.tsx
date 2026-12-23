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

            {(engine === "postgres" || engine === "kingbase") &&
              dbAdminModal.action === "create" && (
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
                      placeholder={t("留空使用当前登录用户")}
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
                  }}
                >
                  {dbAdminModal.action === "create"
                    ? engine === "mysql" || engine === "mariadb"
                      ? `CREATE DATABASE ${quoteIdent(
                          dbAdminModal.dbName.trim(),
                          engine
                        )} CHARACTER SET ${dbAdminModal.charset} COLLATE ${
                          dbAdminModal.collation
                        };`
                      : engine === "dm"
                      ? `CREATE SCHEMA ${quoteIdent(
                          dbAdminModal.dbName.trim(),
                          engine
                        )};`
                      : `CREATE DATABASE ${quoteIdent(
                          dbAdminModal.dbName.trim(),
                          engine
                        )};`
                    : `ALTER DATABASE ${quoteIdent(
                        dbAdminModal.dbName.trim(),
                        engine
                      )} CHARACTER SET ${dbAdminModal.charset} COLLATE ${
                        dbAdminModal.collation
                      };`}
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
                disabled={!dbAdminModal.dbName.trim()}
                onClick={async () => {
                  try {
                    await Backend.dbAdminDatabase({
                      sessionId: session.sessionId,
                      action: dbAdminModal.action,
                      dbName: dbAdminModal.dbName.trim(),
                      charset: dbAdminModal.charset,
                      collation: dbAdminModal.collation,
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
