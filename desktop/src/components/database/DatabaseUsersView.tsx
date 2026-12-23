import React, { useEffect, useState } from "react";
import { createPortal } from "react-dom";
import {
  Crown,
  Lock,
  RefreshCw,
  Unlock,
  User as UserIcon,
  Users,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { DbSessionSummary, DbUserAccount } from "../../types";
import {
  type DbUserModalState,
  supportsAccountLockForEngine,
} from "./dbUtils";

export interface DatabaseUsersViewProps {
  session: DbSessionSummary;
  engine: string;
  users: DbUserAccount[];
  setUsers: (next: DbUserAccount[]) => void;
  selectedUserKey: string;
  setSelectedUserKey: (key: string) => void;
  userSearch: string;
  setUserSearch: (val: string) => void;
  setUserModal: (modal: DbUserModalState | null) => void;
}

/**
 * 3D. 1:1 DATABASE USERS BROWSER (Master-Detail Split View!)
 * DatabaseUserManagement.swift:46-350
 */
export const DatabaseUsersView: React.FC<DatabaseUsersViewProps> = ({
  session,
  engine,
  users,
  setUsers,
  selectedUserKey,
  setSelectedUserKey,
  userSearch,
  setUserSearch,
  setUserModal,
}) => {
  const { t } = useI18n();
  const [userCtxMenu, setUserCtxMenu] = useState<{
    x: number;
    y: number;
    user: DbUserAccount;
  } | null>(null);

  useEffect(() => {
    if (!userCtxMenu) return;
    const close = () => setUserCtxMenu(null);
    window.addEventListener("mousedown", close);
    return () => window.removeEventListener("mousedown", close);
  }, [userCtxMenu]);

  const supportsLock = supportsAccountLockForEngine(engine);

  const filteredUsers = users.filter((u) => {
    const q = userSearch.trim().toLowerCase();
    if (!q) return true;
    return (
      u.username.toLowerCase().includes(q) ||
      u.host.toLowerCase().includes(q) ||
      u.rolesOrGrants.toLowerCase().includes(q)
    );
  });

  const activeUser =
    filteredUsers.find((u) => `${u.username}@${u.host}` === selectedUserKey) ||
    filteredUsers[0] ||
    null;

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        flex: 1,
        minHeight: 0,
        background: "var(--fs-listing)",
      }}
    >
      {/* 36px Toolbar */}
      <div
        style={{
          height: 36,
          minHeight: 36,
          padding: "0 10px",
          background: "var(--fs-surface)",
          borderBottom: "1px solid var(--fs-track)",
          display: "flex",
          alignItems: "center",
          gap: 8,
          fontSize: 11,
        }}
      >
        <Users size={13} color="var(--fs-accent)" />
        <span style={{ fontWeight: 600 }}>{t("数据库用户与权限管理")}</span>
        <span style={{ color: "var(--fs-muted)" }}>({users.length})</span>
        <div style={{ flex: 1 }} />
        <input
          className="fs-input"
          style={{ width: 210, height: 25 }}
          placeholder={t("搜索用户名或主机…")}
          value={userSearch}
          onChange={(e) => setUserSearch(e.target.value)}
        />
        <button
          type="button"
          className="fs-btn fs-btn-primary compact"
          onClick={() =>
            setUserModal({
              kind: "create",
              username: "",
              host: "%",
              password: "",
              confirmPassword: "",
              grantPreset: "readWrite",
              targetDb: session.database || "*",
              withGrantOption: false,
              pgSuperuser: false,
              pgCreateDb: false,
              pgCreateRole: false,
            })
          }
        >
          {t("新建用户…")}
        </button>
        <button
          type="button"
          className="fs-btn-icon sm"
          title={t("刷新用户列表")}
          onClick={() =>
            void Backend.dbListUsers(session.sessionId).then(setUsers)
          }
        >
          <RefreshCw size={12} />
        </button>
      </div>

      {/* Master-Detail Split */}
      <div style={{ flex: 1, minHeight: 0, display: "flex" }}>
        {/* Left User List (320px) */}
        <div
          style={{
            width: 320,
            flexShrink: 0,
            borderRight: "1px solid var(--fs-track)",
            display: "flex",
            flexDirection: "column",
            minHeight: 0,
          }}
        >
          <div
            style={{
              height: 25,
              padding: "0 10px",
              background: "var(--fs-surface)",
              borderBottom: "1px solid var(--fs-track)",
              display: "flex",
              alignItems: "center",
              fontSize: 10,
              fontWeight: 600,
              color: "var(--fs-muted)",
            }}
          >
            <span style={{ flex: 1 }}>{t("账号 / 角色")}</span>
            {(engine === "mysql" || engine === "mariadb") && (
              <span style={{ width: 88 }}>{t("允许主机")}</span>
            )}
            <span style={{ width: 56, textAlign: "right" }}>{t("状态")}</span>
          </div>

          <div style={{ flex: 1, overflowY: "auto" }}>
            {filteredUsers.length === 0 ? (
              <div
                style={{
                  padding: 20,
                  textAlign: "center",
                  color: "var(--fs-muted)",
                  fontSize: 12,
                }}
              >
                {t("没有匹配的数据库用户。")}
              </div>
            ) : (
              filteredUsers.map((u, idx) => {
                const key = `${u.username}@${u.host}`;
                const selected =
                  activeUser &&
                  `${activeUser.username}@${activeUser.host}` === key;
                return (
                  <button
                    key={key}
                    type="button"
                    onClick={() => setSelectedUserKey(key)}
                    onContextMenu={(e) => {
                      e.preventDefault();
                      e.stopPropagation();
                      setSelectedUserKey(key);
                      setUserCtxMenu({ x: e.clientX, y: e.clientY, user: u });
                    }}
                    style={{
                      width: "100%",
                      padding: "6px 10px",
                      border: "none",
                      background: selected
                        ? "var(--fs-selected)"
                        : idx % 2 === 0
                        ? "var(--fs-listing)"
                        : "var(--fs-surface)",
                      color: "var(--fs-ink)",
                      display: "flex",
                      alignItems: "center",
                      gap: 6,
                      cursor: "pointer",
                      textAlign: "left",
                    }}
                  >
                    <span
                      style={{
                        width: 15,
                        display: "inline-flex",
                        justifyContent: "center",
                        color: !u.canLogin
                          ? "var(--fs-warning)"
                          : u.superuser
                          ? "var(--fs-copper)"
                          : "var(--fs-accent)",
                      }}
                    >
                      {u.superuser ? (
                        <Crown size={11} />
                      ) : !u.canLogin ? (
                        <Lock size={11} />
                      ) : (
                        <UserIcon size={11} />
                      )}
                    </span>
                    <span
                      className="fs-mono"
                      style={{
                        flex: 1,
                        fontSize: 11,
                        fontWeight: 500,
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      {u.username}
                    </span>
                    {(engine === "mysql" || engine === "mariadb") && (
                      <span
                        className="fs-mono"
                        style={{
                          width: 88,
                          fontSize: 10,
                          color: "var(--fs-muted)",
                          overflow: "hidden",
                          textOverflow: "ellipsis",
                          whiteSpace: "nowrap",
                        }}
                      >
                        {u.host || "%"}
                      </span>
                    )}
                    <span
                      style={{
                        width: 56,
                        textAlign: "right",
                        fontSize: 10,
                        color: u.canLogin
                          ? "var(--fs-good)"
                          : "var(--fs-warning)",
                      }}
                    >
                      {u.canLogin ? t("正常") : t("已锁定")}
                    </span>
                  </button>
                );
              })
            )}
          </div>
        </div>

        {/* Right User Detail Pane */}
        <div
          style={{
            flex: 1,
            minWidth: 0,
            display: "flex",
            flexDirection: "column",
          }}
        >
          {activeUser ? (
            <>
              <div
                style={{
                  padding: 12,
                  background: "var(--fs-surface)",
                  borderBottom: "1px solid var(--fs-track)",
                  display: "flex",
                  alignItems: "center",
                  gap: 8,
                  flexWrap: "wrap",
                }}
              >
                <div style={{ flex: 1, minWidth: 160 }}>
                  <div
                    className="fs-mono"
                    style={{ fontSize: 14, fontWeight: 600 }}
                  >
                    {activeUser.host
                      ? `${activeUser.username}@${activeUser.host}`
                      : activeUser.username}
                  </div>
                  <div
                    style={{
                      fontSize: 11,
                      color: activeUser.canLogin
                        ? "var(--fs-muted)"
                        : "var(--fs-warning)",
                      marginTop: 2,
                    }}
                  >
                    {activeUser.canLogin
                      ? t("状态：正常可用")
                      : t("状态：已锁定（禁止登录）")}
                  </div>
                </div>

                <button
                  type="button"
                  className="fs-btn compact"
                  onClick={() =>
                    setUserModal({
                      kind: "password",
                      username: activeUser.username,
                      host: activeUser.host || "%",
                      password: "",
                      confirmPassword: "",
                    })
                  }
                >
                  {t("修改密码…")}
                </button>
                <button
                  type="button"
                  className="fs-btn compact"
                  onClick={() =>
                    setUserModal({
                      kind: "grant",
                      username: activeUser.username,
                      host: activeUser.host || "%",
                      isRevoke: false,
                      targetDb: session.database || "*",
                      allPrivileges: false,
                      selectedPrivileges: [
                        "SELECT",
                        "INSERT",
                        "UPDATE",
                        "DELETE",
                      ],
                    })
                  }
                >
                  {t("权限授权…")}
                </button>
                {supportsLock && (
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={() =>
                      setUserModal({
                        kind: "lock",
                        username: activeUser.username,
                        host: activeUser.host || "%",
                        lock: activeUser.canLogin,
                      })
                    }
                  >
                    {activeUser.canLogin ? (
                      <>
                        <Lock size={11} color="var(--fs-warning)" />
                        <span>{t("锁定账号")}</span>
                      </>
                    ) : (
                      <>
                        <Unlock size={11} color="var(--fs-good)" />
                        <span>{t("解锁账号")}</span>
                      </>
                    )}
                  </button>
                )}
                <button
                  type="button"
                  className="fs-btn fs-btn-danger compact"
                  onClick={() =>
                    setUserModal({
                      kind: "drop",
                      username: activeUser.username,
                      host: activeUser.host || "%",
                    })
                  }
                >
                  {t("删除用户…")}
                </button>
              </div>

              <div
                style={{
                  padding: 12,
                  overflowY: "auto",
                  display: "flex",
                  flexDirection: "column",
                  gap: 8,
                }}
              >
                <div
                  style={{
                    fontSize: 11,
                    fontWeight: 600,
                    color: "var(--fs-muted)",
                  }}
                >
                  {t("已授予权限与角色语句")}
                </div>
                {activeUser.rolesOrGrants ? (
                  activeUser.rolesOrGrants
                    .split("\n")
                    .filter(Boolean)
                    .map((line, i) => (
                      <div
                        key={i}
                        className="fs-mono"
                        style={{
                          padding: 8,
                          borderRadius: 5,
                          background: "var(--fs-surface)",
                          fontSize: 11,
                          color: "var(--fs-accent)",
                        }}
                      >
                        {line}
                      </div>
                    ))
                ) : (
                  <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                    {t(
                      "暂无可显示的权限明细，可点击右上角「权限授权…」配置权限。"
                    )}
                  </div>
                )}
              </div>
            </>
          ) : (
            <div
              style={{
                flex: 1,
                display: "flex",
                alignItems: "center",
                justifyContent: "center",
                color: "var(--fs-muted)",
                fontSize: 12,
              }}
            >
              {t("在左侧选择一个数据库用户以查看或管理其权限。")}
            </div>
          )}
        </div>
      </div>

      {/* User Row Right-Click Context Menu */}
      {userCtxMenu &&
        createPortal(
          <div
            className="fs-ctx-menu"
            style={{
              left: Math.min(userCtxMenu.x, window.innerWidth - 210),
              top: Math.min(userCtxMenu.y, window.innerHeight - 180),
            }}
            onMouseDown={(e) => e.stopPropagation()}
          >
            <button
              type="button"
              className="fs-ctx-item"
              onClick={() => {
                setUserModal({
                  kind: "password",
                  username: userCtxMenu.user.username,
                  host: userCtxMenu.user.host || "%",
                  password: "",
                  confirmPassword: "",
                });
                setUserCtxMenu(null);
              }}
            >
              <span>{t("修改密码…")}</span>
            </button>
            <button
              type="button"
              className="fs-ctx-item"
              onClick={() => {
                setUserModal({
                  kind: "grant",
                  username: userCtxMenu.user.username,
                  host: userCtxMenu.user.host || "%",
                  isRevoke: false,
                  targetDb: session.database || "*",
                  allPrivileges: false,
                  selectedPrivileges: ["SELECT", "INSERT", "UPDATE", "DELETE"],
                });
                setUserCtxMenu(null);
              }}
            >
              <span>{t("权限授权…")}</span>
            </button>
            {supportsLock && (
              <button
                type="button"
                className="fs-ctx-item"
                onClick={() => {
                  setUserModal({
                    kind: "lock",
                    username: userCtxMenu.user.username,
                    host: userCtxMenu.user.host || "%",
                    lock: userCtxMenu.user.canLogin,
                  });
                  setUserCtxMenu(null);
                }}
              >
                <span>
                  {userCtxMenu.user.canLogin ? t("锁定账号") : t("解锁账号")}
                </span>
              </button>
            )}
            <div className="fs-ctx-sep" />
            <button
              type="button"
              className="fs-ctx-item danger"
              onClick={() => {
                setUserModal({
                  kind: "drop",
                  username: userCtxMenu.user.username,
                  host: userCtxMenu.user.host || "%",
                });
                setUserCtxMenu(null);
              }}
            >
              <span>{t("删除用户…")}</span>
            </button>
          </div>,
          document.body
        )}
    </div>
  );
};
