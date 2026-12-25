import React, { useEffect, useState } from "react";
import {
  open as openFileDialog,
  save as saveFileDialog,
} from "@tauri-apps/plugin-dialog";
import {
  Download,
  FileSpreadsheet,
  FolderPlus,
  GitMerge,
  Loader2,
  Play,
  Server,
  Trash2,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { FileSqlQueryResult, WorkspaceTab } from "../../types";
import { SyntaxCodeEditor } from "../chrome/SyntaxCodeEditor";
import { FileSqlSftpPullModal } from "./FileSqlSftpPullModal";

export const FileSqlWorkbenchPane: React.FC<{
  initialFiles?: string[];
  activeSshTabs?: WorkspaceTab[];
  onChangeFiles?: (paths: string[]) => void;
  onToast: (msg: string) => void;
}> = ({ initialFiles = [], activeSshTabs = [], onChangeFiles, onToast }) => {
  const { t } = useI18n();
  const [files, setFiles] = useState<string[]>(initialFiles);
  const [sql, setSql] = useState<string>("SELECT * FROM file_1 LIMIT 100;");
  const [busy, setBusy] = useState(false);
  const [result, setResult] = useState<FileSqlQueryResult | null>(null);
  const [err, setErr] = useState<string | null>(null);
  const [dragOver, setDragOver] = useState(false);
  const [sftpModalOpen, setSftpModalOpen] = useState(false);

  useEffect(() => {
    if (initialFiles.length > 0 && files.length === 0) {
      setFiles(initialFiles);
    }
  }, [initialFiles, files.length]);

  const appendFiles = (incoming: string[]) => {
    const merged = Array.from(new Set([...files, ...incoming.filter(Boolean)]));
    setFiles(merged);
    onChangeFiles?.(merged);
  };

  const runQuery = async (overrideFiles?: string[], overrideSql?: string) => {
    const targetFiles = overrideFiles || files;
    const targetSql = (overrideSql || sql).trim();
    if (targetFiles.length === 0 || !targetSql) return;
    setBusy(true);
    setErr(null);
    try {
      const res = await Backend.filesqlQuery({
        filePaths: targetFiles,
        sql: targetSql,
        limit: 1000,
      });
      setResult(res);
    } catch (e) {
      setErr(String(e));
    } finally {
      setBusy(false);
    }
  };

  const exportResult = async (fmt: "csv" | "json") => {
    if (!result) return;
    const out = await saveFileDialog({
      defaultPath: `filesql_result.${fmt}`,
    });
    if (!out) return;
    if (fmt === "json") {
      const objs = result.rows.map((r) =>
        Object.fromEntries(result.columns.map((c, idx) => [c, r[idx]]))
      );
      await Backend.writeLocalTextFile(out, JSON.stringify(objs, null, 2));
    } else {
      const esc = (v: unknown) => {
        const s = v === null || v === undefined ? "" : String(v);
        return /[",\n]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
      };
      const csv = [
        result.columns.map(esc).join(","),
        ...result.rows.map((r) => r.map(esc).join(",")),
      ].join("\n");
      await Backend.writeLocalTextFile(out, csv);
    }
    onToast(out);
  };

  return (
    <div
      style={{
        flex: 1,
        minWidth: 0,
        minHeight: 0,
        display: "flex",
        flexDirection: "column",
        background: "var(--fs-surface)",
      }}
      onDragOver={(e) => {
        e.preventDefault();
        setDragOver(true);
      }}
      onDragLeave={() => setDragOver(false)}
      onDrop={(e) => {
        e.preventDefault();
        setDragOver(false);
        const dropped: string[] = [];
        for (const f of Array.from(e.dataTransfer.files || [])) {
          const anyFile = f as File & { path?: string };
          if (anyFile.path) dropped.push(anyFile.path);
        }
        if (dropped.length > 0) appendFiles(dropped);
      }}
    >
      {/* Header */}
      <div
        style={{
          padding: "8px 12px",
          borderBottom: "1px solid var(--fs-track)",
          display: "flex",
          alignItems: "center",
          gap: 8,
        }}
      >
        <FileSpreadsheet size={15} color="var(--fs-accent)" />
        <div>
          <strong style={{ fontSize: 12.5 }}>{t("filesql.title")}</strong>
          <div style={{ fontSize: 10.5, color: "var(--fs-muted)" }}>
            {t("filesql.subtitle")}
          </div>
        </div>
        <div style={{ flex: 1 }} />
        <button
          type="button"
          className="fs-btn compact"
          onClick={async () => {
            const picked = await openFileDialog({
              multiple: true,
              filters: [
                {
                  name: "Data Files (Parquet / CSV / TSV / JSONL)",
                  extensions: ["parquet", "csv", "tsv", "jsonl", "ndjson", "json"],
                },
              ],
            });
            if (Array.isArray(picked)) appendFiles(picked);
            else if (typeof picked === "string") appendFiles([picked]);
          }}
        >
          <FolderPlus size={12} />
          <span>{t("filesql.addFilesBtn")}</span>
        </button>
        <button
          type="button"
          className="fs-btn compact"
          onClick={() => setSftpModalOpen(true)}
        >
          <Server size={12} />
          <span>{t("filesql.importSftpBtn")}</span>
        </button>
        {files.length >= 2 && (
          <button
            type="button"
            className="fs-btn compact"
            onClick={() =>
              setSql(
                "SELECT a.*, b.*\nFROM file_1 AS a\nJOIN file_2 AS b ON a.id = b.id\nLIMIT 100;"
              )
            }
          >
            <GitMerge size={12} />
            <span>{t("filesql.joinTemplateBtn")}</span>
          </button>
        )}
        <button
          type="button"
          className="fs-btn fs-btn-primary compact"
          disabled={busy || files.length === 0}
          onClick={() => void runQuery()}
        >
          {busy ? <Loader2 size={12} className="fs-spin" /> : <Play size={12} />}
          <span>{t("filesql.runQueryBtn")}</span>
        </button>
      </div>

      {/* Mounted Files Pill Strip / Drop Zone */}
      <div
        style={{
          padding: "7px 12px",
          borderBottom: "1px solid var(--fs-track)",
          background: dragOver ? "rgba(184, 167, 217, 0.14)" : "var(--fs-listing)",
          display: "flex",
          alignItems: "center",
          gap: 6,
          flexWrap: "wrap",
        }}
      >
        <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t("filesql.mappedTables")}:
        </span>
        {files.length === 0 ? (
          <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {t("filesql.dropHint")}
          </span>
        ) : (
          files.map((fp, idx) => {
            const alias = `file_${idx + 1}`;
            const base = fp.split(/[\\/]/).pop() || fp;
            const meta = result?.tables?.find((tb) => tb.alias === alias);
            return (
              <span
                key={fp}
                className="fs-mono"
                style={{
                  display: "inline-flex",
                  alignItems: "center",
                  gap: 5,
                  padding: "2px 8px",
                  borderRadius: 4,
                  background: "var(--fs-surface)",
                  border: "1px solid var(--fs-edge)",
                  fontSize: 11,
                }}
                title={
                  meta
                    ? meta.columns.map((c) => `${c.name}: ${c.dataType}`).join(", ")
                    : fp
                }
              >
                <strong style={{ color: "var(--fs-accent)" }}>{alias}</strong>
                <span>← {base}</span>
                <button
                  type="button"
                  className="fs-btn-icon sm"
                  style={{ width: 16, height: 16 }}
                  onClick={() => {
                    const next = files.filter((_, i) => i !== idx);
                    setFiles(next);
                    onChangeFiles?.(next);
                  }}
                >
                  <Trash2 size={10} />
                </button>
              </span>
            );
          })
        )}
      </div>

      {/* SQL Editor */}
      <div style={{ padding: 8, borderBottom: "1px solid var(--fs-track)" }}>
        <SyntaxCodeEditor
          language="sql"
          minHeight={96}
          maxHeight={160}
          value={sql}
          onChange={setSql}
        />
      </div>

      {err && (
        <div style={{ padding: "6px 12px", color: "var(--fs-error)", fontSize: 11.5 }}>
          {err}
        </div>
      )}

      {/* Results Grid */}
      <div style={{ flex: 1, minHeight: 0, display: "flex", flexDirection: "column" }}>
        {result && (
          <div
            style={{
              padding: "4px 10px",
              borderBottom: "1px solid var(--fs-track)",
              display: "flex",
              alignItems: "center",
              gap: 8,
              fontSize: 11,
              color: "var(--fs-muted)",
            }}
          >
            <span>
              {result.rows.length} rows · {result.elapsedMs} ms
            </span>
            <div style={{ flex: 1 }} />
            <button
              type="button"
              className="fs-btn compact"
              onClick={() => void exportResult("csv")}
            >
              <Download size={11} />
              <span>{t("filesql.exportCsvBtn")}</span>
            </button>
            <button
              type="button"
              className="fs-btn compact"
              onClick={() => void exportResult("json")}
            >
              <Download size={11} />
              <span>{t("filesql.exportJsonBtn")}</span>
            </button>
          </div>
        )}

        <div style={{ flex: 1, minHeight: 0, overflow: "auto" }}>
          {result ? (
            <table className="fs-grid-table">
              <thead>
                <tr>
                  <th>#</th>
                  {result.columns.map((c) => (
                    <th key={c} className="fs-mono">
                      {c}
                    </th>
                  ))}
                </tr>
              </thead>
              <tbody>
                {result.rows.map((row, rIdx) => (
                  <tr key={rIdx}>
                    <td className="fs-mono" style={{ color: "var(--fs-muted)" }}>
                      {rIdx + 1}
                    </td>
                    {row.map((cell, cIdx) => (
                      <td key={cIdx} className="fs-mono">
                        {cell === null ? (
                          <span style={{ color: "var(--fs-muted)" }}>NULL</span>
                        ) : (
                          String(cell)
                        )}
                      </td>
                    ))}
                  </tr>
                ))}
              </tbody>
            </table>
          ) : (
            <div
              style={{
                height: "100%",
                display: "flex",
                alignItems: "center",
                justifyContent: "center",
                color: "var(--fs-muted)",
                fontSize: 12,
              }}
            >
              {t("filesql.dropHint")}
            </div>
          )}
        </div>
      </div>

      <FileSqlSftpPullModal
        open={sftpModalOpen}
        activeSshTabs={activeSshTabs}
        onPulledFile={(localTmp) => appendFiles([localTmp])}
        onError={setErr}
        onClose={() => setSftpModalOpen(false)}
      />
    </div>
  );
};
