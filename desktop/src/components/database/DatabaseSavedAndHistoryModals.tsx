import React, { useEffect, useMemo, useState } from "react";
import { createPortal } from "react-dom";
import { Bookmark, Edit3, Search, Trash2, X } from "lucide-react";
import { useI18n } from "../../i18n";
import type { DbSavedQueryItem } from "../../types";
import { WorkbenchCheckbox } from "../WorkbenchChrome";
import {
  deleteSavedQuery,
  loadSavedQueries,
  renameSavedQuery,
} from "./dbQueryStorage";

export {
  RunSqlFileModal,
  SqlQueryHistoryModal,
} from "./DatabaseHistoryAndSqlFileModals";

export const SaveSqlQueryModal: React.FC<{
  open: boolean;
  initialName: string;
  onClose: () => void;
  onSave: (name: string) => Promise<void>;
}> = ({ open, initialName, onClose, onSave }) => {
  const { t } = useI18n();
  const [name, setName] = useState(initialName);
  const [busy, setBusy] = useState(false);

  useEffect(() => {
    if (open) setName(initialName);
  }, [open, initialName]);

  if (!open) return null;

  const submit = async () => {
    if (!name.trim() || busy) return;
    setBusy(true);
    try {
      await onSave(name.trim());
      onClose();
    } finally {
      setBusy(false);
    }
  };

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{ width: 410, padding: 16, gap: 11 }}
        onClick={(e) => e.stopPropagation()}
      >
        <strong style={{ fontSize: 15 }}>{t("db.saveQueryTitle")}</strong>
        <input
          autoFocus
          className="fs-input"
          placeholder={t("db.queryNamePlaceholder")}
          value={name}
          onChange={(e) => setName(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === "Enter") void submit();
            else if (e.key === "Escape") onClose();
          }}
        />
        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button type="button" className="fs-btn" onClick={onClose}>
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            disabled={!name.trim() || busy}
            onClick={() => void submit()}
          >
            {t("common.save")}
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};

export const SavedQueriesManagerModal: React.FC<{
  open: boolean;
  profileId: string;
  onClose: () => void;
  onOpenQuery: (item: DbSavedQueryItem, inNewTab: boolean) => void;
}> = ({ open, profileId, onClose, onOpenQuery }) => {
  const { t } = useI18n();
  const [items, setItems] = useState<DbSavedQueryItem[]>([]);
  const [search, setSearch] = useState("");
  const [currentOnly, setCurrentOnly] = useState(false);
  const [editingId, setEditingId] = useState<string | null>(null);
  const [editingName, setEditingName] = useState("");

  useEffect(() => {
    if (!open) return;
    void loadSavedQueries().then(setItems);
  }, [open]);

  const filtered = useMemo(() => {
    const q = search.trim().toLowerCase();
    return items.filter((it) => {
      if (currentOnly && it.profileId !== profileId) return false;
      if (!q) return true;
      return (
        it.name.toLowerCase().includes(q) ||
        it.sql.toLowerCase().includes(q) ||
        it.database.toLowerCase().includes(q)
      );
    });
  }, [items, search, currentOnly, profileId]);

  if (!open) return null;

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{ width: 620, maxHeight: "82vh", padding: 16, gap: 10 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <div style={{ display: "flex", alignItems: "center", gap: 7 }}>
            <Bookmark size={15} color="var(--fs-accent)" />
            <strong style={{ fontSize: 15 }}>{t("db.savedQueriesBtn")}</strong>
          </div>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={14} />
          </button>
        </div>

        <div style={{ display: "flex", alignItems: "center", gap: 10 }}>
          <div className="fs-field-box" style={{ flex: 1 }}>
            <Search size={12} color="var(--fs-accent)" />
            <input
              autoFocus
              placeholder={t("db.filterQueriesPlaceholder")}
              value={search}
              onChange={(e) => setSearch(e.target.value)}
            />
          </div>
          <WorkbenchCheckbox
            checked={currentOnly}
            onChange={setCurrentOnly}
            label={t("db.currentConnOnly")}
          />
        </div>

        <div
          style={{
            minHeight: 190,
            maxHeight: 380,
            overflowY: "auto",
            padding: 6,
            borderRadius: 6,
            background: "var(--fs-listing)",
            display: "flex",
            flexDirection: "column",
            gap: 6,
          }}
        >
          {filtered.length === 0 ? (
            <div style={{ padding: 20, color: "var(--fs-muted)", fontSize: 12 }}>
              {t("db.noSavedQueries")}
            </div>
          ) : (
            filtered.map((q) => (
              <div
                key={q.id}
                style={{
                  padding: "8px 10px",
                  borderRadius: 5,
                  background: "var(--fs-surface)",
                  border: "1px solid var(--fs-track)",
                  display: "flex",
                  flexDirection: "column",
                  gap: 5,
                }}
              >
                <div
                  style={{
                    display: "flex",
                    alignItems: "center",
                    gap: 8,
                  }}
                >
                  {editingId === q.id ? (
                    <input
                      autoFocus
                      className="fs-input"
                      style={{ height: 24, flex: 1 }}
                      value={editingName}
                      onChange={(e) => setEditingName(e.target.value)}
                      onKeyDown={async (e) => {
                        if (e.key === "Enter" && editingName.trim()) {
                          const next = await renameSavedQuery(q.id, editingName);
                          setItems(next);
                          setEditingId(null);
                        } else if (e.key === "Escape") {
                          setEditingId(null);
                        }
                      }}
                    />
                  ) : (
                    <strong style={{ fontSize: 12.5, flex: 1 }}>{q.name}</strong>
                  )}
                  <span className="fs-badge fs-badge-selected">
                    {`${q.engine.toUpperCase()}${
                      q.database ? ` · ${q.database}` : ""
                    }`}
                  </span>
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={() => {
                      onOpenQuery(q, false);
                      onClose();
                    }}
                  >
                    {t("db.backfillSql")}
                  </button>
                  <button
                    type="button"
                    className="fs-btn fs-btn-primary compact"
                    onClick={() => {
                      onOpenQuery(q, true);
                      onClose();
                    }}
                  >
                    {t("db.openInNewQuery")}
                  </button>
                  <button
                    type="button"
                    className="fs-btn-icon sm"
                    title={t("db.renameQuery")}
                    onClick={() => {
                      setEditingId(q.id);
                      setEditingName(q.name);
                    }}
                  >
                    <Edit3 size={11} />
                  </button>
                  <button
                    type="button"
                    className="fs-btn-icon sm"
                    title={t("common.delete")}
                    onClick={async () => {
                      const next = await deleteSavedQuery(q.id);
                      setItems(next);
                    }}
                  >
                    <Trash2 size={11} />
                  </button>
                </div>
                <pre
                  className="fs-mono"
                  style={{
                    margin: 0,
                    fontSize: 11,
                    color: "var(--fs-muted)",
                    maxHeight: 54,
                    overflow: "hidden",
                    whiteSpace: "pre-wrap",
                  }}
                >
                  {q.sql}
                </pre>
              </div>
            ))
          )}
        </div>
      </div>
    </div>,
    document.body
  );
};
