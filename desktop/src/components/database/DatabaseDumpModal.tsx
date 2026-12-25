import React, { useEffect, useState } from "react";
import { createPortal } from "react-dom";
import { save as saveFileDialog } from "@tauri-apps/plugin-dialog";
import { Download, X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { DbObjectEntry, DbSessionSummary } from "../../types";
import { WorkbenchCheckbox, WorkbenchSwitch } from "../common/WorkbenchControls";

export const DatabaseDumpModal: React.FC<{
  open: boolean;
  profileId: string;
  session: DbSessionSummary;
  objects: DbObjectEntry[];
  onClose: () => void;
  onStatusMessage: (msg: string) => void;
}> = ({ open, profileId, session, objects, onClose, onStatusMessage }) => {
  const { t } = useI18n();
  const tables = objects.filter(
    (o) => !o.objectType.toUpperCase().includes("VIEW")
  );
  const [selected, setSelected] = useState<Record<string, boolean>>({});
  const [includeDrop, setIncludeDrop] = useState(true);
  const [includeData, setIncludeData] = useState(true);
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  useEffect(() => {
    if (!open) return;
    const init: Record<string, boolean> = {};
    for (const tbl of tables) init[tbl.name] = true;
    setSelected(init);
    setErr(null);
  }, [open, objects.length]);

  if (!open) return null;

  const chosenTables = tables
    .filter((tbl) => selected[tbl.name])
    .map((tbl) => tbl.name);

  const handleDump = async () => {
    if (chosenTables.length === 0 || busy) return;
    const outPath = await saveFileDialog({
      defaultPath: `${session.database || "database"}-dump.sql`,
      filters: [{ name: "SQL Dump", extensions: ["sql"] }],
    });
    if (!outPath) return;

    setBusy(true);
    setErr(null);
    try {
      const res = await Backend.dbDumpDatabase({
        profileId,
        sessionId: session.sessionId,
        database: session.database || "",
        schema: tables[0]?.schema || null,
        tables: chosenTables,
        includeDrop,
        includeData,
        outputPath: outPath,
      });
      onStatusMessage(
        `${t("db.dumpTitle")}: ${res.tablesExported} tables (${res.rowsExported} rows)`
      );
      onClose();
    } catch (e) {
      setErr(String(e));
    } finally {
      setBusy(false);
    }
  };

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{
          width: 490,
          padding: 16,
          display: "flex",
          flexDirection: "column",
          gap: 11,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <strong style={{ fontSize: 15 }}>{t("db.dumpTitle")}</strong>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={14} />
          </button>
        </div>

        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            fontSize: 11.5,
          }}
        >
          <WorkbenchCheckbox
            checked={
              tables.length > 0 && chosenTables.length === tables.length
            }
            onChange={(next) => {
              const all: Record<string, boolean> = {};
              for (const tbl of tables) all[tbl.name] = next;
              setSelected(all);
            }}
            label={`${t("全选")} (${chosenTables.length}/${tables.length})`}
          />
          <span className="fs-mono" style={{ color: "var(--fs-muted)" }}>
            {session.database}
          </span>
        </div>

        <div
          style={{
            maxHeight: 220,
            overflowY: "auto",
            padding: 8,
            borderRadius: 6,
            background: "var(--fs-listing)",
            display: "grid",
            gridTemplateColumns: "1fr 1fr",
            gap: 6,
          }}
        >
          {tables.map((tbl) => (
            <WorkbenchCheckbox
              key={tbl.name}
              checked={Boolean(selected[tbl.name])}
              onChange={(next) =>
                setSelected((prev) => ({ ...prev, [tbl.name]: next }))
              }
              label={tbl.name}
            />
          ))}
        </div>

        <div
          style={{
            padding: "8px 10px",
            borderRadius: 6,
            background: "var(--fs-listing)",
            display: "flex",
            flexDirection: "column",
            gap: 7,
            fontSize: 12,
          }}
        >
          <WorkbenchSwitch
            checked={includeDrop}
            onChange={setIncludeDrop}
            label={t("db.dumpIncludeDrop")}
          />
          <WorkbenchSwitch
            checked={includeData}
            onChange={setIncludeData}
            label={t("db.dumpIncludeData")}
          />
        </div>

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
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            disabled={busy || chosenTables.length === 0}
            onClick={() => void handleDump()}
          >
            <Download size={12} />
            <span>{busy ? t("处理中…") : t("db.dumpStartBtn")}</span>
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};
