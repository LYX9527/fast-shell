import type { ApiBodyKind, ApiFieldRow, ApiRequestModel } from "../../types";
import {
  createEmptyApiRequest,
  normalizeApiRequestUrlAndQuery,
} from "./apiModels";

export {
  isOpenApiOrSwaggerJson,
  parseNestedPostmanCollection,
  parseOpenApiOrSwaggerJson,
  serializeNestedPostmanCollection,
} from "./apiOpenApiImporter";

/* ============================================================================
   ENHANCED WINDOWS / POSIX cURL PARSER (-F, --url, --data-urlencode, -k, -b)
   ============================================================================ */

function tokenizeCurlShell(raw: string): string[] {
  // Normalize Windows CMD `^` and POSIX `\` / PowerShell `` ` `` line continuations
  const joined = raw
    .replace(/\^\r?\n/g, " ")
    .replace(/\\\r?\n/g, " ")
    .replace(/`\r?\n/g, " ")
    .replace(/\^([&|<>"%])/g, "$1");

  const tokens: string[] = [];
  let i = 0;
  while (i < joined.length) {
    while (i < joined.length && /\s/.test(joined[i])) i++;
    if (i >= joined.length) break;
    let tok = "";
    if (joined[i] === "$" && joined[i + 1] === "'") {
      i += 2;
      while (i < joined.length && joined[i] !== "'") {
        if (joined[i] === "\\" && i + 1 < joined.length) {
          const nxt = joined[i + 1];
          tok += nxt === "n" ? "\n" : nxt === "r" ? "\r" : nxt === "t" ? "\t" : nxt;
          i += 2;
        } else {
          tok += joined[i++];
        }
      }
      i++;
    } else if (joined[i] === "'" || joined[i] === '"') {
      const q = joined[i++];
      while (i < joined.length && joined[i] !== q) {
        if (q === '"' && joined[i] === "\\" && i + 1 < joined.length) {
          tok += joined[i + 1];
          i += 2;
        } else {
          tok += joined[i++];
        }
      }
      i++;
    } else {
      while (i < joined.length && !/\s/.test(joined[i])) {
        tok += joined[i++];
      }
    }
    tokens.push(tok);
  }
  return tokens;
}

export function parseCurlCommandEnhanced(rawCurl: string): ApiRequestModel {
  const tokens = tokenizeCurlShell(rawCurl.trim());
  if (tokens.length === 0 || !/^curl(?:\.exe)?$/i.test(tokens[0])) {
    throw new Error("Not a valid cURL command");
  }

  let method = "";
  let url = "";
  let insecureSkipVerify = false;
  let followsRedirects = false;
  const headers: ApiFieldRow[] = [];
  const dataParts: string[] = [];
  const urlEncodedParts: string[] = [];
  const multipartRows: ApiFieldRow[] = [];

  for (let i = 1; i < tokens.length; i++) {
    const tk = tokens[i];
    const next = () => (i + 1 < tokens.length ? tokens[++i] : "");

    if (tk === "-X" || tk === "--request") {
      method = next().toUpperCase();
    } else if (tk === "--url") {
      url = next();
    } else if (tk === "-H" || tk === "--header") {
      const h = next();
      const idx = h.indexOf(":");
      if (idx > 0) {
        headers.push({
          id: `ch-${Date.now()}-${headers.length}`,
          enabled: true,
          key: h.slice(0, idx).trim(),
          value: h.slice(idx + 1).trim(),
        });
      }
    } else if (
      tk === "-d" ||
      tk === "--data" ||
      tk === "--data-raw" ||
      tk === "--data-binary" ||
      tk === "--data-ascii"
    ) {
      dataParts.push(next());
    } else if (tk === "--data-urlencode") {
      const val = next();
      const eq = val.indexOf("=");
      if (eq >= 0) {
        urlEncodedParts.push(
          `${encodeURIComponent(val.slice(0, eq))}=${encodeURIComponent(
            val.slice(eq + 1)
          )}`
        );
      } else {
        urlEncodedParts.push(encodeURIComponent(val));
      }
    } else if (tk === "-F" || tk === "--form" || tk === "--form-string") {
      const f = next();
      const eq = f.indexOf("=");
      if (eq > 0) {
        const k = f.slice(0, eq);
        const v = f.slice(eq + 1);
        const isFile = tk !== "--form-string" && v.startsWith("@");
        multipartRows.push({
          id: `cf-${Date.now()}-${multipartRows.length}`,
          enabled: true,
          key: k,
          value: isFile ? "" : v,
          filePath: isFile ? v.slice(1).split(";")[0] : undefined,
        });
      }
    } else if (tk === "-b" || tk === "--cookie") {
      headers.push({
        id: `cck-${Date.now()}-${headers.length}`,
        enabled: true,
        key: "Cookie",
        value: next(),
      });
    } else if (tk === "-u" || tk === "--user") {
      headers.push({
        id: `cu-${Date.now()}-${headers.length}`,
        enabled: true,
        key: "Authorization",
        value: `Basic ${btoa(next())}`,
      });
    } else if (tk === "-A" || tk === "--user-agent") {
      headers.push({
        id: `cua-${Date.now()}-${headers.length}`,
        enabled: true,
        key: "User-Agent",
        value: next(),
      });
    } else if (tk === "-k" || tk === "--insecure") {
      insecureSkipVerify = true;
    } else if (tk === "-L" || tk === "--location") {
      followsRedirects = true;
    } else if (tk === "-I" || tk === "--head") {
      method = "HEAD";
    } else if (!tk.startsWith("-") && !url && /^https?:\/\/|^\{\{/i.test(tk)) {
      url = tk;
    } else if (!tk.startsWith("-") && !url && tk.includes(".")) {
      url = `http://${tk}`;
    }
  }

  if (!url) throw new Error("Missing target URL in cURL command");

  let bodyKind: ApiBodyKind = "none";
  let body = "";
  let form: ApiFieldRow[] = [];

  if (multipartRows.length > 0) {
    bodyKind = "multipart";
    form = multipartRows;
  } else if (urlEncodedParts.length > 0 && dataParts.length === 0) {
    bodyKind = "form";
    form = urlEncodedParts.map((pair, idx) => {
      const [k = "", v = ""] = pair.split("=");
      return {
        id: `cue-${Date.now()}-${idx}`,
        enabled: true,
        key: decodeURIComponent(k),
        value: decodeURIComponent(v),
      };
    });
  } else if (dataParts.length > 0 || urlEncodedParts.length > 0) {
    body = [...dataParts, ...urlEncodedParts].join("&");
    const ct =
      headers
        .find((h) => h.key.toLowerCase() === "content-type")
        ?.value.toLowerCase() || "";
    bodyKind =
      ct.includes("json") ||
      body.trim().startsWith("{") ||
      body.trim().startsWith("[")
        ? "json"
        : ct.includes("x-www-form-urlencoded")
        ? "form"
        : "text";
    if (bodyKind === "form") {
      form = body.split("&").map((pair, idx) => {
        const [k = "", v = ""] = pair.split("=");
        return {
          id: `cfp-${Date.now()}-${idx}`,
          enabled: true,
          key: decodeURIComponent(k.replace(/\+/g, " ")),
          value: decodeURIComponent(v.replace(/\+/g, " ")),
        };
      });
      body = "";
    }
  }

  const effectiveMethod = method || (bodyKind !== "none" ? "POST" : "GET");

  return normalizeApiRequestUrlAndQuery({
    ...createEmptyApiRequest(url),
    auth: {
      kind: "none",
      username: "",
      key: "X-API-Key",
      inQuery: false,
      secretId: null,
    },
    method: effectiveMethod,
    url,
    headers,
    form,
    bodyKind,
    body,
    insecureSkipVerify,
    followsRedirects: followsRedirects || true,
  });
}
