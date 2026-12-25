import React, { useEffect, useMemo, useRef, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  ChevronDown,
  ChevronRight,
  Copy,
  Play,
  Send,
  Square,
  Trash2,
} from "lucide-react";
import { Backend, isTauriRuntime } from "../../api";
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
import {
  buildFinalApiUrl,
  resolveEnvironmentVariables,
  resolveInheritedAuth,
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
  const { t } = useI18n();
  const [phase, setPhase] = useState<
    "idle" | "connecting" | "connected" | "closed" | "error"
  >("idle");
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const [subprotocol, setSubprotocol] = useState("");
  const [composerFormat, setComposerFormat] = useState<"UTF-8" | "JSON">("JSON");
  const [composerDraft, setComposerDraft] = useState('{\n  "type": "ping"\n}');
  const [composerErr, setComposerErr] = useState<string | null>(null);
  const [filterText, setFilterText] = useState("");
  const [entries, setEntries] = useState<StreamLogEntry[]>([]);
  const [expandedIds, setExpandedIds] = useState<Record<string, boolean>>({});

  const wsRef = useRef<WebSocket | null>(null);
  const sseStreamIdRef = useRef<string | null>(null);
  const nativeWsStreamRef = useRef<boolean>(false);
  const isActive = phase === "connecting" || phase === "connected";

  const pushEntry = (entry: Omit<StreamLogEntry, "id">) => {
    setEntries((prev) => [
      { ...entry, id: `st-${Date.now()}-${Math.random().toString(36).slice(2, 7)}` },
      ...prev.slice(0, 199),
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
      if (ev.kind === "connected") {
        setPhase("connected");
        pushEntry({
          direction: "sys",
          timestampMs: ev.timestampMs || Date.now(),
          byteSize: 0,
          text: nativeWsStreamRef.current
            ? t("已连接")
            : t("SSE 流已建立连接"),
        });
      } else if (ev.kind === "event" || ev.kind === "message") {
        pushEntry({
          direction: "in",
          timestampMs: ev.timestampMs || Date.now(),
          byteSize: new TextEncoder().encode(ev.data).length,
          eventName: ev.eventName || "message",
          eventId: ev.eventId || null,
          text: ev.data,
        });
      } else if (ev.kind === "closed") {
        sseStreamIdRef.current = null;
        setPhase("closed");
        pushEntry({
          direction: "sys",
          timestampMs: ev.timestampMs || Date.now(),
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

    const sid = `sse-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`;
    sseStreamIdRef.current = sid;
    nativeWsStreamRef.current = false;
    setPhase("connecting");
    try {
      await Backend.apiSseConnect(sid, resolvedUrl, hdrs, {
        insecureSkipVerify: Boolean(request.insecureSkipVerify),
        sshTunnelProfileId: request.sshTunnelProfileId || null,
        caPem: request.caPem || null,
      });
    } catch (err) {
      sseStreamIdRef.current = null;
      setPhase("error");
      setErrorMsg(String(err));
    }
  };

  const sendWsMessage = () => {
    if (mode !== "ws" || phase !== "connected" || !composerDraft) return;
    if (composerFormat === "JSON") {
      const chk = formatJsonLossless(composerDraft);
      if (!chk.ok) {
        setComposerErr(`${t("JSON 格式错误")}：${chk.error}`);
        return;
      }
    }
    setComposerErr(null);
    if (nativeWsStreamRef.current && sseStreamIdRef.current) {
      void Backend.apiWsSend(sseStreamIdRef.current, composerDraft, "utf8").catch(
        (err) => setErrorMsg(String(err))
      );
    } else if (wsRef.current) {
      wsRef.current.send(composerDraft);
    } else {
      return;
    }
    pushEntry({
      direction: "out",
      timestampMs: Date.now(),
      byteSize: new TextEncoder().encode(composerDraft).length,
      text: composerDraft,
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
          width={118}
          disabled={isActive}
          value={mode}
          onChange={(v) => onChangeMode(v as "ws" | "sse")}
          choices={[
            { value: "ws", label: "WebSocket" },
            { value: "sse", label: "SSE" },
          ]}
        />
        <input
          className="fs-input fs-mono"
          style={{ flex: 1 }}
          disabled={isActive}
          placeholder={
            mode === "ws"
              ? "wss://api.example.com/v1/stream"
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
        <div style={{ flex: 1 }} />
        <span style={{ color: "var(--fs-muted)" }}>{t("记录仅保留在内存，不自动重连")}</span>
      </div>

      {errorMsg && <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>{errorMsg}</div>}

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
            <div style={{ width: 136 }}>
              <WorkbenchSegmented
                value={composerFormat}
                onChange={(v) => {
                  setComposerFormat(v);
                  setComposerErr(null);
                }}
                items={[
                  { value: "UTF-8", label: "UTF-8" },
                  { value: "JSON", label: "JSON" },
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
              onClick={sendWsMessage}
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
            disabled={entries.length === 0}
            onClick={() => setEntries([])}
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
