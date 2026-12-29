import React from "react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  DbColumnInfo,
  DbFilterRule,
  DbObjectEntry,
  DbQueryResult,
  DbSessionSummary,
  DbSortRule,
  DbTablePage,
  DbUserAccount,
} from "../../types";
import type { DbExportWizardTarget } from "./DatabaseExportImportModal";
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
import { TableStructureDesignerView } from "./TableStructureDesignerView";
import type {
  ActiveCellEditState,
  CellSelectionBox,
  DatabaseSubDoc,
  DbUserModalState,
  InlineRowDraftState,
  NormalizedSelectionBox,
  StagedGridBatchEditState,
  StagedInsertRowItem,
  TableMaintAction,
} from "./dbUtils";

export interface DatabaseActiveDocStageProps {
  tabId?: string;
  profile: ConnectionProfile;
  isProd: boolean;
  session: DbSessionSummary;
  engine: string;
  activeDoc: DatabaseSubDoc | undefined;
  setDocs: React.Dispatch<React.SetStateAction<DatabaseSubDoc[]>>;
  setActiveDocId: React.Dispatch<React.SetStateAction<string>>;
  objects: DbObjectEntry[];
  setObjects: React.Dispatch<React.SetStateAction<DbObjectEntry[]>>;
  tablePage: DbTablePage | null;
  tableColumns: DbColumnInfo[];
  pageLoading: boolean;
  mutationBusy: boolean;
  setMutationBusy: React.Dispatch<React.SetStateAction<boolean>>;
  clientReadOnly: boolean;
  fkByColumn: Record<string, ForeignKeyJumpTarget>;
  handleJumpForeignKey: (
    fk: ForeignKeyJumpTarget,
    rowIndex: number
  ) => Promise<void>;
  extractRowPkTuple: (rowIndex: number) => {
    pkColumns: string[];
    pkValues: string[];
  };
  showValueInspector: boolean;
  setShowValueInspector: React.Dispatch<React.SetStateAction<boolean>>;
  inspectedCell: InspectedCellTarget | null;
  setInspectedCell: React.Dispatch<
    React.SetStateAction<InspectedCellTarget | null>
  >;
  openDesignTableDoc: (rawTarget?: string) => void;
  setExportTarget: React.Dispatch<
    React.SetStateAction<DbExportWizardTarget | null>
  >;
  setShowImportModal: React.Dispatch<React.SetStateAction<boolean>>;
  pageOffset: number;
  pageSize: number;
  setPageOffset: React.Dispatch<React.SetStateAction<number>>;
  setPageSize: React.Dispatch<React.SetStateAction<number>>;
  showFilterBar: boolean;
  setShowFilterBar: React.Dispatch<React.SetStateAction<boolean>>;
  filters: DbFilterRule[];
  setFilters: React.Dispatch<React.SetStateAction<DbFilterRule[]>>;
  sorts: DbSortRule[];
  setSorts: React.Dispatch<React.SetStateAction<DbSortRule[]>>;
  matchAny: boolean;
  setMatchAny: React.Dispatch<React.SetStateAction<boolean>>;
  selBox: CellSelectionBox | null;
  setSelBox: React.Dispatch<React.SetStateAction<CellSelectionBox | null>>;
  normalizedBox: NormalizedSelectionBox | null;
  isDraggingSel: boolean;
  setIsDraggingSel: React.Dispatch<React.SetStateAction<boolean>>;
  inlineEdit: ActiveCellEditState | null;
  setInlineEdit: React.Dispatch<
    React.SetStateAction<ActiveCellEditState | null>
  >;
  stagedBatchEdit: StagedGridBatchEditState | null;
  stageSingleCellEdit: (
    rowIndex: number,
    colIndex: number,
    value: string,
    isNull: boolean
  ) => void;
  foldActiveInlineEdit: () => void;
  stageSelectionEdit: (val: string, isNull: boolean) => void;
  hasPendingInlineChanges: boolean;
  commitInlineChanges: () => Promise<void>;
  discardInlineChanges: () => void;
  setGridCtxMenu: React.Dispatch<
    React.SetStateAction<{
      x: number;
      y: number;
      r?: number;
      c?: number;
    } | null>
  >;
  inlineRowDraft: InlineRowDraftState | null;
  stagedInsertRows: StagedInsertRowItem[];
  activeInsertRowId: string | null;
  setActiveInsertRowId: (id: string | null) => void;
  removeInsertRowDraft: (id: string) => void;
  stagedDeletedRows: number[];
  activeInsertCol: number;
  setActiveInsertCol: React.Dispatch<React.SetStateAction<number>>;
  updateInsertField: (
    colIdx: number,
    mode: "default" | "value" | "null",
    val: string,
    rowId?: string
  ) => void;
  selectedCellCoords: { r: number; c: number }[];
  selectedRowIndices: number[];
  copySelectionToClipboard: (includeHeader?: boolean) => Promise<void>;
  handleSmartPaste: () => Promise<void>;
  startInsertRowDraft: () => void;
  toggleMarkDeleteRows: (rowIndices: number[]) => void;
  setActiveError: React.Dispatch<React.SetStateAction<string | null>>;
  openTableMaint: (
    action: TableMaintAction,
    rawTarget?: string,
    colName?: string
  ) => void;
  loadActiveTablePage: () => Promise<void>;
  reloadCatalog: (sid: number) => Promise<void>;
  sqlByDoc: Record<string, string>;
  setSqlByDoc: React.Dispatch<React.SetStateAction<Record<string, string>>>;
  queryResultByDoc: Record<string, DbQueryResult>;
  setQueryResultByDoc: React.Dispatch<
    React.SetStateAction<Record<string, DbQueryResult>>
  >;
  queryRunning: boolean;
  setQueryRunning: React.Dispatch<React.SetStateAction<boolean>>;
  inTransaction: boolean;
  setInTransaction: React.Dispatch<React.SetStateAction<boolean>>;
  manualTxMode: boolean;
  setManualTxMode: React.Dispatch<React.SetStateAction<boolean>>;
  refreshTransactionState: (sid?: number) => Promise<boolean>;
  users: DbUserAccount[];
  setUsers: React.Dispatch<React.SetStateAction<DbUserAccount[]>>;
  selectedUserKey: string;
  setSelectedUserKey: React.Dispatch<React.SetStateAction<string>>;
  userSearch: string;
  setUserSearch: React.Dispatch<React.SetStateAction<string>>;
  setUserModal: React.Dispatch<React.SetStateAction<DbUserModalState | null>>;
  reportDbError: (err: unknown) => void;
  onStatusMessage: (msg: string) => void;
}

export const DatabaseActiveDocStage: React.FC<DatabaseActiveDocStageProps> = ({
  tabId,
  profile,
  isProd,
  session,
  engine,
  activeDoc,
  setDocs,
  setActiveDocId,
  objects,
  setObjects,
  tablePage,
  tableColumns,
  pageLoading,
  mutationBusy,
  setMutationBusy,
  clientReadOnly,
  fkByColumn,
  handleJumpForeignKey,
  extractRowPkTuple,
  showValueInspector,
  setShowValueInspector,
  inspectedCell,
  setInspectedCell,
  openDesignTableDoc,
  setExportTarget,
  setShowImportModal,
  pageOffset,
  pageSize,
  setPageOffset,
  setPageSize,
  showFilterBar,
  setShowFilterBar,
  filters,
  setFilters,
  sorts,
  setSorts,
  matchAny,
  setMatchAny,
  selBox,
  setSelBox,
  normalizedBox,
  isDraggingSel,
  setIsDraggingSel,
  inlineEdit,
  setInlineEdit,
  stagedBatchEdit,
  stageSingleCellEdit,
  foldActiveInlineEdit,
  stageSelectionEdit,
  hasPendingInlineChanges,
  commitInlineChanges,
  discardInlineChanges,
  setGridCtxMenu,
  inlineRowDraft,
  stagedInsertRows,
  activeInsertRowId,
  setActiveInsertRowId,
  removeInsertRowDraft,
  stagedDeletedRows,
  activeInsertCol,
  setActiveInsertCol,
  updateInsertField,
  selectedCellCoords,
  selectedRowIndices,
  copySelectionToClipboard,
  handleSmartPaste,
  startInsertRowDraft,
  toggleMarkDeleteRows,
  setActiveError,
  openTableMaint,
  loadActiveTablePage,
  reloadCatalog,
  sqlByDoc,
  setSqlByDoc,
  queryResultByDoc,
  setQueryResultByDoc,
  queryRunning,
  setQueryRunning,
  inTransaction,
  setInTransaction,
  manualTxMode,
  setManualTxMode,
  refreshTransactionState,
  users,
  setUsers,
  selectedUserKey,
  setSelectedUserKey,
  userSearch,
  setUserSearch,
  setUserModal,
  reportDbError,
  onStatusMessage,
}) => {
  const { t } = useI18n();

  return (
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
            onJumpForeignKey={(fk, rIdx) => void handleJumpForeignKey(fk, rIdx)}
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

        {activeDoc?.kind === "design" &&
          (activeDoc.object || activeDoc.isNewTable) && (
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
  );
};
