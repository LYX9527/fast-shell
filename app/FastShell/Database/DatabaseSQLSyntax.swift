import Foundation
import WorkbenchConnectors

enum DatabaseSQLDialect: String, Sendable {
    case sqlite = "SQLite"
    case postgres = "PostgreSQL"
    case mysql = "MySQL"
    case mariadb = "MariaDB"
    case sqlServer = "SQL Server"
    case oracle = "Oracle"
    case clickHouse = "ClickHouse"
    case dm = "DM"
    case kingbase = "KingbaseES"

    static func forAI(_ engine: JDBCEngine?) -> Self? {
        switch engine {
        case .sqlite: .sqlite
        case .postgres: .postgres
        case .mysql: .mysql
        case .mariadb: .mariadb
        case .sqlServer: .sqlServer
        case .oracle: .oracle
        case .clickHouse: .clickHouse
        case .dm: .dm
        case .kingbase: .kingbase
        case nil: nil
        }
    }

    var usesMySQLSyntax: Bool { self == .mysql || self == .mariadb || self == .clickHouse }

    func quote(_ identifier: String) -> String {
        if self == .sqlServer {
            return "[" + identifier.replacingOccurrences(of: "]", with: "]]") + "]"
        }
        let delimiter = usesMySQLSyntax ? "`" : "\""
        return delimiter + identifier.replacingOccurrences(of: delimiter, with: delimiter + delimiter) + delimiter
    }
}

struct DatabaseSQLRelation: Hashable {
    let object: JDBCObject
    let qualifier: String?

    var name: String { object.name }
    var detail: String {
        let comment = object.comment.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return comment.isEmpty ? (object.isView ? WorkbenchLocalization.string("视图") : WorkbenchLocalization.string("表")) : comment
    }
}

struct SQLChoice: Equatable {
    enum Kind { case relation, field, keyword }
    let title: String
    let kind: Kind
    let detail: String
    let replacement: String
}

struct SQLLexedText {
    struct Token {
        enum Kind {
            case keyword, word, quoted(Character), string, number, comment, symbol
        }

        let kind: Kind
        let range: NSRange
        let closed: Bool
    }

    struct Identifier: Equatable {
        let name: String
        let spelling: String
        let quoted: Bool

        func key(in dialect: DatabaseSQLDialect) -> String {
            if dialect == .sqlite || (dialect == .postgres && !quoted) {
                return String(decoding: name.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }, as: UTF8.self)
            }
            // MySQL table/alias case sensitivity depends on server settings. Only resolve exact spelling.
            return name
        }
    }

    struct Source: Equatable {
        let path: [Identifier]
        let alias: Identifier?
        let start: Int

        var selector: [Identifier] { alias.map { [$0] } ?? path }
    }

    struct FieldSource {
        let relation: DatabaseSQLRelation
        let selector: [Identifier]
        let usesAlias: Bool
    }

    struct Completion: Equatable {
        let range: NSRange
        let prefix: String
        let typed: Identifier?
        let qualifier: [Identifier]
        let expectsRelation: Bool
        let sources: [Source]
        let shadowed: Set<String>?
        let keywordChoices: [SQLChoice]

        func matches(_ candidate: String) -> Bool {
            prefix.isEmpty || candidate.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil
        }

        private func catalogKey(_ name: String, dialect: DatabaseSQLDialect) -> String {
            Identifier(name: name, spelling: name, quoted: true).key(in: dialect)
        }

        func relationChoices(from relations: [DatabaseSQLRelation], dialect: DatabaseSQLDialect) -> [SQLChoice] {
            guard expectsRelation, qualifier.count <= 1 else { return [] }
            return relations.compactMap { relation in
                guard matches(relation.name) else { return nil }
                if let requested = qualifier.last {
                    guard relation.qualifier.map({ catalogKey($0, dialect: dialect) }) == requested.key(in: dialect) else { return nil }
                }
                let nameKey = catalogKey(relation.name, dialect: dialect)
                guard typed?.key(in: dialect) != nameKey else { return nil }
                let needsQualification = qualifier.isEmpty && shadowed?.contains(nameKey) != false
                if needsQualification && relation.qualifier == nil { return nil }
                let components = qualifier.isEmpty && (dialect == .postgres || needsQualification)
                    ? [relation.qualifier, relation.name].compactMap { $0 } : [relation.name]
                return SQLChoice(title: components.joined(separator: "."), kind: .relation, detail: relation.detail,
                                 replacement: components.map(dialect.quote).joined(separator: "."))
            }
        }

        func fieldSources(from relations: [DatabaseSQLRelation], dialect: DatabaseSQLDialect) -> [FieldSource] {
            guard !expectsRelation, !sources.isEmpty, sources.allSatisfy({ !$0.selector.isEmpty }) else { return [] }
            let requested = qualifier.map { $0.key(in: dialect) }
            func canSelect(_ path: [String], source: Source) -> Bool {
                let key = source.selector.map { $0.key(in: dialect) }
                return key == path || (path.count == 1 && key.last == path.last)
            }
            return sources.compactMap { source in
                guard let table = source.path.last, source.path.count <= 2 else { return nil }
                let tableKey = table.key(in: dialect)
                let schema = source.path.count == 2 ? source.path.first?.key(in: dialect) : nil
                guard schema != nil || shadowed?.contains(tableKey) == false else { return nil }
                if !requested.isEmpty {
                    guard canSelect(requested, source: source),
                          sources.filter({ canSelect(requested, source: $0) }).count == 1 else { return nil }
                } else if sources.count > 1 {
                    let key = source.selector.map { $0.key(in: dialect) }
                    guard sources.filter({ canSelect(key, source: $0) }).count == 1 else { return nil }
                }
                let matched = relations.filter { relation in
                    catalogKey(relation.name, dialect: dialect) == tableKey &&
                        (schema == nil || relation.qualifier.map { catalogKey($0, dialect: dialect) } == schema)
                }
                guard matched.count == 1, let relation = matched.first else { return nil }
                return FieldSource(relation: relation, selector: source.selector, usesAlias: source.alias != nil)
            }
        }

        func fieldChoices(from resolved: [FieldSource], columns: [JDBCObject: [String]], dialect: DatabaseSQLDialect) -> [SQLChoice] {
            var choices: [SQLChoice] = []
            var seen: Set<String> = []
            for fieldSource in resolved {
                let selector = qualifier.isEmpty ? fieldSource.selector : qualifier
                let label = selector.map(\.spelling).joined(separator: ".")
                let prepend = qualifier.isEmpty && (sources.count > 1 || fieldSource.usesAlias)
                for column in columns[fieldSource.relation.object] ?? [] where matches(column) {
                    let typedMatches = typed.map { identifier in
                        // MySQL column names (unlike table names) are case insensitive.
                        dialect.usesMySQLSyntax ? identifier.name.caseInsensitiveCompare(column) == .orderedSame
                            : identifier.key(in: dialect) == catalogKey(column, dialect: dialect)
                    } ?? false
                    guard !typedMatches || (prepend && sources.count > 1) else { continue }
                    let replacement = (prepend ? label + "." : "") + dialect.quote(column)
                    guard seen.insert(replacement).inserted else { continue }
                    choices.append(SQLChoice(title: label + "." + column, kind: .field, detail: WorkbenchLocalization.string("字段"), replacement: replacement))
                }
            }
            return choices
        }
    }

    let source: String
    let dialect: DatabaseSQLDialect
    private let text: NSString
    let tokens: [Token]
    private let groups: [Int: Int]
    var length: Int { text.length }

    private static let sqlitePattern = pattern(for: .sqlite)
    private static let postgresPattern = pattern(for: .postgres)
    private static let mysqlPattern = pattern(for: .mysql)
    private static let sqlServerPattern = pattern(for: .sqlServer)

    // MySQL normally treats double quotes as strings, not identifiers (ANSI_QUOTES is not known here).
    private static func pattern(for dialect: DatabaseSQLDialect) -> NSRegularExpression {
        let line = dialect.usesMySQLSyntax ? #"(?:--(?=[\s\p{Cc}]|\z)|\x23)"# : "--"
        let single = dialect.usesMySQLSyntax ? #"(?:\\[\s\S]|''|[^'\\])*"# : #"(?:''|[^'])*"#
        let double = dialect.usesMySQLSyntax ? #"(?:\\[\s\S]|""|[^"\\])*"# : #"(?:""|[^"])*"#
        return try! NSRegularExpression(pattern: #"""
            (?<line>\#(line)[^\r\n\u0085\p{Zl}\p{Zp}]*)
            |(?<block>/\*[\s\S]*?(?<blockEnd>\*/|\z))
            |(?<escapeString>[Ee]'(?:\\[\s\S]|''|[^'\\])*(?<escapeEnd>'|\\?\z))
            |(?<string>'\#(single)(?<stringEnd>'|\\?\z))
            |(?<dollarString>(?<dollar>\$(?:[\p{L}_][\p{L}\p{N}_]*)?\$)[\s\S]*?(?<dollarEnd>\k<dollar>|\z))
            |(?<double>"\#(double)(?<doubleEnd>"|\\?\z))
            |(?<backtick>`(?:``|[^`])*(?<backtickEnd>`|\z))
            |(?<bracket>\[(?:\]\]|[^\]])*(?<bracketEnd>\]|\z))
            |(?<number>0[xX][0-9a-fA-F]+|0[bB][01]+|(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?)
            |(?<word>[\p{L}\p{Nl}_][\p{L}\p{N}\p{M}\p{Join_Control}_$]*)
            |[^\s]
            """#.split(separator: "\n").filter { line in
                if dialect != .postgres && dialect != .kingbase, line.contains("?<escapeString>") || line.contains("?<dollarString>") { return false }
                if dialect != .sqlite && dialect != .sqlServer, line.contains("?<bracket>") { return false }
                if dialect == .postgres || dialect == .kingbase || dialect == .oracle || dialect == .dm, line.contains("?<backtick>") { return false }
                return true
            }.joined(separator: "\n"), options: [.allowCommentsAndWhitespace])
    }

    private static let statements = "SELECT WITH INSERT UPDATE DELETE CREATE ALTER DROP TRUNCATE EXPLAIN REPLACE VALUES PRAGMA BEGIN COMMIT ROLLBACK".split(separator: " ").map(String.init)
    private static let clauses = "FROM JOIN WHERE GROUP BY HAVING ORDER LIMIT OFFSET FETCH UNION INTERSECT EXCEPT RETURNING SET ON USING AS INTO DISTINCT ALL ASC DESC AND OR NOT IN IS NULL LIKE BETWEEN EXISTS CASE WHEN THEN ELSE END OVER PARTITION INNER LEFT RIGHT FULL CROSS NATURAL OUTER TABLE VIEW INDEX DATABASE SCHEMA TEMP TEMPORARY RECURSIVE TRUE FALSE DEFAULT PRIMARY KEY FOREIGN REFERENCES UNIQUE CHECK CONSTRAINT IF ADD COLUMN CASCADE RESTRICT COALESCE COUNT SUM AVG MIN MAX".split(separator: " ").map(String.init)
    private static let vocabulary = Set(statements + clauses)
    private static let relations: Set<String> = ["FROM", "JOIN", "INTO", "UPDATE", "TABLE", "REFERENCES", "TRUNCATE"]
    private static let setOperators: Set<String> = ["UNION", "INTERSECT", "EXCEPT"]
    private static let expressionClauses: Set<String> = ["SELECT", "ON", "WHERE", "GROUP", "HAVING", "ORDER", "QUALIFY"]
    private static let sourceClauses: Set<String> = ["FROM", "JOIN"]
    private static let otherClauses: Set<String> = ["USING", "LIMIT", "OFFSET", "FETCH", "WINDOW", "FOR", "SET", "VALUES", "RETURNING", "INTO"]
    private static let aliasStops = expressionClauses.union(sourceClauses).union(otherClauses).union(setOperators).union([
        "AS", "WITH", "INNER", "LEFT", "RIGHT", "FULL", "OUTER", "CROSS", "NATURAL", "STRAIGHT_JOIN", "INDEXED", "NOT", "USE", "FORCE", "IGNORE", "TABLESAMPLE", "PARTITION", "LATERAL", "ONLY", "PROCEDURE", "LOCK"
    ])

    init(_ source: String, dialect: DatabaseSQLDialect) {
        self.source = source
        self.dialect = dialect
        let text = source as NSString
        self.text = text
        let pattern = switch dialect {
        case .sqlite: Self.sqlitePattern
        case .postgres, .kingbase, .oracle, .dm: Self.postgresPattern
        case .mysql, .mariadb, .clickHouse: Self.mysqlPattern
        case .sqlServer: Self.sqlServerPattern
        }
        var lexed: [Token] = []
        var start = 0
        while start < text.length {
            var restart: Int?
            pattern.enumerateMatches(in: source, range: NSRange(location: start, length: text.length - start)) { match, _, stop in
                guard let match else { return }
                func has(_ group: String) -> Bool { match.range(withName: group).location != NSNotFound }
                func closed(_ group: String) -> Bool {
                    let range = match.range(withName: group)
                    return range.length > 0 && text.character(at: range.location) != 92 // trailing escape, not a delimiter
                }
                let kind: Token.Kind
                let isClosed: Bool
                if has("line") { kind = .comment; isClosed = false }
                else if has("block") {
                    if dialect == .postgres, let extended = Self.nestedComment(text, range: match.range) {
                        lexed.append(extended)
                        restart = NSMaxRange(extended.range)
                        stop.pointee = true
                        return
                    }
                    kind = .comment; isClosed = closed("blockEnd")
                } else if has("string") { kind = .string; isClosed = closed("stringEnd") }
                else if has("escapeString") { kind = .string; isClosed = closed("escapeEnd") }
                else if has("dollarString") { kind = .string; isClosed = closed("dollarEnd") }
                else if has("double") { kind = dialect.usesMySQLSyntax ? .string : .quoted("\""); isClosed = closed("doubleEnd") }
                else if has("backtick") { kind = .quoted("`"); isClosed = closed("backtickEnd") }
                else if has("bracket") { kind = .quoted("["); isClosed = closed("bracketEnd") }
                else if has("number") { kind = .number; isClosed = true }
                else if has("word") {
                    kind = Self.vocabulary.contains(text.substring(with: match.range).uppercased()) ? .keyword : .word
                    isClosed = true
                } else { kind = .symbol; isClosed = true }
                lexed.append(Token(kind: kind, range: match.range, closed: isClosed))
            }
            guard let restart else { break }
            start = restart
        }
        tokens = lexed
        var opens: [Int] = []
        var pairs: [Int: Int] = [:]
        for (index, token) in lexed.enumerated() {
            guard case .symbol = token.kind else { continue }
            switch text.character(at: token.range.location) {
            case 40: opens.append(index)
            case 41: if let open = opens.popLast() { pairs[open] = index }
            default: break
            }
        }
        groups = pairs
    }

    private static func nestedComment(_ text: NSString, range: NSRange) -> Token? {
        guard range.length > 2, text.range(of: "/*", range: NSRange(location: range.location + 2, length: range.length - 2)).location != NSNotFound else { return nil }
        var offset = range.location + 2
        var depth = 1
        while offset + 1 < text.length {
            let pair = (text.character(at: offset), text.character(at: offset + 1))
            switch pair {
            case (47, 42): depth += 1; offset += 2
            case (42, 47):
                depth -= 1
                offset += 2
                if depth == 0 { return Token(kind: .comment, range: NSRange(location: range.location, length: offset - range.location), closed: true) }
            default: offset += 1
            }
        }
        return Token(kind: .comment, range: NSRange(location: range.location, length: text.length - range.location), closed: false)
    }

    func hasSource(_ sql: String) -> Bool { source.utf8.elementsEqual(sql.utf8) }
    func substring(_ range: NSRange) -> String { text.substring(with: range) }

    func completion(at caret: Int) -> Completion? {
        guard (0...length).contains(caret) else { return nil }
        var low = 0, high = tokens.count
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(tokens[mid].range) < caret { low = mid + 1 } else { high = mid }
        }
        var previous = low
        var range = NSRange(location: caret, length: 0)
        var prefix = ""
        var inQuotedIdentifier = false
        var typed: Identifier?
        if tokens.indices.contains(low), tokens[low].range.location <= caret {
            let token = tokens[low]
            let end = NSMaxRange(token.range)
            let interior = caret < end || !token.closed
            switch token.kind {
            case .comment, .string:
                if interior { return nil }
                previous += 1
            case .number: return nil
            case .quoted(let delimiter) where caret > token.range.location && interior:
                inQuotedIdentifier = true
                range = token.range
                let close = delimiter == "[" ? "]" : String(delimiter)
                prefix = substring(NSRange(location: range.location + 1, length: caret - range.location - 1))
                    .replacingOccurrences(of: close + close, with: close)
                if caret + 1 == end, token.closed { typed = identifier(token) }
            case .keyword, .word:
                range = token.range
                prefix = substring(NSRange(location: range.location, length: caret - range.location))
                if caret == end { typed = identifier(token) }
            default:
                if caret == end { previous += 1 }
                if tokens.indices.contains(previous), tokens[previous].range.location == caret {
                    if let next = identifier(tokens[previous]) { range = tokens[previous].range; inQuotedIdentifier = next.quoted }
                    else if case .comment = tokens[previous].kind { return nil }
                    else if case .string = tokens[previous].kind { return nil }
                }
                if case .quoted = token.kind, caret == end, range.length == 0 { return nil }
            }
        }
        if range.length > 0, let next = tokens.dropFirst(previous + 1).first(where: { !isComment($0) }), syntax(next) == "." {
            return nil // The token being edited is a qualifier, not the final table or field name.
        }

        var scanner = tokens[..<previous].reversed().lazy.filter { !isComment($0) }.makeIterator()
        let lastToken = scanner.next()
        let last = lastToken.map(syntax) ?? ""
        var anchor = last
        var qualifier: [Identifier] = []
        while anchor == "." {
            guard let component = scanner.next(), let identifier = identifier(component) else { return nil }
            qualifier.insert(identifier, at: 0)
            anchor = scanner.next().map(syntax) ?? ""
        }

        let scope = scope(before: range.location)
        let isSourceClause = Self.sourceClauses.contains(scope.clause)
        let expectsTable: Bool
        switch anchor {
        case "FROM", "JOIN", "STRAIGHT_JOIN":
            expectsTable = scope.immediate && (isSourceClause || ["DELETE", "UPDATE", "EXPLAIN"].contains(scope.statement))
        case ",": expectsTable = scope.immediate && (isSourceClause || ["ON", "USING"].contains(scope.clause))
        case "UPDATE": expectsTable = scope.statement == "UPDATE"
        default: expectsTable = Self.relations.contains(anchor)
        }
        if prefix.isEmpty, !expectsTable, !inQuotedIdentifier, last.isEmpty || last == ";" { return nil }
        let keywords = inQuotedIdentifier || !qualifier.isEmpty ? [] : keywordChoices(
            at: range, prefix: prefix, before: previous, last: last, scope: scope, expectsTable: expectsTable)
        let sources = Self.expressionClauses.contains(scope.clause) ? scope.sources : []
        return Completion(range: range, prefix: prefix, typed: typed, qualifier: qualifier, expectsRelation: expectsTable,
                          sources: sources, shadowed: scope.shadowed, keywordChoices: keywords)
    }

    private func keywordChoices(at range: NSRange, prefix: String, before previous: Int, last: String,
                                scope: Scope, expectsTable: Bool) -> [SQLChoice] {
        guard !expectsTable || !prefix.isEmpty else { return [] }
        let catalog = SQLKeywordCatalog.forDialect(dialect)
        let prefix = prefix.uppercased()
        let currentText = substring(range)

        // Match preceding words nearest the caret first, stopping at punctuation or a literal.
        // Ignore comments as SQL does, but replace only the active token so comments and spacing survive.
        var preceding: [String] = []
        for token in tokens[..<previous].reversed() {
            if isComment(token) { continue }
            guard preceding.count < catalog.maxPhraseWords - 1, let word = bareWord(token) else { break }
            preceding.insert(word, at: 0)
        }
        let nextIndex = previous + (range.length > 0 ? 1 : 0)
        let nextTouchesCaret = range.length == 0 && tokens.indices.contains(nextIndex) &&
            tokens[nextIndex].range.location == range.location && bareWord(tokens[nextIndex]) != nil
        var following: [String] = []
        for token in tokens.dropFirst(nextIndex) {
            if isComment(token) { continue }
            guard following.count < catalog.maxPhraseWords - 1, let word = bareWord(token) else { break }
            following.append(word)
        }

        var choices: [SQLChoice] = []
        var titles: Set<String> = []
        var replacements: Set<String> = []
        func append(_ entry: SQLKeywordCatalog.Entry, dropping entered: Int = 0) {
            let suffix = entry.words.dropFirst(entered)
            guard suffix.first?.hasPrefix(prefix) == true else { return }
            // While editing existing SQL, reuse matching trailing words instead of inserting them twice.
            var reuse = min(following.count, suffix.count - (range.length > 0 ? 1 : 0))
            while reuse > 0, !suffix.suffix(reuse).elementsEqual(following.prefix(reuse)) { reuse -= 1 }
            var replacement = suffix.dropLast(reuse).joined(separator: " ")
            guard !replacement.isEmpty, currentText.caseInsensitiveCompare(replacement) != .orderedSame,
                  !titles.contains(entry.title), replacements.insert(replacement).inserted else { return }
            titles.insert(entry.title)
            if nextTouchesCaret { replacement += " " }
            choices.append(SQLChoice(title: entry.title, kind: .keyword, detail: WorkbenchLocalization.string("关键字"), replacement: replacement))
        }
        for start in preceding.indices {
            let words = Array(preceding[start...])
            for entry in catalog.continuations[words] ?? [] { append(entry, dropping: words.count) }
        }
        guard !expectsTable else { return choices } // Keep the table-name slot focused on actual catalog objects.

        let likely: [String]
        switch last {
        case "", ";", "(": likely = Self.statements
        case "SELECT": likely = ["DISTINCT", "ALL", "CASE", "COUNT", "NULL", "FROM"]
        case "GROUP", "ORDER", "PARTITION": likely = ["BY"]
        case "LEFT", "RIGHT", "FULL": likely = ["JOIN", "OUTER"]
        case "INNER", "CROSS", "NATURAL", "OUTER": likely = ["JOIN"]
        case "UNION", "INTERSECT", "EXCEPT": likely = ["SELECT", "ALL"]
        case "IS": likely = ["NULL", "NOT", "TRUE", "FALSE"]
        case "INSERT", "REPLACE": likely = ["INTO"]
        case "DELETE": likely = ["FROM"]
        case "CREATE", "ALTER", "DROP": likely = ["TABLE", "VIEW", "INDEX", "SCHEMA", "DATABASE"]
        case "WHERE", "AND", "OR", "HAVING", "WHEN", "ON": likely = ["NOT", "EXISTS", "NULL", "CASE", "TRUE", "FALSE"]
        default:
            if Self.sourceClauses.contains(scope.clause) || ["ON", "USING"].contains(scope.clause) {
                likely = ["WHERE", "ON", "JOIN", "INNER JOIN", "LEFT JOIN", "LEFT OUTER JOIN", "RIGHT JOIN",
                          "FULL JOIN", "CROSS JOIN", "GROUP BY", "ORDER BY", "LIMIT", "AS"]
            } else {
                likely = ["FROM", "WHERE", "JOIN", "ORDER BY", "GROUP BY", "LIMIT", "AS"]
            }
        }
        for title in likely { if let entry = catalog.byTitle[title] { append(entry) } }
        if !prefix.isEmpty {
            for entry in catalog.entries { append(entry) }
        }
        return choices
    }

    private func bareWord(_ token: Token) -> String? {
        switch token.kind {
        case .keyword, .word: return syntax(token)
        default: return nil
        }
    }

    private func isComment(_ token: Token) -> Bool {
        if case .comment = token.kind { return true }
        return false
    }

    private func syntax(_ token: Token) -> String {
        switch token.kind {
        case .keyword, .word: return substring(token.range).uppercased()
        case .symbol: return substring(token.range)
        default: return ""
        }
    }

    private func identifier(_ token: Token) -> Identifier? {
        let value = substring(token.range)
        switch token.kind {
        case .keyword, .word: return Identifier(name: value, spelling: value, quoted: false)
        case .quoted(let open) where token.closed:
            let close = open == "[" ? "]" : String(open)
            let name = String(value.dropFirst().dropLast()).replacingOccurrences(of: close + close, with: close)
            return Identifier(name: name, spelling: value, quoted: true)
        default: return nil
        }
    }

    private struct Scope {
        var immediate = true
        var statement = ""
        var clause = ""
        var sources: [Source] = []
        var shadowed: Set<String>? = []
    }

    // A group is one token at its parent's level. Skip complete groups while locating the
    // cursor so their clauses and semicolons cannot become the surrounding query's clauses.
    private func scope(before position: Int) -> Scope {
        var starts = [0]
        var index = 0
        while index < tokens.count, tokens[index].range.location < position {
            if case .symbol = tokens[index].kind {
                switch syntax(tokens[index]) {
                case "(":
                    if let end = groups[index], tokens[end].range.location < position { index = end }
                    else { starts.append(index + 1) }
                case ";" where starts.count == 1: starts[0] = index + 1
                default: break
                }
            }
            index += 1
        }
        let levels = starts.map { topLevel(from: $0) }
        var result = Scope()
        for level in levels {
            guard let first = level.first, syntax(first) == "WITH" else { continue }
            if let entries = commonTables(in: level) { result.shadowed?.formUnion(entries.names) }
            else { result.shadowed = nil }
        }
        for (depth, level) in levels.enumerated().reversed() {
            result.immediate = depth == levels.count - 1
            let anchor = result.immediate ? position : tokens[starts[depth + 1] - 1].range.location
            let first = level.first.map(syntax) ?? ""
            result.statement = first
            let start: Int
            if first == "WITH" {
                guard let entries = commonTables(in: level) else { return result }
                start = entries.end
            } else if first == "SELECT" || first == "(" { start = 0 }
            else if depth == 0 || Self.statements.contains(first) { return result }
            else { continue } // ordinary expression parentheses inherit the outer expression's sources

            // UNION/INTERSECT/EXCEPT each introduce independent SELECT sources.
            var head = start, tail = level.count
            for i in start..<level.count where Self.setOperators.contains(syntax(level[i])) {
                if level[i].range.location >= anchor { tail = i; break }
                head = i + 1
            }
            while head < tail, ["ALL", "DISTINCT"].contains(syntax(level[head])) { head += 1 }
            guard head < tail, syntax(level[head]) == "SELECT", level[head].range.location < anchor else { return result }
            result.statement = "SELECT"
            var clause = "SELECT"
            var previous = "SELECT"
            for i in (head + 1)..<tail {
                let word = syntax(level[i])
                let inFrom = Self.sourceClauses.contains(clause) || ["ON", "USING"].contains(clause)
                if (word == "FROM" && clause == "SELECT" && previous != "DISTINCT") ||
                    (["JOIN", "STRAIGHT_JOIN"].contains(word) && inFrom) || (word == "," && inFrom) {
                    clause = word == "FROM" ? "FROM" : "JOIN"
                    result.sources.append(readSource(after: i, in: level[..<tail]))
                } else if word == "GROUP" || word == "ORDER" {
                    clause = word + " (await BY)"
                } else if word == "BY", previous == "GROUP" || previous == "ORDER" {
                    clause = previous
                } else if Self.expressionClauses.contains(word), word != "SELECT" {
                    if word != "ON" || inFrom { clause = word }
                } else if Self.otherClauses.contains(word) {
                    clause = word
                }
                if level[i].range.location < anchor { result.clause = clause }
                previous = word
            }
            if result.clause.isEmpty { result.clause = "SELECT" }
            if result.clause == "ORDER", head != start { result.sources = [] } // Compound ORDER BY uses output columns.
            if ["ON", "WHERE", "GROUP", "HAVING", "ORDER", "QUALIFY"].contains(result.clause) {
                // A JOIN condition cannot see sources introduced by a subsequent JOIN.
                result.sources.removeAll { $0.start >= anchor }
            }
            return result
        }
        return result
    }

    private func topLevel(from start: Int) -> [Token] {
        var result: [Token] = []
        var i = start
        while i < tokens.count {
            let token = tokens[i]
            if isComment(token) { i += 1; continue }
            let marker = syntax(token)
            if marker == ")" || marker == ";" { break }
            result.append(token)
            if marker == "(" {
                guard let end = groups[i] else { break }
                i = end
            }
            i += 1
        }
        return result
    }

    private func commonTables(in level: [Token]) -> (names: Set<String>, end: Int)? {
        var i = 1
        if i < level.count, syntax(level[i]) == "RECURSIVE" { i += 1 }
        var names: Set<String> = []
        while i < level.count {
            guard let name = identifier(level[i]) else { return nil }
            names.insert(name.key(in: dialect))
            i += 1
            if i < level.count, syntax(level[i]) == "(" { i += 1 }
            guard i < level.count, syntax(level[i]) == "AS" else { return nil }
            i += 1
            if i < level.count, syntax(level[i]) == "NOT" { i += 1 }
            if i < level.count, syntax(level[i]) == "MATERIALIZED" { i += 1 }
            guard i < level.count, syntax(level[i]) == "(" else { return nil }
            i += 1
            if i >= level.count || syntax(level[i]) != "," { return (names, i) }
            i += 1
        }
        return nil
    }

    private func readSource(after index: Int, in level: ArraySlice<Token>) -> Source {
        var i = index + 1
        let start = level[index].range.location
        func word() -> String { i < level.endIndex ? syntax(level[i]) : "" }
        var path: [Identifier] = []
        if word() == "LATERAL" || word() == "ONLY" { i += 1 }
        if i < level.endIndex, !Self.aliasStops.contains(word()), let first = identifier(level[i]) {
            path = [first]
            i += 1
            while word() == "." {
                i += 1
                guard i < level.endIndex, let next = identifier(level[i]) else { path = []; break }
                path.append(next)
                i += 1
            }
        }
        if word() == "(" { path = []; i += 1 } // derived table, table-valued function, or nested join
        if word() == "AS" { i += 1 }
        let alias = i < level.endIndex && !Self.aliasStops.contains(word()) ? identifier(level[i]) : nil
        if alias != nil {
            i += 1
            if word() == "(" { path = [] } // An alias column list can rename the catalog fields.
        }
        return Source(path: path, alias: alias, start: start)
    }
}
