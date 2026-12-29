import type {
  ApiStreamEventPayload,
  ConnectionProfile,
  RedisPubsubEventPayload,
  RedisSlowlogItem,
  RemoteDesktopEventPayload,
} from "../types";
import {
  callBackend,
  callBackendWithFallback,
  onBackendEvent,
} from "./transport";

export function createAiApiServicesBackendCommands() {
  return {
    // AI Assistant, API Streaming, VectorDB & Remote Desktop
    aiDraftQuery: (engine: string, schemaContext: string, prompt: string) =>
      callBackend<string>("ai_draft_query", { engine, schemaContext, prompt }),
    aiFetchModels: (provider: string, endpoint: string, apiKey?: string) =>
      callBackend<string[]>("ai_fetch_models", {
        provider,
        endpoint,
        apiKey: apiKey ?? null,
      }),
    aiProbeService: (provider: string, endpoint: string, apiKey?: string) =>
      callBackend<number>("ai_probe_service", {
        provider,
        endpoint,
        apiKey: apiKey ?? null,
      }),
    aiQueryBalance: (provider: string, endpoint: string, apiKey?: string) =>
      callBackend<string>("ai_query_balance", {
        provider,
        endpoint,
        apiKey: apiKey ?? null,
      }),
    aiAssistantChat: (params: {
      provider?: string;
      endpoint?: string;
      model?: string;
      apiKey?: string;
      systemPrompt: string;
      userPrompt: string;
    }) => callBackend<string>("ai_assistant_chat", params),
    aiEmbedText: (params: {
      provider?: string;
      endpoint?: string;
      model?: string;
      apiKey?: string;
      input: string;
      dimensions?: number | null;
    }) =>
      callBackend<number[]>("ai_embed_text", {
        provider: params.provider ?? null,
        endpoint: params.endpoint ?? null,
        model: params.model ?? null,
        apiKey: params.apiKey ?? null,
        input: params.input,
        dimensions: params.dimensions ?? null,
      }),
    ai_embed_text: (params: {
      provider?: string;
      endpoint?: string;
      model?: string;
      apiKey?: string;
      input: string;
      dimensions?: number | null;
    }) =>
      callBackend<number[]>("ai_embed_text", {
        provider: params.provider ?? null,
        endpoint: params.endpoint ?? null,
        model: params.model ?? null,
        apiKey: params.apiKey ?? null,
        input: params.input,
        dimensions: params.dimensions ?? null,
      }),

    apiExecuteRequest: <T>(req: Record<string, unknown>) =>
      callBackendWithFallback<T>("api_execute_request", "api_send_request", {
        req,
      }),
    apiClearCookieJar: (cookieSessionId: string) =>
      callBackend<void>("api_clear_cookie_jar", { cookieSessionId }),
    apiSaveBinaryResponse: (cachedId: string, destPath: string) =>
      callBackend<void>("api_save_binary_response", { cachedId, destPath }),
    apiCancelRequest: (requestId: string) =>
      callBackend<boolean>("api_cancel_request", { requestId }),
    apiSseConnect: (
      streamId: string,
      url: string,
      headers: [string, string][],
      opts?: {
        insecureSkipVerify?: boolean;
        sshTunnelProfileId?: string | null;
        caPem?: string | null;
      }
    ) =>
      callBackend<void>("api_sse_connect", {
        streamId,
        url,
        headers,
        insecureSkipVerify: Boolean(opts?.insecureSkipVerify),
        sshTunnelProfileId: opts?.sshTunnelProfileId || null,
        caPem: opts?.caPem || null,
      }),
    apiSseDisconnect: (streamId: string) =>
      callBackend<void>("api_sse_disconnect", { streamId }),
    apiWsConnect: (params: {
      streamId: string;
      url: string;
      headers: [string, string][];
      subprotocols?: string[];
      caPem?: string;
      insecureSkipVerify?: boolean;
      sshTunnelProfileId?: string | null;
    }) =>
      callBackend<void>("api_ws_connect", {
        streamId: params.streamId,
        url: params.url,
        headers: params.headers,
        subprotocols: params.subprotocols ?? [],
        caPem: params.caPem ?? "",
        insecureSkipVerify: Boolean(params.insecureSkipVerify),
        sshTunnelProfileId: params.sshTunnelProfileId || null,
      }),
    apiWsSend: (
      streamIdOrParams:
        | string
        | {
            streamId: string;
            payload: string;
            encoding?: "utf8" | "base64" | "hex";
          },
      payload?: string,
      encoding: "utf8" | "base64" | "hex" = "utf8"
    ) =>
      typeof streamIdOrParams === "string"
        ? callBackend<void>("api_ws_send", {
            streamId: streamIdOrParams,
            payload: payload ?? "",
            encoding,
          })
        : callBackend<void>("api_ws_send", {
            streamId: streamIdOrParams.streamId,
            payload: streamIdOrParams.payload,
            encoding: streamIdOrParams.encoding ?? "utf8",
          }),
    apiWsDisconnect: (streamId: string) =>
      callBackend<void>("api_ws_disconnect", { streamId }),
    apiE2eAssertSql: (profileId: string, sql: string) =>
      callBackend<string>("api_e2e_assert_sql", { profileId, sql }),
    apiE2eAssertRedis: (profileId: string, key: string) =>
      callBackend<{ exists: boolean; value: string | null }>(
        "api_e2e_assert_redis",
        { profileId, key }
      ),
    onApiStreamEvent: (cb: (ev: ApiStreamEventPayload) => void) =>
      onBackendEvent<ApiStreamEventPayload>("api_stream://event", cb),

    redisSlowlog: (sessionId: number, count = 64) =>
      callBackend<RedisSlowlogItem[]>("redis_slowlog", { sessionId, count }),
    redisPubsubStart: (
      subIdOrParams:
        | string
        | { subId: string; profileId: string; pattern: string },
      profileId?: string,
      pattern?: string
    ) =>
      typeof subIdOrParams === "string"
        ? callBackend<void>("redis_pubsub_start", {
            subId: subIdOrParams,
            profileId: profileId ?? "",
            pattern: pattern ?? "*",
          })
        : callBackend<void>("redis_pubsub_start", subIdOrParams),
    redisPubsubStop: (subId: string) =>
      callBackend<void>("redis_pubsub_stop", { subId }),
    onRedisPubsubMessage: (cb: (ev: RedisPubsubEventPayload) => void) =>
      onBackendEvent<RedisPubsubEventPayload>("redis_pubsub://message", cb),
    redisPublish: (sessionId: number, channel: string, message: string) =>
      callBackend<number>("redis_publish", { sessionId, channel, message }),

    kafkaDeleteGroup: (profile: ConnectionProfile, groupId: string) =>
      callBackend<void>("kafka_delete_group", {
        profile,
        profileId: profile.id,
        groupId,
      }),
    kafkaResetGroupOffsets: (params: {
      profile: ConnectionProfile;
      groupId: string;
      topic: string;
      partitions?: number[] | null;
      mode: "earliest" | "latest" | "offset" | "timestamp";
      value?: string | number | null;
    }) =>
      callBackend<void>("kafka_reset_group_offsets", {
        profile: params.profile,
        profileId: params.profile.id,
        groupId: params.groupId,
        topic: params.topic,
        partitions: params.partitions ?? null,
        mode: params.mode,
        value: params.value != null ? String(params.value) : null,
      }),
    kafkaAlterTopicConfigs: (
      profileOrParams:
        | ConnectionProfile
        | {
            profile: ConnectionProfile;
            topic: string;
            configs: Record<string, string> | [string, string][];
          },
      topicArg?: string,
      configsArg?: Record<string, string> | [string, string][]
    ) => {
      const isParams = "profile" in profileOrParams;
      const profile = isParams ? profileOrParams.profile : profileOrParams;
      const topic = isParams ? profileOrParams.topic : topicArg ?? "";
      const configs = isParams ? profileOrParams.configs : configsArg ?? {};
      return callBackend<void>("kafka_alter_topic_configs", {
        profile,
        profileId: profile.id,
        topic,
        configs,
      });
    },
    kafkaCreatePartitions: (
      profileOrParams:
        | ConnectionProfile
        | {
            profile: ConnectionProfile;
            topic: string;
            totalPartitions: number;
          },
      topicArg?: string,
      totalPartitionsArg?: number
    ) => {
      const isParams = "profile" in profileOrParams;
      const profile = isParams ? profileOrParams.profile : profileOrParams;
      const topic = isParams ? profileOrParams.topic : topicArg ?? "";
      const totalPartitions = isParams
        ? profileOrParams.totalPartitions
        : totalPartitionsArg ?? 1;
      return callBackend<void>("kafka_create_partitions", {
        profile,
        profileId: profile.id,
        topic,
        totalPartitions,
      });
    },
    vdbDescribeCollection: (profileId: string, collection: string) =>
      callBackend<Record<string, unknown>>("vdb_describe_collection", {
        profileId,
        collection,
      }),
    vdbInsertEntities: (
      profileId: string,
      collection: string,
      payloadJson: string
    ) =>
      callBackend<number>("vdb_insert_entities", {
        profileId,
        collection,
        payloadJson,
      }),
    vdbDeleteEntities: (
      profileId: string,
      collection: string,
      ids: string[]
    ) =>
      callBackend<number>("vdb_delete_entities", {
        profileId,
        collection,
        ids,
      }),
    vdbCollectionMemory: (
      profileId: string,
      collection: string,
      action: "load" | "release"
    ) =>
      callBackend<void>("vdb_collection_memory", {
        profileId,
        collection,
        action,
      }),

    onRemoteDesktopEvent: (cb: (ev: RemoteDesktopEventPayload) => void) =>
      onBackendEvent<RemoteDesktopEventPayload>("remote_desktop://event", cb),
    rdpConnect: (profileId: string, passwordOverride?: string) =>
      callBackend<number>("rdp_connect", {
        profileId,
        passwordOverride: passwordOverride ?? null,
      }),
    rdpConfirmCert: (sessionId: number, fingerprint: string) =>
      callBackend<void>("rdp_confirm_cert", { sessionId, fingerprint }),
    rdpInput: (params: {
      sessionId: number;
      kind: number;
      flags: number;
      code: number;
      x: number;
      y: number;
      delta: number;
    }) => callBackend<void>("rdp_input", params),
    rdpClipboardSend: (sessionId: number, text: string, paste = false) =>
      callBackend<void>("rdp_clipboard_send", { sessionId, text, paste }),
    rdpClipboardSendFiles: (
      sessionId: number,
      paths: string[],
      paste = true
    ) =>
      callBackend<void>("rdp_clipboard_send_files", {
        sessionId,
        paths,
        paste,
      }),
    rdp_clipboard_send_files: (params: {
      sessionId: number;
      paths: string[];
      paste?: boolean;
    }) =>
      callBackend<void>("rdp_clipboard_send_files", {
        sessionId: params.sessionId,
        paths: params.paths,
        paste: params.paste ?? true,
      }),
    onRdpFilesReceived: (
      cb: (ev: { sessionId?: number; dirPath: string; files?: string[] }) => void
    ) => onBackendEvent("rdp:files-received", cb),
    onMqttDisconnected: (
      cb: (ev: { sessionId: number; reason?: string }) => void
    ) => onBackendEvent("mqtt:disconnected", cb),
    rdpResize: (
      sessionId: number,
      width: number,
      height: number,
      scale = 100
    ) => callBackend<boolean>("rdp_resize", { sessionId, width, height, scale }),
    rdpDisconnect: (sessionId: number) =>
      callBackend<void>("rdp_disconnect", { sessionId }),
    rdpOpenSystemClient: (profileId: string) =>
      callBackend<void>("rdp_open_system_client", { profileId }),
    vncClipboardSend: (sessionId: number, text: string) =>
      callBackend<void>("vnc_clipboard_send", { sessionId, text }),
  };
}
