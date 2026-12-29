import { Backend, base64ToUint8Array } from "../../api";
import type {
  ApiCollectionModel,
  ApiEnvironmentModel,
  ApiRequestModel,
} from "../../types";
import { formatJsonLossless } from "../WorkbenchChrome";
import {
  buildFinalApiUrl,
  resolveEnvironmentVariables,
  resolveInheritedAuth,
  substituteApiVars,
  type TranslateFn,
} from "./apiModels";

export interface StreamLogEntry {
  id: string;
  direction: "in" | "out" | "sys";
  timestampMs: number;
  byteSize: number;
  eventName?: string | null;
  eventId?: string | null;
  text: string;
}

export interface ExtractedLlmDelta {
  provider: "OpenAI" | "Anthropic" | "Gemini" | "Ollama";
  content: string;
  reasoning: string;
  completionTokens?: number;
}

export type WsComposerFormat = "UTF-8" | "JSON" | "Hex" | "Base64";
export type SseHttpMethod = "GET" | "POST" | "PUT" | "PATCH";

export function extractLlmStreamDelta(
  rawData: string,
  eventName?: string | null
): ExtractedLlmDelta | null {
  const trimmed = rawData.trim();
  if (!trimmed || trimmed === "[DONE]") return null;

  const parseLineObj = (line: string): Record<string, unknown> | null => {
    const clean = line.trim();
    if (!clean || clean === "[DONE]" || !clean.startsWith("{")) return null;
    try {
      const parsed = JSON.parse(clean);
      return parsed && typeof parsed === "object" && !Array.isArray(parsed)
        ? (parsed as Record<string, unknown>)
        : null;
    } catch {
      return null;
    }
  };

  const whole = parseLineObj(trimmed);
  const objs = whole
    ? [whole]
    : trimmed
        .split(/\r?\n/)
        .map(parseLineObj)
        .filter((x): x is Record<string, unknown> => x !== null);
  if (objs.length === 0) return null;

  let provider: ExtractedLlmDelta["provider"] | null = null;
  let content = "";
  let reasoning = "";
  let completionTokens: number | undefined;

  for (const obj of objs) {
    // 1. OpenAI / DeepSeek / vLLM (`choices[0].delta.content` / `reasoning_content`)
    if (Array.isArray(obj.choices)) {
      const ch0 = obj.choices[0] as Record<string, unknown> | undefined;
      const delta = ch0?.delta as Record<string, unknown> | undefined;
      if (delta && typeof delta === "object") {
        provider = provider || "OpenAI";
        if (typeof delta.content === "string") content += delta.content;
        if (typeof delta.reasoning_content === "string") {
          reasoning += delta.reasoning_content;
        } else if (typeof delta.reasoning === "string") {
          reasoning += delta.reasoning;
        }
      }
      const usage = obj.usage as Record<string, unknown> | undefined;
      if (typeof usage?.completion_tokens === "number") {
        completionTokens = usage.completion_tokens;
        provider = provider || "OpenAI";
      }
      continue;
    }

    // 2. Anthropic (`content_block_delta` / `delta.text` / `delta.thinking`)
    if (
      obj.type === "content_block_delta" ||
      eventName === "content_block_delta" ||
      obj.type === "message_start" ||
      obj.type === "message_delta" ||
      (obj.delta &&
        typeof obj.delta === "object" &&
        ("text" in (obj.delta as object) || "thinking" in (obj.delta as object)))
    ) {
      provider = provider || "Anthropic";
      const delta = obj.delta as Record<string, unknown> | undefined;
      if (typeof delta?.text === "string") content += delta.text;
      if (typeof delta?.thinking === "string") reasoning += delta.thinking;
      const usage = obj.usage as Record<string, unknown> | undefined;
      if (typeof usage?.output_tokens === "number") {
        completionTokens = usage.output_tokens;
      }
      continue;
    }

    // 3. Google Gemini (`candidates[0].content.parts[*].text`)
    if (Array.isArray(obj.candidates) && obj.candidates.length > 0) {
      provider = provider || "Gemini";
      const cand0 = obj.candidates[0] as Record<string, unknown> | undefined;
      const cObj = cand0?.content as Record<string, unknown> | undefined;
      const parts = Array.isArray(cObj?.parts) ? cObj.parts : [];
      for (const p of parts) {
        if (p && typeof p === "object") {
          const rec = p as Record<string, unknown>;
          if (typeof rec.text === "string") {
            if (rec.thought === true) {
              reasoning += rec.text;
            } else {
              content += rec.text;
            }
          }
        }
      }
      const meta = obj.usageMetadata as Record<string, unknown> | undefined;
      if (typeof meta?.candidatesTokenCount === "number") {
        completionTokens = meta.candidatesTokenCount;
      }
      continue;
    }

    // 4. Ollama (`message.content` or `/api/generate` `response`)
    if (
      obj.message &&
      typeof obj.message === "object" &&
      typeof (obj.message as Record<string, unknown>).content === "string"
    ) {
      provider = provider || "Ollama";
      const m = obj.message as Record<string, unknown>;
      content += String(m.content);
      if (typeof m.thinking === "string") reasoning += m.thinking;
      if (typeof obj.eval_count === "number") completionTokens = obj.eval_count;
      continue;
    }
    if (typeof obj.response === "string" && ("done" in obj || "model" in obj)) {
      provider = provider || "Ollama";
      content += obj.response;
      if (typeof obj.eval_count === "number") completionTokens = obj.eval_count;
    }
  }

  if (!provider) return null;
  return { provider, content, reasoning, completionTokens };
}

export function parseHexToBytes(raw: string): Uint8Array | null {
  const clean = raw
    .trim()
    .replace(/^0x/i, "")
    .replace(/[\s:-]+/g, "");
  if (
    clean.length === 0 ||
    clean.length % 2 !== 0 ||
    !/^[0-9a-fA-F]+$/.test(clean)
  ) {
    return null;
  }
  const out = new Uint8Array(clean.length / 2);
  for (let i = 0; i < out.length; i++) {
    out[i] = parseInt(clean.slice(i * 2, i * 2 + 2), 16);
  }
  return out;
}

export function buildStreamMetricsText(params: {
  ttftMs: number | null;
  streamChunkCount: number;
  firstChunkAtMs: number | null;
  lastChunkAtMs: number | null;
  llmContentLen: number;
  llmReasoningLen: number;
  llmExactTokens: number | null;
}): string | null {
  const {
    ttftMs,
    streamChunkCount,
    firstChunkAtMs,
    lastChunkAtMs,
    llmContentLen,
    llmReasoningLen,
    llmExactTokens,
  } = params;
  if (ttftMs === null && streamChunkCount === 0) return null;
  const parts: string[] = [];
  if (ttftMs !== null) {
    parts.push(`TTFT ${ttftMs} ms`);
  }
  if (streamChunkCount > 0) {
    parts.push(`${streamChunkCount} chunks`);
  }
  const genDurationSec =
    firstChunkAtMs && lastChunkAtMs && lastChunkAtMs > firstChunkAtMs
      ? (lastChunkAtMs - firstChunkAtMs) / 1000
      : 0;
  if (genDurationSec >= 0.05 && streamChunkCount > 1) {
    const chunksPerSec = ((streamChunkCount - 1) / genDurationSec).toFixed(1);
    parts.push(`${chunksPerSec} chunks/s`);
  }
  const totalChars = llmContentLen + llmReasoningLen;
  const estTokens =
    llmExactTokens ??
    (totalChars > 0 ? Math.max(1, Math.ceil(totalChars / 3.6)) : 0);
  if (estTokens > 0) {
    if (genDurationSec >= 0.05) {
      const tokRate = (estTokens / genDurationSec).toFixed(1);
      parts.push(
        `${
          llmExactTokens !== null ? "" : "~"
        }${estTokens} tok (${tokRate} tok/s)`
      );
    } else {
      parts.push(`${llmExactTokens !== null ? "" : "~"}${estTokens} tok`);
    }
  }
  return parts.join(" · ");
}

export async function resolveStreamingTargetAndHeaders(params: {
  request: ApiRequestModel;
  activeEnv: ApiEnvironmentModel | null;
  sessionVars: Record<string, string>;
  collections: ApiCollectionModel[];
}): Promise<{
  vars: Record<string, string>;
  resolvedUrl: string;
  headers: [string, string][];
}> {
  const { request, activeEnv, sessionVars, collections } = params;
  const vars = await resolveEnvironmentVariables(activeEnv, sessionVars);
  let resolvedUrl = buildFinalApiUrl(request, vars);
  if (!resolvedUrl) {
    return { vars, resolvedUrl: "", headers: [] };
  }

  const hdrs: [string, string][] = request.headers
    .filter((h) => h.enabled && h.key.trim())
    .map((h) => [
      substituteApiVars(h.key.trim(), vars),
      substituteApiVars(h.value, vars),
    ]);
  const effectiveAuth =
    request.auth.kind === "inherit"
      ? resolveInheritedAuth(request.id, collections).auth
      : request.auth;
  if (
    effectiveAuth.kind !== "none" &&
    effectiveAuth.kind !== "inherit" &&
    effectiveAuth.secretId
  ) {
    const secret = await Backend.getApiSecret(effectiveAuth.secretId);
    if (secret) {
      if (effectiveAuth.kind === "bearer") {
        hdrs.push(["Authorization", `Bearer ${secret}`]);
      } else if (effectiveAuth.kind === "basic") {
        hdrs.push([
          "Authorization",
          `Basic ${btoa(`${effectiveAuth.username}:${secret}`)}`,
        ]);
      } else if (effectiveAuth.kind === "apiKey") {
        const kName = effectiveAuth.key || "X-API-Key";
        if (effectiveAuth.inQuery) {
          resolvedUrl +=
            (resolvedUrl.includes("?") ? "&" : "?") +
            `${encodeURIComponent(kName)}=${encodeURIComponent(secret)}`;
        } else {
          hdrs.push([kName, secret]);
        }
      }
    }
  }
  return { vars, resolvedUrl, headers: hdrs };
}

export function encodeWsComposerPayload(params: {
  composerFormat: WsComposerFormat;
  composerDraft: string;
  lang: string;
  t: TranslateFn;
}):
  | {
      ok: true;
      wireEncoding: "utf8" | "hex" | "base64";
      binaryBytes: Uint8Array | null;
    }
  | { ok: false; error: string } {
  const { composerFormat, composerDraft, lang, t } = params;
  if (composerFormat === "JSON") {
    const chk = formatJsonLossless(composerDraft);
    if (!chk.ok) {
      return { ok: false, error: `${t("JSON 格式错误")}：${chk.error}` };
    }
    return { ok: true, wireEncoding: "utf8", binaryBytes: null };
  }
  if (composerFormat === "Hex") {
    const parsed = parseHexToBytes(composerDraft);
    if (!parsed) {
      return {
        ok: false,
        error:
          lang === "en"
            ? "Invalid Hex string (must contain even number of hex digits)"
            : "无效的 Hex 十六进制负载（需为偶数位 0-9a-f 字符）",
      };
    }
    return { ok: true, wireEncoding: "hex", binaryBytes: parsed };
  }
  if (composerFormat === "Base64") {
    const cleanB64 = composerDraft.replace(/\s+/g, "");
    try {
      const binaryBytes = base64ToUint8Array(cleanB64);
      return { ok: true, wireEncoding: "base64", binaryBytes };
    } catch (e) {
      return {
        ok: false,
        error: `${
          lang === "en" ? "Invalid Base64" : "Base64 格式错误"
        }: ${String(e)}`,
      };
    }
  }
  return { ok: true, wireEncoding: "utf8", binaryBytes: null };
}

export function openBrowserWebSocketStream(params: {
  resolvedUrl: string;
  protos: string[];
  t: TranslateFn;
  onOpen: (protocol: string) => void;
  onPacketArrived: () => void;
  onPushEntry: (entry: Omit<StreamLogEntry, "id">) => void;
  onError: (msg: string) => void;
  onClosed: (code: number, reason: string) => void;
}): WebSocket {
  const {
    resolvedUrl,
    protos,
    t,
    onOpen,
    onPacketArrived,
    onPushEntry,
    onError,
    onClosed,
  } = params;
  const ws =
    protos.length > 0
      ? new WebSocket(resolvedUrl, protos)
      : new WebSocket(resolvedUrl);
  ws.binaryType = "arraybuffer";
  ws.onopen = () => onOpen(ws.protocol);
  ws.onmessage = (ev) => {
    onPacketArrived();
    if (typeof ev.data === "string") {
      onPushEntry({
        direction: "in",
        timestampMs: Date.now(),
        byteSize: new TextEncoder().encode(ev.data).length,
        text: ev.data,
      });
    } else if (ev.data instanceof ArrayBuffer) {
      const arr = new Uint8Array(ev.data);
      const hex = Array.from(arr.slice(0, 256))
        .map((b) => b.toString(16).padStart(2, "0"))
        .join(" ");
      onPushEntry({
        direction: "in",
        timestampMs: Date.now(),
        byteSize: arr.byteLength,
        text: `[Binary ${arr.byteLength} B] ${hex}${
          arr.byteLength > 256 ? " …" : ""
        }`,
      });
    }
  };
  ws.onerror = () => {
    onError(t("流连接失败。请检查地址、协议和服务状态。"));
  };
  ws.onclose = (ev) => {
    onClosed(ev.code, ev.reason);
  };
  return ws;
}
