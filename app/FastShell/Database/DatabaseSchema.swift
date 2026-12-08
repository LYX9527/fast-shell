import Foundation

/// Drafts SQL for the query editor. It never executes or interprets a database response as a command.
struct DatabaseSchema: Equatable {
    enum Dialect: Equatable {
        case mysql, postgres
        var quote: Character { self == .mysql ? "`" : "\"" }
    }

    enum Action: Equatable {
        case add, edit(String, comment: String), drop(String)

        var title: String {
            switch self {
            case .add: WorkbenchLocalization.string("新增字段")
            case .edit: WorkbenchLocalization.string("编辑字段")
            case .drop: WorkbenchLocalization.string("删除字段")
            }
        }

        var isDrop: Bool { if case .drop = self { true } else { false } }
    }

    struct Column: Equatable {
        var name = ""
        var type = ""
        var nullable = true
        var defaultSQL = ""
        var comment = ""
        // Only MySQL/MariaDB need to restate the definition when modifying a column.
        fileprivate var collation: [String] = []
        fileprivate var extra: [String] = []
        fileprivate var commentSQL: String?
    }

    let dialect: Dialect
    let namespace: String
    let table: String
    let database: String
    let source: String
    let action: Action
    let original: Column?
    var initialColumn: Column { original ?? Column() }
    private let names: [String]

    init?(dialect: Dialect, namespace: String, table: String, database: String, ddl: String, action: Action) {
        guard !namespace.isEmpty, !table.isEmpty,
              let entries = Self.entries(ddl, dialect: dialect), !entries.isEmpty else { return nil }
        self.dialect = dialect
        self.namespace = namespace
        self.table = table
        self.database = database
        self.source = ddl
        self.action = action
        names = entries.map(\.name)
        switch action {
        case .add:
            original = nil
        case let .drop(name):
            guard entries.count > 1, entries.contains(where: { Self.same($0.name, name) }) else { return nil }
            original = nil
        case let .edit(name, comment):
            guard let entry = entries.first(where: { Self.same($0.name, name) }),
                  let column = Self.column(name, tokens: entry.tokens, comment: comment, dialect: dialect) else { return nil }
            original = column
        }
    }

    var relation: String { quote(namespace) + "." + quote(table) }

    func statements(for column: Column) -> [String]? {
        let alter = "ALTER TABLE \(relation) "
        if case let .drop(name) = action { return [alter + "DROP COLUMN \(quote(name));"] }
        guard column != original,
              original.map({ Self.same($0.name, column.name) }) == true || validName(column.name),
              !names.contains(where: { name in
                  if let original, Self.same(name, original.name) { return false }
                  return dialect == .mysql ? name.caseInsensitiveCompare(column.name) == .orderedSame : Self.same(name, column.name)
              }),
              original.map({ Self.same($0.type, column.type) }) == true || Self.validType(column.type),
              original.map({ Self.same($0.defaultSQL, column.defaultSQL) }) == true || validDefault(column.defaultSQL),
              original.map({ Self.same($0.comment, column.comment) }) == true || validComment(column.comment) else { return nil }
        let name = quote(column.name)
        if dialect == .mysql {
            let quotedComment: String? = original.map { Self.same($0.comment, column.comment) } == true
                ? original?.commentSQL : (column.comment.isEmpty ? nil : literal(column.comment))
            var definition = [name, column.type] + (original?.collation ?? [])
            definition.append(column.nullable ? "NULL" : "NOT NULL")
            if !column.defaultSQL.isEmpty { definition.append("DEFAULT \(column.defaultSQL)") }
            definition += original?.extra ?? []
            if let quotedComment { definition.append("COMMENT \(quotedComment)") }
            let change: String
            if let original {
                change = Self.same(original.name, column.name) ? "MODIFY COLUMN " : "CHANGE COLUMN \(quote(original.name)) "
            } else { change = "ADD COLUMN " }
            return [alter + change + definition.joined(separator: " ") + ";"]
        }

        var statements: [String] = []
        if let original {
            let oldName = quote(original.name)
            var changes: [String] = []
            if !Self.same(original.type, column.type) { changes.append("ALTER COLUMN \(oldName) TYPE \(column.type)") }
            if original.nullable != column.nullable {
                changes.append("ALTER COLUMN \(oldName) \(column.nullable ? "DROP" : "SET") NOT NULL")
            }
            if !Self.same(original.defaultSQL, column.defaultSQL) {
                changes.append("ALTER COLUMN \(oldName) " + (column.defaultSQL.isEmpty ? "DROP DEFAULT" : "SET DEFAULT \(column.defaultSQL)"))
            }
            if !changes.isEmpty { statements.append(alter + changes.joined(separator: ",\n  ")) }
            if !Self.same(original.name, column.name) { statements.append(alter + "RENAME COLUMN \(oldName) TO \(name)") }
        } else {
            var definition = "ADD COLUMN \(name) \(column.type)"
            if !column.defaultSQL.isEmpty { definition += " DEFAULT \(column.defaultSQL)" }
            if !column.nullable { definition += " NOT NULL" }
            statements.append(alter + definition)
        }
        if !Self.same(original?.comment ?? "", column.comment) {
            statements.append("COMMENT ON COLUMN \(relation).\(name) IS \(column.comment.isEmpty ? "NULL" : literal(column.comment))")
        }
        return statements.isEmpty ? nil : statements.map { $0 + ";" }
    }

    func matches(_ ddl: String) -> Bool {
        if Self.same(source, ddl) { return true }
        guard dialect == .mysql else { return false }
        // An intervening insert can advance the table's counter without changing its definition.
        // Match only a top-level table option, never a literal in a column definition.
        func withoutCounter(_ text: String) -> [String]? {
            guard let tokens = Self.split(text, delimiter: \.isWhitespace, dialect: dialect) else { return nil }
            return tokens.enumerated().compactMap { index, token in
                index > 3 && token.range(of: #"^AUTO_INCREMENT=[0-9]+$"#, options: [.regularExpression, .caseInsensitive]) != nil
                    ? nil : token
            }
        }
        guard let old = withoutCounter(source), let fresh = withoutCounter(ddl), old.count == fresh.count else { return false }
        return zip(old, fresh).allSatisfy(Self.same)
    }

    private func quote(_ name: String) -> String {
        let mark = String(dialect.quote)
        return mark + name.replacingOccurrences(of: mark, with: mark + mark) + mark
    }

    private func literal(_ text: String) -> String {
        let value = (dialect == .postgres ? text.replacingOccurrences(of: "\\", with: "\\\\") : text)
            .replacingOccurrences(of: "'", with: "''")
        return (dialect == .postgres ? "E'" : "'") + value + "'"
    }

    private func validName(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && name.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
            && (dialect == .postgres ? name.utf8.count <= 63 : name.unicodeScalars.count <= 64)
    }

    private func validComment(_ value: String) -> Bool {
        value.utf8.count <= 4096 && !value.contains("\0") && (dialect == .postgres || !value.contains("\\"))
    }

    private static func validType(_ value: String) -> Bool {
        // Accept ordinary types, dimensions, and qualified names; leave enum/generated clauses to SQL.
        guard value.utf8.count <= 180, !value.contains(where: { $0.isNewline }),
              value.range(of: #"^[A-Za-z_][A-Za-z_0-9 .]*(\([0-9 ]+(,[0-9 ]+)?\))?([ A-Za-z_0-9]*)(\[\])*$"#,
                          options: .regularExpression) != nil else { return false }
        let words = value.uppercased().split(whereSeparator: \.isWhitespace).map(String.init)
        return !words.enumerated().contains { index, word in
            if word == "CHARACTER" { return words.dropFirst(index + 1).first == "SET" }
            if ["WITH", "WITHOUT"].contains(word) { return !words.dropFirst(index + 1).elementsEqual(["TIME", "ZONE"]) }
            return modifiers.contains(word)
        }
    }

    private func validDefault(_ value: String) -> Bool {
        if value.isEmpty { return true }
        // A single literal, function, or parenthesized expression. SQL comments and delimiters
        // outside a quoted value do not belong in a field definition.
        guard value.utf8.count <= 4096, !value.contains("\0"), dialect == .postgres || !value.contains("\\") else { return false }
        return Self.split(value, delimiter: \.isWhitespace, dialect: dialect, input: true)?.count == 1
    }

    private static let modifiers: Set<String> = ["NOT", "NULL", "DEFAULT", "COMMENT", "AUTO_INCREMENT", "COLLATE",
        "CHARACTER", "ON", "GENERATED", "AS", "VIRTUAL", "STORED", "PRIMARY", "UNIQUE", "CHECK", "REFERENCES", "CONSTRAINT",
        "COLUMN_FORMAT", "STORAGE", "VISIBLE", "INVISIBLE", "COMPRESSED", "ENCRYPTION", "SRID", "MASKED", "WITH", "WITHOUT"]

    private static func same(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.elementsEqual(rhs.utf8) }

    private static func entries(_ ddl: String, dialect: Dialect) -> [(name: String, tokens: [String])]? {
        let trimmed = ddl.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = trimmed.hasSuffix(";") ? String(trimmed.dropLast()) : trimmed
        guard let tokens = split(text, delimiter: \.isWhitespace, dialect: dialect), tokens.count >= 4,
              tokens[0].uppercased() == "CREATE" else { return nil }
        let tableIndex = dialect == .postgres && tokens[1].uppercased() == "UNLOGGED" ? 2 : 1
        guard tokens.count > tableIndex + 2, tokens[tableIndex].uppercased() == "TABLE" else { return nil }
        let group = tokens[tableIndex + 2]
        guard group.first == "(", group.last == ")",
              let clauses = split(String(group.dropFirst().dropLast()), delimiter: { $0 == "," }, dialect: dialect) else { return nil }
        var result: [(String, [String])] = []
        let mark = String(dialect.quote)
        for clause in clauses {
            guard let words = split(clause, delimiter: \.isWhitespace, dialect: dialect), let first = words.first else { return nil }
            if first.hasPrefix(mark), first.hasSuffix(mark), first.count >= 3 {
                let name = first.dropFirst().dropLast().replacingOccurrences(of: mark + mark, with: mark)
                result.append((name, Array(words.dropFirst())))
            } else if !["PRIMARY", "UNIQUE", "KEY", "INDEX", "FOREIGN", "CONSTRAINT", "CHECK", "SPATIAL", "FULLTEXT", "EXCLUDE"]
                .contains(first.uppercased()) { return nil }
        }
        return result
    }

    private static func column(_ name: String, tokens: [String], comment: String, dialect: Dialect) -> Column? {
        let keys = tokens.map { $0.uppercased() }
        var typeEnd = 0
        while typeEnd < keys.count {
            // Part of a PostgreSQL type, not a column attribute.
            if dialect == .postgres, ["WITH", "WITHOUT"].contains(keys[typeEnd]),
               keys.dropFirst(typeEnd + 1).prefix(2).elementsEqual(["TIME", "ZONE"]) {
                typeEnd += 3
            } else if keys[typeEnd] == "CHARACTER", keys.dropFirst(typeEnd + 1).first != "SET" {
                typeEnd += 1
            } else if modifiers.contains(keys[typeEnd]) { break }
            else { typeEnd += 1 }
        }
        guard typeEnd > 0 else { return nil }
        var model = Column(name: name, type: tokens.prefix(typeEnd).joined(separator: " "), comment: comment)
        var i = typeEnd
        while i < keys.count {
            switch keys[i] {
            case "NULL": i += 1
            case "NOT" where i + 1 < keys.count && keys[i + 1] == "NULL":
                model.nullable = false; i += 2
            case "DEFAULT" where i + 1 < keys.count:
                var end = i + 2
                if dialect == .postgres {
                    while end < keys.count && !modifiers.contains(keys[end]) { end += 1 }
                }
                model.defaultSQL = tokens[(i + 1)..<end].joined(separator: " "); i = end
            case "COMMENT" where dialect == .mysql && i + 1 < keys.count && tokens[i + 1].hasPrefix("'"):
                model.commentSQL = tokens[i + 1]; i += 2
            case "COLLATE" where dialect == .mysql && i + 1 < keys.count:
                model.collation.append("COLLATE \(tokens[i + 1])"); i += 2
            case "CHARACTER" where dialect == .mysql && i + 2 < keys.count && keys[i + 1] == "SET":
                model.collation.append("CHARACTER SET \(tokens[i + 2])"); i += 3
            case "AUTO_INCREMENT", "INVISIBLE", "VISIBLE":
                guard dialect == .mysql else { return nil }
                model.extra.append(tokens[i]); i += 1
            case "ON" where dialect == .mysql && i + 2 < keys.count && keys[i + 1] == "UPDATE":
                model.extra.append("ON UPDATE \(tokens[i + 2])"); i += 3
            default: return nil // Do not rewrite generated, identity, or unrecognized column attributes.
            }
        }
        return model
    }

    /// Splits only outside quotes and parentheses, keeping the exact text of quoted SQL from the server.
    private static func split(_ text: String, delimiter: (Character) -> Bool, dialect: Dialect, input: Bool = false) -> [String]? {
        var result: [String] = []
        var groups: [Character] = []
        var quoted: Character?
        var escapedLiteral = false
        var start = text.startIndex
        var i = start
        while i < text.endIndex {
            let char = text[i]
            let next = text.index(after: i)
            let following = next == text.endIndex ? nil : text[next]
            if let mark = quoted {
                if char == "\\", escapedLiteral {
                    guard following != nil else { return nil }
                    i = text.index(after: next); continue
                }
                if char == mark {
                    if following == mark { i = text.index(after: next); continue }
                    quoted = nil
                }
            } else if char == "'" || char == dialect.quote || dialect == .mysql && char == "\"" {
                quoted = char
                escapedLiteral = dialect == .mysql && char != "`" || dialect == .postgres && char == "'"
                    && i > start && ["e", "E"].contains(text[text.index(before: i)])
            } else if char == "(" { groups.append(")") }
            else if char == "[" && dialect == .postgres { groups.append("]") }
            else if char == ")" || char == "]" && dialect == .postgres {
                guard groups.popLast() == char else { return nil }
            } else if input && (char == ";" || char == "#" || char == "$" || (char == "," && groups.isEmpty)
                               || (char == "-" && following == "-") || (char == "/" && following == "*")) {
                return nil
            } else if groups.isEmpty && delimiter(char) {
                if start < i { result.append(String(text[start..<i])) }
                start = next
            }
            i = next
        }
        guard quoted == nil, groups.isEmpty else { return nil }
        if start < i { result.append(String(text[start..<i])) }
        return result
    }
}
