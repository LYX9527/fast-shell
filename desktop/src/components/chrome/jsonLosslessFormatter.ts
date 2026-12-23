/* ============================================================================
   Lossless JSON Prettifier, Outline Parser & Fold-Range Scanner
   Preserves original key order, duplicate keys, and 64-bit / high-precision numbers
   ============================================================================ */

export interface JsonOutlineNode {
  id: string;
  keyLabel: string | null;
  valuePreview: string;
  valueKind: "object" | "array" | "string" | "number" | "boolean" | "null";
  children?: JsonOutlineNode[];
}

export interface JsonFoldRange {
  startLine: number;
  endLine: number;
  kind: "object" | "array";
  count: number;
}

interface JsonScanToken {
  type:
    | "lbrace"
    | "rbrace"
    | "lbracket"
    | "rbracket"
    | "colon"
    | "comma"
    | "string"
    | "number"
    | "literal";
  raw: string;
  pos: number;
}

function scanJsonTokens(
  source: string
): { ok: true; tokens: JsonScanToken[] } | { ok: false; error: string } {
  const tokens: JsonScanToken[] = [];
  const len = source.length;
  let i = 0;

  while (i < len) {
    const ch = source[i];
    if (ch === " " || ch === "\t" || ch === "\r" || ch === "\n") {
      i++;
      continue;
    }
    if (ch === "{") {
      tokens.push({ type: "lbrace", raw: "{", pos: i++ });
      continue;
    }
    if (ch === "}") {
      tokens.push({ type: "rbrace", raw: "}", pos: i++ });
      continue;
    }
    if (ch === "[") {
      tokens.push({ type: "lbracket", raw: "[", pos: i++ });
      continue;
    }
    if (ch === "]") {
      tokens.push({ type: "rbracket", raw: "]", pos: i++ });
      continue;
    }
    if (ch === ":") {
      tokens.push({ type: "colon", raw: ":", pos: i++ });
      continue;
    }
    if (ch === ",") {
      tokens.push({ type: "comma", raw: ",", pos: i++ });
      continue;
    }
    if (ch === '"') {
      const start = i++;
      let closed = false;
      while (i < len) {
        const c = source[i];
        if (c === "\\") {
          i += 2;
          continue;
        }
        if (c === '"') {
          i++;
          closed = true;
          break;
        }
        if (c.charCodeAt(0) < 0x20) {
          return {
            ok: false,
            error: `Invalid control character in string at offset ${i}`,
          };
        }
        i++;
      }
      if (!closed) {
        return {
          ok: false,
          error: `Unterminated JSON string starting at offset ${start}`,
        };
      }
      tokens.push({ type: "string", raw: source.slice(start, i), pos: start });
      continue;
    }
    if (ch === "-" || (ch >= "0" && ch <= "9")) {
      const start = i;
      if (source[i] === "-") i++;
      if (i >= len || source[i] < "0" || source[i] > "9") {
        return { ok: false, error: `Invalid number at offset ${start}` };
      }
      if (source[i] === "0") {
        i++;
      } else {
        while (i < len && source[i] >= "0" && source[i] <= "9") i++;
      }
      if (i < len && source[i] === ".") {
        i++;
        if (i >= len || source[i] < "0" || source[i] > "9") {
          return {
            ok: false,
            error: `Invalid decimal number at offset ${start}`,
          };
        }
        while (i < len && source[i] >= "0" && source[i] <= "9") i++;
      }
      if (i < len && (source[i] === "e" || source[i] === "E")) {
        i++;
        if (i < len && (source[i] === "+" || source[i] === "-")) i++;
        if (i >= len || source[i] < "0" || source[i] > "9") {
          return { ok: false, error: `Invalid exponent at offset ${start}` };
        }
        while (i < len && source[i] >= "0" && source[i] <= "9") i++;
      }
      tokens.push({ type: "number", raw: source.slice(start, i), pos: start });
      continue;
    }
    if (source.startsWith("true", i)) {
      tokens.push({ type: "literal", raw: "true", pos: i });
      i += 4;
      continue;
    }
    if (source.startsWith("false", i)) {
      tokens.push({ type: "literal", raw: "false", pos: i });
      i += 5;
      continue;
    }
    if (source.startsWith("null", i)) {
      tokens.push({ type: "literal", raw: "null", pos: i });
      i += 4;
      continue;
    }
    return { ok: false, error: `Unexpected character '${ch}' at offset ${i}` };
  }

  if (tokens.length === 0) {
    return { ok: false, error: "Empty JSON input" };
  }
  return { ok: true, tokens };
}

export function formatJsonLossless(
  source: string,
  indentSize = 2
): { ok: true; formatted: string } | { ok: false; error: string } {
  const scanned = scanJsonTokens(source);
  if (!scanned.ok) return scanned;
  const { tokens } = scanned;
  const unit = " ".repeat(indentSize);
  let cursor = 0;

  const parseValue = (depth: number): string => {
    const tok = tokens[cursor];
    if (!tok) throw new Error("Unexpected end of JSON");
    if (tok.type === "string" || tok.type === "number" || tok.type === "literal") {
      cursor++;
      return tok.raw;
    }
    if (tok.type === "lbrace") {
      cursor++;
      if (tokens[cursor]?.type === "rbrace") {
        cursor++;
        return "{}";
      }
      const pad = unit.repeat(depth + 1);
      const closePad = unit.repeat(depth);
      const entries: string[] = [];
      while (cursor < tokens.length) {
        const keyTok = tokens[cursor];
        if (!keyTok || keyTok.type !== "string") {
          throw new Error(
            `Expected object key string at offset ${keyTok?.pos ?? source.length}`
          );
        }
        cursor++;
        const colonTok = tokens[cursor];
        if (!colonTok || colonTok.type !== "colon") {
          throw new Error(
            `Expected ':' after object key at offset ${colonTok?.pos ?? source.length}`
          );
        }
        cursor++;
        const valStr = parseValue(depth + 1);
        entries.push(`${pad}${keyTok.raw}: ${valStr}`);
        const next = tokens[cursor];
        if (next?.type === "comma") {
          cursor++;
          if (tokens[cursor]?.type === "rbrace") {
            throw new Error(`Trailing comma in JSON object at offset ${next.pos}`);
          }
          continue;
        }
        if (next?.type === "rbrace") {
          cursor++;
          break;
        }
        throw new Error(
          `Expected ',' or '}' in object at offset ${next?.pos ?? source.length}`
        );
      }
      return `{\n${entries.join(",\n")}\n${closePad}}`;
    }
    if (tok.type === "lbracket") {
      cursor++;
      if (tokens[cursor]?.type === "rbracket") {
        cursor++;
        return "[]";
      }
      const pad = unit.repeat(depth + 1);
      const closePad = unit.repeat(depth);
      const items: string[] = [];
      while (cursor < tokens.length) {
        items.push(`${pad}${parseValue(depth + 1)}`);
        const next = tokens[cursor];
        if (next?.type === "comma") {
          cursor++;
          if (tokens[cursor]?.type === "rbracket") {
            throw new Error(`Trailing comma in JSON array at offset ${next.pos}`);
          }
          continue;
        }
        if (next?.type === "rbracket") {
          cursor++;
          break;
        }
        throw new Error(
          `Expected ',' or ']' in array at offset ${next?.pos ?? source.length}`
        );
      }
      return `[\n${items.join(",\n")}\n${closePad}]`;
    }
    throw new Error(`Unexpected token '${tok.raw}' at offset ${tok.pos}`);
  };

  try {
    const formatted = parseValue(0);
    if (cursor < tokens.length) {
      return {
        ok: false,
        error: `Unexpected trailing token '${tokens[cursor].raw}' at offset ${tokens[cursor].pos}`,
      };
    }
    return { ok: true, formatted };
  } catch (err) {
    return { ok: false, error: err instanceof Error ? err.message : String(err) };
  }
}

export function parseLosslessJsonOutline(
  source: string,
  maxNodes = 1000
):
  | { ok: true; root: JsonOutlineNode; truncated: boolean }
  | { ok: false; error: string } {
  const scanned = scanJsonTokens(source);
  if (!scanned.ok) return scanned;
  const { tokens } = scanned;
  let cursor = 0;
  let count = 0;
  let truncated = false;

  const decodeLabel = (rawString: string): string => {
    try {
      return JSON.parse(rawString) as string;
    } catch {
      return rawString.slice(1, -1);
    }
  };

  const skipValue = () => {
    const tok = tokens[cursor++];
    if (!tok) return;
    if (tok.type === "lbrace" || tok.type === "lbracket") {
      let depth = 1;
      while (cursor < tokens.length && depth > 0) {
        const t = tokens[cursor++];
        if (t.type === "lbrace" || t.type === "lbracket") depth++;
        else if (t.type === "rbrace" || t.type === "rbracket") depth--;
      }
    }
  };

  const buildNode = (id: string, keyLabel: string | null): JsonOutlineNode => {
    count++;
    const tok = tokens[cursor];
    if (!tok) throw new Error("Unexpected end of JSON");
    if (tok.type === "string") {
      cursor++;
      return { id, keyLabel, valuePreview: tok.raw, valueKind: "string" };
    }
    if (tok.type === "number") {
      cursor++;
      return { id, keyLabel, valuePreview: tok.raw, valueKind: "number" };
    }
    if (tok.type === "literal") {
      cursor++;
      return {
        id,
        keyLabel,
        valuePreview: tok.raw,
        valueKind: tok.raw === "null" ? "null" : "boolean",
      };
    }
    if (tok.type === "lbrace") {
      cursor++;
      const children: JsonOutlineNode[] = [];
      let fieldTotal = 0;
      if (tokens[cursor]?.type === "rbrace") {
        cursor++;
        return { id, keyLabel, valuePreview: "{ 0 }", valueKind: "object", children };
      }
      while (cursor < tokens.length) {
        const keyTok = tokens[cursor++];
        if (!keyTok || keyTok.type !== "string") throw new Error("Invalid object key");
        if (tokens[cursor++]?.type !== "colon") throw new Error("Missing ':'");
        if (count < maxNodes) {
          children.push(buildNode(`${id}.${fieldTotal}`, decodeLabel(keyTok.raw)));
        } else {
          truncated = true;
          skipValue();
        }
        fieldTotal++;
        const sep = tokens[cursor++];
        if (sep?.type === "comma") continue;
        if (sep?.type === "rbrace") break;
        throw new Error("Malformed object");
      }
      return {
        id,
        keyLabel,
        valuePreview: `{ ${fieldTotal} }`,
        valueKind: "object",
        children,
      };
    }
    if (tok.type === "lbracket") {
      cursor++;
      const children: JsonOutlineNode[] = [];
      let elemTotal = 0;
      if (tokens[cursor]?.type === "rbracket") {
        cursor++;
        return { id, keyLabel, valuePreview: "[ 0 ]", valueKind: "array", children };
      }
      while (cursor < tokens.length) {
        if (count < maxNodes) {
          children.push(buildNode(`${id}[${elemTotal}]`, `[${elemTotal}]`));
        } else {
          truncated = true;
          skipValue();
        }
        elemTotal++;
        const sep = tokens[cursor++];
        if (sep?.type === "comma") continue;
        if (sep?.type === "rbracket") break;
        throw new Error("Malformed array");
      }
      return {
        id,
        keyLabel,
        valuePreview: `[ ${elemTotal} ]`,
        valueKind: "array",
        children,
      };
    }
    throw new Error("Unexpected JSON token");
  };

  try {
    const root = buildNode("root", null);
    if (cursor < tokens.length) {
      return { ok: false, error: "Unexpected trailing tokens" };
    }
    return { ok: true, root, truncated };
  } catch (err) {
    return { ok: false, error: err instanceof Error ? err.message : String(err) };
  }
}

export function computeJsonFoldRanges(text: string): Map<number, JsonFoldRange> {
  const lines = text.split("\n");
  const stack: {
    line: number;
    kind: "object" | "array";
    count: number;
    hasContent: boolean;
  }[] = [];
  const result = new Map<number, JsonFoldRange>();

  for (let lineIdx = 0; lineIdx < lines.length; lineIdx++) {
    const line = lines[lineIdx];
    let inStr = false;
    for (let i = 0; i < line.length; i++) {
      const ch = line[i];
      if (inStr) {
        if (ch === "\\") {
          i++;
        } else if (ch === '"') {
          inStr = false;
        }
        continue;
      }
      if (ch === '"') {
        inStr = true;
        if (stack.length > 0) stack[stack.length - 1].hasContent = true;
      } else if (ch === "{" || ch === "[") {
        if (stack.length > 0) stack[stack.length - 1].hasContent = true;
        stack.push({
          line: lineIdx,
          kind: ch === "{" ? "object" : "array",
          count: 0,
          hasContent: false,
        });
      } else if (ch === ",") {
        if (stack.length > 0) stack[stack.length - 1].count++;
      } else if (ch === "}" || ch === "]") {
        const top = stack.pop();
        if (top && lineIdx > top.line) {
          result.set(top.line, {
            startLine: top.line,
            endLine: lineIdx,
            kind: top.kind,
            count: top.hasContent ? top.count + 1 : 0,
          });
        }
      } else if (ch !== " " && ch !== "\t" && ch !== "\r") {
        if (stack.length > 0) stack[stack.length - 1].hasContent = true;
      }
    }
  }
  return result;
}
