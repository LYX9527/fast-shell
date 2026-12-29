import React, { useCallback, useEffect } from "react";
import { Backend } from "../../api";
import type { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  DbColumnInfo,
  DbFilterRule,
  DbObjectEntry,
  DbSessionSummary,
  DbSortRule,
  DbTablePage,
  DbUserAccount,
} from "../../types";
import { workbenchSplitContextStore } from "../workbench/envContextHelpers";
import { parseDatabaseError } from "./DatabaseErrorBanner";
import type { ForeignKeyJumpTarget } from "./DatabaseTableGridView";
import type {
  ActiveCellEditState,
  CellSelectionBox,
  DatabaseSubDoc,
  InlineRowDraftState,
  StagedGridBatchEditState,
} from "./dbUtils";

export function useDatabasePaneLifecycle(params: {
  tabId?: string;
  profile: ConnectionProfile;
  isProd: boolean;
  engine: string;
  session: DbSessionSummary | null;
  setSession: React.Dispatch<React.SetStateAction<DbSessionSummary | null>>;
  activeDoc: DatabaseSubDoc | undefined;
  clientReadOnly: boolean;
  setClientReadOnly: React.Dispatch<React.SetStateAction<boolean>>;
  setShowProdUnlockConfirm: React.Dispatch<React.SetStateAction<boolean>>;
  setFkByColumn: React.Dispatch<
    React.SetStateAction<Record<string, ForeignKeyJumpTarget>>
  >;
  setInTransaction: React.Dispatch<React.SetStateAction<boolean>>;
  setManualTxMode: React.Dispatch<React.SetStateAction<boolean>>;
  setDatabases: React.Dispatch<React.SetStateAction<string[]>>;
  setObjects: React.Dispatch<React.SetStateAction<DbObjectEntry[]>>;
  setTablePage: React.Dispatch<React.SetStateAction<DbTablePage | null>>;
  setTableColumns: React.Dispatch<React.SetStateAction<DbColumnInfo[]>>;
  setPageLoading: React.Dispatch<React.SetStateAction<boolean>>;
  pageOffset: number;
  setPageOffset: React.Dispatch<React.SetStateAction<number>>;
  pageSize: number;
  setShowFilterBar: React.Dispatch<React.SetStateAction<boolean>>;
  filters: DbFilterRule[];
  setFilters: React.Dispatch<React.SetStateAction<DbFilterRule[]>>;
  sorts: DbSortRule[];
  matchAny: boolean;
  setMatchAny: React.Dispatch<React.SetStateAction<boolean>>;
  setSelBox: React.Dispatch<React.SetStateAction<CellSelectionBox | null>>;
  setInlineEdit: React.Dispatch<
    React.SetStateAction<ActiveCellEditState | null>
  >;
  setStagedBatchEdit: React.Dispatch<
    React.SetStateAction<StagedGridBatchEditState | null>
  >;
  setInlineRowDraft: React.Dispatch<
    React.SetStateAction<InlineRowDraftState | null>
  >;
  setDeleteConfirmRows: React.Dispatch<React.SetStateAction<number[] | null>>;
  setActiveError: React.Dispatch<React.SetStateAction<string | null>>;
  setConnError: React.Dispatch<React.SetStateAction<string | null>>;
  setLastInspectedObject: React.Dispatch<
    React.SetStateAction<DbObjectEntry | null>
  >;
  skipNextAutoTableLoadRef: React.MutableRefObject<boolean>;
  selectedUserKey: string;
  setSelectedUserKey: React.Dispatch<React.SetStateAction<string>>;
  setUsers: React.Dispatch<React.SetStateAction<DbUserAccount[]>>;
  onSessionChanged: (
    session: DbSessionSummary | null,
    databases: string[],
    objects: DbObjectEntry[],
    activeDb?: string
  ) => void;
  onSelectObjectForInspector: (
    sessionId: number | null,
    obj: DbObjectEntry | null
  ) => void;
  onStatusMessage: (msg: string) => void;
  t: ReturnType<typeof useI18n>["t"];
}) {
  const {
    tabId,
    profile,
    isProd,
    engine,
    session,
    setSession,
    activeDoc,
    clientReadOnly,
    setClientReadOnly,
    setShowProdUnlockConfirm,
    setFkByColumn,
    setInTransaction,
    setManualTxMode,
    setDatabases,
    setObjects,
    setTablePage,
    setTableColumns,
    setPageLoading,
    pageOffset,
    setPageOffset,
    pageSize,
    setShowFilterBar,
    filters,
    setFilters,
    sorts,
    matchAny,
    setMatchAny,
    setSelBox,
    setInlineEdit,
    setStagedBatchEdit,
    setInlineRowDraft,
    setDeleteConfirmRows,
    setActiveError,
    setConnError,
    setLastInspectedObject,
    skipNextAutoTableLoadRef,
    selectedUserKey,
    setSelectedUserKey,
    setUsers,
    onSessionChanged,
    onSelectObjectForInspector,
    onStatusMessage,
    t,
  } = params;

  const refreshTransactionState = useCallback(
    async (sid?: number): Promise<boolean> => {
      const targetSid = sid ?? session?.sessionId;
      if (!targetSid || engine === "clickhouse") {
        setInTransaction(false);
        setManualTxMode(false);
        return false;
      }
      try {
        const active = await Backend.dbHasActiveTransaction({
          sessionId: targetSid,
          profileId: profile.id,
        });
        setInTransaction(active);
        if (active) setManualTxMode(true);
        return active;
      } catch {
        try {
          const st = await Backend.dbTxControl(targetSid, "status");
          setInTransaction(st.inTransaction);
          if (st.inTransaction) setManualTxMode(true);
          return st.inTransaction;
        } catch {
          return false;
        }
      }
    },
    [session?.sessionId, engine, profile.id, setInTransaction, setManualTxMode]
  );

  useEffect(() => {
    if (!session) {
      setInTransaction(false);
      setManualTxMode(false);
      return;
    }
    void refreshTransactionState(session.sessionId);
  }, [session?.sessionId, session?.database, refreshTransactionState]);

  const reportDbError = useCallback(
    (err: unknown) => {
      const { message, disconnected } = parseDatabaseError(err);
      if (disconnected) {
        if (session) {
          void Backend.dbDisconnect(session.sessionId).catch(() => {});
        }
        setSession(null);
        setInTransaction(false);
        setManualTxMode(false);
        setDatabases([]);
        setObjects([]);
        setTablePage(null);
        setTableColumns([]);
        setStagedBatchEdit(null);
        setInlineEdit(null);
        setInlineRowDraft(null);
        setDeleteConfirmRows(null);
        setActiveError(null);
        setConnError(message);
        onSessionChanged(null, [], [], undefined);
        onSelectObjectForInspector(null, null);
        onStatusMessage(message);
      } else {
        setActiveError(message);
        onStatusMessage(message);
      }
    },
    [
      session,
      setSession,
      setInTransaction,
      setManualTxMode,
      setDatabases,
      setObjects,
      setTablePage,
      setTableColumns,
      setStagedBatchEdit,
      setInlineEdit,
      setInlineRowDraft,
      setDeleteConfirmRows,
      setActiveError,
      setConnError,
      onSessionChanged,
      onSelectObjectForInspector,
      onStatusMessage,
    ]
  );

  const applyImmediateTableFilter = useCallback(
    async (
      targetObject: DbObjectEntry,
      nextFilters: DbFilterRule[],
      nextMatchAny: boolean
    ) => {
      if (!session) return;
      setShowFilterBar(true);
      setMatchAny(nextMatchAny);
      setFilters(nextFilters);
      setPageOffset(0);
      setPageLoading(true);
      try {
        const [page, cols] = await Promise.all([
          Backend.dbFetchTableData({
            sessionId: session.sessionId,
            handle: targetObject.handle,
            offset: 0,
            limit: pageSize,
            matchAny: nextMatchAny,
            filters: nextFilters,
            sorts: [],
          }),
          Backend.dbGetColumns(session.sessionId, targetObject.handle).catch(
            () => []
          ),
        ]);
        setTablePage(page);
        setTableColumns(cols);
        setSelBox(null);
        setInlineEdit(null);
        setStagedBatchEdit(null);
        setInlineRowDraft(null);
        setActiveError(null);
        setLastInspectedObject(targetObject);
        onSelectObjectForInspector(session.sessionId, targetObject);
      } catch (err) {
        reportDbError(err);
      } finally {
        setPageLoading(false);
      }
    },
    [
      session,
      pageSize,
      setShowFilterBar,
      setMatchAny,
      setFilters,
      setPageOffset,
      setPageLoading,
      setTablePage,
      setTableColumns,
      setSelBox,
      setInlineEdit,
      setStagedBatchEdit,
      setInlineRowDraft,
      setActiveError,
      setLastInspectedObject,
      onSelectObjectForInspector,
      reportDbError,
    ]
  );

  const handleCancelQuery = useCallback(async () => {
    if (!session) return;
    try {
      await Backend.dbCancelQuery(session.sessionId);
      onStatusMessage(t("db.queryCancelled"));
    } catch (err) {
      reportDbError(err);
    }
  }, [session, onStatusMessage, reportDbError, t]);

  useEffect(() => {
    if (!session) return;
    if (isProd) {
      setClientReadOnly(true);
    } else if (session.engine === "sqlite") {
      setClientReadOnly(Boolean(session.readOnly));
    }
  }, [session?.sessionId, isProd]);

  const applyClientReadOnlyToggle = useCallback(
    async (nextReadOnly: boolean) => {
      setClientReadOnly(nextReadOnly);
      if (nextReadOnly) {
        setInlineEdit(null);
        setStagedBatchEdit(null);
        setInlineRowDraft(null);
      }
      if (session && session.engine === "sqlite") {
        try {
          const updated = await Backend.dbToggleSqliteWritable(
            session.sessionId,
            !nextReadOnly
          );
          setSession(updated);
        } catch (err) {
          reportDbError(err);
        }
      }
    },
    [
      session,
      setClientReadOnly,
      setInlineEdit,
      setStagedBatchEdit,
      setInlineRowDraft,
      setSession,
      reportDbError,
    ]
  );

  const handleToggleClientReadOnly = useCallback(() => {
    if (clientReadOnly && isProd) {
      setShowProdUnlockConfirm(true);
      return;
    }
    void applyClientReadOnlyToggle(!clientReadOnly);
  }, [
    clientReadOnly,
    isProd,
    setShowProdUnlockConfirm,
    applyClientReadOnlyToggle,
  ]);

  useEffect(() => {
    if (
      !session ||
      !activeDoc ||
      activeDoc.kind !== "table" ||
      !activeDoc.object
    ) {
      setFkByColumn({});
      return;
    }
    const targetObj = activeDoc.object;
    let cancelled = false;
    void Backend.dbGetTableStructure({
      sessionId: session.sessionId,
      handle: targetObj.handle,
      schema: targetObj.schema || "",
      table: targetObj.name,
    })
      .then((st) => {
        if (cancelled) return;
        const nextMap: Record<string, ForeignKeyJumpTarget> = {};
        for (const fk of st.foreignKeys || []) {
          const cols = fk.columns || [];
          const refCols = fk.refColumns || fk.referencedColumns || [];
          const refTable = fk.refTable || fk.referencedTable || "";
          const refSchema =
            fk.refSchema || fk.referencedSchema || targetObj.schema || "";
          if (cols.length > 0 && refTable && refCols.length > 0) {
            cols.forEach((colName, idx) => {
              const targetSpec: ForeignKeyJumpTarget = {
                refSchema,
                refTable,
                refColumn: refCols[idx] || refCols[0],
                columns: cols,
                refColumns: refCols,
              };
              nextMap[colName] = targetSpec;
              nextMap[colName.toLowerCase()] = targetSpec;
            });
          }
        }
        setFkByColumn(nextMap);
        workbenchSplitContextStore.recordDbSchema({
          tabId: tabId || profile.id,
          engine,
          database: session.database,
          tableName: targetObj.name,
          columnsSummary: (st.columns || [])
            .map((c) => `${c.name} ${c.dataType}`)
            .join(", "),
          ddlExcerpt: st.ddl || "",
          updatedAt: Date.now(),
        });
      })
      .catch(() => {
        if (!cancelled) setFkByColumn({});
      });
    return () => {
      cancelled = true;
    };
  }, [
    session?.sessionId,
    session?.database,
    activeDoc?.id,
    activeDoc?.kind,
    activeDoc?.object?.handle,
    activeDoc?.object?.name,
    engine,
    profile.id,
    tabId,
  ]);

  const loadActiveTablePage = async () => {
    if (
      !session ||
      !activeDoc ||
      activeDoc.kind !== "table" ||
      !activeDoc.object
    )
      return;
    setPageLoading(true);
    try {
      const [page, cols] = await Promise.all([
        Backend.dbFetchTableData({
          sessionId: session.sessionId,
          handle: activeDoc.object.handle,
          offset: pageOffset,
          limit: pageSize,
          matchAny,
          filters,
          sorts,
        }),
        Backend.dbGetColumns(session.sessionId, activeDoc.object.handle).catch(
          () => []
        ),
      ]);
      setTablePage(page);
      setTableColumns(cols);
      setSelBox(null);
      setInlineEdit(null);
      setStagedBatchEdit(null);
      setInlineRowDraft(null);
      setActiveError(null);
      setLastInspectedObject(activeDoc.object);
      onSelectObjectForInspector(session.sessionId, activeDoc.object);
    } catch (err) {
      reportDbError(err);
    } finally {
      setPageLoading(false);
    }
  };

  useEffect(() => {
    setActiveError(null);
    if (activeDoc?.kind === "table") {
      if (skipNextAutoTableLoadRef.current) {
        skipNextAutoTableLoadRef.current = false;
        return;
      }
      void loadActiveTablePage();
    } else if (activeDoc?.kind === "users" && session) {
      void Backend.dbListUsers(session.sessionId)
        .then((list) => {
          setUsers(list);
          if (list.length > 0 && !selectedUserKey) {
            setSelectedUserKey(`${list[0].username}@${list[0].host}`);
          }
        })
        .catch((e) => reportDbError(e));
    } else {
      onSelectObjectForInspector(session?.sessionId ?? null, null);
    }
  }, [
    session?.sessionId,
    session?.database,
    activeDoc?.id,
    activeDoc?.object?.handle,
    pageOffset,
    pageSize,
  ]);

  return {
    refreshTransactionState,
    reportDbError,
    applyImmediateTableFilter,
    handleCancelQuery,
    applyClientReadOnlyToggle,
    handleToggleClientReadOnly,
    loadActiveTablePage,
  };
}
