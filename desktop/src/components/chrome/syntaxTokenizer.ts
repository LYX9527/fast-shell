/* ============================================================================
   1:1 FastShell Syntax Tokenizer & Lossless JSON Formatter
   Matches PanelPalette.Native, SFTPTextSyntax.swift, DatabaseSQLSyntax.swift,
   APIModels.swift, APIWorkbenchEditors.swift & KafkaPayloadJSON.swift
   ============================================================================ */

export type SyntaxLanguage =
  | "json"
  | "jsonc"
  | "graphql"
  | "sql"
  | "yaml"
  | "toml"
  | "ini"
  | "shell"
  | "dockerfile"
  | "xml"
  | "markdown"
  | "code"
  | "plain";

export type SyntaxTokenKind =
  | "plain"
  | "accent"
  | "string"
  | "number"
  | "comment"
  | "key";

export interface SyntaxToken {
  kind: SyntaxTokenKind;
  text: string;
}

export * from "./jsonLosslessFormatter";

export const SYNTAX_LANGUAGE_LABELS: Record<SyntaxLanguage, string> = {
  json: "JSON",
  jsonc: "JSONC",
  graphql: "GraphQL",
  sql: "SQL",
  yaml: "YAML",
  toml: "TOML",
  ini: "INI / Conf",
  shell: "Shell",
  dockerfile: "Dockerfile",
  xml: "XML / HTML",
  markdown: "Markdown",
  code: "Code",
  plain: "Plain Text",
};

const SQL_KEYWORDS = new Set([
  "SELECT", "FROM", "WHERE", "JOIN", "LEFT", "RIGHT", "INNER", "OUTER", "FULL",
  "CROSS", "ON", "AS", "AND", "OR", "NOT", "IN", "IS", "NULL", "TRUE", "FALSE",
  "INSERT", "INTO", "VALUES", "UPDATE", "SET", "DELETE", "CREATE", "ALTER",
  "DROP", "TRUNCATE", "TABLE", "VIEW", "INDEX", "UNIQUE", "DATABASE", "SCHEMA",
  "USER", "ROLE", "GRANT", "REVOKE", "IDENTIFIED", "BY", "WITH", "ORDER",
  "GROUP", "HAVING", "LIMIT", "OFFSET", "TOP", "FETCH", "NEXT", "ROWS", "ONLY",
  "DISTINCT", "UNION", "ALL", "INTERSECT", "EXCEPT", "EXISTS", "BETWEEN",
  "LIKE", "ILIKE", "REGEXP", "RLIKE", "CASE", "WHEN", "THEN", "ELSE", "END",
  "PRIMARY", "KEY", "FOREIGN", "REFERENCES", "CONSTRAINT", "DEFAULT", "CHECK",
  "AUTO_INCREMENT", "SERIAL", "BIGSERIAL", "RETURNING", "CONFLICT", "DO",
  "NOTHING", "EXPLAIN", "ANALYZE", "BEGIN", "START", "TRANSACTION", "COMMIT",
  "ROLLBACK", "SAVEPOINT", "LOCK", "UNLOCK", "DESC", "DESCRIBE", "ASC", "SHOW",
  "TABLES", "DATABASES", "COLUMNS", "FULL", "PROCESSLIST", "STATUS", "VARIABLES",
  "USE", "PRAGMA", "VACUUM", "COMMENT", "IF", "REPLACE", "OVER", "PARTITION",
  "WINDOW", "CAST", "COALESCE", "NULLIF", "COUNT", "SUM", "AVG", "MIN", "MAX",
  "INT", "INTEGER", "BIGINT", "SMALLINT", "TINYINT", "VARCHAR", "CHAR", "TEXT",
  "BOOLEAN", "BOOL", "DATE", "DATETIME", "TIMESTAMP", "TIMESTAMPTZ", "TIME",
  "NUMERIC", "DECIMAL", "FLOAT", "DOUBLE", "REAL", "JSON", "JSONB", "UUID",
  "BLOB", "BYTEA", "ACCOUNT",
]);

const GRAPHQL_KEYWORDS = new Set([
  "query", "mutation", "subscription", "fragment", "on", "type", "interface",
  "union", "enum", "input", "scalar", "schema", "extend", "directive",
  "implements", "repeatable", "true", "false", "null",
]);

const SHELL_KEYWORDS = new Set([
  "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while",
  "until", "case", "esac", "function", "return", "exit", "export", "local",
  "readonly", "set", "unset", "source", "alias", "echo", "printf", "cd", "pwd",
  "sudo", "grep", "awk", "sed", "curl", "docker", "kubectl", "systemctl", "git",
]);

const DOCKER_KEYWORDS = new Set([
  "FROM", "AS", "RUN", "CMD", "LABEL", "MAINTAINER", "EXPOSE", "ENV", "ADD",
  "COPY", "ENTRYPOINT", "VOLUME", "USER", "WORKDIR", "ARG", "ONBUILD",
  "STOPSIGNAL", "HEALTHCHECK", "SHELL",
]);

const CODE_KEYWORDS = new Set([
  "import", "export", "from", "default", "function", "fn", "pub", "let", "const",
  "var", "mut", "return", "if", "else", "match", "switch", "case", "break",
  "continue", "for", "while", "loop", "struct", "enum", "type", "interface",
  "class", "extends", "implements", "impl", "trait", "async", "await", "try",
  "catch", "finally", "throw", "new", "true", "false", "null", "nil", "None",
  "Some", "Ok", "Err", "package", "go", "defer", "select", "chan", "map",
  "def", "elif", "except", "raise", "with", "yield", "lambda", "self",
]);

export function detectSyntaxLanguage(
  filePathOrName?: string,
  sample?: string
): SyntaxLanguage {
  const raw = (filePathOrName || "").trim();
  const base = raw.split(/[\\/]/).pop() || "";
  const lowerBase = base.toLowerCase();
  if (
    lowerBase === "dockerfile" ||
    lowerBase.startsWith("dockerfile.") ||
    lowerBase.endsWith(".dockerfile")
  ) {
    return "dockerfile";
  }
  if (
    lowerBase === ".bashrc" ||
    lowerBase === ".zshrc" ||
    lowerBase === ".profile" ||
    lowerBase === ".bash_profile" ||
    lowerBase.startsWith(".env")
  ) {
    return lowerBase.startsWith(".env") ? "ini" : "shell";
  }
  const dotIdx = lowerBase.lastIndexOf(".");
  const ext = dotIdx >= 0 ? lowerBase.slice(dotIdx + 1) : "";
  switch (ext) {
    case "json":
      return "json";
    case "jsonc":
    case "har":
      return "jsonc";
    case "graphql":
    case "gql":
      return "graphql";
    case "sql":
    case "ddl":
      return "sql";
    case "yml":
    case "yaml":
      return "yaml";
    case "toml":
      return "toml";
    case "ini":
    case "conf":
    case "cfg":
    case "cnf":
    case "properties":
    case "env":
    case "service":
    case "timer":
    case "socket":
      return "ini";
    case "sh":
    case "bash":
    case "zsh":
    case "fish":
    case "ps1":
    case "bat":
    case "cmd":
      return "shell";
    case "xml":
    case "html":
    case "htm":
    case "svg":
    case "plist":
    case "ncx":
    case "csproj":
      return "xml";
    case "md":
    case "markdown":
      return "markdown";
    case "rs":
    case "go":
    case "ts":
    case "tsx":
    case "js":
    case "jsx":
    case "mjs":
    case "cjs":
    case "py":
    case "java":
    case "kt":
    case "swift":
    case "c":
    case "h":
    case "cpp":
    case "hpp":
    case "cs":
    case "php":
    case "rb":
    case "lua":
    case "css":
    case "scss":
      return "code";
    default:
      break;
  }
  const trimmed = (sample || "").trimStart();
  if (trimmed.startsWith("#!/")) return "shell";
  if (trimmed.startsWith("<?xml") || trimmed.startsWith("<!DOCTYPE") || trimmed.startsWith("<html")) {
    return "xml";
  }
  if ((trimmed.startsWith("{") || trimmed.startsWith("[")) && /"[^"]+"\s*:/.test(trimmed.slice(0, 400))) {
    return "json";
  }
  return "plain";
}

/* ============================================================================
   MULTI-LANGUAGE LINE & DOCUMENT TOKENIZER
   ============================================================================ */

export function tokenizeSyntaxDocument(
  text: string,
  language: SyntaxLanguage,
  options?: { kafkaJsonLiterals?: boolean }
): SyntaxToken[][] {
  const lines = text.split("\n");
  if (language === "plain") {
    return lines.map((line) => (line ? [{ kind: "plain", text: line }] : []));
  }
  let inBlockComment = false;
  return lines.map((line) => {
    const out: SyntaxToken[] = [];
    const push = (kind: SyntaxTokenKind, chunk: string) => {
      if (!chunk) return;
      const last = out[out.length - 1];
      if (last && last.kind === kind) {
        last.text += chunk;
      } else {
        out.push({ kind, text: chunk });
      }
    };

    if (language === "markdown") {
      if (/^\s*#{1,6}\s/.test(line)) {
        push("accent", line);
        return out;
      }
      if (/^\s*(```|~~~)/.test(line)) {
        push("comment", line);
        return out;
      }
    }

    if (
      (language === "yaml" || language === "toml" || language === "ini") &&
      !inBlockComment
    ) {
      const trimmed = line.trimStart();
      if (trimmed.startsWith("#") || (language === "ini" && trimmed.startsWith(";"))) {
        push("comment", line);
        return out;
      }
      if (language === "ini" && /^\s*\[[^\]]+\]/.test(line)) {
        push("accent", line);
        return out;
      }
      const sepMatch =
        language === "yaml"
          ? /^(\s*-?\s*)([A-Za-z0-9_.-]+)(\s*:)(.*)$/.exec(line)
          : /^(\s*)([A-Za-z0-9_."-]+)(\s*=)(.*)$/.exec(line);
      if (sepMatch) {
        push("plain", sepMatch[1]);
        push("key", sepMatch[2]);
        push("plain", sepMatch[3]);
        tokenizeInlineRest(sepMatch[4], language, push, options);
        return out;
      }
    }

    let i = 0;
    const len = line.length;
    while (i < len) {
      if (inBlockComment) {
        const closeTag = language === "xml" ? "-->" : "*/";
        const endIdx = line.indexOf(closeTag, i);
        if (endIdx < 0) {
          push("comment", line.slice(i));
          break;
        }
        push("comment", line.slice(i, endIdx + closeTag.length));
        i = endIdx + closeTag.length;
        inBlockComment = false;
        continue;
      }

      const ch = line[i];

      // Block comment start
      if (
        (language === "sql" || language === "code" || language === "jsonc") &&
        line.startsWith("/*", i)
      ) {
        const endIdx = line.indexOf("*/", i + 2);
        if (endIdx < 0) {
          push("comment", line.slice(i));
          inBlockComment = true;
          break;
        }
        push("comment", line.slice(i, endIdx + 2));
        i = endIdx + 2;
        continue;
      }
      if (language === "xml" && line.startsWith("<!--", i)) {
        const endIdx = line.indexOf("-->", i + 4);
        if (endIdx < 0) {
          push("comment", line.slice(i));
          inBlockComment = true;
          break;
        }
        push("comment", line.slice(i, endIdx + 3));
        i = endIdx + 3;
        continue;
      }

      // Line comments
      if (
        (language === "sql" && line.startsWith("--", i)) ||
        ((language === "code" || language === "jsonc") && line.startsWith("//", i)) ||
        ((language === "shell" ||
          language === "dockerfile" ||
          language === "graphql" ||
          language === "yaml" ||
          language === "toml" ||
          language === "sql") &&
          ch === "#")
      ) {
        push("comment", line.slice(i));
        break;
      }

      // XML tags & attributes
      if (language === "xml" && ch === "<") {
        const m = /^<\/?[A-Za-z0-9:_-]+/.exec(line.slice(i));
        if (m) {
          push("accent", m[0]);
          i += m[0].length;
          while (i < len && line[i] !== ">") {
            if (line[i] === '"' || line[i] === "'") {
              const q = line[i];
              let j = i + 1;
              while (j < len && line[j] !== q) j++;
              push("string", line.slice(i, Math.min(len, j + 1)));
              i = Math.min(len, j + 1);
            } else {
              const attr = /^[A-Za-z_:][A-Za-z0-9_.:-]*/.exec(line.slice(i));
              if (attr) {
                push("key", attr[0]);
                i += attr[0].length;
              } else {
                push("plain", line[i++]);
              }
            }
          }
          if (i < len && line[i] === ">") {
            push("accent", ">");
            i++;
          }
          continue;
        }
      }

      // Strings
      if (
        ch === '"' ||
        (ch === "'" && language !== "json" && language !== "jsonc") ||
        (ch === "`" && (language === "sql" || language === "code" || language === "markdown" || language === "shell"))
      ) {
        const quote = ch;
        let j = i + 1;
        while (j < len) {
          if (line[j] === "\\" && quote !== "`") {
            j += 2;
            continue;
          }
          if (line[j] === quote) {
            if (language === "sql" && quote === "'" && line[j + 1] === "'") {
              j += 2;
              continue;
            }
            j++;
            break;
          }
          j++;
        }
        const rawStr = line.slice(i, j);
        let k = j;
        while (k < len && (line[k] === " " || line[k] === "\t")) k++;
        const isJsonKey =
          (language === "json" || language === "jsonc") &&
          quote === '"' &&
          line[k] === ":";
        const isSqlQuotedIdent =
          language === "sql" && (quote === "`" || quote === '"');
        push(
          isJsonKey
            ? "accent"
            : isSqlQuotedIdent || (language === "markdown" && quote === "`")
            ? "key"
            : "string",
          rawStr
        );
        i = j;
        continue;
      }

      // GraphQL / Shell $variables & @directives
      if (
        (language === "graphql" && (ch === "$" || ch === "@")) ||
        (language === "shell" && ch === "$") ||
        (language === "sql" && (ch === "@" || ch === ":"))
      ) {
        const m = /^[$@:][{]?[A-Za-z_][A-Za-z0-9_]*[}]?/.exec(line.slice(i));
        if (m) {
          push(language === "graphql" ? "accent" : "key", m[0]);
          i += m[0].length;
          continue;
        }
      }

      // Numbers
      if (
        (ch >= "0" && ch <= "9") ||
        (ch === "-" && i + 1 < len && line[i + 1] >= "0" && line[i + 1] <= "9")
      ) {
        const prev = i > 0 ? line[i - 1] : " ";
        if (!/[A-Za-z0-9_]/.test(prev)) {
          const m = /^-?(?:0x[0-9a-fA-F]+|\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)/.exec(
            line.slice(i)
          );
          if (m) {
            push("number", m[0]);
            i += m[0].length;
            continue;
          }
        }
      }

      // Identifiers & Keywords
      if (/[A-Za-z_]/.test(ch)) {
        const m = /^[A-Za-z_][A-Za-z0-9_-]*/.exec(line.slice(i));
        if (m) {
          const word = m[0];
          let kind: SyntaxTokenKind = "plain";
          if (language === "json" || language === "jsonc") {
            if (word === "true" || word === "false" || word === "null") {
              kind = options?.kafkaJsonLiterals ? "number" : "accent";
            }
          } else if (language === "sql") {
            if (SQL_KEYWORDS.has(word.toUpperCase())) kind = "accent";
          } else if (language === "graphql") {
            if (GRAPHQL_KEYWORDS.has(word)) kind = "accent";
          } else if (language === "shell") {
            if (SHELL_KEYWORDS.has(word)) kind = "accent";
          } else if (language === "dockerfile") {
            if (i === 0 && DOCKER_KEYWORDS.has(word.toUpperCase())) kind = "accent";
          } else if (language === "code") {
            if (CODE_KEYWORDS.has(word)) kind = "accent";
          }
          push(kind, word);
          i += word.length;
          continue;
        }
      }

      push("plain", ch);
      i++;
    }
    return out;
  });
}

function tokenizeInlineRest(
  rest: string,
  language: SyntaxLanguage,
  push: (kind: SyntaxTokenKind, chunk: string) => void,
  options?: { kafkaJsonLiterals?: boolean }
) {
  const sub = tokenizeSyntaxDocument(rest, language === "yaml" ? "jsonc" : "code", options)[0] || [];
  for (const tok of sub) {
    push(tok.kind, tok.text);
  }
}
