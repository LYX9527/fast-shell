import React, { useEffect, useMemo, useRef, useState } from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { readText, writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  Code2,
  Copy,
  FileUp,
  KeyRound,
  LockOpen,
  MoreHorizontal,
  Play,
  Plus,
  SlidersHorizontal,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { ApiCollectionModel, ApiEnvironmentModel, ApiLibraryState, ApiRequestModel } from "../../types";
import {
  WorkbenchConfirmAlert,
  WorkbenchDropdown,
  WorkbenchMenuButton,
} from "../WorkbenchChrome";
import { pinIncidentEvidence } from "../incident/incidentPinboardStore";
import {
  inferApiEnvTier,
  isProdApiWriteMethod,
  workbenchSplitContextStore,
} from "../workbench/envContextHelpers";
import {
  ApiCodeSnippetModal,
  ApiPreRequestOAuthModal,
  ApiResponseDiffAndAiModal,
  mergeCollectionIncremental,
} from "./ApiCodeSnippetAndDiffModals";
import { ApiCollectionAndEnvModals } from "./ApiCollectionAndEnvModals";
import { ApiCollectionRunnerModal } from "./ApiCollectionRunnerModal";
import { ApiImportAndSaveModals } from "./ApiImportAndSaveModals";
import { ApiRequestSectionEditors } from "./ApiKeyValueEditors";
import { ApiLibrarySidebar } from "./ApiLibrarySidebar";
import {
  type ApiRequestSection,
  type ApiResponseData,
  type ApiWorkbenchPaneProps,
  baseApiUrlIsBlank,
  buildApiCurlString,
  buildAutomaticHeaders,
  type CollectionModalState,
  type ConfirmRemovalState,
  type CredentialModalState,
  dispatchOpenNetDiag,
  executeApiRequest,
  hasEffectiveApiRequestBody,
  isSensitiveHeaderName,
  mergeUrlIntoQueryRows,
  normalizeApiRequestUrlAndQuery,
  parseApiPasteText,
  parseDiagTargetFromUrl,
  type PastePreviewModel,
  type PasteSheetState,
  resolveInheritedAuth,
  resolveSyncEnvVars,
  type SaveModalState,
} from "./apiModels";
import { ApiOAuthPkceModal } from "./ApiOAuthPkceModal";
import { ApiResponsePanel } from "./ApiResponsePanel";
import { ApiStreamingPane } from "./ApiStreamingPane";
import { GrpcWorkbenchPane } from "./grpc/GrpcWorkbenchPane";

const HTTP_METHODS = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"];
const REQ_SECTIONS = [
  ["query", "参数"],
  ["headers", "请求头"],
  ["auth", "认证"],
  ["body", "请求体"],
  ["rules", "断言"],
  ["options", "选项"],
] as const;

export const ApiWorkbenchPane: React.FC<ApiWorkbenchPaneProps> = ({
  request,
  library,
  sshProfiles = [],
  profiles = [],
  onUpdateRequest: rawOnUpdateRequest,
  onDirtyChange,
  onOpenRequestInTab,
  onUpdateLibrary,
  onRunningChange,
  onCrossPaneFilterSql,
  onCrossPaneLocateRedis,
  onToast,
}) => {
  const { t } = useI18n();
  const [showLibrary, setShowLibrary] = useState(true);
  const [protocolMode, setProtocolMode] = useState<"http" | "ws" | "sse" | "grpc">(
    request.protocolMode || "http"
  );
  const onUpdateRequest = (next: ApiRequestModel) => {
    rawOnUpdateRequest(next);
    onDirtyChange?.(true);
  };
  const [section, setSection] = useState<ApiRequestSection>(
    request.bodyKind === "none" ? "query" : "body"
  );
  const [showAutoHeaders, setShowAutoHeaders] = useState(true);
  const [requestFraction, setRequestFraction] = useState(0.5);
  const [bodyFormatErr, setBodyFormatErr] = useState<string | null>(null);

  const [running, setRunning] = useState(false);
  const inflightReqIdRef = useRef<string | null>(null);
  const [response, setResponse] = useState<ApiResponseData | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const [sessionVars, setSessionVars] = useState<Record<string, string>>({});

  const [pasteSheet, setPasteSheet] = useState<PasteSheetState | null>(null);
  const [saveModal, setSaveModal] = useState<SaveModalState | null>(null);
  const [collectionModal, setCollectionModal] = useState<CollectionModalState | null>(null);
  const [credentialModal, setCredentialModal] = useState<CredentialModalState | null>(null);
  const [oauthOpen, setOauthOpen] = useState(false);
  const [preOauthOpen, setPreOauthOpen] = useState(false);
  const [codeSnippetOpen, setCodeSnippetOpen] = useState(false);
  const [diffOrAiMode, setDiffOrAiMode] = useState<"diff" | "ai" | null>(null);
  const [pendingCurlOverwrite, setPendingCurlOverwrite] =
    useState<ApiRequestModel | null>(null);
  const [runnerCollectionId, setRunnerCollectionId] = useState<string | null>(null);

  const [envModal, setEnvModal] = useState(false);
  const [envSelectedId, setEnvSelectedId] = useState<string>("");
  const [envDraft, setEnvDraft] = useState<ApiEnvironmentModel>({
    id: `env-${Date.now()}`,
    name: "",
    variables: [],
  });
  const [envPendingSecrets, setEnvPendingSecrets] = useState<Record<string, string>>({});
  const [envFailure, setEnvFailure] = useState<string | null>(null);
  const [confirmRemoval, setConfirmRemoval] = useState<ConfirmRemovalState | null>(null);
  const [reqCtxMenu, setReqCtxMenu] = useState<{ x: number; y: number; req: ApiRequestModel } | null>(null);
  const [ctxMenu, setCtxMenu] = useState<{ x: number; y: number; text: string } | null>(null);
  const [prodConfirmAction, setProdConfirmAction] = useState<
    | { kind: "send" }
    | { kind: "runner"; collectionId: string }
    | null
  >(null);

  const activeEnv = useMemo(
    () => library.environments.find((e) => e.id === request.environmentId) || null,
    [library.environments, request.environmentId]
  );
  const isProdEnv = useMemo(
    () => inferApiEnvTier(activeEnv) === "prod",
    [activeEnv]
  );
  const hasEffectiveBody = useMemo(
    () => hasEffectiveApiRequestBody(request),
    [request]
  );
  const automaticHeaders = useMemo(
    () => buildAutomaticHeaders(request.bodyKind, t, hasEffectiveBody),
    [request.bodyKind, t, hasEffectiveBody]
  );

  // When opening or switching to an existing request whose `query` rows are not yet reflected in `url`
  // (or vice versa), normalize synchronously without marking the tab dirty.
  useEffect(() => {
    const normalized = normalizeApiRequestUrlAndQuery(request);
    if (
      normalized.url !== request.url ||
      normalized.query !== request.query
    ) {
      rawOnUpdateRequest(normalized);
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [request.id]);

  const applyExtractedVariablesToLibrary = (
    baseLib: ApiLibraryState,
    envId: string | null,
    extracted: Record<string, string>
  ): ApiLibraryState => {
    const entries = Object.entries(extracted);
    if (entries.length === 0) return baseLib;
    setSessionVars((prev) => ({ ...prev, ...extracted }));
    if (!envId) return baseLib;
    return {
      ...baseLib,
      environments: baseLib.environments.map((env) => {
        if (env.id !== envId) return env;
        const nextVars = [...env.variables];
        for (const [varKey, varVal] of entries) {
          const idx = nextVars.findIndex((v) => v.key.trim() === varKey);
          if (idx >= 0 && !nextVars[idx].secret) {
            nextVars[idx] = { ...nextVars[idx], value: varVal, enabled: true };
          } else if (idx < 0) {
            nextVars.push({
              id: `v-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`,
              enabled: true,
              key: varKey,
              value: varVal,
              secret: false,
            });
          }
        }
        return { ...env, variables: nextVars };
      }),
    };
  };

  const sendRequest = async (prodVerified = false) => {
    if (running) {
      const reqId = inflightReqIdRef.current;
      inflightReqIdRef.current = null;
      if (reqId) await Backend.apiCancelRequest(reqId).catch(() => {});
      setRunning(false);
      onRunningChange?.(false);
      setNotice(t("已取消请求"));
      return;
    }
    if (baseApiUrlIsBlank(request.url)) return;
    const effectiveMethod =
      request.bodyKind === "graphql" ? "POST" : request.method;
    if (isProdEnv && !prodVerified && isProdApiWriteMethod(effectiveMethod)) {
      setProdConfirmAction({ kind: "send" });
      return;
    }
    const reqId = `req-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
    inflightReqIdRef.current = reqId;
    setRunning(true);
    onRunningChange?.(true);
    setNotice(null);
    try {
      const { response: nextRes, finalUrl } = await executeApiRequest(
        request,
        activeEnv,
        t,
        { requestId: reqId, collections: library.collections, extraVars: sessionVars }
      );
      if (inflightReqIdRef.current !== reqId) return;
      setResponse(nextRes);

      // Record split-pane troubleshooting digest & emit terminal visual bookmark!
      let urlPath = finalUrl;
      try {
        const u = new URL(finalUrl);
        urlPath = `${u.pathname}${u.search}`;
      } catch {
        // keep raw
      }
      const d = new Date();
      const pad = (n: number) => String(n).padStart(2, "0");
      const timeLabel = `${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(
        d.getSeconds()
      )}`;
      window.dispatchEvent(
        new CustomEvent("fastshell:terminal-bookmark", {
          detail: {
            timeLabel,
            method: effectiveMethod,
            path: urlPath,
            status: nextRes.status,
            elapsedMs: nextRes.elapsedMs,
          },
        })
      );
      workbenchSplitContextStore.recordApiExchange({
        method: effectiveMethod,
        url: finalUrl,
        status: nextRes.status,
        elapsedMs: nextRes.elapsedMs,
        requestBodyExcerpt: request.body || "",
        responseBodyExcerpt: nextRes.body || "",
        updatedAt: Date.now(),
      });
      const MAX_HISTORY_RESP_CHARS = 256 * 1024;
      const rawRespBody = nextRes.isBinary ? "" : nextRes.body || "";
      const nextHistory = [
        {
          id: `hist-${Date.now()}`,
          method: request.bodyKind === "graphql" ? "POST" : request.method,
          url: finalUrl,
          name: request.name || finalUrl,
          status: nextRes.status,
          responseStatus: nextRes.status,
          responseStatusText: nextRes.statusText || "",
          elapsedMs: nextRes.elapsedMs,
          timestamp: Date.now(),
          responseBody: rawRespBody.slice(0, MAX_HISTORY_RESP_CHARS),
          responseTruncated:
            rawRespBody.length > MAX_HISTORY_RESP_CHARS ||
            Boolean(nextRes.truncatedPreview),
          snapshot: { ...request },
        },
        ...library.history,
      ].slice(0, 120);
      onUpdateLibrary(
        applyExtractedVariablesToLibrary(
          { ...library, history: nextHistory },
          request.environmentId || null,
          nextRes.extractedVars
        )
      );
    } catch (e) {
      if (inflightReqIdRef.current === reqId) setNotice(String(e));
    } finally {
      if (inflightReqIdRef.current === reqId) {
        inflightReqIdRef.current = null;
        setRunning(false);
        onRunningChange?.(false);
      }
    }
  };

  const parsePasteInput = async (rawText: string, fromFile = false) => {
    const trimmed = rawText.trim();
    if (!trimmed) return;
    try {
      const preview = await parseApiPasteText(
        trimmed,
        t,
        request.sshTunnelProfileId || undefined
      );
      setPasteSheet({
        fromFile,
        text: "",
        preview,
        revealHeaders: false,
        keepSensitiveHeaders: !preview.hasSensitiveHeaders,
        failure: null,
      });
    } catch (e) {
      setPasteSheet((prev) =>
        prev
          ? { ...prev, failure: String(e) }
          : {
              fromFile,
              text: rawText,
              preview: null,
              revealHeaders: false,
              keepSensitiveHeaders: false,
              failure: String(e),
            }
      );
    }
  };

  const applySinglePastedRequest = (r: ApiRequestModel) => {
    const normalized = normalizeApiRequestUrlAndQuery(r);
    const merged: ApiRequestModel = {
      ...request,
      method: normalized.method,
      url: normalized.url,
      query: normalized.query,
      headers: normalized.headers,
      form: normalized.form,
      bodyKind: normalized.bodyKind,
      body: normalized.body,
      timeoutSec: normalized.timeoutSec,
    };
    onUpdateRequest(merged);
    setSection(
      merged.bodyKind !== "none"
        ? "body"
        : merged.query.length > 0
        ? "query"
        : "headers"
    );
    onToast(t("已导入 API 请求"));
  };

  const acceptPastePreview = (preview: PastePreviewModel, keepSensitiveHeaders: boolean) => {
    const stripFolderHeaders = (col: ApiCollectionModel): ApiCollectionModel => ({
      ...col,
      requests: keepSensitiveHeaders
        ? col.requests
        : col.requests.map((r) => ({
            ...r,
            headers: r.headers.filter((h) => !isSensitiveHeaderName(h.key)),
          })),
      folders: col.folders.map(stripFolderHeaders),
    });

    const cleanedReqs = keepSensitiveHeaders
      ? preview.requests
      : preview.requests.map((r) => ({
          ...r,
          headers: r.headers.filter((h) => !isSensitiveHeaderName(h.key)),
        }));
    if (preview.isCollection) {
      const newCol: ApiCollectionModel = preview.rootCollection
        ? stripFolderHeaders(preview.rootCollection)
        : {
            id: `col-${Date.now()}`,
            name: preview.collectionName,
            auth: {
              kind: "none",
              username: "",
              key: "X-API-Key",
              inQuery: false,
              secretId: null,
            },
            requests: cleanedReqs,
            folders: [],
          };
      const nextEnvs = preview.suggestedEnvironment
        ? [...library.environments, preview.suggestedEnvironment]
        : library.environments;
      onUpdateLibrary({
        ...library,
        collections: mergeCollectionIncremental(library.collections, newCol),
        environments: nextEnvs,
      });
      if (cleanedReqs[0]) onOpenRequestInTab(cleanedReqs[0]);
      onToast(t("已导入 API 集合"));
    } else if (cleanedReqs[0]) {
      const r = cleanedReqs[0];
      if (request.url.trim() || request.body.trim()) {
        setPendingCurlOverwrite(r);
      } else {
        applySinglePastedRequest(r);
      }
    }
    setPasteSheet(null);
  };

  const openEnvModal = (initialEnvId?: string | null) => {
    const found =
      (initialEnvId && library.environments.find((e) => e.id === initialEnvId)) || null;
    setEnvSelectedId(found ? found.id : "");
    setEnvDraft(
      found
        ? { ...found, variables: found.variables.map((v) => ({ ...v })) }
        : {
            id: `env-${Date.now()}`,
            name: "",
            variables: [
              {
                id: `v-${Date.now()}`,
                enabled: true,
                key: "base_url",
                value: "https://api.example.com",
                secret: false,
              },
            ],
          }
    );
    setEnvPendingSecrets({});
    setEnvFailure(null);
    setEnvModal(true);
  };

  return (
    <div
      style={{ display: "flex", flex: 1, minWidth: 0, minHeight: 0, background: "var(--fs-surface)" }}
      onClick={() => {
        setCtxMenu(null);
        setReqCtxMenu(null);
      }}
    >
      <ApiLibrarySidebar
        showLibrary={showLibrary}
        request={request}
        library={library}
        reqCtxMenu={reqCtxMenu}
        onSetReqCtxMenu={setReqCtxMenu}
        onOpenRequestInTab={onOpenRequestInTab}
        onOpenCollectionModal={setCollectionModal}
        onOpenRunnerModal={(colId) => {
          if (isProdEnv) {
            setProdConfirmAction({ kind: "runner", collectionId: colId });
          } else {
            setRunnerCollectionId(colId);
          }
        }}
        onConfirmRemoval={setConfirmRemoval}
        onToast={onToast}
      />

      <div style={{ flex: 1, minWidth: 0, minHeight: 0, display: "flex", flexDirection: "column" }}>
        <div
          style={{
            height: 37,
            minHeight: 37,
            padding: "0 9px",
            borderBottom: "1px solid var(--fs-track)",
            display: "flex",
            alignItems: "center",
            gap: 6,
          }}
        >
          <button className="fs-btn compact" onClick={() => setShowLibrary((v) => !v)}>
            {t("集合")}
          </button>
          <button
            className="fs-btn compact"
            onClick={async () => {
              const clip = await readText().catch(() => "");
              setPasteSheet({
                fromFile: false,
                text: clip || "",
                preview: null,
                revealHeaders: false,
                keepSensitiveHeaders: false,
                failure: null,
              });
            }}
          >
            {t("粘贴导入")}
          </button>
          <button
            className="fs-btn compact"
            onClick={() => {
              const targetColId =
                library.collections[0]?.id || "col-default";
              if (isProdEnv) {
                setProdConfirmAction({
                  kind: "runner",
                  collectionId: targetColId,
                });
              } else {
                setRunnerCollectionId(targetColId);
              }
            }}
          >
            <Play size={11} /> {t("运行集合…")}
          </button>
          <div style={{ flex: 1 }} />

          {library.environments.length > 0 && (
            <WorkbenchDropdown
              ariaLabel={t("请求环境")}
              compact
              width={126}
              value={request.environmentId || ""}
              onChange={(val) => onUpdateRequest({ ...request, environmentId: val || null })}
              choices={[
                { value: "", label: t("无环境") },
                ...library.environments.map((env) => ({ value: env.id, label: env.name })),
              ]}
            />
          )}

          <WorkbenchDropdown
            ariaLabel={t("协议")}
            compact
            width={124}
            value={protocolMode}
            onChange={(v) => {
              const nextMode = v as "http" | "ws" | "sse" | "grpc";
              setProtocolMode(nextMode);
              onUpdateRequest({ ...request, protocolMode: nextMode });
            }}
            choices={[
              { value: "http", label: "HTTP" },
              { value: "grpc", label: "gRPC" },
              { value: "ws", label: "WebSocket" },
              { value: "sse", label: "SSE" },
            ]}
          />

          <WorkbenchMenuButton
            ariaLabel={t("更多操作")}
            align="right"
            className="fs-btn compact"
            style={{ width: 26, padding: 0, justifyContent: "center" }}
            items={[
              {
                label: t("运行集合…"),
                icon: <Play size={12} />,
                onClick: () => setRunnerCollectionId(library.collections[0]?.id || "col-default"),
              },
              {
                label: t("api.codeGenBtn"),
                icon: <Code2 size={12} />,
                onClick: () => setCodeSnippetOpen(true),
              },
              {
                label: t("api.oauthPreReqBtn"),
                icon: <KeyRound size={12} />,
                onClick: () => setPreOauthOpen(true),
              },
              {
                label: "OAuth 2.0 / PKCE…",
                icon: <KeyRound size={12} />,
                onClick: () => setOauthOpen(true),
              },
              {
                label: t("api.importOpenApi"),
                icon: <FileUp size={12} />,
                separatorBefore: true,
                onClick: async () => {
                  const p = await openFileDialog({
                    multiple: false,
                    filters: [
                      {
                        name: "OpenAPI / Swagger (JSON / YAML)",
                        extensions: ["json", "yaml", "yml"],
                      },
                    ],
                  });
                  if (typeof p === "string") {
                    const txt = await Backend.readLocalTextFile(p);
                    await parsePasteInput(txt, true);
                  }
                },
              },
              {
                label: t("导入 Postman 集合…"),
                icon: <FileUp size={12} />,
                onClick: async () => {
                  const p = await openFileDialog({
                    multiple: false,
                    filters: [{ name: "Postman JSON", extensions: ["json"] }],
                  });
                  if (typeof p === "string") {
                    const txt = await Backend.readLocalTextFile(p);
                    await parsePasteInput(txt, true);
                  }
                },
              },
              {
                label: t("复制脱敏 cURL"),
                icon: <Copy size={12} />,
                onClick: async () => {
                  const envVars = resolveSyncEnvVars(activeEnv, sessionVars);
                  const resolvedAuth =
                    request.auth.kind === "inherit"
                      ? resolveInheritedAuth(request.id, library.collections).auth
                      : request.auth;
                  await writeText(
                    buildApiCurlString(request, false, { envVars, resolvedAuth })
                  );
                  onToast(t("common.copied"));
                },
              },
              {
                label: t("复制含原始请求头的 cURL…"),
                icon: <Copy size={12} />,
                onClick: async () => {
                  const envVars = resolveSyncEnvVars(activeEnv, sessionVars);
                  const resolvedAuth =
                    request.auth.kind === "inherit"
                      ? resolveInheritedAuth(request.id, library.collections).auth
                      : request.auth;
                  await writeText(
                    buildApiCurlString(request, true, { envVars, resolvedAuth })
                  );
                  onToast(t("common.copied"));
                },
              },
              {
                label: t("复制为新请求"),
                icon: <Plus size={12} />,
                onClick: () =>
                  onOpenRequestInTab({
                    ...request,
                    id: `req-${Date.now()}`,
                    name: `${request.name || t("未命名请求")} ${t("副本")}`,
                  }),
              },
              {
                label: t("环境管理…"),
                icon: <SlidersHorizontal size={12} />,
                separatorBefore: true,
                onClick: () => openEnvModal(request.environmentId),
              },
            ]}
          >
            <MoreHorizontal size={13} />
          </WorkbenchMenuButton>
        </div>

        {protocolMode === "grpc" ? (
          <GrpcWorkbenchPane
            request={request}
            activeEnv={activeEnv}
            sessionVars={sessionVars}
            sshProfiles={sshProfiles}
            allProfiles={profiles}
            onUpdateRequest={onUpdateRequest}
            onApplyExtractedVars={(vars) =>
              onUpdateLibrary(
                applyExtractedVariablesToLibrary(
                  library,
                  request.environmentId || null,
                  vars
                )
              )
            }
            onToast={onToast}
          />
        ) : protocolMode === "ws" || protocolMode === "sse" ? (
          <ApiStreamingPane
            mode={protocolMode}
            onChangeMode={setProtocolMode}
            request={request}
            activeEnv={activeEnv}
            collections={library.collections}
            sessionVars={sessionVars}
            onUpdateRequest={onUpdateRequest}
            onToast={onToast}
          />
        ) : (
          <>
            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 6,
                padding: 8,
                borderBottom: "1px solid var(--fs-track)",
              }}
            >
              <WorkbenchDropdown
                ariaLabel="HTTP Method"
                width={94}
                disabled={request.bodyKind === "graphql"}
                value={request.bodyKind === "graphql" ? "POST" : request.method}
                onChange={(method) => onUpdateRequest({ ...request, method })}
                choices={HTTP_METHODS.map((m) => ({ value: m, label: m }))}
              />
              <input
                className="fs-input fs-mono"
                style={{ flex: 1 }}
                placeholder="https://api.example.com/v1/items"
                value={request.url}
                onChange={(e) => {
                  const nextUrl = e.target.value;
                  onUpdateRequest({
                    ...request,
                    url: nextUrl,
                    query: mergeUrlIntoQueryRows(nextUrl, request.query),
                  });
                }}
                onKeyDown={(e) => {
                  if ((e.metaKey || e.ctrlKey) && e.key === "Enter") void sendRequest();
                }}
              />
              {request.url.trim().toLowerCase().startsWith("http://") && (
                <span
                  title={t("明文 HTTP：请求和响应不会加密。")}
                  style={{ color: "var(--fs-warning)", display: "flex" }}
                >
                  <LockOpen size={14} />
                </span>
              )}
              <button
                className="fs-btn compact"
                title={t("复制脱敏 cURL")}
                onClick={async () => {
                  await writeText(buildApiCurlString(request, false));
                  onToast(t("common.copied"));
                }}
              >
                <Copy size={12} />
              </button>
              <button
                className="fs-btn compact"
                disabled={running}
                onClick={() =>
                  setSaveModal({
                    name: request.name || "",
                    collectionId: library.collections[0]?.id || "col-default",
                    environmentId: request.environmentId || "",
                  })
                }
              >
                {t("common.save")}
              </button>
              <button
                className={`fs-btn compact ${running ? "fs-btn-danger" : "fs-btn-primary"}`}
                disabled={!running && baseApiUrlIsBlank(request.url)}
                onClick={() => void sendRequest()}
              >
                {running ? t("取消") : t("发送")}
              </button>
            </div>

            <div style={{ flex: 1, minHeight: 0, display: "flex", flexDirection: "column" }}>
              <div
                style={{
                  flex: `0 0 ${Math.round(requestFraction * 100)}%`,
                  minHeight: 130,
                  display: "flex",
                  flexDirection: "column",
                  background: "var(--fs-listing)",
                  overflow: "hidden",
                }}
              >
                <div
                  style={{
                    display: "flex",
                    gap: 2,
                    padding: "4px 7px 3px",
                    background: "var(--fs-surface)",
                    borderBottom: "1px solid var(--fs-track)",
                  }}
                >
                  {REQ_SECTIONS.map(([id, labelKey]) => (
                    <button
                      key={id}
                      type="button"
                      className={`fs-pill ${section === id ? "active" : ""}`}
                      onClick={() => setSection(id)}
                    >
                      {t(labelKey)}
                    </button>
                  ))}
                </div>

                <div
                  style={{
                    flex: 1,
                    minHeight: 0,
                    overflowY: "auto",
                    padding: 9,
                    display: "flex",
                    flexDirection: "column",
                    gap: 7,
                  }}
                >
                  <ApiRequestSectionEditors
                    section={section}
                    request={request}
                    collections={library.collections}
                    sshProfiles={sshProfiles}
                    allProfiles={profiles}
                    automaticHeaders={automaticHeaders}
                    showAutoHeaders={showAutoHeaders}
                    onToggleAutoHeaders={() => setShowAutoHeaders((v) => !v)}
                    bodyFormatErr={bodyFormatErr}
                    onSetBodyFormatErr={setBodyFormatErr}
                    onUpdateRequest={onUpdateRequest}
                    onOpenRequestCredential={() =>
                      setCredentialModal({
                        target: "request",
                        secretId: request.auth.secretId || null,
                        value: "",
                        copied: false,
                        failure: null,
                      })
                    }
                    onOpenOAuthModal={() => setOauthOpen(true)}
                    onToast={onToast}
                  />
                </div>
              </div>

              <div
                className="fs-row-divider"
                onDoubleClick={() => setRequestFraction(0.5)}
                onMouseDown={(e) => {
                  const startY = e.clientY;
                  const startFrac = requestFraction;
                  const totalH =
                    e.currentTarget.parentElement?.getBoundingClientRect().height || 500;
                  const onMove = (ev: MouseEvent) => {
                    const delta = (ev.clientY - startY) / totalH;
                    setRequestFraction(Math.min(0.78, Math.max(0.22, startFrac + delta)));
                  };
                  const onUp = () => {
                    window.removeEventListener("mousemove", onMove);
                    window.removeEventListener("mouseup", onUp);
                  };
                  window.addEventListener("mousemove", onMove);
                  window.addEventListener("mouseup", onUp);
                }}
              />

              <ApiResponsePanel
                running={running}
                notice={notice}
                response={response}
                ctxMenu={ctxMenu}
                onSetCtxMenu={setCtxMenu}
                onCrossPaneFilterSql={onCrossPaneFilterSql}
                onCrossPaneLocateRedis={onCrossPaneLocateRedis}
                onOpenDiff={() => setDiffOrAiMode("diff")}
                onOpenAiDiag={() => setDiffOrAiMode("ai")}
                onOpenNetDiag={
                  (notice && notice !== t("已取消请求")) ||
                  Boolean(response && response.status >= 502 && response.status <= 504)
                    ? () => {
                        const target = parseDiagTargetFromUrl(
                          request.url,
                          resolveSyncEnvVars(activeEnv, sessionVars),
                          request.url.trim().toLowerCase().startsWith("http://")
                            ? 80
                            : 443,
                          !request.url.trim().toLowerCase().startsWith("http://")
                        );
                        if (target) {
                          dispatchOpenNetDiag({
                            host: target.host,
                            port: target.port,
                            mode: "tcpMatrix",
                          });
                        }
                      }
                    : undefined
                }
                onPinIncident={() => {
                  if (!response) return;
                  const title = `${request.method} ${request.url}`;
                  pinIncidentEvidence({
                    kind: "api",
                    title,
                    sourceLabel: `${response.status} (${response.elapsedMs} ms)`,
                    content: `Request: ${request.method} ${request.url}\n${
                      request.body ? `Body:\n${request.body.slice(0, 1200)}\n\n` : ""
                    }Response (${response.status}):\n${response.body.slice(0, 2500)}`,
                  });
                  onToast(t("inc.pinnedToast", title));
                }}
                onToast={onToast}
              />
            </div>
          </>
        )}
      </div>

      <ApiImportAndSaveModals
        request={request}
        library={library}
        pasteSheet={pasteSheet}
        setPasteSheet={setPasteSheet}
        saveModal={saveModal}
        setSaveModal={(next) => {
          setSaveModal(next);
          if (!next) onDirtyChange?.(false);
        }}
        onParsePasteInput={parsePasteInput}
        onAcceptPastePreview={acceptPastePreview}
        onUpdateRequest={(next) => {
          rawOnUpdateRequest(next);
          onDirtyChange?.(false);
        }}
        onUpdateLibrary={onUpdateLibrary}
        onToast={onToast}
      />

      <ApiCodeSnippetModal
        open={codeSnippetOpen}
        request={request}
        activeEnv={activeEnv}
        collections={library.collections}
        sessionVars={sessionVars}
        onClose={() => setCodeSnippetOpen(false)}
        onToast={onToast}
      />

      <ApiPreRequestOAuthModal
        open={preOauthOpen}
        requestId={request.id}
        config={request.preRequestAuth}
        onSave={(cfg) => onUpdateRequest({ ...request, preRequestAuth: cfg })}
        onClose={() => setPreOauthOpen(false)}
        onToast={onToast}
      />

      <ApiResponseDiffAndAiModal
        mode={diffOrAiMode}
        currentResponse={response}
        history={library.history}
        onClose={() => setDiffOrAiMode(null)}
      />

      {pendingCurlOverwrite && (
        <WorkbenchConfirmAlert
          title={t("api.confirmOverwriteCurlTitle")}
          message={t("api.confirmOverwriteCurlDesc")}
          confirmLabel={t("common.confirm")}
          danger
          onCancel={() => setPendingCurlOverwrite(null)}
          onConfirm={() => {
            const target = pendingCurlOverwrite;
            setPendingCurlOverwrite(null);
            applySinglePastedRequest(target);
          }}
        />
      )}

      <ApiCollectionAndEnvModals
        request={request}
        library={library}
        collectionModal={collectionModal}
        setCollectionModal={setCollectionModal}
        credentialModal={credentialModal}
        setCredentialModal={setCredentialModal}
        envModal={envModal}
        setEnvModal={setEnvModal}
        envSelectedId={envSelectedId}
        setEnvSelectedId={setEnvSelectedId}
        envDraft={envDraft}
        setEnvDraft={setEnvDraft}
        envPendingSecrets={envPendingSecrets}
        setEnvPendingSecrets={setEnvPendingSecrets}
        envFailure={envFailure}
        setEnvFailure={setEnvFailure}
        confirmRemoval={confirmRemoval}
        setConfirmRemoval={setConfirmRemoval}
        onUpdateRequest={onUpdateRequest}
        onUpdateLibrary={onUpdateLibrary}
        onToast={onToast}
      />

      <ApiOAuthPkceModal
        open={oauthOpen}
        onClose={() => setOauthOpen(false)}
        onTokenAcquired={async (accessToken) => {
          const secId = request.auth.secretId || `apisec-oauth-${Date.now()}`;
          await Backend.setApiSecret(secId, accessToken);
          onUpdateRequest({
            ...request,
            auth: { ...request.auth, kind: "bearer", secretId: secId },
          });
        }}
        onToast={onToast}
      />

      <ApiCollectionRunnerModal
        open={runnerCollectionId !== null}
        initialCollectionId={runnerCollectionId}
        initialEnvironmentId={request.environmentId}
        library={library}
        onClose={() => setRunnerCollectionId(null)}
        onApplyExtractedVars={(envId, vars) =>
          onUpdateLibrary(applyExtractedVariablesToLibrary(library, envId, vars))
        }
      />

      {prodConfirmAction && (
        <WorkbenchConfirmAlert
          title={t("env.prodWriteConfirmTitle")}
          message={t(
            "env.prodWriteConfirmDesc",
            prodConfirmAction.kind === "send"
              ? `${
                  request.bodyKind === "graphql" ? "POST" : request.method
                } ${request.url}`
              : t("运行集合…")
          )}
          confirmLabel={t("env.confirmExecuteProd")}
          danger
          onCancel={() => setProdConfirmAction(null)}
          onConfirm={() => {
            const act = prodConfirmAction;
            setProdConfirmAction(null);
            if (act.kind === "send") {
              void sendRequest(true);
            } else {
              setRunnerCollectionId(act.collectionId);
            }
          }}
        />
      )}
    </div>
  );
};
