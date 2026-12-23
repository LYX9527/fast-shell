import React from "react";
import {
  Database,
  Lock,
  Plus,
  Table as TableIcon,
  Unlock,
  Users,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  DbObjectEntry,
  DbSessionSummary,
  PluginStatusItem,
} from "../../types";
import { type DropdownChoice, WorkbenchDropdown } from "../WorkbenchChrome";
import type { DatabaseSubDoc, DbAdminModalState } from "./dbUtils";

export interface DatabaseDisconnectedViewProps {
  profile: ConnectionProfile;
  sqlPluginReady: boolean;
  connecting: boolean;
  installingPlugin: boolean;
  setInstallingPlugin: (v: boolean) => void;
  connError: string | null;
  setConnError: (err: string | null) => void;
  hasSavedPassword: boolean;
  enteredPassword: string;
  setEnteredPassword: (val: string) => void;
  connectSession: (pwdOverride?: string) => Promise<void>;
  onPluginsChanged?: (next: PluginStatusItem[]) => void;
  onOpenPluginCenter: () => void;
}

export const DatabaseDisconnectedView: React.FC<DatabaseDisconnectedViewProps> = ({
  profile,
  sqlPluginReady,
  connecting,
  installingPlugin,
  setInstallingPlugin,
  connError,
  setConnError,
  hasSavedPassword,
  enteredPassword,
  setEnteredPassword,
  connectSession,
  onPluginsChanged,
  onOpenPluginCenter,
}) => {
  const { t } = useI18n();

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
      <div className="fs-pane-bar">
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          <Database size={14} color="var(--fs-accent)" />
          <strong style={{ fontSize: 12 }}>{profile.name}</strong>
        </div>
        <button className="fs-btn compact" onClick={onOpenPluginCenter}>
          {t("wb.pluginManager")}
        </button>
      </div>
      {(connecting || installingPlugin) && <div className="fs-activity-line" />}
      <div
        style={{
          flex: 1,
          display: "flex",
          alignItems: "center",
          justifyContent: "center",
          padding: 16,
        }}
      >
        <div
          style={{
            width: "100%",
            maxWidth: 380,
            display: "flex",
            flexDirection: "column",
            alignItems: "flex-start",
            gap: 11,
            fontSize: 13,
          }}
        >
          {!sqlPluginReady ? (
            <>
              <div>{t("未安装关系型数据库插件，安装后即可连接。")}</div>
              {connError && (
                <div style={{ fontSize: 12, color: "var(--fs-error)" }}>
                  {connError}
                </div>
              )}
              <div style={{ display: "flex", gap: 8 }}>
                <button
                  className="fs-btn fs-btn-primary"
                  disabled={installingPlugin}
                  onClick={async () => {
                    setInstallingPlugin(true);
                    setConnError(null);
                    try {
                      await Backend.downloadPlugin("sql");
                      const list = await Backend.listPlugins();
                      onPluginsChanged?.(list);
                    } catch (e) {
                      setConnError(String(e));
                    } finally {
                      setInstallingPlugin(false);
                    }
                  }}
                >
                  {installingPlugin
                    ? t("正在安装插件…")
                    : t("安装插件并连接")}
                </button>
                <button
                  className="fs-btn compact"
                  style={{ height: 28 }}
                  onClick={onOpenPluginCenter}
                >
                  {t("wb.pluginManager")}
                </button>
              </div>
            </>
          ) : (
            <>
              <div style={{ fontWeight: 500 }}>
                {connError ? t("连接未就绪") : t("common.disconnected")}
              </div>
              {profile.engine !== "sqlite" && (
                <input
                  type="password"
                  className="fs-input"
                  placeholder={
                    hasSavedPassword
                      ? t("已保存，留空继续使用")
                      : t("输入数据库密码")
                  }
                  value={enteredPassword}
                  onChange={(e) => setEnteredPassword(e.target.value)}
                  onKeyDown={(e) => {
                    if (e.key === "Enter")
                      void connectSession(enteredPassword);
                  }}
                />
              )}
              {connError && (
                <div style={{ fontSize: 12, color: "var(--fs-error)" }}>
                  {connError}
                </div>
              )}
              <button
                className="fs-btn fs-btn-primary"
                disabled={connecting}
                onClick={() => void connectSession(enteredPassword)}
              >
                {connecting ? t("正在连接…") : t("打开连接")}
              </button>
            </>
          )}
        </div>
      </div>
    </div>
  );
};

export interface DatabaseHeaderAndTabsProps {
  profile: ConnectionProfile;
  session: DbSessionSummary;
  engine: string;
  dbChoices: DropdownChoice<string>[];
  docs: DatabaseSubDoc[];
  activeDoc: DatabaseSubDoc | undefined;
  activeDocId: string;
  setDocs: React.Dispatch<React.SetStateAction<DatabaseSubDoc[]>>;
  setActiveDocId: (id: string) => void;
  setSession: (next: DbSessionSummary | null) => void;
  setObjects: (objs: DbObjectEntry[]) => void;
  setDbAdminModal: (next: DbAdminModalState | null) => void;
  reloadCatalog: (sid: number, currentSummary?: DbSessionSummary) => Promise<void>;
  loadActiveTablePage: () => Promise<void>;
  openNewQueryDoc: () => void;
  openCreateTableSheet: () => void;
  openUsersDoc: () => void;
  onSessionChanged: (
    session: DbSessionSummary | null,
    databases: string[],
    objects: DbObjectEntry[],
    activeDb?: string
  ) => void;
  onOpenPluginCenter: () => void;
  onStatusMessage: (msg: string) => void;
}

export const DatabaseHeaderAndTabs: React.FC<DatabaseHeaderAndTabsProps> = ({
  profile,
  session,
  engine,
  dbChoices,
  docs,
  activeDoc,
  activeDocId,
  setDocs,
  setActiveDocId,
  setSession,
  setObjects,
  setDbAdminModal,
  reloadCatalog,
  loadActiveTablePage,
  openNewQueryDoc,
  openCreateTableSheet,
  openUsersDoc,
  onSessionChanged,
  onOpenPluginCenter,
  onStatusMessage,
}) => {
  const { t } = useI18n();

  return (
    <>
      {/* ====================================================================
          1. TOP DATABASE CONNECTION HEADER (DatabaseWorkspaceViews.swift:41-85)
          ==================================================================== */}
      <div className="fs-pane-bar">
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          <Database size={14} color="var(--fs-accent)" />
          <strong>{profile.name}</strong>

          {session.engine !== "sqlite" && dbChoices.length > 0 && (
            <>
              <span style={{ color: "var(--fs-dim)" }}>›</span>
              <WorkbenchDropdown
                compact
                value={session.database}
                choices={dbChoices}
                style={{ width: 170 }}
                onChange={async (targetDb) => {
                  try {
                    const updated = await Backend.dbSwitchDatabase(
                      session.sessionId,
                      targetDb
                    );
                    setSession(updated);
                    await reloadCatalog(updated.sessionId, updated);
                  } catch (err) {
                    onStatusMessage(String(err));
                  }
                }}
              />
            </>
          )}

          {session.tunneled && (
            <span className="fs-badge fs-badge-info">{t("SSH 隧道")}</span>
          )}

          {session.engine === "sqlite" && (
            <button
              type="button"
              className="fs-btn compact"
              onClick={async () => {
                try {
                  const updated = await Backend.dbToggleSqliteWritable(
                    session.sessionId,
                    session.readOnly
                  );
                  setSession(updated);
                  await loadActiveTablePage();
                } catch (err) {
                  onStatusMessage(String(err));
                }
              }}
            >
              {session.readOnly ? (
                <>
                  <Lock size={11} color="var(--fs-warning)" />{" "}
                  {t("db.readOnlyLocked")}
                </>
              ) : (
                <>
                  <Unlock size={11} color="var(--fs-good)" />{" "}
                  {t("db.readWriteUnlocked")}
                </>
              )}
            </button>
          )}
        </div>

        <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
          {session.engine !== "sqlite" && (
            <>
              <button
                type="button"
                className="fs-btn compact"
                onClick={() =>
                  setDbAdminModal({
                    action: "create",
                    dbName: "",
                    newName: "",
                    charset:
                      engine === "postgres" || engine === "kingbase"
                        ? "UTF8"
                        : "utf8mb4",
                    collation:
                      engine === "mariadb"
                        ? "utf8mb4_general_ci"
                        : "utf8mb4_0900_ai_ci",
                    owner: "",
                    confirmInput: "",
                  })
                }
              >
                <Plus size={11} /> {t("db.newDatabase")}
              </button>
              <button
                type="button"
                className="fs-btn compact"
                onClick={openUsersDoc}
              >
                <Users size={11} /> {t("db.userManagement")}
              </button>
            </>
          )}
          <button
            type="button"
            className="fs-btn compact"
            onClick={async () => {
              await Backend.dbDisconnect(session.sessionId);
              setSession(null);
              setObjects([]);
              onSessionChanged(null, [], []);
            }}
          >
            {t("db.disconnect")}
          </button>
          <button
            type="button"
            className="fs-btn compact"
            onClick={onOpenPluginCenter}
          >
            {t("wb.pluginManager")}
          </button>
        </div>
      </div>

      {/* ====================================================================
          2. SUB-DOCUMENT BAR (`+ 新建查询`, `⊞ 新建表`, opened tables / SQL / users)
          ==================================================================== */}
      <div className="fs-doc-tabs">
        <button
          type="button"
          onClick={openNewQueryDoc}
          style={{
            height: 25,
            padding: "0 8px",
            borderRadius: 4,
            border: "none",
            background: "var(--fs-selected)",
            color: "var(--fs-accent)",
            display: "inline-flex",
            alignItems: "center",
            gap: 4,
            fontSize: 11,
            fontWeight: 500,
            cursor: "pointer",
            flexShrink: 0,
          }}
        >
          <Plus size={12} /> {t("db.newQuery")}
        </button>
        <button
          type="button"
          disabled={session.engine === "sqlite" && session.readOnly}
          onClick={openCreateTableSheet}
          style={{
            height: 25,
            padding: "0 8px",
            borderRadius: 4,
            border: "none",
            background: "var(--fs-listing)",
            color: "var(--fs-ink)",
            display: "inline-flex",
            alignItems: "center",
            gap: 4,
            fontSize: 11,
            fontWeight: 500,
            cursor: "pointer",
            flexShrink: 0,
          }}
        >
          <TableIcon size={11} /> {t("db.newTable")}
        </button>
        {docs.map((d) => (
          <div
            key={d.id}
            className={`fs-doc-tab ${d.id === activeDoc?.id ? "active" : ""}`}
            onClick={() => setActiveDocId(d.id)}
          >
            {d.kind === "users" ? (
              <Users size={12} color="var(--fs-accent)" />
            ) : (
              <TableIcon size={12} />
            )}
            <span>{d.title}</span>
            <span
              className="fs-tab-close"
              onClick={(e) => {
                e.stopPropagation();
                const next = docs.filter((x) => x.id !== d.id);
                setDocs(next);
                if (activeDocId === d.id) setActiveDocId(next[0]?.id ?? "");
              }}
            >
              ×
            </span>
          </div>
        ))}
      </div>

      {/* ====================================================================
          3A. EMPTY WORKBENCH VIEW (DatabaseWorkspaceViews.swift:205-226)
          ==================================================================== */}
      {!activeDoc && (
        <div
          style={{
            flex: 1,
            display: "flex",
            flexDirection: "column",
            alignItems: "center",
            justifyContent: "center",
            gap: 10,
            padding: 18,
            background: "var(--fs-listing)",
            textAlign: "center",
          }}
        >
          <TableIcon size={26} color="var(--fs-accent)" strokeWidth={1.5} />
          <div style={{ fontSize: 16, fontWeight: 600 }}>
            {session.database || t("数据库工作区")}
          </div>
          <div style={{ fontSize: 12, color: "var(--fs-muted)" }}>
            {t("双击左侧表或视图查看数据，或者新建查询与数据表。")}
          </div>
          <div style={{ display: "flex", gap: 8, paddingTop: 2 }}>
            <button
              type="button"
              className="fs-btn fs-btn-primary compact"
              onClick={openNewQueryDoc}
            >
              {t("db.newQuery")}
            </button>
            <button
              type="button"
              className="fs-btn compact"
              disabled={session.engine === "sqlite" && session.readOnly}
              onClick={openCreateTableSheet}
            >
              {t("db.newTableModalBtn")}
            </button>
          </div>
        </div>
      )}
    </>
  );
};
