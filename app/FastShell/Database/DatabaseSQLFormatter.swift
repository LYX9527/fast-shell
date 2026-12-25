import Foundation
import WorkbenchConnectors

/// Pure-Swift quote, comment, and dollar-quote preserving 1-Click SQL Formatter.
enum DatabaseSQLFormatter {
    private static let majorClauses: [String] = [
        "LEFT OUTER JOIN", "RIGHT OUTER JOIN", "FULL OUTER JOIN",
        "INNER JOIN", "LEFT JOIN", "RIGHT JOIN", "CROSS JOIN", "JOIN",
        "INSERT INTO", "DELETE FROM", "GROUP BY", "ORDER BY", "UNION ALL",
        "SELECT", "FROM", "WHERE", "HAVING", "LIMIT", "OFFSET",
        "UPDATE", "SET", "VALUES", "UNION", "EXCEPT", "INTERSECT", "RETURNING", "ON DUPLICATE KEY UPDATE"
    ]

    private static let uppercaseKeywords: Set<String> = [
        "SELECT", "DISTINCT", "FROM", "WHERE", "AND", "OR", "NOT", "IN", "EXISTS",
        "IS", "NULL", "LIKE", "ILIKE", "BETWEEN", "CASE", "WHEN", "THEN", "ELSE", "END",
        "AS", "ON", "USING", "JOIN", "INNER", "LEFT", "RIGHT", "FULL", "OUTER", "CROSS",
        "GROUP", "BY", "HAVING", "ORDER", "ASC", "DESC", "NULLS", "FIRST", "LAST",
        "LIMIT", "OFFSET", "FETCH", "NEXT", "ROWS", "ONLY", "INSERT", "INTO", "VALUES",
        "UPDATE", "SET", "DELETE", "CREATE", "ALTER", "DROP", "TABLE", "VIEW", "INDEX",
        "PRIMARY", "KEY", "FOREIGN", "REFERENCES", "DEFAULT", "UNIQUE", "CHECK",
        "WITH", "RECURSIVE", "UNION", "ALL", "COUNT", "SUM", "AVG", "MIN", "MAX", "COALESCE"
    ]

    private enum Token {
        case word(String)
        case literal(String)
        case comment(String)
        case symbol(String)
    }

    static func format(_ rawSQL: String) -> String {
        let trimmed = rawSQL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rawSQL }
        let statements = JDBCSQLStatementSplitter.split(trimmed)
        if statements.count > 1 {
            return statements.map { formatSingleStatement($0) + ";" }.joined(separator: "\n\n")
        }
        let hasTrailingSemi = trimmed.hasSuffix(";")
        let formatted = formatSingleStatement(hasTrailingSemi ? String(trimmed.dropLast()) : trimmed)
        return hasTrailingSemi ? formatted + ";" : formatted
    }

    private static func formatSingleStatement(_ stmt: String) -> String {
        let tokens = tokenize(stmt)
        guard !tokens.isEmpty else { return stmt }

        var lines: [String] = []
        var currentLine = ""
        var parenDepth = 0
        var inSelectList = false

        func flushLine() {
            let clean = currentLine.trimmingCharacters(in: .whitespaces)
            if !clean.isEmpty { lines.append(currentLine.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)) }
            currentLine = ""
        }

        func appendPiece(_ piece: String, spaceBefore: Bool = true) {
            if currentLine.trimmingCharacters(in: .whitespaces).isEmpty {
                currentLine += piece
            } else {
                if spaceBefore && !currentLine.hasSuffix("(") && !currentLine.hasSuffix(".") {
                    currentLine += " "
                }
                currentLine += piece
            }
        }

        var idx = 0
        while idx < tokens.count {
            if parenDepth == 0, let (clause, consumed) = matchMajorClause(tokens, at: idx) {
                flushLine()
                currentLine = clause
                inSelectList = (clause == "SELECT")
                idx += consumed
                continue
            }

            switch tokens[idx] {
            case let .word(w):
                let upper = w.uppercased()
                if parenDepth == 0 && (upper == "AND" || upper == "OR") && !inSelectList {
                    flushLine()
                    currentLine = "  \(upper)"
                } else if uppercaseKeywords.contains(upper) {
                    appendPiece(upper)
                } else {
                    appendPiece(w)
                }
            case let .literal(lit):
                appendPiece(lit)
            case let .comment(cmt):
                appendPiece(cmt)
                if cmt.hasPrefix("--") || cmt.hasPrefix("#") {
                    flushLine()
                }
            case let .symbol(sym):
                if sym == "(" {
                    parenDepth += 1
                    appendPiece("(", spaceBefore: currentLine.uppercased().hasSuffix("WHERE") || currentLine.uppercased().hasSuffix("IN") || currentLine.uppercased().hasSuffix("VALUES") || currentLine.uppercased().hasSuffix("ON") || currentLine.uppercased().hasSuffix("AND") || currentLine.uppercased().hasSuffix("OR"))
                } else if sym == ")" {
                    parenDepth = max(0, parenDepth - 1)
                    appendPiece(")", spaceBefore: false)
                } else if sym == "," {
                    appendPiece(",", spaceBefore: false)
                    if parenDepth == 0 && inSelectList {
                        flushLine()
                        currentLine = "       "
                    }
                } else if sym == "." {
                    appendPiece(".", spaceBefore: false)
                } else {
                    appendPiece(sym)
                }
            }
            idx += 1
        }
        flushLine()
        return lines.joined(separator: "\n")
    }

    private static func matchMajorClause(_ tokens: [Token], at index: Int) -> (clause: String, count: Int)? {
        for clause in majorClauses {
            let parts = clause.split(separator: " ").map(String.init)
            guard index + parts.count <= tokens.count else { continue }
            var matched = true
            for (offset, expected) in parts.enumerated() {
                if case let .word(w) = tokens[index + offset], w.uppercased() == expected {
                    continue
                } else {
                    matched = false
                    break
                }
            }
            if matched { return (clause, parts.count) }
        }
        return nil
    }

    private static func tokenize(_ sql: String) -> [Token] {
        let chars = Array(sql)
        var out: [Token] = []
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace { i += 1; continue }
            if (c == "-" && i + 1 < chars.count && chars[i + 1] == "-") || c == "#" {
                let start = i
                while i < chars.count && chars[i] != "\n" { i += 1 }
                out.append(.comment(String(chars[start..<i])))
                continue
            }
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                let start = i
                i += 2
                while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i = min(chars.count, i + 2)
                out.append(.comment(String(chars[start..<i])))
                continue
            }
            if c == "'" || c == "\"" || c == "`" {
                let quote = c
                let start = i
                i += 1
                while i < chars.count {
                    if chars[i] == "\\" && quote == "'" && i + 1 < chars.count { i += 2; continue }
                    if chars[i] == quote {
                        if i + 1 < chars.count && chars[i + 1] == quote { i += 2; continue }
                        i += 1
                        break
                    }
                    i += 1
                }
                out.append(.literal(String(chars[start..<i])))
                continue
            }
            if c == "[" {
                let start = i
                i += 1
                while i < chars.count && chars[i] != "]" { i += 1 }
                if i < chars.count { i += 1 }
                out.append(.literal(String(chars[start..<i])))
                continue
            }
            if c.isLetter || c.isNumber || c == "_" || c == "$" || c == "@" || c == ":" {
                let start = i
                i += 1
                while i < chars.count && (chars[i].isLetter || chars[i].isNumber || "_$@:".contains(chars[i])) {
                    i += 1
                }
                out.append(.word(String(chars[start..<i])))
                continue
            }
            if i + 1 < chars.count {
                let two = String(chars[i...(i + 1)])
                if ["<=", ">=", "<>", "!=", "::", "||", "->", "->>"].contains(two) {
                    out.append(.symbol(two))
                    i += 2
                    continue
                }
            }
            out.append(.symbol(String(c)))
            i += 1
        }
        return out
    }
}
