import React from "react";
import { Backend, callBackend } from "../../api";
import type { useI18n } from "../../i18n";
import type {
  ApiAssertionRule,
  ApiAuthConfig,
  ApiBodyKind,
  ApiCollectionModel,
  ApiEnvironmentModel,
  ApiExtractionRule,
  ApiLibraryState,
  ApiRequestModel,
} from "../../types";

export { parseApiPasteText, parsePowerShellRequest } from "./apiPasteParsers";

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
  isBinary: boolean;
  truncatedPreview: boolean;
  reachedDownloadLimit: boolean;
  rawBase64?: string | null;
  verdicts: { label: string; passed: boolean }[];
  extractedVars: Record<string, string>;
}

export interface PastePreviewModel {
  collectionName: string;
  isCollection: boolean;
  isCurl: boolean;
  sourceKind: "curl" | "powershell" | "postman";
  hasSensitiveHeaders: boolean;
  warnings: string[];
  requests: ApiRequestModel[];
}

export interface PasteSheetState {
  fromFile: boolean;
  text: string;
  preview: PastePreviewModel | null;
  revealHeaders: boolean;
  keepSensitiveHeaders: boolean;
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

export const SENSITIVE_HEADER_RE =
  /^(authorization|proxy-authorization|cookie|set-cookie|x-api-key|api-key|x-auth-token|token)$/i;

export function isSensitiveHeaderName(name: string): boolean {
  return SENSITIVE_HEADER_RE.test(name.trim());
}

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
      kind: "inherit",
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
        style: { width, background: "var(--fs-surface)", padding: 14, gap: 9 },
        onClick: (e: React.MouseEvent) => e.stopPropagation(),
      },
      React.createElement(
        "div",
        { style: { fontSize: 16, fontWeight: 600, color: "var(--fs-ink)" } },
        title
      ),
      React.createElement(
        "div",
        { style: { fontSize: 11, color: "var(--fs-muted)", lineHeight: 1.45 } },
        note
      ),
      React.createElement(
        "div",
        { style: { display: "flex", flexDirection: "column", gap: 8 } },
        children
      ),
      React.createElement("div", { className: "fs-rule", style: { marginTop: 2 } }),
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
    const isSensitive = isSensitiveHeaderName(h.key);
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
  } else if (bodyKind === "multipart") {
    out.push(["Content-Type", "multipart/form-data"]);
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

export function findCollectionById(
  cols: ApiCollectionModel[],
  id: string
): ApiCollectionModel | null {
  for (const c of cols) {
    if (c.id === id) return c;
    const sub = findCollectionById(c.folders, id);
    if (sub) return sub;
  }
  return null;
}

export function collectCollectionRequests(
  col: ApiCollectionModel
): ApiRequestModel[] {
  const out = [...col.requests];
  for (const sub of col.folders) {
    out.push(...collectCollectionRequests(sub));
  }
  return out;
}

export function resolveInheritedAuth(
  requestId: string,
  collections: ApiCollectionModel[],
  fallbackCollectionId?: string | null
): { auth: ApiAuthConfig; sourceName: string | null } {
  const walk = (
    cols: ApiCollectionModel[],
    ancestors: ApiCollectionModel[]
  ): ApiCollectionModel[] | null => {
    for (const c of cols) {
      const chain = [...ancestors, c];
      if (c.requests.some((r) => r.id === requestId)) return chain;
      const found = walk(c.folders, chain);
      if (found) return found;
    }
    return null;
  };
  let chain = walk(collections, []);
  if (!chain && fallbackCollectionId) {
    const walkById = (
      cols: ApiCollectionModel[],
      ancestors: ApiCollectionModel[]
    ): ApiCollectionModel[] | null => {
      for (const c of cols) {
        const next = [...ancestors, c];
        if (c.id === fallbackCollectionId) return next;
        const found = walkById(c.folders, next);
        if (found) return found;
      }
      return null;
    };
    chain = walkById(collections, []);
  }
  if (!chain || chain.length === 0) {
    const first = collections[0];
    if (first && first.auth.kind !== "inherit" && first.auth.kind !== "none") {
      return { auth: first.auth, sourceName: first.name };
    }
    return {
      auth: { kind: "none", username: "", key: "", inQuery: false, secretId: null },
      sourceName: first?.name ?? null,
    };
  }
  for (let i = chain.length - 1; i >= 0; i--) {
    if (chain[i].auth.kind !== "inherit") {
      return { auth: chain[i].auth, sourceName: chain[i].name };
    }
  }
  return {
    auth: { kind: "none", username: "", key: "", inQuery: false, secretId: null },
    sourceName: chain[0].name,
  };
}

export function resolveJsonDotPath(
  root: unknown,
  rawPath: string
): { found: true; value: unknown } | { found: false } {
  const trimmed = rawPath.trim();
  if (!trimmed) return { found: false };
  if (trimmed === "$") return { found: true, value: root };
  const normalized = (trimmed.startsWith("$.") ? trimmed.slice(2) : trimmed)
    .replace(/\[(\d+)\]/g, ".$1")
    .replace(/^\./, "");
  let cur: unknown = root;
  for (const part of normalized.split(".")) {
    if (!part) return { found: false };
    if (Array.isArray(cur)) {
      if (!/^\d+$/.test(part)) return { found: false };
      const idx = Number(part);
      if (idx < 0 || idx >= cur.length) return { found: false };
      cur = cur[idx];
    } else if (cur !== null && typeof cur === "object") {
      const rec = cur as Record<string, unknown>;
      if (!(part in rec)) return { found: false };
      cur = rec[part];
    } else {
      return { found: false };
    }
  }
  return { found: true, value: cur };
}

function compareJsonExpected(actual: unknown, expectedRaw: string): boolean {
  let target: unknown = expectedRaw;
  try {
    target = JSON.parse(expectedRaw);
  } catch {
    target = expectedRaw;
  }
  if (actual === target) return true;
  if (typeof actual === "object" && actual !== null && typeof target === "object" && target !== null) {
    return JSON.stringify(actual) === JSON.stringify(target);
  }
  return false;
}

export async function resolveEnvironmentVariables(
  activeEnv: ApiEnvironmentModel | null,
  extraVars?: Record<string, string>
): Promise<Record<string, string>> {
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
  if (extraVars) Object.assign(vars, extraVars);
  return vars;
}

export async function executeApiRequest(
  request: ApiRequestModel,
  activeEnv: ApiEnvironmentModel | null,
  t: TranslateFn,
  options?: {
    requestId?: string;
    collections?: ApiCollectionModel[];
    fallbackCollectionId?: string | null;
    extraVars?: Record<string, string>;
  }
): Promise<{ response: ApiResponseData; finalUrl: string }> {
  const vars = await resolveEnvironmentVariables(activeEnv, options?.extraVars);
  let finalUrl = buildFinalApiUrl(request, vars);
  const hdrs: [string, string][] = request.headers
    .filter((h) => h.enabled && h.key.trim())
    .map((h) => [
      substituteApiVars(h.key.trim(), vars),
      substituteApiVars(h.value, vars),
    ]);

  const effectiveAuth =
    request.auth.kind === "inherit"
      ? resolveInheritedAuth(
          request.id,
          options?.collections || [],
          options?.fallbackCollectionId
        ).auth
      : request.auth;

  if (effectiveAuth.kind !== "none" && effectiveAuth.kind !== "inherit" && effectiveAuth.secretId) {
    const secret = await Backend.getApiSecret(effectiveAuth.secretId);
    if (secret) {
      if (effectiveAuth.kind === "bearer") {
        hdrs.push(["Authorization", `Bearer ${secret}`]);
      } else if (effectiveAuth.kind === "basic") {
        hdrs.push(["Authorization", `Basic ${btoa(`${effectiveAuth.username}:${secret}`)}`]);
      } else if (effectiveAuth.kind === "apiKey") {
        const kName = effectiveAuth.key || "X-API-Key";
        if (effectiveAuth.inQuery) {
          finalUrl +=
            (finalUrl.includes("?") ? "&" : "?") +
            `${encodeURIComponent(kName)}=${encodeURIComponent(secret)}`;
        } else {
          hdrs.push([kName, secret]);
        }
      }
    }
  }

  let bodyPayload = "";
  const hasCt = hdrs.some(([k]) => k.toLowerCase() === "content-type");
  if (request.bodyKind === "json") {
    if (!hasCt) hdrs.push(["Content-Type", "application/json"]);
    bodyPayload = substituteApiVars(request.body, vars);
  } else if (request.bodyKind === "text") {
    if (!hasCt) {
      const isXml = request.body.trimStart().startsWith("<");
      hdrs.push([
        "Content-Type",
        isXml ? "application/xml; charset=utf-8" : "text/plain; charset=utf-8",
      ]);
    }
    bodyPayload = substituteApiVars(request.body, vars);
  } else if (request.bodyKind === "form") {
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
  } else if (request.bodyKind === "multipart") {
    const boundary = `----FastShellBoundary${Date.now().toString(16)}`;
    if (!hasCt) hdrs.push(["Content-Type", `multipart/form-data; boundary=${boundary}`]);
    const parts: string[] = [];
    for (const f of request.form.filter((x) => x.enabled && x.key.trim())) {
      const fieldName = substituteApiVars(f.key.trim(), vars).replace(/"/g, "");
      if (f.filePath) {
        const fileName = f.filePath.split(/[\\/]/).pop() || "upload.bin";
        let content = "";
        try {
          content = await Backend.readLocalTextFile(f.filePath);
        } catch {
          content = "";
        }
        parts.push(
          `--${boundary}\r\nContent-Disposition: form-data; name="${fieldName}"; filename="${fileName.replace(
            /"/g,
            ""
          )}"\r\nContent-Type: application/octet-stream\r\n\r\n${content}\r\n`
        );
      } else {
        parts.push(
          `--${boundary}\r\nContent-Disposition: form-data; name="${fieldName}"\r\n\r\n${substituteApiVars(
            f.value,
            vars
          )}\r\n`
        );
      }
    }
    parts.push(`--${boundary}--\r\n`);
    bodyPayload = parts.join("");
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
    isBinary?: boolean;
    truncatedPreview?: boolean;
    reachedDownloadLimit?: boolean;
    rawBase64?: string | null;
    assertions: [string, boolean][];
  }>("api_send_request", {
    req: {
      requestId: options?.requestId || null,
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

  let parsedJson: unknown = undefined;
  let jsonTried = false;
  const getParsedJson = (): { ok: boolean; value: unknown } => {
    if (!jsonTried) {
      jsonTried = true;
      try {
        parsedJson = JSON.parse(res.body);
      } catch {
        parsedJson = undefined;
      }
    }
    return { ok: parsedJson !== undefined, value: parsedJson };
  };

  const verdicts: { label: string; passed: boolean }[] = [];
  for (const rule of request.assertions.filter((a: ApiAssertionRule) => a.enabled)) {
    if (rule.kind === "status") {
      verdicts.push({
        label: `${t("状态码")} == ${rule.expected.trim()}`,
        passed: String(res.status) === rule.expected.trim(),
      });
    } else if (rule.kind === "maxDurationMs") {
      const maxMs = Number(rule.expected.trim());
      verdicts.push({
        label: `${t("耗时不超过")} ${rule.expected.trim()} ms (${res.elapsedMs} ms)`,
        passed: Number.isFinite(maxMs) && maxMs >= 0 && res.elapsedMs <= maxMs,
      });
    } else if (rule.kind === "bodyContains") {
      verdicts.push({
        label: `${t("正文包含")} "${rule.expected}"`,
        passed: res.body.includes(rule.expected),
      });
    } else if (rule.kind === "headerContains" || rule.kind === "headerEquals") {
      const found = res.headers.find(
        ([k]) => k.toLowerCase() === rule.target.trim().toLowerCase()
      );
      const ok = Boolean(
        found &&
          (rule.kind === "headerEquals"
            ? found[1] === rule.expected
            : found[1].includes(rule.expected))
      );
      verdicts.push({
        label: `${t("响应头")} ${rule.target} ${
          rule.kind === "headerEquals" ? "==" : t("包含")
        } "${rule.expected}"`,
        passed: ok,
      });
    } else if (rule.kind === "jsonPathEquals" || rule.kind === "jsonPathExists") {
      const j = getParsedJson();
      const hit = j.ok ? resolveJsonDotPath(j.value, rule.target) : { found: false as const };
      const ok =
        rule.kind === "jsonPathExists"
          ? hit.found
          : hit.found && compareJsonExpected(hit.value, rule.expected);
      verdicts.push({
        label:
          rule.kind === "jsonPathExists"
            ? `${t("JSON 路径存在")} ${rule.target}`
            : `${t("JSON 路径等于")} ${rule.target} == ${rule.expected}`,
        passed: ok,
      });
    }
  }

  const extractedVars: Record<string, string> = {};
  for (const ext of request.extractions.filter((e: ApiExtractionRule) => e.enabled)) {
    const varName = ext.variable.trim();
    if (!varName || !ext.path.trim()) continue;
    if (ext.source === "header") {
      const hdr = res.headers.find(
        ([k]) => k.toLowerCase() === ext.path.trim().toLowerCase()
      );
      if (hdr) extractedVars[varName] = hdr[1];
    } else {
      const j = getParsedJson();
      if (j.ok) {
        const hit = resolveJsonDotPath(j.value, ext.path);
        if (hit.found) {
          extractedVars[varName] =
            hit.value === null
              ? "null"
              : typeof hit.value === "object"
              ? JSON.stringify(hit.value)
              : String(hit.value);
        }
      }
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
      isBinary: Boolean(res.isBinary),
      truncatedPreview: Boolean(res.truncatedPreview),
      reachedDownloadLimit: Boolean(res.reachedDownloadLimit),
      rawBase64: res.rawBase64 ?? null,
      verdicts,
      extractedVars,
    },
  };
}
