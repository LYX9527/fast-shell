import type {
  GrpcInvokeResponse,
  GrpcServiceDescriptor,
  K8sContextInfo,
  K8sPortForwardItem,
  K8sResourceItem,
  K8sTunnelSpec,
  S3BucketItem,
  S3ListObjectsResult,
  S3ObjectPreviewResult,
} from "./types";

type CallBackendFn = <T>(
  cmd: string,
  args?: Record<string, unknown>
) => Promise<T>;

export function createTier3CloudCommands(callBackend: CallBackendFn) {
  // Kubernetes & k8s:// Tunnel
  const k8s_list_contexts = (params: { kubeconfigPath?: string | null }) =>
    callBackend<K8sContextInfo[]>("k8s_list_contexts", {
      kubeconfigPath: params.kubeconfigPath ?? null,
    });
  const k8s_list_resources = (params: {
    profileId: string;
    kind: string;
    namespace?: string | null;
  }) =>
    callBackend<K8sResourceItem[]>("k8s_list_resources", {
      profileId: params.profileId,
      kind: params.kind,
      namespace: params.namespace ?? null,
    });
  const k8s_pod_logs = (params: {
    profileId: string;
    namespace: string;
    pod: string;
    container?: string | null;
    tailLines?: number | null;
  }) =>
    callBackend<string>("k8s_pod_logs", {
      profileId: params.profileId,
      namespace: params.namespace,
      pod: params.pod,
      container: params.container ?? null,
      tailLines: params.tailLines ?? 250,
    });
  const k8s_get_manifest = (params: {
    profileId: string;
    kind: string;
    namespace: string;
    name: string;
  }) => callBackend<string>("k8s_get_manifest", params);
  const k8s_apply_manifest = (params: {
    profileId: string;
    kind: string;
    namespace: string;
    name: string;
    manifestJson: string;
    dryRun?: boolean;
    force?: boolean;
  }) =>
    callBackend<string>("k8s_apply_manifest", {
      profileId: params.profileId,
      kind: params.kind,
      namespace: params.namespace,
      name: params.name,
      manifestJson: params.manifestJson,
      dryRun: params.dryRun ?? false,
      force: params.force ?? false,
    });
  const k8s_restart_deployment = (params: {
    profileId: string;
    namespace: string;
    name: string;
  }) => callBackend<string>("k8s_restart_deployment", params);
  const k8s_delete_pod = (params: {
    profileId: string;
    namespace: string;
    name: string;
  }) => callBackend<string>("k8s_delete_pod", params);
  const k8s_exec_command = (params: {
    profileId: string;
    namespace: string;
    pod: string;
    container?: string | null;
    command: string;
  }) =>
    callBackend<string>("k8s_exec_command", {
      profileId: params.profileId,
      namespace: params.namespace,
      pod: params.pod,
      container: params.container ?? null,
      command: params.command,
    });
  const k8s_start_port_forward = (params: {
    profileId: string;
    namespace: string;
    targetKind: string;
    targetName: string;
    remotePort: number;
    localPort?: number | null;
  }) =>
    callBackend<K8sPortForwardItem>("k8s_start_port_forward", {
      profileId: params.profileId,
      namespace: params.namespace,
      targetKind: params.targetKind,
      targetName: params.targetName,
      remotePort: params.remotePort,
      localPort: params.localPort ?? 0,
    });
  const k8s_stop_port_forward = (params: { forwardId: string }) =>
    callBackend<void>("k8s_stop_port_forward", params);
  const k8s_list_port_forwards = () =>
    callBackend<K8sPortForwardItem[]>("k8s_list_port_forwards");

  // gRPC
  const grpc_reflect_services = (params: {
    endpoint: string;
    tlsMode?: string | null;
    caPem?: string | null;
    metadata?: [string, string][] | Record<string, string> | null;
    sshTunnelProfileId?: string | null;
    k8sTunnelSpec?: K8sTunnelSpec | string | null;
    protoText?: string | null;
  }) =>
    callBackend<GrpcServiceDescriptor[]>("grpc_reflect_services", {
      endpoint: params.endpoint,
      tlsMode: params.tlsMode ?? "plain",
      caPem: params.caPem ?? null,
      metadata: params.metadata ?? null,
      sshTunnelProfileId: params.sshTunnelProfileId ?? null,
      k8sTunnelSpec: params.k8sTunnelSpec ?? null,
      protoText: params.protoText ?? null,
    });
  const grpc_invoke = (params: { params: Record<string, unknown> }) =>
    callBackend<GrpcInvokeResponse>("grpc_invoke", params);

  // S3 / OSS Object Storage
  const s3_list_buckets = (params: { profileId: string }) =>
    callBackend<S3BucketItem[]>("s3_list_buckets", params);
  const s3_list_objects = (params: {
    profileId: string;
    bucket: string;
    prefix?: string | null;
    continuationToken?: string | null;
  }) =>
    callBackend<S3ListObjectsResult>("s3_list_objects", {
      profileId: params.profileId,
      bucket: params.bucket,
      prefix: params.prefix ?? "",
      continuationToken: params.continuationToken ?? null,
    });
  const s3_get_object_preview = (params: {
    profileId: string;
    bucket: string;
    key: string;
  }) => callBackend<S3ObjectPreviewResult>("s3_get_object_preview", params);
  const s3_put_object = (params: {
    profileId: string;
    bucket: string;
    key: string;
    localPath?: string | null;
    inlineText?: string | null;
    contentType?: string | null;
  }) =>
    callBackend<void>("s3_put_object", {
      profileId: params.profileId,
      bucket: params.bucket,
      key: params.key,
      localPath: params.localPath ?? null,
      inlineText: params.inlineText ?? null,
      contentType: params.contentType ?? null,
    });
  const s3_download_object = (params: {
    profileId: string;
    bucket: string;
    key: string;
    localPath: string;
  }) => callBackend<void>("s3_download_object", params);
  const s3_delete_objects = (params: {
    profileId: string;
    bucket: string;
    keys: string[];
  }) => callBackend<number>("s3_delete_objects", params);
  const s3_presign_url = (params: {
    profileId: string;
    bucket: string;
    key: string;
    method?: "GET" | "PUT" | string;
    expiresSeconds?: number;
  }) =>
    callBackend<string>("s3_presign_url", {
      profileId: params.profileId,
      bucket: params.bucket,
      key: params.key,
      method: params.method ?? "GET",
      expiresSeconds: params.expiresSeconds ?? 3600,
    });
  const s3_transfer_from_sftp = (params: {
    sshSessionId: number;
    remotePath: string;
    s3ProfileId: string;
    bucket: string;
    key: string;
  }) => callBackend<number>("s3_transfer_from_sftp", params);

  // Redis Prefix Batch & Key Rename
  const redis_prefix_stats_and_batch = <T = Record<string, unknown>>(params: {
    sessionId: number;
    prefix: string;
    action: "stats" | "batchttl" | "batchunlink" | "export" | string;
    ttlSeconds?: number | null;
    sampleLimit?: number | null;
    outputPath?: string | null;
  }) =>
    callBackend<T>("redis_prefix_stats_and_batch", {
      sessionId: params.sessionId,
      prefix: params.prefix,
      action: params.action,
      ttlSeconds: params.ttlSeconds ?? null,
      sampleLimit: params.sampleLimit ?? null,
      outputPath: params.outputPath ?? null,
    });
  const redis_rename_key = (params: {
    sessionId: number;
    key: string;
    newKey: string;
    overwrite?: boolean;
  }) =>
    callBackend<void>("redis_rename_key", {
      sessionId: params.sessionId,
      key: params.key,
      newKey: params.newKey,
      overwrite: params.overwrite ?? false,
    });

  // Incident Postmortem Report
  const export_incident_report = (params: {
    outputPath: string;
    format: "markdown" | "html" | string;
    redactSecrets: boolean;
    reportJson: string;
  }) => callBackend<string>("export_incident_report", params);

  return {
    k8s_list_contexts,
    k8sListContexts: k8s_list_contexts,
    k8s_list_resources,
    k8sListResources: k8s_list_resources,
    k8s_pod_logs,
    k8sPodLogs: k8s_pod_logs,
    k8s_get_manifest,
    k8sGetManifest: k8s_get_manifest,
    k8s_apply_manifest,
    k8sApplyManifest: k8s_apply_manifest,
    k8s_restart_deployment,
    k8sRestartDeployment: k8s_restart_deployment,
    k8s_delete_pod,
    k8sDeletePod: k8s_delete_pod,
    k8s_exec_command,
    k8sExecCommand: k8s_exec_command,
    k8s_start_port_forward,
    k8sStartPortForward: k8s_start_port_forward,
    k8s_stop_port_forward,
    k8sStopPortForward: k8s_stop_port_forward,
    k8s_list_port_forwards,
    k8sListPortForwards: k8s_list_port_forwards,
    grpc_reflect_services,
    grpcReflectServices: grpc_reflect_services,
    grpc_invoke,
    grpcInvoke: grpc_invoke,
    s3_list_buckets,
    s3ListBuckets: s3_list_buckets,
    s3_list_objects,
    s3ListObjects: s3_list_objects,
    s3_get_object_preview,
    s3GetObjectPreview: s3_get_object_preview,
    s3_put_object,
    s3PutObject: s3_put_object,
    s3_download_object,
    s3DownloadObject: s3_download_object,
    s3_delete_objects,
    s3DeleteObjects: s3_delete_objects,
    s3_presign_url,
    s3PresignUrl: s3_presign_url,
    s3_transfer_from_sftp,
    s3TransferFromSftp: s3_transfer_from_sftp,
    redis_prefix_stats_and_batch,
    redisPrefixStatsAndBatch: redis_prefix_stats_and_batch,
    redis_rename_key,
    redisRenameKey: redis_rename_key,
    export_incident_report,
    exportIncidentReport: export_incident_report,
  };
}
