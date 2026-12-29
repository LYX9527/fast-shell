import React from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { Copy, LockOpen } from "lucide-react";
import { useI18n } from "../../i18n";
import type {
  ApiCollectionModel,
  ApiEnvironmentModel,
  ApiRequestModel,
  ConnectionProfile,
} from "../../types";
import { WorkbenchDropdown } from "../WorkbenchChrome";
import { pinIncidentEvidence } from "../incident/incidentPinboardStore";
import { ApiRequestSectionEditors } from "./ApiKeyValueEditors";
import {
  type ApiRequestSection,
  type ApiResponseData,
  baseApiUrlIsBlank,
  buildApiCurlString,
  dispatchOpenNetDiag,
  mergeUrlIntoQueryRows,
  parseDiagTargetFromUrl,
  resolveSyncEnvVars,
  type SaveModalState,
} from "./apiModels";
import { ApiResponsePanel } from "./ApiResponsePanel";

const HTTP_METHODS = [
  "GET",
  "POST",
  "PUT",
  "PATCH",
  "DELETE",
  "HEAD",
  "OPTIONS",
];

const REQ_SECTIONS = [
  ["query", "参数"],
  ["headers", "请求头"],
  ["auth", "认证"],
  ["body", "请求体"],
  ["rules", "断言"],
  ["options", "选项"],
] as const;

export const ApiHttpRequestResponseStage: React.FC<{
  request: ApiRequestModel;
  collections: ApiCollectionModel[];
  activeEnv: ApiEnvironmentModel | null;
  sessionVars: Record<string, string>;
  sshProfiles: ConnectionProfile[];
  profiles: ConnectionProfile[];
  section: ApiRequestSection;
  onSetSection: (next: ApiRequestSection) => void;
  automaticHeaders: [string, string][];
  showAutoHeaders: boolean;
  onToggleAutoHeaders: () => void;
  bodyFormatErr: string | null;
  onSetBodyFormatErr: (err: string | null) => void;
  requestFraction: number;
  onSetRequestFraction: (frac: number) => void;
  running: boolean;
  notice: string | null;
  response: ApiResponseData | null;
  ctxMenu: { x: number; y: number; text: string } | null;
  onSetCtxMenu: React.Dispatch<
    React.SetStateAction<{ x: number; y: number; text: string } | null>
  >;
  onUpdateRequest: (next: ApiRequestModel) => void;
  onOpenSaveModal: (modal: SaveModalState) => void;
  onSendRequest: () => void;
  onOpenRequestCredential: () => void;
  onOpenOAuthModal: () => void;
  onOpenDiff: () => void;
  onOpenAiDiag: () => void;
  onCrossPaneFilterSql?: (value: string) => void;
  onCrossPaneLocateRedis?: (key: string) => void;
  onToast: (msg: string) => void;
}> = ({
  request,
  collections,
  activeEnv,
  sessionVars,
  sshProfiles,
  profiles,
  section,
  onSetSection,
  automaticHeaders,
  showAutoHeaders,
  onToggleAutoHeaders,
  bodyFormatErr,
  onSetBodyFormatErr,
  requestFraction,
  onSetRequestFraction,
  running,
  notice,
  response,
  ctxMenu,
  onSetCtxMenu,
  onUpdateRequest,
  onOpenSaveModal,
  onSendRequest,
  onOpenRequestCredential,
  onOpenOAuthModal,
  onOpenDiff,
  onOpenAiDiag,
  onCrossPaneFilterSql,
  onCrossPaneLocateRedis,
  onToast,
}) => {
  const { t } = useI18n();

  return (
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
            if ((e.metaKey || e.ctrlKey) && e.key === "Enter") onSendRequest();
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
            onOpenSaveModal({
              name: request.name || "",
              collectionId: collections[0]?.id || "col-default",
              environmentId: request.environmentId || "",
            })
          }
        >
          {t("common.save")}
        </button>
        <button
          className={`fs-btn compact ${
            running ? "fs-btn-danger" : "fs-btn-primary"
          }`}
          disabled={!running && baseApiUrlIsBlank(request.url)}
          onClick={onSendRequest}
        >
          {running ? t("取消") : t("发送")}
        </button>
      </div>

      <div
        style={{
          flex: 1,
          minHeight: 0,
          display: "flex",
          flexDirection: "column",
        }}
      >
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
                onClick={() => onSetSection(id)}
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
              collections={collections}
              sshProfiles={sshProfiles}
              allProfiles={profiles}
              automaticHeaders={automaticHeaders}
              showAutoHeaders={showAutoHeaders}
              onToggleAutoHeaders={onToggleAutoHeaders}
              bodyFormatErr={bodyFormatErr}
              onSetBodyFormatErr={onSetBodyFormatErr}
              onUpdateRequest={onUpdateRequest}
              onOpenRequestCredential={onOpenRequestCredential}
              onOpenOAuthModal={onOpenOAuthModal}
              onToast={onToast}
            />
          </div>
        </div>

        <div
          className="fs-row-divider"
          onDoubleClick={() => onSetRequestFraction(0.5)}
          onMouseDown={(e) => {
            const startY = e.clientY;
            const startFrac = requestFraction;
            const totalH =
              e.currentTarget.parentElement?.getBoundingClientRect().height ||
              500;
            const onMove = (ev: MouseEvent) => {
              const delta = (ev.clientY - startY) / totalH;
              onSetRequestFraction(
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
          onSetCtxMenu={onSetCtxMenu}
          onCrossPaneFilterSql={onCrossPaneFilterSql}
          onCrossPaneLocateRedis={onCrossPaneLocateRedis}
          onOpenDiff={onOpenDiff}
          onOpenAiDiag={onOpenAiDiag}
          onOpenNetDiag={
            (notice && notice !== t("已取消请求")) ||
            Boolean(
              response && response.status >= 502 && response.status <= 504
            )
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
                request.body
                  ? `Body:\n${request.body.slice(0, 1200)}\n\n`
                  : ""
              }Response (${response.status}):\n${response.body.slice(0, 2500)}`,
            });
            onToast(t("inc.pinnedToast", title));
          }}
          onToast={onToast}
        />
      </div>
    </>
  );
};
