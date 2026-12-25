import React, { useMemo } from "react";
import { ArrowRight, ChevronRight, LayoutGrid, SquareTerminal } from "lucide-react";
import { useI18n } from "../../i18n";
import type { ConnectionGroup, ConnectionProfile } from "../../types";
import {
  buildGroupChoices,
  defaultIconForProfile,
  ServerIconBadge,
} from "./WorkbenchIconsAndEditor";

/* ============================================================================
   1:1 HOMEPAGE & EMPTY SPLIT PANE (WorkbenchTerminal.swift)
   ============================================================================ */

export const TerminalWelcomeView: React.FC<{
  isSplit: boolean;
  isGrid: boolean;
  paneTitle: string;
  savedProfiles: ConnectionProfile[];
  groups: ConnectionGroup[];
  recentProfileIds?: string[];
  recentTitle?: string | null;
  onReopenRecent?: () => void;
  onNewConnection: () => void;
  onQuickConnect: () => void;
  onOpenLocalTerminal: () => void;
  onConnectProfile: (profile: ConnectionProfile) => void;
}> = ({
  isSplit,
  isGrid,
  paneTitle,
  savedProfiles,
  groups,
  recentProfileIds = [],
  recentTitle,
  onReopenRecent,
  onNewConnection,
  onQuickConnect,
  onOpenLocalTerminal,
  onConnectProfile,
}) => {
  const { t, platform } = useI18n();
  const recentProfiles = useMemo(() => {
    const byId = new Map(savedProfiles.map((p) => [p.id, p]));
    const out: ConnectionProfile[] = [];
    for (const id of recentProfileIds) {
      const hit = byId.get(id);
      if (hit) out.push(hit);
    }
    return out;
  }, [savedProfiles, recentProfileIds]);

  const fallbackProfiles = useMemo(() => {
    const ssh = savedProfiles.filter((p) => p.kind === "ssh");
    return ssh.length > 0 ? ssh.slice(0, 3) : savedProfiles.slice(0, 3);
  }, [savedProfiles]);

  const featuredProfiles =
    recentProfiles.length > 0 ? recentProfiles.slice(0, 5) : fallbackProfiles;
  const groupNameMap = useMemo(() => {
    const map = new Map<string, string>();
    for (const c of buildGroupChoices(groups)) {
      map.set(c.id, c.label);
    }
    return map;
  }, [groups]);

  if (isSplit) {
    return (
      <div
        style={{
          flex: 1,
          display: "flex",
          flexDirection: "column",
          alignItems: "center",
          justifyContent: "center",
          gap: 10,
          padding: 16,
          textAlign: "center",
        }}
      >
        <LayoutGrid size={22} color="var(--fs-accent)" strokeWidth={1.6} />
        <div style={{ fontSize: 15, fontWeight: 600 }}>
          {t("wb.paneEmptyTitle", paneTitle)}
        </div>
        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t("wb.paneEmptyHint")}
        </div>
        <div style={{ display: "flex", gap: 6, marginTop: 3 }}>
          <button
            className="fs-btn fs-btn-primary compact"
            onClick={onQuickConnect}
          >
            {t("wb.quickConnectFull")}
          </button>
          <button className="fs-btn compact" onClick={onOpenLocalTerminal}>
            {t("wb.localTerminal")}
          </button>
        </div>
      </div>
    );
  }

  return (
    <div
      style={{
        flex: 1,
        display: "flex",
        alignItems: "center",
        justifyContent: "center",
        padding: "0 20px",
      }}
    >
      <div
        style={{
          width: "100%",
          maxWidth: 378,
          display: "flex",
          flexDirection: "column",
          alignItems: "flex-start",
          gap: 14,
        }}
      >
        {/* 1:1 TerminalWelcomeMark (WorkbenchTerminal.swift:384-406) */}
        <div
          aria-hidden="true"
          style={{
            width: 62,
            height: 52,
            borderRadius: 7,
            background: "var(--fs-surface)",
            border: "1px solid var(--fs-track)",
            display: "flex",
            flexDirection: "column",
            overflow: "hidden",
          }}
        >
          <div
            style={{
              height: 13,
              padding: "0 8px",
              display: "flex",
              alignItems: "center",
              gap: 4,
              borderBottom: "1px solid var(--fs-track)",
            }}
          >
            <span
              style={{
                width: 4,
                height: 4,
                borderRadius: "50%",
                background: "var(--fs-accent)",
              }}
            />
            <span
              style={{
                width: 4,
                height: 4,
                borderRadius: "50%",
                background: "var(--fs-track)",
              }}
            />
            <span
              style={{
                width: 4,
                height: 4,
                borderRadius: "50%",
                background: "var(--fs-track)",
              }}
            />
          </div>
          <div
            style={{
              flex: 1,
              display: "flex",
              alignItems: "center",
              paddingLeft: 12,
              color: "var(--fs-accent)",
            }}
          >
            <ChevronRight size={17} strokeWidth={2.5} />
            <span
              style={{
                width: 10,
                height: 1.5,
                background: "var(--fs-accent)",
                marginTop: 10,
                marginLeft: -1,
              }}
            />
          </div>
        </div>

        <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
          <h1
            style={{
              margin: 0,
              fontSize: 26,
              fontWeight: 600,
              letterSpacing: "-0.01em",
            }}
          >
            {t("打开工作区")}
          </h1>
          <div style={{ fontSize: 12, color: "var(--fs-muted)" }}>
            {t(
              platform === "macos" ? "wb.welcomeSubMac" : "wb.welcomeSubWin"
            )}
          </div>
        </div>

        {recentTitle && onReopenRecent && (
          <button
            type="button"
            onClick={onReopenRecent}
            style={{
              width: "100%",
              height: 33,
              padding: "0 10px",
              borderRadius: 5,
              border: "none",
              background: "var(--fs-selected)",
              color: "var(--fs-ink)",
              display: "flex",
              alignItems: "center",
              gap: 8,
              fontSize: 12,
              fontWeight: 500,
              cursor: "pointer",
            }}
          >
            <SquareTerminal size={13} color="var(--fs-accent)" />
            <span
              style={{
                flex: 1,
                overflow: "hidden",
                textOverflow: "ellipsis",
                whiteSpace: "nowrap",
                textAlign: "left",
              }}
            >
              {t("wb.reopenRecent", recentTitle)}
            </span>
            <ArrowRight size={11} color="var(--fs-accent)" />
          </button>
        )}

        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          {savedProfiles.length === 0 ? (
            <button className="fs-btn fs-btn-primary" onClick={onNewConnection}>
              {t("wb.newConnection")}
            </button>
          ) : (
            <button className="fs-btn fs-btn-primary" onClick={onQuickConnect}>
              {t("wb.quickConnectFull")}
            </button>
          )}
          <button className="fs-btn" onClick={onOpenLocalTerminal}>
            {t("wb.newLocalTerminal")}
          </button>
        </div>

        {featuredProfiles.length > 0 ? (
          <div
            style={{
              width: "100%",
              display: "flex",
              flexDirection: "column",
              gap: 4,
              paddingTop: 4,
            }}
          >
            <div
              style={{
                fontSize: 10,
                fontWeight: 600,
                color: "var(--fs-muted)",
                paddingBottom: 3,
              }}
            >
              {recentProfiles.length > 0
                ? t("wb.recentConnections")
                : t("wb.savedConnections")}
            </div>
            {featuredProfiles.map((prof) => {
              const gName =
                (prof.groupId && groupNameMap.get(prof.groupId)) ||
                prof.group ||
                t("wb.ungrouped");
              return (
                <button
                  key={prof.id}
                  type="button"
                  onClick={() => onConnectProfile(prof)}
                  style={{
                    width: "100%",
                    height: 28,
                    padding: "0 9px",
                    borderRadius: 4,
                    border: "none",
                    background: "var(--fs-listing)",
                    color: "var(--fs-ink)",
                    display: "flex",
                    alignItems: "center",
                    gap: 8,
                    fontSize: 12,
                    cursor: "pointer",
                  }}
                >
                  <ServerIconBadge
                    preset={prof.icon || defaultIconForProfile(prof.kind)}
                  />
                  <span
                    style={{
                      flex: 1,
                      overflow: "hidden",
                      textOverflow: "ellipsis",
                      whiteSpace: "nowrap",
                      textAlign: "left",
                    }}
                  >
                    {prof.name}
                  </span>
                  <span style={{ fontSize: 10, color: "var(--fs-muted)" }}>
                    {gName}
                  </span>
                  <ArrowRight size={10} color="var(--fs-accent)" />
                </button>
              );
            })}
          </div>
        ) : (
          <div style={{ fontSize: 10, color: "var(--fs-dim)" }}>
            {isGrid
              ? ""
              : t(
                  platform === "macos"
                    ? "wb.welcomeShortcutsMac"
                    : "wb.welcomeShortcutsWin"
                )}
          </div>
        )}
      </div>
    </div>
  );
};
