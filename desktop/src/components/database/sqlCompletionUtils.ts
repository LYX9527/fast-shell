import type { DbColumnInfo, DbObjectEntry } from "../../types";
import { quoteIdent } from "./dbUtils";

export type SqlSuggestionKind =
  | "keyword"
  | "table"
  | "view"
  | "column"
  | "cte"
  | "alias";

export interface SqlCompletionChoice {
  key: string;
  label: string;
  insertText: string;
  kind: SqlSuggestionKind;
  detail: string;
  score: number;
}

export interface SqlParsedScope {
  cteNames: string[];
  aliases: Map<string, string>; // lowerAlias -> rawTableName
  referencedTables: string[]; // lower table names referenced in query
}

export interface SqlCompletionContext {
  replaceStart: number;
  replaceEnd: number;
  prefix: string;
  qualifier: string | null; // e.g. "o" in "o.id" or "public" in "public.users"
  afterDot: boolean;
  expectsRelation: boolean;
  choices: SqlCompletionChoice[];
  referencedObjects: DbObjectEntry[];
}

const COMMON_SQL_KEYWORDS: string[] = [
  "SELECT",
  "SELECT DISTINCT",
  "FROM",
  "WHERE",
  "JOIN",
  "LEFT JOIN",
  "LEFT OUTER JOIN",
  "INNER JOIN",
  "RIGHT JOIN",
  "CROSS JOIN",
  "FULL OUTER JOIN",
  "ON",
  "USING",
  "GROUP BY",
  "HAVING",
  "ORDER BY",
  "ASC",
  "DESC",
  "LIMIT",
  "OFFSET",
  "WITH",
  "WITH RECURSIVE",
  "UNION",
  "UNION ALL",
  "INTERSECT",
  "EXCEPT",
  "INSERT INTO",
  "VALUES",
  "UPDATE",
  "SET",
  "DELETE FROM",
  "RETURNING",
  "EXPLAIN",
  "EXPLAIN ANALYZE",
  "CREATE TABLE",
  "CREATE TABLE IF NOT EXISTS",
  "CREATE VIEW",
  "CREATE INDEX",
  "CREATE UNIQUE INDEX",
  "ALTER TABLE",
  "ADD COLUMN",
  "DROP COLUMN",
  "RENAME TO",
  "DROP TABLE",
  "DROP TABLE IF EXISTS",
  "TRUNCATE TABLE",
  "BEGIN",
  "COMMIT",
  "ROLLBACK",
  "AS",
  "AND",
  "OR",
  "NOT",
  "IN",
  "NOT IN",
  "EXISTS",
  "NOT EXISTS",
  "IS NULL",
  "IS NOT NULL",
  "LIKE",
  "ILIKE",
  "BETWEEN",
  "CASE WHEN",
  "WHEN",
  "THEN",
  "ELSE",
  "END",
  "DISTINCT",
  "PRIMARY KEY",
  "FOREIGN KEY",
  "REFERENCES",
  "DEFAULT",
  "NOT NULL",
  "UNIQUE",
  "COUNT",
  "SUM",
  "AVG",
  "MIN",
  "MAX",
  "COALESCE",
  "NULLIF",
  "CAST",
  "LOWER",
  "UPPER",
  "TRIM",
  "SUBSTRING",
  "LENGTH",
  "ROUND",
  "ROW_NUMBER",
  "RANK",
  "DENSE_RANK",
  "OVER",
  "PARTITION BY",
  "CURRENT_TIMESTAMP",
  "CURRENT_DATE",
  "NOW",
];

const DIALECT_EXTRA_KEYWORDS: Record<string, string[]> = {
  mysql: [
    "SHOW TABLES",
    "SHOW DATABASES",
    "SHOW CREATE TABLE",
    "SHOW COLUMNS FROM",
    "SHOW INDEX FROM",
    "SHOW PROCESSLIST",
    "DESCRIBE",
    "ON DUPLICATE KEY UPDATE",
    "INSERT IGNORE INTO",
    "REPLACE INTO",
    "DATE_FORMAT",
    "IFNULL",
    "GROUP_CONCAT",
    "JSON_EXTRACT",
  ],
  mariadb: [
    "SHOW TABLES",
    "SHOW DATABASES",
    "SHOW CREATE TABLE",
    "DESCRIBE",
    "ON DUPLICATE KEY UPDATE",
    "INSERT IGNORE INTO",
    "DATE_FORMAT",
    "IFNULL",
    "GROUP_CONCAT",
  ],
  postgres: [
    "ON CONFLICT",
    "DO NOTHING",
    "DO UPDATE SET",
    "DISTINCT ON",
    "NULLS FIRST",
    "NULLS LAST",
    "DATE_TRUNC",
    "STRING_AGG",
    "ARRAY_AGG",
    "JSONB_BUILD_OBJECT",
    "TO_CHAR",
    "GENERATE_SERIES",
  ],
  kingbase: [
    "ON CONFLICT",
    "DO NOTHING",
    "DO UPDATE SET",
    "NULLS FIRST",
    "NULLS LAST",
    "DATE_TRUNC",
    "STRING_AGG",
    "TO_CHAR",
  ],
  sqlite: [
    "PRAGMA TABLE_INFO",
    "PRAGMA INDEX_LIST",
    "PRAGMA FOREIGN_KEYS",
    "EXPLAIN QUERY PLAN",
    "INSERT OR IGNORE INTO",
    "INSERT OR REPLACE INTO",
    "IFNULL",
    "STRFTIME",
    "JSON_EXTRACT",
  ],
  sqlserver: ["TOP", "NOLOCK", "ISNULL", "DATEADD", "DATEDIFF", "CONVERT"],
  oracle: ["ROWNUM", "NVL", "SYSDATE", "SYSTIMESTAMP", "TO_DATE", "TO_CHAR"],
  dm: ["ROWNUM", "NVL", "SYSDATE", "TO_DATE", "TO_CHAR"],
  clickhouse: [
    "FINAL",
    "SAMPLE",
    "PREWHERE",
    "FORMAT",
    " uniqExact",
    "toDateTime",
    "toStartOfDay",
  ],
};

const ALIAS_STOP_WORDS = new Set([
  "WHERE",
  "JOIN",
  "LEFT",
  "RIGHT",
  "INNER",
  "OUTER",
  "FULL",
  "CROSS",
  "NATURAL",
  "ON",
  "USING",
  "GROUP",
  "ORDER",
  "HAVING",
  "LIMIT",
  "OFFSET",
  "FETCH",
  "UNION",
  "INTERSECT",
  "EXCEPT",
  "SET",
  "VALUES",
  "RETURNING",
  "WINDOW",
  "FOR",
  "INTO",
  "SELECT",
  "WITH",
]);

interface ScannedSpan {
  kind: "code" | "string" | "comment";
  start: number;
  end: number;
}

/** Scans SQL into code vs comment/string spans so we never trigger inside strings/comments. */
function scanSqlSpans(sql: string): ScannedSpan[] {
  const spans: ScannedSpan[] = [];
  let i = 0;
  let codeStart = 0;
  const n = sql.length;

  const flushCode = (pos: number) => {
    if (pos > codeStart) {
      spans.push({ kind: "code", start: codeStart, end: pos });
    }
  };

  while (i < n) {
    const ch = sql[i];
    const next = sql[i + 1];
    if (ch === "-" && next === "-") {
      flushCode(i);
      const start = i;
      i += 2;
      while (i < n && sql[i] !== "\n") i++;
      spans.push({ kind: "comment", start, end: i });
      codeStart = i;
    } else if (ch === "/" && next === "*") {
      flushCode(i);
      const start = i;
      i += 2;
      while (i < n && !(sql[i] === "*" && sql[i + 1] === "/")) i++;
      if (i < n) i += 2;
      spans.push({ kind: "comment", start, end: i });
      codeStart = i;
    } else if (ch === "'") {
      flushCode(i);
      const start = i;
      i += 1;
      while (i < n) {
        if (sql[i] === "\\") {
          i += 2;
        } else if (sql[i] === "'" && sql[i + 1] === "'") {
          i += 2;
        } else if (sql[i] === "'") {
          i += 1;
          break;
        } else {
          i += 1;
        }
      }
      spans.push({ kind: "string", start, end: i });
      codeStart = i;
    } else {
      i += 1;
    }
  }
  flushCode(n);
  return spans;
}

function stripIdentifierQuotes(raw: string): string {
  const s = raw.trim();
  if (
    (s.startsWith('"') && s.endsWith('"')) ||
    (s.startsWith("`") && s.endsWith("`"))
  ) {
    return s.slice(1, -1);
  }
  if (s.startsWith("[") && s.endsWith("]")) {
    return s.slice(1, -1);
  }
  return s;
}

/** Extracts CTE names (`WITH cte AS (...)`), table aliases (`FROM tbl t`), and referenced tables. */
export function parseSqlScope(sql: string, spans?: ScannedSpan[]): SqlParsedScope {
  const activeSpans = spans ?? scanSqlSpans(sql);
  const cleanSql = activeSpans
    .map((sp) =>
      sp.kind === "code"
        ? sql.slice(sp.start, sp.end)
        : " ".repeat(sp.end - sp.start)
    )
    .join("");

  const cteNames: string[] = [];
  const cteSeen = new Set<string>();
  const cteRegex =
    /\b(?:WITH(?:\s+RECURSIVE)?|,)\s*([`"[A-Za-z_][\w$`"\]]*)\s*(?:\([^)]*\))?\s+AS\s*\(/gi;
  let m: RegExpExecArray | null;
  while ((m = cteRegex.exec(cleanSql)) !== null) {
    const name = stripIdentifierQuotes(m[1]);
    if (name && !cteSeen.has(name.toLowerCase())) {
      cteSeen.add(name.toLowerCase());
      cteNames.push(name);
    }
  }

  const aliases = new Map<string, string>();
  const referencedSet = new Set<string>();

  const relRegex =
    /\b(?:FROM|JOIN|UPDATE|INTO|TABLE)\s+([`"[A-Za-z_][\w$`"\]]*(?:\s*\.\s*[`"[A-Za-z_][\w$`"\]]*)?)(?:\s+(?:AS\s+)?([A-Za-z_][\w$]*))?/gi;
  while ((m = relRegex.exec(cleanSql)) !== null) {
    const rawRel = m[1].replace(/\s+/g, "");
    const parts = rawRel.split(".").map(stripIdentifierQuotes);
    const tblName = parts[parts.length - 1];
    if (!tblName) continue;
    if (!cteSeen.has(tblName.toLowerCase())) {
      referencedSet.add(tblName.toLowerCase());
    }
    const candidateAlias = m[2];
    if (
      candidateAlias &&
      !ALIAS_STOP_WORDS.has(candidateAlias.toUpperCase())
    ) {
      aliases.set(candidateAlias.toLowerCase(), tblName);
    }
  }

  return {
    cteNames,
    aliases,
    referencedTables: Array.from(referencedSet),
  };
}

function scoreMatch(candidate: string, prefixLower: string): number | null {
  if (!prefixLower) return 50;
  const lower = candidate.toLowerCase();
  if (lower === prefixLower) return null; // already typed completely
  if (lower.startsWith(prefixLower)) return 100 - Math.min(30, candidate.length);
  const idx = lower.indexOf(prefixLower);
  if (idx > 0) return 45 - Math.min(20, idx);
  return null;
}

function needsQuoting(ident: string): boolean {
  return !/^[A-Za-z_][A-Za-z0-9_$]*$/.test(ident);
}

export function buildSqlCompletionContext(params: {
  sql: string;
  caret: number;
  engine: string;
  objects: DbObjectEntry[];
  columnsByHandle: Record<number, DbColumnInfo[]>;
  t: (key: string) => string;
}): SqlCompletionContext | null {
  const { sql, caret, engine, objects, columnsByHandle, t } = params;
  if (caret < 0 || caret > sql.length) return null;

  const spans = scanSqlSpans(sql);
  for (const sp of spans) {
    if (sp.kind !== "code" && caret > sp.start && caret <= sp.end) {
      return null;
    }
  }

  const scope = parseSqlScope(sql, spans);

  // Also check any `qualifier.` right before caret to ensure its table columns get loaded
  const before = sql.slice(0, caret);
  const tokenMatch = before.match(
    /(?:([`"[A-Za-z_][\w$`"\]]*)\s*\.\s*)?([A-Za-z0-9_$]*)$/
  );
  if (!tokenMatch) return null;

  const rawQualifier = tokenMatch[1]
    ? stripIdentifierQuotes(tokenMatch[1])
    : null;
  const prefix = tokenMatch[2] ?? "";
  const afterDot = Boolean(rawQualifier);
  const replaceStart = caret - prefix.length;
  const replaceEnd = caret;

  // Resolve referenced DbObjectEntry list (for lazy column loading)
  const referencedObjects: DbObjectEntry[] = [];
  const seenHandles = new Set<number>();
  const addObjByName = (nameLower: string) => {
    for (const obj of objects) {
      if (obj.name.toLowerCase() === nameLower && !seenHandles.has(obj.handle)) {
        seenHandles.add(obj.handle);
        referencedObjects.push(obj);
      }
    }
  };
  for (const tblLower of scope.referencedTables) {
    addObjByName(tblLower);
  }
  if (rawQualifier) {
    const qLower = rawQualifier.toLowerCase();
    const aliasedTable = scope.aliases.get(qLower);
    if (aliasedTable) addObjByName(aliasedTable.toLowerCase());
    addObjByName(qLower);
  }

  // Trigger threshold: >= 1 char after `.` (or 0 chars after `.` if qualifier is a known alias/table/schema),
  // or >= 2 chars for standalone keywords/tables/CTEs/columns.
  const qLower = rawQualifier?.toLowerCase() ?? "";
  const isKnownQualifier =
    afterDot &&
    (scope.aliases.has(qLower) ||
      objects.some(
        (o) =>
          o.name.toLowerCase() === qLower ||
          (o.schema && o.schema.toLowerCase() === qLower)
      ));

  if (afterDot) {
    if (prefix.length < 1 && !isKnownQualifier) return null;
  } else if (prefix.length < 2) {
    return null;
  }

  const prefixLower = prefix.toLowerCase();
  const beforeToken = sql.slice(0, replaceStart).trimEnd();
  const prevWordMatch = beforeToken.match(/([A-Za-z_]+)$/);
  const prevWord = prevWordMatch ? prevWordMatch[1].toUpperCase() : "";
  const expectsRelation = ["FROM", "JOIN", "UPDATE", "INTO", "TABLE"].includes(
    prevWord
  );

  const choices: SqlCompletionChoice[] = [];
  const seenKeys = new Set<string>();
  const pushChoice = (choice: SqlCompletionChoice) => {
    if (seenKeys.has(choice.key)) return;
    seenKeys.add(choice.key);
    choices.push(choice);
  };

  if (afterDot && rawQualifier) {
    // 1. Check if qualifier is an alias or table name -> suggest columns of that table
    const targetTableName = scope.aliases.get(qLower) ?? rawQualifier;
    const matchedTables = objects.filter(
      (o) => o.name.toLowerCase() === targetTableName.toLowerCase()
    );
    for (const tbl of matchedTables) {
      const cols = columnsByHandle[tbl.handle] || [];
      for (const col of cols) {
        const sc = scoreMatch(col.name, prefixLower);
        if (sc === null) continue;
        const insertText = needsQuoting(col.name)
          ? quoteIdent(col.name, engine)
          : col.name;
        pushChoice({
          key: `col:${tbl.handle}:${col.name}`,
          label: col.name,
          insertText,
          kind: "column",
          detail: `${tbl.name} · ${col.dataType}`,
          score: sc + 30,
        });
      }
    }

    // 2. Check if qualifier is a schema name -> suggest tables/views in that schema
    const schemaTables = objects.filter(
      (o) => o.schema && o.schema.toLowerCase() === qLower
    );
    for (const obj of schemaTables) {
      const sc = scoreMatch(obj.name, prefixLower);
      if (sc === null) continue;
      const isView = obj.objectType.toUpperCase().includes("VIEW");
      const insertText = needsQuoting(obj.name)
        ? quoteIdent(obj.name, engine)
        : obj.name;
      pushChoice({
        key: `obj:${obj.schema}.${obj.name}`,
        label: obj.name,
        insertText,
        kind: isView ? "view" : "table",
        detail: isView ? t("视图") : t("表"),
        score: sc + 20,
      });
    }
  } else {
    // Non-dot completion: CTEs, aliases, tables/views, cached columns of referenced tables, and SQL keywords
    for (const cte of scope.cteNames) {
      const sc = scoreMatch(cte, prefixLower);
      if (sc === null) continue;
      pushChoice({
        key: `cte:${cte}`,
        label: cte,
        insertText: cte,
        kind: "cte",
        detail: "CTE",
        score: sc + (expectsRelation ? 35 : 22),
      });
    }

    for (const [aliasLower, targetTbl] of scope.aliases.entries()) {
      const sc = scoreMatch(aliasLower, prefixLower);
      if (sc === null) continue;
      pushChoice({
        key: `alias:${aliasLower}`,
        label: aliasLower,
        insertText: aliasLower,
        kind: "alias",
        detail: `${t("别名")} → ${targetTbl}`,
        score: sc + (expectsRelation ? 5 : 28),
      });
    }

    for (const obj of objects) {
      const sc = scoreMatch(obj.name, prefixLower);
      if (sc === null) continue;
      const isView = obj.objectType.toUpperCase().includes("VIEW");
      const insertText = needsQuoting(obj.name)
        ? quoteIdent(obj.name, engine)
        : obj.name;
      pushChoice({
        key: `tbl:${obj.schema}:${obj.name}`,
        label: obj.name,
        insertText,
        kind: isView ? "view" : "table",
        detail: obj.schema
          ? `${obj.schema} · ${isView ? t("视图") : t("表")}`
          : isView
          ? t("视图")
          : t("表"),
        score: sc + (expectsRelation ? 32 : 16),
      });
    }

    if (!expectsRelation) {
      for (const tbl of referencedObjects) {
        const cols = columnsByHandle[tbl.handle] || [];
        for (const col of cols) {
          const sc = scoreMatch(col.name, prefixLower);
          if (sc === null) continue;
          const insertText = needsQuoting(col.name)
            ? quoteIdent(col.name, engine)
            : col.name;
          pushChoice({
            key: `col:${col.name}:${tbl.name}`,
            label: col.name,
            insertText,
            kind: "column",
            detail: `${tbl.name} · ${col.dataType}`,
            score: sc + 24,
          });
        }
      }
    }

    const kwList = [
      ...COMMON_SQL_KEYWORDS,
      ...(DIALECT_EXTRA_KEYWORDS[engine] || []),
    ];
    for (const kw of kwList) {
      const sc = scoreMatch(kw, prefixLower);
      if (sc === null) continue;
      pushChoice({
        key: `kw:${kw}`,
        label: kw,
        insertText: kw,
        kind: "keyword",
        detail: "SQL",
        score: sc + (expectsRelation ? -5 : 10),
      });
    }
  }

  choices.sort((a, b) => b.score - a.score || a.label.localeCompare(b.label));

  return {
    replaceStart,
    replaceEnd,
    prefix,
    qualifier: rawQualifier,
    afterDot,
    expectsRelation,
    choices: choices.slice(0, 48),
    referencedObjects,
  };
}

/** Measures exact viewport pixel coordinates of `caretIndex` inside a `<textarea>` using a DOM mirror. */
export function measureTextareaCaretViewportPos(
  textarea: HTMLTextAreaElement,
  caretIndex: number
): { left: number; top: number; lineHeight: number } {
  const rect = textarea.getBoundingClientRect();
  const cs = window.getComputedStyle(textarea);
  const lineHeight = parseFloat(cs.lineHeight) || 19;

  const mirror = document.createElement("div");
  mirror.style.position = "fixed";
  mirror.style.left = "-9999px";
  mirror.style.top = "0";
  mirror.style.visibility = "hidden";
  mirror.style.pointerEvents = "none";
  mirror.style.whiteSpace = "pre";
  mirror.style.fontFamily = cs.fontFamily;
  mirror.style.fontSize = cs.fontSize;
  mirror.style.fontWeight = cs.fontWeight;
  mirror.style.letterSpacing = cs.letterSpacing;
  mirror.style.lineHeight = cs.lineHeight;
  mirror.style.padding = cs.padding;
  mirror.style.border = cs.border;
  mirror.style.boxSizing = cs.boxSizing;

  const textBefore = textarea.value.slice(0, caretIndex);
  mirror.textContent = textBefore;
  const marker = document.createElement("span");
  marker.textContent = "\u200b";
  mirror.appendChild(marker);
  document.body.appendChild(mirror);

  const markerLeft = marker.offsetLeft - textarea.scrollLeft;
  const markerTop = marker.offsetTop - textarea.scrollTop;
  document.body.removeChild(mirror);

  const clampedLeft = Math.max(
    rect.left + 8,
    Math.min(rect.right - 24, rect.left + markerLeft)
  );
  const clampedTop = Math.max(
    rect.top + 4,
    Math.min(rect.bottom - 4, rect.top + markerTop)
  );

  return {
    left: clampedLeft,
    top: clampedTop,
    lineHeight,
  };
}
