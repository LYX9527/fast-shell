import React from "react";
import { Columns2, LayoutGrid, PlugZap, Rows2 } from "lucide-react";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  PaneSlot,
  WorkbenchLayoutMode,
  WorkspaceTab,
} from "../../types";
import { defaultIconForProfile, ServerIconBadge } from "../WorkbenchChrome";
import type { DraggingTabState } from "./useWorkbenchTabsAndSplits";

export const UnconfirmedWorkspaceRestoreCard: React.FC<{
  tab: WorkspaceTab;
  profile?: ConnectionProfile;
  onConfirmConnect: () => void;
  onCloseTab: () => void;
}> = ({ tab, profile, onConfirmConnect, onCloseTab }) => {
  const { t } = useI18n();
  const endpoint = profile
    ? profile.kind === "serial" ||
      (profile.kind === "database" && profile.engine === "sqlite")
      ? profile.filePath
      : `${profile.user ? `${profile.user}@` : ""}${profile.host}${
          profile.port ? `:${profile.port}` : ""
        }`
    : "";

  return (
    <div
      style={{
        flex: 1,
        display: "flex",
        alignItems: "center",
        justifyContent: "center",
        padding: 24,
        background: "var(--fs-surface)",
      }}
    >
      <div
        style={{
          width: 380,
          maxWidth: "100%",
          padding: 18,
          borderRadius: 8,
          background: "var(--fs-listing)",
          border: "1px solid var(--fs-track)",
          display: "flex",
          flexDirection: "column",
          gap: 11,
        }}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 9 }}>
          <ServerIconBadge
            preset={tab.icon || defaultIconForProfile(tab.kind)}
          />
          <div style={{ minWidth: 0, flex: 1 }}>
            <div
              style={{
                fontSize: 14,
                fontWeight: 600,
                overflow: "hidden",
                textOverflow: "ellipsis",
                whiteSpace: "nowrap",
              }}
            >
              {profile?.name || tab.title}
            </div>
            {endpoint && (
              <div
                className="fs-mono"
                style={{ fontSize: 11, color: "var(--fs-muted)" }}
              >
                {endpoint}
              </div>
            )}
          </div>
        </div>

        {tab.lastRemoteDirectory && (
          <div
            className="fs-mono"
            style={{
              fontSize: 11,
              color: "var(--fs-accent)",
              padding: "4px 7px",
              borderRadius: 4,
              background: "var(--fs-surface)",
            }}
          >
            {`${t("目录")}：${tab.lastRemoteDirectory}`}
          </div>
        )}

        <div
          style={{
            fontSize: 11.5,
            color: "var(--fs-muted)",
            lineHeight: 1.45,
          }}
        >
          {t("已从保存的工作区恢复标签位置。点击确认后再建立网络连接。")}
        </div>

        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button type="button" className="fs-btn" onClick={onCloseTab}>
            {t("关闭此标签")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            onClick={onConfirmConnect}
          >
            <PlugZap size={12} />
            <span>{t("确认并连接")}</span>
          </button>
        </div>
      </div>
    </div>
  );
};

export const StageDropZoneOverlay: React.FC<{
  layoutMode: WorkbenchLayoutMode;
  draggingTab: DraggingTabState | null;
}> = ({ layoutMode, draggingTab }) => {
  const { t } = useI18n();
  const drop = draggingTab?.stageDrop;
  if (!drop) return null;

  const isGridPreview = layoutMode === "grid" || drop.upgradeToGrid;
  const isVerticalPreview = !isGridPreview && layoutMode === "splitVertical";
  const zones: { pane: PaneSlot; label: string; style: React.CSSProperties }[] =
    isGridPreview
      ? [
          {
            pane: "left",
            label: t("wb.pane.topLeft"),
            style: {
              top: 8,
              left: 8,
              width: "calc(50% - 12px)",
              height: "calc(50% - 12px)",
            },
          },
          {
            pane: "right",
            label: t("wb.pane.topRight"),
            style: {
              top: 8,
              right: 8,
              width: "calc(50% - 12px)",
              height: "calc(50% - 12px)",
            },
          },
          {
            pane: "bottomLeft",
            label: t("wb.pane.bottomLeft"),
            style: {
              bottom: 8,
              left: 8,
              width: "calc(50% - 12px)",
              height: "calc(50% - 12px)",
            },
          },
          {
            pane: "bottomRight",
            label: t("wb.pane.bottomRight"),
            style: {
              bottom: 8,
              right: 8,
              width: "calc(50% - 12px)",
              height: "calc(50% - 12px)",
            },
          },
        ]
      : isVerticalPreview
      ? [
          {
            pane: "left",
            label: t("wb.pane.top"),
            style: {
              top: 8,
              left: 8,
              right: 8,
              height: "calc(50% - 12px)",
            },
          },
          {
            pane: "right",
            label: t("wb.pane.bottom"),
            style: {
              bottom: 8,
              left: 8,
              right: 8,
              height: "calc(50% - 12px)",
            },
          },
        ]
      : [
          {
            pane: "left",
            label: t("wb.pane.left"),
            style: { top: 8, bottom: 8, left: 8, width: "calc(50% - 12px)" },
          },
          {
            pane: "right",
            label: t("wb.pane.right"),
            style: { top: 8, bottom: 8, right: 8, width: "calc(50% - 12px)" },
          },
        ];

  return (
    <div
      style={{
        position: "absolute",
        inset: 0,
        zIndex: 60,
        pointerEvents: "none",
      }}
    >
      {zones.map((z) => {
        const active = z.pane === drop.pane;
        return (
          <div
            key={z.pane}
            className={active ? "fs-drop-zone-active" : undefined}
            style={{
              position: "absolute",
              borderRadius: 8,
              border: active ? undefined : "1px dashed var(--fs-edge)",
              background: active ? undefined : "rgba(33, 33, 37, 0.28)",
              display: "flex",
              alignItems: "center",
              justifyContent: "center",
              ...z.style,
            }}
          >
            <span
              style={{
                display: "inline-flex",
                alignItems: "center",
                gap: 6,
                padding: "5px 12px",
                borderRadius: 999,
                background: active ? "var(--fs-selected)" : "var(--fs-popup)",
                border: `1px solid ${
                  active ? "var(--fs-accent)" : "var(--fs-track)"
                }`,
                color: active ? "var(--fs-ink)" : "var(--fs-muted)",
                fontSize: 12,
                fontWeight: 600,
                boxShadow: "var(--fs-shadow)",
              }}
            >
              {isGridPreview ? (
                <LayoutGrid size={12} color="var(--fs-accent)" />
              ) : isVerticalPreview ? (
                <Rows2 size={12} color="var(--fs-accent)" />
              ) : (
                <Columns2 size={12} color="var(--fs-accent)" />
              )}
              <span>{z.label}</span>
            </span>
          </div>
        );
      })}
    </div>
  );
};
