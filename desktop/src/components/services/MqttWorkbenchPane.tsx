import React, { useEffect, useMemo, useState } from "react";
import { ChevronDown, ChevronRight, Radio } from "lucide-react";
import { callBackend, onBackendEvent } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionProfile } from "../../types";
import { WorkbenchCheckbox, WorkbenchDropdown } from "../WorkbenchChrome";
import { ServicePageHeader } from "./ServicePageHeader";

export interface MqttWorkbenchPaneProps {
  profile: ConnectionProfile;
  onStatusMessage: (msg: string) => void;
}

export const MqttWorkbenchPane: React.FC<MqttWorkbenchPaneProps> = ({
  profile,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [sessionId, setSessionId] = useState<number | null>(null);
  const [connecting, setConnecting] = useState(false);

  const [subTopic, setSubTopic] = useState("");
  const [subQos, setSubQos] = useState("0");
  const [subscriptions, setSubscriptions] = useState<
    { filter: string; qos: number }[]
  >([]);

  const [pubTopic, setPubTopic] = useState("");
  const [pubQos, setPubQos] = useState("0");
  const [pubEncoding, setPubEncoding] = useState<"UTF-8" | "Hex" | "Base64">(
    "UTF-8"
  );
  const [pubRetain, setPubRetain] = useState(false);
  const [pubPayload, setPubPayload] = useState("");

  const [historyEncoding, setHistoryEncoding] = useState<
    "auto" | "Hex" | "Base64"
  >("auto");
  const [historyDirection, setHistoryDirection] = useState<
    "all" | "in" | "out"
  >("all");
  const [historyTopicFilter, setHistoryTopicFilter] = useState("");
  const [historyPayloadFilter, setHistoryPayloadFilter] = useState("");
  const [expandedMsgIds, setExpandedMsgIds] = useState<Record<string, boolean>>(
    {}
  );

  const [messages, setMessages] = useState<
    {
      id: string;
      incoming: boolean;
      topic: string;
      payload: string;
      qos: number;
      retain: boolean;
      timestampMs: number;
    }[]
  >([]);

  useEffect(() => {
    let unlisten: (() => void) | null = null;
    void onBackendEvent<{
      sessionId: number;
      topic: string;
      payload: string;
      qos: number;
      retain: boolean;
      timestampMs: number;
    }>("mqtt://message", (ev) => {
      if (sessionId != null && ev.sessionId === sessionId) {
        setMessages((prev) => [
          {
            id: `m-${Date.now()}-${Math.random()}`,
            incoming: true,
            topic: ev.topic,
            payload: ev.payload,
            qos: ev.qos,
            retain: ev.retain,
            timestampMs: ev.timestampMs || Date.now(),
          },
          ...prev.slice(0, 299),
        ]);
      }
    }).then((u) => {
      unlisten = u;
    });
    return () => {
      if (unlisten) unlisten();
    };
  }, [sessionId]);

  const connectBroker = async () => {
    setConnecting(true);
    try {
      const sid = await callBackend<number>("mqtt_connect", {
        profileId: profile.id,
      });
      setSessionId(sid);
    } catch (e) {
      onStatusMessage(String(e));
    } finally {
      setConnecting(false);
    }
  };

  const disconnectBroker = async () => {
    if (sessionId != null) {
      await callBackend("mqtt_disconnect", { sessionId }).catch(() => {});
    }
    setSessionId(null);
    setSubscriptions([]);
  };

  const renderEncodedPayload = (raw: string) => {
    if (!raw) return t("空负载");
    if (historyEncoding === "Base64") {
      return btoa(unescape(encodeURIComponent(raw)));
    }
    if (historyEncoding === "Hex") {
      return Array.from(new TextEncoder().encode(raw))
        .map((b) => b.toString(16).padStart(2, "0").toUpperCase())
        .join(" ");
    }
    return raw;
  };

  const filteredMessages = useMemo(
    () =>
      messages.filter((m) => {
        if (historyDirection === "in" && !m.incoming) return false;
        if (historyDirection === "out" && m.incoming) return false;
        if (
          historyTopicFilter.trim() &&
          !m.topic.includes(historyTopicFilter.trim())
        )
          return false;
        if (
          historyPayloadFilter.trim() &&
          !renderEncodedPayload(m.payload)
            .toLowerCase()
            .includes(historyPayloadFilter.trim().toLowerCase())
        )
          return false;
        return true;
      }),
    [
      messages,
      historyDirection,
      historyTopicFilter,
      historyPayloadFilter,
      historyEncoding,
    ]
  );

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        flex: 1,
        minHeight: 0,
        background: "var(--fs-surface)",
      }}
    >
      <ServicePageHeader
        profile={profile}
        icon={<Radio size={15} />}
        connected={sessionId !== null}
        connecting={connecting}
        onConnect={() => void connectBroker()}
        onDisconnect={() => void disconnectBroker()}
      />

      <div
        style={{
          flex: 1,
          overflowY: "auto",
          padding: 12,
          display: "flex",
          flexDirection: "column",
          gap: 14,
        }}
      >
        {sessionId === null && (
          <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {t("保存的订阅仅在手动连接 Broker 成功后恢复。")}
          </div>
        )}

        <div
          style={{
            display: "grid",
            gridTemplateColumns: "1fr 1fr",
            gap: 16,
            alignItems: "start",
          }}
        >
          {/* Publish Panel (`MQTTWorkbench.swift:72-109`) */}
          <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
            <strong style={{ fontSize: 12 }}>{t("发布消息")}</strong>
            <input
              className="fs-input fs-mono"
              placeholder={t("主题，例如 sensors/room1")}
              value={pubTopic}
              onChange={(e) => setPubTopic(e.target.value)}
            />
            <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
              <WorkbenchDropdown
                ariaLabel={t("发布 QoS")}
                width={88}
                value={pubQos}
                onChange={setPubQos}
                choices={[
                  { value: "0", label: "QoS 0" },
                  { value: "1", label: "QoS 1" },
                  { value: "2", label: "QoS 2" },
                ]}
              />
              <WorkbenchDropdown
                ariaLabel={t("发布负载编码")}
                width={92}
                value={pubEncoding}
                onChange={(v) => setPubEncoding(v as "UTF-8" | "Hex" | "Base64")}
                choices={[
                  { value: "UTF-8", label: "UTF-8" },
                  { value: "Hex", label: "Hex" },
                  { value: "Base64", label: "Base64" },
                ]}
              />
              <WorkbenchCheckbox
                checked={pubRetain}
                onChange={setPubRetain}
                label={t("保留消息")}
              />
            </div>
            <textarea
              className="fs-textarea fs-mono"
              style={{ height: 86 }}
              placeholder={t("负载（可留空）")}
              value={pubPayload}
              onChange={(e) => setPubPayload(e.target.value)}
            />
            <div>
              <button
                className="fs-btn fs-btn-primary"
                disabled={!sessionId || !pubTopic.trim()}
                onClick={async () => {
                  if (!sessionId) return;
                  const qosNum = Number(pubQos) || 0;
                  await callBackend("mqtt_publish", {
                    sessionId,
                    topic: pubTopic.trim(),
                    payload: pubPayload,
                    qos: qosNum,
                    retain: pubRetain,
                  });
                  setMessages((prev) => [
                    {
                      id: `m-${Date.now()}-${Math.random()}`,
                      incoming: false,
                      topic: pubTopic.trim(),
                      payload: pubPayload,
                      qos: qosNum,
                      retain: pubRetain,
                      timestampMs: Date.now(),
                    },
                    ...prev.slice(0, 299),
                  ]);
                }}
              >
                {t("发布")}
              </button>
            </div>
          </div>

          {/* Subscribe Panel (`MQTTWorkbench.swift:126-166`) */}
          <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
            <strong style={{ fontSize: 12 }}>{t("订阅主题")}</strong>
            <input
              className="fs-input fs-mono"
              placeholder={t("筛选器，例如 sensors/+ 或 sensors/#")}
              value={subTopic}
              onChange={(e) => setSubTopic(e.target.value)}
            />
            <div style={{ display: "flex", gap: 8 }}>
              <WorkbenchDropdown
                ariaLabel={t("订阅 QoS")}
                width={88}
                value={subQos}
                onChange={setSubQos}
                choices={[
                  { value: "0", label: "QoS 0" },
                  { value: "1", label: "QoS 1" },
                  { value: "2", label: "QoS 2" },
                ]}
              />
              <button
                className="fs-btn fs-btn-primary"
                disabled={!sessionId || !subTopic.trim()}
                onClick={async () => {
                  if (!sessionId) return;
                  const qosNum = Number(subQos) || 0;
                  await callBackend("mqtt_subscribe", {
                    sessionId,
                    topic: subTopic.trim(),
                    qos: qosNum,
                  });
                  if (
                    !subscriptions.some((s) => s.filter === subTopic.trim())
                  ) {
                    setSubscriptions([
                      ...subscriptions,
                      { filter: subTopic.trim(), qos: qosNum },
                    ]);
                  }
                }}
              >
                {t("订阅并保存")}
              </button>
            </div>

            {subscriptions.length === 0 ? (
              <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {t("当前没有订阅。")}
              </div>
            ) : (
              <div
                style={{
                  borderRadius: 5,
                  background: "var(--fs-listing)",
                  overflow: "hidden",
                }}
              >
                {subscriptions.map((s) => (
                  <div
                    key={s.filter}
                    style={{
                      display: "flex",
                      alignItems: "center",
                      justifyContent: "space-between",
                      padding: "6px 8px",
                      borderBottom: "1px solid var(--fs-track)",
                    }}
                  >
                    <div>
                      <div className="fs-mono" style={{ fontSize: 11 }}>
                        {s.filter}
                      </div>
                      <div style={{ fontSize: 10, color: "var(--fs-muted)" }}>
                        {t("已保存")} QoS {s.qos} / {t("已生效")} QoS {s.qos}
                      </div>
                    </div>
                    <button
                      className="fs-btn compact"
                      onClick={async () => {
                        if (sessionId) {
                          await callBackend("mqtt_unsubscribe", {
                            sessionId,
                            topic: s.filter,
                          }).catch(() => {});
                        }
                        setSubscriptions((prev) =>
                          prev.filter((x) => x.filter !== s.filter)
                        );
                      }}
                    >
                      {t("取消订阅")}
                    </button>
                  </div>
                ))}
              </div>
            )}
          </div>
        </div>

        <div className="fs-rule" />

        {/* Message History Panel (`MQTTWorkbench.swift:174-280`) */}
        <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
          <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <strong style={{ fontSize: 12 }}>{t("消息记录")}</strong>
            <div style={{ flex: 1 }} />
            {messages.length > 0 && (
              <>
                <WorkbenchDropdown
                  ariaLabel={t("预览负载编码")}
                  compact
                  width={90}
                  value={historyEncoding}
                  onChange={(v) =>
                    setHistoryEncoding(v as "auto" | "Hex" | "Base64")
                  }
                  choices={[
                    { value: "auto", label: t("自动") },
                    { value: "Hex", label: "Hex" },
                    { value: "Base64", label: "Base64" },
                  ]}
                />
                <button
                  className="fs-btn compact"
                  onClick={() => setMessages([])}
                >
                  {t("清空记录")}
                </button>
              </>
            )}
          </div>

          {messages.length === 0 ? (
            <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {sessionId !== null
                ? t("发布或订阅主题后，在这里查看消息。")
                : t("连接 Broker 后，在这里查看收发消息。")}
            </div>
          ) : (
            <>
              <div style={{ display: "flex", gap: 8 }}>
                <WorkbenchDropdown
                  ariaLabel={t("消息方向")}
                  width={102}
                  value={historyDirection}
                  onChange={(v) =>
                    setHistoryDirection(v as "all" | "in" | "out")
                  }
                  choices={[
                    { value: "all", label: t("全部方向") },
                    { value: "in", label: t("接收") },
                    { value: "out", label: t("发出") },
                  ]}
                />
                <input
                  className="fs-input fs-mono"
                  style={{ flex: 1 }}
                  placeholder={t("按主题筛选")}
                  value={historyTopicFilter}
                  onChange={(e) => setHistoryTopicFilter(e.target.value)}
                />
                <input
                  className="fs-input"
                  style={{ flex: 1 }}
                  placeholder={t("按负载预览筛选")}
                  value={historyPayloadFilter}
                  onChange={(e) => setHistoryPayloadFilter(e.target.value)}
                />
              </div>

              {filteredMessages.length === 0 ? (
                <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                  {t("没有消息符合当前筛选条件。")}
                </div>
              ) : (
                <div
                  style={{
                    maxHeight: 300,
                    overflowY: "auto",
                    borderRadius: 5,
                    background: "var(--fs-listing)",
                  }}
                >
                  {filteredMessages.map((item) => {
                    const exp = Boolean(expandedMsgIds[item.id]);
                    const byteCount = new TextEncoder().encode(
                      item.payload
                    ).length;
                    return (
                      <div
                        key={item.id}
                        style={{
                          padding: "6px 9px",
                          borderBottom: "1px solid var(--fs-track)",
                        }}
                      >
                        <div
                          onClick={() =>
                            setExpandedMsgIds((prev) => ({
                              ...prev,
                              [item.id]: !exp,
                            }))
                          }
                          style={{
                            display: "flex",
                            alignItems: "center",
                            gap: 7,
                            cursor: "pointer",
                          }}
                        >
                          {exp ? (
                            <ChevronDown size={11} color="var(--fs-muted)" />
                          ) : (
                            <ChevronRight size={11} color="var(--fs-muted)" />
                          )}
                          <span
                            style={{
                              fontSize: 10,
                              fontWeight: 600,
                              color: item.incoming
                                ? "var(--fs-good)"
                                : "var(--fs-accent)",
                            }}
                          >
                            {item.incoming ? t("接收") : t("发出")}
                          </span>
                          <span
                            className="fs-mono"
                            style={{ fontSize: 11, flex: 1 }}
                          >
                            {item.topic}
                          </span>
                          <span
                            style={{ fontSize: 10, color: "var(--fs-muted)" }}
                          >
                            {new Date(item.timestampMs).toLocaleTimeString()}
                          </span>
                        </div>
                        <div
                          style={{
                            fontSize: 10,
                            color: "var(--fs-muted)",
                            paddingLeft: 18,
                            marginTop: 2,
                          }}
                        >
                          QoS {item.qos} / {byteCount} {t("字节")}
                          {item.retain ? ` / ${t("保留")}` : ""}
                        </div>
                        {exp && (
                          <pre
                            className="fs-mono"
                            style={{
                              margin: "6px 0 2px 18px",
                              padding: 6,
                              borderRadius: 4,
                              background: "var(--fs-surface)",
                              fontSize: 11,
                              whiteSpace: "pre-wrap",
                              wordBreak: "break-word",
                              userSelect: "text",
                            }}
                          >
                            {renderEncodedPayload(item.payload)}
                          </pre>
                        )}
                      </div>
                    );
                  })}
                </div>
              )}
            </>
          )}
        </div>
      </div>
    </div>
  );
};
