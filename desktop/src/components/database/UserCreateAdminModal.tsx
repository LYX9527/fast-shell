import React from "react";
import { ChevronDown } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { DbSessionSummary, DbUserAccount } from "../../types";
import {
  type DropdownChoice,
  WorkbenchCheckbox,
  WorkbenchDropdown,
  WorkbenchMenuButton,
} from "../WorkbenchChrome";
import { type DbUserModalState, quoteIdent } from "./dbUtils";

export interface UserCreateModalContentProps {
  session: DbSessionSummary;
  engine: string;
  dbChoices: DropdownChoice<string>[];
  userModal: Extract<DbUserModalState, { kind: "create" }>;
  setUserModal: (next: DbUserModalState | null) => void;
  setUsers: (next: DbUserAccount[]) => void;
}

export const UserCreateModalContent: React.FC<UserCreateModalContentProps> = ({
  session,
  engine,
  dbChoices,
  userModal,
  setUserModal,
  setUsers,
}) => {
  const { t } = useI18n();

  return (
    <>
      <div style={{ fontSize: 15, fontWeight: 600 }}>
        {t("新建数据库用户")}
      </div>
      <div style={{ display: "flex", gap: 10 }}>
        <div
          style={{
            flex: 1,
            display: "flex",
            flexDirection: "column",
            gap: 4,
          }}
        >
          <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {t("用户名")}
          </span>
          <input
            autoFocus
            className="fs-input fs-mono"
            placeholder="app_reader"
            value={userModal.username}
            onChange={(e) =>
              setUserModal({
                ...userModal,
                username: e.target.value,
              })
            }
          />
        </div>
        {(engine === "mysql" || engine === "mariadb") && (
          <div
            style={{
              width: 160,
              display: "flex",
              flexDirection: "column",
              gap: 4,
            }}
          >
            <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("允许连接主机")}
            </span>
            <div style={{ display: "flex", gap: 3 }}>
              <input
                className="fs-input fs-mono"
                placeholder="%"
                value={userModal.host}
                onChange={(e) =>
                  setUserModal({
                    ...userModal,
                    host: e.target.value,
                  })
                }
              />
              <WorkbenchMenuButton
                ariaLabel={t("常用主机")}
                items={["%", "localhost", "127.0.0.1", "192.168.%"].map(
                  (h) => ({
                    label: h,
                    onClick: () => setUserModal({ ...userModal, host: h }),
                  })
                )}
              >
                <ChevronDown size={10} />
              </WorkbenchMenuButton>
            </div>
          </div>
        )}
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
            {t("登录密码")}
          </span>
          <input
            type="password"
            className="fs-input"
            placeholder={t("输入密码")}
            value={userModal.password}
            onChange={(e) =>
              setUserModal({
                ...userModal,
                password: e.target.value,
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
            {t("确认密码")}
          </span>
          <input
            type="password"
            className="fs-input"
            placeholder={t("再次输入密码")}
            value={userModal.confirmPassword}
            onChange={(e) =>
              setUserModal({
                ...userModal,
                confirmPassword: e.target.value,
              })
            }
          />
        </div>
      </div>

      {userModal.password &&
        userModal.confirmPassword &&
        userModal.password !== userModal.confirmPassword && (
          <div style={{ fontSize: 11, color: "var(--fs-error)" }}>
            {t("两次输入的密码不一致。")}
          </div>
        )}

      {(engine === "postgres" || engine === "kingbase") && (
        <div style={{ display: "flex", gap: 14, flexWrap: "wrap" }}>
          <WorkbenchCheckbox
            checked={userModal.pgCreateDb}
            onChange={(pgCreateDb) => setUserModal({ ...userModal, pgCreateDb })}
            label={t("允许建库 (CREATEDB)")}
          />
          <WorkbenchCheckbox
            checked={userModal.pgCreateRole}
            onChange={(pgCreateRole) =>
              setUserModal({ ...userModal, pgCreateRole })
            }
            label={t("允许管理角色 (CREATEROLE)")}
          />
          <WorkbenchCheckbox
            checked={userModal.pgSuperuser}
            onChange={(pgSuperuser) =>
              setUserModal({ ...userModal, pgSuperuser })
            }
            label={t("超级用户 (SUPERUSER)")}
          />
        </div>
      )}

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
            {t("初始权限模板")}
          </span>
          <WorkbenchDropdown
            value={userModal.grantPreset}
            choices={[
              {
                value: "none",
                label: t("仅创建账号（暂不授权）"),
              },
              { value: "readOnly", label: t("只读查询权限") },
              { value: "readWrite", label: t("业务读写权限") },
              { value: "fullAdmin", label: t("全部管理权限") },
            ]}
            onChange={(grantPreset) =>
              setUserModal({ ...userModal, grantPreset })
            }
          />
        </div>
        {userModal.grantPreset !== "none" && (
          <div
            style={{
              display: "flex",
              flexDirection: "column",
              gap: 4,
            }}
          >
            <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("授权作用范围")}
            </span>
            <WorkbenchDropdown
              value={userModal.targetDb}
              choices={[
                { value: "*", label: t("全部数据库 (*.*)") },
                ...dbChoices,
              ]}
              onChange={(targetDb) => setUserModal({ ...userModal, targetDb })}
            />
          </div>
        )}
      </div>

      {(engine === "mysql" || engine === "mariadb") &&
        userModal.grantPreset !== "none" && (
          <WorkbenchCheckbox
            checked={userModal.withGrantOption}
            onChange={(withGrantOption) =>
              setUserModal({ ...userModal, withGrantOption })
            }
            label={t("允许该用户将权限转授他人 (WITH GRANT OPTION)")}
          />
        )}

      {userModal.username.trim() && (
        <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
          <span
            style={{
              fontSize: 11,
              fontWeight: 500,
              color: "var(--fs-muted)",
            }}
          >
            {t("SQL 预览（密码已脱敏显示）")}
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
            {engine === "postgres" || engine === "kingbase"
              ? `CREATE ROLE ${quoteIdent(
                  userModal.username.trim(),
                  engine
                )} WITH LOGIN${userModal.pgSuperuser ? " SUPERUSER" : ""}${
                  userModal.pgCreateDb ? " CREATEDB" : ""
                }${
                  userModal.pgCreateRole ? " CREATEROLE" : ""
                } PASSWORD '********';`
              : `CREATE USER '${userModal.username.trim()}'@'${
                  userModal.host || "%"
                }' IDENTIFIED BY '********';`}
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
          onClick={() => setUserModal(null)}
        >
          {t("common.cancel")}
        </button>
        <button
          type="button"
          className="fs-btn fs-btn-primary"
          disabled={
            !userModal.username.trim() ||
            (Boolean(userModal.password) &&
              userModal.password !== userModal.confirmPassword)
          }
          onClick={async () => {
            const priv =
              userModal.grantPreset === "fullAdmin"
                ? "ALL PRIVILEGES"
                : userModal.grantPreset === "readWrite"
                ? "SELECT, INSERT, UPDATE, DELETE"
                : userModal.grantPreset === "readOnly"
                ? "SELECT"
                : "";
            try {
              await Backend.dbAdminUser({
                sessionId: session.sessionId,
                action: "create",
                username: userModal.username.trim(),
                host: userModal.host || "%",
                password: userModal.password,
                privilege: priv,
                targetDb: userModal.targetDb,
                superuser: userModal.pgSuperuser,
                createdb: userModal.pgCreateDb,
                createrole: userModal.pgCreateRole,
                withGrantOption: userModal.withGrantOption,
                apply: true,
              });
              if (priv) {
                await Backend.dbAdminUser({
                  sessionId: session.sessionId,
                  action: "grant",
                  username: userModal.username.trim(),
                  host: userModal.host || "%",
                  password: "",
                  privilege: priv,
                  targetDb: userModal.targetDb,
                  withGrantOption: userModal.withGrantOption,
                  apply: true,
                }).catch(() => {});
              }
              setUserModal(null);
              setUsers(await Backend.dbListUsers(session.sessionId));
            } catch (err) {
              setUserModal({ ...userModal, error: String(err) });
            }
          }}
        >
          {t("创建用户")}
        </button>
      </div>
    </>
  );
};
