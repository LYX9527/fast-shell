import React, { useMemo, useState } from "react";
import { ChevronDown, ChevronRight, Folder, Plus, Trash2 } from "lucide-react";
import { useI18n } from "../../i18n";
import type { MqttLoggedMessage } from "./MqttHistoryPanel";

export interface MqttUserPropRow {
  id: string;
  key: string;
  value: string;
}

export const MqttUserPropertiesEditor: React.FC<{
  rows: MqttUserPropRow[];
  onChange: (rows: MqttUserPropRow[]) => void;
}> = ({ rows, onChange }) => {
  const { t } = useI18n();
  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        gap: 5,
        padding: 8,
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
          fontSize: 11,
        }}
      >
        <span style={{ color: "var(--fs-muted)", fontWeight: 600 }}>
          {t("mqtt.userProps")}
        </span>
        <button
          type="button"
          className="fs-btn compact"
          onClick={() =>
            onChange([
              ...rows,
              { id: `up-${Date.now()}`, key: "", value: "" },
            ])
          }
        >
          <Plus size={10} />
        </button>
      </div>
      {rows.map((r, idx) => (
        <div key={r.id} style={{ display: "flex", gap: 5 }}>
          <input
            className="fs-input fs-mono"
            style={{ height: 23, flex: 1 }}
            placeholder="Key"
            value={r.key}
            onChange={(e) => {
              const copy = [...rows];
              copy[idx] = { ...r, key: e.target.value };
              onChange(copy);
            }}
          />
          <input
            className="fs-input fs-mono"
            style={{ height: 23, flex: 1 }}
            placeholder="Value"
            value={r.value}
            onChange={(e) => {
              const copy = [...rows];
              copy[idx] = { ...r, value: e.target.value };
              onChange(copy);
            }}
          />
          <button
            type="button"
            className="fs-btn-icon sm"
            onClick={() => onChange(rows.filter((x) => x.id !== r.id))}
          >
            <Trash2 size={11} />
          </button>
        </div>
      ))}
    </div>
  );
};

interface TopicNode {
  name: string;
  fullPath: string;
  count: number;
  children: Map<string, TopicNode>;
}

function extractFirstNumericSample(payload: string): number | null {
  const trimmed = payload.trim();
  if (/^-?\d+(\.\d+)?$/.test(trimmed)) return Number(trimmed);
  if (trimmed.startsWith("{") && trimmed.endsWith("}")) {
    try {
      const obj = JSON.parse(trimmed) as Record<string, unknown>;
      for (const v of Object.values(obj)) {
        if (typeof v === "number" && Number.isFinite(v)) return v;
      }
    } catch {
      return null;
    }
  }
  return null;
}

export const MqttTopicHierarchyAndSparkline: React.FC<{
  messages: MqttLoggedMessage[];
  selectedTopicPrefix: string;
  onSelectTopicPrefix: (prefix: string) => void;
}> = ({ messages, selectedTopicPrefix, onSelectTopicPrefix }) => {
  const { t } = useI18n();
  const [folded, setFolded] = useState<Record<string, boolean>>({});

  const tree = useMemo(() => {
    const root: TopicNode = {
      name: "",
      fullPath: "",
      count: 0,
      children: new Map(),
    };
    for (const m of messages) {
      const segs = m.topic.split("/").filter(Boolean);
      let cur = root;
      let path = "";
      for (const seg of segs) {
        path = path ? `${path}/${seg}` : seg;
        let child = cur.children.get(seg);
        if (!child) {
          child = { name: seg, fullPath: path, count: 0, children: new Map() };
          cur.children.set(seg, child);
        }
        child.count += 1;
        cur = child;
      }
    }
    return root;
  }, [messages]);

  const numericSeries = useMemo(() => {
    const relevant = selectedTopicPrefix
      ? messages.filter(
          (m) =>
            m.topic === selectedTopicPrefix ||
            m.topic.startsWith(`${selectedTopicPrefix}/`)
        )
      : messages;
    const pts: number[] = [];
    for (let i = relevant.length - 1; i >= 0; i--) {
      const n = extractFirstNumericSample(relevant[i].payload);
      if (n !== null) pts.push(n);
    }
    return pts.slice(-36);
  }, [messages, selectedTopicPrefix]);

  const renderNode = (node: TopicNode, depth: number): React.ReactNode => {
    const isFolded = Boolean(folded[node.fullPath]);
    const hasKids = node.children.size > 0;
    const active = selectedTopicPrefix === node.fullPath;
    return (
      <React.Fragment key={node.fullPath}>
        <div
          className={`fs-tree-row ${active ? "selected" : ""}`}
          style={{ paddingLeft: 6 + depth * 12 }}
          onClick={() =>
            onSelectTopicPrefix(active ? "" : node.fullPath)
          }
        >
          {hasKids ? (
            <span
              onClick={(e) => {
                e.stopPropagation();
                setFolded((prev) => ({
                  ...prev,
                  [node.fullPath]: !prev[node.fullPath],
                }));
              }}
            >
              {isFolded ? <ChevronRight size={10} /> : <ChevronDown size={10} />}
            </span>
          ) : (
            <span style={{ width: 10 }} />
          )}
          <Folder size={11} color="var(--fs-accent)" />
          <span
            className="fs-mono"
            style={{
              flex: 1,
              fontSize: 11,
              overflow: "hidden",
              textOverflow: "ellipsis",
              whiteSpace: "nowrap",
            }}
          >
            {node.name}
          </span>
          <span className="fs-tree-count">{node.count}</span>
        </div>
        {!isFolded &&
          Array.from(node.children.values()).map((ch) =>
            renderNode(ch, depth + 1)
          )}
      </React.Fragment>
    );
  };

  if (messages.length === 0) return null;

  const minVal = numericSeries.length > 0 ? Math.min(...numericSeries) : 0;
  const maxVal = numericSeries.length > 0 ? Math.max(...numericSeries) : 1;
  const span = Math.max(1e-6, maxVal - minVal);
  const sparkPoints =
    numericSeries.length >= 2
      ? numericSeries
          .map((v, idx) => {
            const x = (idx / (numericSeries.length - 1)) * 220;
            const y = 34 - ((v - minVal) / span) * 28 - 3;
            return `${x.toFixed(1)},${y.toFixed(1)}`;
          })
          .join(" ")
      : "";

  return (
    <div
      style={{
        display: "grid",
        gridTemplateColumns: numericSeries.length >= 2 ? "1fr 250px" : "1fr",
        gap: 10,
        padding: 8,
        borderRadius: 6,
        background: "var(--fs-listing)",
        border: "1px solid var(--fs-track)",
      }}
    >
      <div style={{ maxHeight: 130, overflowY: "auto" }}>
        <div
          style={{
            fontSize: 11,
            fontWeight: 600,
            color: "var(--fs-muted)",
            marginBottom: 4,
          }}
        >
          {t("mqtt.topicTree")}
        </div>
        {Array.from(tree.children.values()).map((ch) => renderNode(ch, 0))}
      </div>

      {numericSeries.length >= 2 && (
        <div
          style={{
            display: "flex",
            flexDirection: "column",
            justifyContent: "space-between",
            padding: "4px 8px",
            borderRadius: 5,
            background: "var(--fs-surface)",
          }}
        >
          <div
            className="fs-mono"
            style={{
              display: "flex",
              justifyContent: "space-between",
              fontSize: 10.5,
            }}
          >
            <span>{selectedTopicPrefix || "Telemetry"}</span>
            <strong style={{ color: "var(--fs-copper, #F39C75)" }}>
              {numericSeries[numericSeries.length - 1]}
            </strong>
          </div>
          <svg width="220" height="36" viewBox="0 0 220 36">
            <polyline
              fill="none"
              stroke="var(--fs-copper, #F39C75)"
              strokeWidth="1.8"
              points={sparkPoints}
            />
          </svg>
          <div
            className="fs-mono"
            style={{
              display: "flex",
              justifyContent: "space-between",
              fontSize: 9.5,
              color: "var(--fs-muted)",
            }}
          >
            <span>min {minVal}</span>
            <span>max {maxVal}</span>
          </div>
        </div>
      )}
    </div>
  );
};
