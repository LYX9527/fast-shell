import React, { useEffect, useMemo, useRef, useState } from "react";
import { createPortal } from "react-dom";
import {
  AlertCircle,
  Check,
  Copy,
  CornerDownLeft,
  Database,
  Loader2,
  ShieldCheck,
  Sparkles,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  DbColumnInfo,
  DbObjectEntry,
  DbSessionSummary,
  WorkbenchSettings,
} from "../../types";
import {
  SyntaxCodeEditor,
  WorkbenchCheckbox,
  WorkbenchSwitch,
} from "../WorkbenchChrome";
import {
  AiProviderBrandIcon,
  VendorBrandIcon,
} from "../common/VendorBrandIcons";
import { workbenchSplitContextStore } from "../workbench/envContextHelpers";
import {
  containsWriteDmlOrDdl,
  DatabaseAiScopePicker,
  extractSqlFromModelOutput,
  formatAiSchemaContextLines,
  inferProviderFromEndpoint,
} from "./DatabaseAiScopePicker";

export interface DatabaseAiSqlModalProps {
  open: boolean;
  tabId?: string;
  onClose: () => void;
  profileName: string;
  session: DbSessionSummary;
  objects: DbObjectEntry[];
  columnsByHandle: Record<number, DbColumnInfo[]>;
  onCacheColumns: (handle: number, cols: DbColumnInfo[]) => void;
  onInsertSql: (sql: string) => void;
  onStatusMessage: (msg: string) => void;
}

type AiStageId = "schema" | "generate" | "done";
type AiStageStatus = "idle" | "running" | "succeeded" | "failed";

/**
 * 610px 1:1 "数据库助手" AI SQL Modal (DatabaseAISQLPanel.swift)
 * Non-backdrop-dismissing modal with Table & Column Scope Picker, Read-Only & Privacy controls,
 * 3-stage live indicator, and SyntaxCodeEditor SQL preview.
 */
export const DatabaseAiSqlModal: React.FC<DatabaseAiSqlModalProps> = ({
  open,
  tabId,
  onClose,
  profileName,
  session,
  objects,
  columnsByHandle,
  onCacheColumns,
  onInsertSql,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [requirement, setRequirement] = useState("");
  const [tableSearch, setTableSearch] = useState("");
  const [selectedHandles, setSelectedHandles] = useState<Set<number>>(() => {
    const initial = new Set<number>();
    objects.slice(0, 12).forEach((o) => initial.add(o.handle));
    return initial;
  });
  const [focusedHandle, setFocusedHandle] = useState<number | null>(
    () => objects[0]?.handle ?? null
  );
  const [selectedColsByHandle, setSelectedColsByHandle] = useState<
    Record<number, Set<string>>
  >({});
  const [loadingColsHandle, setLoadingColsHandle] = useState<number | null>(
    null
  );

  // Safety, Universal FK Schema, Zero-Trust Stats & Cross-Pane Split Context controls
  const [readOnlyOnly, setReadOnlyOnly] = useState(true);
  const [schemaOnlyPrivacy, setSchemaOnlyPrivacy] = useState(true);
  const [includeComments, setIncludeComments] = useState(false);
  const [useUniversalFkSchema, setUseUniversalFkSchema] = useState(true);
  const [useZeroTrustStats, setUseZeroTrustStats] = useState(false);
  const [includeSplitContext, setIncludeSplitContext] = useState(false);

  // Live stage & generation state
  const [running, setRunning] = useState(false);
  const [activeStage, setActiveStage] = useState<AiStageId | null>(null);
  const [stageStatuses, setStageStatuses] = useState<
    Record<AiStageId, AiStageStatus>
  >({
    schema: "idle",
    generate: "idle",
    done: "idle",
  });
  const [generatedSql, setGeneratedSql] = useState("");
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const [writeWarning, setWriteWarning] = useState<string | null>(null);
  const [aiSettings, setAiSettings] = useState<WorkbenchSettings | null>(null);
  const runTokenRef = useRef<number>(0);

  useEffect(() => {
    if (!open) return;
    void Backend.reloadSettingsFromDisk()
      .then(setAiSettings)
      .catch(() => {});
    if (selectedHandles.size === 0 && objects.length > 0) {
      const next = new Set<number>();
      objects.slice(0, Math.min(12, objects.length)).forEach((o) => {
        next.add(o.handle);
      });
      setSelectedHandles(next);
    }
    if (focusedHandle === null && objects.length > 0) {
      setFocusedHandle(objects[0].handle);
    }
  }, [open, objects]);

  useEffect(() => {
    if (!open || focusedHandle === null) return;
    if (columnsByHandle[focusedHandle]) return;
    let cancelled = false;
    setLoadingColsHandle(focusedHandle);
    void Backend.dbGetColumns(session.sessionId, focusedHandle)
      .then((cols) => {
        if (!cancelled) onCacheColumns(focusedHandle, cols);
      })
      .catch(() => {})
      .finally(() => {
        if (!cancelled) setLoadingColsHandle(null);
      });
    return () => {
      cancelled = true;
    };
  }, [open, focusedHandle, session.sessionId, columnsByHandle, onCacheColumns]);

  const filteredObjects = useMemo(() => {
    const q = tableSearch.trim().toLowerCase();
    if (!q) return objects;
    return objects.filter(
      (o) =>
        o.name.toLowerCase().includes(q) ||
        (o.schema && o.schema.toLowerCase().includes(q)) ||
        (o.comment && o.comment.toLowerCase().includes(q))
    );
  }, [objects, tableSearch]);

  const focusedObject = useMemo(
    () => objects.find((o) => o.handle === focusedHandle) ?? null,
    [objects, focusedHandle]
  );

  const focusedColumns = focusedObject
    ? columnsByHandle[focusedObject.handle] || []
    : [];

  if (!open) return null;

  const cancelOrClose = () => {
    if (running) {
      runTokenRef.current += 1;
      setRunning(false);
      setErrorMsg(t("已取消生成请求。"));
      return;
    }
    onClose();
  };

  const handleGenerate = async () => {
    const promptText = requirement.trim();
    if (!promptText || running) return;

    const token = ++runTokenRef.current;
    setRunning(true);
    setErrorMsg(null);
    setWriteWarning(null);
    setGeneratedSql("");
    setActiveStage("schema");
    setStageStatuses({ schema: "running", generate: "idle", done: "idle" });

    try {
      const chosenObjects =
        selectedHandles.size > 0
          ? objects.filter((o) => selectedHandles.has(o.handle))
          : objects.slice(0, 20);

      const localColsMap: Record<number, DbColumnInfo[]> = {
        ...columnsByHandle,
      };
      const toFetch = chosenObjects
        .filter((o) => !localColsMap[o.handle])
        .slice(0, 25);

      for (const obj of toFetch) {
        if (runTokenRef.current !== token) return;
        const cols = await Backend.dbGetColumns(
          session.sessionId,
          obj.handle
        ).catch(() => [] as DbColumnInfo[]);
        localColsMap[obj.handle] = cols;
        onCacheColumns(obj.handle, cols);
      }
      if (runTokenRef.current !== token) return;

      const schemaLines = formatAiSchemaContextLines(
        chosenObjects,
        localColsMap,
        selectedColsByHandle,
        includeComments
      );

      if (useUniversalFkSchema) {
        const univ = await Backend.dbAiSchemaUniversal(session.sessionId).catch(
          () => null
        );
        if (univ) {
          const chosenNames = new Set<string>();
          for (const o of chosenObjects) {
            chosenNames.add(o.name.toLowerCase());
            if (o.schema) {
              chosenNames.add(`${o.schema}.${o.name}`.toLowerCase());
            }
          }
          const fkSummaries: string[] = [];
          const seenFkSummaries = new Set<string>();
          const parsedObj =
            typeof univ === "string"
              ? (() => {
                  try {
                    return JSON.parse(univ);
                  } catch {
                    return null;
                  }
                })()
              : univ;

          const collectedFks: Array<{
            schema?: string;
            table: string;
            columns: string[];
            refSchema?: string;
            refTable: string;
            refColumns: string[];
          }> = [];

          const pushFkRecord = (
            r: Record<string, unknown>,
            fallbackTable = "",
            fallbackSchema?: string
          ) => {
            const table = String(
              r.table || r.sourceTable || fallbackTable || ""
            ).trim();
            const refTable = String(
              r.refTable || r.referencedTable || ""
            ).trim();
            if (!table || !refTable) return;
            const columns = Array.isArray(r.columns)
              ? r.columns.map(String).filter(Boolean)
              : r.column
              ? [String(r.column)]
              : [];
            const refColumns = Array.isArray(r.refColumns)
              ? r.refColumns.map(String).filter(Boolean)
              : Array.isArray(r.referencedColumns)
              ? r.referencedColumns.map(String).filter(Boolean)
              : r.refColumn
              ? [String(r.refColumn)]
              : [];
            collectedFks.push({
              schema:
                typeof r.schema === "string" && r.schema
                  ? r.schema
                  : fallbackSchema,
              table,
              columns,
              refSchema:
                typeof r.refSchema === "string" && r.refSchema
                  ? r.refSchema
                  : typeof r.referencedSchema === "string" &&
                    r.referencedSchema
                  ? r.referencedSchema
                  : undefined,
              refTable,
              refColumns,
            });
          };

          if (Array.isArray(parsedObj)) {
            for (const item of parsedObj) {
              if (typeof item === "object" && item !== null) {
                pushFkRecord(item as Record<string, unknown>);
              }
            }
          } else if (typeof parsedObj === "object" && parsedObj !== null) {
            const root = parsedObj as Record<string, unknown>;
            if (Array.isArray(root.foreignKeys)) {
              for (const item of root.foreignKeys) {
                if (typeof item === "object" && item !== null) {
                  pushFkRecord(item as Record<string, unknown>);
                }
              }
            }
            if (Array.isArray(root.tables)) {
              for (const tblEntry of root.tables) {
                if (typeof tblEntry !== "object" || tblEntry === null) continue;
                const to = tblEntry as Record<string, unknown>;
                const tblName = String(to.name || to.table || "").trim();
                const tblSchema =
                  typeof to.schema === "string" && to.schema
                    ? to.schema
                    : undefined;
                if (Array.isArray(to.foreignKeys)) {
                  for (const fkItem of to.foreignKeys) {
                    if (typeof fkItem === "object" && fkItem !== null) {
                      pushFkRecord(
                        fkItem as Record<string, unknown>,
                        tblName,
                        tblSchema
                      );
                    }
                  }
                }
              }
            }
          }

          const fmtQualTable = (sch: string | undefined, tbl: string) =>
            sch && !["public", "dbo", "main"].includes(sch.toLowerCase())
              ? `${sch}.${tbl}`
              : tbl;

          for (const fk of collectedFks) {
            const srcQual = fk.schema ? `${fk.schema}.${fk.table}` : fk.table;
            const refQual = fk.refSchema
              ? `${fk.refSchema}.${fk.refTable}`
              : fk.refTable;
            if (
              chosenNames.size === 0 ||
              chosenNames.has(fk.table.toLowerCase()) ||
              chosenNames.has(srcQual.toLowerCase()) ||
              chosenNames.has(fk.refTable.toLowerCase()) ||
              chosenNames.has(refQual.toLowerCase())
            ) {
              const line = `${fmtQualTable(fk.schema, fk.table)}(${fk.columns.join(",")}) -> ${fmtQualTable(fk.refSchema, fk.refTable)}(${fk.refColumns.join(",")})`;
              if (!seenFkSummaries.has(line)) {
                seenFkSummaries.add(line);
                fkSummaries.push(line);
              }
            }
            if (fkSummaries.length >= 80) break;
          }
          if (fkSummaries.length > 0) {
            schemaLines.push(
              `Foreign Key Relationships:\n${fkSummaries.join("\n")}`
            );
          } else if (typeof univ === "string" && univ.trim()) {
            const cleanLines = univ
              .split(/\r?\n/)
              .slice(0, 80)
              .join("\n");
            schemaLines.push(`Foreign Key Relationships:\n${cleanLines}`);
          }
        }
      }

      if (useZeroTrustStats && !schemaOnlyPrivacy) {
        for (const obj of chosenObjects.slice(0, 4)) {
          if (runTokenRef.current !== token) return;
          const cols = (localColsMap[obj.handle] || []).map((c) => c.name);
          const sample = await Backend.dbAiSampleUniversal({
            sessionId: session.sessionId,
            schema: obj.schema || "",
            table: obj.name,
            columns: cols.slice(0, 12),
            sampleLimit: 10,
          }).catch(() => null);
          if (sample) {
            schemaLines.push(
              `Table ${obj.name} Statistical Summary:\n${JSON.stringify(sample)}`
            );
          }
        }
      }

      const splitDigest = includeSplitContext
        ? workbenchSplitContextStore.buildRedactedCrossStackDigest(tabId)
        : "";
      if (splitDigest) {
        schemaLines.push(`Split-Pane Debugging Context (Redacted):\n${splitDigest}`);
      }

      setStageStatuses({
        schema: "succeeded",
        generate: "running",
        done: "idle",
      });
      setActiveStage("generate");

      const dialectName = session.engine.toUpperCase();
      const readOnlyDirective = readOnlyOnly
        ? "STRICT SAFETY RULE: Generate ONLY read-only queries (SELECT, WITH ... SELECT, or EXPLAIN). NEVER output INSERT, UPDATE, DELETE, DROP, ALTER, TRUNCATE, CREATE, GRANT, or REVOKE statements."
        : "Generate accurate, production-safe SQL matching the requested query or DDL operation.";

      const systemPrompt = [
        `You are an expert ${dialectName} database SQL assistant inside FastShell.`,
        `Active database: ${session.database || "main"} (${dialectName}).`,
        readOnlyDirective,
        "Privacy Policy: Only table/column schema definitions are provided below; zero table row samples are transmitted.",
        "Return ONLY valid executable SQL code (without markdown explanations or prose outside SQL comments).",
        schemaLines.length > 0
          ? `\nDatabase Schema Context:\n${schemaLines.join("\n\n")}`
          : "\n(No table schemas selected.)",
      ].join("\n");

      const endpoint = aiSettings?.aiEndpoint || "";
      const model = aiSettings?.aiModel || "";
      const provider =
        aiSettings?.aiProvider?.trim() || inferProviderFromEndpoint(endpoint);

      const rawReply = await Backend.aiAssistantChat({
        provider,
        endpoint: endpoint || undefined,
        model: model || undefined,
        systemPrompt,
        userPrompt: promptText,
      });
      if (runTokenRef.current !== token) return;

      const cleanSql = extractSqlFromModelOutput(rawReply);
      if (!cleanSql) throw new Error(t("模型未返回有效的 SQL 内容。"));

      if (readOnlyOnly && containsWriteDmlOrDdl(cleanSql)) {
        setWriteWarning(
          t(
            "注意：检测到返回语句包含非只读关键字，已启用只读模式，请在审阅前切勿直接执行。"
          )
        );
      }

      setGeneratedSql(cleanSql);
      setStageStatuses({
        schema: "succeeded",
        generate: "succeeded",
        done: "succeeded",
      });
      setActiveStage("done");
    } catch (err) {
      if (runTokenRef.current !== token) return;
      setErrorMsg(String(err));
      setStageStatuses((prev) => ({
        ...prev,
        [prev.schema === "running" ? "schema" : "generate"]: "failed",
      }));
    } finally {
      if (runTokenRef.current === token) setRunning(false);
    }
  };

  const stages: { id: AiStageId; label: string }[] = [
    { id: "schema", label: t("准备表结构上下文") },
    { id: "generate", label: t("请求模型生成 SQL") },
    { id: "done", label: t("完成") },
  ];

  return createPortal(
    <div
      className="fs-modal-backdrop"
      style={{ zIndex: 320 }}
      onClick={(e) => e.stopPropagation()}
    >
      <div
        className="fs-modal"
        style={{
          width: 610,
          maxHeight: "90vh",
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
            gap: 8,
          }}
        >
          <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <Sparkles size={15} color="var(--fs-accent)" />
            <span style={{ fontSize: 15, fontWeight: 600 }}>
              {t("数据库助手")}
            </span>
          </div>
          <button
            type="button"
            className="fs-btn compact"
            onClick={cancelOrClose}
          >
            {running ? t("common.cancel") : t("common.close")}
          </button>
        </div>

        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            gap: 8,
            fontSize: 11.5,
            color: "var(--fs-muted)",
          }}
        >
          <div
            style={{
              display: "flex",
              alignItems: "center",
              gap: 6,
              minWidth: 0,
            }}
          >
            <VendorBrandIcon
              brand={session.engine}
              size={14}
              fallback={<Database size={12} color="var(--fs-good)" />}
            />
            <span
              className="fs-mono"
              style={{
                overflow: "hidden",
                textOverflow: "ellipsis",
                whiteSpace: "nowrap",
              }}
            >
              {`${profileName} / ${session.database || "main"}`}
            </span>
          </div>
          <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
            {aiSettings?.aiModel && (
              <span
                className="fs-mono"
                style={{
                  fontSize: 11,
                  display: "inline-flex",
                  alignItems: "center",
                  gap: 5,
                }}
              >
                <AiProviderBrandIcon
                  provider={aiSettings.aiProvider}
                  endpoint={aiSettings.aiEndpoint}
                  size={16}
                />
                <span>{aiSettings.aiModel}</span>
              </span>
            )}
            <span className="fs-badge fs-badge-selected">
              {session.engine.toUpperCase()}
            </span>
          </div>
        </div>

        <div className="fs-rule" />

        <div
          style={{
            display: "flex",
            flexDirection: "column",
            gap: 10,
            overflowY: "auto",
            paddingRight: 2,
          }}
        >
          <div style={{ display: "flex", flexDirection: "column", gap: 5 }}>
            <span style={{ fontSize: 12, fontWeight: 600 }}>
              {t("业务需求")}
            </span>
            <textarea
              autoFocus
              disabled={running}
              className="fs-textarea"
              style={{
                minHeight: 74,
                maxHeight: 140,
                resize: "vertical",
                fontSize: 12,
                lineHeight: 1.45,
                background: "var(--fs-listing)",
              }}
              placeholder={t("用自然语言描述查询、统计或表结构变更需求…")}
              value={requirement}
              onChange={(e) => setRequirement(e.target.value)}
              onKeyDown={(e) => {
                if ((e.metaKey || e.ctrlKey) && e.key === "Enter") {
                  e.preventDefault();
                  void handleGenerate();
                }
              }}
            />
            <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("例如：按天统计最近 30 天的记录总数，并按数量降序排列前 20 条。")}
            </span>
          </div>

          <DatabaseAiScopePicker
            running={running}
            objects={objects}
            filteredObjects={filteredObjects}
            tableSearch={tableSearch}
            setTableSearch={setTableSearch}
            selectedHandles={selectedHandles}
            setSelectedHandles={setSelectedHandles}
            focusedHandle={focusedHandle}
            setFocusedHandle={setFocusedHandle}
            focusedObject={focusedObject}
            focusedColumns={focusedColumns}
            loadingColsHandle={loadingColsHandle}
            selectedColsByHandle={selectedColsByHandle}
            setSelectedColsByHandle={setSelectedColsByHandle}
          />

          <div
            style={{
              display: "flex",
              flexDirection: "column",
              gap: 7,
              padding: "8px 10px",
              borderRadius: 6,
              background: "var(--fs-listing)",
              border: "1px solid var(--fs-track)",
            }}
          >
            <div
              style={{
                display: "flex",
                alignItems: "center",
                justifyContent: "space-between",
                gap: 10,
                flexWrap: "wrap",
              }}
            >
              <WorkbenchSwitch
                disabled={running}
                checked={readOnlyOnly}
                onChange={setReadOnlyOnly}
                label={t("仅生成只读查询 (SELECT / EXPLAIN)")}
              />
              <WorkbenchCheckbox
                disabled={running}
                checked={includeComments}
                onChange={setIncludeComments}
                label={t("向模型提供有限的表列注释")}
              />
            </div>

            <div
              style={{
                display: "flex",
                flexDirection: "column",
                gap: 6,
                paddingTop: 4,
                borderTop: "1px solid var(--fs-track)",
              }}
            >
              <WorkbenchCheckbox
                disabled={running}
                checked={useUniversalFkSchema}
                onChange={setUseUniversalFkSchema}
                label={t("db.aiUseUniversalSchema")}
              />
              <WorkbenchCheckbox
                disabled={running}
                checked={useZeroTrustStats}
                onChange={(next) => {
                  setUseZeroTrustStats(next);
                  setSchemaOnlyPrivacy(!next);
                }}
                label={t("db.aiUseZeroTrustSample")}
              />
              <WorkbenchCheckbox
                disabled={running}
                checked={includeSplitContext}
                onChange={setIncludeSplitContext}
                label={t("ai.includeSplitContext")}
              />
            </div>

            <div
              style={{
                display: "flex",
                alignItems: "center",
                justifyContent: "space-between",
                gap: 8,
                paddingTop: 4,
                borderTop: "1px solid var(--fs-track)",
              }}
            >
              <div
                style={{
                  display: "inline-flex",
                  alignItems: "center",
                  gap: 6,
                  fontSize: 11,
                  color: "var(--fs-good)",
                }}
              >
                <ShieldCheck size={13} />
                <span>{t("仅发送表结构，不发送任何表内样本数据")}</span>
              </div>
              <WorkbenchSwitch
                disabled={running}
                checked={schemaOnlyPrivacy}
                onChange={(only) => {
                  setSchemaOnlyPrivacy(only);
                  if (only) setUseZeroTrustStats(false);
                }}
              />
            </div>
          </div>

          <div
            style={{
              display: "flex",
              alignItems: "center",
              justifyContent: "space-between",
              gap: 8,
            }}
          >
            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 6,
                flexWrap: "wrap",
              }}
            >
              {activeStage &&
                stages.map((st, idx) => {
                  const status = stageStatuses[st.id];
                  const color =
                    status === "succeeded"
                      ? "var(--fs-good)"
                      : status === "running"
                      ? "var(--fs-accent)"
                      : status === "failed"
                      ? "var(--fs-error)"
                      : "var(--fs-dim)";
                  return (
                    <React.Fragment key={st.id}>
                      {idx > 0 && (
                        <span style={{ color: "var(--fs-dim)", fontSize: 10 }}>
                          →
                        </span>
                      )}
                      <span
                        style={{
                          display: "inline-flex",
                          alignItems: "center",
                          gap: 4,
                          fontSize: 11,
                          fontWeight: status === "running" ? 600 : 500,
                          color,
                        }}
                      >
                        {status === "succeeded" && <Check size={11} />}
                        {status === "running" && <Loader2 size={11} />}
                        {status === "failed" && <AlertCircle size={11} />}
                        <span>{st.label}</span>
                      </span>
                    </React.Fragment>
                  );
                })}
            </div>

            <button
              type="button"
              className="fs-btn fs-btn-primary"
              disabled={running || !requirement.trim()}
              onClick={() => void handleGenerate()}
            >
              <Sparkles size={12} />
              <span>{running ? t("正在生成…") : t("生成 SQL")}</span>
            </button>
          </div>

          {running && <div className="fs-activity-line" />}

          {errorMsg && (
            <div
              style={{
                padding: "7px 10px",
                borderRadius: 5,
                background: "var(--fs-listing)",
                border: "1px solid var(--fs-error)",
                color: "var(--fs-error)",
                fontSize: 11.5,
                display: "flex",
                alignItems: "flex-start",
                gap: 6,
              }}
            >
              <AlertCircle size={13} style={{ flexShrink: 0, marginTop: 1 }} />
              <span>{errorMsg}</span>
            </div>
          )}

          {writeWarning && (
            <div
              style={{
                padding: "6px 10px",
                borderRadius: 5,
                background: "var(--fs-listing)",
                color: "var(--fs-warning)",
                fontSize: 11,
              }}
            >
              {writeWarning}
            </div>
          )}

          {generatedSql && (
            <div style={{ display: "flex", flexDirection: "column", gap: 7 }}>
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  justifyContent: "space-between",
                }}
              >
                <span style={{ fontSize: 12, fontWeight: 600 }}>
                  {t("SQL 草稿预览")}
                </span>
                <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                  {t("插入编辑器后不会自动执行")}
                </span>
              </div>

              <SyntaxCodeEditor
                language="sql"
                readOnly
                value={generatedSql}
                minHeight={116}
                maxHeight={190}
              />

              <div
                style={{
                  display: "flex",
                  justifyContent: "flex-end",
                  gap: 8,
                }}
              >
                <button
                  type="button"
                  className="fs-btn compact"
                  onClick={async () => {
                    await navigator.clipboard.writeText(generatedSql);
                    onStatusMessage(t("common.copied"));
                  }}
                >
                  <Copy size={11} />
                  <span>{t("复制 SQL")}</span>
                </button>
                <button
                  type="button"
                  className="fs-btn fs-btn-primary compact"
                  onClick={() => {
                    onInsertSql(generatedSql);
                    onClose();
                  }}
                >
                  <CornerDownLeft size={11} />
                  <span>{t("插入编辑器")}</span>
                </button>
              </div>
            </div>
          )}
        </div>
      </div>
    </div>,
    document.body
  );
};
