import Foundation
import WorkbenchConnectors
import WorkbenchCore

enum DatabaseReadOnlyGuard {
    private static let allowedLeadingKeywords: Set<String> = [
        "SELECT", "WITH", "SHOW", "EXPLAIN", "DESCRIBE", "DESC", "VALUES"
    ]

    private static let forbiddenKeywords: Set<String> = [
        "INSERT", "UPDATE", "DELETE", "MERGE", "UPSERT",
        "CREATE", "ALTER", "DROP", "TRUNCATE", "RENAME",
        "GRANT", "REVOKE", "CALL", "EXEC", "EXECUTE", "COPY", "LOAD",
        "VACUUM", "REINDEX", "OPTIMIZE", "ANALYZE", "ATTACH", "DETACH",
        "BEGIN", "COMMIT", "ROLLBACK", "SAVEPOINT", "SET", "USE",
        "LOCK", "UNLOCK", "KILL", "SHUTDOWN", "HANDLER", "INTO"
    ]

    private enum LexToken: Equatable {
        case word(String)
        case lparen
        case rparen
        case equals
        case other
    }

    /// Returns `true` only when every statement in `sql` is strictly read-only,
    /// blocking writable CTEs (`WITH d AS (DELETE/UPDATE/INSERT/MERGE/REPLACE ...)`),
    /// `EXPLAIN ANALYZE DELETE ...`, `SELECT ... INTO ...`, and MySQL `/*! ... */` comment bypasses.
    static func isReadOnlySQL(_ sql: String) -> Bool {
        let statements = JDBCSQLStatementSplitter.split(sql)
        guard !statements.isEmpty else { return true }
        for statement in statements {
            let tokens = tokenizeSQL(statement)
            let words = tokens.compactMap { tok -> String? in
                if case let .word(w) = tok { return w }
                return nil
            }
            guard let first = words.first else { continue }
            if first == "PRAGMA" {
                if tokens.contains(.equals) { return false }
                let mutatingPragmas: Set<String> = [
                    "WAL_CHECKPOINT", "SHRINK_MEMORY", "OPTIMIZE", "AUTO_VACUUM",
                    "INCREMENTAL_VACUUM", "JOURNAL_MODE", "SYNCHRONOUS", "WRITABLE_SCHEMA"
                ]
                if let second = words.dropFirst().first, mutatingPragmas.contains(second) {
                    return false
                }
                continue
            }
            guard allowedLeadingKeywords.contains(first) else {
                return false
            }
            for idx in tokens.indices {
                guard case let .word(w) = tokens[idx] else { continue }
                if forbiddenKeywords.contains(w) {
                    return false
                }
                // `REPLACE INTO t ...` or `(REPLACE ...)` writable CTE is mutating DML,
                // whereas `REPLACE(col, 'a', 'b')` immediately followed by `(` is a read-only scalar function.
                if w == "REPLACE" {
                    let nextIsLParen = (idx + 1 < tokens.count) && (tokens[idx + 1] == .lparen)
                    if !nextIsLParen {
                        return false
                    }
                }
                // `COMMENT ON TABLE/COLUMN ...` is mutating DDL, whereas `SELECT comment FROM ...` is a column name.
                if w == "COMMENT" {
                    if idx + 1 < tokens.count, tokens[idx + 1] == .word("ON") {
                        return false
                    }
                }
            }
        }
        return true
    }

    private static func tokenizeSQL(_ sql: String) -> [LexToken] {
        var tokens: [LexToken] = []
        let chars = Array(sql)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch.isWhitespace {
                i += 1
                continue
            }
            // Line comments: `-- ...` or `# ...`
            if ch == "-" && i + 1 < chars.count && chars[i + 1] == "-" {
                i += 2
                while i < chars.count && chars[i] != "\n" && chars[i] != "\r" { i += 1 }
                continue
            }
            if ch == "#" {
                i += 1
                while i < chars.count && chars[i] != "\n" && chars[i] != "\r" { i += 1 }
                continue
            }
            // Block comments `/* ... */` (supports nested block comments; unwraps MySQL `/*! ... */` executable comments!)
            if ch == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                if i + 2 < chars.count && chars[i + 2] == "!" {
                    // MySQL conditional execution comment `/*!50000 DELETE ... */`: unwrap digits and inspect inner tokens!
                    i += 3
                    while i < chars.count && chars[i].isASCII && chars[i].isNumber { i += 1 }
                    continue
                }
                i += 2
                var depth = 1
                while i < chars.count && depth > 0 {
                    if chars[i] == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                        depth += 1
                        i += 2
                    } else if chars[i] == "*" && i + 1 < chars.count && chars[i + 1] == "/" {
                        depth -= 1
                        i += 2
                    } else {
                        i += 1
                    }
                }
                continue
            }
            if ch == "*" && i + 1 < chars.count && chars[i + 1] == "/" {
                // Closing marker of an unwrapped MySQL `/*! ... */` block
                i += 2
                continue
            }
            // Single-quoted string literal `'...'`
            if ch == "'" {
                i += 1
                while i < chars.count {
                    if chars[i] == "'" {
                        if i + 1 < chars.count && chars[i + 1] == "'" { i += 2; continue }
                        i += 1
                        break
                    }
                    if chars[i] == "\\" { i += 2; continue }
                    i += 1
                }
                tokens.append(.other)
                continue
            }
            // Quoted identifiers: `"..."`, `` `...` ``, `[...]` -> opaque identifier, never a SQL keyword
            if ch == "\"" || ch == "`" {
                let quote = ch
                i += 1
                while i < chars.count {
                    if chars[i] == quote {
                        if i + 1 < chars.count && chars[i + 1] == quote { i += 2; continue }
                        i += 1
                        break
                    }
                    i += 1
                }
                tokens.append(.word("__QUOTED_IDENT__"))
                continue
            }
            if ch == "[" {
                i += 1
                while i < chars.count && chars[i] != "]" { i += 1 }
                if i < chars.count { i += 1 }
                tokens.append(.word("__QUOTED_IDENT__"))
                continue
            }
            // PostgreSQL dollar-quoted string literal `$$...$$` or `$tag$...$tag$`
            if ch == "$", let closeIdx = consumeDollarQuotedLiteral(chars, from: i) {
                i = closeIdx
                tokens.append(.other)
                continue
            }
            if ch == "(" {
                tokens.append(.lparen)
                i += 1
                continue
            }
            if ch == ")" {
                tokens.append(.rparen)
                i += 1
                continue
            }
            if ch == "=" {
                tokens.append(.equals)
                i += 1
                continue
            }
            if ch.isASCII && (ch.isLetter || ch == "_") {
                let start = i
                i += 1
                while i < chars.count && chars[i].isASCII && (chars[i].isLetter || chars[i].isNumber || chars[i] == "_" || chars[i] == "$") {
                    i += 1
                }
                let word = String(chars[start..<i]).uppercased()
                tokens.append(.word(word))
                continue
            }
            tokens.append(.other)
            i += 1
        }
        return tokens
    }

    private static func consumeDollarQuotedLiteral(_ chars: [Character], from start: Int) -> Int? {
        guard chars[start] == "$" else { return nil }
        var tagEnd = start + 1
        if tagEnd < chars.count && (chars[tagEnd].isLetter || chars[tagEnd] == "_") {
            tagEnd += 1
            while tagEnd < chars.count && (chars[tagEnd].isLetter || chars[tagEnd].isNumber || chars[tagEnd] == "_") {
                tagEnd += 1
            }
        }
        guard tagEnd < chars.count, chars[tagEnd] == "$" else { return nil }
        let tag = Array(chars[start...tagEnd])
        let tagLen = tag.count
        var scan = tagEnd + 1
        while scan + tagLen <= chars.count {
            var matched = true
            for k in 0..<tagLen where chars[scan + k] != tag[k] {
                matched = false
                break
            }
            if matched {
                return scan + tagLen
            }
            scan += 1
        }
        return chars.count
    }
}

enum DatabaseSQLRowExporter {
    static func insertStatements(
        tableName: String,
        schemaName: String = "",
        columns: [String],
        rows: [[TabularCell]],
        columnMeta: [DatabaseColumnMeta] = [],
        engine: JDBCEngine?
    ) -> String {
        guard !columns.isEmpty, !rows.isEmpty else { return "" }
        let effEngine = engine ?? .postgres
        let target = qualifiedTarget(tableName: tableName, schemaName: schemaName, engine: effEngine)
        let quotedCols = columns.map { DatabaseAdminSQL.quoteIdent($0, engine: effEngine) }.joined(separator: ", ")
        return rows.map { row in
            let values = columns.indices.map { col -> String in
                let cell = row.indices.contains(col) ? row[col] : TabularCell(kind: .null, value: "")
                let type = columnMeta.indices.contains(col) ? columnMeta[col].dataType : ""
                return sqlLiteral(for: cell, dataType: type, engine: effEngine)
            }.joined(separator: ", ")
            return "INSERT INTO \(target) (\(quotedCols)) VALUES (\(values));"
        }.joined(separator: "\n")
    }

    static func updateStatements(
        tableName: String,
        schemaName: String = "",
        columns: [String],
        rows: [[TabularCell]],
        columnMeta: [DatabaseColumnMeta] = [],
        primaryKeyColumns: [String] = [],
        engine: JDBCEngine?
    ) -> String {
        guard !columns.isEmpty, !rows.isEmpty else { return "" }
        let effEngine = engine ?? .postgres
        let target = qualifiedTarget(tableName: tableName, schemaName: schemaName, engine: effEngine)
        let pkLower = Set(primaryKeyColumns.map { $0.lowercased() })
        var keyIndices = columns.indices.filter { pkLower.contains(columns[$0].lowercased()) }
        if keyIndices.isEmpty {
            if let idIdx = columns.firstIndex(where: { $0.caseInsensitiveCompare("id") == .orderedSame }) {
                keyIndices = [idIdx]
            } else {
                keyIndices = [0]
            }
        }
        let keySet = Set(keyIndices)
        let setIndices = columns.indices.filter { !keySet.contains($0) }
        let effectiveSetIndices = setIndices.isEmpty ? Array(columns.indices) : setIndices

        return rows.map { row in
            let assignments = effectiveSetIndices.map { col -> String in
                let ident = DatabaseAdminSQL.quoteIdent(columns[col], engine: effEngine)
                let cell = row.indices.contains(col) ? row[col] : TabularCell(kind: .null, value: "")
                let type = columnMeta.indices.contains(col) ? columnMeta[col].dataType : ""
                return "\(ident) = \(sqlLiteral(for: cell, dataType: type, engine: effEngine))"
            }.joined(separator: ", ")

            let predicates = keyIndices.map { col -> String in
                let ident = DatabaseAdminSQL.quoteIdent(columns[col], engine: effEngine)
                let cell = row.indices.contains(col) ? row[col] : TabularCell(kind: .null, value: "")
                if cell.kind == .null {
                    return "\(ident) IS NULL"
                }
                let type = columnMeta.indices.contains(col) ? columnMeta[col].dataType : ""
                return "\(ident) = \(sqlLiteral(for: cell, dataType: type, engine: effEngine))"
            }.joined(separator: " AND ")

            return "UPDATE \(target) SET \(assignments) WHERE \(predicates);"
        }.joined(separator: "\n")
    }

    private static func qualifiedTarget(tableName: String, schemaName: String, engine: JDBCEngine) -> String {
        let cleanTable = tableName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "result_table" : tableName
        let cleanSchema = schemaName.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanSchema.isEmpty || engine == .sqlite || engine == .mysql || engine == .mariadb {
            return DatabaseAdminSQL.quoteIdent(cleanTable, engine: engine)
        }
        return "\(DatabaseAdminSQL.quoteIdent(cleanSchema, engine: engine)).\(DatabaseAdminSQL.quoteIdent(cleanTable, engine: engine))"
    }

    static func sqlLiteral(for cell: TabularCell, dataType: String = "", engine: JDBCEngine) -> String {
        switch cell.kind {
        case .null:
            return "NULL"
        case .blob:
            switch engine {
            case .postgres, .kingbase:
                return "'\\x\(cell.value)'"
            case .sqlServer:
                return "0x\(cell.value)"
            case .oracle, .dm:
                return "HEXTORAW('\(cell.value)')"
            default:
                return "X'\(cell.value)'"
            }
        case .number:
            if isSafeNumericToken(cell.value) {
                return cell.value
            }
            return "'" + cell.value.replacingOccurrences(of: "'", with: "''") + "'"
        case .text, .oversized:
            let lowerType = dataType.lowercased()
            if (lowerType == "bool" || lowerType == "boolean"),
               ["true", "false"].contains(cell.value.lowercased()) {
                if engine == .sqlite || engine == .sqlServer {
                    return cell.value.lowercased() == "true" ? "1" : "0"
                }
                return cell.value.uppercased()
            }
            return "'" + cell.value.replacingOccurrences(of: "'", with: "''") + "'"
        }
    }

    private static func isSafeNumericToken(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return value.range(of: #"^[+-]?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil
    }
}
