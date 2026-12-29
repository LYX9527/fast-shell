import React from "react";
import { createPortal } from "react-dom";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  CreateTableDraft,
  DbObjectEntry,
  DbSessionSummary,
  DbTablePage,
  DbUserAccount,
} from "../../types";
import {
  type DropdownChoice,
  WorkbenchConfirmAlert,
} from "../WorkbenchChrome";
import { CatalogAdminModal } from "./CatalogAdminModal";
import { CreateTableDesignerModal } from "./CreateTableDesignerModal";
import { DatabaseDumpModal } from "./DatabaseDumpModal";
import {
  DatabaseExportModal,
  DatabaseImportModal,
  type DbExportWizardTarget,
} from "./DatabaseExportImportModal";
import { DatabaseGridContextMenu } from "./DatabaseGridMenus";
import { DatabaseProcessMonitorModal } from "./DatabaseProcessMonitorModal";
import {
  RunSqlFileModal,
  SavedQueriesManagerModal,
  SqlQueryHistoryModal,
} from "./DatabaseSavedAndHistoryModals";
import { DatabaseSchemaDiffModal } from "./DatabaseSchemaDiffModal";
import { TableMaintenanceModal } from "./TableMaintenanceModal";
import { UserAccountAdminModal } from "./UserAccountAdminModal";
import type {
  ActiveCellEditState,
  DatabaseSubDoc,
  DbAdminModalState,
  DbUserModalState,
  StagedGridBatchEditState,
  TableMaintModalState,
} from "./dbUtils";

export interface DatabaseWorkbenchModalsProps {
  tabId?: string;
  profile: ConnectionProfile;
  allProfiles: ConnectionProfile[];
  isProd: boolean;
  clientReadOnly: boolean;
  session: DbSessionSummary;
  engine: string;
  dbChoices: DropdownChoice<string>[];
  objects: DbObjectEntry[];
  activeDoc: DatabaseSubDoc | undefined;
  setDocs: React.Dispatch<React.SetStateAction<DatabaseSubDoc[]>>;
  setSqlByDoc: React.Dispatch<React.SetStateAction<Record<string, string>>>;
  tablePage: DbTablePage | null;
  gridCtxMenu: { x: number; y: number; r?: number; c?: number } | null;
  setGridCtxMenu: React.Dispatch<
    React.SetStateAction<{ x: number; y: number; r?: number; c?: number } | null>
  >;
  hasPendingInlineChanges: boolean;
  selectedCellCoords: { r: number; c: number }[];
  selectedRowIndices: number[];
  setStagedBatchEdit: React.Dispatch<
    React.SetStateAction<StagedGridBatchEditState | null>
  >;
  setInlineEdit: React.Dispatch<
    React.SetStateAction<ActiveCellEditState | null>
  >;
  stageSelectionEdit: (val: string, isNull: boolean) => void;
  commitInlineChanges: () => Promise<void>;
  discardInlineChanges: () => void;
  copySingleCell: (r: number, c: number) => Promise<void>;
  copySelectionToClipboard: (includeHeader?: boolean) => Promise<void>;
  copySelectionAsJson: () => Promise<void>;
  copySelectionAsSqlInsert: () => Promise<void>;
  copySelectionAsSqlUpdate: () => Promise<void>;
  handleSmartPaste: () => Promise<void>;
  startInsertRowDraft: () => void;
  toggleMarkDeleteRows?: (rows: number[]) => void;
  deleteConfirmRows: number[] | null;
  setDeleteConfirmRows: React.Dispatch<React.SetStateAction<number[] | null>>;
  executeConfirmedDelete: (rowsToDelete: number[]) => Promise<void>;
  showCreateTableModal: boolean;
  setShowCreateTableModal: React.Dispatch<React.SetStateAction<boolean>>;
  tableDraft: CreateTableDraft;
  setTableDraft: React.Dispatch<React.SetStateAction<CreateTableDraft>>;
  createTableError: string | null;
  setCreateTableError: React.Dispatch<React.SetStateAction<string | null>>;
  dbAdminModal: DbAdminModalState | null;
  setDbAdminModal: React.Dispatch<
    React.SetStateAction<DbAdminModalState | null>
  >;
  tableMaintModal: TableMaintModalState | null;
  setTableMaintModal: React.Dispatch<
    React.SetStateAction<TableMaintModalState | null>
  >;
  userModal: DbUserModalState | null;
  setUserModal: React.Dispatch<React.SetStateAction<DbUserModalState | null>>;
  setUsers: React.Dispatch<React.SetStateAction<DbUserAccount[]>>;
  exportTarget: DbExportWizardTarget | null;
  setExportTarget: React.Dispatch<
    React.SetStateAction<DbExportWizardTarget | null>
  >;
  showImportModal: boolean;
  setShowImportModal: React.Dispatch<React.SetStateAction<boolean>>;
  showSavedQueriesModal: boolean;
  setShowSavedQueriesModal: React.Dispatch<React.SetStateAction<boolean>>;
  showQueryHistoryModal: boolean;
  setShowQueryHistoryModal: React.Dispatch<React.SetStateAction<boolean>>;
  showProcessMonitorModal: boolean;
  setShowProcessMonitorModal: React.Dispatch<React.SetStateAction<boolean>>;
  showDumpModal: boolean;
  setShowDumpModal: React.Dispatch<React.SetStateAction<boolean>>;
  showSchemaDiffModal: boolean;
  setShowSchemaDiffModal: React.Dispatch<React.SetStateAction<boolean>>;
  showTopRunSqlFileModal: boolean;
  setShowTopRunSqlFileModal: React.Dispatch<React.SetStateAction<boolean>>;
  showProdUnlockConfirm: boolean;
  setShowProdUnlockConfirm: React.Dispatch<React.SetStateAction<boolean>>;
  applyClientReadOnlyToggle: (nextReadOnly: boolean) => Promise<void>;
  openNewQueryDoc: (
    initialSql?: string,
    customTitle?: string,
    savedQueryId?: string
  ) => void;
  reloadCatalog: (sid: number, currentSummary?: DbSessionSummary) => Promise<void>;
  loadActiveTablePage: () => Promise<void>;
  onSelectObjectForInspector: (
    sessionId: number | null,
    obj: DbObjectEntry | null
  ) => void;
  onStatusMessage: (msg: string) => void;
}

export const DatabaseWorkbenchModals: React.FC<
  DatabaseWorkbenchModalsProps
> = ({
  tabId,
  profile,
  allProfiles,
  isProd,
  clientReadOnly,
  session,
  engine,
  dbChoices,
  objects,
  activeDoc,
  setDocs,
  setSqlByDoc,
  tablePage,
  gridCtxMenu,
  setGridCtxMenu,
  hasPendingInlineChanges,
  selectedCellCoords,
  selectedRowIndices,
  setStagedBatchEdit,
  setInlineEdit,
  stageSelectionEdit,
  commitInlineChanges,
  discardInlineChanges,
  copySingleCell,
  copySelectionToClipboard,
  copySelectionAsJson,
  copySelectionAsSqlInsert,
  copySelectionAsSqlUpdate,
  handleSmartPaste,
  startInsertRowDraft,
  toggleMarkDeleteRows,
  deleteConfirmRows,
  setDeleteConfirmRows,
  executeConfirmedDelete,
  showCreateTableModal,
  setShowCreateTableModal,
  tableDraft,
  setTableDraft,
  createTableError,
  setCreateTableError,
  dbAdminModal,
  setDbAdminModal,
  tableMaintModal,
  setTableMaintModal,
  userModal,
  setUserModal,
  setUsers,
  exportTarget,
  setExportTarget,
  showImportModal,
  setShowImportModal,
  showSavedQueriesModal,
  setShowSavedQueriesModal,
  showQueryHistoryModal,
  setShowQueryHistoryModal,
  showProcessMonitorModal,
  setShowProcessMonitorModal,
  showDumpModal,
  setShowDumpModal,
  showSchemaDiffModal,
  setShowSchemaDiffModal,
  showTopRunSqlFileModal,
  setShowTopRunSqlFileModal,
  showProdUnlockConfirm,
  setShowProdUnlockConfirm,
  applyClientReadOnlyToggle,
  openNewQueryDoc,
  reloadCatalog,
  loadActiveTablePage,
  onSelectObjectForInspector,
  onStatusMessage,
}) => {
  const { t } = useI18n();

  return (
    <>
      {gridCtxMenu && tablePage && (
        <DatabaseGridContextMenu
          tabId={tabId}
          gridCtxMenu={gridCtxMenu}
          tablePage={tablePage}
          hasStagedChanges={hasPendingInlineChanges}
          selectedCellCoords={selectedCellCoords}
          selectedRowIndices={selectedRowIndices}
          onEditSingleCell={(r, c, expandPopover) => {
            const cell = tablePage.rows[r]?.[c];
            if (!cell || cell.kind === 4) return;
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
          onStageSetNull={() => stageSelectionEdit("", true)}
          onCommitInlineChanges={() => void commitInlineChanges()}
          onDiscardInlineChanges={discardInlineChanges}
          copySingleCell={copySingleCell}
          copySelectionToClipboard={copySelectionToClipboard}
          copySelectionAsJson={copySelectionAsJson}
          copySelectionAsSqlInsert={copySelectionAsSqlInsert}
          copySelectionAsSqlUpdate={copySelectionAsSqlUpdate}
          onDirectPaste={handleSmartPaste}
          onStartInsertRowDraft={startInsertRowDraft}
          onRequestDeleteRows={(rows) => {
            if (toggleMarkDeleteRows) {
              toggleMarkDeleteRows(rows);
            } else {
              setDeleteConfirmRows(rows);
            }
          }}
          setGridCtxMenu={setGridCtxMenu}
        />
      )}

      {/* Lightweight 1-Step Delete Confirmation Modal (Navicat `-` style) */}
      {deleteConfirmRows &&
        deleteConfirmRows.length > 0 &&
        createPortal(
          <div
            className="fs-modal-backdrop"
            onMouseDown={() => setDeleteConfirmRows(null)}
          >
            <div
              className="fs-modal"
              style={{ width: 400 }}
              onMouseDown={(e) => e.stopPropagation()}
            >
              <div className="fs-modal-hdr">
                <strong>
                  {t("db.confirmDeleteTitle", deleteConfirmRows.length)}
                </strong>
              </div>
              <div
                className="fs-modal-body"
                style={{ fontSize: 12.5, color: "var(--fs-muted)" }}
              >
                {t("db.confirmDeleteDesc")}
              </div>
              <div className="fs-modal-ftr">
                <button
                  type="button"
                  className="fs-btn"
                  onClick={() => setDeleteConfirmRows(null)}
                >
                  {t("common.cancel")}
                </button>
                <button
                  type="button"
                  className="fs-btn fs-btn-danger"
                  autoFocus
                  onClick={() => void executeConfirmedDelete(deleteConfirmRows)}
                >
                  {t("common.delete")}
                </button>
              </div>
            </div>
          </div>,
          document.body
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

      {exportTarget && (
        <DatabaseExportModal
          sessionId={session.sessionId}
          target={exportTarget}
          onClose={() => setExportTarget(null)}
          onStatusMessage={onStatusMessage}
        />
      )}

      {showImportModal && activeDoc?.kind === "table" && activeDoc.object && (
        <DatabaseImportModal
          open={showImportModal}
          sessionId={session.sessionId}
          schema={activeDoc.object.schema || ""}
          tableName={activeDoc.object.name}
          onClose={() => setShowImportModal(false)}
          onImported={loadActiveTablePage}
          onStatusMessage={onStatusMessage}
        />
      )}

      <SavedQueriesManagerModal
        open={showSavedQueriesModal}
        profileId={profile.id}
        onClose={() => setShowSavedQueriesModal(false)}
        onOpenQuery={(item, inNewTab) => {
          if (!inNewTab && activeDoc?.kind === "query") {
            setSqlByDoc((prev) => ({ ...prev, [activeDoc.id]: item.sql }));
            setDocs((prev) =>
              prev.map((d) =>
                d.id === activeDoc.id
                  ? { ...d, title: item.name, savedQueryId: item.id }
                  : d
              )
            );
          } else {
            openNewQueryDoc(item.sql, item.name, item.id);
          }
        }}
      />

      <SqlQueryHistoryModal
        open={showQueryHistoryModal}
        profileId={profile.id}
        onClose={() => setShowQueryHistoryModal(false)}
        onBackfillSql={(sql) => {
          if (activeDoc?.kind === "query") {
            setSqlByDoc((prev) => ({ ...prev, [activeDoc.id]: sql }));
          } else {
            openNewQueryDoc(sql);
          }
        }}
        onStatusMessage={onStatusMessage}
      />

      <DatabaseProcessMonitorModal
        open={showProcessMonitorModal}
        sessionId={session.sessionId}
        profileName={profile.name}
        isProd={isProd}
        onClose={() => setShowProcessMonitorModal(false)}
        onStatusMessage={onStatusMessage}
      />

      <DatabaseDumpModal
        open={showDumpModal}
        profileId={profile.id}
        session={session}
        objects={objects}
        onClose={() => setShowDumpModal(false)}
        onStatusMessage={onStatusMessage}
      />

      <DatabaseSchemaDiffModal
        open={showSchemaDiffModal}
        currentProfile={profile}
        session={session}
        allDbProfiles={allProfiles}
        onOpenSqlInEditor={(sql) => openNewQueryDoc(sql, "Schema Sync DDL")}
        onClose={() => setShowSchemaDiffModal(false)}
        onStatusMessage={onStatusMessage}
      />

      <RunSqlFileModal
        open={showTopRunSqlFileModal}
        sessionId={session.sessionId}
        readOnlyLocked={clientReadOnly}
        onClose={() => setShowTopRunSqlFileModal(false)}
        onCompleted={() => reloadCatalog(session.sessionId)}
      />

      {showProdUnlockConfirm && (
        <WorkbenchConfirmAlert
          title={t("env.prodUnlockDbTitle")}
          description={t("env.prodUnlockDbDesc", profile.name)}
          confirmLabel={t("env.prodUnlockBtn")}
          danger
          onCancel={() => setShowProdUnlockConfirm(false)}
          onConfirm={() => {
            setShowProdUnlockConfirm(false);
            void applyClientReadOnlyToggle(false);
          }}
        />
      )}
    </>
  );
};
