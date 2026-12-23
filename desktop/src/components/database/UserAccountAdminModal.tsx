import React, { useState } from "react";
import { Lock, Unlock } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { DbSessionSummary, DbUserAccount } from "../../types";
import {
  type DropdownChoice,
  WorkbenchCheckbox,
  WorkbenchDropdown,
} from "../WorkbenchChrome";
import { UserCreateModalContent } from "./UserCreateAdminModal";
import {
  buildAccountLockSql,
  buildUserPrincipalSql,
  type DbUserModalState,
  MYSQL_PRIVILEGE_ITEMS,
  quoteIdent,
} from "./dbUtils";

export interface UserAccountAdminModalProps {
  session: DbSessionSummary;
  engine: string;
  dbChoices: DropdownChoice<string>[];
  userModal: DbUserModalState;
  setUserModal: (next: DbUserModalState | null) => void;
  setUsers: (next: DbUserAccount[]) => void;
  onStatusMessage: (msg: string) => void;
}

/**
 * MODALS 6A-6E: 1:1 Database User Modals (Create / Password / Grant / Lock-Unlock / Drop)
 * DatabaseUserManagement.swift:400-1215
 */
export const UserAccountAdminModal: React.FC<UserAccountAdminModalProps> = ({
  session,
  engine,
  dbChoices,
  userModal,
  setUserModal,
  setUsers,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [busy, setBusy] = useState(false);

  const displayIdentity =
    (engine === "mysql" || engine === "mariadb") && userModal.host
      ? `${userModal.username}@${userModal.host}`
      : userModal.username;

  const principalSql = buildUserPrincipalSql(
    userModal.username,
    userModal.host,
    engine
  );

  return (
    <div
      className="fs-modal-backdrop"
      onClick={() => !busy && setUserModal(null)}
    >
      <div
        className="fs-modal"
        style={{
          width:
            userModal.kind === "create"
              ? 540
              : userModal.kind === "grant"
              ? 520
              : userModal.kind === "drop" || userModal.kind === "lock"
              ? 460
              : 440,
          padding: 16,
          display: "flex",
          flexDirection: "column",
          gap: 11,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        {userModal.kind === "create" && (
          <UserCreateModalContent
            session={session}
            engine={engine}
            dbChoices={dbChoices}
            userModal={userModal}
            setUserModal={setUserModal}
            setUsers={setUsers}
          />
        )}

        {userModal.kind === "password" && (
          <>
            <div>
              <div style={{ fontSize: 15, fontWeight: 600 }}>
                {t("修改用户密码")}
              </div>
              <div
                className="fs-mono"
                style={{ fontSize: 12, color: "var(--fs-accent)" }}
              >
                {displayIdentity}
              </div>
            </div>
            <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
              <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {t("新密码")}
              </span>
              <input
                autoFocus
                type="password"
                className="fs-input"
                placeholder={t("输入新密码")}
                value={userModal.password}
                onChange={(e) =>
                  setUserModal({ ...userModal, password: e.target.value })
                }
              />
            </div>
            <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
              <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {t("确认新密码")}
              </span>
              <input
                type="password"
                className="fs-input"
                placeholder={t("再次输入新密码")}
                value={userModal.confirmPassword}
                onChange={(e) =>
                  setUserModal({
                    ...userModal,
                    confirmPassword: e.target.value,
                  })
                }
              />
            </div>
            {userModal.password &&
              userModal.password === userModal.confirmPassword && (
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
                  {engine === "postgres" || engine === "kingbase"
                    ? `ALTER ROLE ${principalSql} WITH PASSWORD '********';`
                    : engine === "sqlserver"
                    ? `ALTER LOGIN ${principalSql} WITH PASSWORD = '********';`
                    : `ALTER USER ${principalSql} IDENTIFIED BY '********';`}
                </pre>
              )}
            {userModal.error && (
              <div style={{ fontSize: 11, color: "var(--fs-error)" }}>
                {userModal.error}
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
                onClick={() => setUserModal(null)}
              >
                {t("common.cancel")}
              </button>
              <button
                type="button"
                className="fs-btn fs-btn-primary"
                disabled={
                  busy ||
                  !userModal.password ||
                  userModal.password !== userModal.confirmPassword
                }
                onClick={async () => {
                  setBusy(true);
                  try {
                    await Backend.dbAdminUser({
                      sessionId: session.sessionId,
                      action: "password",
                      username: userModal.username,
                      host: userModal.host,
                      password: userModal.password,
                      privilege: "",
                      targetDb: "",
                      apply: true,
                    });
                    setUserModal(null);
                    onStatusMessage(t("已更新用户密码"));
                  } catch (err) {
                    setUserModal({ ...userModal, error: String(err) });
                  } finally {
                    setBusy(false);
                  }
                }}
              >
                {t("保存新密码")}
              </button>
            </div>
          </>
        )}

        {userModal.kind === "grant" && (
          <>
            <div>
              <div style={{ fontSize: 15, fontWeight: 600 }}>
                {t("用户权限变更")}
              </div>
              <div
                className="fs-mono"
                style={{ fontSize: 12, color: "var(--fs-accent)" }}
              >
                {displayIdentity}
              </div>
            </div>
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
                  {t("操作类型")}
                </span>
                <WorkbenchDropdown
                  value={userModal.isRevoke ? "revoke" : "grant"}
                  choices={[
                    { value: "grant", label: t("授予权限 (GRANT)") },
                    { value: "revoke", label: t("回收权限 (REVOKE)") },
                  ]}
                  onChange={(v) =>
                    setUserModal({
                      ...userModal,
                      isRevoke: v === "revoke",
                    })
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
                  {t("目标数据库")}
                </span>
                <WorkbenchDropdown
                  value={userModal.targetDb}
                  choices={[
                    { value: "*", label: t("全部数据库 (*.*)") },
                    ...dbChoices,
                  ]}
                  onChange={(targetDb) =>
                    setUserModal({ ...userModal, targetDb })
                  }
                />
              </div>
            </div>

            <WorkbenchCheckbox
              checked={userModal.allPrivileges}
              onChange={(allPrivileges) =>
                setUserModal({ ...userModal, allPrivileges })
              }
              label={t("全部权限 (ALL PRIVILEGES)")}
            />

            {!userModal.allPrivileges && (
              <div
                style={{
                  padding: 8,
                  borderRadius: 5,
                  background: "var(--fs-listing)",
                  display: "grid",
                  gridTemplateColumns: "repeat(3, 1fr)",
                  gap: 6,
                }}
              >
                {MYSQL_PRIVILEGE_ITEMS.map((priv) => {
                  const checked = userModal.selectedPrivileges.includes(priv);
                  return (
                    <WorkbenchCheckbox
                      key={priv}
                      checked={checked}
                      onChange={(on) =>
                        setUserModal({
                          ...userModal,
                          selectedPrivileges: on
                            ? [...userModal.selectedPrivileges, priv]
                            : userModal.selectedPrivileges.filter(
                                (x) => x !== priv
                              ),
                        })
                      }
                      label={
                        <span className="fs-mono" style={{ fontSize: 11 }}>
                          {priv}
                        </span>
                      }
                    />
                  );
                })}
              </div>
            )}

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
              {engine === "postgres" || engine === "kingbase"
                ? `${userModal.isRevoke ? "REVOKE" : "GRANT"} ${
                    userModal.allPrivileges
                      ? "ALL PRIVILEGES"
                      : "CONNECT, TEMPORARY, CREATE"
                  } ON DATABASE ${quoteIdent(
                    userModal.targetDb === "*"
                      ? session.database || "postgres"
                      : userModal.targetDb,
                    engine
                  )} ${userModal.isRevoke ? "FROM" : "TO"} ${principalSql};`
                : `${userModal.isRevoke ? "REVOKE" : "GRANT"} ${
                    userModal.allPrivileges
                      ? "ALL PRIVILEGES"
                      : userModal.selectedPrivileges.join(", ") || "SELECT"
                  } ON ${
                    userModal.targetDb === "*"
                      ? "*.*"
                      : `${quoteIdent(userModal.targetDb, engine)}.*`
                  } ${userModal.isRevoke ? "FROM" : "TO"} ${principalSql};`}
            </pre>

            {userModal.error && (
              <div style={{ fontSize: 11, color: "var(--fs-error)" }}>
                {userModal.error}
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
                onClick={() => setUserModal(null)}
              >
                {t("common.cancel")}
              </button>
              <button
                type="button"
                className="fs-btn fs-btn-primary"
                disabled={
                  busy ||
                  (!userModal.allPrivileges &&
                    userModal.selectedPrivileges.length === 0)
                }
                onClick={async () => {
                  setBusy(true);
                  const priv = userModal.allPrivileges
                    ? "ALL PRIVILEGES"
                    : userModal.selectedPrivileges.join(", ");
                  try {
                    await Backend.dbAdminUser({
                      sessionId: session.sessionId,
                      action: userModal.isRevoke ? "revoke" : "grant",
                      username: userModal.username,
                      host: userModal.host,
                      password: "",
                      privilege: priv,
                      targetDb: userModal.targetDb,
                      apply: true,
                    });
                    setUserModal(null);
                    setUsers(await Backend.dbListUsers(session.sessionId));
                  } catch (err) {
                    setUserModal({ ...userModal, error: String(err) });
                  } finally {
                    setBusy(false);
                  }
                }}
              >
                {userModal.isRevoke ? t("执行回收") : t("执行授权")}
              </button>
            </div>
          </>
        )}

        {userModal.kind === "lock" &&
          (() => {
            const lockSql = buildAccountLockSql(
              userModal.username,
              userModal.host,
              userModal.lock,
              engine
            );
            return (
              <>
                <div
                  style={{
                    display: "flex",
                    alignItems: "center",
                    gap: 8,
                    fontSize: 15,
                    fontWeight: 600,
                    color: userModal.lock
                      ? "var(--fs-warning)"
                      : "var(--fs-ink)",
                  }}
                >
                  {userModal.lock ? (
                    <Lock size={15} color="var(--fs-warning)" />
                  ) : (
                    <Unlock size={15} color="var(--fs-good)" />
                  )}
                  <span>
                    {userModal.lock
                      ? `${t("锁定账号")}「${displayIdentity}」？`
                      : `${t("解锁账号")}「${displayIdentity}」？`}
                  </span>
                </div>

                <div
                  style={{
                    fontSize: 11.5,
                    color: "var(--fs-muted)",
                    lineHeight: 1.45,
                  }}
                >
                  {userModal.lock
                    ? t(
                        "锁定后该账号将立即禁止建立新的数据库登录连接，其已授予的角色与权限保持不变，可随时解锁恢复。"
                      )
                    : t("解锁后该账号将立即恢复正常的数据库登录与访问能力。")}
                </div>

                {lockSql && (
                  <div
                    style={{ display: "flex", flexDirection: "column", gap: 4 }}
                  >
                    <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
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
                        overflowX: "auto",
                      }}
                    >
                      {`${lockSql};`}
                    </pre>
                  </div>
                )}

                {userModal.error && (
                  <div style={{ fontSize: 11, color: "var(--fs-error)" }}>
                    {userModal.error}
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
                    onClick={() => setUserModal(null)}
                  >
                    {t("common.cancel")}
                  </button>
                  <button
                    type="button"
                    className="fs-btn fs-btn-primary"
                    disabled={busy || !lockSql}
                    onClick={async () => {
                      setBusy(true);
                      try {
                        await Backend.dbExecuteSql(session.sessionId, lockSql);
                        setUserModal(null);
                        setUsers(await Backend.dbListUsers(session.sessionId));
                        onStatusMessage(
                          userModal.lock
                            ? `${t("已锁定账号")} ${displayIdentity}`
                            : `${t("已解锁账号")} ${displayIdentity}`
                        );
                      } catch (err) {
                        setUserModal({ ...userModal, error: String(err) });
                      } finally {
                        setBusy(false);
                      }
                    }}
                  >
                    {busy
                      ? t("正在执行…")
                      : userModal.lock
                      ? t("确认锁定账号")
                      : t("确认解锁账号")}
                  </button>
                </div>
              </>
            );
          })()}

        {userModal.kind === "drop" && (
          <>
            <div
              style={{
                fontSize: 15,
                fontWeight: 600,
                color: "var(--fs-error)",
              }}
            >
              {`${t("删除数据库用户")}「${displayIdentity}」？`}
            </div>
            <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("删除后该用户将立即失去所有登录与访问权限。")}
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
              {engine === "postgres" || engine === "kingbase"
                ? `DROP ROLE ${principalSql};`
                : engine === "sqlserver"
                ? `DROP LOGIN ${principalSql};`
                : engine === "oracle" || engine === "dm"
                ? `DROP USER ${principalSql} CASCADE;`
                : `DROP USER ${principalSql};`}
            </pre>
            {userModal.error && (
              <div style={{ fontSize: 11, color: "var(--fs-error)" }}>
                {userModal.error}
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
                onClick={() => setUserModal(null)}
              >
                {t("common.cancel")}
              </button>
              <button
                type="button"
                className="fs-btn fs-btn-danger"
                disabled={busy}
                onClick={async () => {
                  setBusy(true);
                  try {
                    await Backend.dbAdminUser({
                      sessionId: session.sessionId,
                      action: "drop",
                      username: userModal.username,
                      host: userModal.host,
                      password: "",
                      privilege: "",
                      targetDb: "",
                      apply: true,
                    });
                    setUserModal(null);
                    setUsers(await Backend.dbListUsers(session.sessionId));
                  } catch (err) {
                    setUserModal({ ...userModal, error: String(err) });
                  } finally {
                    setBusy(false);
                  }
                }}
              >
                {t("确认删除用户")}
              </button>
            </div>
          </>
        )}
      </div>
    </div>
  );
};
