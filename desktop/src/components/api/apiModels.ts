import React from "react";
import { Backend, callBackend } from "../../api";
import type { useI18n } from "../../i18n";
import type {
  ApiAuthConfig,
  ApiBodyKind,
  ApiCollectionModel,
  ApiEnvironmentModel,
  ApiLibraryState,
  ApiRequestModel,
} from "../../types";

export type TranslateFn = ReturnType<typeof useI18n>["t"];

export interface ApiWorkbenchPaneProps {
  request: ApiRequestModel;
  library: ApiLibraryState;
  onUpdateRequest: (next: ApiRequestModel) => void;
  onOpenRequestInTab: (req: ApiRequestModel) => void;
  onUpdateLibrary: (next: ApiLibraryState) => void;
  onRunningChange?: (running: boolean) => void;
  onCrossPaneFilterSql?: (value: string) => void;
  onCrossPaneLocateRedis?: (key: string) => void;
  onToast: (msg: string) => void;
}

export type ApiRequestSection =
  | "query"
  | "headers"
  | "auth"
  | "body"
  | "rules"
  | "options";

export type ApiResponseTab = "body" | "headers" | "cookies" | "checks";

export interface ApiResponseData {
  status: number;
  statusText: string;
  elapsedMs: number;
  sizeBytes: number;
  headers: [string, string][];
  body: string;
  verdicts: { label: string; passed: boolean }[];
}

export interface PastePreviewModel {
  collectionName: string;
  isCollection: boolean;
  isCurl: boolean;
  requests: ApiRequestModel[];
}

export interface PasteSheetState {
  fromFile: boolean;
  text: string;
  preview: PastePreviewModel | null;
  revealHeaders: boolean;
  failure: string | null;
}

export interface SaveModalState {
  name: string;
  collectionId: string;
  environmentId: string;
}

export interface CollectionModalState {
  existing?: ApiCollectionModel;
  name: string;
  subfolder: string;
  auth: ApiAuthConfig;
}

export interface CredentialModalState {
  target: "request" | "collection";
  secretId: string | null;
  value: string;
  copied: boolean;
  failure: string | null;
}

export type ConfirmRemovalState =
  | { kind: "clearHistory" }
  | { kind: "request"; req: ApiRequestModel }
  | { kind: "group"; col: ApiCollectionModel };

export function createEmptyApiRequest(name = ""): ApiRequestModel {
  return {
    id: `req-${Date.now()}-${Math.floor(Math.random() * 1000)}`,
    name,
    method: "GET",
    url: "",
    query: [],
    headers: [],
    form: [],
    auth: {
      kind: "none",
      username: "",
      key: "X-API-Key",
      inQuery: false,
      secretId: null,
    },
    bodyKind: "none",
    body: "",
    graphQLVariables: "{\n  \n}",
    assertions: [],
    extractions: [],
    timeoutSec: 30,
    followsRedirects: true,
    environmentId: null,
  };
}

export function createDefaultApiLibrary(defaultTitle: string): ApiLibraryState {
  return {
    collections: [
      {
        id: "col-default",
        name: defaultTitle,
        auth: {
          kind: "none",
          username: "",
          key: "X-API-Key",
          inQuery: false,
          secretId: null,
        },
        requests: [],
        folders: [],
      },
    ],
    environments: [],
    history: [],
  };
}

/** 1:1 `APISheetFrame` (`APILibraryViews.swift:205-220`) */
export const ApiSheetFrame: React.FC<{
  title: string;
  note: string;
  width?: number;
  onClose: () => void;
  actions: React.ReactNode;
  children: React.ReactNode;
}> = ({ title, note, width = 530, onClose, actions, children }) =>
  React.createElement(
    "div",
    { className: "fs-modal-backdrop", onClick: onClose },
    React.createElement(
      "div",
      {
        className: "fs-modal",
        style: {
          width,
          background: "var(--fs-surface)",
          padding: 14,
          gap: 9,
        },
        onClick: (e: React.MouseEvent) => e.stopPropagation(),
      },
      React.createElement(
        "div",
        { style: { fontSize: 16, fontWeight: 600, color: "var(--fs-ink)" } },
        title
      ),
      React.createElement(
        "div",
        {
          style: {
            fontSize: 11,
            color: "var(--fs-muted)",
            lineHeight: 1.45,
          },
        },
        note
      ),
      React.createElement(
        "div",
        { style: { display: "flex", flexDirection: "column", gap: 8 } },
        children
      ),
      React.createElement("div", {
        className: "fs-rule",
        style: { marginTop: 2 },
      }),
      React.createElement(
        "div",
        {
          style: {
            display: "flex",
            alignItems: "center",
            justifyContent: "flex-end",
            gap: 7,
          },
        },
        actions
      )
    )
  );

export function substituteApiVars(
  input: string,
  vars: Record<string, string>
): string {
  return input.replace(/\{\{\s*([A-Za-z0-9_.-]+)\s*\}\}/g, (_m, k: string) =>
    k in vars ? vars[k] : `{{${k}}}`
  );
}

export function buildFinalApiUrl(
  request: ApiRequestModel,
  vars: Record<string, string>
): string {
  let base = substituteApiVars(request.url.trim(), vars);
  const activeQuery = request.query.filter(
    (q) => q.enabled && q.key.trim().length > 0
  );
  if (activeQuery.length > 0) {
    const qs = activeQuery
      .map(
        (q) =>
          `${encodeURIComponent(substituteApiVars(q.key.trim(), vars))}=${encodeURIComponent(
            substituteApiVars(q.value, vars)
          )}`
      )
      .join("&");
    base += (base.includes("?") ? "&" : "?") + qs;
  }
  return base;
}

export function buildApiCurlString(
  request: ApiRequestModel,
  preserveRawHeaders: boolean
): string {
  const parts = [`curl -X ${request.method}`];
  const urlStr = buildFinalApiUrl(request, {});
  parts.push(`'${urlStr.replace(/'/g, "'\\''")}'`);
  for (const h of request.headers) {
    if (!h.enabled || !h.key.trim()) continue;
    const isSensitive = /^(authorization|cookie|x-api-key|token)$/i.test(
      h.key.trim()
    );
    const val = !preserveRawHeaders && isSensitive ? "<REDACTED>" : h.value;
    parts.push(`-H '${h.key.trim()}: ${val}'`);
  }
  if (request.bodyKind !== "none" && request.body.trim()) {
    parts.push(`-d '${request.body.replace(/'/g, "'\\''")}'`);
  }
  return parts.join(" \\\n  ");
}

export function buildAutomaticHeaders(
  bodyKind: ApiBodyKind,
  t: TranslateFn
): [string, string][] {
  const out: [string, string][] = [
    ["Host", t("从请求地址计算")],
    ["User-Agent", "FastShell/0.10.15"],
    ["Accept", "*/*"],
    ["Accept-Encoding", "gzip, deflate, br"],
    ["Connection", "keep-alive"],
  ];
  if (bodyKind === "json" || bodyKind === "graphql") {
    out.push(["Content-Type", "application/json"]);
  } else if (bodyKind === "form") {
    out.push(["Content-Type", "application/x-www-form-urlencoded"]);
  } else if (bodyKind === "text") {
    out.push(["Content-Type", "text/plain; charset=utf-8"]);
  }
  return out;
}

export function flattenCollectionChoices(
  cols: ApiCollectionModel[],
  prefix = ""
): { value: string; label: string }[] {
  const out: { value: string; label: string }[] = [];
  for (const c of cols) {
    const label = prefix ? `${prefix} / ${c.name}` : c.name;
    out.push({ value: c.id, label });
    out.push(...flattenCollectionChoices(c.folders, label));
  }
  return out;
}

export async function executeApiRequest(
  request: ApiRequestModel,
  activeEnv: ApiEnvironmentModel | null,
  t: TranslateFn
): Promise<{ response: ApiResponseData; finalUrl: string }> {
  const vars: Record<string, string> = {};
  if (activeEnv) {
    for (const v of activeEnv.variables) {
      if (!v.enabled || !v.key.trim()) continue;
      if (v.secret) {
        const sec = await Backend.getApiSecret(v.id);
        if (sec) vars[v.key.trim()] = sec;
      } else {
        vars[v.key.trim()] = v.value;
      }
    }
  }

  let finalUrl = buildFinalApiUrl(request, vars);
  const hdrs: [string, string][] = request.headers
    .filter((h) => h.enabled && h.key.trim())
    .map((h) => [
      substituteApiVars(h.key.trim(), vars),
      substituteApiVars(h.value, vars),
    ]);

  // Apply Authentication
  if (request.auth.kind !== "none" && request.auth.secretId) {
    const secret = await Backend.getApiSecret(request.auth.secretId);
    if (secret) {
      if (request.auth.kind === "bearer") {
        hdrs.push(["Authorization", `Bearer ${secret}`]);
      } else if (request.auth.kind === "basic") {
        const tok = btoa(`${request.auth.username}:${secret}`);
        hdrs.push(["Authorization", `Basic ${tok}`]);
      } else if (request.auth.kind === "apiKey") {
        const kName = request.auth.key || "X-API-Key";
        if (request.auth.inQuery) {
          finalUrl +=
            (finalUrl.includes("?") ? "&" : "?") +
            `${encodeURIComponent(kName)}=${encodeURIComponent(secret)}`;
        } else {
          hdrs.push([kName, secret]);
        }
      }
    }
  }

  // Apply Content-Type & payload
  let bodyPayload = "";
  const hasCt = hdrs.some(([k]) => k.toLowerCase() === "content-type");
  if (request.bodyKind === "json") {
    if (!hasCt) hdrs.push(["Content-Type", "application/json"]);
    bodyPayload = substituteApiVars(request.body, vars);
  } else if (request.bodyKind === "text") {
    if (!hasCt) hdrs.push(["Content-Type", "text/plain; charset=utf-8"]);
    bodyPayload = substituteApiVars(request.body, vars);
  } else if (request.bodyKind === "form" || request.bodyKind === "multipart") {
    if (!hasCt) hdrs.push(["Content-Type", "application/x-www-form-urlencoded"]);
    bodyPayload = request.form
      .filter((f) => f.enabled && f.key.trim())
      .map(
        (f) =>
          `${encodeURIComponent(substituteApiVars(f.key.trim(), vars))}=${encodeURIComponent(
            substituteApiVars(f.value, vars)
          )}`
      )
      .join("&");
  } else if (request.bodyKind === "graphql") {
    if (!hasCt) hdrs.push(["Content-Type", "application/json"]);
    let parsedVars: unknown = {};
    try {
      parsedVars = request.graphQLVariables.trim()
        ? JSON.parse(substituteApiVars(request.graphQLVariables, vars))
        : {};
    } catch {
      parsedVars = {};
    }
    bodyPayload = JSON.stringify({
      query: substituteApiVars(request.body, vars),
      variables: parsedVars,
    });
  }

  const res = await callBackend<{
    status: number;
    statusText: string;
    elapsedMs: number;
    sizeBytes: number;
    headers: [string, string][];
    body: string;
    assertions: [string, boolean][];
  }>("api_send_request", {
    req: {
      method: request.bodyKind === "graphql" ? "POST" : request.method,
      url: finalUrl,
      headers: hdrs,
      body: bodyPayload,
      caPem: "",
      timeoutMs: (request.timeoutSec || 30) * 1000,
      expectedStatus: null,
      expectedContains: "",
      followsRedirects: request.followsRedirects,
    },
  });

  // Evaluate Assertions
  const verdicts: { label: string; passed: boolean }[] = [];
  for (const rule of request.assertions.filter((a) => a.enabled)) {
    if (rule.kind === "status") {
      const ok = String(res.status) === rule.expected.trim();
      verdicts.push({
        label: `${t("状态码")} == ${rule.expected.trim()}`,
        passed: ok,
      });
    } else if (rule.kind === "bodyContains") {
      const ok = res.body.includes(rule.expected);
      verdicts.push({
        label: `${t("正文包含")} "${rule.expected}"`,
        passed: ok,
      });
    } else if (rule.kind === "headerContains") {
      const found = res.headers.find(
        ([k]) => k.toLowerCase() === rule.target.trim().toLowerCase()
      );
      const ok = Boolean(found && found[1].includes(rule.expected));
      verdicts.push({
        label: `${t("响应头")} ${rule.target} ${t("包含")} "${rule.expected}"`,
        passed: ok,
      });
    }
  }

  return {
    finalUrl,
    response: {
      status: res.status,
      statusText: res.statusText || (res.status === 200 ? "OK" : ""),
      elapsedMs: res.elapsedMs,
      sizeBytes: res.sizeBytes,
      headers: res.headers,
      body: res.body,
      verdicts,
    },
  };
}

export async function parseApiPasteText(
  trimmed: string,
  t: TranslateFn
): Promise<PastePreviewModel> {
  if (trimmed.startsWith("{")) {
    const json = JSON.parse(trimmed) as {
      info?: { name?: string };
      item?: Array<{
        name?: string;
        request?: {
          method?: string;
          url?: string | { raw?: string };
          header?: Array<{ key?: string; value?: string }>;
          body?: { raw?: string };
        };
      }>;
    };
    const colName = json.info?.name || "Postman";
    const importedReqs: ApiRequestModel[] = (json.item || [])
      .filter((it) => it.request)
      .map((it, idx) => {
        const r = it.request!;
        const rawUrl = typeof r.url === "string" ? r.url : r.url?.raw || "";
        const bodyStr = r.body?.raw || "";
        return {
          ...createEmptyApiRequest(it.name || `Request ${idx + 1}`),
          method: (r.method || "GET").toUpperCase(),
          url: rawUrl,
          headers: (r.header || []).map((h, hi) => ({
            id: `h-${Date.now()}-${hi}`,
            enabled: true,
            key: h.key || "",
            value: h.value || "",
          })),
          bodyKind: bodyStr ? "json" : "none",
          body: bodyStr,
        };
      });
    return {
      collectionName: colName,
      isCollection: true,
      isCurl: false,
      requests: importedReqs,
    };
  }

  const parsed = await callBackend<{
    method: string;
    url: string;
    headers: [string, string][];
    body: string;
  }>("api_parse_curl", { curl: trimmed });
  const nextReq: ApiRequestModel = {
    ...createEmptyApiRequest(parsed.url),
    method: parsed.method,
    url: parsed.url,
    headers: parsed.headers.map(([k, v], idx) => ({
      id: `hdr-${Date.now()}-${idx}`,
      enabled: true,
      key: k,
      value: v,
    })),
    bodyKind: parsed.body
      ? parsed.body.trim().startsWith("{") || parsed.body.trim().startsWith("[")
        ? "json"
        : "text"
      : "none",
    body: parsed.body,
  };
  return {
    collectionName: t("导入的请求"),
    isCollection: false,
    isCurl: true,
    requests: [nextReq],
  };
}
