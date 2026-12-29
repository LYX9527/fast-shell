import type {
  ApiAuthConfig,
  ApiBodyKind,
  ApiCollectionModel,
  ApiRequestModel,
} from "../../types";
import {
  buildFinalApiUrl,
  isSensitiveHeaderName,
  substituteApiVars,
  type TranslateFn,
} from "./apiQueryUrlSync";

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
        `${encodeURIComponent(k)}=${
          preserveRawHeaders && resolvedSecret ? encodeURIComponent(v) : v
        }`;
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
