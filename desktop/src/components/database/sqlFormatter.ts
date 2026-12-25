/**
 * Lightweight, zero-dependency SQL Formatter for FastShell SQL Query Editor.
 * Preserves quoted strings, dollar-quoted blocks, and comments while cleanly
 * indenting clauses (SELECT, FROM, JOIN, WHERE, GROUP BY, HAVING, ORDER BY, LIMIT, VALUES, SET).
 */
const MAJOR_CLAUSE_REGEX =
  /\b(SELECT\s+DISTINCT|SELECT|FROM|LEFT\s+OUTER\s+JOIN|RIGHT\s+OUTER\s+JOIN|FULL\s+OUTER\s+JOIN|INNER\s+JOIN|LEFT\s+JOIN|RIGHT\s+JOIN|CROSS\s+JOIN|JOIN|WHERE|GROUP\s+BY|HAVING|ORDER\s+BY|LIMIT|OFFSET|UNION\s+ALL|UNION|INSERT\s+INTO|VALUES|UPDATE|SET|DELETE\s+FROM)\b/gi;

const SUB_COND_REGEX = /\b(AND|OR)\b/gi;

export function formatSqlQuery(rawSql: string): string {
  if (!rawSql.trim()) return rawSql;

  // Mask literals and comments so keywords inside strings are untouched
  const placeholders: string[] = [];
  const masked = rawSql.replace(
    /(--[^\n]*|#[^\n]*|\/\*[\s\S]*?\*\/|'(?:\\.|''|[^'])*'|"(?:""|[^"])*"|`(?:``|[^`])*`|\$[A-Za-z0-9_]*\$[\s\S]*?\$[A-Za-z0-9_]*\$)/g,
    (match) => {
      const idx = placeholders.length;
      placeholders.push(match);
      return `__FS_SQL_TOK_${idx}__`;
    }
  );

  const statements = masked
    .split(";")
    .map((s) => s.trim())
    .filter(Boolean);

  const formattedStmts = statements.map((stmt) => {
    let s = stmt.replace(/\s+/g, " ").trim();
    s = s.replace(MAJOR_CLAUSE_REGEX, (kw) => `\n${kw.toUpperCase().replace(/\s+/g, " ")}`);
    s = s.replace(SUB_COND_REGEX, (kw) => `\n  ${kw.toUpperCase()}`);
    // Break top-level SELECT projection commas onto indented lines when > 3 columns
    const lines = s
      .split("\n")
      .map((l) => l.trimEnd())
      .filter(Boolean);
    const expanded = lines.map((line) => {
      if (line.startsWith("SELECT ")) {
        const rest = line.slice(7);
        const parts = splitTopLevelCommas(rest);
        if (parts.length >= 3) {
          return `SELECT\n  ${parts.join(",\n  ")}`;
        }
      }
      return line;
    });
    return expanded.join("\n").trim();
  });

  const joined = `${formattedStmts.join(";\n\n")}${
    rawSql.trim().endsWith(";") ? ";" : ""
  }`;

  return joined.replace(/__FS_SQL_TOK_(\d+)__/g, (_m, idxStr) => {
    return placeholders[Number(idxStr)] ?? _m;
  });
}

function splitTopLevelCommas(expr: string): string[] {
  const out: string[] = [];
  let depth = 0;
  let start = 0;
  for (let i = 0; i < expr.length; i++) {
    const ch = expr[i];
    if (ch === "(") depth += 1;
    else if (ch === ")") depth = Math.max(0, depth - 1);
    else if (ch === "," && depth === 0) {
      out.push(expr.slice(start, i).trim());
      start = i + 1;
    }
  }
  const tail = expr.slice(start).trim();
  if (tail) out.push(tail);
  return out;
}
