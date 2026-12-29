import React, { useEffect, useMemo, useState } from "react";
import {
  Bookmark,
  Code2,
  Command,
  Layers,
  Search,
  SquareTerminal,
  Terminal,
  X,
  Zap,
} from "lucide-react";
import { Backend, isTauriRuntime } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ApiLibraryState,
  ApiRequestModel,
  CommandSnippet,
  ConnectionGroup,
  ConnectionProfile,
  DbSavedQueryItem,
  EnvTierKind,
  SavedWorkspaceLayout,
  ServerIconPreset,
  WorkbenchTopologyPreset,
  WorkspaceTab,
} from "../../types";
import { loadSavedQueries } from "../database/dbQueryStorage";
import { ENV_TIER_META } from "../workbench/envContextHelpers";
import {
  type DirectPaletteInstruction,
  parsePaletteDirectInput,
} from "./directConnectParser";
import {
  buildEverythingPaletteItems,
  formatProfileAddress,
  type PaletteItemCategory,
  type PaletteUnifiedItem,
} from "./paletteSearchBuilder";
import {
  FuzzyHighlightText,
  scoreMultiTokenFuzzy,
} from "./pinyinAndFuzzyScorer";
import { ServerIconBadge } from "./WorkbenchIconsAndEditor";

export { formatProfileAddress };

export interface QuickConnectPaletteProps {
  profiles: ConnectionProfile[];
  groups?: ConnectionGroup[];
  openTabs?: WorkspaceTab[];
  workspaces?: SavedWorkspaceLayout[];
  apiLibrary?: ApiLibraryState;
  snippets?: CommandSnippet[];
  onClose: () => void;
  onOpenLocal: () => void;
  onNewConnection: () => void;
  onSelectProfile: (profile: ConnectionProfile) => void;
  onActivateTab?: (tab: WorkspaceTab) => void;
  onRestoreWorkspace?: (ws: SavedWorkspaceLayout) => void;
  onOpenApiRequest?: (req: ApiRequestModel) => void;
  onOpenSavedSqlQuery?: (item: DbSavedQueryItem) => void;
  onRunSnippet?: (snippet: CommandSnippet) => void;
  onOpenSshKeyVault?: () => void;
  onOpenMigrationCenter?: () => void;
  onOpenCloudSyncSettings?: () => void;
  onToggleTheme?: () => void;
  onSwitchGlobalEnv?: (tier: EnvTierKind) => void;
  onApplySplitPreset?: (preset: WorkbenchTopologyPreset) => void;
  onOpenNetDiag?: () => void;
  onOpenIncidentPinboard?: () => void;
  onOpenFileSql?: () => void;
}

interface ScoredPaletteRow {
  id: string;
  direct?: DirectPaletteInstruction;
  item?: PaletteUnifiedItem;
  score: number;
  titleHits?: Set<number>;
  subtitleHits?: Set<number>;
}

export const QuickConnectPalette: React.FC<QuickConnectPaletteProps> = ({
  profiles,
  groups = [],
  openTabs = [],
  workspaces = [],
  apiLibrary,
  snippets = [],
  onClose,
  onOpenLocal,
  onNewConnection,
  onSelectProfile,
  onActivateTab,
  onRestoreWorkspace,
  onOpenApiRequest,
  onOpenSavedSqlQuery,
  onRunSnippet,
  onOpenSshKeyVault,
  onOpenMigrationCenter,
  onOpenCloudSyncSettings,
  onToggleTheme,
  onSwitchGlobalEnv,
  onApplySplitPreset,
  onOpenNetDiag,
  onOpenIncidentPinboard,
  onOpenFileSql,
}) => {
  const { t } = useI18n();
  const [query, setQuery] = useState("");
  const [category, setCategory] = useState<PaletteItemCategory>("all");
  const [cursor, setCursor] = useState(0);
  const [savedQueries, setSavedQueries] = useState<DbSavedQueryItem[]>([]);

  useEffect(() => {
    void loadSavedQueries().then(setSavedQueries);
  }, []);

  const allItems = useMemo(
    () =>
      buildEverythingPaletteItems({
        profiles,
        groups,
        openTabs,
        workspaces,
        apiLibrary,
        savedQueries,
        snippets,
        t,
      }),
    [profiles, groups, openTabs, workspaces, apiLibrary, savedQueries, snippets, t]
  );

  const scoredResults = useMemo<ScoredPaletteRow[]>(() => {
    const directs = parsePaletteDirectInput(query, t).map<ScoredPaletteRow>(
      (d, idx) => ({
        id: `direct-${idx}`,
        direct: d,
        score: 9999 - idx,
      })
    );

    const qTrim = query.trim();
    if (qTrim.startsWith(">")) {
      return directs;
    }

    const fuzzyRows: ScoredPaletteRow[] = [];
    for (const item of allItems) {
      if (category !== "all" && item.category !== category) continue;
      if (!qTrim) {
        fuzzyRows.push({ id: item.id, item, score: 1 });
        continue;
      }
      const match = scoreMultiTokenFuzzy(
        item.title,
        item.subtitle,
        `${item.badgeText} ${item.envTier || ""}`,
        qTrim
      );
      if (match) {
        fuzzyRows.push({
          id: item.id,
          item,
          score: match.score,
          titleHits: match.titleHits,
          subtitleHits: match.subtitleHits,
        });
      }
    }

    if (qTrim) {
      fuzzyRows.sort((a, b) => b.score - a.score);
    }
    return [...directs, ...fuzzyRows];
  }, [allItems, category, query, t]);

  useEffect(() => {
    setCursor(0);
  }, [query, category]);

  const executeRow = async (row: ScoredPaletteRow) => {
    onClose();
    if (row.direct) {
      const d = row.direct;
      if (d.kind === "tempConnect") {
        const ephemeralProfile: ConnectionProfile = {
          ...d.profile,
          options: {
            ...d.profile.options,
            ephemeral: "true",
          },
        };
        if (isTauriRuntime()) {
          try {
            const saved = await Backend.saveProfile(
              ephemeralProfile,
              d.password
            );
            const found =
              saved.find((x) => x.id === ephemeralProfile.id) ||
              ephemeralProfile;
            window.dispatchEvent(new CustomEvent("fastshell:profiles-mutated"));
            onSelectProfile(found);
            return;
          } catch {
            // fallback to direct open
          }
        }
        onSelectProfile(ephemeralProfile);
      } else if (d.kind === "switchEnv") {
        onSwitchGlobalEnv?.(d.envTier);
      } else if (d.kind === "splitTopology") {
        onApplySplitPreset?.(d.preset);
      } else if (d.kind === "openTool") {
        if (d.tool === "netdiag") onOpenNetDiag?.();
        else if (d.tool === "incident") onOpenIncidentPinboard?.();
        else if (d.tool === "filesql") onOpenFileSql?.();
      }
      return;
    }

    const item = row.item;
    if (!item) return;
    if (item.category === "conn" && item.profile) {
      onSelectProfile(item.profile);
    } else if (item.category === "tab" && item.tab) {
      onActivateTab?.(item.tab);
    } else if (item.category === "workspace" && item.workspace) {
      onRestoreWorkspace?.(item.workspace);
    } else if (item.category === "api" && item.apiRequest) {
      onOpenApiRequest?.(item.apiRequest);
    } else if (item.category === "sql" && item.savedSql) {
      onOpenSavedSqlQuery?.(item.savedSql);
    } else if (item.category === "snippet" && item.snippet) {
      onRunSnippet?.(item.snippet);
    } else if (item.category === "action") {
      switch (item.actionKind) {
        case "newConn":
          onNewConnection();
          break;
        case "localTerm":
          onOpenLocal();
          break;
        case "sshVault":
          onOpenSshKeyVault?.();
          break;
        case "migration":
          onOpenMigrationCenter?.();
          break;
        case "cloudSync":
          onOpenCloudSyncSettings?.();
          break;
        case "toggleTheme":
          onToggleTheme?.();
          break;
      }
    }
  };

  const categories: { id: PaletteItemCategory; label: string }[] = [
    { id: "all", label: t("palette.cat.all") },
    { id: "conn", label: t("palette.cat.conn") },
    { id: "tab", label: t("palette.cat.tab") },
    { id: "workspace", label: t("palette.cat.workspace") },
    { id: "api", label: t("palette.cat.api") },
    { id: "sql", label: t("palette.cat.sql") },
    { id: "snippet", label: t("palette.cat.snippet") },
    { id: "action", label: t("palette.cat.action") },
  ];

  const renderLeadingIcon = (row: ScoredPaletteRow) => {
    if (row.direct) return <Terminal size={15} color="var(--fs-copper, #F39C75)" />;
    const item = row.item!;
    if (item.iconPreset) {
      return <ServerIconBadge preset={item.iconPreset as ServerIconPreset} />;
    }
    if (item.category === "api") return <Zap size={15} color="var(--fs-accent)" />;
    if (item.category === "sql") return <Bookmark size={15} color="var(--fs-accent)" />;
    if (item.category === "workspace") return <Layers size={15} color="var(--fs-accent)" />;
    if (item.category === "snippet") return <Code2 size={15} color="var(--fs-accent)" />;
    if (item.actionKind === "localTerm") {
      return <SquareTerminal size={15} color="var(--fs-accent)" />;
    }
    return <Command size={15} color="var(--fs-accent)" />;
  };

  return (
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{
          width: 630,
          height: 472,
          padding: 14,
          background: "var(--fs-popup)",
          display: "flex",
          flexDirection: "column",
          gap: 9,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <span style={{ fontSize: 15, fontWeight: 600 }}>
            {t("palette.title")}
          </span>
          <button
            type="button"
            className="fs-btn-icon sm"
            title={t("common.close")}
            onClick={onClose}
          >
            <X size={14} />
          </button>
        </div>

        <div className="fs-field-box">
          <Search size={13} color="var(--fs-accent)" />
          <input
            autoFocus
            placeholder={t("palette.placeholderV2")}
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Escape") {
                e.preventDefault();
                onClose();
              } else if (e.key === "ArrowDown") {
                e.preventDefault();
                setCursor((c) =>
                  Math.min(Math.max(0, scoredResults.length - 1), c + 1)
                );
              } else if (e.key === "ArrowUp") {
                e.preventDefault();
                setCursor((c) => Math.max(0, c - 1));
              } else if (e.key === "Enter" && scoredResults[cursor]) {
                e.preventDefault();
                void executeRow(scoredResults[cursor]);
              }
            }}
          />
        </div>

        <div style={{ display: "flex", alignItems: "center", gap: 4, flexWrap: "wrap" }}>
          {categories.map((cat) => (
            <button
              key={cat.id}
              type="button"
              className={`fs-pill ${category === cat.id ? "active" : ""}`}
              onClick={() => setCategory(cat.id)}
            >
              {cat.label}
            </button>
          ))}
        </div>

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
            gap: 2,
          }}
        >
          {scoredResults.length === 0 ? (
            <div
              style={{
                flex: 1,
                display: "flex",
                alignItems: "center",
                justifyContent: "center",
                fontSize: 12,
                color: "var(--fs-muted)",
              }}
            >
              {t("palette.empty")}
            </div>
          ) : (
            scoredResults.slice(0, 120).map((row, idx) => {
              const title = row.direct ? row.direct.label : row.item!.title;
              const subtitle = row.direct
                ? row.direct.subtitle
                : row.item!.subtitle;
              const badge = row.direct
                ? t("palette.directConnectBadge")
                : row.item!.badgeText;
              const envTier = row.item?.envTier;
              return (
                <button
                  key={row.id}
                  type="button"
                  onMouseEnter={() => setCursor(idx)}
                  onClick={() => void executeRow(row)}
                  style={{
                    display: "flex",
                    alignItems: "center",
                    gap: 9,
                    padding: "6px 9px",
                    borderRadius: 5,
                    border: "none",
                    background:
                      idx === cursor ? "var(--fs-selected)" : "transparent",
                    color: "var(--fs-ink)",
                    cursor: "pointer",
                    textAlign: "left",
                  }}
                >
                  {renderLeadingIcon(row)}
                  <div
                    style={{
                      flex: 1,
                      minWidth: 0,
                      display: "flex",
                      flexDirection: "column",
                      gap: 2,
                    }}
                  >
                    <div
                      style={{
                        display: "flex",
                        alignItems: "center",
                        gap: 6,
                        fontSize: 12.5,
                        fontWeight: 500,
                      }}
                    >
                      <span
                        style={{
                          overflow: "hidden",
                          textOverflow: "ellipsis",
                          whiteSpace: "nowrap",
                        }}
                      >
                        <FuzzyHighlightText
                          text={title}
                          hitIndices={row.titleHits}
                        />
                      </span>
                      {envTier && (
                        <span
                          className={`fs-env-badge ${ENV_TIER_META[envTier].badgeClass}`}
                        >
                          {ENV_TIER_META[envTier].shortLabel}
                        </span>
                      )}
                    </div>
                    <div
                      className="fs-mono"
                      style={{
                        fontSize: 10.5,
                        color: "var(--fs-muted)",
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      <FuzzyHighlightText
                        text={subtitle}
                        hitIndices={row.subtitleHits}
                      />
                    </div>
                  </div>
                  <span
                    className="fs-badge fs-badge-selected"
                    style={{ flexShrink: 0 }}
                  >
                    {badge}
                  </span>
                </button>
              );
            })
          )}
        </div>

        <div style={{ display: "flex", alignItems: "center", gap: 7 }}>
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            onClick={() => {
              onClose();
              onNewConnection();
            }}
          >
            {t("wb.newConnection")}
          </button>
          <button
            type="button"
            className="fs-btn compact"
            onClick={() => {
              onClose();
              onOpenLocal();
            }}
          >
            {t("wb.localTerminal")}
          </button>
          <div style={{ flex: 1 }} />
          <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {`${scoredResults.length} · ↵`}
          </span>
        </div>
      </div>
    </div>
  );
};
