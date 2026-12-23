import React from "react";
import { CheckCircle2, Circle } from "lucide-react";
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

// Shared Kafka Types
export type KafkaWriteKind =
  | "create"
  | "publish"
  | "deleteTopic"
  | "deleteGroup";

export type KafkaSectionKind = "brokers" | "topics" | "groups";
export type KafkaTopicPageKind = "messages" | "partitions" | "configs" | "plot";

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

export interface KafkaRecordItem {
  partition: number;
  offset: number;
  timestampMs: number;
  key?: string;
  value?: string;
  headers: string;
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
  keyEncoding: "UTF-8" | "Hex" | "Base64";
  valueNull: boolean;
  value: string;
  valueEncoding: "UTF-8" | "Hex" | "Base64";
  pendingSummary: string | null;
  validation: string | null;
}

// Shared Redis Types
export type RedisEditActionKind =
  | "create"
  | "put"
  | "rename"
  | "expire"
  | "persist"
  | "delete";

export type RedisKeyDataType = "string" | "hash" | "list" | "set" | "zset";

export interface RedisKeySummary {
  key: string;
  keyType: string;
  ttl: number;
}

export interface RedisKeyDetail {
  key: string;
  keyType: string;
  ttl: number;
  stringValue?: string | null;
  entries: [string, string][];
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
