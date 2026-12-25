import React, { useCallback, useEffect, useRef, useState } from "react";
import { Radio, RefreshCw, Send, Square, Trash2 } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  RedisPubsubEventPayload,
  RedisSlowlogItem,
} from "../../types";
import { WorkbenchDropdown } from "../WorkbenchChrome";

export const RedisPubSubView: React.FC<{
  sessionId: number;
  profileId: string;
  onStatusMessage: (msg: string) => void;
}> = ({ sessionId, profileId, onStatusMessage }) => {
  const { t } = useI18n();
  const [pattern, setPattern] = useState("*");
  const [subscribed, setSubscribed] = useState(false);
  const [busy, setBusy] = useState(false);
  const [messages, setMessages] = useState<RedisPubsubEventPayload[]>([]);
  const [pubChannel, setPubChannel] = useState("events:test");
  const [pubPayload, setPubPayload] = useState('{"hello":"fastshell"}');
  const subIdRef = useRef<string>(`ps-${profileId}-${Date.now()}`);

  useEffect(() => {
    let unlisten: (() => void) | null = null;
    void Backend.onRedisPubsubMessage((ev) => {
      if (ev.subId !== subIdRef.current) return;
      setMessages((prev) => [...prev.slice(-499), ev]);
    }).then((fn) => {
      unlisten = fn;
    });
    return () => {
      if (unlisten) unlisten();
      void Backend.redisPubsubStop(subIdRef.current).catch(() => {});
    };
  }, [profileId]);

  const toggleSubscribe = async () => {
    if (busy) return;
    setBusy(true);
    try {
      if (subscribed) {
        await Backend.redisPubsubStop(subIdRef.current);
        setSubscribed(false);
      } else {
        const nextSubId = `ps-${profileId}-${Date.now()}`;
        subIdRef.current = nextSubId;
        await Backend.redisPubsubStart({
          subId: nextSubId,
          profileId,
          pattern: pattern.trim() || "*",
        });
        setSubscribed(true);
      }
    } catch (err) {
      onStatusMessage(String(err));
    } finally {
      setBusy(false);
    }
  };

  const handlePublish = async () => {
    if (!pubChannel.trim()) return;
    try {
      const receivers = await Backend.redisPublish(
        sessionId,
        pubChannel.trim(),
        pubPayload
      );
      onStatusMessage(`PUBLISH ${pubChannel.trim()} → ${receivers}`);
    } catch (err) {
      onStatusMessage(String(err));
    }
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 10 }}>
      <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
        <Radio
          size={14}
          color={subscribed ? "var(--fs-good)" : "var(--fs-muted)"}
        />
        <input
          className="fs-input fs-mono"
          style={{ flex: 1 }}
          disabled={subscribed}
          placeholder={t("redis.pubsubPattern")}
          value={pattern}
          onChange={(e) => setPattern(e.target.value)}
        />
        <button
          type="button"
          className={`fs-btn compact ${
            subscribed ? "fs-btn-danger" : "fs-btn-primary"
          }`}
          disabled={busy}
          onClick={() => void toggleSubscribe()}
        >
          {subscribed ? <Square size={10} /> : <Radio size={11} />}
          <span>
            {subscribed ? t("redis.unsubscribe") : t("redis.subscribe")}
          </span>
        </button>
        {messages.length > 0 && (
          <button
            type="button"
            className="fs-btn compact"
            onClick={() => setMessages([])}
          >
            <Trash2 size={11} />
          </button>
        )}
      </div>

      <div
        style={{
          minHeight: 230,
          maxHeight: 360,
          overflowY: "auto",
          borderRadius: 6,
          background: "var(--fs-listing)",
          border: "1px solid var(--fs-track)",
          padding: 6,
          display: "flex",
          flexDirection: "column",
          gap: 5,
        }}
      >
        {messages.length === 0 ? (
          <div style={{ padding: 14, color: "var(--fs-muted)", fontSize: 11.5 }}>
            {subscribed ? `${t("redis.subscribe")}: ${pattern}` : "—"}
          </div>
        ) : (
          messages.map((m, idx) => (
            <div
              key={`${m.timestampMs}-${idx}`}
              style={{
                padding: "6px 8px",
                borderRadius: 4,
                background: "var(--fs-surface)",
                border: "1px solid var(--fs-track)",
                display: "flex",
                flexDirection: "column",
                gap: 3,
              }}
            >
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 8,
                  fontSize: 10.5,
                }}
              >
                <span className="fs-badge fs-badge-selected fs-mono">
                  {m.channel}
                </span>
                <span className="fs-mono" style={{ color: "var(--fs-muted)" }}>
                  {new Date(m.timestampMs || Date.now()).toLocaleTimeString()}
                </span>
              </div>
              <pre
                className="fs-mono"
                style={{
                  margin: 0,
                  fontSize: 11.5,
                  whiteSpace: "pre-wrap",
                  wordBreak: "break-word",
                  userSelect: "text",
                }}
              >
                {m.payload}
              </pre>
            </div>
          ))
        )}
      </div>

      <div
        style={{
          padding: 10,
          borderRadius: 6,
          background: "var(--fs-listing)",
          border: "1px solid var(--fs-track)",
          display: "flex",
          alignItems: "center",
          gap: 8,
          flexWrap: "wrap",
        }}
      >
        <input
          className="fs-input fs-mono"
          style={{ width: 180 }}
          placeholder={t("redis.publishChannel")}
          value={pubChannel}
          onChange={(e) => setPubChannel(e.target.value)}
        />
        <input
          className="fs-input fs-mono"
          style={{ flex: 1, minWidth: 220 }}
          placeholder={t("redis.publishPayload")}
          value={pubPayload}
          onChange={(e) => setPubPayload(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === "Enter") void handlePublish();
          }}
        />
        <button
          type="button"
          className="fs-btn fs-btn-primary compact"
          disabled={!pubChannel.trim()}
          onClick={() => void handlePublish()}
        >
          <Send size={11} />
          <span>{t("redis.publishBtn")}</span>
        </button>
      </div>
    </div>
  );
};

export const RedisSlowlogView: React.FC<{
  sessionId: number;
  onStatusMessage: (msg: string) => void;
}> = ({ sessionId, onStatusMessage }) => {
  const { t } = useI18n();
  const [count, setCount] = useState("64");
  const [items, setItems] = useState<RedisSlowlogItem[]>([]);
  const [loading, setLoading] = useState(false);

  const loadSlowlog = useCallback(async () => {
    setLoading(true);
    try {
      const res = await Backend.redisSlowlog(sessionId, Number(count) || 64);
      setItems(Array.isArray(res) ? res : []);
    } catch (err) {
      onStatusMessage(String(err));
    } finally {
      setLoading(false);
    }
  }, [sessionId, count, onStatusMessage]);

  useEffect(() => {
    void loadSlowlog();
  }, [loadSlowlog]);

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
      <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
        <strong style={{ fontSize: 13 }}>{t("redis.tabSlowlog")}</strong>
        <div style={{ flex: 1 }} />
        <WorkbenchDropdown
          compact
          width={96}
          value={count}
          onChange={setCount}
          choices={[
            { value: "32", label: "Top 32" },
            { value: "64", label: "Top 64" },
            { value: "128", label: "Top 128" },
          ]}
        />
        <button
          type="button"
          className="fs-btn compact"
          disabled={loading}
          onClick={() => void loadSlowlog()}
        >
          <RefreshCw size={11} />
          <span>{t("db.refresh")}</span>
        </button>
      </div>

      {loading && <div className="fs-activity-line" />}

      <div
        style={{
          borderRadius: 6,
          border: "1px solid var(--fs-track)",
          background: "var(--fs-surface)",
          overflow: "hidden",
        }}
      >
        <table className="fs-grid-table">
          <thead>
            <tr>
              <th style={{ width: 64 }}>ID</th>
              <th style={{ width: 155 }}>Time</th>
              <th style={{ width: 105 }}>{t("redis.slowlogDuration")}</th>
              <th style={{ width: 140 }}>Client</th>
              <th>Command</th>
            </tr>
          </thead>
          <tbody>
            {items.length === 0 ? (
              <tr>
                <td
                  colSpan={5}
                  style={{
                    padding: 16,
                    textAlign: "center",
                    color: "var(--fs-muted)",
                  }}
                >
                  {t("redis.slowlogEmpty")}
                </td>
              </tr>
            ) : (
              items.map((sl) => (
                <tr key={sl.id}>
                  <td className="fs-mono">#{sl.id}</td>
                  <td className="fs-mono">
                    {sl.timestampSec
                      ? new Date(sl.timestampSec * 1000).toLocaleString()
                      : "—"}
                  </td>
                  <td
                    className="fs-mono"
                    style={{
                      color:
                        sl.durationMicros >= 10000
                          ? "var(--fs-warning)"
                          : "var(--fs-accent)",
                      fontWeight: 600,
                    }}
                  >
                    {sl.durationMicros >= 1000
                      ? `${(sl.durationMicros / 1000).toFixed(2)} ms`
                      : `${sl.durationMicros} µs`}
                  </td>
                  <td className="fs-mono" style={{ color: "var(--fs-muted)" }}>
                    {sl.clientAddr || sl.clientName || "—"}
                  </td>
                  <td
                    className="fs-mono"
                    style={{ wordBreak: "break-all", userSelect: "text" }}
                  >
                    {(sl.args || []).join(" ")}
                  </td>
                </tr>
              ))
            )}
          </tbody>
        </table>
      </div>
    </div>
  );
};
