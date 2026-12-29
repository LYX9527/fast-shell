import type { useI18n } from "../../i18n";
import type {
  ApiEnvironmentModel,
  ApiFieldRow,
  ApiRequestModel,
  NetworkDiagMode,
} from "../../types";

export type TranslateFn = ReturnType<typeof useI18n>["t"];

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

export function substituteApiVars(
  input: string,
  vars: Record<string, string>
): string {
  return input.replace(
    /\{\{\s*(\$?[A-Za-z0-9_.-]+)\s*\}\}/g,
    (_m, k: string) => {
      if (k === "$timestamp") return String(Math.floor(Date.now() / 1000));
      if (k === "$isoTimestamp") return new Date().toISOString();
      if (k === "$uuid") {
        return typeof crypto !== "undefined" &&
          typeof crypto.randomUUID === "function"
          ? crypto.randomUUID()
          : `${Date.now().toString(16)}-${Math.random()
              .toString(16)
              .slice(2, 10)}`;
      }
      if (k === "$randomInt") return String(Math.floor(Math.random() * 1000));
      return k in vars ? vars[k] : `{{${k}}}`;
    }
  );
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
          typeof crypto !== "undefined" &&
          typeof crypto.randomUUID === "function"
            ? crypto.randomUUID()
            : `${Date.now().toString(16)}-${Math.random()
                .toString(16)
                .slice(2, 10)}`;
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
        return {
          host: h,
          port: Number.isFinite(p) && p > 0 ? p : fallbackNoSchemePort,
        };
      }
    }
    return {
      host: cleaned.replace(/^\[|\]$/g, ""),
      port: fallbackNoSchemePort,
    };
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
