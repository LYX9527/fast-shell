import React, { useEffect, useMemo, useRef, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  ChevronDown,
  ChevronRight,
  Copy,
  Play,
  Send,
  Sparkles,
  Square,
  Trash2,
  Zap,
} from "lucide-react";
import { Backend, base64ToUint8Array, callBackend, isTauriRuntime } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ApiCollectionModel,
  ApiEnvironmentModel,
  ApiRequestModel,
} from "../../types";
import {
  formatJsonLossless,
  SyntaxCodeEditor,
  WorkbenchDropdown,
  WorkbenchSegmented,
} from "../WorkbenchChrome";
import { AiProviderBrandIcon } from "../common/VendorBrandIcons";
import {
  buildFinalApiUrl,
  dispatchOpenNetDiag,
  parseDiagTargetFromUrl,
  resolveEnvironmentVariables,
  resolveInheritedAuth,
  resolveSyncEnvVars,
  substituteApiVars,
} from "./apiModels";

export interface ApiStreamingPaneProps {
  mode: "ws" | "sse";
  onChangeMode: (next: "ws" | "sse") => void;
  request: ApiRequestModel;
  activeEnv: ApiEnvironmentModel | null;
  collections: ApiCollectionModel[];
  sessionVars: Record<string, string>;
  onUpdateRequest: (next: ApiRequestModel) => void;
  onToast: (msg: string) => void;
}

interface StreamLogEntry {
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
      (obj.delta && typeof obj.delta === "object" && ("text" in (obj.delta as object) || "thinking" in (obj.delta as object)))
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

type WsComposerFormat = "UTF-8" | "JSON" | "Hex" | "Base64";
type SseHttpMethod = "GET" | "POST" | "PUT" | "PATCH";

function parseHexToBytes(raw: string): Uint8Array | null {
  const clean = raw
    .trim()
    .replace(/^0x/i, "")
    .replace(/[\s:-]+/g, "");
  if (clean.length === 0 || clean.length % 2 !== 0 || !/^[0-9a-fA-F]+$/.test(clean)) {
    return null;
  }
  const out = new Uint8Array(clean.length / 2);
  for (let i = 0; i < out.length; i++) {
    out[i] = parseInt(clean.slice(i * 2, i * 2 + 2), 16);
  }
  return out;
}

export const ApiStreamingPane: React.FC<ApiStreamingPaneProps> = ({
  mode,
  onChangeMode,
  request,
  activeEnv,
  collections,
  sessionVars,
  onUpdateRequest,
  onToast,
}) => {
  const { lang, t } = useI18n();
  const [phase, setPhase] = useState<
    "idle" | "connecting" | "connected" | "closed" | "error"
  >("idle");
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const [subprotocol, setSubprotocol] = useState("");
  const [composerFormat, setComposerFormat] = useState<WsComposerFormat>("JSON");
  const [composerDraft, setComposerDraft] = useState('{\n  "type": "ping"\n}');
  const [composerErr, setComposerErr] = useState<string | null>(null);
  const [sseBodyErr, setSseBodyErr] = useState<string | null>(null);
  const [showLlmReasoning, setShowLlmReasoning] = useState(true);
  const [filterText, setFilterText] = useState("");
  const [entries, setEntries] = useState<StreamLogEntry[]>([]);
  const [expandedIds, setExpandedIds] = useState<Record<string, boolean>>({});

  // Streaming timing & LLM delta aggregation state
  const connectStartedAtRef = useRef<number | null>(null);
  const firstPacketRecordedRef = useRef<boolean>(false);
  const [ttftMs, setTtftMs] = useState<number | null>(null);
  const [firstChunkAtMs, setFirstChunkAtMs] = useState<number | null>(null);
  const [lastChunkAtMs, setLastChunkAtMs] = useState<number | null>(null);
  const [streamChunkCount, setStreamChunkCount] = useState(0);
  const [llmProvider, setLlmProvider] = useState<ExtractedLlmDelta["provider"] | null>(
    null
  );
  const [llmContent, setLlmContent] = useState("");
  const [llmReasoning, setLlmReasoning] = useState("");
  const [llmExactTokens, setLlmExactTokens] = useState<number | null>(null);

  const sseMethod: SseHttpMethod = useMemo(() => {
    const upper = (request.method || "GET").trim().toUpperCase();
    return upper === "POST" || upper === "PUT" || upper === "PATCH"
      ? upper
      : "GET";
  }, [request.method]);

  const wsRef = useRef<WebSocket | null>(null);
  const sseStreamIdRef = useRef<string | null>(null);
  const nativeWsStreamRef = useRef<boolean>(false);
  const isActive = phase === "connecting" || phase === "connected";

  const resetLlmAndStats = () => {
    firstPacketRecordedRef.current = false;
    setTtftMs(null);
    setFirstChunkAtMs(null);
    setLastChunkAtMs(null);
    setStreamChunkCount(0);
    setLlmProvider(null);
    setLlmContent("");
    setLlmReasoning("");
    setLlmExactTokens(null);
  };

  const pushEntry = (entry: Omit<StreamLogEntry, "id">) => {
    setEntries((prev) => [
      { ...entry, id: `st-${Date.now()}-${Math.random().toString(36).slice(2, 7)}` },
      ...prev.slice(0, 299),
    ]);
  };

  const disconnectAll = () => {
    if (wsRef.current) {
      try {
        wsRef.current.close(1000, "Client closed");
      } catch {
        // ignore
      }
      wsRef.current = null;
    }
    if (sseStreamIdRef.current) {
      const sid = sseStreamIdRef.current;
      const wasWs = nativeWsStreamRef.current;
      sseStreamIdRef.current = null;
      nativeWsStreamRef.current = false;
      if (wasWs) {
        void Backend.apiWsDisconnect(sid).catch(() => {});
      } else {
        void Backend.apiSseDisconnect(sid).catch(() => {});
      }
    }
  };

  useEffect(() => {
    let disposed = false;
    let unlisten: (() => void) | null = null;
    void Backend.onApiStreamEvent((ev) => {
      if (disposed || !sseStreamIdRef.current || ev.streamId !== sseStreamIdRef.current) return;
      const ts = ev.timestampMs || Date.now();
      if (ev.kind === "connected") {
        setPhase("connected");
        pushEntry({
          direction: "sys",
          timestampMs: ts,
          byteSize: 0,
          text: nativeWsStreamRef.current
            ? t("已连接")
            : t("SSE 流已建立连接"),
        });
      } else if (ev.kind === "event" || ev.kind === "message") {
        if (!firstPacketRecordedRef.current && connectStartedAtRef.current !== null) {
          firstPacketRecordedRef.current = true;
          const nowWall = Date.now();
          setTtftMs(Math.max(1, nowWall - connectStartedAtRef.current));
          setFirstChunkAtMs(nowWall);
        }
        setLastChunkAtMs(Date.now());
        setStreamChunkCount((c) => c + 1);

        const isNativeWsBinary =
          nativeWsStreamRef.current && ev.eventName === "binary";
        let displayPayload = ev.data;
        let byteLen = new TextEncoder().encode(ev.data).length;
        if (isNativeWsBinary) {
          try {
            const bytes = base64ToUint8Array(ev.data);
            byteLen = bytes.byteLength;
            const hexPreview = Array.from(bytes.slice(0, 256))
              .map((b) => b.toString(16).padStart(2, "0"))
              .join(" ");
            displayPayload = `[Binary ${byteLen} B] ${hexPreview}${
              byteLen > 256 ? " …" : ""
            }`;
          } catch {
            // keep raw base64
          }
        } else if (!nativeWsStreamRef.current) {
          const delta = extractLlmStreamDelta(ev.data, ev.eventName);
          if (delta) {
            setLlmProvider((prev) => prev || delta.provider);
            if (delta.content) {
              setLlmContent((prev) => prev + delta.content);
            }
            if (delta.reasoning) {
              setLlmReasoning((prev) => prev + delta.reasoning);
            }
            if (delta.completionTokens !== undefined) {
              setLlmExactTokens(delta.completionTokens);
            }
          }
        }

        pushEntry({
          direction: "in",
          timestampMs: ts,
          byteSize: byteLen,
          eventName: ev.eventName || "message",
          eventId: ev.eventId || null,
          text: displayPayload,
        });
      } else if (ev.kind === "closed") {
        sseStreamIdRef.current = null;
        setPhase("closed");
        pushEntry({
          direction: "sys",
          timestampMs: ts,
          byteSize: 0,
          text: t("流已结束"),
        });
      } else if (ev.kind === "error") {
        sseStreamIdRef.current = null;
        setPhase("error");
        setErrorMsg(ev.data || t("流连接失败。请检查地址、协议和服务状态。"));
      }
    }).then((u) => {
      if (disposed) {
        u();
      } else {
        unlisten = u;
      }
    });
    return () => {
      disposed = true;
      if (unlisten) unlisten();
      disconnectAll();
    };
  }, []);

  const connectStream = async () => {
    if (isActive) return;
    setErrorMsg(null);
    setSseBodyErr(null);
    resetLlmAndStats();
    const vars = await resolveEnvironmentVariables(activeEnv, sessionVars);
    let resolvedUrl = buildFinalApiUrl(request, vars);
    if (!resolvedUrl) return;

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
        if (effectiveAuth.kind === "bearer")
          hdrs.push(["Authorization", `Bearer ${secret}`]);
        else if (effectiveAuth.kind === "basic")
          hdrs.push([
            "Authorization",
            `Basic ${btoa(`${effectiveAuth.username}:${secret}`)}`,
          ]);
        else if (effectiveAuth.kind === "apiKey") {
          const kName = effectiveAuth.key || "X-API-Key";
          if (effectiveAuth.inQuery)
            resolvedUrl +=
              (resolvedUrl.includes("?") ? "&" : "?") +
              `${encodeURIComponent(kName)}=${encodeURIComponent(secret)}`;
          else hdrs.push([kName, secret]);
        }
      }
    }

    connectStartedAtRef.current = Date.now();

    if (mode === "ws") {
      const lower = resolvedUrl.toLowerCase();
      if (!lower.startsWith("ws://") && !lower.startsWith("wss://")) {
        setErrorMsg(t("WebSocket 地址须以 ws:// 或 wss:// 开头。"));
        setPhase("error");
        return;
      }
      const protos = subprotocol
        .split(",")
        .map((s) => s.trim())
        .filter(Boolean);

      if (isTauriRuntime()) {
        const sid = `ws-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`;
        sseStreamIdRef.current = sid;
        nativeWsStreamRef.current = true;
        setPhase("connecting");
        try {
          await Backend.apiWsConnect({
            streamId: sid,
            url: resolvedUrl,
            headers: hdrs,
            subprotocols: protos,
            caPem: request.caPem || "",
            insecureSkipVerify: Boolean(request.insecureSkipVerify),
            sshTunnelProfileId: request.sshTunnelProfileId || null,
          });
        } catch (err) {
          sseStreamIdRef.current = null;
          nativeWsStreamRef.current = false;
          setPhase("error");
          setErrorMsg(String(err));
        }
        return;
      }

      setPhase("connecting");
      try {
        const ws =
          protos.length > 0
            ? new WebSocket(resolvedUrl, protos)
            : new WebSocket(resolvedUrl);
        ws.binaryType = "arraybuffer";
        wsRef.current = ws;
        ws.onopen = () => {
          setPhase("connected");
          pushEntry({
            direction: "sys",
            timestampMs: Date.now(),
            byteSize: 0,
            text: `${t("已连接")} ${resolvedUrl}${ws.protocol ? ` (${ws.protocol})` : ""}`,
          });
        };
        ws.onmessage = (ev) => {
          if (!firstPacketRecordedRef.current && connectStartedAtRef.current !== null) {
            firstPacketRecordedRef.current = true;
            const nowWall = Date.now();
            setTtftMs(Math.max(1, nowWall - connectStartedAtRef.current));
            setFirstChunkAtMs(nowWall);
          }
          setLastChunkAtMs(Date.now());
          setStreamChunkCount((c) => c + 1);
          if (typeof ev.data === "string") {
            pushEntry({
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
            pushEntry({
              direction: "in",
              timestampMs: Date.now(),
              byteSize: arr.byteLength,
              text: `[Binary ${arr.byteLength} B] ${hex}${arr.byteLength > 256 ? " …" : ""}`,
            });
          }
        };
        ws.onerror = () => {
          setPhase("error");
          setErrorMsg(t("流连接失败。请检查地址、协议和服务状态。"));
        };
        ws.onclose = (ev) => {
          wsRef.current = null;
          setPhase((cur) => (cur === "error" ? "error" : "closed"));
          pushEntry({
            direction: "sys",
            timestampMs: Date.now(),
            byteSize: 0,
            text: `${t("流已结束")} (Code ${ev.code}${ev.reason ? `: ${ev.reason}` : ""})`,
          });
        };
      } catch (err) {
        setPhase("error");
        setErrorMsg(String(err));
      }
      return;
    }

    const lower = resolvedUrl.toLowerCase();
    if (!lower.startsWith("http://") && !lower.startsWith("https://")) {
      setErrorMsg(t("SSE 地址须以 http:// 或 https:// 开头。"));
      setPhase("error");
      return;
    }

    const resolvedSseBody =
      sseMethod !== "GET" && request.body.trim()
        ? substituteApiVars(request.body, vars)
        : "";
    if (
      sseMethod !== "GET" &&
      resolvedSseBody &&
      !hdrs.some(([k]) => k.toLowerCase() === "content-type")
    ) {
      hdrs.push(["Content-Type", "application/json"]);
    }

    const sid = `sse-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`;
    sseStreamIdRef.current = sid;
    nativeWsStreamRef.current = false;
    setPhase("connecting");
    try {
      await callBackend<void>("api_sse_connect", {
        streamId: sid,
        url: resolvedUrl,
        headers: hdrs,
        method: sseMethod,
        body: sseMethod === "GET" || !resolvedSseBody ? null : resolvedSseBody,
        insecureSkipVerify: Boolean(request.insecureSkipVerify),
        sshTunnelProfileId: request.sshTunnelProfileId || null,
        k8sTunnelProfileId: request.k8sTunnelSpec?.k8sProfileId || null,
        k8sTunnelSpec: request.k8sTunnelSpec
          ? JSON.stringify(request.k8sTunnelSpec)
          : null,
        caPem: request.caPem || null,
      });
    } catch (err) {
      sseStreamIdRef.current = null;
      setPhase("error");
      setErrorMsg(String(err));
    }
  };

  const sendWsMessage = async () => {
    if (mode !== "ws" || phase !== "connected" || !composerDraft) return;
    let wireEncoding: "utf8" | "hex" | "base64" = "utf8";
    let binaryBytes: Uint8Array | null = null;

    if (composerFormat === "JSON") {
      const chk = formatJsonLossless(composerDraft);
      if (!chk.ok) {
        setComposerErr(`${t("JSON 格式错误")}：${chk.error}`);
        return;
      }
      wireEncoding = "utf8";
    } else if (composerFormat === "Hex") {
      const parsed = parseHexToBytes(composerDraft);
      if (!parsed) {
        setComposerErr(
          lang === "en"
            ? "Invalid Hex string (must contain even number of hex digits)"
            : "无效的 Hex 十六进制负载（需为偶数位 0-9a-f 字符）"
        );
        return;
      }
      wireEncoding = "hex";
      binaryBytes = parsed;
    } else if (composerFormat === "Base64") {
      const cleanB64 = composerDraft.replace(/\s+/g, "");
      try {
        binaryBytes = base64ToUint8Array(cleanB64);
      } catch (e) {
        setComposerErr(
          `${lang === "en" ? "Invalid Base64" : "Base64 格式错误"}: ${String(e)}`
        );
        return;
      }
      wireEncoding = "base64";
    }

    setComposerErr(null);
    if (nativeWsStreamRef.current && sseStreamIdRef.current) {
      try {
        await Backend.apiWsSend(
          sseStreamIdRef.current,
          composerDraft,
          wireEncoding
        );
      } catch (err) {
        setErrorMsg(String(err));
        return;
      }
    } else if (wsRef.current) {
      if (binaryBytes) {
        wsRef.current.send(binaryBytes);
      } else {
        wsRef.current.send(composerDraft);
      }
    } else {
      return;
    }

    const outByteSize = binaryBytes
      ? binaryBytes.byteLength
      : new TextEncoder().encode(composerDraft).length;
    pushEntry({
      direction: "out",
      timestampMs: Date.now(),
      byteSize: outByteSize,
      eventName: wireEncoding === "utf8" ? "text" : wireEncoding,
      text:
        wireEncoding === "utf8"
          ? composerDraft
          : `[${composerFormat} ${outByteSize} B] ${composerDraft.trim()}`,
    });
  };

  const filteredEntries = useMemo(() => {
    const q = filterText.trim().toLowerCase();
    if (!q) return entries;
    return entries.filter(
      (e) =>
        e.text.toLowerCase().includes(q) ||
        Boolean(e.eventName?.toLowerCase().includes(q)) ||
        Boolean(e.eventId?.toLowerCase().includes(q))
    );
  }, [entries, filterText]);

  const streamMetricsText = useMemo(() => {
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
    const totalChars = llmContent.length + llmReasoning.length;
    const estTokens =
      llmExactTokens ?? (totalChars > 0 ? Math.max(1, Math.ceil(totalChars / 3.6)) : 0);
    if (estTokens > 0) {
      if (genDurationSec >= 0.05) {
        const tokRate = (estTokens / genDurationSec).toFixed(1);
        parts.push(
          `${llmExactTokens !== null ? "" : "~"}${estTokens} tok (${tokRate} tok/s)`
        );
      } else {
        parts.push(`${llmExactTokens !== null ? "" : "~"}${estTokens} tok`);
      }
    }
    return parts.join(" · ");
  }, [
    ttftMs,
    streamChunkCount,
    firstChunkAtMs,
    lastChunkAtMs,
    llmContent.length,
    llmReasoning.length,
    llmExactTokens,
  ]);

  const handleTriggerNetDiag = () => {
    const syncVars = resolveSyncEnvVars(activeEnv, sessionVars);
    const lowerUrl = request.url.trim().toLowerCase();
    const isPlain = lowerUrl.startsWith("http://") || lowerUrl.startsWith("ws://");
    const target = parseDiagTargetFromUrl(
      request.url,
      syncVars,
      isPlain ? 80 : 443,
      !isPlain
    );
    if (target) {
      dispatchOpenNetDiag({
        host: target.host,
        port: target.port,
        mode: "tcpMatrix",
      });
    }
  };

  const statusInfo =
    phase === "connecting"
      ? { label: t("连接中"), color: "var(--fs-warning)" }
      : phase === "connected"
      ? { label: t("已连接"), color: "var(--fs-good)" }
      : phase === "closed"
      ? { label: t("流已结束"), color: "var(--fs-muted)" }
      : phase === "error"
      ? { label: t("连接失败"), color: "var(--fs-error)" }
      : { label: t("未连接"), color: "var(--fs-muted)" };

  return (
    <div
      style={{
        flex: 1,
        minHeight: 0,
        padding: 10,
        display: "flex",
        flexDirection: "column",
        gap: 9,
        background: "var(--fs-surface)",
      }}
    >
      <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
        <WorkbenchDropdown
          ariaLabel={t("流协议")}
          width={114}
          disabled={isActive}
          value={mode}
          onChange={(v) => onChangeMode(v as "ws" | "sse")}
          choices={[
            { value: "ws", label: "WebSocket" },
            { value: "sse", label: "SSE" },
          ]}
        />
        {mode === "sse" && (
          <WorkbenchDropdown
            ariaLabel="SSE HTTP Method"
            width={88}
            disabled={isActive}
            value={sseMethod}
            onChange={(m) =>
              onUpdateRequest({
                ...request,
                method: m,
                bodyKind:
                  m !== "GET" && request.bodyKind === "none"
                    ? "json"
                    : request.bodyKind,
              })
            }
            choices={(["GET", "POST", "PUT", "PATCH"] as const).map((m) => ({
              value: m,
              label: m,
            }))}
          />
        )}
        <input
          className="fs-input fs-mono"
          style={{ flex: 1 }}
          disabled={isActive}
          placeholder={
            mode === "ws"
              ? "wss://api.example.com/v1/stream"
              : sseMethod === "POST"
              ? "https://api.openai.com/v1/chat/completions"
              : "https://api.example.com/v1/events"
          }
          value={request.url}
          onChange={(e) => onUpdateRequest({ ...request, url: e.target.value })}
          onKeyDown={(e) => {
            if (e.key === "Enter" && !isActive && request.url.trim()) void connectStream();
          }}
        />
        {mode === "ws" && (
          <input
            className="fs-input fs-mono"
            style={{ width: 138 }}
            disabled={isActive}
            placeholder={t("子协议（可选）")}
            value={subprotocol}
            onChange={(e) => setSubprotocol(e.target.value)}
          />
        )}
        {!isActive ? (
          <button
            className="fs-btn fs-btn-primary compact"
            disabled={!request.url.trim()}
            onClick={() => void connectStream()}
          >
            <Play size={11} /> {t("common.connect")}
          </button>
        ) : (
          <button
            className="fs-btn compact"
            onClick={() => {
              disconnectAll();
              setPhase("idle");
            }}
          >
            <Square size={11} /> {t("断开")}
          </button>
        )}
      </div>

      <div style={{ display: "flex", alignItems: "center", gap: 7, fontSize: 11 }}>
        <span
          style={{
            width: 7,
            height: 7,
            borderRadius: "50%",
            background: statusInfo.color,
            display: "inline-block",
          }}
        />
        <span style={{ color: statusInfo.color, fontWeight: 600 }}>{statusInfo.label}</span>
        {streamMetricsText && (
          <span
            className="fs-mono"
            style={{
              padding: "1px 6px",
              borderRadius: 4,
              background: "var(--fs-selected)",
              color: "var(--fs-accent)",
            }}
          >
            {streamMetricsText}
          </span>
        )}
        <div style={{ flex: 1 }} />
        <span style={{ color: "var(--fs-muted)" }}>{t("记录仅保留在内存，不自动重连")}</span>
      </div>

      {errorMsg && (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 8,
            fontSize: 11.5,
            color: "var(--fs-error)",
          }}
        >
          <span style={{ flex: 1, wordBreak: "break-word" }}>{errorMsg}</span>
          <button
            type="button"
            className="fs-btn compact"
            style={{ flexShrink: 0, height: 22 }}
            onClick={handleTriggerNetDiag}
          >
            <Zap size={11} />
            <span>{lang === "en" ? "Network Diagnose" : "网络诊断"}</span>
          </button>
        </div>
      )}

      {/* SSE POST / PUT / PATCH Request Body Editor (for OpenAI / Anthropic / Gemini / Ollama / MCP Streamable HTTP) */}
      {mode === "sse" && sseMethod !== "GET" && (
        <div
          style={{
            display: "flex",
            flexDirection: "column",
            gap: 6,
            padding: 8,
            borderRadius: 5,
            border: "1px solid var(--fs-track)",
            background: "var(--fs-listing)",
          }}
        >
          <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <strong style={{ fontSize: 11.5 }}>
              {sseMethod} {lang === "en" ? "Request Body (JSON)" : "请求体 (JSON / 流式负载)"}
            </strong>
            <button
              type="button"
              className="fs-btn compact"
              disabled={isActive || !request.body.trim()}
              onClick={() => {
                const res = formatJsonLossless(request.body);
                if (res.ok) {
                  onUpdateRequest({ ...request, body: res.formatted });
                  setSseBodyErr(null);
                } else {
                  setSseBodyErr(`${t("JSON 格式错误")}：${res.error}`);
                }
              }}
            >
              {t("格式化")}
            </button>
            {!request.body.trim() && (
              <div style={{ display: "inline-flex", alignItems: "center", gap: 4 }}>
                {(
                  [
                    {
                      id: "openai",
                      label: "OpenAI",
                      url: "https://api.openai.com/v1/chat/completions",
                      model: "gpt-4o-mini",
                    },
                    {
                      id: "deepseek",
                      label: "DeepSeek",
                      url: "https://api.deepseek.com/chat/completions",
                      model: "deepseek-reasoner",
                    },
                    {
                      id: "anthropic",
                      label: "Anthropic",
                      url: "https://api.anthropic.com/v1/messages",
                      model: "claude-3-5-sonnet-latest",
                    },
                  ] as const
                ).map((preset) => (
                  <button
                    key={preset.id}
                    type="button"
                    className="fs-btn compact"
                    disabled={isActive}
                    onClick={() =>
                      onUpdateRequest({
                        ...request,
                        url: request.url.trim() ? request.url : preset.url,
                        bodyKind: "json",
                        body: JSON.stringify(
                          preset.id === "anthropic"
                            ? {
                                model: preset.model,
                                max_tokens: 1024,
                                stream: true,
                                messages: [{ role: "user", content: "Hello!" }],
                              }
                            : {
                                model: preset.model,
                                stream: true,
                                messages: [{ role: "user", content: "Hello!" }],
                              },
                          null,
                          2
                        ),
                      })
                    }
                  >
                    <AiProviderBrandIcon provider={preset.id} size={14} />
                    <span>{preset.label}</span>
                  </button>
                ))}
              </div>
            )}
            {sseBodyErr && (
              <span style={{ fontSize: 11, color: "var(--fs-warning)" }}>
                {sseBodyErr}
              </span>
            )}
          </div>
          <SyntaxCodeEditor
            readOnly={isActive}
            minHeight={68}
            maxHeight={126}
            language="json"
            value={request.body}
            onChange={(body) => {
              setSseBodyErr(null);
              onUpdateRequest({
                ...request,
                body,
                bodyKind: request.bodyKind === "none" ? "json" : request.bodyKind,
              });
            }}
          />
        </div>
      )}

      {/* LLM Streaming Delta Concatenation Preview & TTFT Card */}
      {mode === "sse" &&
        (llmProvider !== null || llmContent.length > 0 || llmReasoning.length > 0) && (
          <div
            style={{
              display: "flex",
              flexDirection: "column",
              gap: 6,
              padding: 9,
              borderRadius: 6,
              border: "1px solid var(--fs-accent)",
              background: "var(--fs-listing)",
            }}
          >
            <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
              <AiProviderBrandIcon
                provider={llmProvider}
                endpoint={request.url}
                size={17}
              />
              <strong style={{ fontSize: 12 }}>
                {lang === "en"
                  ? `LLM Stream Aggregation (${llmProvider || "SSE"})`
                  : `LLM 流式拼接预览 (${llmProvider || "SSE"})`}
              </strong>
              {ttftMs !== null && (
                <span
                  className="fs-mono"
                  style={{
                    fontSize: 10.5,
                    padding: "1px 6px",
                    borderRadius: 4,
                    color: "var(--fs-good)",
                    border: "1px solid var(--fs-good)",
                  }}
                >
                  {lang === "en" ? `TTFT ${ttftMs} ms` : `首包 TTFT ${ttftMs} ms`}
                </span>
              )}
              {llmReasoning.length > 0 && (
                <button
                  type="button"
                  className="fs-btn compact"
                  onClick={() => setShowLlmReasoning((v) => !v)}
                >
                  {showLlmReasoning
                    ? lang === "en"
                      ? "Hide Reasoning"
                      : "收起思考链"
                    : lang === "en"
                    ? "Show Reasoning"
                    : "展开思考链"}
                </button>
              )}
              <div style={{ flex: 1 }} />
              <button
                type="button"
                className="fs-btn compact"
                disabled={!llmContent && !llmReasoning}
                onClick={async () => {
                  const full =
                    llmReasoning && showLlmReasoning
                      ? `<think>\n${llmReasoning}\n</think>\n\n${llmContent}`
                      : llmContent || llmReasoning;
                  await writeText(full);
                  onToast(t("common.copied"));
                }}
              >
                <Copy size={11} />{" "}
                <span>{lang === "en" ? "Copy Full Reply" : "复制完整回复"}</span>
              </button>
            </div>

            {llmReasoning.length > 0 && showLlmReasoning && (
              <div
                className="fs-mono"
                style={{
                  maxHeight: 84,
                  overflowY: "auto",
                  padding: "6px 8px",
                  borderRadius: 4,
                  background: "var(--fs-surface)",
                  borderLeft: "2px solid var(--fs-muted)",
                  color: "var(--fs-muted)",
                  fontSize: 11,
                  whiteSpace: "pre-wrap",
                  userSelect: "text",
                }}
              >
                {llmReasoning}
              </div>
            )}

            <div
              style={{
                maxHeight: 150,
                overflowY: "auto",
                padding: "7px 9px",
                borderRadius: 4,
                background: "var(--fs-surface)",
                color: "var(--fs-ink)",
                fontSize: 12,
                lineHeight: 1.55,
                whiteSpace: "pre-wrap",
                wordBreak: "break-word",
                userSelect: "text",
              }}
            >
              {llmContent ||
                (phase === "connected"
                  ? lang === "en"
                    ? "Waiting for delta content…"
                    : "正在接收流式增量内容…"
                  : "—")}
            </div>
          </div>
        )}

      {mode === "ws" && (
        <div
          style={{
            display: "flex",
            flexDirection: "column",
            gap: 6,
            padding: 8,
            borderRadius: 5,
            border: "1px solid var(--fs-track)",
            background: "var(--fs-listing)",
          }}
        >
          <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <div style={{ width: 256 }}>
              <WorkbenchSegmented
                value={composerFormat}
                onChange={(v) => {
                  setComposerFormat(v as WsComposerFormat);
                  setComposerErr(null);
                }}
                items={[
                  { value: "UTF-8", label: "UTF-8" },
                  { value: "JSON", label: "JSON" },
                  { value: "Hex", label: "Hex" },
                  { value: "Base64", label: "Base64" },
                ]}
              />
            </div>
            {composerFormat === "JSON" && (
              <button
                type="button"
                className="fs-btn compact"
                disabled={!composerDraft.trim()}
                onClick={() => {
                  const res = formatJsonLossless(composerDraft);
                  if (res.ok) {
                    setComposerDraft(res.formatted);
                    setComposerErr(null);
                  } else {
                    setComposerErr(`${t("JSON 格式错误")}：${res.error}`);
                  }
                }}
              >
                {t("格式化")}
              </button>
            )}
            {composerErr && (
              <span style={{ fontSize: 11, color: "var(--fs-warning)" }}>{composerErr}</span>
            )}
            <div style={{ flex: 1 }} />
            <button
              type="button"
              className="fs-btn fs-btn-primary compact"
              disabled={phase !== "connected" || !composerDraft}
              onClick={() => void sendWsMessage()}
            >
              <Send size={11} /> {t("发送")}
            </button>
          </div>
          <SyntaxCodeEditor
            minHeight={72}
            maxHeight={116}
            language={composerFormat === "JSON" ? "json" : "plain"}
            value={composerDraft}
            onChange={(v) => {
              setComposerDraft(v);
              setComposerErr(null);
            }}
          />
        </div>
      )}

      <div
        style={{
          flex: 1,
          minHeight: 120,
          display: "flex",
          flexDirection: "column",
          borderRadius: 6,
          border: "1px solid var(--fs-track)",
          background: "var(--fs-listing)",
          overflow: "hidden",
        }}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 8,
            padding: "6px 9px",
            borderBottom: "1px solid var(--fs-track)",
            background: "var(--fs-surface)",
          }}
        >
          <strong style={{ fontSize: 12 }}>
            {mode === "ws" ? t("消息记录") : t("事件记录")}
          </strong>
          <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {filteredEntries.length} / {entries.length} {t("条")}
          </span>
          <div style={{ flex: 1 }} />
          <input
            className="fs-input"
            style={{ width: 180, height: 23 }}
            placeholder={t("筛选…")}
            value={filterText}
            onChange={(e) => setFilterText(e.target.value)}
          />
          <button
            type="button"
            className="fs-btn compact"
            disabled={entries.length === 0 && !llmContent && !llmReasoning}
            onClick={() => {
              setEntries([]);
              resetLlmAndStats();
            }}
          >
            <Trash2 size={11} /> {t("清空")}
          </button>
        </div>

        <div style={{ flex: 1, overflowY: "auto" }}>
          {filteredEntries.length === 0 ? (
            <div
              style={{
                padding: 16,
                textAlign: "center",
                fontSize: 12,
                color: "var(--fs-muted)",
              }}
            >
              {phase === "connected"
                ? t("等待消息或事件…")
                : t("连接后，消息或事件将显示在这里。")}
            </div>
          ) : (
            filteredEntries.map((item) => {
              const formattedJson =
                item.direction !== "sys" &&
                (item.text.trimStart().startsWith("{") ||
                  item.text.trimStart().startsWith("["))
                  ? formatJsonLossless(item.text)
                  : null;
              const isJson = Boolean(formattedJson && formattedJson.ok);
              const exp = expandedIds[item.id] ?? (mode === "sse" && isJson);
              const dirBadge =
                item.direction === "out"
                  ? `↑ ${t("发送")}`
                  : item.direction === "in"
                  ? mode === "sse"
                    ? `↓ ${item.eventName || "message"}`
                    : `↓ ${t("接收")}`
                  : t("系统");
              const dirColor =
                item.direction === "out"
                  ? "var(--fs-accent)"
                  : item.direction === "in"
                  ? "var(--fs-good)"
                  : "var(--fs-muted)";

              return (
                <div
                  key={item.id}
                  style={{
                    padding: "7px 9px",
                    borderBottom: "1px solid var(--fs-track)",
                    display: "flex",
                    flexDirection: "column",
                    gap: 5,
                  }}
                >
                  <div style={{ display: "flex", alignItems: "center", gap: 8, fontSize: 11 }}>
                    {item.direction !== "sys" && (
                      <button
                        type="button"
                        className="fs-btn-icon sm"
                        style={{ width: 16, height: 16 }}
                        onClick={() =>
                          setExpandedIds((prev) => ({ ...prev, [item.id]: !exp }))
                        }
                      >
                        {exp ? <ChevronDown size={11} /> : <ChevronRight size={11} />}
                      </button>
                    )}
                    <span className="fs-mono" style={{ color: "var(--fs-muted)" }}>
                      {new Date(item.timestampMs).toLocaleTimeString()}
                    </span>
                    <span style={{ color: dirColor, fontWeight: 600 }}>{dirBadge}</span>
                    {item.eventId && (
                      <span className="fs-mono" style={{ color: "var(--fs-muted)" }}>
                        id={item.eventId}
                      </span>
                    )}
                    {item.byteSize > 0 && (
                      <span className="fs-mono" style={{ color: "var(--fs-muted)" }}>
                        {item.byteSize} B
                      </span>
                    )}
                    {isJson && (
                      <span
                        className="fs-mono"
                        style={{
                          fontSize: 10,
                          color: "var(--fs-accent)",
                          padding: "1px 4px",
                          borderRadius: 3,
                          background: "var(--fs-selected)",
                        }}
                      >
                        JSON
                      </span>
                    )}
                    <div style={{ flex: 1 }} />
                    {item.text && (
                      <button
                        type="button"
                        className="fs-btn-icon sm"
                        style={{ width: 18, height: 18 }}
                        title={t("common.copy")}
                        onClick={async () => {
                          await writeText(
                            isJson && formattedJson?.ok
                              ? formattedJson.formatted
                              : item.text
                          );
                          onToast(t("common.copied"));
                        }}
                      >
                        <Copy size={10} />
                      </button>
                    )}
                  </div>

                  {exp && isJson && formattedJson?.ok ? (
                    <SyntaxCodeEditor
                      readOnly
                      enableFolding
                      language="json"
                      minHeight={56}
                      maxHeight={210}
                      value={formattedJson.formatted}
                    />
                  ) : (
                    <div
                      className="fs-mono"
                      style={{
                        fontSize: 11.5,
                        whiteSpace: exp ? "pre-wrap" : "nowrap",
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        wordBreak: "break-word",
                        userSelect: "text",
                      }}
                    >
                      {item.text || t("（空文本）")}
                    </div>
                  )}
                </div>
              );
            })
          )}
        </div>
      </div>
    </div>
  );
};
