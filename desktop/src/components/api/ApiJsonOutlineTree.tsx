import React, { useEffect, useMemo, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { ChevronDown, ChevronRight, Copy } from "lucide-react";
import { useI18n } from "../../i18n";
import { WorkbenchFloatingContextMenu } from "../WorkbenchChrome";
import { SmartEntityLensFloatingItems } from "../workbench/smartEntityLens";

export interface ApiJsonOutlineTreeProps {
  source: string;
  searchQuery?: string;
  onToast: (msg: string) => void;
}

type LazyJsonValueKind =
  | "object"
  | "array"
  | "string"
  | "number"
  | "boolean"
  | "null";

interface LazyJsonSliceEntry {
  keyLabel: string | null;
  kind: LazyJsonValueKind;
  start: number;
  end: number;
  countHint?: number;
}

interface ParsedContainerChildren {
  entries: LazyJsonSliceEntry[];
}

const DEFAULT_PAGE_SIZE = 200;
const LOAD_MORE_STEP = 500;

function skipWs(src: string, idx: number): number {
  const len = src.length;
  while (idx < len) {
    const c = src.charCodeAt(idx);
    if (c === 32 || c === 9 || c === 10 || c === 13) idx++;
    else break;
  }
  return idx;
}

function scanStringEnd(src: string, quotePos: number): number {
  const len = src.length;
  let i = quotePos + 1;
  while (i < len) {
    const c = src.charCodeAt(i);
    if (c === 92) {
      i += 2;
      continue;
    }
    if (c === 34) {
      return i + 1;
    }
    i++;
  }
  return len;
}

function scanValueSpan(
  src: string,
  pos: number
): { kind: LazyJsonValueKind; start: number; end: number; topCount?: number } | null {
  const i = skipWs(src, pos);
  if (i >= src.length) return null;
  const ch = src[i];
  if (ch === '"') {
    const end = scanStringEnd(src, i);
    return { kind: "string", start: i, end };
  }
  if (ch === "{" || ch === "[") {
    const isObj = ch === "{";
    const len = src.length;
    let cur = i + 1;
    let depth = 1;
    let topCommas = 0;
    let sawTopContent = false;
    while (cur < len && depth > 0) {
      const c = src[cur];
      if (c === '"') {
        if (depth === 1) sawTopContent = true;
        cur = scanStringEnd(src, cur);
        continue;
      }
      if (c === "{" || c === "[") {
        if (depth === 1) sawTopContent = true;
        depth++;
        cur++;
        continue;
      }
      if (c === "}" || c === "]") {
        depth--;
        cur++;
        continue;
      }
      if (depth === 1) {
        if (c === ",") topCommas++;
        else if (c !== " " && c !== "\t" && c !== "\r" && c !== "\n") {
          sawTopContent = true;
        }
      }
      cur++;
    }
    return {
      kind: isObj ? "object" : "array",
      start: i,
      end: cur,
      topCount: sawTopContent ? topCommas + 1 : 0,
    };
  }
  let end = i;
  while (end < src.length) {
    const c = src[end];
    if (
      c === " " ||
      c === "\t" ||
      c === "\r" ||
      c === "\n" ||
      c === "," ||
      c === "}" ||
      c === "]"
    ) {
      break;
    }
    end++;
  }
  const lit = src.slice(i, end);
  if (!lit) return null;
  const kind: LazyJsonValueKind =
    lit === "null"
      ? "null"
      : lit === "true" || lit === "false"
      ? "boolean"
      : "number";
  return { kind, start: i, end };
}

function decodeJsonKeyString(rawQuoted: string): string {
  try {
    return String(JSON.parse(rawQuoted));
  } catch {
    return rawQuoted.slice(1, -1);
  }
}

function parseDirectChildren(
  src: string,
  containerStart: number,
  containerEnd: number,
  kind: "object" | "array"
): ParsedContainerChildren {
  const entries: LazyJsonSliceEntry[] = [];
  let cur = skipWs(src, containerStart + 1);
  const limit = Math.min(src.length, containerEnd);

  if (kind === "object") {
    while (cur < limit) {
      cur = skipWs(src, cur);
      if (cur >= limit || src[cur] === "}") break;
      if (src[cur] !== '"') break;
      const keyEnd = scanStringEnd(src, cur);
      const keyLabel = decodeJsonKeyString(src.slice(cur, keyEnd));
      cur = skipWs(src, keyEnd);
      if (src[cur] !== ":") break;
      cur = skipWs(src, cur + 1);
      const span = scanValueSpan(src, cur);
      if (!span) break;
      entries.push({
        keyLabel,
        kind: span.kind,
        start: span.start,
        end: span.end,
        countHint: span.topCount,
      });
      cur = skipWs(src, span.end);
      if (src[cur] === ",") {
        cur++;
        continue;
      }
      break;
    }
  } else {
    let elemIdx = 0;
    while (cur < limit) {
      cur = skipWs(src, cur);
      if (cur >= limit || src[cur] === "]") break;
      const span = scanValueSpan(src, cur);
      if (!span) break;
      entries.push({
        keyLabel: `[${elemIdx++}]`,
        kind: span.kind,
        start: span.start,
        end: span.end,
        countHint: span.topCount,
      });
      cur = skipWs(src, span.end);
      if (src[cur] === ",") {
        cur++;
        continue;
      }
      break;
    }
  }
  return { entries };
}

function buildJsonDotPath(parentPath: string, keyLabel: string | null): string {
  if (!keyLabel) return parentPath || "$";
  if (keyLabel.startsWith("[") && keyLabel.endsWith("]")) {
    const idx = keyLabel.slice(1, -1);
    return parentPath === "$" ? `$.${idx}` : `${parentPath}.${idx}`;
  }
  return parentPath === "$" ? `$.${keyLabel}` : `${parentPath}.${keyLabel}`;
}

function nodeColorForKind(kind: LazyJsonValueKind): string {
  switch (kind) {
    case "string":
      return "var(--fs-good)";
    case "number":
      return "var(--fs-warning)";
    case "boolean":
    case "null":
      return "var(--fs-accent)";
    case "object":
    case "array":
    default:
      return "var(--fs-muted)";
  }
}

export const ApiJsonOutlineTree: React.FC<ApiJsonOutlineTreeProps> = ({
  source,
  searchQuery = "",
  onToast,
}) => {
  const { t } = useI18n();

  const rootEntry = useMemo<{
    ok: true;
    entry: LazyJsonSliceEntry;
  } | { ok: false; error: string }>(() => {
    try {
      JSON.parse(source);
    } catch (err) {
      return {
        ok: false,
        error: err instanceof Error ? err.message : String(err),
      };
    }
    const span = scanValueSpan(source, 0);
    if (!span) return { ok: false, error: "Empty JSON input" };
    return {
      ok: true,
      entry: {
        keyLabel: null,
        kind: span.kind,
        start: span.start,
        end: span.end,
        countHint: span.topCount,
      },
    };
  }, [source]);

  const [expandedPaths, setExpandedPaths] = useState<Set<string>>(
    () => new Set(["$"])
  );
  const [pageLimits, setPageLimits] = useState<Record<string, number>>({});
  const [childrenCache] = useState<Map<number, ParsedContainerChildren>>(
    () => new Map()
  );
  const [nodeCtxMenu, setNodeCtxMenu] = useState<{
    x: number;
    y: number;
    path: string;
    value: string;
    fieldHint?: string;
    isScalar: boolean;
  } | null>(null);

  useEffect(() => {
    childrenCache.clear();
    setPageLimits({});
    if (!rootEntry.ok) {
      setExpandedPaths(new Set(["$"]));
      return;
    }
    const initial = new Set<string>(["$"]);
    const r = rootEntry.entry;
    if (
      r.kind === "object" &&
      (r.countHint ?? 0) > 0 &&
      (r.countHint ?? 0) <= 24
    ) {
      const parsed = parseDirectChildren(source, r.start, r.end, "object");
      childrenCache.set(r.start, parsed);
      for (const child of parsed.entries) {
        initial.add(buildJsonDotPath("$", child.keyLabel));
      }
    }
    setExpandedPaths(initial);
  }, [source, rootEntry, childrenCache]);

  if (!rootEntry.ok) {
    return (
      <div
        style={{
          padding: 10,
          fontSize: 11.5,
          color: "var(--fs-warning)",
        }}
      >
        {t("JSON 格式错误")}：{rootEntry.error}
      </div>
    );
  }

  const getContainerChildren = (
    entry: LazyJsonSliceEntry
  ): ParsedContainerChildren => {
    const cached = childrenCache.get(entry.start);
    if (cached) return cached;
    const parsed = parseDirectChildren(
      source,
      entry.start,
      entry.end,
      entry.kind === "object" ? "object" : "array"
    );
    childrenCache.set(entry.start, parsed);
    return parsed;
  };

  const queryLower = searchQuery.trim().toLowerCase();

  const renderEntry = (
    entry: LazyJsonSliceEntry,
    depth: number,
    path: string,
    parentKeyHint?: string
  ): React.ReactNode => {
    const isContainer = entry.kind === "object" || entry.kind === "array";
    const totalCount = entry.countHint ?? 0;
    const hasChildren = isContainer && totalCount > 0;

    if (queryLower) {
      const rawSlice = source.slice(entry.start, entry.end);
      const keyHit = Boolean(
        entry.keyLabel && entry.keyLabel.toLowerCase().includes(queryLower)
      );
      const sliceHit = rawSlice.toLowerCase().includes(queryLower);
      if (!keyHit && !sliceHit) return null;
    }

    const isExpanded = queryLower ? depth < 4 : expandedPaths.has(path);
    const rawLiteral = isContainer
      ? source.slice(entry.start, entry.end)
      : source.slice(entry.start, entry.end);
    const valuePreview =
      entry.kind === "object"
        ? `{ ${totalCount} }`
        : entry.kind === "array"
        ? `[ ${totalCount} ]`
        : rawLiteral.length > 420
        ? `${rawLiteral.slice(0, 420)}…`
        : rawLiteral;

    const copyableValue =
      entry.kind === "string"
        ? decodeJsonKeyString(rawLiteral)
        : rawLiteral;

    const isArrayIndexKey = Boolean(
      entry.keyLabel &&
        entry.keyLabel.startsWith("[") &&
        entry.keyLabel.endsWith("]")
    );
    const effectiveFieldHint = !isArrayIndexKey
      ? entry.keyLabel || parentKeyHint
      : parentKeyHint;

    let visibleChildren: LazyJsonSliceEntry[] = [];
    let hiddenRemaining = 0;
    if (hasChildren && isExpanded) {
      const allChildren = getContainerChildren(entry).entries;
      const limit = pageLimits[path] ?? DEFAULT_PAGE_SIZE;
      visibleChildren = allChildren.slice(0, limit);
      hiddenRemaining = Math.max(0, allChildren.length - visibleChildren.length);
    }

    return (
      <React.Fragment key={path}>
        <div
          className="fs-mono"
          onContextMenu={(e) => {
            e.preventDefault();
            e.stopPropagation();
            setNodeCtxMenu({
              x: e.clientX,
              y: e.clientY,
              path,
              value: copyableValue,
              fieldHint: effectiveFieldHint || undefined,
              isScalar: !isContainer && entry.kind !== "null",
            });
          }}
          style={{
            display: "flex",
            alignItems: "center",
            gap: 5,
            minHeight: 23,
            padding: `1px 8px 1px ${8 + depth * 14}px`,
            fontSize: 11.5,
            borderRadius: 4,
          }}
        >
          {hasChildren ? (
            <button
              type="button"
              className="fs-btn-icon sm"
              style={{ width: 16, height: 16 }}
              onClick={() =>
                setExpandedPaths((prev) => {
                  const next = new Set(prev);
                  if (next.has(path)) next.delete(path);
                  else next.add(path);
                  return next;
                })
              }
            >
              {isExpanded ? (
                <ChevronDown size={11} />
              ) : (
                <ChevronRight size={11} />
              )}
            </button>
          ) : (
            <span style={{ width: 16, flexShrink: 0 }} />
          )}

          {entry.keyLabel !== null ? (
            <>
              <span
                title={t("点击复制 JSON 路径")}
                onClick={async () => {
                  await writeText(path);
                  onToast(`${t("common.copied")} (${path})`);
                }}
                style={{
                  color: "var(--fs-accent)",
                  fontWeight: 500,
                  cursor: "pointer",
                }}
              >
                {entry.keyLabel}
              </span>
              <span style={{ color: "var(--fs-muted)" }}>:</span>
            </>
          ) : (
            <span style={{ color: "var(--fs-muted)" }}>{t("根")}</span>
          )}

          <span
            title={
              isContainer
                ? t("点击展开或折叠节点")
                : t("点击复制节点值")
            }
            onClick={async () => {
              if (hasChildren) {
                setExpandedPaths((prev) => {
                  const next = new Set(prev);
                  if (next.has(path)) next.delete(path);
                  else next.add(path);
                  return next;
                });
              } else {
                await writeText(copyableValue);
                onToast(t("common.copied"));
              }
            }}
            style={{
              color: nodeColorForKind(entry.kind),
              cursor: "pointer",
              overflow: "hidden",
              textOverflow: "ellipsis",
              whiteSpace: "nowrap",
              flex: 1,
            }}
          >
            {valuePreview}
          </span>

          <button
            type="button"
            className="fs-btn-icon sm"
            style={{ width: 18, height: 18, opacity: 0.72 }}
            title={`${t("复制路径")}: ${path}`}
            onClick={async () => {
              await writeText(path);
              onToast(`${t("common.copied")}: ${path}`);
            }}
          >
            <Copy size={10} />
          </button>
        </div>

        {hasChildren &&
          isExpanded &&
          visibleChildren.map((child) =>
            renderEntry(
              child,
              depth + 1,
              buildJsonDotPath(path, child.keyLabel),
              effectiveFieldHint
            )
          )}

        {hasChildren && isExpanded && hiddenRemaining > 0 && (
          <div
            style={{
              display: "flex",
              alignItems: "center",
              gap: 8,
              padding: `3px 8px 3px ${24 + (depth + 1) * 14}px`,
            }}
          >
            <button
              type="button"
              className="fs-btn compact"
              onClick={() =>
                setPageLimits((prev) => ({
                  ...prev,
                  [path]:
                    (prev[path] ?? DEFAULT_PAGE_SIZE) + LOAD_MORE_STEP,
                }))
              }
            >
              {`加载更多条目（已显示 ${visibleChildren.length} / ${
                visibleChildren.length + hiddenRemaining
              }）`}
            </button>
            {hiddenRemaining > LOAD_MORE_STEP && (
              <button
                type="button"
                className="fs-btn compact"
                onClick={() =>
                  setPageLimits((prev) => ({
                    ...prev,
                    [path]: visibleChildren.length + hiddenRemaining,
                  }))
                }
              >
                {`显示全部 (${visibleChildren.length + hiddenRemaining})`}
              </button>
            )}
          </div>
        )}
      </React.Fragment>
    );
  };

  return (
    <div
      style={{
        flex: 1,
        minHeight: 0,
        display: "flex",
        flexDirection: "column",
        border: "1px solid var(--fs-track)",
        borderRadius: 5,
        background: "var(--fs-surface)",
        overflow: "hidden",
      }}
    >
      <div
        style={{
          display: "flex",
          alignItems: "center",
          gap: 6,
          padding: "4px 8px",
          borderBottom: "1px solid var(--fs-track)",
          fontSize: 11,
          color: "var(--fs-muted)",
        }}
      >
        <span>{t("点击键名复制 JSON 路径，点击值复制原始字面量")}</span>
        <div style={{ flex: 1 }} />
        <button
          type="button"
          className="fs-btn compact"
          onClick={() => {
            const next = new Set<string>(["$"]);
            const r = rootEntry.entry;
            if (r.kind === "object" || r.kind === "array") {
              const top = getContainerChildren(r).entries;
              const limit = pageLimits["$"] ?? DEFAULT_PAGE_SIZE;
              for (const child of top.slice(0, limit)) {
                next.add(buildJsonDotPath("$", child.keyLabel));
              }
            }
            setExpandedPaths(next);
          }}
        >
          {t("展开顶层")}
        </button>
        <button
          type="button"
          className="fs-btn compact"
          onClick={() => setExpandedPaths(new Set(["$"]))}
        >
          {t("折叠全部")}
        </button>
      </div>

      <div
        style={{ flex: 1, overflowY: "auto", padding: "4px 0" }}
        onClick={() => setNodeCtxMenu(null)}
      >
        {renderEntry(rootEntry.entry, 0, "$")}
      </div>

      {nodeCtxMenu && (
        <WorkbenchFloatingContextMenu
          x={nodeCtxMenu.x}
          y={nodeCtxMenu.y}
          onClose={() => setNodeCtxMenu(null)}
        >
          <button
            type="button"
            className="fs-ctx-item"
            onClick={async () => {
              await writeText(nodeCtxMenu.value);
              onToast(t("common.copied"));
              setNodeCtxMenu(null);
            }}
          >
            <span>{t("common.copy")}</span>
          </button>
          <button
            type="button"
            className="fs-ctx-item"
            onClick={async () => {
              await writeText(nodeCtxMenu.path);
              onToast(`${t("common.copied")}: ${nodeCtxMenu.path}`);
              setNodeCtxMenu(null);
            }}
          >
            <span>{`${t("复制路径")} (${nodeCtxMenu.path})`}</span>
          </button>
          {nodeCtxMenu.isScalar && nodeCtxMenu.value.trim() && (
            <SmartEntityLensFloatingItems
              value={nodeCtxMenu.value}
              fieldHint={nodeCtxMenu.fieldHint}
              onAfterSelect={() => setNodeCtxMenu(null)}
            />
          )}
        </WorkbenchFloatingContextMenu>
      )}
    </div>
  );
};
