import React, { useMemo, useState } from "react";
import {
  Activity,
  AlertTriangle,
  ArrowRightLeft,
  Check,
  ChevronDown,
  Clock,
  Database,
  Download,
  FileCode2,
  Lock,
  Package,
  Plus,
  Power,
  RotateCcw,
  ShieldAlert,
  SlidersHorizontal,
  Square,
  Table as TableIcon,
  Unlock,
  Upload,
  Users,
  Wrench,
  Zap,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import { VendorBrandIcon } from "../common/VendorBrandIcons";
import type {
  ConnectionProfile,
  DbObjectEntry,
  DbSessionSummary,
  PluginStatusItem,
} from "../../types";
import {
  type DropdownChoice,
  type PopupMenuItemSpec,
  WorkbenchConfirmAlert,
  WorkbenchDropdown,
  WorkbenchMenuButton,
} from "../common/WorkbenchControls";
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
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 7,
                  fontWeight: 600,
                  fontSize: 14,
                  color: connError ? "var(--fs-error)" : "var(--fs-ink)",
                }}
              >
                {connError && <AlertTriangle size={15} color="var(--fs-error)" />}
                <span>
                  {connError
                    ? t("db.connLostOrFailed")
                    : t("common.disconnected")}
                </span>
              </div>
              {connError && (
                <div
                  style={{
                    width: "100%",
                    padding: "9px 11px",
                    borderRadius: 6,
                    background: "rgba(235, 87, 87, 0.12)",
                    border: "1px solid rgba(235, 87, 87, 0.42)",
                    fontSize: 12,
                    color: "var(--fs-ink)",
                    lineHeight: 1.45,
                    wordBreak: "break-word",
                  }}
                >
                  {connError}
                </div>
              )}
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
                    if (e.key === "Enter") void connectSession(enteredPassword);
                  }}
                />
              )}
              <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
                <button
                  className="fs-btn fs-btn-primary"
                  disabled={connecting}
                  onClick={() => void connectSession(enteredPassword)}
                >
                  {connecting
                    ? t("正在连接…")
                    : connError
                    ? t("db.reconnect")
                    : t("打开连接")}
                </button>
                {connError &&
                  profile.engine !== "sqlite" &&
                  profile.host.trim() && (
                    <button
                      type="button"
                      className="fs-btn"
                      onClick={() => {
                        window.dispatchEvent(
                          new CustomEvent("fastshell:open-netdiag", {
                            detail: {
                              host: profile.host.trim(),
                              port: profile.port > 0 ? profile.port : undefined,
                              mode: "tcpMatrix",
                            },
                          })
                        );
                      }}
                    >
                      <Zap size={12} color="var(--fs-warning)" />
                      <span>{t("网络诊断")}</span>
                    </button>
                  )}
              </div>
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
  sqlBusy?: boolean;
  clientReadOnly?: boolean;
  onToggleClientReadOnly?: () => void;
  inTransaction: boolean;
  setInTransaction: React.Dispatch<React.SetStateAction<boolean>>;
  manualTxMode: boolean;
  setManualTxMode: React.Dispatch<React.SetStateAction<boolean>>;
  onOpenSavedQueries?: () => void;
  onOpenQueryHistory?: () => void;
  onOpenProcessMonitor?: () => void;
  onOpenRunSqlFile?: () => void;
  onOpenImportWizard?: () => void;
  onOpenDumpDatabase?: () => void;
  onOpenSchemaDiff?: () => void;
  onOpenNetDiag?: () => void;
  onCancelQuery?: () => Promise<void>;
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
  onDbError: (err: unknown) => void;
  onStatusMessage: (msg: string) => void;
}

const CREATE_DB_SENTINEL = "__fs_create_new_database__";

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
  sqlBusy = false,
  clientReadOnly = false,
  onToggleClientReadOnly,
  inTransaction,
  setInTransaction,
  manualTxMode,
  setManualTxMode,
  onOpenQueryHistory,
  onOpenProcessMonitor,
  onOpenRunSqlFile,
  onOpenImportWizard,
  onOpenDumpDatabase,
  onOpenSchemaDiff,
  onOpenNetDiag,
  onCancelQuery,
  openNewQueryDoc,
  openCreateTableSheet,
  openUsersDoc,
  onSessionChanged,
  onOpenPluginCenter,
  onDbError,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [txBusy, setTxBusy] = useState(false);
  const [pendingSwitchDb, setPendingSwitchDb] = useState<string | null>(null);
  const [pendingDisconnectTx, setPendingDisconnectTx] = useState(false);

  const performDisconnect = async (rollbackFirst: boolean) => {
    if (rollbackFirst) {
      await Backend.dbTxControl(session.sessionId, "rollback").catch(() => {});
    }
    setInTransaction(false);
    setManualTxMode(false);
    await Backend.dbDisconnect(session.sessionId);
    setSession(null);
    setObjects([]);
    onSessionChanged(null, [], []);
  };

  const performSwitchDb = async (targetDb: string) => {
    try {
      if (inTransaction) {
        await Backend.dbTxControl(session.sessionId, "rollback").catch(() => {});
        setInTransaction(false);
        setManualTxMode(false);
      }
      const updated = await Backend.dbSwitchDatabase(
        session.sessionId,
        targetDb
      );
      setSession(updated);
      await reloadCatalog(updated.sessionId, updated);
    } catch (err) {
      onDbError(err);
    }
  };

  const toggleManualTx = async () => {
    if (txBusy) return;
    if (!inTransaction && !manualTxMode) {
      if (clientReadOnly) {
        onStatusMessage(t("db.readOnlyInterceptMsg"));
        return;
      }
      setTxBusy(true);
      try {
        const res = await Backend.dbTxControl(session.sessionId, "begin");
        setInTransaction(res.inTransaction);
        setManualTxMode(res.inTransaction);
        onStatusMessage(t("db.txStartedToast"));
      } catch (err) {
        onDbError(err);
      } finally {
        setTxBusy(false);
      }
    } else {
      if (inTransaction) {
        await runTxAction("rollback", false);
      } else {
        setManualTxMode(false);
      }
    }
  };

  const runTxAction = async (
    action: "commit" | "rollback",
    keepManualMode = false
  ) => {
    if (txBusy) return;
    setTxBusy(true);
    try {
      const res = await Backend.dbTxControl(session.sessionId, action);
      setInTransaction(res.inTransaction);
      if (!keepManualMode && !res.inTransaction) {
        setManualTxMode(false);
      }
      onStatusMessage(
        action === "commit"
          ? t("db.txCommittedToast")
          : t("db.txRolledBackToast")
      );
    } catch (err) {
      onDbError(err);
    } finally {
      setTxBusy(false);
    }
  };

  const enhancedDbChoices = useMemo<DropdownChoice<string>[]>(() => {
    if (session.engine === "sqlite") return dbChoices;
    return [
      ...dbChoices,
      {
        value: CREATE_DB_SENTINEL,
        label: `+ ${t("db.newDatabase")}…`,
        disabled: clientReadOnly,
        separatorBefore: dbChoices.length > 0,
      },
    ];
  }, [dbChoices, session.engine, clientReadOnly, t]);

  const toolsMenuItems: PopupMenuItemSpec[] = [
    ...(session.engine !== "sqlite" && onOpenProcessMonitor
      ? [
          {
            label: t("db.sessionMonitor"),
            icon: <Activity size={12} />,
            onClick: onOpenProcessMonitor,
          },
        ]
      : []),
    ...(session.engine !== "sqlite"
      ? [
          {
            label: t("db.userManagement"),
            icon: <Users size={12} />,
            onClick: openUsersDoc,
          },
        ]
      : []),
    ...(onOpenQueryHistory
      ? [
          {
            label: t("db.queryHistoryBtn"),
            icon: <Clock size={12} />,
            onClick: onOpenQueryHistory,
          },
        ]
      : []),
    ...(onOpenRunSqlFile
      ? [
          {
            label: t("db.runSqlFileBtn"),
            icon: <FileCode2 size={12} />,
            disabled: clientReadOnly,
            separatorBefore: true,
            onClick: onOpenRunSqlFile,
          },
        ]
      : []),
    ...(onOpenImportWizard
      ? [
          {
            label: t("导入向导…"),
            icon: <Upload size={12} />,
            disabled: clientReadOnly || activeDoc?.kind !== "table",
            onClick: onOpenImportWizard,
          },
        ]
      : []),
    ...(onOpenDumpDatabase
      ? [
          {
            label: t("db.dumpDatabaseMenu"),
            icon: <Download size={12} />,
            onClick: onOpenDumpDatabase,
          },
        ]
      : []),
    ...(onOpenSchemaDiff
      ? [
          {
            label: t("db.schemaDiffMenu"),
            icon: <ArrowRightLeft size={12} />,
            onClick: onOpenSchemaDiff,
          },
        ]
      : []),
    ...(onOpenNetDiag
      ? [
          {
            label: t("netdiag.title"),
            icon: <ShieldAlert size={12} />,
            separatorBefore: true,
            onClick: onOpenNetDiag,
          },
        ]
      : []),
    {
      label: t("wb.pluginManager"),
      icon: <Package size={12} />,
      onClick: onOpenPluginCenter,
    },
    {
      label: t("db.disconnect"),
      icon: <Power size={12} />,
      danger: true,
      separatorBefore: true,
      onClick: async () => {
        const hasTx =
          inTransaction ||
          (engine !== "clickhouse" &&
            (await Backend.dbHasActiveTransaction({
              sessionId: session.sessionId,
              profileId: profile.id,
            }).catch(() => false)));
        if (hasTx) {
          setInTransaction(true);
          setPendingDisconnectTx(true);
          return;
        }
        await performDisconnect(false);
      },
    },
  ];

  return (
    <>
      {/* 550px GOLDEN DECLUTTERED TOOLBAR: ONLY [Engine + DB Selector], [ReadOnly], [Manual TX], [Tools] */}
      <div
        className="fs-pane-bar"
        style={{ flexWrap: "nowrap", gap: 6, overflowX: "auto" }}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 6,
            minWidth: 0,
            flex: 1,
          }}
        >
          <span
            className="fs-badge fs-badge-selected"
            style={{
              flexShrink: 0,
              display: "inline-flex",
              alignItems: "center",
              gap: 5,
            }}
          >
            <VendorBrandIcon brand={engine} size={13} />
            <span>{engine.toUpperCase()}</span>
          </span>

          {session.engine !== "sqlite" && enhancedDbChoices.length > 0 ? (
            <WorkbenchDropdown
              compact
              value={session.database}
              choices={enhancedDbChoices}
              style={{ width: 168, maxWidth: "48%" }}
              onChange={(targetDb) => {
                if (targetDb === CREATE_DB_SENTINEL) {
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
                  });
                  return;
                }
                void (async () => {
                  const hasTx =
                    inTransaction ||
                    (engine !== "clickhouse" &&
                      (await Backend.dbHasActiveTransaction({
                        sessionId: session.sessionId,
                        profileId: profile.id,
                      }).catch(() => false)));
                  if (hasTx) {
                    setInTransaction(true);
                    setPendingSwitchDb(targetDb);
                    return;
                  }
                  await performSwitchDb(targetDb);
                })();
              }}
            />
          ) : (
            <span
              className="fs-mono"
              style={{
                fontSize: 11.5,
                overflow: "hidden",
                textOverflow: "ellipsis",
                whiteSpace: "nowrap",
              }}
            >
              {session.database || "main"}
            </span>
          )}
        </div>

        <div style={{ display: "flex", alignItems: "center", gap: 5, flexShrink: 0 }}>
          {sqlBusy && onCancelQuery && (
            <button
              type="button"
              className="fs-btn fs-btn-danger compact"
              onClick={() => void onCancelQuery()}
            >
              <Square size={10} />
              <span>{t("db.cancelQuery")}</span>
            </button>
          )}

          {onToggleClientReadOnly && (
            <button
              type="button"
              className="fs-btn compact"
              onClick={onToggleClientReadOnly}
              style={
                clientReadOnly
                  ? {
                      borderColor: "rgba(251, 191, 36, 0.48)",
                      color: "var(--fs-warning)",
                    }
                  : undefined
              }
            >
              {clientReadOnly ? (
                <>
                  <Lock size={11} color="var(--fs-warning)" />
                  <span>{t("db.clientReadOnlyOn")}</span>
                </>
              ) : (
                <>
                  <Unlock size={11} color="var(--fs-good)" />
                  <span>{t("db.clientReadOnlyOff")}</span>
                </>
              )}
            </button>
          )}

          {engine !== "clickhouse" && (
            <button
              type="button"
              className={`fs-btn compact ${
                inTransaction || manualTxMode ? "fs-btn-primary" : ""
              }`}
              disabled={txBusy}
              onClick={() => void toggleManualTx()}
            >
              <Zap size={11} />
              <span>{t("db.manualTxBtn")}</span>
            </button>
          )}

          <WorkbenchMenuButton
            ariaLabel={t("db.toolsMenu")}
            align="right"
            className="fs-btn compact"
            items={toolsMenuItems}
          >
            <Wrench size={11} />
            <span>{t("db.toolsMenu")}</span>
            <ChevronDown size={10} />
          </WorkbenchMenuButton>
        </div>
      </div>

      {/* Conditional Amber Uncommitted Transaction Banner */}
      {inTransaction && (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            gap: 8,
            padding: "5px 10px",
            background: "rgba(251, 191, 36, 0.14)",
            borderBottom: "1px solid rgba(251, 191, 36, 0.45)",
            fontSize: 11.5,
            color: "var(--fs-ink)",
            flexShrink: 0,
          }}
        >
          <div style={{ display: "flex", alignItems: "center", gap: 6, minWidth: 0 }}>
            <AlertTriangle size={13} color="var(--fs-warning)" style={{ flexShrink: 0 }} />
            <span
              style={{
                overflow: "hidden",
                textOverflow: "ellipsis",
                whiteSpace: "nowrap",
              }}
            >
              {t("db.txActiveBanner")}
            </span>
          </div>
          <div style={{ display: "flex", alignItems: "center", gap: 5, flexShrink: 0 }}>
            <button
              type="button"
              className="fs-btn compact"
              style={{ color: "var(--fs-good)" }}
              disabled={txBusy}
              onClick={() => void runTxAction("commit")}
            >
              <Check size={11} />
              <span>{t("db.txCommit")}</span>
            </button>
            <button
              type="button"
              className="fs-btn compact"
              style={{ color: "var(--fs-warning)" }}
              disabled={txBusy}
              onClick={() => void runTxAction("rollback")}
            >
              <RotateCcw size={11} />
              <span>{t("db.txRollback")}</span>
            </button>
          </div>
        </div>
      )}

      {/* Sub-Document Bar */}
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
          disabled={
            clientReadOnly || (session.engine === "sqlite" && session.readOnly)
          }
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
            ) : d.kind === "design" ? (
              <SlidersHorizontal size={12} color="var(--fs-accent)" />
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

      {pendingSwitchDb && (
        <WorkbenchConfirmAlert
          title={t("db.txSwitchDbConfirmTitle")}
          message={t("db.txSwitchDbConfirmDesc")}
          confirmLabel={t("common.execute")}
          danger
          onCancel={() => setPendingSwitchDb(null)}
          onConfirm={() => {
            const db = pendingSwitchDb;
            setPendingSwitchDb(null);
            void performSwitchDb(db);
          }}
        />
      )}

      {pendingDisconnectTx && (
        <WorkbenchConfirmAlert
          title={t("db.txSwitchDbConfirmTitle")}
          message={t("db.txActiveBanner")}
          confirmLabel={t("db.disconnect")}
          danger
          onCancel={() => setPendingDisconnectTx(false)}
          onConfirm={() => {
            setPendingDisconnectTx(false);
            void performDisconnect(true);
          }}
        />
      )}
    </>
  );
};
