import React from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { readText, writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  Code2,
  Copy,
  FileUp,
  KeyRound,
  MoreHorizontal,
  Play,
  Plus,
  SlidersHorizontal,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ApiEnvironmentModel,
  ApiLibraryState,
  ApiRequestModel,
} from "../../types";
import {
  WorkbenchConfirmAlert,
  WorkbenchDropdown,
  WorkbenchMenuButton,
} from "../WorkbenchChrome";
import {
  ApiCodeSnippetModal,
  ApiPreRequestOAuthModal,
  ApiResponseDiffAndAiModal,
} from "./ApiCodeSnippetAndDiffModals";
import { ApiCollectionAndEnvModals } from "./ApiCollectionAndEnvModals";
import { ApiCollectionRunnerModal } from "./ApiCollectionRunnerModal";
import { ApiImportAndSaveModals } from "./ApiImportAndSaveModals";
import {
  type ApiResponseData,
  buildApiCurlString,
  type CollectionModalState,
  type ConfirmRemovalState,
  type CredentialModalState,
  type PastePreviewModel,
  type PasteSheetState,
  resolveInheritedAuth,
  resolveSyncEnvVars,
  type SaveModalState,
} from "./apiModels";
import { ApiOAuthPkceModal } from "./ApiOAuthPkceModal";

export type ApiProdConfirmAction =
  | { kind: "send" }
  | { kind: "runner"; collectionId: string };

export const ApiWorkbenchTopToolbar: React.FC<{
  request: ApiRequestModel;
  library: ApiLibraryState;
  activeEnv: ApiEnvironmentModel | null;
  sessionVars: Record<string, string>;
  isProdEnv: boolean;
  protocolMode: "http" | "ws" | "sse" | "grpc";
  onToggleShowLibrary: () => void;
  onChangeProtocolMode: (next: "http" | "ws" | "sse" | "grpc") => void;
  onUpdateRequest: (next: ApiRequestModel) => void;
  onOpenRequestInTab: (req: ApiRequestModel) => void;
  onSetPasteSheet: React.Dispatch<React.SetStateAction<PasteSheetState | null>>;
  onParsePasteInput: (rawText: string, fromFile?: boolean) => Promise<void>;
  onSetProdConfirmAction: (next: ApiProdConfirmAction | null) => void;
  onSetRunnerCollectionId: (id: string | null) => void;
  onOpenCodeSnippet: () => void;
  onOpenPreOauth: () => void;
  onOpenOauth: () => void;
  onOpenEnvModal: (initialEnvId?: string | null) => void;
  onToast: (msg: string) => void;
}> = ({
  request,
  library,
  activeEnv,
  sessionVars,
  isProdEnv,
  protocolMode,
  onToggleShowLibrary,
  onChangeProtocolMode,
  onUpdateRequest,
  onOpenRequestInTab,
  onSetPasteSheet,
  onParsePasteInput,
  onSetProdConfirmAction,
  onSetRunnerCollectionId,
  onOpenCodeSnippet,
  onOpenPreOauth,
  onOpenOauth,
  onOpenEnvModal,
  onToast,
}) => {
  const { t } = useI18n();

  return (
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
      <button className="fs-btn compact" onClick={onToggleShowLibrary}>
        {t("集合")}
      </button>
      <button
        className="fs-btn compact"
        onClick={async () => {
          const clip = await readText().catch(() => "");
          onSetPasteSheet({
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
          const targetColId = library.collections[0]?.id || "col-default";
          if (isProdEnv) {
            onSetProdConfirmAction({
              kind: "runner",
              collectionId: targetColId,
            });
          } else {
            onSetRunnerCollectionId(targetColId);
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
          onChange={(val) =>
            onUpdateRequest({ ...request, environmentId: val || null })
          }
          choices={[
            { value: "", label: t("无环境") },
            ...library.environments.map((env) => ({
              value: env.id,
              label: env.name,
            })),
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
          onChangeProtocolMode(nextMode);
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
            onClick: () =>
              onSetRunnerCollectionId(
                library.collections[0]?.id || "col-default"
              ),
          },
          {
            label: t("api.codeGenBtn"),
            icon: <Code2 size={12} />,
            onClick: onOpenCodeSnippet,
          },
          {
            label: t("api.oauthPreReqBtn"),
            icon: <KeyRound size={12} />,
            onClick: onOpenPreOauth,
          },
          {
            label: "OAuth 2.0 / PKCE…",
            icon: <KeyRound size={12} />,
            onClick: onOpenOauth,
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
                await onParsePasteInput(txt, true);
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
                await onParsePasteInput(txt, true);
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
            onClick: () => onOpenEnvModal(request.environmentId),
          },
        ]}
      >
        <MoreHorizontal size={13} />
      </WorkbenchMenuButton>
    </div>
  );
};

export const ApiWorkbenchModalsHost: React.FC<{
  request: ApiRequestModel;
  library: ApiLibraryState;
  activeEnv: ApiEnvironmentModel | null;
  sessionVars: Record<string, string>;
  response: ApiResponseData | null;
  pasteSheet: PasteSheetState | null;
  setPasteSheet: React.Dispatch<React.SetStateAction<PasteSheetState | null>>;
  saveModal: SaveModalState | null;
  setSaveModal: React.Dispatch<React.SetStateAction<SaveModalState | null>>;
  onParsePasteInput: (rawText: string, fromFile?: boolean) => Promise<void>;
  onAcceptPastePreview: (
    preview: PastePreviewModel,
    keepSensitiveHeaders: boolean
  ) => void;
  onUpdateSavedRequest: (next: ApiRequestModel) => void;
  onUpdateRequest: (next: ApiRequestModel) => void;
  onUpdateLibrary: (next: ApiLibraryState) => void;
  codeSnippetOpen: boolean;
  setCodeSnippetOpen: (open: boolean) => void;
  preOauthOpen: boolean;
  setPreOauthOpen: (open: boolean) => void;
  diffOrAiMode: "diff" | "ai" | null;
  setDiffOrAiMode: (mode: "diff" | "ai" | null) => void;
  pendingCurlOverwrite: ApiRequestModel | null;
  setPendingCurlOverwrite: (next: ApiRequestModel | null) => void;
  onApplySinglePastedRequest: (req: ApiRequestModel) => void;
  collectionModal: CollectionModalState | null;
  setCollectionModal: React.Dispatch<
    React.SetStateAction<CollectionModalState | null>
  >;
  credentialModal: CredentialModalState | null;
  setCredentialModal: React.Dispatch<
    React.SetStateAction<CredentialModalState | null>
  >;
  envModal: boolean;
  setEnvModal: React.Dispatch<React.SetStateAction<boolean>>;
  envSelectedId: string;
  setEnvSelectedId: React.Dispatch<React.SetStateAction<string>>;
  envDraft: ApiEnvironmentModel;
  setEnvDraft: React.Dispatch<React.SetStateAction<ApiEnvironmentModel>>;
  envPendingSecrets: Record<string, string>;
  setEnvPendingSecrets: React.Dispatch<
    React.SetStateAction<Record<string, string>>
  >;
  envFailure: string | null;
  setEnvFailure: React.Dispatch<React.SetStateAction<string | null>>;
  confirmRemoval: ConfirmRemovalState | null;
  setConfirmRemoval: React.Dispatch<
    React.SetStateAction<ConfirmRemovalState | null>
  >;
  oauthOpen: boolean;
  setOauthOpen: (open: boolean) => void;
  runnerCollectionId: string | null;
  setRunnerCollectionId: (id: string | null) => void;
  onApplyExtractedVars: (
    envId: string | null,
    vars: Record<string, string>
  ) => void;
  prodConfirmAction: ApiProdConfirmAction | null;
  setProdConfirmAction: (next: ApiProdConfirmAction | null) => void;
  onConfirmProdSend: () => void;
  onToast: (msg: string) => void;
}> = ({
  request,
  library,
  activeEnv,
  sessionVars,
  response,
  pasteSheet,
  setPasteSheet,
  saveModal,
  setSaveModal,
  onParsePasteInput,
  onAcceptPastePreview,
  onUpdateSavedRequest,
  onUpdateRequest,
  onUpdateLibrary,
  codeSnippetOpen,
  setCodeSnippetOpen,
  preOauthOpen,
  setPreOauthOpen,
  diffOrAiMode,
  setDiffOrAiMode,
  pendingCurlOverwrite,
  setPendingCurlOverwrite,
  onApplySinglePastedRequest,
  collectionModal,
  setCollectionModal,
  credentialModal,
  setCredentialModal,
  envModal,
  setEnvModal,
  envSelectedId,
  setEnvSelectedId,
  envDraft,
  setEnvDraft,
  envPendingSecrets,
  setEnvPendingSecrets,
  envFailure,
  setEnvFailure,
  confirmRemoval,
  setConfirmRemoval,
  oauthOpen,
  setOauthOpen,
  runnerCollectionId,
  setRunnerCollectionId,
  onApplyExtractedVars,
  prodConfirmAction,
  setProdConfirmAction,
  onConfirmProdSend,
  onToast,
}) => {
  const { t } = useI18n();

  return (
    <>
      <ApiImportAndSaveModals
        request={request}
        library={library}
        pasteSheet={pasteSheet}
        setPasteSheet={setPasteSheet}
        saveModal={saveModal}
        setSaveModal={setSaveModal}
        onParsePasteInput={onParsePasteInput}
        onAcceptPastePreview={onAcceptPastePreview}
        onUpdateRequest={onUpdateSavedRequest}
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
            onApplySinglePastedRequest(target);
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
        onApplyExtractedVars={onApplyExtractedVars}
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
              onConfirmProdSend();
            } else {
              setRunnerCollectionId(act.collectionId);
            }
          }}
        />
      )}
    </>
  );
};
