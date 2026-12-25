import React, { useMemo, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  AlertTriangle,
  ChevronDown,
  ChevronRight,
  Copy,
} from "lucide-react";
import { useI18n } from "../../i18n";
import {
  type JsonOutlineNode,
  parseLosslessJsonOutline,
  WorkbenchFloatingContextMenu,
} from "../WorkbenchChrome";
import { SmartEntityLensFloatingItems } from "../workbench/smartEntityLens";

export interface ApiJsonOutlineTreeProps {
  source: string;
  searchQuery?: string;
  onToast: (msg: string) => void;
}

function buildJsonDotPath(parentPath: string, keyLabel: string | null): string {
  if (!keyLabel) return parentPath || "$";
  if (keyLabel.startsWith("[") && keyLabel.endsWith("]")) {
    const idx = keyLabel.slice(1, -1);
    return parentPath === "$" ? `$.${idx}` : `${parentPath}.${idx}`;
  }
  return parentPath === "$" ? `$.${keyLabel}` : `${parentPath}.${keyLabel}`;
}

function nodeColorForKind(kind: JsonOutlineNode["valueKind"]): string {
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
  const parsed = useMemo(
    () => parseLosslessJsonOutline(source, 1000),
    [source]
  );
  const [collapsedIds, setCollapsedIds] = useState<Set<string>>(() => new Set());
  const [nodeCtxMenu, setNodeCtxMenu] = useState<{
    x: number;
    y: number;
    path: string;
    value: string;
    fieldHint?: string;
    isScalar: boolean;
  } | null>(null);

  const allContainerIds = useMemo(() => {
    if (!parsed.ok) return [] as string[];
    const ids: string[] = [];
    const walk = (n: JsonOutlineNode) => {
      if (n.children && n.children.length > 0) {
        ids.push(n.id);
        for (const c of n.children) walk(c);
      }
    };
    walk(parsed.root);
    return ids;
  }, [parsed]);

  if (!parsed.ok) {
    return (
      <div
        style={{
          padding: 10,
          fontSize: 11.5,
          color: "var(--fs-warning)",
        }}
      >
        {t("JSON 格式错误")}：{parsed.error}
      </div>
    );
  }

  const queryLower = searchQuery.trim().toLowerCase();

  const matchesSearch = (node: JsonOutlineNode): boolean => {
    if (!queryLower) return true;
    const selfHit =
      (node.keyLabel && node.keyLabel.toLowerCase().includes(queryLower)) ||
      node.valuePreview.toLowerCase().includes(queryLower);
    if (selfHit) return true;
    return Boolean(node.children?.some(matchesSearch));
  };

  const renderNode = (
    node: JsonOutlineNode,
    depth: number,
    path: string,
    parentKeyHint?: string
  ): React.ReactNode => {
    if (!matchesSearch(node)) return null;
    const hasChildren = Boolean(node.children && node.children.length > 0);
    const isCollapsed = !queryLower && collapsedIds.has(node.id);
    const copyableValue =
      node.valueKind === "string"
        ? (() => {
            try {
              return String(JSON.parse(node.valuePreview));
            } catch {
              return node.valuePreview;
            }
          })()
        : node.valuePreview;
    const isArrayIndexKey = Boolean(
      node.keyLabel && node.keyLabel.startsWith("[") && node.keyLabel.endsWith("]")
    );
    const effectiveFieldHint = !isArrayIndexKey
      ? node.keyLabel || parentKeyHint
      : parentKeyHint;

    return (
      <React.Fragment key={node.id}>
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
              isScalar:
                node.valueKind !== "object" &&
                node.valueKind !== "array" &&
                node.valueKind !== "null",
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
                setCollapsedIds((prev) => {
                  const next = new Set(prev);
                  if (next.has(node.id)) next.delete(node.id);
                  else next.add(node.id);
                  return next;
                })
              }
            >
              {isCollapsed ? (
                <ChevronRight size={11} />
              ) : (
                <ChevronDown size={11} />
              )}
            </button>
          ) : (
            <span style={{ width: 16, flexShrink: 0 }} />
          )}

          {node.keyLabel !== null ? (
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
                {node.keyLabel}
              </span>
              <span style={{ color: "var(--fs-muted)" }}>:</span>
            </>
          ) : (
            <span style={{ color: "var(--fs-muted)" }}>{t("根")}</span>
          )}

          <span
            title={t("点击复制节点值")}
            onClick={async () => {
              await writeText(copyableValue);
              onToast(t("common.copied"));
            }}
            style={{
              color: nodeColorForKind(node.valueKind),
              cursor: "pointer",
              overflow: "hidden",
              textOverflow: "ellipsis",
              whiteSpace: "nowrap",
              flex: 1,
            }}
          >
            {node.valuePreview}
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
          !isCollapsed &&
          node.children!.map((child) =>
            renderNode(
              child,
              depth + 1,
              buildJsonDotPath(path, child.keyLabel),
              effectiveFieldHint
            )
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
          onClick={() => setCollapsedIds(new Set())}
        >
          {t("展开全部")}
        </button>
        <button
          type="button"
          className="fs-btn compact"
          onClick={() =>
            setCollapsedIds(
              new Set(allContainerIds.filter((id) => id !== "root"))
            )
          }
        >
          {t("折叠全部")}
        </button>
      </div>

      {parsed.truncated && (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 6,
            padding: "5px 8px",
            background: "var(--fs-listing)",
            borderBottom: "1px solid var(--fs-track)",
            fontSize: 11,
            color: "var(--fs-warning)",
          }}
        >
          <AlertTriangle size={12} />
          <span>
            {t("节点超过 1,000 个预览上限，其余条目请在正文中查看")}
          </span>
        </div>
      )}

      <div
        style={{ flex: 1, overflowY: "auto", padding: "4px 0" }}
        onClick={() => setNodeCtxMenu(null)}
      >
        {renderNode(parsed.root, 0, "$")}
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
