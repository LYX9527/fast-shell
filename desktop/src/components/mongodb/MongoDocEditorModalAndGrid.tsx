import React from "react";
import { createPortal } from "react-dom";
import { Edit3, Trash2, X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import { SyntaxCodeEditor } from "../chrome/SyntaxCodeEditor";
import { WorkbenchConfirmAlert } from "../common/WorkbenchControls";

export interface MongoEditorModalState {
  isNew: boolean;
  idValue?: unknown;
  jsonText: string;
}

export const MongoDocumentsResultView: React.FC<{
  viewMode: "tree" | "table";
  docs: Array<Record<string, unknown>>;
  flattenedColumns: string[];
  onEditDoc: (doc: Record<string, unknown>) => void;
  onRequestDeleteId: (idVal: unknown) => void;
}> = ({
  viewMode,
  docs,
  flattenedColumns,
  onEditDoc,
  onRequestDeleteId,
}) => {
  if (viewMode === "table") {
    return (
      <table className="fs-grid-table">
        <thead>
          <tr>
            {flattenedColumns.map((c) => (
              <th key={c} className="fs-mono">
                {c}
              </th>
            ))}
            <th style={{ textAlign: "right" }}>Actions</th>
          </tr>
        </thead>
        <tbody>
          {docs.map((doc, idx) => (
            <tr key={idx}>
              {flattenedColumns.map((c) => (
                <td key={c} className="fs-mono">
                  {typeof doc[c] === "object" && doc[c] !== null
                    ? JSON.stringify(doc[c])
                    : String(doc[c] ?? "")}
                </td>
              ))}
              <td style={{ textAlign: "right" }}>
                <button
                  type="button"
                  className="fs-btn-icon sm"
                  onClick={() => onEditDoc(doc)}
                >
                  <Edit3 size={11} />
                </button>
                <button
                  type="button"
                  className="fs-btn-icon sm"
                  onClick={() => onRequestDeleteId(doc._id)}
                >
                  <Trash2 size={11} color="var(--fs-error)" />
                </button>
              </td>
            </tr>
          ))}
        </tbody>
      </table>
    );
  }

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
      {docs.map((doc, idx) => (
        <div
          key={idx}
          style={{
            padding: 8,
            borderRadius: 6,
            border: "1px solid var(--fs-edge)",
            background: "var(--fs-listing)",
          }}
        >
          <div style={{ display: "flex", justifyContent: "space-between", marginBottom: 4 }}>
            <span className="fs-mono" style={{ fontSize: 11, color: "var(--fs-accent)" }}>
              _id: {JSON.stringify(doc._id)}
            </span>
            <div style={{ display: "flex", gap: 4 }}>
              <button
                type="button"
                className="fs-btn-icon sm"
                onClick={() => onEditDoc(doc)}
              >
                <Edit3 size={11} />
              </button>
              <button
                type="button"
                className="fs-btn-icon sm"
                onClick={() => onRequestDeleteId(doc._id)}
              >
                <Trash2 size={11} color="var(--fs-error)" />
              </button>
            </div>
          </div>
          <pre className="fs-mono" style={{ margin: 0, fontSize: 11.5, whiteSpace: "pre-wrap" }}>
            {JSON.stringify(doc, null, 2)}
          </pre>
        </div>
      ))}
    </div>
  );
};

export const MongoDocModals: React.FC<{
  profileId: string;
  activeDb: string;
  activeCol: string;
  editorModal: MongoEditorModalState | null;
  onSetEditorModal: React.Dispatch<React.SetStateAction<MongoEditorModalState | null>>;
  deleteDocId: unknown;
  onSetDeleteDocId: (val: unknown) => void;
  onSavedOrDeleted: () => void;
  onToast: (msg: string) => void;
}> = ({
  profileId,
  activeDb,
  activeCol,
  editorModal,
  onSetEditorModal,
  deleteDocId,
  onSetDeleteDocId,
  onSavedOrDeleted,
  onToast,
}) => {
  const { t } = useI18n();
  return (
    <>
      {editorModal &&
        createPortal(
          <div className="fs-modal-backdrop" onClick={() => onSetEditorModal(null)}>
            <div
              className="fs-modal"
              style={{ width: 580, padding: 16, gap: 10 }}
              onClick={(e) => e.stopPropagation()}
            >
              <div style={{ display: "flex", justifyContent: "space-between" }}>
                <strong style={{ fontSize: 14 }}>
                  {editorModal.isNew ? t("mongo.insertDoc") : t("mongo.saveDocBtn")}
                </strong>
                <button
                  type="button"
                  className="fs-btn-icon sm"
                  onClick={() => onSetEditorModal(null)}
                >
                  <X size={14} />
                </button>
              </div>
              <SyntaxCodeEditor
                language="json"
                minHeight={240}
                maxHeight={350}
                value={editorModal.jsonText}
                onChange={(jsonText) =>
                  onSetEditorModal((prev) => (prev ? { ...prev, jsonText } : null))
                }
              />
              <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
                <button
                  type="button"
                  className="fs-btn"
                  onClick={() => onSetEditorModal(null)}
                >
                  {t("common.cancel")}
                </button>
                <button
                  type="button"
                  className="fs-btn fs-btn-primary"
                  onClick={async () => {
                    try {
                      const parsed = JSON.parse(editorModal.jsonText);
                      if (editorModal.isNew) {
                        await Backend.mongoExecute({
                          profileId,
                          op: "insertOne",
                          params: {
                            db: activeDb,
                            collection: activeCol,
                            document: parsed,
                          },
                        });
                      } else {
                        await Backend.mongoExecute({
                          profileId,
                          op: "updateOne",
                          params: {
                            db: activeDb,
                            collection: activeCol,
                            filter: { _id: editorModal.idValue },
                            replacement: parsed,
                          },
                        });
                      }
                      onSetEditorModal(null);
                      onToast(t("mongo.saveDocBtn"));
                      onSavedOrDeleted();
                    } catch (e) {
                      onToast(String(e));
                    }
                  }}
                >
                  {t("mongo.saveDocBtn")}
                </button>
              </div>
            </div>
          </div>,
          document.body
        )}

      {deleteDocId !== null && (
        <WorkbenchConfirmAlert
          title={t("mongo.deleteDocConfirm")}
          message={`_id: ${JSON.stringify(deleteDocId)}`}
          confirmLabel={t("common.delete")}
          danger
          onCancel={() => onSetDeleteDocId(null)}
          onConfirm={async () => {
            const targetId = deleteDocId;
            onSetDeleteDocId(null);
            try {
              await Backend.mongoExecute({
                profileId,
                op: "deleteOne",
                params: {
                  db: activeDb,
                  collection: activeCol,
                  filter: { _id: targetId },
                },
              });
              onSavedOrDeleted();
            } catch (e) {
              onToast(String(e));
            }
          }}
        />
      )}
    </>
  );
};
