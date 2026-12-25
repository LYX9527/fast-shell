import type { ApiFieldRow, ApiRequestModel } from "../../types";
import { createEmptyApiRequest } from "./apiModels";
import { parseCurlCommandEnhanced } from "./apiOpenApiAndCurlParsers";
import { parsePowerShellRequest } from "./apiPasteParsers";

/**
 * Recognizes selected terminal or Docker log text and converts it into an `ApiRequestModel`
 * for instant replay in the API Workbench:
 * 1. `curl ...`
 * 2. PowerShell `Invoke-WebRequest / Invoke-RestMethod / iwr / irm`
 * 3. HTTP access / wire logs (`POST /v1/orders HTTP/1.1` + optional headers + JSON body)
 * 4. Raw JSON request object/array (`{...}` / `[...]`)
 */
export function parseTerminalLogToApiRequest(
  rawSelection: string
): ApiRequestModel | null {
  const trimmed = rawSelection.trim();
  if (!trimmed) return null;

  // 1. cURL snippet (even if preceded by a shell prompt `$ ` or `# `)
  const curlMatch = /(?:^|\n)\s*(?:[$#>]\s*)?(curl(?:\.exe)?\s+[\s\S]+)$/i.exec(
    trimmed
  );
  if (curlMatch) {
    try {
      return parseCurlCommandEnhanced(curlMatch[1].trim());
    } catch {
      // fall through
    }
  }

  // 2. PowerShell WebRequest
  if (/\b(?:Invoke-WebRequest|Invoke-RestMethod|iwr|irm)\b/i.test(trimmed)) {
    try {
      return parsePowerShellRequest(trimmed).request;
    } catch {
      // fall through
    }
  }

  // 3. HTTP Request Line or Nginx/Gin/Spring/Envoy access log
  const httpLineMatch =
    /\b(GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)\s+(https?:\/\/[^\s"'<>]+|\/[^\s"'<>]*)(?:\s+HTTP\/[123](?:\.\d)?)?/i.exec(
      trimmed
    );
  if (httpLineMatch) {
    const method = httpLineMatch[1].toUpperCase();
    const rawTarget = httpLineMatch[2];
    const lines = trimmed.split(/\r?\n/);
    const headers: ApiFieldRow[] = [];
    let hostHeader = "";
    let bodyStartIdx = -1;

    const reqLineIdx = lines.findIndex((l) => l.includes(httpLineMatch[0]));
    for (let i = Math.max(0, reqLineIdx + 1); i < lines.length; i++) {
      const ln = lines[i];
      if (!ln.trim()) {
        bodyStartIdx = i + 1;
        break;
      }
      if (ln.trim().startsWith("{") || ln.trim().startsWith("[")) {
        bodyStartIdx = i;
        break;
      }
      const hm = /^([A-Za-z0-9-]+)\s*:\s*(.+)$/.exec(ln.trim());
      if (hm) {
        if (hm[1].toLowerCase() === "host") {
          hostHeader = hm[2].trim();
        } else {
          headers.push({
            id: `log-h-${Date.now()}-${headers.length}`,
            enabled: true,
            key: hm[1].trim(),
            value: hm[2].trim(),
          });
        }
      }
    }

    let body = "";
    if (bodyStartIdx >= 0 && bodyStartIdx < lines.length) {
      body = lines.slice(bodyStartIdx).join("\n").trim();
    } else {
      const inlineJson = /(\{[\s\S]*\}|\[[\s\S]*\])\s*$/.exec(trimmed);
      if (inlineJson && method !== "GET" && method !== "HEAD") {
        try {
          JSON.parse(inlineJson[1]);
          body = inlineJson[1];
        } catch {
          // ignore non-JSON suffix
        }
      }
    }

    const url = /^https?:\/\//i.test(rawTarget)
      ? rawTarget
      : hostHeader
      ? `http://${hostHeader}${rawTarget}`
      : `{{base_url}}${rawTarget}`;

    const isJsonBody =
      body.startsWith("{") ||
      body.startsWith("[") ||
      headers.some(
        (h) =>
          h.key.toLowerCase() === "content-type" &&
          h.value.toLowerCase().includes("json")
      );

    return {
      ...createEmptyApiRequest(`${method} ${rawTarget}`),
      method,
      url,
      headers,
      bodyKind: body ? (isJsonBody ? "json" : "text") : "none",
      body,
    };
  }

  // 4. Pure JSON payload
  if (
    (trimmed.startsWith("{") && trimmed.endsWith("}")) ||
    (trimmed.startsWith("[") && trimmed.endsWith("]"))
  ) {
    try {
      const parsed = JSON.parse(trimmed);
      return {
        ...createEmptyApiRequest("JSON Replay"),
        method: "POST",
        url: "{{base_url}}/",
        bodyKind: "json",
        body: JSON.stringify(parsed, null, 2),
      };
    } catch {
      return null;
    }
  }

  return null;
}
