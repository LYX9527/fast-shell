import React, { useState } from "react";
import { createPortal } from "react-dom";
import {
  open as openFileDialog,
  save as saveFileDialog,
} from "@tauri-apps/plugin-dialog";
import { ArrowDownToLine, ArrowUpToLine, FolderOpen } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import { formatBytesHuman } from "../terminal/sftpTransferQueue";
import {
  WorkbenchCheckbox,
  WorkbenchDropdown,
  WorkbenchSegmented,
} from "../WorkbenchChrome";

export type DbExportWizardTarget =
  | {
      kind: "table";
      schema: string;
      tableName: string;
    }
  | {
      kind: "sql";
      sql: string;
      defaultName?: string;
    };

export const DatabaseExportModal: React.FC<{
  sessionId: number;
  target: DbExportWizardTarget | null;
  onClose: () => void;
  onStatusMessage: (msg: string) => void;
}> = ({ sessionId, target, onClose, onStatusMessage }) => {
  const { t } = useI18n();
  const [format, setFormat] = useState<
    "csv" | "xlsx" | "json" | "ndjson" | "sql"
  >("csv");
  const [maxRowsText, setMaxRowsText] = useState("0");
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  if (!target) return null;

  const baseFileName =
    target.kind === "table"
      ? target.tableName
      : target.defaultName || `query_export_${Date.now()}`;

  const handleExport = async () => {
    setErr(null);
    const ext = format === "ndjson" ? "ndjson" : format;
    const destPath = await saveFileDialog({
      defaultPath: `${baseFileName}.${ext}`,
      filters: [{ name: format.toUpperCase(), extensions: [ext] }],
    });
    if (!destPath) return;

    setBusy(true);
    try {
      const parsedMax = Number(maxRowsText);
      const maxRows =
        Number.isFinite(parsedMax) && parsedMax > 0
          ? Math.floor(parsedMax)
          : null;
      const res = await Backend.dbExportData({
        sessionId,
        destPath,
        format,
        tableSchema: target.kind === "table" ? target.schema : null,
        tableName: target.kind === "table" ? target.tableName : null,
        sql: target.kind === "sql" ? target.sql : null,
        maxRows,
      });
      onStatusMessage(
        t(
          "db.exportDoneToast",
          res.rowsExported,
          formatBytesHuman(res.bytesWritten)
        )
      );
      onClose();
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
        style={{ width: 450, padding: 16, gap: 12 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          <ArrowDownToLine size={15} color="var(--fs-accent)" />
          <strong style={{ fontSize: 15 }}>{t("db.exportWizardTitle")}</strong>
        </div>

        <div className="fs-mono" style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
          {target.kind === "table"
            ? `${target.schema ? `${target.schema}.` : ""}${target.tableName}`
            : target.sql.slice(0, 120)}
        </div>

        <div style={{ display: "flex", flexDirection: "column", gap: 5 }}>
          <span style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
            {t("db.exportFormat")}
          </span>
          <WorkbenchDropdown
            value={format}
            onChange={(v) => setFormat(v)}
            choices={[
              { value: "csv", label: "CSV (.csv)" },
              { value: "xlsx", label: "Excel (.xlsx)" },
              { value: "json", label: "JSON (.json)" },
              { value: "ndjson", label: "NDJSON / JSON Lines (.ndjson)" },
              { value: "sql", label: "SQL INSERT (.sql)" },
            ]}
          />
        </div>

        <div style={{ display: "flex", flexDirection: "column", gap: 5 }}>
          <span style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
            {t("db.exportMaxRows")}
          </span>
          <input
            className="fs-input fs-mono"
            value={maxRowsText}
            onChange={(e) => setMaxRowsText(e.target.value)}
            placeholder="0"
          />
        </div>

        {busy && <div className="fs-activity-line" />}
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
            disabled={busy}
            onClick={() => void handleExport()}
          >
            {t("db.exportStartBtn")}
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};

export const DatabaseImportModal: React.FC<{
  open: boolean;
  sessionId: number;
  schema: string;
  tableName: string;
  onClose: () => void;
  onImported: () => Promise<void>;
  onStatusMessage: (msg: string) => void;
}> = ({
  open,
  sessionId,
  schema,
  tableName,
  onClose,
  onImported,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [format, setFormat] = useState<"csv" | "json">("csv");
  const [filePath, setFilePath] = useState("");
  const [hasHeader, setHasHeader] = useState(true);
  const [nullTokensRaw, setNullTokensRaw] = useState("NULL, \\N");
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  if (!open) return null;

  const pickFile = async () => {
    const picked = await openFileDialog({
      multiple: false,
      filters: [
        {
          name: format === "csv" ? "CSV" : "JSON",
          extensions: format === "csv" ? ["csv", "tsv", "txt"] : ["json", "ndjson"],
        },
      ],
    });
    if (typeof picked === "string") {
      setFilePath(picked);
      if (picked.toLowerCase().endsWith(".json")) setFormat("json");
      else if (picked.toLowerCase().endsWith(".csv")) setFormat("csv");
    }
  };

  const handleImport = async () => {
    if (!filePath.trim()) return;
    setBusy(true);
    setErr(null);
    try {
      const nullTokens = nullTokensRaw
        .split(",")
        .map((s) => s.trim())
        .filter((s) => s.length > 0);
      const res = await Backend.dbImportData({
        sessionId,
        filePath: filePath.trim(),
        format,
        schema,
        table: tableName,
        hasHeader: format === "csv" ? hasHeader : false,
        nullTokens,
      });
      onStatusMessage(t("db.importDoneToast", res.rowsImported));
      await onImported();
      onClose();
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
        style={{ width: 460, padding: 16, gap: 12 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          <ArrowUpToLine size={15} color="var(--fs-accent)" />
          <strong style={{ fontSize: 15 }}>{t("db.importWizardTitle")}</strong>
        </div>

        <div className="fs-mono" style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
          {`${schema ? `${schema}.` : ""}${tableName}`}
        </div>

        <div style={{ display: "flex", flexDirection: "column", gap: 5 }}>
          <span style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
            {t("db.importFormat")}
          </span>
          <WorkbenchSegmented
            value={format}
            onChange={(v) => setFormat(v)}
            items={[
              { value: "csv", label: "CSV" },
              { value: "json", label: "JSON" },
            ]}
          />
        </div>

        <div style={{ display: "flex", gap: 8, alignItems: "center" }}>
          <button
            type="button"
            className="fs-btn compact"
            disabled={busy}
            onClick={() => void pickFile()}
          >
            <FolderOpen size={12} />
            <span>{t("db.importPickFile")}</span>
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

        {format === "csv" && (
          <>
            <WorkbenchCheckbox
              checked={hasHeader}
              onChange={setHasHeader}
              label={t("db.importCsvHeader")}
            />
            <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
              <span style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
                {t("db.importNullTokens")}
              </span>
              <input
                className="fs-input fs-mono"
                value={nullTokensRaw}
                onChange={(e) => setNullTokensRaw(e.target.value)}
              />
            </div>
          </>
        )}

        {busy && <div className="fs-activity-line" />}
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
            disabled={busy || !filePath.trim()}
            onClick={() => void handleImport()}
          >
            {t("db.importStartBtn")}
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};
