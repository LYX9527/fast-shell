/* ============================================================================
   KUBERNETES, K8S:// TUNNEL, GRPC, MONGODB, S3, LOG STREAM & INCIDENT TYPES
   ============================================================================ */

export interface K8sTunnelSpec {
  k8sProfileId: string;
  namespace: string;
  targetKind: "service" | "pod";
  targetName: string;
  remotePort: number;
}

export interface K8sContextInfo {
  name: string;
  cluster: string;
  user: string;
  namespace?: string;
  isCurrent?: boolean;
}

export interface K8sResourceItem {
  kind: string;
  name: string;
  namespace: string;
  status: string;
  ready?: string;
  restarts?: number;
  age?: string;
  ipOrClusterIp?: string;
  ports?: string;
  containers?: string[];
  labels?: Record<string, string>;
}

export interface K8sPortForwardItem {
  forwardId: string;
  profileId: string;
  namespace: string;
  targetKind: "service" | "pod" | string;
  targetName: string;
  localPort: number;
  remotePort: number;
  active: boolean;
}

export interface GrpcMethodDescriptor {
  name: string;
  fullName: string;
  clientStreaming?: boolean;
  serverStreaming?: boolean;
  sampleJsonPayload: string;
}

export interface GrpcServiceDescriptor {
  name: string;
  methods: GrpcMethodDescriptor[];
}

export interface GrpcRequestConfig {
  endpoint: string;
  service: string;
  method: string;
  protoText?: string;
  payloadJson: string;
  metadata: Array<{ id: string; enabled: boolean; key: string; value: string }>;
  tlsMode: "plain" | "tls" | "insecure";
  k8sTunnelSpec?: K8sTunnelSpec | null;
}

export interface GrpcInvokeResponse {
  ok: boolean;
  grpcStatus: number;
  grpcMessage: string;
  elapsedMs: number;
  responseJson: string;
  responseHeaders: [string, string][];
  responseTrailers: [string, string][];
}

export interface ApiPreRequestOAuthConfig {
  enabled: boolean;
  grantType: "client_credentials" | "custom_url";
  tokenUrl: string;
  clientId: string;
  clientSecret: string;
  scope?: string;
  tokenJsonPath?: string;
  targetHeader?: string;
  cachedToken?: string;
  expiresAtMs?: number;
}

export interface S3BucketItem {
  name: string;
  creationDate?: string;
  region?: string;
}

export interface S3ObjectItem {
  key: string;
  name: string;
  isPrefix: boolean;
  sizeBytes: number;
  lastModified?: string;
  etag?: string;
  storageClass?: string;
}

export interface S3ListObjectsResult {
  bucket: string;
  prefix: string;
  items: S3ObjectItem[];
  nextContinuationToken?: string | null;
}

export interface S3ObjectPreviewResult {
  key: string;
  contentType: string;
  sizeBytes: number;
  kind: "text" | "json" | "image" | "binary";
  text?: string | null;
  base64?: string | null;
  truncated?: boolean;
}

export interface LogStreamSourceSpec {
  sourceKind: "sftp" | "docker" | "k8s" | "kafka";
  title: string;
  sshSessionId?: number;
  remotePath?: string;
  dockerSocket?: string;
  dockerContainerId?: string;
  k8sProfileId?: string;
  k8sNamespace?: string;
  k8sPod?: string;
  k8sContainer?: string;
  kafkaProfileId?: string;
  kafkaTopic?: string;
}

export type IncidentEvidenceKind =
  | "terminal"
  | "api"
  | "grpc"
  | "sql"
  | "explain"
  | "log"
  | "rdpScreenshot"
  | "netdiag"
  | "redis"
  | "kafka"
  | "mqtt"
  | "k8s"
  | "s3"
  | "mongodb"
  | "vectordb"
  | "note";

export interface IncidentEvidenceItem {
  id: string;
  timestampMs: number;
  kind: IncidentEvidenceKind;
  title: string;
  sourceLabel: string;
  content: string;
  imageDataUrl?: string;
  tags?: string[];
}

export interface IncidentReportDocument {
  title: string;
  severity: "SEV-1" | "SEV-2" | "SEV-3" | "SEV-4";
  owner: string;
  summary: string;
  rootCause: string;
  actionItems: string;
  createdAtMs: number;
  items: IncidentEvidenceItem[];
}
