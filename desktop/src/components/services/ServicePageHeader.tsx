import React from "react";
import { CheckCircle2, Circle, Pin } from "lucide-react";
import { base64ToUint8Array, utf8ToBase64 } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionProfile } from "../../types";

export interface ServicePageHeaderProps {
  profile: ConnectionProfile;
  icon: React.ReactNode;
  connected: boolean;
  connecting?: boolean;
  canConnect?: boolean;
  onConnect: () => void;
  onDisconnect: () => void;
  onPinIncident?: () => void;
}

/** Shared 1:1 ServiceWorkbenchPage header (`ServiceWorkbenchTab.swift:162-182`) */
export const ServicePageHeader: React.FC<ServicePageHeaderProps> = ({
  profile,
  icon,
  connected,
  connecting = false,
  canConnect = true,
  onConnect,
  onDisconnect,
  onPinIncident,
}) => {
  const { t } = useI18n();
  return (
    <div
      style={{
        display: "flex",
        alignItems: "center",
        gap: 8,
        padding: "9px 12px",
        borderBottom: "1px solid var(--fs-track)",
        background: "var(--fs-surface)",
      }}
    >
      <span style={{ color: "var(--fs-accent)", display: "flex" }}>{icon}</span>
      <div style={{ flex: 1, minWidth: 0 }}>
        <div style={{ fontSize: 13, fontWeight: 600 }}>{profile.name}</div>
        <div
          className="fs-mono"
          style={{
            fontSize: 11,
            color: "var(--fs-muted)",
            overflow: "hidden",
            textOverflow: "ellipsis",
            whiteSpace: "nowrap",
          }}
        >
          {profile.host}:{profile.port}
        </div>
      </div>
      <span
        style={{
          display: "inline-flex",
          alignItems: "center",
          gap: 4,
          fontSize: 11,
          color: connected
            ? "var(--fs-good)"
            : connecting
            ? "var(--fs-warning)"
            : "var(--fs-muted)",
        }}
      >
        {connected ? <CheckCircle2 size={12} /> : <Circle size={11} />}
        {connected
          ? t("common.connected")
          : connecting
          ? t("正在连接")
          : t("common.disconnected")}
      </span>
      {onPinIncident && (
        <button
          type="button"
          className="fs-btn compact"
          title={t("inc.pinToIncidentBtn")}
          onClick={onPinIncident}
        >
          <Pin size={11} />
          <span>{t("inc.pinShort")}</span>
        </button>
      )}
      {connected || connecting ? (
        <button className="fs-btn compact" onClick={onDisconnect}>
          {connected ? t("db.disconnect") : t("取消连接")}
        </button>
      ) : (
        <button
          className="fs-btn fs-btn-primary compact"
          disabled={!canConnect}
          onClick={onConnect}
        >
          {t("common.connect")}
        </button>
      )}
    </div>
  );
};

/* ============================================================================
   Binary-Safe Payload Encoding / Decoding Utilities (Kafka, Redis & MQTT)
   ============================================================================ */

export function bytesToBase64(bytes: Uint8Array): string {
  let bin = "";
  for (let i = 0; i < bytes.length; i++) {
    bin += String.fromCharCode(bytes[i]);
  }
  return btoa(bin);
}

export function bytesToHex(bytes: Uint8Array, spaced = true): string {
  const parts: string[] = [];
  for (let i = 0; i < bytes.length; i++) {
    parts.push(bytes[i].toString(16).padStart(2, "0").toUpperCase());
  }
  return parts.join(spaced ? " " : "");
}

export function parseHexToBytes(
  hexInput: string
): { ok: true; bytes: Uint8Array } | { ok: false; error: string } {
  const cleaned = hexInput.replace(/[\s,_-]+/g, "").replace(/^0x/i, "");
  if (cleaned.length === 0) {
    return { ok: true, bytes: new Uint8Array(0) };
  }
  if (cleaned.length % 2 !== 0) {
    return { ok: false, error: "Hex 长度必须为偶数位十六进制字符。" };
  }
  if (!/^[0-9a-fA-F]+$/.test(cleaned)) {
    return { ok: false, error: "Hex 包含无效的非十六进制字符。" };
  }
  const out = new Uint8Array(cleaned.length / 2);
  for (let i = 0; i < out.length; i++) {
    out[i] = parseInt(cleaned.slice(i * 2, i * 2 + 2), 16);
  }
  return { ok: true, bytes: out };
}

export function parseBase64ToBytes(
  b64Input: string
): { ok: true; bytes: Uint8Array } | { ok: false; error: string } {
  const cleaned = b64Input.trim();
  if (!cleaned) return { ok: true, bytes: new Uint8Array(0) };
  try {
    return { ok: true, bytes: base64ToUint8Array(cleaned) };
  } catch {
    return { ok: false, error: "无效的 Base64 编码内容。" };
  }
}

export function textToEncodedBytes(
  input: string,
  encoding: "UTF-8" | "JSON" | "Hex" | "Base64"
): { ok: true; bytes: Uint8Array; base64: string; utf8Lossy: string } | { ok: false; error: string } {
  if (encoding === "Hex") {
    const h = parseHexToBytes(input);
    if (!h.ok) return h;
    return {
      ok: true,
      bytes: h.bytes,
      base64: bytesToBase64(h.bytes),
      utf8Lossy: new TextDecoder("utf-8", { fatal: false }).decode(h.bytes),
    };
  }
  if (encoding === "Base64") {
    const b = parseBase64ToBytes(input);
    if (!b.ok) return b;
    return {
      ok: true,
      bytes: b.bytes,
      base64: bytesToBase64(b.bytes),
      utf8Lossy: new TextDecoder("utf-8", { fatal: false }).decode(b.bytes),
    };
  }
  const bytes = new TextEncoder().encode(input);
  return {
    ok: true,
    bytes,
    base64: utf8ToBase64(input),
    utf8Lossy: input,
  };
}

// Shared Kafka Types
export type KafkaWriteKind =
  | "create"
  | "publish"
  | "deleteTopic"
  | "deleteGroup";

export type KafkaSectionKind = "brokers" | "topics" | "groups";
export type KafkaTopicPageKind = "messages" | "partitions" | "configs" | "plot";
export type KafkaStartMode = "earliest" | "latest" | "offset" | "time";
export type KafkaPayloadFormat = "auto" | "UTF-8" | "JSON" | "Hex" | "Base64";
export type KafkaWriteEncoding = "UTF-8" | "JSON" | "Hex" | "Base64";

export interface KafkaBrokerItem {
  nodeId: string;
  host: string;
  port: string;
  rack: string;
}

export interface KafkaHealthInfo {
  clusterId: string;
  controllerId: string;
  brokers: KafkaBrokerItem[];
}

export interface KafkaTopicItem {
  name: string;
  internal: boolean;
}

export interface KafkaPartitionInfo {
  partition: number;
  leader: string;
  replicas: string;
  isr: string;
  startOffset: number;
  endOffset: number;
}

export interface KafkaTopicConfigItem {
  name: string;
  value: string;
  source: string;
  sensitive?: boolean;
}

export interface KafkaRecordHeaderItem {
  key: string;
  valueBase64?: string;
  valueUtf8: string;
}

export interface KafkaRecordItem {
  partition: number;
  offset: number;
  timestampMs: number;
  key?: string;
  value?: string;
  keyBase64?: string | null;
  valueBase64?: string | null;
  decodedJson?: string | null;
  schemaId?: number | null;
  schemaFormat?: string | null;
  headers?: KafkaRecordHeaderItem[] | string;
}

export function formatKafkaHeadersSearchText(
  headers?: KafkaRecordHeaderItem[] | string
): string {
  if (!headers) return "";
  if (typeof headers === "string") return headers;
  return headers.map((h) => `${h.key}: ${h.valueUtf8}`).join("\n");
}

export interface KafkaMsgFilterState {
  enabled: boolean;
  mode: "contains" | "equals" | "startsWith" | "endsWith";
  key: string;
  value: string;
}

export interface KafkaConsumerGroupItem {
  groupId: string;
  state: string;
}

export interface KafkaGroupDetail {
  members: [string, string, string, string][];
  offsets: [string, number, string, string, string][];
}

export interface KafkaWriteDraftState {
  kind: KafkaWriteKind;
  targetName: string;
  name: string;
  partitions: string;
  replicas: string;
  partition: string;
  keyNull: boolean;
  key: string;
  keyEncoding: KafkaWriteEncoding;
  valueNull: boolean;
  value: string;
  valueEncoding: KafkaWriteEncoding;
  headers?: { key: string; value: string; encoding: string }[];
  pendingSummary: string | null;
  validation: string | null;
}

// Shared Redis Types
export type RedisEditActionKind =
  | "create"
  | "put"
  | "lset"
  | "rename"
  | "expire"
  | "persist"
  | "delete";

export type RedisKeyDataType =
  | "string"
  | "hash"
  | "list"
  | "set"
  | "zset"
  | "stream";

export interface RedisKeySummary {
  key: string;
  keyType: string;
  ttl: number;
}

export interface RedisKeyDetail {
  key: string;
  keyType: string;
  ttl: number;
  pttlMs?: number | null;
  stringValue?: string | null;
  rawBase64?: string | null;
  decompressedText?: string | null;
  compressionFormat?: string | null;
  entries: [string, string][];
  nextCursor?: string | null;
}

export interface RedisEditSheetState {
  action: RedisEditActionKind;
  targetKey: string;
  keyType: RedisKeyDataType;
  encoding: "UTF-8" | "Base64";
  keyName: string;
  fieldOrScore: string;
  value: string;
  ttlSeconds: string;
  pendingSummary: string | null;
  error: string | null;
}
