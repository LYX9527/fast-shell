import type { DbCell } from "../../types";
import {
  type NormalizedSelectionBox,
  qualifiedRelation,
  quoteIdent,
  quoteLiteral,
} from "./dbUtils";

/**
 * Lexically safe SQL multi-statement splitter.
 * Ignores semicolons inside:
 * - Single-quoted strings ('...', with '' or \' escapes)
 * - Double-quoted identifiers/strings ("...", with "" escapes)
 * - Backtick-quoted identifiers (`...`, with `` escapes)
 * - Bracket-quoted identifiers ([...], with ]] escapes)
 * - PostgreSQL dollar-quoted strings ($$...$$ or $tag$...$tag$)
 * - Single-line comments (-- ... and # ...)
 * - Block comments (/* ... *​/, including nested block comments)
 */
export function splitSqlStatements(rawSql: string): string[] {
  // Handle MySQL `DELIMITER $$` directives and SQL Server standalone `GO` batch separators
  const normalizedLines: string[] = [];
  let customDelimiter = ";";
  const out: string[] = [];
  let pendingCustomBuf: string[] = [];

  const flushStandardChunk = (chunk: string) => {
    out.push(...splitStandardSqlChunk(chunk));
  };

  for (const line of rawSql.split(/\r?\n/)) {
    const delimMatch = /^\s*DELIMITER\s+(\S+)\s*$/i.exec(line);
    if (delimMatch) {
      if (customDelimiter === ";" && normalizedLines.length > 0) {
        flushStandardChunk(normalizedLines.join("\n"));
        normalizedLines.length = 0;
      } else if (customDelimiter !== ";" && pendingCustomBuf.length > 0) {
        const body = pendingCustomBuf.join("\n").trim();
        if (body) out.push(body);
        pendingCustomBuf = [];
      }
      customDelimiter = delimMatch[1];
      continue;
    }

    if (customDelimiter === ";" && /^\s*GO(?:\s+\d+)?\s*$/i.test(line)) {
      if (normalizedLines.length > 0) {
        flushStandardChunk(normalizedLines.join("\n"));
        normalizedLines.length = 0;
      }
      continue;
    }

    if (customDelimiter !== ";") {
      const trimmedEnd = line.trimEnd();
      if (trimmedEnd.endsWith(customDelimiter)) {
        pendingCustomBuf.push(
          trimmedEnd.slice(0, trimmedEnd.length - customDelimiter.length)
        );
        const fullStmt = pendingCustomBuf.join("\n").trim();
        if (stripSqlCommentsAndLiterals(fullStmt).trim().length > 0) {
          out.push(fullStmt);
        }
        pendingCustomBuf = [];
      } else {
        pendingCustomBuf.push(line);
      }
    } else {
      normalizedLines.push(line);
    }
  }

  if (pendingCustomBuf.length > 0) {
    const rem = pendingCustomBuf.join("\n").trim();
    if (stripSqlCommentsAndLiterals(rem).trim().length > 0) out.push(rem);
  }
  if (normalizedLines.length > 0) {
    flushStandardChunk(normalizedLines.join("\n"));
  }
  return out;
}

function splitStandardSqlChunk(rawSql: string): string[] {
  const out: string[] = [];
  let start = 0;
  let i = 0;
  let compoundBlockDepth = 0;
  let inProceduralCreate = false;
  const n = rawSql.length;

  const isIdentChar = (c: string) => /[A-Za-z0-9_$]/.test(c);

  while (i < n) {
    const ch = rawSql[i];
    const next = i + 1 < n ? rawSql[i + 1] : "";

    // 1. Line comment: --
    if (ch === "-" && next === "-") {
      i += 2;
      while (i < n && rawSql[i] !== "\n") i++;
      continue;
    }

    // 2. MySQL line comment: #
    if (ch === "#") {
      i += 1;
      while (i < n && rawSql[i] !== "\n") i++;
      continue;
    }

    // 3. Block comment: /* ... */
    if (ch === "/" && next === "*") {
      i += 2;
      let depth = 1;
      while (i < n && depth > 0) {
        if (rawSql[i] === "/" && rawSql[i + 1] === "*") {
          depth++;
          i += 2;
        } else if (rawSql[i] === "*" && rawSql[i + 1] === "/") {
          depth--;
          i += 2;
        } else {
          i++;
        }
      }
      continue;
    }

    // 4. Single-quoted string: '...'
    if (ch === "'") {
      i += 1;
      while (i < n) {
        if (rawSql[i] === "\\") i += 2;
        else if (rawSql[i] === "'" && rawSql[i + 1] === "'") i += 2;
        else if (rawSql[i] === "'") {
          i += 1;
          break;
        } else i += 1;
      }
      continue;
    }

    // 5. Double-quoted identifier/string: "..."
    if (ch === '"') {
      i += 1;
      while (i < n) {
        if (rawSql[i] === '"' && rawSql[i + 1] === '"') i += 2;
        else if (rawSql[i] === '"') {
          i += 1;
          break;
        } else i += 1;
      }
      continue;
    }

    // 6. Backtick identifier: `...`
    if (ch === "`") {
      i += 1;
      while (i < n) {
        if (rawSql[i] === "`" && rawSql[i + 1] === "`") i += 2;
        else if (rawSql[i] === "`") {
          i += 1;
          break;
        } else i += 1;
      }
      continue;
    }

    // 7. SQL Server bracket identifier: [...]
    if (ch === "[") {
      i += 1;
      while (i < n) {
        if (rawSql[i] === "]" && rawSql[i + 1] === "]") i += 2;
        else if (rawSql[i] === "]") {
          i += 1;
          break;
        } else i += 1;
      }
      continue;
    }

    // 8. PostgreSQL Dollar-Quoted String: $$...$$ or $tag$...$tag$
    if (ch === "$") {
      const m = /^\$([A-Za-z_][A-Za-z0-9_]*)?\$/.exec(rawSql.slice(i));
      if (m) {
        const tag = m[0];
        i += tag.length;
        const closeIdx = rawSql.indexOf(tag, i);
        i = closeIdx >= 0 ? closeIdx + tag.length : n;
        continue;
      }
    }

    // 9. Procedural BEGIN ... END / CASE ... END tracking for Triggers/Procedures/Functions
    if ((i === 0 || !isIdentChar(rawSql[i - 1])) && /[A-Za-z]/.test(ch)) {
      let endTok = i + 1;
      while (endTok < n && isIdentChar(rawSql[endTok])) endTok++;
      const word = rawSql.slice(i, endTok).toUpperCase();
      if (
        word === "PROCEDURE" ||
        word === "FUNCTION" ||
        word === "TRIGGER" ||
        word === "PACKAGE"
      ) {
        inProceduralCreate = true;
      } else if (word === "BEGIN") {
        // Ignore transaction `BEGIN;` by checking if next non-space token is `;` or `TRANSACTION`/`WORK`
        const after = rawSql.slice(endTok).trimStart();
        if (
          inProceduralCreate ||
          !/^(;|TRANSACTION\b|WORK\b|DEFERRED\b|IMMEDIATE\b|EXCLUSIVE\b)/i.test(
            after
          )
        ) {
          compoundBlockDepth += 1;
        }
      } else if (word === "CASE" && compoundBlockDepth > 0) {
        compoundBlockDepth += 1;
      } else if (word === "END" && compoundBlockDepth > 0) {
        const after = rawSql.slice(endTok).trimStart();
        if (!/^(IF\b|LOOP\b|REPEAT\b|WHILE\b)/i.test(after)) {
          compoundBlockDepth = Math.max(0, compoundBlockDepth - 1);
        }
      }
      i = endTok;
      continue;
    }

    // 10. Top-level statement delimiter: ;
    if (ch === ";" && compoundBlockDepth === 0) {
      const stmt = rawSql.slice(start, i).trim();
      if (stripSqlCommentsAndLiterals(stmt).trim().length > 0) {
        out.push(stmt);
      }
      inProceduralCreate = false;
      start = i + 1;
    }

    i += 1;
  }

  const tail = rawSql.slice(start).trim();
  if (stripSqlCommentsAndLiterals(tail).trim().length > 0) {
    out.push(tail);
  }
  return out;
}

/** Strips comments and string literals to safely inspect SQL keywords without false positives. */
export function stripSqlCommentsAndLiterals(sql: string): string {
  let out = "";
  let i = 0;
  const n = sql.length;
  while (i < n) {
    const ch = sql[i];
    const next = i + 1 < n ? sql[i + 1] : "";
    if (ch === "-" && next === "-") {
      i += 2;
      while (i < n && sql[i] !== "\n") i++;
      out += " ";
    } else if (ch === "#") {
      i += 1;
      while (i < n && sql[i] !== "\n") i++;
      out += " ";
    } else if (ch === "/" && next === "*") {
      i += 2;
      while (i < n && !(sql[i] === "*" && sql[i + 1] === "/")) i++;
      i += 2;
      out += " ";
    } else if (ch === "'") {
      i += 1;
      while (i < n) {
        if (sql[i] === "\\") i += 2;
        else if (sql[i] === "'" && sql[i + 1] === "'") i += 2;
        else if (sql[i] === "'") {
          i += 1;
          break;
        } else i += 1;
      }
      out += " '' ";
    } else if (ch === "$") {
      const m = /^\$([A-Za-z_][A-Za-z0-9_]*)?\$/.exec(sql.slice(i));
      if (m) {
        const tag = m[0];
        i += tag.length;
        const closeIdx = sql.indexOf(tag, i);
        i = closeIdx >= 0 ? closeIdx + tag.length : n;
        out += " '' ";
      } else {
        out += ch;
        i += 1;
      }
    } else {
      out += ch;
      i += 1;
    }
  }
  return out;
}

export function isWriteOrDdlSqlBatch(rawSql: string): boolean {
  const stmts = splitSqlStatements(rawSql);
  for (const st of stmts) {
    const clean = stripSqlCommentsAndLiterals(st).trim();
    if (
      /^(INSERT|UPDATE|DELETE|MERGE|REPLACE|UPSERT|CREATE|ALTER|DROP|TRUNCATE|RENAME|GRANT|REVOKE|CALL|EXEC|EXECUTE|VACUUM|OPTIMIZE|REINDEX)\b/i.test(
        clean
      )
    ) {
      return true;
    }
  }
  return false;
}

export function detectProdHighRiskSql(
  rawSql: string
): "drop" | "noWhere" | null {
  const stmts = splitSqlStatements(rawSql);
  for (const st of stmts) {
    const clean = stripSqlCommentsAndLiterals(st).trim();
    if (/^(DROP|TRUNCATE)\b/i.test(clean)) {
      return "drop";
    }
    if (/^(UPDATE|DELETE)\b/i.test(clean) && !/\bWHERE\b/i.test(clean)) {
      return "noWhere";
    }
  }
  return null;
}

function formatCellSqlLiteral(cell: DbCell | undefined): string {
  if (!cell || cell.kind === 2) return "NULL";
  if (cell.kind === 1 && /^-?\d+(\.\d+)?$/.test(cell.value.trim())) {
    return cell.value.trim();
  }
  return quoteLiteral(cell.value);
}

export function buildCopyAsSqlInsert(params: {
  tableName: string;
  engine: string;
  columns: string[];
  rows: DbCell[][];
  box: NormalizedSelectionBox;
  database?: string;
  schema?: string;
}): string {
  const { tableName, engine, columns, rows, box, database = "", schema = "" } =
    params;
  const targetRel = qualifiedRelation(
    database,
    schema,
    tableName || "result_table",
    engine
  );
  const colSlice: number[] = [];
  for (let c = box.minC; c <= box.maxC; c++) {
    if (c < columns.length) colSlice.push(c);
  }
  if (colSlice.length === 0) return "";
  const colListSql = colSlice
    .map((c) => quoteIdent(columns[c], engine))
    .join(", ");

  const lines: string[] = [];
  for (let r = box.minR; r <= box.maxR; r++) {
    const row = rows[r];
    if (!row) continue;
    const vals = colSlice.map((c) => formatCellSqlLiteral(row[c])).join(", ");
    lines.push(`INSERT INTO ${targetRel} (${colListSql}) VALUES (${vals});`);
  }
  return lines.join("\n");
}

export function buildCopyAsSqlUpdate(params: {
  tableName: string;
  engine: string;
  columns: string[];
  rows: DbCell[][];
  box: NormalizedSelectionBox;
  pkColIndices?: number[];
  database?: string;
  schema?: string;
}): string {
  const {
    tableName,
    engine,
    columns,
    rows,
    box,
    pkColIndices = [],
    database = "",
    schema = "",
  } = params;
  const targetRel = qualifiedRelation(
    database,
    schema,
    tableName || "result_table",
    engine
  );
  const colSlice: number[] = [];
  for (let c = box.minC; c <= box.maxC; c++) {
    if (c < columns.length) colSlice.push(c);
  }
  if (colSlice.length === 0) return "";

  const whereCols =
    pkColIndices.length > 0
      ? pkColIndices
      : columns.findIndex((c) => c.toLowerCase() === "id") >= 0
      ? [columns.findIndex((c) => c.toLowerCase() === "id")]
      : [0];

  const lines: string[] = [];
  for (let r = box.minR; r <= box.maxR; r++) {
    const row = rows[r];
    if (!row) continue;
    const assignments = colSlice
      .map(
        (c) =>
          `${quoteIdent(columns[c], engine)} = ${formatCellSqlLiteral(row[c])}`
      )
      .join(", ");
    const whereClause = whereCols
      .filter((wc) => wc >= 0 && wc < columns.length)
      .map((wc) => {
        const cell = row[wc];
        const qCol = quoteIdent(columns[wc], engine);
        return !cell || cell.kind === 2
          ? `${qCol} IS NULL`
          : `${qCol} = ${formatCellSqlLiteral(cell)}`;
      })
      .join(" AND ");
    lines.push(
      `UPDATE ${targetRel} SET ${assignments} WHERE ${whereClause || "1=0"};`
    );
  }
  return lines.join("\n");
}
