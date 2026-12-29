import React, { useEffect, useMemo, useRef, useState } from "react";
import { Play, Square, Zap } from "lucide-react";
import {
  Backend,
  base64ToUint8Array,
  callBackend,
  isTauriRuntime,
} from "../../api";
import { useI18n } from "../../i18n";
import type {
  ApiCollectionModel,
  ApiEnvironmentModel,
  ApiRequestModel,
} from "../../types";
import { WorkbenchDropdown } from "../WorkbenchChrome";
import {
  dispatchOpenNetDiag,
  parseDiagTargetFromUrl,
  resolveSyncEnvVars,
  substituteApiVars,
} from "./apiModels";
import {
  buildStreamMetricsText,
  encodeWsComposerPayload,
  type ExtractedLlmDelta,
  extractLlmStreamDelta,
  openBrowserWebSocketStream,
  resolveStreamingTargetAndHeaders,
  type SseHttpMethod,
  type StreamLogEntry,
  type WsComposerFormat,
} from "./apiStreamingLlmHelpers";
import {
  ApiLlmStreamAggregationCard,
  ApiSseRequestBodyPanel,
  ApiStreamLogListPanel,
  ApiWsComposerPanel,
} from "./ApiStreamingSubPanes";

export { type ExtractedLlmDelta, extractLlmStreamDelta };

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
  const [composerFormat, setComposerFormat] =
    useState<WsComposerFormat>("JSON");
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
  const [llmProvider, setLlmProvider] = useState<
    ExtractedLlmDelta["provider"] | null
  >(null);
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

  const recordIncomingChunkTiming = () => {
    if (
      !firstPacketRecordedRef.current &&
      connectStartedAtRef.current !== null
    ) {
      firstPacketRecordedRef.current = true;
      const nowWall = Date.now();
      setTtftMs(Math.max(1, nowWall - connectStartedAtRef.current));
      setFirstChunkAtMs(nowWall);
    }
    setLastChunkAtMs(Date.now());
    setStreamChunkCount((c) => c + 1);
  };

  const pushEntry = (entry: Omit<StreamLogEntry, "id">) => {
    setEntries((prev) => [
      {
        ...entry,
        id: `st-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`,
      },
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
      if (
        disposed ||
        !sseStreamIdRef.current ||
        ev.streamId !== sseStreamIdRef.current
      )
        return;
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
        recordIncomingChunkTiming();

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
            if (delta.content) setLlmContent((prev) => prev + delta.content);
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
      if (disposed) u();
      else unlisten = u;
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
    const {
      vars,
      resolvedUrl,
      headers: hdrs,
    } = await resolveStreamingTargetAndHeaders({
      request,
      activeEnv,
      sessionVars,
      collections,
    });
    if (!resolvedUrl) return;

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
        wsRef.current = openBrowserWebSocketStream({
          resolvedUrl,
          protos,
          t,
          onOpen: (protocol) => {
            setPhase("connected");
            pushEntry({
              direction: "sys",
              timestampMs: Date.now(),
              byteSize: 0,
              text: `${t("已连接")} ${resolvedUrl}${
                protocol ? ` (${protocol})` : ""
              }`,
            });
          },
          onPacketArrived: recordIncomingChunkTiming,
          onPushEntry: pushEntry,
          onError: (msg) => {
            setPhase("error");
            setErrorMsg(msg);
          },
          onClosed: (code, reason) => {
            wsRef.current = null;
            setPhase((cur) => (cur === "error" ? "error" : "closed"));
            pushEntry({
              direction: "sys",
              timestampMs: Date.now(),
              byteSize: 0,
              text: `${t("流已结束")} (Code ${code}${
                reason ? `: ${reason}` : ""
              })`,
            });
          },
        });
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
    const encoded = encodeWsComposerPayload({
      composerFormat,
      composerDraft,
      lang,
      t,
    });
    if (!encoded.ok) {
      setComposerErr(encoded.error);
      return;
    }
    const { wireEncoding, binaryBytes } = encoded;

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
      if (binaryBytes) wsRef.current.send(binaryBytes);
      else wsRef.current.send(composerDraft);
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

  const streamMetricsText = useMemo(
    () =>
      buildStreamMetricsText({
        ttftMs,
        streamChunkCount,
        firstChunkAtMs,
        lastChunkAtMs,
        llmContentLen: llmContent.length,
        llmReasoningLen: llmReasoning.length,
        llmExactTokens,
      }),
    [
      ttftMs,
      streamChunkCount,
      firstChunkAtMs,
      lastChunkAtMs,
      llmContent.length,
      llmReasoning.length,
      llmExactTokens,
    ]
  );

  const handleTriggerNetDiag = () => {
    const syncVars = resolveSyncEnvVars(activeEnv, sessionVars);
    const lowerUrl = request.url.trim().toLowerCase();
    const isPlain =
      lowerUrl.startsWith("http://") || lowerUrl.startsWith("ws://");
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
            if (e.key === "Enter" && !isActive && request.url.trim())
              void connectStream();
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

      <div
        style={{ display: "flex", alignItems: "center", gap: 7, fontSize: 11 }}
      >
        <span
          style={{
            width: 7,
            height: 7,
            borderRadius: "50%",
            background: statusInfo.color,
            display: "inline-block",
          }}
        />
        <span style={{ color: statusInfo.color, fontWeight: 600 }}>
          {statusInfo.label}
        </span>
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
        <span style={{ color: "var(--fs-muted)" }}>
          {t("记录仅保留在内存，不自动重连")}
        </span>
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

      {mode === "sse" && sseMethod !== "GET" && (
        <ApiSseRequestBodyPanel
          sseMethod={sseMethod}
          isActive={isActive}
          request={request}
          sseBodyErr={sseBodyErr}
          onSetSseBodyErr={setSseBodyErr}
          onUpdateRequest={onUpdateRequest}
        />
      )}

      {mode === "sse" &&
        (llmProvider !== null ||
          llmContent.length > 0 ||
          llmReasoning.length > 0) && (
          <ApiLlmStreamAggregationCard
            llmProvider={llmProvider}
            endpointUrl={request.url}
            ttftMs={ttftMs}
            llmContent={llmContent}
            llmReasoning={llmReasoning}
            showLlmReasoning={showLlmReasoning}
            onToggleReasoning={() => setShowLlmReasoning((v) => !v)}
            phase={phase}
            onToast={onToast}
          />
        )}

      {mode === "ws" && (
        <ApiWsComposerPanel
          composerFormat={composerFormat}
          onChangeFormat={setComposerFormat}
          composerDraft={composerDraft}
          onChangeDraft={setComposerDraft}
          composerErr={composerErr}
          onSetComposerErr={setComposerErr}
          canSend={phase === "connected" && Boolean(composerDraft)}
          onSend={() => void sendWsMessage()}
        />
      )}

      <ApiStreamLogListPanel
        mode={mode}
        phase={phase}
        entriesCount={entries.length}
        filteredEntries={filteredEntries}
        filterText={filterText}
        onChangeFilterText={setFilterText}
        expandedIds={expandedIds}
        onToggleExpand={(id, nextVal) =>
          setExpandedIds((prev) => ({ ...prev, [id]: nextVal }))
        }
        canClear={entries.length > 0 || Boolean(llmContent || llmReasoning)}
        onClear={() => {
          setEntries([]);
          resetLlmAndStats();
        }}
        onToast={onToast}
      />
    </div>
  );
};
