import React, { useEffect, useMemo, useState } from "react";
import { createPortal } from "react-dom";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  CheckCircle2,
  Clock,
  Copy,
  FileCode2,
  FolderOpen,
  Search,
  Trash2,
  X,
  XCircle,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { DbQueryHistoryItem, DbRunSqlFileResult } from "../../types";
import { WorkbenchCheckbox } from "../WorkbenchChrome";
import { clearQueryHistory, loadQueryHistory } from "./dbQueryStorage";

export const SqlQueryHistoryModal: React.FC<{
  open: boolean;
  profileId: string;
  onClose: () => void;
  onBackfillSql: (sql: string) => void;
  onStatusMessage: (msg: string) => void;
}> = ({ open, profileId, onClose, onBackfillSql, onStatusMessage }) => {
  const { t } = useI18n();
  const [items, setItems] = useState<DbQueryHistoryItem[]>([]);
  const [search, setSearch] = useState("");
  const [currentOnly, setCurrentOnly] = useState(false);

  useEffect(() => {
    if (!open) return;
    void loadQueryHistory().then(setItems);
  }, [open]);

  const filtered = useMemo(() => {
    const q = search.trim().toLowerCase();
    return items.filter((it) => {
      if (currentOnly && it.profileId !== profileId) return false;
      if (!q) return true;
      return (
        it.sql.toLowerCase().includes(q) ||
        it.database.toLowerCase().includes(q) ||
        it.profileName.toLowerCase().includes(q)
      );
    });
  }, [items, search, currentOnly, profileId]);

  if (!open) return null;

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{ width: 660, maxHeight: "84vh", padding: 16, gap: 10 }}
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
            <Clock size={15} color="var(--fs-accent)" />
            <strong style={{ fontSize: 15 }}>
              {`${t("db.queryHistoryBtn")} (${items.length}/300)`}
            </strong>
          </div>
          <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
            {items.length > 0 && (
              <button
                type="button"
                className="fs-btn compact"
                onClick={async () => {
                  await clearQueryHistory();
                  setItems([]);
                }}
              >
                <Trash2 size={11} />
                <span>{t("db.clearHistory")}</span>
              </button>
            )}
            <button type="button" className="fs-btn-icon sm" onClick={onClose}>
              <X size={14} />
            </button>
          </div>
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
            minHeight: 200,
            maxHeight: 400,
            overflowY: "auto",
            padding: 6,
            borderRadius: 6,
            background: "var(--fs-listing)",
            display: "flex",
            flexDirection: "column",
            gap: 5,
          }}
        >
          {filtered.length === 0 ? (
            <div style={{ padding: 20, color: "var(--fs-muted)", fontSize: 12 }}>
              {t("db.noQueryHistory")}
            </div>
          ) : (
            filtered.map((h) => (
              <div
                key={h.id}
                style={{
                  padding: "7px 10px",
                  borderRadius: 5,
                  background: "var(--fs-surface)",
                  border: "1px solid var(--fs-track)",
                  display: "flex",
                  flexDirection: "column",
                  gap: 4,
                }}
              >
                <div
                  style={{
                    display: "flex",
                    alignItems: "center",
                    gap: 8,
                    fontSize: 11,
                  }}
                >
                  {h.status === "ok" ? (
                    <CheckCircle2 size={12} color="var(--fs-good)" />
                  ) : (
                    <XCircle size={12} color="var(--fs-error)" />
                  )}
                  <span className="fs-mono" style={{ color: "var(--fs-muted)" }}>
                    {new Date(h.timestamp).toLocaleString()}
                  </span>
                  <span className="fs-badge fs-badge-info">
                    {`${h.profileName}${h.database ? ` / ${h.database}` : ""}`}
                  </span>
                  <span className="fs-mono" style={{ color: "var(--fs-muted)" }}>
                    {`${h.elapsedMs} ms`}
                  </span>
                  <div style={{ flex: 1 }} />
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={async () => {
                      await writeText(h.sql);
                      onStatusMessage(t("common.copied"));
                    }}
                  >
                    <Copy size={10} />
                  </button>
                  <button
                    type="button"
                    className="fs-btn fs-btn-primary compact"
                    onClick={() => {
                      onBackfillSql(h.sql);
                      onClose();
                    }}
                  >
                    {t("db.backfillSql")}
                  </button>
                </div>
                <pre
                  className="fs-mono"
                  style={{
                    margin: 0,
                    fontSize: 11.5,
                    whiteSpace: "pre-wrap",
                    wordBreak: "break-word",
                    userSelect: "text",
                  }}
                >
                  {h.sql}
                </pre>
                {h.errorMsg && (
                  <div style={{ fontSize: 11, color: "var(--fs-error)" }}>
                    {h.errorMsg}
                  </div>
                )}
              </div>
            ))
          )}
        </div>
      </div>
    </div>,
    document.body
  );
};

export const RunSqlFileModal: React.FC<{
  open: boolean;
  sessionId: number;
  readOnlyLocked: boolean;
  onClose: () => void;
  onCompleted: () => Promise<void>;
}> = ({ open, sessionId, readOnlyLocked, onClose, onCompleted }) => {
  const { t } = useI18n();
  const [filePath, setFilePath] = useState("");
  const [continueOnError, setContinueOnError] = useState(true);
  const [busy, setBusy] = useState(false);
  const [result, setResult] = useState<DbRunSqlFileResult | null>(null);
  const [err, setErr] = useState<string | null>(null);

  if (!open) return null;

  const handleRun = async () => {
    if (readOnlyLocked) {
      setErr(t("db.readOnlyInterceptMsg"));
      return;
    }
    if (!filePath.trim()) return;
    setBusy(true);
    setErr(null);
    setResult(null);
    try {
      const res = await Backend.dbRunSqlFile({
        sessionId,
        filePath: filePath.trim(),
        continueOnError,
      });
      setResult(res);
      await onCompleted();
    } catch (e) {
      setErr(String(e));
    } finally {
      setBusy(false);
    }
  };

  return createPortal(
    <div className="fs-modal-backdrop" onClick={() => !busy && onClose()}>
      <div
        className="fs-modal"
        style={{ width: 520, padding: 16, gap: 11 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          <FileCode2 size={15} color="var(--fs-accent)" />
          <strong style={{ fontSize: 15 }}>{t("db.runSqlFileTitle")}</strong>
        </div>

        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          <button
            type="button"
            className="fs-btn compact"
            disabled={busy}
            onClick={async () => {
              const p = await openFileDialog({
                multiple: false,
                filters: [{ name: "SQL", extensions: ["sql", "txt"] }],
              });
              if (typeof p === "string") {
                setFilePath(p);
                setResult(null);
                setErr(null);
              }
            }}
          >
            <FolderOpen size={12} />
            <span>{t("db.runSqlFilePick")}</span>
          </button>
          <span
            className="fs-mono"
            style={{
              flex: 1,
              fontSize: 11,
              color: filePath ? "var(--fs-ink)" : "var(--fs-muted)",
              overflow: "hidden",
              textOverflow: "ellipsis",
              whiteSpace: "nowrap",
            }}
          >
            {filePath ? filePath.split(/[\\/]/).pop() : t("未选择文件")}
          </span>
        </div>

        <WorkbenchCheckbox
          checked={continueOnError}
          onChange={setContinueOnError}
          label={t("db.continueOnError")}
        />

        {busy && (
          <>
            <div style={{ fontSize: 11.5, color: "var(--fs-accent)" }}>
              {t("db.runSqlFileRunning")}
            </div>
            <div className="fs-activity-line" />
          </>
        )}

        {result && (
          <div
            style={{
              padding: 10,
              borderRadius: 6,
              background: "var(--fs-listing)",
              border: "1px solid var(--fs-track)",
              display: "flex",
              flexDirection: "column",
              gap: 6,
            }}
          >
            <div
              style={{
                fontSize: 12,
                fontWeight: 600,
                color: result.failed > 0 ? "var(--fs-warning)" : "var(--fs-good)",
              }}
            >
              {t(
                "db.runSqlFileSummary",
                result.totalStatements,
                result.succeeded,
                result.failed,
                result.durationMs
              )}
            </div>
            {result.errors.length > 0 && (
              <pre
                className="fs-mono"
                style={{
                  margin: 0,
                  maxHeight: 160,
                  overflow: "auto",
                  fontSize: 11,
                  color: "var(--fs-error)",
                  whiteSpace: "pre-wrap",
                }}
              >
                {result.errors.join("\n")}
              </pre>
            )}
          </div>
        )}

        {err && (
          <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>{err}</div>
        )}

        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button
            type="button"
            className="fs-btn"
            disabled={busy}
            onClick={onClose}
          >
            {t("common.close")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            disabled={busy || !filePath.trim()}
            onClick={() => void handleRun()}
          >
            {t("db.runSqlFileStart")}
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};
