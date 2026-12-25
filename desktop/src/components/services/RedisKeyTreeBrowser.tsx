import React, { useMemo, useState } from "react";
import { ChevronDown, ChevronRight, Folder, KeyRound } from "lucide-react";
import { useI18n } from "../../i18n";
import {
  WorkbenchConfirmAlert,
  WorkbenchFloatingContextMenu,
  WorkbenchSegmented,
} from "../WorkbenchChrome";
import {
  batchSetRedisPrefixTtl,
  batchUnlinkRedisPrefix,
  exportRedisPrefixJson,
  sampleRedisPrefixMemory,
} from "./redisMsgpackAndPrefixTools";
import type { RedisKeySummary } from "./ServicePageHeader";

interface TreeFolderNode {
  name: string;
  fullPrefix: string;
  children: Map<string, TreeFolderNode>;
  leaves: RedisKeySummary[];
  totalCount: number;
}

type FlattenedTreeRow =
  | {
      kind: "folder";
      id: string;
      depth: number;
      name: string;
      totalCount: number;
      expanded: boolean;
    }
  | {
      kind: "leaf";
      id: string;
      depth: number;
      label: string;
      summary: RedisKeySummary;
    };

function splitRedisNamespace(key: string): string[] {
  const sep = key.includes(":") ? ":" : key.includes("/") ? "/" : "";
  if (!sep) return [key];
  const raw = key.split(sep).filter((p) => p.length > 0);
  if (raw.length <= 1) return [key];
  return raw.length > 6
    ? [...raw.slice(0, 5), raw.slice(5).join(sep)]
    : raw;
}

const ROW_H = 25;
const VIEWPORT_H = 310;

export const RedisKeyTreeBrowser: React.FC<{
  sessionId?: number | null;
  keys: RedisKeySummary[];
  selectedKeyName?: string | null;
  nextCursor: string;
  onSelectKey: (key: string) => void;
  onLoadMoreAppend: () => void;
  onRescan?: () => void;
  onStatusMessage?: (msg: string) => void;
}> = ({
  sessionId,
  keys,
  selectedKeyName,
  nextCursor,
  onSelectKey,
  onLoadMoreAppend,
  onRescan,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [viewMode, setViewMode] = useState<"flat" | "tree">("tree");
  const [expanded, setExpanded] = useState<Set<string>>(() => new Set());
  const [scrollTop, setScrollTop] = useState(0);
  const [folderCtx, setFolderCtx] = useState<{
    x: number;
    y: number;
    prefix: string;
  } | null>(null);
  const [ttlModalPrefix, setTtlModalPrefix] = useState<string | null>(null);
  const [ttlInput, setTtlInput] = useState("3600");
  const [unlinkConfirmPrefix, setUnlinkConfirmPrefix] = useState<string | null>(
    null
  );

  const flattenedRows = useMemo<FlattenedTreeRow[]>(() => {
    if (viewMode === "flat") {
      return keys.map((k) => ({
        kind: "leaf",
        id: `leaf:${k.key}`,
        depth: 0,
        label: k.key,
        summary: k,
      }));
    }

    const root: TreeFolderNode = {
      name: "",
      fullPrefix: "",
      children: new Map(),
      leaves: [],
      totalCount: 0,
    };

    for (const item of keys) {
      const segments = splitRedisNamespace(item.key);
      if (segments.length <= 1) {
        root.leaves.push(item);
        continue;
      }
      let cur = root;
      let acc = "";
      for (let i = 0; i < segments.length - 1; i++) {
        const seg = segments[i];
        acc = acc ? `${acc}:${seg}` : seg;
        let child = cur.children.get(seg);
        if (!child) {
          child = {
            name: seg,
            fullPrefix: acc,
            children: new Map(),
            leaves: [],
            totalCount: 0,
          };
          cur.children.set(seg, child);
        }
        child.totalCount += 1;
        cur = child;
      }
      cur.leaves.push(item);
    }

    const rows: FlattenedTreeRow[] = [];
    const walk = (node: TreeFolderNode, depth: number) => {
      const folders = Array.from(node.children.values()).sort((a, b) =>
        a.name.localeCompare(b.name)
      );
      for (const f of folders) {
        const isOpen = expanded.has(f.fullPrefix);
        rows.push({
          kind: "folder",
          id: `dir:${f.fullPrefix}`,
          depth,
          name: f.name,
          totalCount: f.totalCount,
          expanded: isOpen,
        });
        if (isOpen) {
          walk(f, depth + 1);
        }
      }
      for (const lf of node.leaves) {
        const segs = splitRedisNamespace(lf.key);
        rows.push({
          kind: "leaf",
          id: `leaf:${lf.key}`,
          depth,
          label: depth > 0 ? segs[segs.length - 1] || lf.key : lf.key,
          summary: lf,
        });
      }
    };
    walk(root, 0);
    return rows;
  }, [keys, viewMode, expanded]);

  const totalHeight = flattenedRows.length * ROW_H;
  const startIdx = Math.max(0, Math.floor(scrollTop / ROW_H) - 6);
  const endIdx = Math.min(
    flattenedRows.length,
    Math.ceil((scrollTop + VIEWPORT_H) / ROW_H) + 6
  );
  const visibleSlice = flattenedRows.slice(startIdx, endIdx);

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
      <div
        style={{
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
          gap: 8,
        }}
      >
        <span className="fs-mono" style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {nextCursor === "0"
            ? `${keys.length} ${t("个键")} · ${t("游标归零")}`
            : `${keys.length} ${t("个键")} · ${t("游标")} ${nextCursor}`}
        </span>
        <div style={{ width: 152 }}>
          <WorkbenchSegmented
            value={viewMode}
            onChange={(m) => {
              setViewMode(m);
              setScrollTop(0);
            }}
            options={[
              { value: "tree", label: t("redis.viewTree") },
              { value: "flat", label: t("redis.viewFlat") },
            ]}
          />
        </div>
      </div>

      <div
        onScroll={(e) => setScrollTop(e.currentTarget.scrollTop)}
        style={{
          height: VIEWPORT_H,
          overflowY: "auto",
          padding: 4,
          borderRadius: 5,
          background: "var(--fs-listing)",
          border: "1px solid var(--fs-track)",
          position: "relative",
        }}
      >
        {keys.length === 0 ? (
          <div style={{ padding: 8, fontSize: 11, color: "var(--fs-muted)" }}>
            {t("本批没有匹配键。")}
          </div>
        ) : (
          <div style={{ height: totalHeight, position: "relative" }}>
            {visibleSlice.map((row, offset) => {
              const absIdx = startIdx + offset;
              const top = absIdx * ROW_H;
              if (row.kind === "folder") {
                const prefix = row.id.slice(4);
                return (
                  <div
                    key={row.id}
                    className="fs-tree-row"
                    style={{
                      position: "absolute",
                      top,
                      left: 0,
                      right: 0,
                      height: ROW_H,
                      paddingLeft: 6 + row.depth * 13,
                    }}
                    onClick={() =>
                      setExpanded((prev) => {
                        const copy = new Set(prev);
                        if (copy.has(prefix)) copy.delete(prefix);
                        else copy.add(prefix);
                        return copy;
                      })
                    }
                    onContextMenu={(e) => {
                      if (!sessionId) return;
                      e.preventDefault();
                      e.stopPropagation();
                      setFolderCtx({
                        x: e.clientX,
                        y: e.clientY,
                        prefix,
                      });
                    }}
                  >
                    {row.expanded ? (
                      <ChevronDown size={11} color="var(--fs-muted)" />
                    ) : (
                      <ChevronRight size={11} color="var(--fs-muted)" />
                    )}
                    <Folder size={12} color="var(--fs-accent)" />
                    <span
                      className="fs-mono"
                      style={{
                        flex: 1,
                        fontWeight: 600,
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      {row.name}
                    </span>
                    <span
                      className="fs-mono"
                      style={{ fontSize: 10, color: "var(--fs-muted)" }}
                    >
                      {row.totalCount}
                    </span>
                  </div>
                );
              }

              const k = row.summary;
              const sel = selectedKeyName === k.key;
              return (
                <div
                  key={row.id}
                  className={`fs-tree-row ${sel ? "selected" : ""}`}
                  title={k.key}
                  style={{
                    position: "absolute",
                    top,
                    left: 0,
                    right: 0,
                    height: ROW_H,
                    paddingLeft: 6 + row.depth * 13,
                  }}
                  onClick={() => onSelectKey(k.key)}
                >
                  <KeyRound size={10} color="var(--fs-muted)" />
                  <span
                    className="fs-mono"
                    style={{
                      fontSize: 9.5,
                      color: "var(--fs-accent)",
                      textTransform: "uppercase",
                      width: 44,
                      flexShrink: 0,
                    }}
                  >
                    {k.keyType}
                  </span>
                  <span
                    className="fs-mono"
                    style={{
                      flex: 1,
                      overflow: "hidden",
                      textOverflow: "ellipsis",
                      whiteSpace: "nowrap",
                    }}
                  >
                    {row.label}
                  </span>
                </div>
              );
            })}
          </div>
        )}
      </div>

      {nextCursor !== "0" && (
        <button
          type="button"
          className="fs-btn compact"
          onClick={onLoadMoreAppend}
        >
          {t("redis.loadMoreAppend")}
        </button>
      )}

      {folderCtx && sessionId && (
        <WorkbenchFloatingContextMenu
          x={folderCtx.x}
          y={folderCtx.y}
          onClose={() => setFolderCtx(null)}
        >
          <div className="fs-popup-hdr">{folderCtx.prefix}:*</div>
          <div className="fs-ctx-sep" />
          <button
            type="button"
            className="fs-ctx-item"
            onClick={async () => {
              const p = folderCtx.prefix;
              setFolderCtx(null);
              const msg = await sampleRedisPrefixMemory(sessionId, p, keys);
              onStatusMessage?.(msg);
            }}
          >
            <span>{t("redis.prefixMemUsage")}</span>
          </button>
          <button
            type="button"
            className="fs-ctx-item"
            onClick={() => {
              const p = folderCtx.prefix;
              setFolderCtx(null);
              setTtlModalPrefix(p);
            }}
          >
            <span>{t("redis.prefixBatchTtl")}</span>
          </button>
          <button
            type="button"
            className="fs-ctx-item"
            onClick={async () => {
              const p = folderCtx.prefix;
              setFolderCtx(null);
              const cnt = await exportRedisPrefixJson(sessionId, p, keys);
              if (cnt > 0) onStatusMessage?.(`Exported ${cnt} keys`);
            }}
          >
            <span>{t("redis.prefixExportJson")}</span>
          </button>
          <div className="fs-ctx-sep" />
          <button
            type="button"
            className="fs-ctx-item danger"
            onClick={() => {
              const p = folderCtx.prefix;
              setFolderCtx(null);
              setUnlinkConfirmPrefix(p);
            }}
          >
            <span>{t("redis.prefixBatchUnlink")}</span>
          </button>
        </WorkbenchFloatingContextMenu>
      )}

      {ttlModalPrefix && sessionId && (
        <div
          className="fs-modal-backdrop"
          onClick={() => setTtlModalPrefix(null)}
        >
          <div
            className="fs-modal"
            style={{ width: 340, padding: 14, gap: 10 }}
            onClick={(e) => e.stopPropagation()}
          >
            <strong style={{ fontSize: 14 }}>
              {t("redis.prefixBatchTtl")} ({ttlModalPrefix}:*)
            </strong>
            <input
              className="fs-input fs-mono"
              value={ttlInput}
              onChange={(e) => setTtlInput(e.target.value)}
              placeholder="TTL Seconds (e.g. 3600)"
            />
            <div style={{ display: "flex", justifyContent: "flex-end", gap: 6 }}>
              <button
                type="button"
                className="fs-btn"
                onClick={() => setTtlModalPrefix(null)}
              >
                {t("common.cancel")}
              </button>
              <button
                type="button"
                className="fs-btn fs-btn-primary"
                onClick={async () => {
                  const p = ttlModalPrefix;
                  setTtlModalPrefix(null);
                  const cnt = await batchSetRedisPrefixTtl(
                    sessionId,
                    p,
                    keys,
                    Number(ttlInput) || 3600
                  );
                  onStatusMessage?.(`TTL updated for ${cnt} keys`);
                }}
              >
                {t("common.save")}
              </button>
            </div>
          </div>
        </div>
      )}

      {unlinkConfirmPrefix && sessionId && (
        <WorkbenchConfirmAlert
          title={`UNLINK ${unlinkConfirmPrefix}:* ?`}
          confirmLabel={t("common.delete")}
          danger
          onCancel={() => setUnlinkConfirmPrefix(null)}
          onConfirm={async () => {
            const p = unlinkConfirmPrefix;
            setUnlinkConfirmPrefix(null);
            const cnt = await batchUnlinkRedisPrefix(sessionId, p, keys);
            onStatusMessage?.(`UNLINK ${cnt} keys`);
            onRescan?.();
          }}
        />
      )}
    </div>
  );
};
