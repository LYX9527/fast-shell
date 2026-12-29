import React, { useEffect, useMemo, useState } from "react";
import {
  Activity,
  Check,
  Coins,
  Link2,
  Lock,
  Plus,
  RefreshCw,
  Trash2,
} from "lucide-react";
import { Backend, isTauriRuntime } from "../../../api";
import { useI18n } from "../../../i18n";
import type { WorkbenchSettings } from "../../../types";
import {
  WorkbenchConfirmAlert,
  WorkbenchDisclosure,
  WorkbenchDropdown,
  WorkbenchSwitch,
} from "../WorkbenchControls";
import { AiProviderBrandIcon } from "../../common/VendorBrandIcons";
import {
  ConfigurationSettingsSection,
  SavedAiProfileCards,
} from "./ConfigurationAndAiCards";
import {
  AI_PROVIDERS,
  type AiProfilesStoreData,
  type AiServiceProfile,
  parseAiProfilesStore,
  serializeAiProfilesStore,
} from "./preferencesData";

export { ConfigurationSettingsSection };

function isLocalAiEndpoint(provider: string, endpoint: string): boolean {
  if (provider === "ollama") return true;
  const trimmed = endpoint.trim().toLowerCase();
  if (!trimmed) return false;
  try {
    const u = new URL(trimmed);
    const h = u.hostname.replace(/^\[|\]$/g, "");
    return (
      h === "localhost" ||
      h === "127.0.0.1" ||
      h === "::1" ||
      h === "0.0.0.0" ||
      h.endsWith(".local") ||
      /^192\.168\.\d+\.\d+$/.test(h) ||
      /^10\.\d+\.\d+\.\d+$/.test(h) ||
      /^172\.(1[6-9]|2\d|3[0-1])\.\d+\.\d+$/.test(h)
    );
  } catch {
    return (
      trimmed.includes("localhost") ||
      trimmed.includes("127.0.0.1") ||
      trimmed.includes("[::1]")
    );
  }
}

export const AiSettingsSection: React.FC<{
  draft: WorkbenchSettings;
  setDraft: React.Dispatch<React.SetStateAction<WorkbenchSettings>>;
  onChange: (next: WorkbenchSettings) => void;
  onSave: (next: WorkbenchSettings, apiKey?: string) => Promise<void>;
}> = ({ draft, setDraft, onChange, onSave }) => {
  const { t } = useI18n();
  const [store, setStore] = useState<AiProfilesStoreData>(() =>
    parseAiProfilesStore(draft)
  );
  const [selectedId, setSelectedId] = useState<string | null>(
    () => parseAiProfilesStore(draft).preferredId
  );
  const [creating, setCreating] = useState(false);
  const [inspectorOpen, setInspectorOpen] = useState(true);
  const [detailsOpen, setDetailsOpen] = useState(false);
  const [manualModelOpen, setManualModelOpen] = useState(false);

  const [editDraft, setEditDraft] = useState<AiServiceProfile>(() => {
    const init = parseAiProfilesStore(draft);
    return (
      init.profiles.find((p) => p.id === init.preferredId) ??
      init.profiles[0] ?? {
        id: `ai-${Date.now()}`,
        name: "DeepSeek",
        provider: "deepseek",
        endpoint: "https://api.deepseek.com/v1",
        model: "deepseek-chat",
      }
    );
  });
  const [apiKeyInput, setApiKeyInput] = useState("");
  const [savedKeyByProfile, setSavedKeyByProfile] = useState<
    Record<string, string>
  >({});
  const [busyOp, setBusyOp] = useState<
    "models" | "probe" | "balance" | "save" | null
  >(null);
  const [feedback, setFeedback] = useState<{
    ok: boolean;
    text: string;
  } | null>(null);
  const [confirmDeleteId, setConfirmDeleteId] = useState<string | null>(null);

  useEffect(() => {
    if (!isTauriRuntime()) return;
    let cancelled = false;
    void (async () => {
      const map: Record<string, string> = {};
      for (const p of store.profiles) {
        const k = await Backend.getApiSecret(`ai_profile:${p.id}`).catch(
          () => null
        );
        if (k) map[p.id] = k;
      }
      if (!cancelled) setSavedKeyByProfile(map);
    })();
    return () => {
      cancelled = true;
    };
  }, [store.profiles.length]);

  const preferredProfile = useMemo(
    () =>
      store.profiles.find((p) => p.id === store.preferredId) ??
      store.profiles[0] ??
      null,
    [store]
  );

  const persistStore = async (
    nextStore: AiProfilesStoreData,
    globalApiKeyOverride?: string
  ) => {
    setStore(nextStore);
    const pref =
      nextStore.profiles.find((p) => p.id === nextStore.preferredId) ??
      nextStore.profiles[0];
    const nextSettings: WorkbenchSettings = {
      ...draft,
      aiProfilesJson: serializeAiProfilesStore(nextStore),
      aiProvider: pref?.provider || draft.aiProvider,
      aiEndpoint: pref?.endpoint || draft.aiEndpoint,
      aiModel: pref?.model || draft.aiModel,
    };
    setDraft(nextSettings);
    onChange(nextSettings);
    await onSave(nextSettings, globalApiKeyOverride);
  };

  const selectProfileForEdit = (prof: AiServiceProfile) => {
    setCreating(false);
    setSelectedId(prof.id);
    setEditDraft({ ...prof });
    setApiKeyInput("");
    setInspectorOpen(true);
    setFeedback(null);
  };

  const beginCreateProfile = () => {
    const preset = AI_PROVIDERS[0];
    setCreating(true);
    setInspectorOpen(true);
    setDetailsOpen(true);
    setApiKeyInput("");
    setFeedback(null);
    setEditDraft({
      id: `ai-${Date.now()}`,
      name: preset.name,
      provider: preset.id,
      endpoint: preset.base,
      model: preset.defaultModel,
      models: [],
    });
  };

  const resolveEffectiveKey = async (prof: AiServiceProfile): Promise<string> => {
    if (apiKeyInput.trim()) return apiKeyInput.trim();
    if (savedKeyByProfile[prof.id]) return savedKeyByProfile[prof.id];
    if (isTauriRuntime()) {
      const fromVault = await Backend.getApiSecret(`ai_profile:${prof.id}`).catch(
        () => null
      );
      if (fromVault) return fromVault;
    }
    return "";
  };

  const handleSaveProfile = async () => {
    if (!editDraft.name.trim()) return;
    setBusyOp("save");
    setFeedback(null);
    try {
      const trimmedKey = apiKeyInput.trim();
      const hasVaultKey = Boolean(trimmedKey || savedKeyByProfile[editDraft.id]);
      if (trimmedKey && isTauriRuntime()) {
        await Backend.setApiSecret(`ai_profile:${editDraft.id}`, trimmedKey);
        setSavedKeyByProfile((prev) => ({
          ...prev,
          [editDraft.id]: trimmedKey,
        }));
      }
      const finalized: AiServiceProfile = {
        ...editDraft,
        name: editDraft.name.trim(),
        endpoint: editDraft.endpoint.trim(),
        model: editDraft.model.trim(),
        hasKey: hasVaultKey,
      };
      const exists = store.profiles.some((p) => p.id === finalized.id);
      const nextProfiles = exists
        ? store.profiles.map((p) => (p.id === finalized.id ? finalized : p))
        : [...store.profiles, finalized];
      const nextPreferred = store.preferredId ?? finalized.id;
      const isPreferred = nextPreferred === finalized.id;
      const isLocal = isLocalAiEndpoint(
        editDraft.provider,
        editDraft.endpoint
      );
      const keyForGlobal = isPreferred
        ? trimmedKey ||
          savedKeyByProfile[finalized.id] ||
          (isLocal ? "" : undefined)
        : undefined;

      await persistStore(
        { preferredId: nextPreferred, profiles: nextProfiles },
        keyForGlobal
      );
      setCreating(false);
      setSelectedId(finalized.id);
      setEditDraft(finalized);
      setApiKeyInput("");
      setFeedback({ ok: true, text: t("模型服务配置已保存。") });
    } catch (e) {
      setFeedback({ ok: false, text: String(e) });
    } finally {
      setBusyOp(null);
    }
  };

  const handleSetDefault = async (prof: AiServiceProfile) => {
    const key = await resolveEffectiveKey(prof);
    const isLocal = isLocalAiEndpoint(prof.provider, prof.endpoint);
    await persistStore(
      { ...store, preferredId: prof.id },
      key ? key : isLocal ? "" : undefined
    );
    setFeedback({
      ok: true,
      text: `${t("已设为默认服务")}：${prof.name}`,
    });
  };

  const handleDeleteProfile = async (id: string) => {
    setConfirmDeleteId(null);
    const remaining = store.profiles.filter((p) => p.id !== id);
    const nextPreferred =
      store.preferredId === id ? remaining[0]?.id ?? null : store.preferredId;
    if (isTauriRuntime()) {
      await Backend.setApiSecret(`ai_profile:${id}`, "").catch(() => {});
    }
    setSavedKeyByProfile((prev) => {
      const cp = { ...prev };
      delete cp[id];
      return cp;
    });
    const nextPrefObj = remaining.find((p) => p.id === nextPreferred);
    const nextGlobalKey = nextPrefObj
      ? savedKeyByProfile[nextPrefObj.id]
      : undefined;
    await persistStore(
      { preferredId: nextPreferred, profiles: remaining },
      nextGlobalKey
    );
    if (selectedId === id) {
      if (remaining[0]) selectProfileForEdit(remaining[0]);
      else setInspectorOpen(false);
    }
  };

  const handleFetchModels = async () => {
    setBusyOp("models");
    setFeedback(null);
    try {
      const key = await resolveEffectiveKey(editDraft);
      const isLocal = isLocalAiEndpoint(
        editDraft.provider,
        editDraft.endpoint
      );
      const list = await Backend.aiFetchModels(
        editDraft.provider,
        editDraft.endpoint,
        key ? key : isLocal ? "" : undefined
      );
      const nextModel =
        editDraft.model && list.includes(editDraft.model)
          ? editDraft.model
          : list[0] || editDraft.model;
      const updated: AiServiceProfile = {
        ...editDraft,
        model: nextModel,
        models: list,
      };
      setEditDraft(updated);
      if (!creating) {
        const nextProfiles = store.profiles.map((p) =>
          p.id === updated.id ? updated : p
        );
        await persistStore({ ...store, profiles: nextProfiles });
      }
      setFeedback({
        ok: true,
        text: `${t("已获取模型列表")}（${list.length} ${t("项")}）`,
      });
    } catch (e) {
      setFeedback({ ok: false, text: String(e) });
    } finally {
      setBusyOp(null);
    }
  };

  const handleProbeService = async () => {
    setBusyOp("probe");
    setFeedback(null);
    try {
      const key = await resolveEffectiveKey(editDraft);
      const isLocal = isLocalAiEndpoint(
        editDraft.provider,
        editDraft.endpoint
      );
      const latencyMs = await Backend.aiProbeService(
        editDraft.provider,
        editDraft.endpoint,
        key ? key : isLocal ? "" : undefined
      );
      setFeedback({ ok: true, text: `${t("连接成功")} · ${latencyMs} ms` });
    } catch (e) {
      setFeedback({ ok: false, text: String(e) });
    } finally {
      setBusyOp(null);
    }
  };

  const handleQueryBalance = async () => {
    setBusyOp("balance");
    setFeedback(null);
    try {
      const key = await resolveEffectiveKey(editDraft);
      const balanceText = await Backend.aiQueryBalance(
        editDraft.provider,
        editDraft.endpoint,
        key || undefined
      );
      setFeedback({ ok: true, text: `${t("账户余额")}：${balanceText}` });
    } catch (e) {
      setFeedback({ ok: false, text: String(e) });
    } finally {
      setBusyOp(null);
    }
  };

  const modelChoices = useMemo(() => {
    const list = editDraft.models ? [...editDraft.models] : [];
    if (editDraft.model && !list.includes(editDraft.model)) {
      list.unshift(editDraft.model);
    }
    return list.map((m) => ({ value: m, label: m }));
  }, [editDraft.models, editDraft.model]);

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 12 }}>
      <div
        style={{
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
        }}
      >
        <WorkbenchSwitch
          checked={Boolean(draft.aiEnabled)}
          onChange={(aiEnabled) => {
            const next = { ...draft, aiEnabled };
            setDraft(next);
            onChange(next);
            void onSave(next);
          }}
          label={t("启用 AI 功能")}
        />
        <button
          type="button"
          className="fs-btn compact"
          style={{
            background: "var(--fs-selected)",
            fontWeight: 600,
            height: 26,
          }}
          disabled={creating}
          onClick={beginCreateProfile}
        >
          <Plus size={12} />
          <span>{t("添加供应商")}</span>
        </button>
      </div>

      <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
        {t("开关控制终端助手和 AI SQL 草稿。新建服务、保存和设为默认都不会自动联网。")}
      </div>

      <div
        style={{
          fontSize: 11,
          color:
            draft.aiEnabled && preferredProfile
              ? "var(--fs-good)"
              : "var(--fs-warning)",
        }}
      >
        {draft.aiEnabled && preferredProfile
          ? `${t("生成配置已就绪")}：${preferredProfile.name} · ${
              preferredProfile.model || t("未选择模型")
            }`
          : t("AI 尚未启用或尚未配置默认服务。")}
      </div>

      <div className="fs-rule" />

      <div style={{ fontSize: 13, fontWeight: 600 }}>
        {t("已保存的模型服务")} ({store.profiles.length})
      </div>

      <SavedAiProfileCards
        store={store}
        creating={creating}
        inspectorOpen={inspectorOpen}
        selectedId={selectedId}
        onSetDefault={(p) => void handleSetDefault(p)}
        onSelectForEdit={selectProfileForEdit}
        onCollapseInspector={() => setInspectorOpen(false)}
      />

      {(creating || (inspectorOpen && selectedId)) && (
        <div
          style={{
            padding: 10,
            borderRadius: 5,
            background: "var(--fs-listing)",
            border: "1px solid var(--fs-track)",
            display: "flex",
            flexDirection: "column",
            gap: 9,
          }}
        >
          <div
            style={{
              display: "flex",
              justifyContent: "space-between",
              alignItems: "center",
            }}
          >
            <span style={{ fontSize: 13, fontWeight: 600 }}>
              {creating
                ? t("新建模型服务")
                : `${t("配置")}「${editDraft.name}」`}
            </span>
            {creating && (
              <button
                type="button"
                className="fs-btn compact"
                onClick={() => {
                  setCreating(false);
                  if (preferredProfile) selectProfileForEdit(preferredProfile);
                }}
              >
                {t("取消新建")}
              </button>
            )}
          </div>

          <div
            style={{
              display: "flex",
              alignItems: "center",
              gap: 7,
              flexWrap: "wrap",
            }}
          >
            <button
              type="button"
              className="fs-btn compact"
              disabled={busyOp !== null || !editDraft.endpoint.trim()}
              onClick={() => void handleFetchModels()}
            >
              <RefreshCw size={11} />
              <span>
                {busyOp === "models" ? t("获取中…") : t("获取模型")}
              </span>
            </button>
            <button
              type="button"
              className="fs-btn compact"
              disabled={busyOp !== null || !editDraft.endpoint.trim()}
              onClick={() => void handleProbeService()}
            >
              <Activity size={11} />
              <span>
                {busyOp === "probe" ? t("探测中…") : t("测试连接")}
              </span>
            </button>
            <button
              type="button"
              className="fs-btn compact"
              disabled={busyOp !== null || !editDraft.endpoint.trim()}
              onClick={() => void handleQueryBalance()}
            >
              <Coins size={11} />
              <span>
                {busyOp === "balance" ? t("查询中…") : t("查询余额")}
              </span>
            </button>
          </div>

          {busyOp && <div className="fs-activity-line" />}

          {modelChoices.length > 0 && (
            <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
              <span style={{ fontSize: 12, width: 72 }}>{t("生成模型")}</span>
              <div style={{ flex: 1 }}>
                <WorkbenchDropdown
                  value={editDraft.model}
                  choices={modelChoices}
                  onChange={async (model) => {
                    const updated = { ...editDraft, model };
                    setEditDraft(updated);
                    if (!creating) {
                      const nextProfiles = store.profiles.map((p) =>
                        p.id === updated.id ? updated : p
                      );
                      await persistStore({ ...store, profiles: nextProfiles });
                    }
                  }}
                />
              </div>
            </div>
          )}

          <WorkbenchDisclosure
            open={manualModelOpen || modelChoices.length === 0}
            onToggle={() => setManualModelOpen((v) => !v)}
            title={t("手动填写模型 ID")}
          >
            <div style={{ display: "flex", gap: 6, paddingTop: 4 }}>
              <input
                className="fs-input fs-mono"
                placeholder={t("模型 ID（如 deepseek-chat / gpt-4o-mini）")}
                value={editDraft.model}
                onChange={(e) =>
                  setEditDraft({ ...editDraft, model: e.target.value })
                }
              />
            </div>
          </WorkbenchDisclosure>

          <WorkbenchDisclosure
            open={creating || detailsOpen}
            onToggle={() => setDetailsOpen((v) => !v)}
            title={t("编辑服务配置")}
          >
            <div
              style={{
                display: "flex",
                flexDirection: "column",
                gap: 8,
                paddingTop: 4,
              }}
            >
              <input
                className="fs-input"
                placeholder={t("服务名称")}
                value={editDraft.name}
                onChange={(e) =>
                  setEditDraft({ ...editDraft, name: e.target.value })
                }
              />

              <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {t("服务协议 / 供应商")}
              </div>
              <div
                style={{
                  display: "grid",
                  gridTemplateColumns: "repeat(3, 1fr)",
                  gap: 5,
                }}
              >
                {AI_PROVIDERS.map((p) => {
                  const active = editDraft.provider === p.id;
                  return (
                    <button
                      key={p.id}
                      type="button"
                      className="fs-btn compact"
                      style={{
                        justifyContent: "space-between",
                        height: 30,
                        padding: "0 7px",
                        background: active
                          ? "var(--fs-selected)"
                          : "var(--fs-surface)",
                      }}
                      onClick={() =>
                        setEditDraft({
                          ...editDraft,
                          provider: p.id,
                          name:
                            creating ||
                            AI_PROVIDERS.some((x) => x.name === editDraft.name)
                              ? p.name
                              : editDraft.name,
                          endpoint: p.base,
                          model: p.defaultModel,
                        })
                      }
                    >
                      <span
                        style={{
                          display: "inline-flex",
                          alignItems: "center",
                          gap: 6,
                          minWidth: 0,
                          overflow: "hidden",
                        }}
                      >
                        <AiProviderBrandIcon provider={p.id} size={18} />
                        <span
                          style={{
                            overflow: "hidden",
                            textOverflow: "ellipsis",
                            whiteSpace: "nowrap",
                          }}
                        >
                          {p.name}
                        </span>
                      </span>
                      {active && <Check size={11} style={{ flexShrink: 0 }} />}
                    </button>
                  );
                })}
              </div>

              <div className="fs-field-box">
                <Link2 size={13} color="var(--fs-accent)" />
                <input
                  className="fs-mono"
                  placeholder="https://api.openai.com/v1"
                  value={editDraft.endpoint}
                  onChange={(e) =>
                    setEditDraft({ ...editDraft, endpoint: e.target.value })
                  }
                />
              </div>

              <div className="fs-field-box">
                <Lock size={13} color="var(--fs-accent)" />
                <input
                  type="password"
                  placeholder={
                    savedKeyByProfile[editDraft.id]
                      ? t("已存入系统凭据库；留空继续使用")
                      : isLocalAiEndpoint(
                          editDraft.provider,
                          editDraft.endpoint
                        )
                      ? t("ai.localKeyOptional")
                      : t("输入 API 密钥")
                  }
                  value={apiKeyInput}
                  onChange={(e) => setApiKeyInput(e.target.value)}
                />
              </div>

              <div style={{ display: "flex", gap: 6, flexWrap: "wrap" }}>
                <button
                  type="button"
                  className="fs-btn fs-btn-primary compact"
                  disabled={busyOp !== null || !editDraft.name.trim()}
                  onClick={() => void handleSaveProfile()}
                >
                  {creating ? t("创建服务") : t("保存服务")}
                </button>
                {!creating && store.profiles.length > 0 && (
                  <button
                    type="button"
                    className="fs-btn fs-btn-danger compact"
                    disabled={busyOp !== null}
                    onClick={() => setConfirmDeleteId(editDraft.id)}
                  >
                    <Trash2 size={11} />
                    <span>{t("删除模型服务…")}</span>
                  </button>
                )}
              </div>
            </div>
          </WorkbenchDisclosure>

          {feedback && (
            <div
              style={{
                fontSize: 11,
                color: feedback.ok ? "var(--fs-good)" : "var(--fs-warning)",
              }}
            >
              {feedback.text}
            </div>
          )}
        </div>
      )}

      {confirmDeleteId && (
        <WorkbenchConfirmAlert
          title={t("删除模型服务？")}
          message={t("服务配置和保存在本机凭据库的对应 API 密钥都会移除。")}
          confirmLabel={t("common.delete")}
          danger
          onCancel={() => setConfirmDeleteId(null)}
          onConfirm={() => void handleDeleteProfile(confirmDeleteId)}
        />
      )}
    </div>
  );
};
