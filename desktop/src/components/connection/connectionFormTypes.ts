import React from "react";
import { CheckCircle2, XCircle } from "lucide-react";
import type {
  ConnectionGroup,
  ConnectionKind,
  ConnectionProfile,
  PluginStatusItem,
  ServerIconPreset,
} from "../../types";
import {
  defaultIconForProfile,
  type DropdownChoice,
} from "../WorkbenchChrome";

export const SQL_ENGINES = [
  { id: "postgres", label: "PostgreSQL", defaultPort: 5432 },
  { id: "mysql", label: "MySQL", defaultPort: 3306 },
  { id: "mariadb", label: "MariaDB", defaultPort: 3306 },
  { id: "sqlite", label: "SQLite", defaultPort: 0 },
  { id: "sqlserver", label: "SQL Server", defaultPort: 1433 },
  { id: "oracle", label: "Oracle", defaultPort: 1521 },
  { id: "clickhouse", label: "ClickHouse", defaultPort: 8123 },
  { id: "dm", label: "达梦 DM8", defaultPort: 5236 },
  { id: "kingbase", label: "人大金仓 KingbaseES", defaultPort: 54321 },
];

export const VDB_ENGINES = [
  {
    id: "milvus",
    label: "Milvus",
    defaultPort: 19530,
    tlsPort: 443,
    supportsUser: true,
    supportsDb: true,
    defaultDb: "default",
    userPlaceholder: "可选（如 root）",
    secretLabel: "Token / 密码",
    secretPlaceholder: "可选 Token 或 user:password",
    hint: "支持 Milvus v2 RESTful API（默认端口 19530 或 Zilliz Cloud HTTPS 443）。",
  },
  {
    id: "qdrant",
    label: "Qdrant",
    defaultPort: 6333,
    tlsPort: 6333,
    supportsUser: false,
    supportsDb: false,
    defaultDb: "",
    userPlaceholder: "",
    secretLabel: "API Key",
    secretPlaceholder: "可选 api-key",
    hint: "通过 Qdrant HTTP(S) REST 接口连接（默认端口 6333）。",
  },
  {
    id: "weaviate",
    label: "Weaviate",
    defaultPort: 8080,
    tlsPort: 443,
    supportsUser: false,
    supportsDb: false,
    defaultDb: "",
    userPlaceholder: "",
    secretLabel: "API Key",
    secretPlaceholder: "可选 Bearer Token",
    hint: "通过 Weaviate REST / GraphQL 接口连接（默认端口 8080）。",
  },
  {
    id: "pgvector",
    label: "pgvector",
    defaultPort: 5432,
    tlsPort: 5432,
    supportsUser: true,
    supportsDb: true,
    defaultDb: "postgres",
    userPlaceholder: "PostgreSQL 用户名（如 postgres）",
    secretLabel: "密码",
    secretPlaceholder: "PostgreSQL 密码",
    hint: "直连已安装 vector 扩展的 PostgreSQL 实例（默认端口 5432）。",
  },
  {
    id: "elasticsearch",
    label: "Elasticsearch",
    defaultPort: 9200,
    tlsPort: 9200,
    supportsUser: true,
    supportsDb: false,
    defaultDb: "",
    userPlaceholder: "可选（如 elastic，使用 API Key 时留空）",
    secretLabel: "密码 / API Key",
    secretPlaceholder: "可选密码或 Base64 API Key",
    hint: "连接 Elasticsearch 8+ 向量索引与 kNN 检索接口（默认端口 9200）。",
  },
  {
    id: "chroma",
    label: "Chroma",
    defaultPort: 8000,
    tlsPort: 443,
    supportsUser: false,
    supportsDb: true,
    defaultDb: "default_database",
    userPlaceholder: "",
    secretLabel: "API Key / Token",
    secretPlaceholder: "可选 Bearer / X-Chroma-Token",
    hint: "vdb.chromaHint",
  },
  {
    id: "pinecone",
    label: "Pinecone",
    defaultPort: 443,
    tlsPort: 443,
    supportsUser: false,
    supportsDb: false,
    defaultDb: "",
    userPlaceholder: "",
    secretLabel: "API Key",
    secretPlaceholder: "pcsk_...",
    hint: "vdb.pineconeHint",
  },
];

export const SERIAL_BAUD_RATES = [
  1200, 2400, 4800, 9600, 19200, 38400, 57600, 115200, 230400, 460800, 921600,
];

export interface ConnectionModalProps {
  initial?: ConnectionProfile | null;
  initialGroupId?: string | null;
  initialKind?: ConnectionKind | null;
  groups: ConnectionGroup[];
  sshProfiles: ConnectionProfile[];
  k8sProfiles?: ConnectionProfile[];
  plugins: PluginStatusItem[];
  onOpenPlugins: (cat: "database" | "messaging") => void;
  onPluginsChanged: (next: PluginStatusItem[]) => void;
  onCopySavedPassword?: (profileId: string) => Promise<boolean>;
  onClose: () => void;
  onSave: (
    profile: ConnectionProfile,
    password?: string,
    passphrase?: string,
    connectNow?: boolean
  ) => Promise<void>;
}

export interface ConnectionFeedback {
  ok: boolean;
  text: string;
}

export interface ConnectionFormSharedProps {
  initial?: ConnectionProfile | null;
  draft: ConnectionProfile;
  setDraft: React.Dispatch<React.SetStateAction<ConnectionProfile>>;
  setOpt: (key: string, val: string) => void;
  password: string;
  setPassword: React.Dispatch<React.SetStateAction<string>>;
  passphrase: string;
  setPassphrase: React.Dispatch<React.SetStateAction<string>>;
  rememberSecret: boolean;
  setRememberSecret: React.Dispatch<React.SetStateAction<boolean>>;
  hasSavedSecret: boolean;
  onCopySavedSecret: () => Promise<void>;
  onRequestRemoveSavedSecret: () => void;
  advanced: boolean;
  setAdvanced: React.Dispatch<React.SetStateAction<boolean>>;
  busy: boolean;
  installingPlugin: boolean;
  setInstallingPlugin: React.Dispatch<React.SetStateAction<boolean>>;
  feedback: ConnectionFeedback | null;
  setFeedback: React.Dispatch<React.SetStateAction<ConnectionFeedback | null>>;
  groupChoices: DropdownChoice<string>[];
  sshJumpChoices: DropdownChoice<string>[];
  sshTunnelChoices: DropdownChoice<string>[];
  k8sProfiles?: ConnectionProfile[];
  plugins: PluginStatusItem[];
  onPluginsChanged: (next: PluginStatusItem[]) => void;
  onManageDrivers: (cat: "database" | "messaging") => void;
  onSwitchKind: () => void;
  onClose: () => void;
  onSubmit: (connectNow?: boolean) => Promise<void>;
  onTestDatabase: () => Promise<void>;
  onTestKafka: () => Promise<void>;
  onTestVectorDb: () => Promise<void>;
}

export function makeBlankProfile(
  kind: ConnectionKind,
  initialGroupId: string | null | undefined,
  platform: string
): ConnectionProfile {
  const port =
    kind === "ssh" || kind === "mosh"
      ? 22
      : kind === "telnet"
      ? 23
      : kind === "serial"
      ? 0
      : kind === "rdp"
      ? 3389
      : kind === "vnc"
      ? 5900
      : kind === "database"
      ? 5432
      : kind === "vectordb"
      ? 19530
      : kind === "redis"
      ? 6379
      : kind === "mqtt"
      ? 1883
      : kind === "kafka"
      ? 9092
      : kind === "mongodb"
      ? 27017
      : kind === "kubernetes"
      ? 6443
      : kind === "s3"
      ? 443
      : 0;
  const engine =
    kind === "database" ? "postgres" : kind === "vectordb" ? "milvus" : "";
  return {
    id: `conn-${Date.now()}`,
    name: "",
    group: "",
    groupId: initialGroupId ?? null,
    icon: defaultIconForProfile(kind),
    kind,
    engine,
    host: "",
    port,
    user: "",
    database: "",
    filePath:
      kind === "serial"
        ? platform === "macos"
          ? "/dev/cu.usbserial-0"
          : "COM3"
        : "",
    tlsMode: "automatic",
    caPem: "",
    sshTunnelProfileId: "",
    sshHops: [],
    authMode: "password",
    options: {
      baud: "115200",
      dataBits: "8",
      parity: "none",
      stopBits: "1",
      flowControl: "none",
      vncRequiresTLS: "true",
      transport: "tcp",
      wsPath: "/mqtt",
      mqttVersion: "3.1.1",
      mqttClientId: `fastshell-${Math.floor(1000 + Math.random() * 9000)}`,
      mqttCleanStart: "true",
      mqttKeepAlive: "60",
      mqttExpiry: "0",
      mqttUseWill: "false",
      mqttWillTopic: "",
      mqttWillPayload: "",
      mqttWillQos: "0",
      mqttWillRetain: "false",
      kafkaSecurity: "plaintext",
      kafkaMechanism: "PLAIN",
      kafkaAdditionalBootstrap: "",
      kafkaSchemaRegistry: "",
      vdbScheme: "http",
    },
    updatedAt: 0,
  };
}

export function createInitialDraftProfile(
  initial: ConnectionProfile | null | undefined,
  initialKind: ConnectionKind | null | undefined,
  initialGroupId: string | null | undefined,
  platform: string
): ConnectionProfile {
  if (initial) {
    return {
      ...initial,
      icon:
        (initial.icon as ServerIconPreset) ||
        defaultIconForProfile(initial.kind),
      options: {
        baud: "115200",
        dataBits: "8",
        parity: "none",
        stopBits: "1",
        flowControl: "none",
        vncRequiresTLS: "true",
        transport: "tcp",
        wsPath: "/mqtt",
        mqttVersion: "3.1.1",
        mqttClientId: "fastshell-client",
        mqttCleanStart: "true",
        mqttKeepAlive: "60",
        mqttExpiry: "0",
        mqttUseWill: "false",
        mqttWillQos: "0",
        mqttWillRetain: "false",
        kafkaSecurity: "plaintext",
        kafkaMechanism: "PLAIN",
        vdbScheme: "http",
        ...initial.options,
      },
    };
  }
  return makeBlankProfile(initialKind || "ssh", initialGroupId, platform);
}

export function buildFinalConnectionProfile(
  draft: ConnectionProfile,
  groupChoices: DropdownChoice<string>[],
  serialFallbackTitle: string
): ConnectionProfile {
  const groupLabel = draft.groupId
    ? groupChoices.find((c) => c.value === draft.groupId)?.label || ""
    : "";
  const fallbackName =
    draft.kind === "database" && draft.engine === "sqlite"
      ? draft.filePath.split(/[\\/]/).pop() || "SQLite"
      : draft.kind === "kubernetes"
      ? draft.options.k8sContext || "Kubernetes"
      : draft.kind === "s3"
      ? draft.database || draft.host || "S3"
      : draft.kind === "serial"
      ? draft.filePath || serialFallbackTitle
      : draft.host || draft.engine || draft.kind.toUpperCase();
  return {
    ...draft,
    name: draft.name.trim() || fallbackName,
    group: groupLabel,
  };
}

export function renderSwitchKindButton(
  initial: ConnectionProfile | null | undefined,
  busy: boolean,
  onSwitchKind: () => void,
  label: string
): React.ReactNode {
  if (initial) return null;
  return React.createElement(
    "button",
    {
      type: "button",
      className: "fs-btn compact",
      disabled: busy,
      onClick: onSwitchKind,
    },
    label
  );
}

export function renderConnectionFeedback(
  feedback: ConnectionFeedback | null
): React.ReactNode {
  if (!feedback) return null;
  return React.createElement(
    "div",
    {
      style: {
        display: "flex",
        alignItems: "center",
        gap: 6,
        fontSize: 11,
        color: feedback.ok ? "var(--fs-good)" : "var(--fs-error)",
      },
    },
    feedback.ok
      ? React.createElement(CheckCircle2, { size: 13 })
      : React.createElement(XCircle, { size: 13 }),
    React.createElement("span", null, feedback.text)
  );
}

export function renderLabeledFlexField(
  label: string | null,
  content: React.ReactNode
): React.ReactNode {
  return React.createElement(
    "div",
    {
      style: {
        display: "flex",
        alignItems: "flex-start",
        gap: 11,
      },
    },
    React.createElement(
      "span",
      {
        style: {
          width: 94,
          flexShrink: 0,
          paddingTop: 6,
          fontSize: 12,
        },
      },
      label || ""
    ),
    React.createElement("div", { style: { flex: 1, minWidth: 0 } }, content)
  );
}
