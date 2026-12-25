import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import type { Terminal } from "@xterm/xterm";

const MAX_OSC52_BYTES = 1_048_576; // 1 MiB safety cap

/**
 * Registers:
 * 1) Safe OSC 52 clipboard write handler (`\x1b]52;c;<base64>\x07`) — write-only, never leaks clipboard!
 * 2) Accurate OSC 7 working directory handler (`\x1b]7;file://host/path\x07`).
 */
export function registerTerminalOscHandlers(
  term: Terminal,
  onOsc7Cwd: (cwd: string) => void
): Array<{ dispose: () => void }> {
  const disposables: Array<{ dispose: () => void }> = [];

  // OSC 52: `<selection>;<base64-data>`
  const osc52 = term.parser.registerOscHandler(52, (data) => {
    const semi = data.indexOf(";");
    const payload = semi >= 0 ? data.slice(semi + 1).trim() : data.trim();
    if (!payload || payload === "?" || payload.length > MAX_OSC52_BYTES) {
      return true;
    }
    try {
      const bin = atob(payload);
      const bytes = new Uint8Array(bin.length);
      for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
      const decoded = new TextDecoder("utf-8", { fatal: false }).decode(bytes);
      // Strip dangerous terminal control sequences except tab/newline
      const sanitized = decoded.replace(/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/g, "");
      if (sanitized) {
        void writeText(sanitized).catch(() => {
          void navigator.clipboard?.writeText(sanitized).catch(() => {});
        });
      }
    } catch {
      // ignore malformed base64
    }
    return true;
  });
  disposables.push(osc52);

  // OSC 7: `file://hostname/abs/path`
  const osc7 = term.parser.registerOscHandler(7, (data) => {
    const trimmed = data.trim();
    if (trimmed.startsWith("file://")) {
      const slashAfterHost = trimmed.indexOf("/", 7);
      if (slashAfterHost >= 0) {
        try {
          const decodedPath = decodeURIComponent(trimmed.slice(slashAfterHost));
          if (decodedPath.startsWith("/")) {
            onOsc7Cwd(decodedPath);
          }
        } catch {
          // ignore
        }
      }
    } else if (trimmed.startsWith("/")) {
      onOsc7Cwd(trimmed);
    }
    return true;
  });
  disposables.push(osc7);

  return disposables;
}

/**
 * Highlights ERROR/FATAL, WARN, IPv4, and UUID/TraceIDs in normal scrollback buffer
 * while strictly leaving ANSI escape sequences and alternate-screen TUIs untouched.
 */
export function highlightTerminalLogChunk(raw: string): string {
  // Skip chunks containing cursor-addressing CSI sequences (TUI / progress bars)
  if (/\x1b\[[0-9;?]*[HJKfABCDsu]/.test(raw) || raw.includes("\x1b]")) {
    return raw;
  }
  // Split around existing ANSI SGR sequences so we never corrupt escape codes
  return raw
    .split(/(\x1b\[[0-9;]*m)/g)
    .map((seg) => {
      if (seg.startsWith("\x1b[")) return seg;
      return seg
        .replace(
          /\b(ERROR|FATAL|PANIC|CRITICAL|EXCEPTION)\b/g,
          "\x1b[1;38;5;203m$1\x1b[39;22m"
        )
        .replace(/\b(WARN|WARNING)\b/g, "\x1b[1;38;5;214m$1\x1b[39;22m")
        .replace(
          /\b((?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3})\b/g,
          "\x1b[4;38;5;147m$1\x1b[24;39m"
        )
        .replace(
          /\b([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\b/gi,
          "\x1b[38;5;216m$1\x1b[39m"
        );
    })
    .join("");
}

export interface DiffLineRow {
  kind: "same" | "add" | "del";
  text: string;
}

export function buildCompactLineDiff(
  beforeText: string,
  afterText: string
): DiffLineRow[] {
  const a = beforeText.split(/\r?\n/);
  const b = afterText.split(/\r?\n/);
  const rows: DiffLineRow[] = [];
  const maxLen = Math.max(a.length, b.length);
  let i = 0;
  let j = 0;

  while (i < a.length || j < b.length) {
    if (i < a.length && j < b.length && a[i] === b[j]) {
      rows.push({ kind: "same", text: `  ${a[i]}` });
      i += 1;
      j += 1;
    } else if (
      j + 1 < b.length &&
      i < a.length &&
      a[i] === b[j + 1]
    ) {
      rows.push({ kind: "add", text: `+ ${b[j]}` });
      j += 1;
    } else if (
      i + 1 < a.length &&
      j < b.length &&
      a[i + 1] === b[j]
    ) {
      rows.push({ kind: "del", text: `- ${a[i]}` });
      i += 1;
    } else {
      if (i < a.length) {
        rows.push({ kind: "del", text: `- ${a[i]}` });
        i += 1;
      }
      if (j < b.length) {
        rows.push({ kind: "add", text: `+ ${b[j]}` });
        j += 1;
      }
    }
    if (rows.length > maxLen * 2 + 500) break;
  }

  // Collapse long unchanged runs to 3 lines of context
  const compact: DiffLineRow[] = [];
  for (let k = 0; k < rows.length; k++) {
    if (rows[k].kind !== "same") {
      compact.push(rows[k]);
      continue;
    }
    const nearChange =
      (k > 0 && rows[k - 1]?.kind !== "same") ||
      (k > 1 && rows[k - 2]?.kind !== "same") ||
      (k + 1 < rows.length && rows[k + 1]?.kind !== "same") ||
      (k + 2 < rows.length && rows[k + 2]?.kind !== "same");
    if (nearChange) {
      compact.push(rows[k]);
    } else if (
      compact.length === 0 ||
      compact[compact.length - 1].text !== "  ···"
    ) {
      compact.push({ kind: "same", text: "  ···" });
    }
  }
  return compact;
}
