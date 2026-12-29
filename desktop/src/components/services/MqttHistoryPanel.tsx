import React, { useMemo, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { ChevronDown, ChevronRight, Copy, Pin } from "lucide-react";
import { base64ToUint8Array } from "../../api";
import { useI18n } from "../../i18n";
import {
  formatJsonLossless,
  SyntaxCodeEditor,
  WorkbenchDropdown,
  WorkbenchSegmented,
} from "../WorkbenchChrome";
import { pinIncidentEvidence } from "../incident/incidentPinboardStore";
import { bytesToBase64, bytesToHex } from "./ServicePageHeader";

export type MqttPayloadEncoding = "UTF-8" | "JSON" | "Hex" | "Base64";

export interface MqttLoggedMessage {
  id: string;
  incoming: boolean;
  topic: string;
  payload: string;
  payloadBase64: string;
  qos: number;
  retain: boolean;
  timestampMs: number;
}

export function decodeMqttMessageBytes(msg: MqttLoggedMessage): Uint8Array {
  if (msg.payloadBase64) {
    try {
      return base64ToUint8Array(msg.payloadBase64);
    } catch {
      // fall through
    }
  }
  return new TextEncoder().encode(msg.payload);
}

export const MqttHistoryPanel: React.FC<{
  connected: boolean;
  messages: MqttLoggedMessage[];
  onClearMessages: () => void;
  onStatusMessage: (msg: string) => void;
}> = ({ connected, messages, onClearMessages, onStatusMessage }) => {
  const { t } = useI18n();
  const [historyDirection, setHistoryDirection] = useState<
    "all" | "in" | "out"
  >("all");
  const [historyTopicFilter, setHistoryTopicFilter] = useState("");
  const [historyPayloadFilter, setHistoryPayloadFilter] = useState("");
  const [expandedMsgIds, setExpandedMsgIds] = useState<Record<string, boolean>>(
    {}
  );
  const [msgViewFormat, setMsgViewFormat] = useState<
    Record<string, MqttPayloadEncoding>
  >({});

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
        if (historyPayloadFilter.trim()) {
          const q = historyPayloadFilter.trim().toLowerCase();
          const bytes = decodeMqttMessageBytes(m);
          const utf8 = new TextDecoder("utf-8", { fatal: false }).decode(bytes);
          const hex = bytesToHex(bytes, true);
          if (
            !utf8.toLowerCase().includes(q) &&
            !hex.toLowerCase().includes(q) &&
            !m.payloadBase64.toLowerCase().includes(q)
          ) {
            return false;
          }
        }
        return true;
      }),
    [messages, historyDirection, historyTopicFilter, historyPayloadFilter]
  );

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
      <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
        <strong style={{ fontSize: 12 }}>{t("消息记录")}</strong>
        <div style={{ flex: 1 }} />
        {messages.length > 0 && (
          <button className="fs-btn compact" onClick={onClearMessages}>
            {t("清空记录")}
          </button>
        )}
      </div>

      {messages.length === 0 ? (
        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {connected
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
              onChange={(v) => setHistoryDirection(v as "all" | "in" | "out")}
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
                maxHeight: 360,
                overflowY: "auto",
                borderRadius: 5,
                background: "var(--fs-listing)",
              }}
            >
              {filteredMessages.map((item) => {
                const exp = Boolean(expandedMsgIds[item.id]);
                const rawBytes = decodeMqttMessageBytes(item);
                const utf8Str = new TextDecoder("utf-8", {
                  fatal: false,
                }).decode(rawBytes);
                const losslessJson = formatJsonLossless(utf8Str);
                const activeFmt: MqttPayloadEncoding =
                  msgViewFormat[item.id] ??
                  (losslessJson.ok ? "JSON" : "UTF-8");

                const displayedPayload =
                  activeFmt === "JSON"
                    ? losslessJson.ok
                      ? losslessJson.formatted
                      : utf8Str
                    : activeFmt === "Hex"
                    ? bytesToHex(rawBytes, true)
                    : activeFmt === "Base64"
                    ? item.payloadBase64 || bytesToBase64(rawBytes)
                    : utf8Str;

                return (
                  <div
                    key={item.id}
                    style={{
                      padding: "7px 9px",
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
                      QoS {item.qos} / {rawBytes.length} {t("字节")}
                      {item.retain ? ` / ${t("保留")}` : ""}
                    </div>

                    {exp && (
                      <div
                        style={{
                          marginTop: 7,
                          marginLeft: 18,
                          display: "flex",
                          flexDirection: "column",
                          gap: 6,
                        }}
                      >
                        <div
                          style={{
                            display: "flex",
                            alignItems: "center",
                            gap: 8,
                          }}
                        >
                          <div style={{ width: 224 }}>
                            <WorkbenchSegmented
                              value={activeFmt}
                              onChange={(fmt) =>
                                setMsgViewFormat((prev) => ({
                                  ...prev,
                                  [item.id]: fmt,
                                }))
                              }
                              items={[
                                { value: "UTF-8", label: "UTF-8" },
                                { value: "JSON", label: "JSON" },
                                { value: "Hex", label: "Hex" },
                                { value: "Base64", label: "Base64" },
                              ]}
                            />
                          </div>
                          <div style={{ flex: 1 }} />
                          <button
                            type="button"
                            className="fs-btn compact"
                            title={t("inc.pinToIncidentBtn")}
                            onClick={() => {
                              pinIncidentEvidence({
                                kind: "mqtt",
                                title: `MQTT · ${item.topic}`,
                                sourceLabel: `QoS ${item.qos}`,
                                content: displayedPayload,
                              });
                              onStatusMessage(t("inc.pinnedToast"));
                            }}
                          >
                            <Pin size={11} />
                          </button>
                          <button
                            type="button"
                            className="fs-btn compact"
                            onClick={async () => {
                              await writeText(displayedPayload);
                              onStatusMessage(t("common.copied"));
                            }}
                          >
                            <Copy size={11} /> {t("common.copy")}
                          </button>
                        </div>

                        {activeFmt === "JSON" && losslessJson.ok ? (
                          <SyntaxCodeEditor
                            readOnly
                            enableFolding
                            language="json"
                            minHeight={70}
                            maxHeight={220}
                            value={losslessJson.formatted}
                          />
                        ) : (
                          <pre
                            className="fs-mono"
                            style={{
                              margin: 0,
                              padding: 7,
                              borderRadius: 4,
                              background: "var(--fs-surface)",
                              border: "1px solid var(--fs-track)",
                              fontSize: 11,
                              whiteSpace: "pre-wrap",
                              wordBreak: "break-word",
                              userSelect: "text",
                            }}
                          >
                            {displayedPayload || t("空负载")}
                          </pre>
                        )}
                      </div>
                    )}
                  </div>
                );
              })}
            </div>
          )}
        </>
      )}
    </div>
  );
};
