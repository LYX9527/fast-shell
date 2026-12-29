import React, { useEffect, useState } from "react";
import { createPortal } from "react-dom";
import {
  open as openFileDialog,
  save as saveFileDialog,
} from "@tauri-apps/plugin-dialog";
import { Check, KeyRound, X } from "lucide-react";
import { Backend, callBackend, isTauriRuntime } from "../../api";
import { useI18n } from "../../i18n";
import { WorkbenchDropdown } from "../common/WorkbenchControls";
import { AiProviderBrandIcon } from "../common/VendorBrandIcons";
import {
  extractSafePointVector,
  type VectorPointRecord,
} from "./vdbSchemaHelpers";

export interface EmbeddingProviderConfig {
  provider: "openai" | "ollama" | "siliconflow" | "dashscope" | "custom";
  endpoint: string;
  model: string;
}

const EMBED_CFG_KEY = "fastshell.vdb.embeddingProvider.v1";

export function loadEmbeddingProviderConfig(): EmbeddingProviderConfig {
  try {
    const raw = window.localStorage.getItem(EMBED_CFG_KEY);
    if (raw) return JSON.parse(raw) as EmbeddingProviderConfig;
  } catch {
    // ignore
  }
  return {
    provider: "openai",
    endpoint: "https://api.openai.com/v1",
    model: "text-embedding-3-small",
  };
}

export function saveEmbeddingProviderConfig(cfg: EmbeddingProviderConfig): void {
  try {
    window.localStorage.setItem(EMBED_CFG_KEY, JSON.stringify(cfg));
  } catch {
    // ignore
  }
}

export const VectorDbEmbeddingModal: React.FC<{
  open: boolean;
  onClose: () => void;
  onSaved: (cfg: EmbeddingProviderConfig) => void;
  onStatusMessage: (msg: string) => void;
}> = ({ open, onClose, onSaved, onStatusMessage }) => {
  const { t } = useI18n();
  const [cfg, setCfg] = useState<EmbeddingProviderConfig>(() =>
    loadEmbeddingProviderConfig()
  );
  const [apiKey, setApiKey] = useState("");
  const [hasKey, setHasKey] = useState(false);

  useEffect(() => {
    if (!open || !isTauriRuntime()) return;
    void Backend.hasEmbeddingApiKey()
      .then(setHasKey)
      .catch(() => {});
  }, [open]);

  if (!open) return null;

  const handleSave = async () => {
    saveEmbeddingProviderConfig(cfg);
    if (apiKey.trim() && isTauriRuntime()) {
      await Backend.saveEmbeddingApiKey({ apiKey: apiKey.trim() }).catch((e) =>
        onStatusMessage(String(e))
      );
      setApiKey("");
      setHasKey(true);
    }
    onSaved(cfg);
    onClose();
  };

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{ width: 440, padding: 16, gap: 10 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", justifyContent: "space-between" }}>
          <strong style={{ fontSize: 15 }}>{t("vdb.embeddingSettings")}</strong>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={14} />
          </button>
        </div>

        <WorkbenchDropdown
          value={cfg.provider}
          leading={
            <AiProviderBrandIcon
              provider={cfg.provider}
              endpoint={cfg.endpoint}
              size={17}
            />
          }
          choices={[
            { value: "openai", label: "OpenAI (/v1/embeddings)" },
            { value: "ollama", label: "Ollama Local (http://127.0.0.1:11434)" },
            { value: "siliconflow", label: "SiliconFlow (https://api.siliconflow.cn/v1)" },
            { value: "dashscope", label: "Alibaba DashScope (Bailian)" },
            { value: "custom", label: "Custom OpenAI-Compatible Endpoint" },
          ]}
          onChange={(provider) =>
            setCfg({
              ...cfg,
              provider,
              endpoint:
                provider === "ollama"
                  ? "http://127.0.0.1:11434"
                  : provider === "openai"
                  ? "https://api.openai.com/v1"
                  : provider === "siliconflow"
                  ? "https://api.siliconflow.cn/v1"
                  : provider === "dashscope"
                  ? "https://dashscope.aliyuncs.com/compatible-mode/v1"
                  : cfg.endpoint,
              model:
                provider === "ollama"
                  ? "nomic-embed-text"
                  : provider === "siliconflow"
                  ? "BAAI/bge-m3"
                  : provider === "dashscope"
                  ? "text-embedding-v3"
                  : provider === "openai"
                  ? "text-embedding-3-small"
                  : cfg.model,
            })
          }
        />

        <input
          className="fs-input fs-mono"
          placeholder="Endpoint URL"
          value={cfg.endpoint}
          onChange={(e) => setCfg({ ...cfg, endpoint: e.target.value })}
        />

        <input
          className="fs-input fs-mono"
          placeholder="Model (e.g. text-embedding-3-small / nomic-embed-text)"
          value={cfg.model}
          onChange={(e) => setCfg({ ...cfg, model: e.target.value })}
        />

        <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
          <div
            style={{
              display: "flex",
              alignItems: "center",
              justifyContent: "space-between",
              fontSize: 11,
            }}
          >
            <span>API Key (OS Credential Vault)</span>
            {hasKey && (
              <span className="fs-badge fs-badge-good">
                <KeyRound size={10} /> Saved
              </span>
            )}
          </div>
          <input
            type="password"
            className="fs-input"
            placeholder={hasKey ? "•••••••• (leave empty to keep)" : "sk-..."}
            value={apiKey}
            onChange={(e) => setApiKey(e.target.value)}
          />
        </div>

        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button type="button" className="fs-btn" onClick={onClose}>
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            onClick={() => void handleSave()}
          >
            <Check size={12} />
            <span>{t("common.save")}</span>
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};

export async function exportVectorPointsJsonl(
  collection: string,
  points: VectorPointRecord[],
  options?: {
    profileId?: string;
    filterJson?: string;
    topK?: number;
    vectorName?: string;
  }
): Promise<number> {
  const out = await saveFileDialog({
    defaultPath: `${collection}.jsonl`,
    filters: [{ name: "JSONL", extensions: ["jsonl"] }],
  });
  if (!out) return 0;

  let resolvedPoints = points;
  const hasMissingVectors = points.some((p) => !extractSafePointVector(p));
  if (hasMissingVectors && options?.profileId) {
    try {
      const res = await callBackend<
        VectorPointRecord[] | { points?: VectorPointRecord[] }
      >("vdb_query_points", {
        profileId: options.profileId,
        collection,
        vector: [],
        filterJson: options.filterJson || "",
        topK: Math.min(200, Math.max(points.length, options.topK || 100)),
        includeVectors: true,
        vectorName: options.vectorName?.trim() || null,
      });
      const fetched = Array.isArray(res) ? res : res?.points || [];
      if (fetched.length > 0) {
        const byId = new Map<string, number[]>();
        for (const fp of fetched) {
          const fv = extractSafePointVector(fp);
          if (fp.id && fv) byId.set(fp.id, fv);
        }
        resolvedPoints = points.map((p) => {
          const existing = extractSafePointVector(p);
          if (existing) return { ...p, vector: existing };
          const hydrated = byId.get(p.id);
          return hydrated ? { ...p, vector: hydrated } : p;
        });
      }
    } catch {
      // Keep best-effort local points if re-fetch fails
    }
  }

  const lines = resolvedPoints.map((p) => {
    let payload: unknown = {};
    try {
      payload = JSON.parse(p.payloadJson);
    } catch {
      payload = p.payloadJson;
    }
    const vector = extractSafePointVector(p) ?? undefined;
    return JSON.stringify({ id: p.id, vector, payload });
  });
  await Backend.writeLocalTextFile(out, lines.join("\n"));
  return lines.length;
}

export async function importVectorPointsJsonl(
  profileId: string,
  collection: string
): Promise<number> {
  const picked = await openFileDialog({
    multiple: false,
    filters: [{ name: "JSONL / JSON", extensions: ["jsonl", "ndjson", "json"] }],
  });
  if (typeof picked !== "string" || !picked) return 0;
  const raw = await Backend.readLocalTextFile(picked);
  const trimmed = raw.trim();
  const entities = trimmed.startsWith("[")
    ? (JSON.parse(trimmed) as unknown[])
    : trimmed
        .split(/\r?\n/)
        .filter((l) => l.trim())
        .map((l) => JSON.parse(l));
  return Backend.vdbInsertEntities(
    profileId,
    collection,
    JSON.stringify(entities)
  );
}
