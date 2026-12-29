import { Backend } from "../../api";
import type {
  ApiAssertionRule,
  ApiAuthConfig,
  ApiCollectionModel,
  ApiEnvironmentModel,
  ApiExtractionRule,
  ApiRequestModel,
} from "../../types";
import {
  compareLosslessJsonExpected,
  resolveLosslessJsonDotPath,
} from "../chrome/jsonLosslessFormatter";
import type { ApiResponseData } from "./apiModels";
import {
  buildFinalApiUrl,
  substituteApiVars,
  substituteSqlApiVars,
  type TranslateFn,
} from "./apiQueryUrlSync";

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
      auth: {
        kind: "none",
        username: "",
        key: "",
        inQuery: false,
        secretId: null,
      },
      sourceName: first?.name ?? null,
    };
  }
  for (let i = chain.length - 1; i >= 0; i--) {
    if (chain[i].auth.kind !== "inherit") {
      return { auth: chain[i].auth, sourceName: chain[i].name };
    }
  }
  return {
    auth: {
      kind: "none",
      username: "",
      key: "",
      inQuery: false,
      secretId: null,
    },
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
    } else if (
      rule.kind === "jsonPathEquals" ||
      rule.kind === "jsonPathExists"
    ) {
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
        if (
          finalPassed ||
          nonRetryableErr ||
          maxRetryMs <= 0 ||
          elapsed >= maxRetryMs
        ) {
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

    const hdrName =
      (pre.targetHeader || "Authorization").trim() || "Authorization";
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

  if (
    effectiveAuth.kind !== "none" &&
    effectiveAuth.kind !== "inherit" &&
    effectiveAuth.secretId
  ) {
    const secret = await Backend.getApiSecret(effectiveAuth.secretId);
    if (secret) {
      if (effectiveAuth.kind === "bearer") {
        hdrs.push(["Authorization", `Bearer ${secret}`]);
      } else if (effectiveAuth.kind === "basic") {
        hdrs.push([
          "Authorization",
          `Basic ${btoa(`${effectiveAuth.username}:${secret}`)}`,
        ]);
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
            multipartFields.push([
              fieldName,
              substituteApiVars(f.value, vars),
            ]);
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
