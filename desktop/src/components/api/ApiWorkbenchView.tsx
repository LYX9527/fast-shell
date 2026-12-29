import React, { useEffect, useMemo, useRef, useState } from "react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ApiCollectionModel,
  ApiEnvironmentModel,
  ApiLibraryState,
  ApiRequestModel,
} from "../../types";
import {
  inferApiEnvTier,
  isProdApiWriteMethod,
  workbenchSplitContextStore,
} from "../workbench/envContextHelpers";
import { mergeCollectionIncremental } from "./ApiCodeSnippetAndDiffModals";
import { ApiHttpRequestResponseStage } from "./ApiHttpRequestResponseStage";
import { ApiLibrarySidebar } from "./ApiLibrarySidebar";
import {
  type ApiRequestSection,
  type ApiResponseData,
  type ApiWorkbenchPaneProps,
  baseApiUrlIsBlank,
  buildAutomaticHeaders,
  type CollectionModalState,
  type ConfirmRemovalState,
  type CredentialModalState,
  executeApiRequest,
  hasEffectiveApiRequestBody,
  isSensitiveHeaderName,
  normalizeApiRequestUrlAndQuery,
  parseApiPasteText,
  type PastePreviewModel,
  type PasteSheetState,
  type SaveModalState,
} from "./apiModels";
import { ApiStreamingPane } from "./ApiStreamingPane";
import {
  type ApiProdConfirmAction,
  ApiWorkbenchModalsHost,
  ApiWorkbenchTopToolbar,
} from "./ApiWorkbenchHeaderAndModals";
import { GrpcWorkbenchPane } from "./grpc/GrpcWorkbenchPane";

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
  const [protocolMode, setProtocolMode] = useState<
    "http" | "ws" | "sse" | "grpc"
  >(request.protocolMode || "http");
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
  const [collectionModal, setCollectionModal] =
    useState<CollectionModalState | null>(null);
  const [credentialModal, setCredentialModal] =
    useState<CredentialModalState | null>(null);
  const [oauthOpen, setOauthOpen] = useState(false);
  const [preOauthOpen, setPreOauthOpen] = useState(false);
  const [codeSnippetOpen, setCodeSnippetOpen] = useState(false);
  const [diffOrAiMode, setDiffOrAiMode] = useState<"diff" | "ai" | null>(null);
  const [pendingCurlOverwrite, setPendingCurlOverwrite] =
    useState<ApiRequestModel | null>(null);
  const [runnerCollectionId, setRunnerCollectionId] = useState<string | null>(
    null
  );

  const [envModal, setEnvModal] = useState(false);
  const [envSelectedId, setEnvSelectedId] = useState<string>("");
  const [envDraft, setEnvDraft] = useState<ApiEnvironmentModel>({
    id: `env-${Date.now()}`,
    name: "",
    variables: [],
  });
  const [envPendingSecrets, setEnvPendingSecrets] = useState<
    Record<string, string>
  >({});
  const [envFailure, setEnvFailure] = useState<string | null>(null);
  const [confirmRemoval, setConfirmRemoval] =
    useState<ConfirmRemovalState | null>(null);
  const [reqCtxMenu, setReqCtxMenu] = useState<{
    x: number;
    y: number;
    req: ApiRequestModel;
  } | null>(null);
  const [ctxMenu, setCtxMenu] = useState<{
    x: number;
    y: number;
    text: string;
  } | null>(null);
  const [prodConfirmAction, setProdConfirmAction] =
    useState<ApiProdConfirmAction | null>(null);

  const activeEnv = useMemo(
    () =>
      library.environments.find((e) => e.id === request.environmentId) || null,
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
    if (normalized.url !== request.url || normalized.query !== request.query) {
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
        {
          requestId: reqId,
          collections: library.collections,
          extraVars: sessionVars,
        }
      );
      if (inflightReqIdRef.current !== reqId) return;
      setResponse(nextRes);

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

  const acceptPastePreview = (
    preview: PastePreviewModel,
    keepSensitiveHeaders: boolean
  ) => {
    const stripFolderHeaders = (
      col: ApiCollectionModel
    ): ApiCollectionModel => ({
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
      (initialEnvId &&
        library.environments.find((e) => e.id === initialEnvId)) ||
      null;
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
      style={{
        display: "flex",
        flex: 1,
        minWidth: 0,
        minHeight: 0,
        background: "var(--fs-surface)",
      }}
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

      <div
        style={{
          flex: 1,
          minWidth: 0,
          minHeight: 0,
          display: "flex",
          flexDirection: "column",
        }}
      >
        <ApiWorkbenchTopToolbar
          request={request}
          library={library}
          activeEnv={activeEnv}
          sessionVars={sessionVars}
          isProdEnv={isProdEnv}
          protocolMode={protocolMode}
          onToggleShowLibrary={() => setShowLibrary((v) => !v)}
          onChangeProtocolMode={setProtocolMode}
          onUpdateRequest={onUpdateRequest}
          onOpenRequestInTab={onOpenRequestInTab}
          onSetPasteSheet={setPasteSheet}
          onParsePasteInput={parsePasteInput}
          onSetProdConfirmAction={setProdConfirmAction}
          onSetRunnerCollectionId={setRunnerCollectionId}
          onOpenCodeSnippet={() => setCodeSnippetOpen(true)}
          onOpenPreOauth={() => setPreOauthOpen(true)}
          onOpenOauth={() => setOauthOpen(true)}
          onOpenEnvModal={openEnvModal}
          onToast={onToast}
        />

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
          <ApiHttpRequestResponseStage
            request={request}
            collections={library.collections}
            activeEnv={activeEnv}
            sessionVars={sessionVars}
            sshProfiles={sshProfiles}
            profiles={profiles}
            section={section}
            onSetSection={setSection}
            automaticHeaders={automaticHeaders}
            showAutoHeaders={showAutoHeaders}
            onToggleAutoHeaders={() => setShowAutoHeaders((v) => !v)}
            bodyFormatErr={bodyFormatErr}
            onSetBodyFormatErr={setBodyFormatErr}
            requestFraction={requestFraction}
            onSetRequestFraction={setRequestFraction}
            running={running}
            notice={notice}
            response={response}
            ctxMenu={ctxMenu}
            onSetCtxMenu={setCtxMenu}
            onUpdateRequest={onUpdateRequest}
            onOpenSaveModal={setSaveModal}
            onSendRequest={() => void sendRequest()}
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
            onOpenDiff={() => setDiffOrAiMode("diff")}
            onOpenAiDiag={() => setDiffOrAiMode("ai")}
            onCrossPaneFilterSql={onCrossPaneFilterSql}
            onCrossPaneLocateRedis={onCrossPaneLocateRedis}
            onToast={onToast}
          />
        )}
      </div>

      <ApiWorkbenchModalsHost
        request={request}
        library={library}
        activeEnv={activeEnv}
        sessionVars={sessionVars}
        response={response}
        pasteSheet={pasteSheet}
        setPasteSheet={setPasteSheet}
        saveModal={saveModal}
        setSaveModal={(next) => {
          setSaveModal(next);
          if (!next) onDirtyChange?.(false);
        }}
        onParsePasteInput={parsePasteInput}
        onAcceptPastePreview={acceptPastePreview}
        onUpdateSavedRequest={(next) => {
          rawOnUpdateRequest(next);
          onDirtyChange?.(false);
        }}
        onUpdateRequest={onUpdateRequest}
        onUpdateLibrary={onUpdateLibrary}
        codeSnippetOpen={codeSnippetOpen}
        setCodeSnippetOpen={setCodeSnippetOpen}
        preOauthOpen={preOauthOpen}
        setPreOauthOpen={setPreOauthOpen}
        diffOrAiMode={diffOrAiMode}
        setDiffOrAiMode={setDiffOrAiMode}
        pendingCurlOverwrite={pendingCurlOverwrite}
        setPendingCurlOverwrite={setPendingCurlOverwrite}
        onApplySinglePastedRequest={applySinglePastedRequest}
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
        oauthOpen={oauthOpen}
        setOauthOpen={setOauthOpen}
        runnerCollectionId={runnerCollectionId}
        setRunnerCollectionId={setRunnerCollectionId}
        onApplyExtractedVars={(envId, vars) =>
          onUpdateLibrary(
            applyExtractedVariablesToLibrary(library, envId, vars)
          )
        }
        prodConfirmAction={prodConfirmAction}
        setProdConfirmAction={setProdConfirmAction}
        onConfirmProdSend={() => void sendRequest(true)}
        onToast={onToast}
      />
    </div>
  );
};
