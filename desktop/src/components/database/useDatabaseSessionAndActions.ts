import React, { useEffect } from "react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  CreateTableDraft,
  DbColumnInfo,
  DbFilterRule,
  DbObjectEntry,
  DbSessionSummary,
  DbSortRule,
} from "../../types";
import {
  buildOpenSheetTableDraft,
  commonTypesForEngine,
  type DatabasePaneProps,
  type DatabaseSubDoc,
  type DbAdminModalState,
  type InlineRowDraftState,
  type TableMaintAction,
  type TableMaintModalState,
} from "./dbUtils";

export interface UseDatabaseSessionAndActionsParams {
  profile: ConnectionProfile;
  engine: string;
  sqlPluginReady: boolean;
  session: DbSessionSummary | null;
  setSession: React.Dispatch<React.SetStateAction<DbSessionSummary | null>>;
  connecting: boolean;
  setConnecting: (v: boolean) => void;
  setEnteredPassword: (v: string) => void;
  setHasSavedPassword: (v: boolean) => void;
  setConnError: (err: string | null) => void;
  setDatabases: (dbs: string[]) => void;
  objects: DbObjectEntry[];
  setObjects: (objs: DbObjectEntry[]) => void;
  tableColumns: DbColumnInfo[];
  lastInspectedObject: DbObjectEntry | null;
  setLastInspectedObject: (obj: DbObjectEntry | null) => void;
  docs: DatabaseSubDoc[];
  setDocs: React.Dispatch<React.SetStateAction<DatabaseSubDoc[]>>;
  activeDoc: DatabaseSubDoc | undefined;
  setActiveDocId: (id: string) => void;
  setSqlByDoc: React.Dispatch<React.SetStateAction<Record<string, string>>>;
  setPageOffset: (offset: number) => void;
  setShowFilterBar: (v: boolean) => void;
  setFilters: (next: DbFilterRule[]) => void;
  setSorts: (next: DbSortRule[]) => void;
  setInlineRowDraft: (next: InlineRowDraftState | null) => void;
  setCreateTableError: (err: string | null) => void;
  setTableDraft: (draft: CreateTableDraft) => void;
  setShowCreateTableModal: (v: boolean) => void;
  setDbAdminModal: (next: DbAdminModalState | null) => void;
  setTableMaintModal: React.Dispatch<
    React.SetStateAction<TableMaintModalState | null>
  >;
  externalSwitchDatabase: DatabasePaneProps["externalSwitchDatabase"];
  externalOpenObject: DatabasePaneProps["externalOpenObject"];
  externalAction: DatabasePaneProps["externalAction"];
  onSessionChanged: DatabasePaneProps["onSessionChanged"];
  onSelectObjectForInspector: DatabasePaneProps["onSelectObjectForInspector"];
  onStatusMessage: (msg: string) => void;
}

export function useDatabaseSessionAndActions({
  profile,
  engine,
  sqlPluginReady,
  session,
  setSession,
  connecting,
  setConnecting,
  setEnteredPassword,
  setHasSavedPassword,
  setConnError,
  setDatabases,
  objects,
  setObjects,
  tableColumns,
  lastInspectedObject,
  setLastInspectedObject,
  docs,
  setDocs,
  activeDoc,
  setActiveDocId,
  setSqlByDoc,
  setPageOffset,
  setShowFilterBar,
  setFilters,
  setSorts,
  setInlineRowDraft,
  setCreateTableError,
  setTableDraft,
  setShowCreateTableModal,
  setDbAdminModal,
  setTableMaintModal,
  externalSwitchDatabase,
  externalOpenObject,
  externalAction,
  onSessionChanged,
  onSelectObjectForInspector,
  onStatusMessage,
}: UseDatabaseSessionAndActionsParams) {
  const { t } = useI18n();

  const connectSession = async (pwdOverride?: string) => {
    if (!sqlPluginReady) return;
    setConnecting(true);
    setConnError(null);
    try {
      const sum = await Backend.dbConnect(profile.id, pwdOverride || undefined);
      setSession(sum);
      setEnteredPassword("");
      const [dbs, objs] = await Promise.all([
        Backend.dbListDatabases(sum.sessionId).catch(() => []),
        Backend.dbListObjects(sum.sessionId).catch(() => []),
      ]);
      setDatabases(dbs);
      setObjects(objs);
      onSessionChanged(sum, dbs, objs, sum.database);
    } catch (err) {
      setConnError(String(err));
    } finally {
      setConnecting(false);
    }
  };

  useEffect(() => {
    void Backend.getProfileSecret(profile.id, "password")
      .then((s) => setHasSavedPassword(Boolean(s)))
      .catch(() => {});
  }, [profile.id]);

  useEffect(() => {
    if (sqlPluginReady && !session && !connecting) {
      void connectSession();
    }
    return () => {
      if (session) {
        void Backend.dbDisconnect(session.sessionId);
      }
    };
  }, [profile.id, sqlPluginReady]);

  const reloadCatalog = async (
    sid: number,
    currentSummary?: DbSessionSummary
  ) => {
    const activeSum = currentSummary ?? session;
    const [dbs, objs] = await Promise.all([
      Backend.dbListDatabases(sid).catch(() => []),
      Backend.dbListObjects(sid).catch(() => []),
    ]);
    setDatabases(dbs);
    setObjects(objs);
    onSessionChanged(activeSum, dbs, objs, activeSum?.database);
  };

  useEffect(() => {
    if (!externalSwitchDatabase || !session || session.engine === "sqlite")
      return;
    if (externalSwitchDatabase.database === session.database) return;
    void (async () => {
      try {
        const updated = await Backend.dbSwitchDatabase(
          session.sessionId,
          externalSwitchDatabase.database
        );
        setSession(updated);
        await reloadCatalog(updated.sessionId, updated);
      } catch (err) {
        onStatusMessage(String(err));
      }
    })();
  }, [externalSwitchDatabase?.nonce]);

  useEffect(() => {
    if (!externalOpenObject || !session) return;
    const targetObj = externalOpenObject.object;
    const targetDb = externalOpenObject.database;
    void (async () => {
      let activeSession = session;
      let resolvedObj = targetObj;
      if (
        targetDb &&
        targetDb !== session.database &&
        session.engine !== "sqlite"
      ) {
        try {
          activeSession = await Backend.dbSwitchDatabase(
            session.sessionId,
            targetDb
          );
          setSession(activeSession);
          const [dbs, objs] = await Promise.all([
            Backend.dbListDatabases(activeSession.sessionId).catch(() => []),
            Backend.dbListObjects(activeSession.sessionId).catch(() => []),
          ]);
          setDatabases(dbs);
          setObjects(objs);
          onSessionChanged(activeSession, dbs, objs, activeSession.database);
          const fresh = objs.find(
            (o) => o.name === targetObj.name && o.schema === targetObj.schema
          );
          if (fresh) resolvedObj = fresh;
        } catch (err) {
          onStatusMessage(String(err));
          return;
        }
      }
      const docId = `obj-${targetDb || activeSession.database}-${
        resolvedObj.schema
      }-${resolvedObj.name}`;
      setDocs((prev) => {
        const exists = prev.find((d) => d.id === docId);
        if (exists) {
          return prev.map((d) =>
            d.id === docId ? { ...d, object: resolvedObj } : d
          );
        }
        return [
          ...prev,
          {
            id: docId,
            kind: "table",
            title: resolvedObj.name,
            object: resolvedObj,
          },
        ];
      });
      setActiveDocId(docId);
      setPageOffset(0);
      setFilters([]);
      setSorts([]);
      setInlineRowDraft(null);
      setLastInspectedObject(resolvedObj);
      onSelectObjectForInspector(activeSession.sessionId, resolvedObj);
    })();
  }, [externalOpenObject?.nonce]);

  const openCreateTableSheet = () => {
    setCreateTableError(null);
    setTableDraft(buildOpenSheetTableDraft(engine));
    setShowCreateTableModal(true);
  };

  const openUsersDoc = () => {
    const id = "users-tab";
    if (!docs.some((d) => d.id === id)) {
      setDocs((prev) => [
        ...prev,
        { id, kind: "users", title: t("db.userManagement") },
      ]);
    }
    setActiveDocId(id);
  };

  const openNewQueryDoc = () => {
    const id = `query-${Date.now()}`;
    const num = docs.filter((d) => d.kind === "query").length + 1;
    setDocs((prev) => [...prev, { id, kind: "query", title: `SQL ${num}` }]);
    setSqlByDoc((prev) => ({ ...prev, [id]: "SELECT 1;" }));
    setActiveDocId(id);
  };

  const openTableMaint = (
    action: TableMaintAction,
    rawTarget?: string,
    colName?: string
  ) => {
    const fallbackObj = activeDoc?.object ?? lastInspectedObject;
    let sch = fallbackObj?.schema || "";
    let tbl = fallbackObj?.name || "";
    if (rawTarget && rawTarget.trim()) {
      if (rawTarget.includes(".")) {
        const [s, tName] = rawTarget.split(".", 2);
        sch = s;
        tbl = tName;
      } else {
        tbl = rawTarget.trim();
        const found = objects.find((o) => o.name === tbl);
        if (found) sch = found.schema;
      }
    }
    if (!tbl) return;

    const matchedObj =
      objects.find((o) => o.name === tbl && (!sch || o.schema === sch)) ??
      fallbackObj;

    const defType =
      commonTypesForEngine(engine).find(
        (c) =>
          c.toLowerCase().includes("char") || c === "TEXT" || c === "String"
      ) || "varchar(64)";

    const existingCol =
      colName && activeDoc?.object?.name === tbl
        ? tableColumns.find((c) => c.name === colName)
        : undefined;

    setTableMaintModal({
      action,
      schema: sch,
      tableName: tbl,
      objectHandle: matchedObj?.handle,
      isView: matchedObj?.objectType.toUpperCase().includes("VIEW"),
      oldColName: colName,
      origColType: existingCol?.dataType,
      origNullable: existingCol?.nullable,
      origComment: existingCol?.comment,
      inputName:
        action === "renameTable"
          ? tbl
          : action === "duplicateTable"
          ? `${tbl}_copy`
          : action === "renameColumn" || action === "editColumn"
          ? colName || ""
          : "",
      colType: existingCol?.dataType || defType,
      nullable: existingCol ? existingCol.nullable : true,
      defaultExpr: "",
      comment:
        action === "commentTable"
          ? matchedObj?.comment || ""
          : existingCol?.comment || "",
      copyWithData: true,
      error: null,
    });

    // If editing a column whose metadata isn't in active tableColumns yet, fetch live column metadata!
    if (
      action === "editColumn" &&
      colName &&
      !existingCol &&
      session &&
      matchedObj
    ) {
      void Backend.dbGetColumns(session.sessionId, matchedObj.handle)
        .then((cols) => {
          const hit = cols.find((c) => c.name === colName);
          if (!hit) return;
          setTableMaintModal((prev) =>
            prev &&
            prev.action === "editColumn" &&
            prev.oldColName === colName &&
            prev.tableName === tbl
              ? {
                  ...prev,
                  colType: hit.dataType,
                  origColType: hit.dataType,
                  nullable: hit.nullable,
                  origNullable: hit.nullable,
                  comment: hit.comment || "",
                  origComment: hit.comment || "",
                }
              : prev
          );
        })
        .catch(() => {});
    }
  };

  useEffect(() => {
    if (!externalAction || !session) return;
    if (externalAction.kind === "newDb") {
      setDbAdminModal({
        action: "create",
        dbName: "",
        newName: "",
        charset:
          engine === "postgres" || engine === "kingbase" ? "UTF8" : "utf8mb4",
        collation:
          engine === "mariadb"
            ? "utf8mb4_general_ci"
            : "utf8mb4_0900_ai_ci",
        owner: "",
        confirmInput: "",
      });
    } else if (externalAction.kind === "editDb" && externalAction.payload) {
      setDbAdminModal({
        action: "alter",
        dbName: externalAction.payload,
        newName: externalAction.payload,
        charset:
          engine === "postgres" || engine === "kingbase" ? "UTF8" : "utf8mb4",
        collation:
          engine === "mariadb"
            ? "utf8mb4_general_ci"
            : "utf8mb4_0900_ai_ci",
        owner: "",
        confirmInput: "",
      });
    } else if (externalAction.kind === "dropDb" && externalAction.payload) {
      setDbAdminModal({
        action: "drop",
        dbName: externalAction.payload,
        newName: "",
        charset: "",
        collation: "",
        owner: "",
        confirmInput: "",
      });
    } else if (externalAction.kind === "users") {
      openUsersDoc();
    } else if (externalAction.kind === "newTable") {
      openCreateTableSheet();
    } else if (
      [
        "dropTable",
        "truncateTable",
        "renameTable",
        "commentTable",
        "duplicateTable",
      ].includes(externalAction.kind)
    ) {
      openTableMaint(
        externalAction.kind as TableMaintAction,
        externalAction.payload
      );
    } else if (externalAction.kind === "addColumn") {
      const raw = (externalAction.payload || "").trim();
      const tblPart = raw.includes("::") ? raw.split("::")[0] : raw || undefined;
      openTableMaint("addColumn", tblPart);
    } else if (
      ["editColumn", "renameColumn", "dropColumn"].includes(externalAction.kind)
    ) {
      const raw = (externalAction.payload || "").trim();
      if (raw.includes("::")) {
        const [tblPart, colPart] = raw.split("::");
        openTableMaint(
          externalAction.kind as TableMaintAction,
          tblPart || undefined,
          colPart
        );
      } else {
        // Right Inspector sends payload directly as the column name!
        openTableMaint(
          externalAction.kind as TableMaintAction,
          undefined,
          raw
        );
      }
    } else if (
      externalAction.kind === "filterValue" &&
      externalAction.payload &&
      activeDoc?.kind === "table"
    ) {
      setShowFilterBar(true);
      setFilters([
        { column: 0, op: 6, first: externalAction.payload, second: "" },
      ]);
      setPageOffset(0);
    }
  }, [externalAction?.nonce]);

  return {
    connectSession,
    reloadCatalog,
    openCreateTableSheet,
    openUsersDoc,
    openNewQueryDoc,
    openTableMaint,
  };
}
