import React from "react";
import { Backend } from "../../api";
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
  ConnectionProfile,
} from "../../types";
import {
  compareLosslessJsonExpected,
  resolveLosslessJsonDotPath,
} from "../chrome/jsonLosslessFormatter";

export { parseApiPasteText, parsePowerShellRequest } from "./apiPasteParsers";

export type TranslateFn = ReturnType<typeof useI18n>["t"];

export interface ApiWorkbenchPaneProps {
  request: ApiRequestModel;
  library: ApiLibraryState;
  sshProfiles?: ConnectionProfile[];
  profiles?: ConnectionProfile[];
  onUpdateRequest: (next: ApiRequestModel) => void;
  onDirtyChange?: (dirty: boolean) => void;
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
  timing?: {
    connectMs: number;
    ttfbMs: number;
    downloadMs: number;
    totalMs: number;
  };
  sizeBytes: number;
  headers: [string, string][];
  body: string;
  isBinary: boolean;
  truncatedPreview: boolean;
  reachedDownloadLimit: boolean;
  rawBase64?: string | null;
  cachedBinaryId?: string | null;
  verdicts: { label: string; passed: boolean }[];
  extractedVars: Record<string, string>;
}

export interface PastePreviewModel {
  collectionName: string;
  isCollection: boolean;
  isCurl: boolean;
  sourceKind: "curl" | "powershell" | "postman" | "openapi";
  hasSensitiveHeaders: boolean;
  warnings: string[];
  requests: ApiRequestModel[];
  rootCollection?: ApiCollectionModel;
  suggestedEnvironment?: ApiEnvironmentModel;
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
  return input.replace(/\{\{\s*(\$?[A-Za-z0-9_.-]+)\s*\}\}/g, (_m, k: string) => {
    if (k === "$timestamp") return String(Math.floor(Date.now() / 1000));
    if (k === "$isoTimestamp") return new Date().toISOString();
    if (k === "$uuid") {
      return typeof crypto !== "undefined" && typeof crypto.randomUUID === "function"
        ? crypto.randomUUID()
        : `${Date.now().toString(16)}-${Math.random().toString(16).slice(2, 10)}`;
    }
    if (k === "$randomInt") return String(Math.floor(Math.random() * 1000));
    return k in vars ? vars[k] : `{{${k}}}`;
  });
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
  const method = request.bodyKind === "graphql" ? "POST" : request.method;
  const parts = [`curl -X ${method}`];
  let urlStr = buildFinalApiUrl(request, {});
  if (request.insecureSkipVerify) parts.push("-k");

  // Export Auth configuration cleanly
  if (request.auth.kind === "bearer") {
    const tok = preserveRawHeaders ? "{{BEARER_TOKEN}}" : "<REDACTED>";
    parts.push(`-H 'Authorization: Bearer ${tok}'`);
  } else if (request.auth.kind === "basic") {
    const pw = preserveRawHeaders ? "{{BASIC_PASSWORD}}" : "<REDACTED>";
    parts.push(`-u '${request.auth.username}:${pw}'`);
  } else if (request.auth.kind === "apiKey") {
    const k = request.auth.key || "X-API-Key";
    const v = preserveRawHeaders ? "{{API_KEY}}" : "<REDACTED>";
    if (request.auth.inQuery) {
      urlStr +=
        (urlStr.includes("?") ? "&" : "?") + `${encodeURIComponent(k)}=${v}`;
    } else {
      parts.push(`-H '${k}: ${v}'`);
    }
  }

  parts.push(`'${urlStr.replace(/'/g, "'\\''")}'`);
  for (const h of request.headers) {
    if (!h.enabled || !h.key.trim()) continue;
    const isSensitive = isSensitiveHeaderName(h.key);
    const val = !preserveRawHeaders && isSensitive ? "<REDACTED>" : h.value;
    parts.push(`-H '${h.key.trim()}: ${val}'`);
  }
  if (request.bodyKind === "form") {
    for (const f of request.form) {
      if (!f.enabled || !f.key.trim()) continue;
      parts.push(
        `--data-urlencode '${f.key.trim()}=${f.value.replace(/'/g, "'\\''")}'`
      );
    }
  } else if (request.bodyKind === "multipart") {
    for (const f of request.form) {
      if (!f.enabled || !f.key.trim()) continue;
      if (f.filePath) {
        parts.push(`-F '${f.key.trim()}=@${f.filePath.replace(/'/g, "'\\''")}'`);
      } else {
        parts.push(`-F '${f.key.trim()}=${f.value.replace(/'/g, "'\\''")}'`);
      }
    }
  } else if (request.bodyKind !== "none" && request.body.trim()) {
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
    ["User-Agent", "FastShell/1.0.0"],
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

/**
 * Reusable 3-Phase Post-Response Pipeline (shared by HTTP & gRPC!):
 * 1. Run Variable Extractions (`extractions`) & merge into live `vars`
 * 2. Run HTTP / Payload Assertions (`status`, `maxDurationMs`, `bodyContains`, `header*`, `jsonPath*`)
 * 3. Run SQL & Redis Cross-Stack Assertions (`sqlEquals`, `sqlContains`, `redisExists`, `redisEquals`)
 *    so newly extracted `{{order_id}}` works 100% in the very same request!
 */
export async function runPostResponseExtractionsAndAssertions(params: {
  assertions: ApiAssertionRule[];
  extractions: ApiExtractionRule[];
  status: number;
  elapsedMs: number;
  headers: [string, string][];
  body: string;
  vars: Record<string, string>;
  t: TranslateFn;
}): Promise<{
  extractedVars: Record<string, string>;
  verdicts: { label: string; passed: boolean }[];
}> {
  const { assertions, extractions, status, elapsedMs, headers, body, vars, t } =
    params;

  // STEP 1: Run Variable Extractions FIRST!
  const extractedVars: Record<string, string> = {};
  for (const ext of extractions.filter((e) => e.enabled)) {
    const varName = ext.variable.trim();
    if (!varName || !ext.path.trim()) continue;
    if (ext.source === "header") {
      const hdr = headers.find(
        ([k]) => k.toLowerCase() === ext.path.trim().toLowerCase()
      );
      if (hdr) extractedVars[varName] = hdr[1];
    } else {
      const hit = resolveLosslessJsonDotPath(body, ext.path);
      if (hit.found) {
        extractedVars[varName] = hit.textValue;
      }
    }
  }

  const liveVars: Record<string, string> = { ...vars, ...extractedVars };
  const verdicts: { label: string; passed: boolean }[] = [];
  const activeRules = assertions.filter((a) => a.enabled);

  // STEP 2: Run HTTP / Payload Assertions
  for (const rule of activeRules) {
    if (
      rule.kind === "sqlEquals" ||
      rule.kind === "sqlContains" ||
      rule.kind === "redisExists" ||
      rule.kind === "redisEquals"
    ) {
      continue;
    }
    const expSub = substituteApiVars(rule.expected.trim(), liveVars);
    if (rule.kind === "status") {
      verdicts.push({
        label: `${t("状态码")} == ${expSub}`,
        passed: String(status) === expSub,
      });
    } else if (rule.kind === "maxDurationMs") {
      const maxMs = Number(expSub);
      verdicts.push({
        label: `${t("耗时不超过")} ${expSub} ms (${elapsedMs} ms)`,
        passed: Number.isFinite(maxMs) && maxMs >= 0 && elapsedMs <= maxMs,
      });
    } else if (rule.kind === "bodyContains") {
      const needle = substituteApiVars(rule.expected, liveVars);
      verdicts.push({
        label: `${t("正文包含")} "${needle}"`,
        passed: body.includes(needle),
      });
    } else if (rule.kind === "headerContains" || rule.kind === "headerEquals") {
      const needle = substituteApiVars(rule.expected, liveVars);
      const found = headers.find(
        ([k]) => k.toLowerCase() === rule.target.trim().toLowerCase()
      );
      const ok = Boolean(
        found &&
          (rule.kind === "headerEquals"
            ? found[1] === needle
            : found[1].includes(needle))
      );
      verdicts.push({
        label: `${t("响应头")} ${rule.target} ${
          rule.kind === "headerEquals" ? "==" : t("包含")
        } "${needle}"`,
        passed: ok,
      });
    } else if (rule.kind === "jsonPathEquals" || rule.kind === "jsonPathExists") {
      const hit = resolveLosslessJsonDotPath(body, rule.target);
      const ok =
        rule.kind === "jsonPathExists"
          ? hit.found
          : hit.found && compareLosslessJsonExpected(hit, expSub);
      verdicts.push({
        label:
          rule.kind === "jsonPathExists"
            ? `${t("JSON 路径存在")} ${rule.target}`
            : `${t("JSON 路径等于")} ${rule.target} == ${expSub}`,
        passed: ok,
      });
    }
  }

  // STEP 3: Run SQL & Redis Cross-Stack Assertions (with newly extracted `{{order_id}}` in `liveVars`!)
  for (const rule of activeRules) {
    if (
      (rule.kind === "sqlEquals" || rule.kind === "sqlContains") &&
      rule.profileId
    ) {
      const sqlText = substituteApiVars(rule.target.trim(), liveVars);
      const exp = substituteApiVars(rule.expected.trim(), liveVars);
      try {
        const actual = await Backend.apiE2eAssertSql(rule.profileId, sqlText);
        const passed =
          rule.kind === "sqlEquals"
            ? actual.trim() === exp
            : actual.includes(exp);
        verdicts.push({
          label: `SQL (${sqlText}) → "${actual.trim()}"`,
          passed,
        });
      } catch (err) {
        verdicts.push({
          label: `SQL (${sqlText}) → ${String(err)}`,
          passed: false,
        });
      }
    } else if (
      (rule.kind === "redisExists" || rule.kind === "redisEquals") &&
      rule.profileId
    ) {
      const redisKey = substituteApiVars(rule.target.trim(), liveVars);
      const exp = substituteApiVars(rule.expected, liveVars);
      try {
        const r = await Backend.apiE2eAssertRedis(rule.profileId, redisKey);
        const passed =
          rule.kind === "redisExists"
            ? r.exists
            : r.exists && (r.value ?? "") === exp;
        verdicts.push({
          label:
            rule.kind === "redisExists"
              ? `Redis EXISTS "${redisKey}"`
              : `Redis "${redisKey}" == "${exp}"`,
          passed,
        });
      } catch (err) {
        verdicts.push({
          label: `Redis "${redisKey}" → ${String(err)}`,
          passed: false,
        });
      }
    }
  }

  return { extractedVars, verdicts };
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

  // Optional Pre-Request OAuth2 `client_credentials` Auto-Refresh
  if (
    request.preRequestAuth?.enabled &&
    request.preRequestAuth.tokenUrl.trim()
  ) {
    const pre = request.preRequestAuth;
    const formBody = [
      "grant_type=client_credentials",
      pre.clientId ? `client_id=${encodeURIComponent(substituteApiVars(pre.clientId, vars))}` : "",
      pre.clientSecret
        ? `client_secret=${encodeURIComponent(substituteApiVars(pre.clientSecret, vars))}`
        : "",
      pre.scope ? `scope=${encodeURIComponent(pre.scope)}` : "",
    ]
      .filter(Boolean)
      .join("&");
    try {
      const tokRes = await Backend.apiExecuteRequest<{
        status: number;
        body: string;
      }>({
        method: "POST",
        url: substituteApiVars(pre.tokenUrl.trim(), vars),
        headers: [["Content-Type", "application/x-www-form-urlencoded"]],
        body: formBody,
        insecureSkipVerify: Boolean(request.insecureSkipVerify),
        sshTunnelProfileId: request.sshTunnelProfileId || undefined,
        timeoutMs: 15000,
        followsRedirects: true,
      });
      const hit = resolveLosslessJsonDotPath(
        tokRes.body,
        pre.tokenJsonPath || "access_token"
      );
      if (hit.found && hit.textValue) {
        const hdrName = pre.targetHeader || "Authorization";
        const hdrVal =
          hdrName.toLowerCase() === "authorization"
            ? `Bearer ${hit.textValue}`
            : hit.textValue;
        hdrs.push([hdrName, hdrVal]);
        vars.access_token = hit.textValue;
      }
    } catch {
      // continue to main request
    }
  }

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
  let multipartFields: [string, string][] | undefined;
  let multipartFiles:
    | {
        name: string;
        filePath: string;
        fileName?: string;
        contentType?: string;
      }[]
    | undefined;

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
    multipartFields = [];
    multipartFiles = [];
    for (const f of request.form.filter((x) => x.enabled && x.key.trim())) {
      const fieldName = substituteApiVars(f.key.trim(), vars);
      if (f.filePath) {
        const fileName = f.filePath.split(/[\\/]/).pop() || undefined;
        multipartFiles.push({
          name: fieldName,
          filePath: f.filePath,
          fileName,
        });
      } else {
        multipartFields.push([fieldName, substituteApiVars(f.value, vars)]);
      }
    }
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

  const res = await Backend.apiExecuteRequest<{
    status: number;
    statusText: string;
    elapsedMs: number;
    timing?: {
      connectMs: number;
      ttfbMs: number;
      downloadMs: number;
      totalMs: number;
    };
    sizeBytes: number;
    headers: [string, string][];
    body: string;
    isBinary?: boolean;
    truncatedPreview?: boolean;
    reachedDownloadLimit?: boolean;
    rawBase64?: string | null;
    cachedBinaryId?: string | null;
    assertions: [string, boolean][];
  }>({
    requestId: options?.requestId || null,
    method: request.bodyKind === "graphql" ? "POST" : request.method,
    url: finalUrl,
    headers: hdrs,
    body: bodyPayload,
    multipartFields,
    multipartFiles,
    cookieSessionId: request.keepCookies
      ? request.cookieSessionId || request.id
      : null,
    caPem: request.caPem || "",
    insecureSkipVerify: Boolean(request.insecureSkipVerify),
    sshTunnelProfileId: request.sshTunnelProfileId || undefined,
    k8sTunnelSpec: request.k8sTunnelSpec || undefined,
    timeoutMs: (request.timeoutSec || 30) * 1000,
    expectedStatus: null,
    expectedContains: "",
    followsRedirects: request.followsRedirects,
  });

  const { extractedVars, verdicts } =
    await runPostResponseExtractionsAndAssertions({
      assertions: request.assertions,
      extractions: request.extractions,
      status: res.status,
      elapsedMs: res.elapsedMs,
      headers: res.headers,
      body: res.body,
      vars,
      t,
    });

  return {
    finalUrl,
    response: {
      status: res.status,
      statusText: res.statusText || (res.status === 200 ? "OK" : ""),
      elapsedMs: res.elapsedMs,
      timing: res.timing,
      sizeBytes: res.sizeBytes,
      headers: res.headers,
      body: res.body,
      isBinary: Boolean(res.isBinary),
      truncatedPreview: Boolean(res.truncatedPreview),
      reachedDownloadLimit: Boolean(res.reachedDownloadLimit),
      rawBase64: res.rawBase64 ?? null,
      cachedBinaryId: res.cachedBinaryId ?? null,
      verdicts,
      extractedVars,
    },
  };
}
