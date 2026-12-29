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
  ApiFieldRow,
  ApiLibraryState,
  ApiRequestModel,
  ConnectionProfile,
  NetworkDiagMode,
} from "../../types";

declare module "../../types" {
  interface ApiFieldRow {
    secret?: boolean;
  }
  interface ApiHistoryEntry {
    responseBody?: string;
    responseStatus?: number;
    responseStatusText?: string;
    responseTruncated?: boolean;
  }
  interface ApiAssertionRule {
    retryMs?: number;
  }
}

declare module "../../types/tier3CloudAndIncidentTypes" {
  interface ApiPreRequestOAuthConfig {
    secretId?: string | null;
  }
}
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
  /^(authorization|proxy-authorization|cookie|set-cookie|x-api-key|api-key|x-auth-token)$/i;

export const SENSITIVE_HEADER_SUBSTR_RE =
  /(token|secret|password|passwd|key)/i;

export function isSensitiveHeaderName(name: string): boolean {
  const trimmed = name.trim();
  if (!trimmed) return false;
  return (
    SENSITIVE_HEADER_RE.test(trimmed) ||
    SENSITIVE_HEADER_SUBSTR_RE.test(trimmed)
  );
}

export function preOauthSecretKey(requestId: string): string {
  return `pre_oauth:${requestId || "default"}`;
}

interface PreOAuthCachedTokenEntry {
  accessToken: string;
  expiresAtMs: number;
}

const preOauthTokenCache = new Map<string, PreOAuthCachedTokenEntry>();

export function invalidatePreOAuthTokenCache(requestId?: string): void {
  if (!requestId) {
    preOauthTokenCache.clear();
    return;
  }
  const prefix = `${requestId}::`;
  for (const k of Array.from(preOauthTokenCache.keys())) {
    if (k.startsWith(prefix)) {
      preOauthTokenCache.delete(k);
    }
  }
}

export function resolveSyncEnvVars(
  activeEnv?: ApiEnvironmentModel | null,
  extraVars?: Record<string, string>
): Record<string, string> {
  const vars: Record<string, string> = {};
  if (activeEnv) {
    for (const v of activeEnv.variables) {
      if (v.enabled && v.key.trim() && !v.secret) {
        vars[v.key.trim()] = v.value;
      }
    }
  }
  if (extraVars) Object.assign(vars, extraVars);
  return vars;
}

export function parseDiagTargetFromUrl(
  rawUrlOrEndpoint: string,
  vars: Record<string, string> = {},
  fallbackNoSchemePort = 443,
  fallbackTls = false
): { host: string; port: number | null } | null {
  const expanded = substituteApiVars(rawUrlOrEndpoint.trim(), vars).trim();
  if (!expanded || expanded.startsWith("{{")) return null;
  try {
    const hasScheme = /^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//.test(expanded);
    const normalized = hasScheme
      ? expanded
          .replace(/^grpcs:\/\//i, "https://")
          .replace(/^(grpc|h2c):\/\//i, "http://")
          .replace(/^wss:\/\//i, "https://")
          .replace(/^ws:\/\//i, "http://")
      : `${fallbackTls ? "https" : "http"}://${expanded}`;
    const u = new URL(normalized);
    const host = u.hostname.replace(/^\[|\]$/g, "").trim();
    if (!host) return null;
    const port = u.port
      ? Number(u.port)
      : hasScheme
      ? u.protocol === "https:"
        ? 443
        : 80
      : fallbackNoSchemePort;
    return {
      host,
      port: Number.isFinite(port) && port > 0 ? port : null,
    };
  } catch {
    const cleaned = expanded.split("/")[0]?.trim() || "";
    if (!cleaned) return null;
    const colonIdx = cleaned.lastIndexOf(":");
    if (colonIdx > 0 && !cleaned.endsWith("]")) {
      const h = cleaned.slice(0, colonIdx).replace(/^\[|\]$/g, "").trim();
      const p = Number(cleaned.slice(colonIdx + 1));
      if (h) {
        return { host: h, port: Number.isFinite(p) && p > 0 ? p : fallbackNoSchemePort };
      }
    }
    return { host: cleaned.replace(/^\[|\]$/g, ""), port: fallbackNoSchemePort };
  }
}

export function dispatchOpenNetDiag(detail: {
  host: string;
  port?: number | null;
  mode?: NetworkDiagMode;
}): void {
  if (typeof window === "undefined" || !detail.host.trim()) return;
  window.dispatchEvent(
    new CustomEvent("fastshell:open-netdiag", {
      detail: {
        host: detail.host.trim(),
        port: detail.port ?? null,
        mode: detail.mode || "tcpMatrix",
      },
    })
  );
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

export function substituteSqlApiVars(
  sqlTemplate: string,
  vars: Record<string, string>
): string {
  return sqlTemplate.replace(
    /\{\{\s*(\$?[A-Za-z0-9_.-]+)\s*\}\}/g,
    (_m, k: string) => {
      let resolved: string | null = null;
      if (k === "$timestamp") resolved = String(Math.floor(Date.now() / 1000));
      else if (k === "$isoTimestamp") resolved = new Date().toISOString();
      else if (k === "$uuid") {
        resolved =
          typeof crypto !== "undefined" && typeof crypto.randomUUID === "function"
            ? crypto.randomUUID()
            : `${Date.now().toString(16)}-${Math.random().toString(16).slice(2, 10)}`;
      } else if (k === "$randomInt") {
        resolved = String(Math.floor(Math.random() * 1000));
      } else if (k in vars) {
        resolved = vars[k];
      }
      if (resolved === null) return `{{${k}}}`;
      // Escape single quotes as '' (and strip NUL) to prevent syntax breakage or SQL literal breakout
      return resolved.replace(/\0/g, "").replace(/'/g, "''");
    }
  );
}

export interface SplitApiUrlParts {
  base: string;
  query: string | null;
  fragment: string;
}

export function splitApiUrlParts(rawUrl: string): SplitApiUrlParts {
  const hashIdx = rawUrl.indexOf("#");
  const beforeFrag = hashIdx >= 0 ? rawUrl.slice(0, hashIdx) : rawUrl;
  const fragment = hashIdx >= 0 ? rawUrl.slice(hashIdx) : "";
  const qIdx = beforeFrag.indexOf("?");
  if (qIdx >= 0) {
    return {
      base: beforeFrag.slice(0, qIdx),
      query: beforeFrag.slice(qIdx + 1),
      fragment,
    };
  }
  return { base: beforeFrag, query: null, fragment };
}

export function baseApiUrlIsBlank(rawUrl: string): boolean {
  return splitApiUrlParts(rawUrl.trim()).base.trim().length === 0;
}

function isApiQueryRowEmpty(row: ApiFieldRow): boolean {
  return !row.key && !row.value && !row.filePath;
}

export function encodeDisplayQueryPart(raw: string, isKey: boolean): string {
  if (!raw) return "";
  const encodeLiteralChunk = (chunk: string): string => {
    let out = "";
    for (const ch of chunk) {
      const cp = ch.codePointAt(0) ?? 0;
      if (cp < 0x80) {
        const mustEncode =
          cp <= 0x20 ||
          cp === 0x7f ||
          ch === "#" ||
          ch === "%" ||
          ch === "&" ||
          ch === "+" ||
          ch === '"' ||
          ch === "<" ||
          ch === ">" ||
          ch === "[" ||
          ch === "\\" ||
          ch === "]" ||
          ch === "^" ||
          ch === "`" ||
          ch === "|" ||
          (isKey && ch === "=");
        if (mustEncode) {
          out += `%${cp.toString(16).toUpperCase().padStart(2, "0")}`;
        } else {
          out += ch;
        }
      } else {
        out += ch;
      }
    }
    return out;
  };

  let out = "";
  let cursor = 0;
  while (cursor < raw.length) {
    const open = raw.indexOf("{{", cursor);
    if (open < 0) {
      out += encodeLiteralChunk(raw.slice(cursor));
      break;
    }
    const close = raw.indexOf("}}", open + 2);
    if (close < 0) {
      out += encodeLiteralChunk(raw.slice(cursor));
      break;
    }
    out += encodeLiteralChunk(raw.slice(cursor, open));
    out += raw.slice(open, close + 2);
    cursor = close + 2;
  }
  return out;
}

export function decodeQueryPartForgiving(raw: string): string {
  if (!raw || !raw.includes("%")) return raw;
  const encoder = new TextEncoder();
  const decoder = new TextDecoder("utf-8", { fatal: false });
  const bytes: number[] = [];
  let i = 0;
  const hexVal = (code: number): number => {
    if (code >= 48 && code <= 57) return code - 48;
    if (code >= 65 && code <= 70) return code - 55;
    if (code >= 97 && code <= 102) return code - 87;
    return -1;
  };
  while (i < raw.length) {
    if (raw.charCodeAt(i) === 37 && i + 2 < raw.length) {
      const hi = hexVal(raw.charCodeAt(i + 1));
      const lo = hexVal(raw.charCodeAt(i + 2));
      if (hi >= 0 && lo >= 0) {
        bytes.push((hi << 4) | lo);
        i += 3;
        continue;
      }
    }
    const cp = raw.codePointAt(i) ?? 0;
    const ch = String.fromCodePoint(cp);
    for (const b of encoder.encode(ch)) bytes.push(b);
    i += ch.length;
  }
  return decoder.decode(new Uint8Array(bytes));
}

export function applyQueryRowsToUrl(
  currentUrl: string,
  queryRows: ApiFieldRow[]
): string {
  const parts = splitApiUrlParts(currentUrl);
  const active = queryRows.filter(
    (q) => q.enabled && !q.secret && !isApiQueryRowEmpty(q)
  );
  if (active.length === 0) {
    return `${parts.base}${parts.fragment}`;
  }
  const qs = active
    .map(
      (q) =>
        `${encodeDisplayQueryPart(q.key, true)}=${encodeDisplayQueryPart(
          q.value,
          false
        )}`
    )
    .join("&");
  return `${parts.base}?${qs}${parts.fragment}`;
}

export function mergeUrlIntoQueryRows(
  newUrl: string,
  existingRows: ApiFieldRow[]
): ApiFieldRow[] {
  const parts = splitApiUrlParts(newUrl);
  const parsedPairs: { key: string; value: string }[] = [];
  if (parts.query && parts.query.length > 0) {
    for (const seg of parts.query.split("&")) {
      if (!seg) continue;
      const eq = seg.indexOf("=");
      if (eq >= 0) {
        const key = decodeQueryPartForgiving(seg.slice(0, eq));
        const value = decodeQueryPartForgiving(seg.slice(eq + 1));
        if (key || value) parsedPairs.push({ key, value });
      } else {
        const key = decodeQueryPartForgiving(seg);
        if (key) parsedPairs.push({ key, value: "" });
      }
    }
  }

  const oldActive = existingRows.filter(
    (r) => r.enabled && !r.secret && !isApiQueryRowEmpty(r)
  );
  const nextActive: ApiFieldRow[] = [];

  if (parsedPairs.length === oldActive.length) {
    for (let idx = 0; idx < parsedPairs.length; idx++) {
      nextActive.push({
        ...oldActive[idx],
        enabled: true,
        key: parsedPairs[idx].key,
        value: parsedPairs[idx].value,
      });
    }
  } else {
    const used = new Set<number>();
    let seq = 0;
    for (const pair of parsedPairs) {
      const hitIdx = oldActive.findIndex(
        (r, i) => !used.has(i) && r.key === pair.key
      );
      if (hitIdx >= 0) {
        used.add(hitIdx);
        nextActive.push({
          ...oldActive[hitIdx],
          enabled: true,
          key: pair.key,
          value: pair.value,
        });
      } else {
        nextActive.push({
          id: `qry-${Date.now()}-${seq++}-${Math.random()
            .toString(36)
            .slice(2, 6)}`,
          enabled: true,
          key: pair.key,
          value: pair.value,
        });
      }
    }
  }

  const merged: ApiFieldRow[] = [];
  let activeCursor = 0;
  for (const row of existingRows) {
    if (!row.enabled || row.secret) {
      merged.push(row);
    } else if (!isApiQueryRowEmpty(row)) {
      if (activeCursor < nextActive.length) {
        merged.push(nextActive[activeCursor++]);
      }
    }
  }
  while (activeCursor < nextActive.length) {
    merged.push(nextActive[activeCursor++]);
  }
  return merged;
}

export function normalizeApiRequestUrlAndQuery(
  request: ApiRequestModel
): ApiRequestModel {
  if (request.query.length > 0) {
    const syncedUrl = applyQueryRowsToUrl(request.url, request.query);
    if (syncedUrl !== request.url) {
      return { ...request, url: syncedUrl };
    }
    return request;
  }
  const parts = splitApiUrlParts(request.url);
  if (parts.query && parts.query.length > 0) {
    const syncedQuery = mergeUrlIntoQueryRows(request.url, []);
    if (syncedQuery.length > 0) {
      return { ...request, query: syncedQuery };
    }
  }
  return request;
}

function encodeWireQueryComponent(
  raw: string,
  preserveTemplates: boolean
): string {
  if (!preserveTemplates || !raw.includes("{{")) {
    return encodeURIComponent(raw);
  }
  let out = "";
  let cursor = 0;
  while (cursor < raw.length) {
    const open = raw.indexOf("{{", cursor);
    if (open < 0) {
      out += encodeURIComponent(raw.slice(cursor));
      break;
    }
    const close = raw.indexOf("}}", open + 2);
    if (close < 0) {
      out += encodeURIComponent(raw.slice(cursor));
      break;
    }
    out += encodeURIComponent(raw.slice(cursor, open));
    out += raw.slice(open, close + 2);
    cursor = close + 2;
  }
  return out;
}

export function buildFinalApiUrl(
  request: ApiRequestModel,
  vars: Record<string, string>,
  options?: { preserveTemplates?: boolean }
): string {
  const preserveTemplates = Boolean(options?.preserveTemplates);
  const trimmed = request.url.trim();
  if (request.query.length === 0) {
    return substituteApiVars(trimmed, vars);
  }
  const parts = splitApiUrlParts(trimmed);
  const base = substituteApiVars(parts.base, vars);
  const activeQuery = request.query.filter(
    (q) => q.enabled && !isApiQueryRowEmpty(q)
  );
  if (activeQuery.length === 0) {
    return base;
  }
  const qs = activeQuery
    .map(
      (q) =>
        `${encodeWireQueryComponent(
          substituteApiVars(q.key.trim(), vars),
          preserveTemplates
        )}=${encodeWireQueryComponent(
          substituteApiVars(q.value, vars),
          preserveTemplates
        )}`
    )
    .join("&");
  return `${base}?${qs}`;
}

export function hasEffectiveApiRequestBody(request: ApiRequestModel): boolean {
  const effectiveMethod = (
    request.bodyKind === "graphql" ? "POST" : request.method || "GET"
  )
    .trim()
    .toUpperCase();
  if (effectiveMethod === "HEAD") return false;
  if (request.bodyKind === "none") return false;
  if (request.bodyKind === "json") return request.body.trim().length > 0;
  if (request.bodyKind === "text" || request.bodyKind === "graphql") {
    return request.body.length > 0;
  }
  if (request.bodyKind === "form" || request.bodyKind === "multipart") {
    return request.form.some(
      (f) => f.enabled && (f.key.trim().length > 0 || Boolean(f.filePath))
    );
  }
  return false;
}

export function buildApiCurlString(
  request: ApiRequestModel,
  preserveRawHeaders: boolean,
  options?: {
    envVars?: Record<string, string>;
    resolvedAuth?: ApiAuthConfig;
    authSecret?: string | null;
  }
): string {
  const vars = options?.envVars || {};
  const method =
    request.bodyKind === "graphql"
      ? "POST"
      : substituteApiVars(request.method, vars) || "GET";
  const isHead = method.trim().toUpperCase() === "HEAD";
  const parts = [`curl -X ${method}`];
  let urlStr = buildFinalApiUrl(request, vars, { preserveTemplates: true });
  if (request.insecureSkipVerify) parts.push("-k");

  const auth = options?.resolvedAuth || request.auth;
  const resolvedSecret = options?.authSecret
    ? substituteApiVars(options.authSecret, vars)
    : null;

  if (auth.kind === "bearer") {
    const tok = preserveRawHeaders
      ? resolvedSecret || "{{BEARER_TOKEN}}"
      : "<REDACTED>";
    parts.push(`-H 'Authorization: Bearer ${tok.replace(/'/g, "'\\''")}'`);
  } else if (auth.kind === "basic") {
    const user = substituteApiVars(auth.username || "", vars);
    const pw = preserveRawHeaders
      ? resolvedSecret || "{{BASIC_PASSWORD}}"
      : "<REDACTED>";
    parts.push(`-u '${`${user}:${pw}`.replace(/'/g, "'\\''")}'`);
  } else if (auth.kind === "apiKey") {
    const k = substituteApiVars(auth.key || "X-API-Key", vars);
    const v = preserveRawHeaders
      ? resolvedSecret || "{{API_KEY}}"
      : "<REDACTED>";
    if (auth.inQuery) {
      urlStr +=
        (urlStr.includes("?") ? "&" : "?") +
        `${encodeURIComponent(k)}=${preserveRawHeaders && resolvedSecret ? encodeURIComponent(v) : v}`;
    } else {
      parts.push(`-H '${`${k}: ${v}`.replace(/'/g, "'\\''")}'`);
    }
  }

  parts.push(`'${urlStr.replace(/'/g, "'\\''")}'`);
  let hasContentType = false;
  for (const h of request.headers) {
    if (!h.enabled || !h.key.trim()) continue;
    const k = substituteApiVars(h.key.trim(), vars);
    if (k.toLowerCase() === "content-type") hasContentType = true;
    const isSensitive = isSensitiveHeaderName(k);
    const val =
      !preserveRawHeaders && isSensitive
        ? "<REDACTED>"
        : substituteApiVars(h.value, vars);
    parts.push(`-H '${`${k}: ${val}`.replace(/'/g, "'\\''")}'`);
  }

  if (!isHead) {
    if (request.bodyKind === "form") {
      for (const f of request.form) {
        if (!f.enabled || !f.key.trim()) continue;
        const fk = substituteApiVars(f.key.trim(), vars);
        const fv = substituteApiVars(f.value, vars);
        parts.push(
          `--data-urlencode '${`${fk}=${fv}`.replace(/'/g, "'\\''")}'`
        );
      }
    } else if (request.bodyKind === "multipart") {
      for (const f of request.form) {
        if (!f.enabled || !f.key.trim()) continue;
        const fk = substituteApiVars(f.key.trim(), vars);
        if (f.filePath) {
          const fp = substituteApiVars(f.filePath, vars);
          parts.push(`-F '${`${fk}=@${fp}`.replace(/'/g, "'\\''")}'`);
        } else {
          const fv = substituteApiVars(f.value, vars);
          parts.push(`-F '${`${fk}=${fv}`.replace(/'/g, "'\\''")}'`);
        }
      }
    } else if (request.bodyKind === "graphql") {
      if (request.body.trim()) {
        if (!hasContentType) {
          parts.push("-H 'Content-Type: application/json'");
        }
        let parsedVars: unknown = {};
        try {
          const rawVars = substituteApiVars(
            request.graphQLVariables || "",
            vars
          ).trim();
          parsedVars = rawVars ? JSON.parse(rawVars) : {};
        } catch {
          parsedVars = {};
        }
        const gqlPayload = JSON.stringify({
          query: substituteApiVars(request.body, vars),
          variables: parsedVars,
        });
        parts.push(`-d '${gqlPayload.replace(/'/g, "'\\''")}'`);
      }
    } else if (request.bodyKind !== "none" && request.body.trim()) {
      if (!hasContentType && request.bodyKind === "json") {
        parts.push("-H 'Content-Type: application/json'");
      }
      const expandedBody = substituteApiVars(request.body, vars);
      parts.push(`-d '${expandedBody.replace(/'/g, "'\\''")}'`);
    }
  }
  return parts.join(" \\\n  ");
}

export function buildAutomaticHeaders(
  bodyKind: ApiBodyKind,
  t: TranslateFn,
  hasEffectiveBody = true
): [string, string][] {
  const out: [string, string][] = [
    ["Host", t("从请求地址计算")],
    ["User-Agent", "FastShell/1.0.0"],
    ["Accept", "*/*"],
    ["Accept-Encoding", "gzip, deflate, br"],
    ["Connection", "keep-alive"],
  ];
  if (hasEffectiveBody) {
    if (bodyKind === "json" || bodyKind === "graphql") {
      out.push(["Content-Type", "application/json"]);
    } else if (bodyKind === "form") {
      out.push(["Content-Type", "application/x-www-form-urlencoded"]);
    } else if (bodyKind === "multipart") {
      out.push(["Content-Type", "multipart/form-data"]);
    } else if (bodyKind === "text") {
      out.push(["Content-Type", "text/plain; charset=utf-8"]);
    }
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
  protocol?: "http" | "grpc";
}): Promise<{
  extractedVars: Record<string, string>;
  verdicts: { label: string; passed: boolean }[];
}> {
  const {
    assertions,
    extractions,
    status,
    elapsedMs,
    headers,
    body,
    vars,
    t,
    protocol = "http",
  } = params;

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
      const statusLabel =
        protocol === "grpc" ? `gRPC ${t("状态码")}` : t("状态码");
      verdicts.push({
        label: `${statusLabel} == ${expSub}`,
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

  // STEP 3: Run SQL & Redis Cross-Stack Assertions (with safe SQL quote escaping + retry backoff polling!)
  const sleepMs = (ms: number) =>
    new Promise<void>((resolve) => setTimeout(resolve, ms));

  for (const rule of activeRules) {
    const maxRetryMs = Math.max(
      0,
      Math.min(10000, Math.floor(Number(rule.retryMs) || 0))
    );

    if (
      (rule.kind === "sqlEquals" || rule.kind === "sqlContains") &&
      rule.profileId
    ) {
      const sqlText = substituteSqlApiVars(rule.target.trim(), liveVars);
      const exp = substituteApiVars(rule.expected.trim(), liveVars);
      const startedAt = Date.now();
      let delayMs = 250;
      let attempts = 0;
      let finalPassed = false;
      let finalLabel = `SQL (${sqlText})`;

      while (true) {
        attempts += 1;
        let nonRetryableErr = false;
        try {
          const actual = await Backend.apiE2eAssertSql(rule.profileId, sqlText);
          finalPassed =
            rule.kind === "sqlEquals"
              ? actual.trim() === exp
              : actual.includes(exp);
          finalLabel = `SQL (${sqlText}) → "${actual.trim()}"`;
        } catch (err) {
          const errMsg = String(err);
          finalPassed = false;
          finalLabel = `SQL (${sqlText}) → ${errMsg}`;
          if (/E2E SQL assertion|cannot be empty|Unterminated/i.test(errMsg)) {
            nonRetryableErr = true;
          }
        }
        const elapsed = Date.now() - startedAt;
        if (finalPassed || nonRetryableErr || maxRetryMs <= 0 || elapsed >= maxRetryMs) {
          if (attempts > 1) {
            finalLabel += ` (${attempts} tries, ${elapsed} ms)`;
          }
          break;
        }
        await sleepMs(Math.min(delayMs, maxRetryMs - elapsed));
        delayMs = Math.min(400, Math.round(delayMs * 1.15));
      }
      verdicts.push({ label: finalLabel, passed: finalPassed });
    } else if (
      (rule.kind === "redisExists" || rule.kind === "redisEquals") &&
      rule.profileId
    ) {
      const redisKey = substituteApiVars(rule.target.trim(), liveVars);
      const exp = substituteApiVars(rule.expected, liveVars);
      const startedAt = Date.now();
      let delayMs = 250;
      let attempts = 0;
      let finalPassed = false;
      let finalLabel = `Redis "${redisKey}"`;

      while (true) {
        attempts += 1;
        try {
          const r = await Backend.apiE2eAssertRedis(rule.profileId, redisKey);
          finalPassed =
            rule.kind === "redisExists"
              ? r.exists
              : r.exists && (r.value ?? "") === exp;
          finalLabel =
            rule.kind === "redisExists"
              ? `Redis EXISTS "${redisKey}"`
              : `Redis "${redisKey}" == "${exp}" (actual: ${
                  r.exists ? `"${r.value ?? ""}"` : "nil"
                })`;
        } catch (err) {
          finalPassed = false;
          finalLabel = `Redis "${redisKey}" → ${String(err)}`;
        }
        const elapsed = Date.now() - startedAt;
        if (finalPassed || maxRetryMs <= 0 || elapsed >= maxRetryMs) {
          if (attempts > 1) {
            finalLabel += ` (${attempts} tries, ${elapsed} ms)`;
          }
          break;
        }
        await sleepMs(Math.min(delayMs, maxRetryMs - elapsed));
        delayMs = Math.min(400, Math.round(delayMs * 1.15));
      }
      verdicts.push({ label: finalLabel, passed: finalPassed });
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

  // Optional Pre-Request OAuth2 `client_credentials` Auto-Refresh (Vault-backed + expires_in memory cache)
  if (
    request.preRequestAuth?.enabled &&
    request.preRequestAuth.tokenUrl.trim()
  ) {
    const pre = request.preRequestAuth;
    const resolvedTokenUrl = substituteApiVars(pre.tokenUrl.trim(), vars);
    const resolvedClientId = pre.clientId
      ? substituteApiVars(pre.clientId, vars)
      : "";
    const resolvedScope = pre.scope ? substituteApiVars(pre.scope, vars) : "";

    const vaultKey = pre.secretId || preOauthSecretKey(request.id);
    let rawSecret = await Backend.getApiSecret(vaultKey);
    if ((!rawSecret || !rawSecret.length) && pre.clientSecret) {
      // Backward compatibility for legacy JSON plaintext clientSecret -> opportunistically migrate to SecretVault
      rawSecret = pre.clientSecret;
      void Backend.setApiSecret(vaultKey, pre.clientSecret).catch(() => {});
    }
    const resolvedClientSecret = rawSecret
      ? substituteApiVars(rawSecret, vars)
      : "";

    const cacheKey = `${request.id}::${resolvedTokenUrl}::${resolvedClientId}::${resolvedScope}`;
    const cached = preOauthTokenCache.get(cacheKey);
    let accessToken = "";

    if (cached && Date.now() < cached.expiresAtMs) {
      accessToken = cached.accessToken;
    } else {
      const formBody = [
        "grant_type=client_credentials",
        resolvedClientId
          ? `client_id=${encodeURIComponent(resolvedClientId)}`
          : "",
        resolvedClientSecret
          ? `client_secret=${encodeURIComponent(resolvedClientSecret)}`
          : "",
        resolvedScope ? `scope=${encodeURIComponent(resolvedScope)}` : "",
      ]
        .filter(Boolean)
        .join("&");

      let tokRes: { status: number; statusText?: string; body: string };
      try {
        tokRes = await Backend.apiExecuteRequest<{
          status: number;
          statusText?: string;
          body: string;
        }>({
          method: "POST",
          url: resolvedTokenUrl,
          headers: [["Content-Type", "application/x-www-form-urlencoded"]],
          body: formBody,
          caPem: request.caPem || "",
          insecureSkipVerify: Boolean(request.insecureSkipVerify),
          sshTunnelProfileId: request.sshTunnelProfileId || undefined,
          k8sTunnelSpec: request.k8sTunnelSpec || undefined,
          timeoutMs: 15000,
          followsRedirects: true,
        });
      } catch (err) {
        throw new Error(
          `Pre-Request OAuth2 token fetch failed (${resolvedTokenUrl}): ${
            err instanceof Error ? err.message : String(err)
          }`
        );
      }

      if (tokRes.status < 200 || tokRes.status >= 300) {
        throw new Error(
          `Pre-Request OAuth2 token endpoint returned HTTP ${tokRes.status}${
            tokRes.statusText ? ` ${tokRes.statusText}` : ""
          }: ${(tokRes.body || "").slice(0, 320)}`
        );
      }

      const tokenPath = pre.tokenJsonPath || "access_token";
      const hit = resolveLosslessJsonDotPath(tokRes.body, tokenPath);
      if (!hit.found || !hit.textValue) {
        throw new Error(
          `Pre-Request OAuth2 token missing at JSON path "${tokenPath}": ${(
            tokRes.body || ""
          ).slice(0, 320)}`
        );
      }
      accessToken = hit.textValue;

      const expHit = resolveLosslessJsonDotPath(tokRes.body, "expires_in");
      const expiresInSec = expHit.found ? Number(expHit.textValue) : NaN;
      if (Number.isFinite(expiresInSec) && expiresInSec > 30) {
        preOauthTokenCache.set(cacheKey, {
          accessToken,
          expiresAtMs: Date.now() + (expiresInSec - 30) * 1000,
        });
      } else {
        preOauthTokenCache.delete(cacheKey);
      }
    }

    const hdrName = (pre.targetHeader || "Authorization").trim() || "Authorization";
    const hdrVal =
      hdrName.toLowerCase() === "authorization"
        ? `Bearer ${accessToken}`
        : accessToken;
    const existIdx = hdrs.findIndex(
      ([k]) => k.toLowerCase() === hdrName.toLowerCase()
    );
    if (existIdx >= 0) {
      hdrs[existIdx] = [hdrName, hdrVal];
    } else {
      hdrs.push([hdrName, hdrVal]);
    }
    vars.access_token = accessToken;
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

  const effectiveMethod = (
    request.bodyKind === "graphql" ? "POST" : request.method || "GET"
  ).trim();
  const isHead = effectiveMethod.toUpperCase() === "HEAD";
  const hasCt = hdrs.some(([k]) => k.toLowerCase() === "content-type");
  if (!isHead) {
    if (request.bodyKind === "json") {
      const expanded = substituteApiVars(request.body, vars);
      if (expanded.trim().length > 0) {
        if (!hasCt) hdrs.push(["Content-Type", "application/json"]);
        bodyPayload = expanded;
      }
    } else if (request.bodyKind === "text") {
      const expanded = substituteApiVars(request.body, vars);
      if (expanded.length > 0) {
        if (!hasCt) {
          const isXml = expanded.trimStart().startsWith("<");
          hdrs.push([
            "Content-Type",
            isXml
              ? "application/xml; charset=utf-8"
              : "text/plain; charset=utf-8",
          ]);
        }
        bodyPayload = expanded;
      }
    } else if (request.bodyKind === "form") {
      const activeForm = request.form.filter(
        (f) => f.enabled && f.key.trim().length > 0
      );
      if (activeForm.length > 0) {
        if (!hasCt) {
          hdrs.push(["Content-Type", "application/x-www-form-urlencoded"]);
        }
        bodyPayload = activeForm
          .map(
            (f) =>
              `${encodeURIComponent(
                substituteApiVars(f.key.trim(), vars)
              )}=${encodeURIComponent(substituteApiVars(f.value, vars))}`
          )
          .join("&");
      }
    } else if (request.bodyKind === "multipart") {
      const activeForm = request.form.filter(
        (x) => x.enabled && (x.key.trim().length > 0 || Boolean(x.filePath))
      );
      if (activeForm.length > 0) {
        multipartFields = [];
        multipartFiles = [];
        for (const f of activeForm) {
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
      }
    } else if (request.bodyKind === "graphql") {
      const expandedQuery = substituteApiVars(request.body, vars);
      if (expandedQuery.trim().length > 0) {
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
          query: expandedQuery,
          variables: parsedVars,
        });
      }
    }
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
