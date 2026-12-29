import React, { useMemo, useRef, useState } from "react";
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
import { resolveProfileEnvTier } from "../workbench/envContextHelpers";
import { DatabaseActiveDocStage } from "./DatabaseActiveDocStage";
import { DatabaseErrorBanner } from "./DatabaseErrorBanner";
import type { DbExportWizardTarget } from "./DatabaseExportImportModal";
import {
  DatabaseDisconnectedView,
  DatabaseHeaderAndTabs,
} from "./DatabaseHeaderAndTabs";
import type { ForeignKeyJumpTarget } from "./DatabaseTableGridView";
import type { InspectedCellTarget } from "./DatabaseValueInspectorDrawer";
import { DatabaseWorkbenchModals } from "./DatabaseWorkbenchModals";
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
import { useDatabasePaneLifecycle } from "./useDatabasePaneLifecycle";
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

  const {
    refreshTransactionState,
    reportDbError,
    applyImmediateTableFilter,
    handleCancelQuery,
    applyClientReadOnlyToggle,
    handleToggleClientReadOnly,
    loadActiveTablePage,
  } = useDatabasePaneLifecycle({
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
  });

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

      <DatabaseActiveDocStage
        tabId={tabId}
        profile={profile}
        isProd={isProd}
        session={session}
        engine={engine}
        activeDoc={activeDoc}
        setDocs={setDocs}
        setActiveDocId={setActiveDocId}
        objects={objects}
        setObjects={setObjects}
        tablePage={tablePage}
        tableColumns={tableColumns}
        pageLoading={pageLoading}
        mutationBusy={mutationBusy}
        setMutationBusy={setMutationBusy}
        clientReadOnly={clientReadOnly}
        fkByColumn={fkByColumn}
        handleJumpForeignKey={handleJumpForeignKey}
        extractRowPkTuple={extractRowPkTuple}
        showValueInspector={showValueInspector}
        setShowValueInspector={setShowValueInspector}
        inspectedCell={inspectedCell}
        setInspectedCell={setInspectedCell}
        openDesignTableDoc={openDesignTableDoc}
        setExportTarget={setExportTarget}
        setShowImportModal={setShowImportModal}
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
        stageSingleCellEdit={stageSingleCellEdit}
        foldActiveInlineEdit={foldActiveInlineEdit}
        stageSelectionEdit={stageSelectionEdit}
        hasPendingInlineChanges={hasPendingInlineChanges}
        commitInlineChanges={commitInlineChanges}
        discardInlineChanges={discardInlineChanges}
        setGridCtxMenu={setGridCtxMenu}
        inlineRowDraft={inlineRowDraft}
        stagedInsertRows={stagedInsertRows}
        activeInsertRowId={activeInsertRowId}
        setActiveInsertRowId={setActiveInsertRowId}
        removeInsertRowDraft={removeInsertRowDraft}
        stagedDeletedRows={stagedDeletedRows}
        activeInsertCol={activeInsertCol}
        setActiveInsertCol={setActiveInsertCol}
        updateInsertField={updateInsertField}
        selectedCellCoords={selectedCellCoords}
        selectedRowIndices={selectedRowIndices}
        copySelectionToClipboard={copySelectionToClipboard}
        handleSmartPaste={handleSmartPaste}
        startInsertRowDraft={startInsertRowDraft}
        toggleMarkDeleteRows={toggleMarkDeleteRows}
        setActiveError={setActiveError}
        openTableMaint={openTableMaint}
        loadActiveTablePage={loadActiveTablePage}
        reloadCatalog={reloadCatalog}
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
        refreshTransactionState={refreshTransactionState}
        users={users}
        setUsers={setUsers}
        selectedUserKey={selectedUserKey}
        setSelectedUserKey={setSelectedUserKey}
        userSearch={userSearch}
        setUserSearch={setUserSearch}
        setUserModal={setUserModal}
        reportDbError={reportDbError}
        onStatusMessage={onStatusMessage}
      />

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
