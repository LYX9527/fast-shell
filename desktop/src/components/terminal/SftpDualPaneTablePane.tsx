import React from "react";
import {
  ArrowDownToLine,
  ArrowUp,
  ArrowUpToLine,
  ChevronDown,
  ChevronUp,
  File as FileIcon,
  Folder,
  FolderOpen,
  FolderPlus,
  Home,
  Link2,
  ListChecks,
  RefreshCw,
  Search,
} from "lucide-react";
import { useI18n } from "../../i18n";
import type { SftpEntry } from "../../types";
import { WorkbenchCheckbox } from "../WorkbenchChrome";
import { formatSftpModeBadge } from "./SftpChmodModal";
import { formatBytesHuman } from "./sftpTransferQueue";

export type SftpSortColumn = "name" | "modified" | "size" | "kind";

export interface SftpSortSpec {
  col: SftpSortColumn;
  asc: boolean;
}

export function formatSftpModifiedUnix(sec?: number | null): string {
  if (!sec || sec <= 0) return "—";
  const d = new Date(sec * 1000);
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(
    d.getHours()
  )}:${pad(d.getMinutes())}`;
}

export function sftpEntryTypeLabel(
  entry: SftpEntry,
  t: (k: string) => string
): string {
  if (entry.kind === "dir") return t("文件夹");
  if (entry.kind === "symlink") return t("符号链接，不跟随");
  if (entry.kind === "file") {
    const dot = entry.name.lastIndexOf(".");
    if (dot > 0 && dot < entry.name.length - 1) {
      return entry.name.slice(dot + 1).toUpperCase();
    }
    return t("普通文件");
  }
  return t("其他");
}

export function sortAndFilterSftpEntries(
  entries: SftpEntry[],
  sort: SftpSortSpec,
  hideHidden: boolean,
  filterText: string
): SftpEntry[] {
  const q = filterText.trim().toLowerCase();
  const filtered = entries.filter((e) => {
    if (hideHidden && e.name.startsWith(".")) return false;
    if (q && !e.name.toLowerCase().includes(q)) return false;
    return true;
  });

  return [...filtered].sort((a, b) => {
    const aDir = a.kind === "dir" ? 1 : 0;
    const bDir = b.kind === "dir" ? 1 : 0;
    if (aDir !== bDir) return bDir - aDir;

    let cmp = 0;
    switch (sort.col) {
      case "modified":
        cmp = (a.modified ?? 0) - (b.modified ?? 0);
        break;
      case "size":
        cmp = (a.size ?? 0) - (b.size ?? 0);
        break;
      case "kind":
        cmp = a.kind.localeCompare(b.kind);
        break;
      case "name":
      default:
        cmp = a.name.localeCompare(b.name, undefined, { sensitivity: "base" });
        break;
    }
    if (cmp === 0) {
      cmp = a.name.localeCompare(b.name, undefined, { sensitivity: "base" });
    }
    return sort.asc ? cmp : -cmp;
  });
}

export interface SftpSortablePaneProps {
  zoneKind: "local" | "remote";
  zoneRef: React.RefObject<HTMLDivElement>;
  icon: React.ReactNode;
  title: string;
  subtitle: string;
  borderRight?: boolean;
  canonicalPath: string;
  parentPath: string | null;
  pathInput: string;
  onChangePathInput: (val: string) => void;
  onNavigatePath: (path: string) => void;
  onNavigateHome: () => void;
  onRefresh: () => void;
  onChooseFolder?: () => void;
  onOpenMkdir: () => void;
  loading?: boolean;
  onCancelLoading?: () => void;
  filterText: string;
  onChangeFilterText: (val: string) => void;
  actionButtonLabel: string;
  actionDisabled: boolean;
  onTriggerAction: () => void;
  batchMode: boolean;
  onToggleBatchMode: () => void;
  selectedPaths: Set<string>;
  onToggleRowSelection: (entry: SftpEntry, additive: boolean) => void;
  onDoubleClickFile?: (entry: SftpEntry) => void;
  onRowPointerDown: (e: React.MouseEvent, entry: SftpEntry) => void;
  onRowContextMenu?: (e: React.MouseEvent, entry: SftpEntry) => void;
  sort: SftpSortSpec;
  onSortCol: (col: SftpSortColumn) => void;
  rows: SftpEntry[];
  nextCursor?: string | null;
  onLoadMore?: () => void;
  dropActive: boolean;
  dropBadgeLabel: string;
  html5DropHandlers?: {
    onDragOver: (e: React.DragEvent<HTMLDivElement>) => void;
    onDragLeave: (e: React.DragEvent<HTMLDivElement>) => void;
    onDrop: (e: React.DragEvent<HTMLDivElement>) => void;
  };
}

export const SftpSortablePane: React.FC<SftpSortablePaneProps> = ({
  zoneKind,
  zoneRef,
  icon,
  title,
  subtitle,
  borderRight,
  canonicalPath,
  parentPath,
  pathInput,
  onChangePathInput,
  onNavigatePath,
  onNavigateHome,
  onRefresh,
  onChooseFolder,
  onOpenMkdir,
  loading,
  onCancelLoading,
  filterText,
  onChangeFilterText,
  actionButtonLabel,
  actionDisabled,
  onTriggerAction,
  batchMode,
  onToggleBatchMode,
  selectedPaths,
  onToggleRowSelection,
  onDoubleClickFile,
  onRowPointerDown,
  onRowContextMenu,
  sort,
  onSortCol,
  rows,
  nextCursor,
  onLoadMore,
  dropActive,
  dropBadgeLabel,
  html5DropHandlers,
}) => {
  const { t } = useI18n();

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        minHeight: 0,
        borderRight: borderRight ? "1px solid var(--fs-track)" : undefined,
      }}
    >
      {/* Pane Toolbar */}
      <div
        style={{
          height: 36,
          padding: "0 10px",
          display: "flex",
          alignItems: "center",
          gap: 6,
          background: "var(--fs-toolbar)",
          borderBottom: "1px solid var(--fs-track)",
        }}
      >
        {icon}
        <strong style={{ fontSize: 12 }}>{title}</strong>
        <span style={{ fontSize: 10.5, color: "var(--fs-muted)" }}>
          {subtitle}
        </span>
        <div style={{ flex: 1 }} />
        {onChooseFolder && (
          <button
            type="button"
            className="fs-btn-icon sm"
            title={t("选择本机目录")}
            onClick={onChooseFolder}
          >
            <FolderOpen size={12} />
          </button>
        )}
        <button
          type="button"
          className="fs-btn-icon sm"
          title={t("新建文件夹")}
          onClick={onOpenMkdir}
        >
          <FolderPlus size={12} />
        </button>
        <button
          type="button"
          className={`fs-btn-icon sm ${batchMode ? "active" : ""}`}
          title={t("批量选择")}
          onClick={onToggleBatchMode}
        >
          <ListChecks size={12} />
        </button>
      </div>

      {/* Editable Path Bar */}
      <div
        style={{
          height: 32,
          padding: "0 8px",
          display: "flex",
          alignItems: "center",
          gap: 3,
        }}
      >
        <button
          type="button"
          className="fs-btn-icon sm"
          title={t("上一级目录")}
          disabled={!parentPath}
          onClick={() => {
            if (parentPath) onNavigatePath(parentPath);
          }}
        >
          <ArrowUp size={12} />
        </button>
        <button
          type="button"
          className="fs-btn-icon sm"
          title={t("起始目录")}
          onClick={onNavigateHome}
        >
          <Home size={12} />
        </button>
        <button
          type="button"
          className="fs-btn-icon sm"
          title={t("刷新目录")}
          onClick={onRefresh}
        >
          <RefreshCw size={11} />
        </button>
        <input
          className="fs-input fs-mono"
          style={{ height: 24, fontSize: 11 }}
          value={pathInput}
          onChange={(e) => onChangePathInput(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === "Enter" && pathInput.trim()) {
              onNavigatePath(pathInput.trim());
            } else if (e.key === "Escape") {
              onChangePathInput(canonicalPath);
            }
          }}
        />
        {loading && onCancelLoading && (
          <button
            type="button"
            className="fs-btn compact"
            onClick={onCancelLoading}
          >
            {t("common.cancel")}
          </button>
        )}
      </div>

      {/* Filter + Transfer Action */}
      <div
        style={{
          padding: "4px 8px 6px",
          display: "flex",
          alignItems: "center",
          gap: 6,
        }}
      >
        <div className="fs-field-box" style={{ height: 25, flex: 1 }}>
          <Search size={12} color="var(--fs-accent)" />
          <input
            placeholder={t("筛选文件名")}
            value={filterText}
            onChange={(e) => onChangeFilterText(e.target.value)}
          />
        </div>
        <button
          type="button"
          className="fs-btn fs-btn-primary compact"
          disabled={actionDisabled}
          onClick={onTriggerAction}
        >
          {actionButtonLabel}
        </button>
      </div>

      {/* Sortable Table Header */}
      <div
        style={{
          display: "grid",
          gridTemplateColumns:
            zoneKind === "remote"
              ? "1fr 104px 112px 68px 58px"
              : "1fr 118px 74px 62px",
          alignItems: "center",
          gap: 6,
          height: 26,
          padding: "0 10px",
          background: "rgba(128, 124, 138, 0.14)",
          borderTop: "1px solid var(--fs-track)",
          borderBottom: "1px solid var(--fs-track)",
          fontSize: 10,
          fontWeight: 600,
          color: "var(--fs-muted)",
        }}
      >
        {(
          zoneKind === "remote"
            ? ([
                { col: "name", label: t("名称"), align: "left", sortable: true },
                { col: "name", label: t("sftp.permCol"), align: "left", sortable: false },
                { col: "modified", label: t("修改日期"), align: "left", sortable: true },
                { col: "size", label: t("大小"), align: "right", sortable: true },
                { col: "kind", label: t("类型"), align: "left", sortable: true },
              ] as const)
            : ([
                { col: "name", label: t("名称"), align: "left", sortable: true },
                { col: "modified", label: t("修改日期"), align: "left", sortable: true },
                { col: "size", label: t("大小"), align: "right", sortable: true },
                { col: "kind", label: t("类型"), align: "left", sortable: true },
              ] as const)
        ).map((h, hIdx) => (
          <button
            key={`${h.col}-${hIdx}`}
            type="button"
            onClick={() => h.sortable && onSortCol(h.col)}
            style={{
              border: "none",
              background: "transparent",
              color: "inherit",
              font: "inherit",
              padding: 0,
              cursor: h.sortable ? "pointer" : "default",
              textAlign: h.align,
              display: "inline-flex",
              alignItems: "center",
              justifyContent: h.align === "right" ? "flex-end" : "flex-start",
              gap: 3,
            }}
          >
            <span>{h.label}</span>
            {h.sortable && sort.col === h.col && (
              sort.asc ? <ChevronUp size={11} /> : <ChevronDown size={11} />
            )}
          </button>
        ))}
      </div>

      {loading && <div className="fs-activity-line" />}

      {/* Listing Body & Drop Target */}
      <div
        ref={zoneRef}
        data-sftp-drop-zone={zoneKind}
        className={dropActive ? "fs-drop-zone-active" : undefined}
        {...html5DropHandlers}
        style={{
          position: "relative",
          flex: 1,
          overflowY: "auto",
          padding: 4,
          background: "var(--fs-listing)",
        }}
      >
        {rows.map((entry) => {
          const isSymlink = entry.kind === "symlink";
          const selected = selectedPaths.has(entry.path);
          return (
            <div
              key={entry.path}
              className={`fs-tree-row ${selected ? "selected" : ""}`}
              style={{
                display: "grid",
                gridTemplateColumns:
                  zoneKind === "remote"
                    ? "1fr 104px 112px 68px 58px"
                    : "1fr 118px 74px 62px",
                gap: 6,
                opacity: isSymlink ? 0.6 : 1,
              }}
              title={isSymlink ? t("符号链接，不跟随") : entry.path}
              onMouseDown={(e) => onRowPointerDown(e, entry)}
              onContextMenu={(e) => {
                if (onRowContextMenu) {
                  e.preventDefault();
                  e.stopPropagation();
                  onRowContextMenu(e, entry);
                }
              }}
              onClick={(e) => {
                if (isSymlink) return;
                if (batchMode || e.metaKey || e.ctrlKey) {
                  onToggleRowSelection(entry, true);
                } else if (entry.kind === "dir") {
                  onNavigatePath(entry.path);
                } else {
                  onToggleRowSelection(entry, false);
                }
              }}
              onDoubleClick={() => {
                if (!isSymlink && !batchMode && entry.kind === "file") {
                  onDoubleClickFile?.(entry);
                }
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
                {batchMode && !isSymlink && (
                  <WorkbenchCheckbox
                    checked={selected}
                    onChange={() => onToggleRowSelection(entry, true)}
                  />
                )}
                {entry.kind === "dir" ? (
                  <Folder size={13} color="var(--fs-accent)" />
                ) : isSymlink ? (
                  <Link2 size={12} color="var(--fs-muted)" />
                ) : (
                  <FileIcon size={12} color="var(--fs-muted)" />
                )}
                <span
                  style={{
                    overflow: "hidden",
                    textOverflow: "ellipsis",
                    whiteSpace: "nowrap",
                  }}
                >
                  {entry.name}
                </span>
              </div>
              {zoneKind === "remote" && (
                <span
                  className="fs-mono"
                  style={{
                    fontSize: 9.5,
                    color: "var(--fs-muted)",
                    overflow: "hidden",
                    textOverflow: "ellipsis",
                    whiteSpace: "nowrap",
                  }}
                  title={formatSftpModeBadge(entry.mode)}
                >
                  {formatSftpModeBadge(entry.mode) || "—"}
                </span>
              )}
              <span
                className="fs-mono"
                style={{ fontSize: 10, color: "var(--fs-muted)" }}
              >
                {formatSftpModifiedUnix(entry.modified)}
              </span>
              <span
                className="fs-mono"
                style={{
                  fontSize: 10,
                  color: "var(--fs-muted)",
                  textAlign: "right",
                }}
              >
                {entry.kind === "file" && entry.size != null
                  ? formatBytesHuman(entry.size)
                  : "—"}
              </span>
              <span
                style={{
                  fontSize: 10,
                  color: "var(--fs-muted)",
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                }}
              >
                {sftpEntryTypeLabel(entry, t)}
              </span>
            </div>
          );
        })}

        {nextCursor && onLoadMore && (
          <div style={{ padding: 6, textAlign: "center" }}>
            <button
              type="button"
              className="fs-btn compact"
              disabled={loading}
              onClick={onLoadMore}
            >
              {t("加载更多")}
            </button>
          </div>
        )}

        {dropActive && (
          <div
            style={{
              position: "sticky",
              bottom: 10,
              display: "flex",
              justifyContent: "center",
              pointerEvents: "none",
            }}
          >
            <span
              style={{
                display: "inline-flex",
                alignItems: "center",
                gap: 6,
                padding: "5px 11px",
                borderRadius: 6,
                background: "var(--fs-selected)",
                border: "1px solid var(--fs-accent)",
                boxShadow: "var(--fs-shadow)",
                fontSize: 11,
                fontWeight: 600,
              }}
            >
              {zoneKind === "remote" ? (
                <ArrowUpToLine size={12} color="var(--fs-accent)" />
              ) : (
                <ArrowDownToLine size={12} color="var(--fs-accent)" />
              )}
              <span>{dropBadgeLabel}</span>
            </span>
          </div>
        )}
      </div>
    </div>
  );
};
