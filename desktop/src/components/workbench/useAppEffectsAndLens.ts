import React, { useCallback, useEffect, useMemo } from "react";
import { Backend, isTauriRuntime } from "../../api";
import type {
  ApiEnvironmentModel,
  ApiLibraryState,
  ApiRequestModel,
  CommandSnippet,
  ConnectionGroup,
  ConnectionProfile,
  CrossPaneProbeRequest,
  LogStreamSourceSpec,
  PluginStatusItem,
  SavedWorkspaceLayout,
  WorkbenchLayoutMode,
  WorkbenchSettings,
  WorkspaceTab,
} from "../../types";
import { parseTerminalLogToApiRequest } from "../api/logToApiReplayParser";
import {
  sanitizeApiVarKey,
  type SmartEntityLensContextValue,
} from "./smartEntityLens";
import {
  getWorkbenchPaneTitle,
  migrateLegacyProfileGroups,
  normalizeBootstrapApiLibrary,
  type DbTabCatalogState,
  type WorkbenchContextMenuState,
} from "./workbenchHelpers";

export function useAppGlobalContextMenu({
  platform,
  t,
  showToast,
  setCtxMenu,
}: {
  platform: "windows" | "macos" | "linux";
  t: (key: string, ...args: Array<string | number>) => string;
  showToast: (msg: string) => void;
  setCtxMenu: React.Dispatch<
    React.SetStateAction<WorkbenchContextMenuState | null>
  >;
}) {
  // Desktop-grade UX guard: suppress WebView2's native browser context menu globally,
  // while providing a clean native-themed Edit context menu on text inputs & textareas.
  useEffect(() => {
    const onGlobalContextMenu = (ev: MouseEvent) => {
      if (ev.defaultPrevented) return;
      ev.preventDefault();
      const target = ev.target as HTMLElement | null;
      if (!target) return;
      const inputEl = target.closest(
        'input:not([type="checkbox"]):not([type="radio"]):not([type="button"]), textarea'
      ) as (HTMLInputElement | HTMLTextAreaElement) | null;
      if (inputEl && !inputEl.disabled) {
        inputEl.focus();
        const isPassword =
          inputEl instanceof HTMLInputElement && inputEl.type === "password";
        const isReadOnly = inputEl.readOnly;
        const start = inputEl.selectionStart ?? 0;
        const end = inputEl.selectionEnd ?? 0;
        const hasSel = end > start;
        const selectedText = hasSel ? inputEl.value.slice(start, end) : "";
        const applyInputText = (replacement: string) => {
          const s = inputEl.selectionStart ?? inputEl.value.length;
          const e = inputEl.selectionEnd ?? inputEl.value.length;
          const nextVal =
            inputEl.value.slice(0, s) + replacement + inputEl.value.slice(e);
          const proto =
            inputEl instanceof HTMLTextAreaElement
              ? window.HTMLTextAreaElement.prototype
              : window.HTMLInputElement.prototype;
          const setter = Object.getOwnPropertyDescriptor(proto, "value")?.set;
          if (setter) {
            setter.call(inputEl, nextVal);
          } else {
            inputEl.value = nextVal;
          }
          const caret = s + replacement.length;
          inputEl.setSelectionRange(caret, caret);
          inputEl.dispatchEvent(new Event("input", { bubbles: true }));
        };
        setCtxMenu({
          x: ev.clientX,
          y: ev.clientY,
          items: [
            {
              label: t("剪切"),
              disabled: !hasSel || isReadOnly || isPassword,
              shortcutHint: platform === "macos" ? "⌘X" : "Ctrl+X",
              run: () => {
                if (!selectedText) return;
                void navigator.clipboard.writeText(selectedText);
                applyInputText("");
              },
            },
            {
              label: t("common.copy"),
              disabled: !hasSel || isPassword,
              shortcutHint: platform === "macos" ? "⌘C" : "Ctrl+C",
              run: () => {
                if (selectedText) {
                  void navigator.clipboard.writeText(selectedText);
                }
              },
            },
            {
              label: t("粘贴"),
              disabled: isReadOnly,
              shortcutHint: platform === "macos" ? "⌘V" : "Ctrl+V",
              run: () => {
                void navigator.clipboard
                  .readText()
                  .then((clip) => {
                    if (clip) applyInputText(clip);
                  })
                  .catch(() => {});
              },
            },
            {
              label: t("全选"),
              disabled: !inputEl.value,
              separatorBefore: true,
              shortcutHint: platform === "macos" ? "⌘A" : "Ctrl+A",
              run: () => {
                inputEl.focus();
                inputEl.select();
              },
            },
          ],
        });
        return;
      }

      const sel = window.getSelection()?.toString().trim() ?? "";
      if (sel) {
        setCtxMenu({
          x: ev.clientX,
          y: ev.clientY,
          items: [
            {
              label: t("common.copy"),
              shortcutHint: platform === "macos" ? "⌘C" : "Ctrl+C",
              run: () => {
                void navigator.clipboard.writeText(sel);
                showToast(t("common.copied"));
              },
            },
          ],
        });
      }
    };
    window.addEventListener("contextmenu", onGlobalContextMenu);
    return () => window.removeEventListener("contextmenu", onGlobalContextMenu);
  }, [platform, showToast, t, setCtxMenu]);
}

export function useAppBootstrapAndEvents({
  apiLibrary,
  workspaces,
  focusedTab,
  setPlatform,
  setSettings,
  setShowInspectorTools,
  setShowInspectorSftp,
  setSnippets,
  setPlugins,
  setGroups,
  setProfiles,
  setWorkspaces,
  setApiLibrary,
  setHostOpsSession,
  setShowIncidentPinboard,
  setShowNetDiag,
  persistSettingsPatch,
  openApiRequestTab,
  openLogStreamTab,
  openFileSqlTab,
  showToast,
  t,
}: {
  apiLibrary: ApiLibraryState;
  workspaces: SavedWorkspaceLayout[];
  focusedTab: WorkspaceTab | undefined;
  setPlatform: React.Dispatch<
    React.SetStateAction<"windows" | "macos" | "linux">
  >;
  setSettings: React.Dispatch<React.SetStateAction<WorkbenchSettings>>;
  setShowInspectorTools: React.Dispatch<React.SetStateAction<boolean>>;
  setShowInspectorSftp: React.Dispatch<React.SetStateAction<boolean>>;
  setSnippets: React.Dispatch<React.SetStateAction<CommandSnippet[]>>;
  setPlugins: React.Dispatch<React.SetStateAction<PluginStatusItem[]>>;
  setGroups: React.Dispatch<React.SetStateAction<ConnectionGroup[]>>;
  setProfiles: React.Dispatch<React.SetStateAction<ConnectionProfile[]>>;
  setWorkspaces: React.Dispatch<React.SetStateAction<SavedWorkspaceLayout[]>>;
  setApiLibrary: React.Dispatch<React.SetStateAction<ApiLibraryState>>;
  setHostOpsSession: React.Dispatch<
    React.SetStateAction<{ sshSessionId: number; hostName: string } | null>
  >;
  setShowIncidentPinboard: React.Dispatch<React.SetStateAction<boolean>>;
  setShowNetDiag: React.Dispatch<React.SetStateAction<boolean>>;
  persistSettingsPatch: (patch: Partial<WorkbenchSettings>) => void;
  openApiRequestTab: (req?: ApiRequestModel) => void;
  openLogStreamTab: (source: LogStreamSourceSpec) => void;
  openFileSqlTab: (filePaths?: string[]) => void;
  showToast: (msg: string) => void;
  t: (key: string, ...args: Array<string | number>) => string;
}) {
  useEffect(() => {
    if (!isTauriRuntime()) return;
    void Backend.bootstrap()
      .then((boot) => {
        setPlatform(boot.platform);
        setSettings(boot.settings);
        setShowInspectorTools(boot.settings.inspectorToolsEnabled ?? true);
        setShowInspectorSftp(boot.settings.inspectorSftpEnabled ?? true);
        setSnippets(boot.snippets);
        setPlugins(boot.plugins);
        const migrated = migrateLegacyProfileGroups(boot.groups, boot.profiles);
        setGroups(migrated.groups);
        setProfiles(migrated.profiles);
        if (boot.workspaces) setWorkspaces(boot.workspaces);
        const loadedApiLib = normalizeBootstrapApiLibrary(boot);
        if (loadedApiLib) setApiLibrary(loadedApiLib);
      })
      .catch((e) => showToast(String(e)));
  }, [
    showToast,
    setPlatform,
    setSettings,
    setShowInspectorTools,
    setShowInspectorSftp,
    setSnippets,
    setPlugins,
    setGroups,
    setProfiles,
    setWorkspaces,
    setApiLibrary,
  ]);

  // Keep localStorage mirrors updated so ConnectionEnvTierRow & EncryptedBackupPanel always read live state
  useEffect(() => {
    try {
      localStorage.setItem("fastshell.apiLibrary.v1", JSON.stringify(apiLibrary));
    } catch {
      // ignore storage quota errors
    }
  }, [apiLibrary]);

  useEffect(() => {
    try {
      localStorage.setItem("fastshell.workspaces.v1", JSON.stringify(workspaces));
    } catch {
      // ignore storage quota errors
    }
  }, [workspaces]);

  // Cross-module custom DOM events: terminal/docker log replay in API, auto-forwards profile updates & E2EE backup/sync pulls
  useEffect(() => {
    const onReplayInApi = (ev: Event) => {
      const rawText = String((ev as CustomEvent).detail?.rawText || "").trim();
      if (!rawText) return;
      const parsed = parseTerminalLogToApiRequest(rawText);
      if (parsed) {
        openApiRequestTab(parsed);
        showToast(t("api.replayOpenedToast", parsed.method, parsed.url));
      } else {
        showToast(t("api.replayParseFailed"));
      }
    };

    const onProfilesMutated = () => {
      if (!isTauriRuntime()) return;
      void Backend.bootstrap()
        .then((boot) => {
          const migrated = migrateLegacyProfileGroups(
            boot.groups,
            boot.profiles
          );
          setGroups(migrated.groups);
          setProfiles(migrated.profiles);
        })
        .catch(() => {});
    };

    const onExtraStateRestored = () => {
      if (!isTauriRuntime()) return;
      void Backend.bootstrap()
        .then((boot) => {
          setSnippets(boot.snippets);
          const migrated = migrateLegacyProfileGroups(
            boot.groups,
            boot.profiles
          );
          setGroups(migrated.groups);
          setProfiles(migrated.profiles);
          if (boot.workspaces) setWorkspaces(boot.workspaces);
          const loadedApiLib = normalizeBootstrapApiLibrary(boot);
          if (loadedApiLib) setApiLibrary(loadedApiLib);
        })
        .catch(() => {});
    };

    const onOpenLogStreamEv = (ev: Event) => {
      const detail = (ev as CustomEvent).detail;
      if (detail) openLogStreamTab(detail);
    };

    const onOpenFileSqlSftpEv = (ev: Event) => {
      const detail = (ev as CustomEvent).detail as
        | { sshSessionId?: number; remotePath?: string; filePaths?: string[] }
        | undefined;
      if (detail?.sshSessionId && detail?.remotePath) {
        void Backend.filesqlExportSftpAndOpen({
          sshSessionId: detail.sshSessionId,
          remotePath: detail.remotePath,
        })
          .then((localPath) => openFileSqlTab([localPath]))
          .catch((e) => showToast(String(e)));
      } else {
        openFileSqlTab(detail?.filePaths || []);
      }
    };

    const onOpenHostOpsEv = (ev: Event) => {
      const detail = (ev as CustomEvent).detail as
        | { sessionId?: number; hostName?: string }
        | undefined;
      const sid = detail?.sessionId || focusedTab?.terminalSessionId;
      if (sid) {
        setHostOpsSession({
          sshSessionId: sid,
          hostName: detail?.hostName || focusedTab?.title || "SSH Host",
        });
      }
    };

    const onOpenIncidentEv = () => setShowIncidentPinboard(true);
    const onOpenNetDiagEv = () => setShowNetDiag(true);

    window.addEventListener("fastshell:replay-in-api", onReplayInApi);
    window.addEventListener("fastshell:profiles-mutated", onProfilesMutated);
    window.addEventListener(
      "fastshell:extra-state-restored",
      onExtraStateRestored
    );
    window.addEventListener("fastshell:open-logstream", onOpenLogStreamEv);
    window.addEventListener("fastshell:open-filesql-sftp", onOpenFileSqlSftpEv);
    window.addEventListener("fastshell:open-host-deep-ops", onOpenHostOpsEv);
    window.addEventListener("fastshell:open-incident-pinboard", onOpenIncidentEv);
    window.addEventListener("fastshell:open-netdiag", onOpenNetDiagEv);
    return () => {
      window.removeEventListener("fastshell:replay-in-api", onReplayInApi);
      window.removeEventListener(
        "fastshell:profiles-mutated",
        onProfilesMutated
      );
      window.removeEventListener(
        "fastshell:extra-state-restored",
        onExtraStateRestored
      );
      window.removeEventListener("fastshell:open-logstream", onOpenLogStreamEv);
      window.removeEventListener(
        "fastshell:open-filesql-sftp",
        onOpenFileSqlSftpEv
      );
      window.removeEventListener(
        "fastshell:open-host-deep-ops",
        onOpenHostOpsEv
      );
      window.removeEventListener(
        "fastshell:open-incident-pinboard",
        onOpenIncidentEv
      );
      window.removeEventListener("fastshell:open-netdiag", onOpenNetDiagEv);
    };
  }, [
    openApiRequestTab,
    openLogStreamTab,
    openFileSqlTab,
    focusedTab?.terminalSessionId,
    focusedTab?.title,
    setGroups,
    setProfiles,
    setSnippets,
    setWorkspaces,
    setApiLibrary,
    setHostOpsSession,
    setShowIncidentPinboard,
    setShowNetDiag,
    showToast,
    t,
  ]);

  useEffect(() => {
    const onSftpSettingsChange = (ev: Event) => {
      const detail = (ev as CustomEvent).detail as
        | {
            sftpHideHiddenFiles?: boolean;
            hideHiddenFiles?: boolean;
            showInspectorTools?: boolean;
            showInspectorSftp?: boolean;
          }
        | undefined;
      if (!detail) return;
      const patch: Partial<WorkbenchSettings> = {};
      if (detail.sftpHideHiddenFiles !== undefined) {
        patch.sftpHideHiddenFiles = detail.sftpHideHiddenFiles;
      } else if (detail.hideHiddenFiles !== undefined) {
        patch.sftpHideHiddenFiles = detail.hideHiddenFiles;
      }
      if (detail.showInspectorTools !== undefined) {
        setShowInspectorTools(detail.showInspectorTools);
        patch.inspectorToolsEnabled = detail.showInspectorTools;
      }
      if (detail.showInspectorSftp !== undefined) {
        setShowInspectorSftp(detail.showInspectorSftp);
        patch.inspectorSftpEnabled = detail.showInspectorSftp;
      }
      if (Object.keys(patch).length > 0) {
        persistSettingsPatch(patch);
      }
    };
    window.addEventListener(
      "fastshell:sftp-settings-change",
      onSftpSettingsChange
    );
    return () =>
      window.removeEventListener(
        "fastshell:sftp-settings-change",
        onSftpSettingsChange
      );
  }, [persistSettingsPatch, setShowInspectorTools, setShowInspectorSftp]);
}

export function useAppSmartEntityLens({
  tabs,
  setTabs,
  focusedTab,
  layoutMode,
  apiLibrary,
  setApiLibrary,
  dbCatalogByTab,
  setDbCatalogByTab,
  setRedisJumpByTab,
  setKafkaJumpByTab,
  activateTab,
  showToast,
  t,
}: {
  tabs: WorkspaceTab[];
  setTabs: React.Dispatch<React.SetStateAction<WorkspaceTab[]>>;
  focusedTab: WorkspaceTab | undefined;
  layoutMode: WorkbenchLayoutMode;
  apiLibrary: ApiLibraryState;
  setApiLibrary: React.Dispatch<React.SetStateAction<ApiLibraryState>>;
  dbCatalogByTab: Record<string, DbTabCatalogState>;
  setDbCatalogByTab: React.Dispatch<
    React.SetStateAction<Record<string, DbTabCatalogState>>
  >;
  setRedisJumpByTab: React.Dispatch<
    React.SetStateAction<Record<string, { key: string; nonce: number }>>
  >;
  setKafkaJumpByTab: React.Dispatch<
    React.SetStateAction<
      Record<string, { value: string; fieldHint?: string; nonce: number }>
    >
  >;
  activateTab: (tab: WorkspaceTab) => void;
  showToast: (msg: string) => void;
  t: (key: string, ...args: Array<string | number>) => string;
}) {
  const probeInSql = useCallback(
    (req: CrossPaneProbeRequest) => {
      const dbTab =
        (req.targetTabId
          ? tabs.find((x) => x.id === req.targetTabId && x.kind === "database")
          : undefined) ?? tabs.find((x) => x.kind === "database");
      if (!dbTab) {
        showToast(t("lens.noOpenDbTab"));
        return;
      }
      activateTab(dbTab);
      setDbCatalogByTab((prev) => ({
        ...prev,
        [dbTab.id]: {
          ...(prev[dbTab.id] ?? {
            session: null,
            databases: [],
            objectsByDb: {},
          }),
          action: {
            kind: "filterValue",
            payload: req.value,
            fieldHint: req.fieldHint,
            nonce: Date.now(),
          },
        },
      }));
    },
    [tabs, activateTab, setDbCatalogByTab, showToast, t]
  );

  const locateInRedis = useCallback(
    (req: CrossPaneProbeRequest) => {
      const redisTab =
        (req.targetTabId
          ? tabs.find((x) => x.id === req.targetTabId && x.kind === "redis")
          : undefined) ?? tabs.find((x) => x.kind === "redis");
      if (!redisTab) {
        showToast(t("请先打开一个 Redis 连接标签页"));
        return;
      }
      activateTab(redisTab);
      setRedisJumpByTab((prev) => ({
        ...prev,
        [redisTab.id]: { key: req.value, nonce: Date.now() },
      }));
    },
    [tabs, activateTab, setRedisJumpByTab, showToast, t]
  );

  const filterInKafka = useCallback(
    (req: CrossPaneProbeRequest) => {
      const kafkaTab =
        (req.targetTabId
          ? tabs.find((x) => x.id === req.targetTabId && x.kind === "kafka")
          : undefined) ?? tabs.find((x) => x.kind === "kafka");
      if (!kafkaTab) {
        showToast(t("lens.noOpenKafkaTab"));
        return;
      }
      activateTab(kafkaTab);
      setKafkaJumpByTab((prev) => ({
        ...prev,
        [kafkaTab.id]: {
          value: req.value,
          fieldHint: req.fieldHint,
          nonce: Date.now(),
        },
      }));
    },
    [tabs, activateTab, setKafkaJumpByTab, showToast, t]
  );

  const saveToApiEnv = useCallback(
    ({ value, fieldHint }: { value: string; fieldHint?: string }) => {
      const varKey = sanitizeApiVarKey(fieldHint);
      const focusedApiEnvId =
        focusedTab?.kind === "api"
          ? focusedTab.apiRequest?.environmentId
          : tabs.find((x) => x.kind === "api" && x.apiRequest?.environmentId)
              ?.apiRequest?.environmentId;

      let chosenEnvId = focusedApiEnvId || apiLibrary.environments[0]?.id || "";
      let nextEnvs: ApiEnvironmentModel[];

      if (
        !chosenEnvId ||
        !apiLibrary.environments.some((e) => e.id === chosenEnvId)
      ) {
        chosenEnvId = `env-${Date.now()}`;
        nextEnvs = [
          ...apiLibrary.environments,
          {
            id: chosenEnvId,
            name: t("开发环境"),
            variables: [
              {
                id: `v-${Date.now()}`,
                enabled: true,
                key: varKey,
                value,
                secret: false,
              },
            ],
          },
        ];
      } else {
        nextEnvs = apiLibrary.environments.map((env) => {
          if (env.id !== chosenEnvId) return env;
          const idx = env.variables.findIndex((v) => v.key.trim() === varKey);
          const nextVars = [...env.variables];
          if (idx >= 0) {
            nextVars[idx] = {
              ...nextVars[idx],
              value,
              enabled: true,
              secret: false,
            };
          } else {
            nextVars.push({
              id: `v-${Date.now()}`,
              enabled: true,
              key: varKey,
              value,
              secret: false,
            });
          }
          return { ...env, variables: nextVars };
        });
      }

      const nextLib: ApiLibraryState = {
        ...apiLibrary,
        environments: nextEnvs,
      };
      setApiLibrary(nextLib);
      if (isTauriRuntime()) {
        void Backend.saveApiLibrary(nextLib).catch(() => {});
      }
      setTabs((prev) =>
        prev.map((tb) =>
          tb.kind === "api" && tb.apiRequest && !tb.apiRequest.environmentId
            ? {
                ...tb,
                apiRequest: { ...tb.apiRequest, environmentId: chosenEnvId },
              }
            : tb
        )
      );
      showToast(t("lens.savedApiEnvToast", varKey));
    },
    [apiLibrary, setApiLibrary, focusedTab, tabs, setTabs, showToast, t]
  );

  const smartLensValue = useMemo<SmartEntityLensContextValue>(() => {
    const formatTargetTabs = (kind: "database" | "redis" | "kafka") => {
      const matching = tabs.filter((x) => x.kind === kind);
      return matching.map((tb) => {
        const dupTitle =
          matching.filter((m) => m.title === tb.title).length > 1;
        const paneSuffix =
          layoutMode !== "single"
            ? ` · ${getWorkbenchPaneTitle(tb.pane, layoutMode, t)}`
            : "";
        const dbSuffix =
          kind === "database" && dbCatalogByTab[tb.id]?.session?.database
            ? ` [${dbCatalogByTab[tb.id].session!.database}]`
            : "";
        return {
          tabId: tb.id,
          label: `${tb.title}${dbSuffix}${dupTitle ? paneSuffix : ""}`,
        };
      });
    };

    const activeApiEnvId =
      focusedTab?.kind === "api"
        ? focusedTab.apiRequest?.environmentId
        : tabs.find((x) => x.kind === "api" && x.apiRequest?.environmentId)
            ?.apiRequest?.environmentId;
    const activeEnv =
      (activeApiEnvId
        ? apiLibrary.environments.find((e) => e.id === activeApiEnvId)
        : undefined) ?? apiLibrary.environments[0];

    return {
      openDbTabs: formatTargetTabs("database"),
      openRedisTabs: formatTargetTabs("redis"),
      openKafkaTabs: formatTargetTabs("kafka"),
      activeApiEnvName: activeEnv?.name ?? null,
      probeInSql,
      locateInRedis,
      filterInKafka,
      saveToApiEnv,
    };
  }, [
    tabs,
    layoutMode,
    dbCatalogByTab,
    focusedTab,
    apiLibrary.environments,
    probeInSql,
    locateInRedis,
    filterInKafka,
    saveToApiEnv,
    t,
  ]);

  return {
    probeInSql,
    locateInRedis,
    smartLensValue,
  };
}
