import { Backend, callBackend } from "../../api";
import type { ApiBodyKind, ApiFieldRow, ApiRequestModel } from "../../types";
import {
  createEmptyApiRequest,
  isSensitiveHeaderName,
  normalizeApiRequestUrlAndQuery,
  type PastePreviewModel,
  type TranslateFn,
} from "./apiModels";
import {
  isOpenApiOrSwaggerJson,
  parseCurlCommandEnhanced,
  parseNestedPostmanCollection,
  parseOpenApiOrSwaggerJson,
} from "./apiOpenApiAndCurlParsers";

/**
 * Lightweight zero-dependency indentation-aware YAML -> JSON object converter
 * tailored for OpenAPI 3.x / Swagger 2.0 `.yaml` / `.yml` specifications.
 */
export function parseSimpleOpenApiYamlToObject(
  yamlText: string
): Record<string, unknown> | null {
  const rawLines = yamlText.replace(/\r\n/g, "\n").split("\n");
  interface CleanLine {
    indent: number;
    content: string;
  }
  const lines: CleanLine[] = [];
  for (const raw of rawLines) {
    const trimmed = raw.trim();
    if (!trimmed || trimmed.startsWith("#") || trimmed === "---") continue;
    // Strip unquoted trailing comments (` # ...`)
    const noComment = raw.replace(/\s+#(?![^"']*["'][^"']*$).*$/, "");
    const content = noComment.trim();
    if (!content) continue;
    const indent = noComment.length - noComment.trimStart().length;
    lines.push({ indent, content });
  }
  if (lines.length === 0) return null;

  const parseScalar = (val: string): unknown => {
    const v = val.trim();
    if (!v || v === "~" || v === "null") return null;
    if (v === "true") return true;
    if (v === "false") return false;
    if (/^-?\d+(\.\d+)?$/.test(v)) return Number(v);
    if (
      (v.startsWith('"') && v.endsWith('"')) ||
      (v.startsWith("'") && v.endsWith("'"))
    ) {
      return v.slice(1, -1);
    }
    if ((v.startsWith("[") && v.endsWith("]")) || (v.startsWith("{") && v.endsWith("}"))) {
      try {
        return JSON.parse(v);
      } catch {
        if (v.startsWith("[") && v.endsWith("]")) {
          const inner = v.slice(1, -1).trim();
          return inner ? inner.split(",").map((item) => parseScalar(item)) : [];
        }
      }
    }
    return v;
  };

  let idx = 0;
  const parseBlock = (baseIndent: number): unknown => {
    if (idx >= lines.length) return {};
    if (lines[idx].content.startsWith("- ") || lines[idx].content === "-") {
      const arr: unknown[] = [];
      while (
        idx < lines.length &&
        lines[idx].indent === baseIndent &&
        (lines[idx].content.startsWith("- ") || lines[idx].content === "-")
      ) {
        const afterDash = lines[idx].content.slice(1).trim();
        idx++;
        if (!afterDash) {
          if (idx < lines.length && lines[idx].indent > baseIndent) {
            arr.push(parseBlock(lines[idx].indent));
          } else {
            arr.push(null);
          }
        } else if (afterDash.includes(":")) {
          const colonPos = afterDash.indexOf(":");
          const k = parseScalar(afterDash.slice(0, colonPos)) as string;
          const rest = afterDash.slice(colonPos + 1).trim();
          const itemObj: Record<string, unknown> = {};
          if (rest) {
            itemObj[k] = parseScalar(rest);
          } else if (idx < lines.length && lines[idx].indent > baseIndent) {
            itemObj[k] = parseBlock(lines[idx].indent);
          } else {
            itemObj[k] = null;
          }
          while (idx < lines.length && lines[idx].indent > baseIndent) {
            const subIndent = lines[idx].indent;
            const subObj = parseBlock(subIndent);
            if (subObj && typeof subObj === "object" && !Array.isArray(subObj)) {
              Object.assign(itemObj, subObj);
            } else {
              break;
            }
          }
          arr.push(itemObj);
        } else {
          arr.push(parseScalar(afterDash));
        }
      }
      return arr;
    }

    const obj: Record<string, unknown> = {};
    while (idx < lines.length && lines[idx].indent === baseIndent) {
      const line = lines[idx].content;
      if (line.startsWith("- ") || line === "-") break;
      const colonPos = line.indexOf(":");
      if (colonPos < 0) {
        idx++;
        continue;
      }
      const key = String(parseScalar(line.slice(0, colonPos)));
      const rest = line.slice(colonPos + 1).trim();
      idx++;
      if (rest && rest !== "|" && rest !== ">") {
        obj[key] = parseScalar(rest);
      } else if (rest === "|" || rest === ">") {
        const textChunks: string[] = [];
        const childIndent = idx < lines.length ? lines[idx].indent : baseIndent + 2;
        while (idx < lines.length && lines[idx].indent >= childIndent && childIndent > baseIndent) {
          textChunks.push(lines[idx].content);
          idx++;
        }
        obj[key] = textChunks.join(rest === "|" ? "\n" : " ");
      } else if (idx < lines.length && lines[idx].indent > baseIndent) {
        obj[key] = parseBlock(lines[idx].indent);
      } else {
        obj[key] = {};
      }
    }
    return obj;
  };

  const parsed = parseBlock(lines[0].indent);
  return parsed && typeof parsed === "object" && !Array.isArray(parsed)
    ? (parsed as Record<string, unknown>)
    : null;
}

/** Parses PowerShell `Invoke-WebRequest` / `Invoke-RestMethod` (`iwr` / `irm`) commands into an `ApiRequestModel`. */
export function parsePowerShellRequest(raw: string): {
  request: ApiRequestModel;
  warnings: string[];
} {
  const normalized = raw.replace(/`\r?\n/g, " ");
  const warnings: string[] = [];
  let url = "";
  let method = "";
  let body = "";
  let timeoutSec = 30;
  const headers: ApiFieldRow[] = [];

  const sessionUa = /\$\w+\.UserAgent\s*=\s*(['"])([\s\S]*?)\1/i.exec(normalized);
  if (/\.Cookies\.Add\s*\(/i.test(normalized)) {
    warnings.push("已丢弃浏览器 WebSession Cookie。");
  }

  const readArgAfter = (flagPattern: RegExp): string | null => {
    const m = flagPattern.exec(normalized);
    if (!m) return null;
    const rest = normalized.slice(m.index + m[0].length).trimStart();
    if (!rest) return null;
    if (rest.startsWith("'") || rest.startsWith('"')) {
      const q = rest[0];
      let i = 1;
      let out = "";
      while (i < rest.length) {
        if (q === '"' && rest[i] === "`" && i + 1 < rest.length) {
          const esc = rest[i + 1];
          out += esc === "n" ? "\n" : esc === "r" ? "\r" : esc === "t" ? "\t" : esc;
          i += 2;
          continue;
        }
        if (rest[i] === q) {
          if (rest[i + 1] === q) {
            out += q;
            i += 2;
            continue;
          }
          return out;
        }
        out += rest[i++];
      }
      return out;
    }
    const utf8Wrap = /^\(\s*\[System\.Text\.Encoding\]::UTF8\.GetBytes\(\s*(['"])([\s\S]*?)\1\s*\)\s*\)/i.exec(
      rest
    );
    if (utf8Wrap) return utf8Wrap[2];
    const token = /^[^\s;]+/.exec(rest);
    return token ? token[0] : null;
  };

  url = readArgAfter(/(?:^|\s)-Uri\b/i) || "";
  if (!url) {
    const positional = /\b(?:Invoke-WebRequest|Invoke-RestMethod|iwr|irm)\s+(['"]?)(https?:\/\/[^\s'"]+)\1/i.exec(
      normalized
    );
    if (positional) url = positional[2];
  }
  if (!url) {
    throw new Error("未找到包含 -Uri 的 PowerShell Web 请求。");
  }

  method = (readArgAfter(/(?:^|\s)-Method\b/i) || "").toUpperCase();
  const ct = readArgAfter(/(?:^|\s)-ContentType\b/i);
  const ua = readArgAfter(/(?:^|\s)-UserAgent\b/i) || (sessionUa ? sessionUa[2] : null);
  const tOut = readArgAfter(/(?:^|\s)-TimeoutSec\b/i);
  if (tOut && Number(tOut) > 0) timeoutSec = Math.min(3600, Math.round(Number(tOut)));
  const bodyVal = readArgAfter(/(?:^|\s)-Body\b/i);
  if (bodyVal !== null) body = bodyVal;

  const hdrBlock = /-Headers\s*@\{([\s\S]*?)\}/i.exec(normalized);
  if (hdrBlock) {
    const pairRe = /(['"]?)([A-Za-z0-9_.-]+)\1\s*=\s*(['"])([\s\S]*?)\3/g;
    let pm: RegExpExecArray | null;
    let idx = 0;
    while ((pm = pairRe.exec(hdrBlock[1])) !== null) {
      headers.push({
        id: `ps-h-${Date.now()}-${idx++}`,
        enabled: true,
        key: pm[2],
        value: pm[4],
      });
    }
  }
  if (ct && !headers.some((h) => h.key.toLowerCase() === "content-type")) {
    headers.push({ id: `ps-ct-${Date.now()}`, enabled: true, key: "Content-Type", value: ct });
  }
  if (ua && !headers.some((h) => h.key.toLowerCase() === "user-agent")) {
    headers.push({ id: `ps-ua-${Date.now()}`, enabled: true, key: "User-Agent", value: ua });
  }

  const effectiveMethod = method || (body ? "POST" : "GET");
  const ctHeader =
    headers.find((h) => h.key.toLowerCase() === "content-type")?.value.toLowerCase() || "";
  const bodyKind: ApiBodyKind = !body
    ? "none"
    : ctHeader.includes("json") || body.trim().startsWith("{") || body.trim().startsWith("[")
    ? "json"
    : ctHeader.includes("x-www-form-urlencoded")
    ? "form"
    : "text";

  const req: ApiRequestModel = normalizeApiRequestUrlAndQuery({
    ...createEmptyApiRequest(url),
    auth: { kind: "none", username: "", key: "X-API-Key", inQuery: false, secretId: null },
    method: effectiveMethod,
    url,
    headers,
    bodyKind,
    body: bodyKind === "form" ? "" : body,
    form:
      bodyKind === "form"
        ? body.split("&").map((pair, idx) => {
            const [k = "", v = ""] = pair.split("=");
            return {
              id: `ps-f-${Date.now()}-${idx}`,
              enabled: true,
              key: decodeURIComponent(k.replace(/\+/g, " ")),
              value: decodeURIComponent(v.replace(/\+/g, " ")),
            };
          })
        : [],
    timeoutSec,
  });
  return { request: req, warnings };
}

type PostmanItemNode = {
  name?: string;
  item?: PostmanItemNode[];
  request?: {
    method?: string;
    url?: string | { raw?: string };
    header?: Array<{ key?: string; value?: string }>;
    body?: { raw?: string };
  };
};

export async function parseApiPasteText(
  trimmed: string,
  t: TranslateFn,
  sshTunnelProfileId?: string
): Promise<PastePreviewModel> {
  let effectiveText = trimmed;

  // Support Tunneled or Direct OpenAPI URL import (`https://.../openapi.json` or `.yaml`)
  if (
    /^https?:\/\/\S+$/i.test(effectiveText) &&
    /(openapi|swagger|api-docs|\.ya?ml$|\.json$)/i.test(effectiveText)
  ) {
    const fetched = await Backend.apiExecuteRequest<{
      status: number;
      body: string;
    }>({
      method: "GET",
      url: effectiveText,
      headers: [["Accept", "application/json, application/yaml, text/yaml, */*"]],
      body: "",
      sshTunnelProfileId: sshTunnelProfileId || undefined,
      timeoutMs: 15000,
      followsRedirects: true,
    });
    if (fetched.body && fetched.body.trim()) {
      effectiveText = fetched.body.trim();
    }
  }

  // OpenAPI 3 YAML / Swagger 2 YAML auto-detection
  if (
    !effectiveText.startsWith("{") &&
    /^(?:---\s*\n)?\s*(?:openapi|swagger)\s*:\s*['"]?[23]\./im.test(
      effectiveText
    )
  ) {
    const yamlObj = parseSimpleOpenApiYamlToObject(effectiveText);
    if (yamlObj && isOpenApiOrSwaggerJson(yamlObj)) {
      const { collection, allRequests, suggestedEnvironment } =
        parseOpenApiOrSwaggerJson(yamlObj);
      const hasSensitive = allRequests.some((r) =>
        r.headers.some((h) => isSensitiveHeaderName(h.key))
      );
      return {
        collectionName: collection.name,
        isCollection: true,
        isCurl: false,
        sourceKind: "openapi",
        hasSensitiveHeaders: hasSensitive,
        warnings: [],
        requests: allRequests,
        rootCollection: collection,
        suggestedEnvironment,
      };
    }
  }

  if (effectiveText.startsWith("{")) {
    const rawJson = JSON.parse(effectiveText) as Record<string, unknown>;
    if (isOpenApiOrSwaggerJson(rawJson)) {
      const { collection, allRequests, suggestedEnvironment } =
        parseOpenApiOrSwaggerJson(rawJson);
      const hasSensitive = allRequests.some((r) =>
        r.headers.some((h) => isSensitiveHeaderName(h.key))
      );
      return {
        collectionName: collection.name,
        isCollection: true,
        isCurl: false,
        sourceKind: "openapi",
        hasSensitiveHeaders: hasSensitive,
        warnings: [],
        requests: allRequests,
        rootCollection: collection,
        suggestedEnvironment,
      };
    }

    const { collection, allRequests } = parseNestedPostmanCollection(
      rawJson as { info?: { name?: string }; item?: [] }
    );
    const hasSensitive = allRequests.some((r) =>
      r.headers.some((h) => isSensitiveHeaderName(h.key))
    );
    return {
      collectionName: collection.name,
      isCollection: true,
      isCurl: false,
      sourceKind: "postman",
      hasSensitiveHeaders: hasSensitive,
      warnings: [],
      requests: allRequests,
      rootCollection: collection,
    };
  }

  if (
    /\b(?:Invoke-WebRequest|Invoke-RestMethod|iwr|irm)\b/i.test(trimmed) ||
    /New-Object\s+Microsoft\.PowerShell\.Commands\.WebRequestSession/i.test(trimmed)
  ) {
    const { request: psReq, warnings } = parsePowerShellRequest(trimmed);
    return {
      collectionName: "PowerShell",
      isCollection: false,
      isCurl: false,
      sourceKind: "powershell",
      hasSensitiveHeaders: psReq.headers.some((h) => isSensitiveHeaderName(h.key)),
      warnings,
      requests: [psReq],
    };
  }

  let nextReq: ApiRequestModel;
  try {
    nextReq = parseCurlCommandEnhanced(trimmed);
  } catch {
    const parsed = await callBackend<{
      method: string;
      url: string;
      headers: [string, string][];
      body: string;
    }>("api_parse_curl", { curl: trimmed });
    nextReq = normalizeApiRequestUrlAndQuery({
      ...createEmptyApiRequest(parsed.url),
      auth: { kind: "none", username: "", key: "X-API-Key", inQuery: false, secretId: null },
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
    });
  }
  return {
    collectionName: t("导入的请求"),
    isCollection: false,
    isCurl: true,
    sourceKind: "curl",
    hasSensitiveHeaders: nextReq.headers.some((h) => isSensitiveHeaderName(h.key)),
    warnings: [],
    requests: [nextReq],
  };
}
