import React, { useCallback, useEffect, useRef, useState } from "react";
import {
  open as openFileDialog,
  save as saveFileDialog,
} from "@tauri-apps/plugin-dialog";
import {
  Cloud,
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
import type {
  ConnectionProfile,
  FileSqlQueryResult,
  FileSqlTableMeta,
  WorkspaceTab,
} from "../../types";
import { SyntaxCodeEditor } from "../chrome/SyntaxCodeEditor";
import { FileSqlS3PullModal } from "./FileSqlS3PullModal";
import { FileSqlSftpPullModal } from "./FileSqlSftpPullModal";
import {
  callFederatedSqlOp,
  DEFAULT_FEDERATED_SESSION_ID,
  FEDERATED_SQL_UPDATED_EVENT,
  queryFederatedDuckSession,
} from "./federatedSqlBus";

export const FileSqlWorkbenchPane: React.FC<{
  sessionId?: string;
  initialFiles?: string[];
  activeSshTabs?: WorkspaceTab[];
  s3Profiles?: ConnectionProfile[];
  onChangeFiles?: (paths: string[]) => void;
  onToast: (msg: string) => void;
}> = ({
  sessionId = DEFAULT_FEDERATED_SESSION_ID,
  initialFiles = [],
  activeSshTabs = [],
  s3Profiles = [],
  onChangeFiles,
  onToast,
}) => {
  const { t } = useI18n();
  const [tables, setTables] = useState<FileSqlTableMeta[]>([]);
  const [sql, setSql] = useState<string>("SELECT * FROM file_1 LIMIT 100;");
  const [busy, setBusy] = useState(false);
  const [result, setResult] = useState<FileSqlQueryResult | null>(null);
  const [err, setErr] = useState<string | null>(null);
  const [dragOver, setDragOver] = useState(false);
  const [sftpModalOpen, setSftpModalOpen] = useState(false);
  const [s3ModalOpen, setS3ModalOpen] = useState(false);
  const mountedInitialRef = useRef<Set<string>>(new Set());

  const refreshTables = useCallback(async () => {
    try {
      const list = await callFederatedSqlOp<FileSqlTableMeta[]>({
        op: "listTables",
        sessionId,
      });
      setTables(list);
      return list;
    } catch (e) {
      setErr(String(e));
      return [];
    }
  }, [sessionId]);

  const runQuery = useCallback(
    async (overrideSql?: string) => {
      const targetSql = (overrideSql ?? sql).trim();
      if (!targetSql) return;
      setBusy(true);
      setErr(null);
      try {
        const res = await queryFederatedDuckSession({
          sessionId,
          sql: targetSql,
          maxRows: 5000,
        });
        setResult(res);
        if (res.tables) setTables(res.tables);
      } catch (e) {
        setErr(String(e));
      } finally {
        setBusy(false);
      }
    },
    [sessionId, sql]
  );

  const mountLocalFiles = useCallback(
    async (paths: string[], sourceKind: "local" | "sftp" = "local") => {
      const valid = paths.map((p) => p.trim()).filter(Boolean);
      if (valid.length === 0) return;
      setBusy(true);
      setErr(null);
      try {
        let lastMeta: FileSqlTableMeta | null = null;
        for (const p of valid) {
          lastMeta = await callFederatedSqlOp<FileSqlTableMeta>({
            op: "mountFile",
            sessionId,
            path: p,
            sourceKind,
          });
        }
        const list = await refreshTables();
        const localPaths = list
          .filter((tb) => tb.sourceKind === "local" || tb.sourceKind === "sftp")
          .map((tb) => tb.filePath);
        onChangeFiles?.(localPaths);
        if (lastMeta) {
          const previewSql = `SELECT * FROM "${lastMeta.alias}" LIMIT 200;`;
          setSql(previewSql);
          const res = await queryFederatedDuckSession({
            sessionId,
            sql: previewSql,
            maxRows: 5000,
          });
          setResult(res);
          if (res.tables) setTables(res.tables);
        }
      } catch (e) {
        setErr(String(e));
      } finally {
        setBusy(false);
      }
    },
    [sessionId, refreshTables, onChangeFiles]
  );

  // Sync existing session tables on mount and release session when tab is closed
  useEffect(() => {
    void refreshTables().then((existing) => {
      if (existing.length > 0 && !result) {
        const first = existing[existing.length - 1];
        const autoSql = `SELECT * FROM "${first.alias}" LIMIT 200;`;
        setSql(autoSql);
        void runQuery(autoSql);
      }
    });
    return () => {
      void callFederatedSqlOp({ op: "closeSession", sessionId }).catch(() => {});
    };
  }, [sessionId]);

  // Mount any initial files passed when opening tab from SFTP or file association
  useEffect(() => {
    const fresh = initialFiles.filter(
      (fp) => fp && !mountedInitialRef.current.has(fp)
    );
    if (fresh.length > 0) {
      for (const fp of fresh) mountedInitialRef.current.add(fp);
      void mountLocalFiles(fresh, "local");
    }
  }, [initialFiles, mountLocalFiles]);

  // Live updates when user mounts S3 / API / DB / Mongo datasets from another pane!
  useEffect(() => {
    const onFederatedUpdated = (ev: Event) => {
      const mounted = (ev as CustomEvent).detail as FileSqlTableMeta | undefined;
      void refreshTables().then(() => {
        if (mounted?.alias) {
          const previewSql = `SELECT * FROM "${mounted.alias}" LIMIT 200;`;
          setSql(previewSql);
          void runQuery(previewSql);
        }
      });
    };
    window.addEventListener(FEDERATED_SQL_UPDATED_EVENT, onFederatedUpdated);
    return () =>
      window.removeEventListener(
        FEDERATED_SQL_UPDATED_EVENT,
        onFederatedUpdated
      );
  }, [refreshTables, runQuery]);

  const switchExcelSheet = async (tb: FileSqlTableMeta, sheetName: string) => {
    setBusy(true);
    setErr(null);
    try {
      const meta = await callFederatedSqlOp<FileSqlTableMeta>({
        op: "mountFile",
        sessionId,
        path: tb.filePath,
        preferredAlias: tb.alias,
        sourceKind: tb.sourceKind || "local",
        displaySource: tb.displaySource || null,
        sheetName,
      });
      await refreshTables();
      const previewSql = `SELECT * FROM "${meta.alias}" LIMIT 200;`;
      setSql(previewSql);
      await runQuery(previewSql);
    } catch (e) {
      setErr(String(e));
    } finally {
      setBusy(false);
    }
  };

  const insertCrossJoinTemplate = () => {
    if (tables.length < 2) return;
    const a = tables[0];
    const b = tables[1];
    const aCols = a.columns.map((c) => c.name);
    const bCols = b.columns.map((c) => c.name);
    const shared = bCols.find((bc) =>
      aCols.some((ac) => ac.toLowerCase() === bc.toLowerCase())
    );
    const leftKey = shared || aCols[0] || "id";
    const rightKey = shared || bCols[0] || "id";
    const lines = [
      "SELECT a.*, b.*",
      `FROM "${a.alias}" AS a`,
      `JOIN "${b.alias}" AS b ON a."${leftKey}" = b."${rightKey}"`,
    ];
    if (tables.length >= 3) {
      const c = tables[2];
      const cCols = c.columns.map((x) => x.name);
      const cKey =
        cCols.find((cc) =>
          aCols.some((ac) => ac.toLowerCase() === cc.toLowerCase())
        ) ||
        cCols[0] ||
        "id";
      lines.push(`LEFT JOIN "${c.alias}" AS c ON a."${cKey}" = c."${cKey}"`);
    }
    lines.push("LIMIT 200;");
    setSql(lines.join("\n"));
  };

  const exportResult = async (fmt: "csv" | "json") => {
    if (!result) return;
    const out = await saveFileDialog({
      defaultPath: `federated_duckdb_result.${fmt}`,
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

  const badgeLabelForKind = (kind?: string) => {
    switch ((kind || "local").toLowerCase()) {
      case "s3":
        return "S3/OSS";
      case "sftp":
        return "SFTP";
      case "api":
        return "API";
      case "db":
        return "DB";
      default:
        return "LOCAL";
    }
  };

  const isTruncated = Boolean(result?.resultTruncated ?? result?.truncated);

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
        if (dropped.length > 0) void mountLocalFiles(dropped, "local");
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
          <strong style={{ fontSize: 12.5 }}>
            {t("filesql.title")} · DuckDB
          </strong>
          <div style={{ fontSize: 10.5, color: "var(--fs-muted)" }}>
            Parquet (ZSTD/LZ4) · Excel (.xlsx/.xls) · CSV/JSONL · S3/OSS · API · DB 跨源联邦 JOIN（零截断精确聚合）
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
                  name: "Data & Excel Files (Parquet / Excel / CSV / TSV / JSONL)",
                  extensions: [
                    "parquet",
                    "pq",
                    "xlsx",
                    "xls",
                    "xlsb",
                    "ods",
                    "csv",
                    "tsv",
                    "jsonl",
                    "ndjson",
                    "json",
                  ],
                },
              ],
            });
            if (Array.isArray(picked)) void mountLocalFiles(picked, "local");
            else if (typeof picked === "string")
              void mountLocalFiles([picked], "local");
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
        <button
          type="button"
          className="fs-btn compact"
          onClick={() => setS3ModalOpen(true)}
        >
          <Cloud size={12} />
          <span>从 S3 / OSS 挂载…</span>
        </button>
        {tables.length >= 2 && (
          <button
            type="button"
            className="fs-btn compact"
            onClick={insertCrossJoinTemplate}
          >
            <GitMerge size={12} />
            <span>{t("filesql.joinTemplateBtn")}</span>
          </button>
        )}
        <button
          type="button"
          className="fs-btn fs-btn-primary compact"
          disabled={busy || !sql.trim()}
          onClick={() => void runQuery()}
        >
          {busy ? <Loader2 size={12} className="fs-spin" /> : <Play size={12} />}
          <span>{t("filesql.runQueryBtn")}</span>
        </button>
      </div>

      {/* Mounted Federated Sources Pill Strip / Drop Zone */}
      <div
        style={{
          padding: "7px 12px",
          borderBottom: "1px solid var(--fs-track)",
          background: dragOver
            ? "rgba(184, 167, 217, 0.14)"
            : "var(--fs-listing)",
          display: "flex",
          alignItems: "center",
          gap: 6,
          flexWrap: "wrap",
        }}
      >
        <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t("filesql.mappedTables")}:
        </span>
        {tables.length === 0 ? (
          <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            拖放 .parquet / .xlsx / .xls / .csv / .jsonl 到此，或从 S3/OSS、API 工作台、数据库工作台一键挂载跨源表
          </span>
        ) : (
          tables.map((tb, idx) => {
            const fileAlias = tb.fileAlias || `file_${idx + 1}`;
            const shortAlias = tb.shortAlias || `t${idx + 1}`;
            return (
              <span
                key={`${tb.alias}-${idx}`}
                className="fs-mono"
                style={{
                  display: "inline-flex",
                  alignItems: "center",
                  gap: 5,
                  padding: "2px 8px",
                  borderRadius: 5,
                  background: "var(--fs-surface)",
                  border: "1px solid var(--fs-edge)",
                  fontSize: 11,
                }}
                title={`${tb.displaySource || tb.filePath}\nAliases: ${tb.alias}, ${fileAlias}, ${shortAlias}\nColumns: ${tb.columns
                  .map((c) => `${c.name}: ${c.dataType}`)
                  .join(", ")}`}
              >
                <span
                  style={{
                    fontSize: 9.5,
                    fontWeight: 700,
                    padding: "1px 5px",
                    borderRadius: 3,
                    background: "rgba(99, 179, 237, 0.16)",
                    color: "var(--fs-accent)",
                  }}
                >
                  {badgeLabelForKind(tb.sourceKind)}
                </span>
                <button
                  type="button"
                  style={{
                    background: "transparent",
                    border: "none",
                    padding: 0,
                    cursor: "pointer",
                    color: "var(--fs-accent)",
                    fontWeight: 700,
                    fontFamily: "inherit",
                    fontSize: 11,
                  }}
                  onClick={() => {
                    const nextSql = `SELECT * FROM "${tb.alias}" LIMIT 200;`;
                    setSql(nextSql);
                    void runQuery(nextSql);
                  }}
                >
                  {tb.alias}
                </button>
                <span style={{ color: "var(--fs-muted)", fontSize: 10 }}>
                  ({fileAlias}/{shortAlias}) · {tb.format}
                  {tb.rowCountHint != null ? ` · ${tb.rowCountHint}` : ""}
                </span>
                {tb.sheets && tb.sheets.length > 1 && (
                  <select
                    value={tb.activeSheet || tb.sheets[0]}
                    style={{
                      fontSize: 10,
                      padding: "0 3px",
                      borderRadius: 3,
                      background: "var(--fs-listing)",
                      color: "var(--fs-ink)",
                      border: "1px solid var(--fs-track)",
                    }}
                    onChange={(e) => void switchExcelSheet(tb, e.target.value)}
                  >
                    {tb.sheets.map((sh) => (
                      <option key={sh} value={sh}>
                        {sh}
                      </option>
                    ))}
                  </select>
                )}
                <button
                  type="button"
                  className="fs-btn-icon sm"
                  style={{ width: 16, height: 16 }}
                  onClick={async () => {
                    try {
                      const remaining = await callFederatedSqlOp<
                        FileSqlTableMeta[]
                      >({
                        op: "unmount",
                        sessionId,
                        alias: tb.alias,
                      });
                      setTables(remaining);
                      const localPaths = remaining
                        .filter(
                          (x) =>
                            x.sourceKind === "local" || x.sourceKind === "sftp"
                        )
                        .map((x) => x.filePath);
                      onChangeFiles?.(localPaths);
                    } catch (e) {
                      setErr(String(e));
                    }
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
        <div
          style={{
            padding: "6px 12px",
            color: "var(--fs-error)",
            fontSize: 11.5,
          }}
        >
          {err}
        </div>
      )}

      {/* Results Grid */}
      <div
        style={{
          flex: 1,
          minHeight: 0,
          display: "flex",
          flexDirection: "column",
        }}
      >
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
              {isTruncated
                ? " · (UI 预览前 5,000 行，底层 COUNT/SUM/JOIN 聚合 100% 全量零截断)"
                : ""}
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
                  {result.columns.map((c, idx) => {
                    const dtype = result.columnTypes?.[idx]?.dataType;
                    return (
                      <th key={`${c}-${idx}`} className="fs-mono">
                        <div>{c}</div>
                        {dtype && (
                          <div
                            style={{
                              fontSize: 9.5,
                              fontWeight: 400,
                              color: "var(--fs-muted)",
                            }}
                          >
                            {dtype}
                          </div>
                        )}
                      </th>
                    );
                  })}
                </tr>
              </thead>
              <tbody>
                {result.rows.map((row, rIdx) => (
                  <tr key={rIdx}>
                    <td
                      className="fs-mono"
                      style={{ color: "var(--fs-muted)" }}
                    >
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
        onPulledFile={(localTmp) => void mountLocalFiles([localTmp], "sftp")}
        onError={setErr}
        onClose={() => setSftpModalOpen(false)}
      />

      <FileSqlS3PullModal
        open={s3ModalOpen}
        sessionId={sessionId}
        s3Profiles={s3Profiles}
        onMounted={(meta) => {
          void refreshTables().then(() => {
            const nextSql = `SELECT * FROM "${meta.alias}" LIMIT 200;`;
            setSql(nextSql);
            void runQuery(nextSql);
          });
        }}
        onError={setErr}
        onClose={() => setS3ModalOpen(false)}
      />
    </div>
  );
};
