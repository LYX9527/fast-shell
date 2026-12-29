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
  DbTablePage,
} from "../../types";
import { parseDatabaseError } from "./DatabaseErrorBanner";
import {
  buildOpenSheetTableDraft,
  commonTypesForEngine,
  type DatabasePaneProps,
  type DatabaseSubDoc,
  type DbAdminModalState,
  type InlineRowDraftState,
  qualifiedRelation,
  quoteIdent,
  quoteLiteral,
  type TableMaintAction,
  type TableMaintModalState,
} from "./dbUtils";

function normalizeSqlIdent(raw: string): string {
  return raw.toLowerCase().replace(/[_\-\s]/g, "");
}

function isNumericSqlType(dataType?: string): boolean {
  return /int|dec|num|float|double|real|serial|number/i.test(dataType || "");
}

function isBinarySqlType(dataType?: string): boolean {
  return /blob|bytea|binary|varbinary|image|geometry/i.test(dataType || "");
}

function buildSmartEntityFilters(
  colNames: string[],
  colInfos: DbColumnInfo[],
  rawVal: string,
  fieldHint?: string,
  preferPrimaryIdFallback = false
): { filters: DbFilterRule[]; matchAny: boolean } {
  const isPureNum = /^-?\d+(\.\d+)?$/.test(rawVal);
  const normHint = fieldHint ? normalizeSqlIdent(fieldHint) : "";

  if (normHint) {
    let hitIdx = colNames.findIndex((c) => normalizeSqlIdent(c) === normHint);
    if (hitIdx < 0 && preferPrimaryIdFallback) {
      hitIdx = colNames.findIndex((c) => normalizeSqlIdent(c) === "id");
    }
    if (hitIdx >= 0) {
      const colName = colNames[hitIdx];
      const meta =
        colInfos.find((ci) => ci.name === colName) ?? colInfos[hitIdx];
      const useExact =
        (isNumericSqlType(meta?.dataType) && isPureNum) ||
        (normalizeSqlIdent(colName).endsWith("id") && isPureNum);
      return {
        filters: [
          {
            column: hitIdx,
            op: useExact ? 0 : 6,
            first: rawVal,
            second: "",
          },
        ],
        matchAny: false,
      };
    }
  }

  const rules: DbFilterRule[] = [];
  for (let idx = 0; idx < colNames.length && rules.length < 8; idx++) {
    const colName = colNames[idx];
    const meta = colInfos.find((ci) => ci.name === colName) ?? colInfos[idx];
    if (isBinarySqlType(meta?.dataType)) continue;
    if (isNumericSqlType(meta?.dataType)) {
      if (isPureNum) {
        rules.push({ column: idx, op: 0, first: rawVal, second: "" });
      }
    } else {
      rules.push({ column: idx, op: 6, first: rawVal, second: "" });
    }
  }

  if (rules.length === 0 && colNames.length > 0) {
    rules.push({ column: 0, op: 6, first: rawVal, second: "" });
  }

  return {
    filters: rules,
    matchAny: rules.length > 1,
  };
}

function findMatchingTableByFieldHint(
  objects: DbObjectEntry[],
  fieldHint?: string
): { table: DbObjectEntry; matchedFromForeignKeyId: boolean } | null {
  if (!fieldHint) return null;
  const norm = normalizeSqlIdent(fieldHint);
  if (norm.length < 2) return null;
  const hadIdSuffix = norm.length > 2 && norm.endsWith("id");
  const stem = hadIdSuffix ? norm.slice(0, -2) : norm;
  if (stem.length < 2) return null;

  const singular = stem.endsWith("s") && stem.length > 3 ? stem.slice(0, -1) : stem;
  const candidates = new Set<string>();
  for (const base of [stem, singular]) {
    for (const prefix of ["", "sys", "t", "tb", "app", "biz"]) {
      candidates.add(`${prefix}${base}`);
      candidates.add(`${prefix}${base}s`);
      candidates.add(`${prefix}${base}es`);
    }
  }

  const tablesOnly = objects.filter(
    (o) => !o.objectType.toUpperCase().includes("VIEW")
  );
  const hit = tablesOnly.find((o) => candidates.has(normalizeSqlIdent(o.name)));
  return hit ? { table: hit, matchedFromForeignKeyId: hadIdSuffix } : null;
}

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
  tablePage: DbTablePage | null;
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
  setMatchAny: (next: boolean) => void;
  setFilters: (next: DbFilterRule[]) => void;
  setSorts: (next: DbSortRule[]) => void;
  applyImmediateTableFilter: (
    targetObject: DbObjectEntry,
    nextFilters: DbFilterRule[],
    nextMatchAny: boolean
  ) => Promise<void>;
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
  onTransactionReset?: () => void;
  onDbError: (err: unknown) => void;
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
  tablePage,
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
  setMatchAny,
  setFilters,
  setSorts,
  applyImmediateTableFilter,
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
  onTransactionReset,
  onDbError,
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
      setConnError(parseDatabaseError(err).message);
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
    try {
      const [dbs, objs] = await Promise.all([
        Backend.dbListDatabases(sid),
        Backend.dbListObjects(sid),
      ]);
      setDatabases(dbs);
      setObjects(objs);
      onSessionChanged(activeSum, dbs, objs, activeSum?.database);
    } catch (err) {
      onDbError(err);
    }
  };

  useEffect(() => {
    if (!externalSwitchDatabase || !session || session.engine === "sqlite")
      return;
    if (externalSwitchDatabase.database === session.database) return;
    void (async () => {
      try {
        if (session.engine !== "clickhouse") {
          const hasTx = await Backend.dbHasActiveTransaction({
            sessionId: session.sessionId,
            profileId: profile.id,
          }).catch(() => false);
          if (hasTx) {
            await Backend.dbTxControl(session.sessionId, "rollback").catch(
              () => {}
            );
            onTransactionReset?.();
          }
        }
        const updated = await Backend.dbSwitchDatabase(
          session.sessionId,
          externalSwitchDatabase.database
        );
        setSession(updated);
        await reloadCatalog(updated.sessionId, updated);
      } catch (err) {
        onDbError(err);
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
          if (session.engine !== "clickhouse") {
            const hasTx = await Backend.dbHasActiveTransaction({
              sessionId: session.sessionId,
              profileId: profile.id,
            }).catch(() => false);
            if (hasTx) {
              await Backend.dbTxControl(session.sessionId, "rollback").catch(
                () => {}
              );
              onTransactionReset?.();
            }
          }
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
          onDbError(err);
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

  const openNewQueryDoc = (initialSql = "SELECT 1;", customTitle?: string, savedQueryId?: string) => {
    const id = `query-${Date.now()}`;
    const num = docs.filter((d) => d.kind === "query").length + 1;
    setDocs((prev) => [
      ...prev,
      {
        id,
        kind: "query",
        title: customTitle?.trim() || `SQL ${num}`,
        savedQueryId,
      },
    ]);
    setSqlByDoc((prev) => ({ ...prev, [id]: initialSql }));
    setActiveDocId(id);
  };

  const openDesignTableDoc = (rawTarget?: string) => {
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
    const matchedObj =
      objects.find((o) => o.name === tbl && (!sch || o.schema === sch)) ??
      fallbackObj;
    if (!matchedObj || !session) return;
    const docId = `design-${session.database}-${matchedObj.schema}-${matchedObj.name}`;
    setDocs((prev) => {
      const exists = prev.find((d) => d.id === docId);
      if (exists) {
        return prev.map((d) =>
          d.id === docId ? { ...d, object: matchedObj } : d
        );
      }
      return [
        ...prev,
        {
          id: docId,
          kind: "design",
          title: `${t("db.designTable")}: ${matchedObj.name}`,
          object: matchedObj,
        },
      ];
    });
    setActiveDocId(docId);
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
    } else if (externalAction.kind === "designTable") {
      openDesignTableDoc(externalAction.payload);
    } else if (externalAction.kind === "openSavedQuery" && externalAction.payload) {
      openNewQueryDoc(externalAction.payload, externalAction.fieldHint);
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
    } else if (externalAction.kind === "filterValue" && externalAction.payload) {
      const val = externalAction.payload.trim();
      const hint = externalAction.fieldHint?.trim();
      if (!val) return;

      void (async () => {
        // Case A: Active open data table -> smart column match or multi-column OR filter
        if (activeDoc?.kind === "table" && activeDoc.object) {
          const targetObj = activeDoc.object;
          let colInfos = tableColumns;
          let colNames = tablePage?.columns || [];
          if (colNames.length === 0) {
            colInfos = await Backend.dbGetColumns(
              session.sessionId,
              targetObj.handle
            ).catch(() => []);
            colNames = colInfos.map((c) => c.name);
          }
          const smart = buildSmartEntityFilters(colNames, colInfos, val, hint);
          await applyImmediateTableFilter(
            targetObj,
            smart.filters,
            smart.matchAny
          );
          return;
        }

        // Case B: Not on an open table -> check loaded catalog tables against fieldHint
        const matched = findMatchingTableByFieldHint(objects, hint);
        if (matched) {
          const targetObj = matched.table;
          const docId = `obj-${session.database}-${targetObj.schema}-${targetObj.name}`;
          setDocs((prev) => {
            const exists = prev.find((d) => d.id === docId);
            if (exists) {
              return prev.map((d) =>
                d.id === docId ? { ...d, object: targetObj } : d
              );
            }
            return [
              ...prev,
              {
                id: docId,
                kind: "table",
                title: targetObj.name,
                object: targetObj,
              },
            ];
          });
          setActiveDocId(docId);
          setSorts([]);
          setInlineRowDraft(null);
          setLastInspectedObject(targetObj);
          onSelectObjectForInspector(session.sessionId, targetObj);

          const colInfos = await Backend.dbGetColumns(
            session.sessionId,
            targetObj.handle
          ).catch(() => []);
          const colNames = colInfos.map((c) => c.name);
          const smart = buildSmartEntityFilters(
            colNames,
            colInfos,
            val,
            hint,
            matched.matchedFromForeignKeyId
          );
          await applyImmediateTableFilter(
            targetObj,
            smart.filters,
            smart.matchAny
          );
          onStatusMessage(t("lens.matchedTableToast", targetObj.name, val));
          return;
        }

        // Fallback when no table is open and no table matched fieldHint: open a pre-filled safe SQL query tab!
        const queryId = `query-lens-${Date.now()}`;
        const queryNum = docs.filter((d) => d.kind === "query").length + 1;
        const safeLiteral = quoteLiteral(val);
        const sampleTables = objects
          .filter((o) => !o.objectType.toUpperCase().includes("VIEW"))
          .slice(0, 4);
        const suggestedCol = hint
          ? quoteIdent(hint.replace(/[^A-Za-z0-9_]/g, "_"), engine)
          : quoteIdent("id", engine);
        const lines: string[] = [t("lens.sqlTemplateHeader", val)];
        if (hint) {
          lines.push(t("lens.sqlTemplateFieldHint", hint));
        }
        lines.push(t("lens.sqlTemplatePickTable"));
        if (sampleTables.length > 0) {
          const firstRel = qualifiedRelation(
            session.database,
            sampleTables[0].schema,
            sampleTables[0].name,
            engine
          );
          lines.push(
            `SELECT * FROM ${firstRel} WHERE ${suggestedCol} = ${safeLiteral};`
          );
          for (const extraTbl of sampleTables.slice(1)) {
            const rel = qualifiedRelation(
              session.database,
              extraTbl.schema,
              extraTbl.name,
              engine
            );
            lines.push(
              `-- SELECT * FROM ${rel} WHERE ${suggestedCol} = ${safeLiteral};`
            );
          }
        } else {
          lines.push(
            `SELECT * FROM ${quoteIdent(
              "your_table",
              engine
            )} WHERE ${suggestedCol} = ${safeLiteral};`
          );
        }

        setDocs((prev) => [
          ...prev,
          { id: queryId, kind: "query", title: `SQL ${queryNum}` },
        ]);
        setSqlByDoc((prev) => ({
          ...prev,
          [queryId]: lines.join("\n"),
        }));
        setActiveDocId(queryId);
        onStatusMessage(t("lens.openedQueryTemplateToast"));
      })();
    }
  }, [externalAction?.nonce]);

  return {
    connectSession,
    reloadCatalog,
    openCreateTableSheet,
    openUsersDoc,
    openNewQueryDoc,
    openDesignTableDoc,
    openTableMaint,
  };
}
