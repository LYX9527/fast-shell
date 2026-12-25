import React, { useEffect, useMemo, useState } from "react";
import { Radio, RotateCcw } from "lucide-react";
import { Backend, callBackend, onBackendEvent } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionProfile } from "../../types";
import {
  formatJsonLossless,
  SyntaxCodeEditor,
  WorkbenchCheckbox,
  WorkbenchDropdown,
  WorkbenchSwitch,
} from "../WorkbenchChrome";
import {
  MqttHistoryPanel,
  type MqttLoggedMessage,
  type MqttPayloadEncoding,
} from "./MqttHistoryPanel";
import {
  MqttTopicHierarchyAndSparkline,
  type MqttUserPropRow,
  MqttUserPropertiesEditor,
} from "./MqttTopicTreeAndSparkline";
import {
  bytesToBase64,
  ServicePageHeader,
  textToEncodedBytes,
} from "./ServicePageHeader";

export interface MqttWorkbenchPaneProps {
  profile: ConnectionProfile;
  onStatusMessage: (msg: string) => void;
}

interface SavedSubscription {
  filter: string;
  qos: number;
}

function storageKeyForProfile(profileId: string): string {
  return `fastshell.mqtt.subs.${profileId}`;
}

function loadPersistedSubscriptions(profileId: string): SavedSubscription[] {
  try {
    const raw = window.localStorage.getItem(storageKeyForProfile(profileId));
    if (!raw) return [];
    const parsed = JSON.parse(raw) as unknown;
    if (!Array.isArray(parsed)) return [];
    return parsed
      .filter(
        (x): x is SavedSubscription =>
          typeof x === "object" &&
          x !== null &&
          typeof (x as SavedSubscription).filter === "string" &&
          (x as SavedSubscription).filter.trim().length > 0
      )
      .map((x) => ({
        filter: x.filter.trim(),
        qos: Number(x.qos) === 2 ? 2 : Number(x.qos) === 1 ? 1 : 0,
      }));
  } catch {
    return [];
  }
}

function savePersistedSubscriptions(
  profileId: string,
  subs: SavedSubscription[]
): void {
  try {
    window.localStorage.setItem(
      storageKeyForProfile(profileId),
      JSON.stringify(subs)
    );
  } catch {
    // ignore quota errors
  }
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
  const [subscriptions, setSubscriptions] = useState<SavedSubscription[]>(() =>
    loadPersistedSubscriptions(profile.id)
  );
  const [activeFilters, setActiveFilters] = useState<Set<string>>(
    () => new Set()
  );

  const [pubTopic, setPubTopic] = useState("");
  const [pubQos, setPubQos] = useState("0");
  const [pubEncoding, setPubEncoding] = useState<MqttPayloadEncoding>("UTF-8");
  const [pubRetain, setPubRetain] = useState(false);
  const [pubPayload, setPubPayload] = useState("");
  const [pubError, setPubError] = useState<string | null>(null);
  const [userProps, setUserProps] = useState<MqttUserPropRow[]>([]);
  const [selectedTreePrefix, setSelectedTreePrefix] = useState("");
  const [periodicEnabled, setPeriodicEnabled] = useState(false);
  const [periodicSec, setPeriodicSec] = useState("5");

  const [messages, setMessages] = useState<MqttLoggedMessage[]>([]);

  useEffect(() => {
    let unlistenDisc: (() => void) | null = null;
    void Backend.onMqttDisconnected((ev) => {
      if (sessionId != null && ev.sessionId === sessionId) {
        setSessionId(null);
        setActiveFilters(new Set());
        setPeriodicEnabled(false);
        onStatusMessage(
          ev.reason
            ? `MQTT Disconnected: ${ev.reason}`
            : t("common.disconnected")
        );
      }
    }).then((u) => {
      unlistenDisc = u;
    });
    useEffect(() => {
    if (!periodicEnabled || !sessionId || !pubTopic.trim()) return;
    const ms = Math.max(1000, (Number(periodicSec) || 5) * 1000);
    const id = window.setInterval(() => {
      void handlePublish();
    }, ms);
    return () => window.clearInterval(id);
  }, [periodicEnabled, periodicSec, sessionId, pubTopic, pubPayload]);

  const visibleMessages = useMemo(
    () =>
      selectedTreePrefix
        ? messages.filter(
            (m) =>
              m.topic === selectedTreePrefix ||
              m.topic.startsWith(`${selectedTreePrefix}/`)
          )
        : messages,
    [messages, selectedTreePrefix]
  );

  return () => {
      unlistenDisc?.();
    };
  }, [sessionId, onStatusMessage, t]);

  useEffect(() => {
    setSubscriptions(loadPersistedSubscriptions(profile.id));
    setActiveFilters(new Set());
  }, [profile.id]);

  useEffect(() => {
    let unlisten: (() => void) | null = null;
    void onBackendEvent<{
      sessionId: number;
      topic: string;
      payload: string;
      payloadBase64?: string;
      qos: number;
      retain: boolean;
      timestampMs: number;
    }>("mqtt://message", (ev) => {
      if (sessionId != null && ev.sessionId === sessionId) {
        const b64 =
          ev.payloadBase64 ??
          bytesToBase64(new TextEncoder().encode(ev.payload));
        setMessages((prev) => [
          {
            id: `m-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`,
            incoming: true,
            topic: ev.topic,
            payload: ev.payload,
            payloadBase64: b64,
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
    useEffect(() => {
    if (!periodicEnabled || !sessionId || !pubTopic.trim()) return;
    const ms = Math.max(1000, (Number(periodicSec) || 5) * 1000);
    const id = window.setInterval(() => {
      void handlePublish();
    }, ms);
    return () => window.clearInterval(id);
  }, [periodicEnabled, periodicSec, sessionId, pubTopic, pubPayload]);

  const visibleMessages = useMemo(
    () =>
      selectedTreePrefix
        ? messages.filter(
            (m) =>
              m.topic === selectedTreePrefix ||
              m.topic.startsWith(`${selectedTreePrefix}/`)
          )
        : messages,
    [messages, selectedTreePrefix]
  );

  return () => {
      if (unlisten) unlisten();
    };
  }, [sessionId]);

  const updateAndPersistSubs = (next: SavedSubscription[]) => {
    setSubscriptions(next);
    savePersistedSubscriptions(profile.id, next);
  };

  const connectBroker = async () => {
    setConnecting(true);
    try {
      const sid = await callBackend<number>("mqtt_connect", {
        profileId: profile.id,
      });
      setSessionId(sid);
      setActiveFilters(new Set());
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
    setActiveFilters(new Set());
  };

  const resubscribeAllSaved = async () => {
    if (!sessionId || subscriptions.length === 0) return;
    const nextActive = new Set(activeFilters);
    for (const s of subscriptions) {
      if (nextActive.has(s.filter)) continue;
      try {
        await callBackend("mqtt_subscribe", {
          sessionId,
          topic: s.filter,
          qos: s.qos,
        });
        nextActive.add(s.filter);
      } catch (e) {
        onStatusMessage(String(e));
      }
    }
    setActiveFilters(nextActive);
    onStatusMessage(t("已恢复保存的主题订阅"));
  };

  const pendingResubCount = useMemo(
    () =>
      sessionId === null
        ? 0
        : subscriptions.filter((s) => !activeFilters.has(s.filter)).length,
    [sessionId, subscriptions, activeFilters]
  );

  const handlePublish = async () => {
    if (!sessionId || !pubTopic.trim()) return;
    setPubError(null);
    if (pubEncoding === "JSON" && pubPayload.trim()) {
      const chk = formatJsonLossless(pubPayload);
      if (!chk.ok) {
        setPubError(`${t("JSON 格式错误")}：${chk.error}`);
        return;
      }
    }
    const enc = textToEncodedBytes(pubPayload, pubEncoding);
    if (!enc.ok) {
      setPubError(enc.error);
      return;
    }

    const qosNum = Number(pubQos) || 0;
    try {
      await callBackend("mqtt_publish", {
        sessionId,
        topic: pubTopic.trim(),
        payload: enc.utf8Lossy,
        payloadBase64:
          pubEncoding === "Hex" || pubEncoding === "Base64"
            ? enc.base64
            : null,
        qos: qosNum,
        retain: pubRetain,
        userProperties: userProps
          .filter((r) => r.key.trim())
          .map((r) => [r.key.trim(), r.value]),
      });
      setMessages((prev) => [
        {
          id: `m-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`,
          incoming: false,
          topic: pubTopic.trim(),
          payload: enc.utf8Lossy,
          payloadBase64: enc.base64,
          qos: qosNum,
          retain: pubRetain,
          timestampMs: Date.now(),
        },
        ...prev.slice(0, 299),
      ]);
    } catch (e) {
      setPubError(String(e));
    }
  };

  useEffect(() => {
    if (!periodicEnabled || !sessionId || !pubTopic.trim()) return;
    const ms = Math.max(1000, (Number(periodicSec) || 5) * 1000);
    const id = window.setInterval(() => {
      void handlePublish();
    }, ms);
    return () => window.clearInterval(id);
  }, [periodicEnabled, periodicSec, sessionId, pubTopic, pubPayload]);

  const visibleMessages = useMemo(
    () =>
      selectedTreePrefix
        ? messages.filter(
            (m) =>
              m.topic === selectedTreePrefix ||
              m.topic.startsWith(`${selectedTreePrefix}/`)
          )
        : messages,
    [messages, selectedTreePrefix]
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

        {sessionId !== null && pendingResubCount > 0 && (
          <div
            style={{
              display: "flex",
              alignItems: "center",
              justifyContent: "space-between",
              padding: "7px 10px",
              borderRadius: 5,
              background: "var(--fs-listing)",
              border: "1px solid var(--fs-track)",
              fontSize: 11.5,
            }}
          >
            <span>
              {t("检测到已保存的主题订阅")} ({pendingResubCount})
            </span>
            <button
              type="button"
              className="fs-btn fs-btn-primary compact"
              onClick={() => void resubscribeAllSaved()}
            >
              <RotateCcw size={11} /> {t("一键重新订阅")} ({pendingResubCount})
            </button>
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
          <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
            <strong style={{ fontSize: 12 }}>{t("发布消息")}</strong>
            <input
              className="fs-input fs-mono"
              placeholder={t("主题，例如 sensors/room1")}
              value={pubTopic}
              onChange={(e) => setPubTopic(e.target.value)}
            />
            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 8,
                flexWrap: "wrap",
              }}
            >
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
                width={98}
                value={pubEncoding}
                onChange={(v) => {
                  setPubEncoding(v as MqttPayloadEncoding);
                  setPubError(null);
                }}
                choices={[
                  { value: "UTF-8", label: "UTF-8" },
                  { value: "JSON", label: "JSON" },
                  { value: "Hex", label: "Hex" },
                  { value: "Base64", label: "Base64" },
                ]}
              />
              {pubEncoding === "JSON" && (
                <button
                  type="button"
                  className="fs-btn compact"
                  disabled={!pubPayload.trim()}
                  onClick={() => {
                    const res = formatJsonLossless(pubPayload);
                    if (res.ok) {
                      setPubPayload(res.formatted);
                      setPubError(null);
                    } else {
                      setPubError(`${t("JSON 格式错误")}：${res.error}`);
                    }
                  }}
                >
                  {t("格式化")}
                </button>
              )}
              <WorkbenchCheckbox
                checked={pubRetain}
                onChange={setPubRetain}
                label={t("保留消息")}
              />
            </div>

            {pubEncoding === "JSON" ? (
              <SyntaxCodeEditor
                language="json"
                minHeight={90}
                maxHeight={150}
                placeholder='{"temp": 23.5}'
                value={pubPayload}
                onChange={(v) => {
                  setPubPayload(v);
                  setPubError(null);
                }}
              />
            ) : (
              <textarea
                className="fs-textarea fs-mono"
                style={{ height: 86 }}
                placeholder={
                  pubEncoding === "Hex"
                    ? "AA BB CC DD"
                    : pubEncoding === "Base64"
                    ? "qrvM3Q=="
                    : t("负载（可留空）")
                }
                value={pubPayload}
                onChange={(e) => {
                  setPubPayload(e.target.value);
                  setPubError(null);
                }}
              />
            )}

            {pubError && (
              <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>
                {pubError}
              </div>
            )}

            <MqttUserPropertiesEditor
              rows={userProps}
              onChange={setUserProps}
            />

            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 8,
                flexWrap: "wrap",
              }}
            >
              <button
                className="fs-btn fs-btn-primary"
                disabled={!sessionId || !pubTopic.trim()}
                onClick={() => void handlePublish()}
              >
                {t("发布")}
              </button>
              <WorkbenchSwitch
                checked={periodicEnabled}
                disabled={!sessionId || !pubTopic.trim()}
                onChange={setPeriodicEnabled}
                label={t("mqtt.periodicTimer")}
              />
              <input
                className="fs-input fs-mono"
                style={{ width: 64, height: 26 }}
                value={periodicSec}
                onChange={(e) => setPeriodicSec(e.target.value)}
                title="Seconds"
              />
              <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>s</span>
            </div>
          </div>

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
                  const topic = subTopic.trim();
                  const qosNum = Number(subQos) || 0;
                  await callBackend("mqtt_subscribe", {
                    sessionId,
                    topic,
                    qos: qosNum,
                  });
                  setActiveFilters((prev) => new Set(prev).add(topic));
                  const others = subscriptions.filter((s) => s.filter !== topic);
                  updateAndPersistSubs([
                    ...others,
                    { filter: topic, qos: qosNum },
                  ]);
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
                {subscriptions.map((s) => {
                  const isActive =
                    sessionId !== null && activeFilters.has(s.filter);
                  return (
                    <div
                      key={s.filter}
                      style={{
                        display: "flex",
                        alignItems: "center",
                        justifyContent: "space-between",
                        padding: "6px 8px",
                        borderBottom: "1px solid var(--fs-track)",
                        gap: 6,
                      }}
                    >
                      <div style={{ minWidth: 0, flex: 1 }}>
                        <div className="fs-mono" style={{ fontSize: 11 }}>
                          {s.filter}
                        </div>
                        <div
                          style={{
                            fontSize: 10,
                            color: isActive
                              ? "var(--fs-good)"
                              : "var(--fs-muted)",
                          }}
                        >
                          {t("已保存")} QoS {s.qos} ·{" "}
                          {isActive ? t("已生效") : t("未激活")}
                        </div>
                      </div>
                      {sessionId !== null && !isActive && (
                        <button
                          className="fs-btn compact"
                          onClick={async () => {
                            await callBackend("mqtt_subscribe", {
                              sessionId,
                              topic: s.filter,
                              qos: s.qos,
                            });
                            setActiveFilters((prev) =>
                              new Set(prev).add(s.filter)
                            );
                          }}
                        >
                          {t("重新订阅")}
                        </button>
                      )}
                      <button
                        className="fs-btn compact"
                        onClick={async () => {
                          if (sessionId && isActive) {
                            await callBackend("mqtt_unsubscribe", {
                              sessionId,
                              topic: s.filter,
                            }).catch(() => {});
                          }
                          setActiveFilters((prev) => {
                            const next = new Set(prev);
                            next.delete(s.filter);
                            return next;
                          });
                          updateAndPersistSubs(
                            subscriptions.filter((x) => x.filter !== s.filter)
                          );
                        }}
                      >
                        {t("取消订阅")}
                      </button>
                    </div>
                  );
                })}
              </div>
            )}
          </div>
        </div>

        <div className="fs-rule" />

        <MqttTopicHierarchyAndSparkline
          messages={messages}
          selectedTopicPrefix={selectedTreePrefix}
          onSelectTopicPrefix={setSelectedTreePrefix}
        />

        <MqttHistoryPanel
          connected={sessionId !== null}
          messages={visibleMessages}
          onClearMessages={() => setMessages([])}
          onStatusMessage={onStatusMessage}
        />
      </div>
    </div>
  );
};
