export type LogSeverityLevel = "ERROR" | "WARN" | "INFO" | "DEBUG" | "OTHER";

export interface StructuredLogEntry {
  id: number;
  raw: string;
  timestamp: string;
  level: LogSeverityLevel;
  traceId: string;
  message: string;
  isJson: boolean;
  prettyJson?: string;
  stack?: string;
}

function normalizeLevel(rawLevel: string): LogSeverityLevel {
  const up = rawLevel.trim().toUpperCase();
  if (
    up.startsWith("ERR") ||
    up.startsWith("FAT") ||
    up.startsWith("CRIT") ||
    up === "PANIC"
  ) {
    return "ERROR";
  }
  if (up.startsWith("WARN")) return "WARN";
  if (up.startsWith("INF")) return "INFO";
  if (up.startsWith("DEB") || up.startsWith("TRAC")) return "DEBUG";
  return "OTHER";
}

export function parseStructuredLogLine(
  id: number,
  rawLine: string
): StructuredLogEntry {
  const trimmed = rawLine.trim();
  if (trimmed.startsWith("{") && trimmed.endsWith("}")) {
    try {
      const obj = JSON.parse(trimmed) as Record<string, unknown>;
      const ts = String(
        obj.timestamp ??
          obj.ts ??
          obj.time ??
          obj["@timestamp"] ??
          obj.datetime ??
          ""
      );
      const lvl = normalizeLevel(
        String(obj.level ?? obj.severity ?? obj.lvl ?? "INFO")
      );
      const traceId = String(
        obj.trace_id ??
          obj.traceId ??
          obj.request_id ??
          obj.requestId ??
          obj["x-request-id"] ??
          obj.correlationId ??
          ""
      );
      const msg = String(
        obj.msg ?? obj.message ?? obj.error ?? obj.event ?? trimmed
      );
      const stack = obj.stack || obj.stacktrace || obj.err_stack
        ? String(obj.stack || obj.stacktrace || obj.err_stack)
        : undefined;
      return {
        id,
        raw: rawLine,
        timestamp: ts,
        level: lvl,
        traceId,
        message: msg,
        isJson: true,
        prettyJson: JSON.stringify(obj, null, 2),
        stack,
      };
    } catch {
      // fall through to plain text regex parser
    }
  }

  const tsMatch =
    trimmed.match(
      /^(\d{4}-\d{2}-\d{2}[T\s]\d{2}:\d{2}:\d{2}(?:\.\d+)?Z?)/
    ) || trimmed.match(/^([A-Z][a-z]{2}\s+\d+\s+\d{2}:\d{2}:\d{2})/);
  const lvlMatch = trimmed.match(
    /\b(ERROR|FATAL|CRITICAL|PANIC|WARN|WARNING|INFO|DEBUG|TRACE)\b/i
  );
  const traceMatch =
    trimmed.match(
      /(?:trace[_-]?id|req(?:uest)?[_-]?id|x-request-id)[=:\s"]+([A-Za-z0-9\-_]{8,64})/i
    ) ||
    trimmed.match(
      /\b([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\b/i
    );

  return {
    id,
    raw: rawLine,
    timestamp: tsMatch ? tsMatch[1] : "",
    level: lvlMatch ? normalizeLevel(lvlMatch[1]) : "OTHER",
    traceId: traceMatch ? traceMatch[1] : "",
    message: trimmed,
    isJson: false,
  };
}

const ACTIVE_REQ_ID_STORAGE_KEY = "fastshell.activeApiRequestId";

export function publishActiveApiRequestId(reqId: string): void {
  if (typeof window === "undefined" || !reqId) return;
  try {
    window.localStorage.setItem(ACTIVE_REQ_ID_STORAGE_KEY, reqId);
  } catch {
    // ignore
  }
  window.dispatchEvent(
    new CustomEvent("fastshell:active-request-id", { detail: { reqId } })
  );
}

export function readActiveApiRequestId(): string {
  if (typeof window === "undefined") return "";
  try {
    return window.localStorage.getItem(ACTIVE_REQ_ID_STORAGE_KEY) || "";
  } catch {
    return "";
  }
}
