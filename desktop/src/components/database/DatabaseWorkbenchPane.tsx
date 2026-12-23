import React, { useEffect, useMemo, useState } from "react";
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
import { CatalogAdminModal } from "./CatalogAdminModal";
import { CreateTableDesignerModal } from "./CreateTableDesignerModal";
import { BatchEditCellsModal, PasteRowsModal } from "./DatabaseBatchModals";
import { BatchSetNullConfirmModal } from "./DatabaseCellEditorPopover";
import { DatabaseGridContextMenu } from "./DatabaseGridMenus";
import {
  DatabaseDisconnectedView,
  DatabaseHeaderAndTabs,
} from "./DatabaseHeaderAndTabs";
import { DatabaseSqlQueryView } from "./DatabaseSqlQueryView";
import { DatabaseTableGridView } from "./DatabaseTableGridView";
import { DatabaseUsersView } from "./DatabaseUsersView";
import { TableMaintenanceModal } from "./TableMaintenanceModal";
import { UserAccountAdminModal } from "./UserAccountAdminModal";
import {
  type ActiveCellEditState,
  buildInitialTableDraft,
  type CellSelectionBox,
  type DatabasePaneProps,
  type DatabaseSubDoc,
  type DbAdminModalState,
  type DbUserModalState,
  formatTsvCell,
  type InlineRowDraftState,
  type TableMaintModalState,
} from "./dbUtils";
import { useDatabaseSessionAndActions } from "./useDatabaseSessionAndActions";

export const DatabasePane: React.FC<DatabasePaneProps> = ({
  profile,
  plugins,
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
  const [session, setSession] = useState<DbSessionSummary | null>(null);
  const [connecting, setConnecting] = useState(false);
  const [installingPlugin, setInstallingPlugin] = useState(false);
  const [enteredPassword, setEnteredPassword] = useState("");
  const [hasSavedPassword, setHasSavedPassword] = useState(false);
  const [connError, setConnError] = useState<string | null>(null);
  const [databases, setDatabases] = useState<string[]>([]);
  const [objects, setObjects] = useState<DbObjectEntry[]>([]);
  const [lastInspectedObject, setLastInspectedObject] =
    useState<DbObjectEntry | null>(null);

  // Sub-document tabs (starts empty like macOS JDBCWorkspace emptyWorkbench)
  const [docs, setDocs] = useState<DatabaseSubDoc[]>([]);
  const [activeDocId, setActiveDocId] = useState<string>("");

  // Table Grid state per active table doc
  const [tablePage, setTablePage] = useState<DbTablePage | null>(null);
  const [tableColumns, setTableColumns] = useState<DbColumnInfo[]>([]);
  const [pageLoading, setPageLoading] = useState(false);
  const [pageOffset, setPageOffset] = useState(0);
  const [pageSize, setPageSize] = useState(100);
  const [showFilterBar, setShowFilterBar] = useState(false);
  const [filters, setFilters] = useState<DbFilterRule[]>([]);
  const [sorts, setSorts] = useState<DbSortRule[]>([]);
  const [matchAny, setMatchAny] = useState(false);
  const [showExecutedSql, setShowExecutedSql] = useState(false);

  // Rectangular cell range selection & inline/popover editor
  const [selBox, setSelBox] = useState<CellSelectionBox | null>(null);
  const [isDraggingSel, setIsDraggingSel] = useState(false);
  const [inlineEdit, setInlineEdit] = useState<ActiveCellEditState | null>(
    null
  );
  const [gridCtxMenu, setGridCtxMenu] = useState<{
    x: number;
    y: number;
    r?: number;
    c?: number;
  } | null>(null);
  const [showSetNullConfirmModal, setShowSetNullConfirmModal] = useState(false);

  // 1:1 Inline Row Draft Bar (`新增一行` / `删除所选 N 行`)
  const [inlineRowDraft, setInlineRowDraft] =
    useState<InlineRowDraftState | null>(null);

  // MODAL 1: Unified Multi-Cell Batch Edit (`DatabaseBatchEditSheet`, width: 500px)
  const [showBatchModal, setShowBatchModal] = useState(false);
  const [batchValue, setBatchValue] = useState("");
  const [batchIsNull, setBatchIsNull] = useState(false);
  const [batchPreviewSql, setBatchPreviewSql] = useState("");
  const [batchError, setBatchError] = useState<string | null>(null);

  // MODAL 2: Cross-Table Multi-Row TSV Paste (`DatabasePasteRowsSheet`, width: 620px)
  const [showPasteModal, setShowPasteModal] = useState(false);
  const [pasteMode, setPasteMode] = useState<
    "insertRows" | "overwriteSelection"
  >("insertRows");
  const [pasteRawText, setPasteRawText] = useState("");
  const [showPasteTextEditor, setShowPasteTextEditor] = useState(false);
  const [pasteHasHeader, setPasteHasHeader] = useState(true);
  const [pasteTreatNullToken, setPasteTreatNullToken] = useState(true);
  const [pasteOmitAutoPk, setPasteOmitAutoPk] = useState(true);
  const [pastePreviewSql, setPastePreviewSql] = useState("");
  const [pasteError, setPasteError] = useState<string | null>(null);

  // MODAL 3: Visual Create Table Designer (`CreateTableDesignerDialog`, width: 740px)
  const [showCreateTableModal, setShowCreateTableModal] = useState(false);
  const [tableDraft, setTableDraft] = useState<CreateTableDraft>(() =>
    buildInitialTableDraft(profile.engine)
  );
  const [createTableError, setCreateTableError] = useState<string | null>(null);

  // MODAL 4: Database Catalog Create / Edit / Drop (`DatabaseCatalogSheetView`, width: 480px)
  const [dbAdminModal, setDbAdminModal] = useState<DbAdminModalState | null>(
    null
  );

  // MODAL 5: Column Alter & Table Maintenance (`QuickColumnAlterDialog` / `TableMaintenanceDialog`, width: 480px)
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

  // Master-Detail User & Privilege Management (`DatabaseUsersBrowser`) + User Modals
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
    connectSession,
    reloadCatalog,
    openCreateTableSheet,
    openUsersDoc,
    openNewQueryDoc,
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
  });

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
      setInlineRowDraft(null);
      setLastInspectedObject(activeDoc.object);
      onSelectObjectForInspector(session.sessionId, activeDoc.object);
    } catch (err) {
      onStatusMessage(String(err));
    } finally {
      setPageLoading(false);
    }
  };

  useEffect(() => {
    if (activeDoc?.kind === "table") {
      void loadActiveTablePage();
    } else if (activeDoc?.kind === "users" && session) {
      void Backend.dbListUsers(session.sessionId)
        .then((list) => {
          setUsers(list);
          if (list.length > 0 && !selectedUserKey) {
            setSelectedUserKey(`${list[0].username}@${list[0].host}`);
          }
        })
        .catch((e) => onStatusMessage(String(e)));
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

  const normalizedBox = useMemo(() => {
    if (!selBox) return null;
    return {
      minR: Math.min(selBox.r1, selBox.r2),
      maxR: Math.max(selBox.r1, selBox.r2),
      minC: Math.min(selBox.c1, selBox.c2),
      maxC: Math.max(selBox.c1, selBox.c2),
    };
  }, [selBox]);

  const selectedCellCoords = useMemo(() => {
    if (!normalizedBox || !tablePage) return [];
    const list: { r: number; c: number }[] = [];
    for (let r = normalizedBox.minR; r <= normalizedBox.maxR; r++) {
      if (r >= tablePage.rows.length) continue;
      for (let c = normalizedBox.minC; c <= normalizedBox.maxC; c++) {
        if (c >= tablePage.columns.length) continue;
        list.push({ r, c });
      }
    }
    return list;
  }, [normalizedBox, tablePage]);

  const selectedColumnNames = useMemo(() => {
    if (!tablePage || selectedCellCoords.length === 0) return [];
    const idxs = Array.from(new Set(selectedCellCoords.map((x) => x.c))).sort(
      (a, b) => a - b
    );
    return idxs.map((i) => tablePage.columns[i] || `col_${i}`);
  }, [tablePage, selectedCellCoords]);

  const selectedRowIndices = useMemo(() => {
    if (!normalizedBox || !tablePage) return [];
    const out: number[] = [];
    for (let r = normalizedBox.minR; r <= normalizedBox.maxR; r++) {
      if (r < tablePage.rows.length) out.push(r);
    }
    return out;
  }, [normalizedBox, tablePage]);

  const copySingleCell = async (r: number, c: number) => {
    if (!tablePage) return;
    const cell = tablePage.rows[r]?.[c];
    await navigator.clipboard.writeText(
      !cell || cell.kind === 2 ? "NULL" : cell.value
    );
    onStatusMessage(t("common.copied"));
  };

  const copySelectionToClipboard = async (includeHeader = false) => {
    if (!normalizedBox || !tablePage) return;
    const lines: string[] = [];
    if (includeHeader) {
      const hdrs: string[] = [];
      for (let c = normalizedBox.minC; c <= normalizedBox.maxC; c++) {
        hdrs.push(formatTsvCell(tablePage.columns[c] ?? ""));
      }
      lines.push(hdrs.join("\t"));
    }
    for (let r = normalizedBox.minR; r <= normalizedBox.maxR; r++) {
      const row = tablePage.rows[r];
      if (!row) continue;
      const cells: string[] = [];
      for (let c = normalizedBox.minC; c <= normalizedBox.maxC; c++) {
        const cell = row[c];
        cells.push(!cell || cell.kind === 2 ? "" : formatTsvCell(cell.value));
      }
      lines.push(cells.join("\t"));
    }
    await navigator.clipboard.writeText(lines.join("\n"));
    onStatusMessage(t("common.copied"));
  };

  const openBatchEditModal = () => {
    setBatchValue("");
    setBatchIsNull(false);
    setBatchPreviewSql("");
    setBatchError(null);
    setShowBatchModal(true);
  };

  const openPasteFromClipboardModal = async () => {
    const clip = await navigator.clipboard.readText().catch(() => "");
    setPasteRawText(clip);
    setShowPasteTextEditor(!clip.trim());
    setPastePreviewSql("");
    setPasteError(null);
    setShowPasteModal(true);
  };

  const startInsertRowDraft = () => {
    if (!tablePage) return;
    const fields: Record<
      number,
      { mode: "default" | "value" | "null"; val: string }
    > = {};
    tablePage.columns.forEach((_, idx) => {
      const flags = tablePage.insertColumnFlags[idx] ?? 7;
      fields[idx] = {
        mode: (flags & 4) !== 0 ? "default" : "value",
        val: "",
      };
    });
    setInlineRowDraft({
      kind: "insert",
      fields,
      previewSql: null,
    });
  };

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
        openNewQueryDoc={openNewQueryDoc}
        openCreateTableSheet={openCreateTableSheet}
        openUsersDoc={openUsersDoc}
        onSessionChanged={onSessionChanged}
        onOpenPluginCenter={onOpenPluginCenter}
        onStatusMessage={onStatusMessage}
      />

      {activeDoc?.kind === "table" && activeDoc.object && (
        <DatabaseTableGridView
          session={session}
          activeObject={activeDoc.object}
          tablePage={tablePage}
          tableColumns={tableColumns}
          pageLoading={pageLoading}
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
          showExecutedSql={showExecutedSql}
          setShowExecutedSql={setShowExecutedSql}
          selBox={selBox}
          setSelBox={setSelBox}
          normalizedBox={normalizedBox}
          isDraggingSel={isDraggingSel}
          setIsDraggingSel={setIsDraggingSel}
          inlineEdit={inlineEdit}
          setInlineEdit={setInlineEdit}
          setGridCtxMenu={setGridCtxMenu}
          inlineRowDraft={inlineRowDraft}
          setInlineRowDraft={setInlineRowDraft}
          selectedCellCoords={selectedCellCoords}
          selectedRowIndices={selectedRowIndices}
          copySelectionToClipboard={copySelectionToClipboard}
          openBatchEditModal={openBatchEditModal}
          openPasteFromClipboardModal={openPasteFromClipboardModal}
          onStartInsertRowDraft={startInsertRowDraft}
          openTableMaint={openTableMaint}
          loadActiveTablePage={loadActiveTablePage}
          onStatusMessage={onStatusMessage}
        />
      )}

      {activeDoc?.kind === "query" && (
        <DatabaseSqlQueryView
          profileName={profile.name}
          session={session}
          activeDoc={activeDoc}
          objects={objects}
          sqlByDoc={sqlByDoc}
          setSqlByDoc={setSqlByDoc}
          queryResultByDoc={queryResultByDoc}
          setQueryResultByDoc={setQueryResultByDoc}
          queryRunning={queryRunning}
          setQueryRunning={setQueryRunning}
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

      {gridCtxMenu && tablePage && (
        <DatabaseGridContextMenu
          gridCtxMenu={gridCtxMenu}
          tablePage={tablePage}
          selectedCellCoords={selectedCellCoords}
          selectedRowIndices={selectedRowIndices}
          onEditSingleCell={(r, c, expandPopover) => {
            const cell = tablePage.rows[r]?.[c];
            if (!cell) return;
            setInlineEdit({
              r,
              c,
              val: cell.kind === 2 ? "" : cell.value,
              isNull: cell.kind === 2,
              expanded: expandPopover,
              saving: false,
              error: null,
              anchorRect: {
                left: gridCtxMenu.x,
                top: gridCtxMenu.y,
                width: 120,
                height: 24,
              },
            });
          }}
          openBatchEditModal={openBatchEditModal}
          openBatchSetNullConfirm={() => setShowSetNullConfirmModal(true)}
          copySingleCell={copySingleCell}
          copySelectionToClipboard={copySelectionToClipboard}
          openPasteFromClipboardModal={openPasteFromClipboardModal}
          onStartInsertRowDraft={startInsertRowDraft}
          setInlineRowDraft={setInlineRowDraft}
          setGridCtxMenu={setGridCtxMenu}
        />
      )}

      {showSetNullConfirmModal && tablePage && (
        <BatchSetNullConfirmModal
          open={showSetNullConfirmModal}
          onClose={() => setShowSetNullConfirmModal(false)}
          session={session}
          tablePage={tablePage}
          selectedCellCoords={selectedCellCoords}
          selectedColumnNames={selectedColumnNames}
          loadActiveTablePage={loadActiveTablePage}
          onStatusMessage={onStatusMessage}
        />
      )}

      {showBatchModal && tablePage && (
        <BatchEditCellsModal
          session={session}
          tablePage={tablePage}
          selectedCellCoords={selectedCellCoords}
          selectedColumnNames={selectedColumnNames}
          batchValue={batchValue}
          setBatchValue={setBatchValue}
          batchIsNull={batchIsNull}
          setBatchIsNull={setBatchIsNull}
          batchPreviewSql={batchPreviewSql}
          setBatchPreviewSql={setBatchPreviewSql}
          batchError={batchError}
          setBatchError={setBatchError}
          setShowBatchModal={setShowBatchModal}
          loadActiveTablePage={loadActiveTablePage}
        />
      )}

      {showPasteModal && activeDoc?.object && tablePage && (
        <PasteRowsModal
          session={session}
          activeObject={activeDoc.object}
          tablePage={tablePage}
          selBox={selBox}
          normalizedBox={normalizedBox}
          pasteMode={pasteMode}
          setPasteMode={setPasteMode}
          pasteRawText={pasteRawText}
          setPasteRawText={setPasteRawText}
          showPasteTextEditor={showPasteTextEditor}
          setShowPasteTextEditor={setShowPasteTextEditor}
          pasteHasHeader={pasteHasHeader}
          setPasteHasHeader={setPasteHasHeader}
          pasteTreatNullToken={pasteTreatNullToken}
          setPasteTreatNullToken={setPasteTreatNullToken}
          pasteOmitAutoPk={pasteOmitAutoPk}
          setPasteOmitAutoPk={setPasteOmitAutoPk}
          pastePreviewSql={pastePreviewSql}
          setPastePreviewSql={setPastePreviewSql}
          pasteError={pasteError}
          setPasteError={setPasteError}
          setShowPasteModal={setShowPasteModal}
          loadActiveTablePage={loadActiveTablePage}
        />
      )}

      {showCreateTableModal && (
        <CreateTableDesignerModal
          session={session}
          engine={engine}
          tableDraft={tableDraft}
          setTableDraft={setTableDraft}
          createTableError={createTableError}
          setCreateTableError={setCreateTableError}
          setShowCreateTableModal={setShowCreateTableModal}
          reloadCatalog={reloadCatalog}
          onStatusMessage={onStatusMessage}
        />
      )}

      {dbAdminModal && (
        <CatalogAdminModal
          session={session}
          engine={engine}
          dbAdminModal={dbAdminModal}
          setDbAdminModal={setDbAdminModal}
          reloadCatalog={reloadCatalog}
        />
      )}

      {tableMaintModal && (
        <TableMaintenanceModal
          session={session}
          engine={engine}
          activeDoc={activeDoc}
          objects={objects}
          tableMaintModal={tableMaintModal}
          setTableMaintModal={setTableMaintModal}
          reloadCatalog={reloadCatalog}
          loadActiveTablePage={loadActiveTablePage}
          onSelectObjectForInspector={onSelectObjectForInspector}
        />
      )}

      {userModal && (
        <UserAccountAdminModal
          session={session}
          engine={engine}
          dbChoices={dbChoices}
          userModal={userModal}
          setUserModal={setUserModal}
          setUsers={setUsers}
          onStatusMessage={onStatusMessage}
        />
      )}
    </div>
  );
};
