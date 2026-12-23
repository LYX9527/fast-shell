import React from "react";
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
}

/**
 * MODALS 6A-6D: 1:1 Database User Modals (Create / Password / Grant / Drop)
 * DatabaseUserManagement.swift:400-990
 */
export const UserAccountAdminModal: React.FC<UserAccountAdminModalProps> = ({
  session,
  engine,
  dbChoices,
  userModal,
  setUserModal,
  setUsers,
}) => {
  const { t } = useI18n();

  return (
    <div className="fs-modal-backdrop" onClick={() => setUserModal(null)}>
      <div
        className="fs-modal"
        style={{
          width:
            userModal.kind === "create"
              ? 540
              : userModal.kind === "grant"
              ? 520
              : userModal.kind === "drop"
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
                {`${userModal.username}@${userModal.host}`}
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
                  {`ALTER USER '${userModal.username}'@'${userModal.host}' IDENTIFIED BY '********';`}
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
                onClick={() => setUserModal(null)}
              >
                {t("common.cancel")}
              </button>
              <button
                type="button"
                className="fs-btn fs-btn-primary"
                disabled={
                  !userModal.password ||
                  userModal.password !== userModal.confirmPassword
                }
                onClick={async () => {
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
                  } catch (err) {
                    setUserModal({ ...userModal, error: String(err) });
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
                {`${userModal.username}@${userModal.host}`}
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
              {`${userModal.isRevoke ? "REVOKE" : "GRANT"} ${
                userModal.allPrivileges
                  ? "ALL PRIVILEGES"
                  : userModal.selectedPrivileges.join(", ") || "SELECT"
              } ON ${
                userModal.targetDb === "*"
                  ? "*.*"
                  : `${quoteIdent(userModal.targetDb, engine)}.*`
              } ${userModal.isRevoke ? "FROM" : "TO"} '${userModal.username}'@'${
                userModal.host
              }';`}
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
                onClick={() => setUserModal(null)}
              >
                {t("common.cancel")}
              </button>
              <button
                type="button"
                className="fs-btn fs-btn-primary"
                disabled={
                  !userModal.allPrivileges &&
                  userModal.selectedPrivileges.length === 0
                }
                onClick={async () => {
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
                  }
                }}
              >
                {userModal.isRevoke ? t("执行回收") : t("执行授权")}
              </button>
            </div>
          </>
        )}

        {userModal.kind === "drop" && (
          <>
            <div
              style={{
                fontSize: 15,
                fontWeight: 600,
                color: "var(--fs-error)",
              }}
            >
              {`${t("删除数据库用户")}「${userModal.username}@${
                userModal.host
              }」？`}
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
              {`DROP USER '${userModal.username}'@'${userModal.host}';`}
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
                onClick={() => setUserModal(null)}
              >
                {t("common.cancel")}
              </button>
              <button
                type="button"
                className="fs-btn fs-btn-danger"
                onClick={async () => {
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
