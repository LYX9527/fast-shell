import React, { useMemo, useState } from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { readText, writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  Copy,
  FileUp,
  LockOpen,
  MoreHorizontal,
  Play,
  Plus,
  SlidersHorizontal,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ApiCollectionModel,
  ApiEnvironmentModel,
  ApiRequestModel,
} from "../../types";
import { WorkbenchDropdown, WorkbenchMenuButton } from "../WorkbenchChrome";
import { ApiCollectionAndEnvModals } from "./ApiCollectionAndEnvModals";
import { ApiImportAndSaveModals } from "./ApiImportAndSaveModals";
import { ApiRequestSectionEditors } from "./ApiKeyValueEditors";
import { ApiLibrarySidebar } from "./ApiLibrarySidebar";
import {
  type ApiRequestSection,
  type ApiResponseData,
  type ApiWorkbenchPaneProps,
  buildApiCurlString,
  buildAutomaticHeaders,
  type CollectionModalState,
  type ConfirmRemovalState,
  type CredentialModalState,
  executeApiRequest,
  parseApiPasteText,
  type PastePreviewModel,
  type PasteSheetState,
  type SaveModalState,
} from "./apiModels";
import { ApiResponsePanel } from "./ApiResponsePanel";

/**
 * 1:1 port of `APIWorkbench.swift`, `APILibraryViews.swift`, and `APIWorkbenchEditors.swift`!
 */
export const ApiWorkbenchPane: React.FC<ApiWorkbenchPaneProps> = ({
  request,
  library,
  onUpdateRequest,
  onOpenRequestInTab,
  onUpdateLibrary,
  onRunningChange,
  onCrossPaneFilterSql,
  onCrossPaneLocateRedis,
  onToast,
}) => {
  const { t } = useI18n();
  const [showLibrary, setShowLibrary] = useState(true);

  // Request editor state
  const [protocolMode, setProtocolMode] = useState<"http" | "stream">("http");
  const [section, setSection] = useState<ApiRequestSection>(
    request.bodyKind === "none" ? "query" : "body"
  );
  const [showAutoHeaders, setShowAutoHeaders] = useState(true);
  const [requestFraction, setRequestFraction] = useState(0.5);
  const [bodyFormatErr, setBodyFormatErr] = useState<string | null>(null);

  // Response state
  const [running, setRunning] = useState(false);
  const [response, setResponse] = useState<ApiResponseData | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  // 1:1 Sheets / Modals (`APILibraryViews.swift`)
  const [pasteSheet, setPasteSheet] = useState<PasteSheetState | null>(null);
  const [saveModal, setSaveModal] = useState<SaveModalState | null>(null);
  const [collectionModal, setCollectionModal] =
    useState<CollectionModalState | null>(null);
  const [credentialModal, setCredentialModal] =
    useState<CredentialModalState | null>(null);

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

  const activeEnv = useMemo(
    () =>
      library.environments.find((e) => e.id === request.environmentId) || null,
    [library.environments, request.environmentId]
  );

  const automaticHeaders = useMemo(
    () => buildAutomaticHeaders(request.bodyKind, t),
    [request.bodyKind, t]
  );

  const sendRequest = async () => {
    if (!request.url.trim()) return;
    setRunning(true);
    onRunningChange?.(true);
    setNotice(null);
    try {
      const { response: nextRes, finalUrl } = await executeApiRequest(
        request,
        activeEnv,
        t
      );
      setResponse(nextRes);

      // Append to API History
      const nextHistory = [
        {
          id: `hist-${Date.now()}`,
          method: request.method,
          url: finalUrl,
          name: request.name || finalUrl,
          status: nextRes.status,
          elapsedMs: nextRes.elapsedMs,
          timestamp: Date.now(),
          snapshot: { ...request },
        },
        ...library.history,
      ].slice(0, 120);
      onUpdateLibrary({ ...library, history: nextHistory });
    } catch (e) {
      setNotice(String(e));
    } finally {
      setRunning(false);
      onRunningChange?.(false);
    }
  };

  // Parse cURL or Postman Collection v2.1 JSON into `APIPasteSheet` preview
  const parsePasteInput = async (rawText: string, fromFile = false) => {
    const trimmed = rawText.trim();
    if (!trimmed) return;
    try {
      const preview = await parseApiPasteText(trimmed, t);
      setPasteSheet({
        fromFile,
        text: "",
        preview,
        revealHeaders: false,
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
              failure: String(e),
            }
      );
    }
  };

  const acceptPastePreview = (preview: PastePreviewModel) => {
    if (preview.isCollection) {
      const newCol: ApiCollectionModel = {
        id: `col-${Date.now()}`,
        name: preview.collectionName,
        auth: {
          kind: "none",
          username: "",
          key: "X-API-Key",
          inQuery: false,
          secretId: null,
        },
        requests: preview.requests,
        folders: [],
      };
      onUpdateLibrary({
        ...library,
        collections: [...library.collections, newCol],
      });
      if (preview.requests[0]) {
        onOpenRequestInTab(preview.requests[0]);
      }
      onToast(t("已导入 API 集合"));
    } else if (preview.requests[0]) {
      const r = preview.requests[0];
      const merged: ApiRequestModel = {
        ...request,
        method: r.method,
        url: r.url,
        headers: r.headers,
        bodyKind: r.bodyKind,
        body: r.body,
      };
      onUpdateRequest(merged);
      if (merged.bodyKind !== "none") setSection("body");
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
        ? {
            ...found,
            variables: found.variables.map((v) => ({ ...v })),
          }
        : {
            id: `env-${Date.now()}`,
            name: "",
            variables: [
              {
                id: `v-${Date.now()}`,
                enabled: true,
                key: "base_url",
                value: "http://localhost:8080",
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
        onConfirmRemoval={setConfirmRemoval}
        onToast={onToast}
      />

      {/* RIGHT WORKSPACE (APIWorkbench.swift:101-197) */}
      <div
        style={{
          flex: 1,
          minWidth: 0,
          minHeight: 0,
          display: "flex",
          flexDirection: "column",
        }}
      >
        {/* Top 37px Toolbar (APIWorkbench.swift:142-172) */}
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
          <button
            className="fs-btn compact"
            onClick={() => setShowLibrary((v) => !v)}
          >
            {t("集合")}
          </button>
          <button
            className="fs-btn compact"
            onClick={async () => {
              let clip = "";
              try {
                clip = (await readText()) || "";
              } catch {
                clip = "";
              }
              setPasteSheet({
                fromFile: false,
                text: clip,
                preview: null,
                revealHeaders: false,
                failure: null,
              });
            }}
          >
            {t("粘贴导入")}
          </button>

          <div style={{ flex: 1 }} />

          {library.environments.length > 0 && (
            <WorkbenchDropdown
              ariaLabel={t("请求环境")}
              compact
              width={126}
              value={request.environmentId || ""}
              onChange={(val) =>
                onUpdateRequest({
                  ...request,
                  environmentId: val || null,
                })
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
            width={136}
            value={protocolMode}
            onChange={(v) => setProtocolMode(v as "http" | "stream")}
            choices={[
              { value: "http", label: "HTTP" },
              { value: "stream", label: "WebSocket / SSE" },
            ]}
          />

          <WorkbenchMenuButton
            ariaLabel={t("更多操作")}
            align="right"
            className="fs-btn compact"
            style={{ width: 26, padding: 0, justifyContent: "center" }}
            items={[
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
                  await writeText(buildApiCurlString(request, false));
                  onToast(t("common.copied"));
                },
              },
              {
                label: t("复制含原始请求头的 cURL…"),
                icon: <Copy size={12} />,
                onClick: async () => {
                  await writeText(buildApiCurlString(request, true));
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

        {protocolMode === "stream" ? (
          <div
            style={{
              flex: 1,
              display: "flex",
              flexDirection: "column",
              alignItems: "center",
              justifyContent: "center",
              color: "var(--fs-muted)",
              gap: 10,
              padding: 20,
            }}
          >
            <div
              style={{ fontSize: 14, fontWeight: 600, color: "var(--fs-ink)" }}
            >
              WebSocket / Server-Sent Events
            </div>
            <div style={{ fontSize: 12 }}>
              {t("输入 ws://、wss:// 或 SSE 流式端点建立长连接会话。")}
            </div>
            <div
              style={{ display: "flex", gap: 6, width: "100%", maxWidth: 520 }}
            >
              <input
                className="fs-input fs-mono"
                placeholder="wss://echo.websocket.events"
                value={request.url}
                onChange={(e) =>
                  onUpdateRequest({ ...request, url: e.target.value })
                }
              />
              <button
                className="fs-btn fs-btn-primary"
                disabled={!request.url.trim()}
                onClick={() => void sendRequest()}
              >
                <Play size={12} /> {t("common.connect")}
              </button>
            </div>
          </div>
        ) : (
          <>
            {/* Request Bar (APIWorkbench.swift:199-216) */}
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
                value={
                  request.bodyKind === "graphql" ? "POST" : request.method
                }
                onChange={(method) => onUpdateRequest({ ...request, method })}
                choices={[
                  "GET",
                  "POST",
                  "PUT",
                  "PATCH",
                  "DELETE",
                  "HEAD",
                  "OPTIONS",
                ].map((m) => ({ value: m, label: m }))}
              />

              <input
                className="fs-input fs-mono"
                style={{ flex: 1 }}
                placeholder="https://{{host}}/api/…"
                value={request.url}
                onChange={(e) =>
                  onUpdateRequest({ ...request, url: e.target.value })
                }
                onKeyDown={(e) => {
                  if ((e.metaKey || e.ctrlKey) && e.key === "Enter") {
                    void sendRequest();
                  }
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
                className="fs-btn fs-btn-primary compact"
                disabled={!running && !request.url.trim()}
                onClick={() => void sendRequest()}
              >
                {running ? t("common.cancel") : t("发送")}
              </button>
            </div>

            {/* Vertical Split: Request Editor (Top) & Response Editor (Bottom) */}
            <div
              style={{
                flex: 1,
                minHeight: 0,
                display: "flex",
                flexDirection: "column",
              }}
            >
              {/* Request Editor (APIWorkbench.swift:218-238) */}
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
                {/* Section Strip: 参数 | 请求头 | 认证 | 请求体 | 断言 | 选项 */}
                <div
                  style={{
                    display: "flex",
                    gap: 2,
                    padding: "4px 7px 3px",
                    background: "var(--fs-surface)",
                    borderBottom: "1px solid var(--fs-track)",
                  }}
                >
                  {(
                    [
                      { id: "query", label: t("参数") },
                      { id: "headers", label: t("请求头") },
                      { id: "auth", label: t("认证") },
                      { id: "body", label: t("请求体") },
                      { id: "rules", label: t("断言") },
                      { id: "options", label: t("选项") },
                    ] as const
                  ).map((item) => (
                    <button
                      key={item.id}
                      type="button"
                      className={`fs-pill ${
                        section === item.id ? "active" : ""
                      }`}
                      onClick={() => setSection(item.id)}
                    >
                      {item.label}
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
                  />
                </div>
              </div>

              {/* Resizable Horizontal Split Divider */}
              <div
                className="fs-row-divider"
                onDoubleClick={() => setRequestFraction(0.5)}
                onMouseDown={(e) => {
                  const startY = e.clientY;
                  const startFrac = requestFraction;
                  const totalH =
                    e.currentTarget.parentElement?.getBoundingClientRect()
                      .height || 500;
                  const onMove = (ev: MouseEvent) => {
                    const delta = (ev.clientY - startY) / totalH;
                    setRequestFraction(
                      Math.min(0.78, Math.max(0.22, startFrac + delta))
                    );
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
        setSaveModal={setSaveModal}
        onParsePasteInput={parsePasteInput}
        onAcceptPastePreview={acceptPastePreview}
        onUpdateRequest={onUpdateRequest}
        onUpdateLibrary={onUpdateLibrary}
        onToast={onToast}
      />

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
    </div>
  );
};
