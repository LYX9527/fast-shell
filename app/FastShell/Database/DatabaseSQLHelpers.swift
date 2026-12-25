import Foundation
import WorkbenchConnectors
import WorkbenchCore

enum DatabaseReadOnlyGuard {
    private static let allowedLeadingKeywords: Set<String> = [
        "SELECT", "WITH", "SHOW", "EXPLAIN", "DESCRIBE", "DESC", "VALUES"
    ]

    private static let forbiddenTokens: Set<String> = [
        "INSERT", "UPDATE", "DELETE", "MERGE", "UPSERT", "REPLACE",
        "CREATE", "ALTER", "DROP", "TRUNCATE", "RENAME", "COMMENT",
        "GRANT", "REVOKE", "CALL", "EXEC", "EXECUTE", "COPY", "LOAD",
        "VACUUM", "REINDEX", "OPTIMIZE", "ANALYZE", "ATTACH", "DETACH",
        "BEGIN", "COMMIT", "ROLLBACK", "SAVEPOINT", "SET", "USE"
    ]

    /// Returns `true` only when every statement in `sql` is strictly read-only.
    static func isReadOnlySQL(_ sql: String) -> Bool {
        let statements = JDBCSQLStatementSplitter.split(sql)
        guard !statements.isEmpty else { return true }
        for statement in statements {
            let cleaned = stripCommentsAndLiterals(statement)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let tokens = cleaned
                .uppercased()
                .split(whereSeparator: { !$0.isASCII || (!$0.isLetter && !$0.isNumber && $0 != "_") })
                .map(String.init)
            guard let first = tokens.first else { continue }
            if first == "PRAGMA" {
                if cleaned.contains("=") { return false }
                let mutatingPragmas = ["WAL_CHECKPOINT", "SHRINK_MEMORY", "OPTIMIZE", "INTEGRITY_CHECK"]
                if tokens.dropFirst().first.map({ mutatingPragmas.contains($0) }) == true {
                    continue
                }
                continue
            }
            guard allowedLeadingKeywords.contains(first) else {
                return false
            }
            if tokens.contains(where: { forbiddenTokens.contains($0) }) {
                return false
            }
            if tokens.contains("INTO") && (tokens.contains("OUTFILE") || tokens.contains("DUMPFILE")) {
                return false
            }
        }
        return true
    }

    private static func stripCommentsAndLiterals(_ sql: String) -> String {
        var result = ""
        result.reserveCapacity(sql.count)
        let chars = Array(sql)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "-" && i + 1 < chars.count && chars[i + 1] == "-" {
                i += 2
                while i < chars.count && chars[i] != "\n" { i += 1 }
                result.append(" ")
            } else if ch == "#" {
                i += 1
                while i < chars.count && chars[i] != "\n" { i += 1 }
                result.append(" ")
            } else if ch == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i += 2
                result.append(" ")
            } else if ch == "'" || ch == "\"" || ch == "`" {
                let quote = ch
                i += 1
                while i < chars.count {
                    if chars[i] == quote {
                        if i + 1 < chars.count && chars[i + 1] == quote {
                            i += 2
                            continue
                        }
                        i += 1
                        break
                    }
                    if chars[i] == "\\" && quote != "\"" {
                        i += 2
                        continue
                    }
                    i += 1
                }
                result.append(" '' ")
            } else if ch == "[" {
                i += 1
                while i < chars.count && chars[i] != "]" { i += 1 }
                i += 1
                result.append(" ident ")
            } else {
                result.append(ch)
                i += 1
            }
        }
        return result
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
