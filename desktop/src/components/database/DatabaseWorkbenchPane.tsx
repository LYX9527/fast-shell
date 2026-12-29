import React, { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  CreateTableDraft,
  DbColumnInfo,
  DbFilterRule,
  DbObjectEntry,
  DbQueryResult,
  DbSessionSummary,
  DbSortRule,
  DbTablePage,
  DbUserAccount,
} from "../../types";
import type { DropdownChoice } from "../WorkbenchChrome";
import {
  resolveProfileEnvTier,
  workbenchSplitContextStore,
} from "../workbench/envContextHelpers";
import {
  DatabaseErrorBanner,
  parseDatabaseError,
} from "./DatabaseErrorBanner";
import type { DbExportWizardTarget } from "./DatabaseExportImportModal";
import {
  DatabaseDisconnectedView,
  DatabaseHeaderAndTabs,
} from "./DatabaseHeaderAndTabs";
import { DatabaseSqlQueryView } from "./DatabaseSqlQueryView";
import {
  DatabaseTableGridView,
  type ForeignKeyJumpTarget,
} from "./DatabaseTableGridView";
import { DatabaseUsersView } from "./DatabaseUsersView";
import {
  DatabaseValueInspectorDrawer,
  type InspectedCellTarget,
} from "./DatabaseValueInspectorDrawer";
import { DatabaseWorkbenchModals } from "./DatabaseWorkbenchModals";
import { TableStructureDesignerView } from "./TableStructureDesignerView";
import {
  type ActiveCellEditState,
  buildInitialTableDraft,
  type CellSelectionBox,
  type DatabasePaneProps,
  type DatabaseSubDoc,
  type DbAdminModalState,
  type DbUserModalState,
  type InlineRowDraftState,
  type StagedGridBatchEditState,
  type TableMaintModalState,
} from "./dbUtils";
import { useDatabaseGridMutations } from "./useDatabaseGridMutations";
import { useDatabaseSessionAndActions } from "./useDatabaseSessionAndActions";

export const DatabasePane: React.FC<DatabasePaneProps> = ({
  tabId,
  profile,
  allProfiles = [],
  envTier,
  plugins,
  onOpenNetDiag,
  externalSwitchDatabase,
  externalOpenObject,
  externalAction,
  onPluginsChanged,
  onSessionChanged,
  onSelectObjectForInspector,
  onOpenPluginCenter,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const resolvedEnvTier = envTier || resolveProfileEnvTier(profile);
  const isProd = resolvedEnvTier === "prod";

  const [session, setSession] = useState<DbSessionSummary | null>(null);
  const [clientReadOnly, setClientReadOnly] = useState<boolean>(
    () =>
      isProd ||
      (profile.engine.toLowerCase() === "sqlite" &&
        profile.options?.readWrite !== "true")
  );
  const [showProdUnlockConfirm, setShowProdUnlockConfirm] = useState(false);

  // Value Inspector Drawer & Modals (Export, Import, Saved Queries, History, Sessions)
  const [showValueInspector, setShowValueInspector] = useState(false);
  const [inspectedCell, setInspectedCell] =
    useState<InspectedCellTarget | null>(null);
  const [exportTarget, setExportTarget] =
    useState<DbExportWizardTarget | null>(null);
  const [showImportModal, setShowImportModal] = useState(false);
  const [showSavedQueriesModal, setShowSavedQueriesModal] = useState(false);
  const [showQueryHistoryModal, setShowQueryHistoryModal] = useState(false);
  const [showProcessMonitorModal, setShowProcessMonitorModal] = useState(false);
  const [showDumpModal, setShowDumpModal] = useState(false);
  const [showSchemaDiffModal, setShowSchemaDiffModal] = useState(false);
  const [showTopRunSqlFileModal, setShowTopRunSqlFileModal] = useState(false);
  const skipNextAutoTableLoadRef = useRef(false);
  const [fkByColumn, setFkByColumn] = useState<
    Record<string, ForeignKeyJumpTarget>
  >({});
  const [connecting, setConnecting] = useState(false);
  const [installingPlugin, setInstallingPlugin] = useState(false);
  const [enteredPassword, setEnteredPassword] = useState("");
  const [hasSavedPassword, setHasSavedPassword] = useState(false);
  const [connError, setConnError] = useState<string | null>(null);
  const [activeError, setActiveError] = useState<string | null>(null);
  const [databases, setDatabases] = useState<string[]>([]);
  const [objects, setObjects] = useState<DbObjectEntry[]>([]);
  const [lastInspectedObject, setLastInspectedObject] =
    useState<DbObjectEntry | null>(null);

  // Sub-document tabs
  const [docs, setDocs] = useState<DatabaseSubDoc[]>([]);
  const [activeDocId, setActiveDocId] = useState<string>("");

  // Table Grid state per active table doc
  const [tablePage, setTablePage] = useState<DbTablePage | null>(null);
  const [tableColumns, setTableColumns] = useState<DbColumnInfo[]>([]);
  const [pageLoading, setPageLoading] = useState(false);
  const [mutationBusy, setMutationBusy] = useState(false);
  const [pageOffset, setPageOffset] = useState(0);
  const [pageSize, setPageSize] = useState(100);
  const [showFilterBar, setShowFilterBar] = useState(false);
  const [filters, setFilters] = useState<DbFilterRule[]>([]);
  const [sorts, setSorts] = useState<DbSortRule[]>([]);
  const [matchAny, setMatchAny] = useState(false);

  // Rectangular cell range selection, Navicat inline multi-cell staging & single-cell editor
  const [selBox, setSelBox] = useState<CellSelectionBox | null>(null);
  const [isDraggingSel, setIsDraggingSel] = useState(false);
  const [inlineEdit, setInlineEdit] = useState<ActiveCellEditState | null>(
    null
  );
  const [stagedBatchEdit, setStagedBatchEdit] =
    useState<StagedGridBatchEditState | null>(null);
  const [gridCtxMenu, setGridCtxMenu] = useState<{
    x: number;
    y: number;
    r?: number;
    c?: number;
  } | null>(null);

  // Navicat Inline New Row (`+`) & Direct Delete Confirmation
  const [inlineRowDraft, setInlineRowDraft] =
    useState<InlineRowDraftState | null>(null);
  const [activeInsertCol, setActiveInsertCol] = useState(0);
  const [deleteConfirmRows, setDeleteConfirmRows] = useState<number[] | null>(
    null
  );

  // Visual Create Table Designer (`CreateTableDesignerModal`)
  const [showCreateTableModal, setShowCreateTableModal] = useState(false);
  const [tableDraft, setTableDraft] = useState<CreateTableDraft>(() =>
    buildInitialTableDraft(profile.engine)
  );
  const [createTableError, setCreateTableError] = useState<string | null>(null);

  // Database Catalog Create / Edit / Drop (`CatalogAdminModal`)
  const [dbAdminModal, setDbAdminModal] = useState<DbAdminModalState | null>(
    null
  );

  // Column Alter & Table Maintenance (`TableMaintenanceModal`)
  const [tableMaintModal, setTableMaintModal] =
    useState<TableMaintModalState | null>(null);

  // SQL Query Editor state
  const [sqlByDoc, setSqlByDoc] = useState<Record<string, string>>({
    "query-1": "SELECT 1;",
  });
  const [queryResultByDoc, setQueryResultByDoc] = useState<
    Record<string, DbQueryResult>
  >({});
  const [queryRunning, setQueryRunning] = useState(false);
  const [inTransaction, setInTransaction] = useState(false);
  const [manualTxMode, setManualTxMode] = useState(false);

  // User & Privilege Management
  const [users, setUsers] = useState<DbUserAccount[]>([]);
  const [selectedUserKey, setSelectedUserKey] = useState<string>("");
  const [userSearch, setUserSearch] = useState("");
  const [userModal, setUserModal] = useState<DbUserModalState | null>(null);

  const engine = (session?.engine || profile.engine || "mysql").toLowerCase();
  const needsSqlPlugin = !["sqlite", "clickhouse"].includes(engine);
  const sqlPluginReady =
    !needsSqlPlugin || Boolean(plugins.find((p) => p.id === "sql")?.installed);

  const activeDoc = useMemo(
    () => docs.find((d) => d.id === activeDocId) ?? docs[0],
    [docs, activeDocId]
  );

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
    [session?.sessionId, engine, profile.id]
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
    [session, onSessionChanged, onSelectObjectForInspector, onStatusMessage]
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
    [session, pageSize, onSelectObjectForInspector, reportDbError]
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

  const {
    connectSession,
    reloadCatalog,
    openCreateTableSheet,
    openUsersDoc,
    openNewQueryDoc,
    openDesignTableDoc,
    openTableMaint,
  } = useDatabaseSessionAndActions({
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
    onTransactionReset: () => {
      setInTransaction(false);
      setManualTxMode(false);
    },
    onDbError: reportDbError,
    onStatusMessage,
  });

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
    [session, reportDbError]
  );

  const handleToggleClientReadOnly = useCallback(() => {
    if (clientReadOnly && isProd) {
      setShowProdUnlockConfirm(true);
      return;
    }
    void applyClientReadOnlyToggle(!clientReadOnly);
  }, [clientReadOnly, isProd, applyClientReadOnlyToggle]);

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

  const {
    extractRowPkTuple,
    handleJumpForeignKey,
    normalizedBox,
    selectedCellCoords,
    selectedRowIndices,
    hasPendingInlineChanges,
    stagedInsertRows,
    activeInsertRowId,
    setActiveInsertRowId,
    removeInsertRowDraft,
    stagedDeletedRows,
    toggleMarkDeleteRows,
    stageSingleCellEdit,
    foldActiveInlineEdit,
    stageSelectionEdit,
    commitInlineChanges,
    discardInlineChanges,
    executeConfirmedDelete,
    copySingleCell,
    copySelectionToClipboard,
    copySelectionAsJson,
    copySelectionAsSqlInsert,
    copySelectionAsSqlUpdate,
    handleSmartPaste,
    startInsertRowDraft,
    updateInsertField,
  } = useDatabaseGridMutations({
    profileId: profile.id,
    engine,
    session,
    activeDoc,
    objects,
    tablePage,
    tableColumns,
    clientReadOnly,
    mutationBusy,
    setMutationBusy,
    selBox,
    setSelBox,
    inlineEdit,
    setInlineEdit,
    stagedBatchEdit,
    setStagedBatchEdit,
    inlineRowDraft,
    setInlineRowDraft,
    setActiveInsertCol,
    setDeleteConfirmRows,
    setActiveError,
    setDocs,
    setActiveDocId,
    setSorts,
    skipNextAutoTableLoadRef,
    applyImmediateTableFilter,
    loadActiveTablePage,
    reportDbError,
    onStatusMessage,
    t,
  });

  if (!sqlPluginReady || !session) {
    return (
      <DatabaseDisconnectedView
        profile={profile}
        sqlPluginReady={sqlPluginReady}
        connecting={connecting}
        installingPlugin={installingPlugin}
        setInstallingPlugin={setInstallingPlugin}
        connError={connError}
        setConnError={setConnError}
        hasSavedPassword={hasSavedPassword}
        enteredPassword={enteredPassword}
        setEnteredPassword={setEnteredPassword}
        connectSession={connectSession}
        onPluginsChanged={onPluginsChanged}
        onOpenPluginCenter={onOpenPluginCenter}
      />
    );
  }

  const dbChoices: DropdownChoice<string>[] = Array.from(
    new Set([session.database, ...databases].filter(Boolean))
  ).map((db) => ({ value: db, label: db }));

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        flex: 1,
        minHeight: 0,
      }}
      onMouseUp={() => setIsDraggingSel(false)}
      onClick={() => setGridCtxMenu(null)}
    >
      <DatabaseHeaderAndTabs
        profile={profile}
        session={session}
        engine={engine}
        dbChoices={dbChoices}
        docs={docs}
        activeDoc={activeDoc}
        activeDocId={activeDocId}
        setDocs={setDocs}
        setActiveDocId={setActiveDocId}
        setSession={setSession}
        setObjects={setObjects}
        setDbAdminModal={setDbAdminModal}
        reloadCatalog={reloadCatalog}
        loadActiveTablePage={loadActiveTablePage}
        sqlBusy={queryRunning || pageLoading}
        clientReadOnly={clientReadOnly}
        onToggleClientReadOnly={handleToggleClientReadOnly}
        inTransaction={inTransaction}
        setInTransaction={setInTransaction}
        manualTxMode={manualTxMode}
        setManualTxMode={setManualTxMode}
        onOpenSavedQueries={() => setShowSavedQueriesModal(true)}
        onOpenQueryHistory={() => setShowQueryHistoryModal(true)}
        onOpenProcessMonitor={() => setShowProcessMonitorModal(true)}
        onOpenRunSqlFile={() => setShowTopRunSqlFileModal(true)}
        onOpenImportWizard={() => setShowImportModal(true)}
        onOpenDumpDatabase={() => setShowDumpModal(true)}
        onOpenSchemaDiff={() => setShowSchemaDiffModal(true)}
        onOpenNetDiag={onOpenNetDiag}
        onCancelQuery={handleCancelQuery}
        openNewQueryDoc={() => openNewQueryDoc()}
        openCreateTableSheet={openCreateTableSheet}
        openUsersDoc={openUsersDoc}
        onSessionChanged={onSessionChanged}
        onOpenPluginCenter={onOpenPluginCenter}
        onDbError={reportDbError}
        onStatusMessage={onStatusMessage}
      />

      <DatabaseErrorBanner
        message={activeError}
        host={engine !== "sqlite" ? profile.host : undefined}
        port={engine !== "sqlite" ? profile.port : undefined}
        onDismiss={() => setActiveError(null)}
        onStatusMessage={onStatusMessage}
      />

      <div style={{ display: "flex", flex: 1, minHeight: 0, minWidth: 0 }}>
        <div
          style={{
            display: "flex",
            flexDirection: "column",
            flex: 1,
            minWidth: 0,
            minHeight: 0,
          }}
        >
          {activeDoc?.kind === "table" && activeDoc.object && (
            <DatabaseTableGridView
              session={session}
              activeObject={activeDoc.object}
              tablePage={tablePage}
              tableColumns={tableColumns}
              pageLoading={pageLoading}
              mutationBusy={mutationBusy}
              readOnlyLocked={clientReadOnly}
              fkByColumn={fkByColumn}
              onJumpForeignKey={(fk, rIdx) =>
                void handleJumpForeignKey(fk, rIdx)
              }
              showValueInspector={showValueInspector}
              onToggleValueInspector={() =>
                setShowValueInspector((prev) => !prev)
              }
              onInspectCell={(r, c) => {
                if (!tablePage) return;
                const cell = tablePage.rows[r]?.[c];
                if (!cell) return;
                const colName = tablePage.columns[c] ?? "";
                const meta = tableColumns.find((col) => col.name === colName);
                const { pkColumns, pkValues } = extractRowPkTuple(r);
                setInspectedCell({
                  source: "table",
                  rowIndex: r,
                  rowDisplayNum: pageOffset + r + 1,
                  colIndex: c,
                  colName,
                  dataType: meta?.dataType,
                  cell,
                  editable:
                    tablePage.snapshotId !== 0 &&
                    Boolean(tablePage.editableCells[r]?.[c]),
                  profileId: profile.id,
                  sessionId: session.sessionId,
                  database: session.database || "",
                  schema: activeDoc.object?.schema || "",
                  tableName: activeDoc.object?.name || "",
                  pkColumns,
                  pkValues,
                });
              }}
              onOpenDesignTable={() =>
                openDesignTableDoc(
                  activeDoc.object
                    ? activeDoc.object.schema
                      ? `${activeDoc.object.schema}.${activeDoc.object.name}`
                      : activeDoc.object.name
                    : undefined
                )
              }
              onOpenExportTable={() => {
                if (!activeDoc.object) return;
                setExportTarget({
                  kind: "table",
                  schema: activeDoc.object.schema || "",
                  tableName: activeDoc.object.name,
                });
              }}
              onOpenImportTable={() => setShowImportModal(true)}
              pageOffset={pageOffset}
              pageSize={pageSize}
              setPageOffset={setPageOffset}
              setPageSize={setPageSize}
              showFilterBar={showFilterBar}
              setShowFilterBar={setShowFilterBar}
              filters={filters}
              setFilters={setFilters}
              sorts={sorts}
              setSorts={setSorts}
              matchAny={matchAny}
              setMatchAny={setMatchAny}
              selBox={selBox}
              setSelBox={setSelBox}
              normalizedBox={normalizedBox}
              isDraggingSel={isDraggingSel}
              setIsDraggingSel={setIsDraggingSel}
              inlineEdit={inlineEdit}
              setInlineEdit={setInlineEdit}
              stagedBatchEdit={stagedBatchEdit}
              onStageSingleCellEdit={stageSingleCellEdit}
              onFoldActiveInlineEdit={foldActiveInlineEdit}
              onStageSelectionEdit={stageSelectionEdit}
              hasPendingInlineChanges={hasPendingInlineChanges}
              onCommitInlineChanges={commitInlineChanges}
              onDiscardInlineChanges={discardInlineChanges}
              setGridCtxMenu={setGridCtxMenu}
              inlineRowDraft={inlineRowDraft}
              stagedInsertRows={stagedInsertRows}
              activeInsertRowId={activeInsertRowId}
              setActiveInsertRowId={setActiveInsertRowId}
              onRemoveInsertRowDraft={removeInsertRowDraft}
              stagedDeletedRows={stagedDeletedRows}
              activeInsertCol={activeInsertCol}
              setActiveInsertCol={setActiveInsertCol}
              onUpdateInsertField={updateInsertField}
              selectedCellCoords={selectedCellCoords}
              selectedRowIndices={selectedRowIndices}
              copySelectionToClipboard={copySelectionToClipboard}
              handleSmartPaste={handleSmartPaste}
              onStartInsertRowDraft={startInsertRowDraft}
              onRequestDeleteRows={() => {
                if (clientReadOnly) {
                  setActiveError(t("db.readOnlyInterceptMsg"));
                  return;
                }
                if (activeInsertRowId) {
                  removeInsertRowDraft(activeInsertRowId);
                } else if (selectedRowIndices.length > 0) {
                  toggleMarkDeleteRows(selectedRowIndices);
                }
              }}
              openTableMaint={openTableMaint}
              loadActiveTablePage={loadActiveTablePage}
              onDbError={reportDbError}
              onStatusMessage={onStatusMessage}
            />
          )}

          {activeDoc?.kind === "query" && (
            <DatabaseSqlQueryView
              tabId={tabId}
              profileId={profile.id}
              profileName={profile.name}
              isProd={isProd}
              readOnlyLocked={clientReadOnly}
              session={session}
              activeDoc={activeDoc}
              objects={objects}
              sqlByDoc={sqlByDoc}
              setSqlByDoc={setSqlByDoc}
              queryResultByDoc={queryResultByDoc}
              setQueryResultByDoc={setQueryResultByDoc}
              queryRunning={queryRunning}
              setQueryRunning={setQueryRunning}
              inTransaction={inTransaction}
              setInTransaction={setInTransaction}
              manualTxMode={manualTxMode}
              setManualTxMode={setManualTxMode}
              onRefreshTransactionState={refreshTransactionState}
              showValueInspector={showValueInspector}
              onToggleValueInspector={() =>
                setShowValueInspector((prev) => !prev)
              }
              onInspectCell={(target) => setInspectedCell(target)}
              onRequestExportSql={(target) => setExportTarget(target)}
              onRenameQueryDoc={(docId, nextTitle, savedId) => {
                setDocs((prev) =>
                  prev.map((d) =>
                    d.id === docId
                      ? { ...d, title: nextTitle, savedQueryId: savedId }
                      : d
                  )
                );
              }}
              onReloadCatalog={() => reloadCatalog(session.sessionId)}
              onDbError={reportDbError}
              onStatusMessage={onStatusMessage}
            />
          )}

          {activeDoc?.kind === "design" && (activeDoc.object || activeDoc.isNewTable) && (
            <TableStructureDesignerView
              session={session}
              engine={engine}
              targetObject={activeDoc.object}
              isNewTable={Boolean(activeDoc.isNewTable)}
              initialAppendColumn={Boolean(activeDoc.initialAppendColumn)}
              allObjects={objects}
              readOnlyLocked={clientReadOnly}
              openTableMaint={openTableMaint}
              onCreatedTable={async (createdName) => {
                await reloadCatalog(session.sessionId);
                const freshList = await Backend.dbListObjects(
                  session.sessionId
                ).catch(() => objects);
                setObjects(freshList);
                const createdObj = freshList.find(
                  (o) => o.name.toLowerCase() === createdName.toLowerCase()
                );
                if (createdObj) {
                  const newDocId = `obj-${session.database}-${createdObj.schema}-${createdObj.name}`;
                  setDocs((prev) => [
                    ...prev.filter((d) => d.id !== activeDoc.id),
                    {
                      id: newDocId,
                      kind: "table",
                      title: createdObj.name,
                      object: createdObj,
                    },
                  ]);
                  setActiveDocId(newDocId);
                } else {
                  setDocs((prev) => prev.filter((d) => d.id !== activeDoc.id));
                }
              }}
              onDbError={reportDbError}
              onStatusMessage={onStatusMessage}
            />
          )}

          {activeDoc?.kind === "users" && (
            <DatabaseUsersView
              session={session}
              engine={engine}
              users={users}
              setUsers={setUsers}
              selectedUserKey={selectedUserKey}
              setSelectedUserKey={setSelectedUserKey}
              userSearch={userSearch}
              setUserSearch={setUserSearch}
              setUserModal={setUserModal}
            />
          )}
        </div>

        {(activeDoc?.kind === "table" || activeDoc?.kind === "query") && (
          <DatabaseValueInspectorDrawer
            open={showValueInspector}
            target={inspectedCell}
            readOnlyLocked={clientReadOnly}
            saving={mutationBusy}
            onClose={() => setShowValueInspector(false)}
            onSaveCell={async (rowIndex, colIndex, value, isNull) => {
              if (!session || !tablePage || clientReadOnly) return;
              setMutationBusy(true);
              try {
                await Backend.dbMutateCell({
                  sessionId: session.sessionId,
                  snapshotId: tablePage.snapshotId,
                  rowIndex,
                  colIndex,
                  isNull,
                  value: isNull ? "" : value,
                  apply: true,
                });
                onStatusMessage(t("db.savedCellsCount", 1));
                await loadActiveTablePage();
              } catch (err) {
                reportDbError(err);
              } finally {
                setMutationBusy(false);
              }
            }}
            onStatusMessage={onStatusMessage}
          />
        )}
      </div>

      <DatabaseWorkbenchModals
        tabId={tabId}
        profile={profile}
        allProfiles={allProfiles}
        isProd={isProd}
        clientReadOnly={clientReadOnly}
        session={session}
        engine={engine}
        dbChoices={dbChoices}
        objects={objects}
        activeDoc={activeDoc}
        setDocs={setDocs}
        setSqlByDoc={setSqlByDoc}
        tablePage={tablePage}
        gridCtxMenu={gridCtxMenu}
        setGridCtxMenu={setGridCtxMenu}
        hasPendingInlineChanges={hasPendingInlineChanges}
        selectedCellCoords={selectedCellCoords}
        selectedRowIndices={selectedRowIndices}
        setStagedBatchEdit={setStagedBatchEdit}
        setInlineEdit={setInlineEdit}
        stageSelectionEdit={stageSelectionEdit}
        commitInlineChanges={commitInlineChanges}
        discardInlineChanges={discardInlineChanges}
        copySingleCell={copySingleCell}
        copySelectionToClipboard={copySelectionToClipboard}
        copySelectionAsJson={copySelectionAsJson}
        copySelectionAsSqlInsert={copySelectionAsSqlInsert}
        copySelectionAsSqlUpdate={copySelectionAsSqlUpdate}
        handleSmartPaste={handleSmartPaste}
        startInsertRowDraft={startInsertRowDraft}
        toggleMarkDeleteRows={toggleMarkDeleteRows}
        deleteConfirmRows={deleteConfirmRows}
        setDeleteConfirmRows={setDeleteConfirmRows}
        executeConfirmedDelete={executeConfirmedDelete}
        showCreateTableModal={showCreateTableModal}
        setShowCreateTableModal={setShowCreateTableModal}
        tableDraft={tableDraft}
        setTableDraft={setTableDraft}
        createTableError={createTableError}
        setCreateTableError={setCreateTableError}
        dbAdminModal={dbAdminModal}
        setDbAdminModal={setDbAdminModal}
        tableMaintModal={tableMaintModal}
        setTableMaintModal={setTableMaintModal}
        userModal={userModal}
        setUserModal={setUserModal}
        setUsers={setUsers}
        exportTarget={exportTarget}
        setExportTarget={setExportTarget}
        showImportModal={showImportModal}
        setShowImportModal={setShowImportModal}
        showSavedQueriesModal={showSavedQueriesModal}
        setShowSavedQueriesModal={setShowSavedQueriesModal}
        showQueryHistoryModal={showQueryHistoryModal}
        setShowQueryHistoryModal={setShowQueryHistoryModal}
        showProcessMonitorModal={showProcessMonitorModal}
        setShowProcessMonitorModal={setShowProcessMonitorModal}
        showDumpModal={showDumpModal}
        setShowDumpModal={setShowDumpModal}
        showSchemaDiffModal={showSchemaDiffModal}
        setShowSchemaDiffModal={setShowSchemaDiffModal}
        showTopRunSqlFileModal={showTopRunSqlFileModal}
        setShowTopRunSqlFileModal={setShowTopRunSqlFileModal}
        showProdUnlockConfirm={showProdUnlockConfirm}
        setShowProdUnlockConfirm={setShowProdUnlockConfirm}
        applyClientReadOnlyToggle={applyClientReadOnlyToggle}
        openNewQueryDoc={openNewQueryDoc}
        reloadCatalog={reloadCatalog}
        loadActiveTablePage={loadActiveTablePage}
        onSelectObjectForInspector={onSelectObjectForInspector}
        onStatusMessage={onStatusMessage}
      />
    </div>
  );
};
