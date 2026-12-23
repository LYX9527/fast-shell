import React, { useEffect, useMemo, useState } from "react";
import { Search, X } from "lucide-react";
import { useI18n } from "../../i18n";
import type { ConnectionGroup, ConnectionProfile } from "../../types";
import { HighlightSearchText } from "./WorkbenchControls";
import {
  buildGroupChoices,
  defaultIconForProfile,
  ServerIconBadge,
} from "./WorkbenchIconsAndEditor";

/* ============================================================================
   1:1 QUICK CONNECT PALETTE (WorkbenchCommands.swift:7-62)
   width: 480px, height: 338px, padding: 14px, background: PanelPalette.popup
   ============================================================================ */

export function formatProfileAddress(p: ConnectionProfile): string {
  if (p.kind === "serial") return p.filePath || "COM1";
  if (p.kind === "database" && p.engine === "sqlite") {
    return p.filePath || "sqlite.db";
  }
  const hostPort = p.port ? `${p.host}:${p.port}` : p.host;
  return p.user && p.kind === "ssh" ? `${p.user}@${hostPort}` : hostPort;
}

export const QuickConnectPalette: React.FC<{
  profiles: ConnectionProfile[];
  groups?: ConnectionGroup[];
  onClose: () => void;
  onOpenLocal: () => void;
  onNewConnection: () => void;
  onSelectProfile: (profile: ConnectionProfile) => void;
}> = ({
  profiles,
  groups = [],
  onClose,
  onOpenLocal,
  onNewConnection,
  onSelectProfile,
}) => {
  const { t } = useI18n();
  const [query, setQuery] = useState("");
  const [cursor, setCursor] = useState(0);

  const groupPathMap = useMemo(() => {
    const map = new Map<string, string>();
    for (const c of buildGroupChoices(groups)) {
      map.set(c.id, c.label);
    }
    return map;
  }, [groups]);

  const results = useMemo(() => {
    const q = query.trim().toLowerCase();
    return profiles
      .map((p) => {
        const groupName =
          (p.groupId && groupPathMap.get(p.groupId)) ||
          p.group ||
          t("wb.ungrouped");
        const address = formatProfileAddress(p);
        return { profile: p, groupName, address };
      })
      .filter(({ profile, groupName, address }) => {
        if (!q) return true;
        return (
          profile.name.toLowerCase().includes(q) ||
          address.toLowerCase().includes(q) ||
          groupName.toLowerCase().includes(q) ||
          profile.engine.toLowerCase().includes(q) ||
          profile.kind.toLowerCase().includes(q)
        );
      })
      .sort((a, b) => a.profile.name.localeCompare(b.profile.name));
  }, [profiles, groupPathMap, query, t]);

  useEffect(() => {
    setCursor(0);
  }, [query]);

  return (
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{
          width: 480,
          height: 338,
          padding: 14,
          background: "var(--fs-popup)",
          display: "flex",
          flexDirection: "column",
          gap: 11,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        {/* Header: 快速连接 + [×] */}
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <span style={{ fontSize: 16, fontWeight: 600 }}>
            {t("wb.quickConnectFull")}
          </span>
          <button
            type="button"
            className="fs-btn-icon sm"
            title={t("关闭搜索")}
            onClick={onClose}
          >
            <X size={14} />
          </button>
        </div>

        {/* Search Field */}
        <div className="fs-field-box">
          <Search size={13} color="var(--fs-accent)" />
          <input
            autoFocus
            placeholder={t("搜索主机、名称或分组…")}
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Escape") {
                e.preventDefault();
                onClose();
              } else if (e.key === "ArrowDown") {
                e.preventDefault();
                setCursor((c) => Math.min(Math.max(0, results.length - 1), c + 1));
              } else if (e.key === "ArrowUp") {
                e.preventDefault();
                setCursor((c) => Math.max(0, c - 1));
              } else if (e.key === "Enter" && results[cursor]) {
                e.preventDefault();
                onSelectProfile(results[cursor].profile);
                onClose();
              }
            }}
          />
        </div>

        {/* Count Bar */}
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            fontSize: 11,
            color: "var(--fs-muted)",
          }}
        >
          <span>
            {query.trim() === ""
              ? t("已保存的连接")
              : `${results.length} ${t("个匹配连接")}`}
          </span>
          {results.length > 0 && <span>{t("↵ 打开第一项")}</span>}
        </div>

        {/* Saved Connections ScrollView */}
        <div
          style={{
            flex: 1,
            minHeight: 0,
            overflowY: "auto",
            padding: 4,
            borderRadius: 6,
            background: "var(--fs-listing)",
            display: "flex",
            flexDirection: "column",
            gap: 3,
          }}
        >
          {results.length === 0 ? (
            <div
              style={{
                flex: 1,
                minHeight: 78,
                display: "flex",
                alignItems: "center",
                justifyContent: "center",
                fontSize: 12,
                color: "var(--fs-muted)",
              }}
            >
              {query.trim() === ""
                ? t("还没有保存的连接。")
                : t("没有匹配的连接。")}
            </div>
          ) : (
            results.map((item, idx) => (
              <button
                key={item.profile.id}
                type="button"
                onMouseEnter={() => setCursor(idx)}
                onClick={() => {
                  onSelectProfile(item.profile);
                  onClose();
                }}
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 9,
                  padding: "7px 9px",
                  borderRadius: 5,
                  border: "none",
                  background:
                    idx === cursor ? "var(--fs-selected)" : "transparent",
                  color: "var(--fs-ink)",
                  cursor: "pointer",
                  textAlign: "left",
                }}
              >
                <ServerIconBadge
                  preset={
                    item.profile.icon ||
                    defaultIconForProfile(item.profile.kind)
                  }
                />
                <div
                  style={{
                    flex: 1,
                    minWidth: 0,
                    display: "flex",
                    flexDirection: "column",
                    gap: 3,
                  }}
                >
                  <div
                    style={{
                      fontSize: 13,
                      fontWeight: 500,
                      overflow: "hidden",
                      textOverflow: "ellipsis",
                      whiteSpace: "nowrap",
                    }}
                  >
                    <HighlightSearchText
                      text={item.profile.name}
                      query={query}
                    />
                  </div>
                  <div
                    className="fs-mono"
                    style={{
                      fontSize: 11,
                      color: "var(--fs-muted)",
                      overflow: "hidden",
                      textOverflow: "ellipsis",
                      whiteSpace: "nowrap",
                    }}
                  >
                    <HighlightSearchText text={item.address} query={query} />
                  </div>
                </div>
                <div
                  style={{
                    maxWidth: 112,
                    fontSize: 11,
                    color: "var(--fs-muted)",
                    textAlign: "right",
                    overflow: "hidden",
                    textOverflow: "ellipsis",
                    whiteSpace: "nowrap",
                  }}
                >
                  <HighlightSearchText text={item.groupName} query={query} />
                </div>
              </button>
            ))
          )}
        </div>

        {/* Bottom Actions: [新建连接] [本地终端] */}
        <div style={{ display: "flex", alignItems: "center", gap: 7 }}>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            onClick={() => {
              onClose();
              onNewConnection();
            }}
          >
            {t("wb.newConnection")}
          </button>
          <button
            type="button"
            className="fs-btn"
            onClick={() => {
              onClose();
              onOpenLocal();
            }}
          >
            {t("wb.localTerminal")}
          </button>
        </div>
      </div>
    </div>
  );
};
