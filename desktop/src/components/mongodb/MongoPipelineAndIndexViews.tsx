import React, { useEffect, useState } from "react";
import { Check, Database, Loader2, Play, Plus, Trash2 } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import { SyntaxCodeEditor } from "../chrome/SyntaxCodeEditor";
import { mountMongoDocsToFederatedSql } from "../filesql/federatedSqlBus";
import {
  WorkbenchConfirmAlert,
  WorkbenchDropdown,
  WorkbenchSwitch,
} from "../common/WorkbenchControls";

export interface MongoPipelineStageDraft {
  id: string;
  operator: string;
  bodyJson: string;
  enabled: boolean;
  outputCount?: number | null;
}

const STAGE_OPERATORS = [
  "$match",
  "$project",
  "$group",
  "$sort",
  "$limit",
  "$skip",
  "$unwind",
  "$lookup",
  "$addFields",
  "$count",
];

export const MongoAggregationPipelineView: React.FC<{
  profileId: string;
  database: string;
  collection: string;
  onToast: (msg: string) => void;
}> = ({ profileId, database, collection, onToast }) => {
  const { t } = useI18n();
  const [stages, setStages] = useState<MongoPipelineStageDraft[]>([
    {
      id: "stg-1",
      operator: "$match",
      bodyJson: "{\n  \n}",
      enabled: true,
    },
    {
      id: "stg-2",
      operator: "$limit",
      bodyJson: "50",
      enabled: true,
    },
  ]);
  const [running, setRunning] = useState(false);
  const [outputJson, setOutputJson] = useState("[]");
  const [err, setErr] = useState<string | null>(null);

  const runPipeline = async () => {
    if (!database || !collection) return;
    setRunning(true);
    setErr(null);
    try {
      const builtStages: Array<{ idx: number; stageObj: Record<string, unknown> }> = [];
      for (let i = 0; i < stages.length; i++) {
        const s = stages[i];
        if (!s.enabled) continue;
        const parsedVal = JSON.parse(s.bodyJson);
        builtStages.push({ idx: i, stageObj: { [s.operator]: parsedVal } });
      }

      // Compute per-stage document output counts + final documents
      const nextCounts: Record<number, number> = {};
      let finalDocs: unknown[] = [];
      for (let k = 0; k < builtStages.length; k++) {
        const prefixPipeline = builtStages.slice(0, k + 1).map((x) => x.stageObj);
        const res = await Backend.mongoExecute<{ documents?: unknown[]; rows?: unknown[] } | unknown[]>({
          profileId,
          op: "aggregate",
          params: {
            db: database,
            collection,
            pipeline: prefixPipeline,
          },
        });
        const docs = Array.isArray(res)
          ? res
          : res?.documents || res?.rows || [];
        nextCounts[builtStages[k].idx] = docs.length;
        if (k === builtStages.length - 1) {
          finalDocs = docs;
        }
      }

      setStages((prev) =>
        prev.map((st, idx) => ({
          ...st,
          outputCount: st.enabled ? (nextCounts[idx] ?? 0) : null,
        }))
      );
      setOutputJson(JSON.stringify(finalDocs, null, 2));
    } catch (e) {
      setErr(String(e));
    } finally {
      setRunning(false);
    }
  };

  return (
    <div
      style={{
        flex: 1,
        minHeight: 0,
        display: "grid",
        gridTemplateColumns: "1fr 1fr",
        overflow: "hidden",
      }}
    >
      {/* Left: Visual Pipeline Stages */}
      <div
        style={{
          display: "flex",
          flexDirection: "column",
          minHeight: 0,
          borderRight: "1px solid var(--fs-track)",
        }}
      >
        <div
          style={{
            padding: "7px 10px",
            borderBottom: "1px solid var(--fs-track)",
            display: "flex",
            alignItems: "center",
            gap: 8,
          }}
        >
          <button
            type="button"
            className="fs-btn compact"
            onClick={() =>
              setStages((prev) => [
                ...prev,
                {
                  id: `stg-${Date.now()}`,
                  operator: "$match",
                  bodyJson: "{\n  \n}",
                  enabled: true,
                },
              ])
            }
          >
            <Plus size={11} />
            <span>{t("mongo.addStage")}</span>
          </button>
          <div style={{ flex: 1 }} />
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            disabled={running || !collection}
            onClick={() => void runPipeline()}
          >
            {running ? <Loader2 size={11} className="fs-spin" /> : <Play size={11} />}
            <span>{t("mongo.runPipeline")}</span>
          </button>
        </div>

        <div
          style={{
            flex: 1,
            minHeight: 0,
            overflow: "auto",
            padding: 10,
            display: "flex",
            flexDirection: "column",
            gap: 10,
          }}
        >
          {stages.map((st, idx) => (
            <div
              key={st.id}
              style={{
                padding: 8,
                borderRadius: 6,
                border: "1px solid var(--fs-edge)",
                background: "var(--fs-listing)",
                display: "flex",
                flexDirection: "column",
                gap: 6,
              }}
            >
              <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
                <WorkbenchSwitch
                  checked={st.enabled}
                  onChange={(enabled) =>
                    setStages((prev) =>
                      prev.map((x, i) => (i === idx ? { ...x, enabled } : x))
                    )
                  }
                />
                <WorkbenchDropdown
                  compact
                  width={130}
                  value={st.operator}
                  onChange={(operator) =>
                    setStages((prev) =>
                      prev.map((x, i) => (i === idx ? { ...x, operator } : x))
                    )
                  }
                  choices={STAGE_OPERATORS.map((op) => ({
                    value: op,
                    label: op,
                  }))}
                />
                {typeof st.outputCount === "number" && (
                  <span
                    className="fs-mono"
                    style={{
                      padding: "1px 6px",
                      borderRadius: 4,
                      background: "rgba(184, 167, 217, 0.16)",
                      color: "var(--fs-accent)",
                      fontSize: 10.5,
                    }}
                  >
                    {t("mongo.stageCountBadge", idx + 1, st.outputCount)}
                  </span>
                )}
                <div style={{ flex: 1 }} />
                <button
                  type="button"
                  className="fs-btn-icon sm"
                  onClick={() =>
                    setStages((prev) => prev.filter((_, i) => i !== idx))
                  }
                >
                  <Trash2 size={12} />
                </button>
              </div>
              <SyntaxCodeEditor
                language="json"
                minHeight={72}
                maxHeight={135}
                value={st.bodyJson}
                onChange={(bodyJson) =>
                  setStages((prev) =>
                    prev.map((x, i) => (i === idx ? { ...x, bodyJson } : x))
                  )
                }
              />
            </div>
          ))}
        </div>
      </div>

      {/* Right: Pipeline Output */}
      <div style={{ display: "flex", flexDirection: "column", minHeight: 0, padding: 10, gap: 6 }}>
        <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between" }}>
          <strong style={{ fontSize: 11.5 }}>Pipeline Output</strong>
          {outputJson.trim() !== "[]" && Boolean(outputJson.trim()) && (
            <button
              type="button"
              className="fs-btn compact"
              onClick={() =>
                void mountMongoDocsToFederatedSql({
                  collectionName: `${collection || "agg"}_agg`,
                  databaseName: database,
                  docsJson: outputJson,
                  onToast,
                }).catch((e) => onToast(String(e)))
              }
            >
              <Database size={11} />
              <span>{t("送入联邦 SQL (DuckDB)")}</span>
            </button>
          )}
        </div>
        {err && (
          <div style={{ color: "var(--fs-error)", fontSize: 11.5 }}>{err}</div>
        )}
        <SyntaxCodeEditor
          readOnly
          language="json"
          style={{ flex: 1, minHeight: 0 }}
          value={outputJson}
        />
      </div>
    </div>
  );
};

export const MongoIndexManagerView: React.FC<{
  profileId: string;
  database: string;
  collection: string;
  onToast: (msg: string) => void;
}> = ({ profileId, database, collection, onToast }) => {
  const { t } = useI18n();
  const [indexes, setIndexes] = useState<Array<Record<string, unknown>>>([]);
  const [keysJson, setKeysJson] = useState('{"createdAt": -1}');
  const [unique, setUnique] = useState(false);
  const [dropTarget, setDropTarget] = useState<string | null>(null);
  const [err, setErr] = useState<string | null>(null);

  const loadIndexes = async () => {
    if (!database || !collection) return;
    setErr(null);
    try {
      const res = await Backend.mongoExecute<
        { indexes?: Array<Record<string, unknown>> } | Array<Record<string, unknown>>
      >({
        profileId,
        op: "listIndexes",
        params: { db: database, collection },
      });
      setIndexes(Array.isArray(res) ? res : res?.indexes || []);
    } catch (e) {
      setErr(String(e));
    }
  };

  useEffect(() => {
    void loadIndexes();
  }, [profileId, database, collection]);

  return (
    <div style={{ flex: 1, overflow: "auto", padding: 12, display: "flex", flexDirection: "column", gap: 12 }}>
      <div
        style={{
          display: "flex",
          alignItems: "center",
          gap: 8,
          padding: 10,
          borderRadius: 6,
          background: "var(--fs-listing)",
          border: "1px solid var(--fs-edge)",
        }}
      >
        <input
          className="fs-input fs-mono"
          style={{ flex: 1 }}
          value={keysJson}
          onChange={(e) => setKeysJson(e.target.value)}
          placeholder='{"field": 1}'
        />
        <WorkbenchSwitch checked={unique} onChange={setUnique} label="Unique" />
        <button
          type="button"
          className="fs-btn fs-btn-primary compact"
          onClick={async () => {
            try {
              const keys = JSON.parse(keysJson);
              await Backend.mongoExecute({
                profileId,
                op: "createIndex",
                params: { db: database, collection, keys, unique },
              });
              onToast(t("mongo.createIndexBtn"));
              void loadIndexes();
            } catch (e) {
              setErr(String(e));
            }
          }}
        >
          <Plus size={11} />
          <span>{t("mongo.createIndexBtn")}</span>
        </button>
      </div>

      {err && <div style={{ color: "var(--fs-error)", fontSize: 11.5 }}>{err}</div>}

      <table className="fs-grid-table">
        <thead>
          <tr>
            <th>Name</th>
            <th>Keys</th>
            <th>Unique</th>
            <th style={{ textAlign: "right" }}>Actions</th>
          </tr>
        </thead>
        <tbody>
          {indexes.map((ix, i) => {
            const name = String(ix.name || `idx_${i}`);
            return (
              <tr key={name}>
                <td className="fs-mono">{name}</td>
                <td className="fs-mono">{JSON.stringify(ix.key || {})}</td>
                <td>
                  {ix.unique ? (
                    <Check size={13} color="var(--fs-good)" />
                  ) : (
                    "—"
                  )}
                </td>
                <td style={{ textAlign: "right" }}>
                  {name !== "_id_" && (
                    <button
                      type="button"
                      className="fs-btn-icon sm"
                      onClick={() => setDropTarget(name)}
                    >
                      <Trash2 size={12} color="var(--fs-error)" />
                    </button>
                  )}
                </td>
              </tr>
            );
          })}
        </tbody>
      </table>

      {dropTarget && (
        <WorkbenchConfirmAlert
          title={t("mongo.dropIndexConfirm", dropTarget)}
          message={`${database}.${collection} → ${dropTarget}`}
          confirmLabel={t("common.delete")}
          danger
          onCancel={() => setDropTarget(null)}
          onConfirm={async () => {
            const target = dropTarget;
            setDropTarget(null);
            try {
              await Backend.mongoExecute({
                profileId,
                op: "dropIndex",
                params: { db: database, collection, name: target },
              });
              void loadIndexes();
            } catch (e) {
              setErr(String(e));
            }
          }}
        />
      )}
    </div>
  );
};
