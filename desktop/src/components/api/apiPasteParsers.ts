import { callBackend } from "../../api";
import type { ApiBodyKind, ApiFieldRow, ApiRequestModel } from "../../types";
import {
  createEmptyApiRequest,
  isSensitiveHeaderName,
  type PastePreviewModel,
  type TranslateFn,
} from "./apiModels";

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

  const req: ApiRequestModel = {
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
  };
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
  t: TranslateFn
): Promise<PastePreviewModel> {
  if (trimmed.startsWith("{")) {
    const json = JSON.parse(trimmed) as {
      info?: { name?: string };
      item?: PostmanItemNode[];
    };
    const colName = json.info?.name || "Postman";
    const importedReqs: ApiRequestModel[] = [];
    const walkItems = (items: PostmanItemNode[], prefix = "") => {
      for (const it of items) {
        if (it.request) {
          const r = it.request;
          const rawUrl = typeof r.url === "string" ? r.url : r.url?.raw || "";
          const bodyStr = r.body?.raw || "";
          const title = prefix
            ? `${prefix} / ${it.name || `Request ${importedReqs.length + 1}`}`
            : it.name || `Request ${importedReqs.length + 1}`;
          importedReqs.push({
            ...createEmptyApiRequest(title),
            auth: { kind: "none", username: "", key: "X-API-Key", inQuery: false, secretId: null },
            method: (r.method || "GET").toUpperCase(),
            url: rawUrl,
            headers: (r.header || []).map((h, hi) => ({
              id: `h-${Date.now()}-${importedReqs.length}-${hi}`,
              enabled: true,
              key: h.key || "",
              value: h.value || "",
            })),
            bodyKind: bodyStr
              ? bodyStr.trim().startsWith("{") || bodyStr.trim().startsWith("[")
                ? "json"
                : "text"
              : "none",
            body: bodyStr,
          });
        }
        if (Array.isArray(it.item)) {
          walkItems(it.item, prefix ? `${prefix} / ${it.name || ""}` : it.name || "");
        }
      }
    };
    walkItems(json.item || []);
    const hasSensitive = importedReqs.some((r) =>
      r.headers.some((h) => isSensitiveHeaderName(h.key))
    );
    return {
      collectionName: colName,
      isCollection: true,
      isCurl: false,
      sourceKind: "postman",
      hasSensitiveHeaders: hasSensitive,
      warnings: [],
      requests: importedReqs,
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

  const parsed = await callBackend<{
    method: string;
    url: string;
    headers: [string, string][];
    body: string;
  }>("api_parse_curl", { curl: trimmed });
  const nextReq: ApiRequestModel = {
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
  };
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
