import Foundation
import RegexBuilder
import WorkbenchCore

struct DatabaseAISQLProposal: Equatable, Sendable {
    let sql: String
    let isView: Bool

    func appending(to original: String) -> String {
        if original.isEmpty || original.hasSuffix("\n\n") { return original + sql }
        return original + (original.hasSuffix("\n") ? "\n" : "\n\n") + sql
    }
}

enum DatabaseAIError: Error, Equatable {
    case invalidPlan, noMatch, noMetadata, scopeChanged, budget, readOnlyUnavailable, queryRejected, queryDeadline

    var label: LocalizedStringResource {
        switch self {
        case .invalidPlan: "模型未返回可验证的查询方案。未运行 SQL。"
        case .noMatch: "没有找到适用的表或查询方案。试着补充业务字段或缩小需求。"
        case .noMetadata: "当前范围内没有可供助手使用的表结构。"
        case .scopeChanged: "查询页、数据库或 AI 设置已更改。请重新确认任务。"
        case .budget: "已达到本次任务的结构、工具或时间上限。"
        case .readOnlyUnavailable: "无法确认只读执行条件。不会自动运行 SQL。"
        case .queryRejected: "只读引擎拒绝了查询，未运行写操作。"
        case .queryDeadline: "只读查询超时，已停止。可缩小范围后重试。"
        }
    }
}

struct DatabaseAITaskScope: Equatable, Identifiable, Sendable {
    var id: UUID { selection }
    let generation: UUID
    let document: UUID
    let database: String
    let revision: UUID?
    let selection: UUID
    let dialect: DatabaseSQLDialect
}

struct DatabaseAINarrowing: Equatable, Sendable {
    let table: String?
    let columns: Set<Data>
    let namespace: String?
    let locked: Bool

    static let maxColumns = 16

    init(selection table: DatabaseAITable?, columns: Set<Data>, locked: Bool = false) {
        self.table = table?.name
        self.namespace = table?.namespace
        self.columns = table == nil ? [] : columns
        self.locked = table != nil && locked
    }

    func matches(_ candidate: DatabaseAITable) -> Bool {
        guard let table, let namespace else { return false }
        return candidate.name.utf8.elementsEqual(table.utf8) && candidate.namespace.utf8.elementsEqual(namespace.utf8)
    }
}

enum DatabaseAIMetadata {
    // Catalog annotations are untrusted. Reject oversized, multiline, URL/code-like or
    // credential-looking content before clipping; the panel also lets users omit all comments.
    static func comment(_ raw: String, max: Int) -> String? {
        guard !raw.isEmpty, AIEndpoint.isSafeLabel(raw, max: 512), raw.utf8.count <= 768,
              !raw.contains(where: { "`{}[]<>\\@".contains($0) }),
              !raw.contains("://") else { return nil }
        let lower = raw.lowercased()
        let sensitive = #/(?:password|passwd|credential|bearer|api[ _-]?key|access[ _-]?token|secret|密码|密钥|令牌|凭据)/#
        let encoded = #/[A-Za-z0-9_\-]{24,}/#
        let ip = #/\b[0-9]{1,3}(?:\.[0-9]{1,3}){3}\b/#
        guard lower.firstMatch(of: sensitive) == nil, raw.firstMatch(of: encoded) == nil,
              raw.firstMatch(of: ip) == nil else { return nil }
        let line = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var clipped = ""
        var size = 0
        for character in line {
            let length = String(character).utf8.count
            guard size + length <= max else { break }
            clipped.append(character)
            size += length
        }
        return clipped.isEmpty ? nil : clipped
    }

    static func type(_ raw: String) -> String? {
        let value = raw.lowercased().split(whereSeparator: { !$0.isASCII || (!$0.isLetter && !$0.isNumber && $0 != "_") }).first ?? ""
        return value.isEmpty || value.count > 32 ? nil : String(value)
    }
}

struct DatabaseAITable: Equatable, Sendable {
    let id: Int
    let namespace: String // Used locally for SQL; never sent as a database identifier or endpoint.
    let name: String
    var comment: String? = nil

    static func acceptsName(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !name.contains("\\")
            && AIEndpoint.isSafeLabel(name, max: 128)
    }
}

/// SQL literals from schema declarations, not from database rows or guessed model codes.
struct DatabaseAISuccessCode: Equatable, Hashable, Sendable {
    let sql: String

    private static let integerTypes = ["tinyint", "smallint", "mediumint", "int", "integer", "bigint"]
    private static let textTypes = ["enum", "char", "varchar", "text", "tinytext", "mediumtext", "longtext"]

    static func token(_ token: String, type: String?) -> Self? {
        guard let type else { return nil }
        if integerTypes.contains(type), let value = Int32(token), token.wholeMatch(of: #/[+-]?[0-9]{1,10}/#) != nil {
            return .init(sql: String(value))
        }
        guard textTypes.contains(type), token.wholeMatch(of: #/[A-Za-z0-9_]{1,32}/#) != nil else { return nil }
        return .init(sql: "'\(token)'")
    }

    struct Documentation: Equatable, Sendable {
        var successful: Set<DatabaseAISuccessCode> = []
        var unsuccessful: Set<DatabaseAISuccessCode> = []
    }

    static func documented(in comment: String, type: String?) -> Documentation {
        let delimiters = ",，;；。/、|"
        let success = #/(?:运行成功|执行成功|计算成功|处理成功|任务成功|调度成功|成功完成|已成功|成功|successful|succeeded|success)/#.ignoresCase()
        let notSuccess = #/(?:(?:运行|执行|计算|处理|任务|调度)?失败|未开始|运行中|进行中|已取消|未成功|不成功|failed|failure|unsuccessful|queued|pending|running|cancelled|canceled)/#.ignoresCase()
        let prefix = #/^(?:(?:运行|执行|计算|处理|任务|调度|完成)?状态(?:编码)?|status|state)\s*[:：]\s*/#.ignoresCase()
        let code = #/([+-]?[A-Za-z0-9_]{1,32})/#
        func codes(for meaning: Regex<Substring>) -> Set<Self> {
            let forward = Regex { code; #/\s*(?:[:：=＝(（\-→]\s*)?/#; meaning; #/\s*[)）]?/# }
            let reverse = Regex { meaning; #/\s*(?:[:：=＝为是(（→]\s*)/#; code; #/\s*[)）]?/# }
            return Set(comment.split(whereSeparator: { delimiters.contains($0) }).compactMap { segment in
                let clean = segment.trimmingCharacters(in: .whitespacesAndNewlines)
                let value = clean.replacing(prefix, with: "", maxReplacements: 1)
                guard let match = value.wholeMatch(of: forward) ?? value.wholeMatch(of: reverse) else { return nil }
                return token(String(match.1), type: type)
            })
        }
        return .init(successful: codes(for: success), unsuccessful: codes(for: notSuccess))
    }

    static func declared(in values: [String], type: String?) -> Set<Self> {
        guard type == "enum" else { return [] }
        let successLabels = ["SUCCESS", "SUCCEEDED", "SUCCESSFUL", "COMPLETED_SUCCESSFULLY"]
        return Set(values.filter { successLabels.contains($0.uppercased()) }.compactMap { token($0, type: type) })
    }
}

struct DatabaseAIColumn: Encodable, Equatable, Sendable {
    let id: Int
    let name: String
    let numeric: Bool
    let primaryPosition: Int? // nil when the driver cannot certify key metadata
    var type: String? = nil
    var comment: String? = nil
    var documentedStatus = DatabaseAISuccessCode.Documentation()
    var declaredStatusValues: [String] = []
    var hasExplicitSuccessCode = false
    var primaryKey: Bool { (primaryPosition ?? 0) > 0 }
    var isStatusColumn: Bool {
        let parts = name.lowercased().split(separator: "_")
        guard let last = parts.last else { return false }
        return ["status", "state"].contains(last) ||
            (last == "code" && parts.dropLast().last.map { ["status", "state"].contains($0) } == true)
    }

    func successfulCode(allowComments: Bool) -> DatabaseAISuccessCode? {
        guard isStatusColumn else { return nil }
        let declared = DatabaseAISuccessCode.declared(in: declaredStatusValues, type: type)
        let documented = allowComments ? documentedStatus : .init()
        let all = declared.union(documented.successful)
        guard all.count == 1, let value = all.first, !documented.unsuccessful.contains(value) else { return nil }
        // An ENUM comment cannot override a contradictory or unavailable declaration.
        if type == "enum", !declaredStatusValues.contains(where: { DatabaseAISuccessCode.token($0, type: type) == value }) { return nil }
        return value
    }

    private enum CodingKeys: String, CodingKey { case id, name, numeric, primaryPosition, type, comment, successfulStatusKnown }
    func encode(to encoder: any Encoder) throws {
        var box = encoder.container(keyedBy: CodingKeys.self)
        try box.encode(id, forKey: .id)
        try box.encode(name, forKey: .name)
        if numeric { try box.encode(true, forKey: .numeric) }
        if let primaryPosition, primaryPosition > 0 { try box.encode(primaryPosition, forKey: .primaryPosition) }
        try box.encodeIfPresent(type, forKey: .type)
        try box.encodeIfPresent(comment, forKey: .comment)
        if hasExplicitSuccessCode || successfulCode(allowComments: true) != nil { try box.encode(true, forKey: .successfulStatusKnown) }
    }
}

struct DatabaseAIForeignKey: Sendable {
    let target: String
    let pairs: [Pair]
    struct Pair: Sendable { let from: String; let to: String? }
}

struct DatabaseAITableShape: Sendable {
    let table: DatabaseAITable
    let columns: [DatabaseAIColumn]
    let foreignKeys: [DatabaseAIForeignKey]
    // Count from the full, verified shape before applying a column restriction.
    var primaryArity: Int? = nil
}

struct DatabaseAIReference: Codable, Hashable, Sendable {
    let table: Int
    let column: Int
}

struct DatabaseAIJoin: Encodable, Sendable {
    struct Pair: Encodable, Sendable {
        let from: DatabaseAIReference
        let to: DatabaseAIReference
    }
    let id: Int
    let from: Int
    let to: Int
    let pairs: [Pair]
    var requiresReview = false

    /// With no FK, a MySQL SELECT draft can propose exactly one typed child key to a
    /// single-column PK on its naming parent. This is a reviewable hint, never a verified edge.
    static func suggested(in shapes: [Int: DatabaseAITableShape], verified: [Self]) -> [Self] {
        let sorted = shapes.values.sorted { $0.table.id < $1.table.id }
        let allowedTypes = ["tinyint", "smallint", "mediumint", "int", "bigint", "char", "varchar", "binary", "varbinary"]
        var hints: [Self] = []
        for parent in sorted {
            let parentName = parent.table.name.lowercased()
            guard parent.table.name.wholeMatch(of: #/[A-Za-z][A-Za-z0-9_]{0,62}/#) != nil,
                  parent.primaryArity == 1, let pk = parent.columns.first(where: { $0.primaryPosition == 1 }),
                  let type = pk.type, allowedTypes.contains(type),
                  let entity = parentName.split(separator: "_").last,
                  ["id", "\(entity)_id", "\(parentName)_id"].contains(pk.name.lowercased()) else { continue }
            for child in sorted {
                let from = child.table.id, to = parent.table.id
                guard hints.count < 4, child.table.name.wholeMatch(of: #/[A-Za-z][A-Za-z0-9_]{0,62}/#) != nil,
                      child.table.name.lowercased().hasPrefix(parentName + "_"),
                      child.table.namespace.utf8.elementsEqual(parent.table.namespace.utf8),
                      !verified.contains(where: { ($0.from == from && $0.to == to) || ($0.from == to && $0.to == from) }),
                      !child.foreignKeys.contains(where: { $0.target.utf8.elementsEqual(parent.table.name.utf8) }) else { continue }
                let candidates = child.columns.filter {
                    $0.type == type && !$0.primaryKey && ["\(entity)_id", "\(parentName)_id"].contains($0.name.lowercased())
                }
                guard candidates.count == 1, let key = candidates.first,
                      !child.foreignKeys.flatMap(\.pairs).contains(where: { $0.from.utf8.elementsEqual(key.name.utf8) }) else { continue }
                let pair = Pair(from: .init(table: from, column: key.id), to: .init(table: to, column: pk.id))
                hints.append(.init(id: verified.count + hints.count, from: from, to: to, pairs: [pair], requiresReview: true))
            }
        }
        return hints
    }

    static func discover(in shapes: [Int: DatabaseAITableShape]) -> [Self] {
        struct TableKey: Hashable {
            let namespace: Data
            let name: Data
        }
        let byName = Dictionary(grouping: shapes.values, by: { shape in
            TableKey(namespace: Data(shape.table.namespace.utf8), name: Data(shape.table.name.utf8))
        })
        var result: [Self] = []
        for source in shapes.values.sorted(by: { $0.table.id < $1.table.id }) {
            let namespace = Data(source.table.namespace.utf8)
            for key in source.foreignKeys {
                guard result.count < 32, let group = byName[.init(namespace: namespace, name: Data(key.target.utf8))], group.count == 1,
                      let target = group.first, target.table.id != source.table.id, (1...6).contains(key.pairs.count) else { continue }
                let primary = target.columns.filter(\.primaryKey).sorted { ($0.primaryPosition ?? 0) < ($1.primaryPosition ?? 0) }
                let implicit = key.pairs.allSatisfy { $0.to == nil } && primary.count == key.pairs.count &&
                    primary.enumerated().allSatisfy { $0.element.primaryPosition == $0.offset + 1 }
                let pairs = key.pairs.enumerated().compactMap { index, pair -> Pair? in
                    guard let left = source.columns.first(where: { $0.name.utf8.elementsEqual(pair.from.utf8) }) else { return nil }
                    let right = pair.to.flatMap { name in target.columns.first { $0.name.utf8.elementsEqual(name.utf8) } }
                        ?? (implicit ? primary[index] : nil)
                    guard let right else { return nil }
                    return .init(from: .init(table: source.table.id, column: left.id), to: .init(table: target.table.id, column: right.id))
                }
                guard pairs.count == key.pairs.count else { continue }
                result.append(.init(id: result.count, from: source.table.id, to: target.table.id, pairs: pairs))
            }
        }
        return result
    }
}

struct DatabaseAIPlan: Decodable, Sendable {
    enum Aggregate: String, Decodable, Sendable { case count, sum, avg, min, max }
    struct Field: Decodable, Sendable {
        let table: Int?
        let column: Int?
        let op: Aggregate?
        var reference: DatabaseAIReference? {
            guard let table, let column else { return nil }
            return .init(table: table, column: column)
        }
    }
    struct Filter: Decodable, Sendable {
        enum Operation: String, Decodable, Sendable {
            case eq, ne, lt, le, gt, ge, isNull, notNull, dateRange, success
            var sql: String {
                switch self {
                case .eq: "="
                case .ne: "<>"
                case .lt: "<"
                case .le: "<="
                case .gt: ">"
                case .ge: ">="
                case .isNull: "IS NULL"
                case .notNull: "IS NOT NULL"
                case .dateRange: "DATE RANGE"
                case .success: "DOCUMENTED SUCCESS"
                }
            }
        }
        let table: Int
        let column: Int
        let op: Operation
        let value: Literal?
        let range: DatabaseAIDateRange?
    }
    enum Literal: Decodable, Sendable {
        case number(String), text(String), boolean(Bool)
        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let x = try? value.decode(Bool.self) { self = .boolean(x) }
            else if let x = try? value.decode(Int64.self) { self = .number(String(x)) }
            else if let x = try? value.decode(Double.self), x.isFinite { self = .number(String(x)) }
            else { self = .text(try value.decode(String.self)) }
        }
        func sql(task: String, dialect: DatabaseSQLDialect) throws -> String {
            switch self {
            case let .number(x):
                guard task.contains(x) else { throw DatabaseAIError.invalidPlan }
                return x
            case let .boolean(x):
                if dialect == .sqlite || dialect == .sqlServer || dialect == .oracle || dialect == .dm {
                    return x ? "1" : "0"
                }
                return x ? "TRUE" : "FALSE"
            case let .text(x):
                guard AIEndpoint.isSafeLabel(x, max: 192), !x.contains("\\"), x.isEmpty || task.contains(x) else { throw DatabaseAIError.invalidPlan }
                return "'" + x.replacingOccurrences(of: "'", with: "''") + "'"
            }
        }
    }
    struct Sort: Decodable, Sendable {
        enum Direction: String, Decodable, Sendable { case asc, desc }
        let field: Int
        let direction: Direction
    }
    struct JoinStep: Decodable, Sendable {
        enum Kind: String, Decodable, Sendable { case inner, left }
        let id: Int
        let kind: Kind
    }
    let source: Int
    let joins: [JoinStep]?
    let select: [Field]
    let filters: [Filter]?
    let groupBy: [DatabaseAIReference]?
    let sort: [Sort]?
    let limit: Int?

    func withLimit(_ value: Int) -> Self {
        .init(source: source, joins: joins, select: select, filters: filters, groupBy: groupBy, sort: sort, limit: value)
    }
}

/// No public SQL-string initializer. The SQLite execution lane only accepts compiled SELECTs.
struct DatabaseAISelect: Sendable {
    let sql: String
    let columnsByTable: [Data: Set<Data>]
    let dialect: DatabaseSQLDialect
    let limit: Int
    fileprivate init(sql: String, columnsByTable: [Data: Set<Data>], dialect: DatabaseSQLDialect, limit: Int) {
        self.sql = sql; self.columnsByTable = columnsByTable; self.dialect = dialect; self.limit = limit
    }
}

struct DatabaseAICompiler {
    static let maxRows = 100
    let dialect: DatabaseSQLDialect
    let shapes: [Int: DatabaseAITableShape]
    let joins: [DatabaseAIJoin]
    let task: String
    var allowCommentSemantics = false

    private var hasSuccessfulStatus: Bool {
        let lower = task.lowercased()
        guard !["不成功", "未成功", "非成功", "失败", "失敗", "unsuccessful", "failed"].contains(where: lower.contains) else { return false }
        return lower.contains("成功") || lower.firstMatch(of: #/\b(?:successful|success|succeeded)\b/#) != nil
    }

    static func requestsSuccessfulRuns(_ task: String) -> Bool {
        task.lowercased().firstMatch(of: #/(?:运行|執行|执行|计算|处理|调度)\s*成功(?!率|比例|概率|或失败)|\bsuccessful (?:model )?(?:runs?|executions?)\b/#) != nil
    }

    func explicitStatusCode(table: DatabaseAITable, column: DatabaseAIColumn) -> DatabaseAISuccessCode? {
        guard column.isStatusColumn else { return nil }
        let labels = shapes.values.flatMap(\.columns).filter { $0.name.utf8.elementsEqual(column.name.utf8) }
        let assignment = #/(?:^|[\s,，;；。])(?:([A-Za-z_][A-Za-z0-9_]*)\.)?([A-Za-z_][A-Za-z0-9_]*)\s*(?:[=＝]|等于|为)\s*['"]?([+-]?[A-Za-z0-9_]{1,32})['"]?(?=$|[\s,，;；。])/#
        let values = Set(task.matches(of: assignment).compactMap { match -> DatabaseAISuccessCode? in
            let (prefix, field, value) = (match.1, match.2, match.3)
            guard field.utf8.elementsEqual(column.name.utf8),
                  prefix.map({ $0.utf8.elementsEqual(table.name.utf8) }) ?? (labels.count == 1) else { return nil }
            let code = DatabaseAISuccessCode.token(String(value), type: column.type)
            if column.type == "enum", !column.declaredStatusValues.contains(String(value)) { return nil }
            return code
        })
        return values.count == 1 ? values.first : nil
    }

    func successfulCode(_ column: DatabaseAIColumn, in table: DatabaseAITable) -> DatabaseAISuccessCode? {
        explicitStatusCode(table: table, column: column) ?? column.successfulCode(allowComments: allowCommentSemantics)
    }

    func compile(_ plan: DatabaseAIPlan) throws -> DatabaseAISelect {
        let select = try render(plan, forView: false)
        return .init(sql: select.sql, columnsByTable: select.columns, dialect: dialect, limit: plan.limit ?? 50)
    }

    /// Derived from the same validated IDs used by the compiler. Deliberately omit
    /// filter literals, database names, result rows, and the model's original reply.
    func auditDetails(_ plan: DatabaseAIPlan, view: Bool) -> [LocalizedStringResource] {
        func name(_ ref: DatabaseAIReference) -> String? {
            guard let shape = shapes[ref.table], let column = shape.columns.first(where: { $0.id == ref.column }) else { return nil }
            return "\(shape.table.name).\(column.name)"
        }
        let fields = plan.select.map { field -> String in
            let input = field.reference.flatMap(name) ?? "*"
            return field.op.map { "\($0.rawValue.uppercased())(\(input))" } ?? input
        }
        var details: [LocalizedStringResource] = []
        if let source = shapes[plan.source]?.table.name { details.append("起始表：\(source)") }
        details.append("输出字段：\(fields.joined(separator: ", "))")
        for step in plan.joins ?? [] {
            if let join = joins.first(where: { $0.id == step.id }) {
                let pairs = join.pairs.compactMap { pair -> String? in
                    guard let from = name(pair.from), let to = name(pair.to) else { return nil }
                    return "\(from) = \(to)"
                }.joined(separator: ", ")
                let kind = step.kind == .left ? "LEFT JOIN" : "INNER JOIN"
                details.append(join.requiresReview ? "待核对的关联（未声明外键）：\(kind) \(pairs)" : "关联：\(kind) \(pairs)")
            }
        }
        if let filters = plan.filters, !filters.isEmpty {
            let keys = filters.filter { $0.op != .dateRange }.compactMap { filter in
                name(.init(table: filter.table, column: filter.column)).map { "\($0) \(filter.op.sql)" }
            }.joined(separator: ", ")
            if !keys.isEmpty { details.append("筛选（不显示值）：\(keys)") }
            if filters.contains(where: { $0.op == .success }) { details.append("成功状态来自已声明的枚举、明确的列注释或你提供的条件；未根据采样推断。") }
            for filter in filters where filter.op == .dateRange {
                if let field = name(.init(table: filter.table, column: filter.column)) {
                    details.append("时间字段：\(field)。范围见 SQL 草稿，按数据库会话时区计算。")
                }
            }
        }
        if let groups = plan.groupBy, !groups.isEmpty {
            details.append("分组：\(groups.compactMap(name).joined(separator: ", "))")
        }
        if let sort = plan.sort, !sort.isEmpty {
            let order = sort.compactMap { sort in fields.indices.contains(sort.field) ? "\(fields[sort.field]) \(sort.direction.rawValue.uppercased())" : nil }
            details.append("排序：\(order.joined(separator: ", "))")
        } else { details.append("未指定排序，返回顺序不固定。") }
        if !view || plan.limit != nil { details.append("行数上限：\(plan.limit ?? 50)") }
        return details
    }

    private func render(_ plan: DatabaseAIPlan, forView: Bool) throws -> (sql: String, columns: [Data: Set<Data>]) {
        let selected = plan.select
        let joining = plan.joins ?? []
        let filters = plan.filters ?? []
        let groups = plan.groupBy ?? []
        let sorts = plan.sort ?? []
        let limit = plan.limit ?? 50
        guard (1...Self.maxRows).contains(limit) else { throw DatabaseAIRejection.limit }
        guard (1...12).contains(selected.count), joining.count <= 2, Set(joining.map(\.id)).count == joining.count,
              filters.count <= 6, groups.count <= 8, Set(groups).count == groups.count,
              sorts.count <= 3 else { throw DatabaseAIError.invalidPlan }
        if dialect == .mysql, Self.requestsSuccessfulRuns(task) {
            let success = filters.contains { filter in
                guard let shape = shapes[filter.table], let column = shape.columns.first(where: { $0.id == filter.column }),
                      column.isStatusColumn else { return false }
                if filter.op == .success { return successfulCode(column, in: shape.table) != nil }
                if filter.op == .eq, let value = filter.value, let explicit = explicitStatusCode(table: shape.table, column: column),
                   let typed = try? value.sql(task: task, dialect: dialect) { return explicit.sql == typed }
                return false
            }
            guard success else { throw DatabaseAIClarification.filterValue }
        }
        var active: Set<Int> = [plan.source]
        var columns: [Data: Set<Data>] = [:]
        func table(_ id: Int) throws -> String {
            guard let t = shapes[id]?.table, DatabaseAITable.acceptsName(t.name), DatabaseAITable.acceptsName(t.namespace),
                  dialect != .sqlite || t.namespace == "main" else { throw DatabaseAIRejection.table }
            columns[Data(t.name.utf8), default: []].formUnion([])
            return "\(dialect.quote(t.namespace)).\(dialect.quote(t.name)) AS t\(id)"
        }
        func name(_ ref: DatabaseAIReference) throws -> String {
            guard active.contains(ref.table), let shape = shapes[ref.table], let c = shape.columns.first(where: { $0.id == ref.column }),
                  DatabaseAITable.acceptsName(c.name) else { throw DatabaseAIRejection.field }
            columns[Data(shape.table.name.utf8), default: []].insert(Data(c.name.utf8))
            return "t\(ref.table).\(dialect.quote(c.name))"
        }
        var from = ["FROM " + (try table(plan.source))]
        for step in joining {
            guard let edge = joins.first(where: { $0.id == step.id }), active.contains(edge.from) != active.contains(edge.to),
                  !edge.pairs.isEmpty, !edge.requiresReview || (dialect != .sqlite && !forView) else { throw DatabaseAIRejection.relationship }
            let next = active.contains(edge.from) ? edge.to : edge.from
            active.insert(next)
            let relation = try table(next)
            let predicates = try edge.pairs.map { try "\(name($0.from)) = \(name($0.to))" }
            if edge.requiresReview { from.append("/* Suggested relationship, not a declared foreign key. Verify before running. */") }
            from.append((step.kind == .left ? "LEFT JOIN " : "JOIN ") + relation + " ON " + predicates.joined(separator: " AND "))
        }
        var unaggregated = Set<DatabaseAIReference>()
        var aggregates = false
        let fields = try selected.enumerated().map { i, field -> String in
            guard (field.table == nil) == (field.column == nil) else { throw DatabaseAIRejection.field }
            if let operation = field.op {
                aggregates = true
                if let ref = field.reference {
                    if operation == .sum || operation == .avg {
                        guard shapes[ref.table]?.columns.first(where: { $0.id == ref.column })?.numeric == true else { throw DatabaseAIRejection.field }
                    }
                    let label = shapes[ref.table]?.columns.first { $0.id == ref.column }?.name ?? "field"
                    return try "\(operation.rawValue.uppercased())(\(name(ref))) AS \(dialect.quote("\(operation.rawValue)_\(i + 1)_\(label)"))"
                }
                guard operation == .count else { throw DatabaseAIRejection.field }
                return "COUNT(*) AS \(dialect.quote("count_\(i + 1)"))"
            }
            guard let ref = field.reference, unaggregated.insert(ref).inserted else { throw DatabaseAIRejection.field }
            return try name(ref)
        }
        // A list of business entities after a one-to-many join may group on every
        // projected field just to remove duplicates. Never infer missing group keys.
        if aggregates || !groups.isEmpty {
            guard Set(groups) == unaggregated else { throw DatabaseAIRejection.grouping }
        }
        let applyLimit = !forView || plan.limit != nil
        let selectPrefix = (applyLimit && dialect == .sqlServer) ? "SELECT TOP (\(limit)) " : "SELECT "
        var lines = [selectPrefix + fields.joined(separator: ", ")] + from
        if !filters.isEmpty {
            let terms = try filters.map { filter -> String in
                let ref = DatabaseAIReference(table: filter.table, column: filter.column)
                let key = try name(ref)
                guard filter.op == .dateRange || filter.range == nil else { throw DatabaseAIRejection.filter }
                switch filter.op {
                case .dateRange:
                    guard let range = filter.range, filter.value == nil else { throw DatabaseAIRejection.dateFilter }
                    let type = shapes[ref.table]?.columns.first { $0.id == ref.column }?.type
                    return try range.predicate(key, type: type, dialect: dialect)
                case .success:
                    guard filter.value == nil, hasSuccessfulStatus, let shape = shapes[ref.table],
                          let column = shape.columns.first(where: { $0.id == ref.column }),
                          let code = successfulCode(column, in: shape.table) else { throw DatabaseAIClarification.filterValue }
                    return "\(key) = \(code.sql)"
                case .isNull, .notNull:
                    guard filter.value == nil else { throw DatabaseAIRejection.filter }
                    return key + " " + filter.op.sql
                default:
                    guard let value = filter.value, let text = try? value.sql(task: task, dialect: dialect) else { throw DatabaseAIRejection.filter }
                    return key + " " + filter.op.sql + " " + text
                }
            }
            lines.append("WHERE " + terms.joined(separator: "\n  AND "))
        }
        if !groups.isEmpty { lines.append("GROUP BY " + (try groups.map(name).joined(separator: ", "))) }
        if !sorts.isEmpty {
            guard sorts.allSatisfy({ selected.indices.contains($0.field) }), Set(sorts.map(\.field)).count == sorts.count else { throw DatabaseAIRejection.order }
            lines.append("ORDER BY " + sorts.map { "\($0.field + 1) \($0.direction.rawValue.uppercased())" }.joined(separator: ", "))
        }
        if applyLimit {
            switch dialect {
            case .sqlServer:
                break
            case .oracle:
                lines.append("FETCH FIRST \(limit) ROWS ONLY")
            default:
                lines.append("LIMIT \(limit)")
            }
        }
        let sql = lines.joined(separator: "\n") + ";"
        guard sql.utf8.count <= 8192 else { throw DatabaseAIError.invalidPlan }
        return (sql, columns)
    }

    func view(_ name: String, plan: DatabaseAIPlan, namespace: String) throws -> DatabaseAISQLProposal {
        guard DatabaseAITable.acceptsName(name), name.utf8.count <= 48, DatabaseAITable.acceptsName(namespace),
              !name.lowercased().hasPrefix("sqlite_"), !name.contains(".") else { throw DatabaseAIError.invalidPlan }
        return .init(sql: "CREATE VIEW \(dialect.quote(namespace)).\(dialect.quote(name)) AS\n" + (try render(plan, forView: true).sql), isView: true)
    }
}

struct DatabaseAICatalogHint: Encodable, Hashable, Sendable {
    let name: String
    let type: String
    let key: String? // A clue about a column's structure, not a relationship.
}

struct DatabaseAICatalogPage: Sendable {
    static let size = 32
    let tables: [DatabaseAITable]
    let limited: Bool
    var inspected: Int? = nil
    var nextPage: Int? = nil
    var hints: [Int: [DatabaseAICatalogHint]] = [:]
    var schemaLookedUp = false
    var schemaLimited = false
    var schemaLookupFailed = false
}

enum DatabaseAIDiscoveryTerms {
    private static let requestWords: Set<String> = ["a", "an", "and", "by", "for", "from", "get", "give", "in", "last", "list", "me",
        "month", "of", "one", "past", "please", "recent", "return", "show", "some", "sql", "the", "this", "top", "view", "with"]
    private static let englishAliases: [(Set<String>, [String])] = [
        (["success", "successful", "succeeded", "failed", "failure"], ["status", "state"]),
        (["complete", "completed", "finished", "month", "today", "recent"], ["complete", "finish", "date"])
    ]
    private static let chinese: [(String, [String])] = [
        ("模型", ["model"]), ("方案", ["scheme", "plan"]), ("任务", ["task", "job"]), ("订单", ["order"]),
        ("客户", ["customer", "client"]), ("用户", ["user"]), ("商品", ["product", "item"]), ("支付", ["payment"]),
        ("设备", ["device"]), ("日志", ["log"]), ("员工", ["employee"]), ("部门", ["department"]),
        ("项目", ["project"]), ("金额", ["amount", "total"]), ("名称", ["name"]), ("运行", ["run", "execution"]),
        ("执行", ["execution", "run"]), ("完成", ["complete", "finish"]), ("成功", ["status", "state"]),
        ("时间", ["time", "date"])
    ]

    static func tokens(_ value: String) -> [String] {
        let characters = Array(value)
        var result: [String] = []
        var token = ""
        func flush() { if !token.isEmpty { result.append(token.lowercased()); token = "" } }
        for index in characters.indices {
            let char = characters[index]
            if !char.isLetter && !char.isNumber { flush(); continue }
            if index > 0 && char.isUppercase {
                let before = characters[index - 1]
                if before.isLowercase || before.isNumber ||
                    (before.isUppercase && index + 1 < characters.count && characters[index + 1].isLowercase) { flush() }
            }
            token.append(char)
        }
        flush()
        return result
    }

    static func roots(_ term: String) -> Set<String> {
        var result: Set<String> = [term]
        if term.count > 4 && term.hasSuffix("ies") { result.insert(String(term.dropLast(3)) + "y") }
        if term.count > 3 && term.hasSuffix("s") && !term.hasSuffix("ss") { result.insert(String(term.dropLast())) }
        if term.count > 4 && term.hasSuffix("es") { result.insert(String(term.dropLast(2))) }
        return result
    }

    static func task(_ task: String) -> [String] {
        let words = tokens(task)
        let english = words.filter { word in
            word.count >= 3 && word.utf8.count <= 60 && word.allSatisfy(\.isASCII) && word.contains(where: \.isLetter) && !requestWords.contains(word)
        }
        let matchingChinese = chinese.filter { task.contains($0.0) }
        let aliases = englishAliases.filter { Set(words).isDisjoint(with: $0.0) == false }.flatMap(\.1)
        var seen = Set<String>()
        return Array((english + matchingChinese.flatMap(\.1) + aliases + matchingChinese.map(\.0)).filter { seen.insert($0).inserted }.prefix(12))
    }

    static func score(_ name: String, term: String) -> Int {
        let lower = name.lowercased()
        let term = term.lowercased()
        if lower == term { return 18 }
        let sought = roots(term)
        if tokens(name).contains(where: { !roots($0).isDisjoint(with: sought) }) { return 10 }
        return term.count >= 2 && lower.contains(term) ? 4 : 0
    }
}

struct DatabaseAIBrowsePage: Sendable {
    static let size = 24
    let tables: [DatabaseAITable]
    let next: Int?
    let limited: Bool

    static func page(_ tables: [DatabaseAITable], matching term: String, offset: Int, limited: Bool) -> Self {
        let matches = term.isEmpty ? tables : DatabaseAIAccess.ranked(tables, matching: [term], includeComments: true)
        let start = max(0, min(offset, matches.count))
        let end = min(start + size, matches.count)
        return .init(tables: Array(matches[start..<end]), next: end < matches.count ? end : nil, limited: limited)
    }
}

/// All closure inputs except the existing, fixed database source are typed and bounded.
struct DatabaseAIAccess: Sendable {
    let catalog: @Sendable ([String], String?, Int, Bool) async throws -> DatabaseAICatalogPage
    let describe: @Sendable (DatabaseAITable) async throws -> DatabaseAITableShape
    let query: (@Sendable (DatabaseAISelect) async throws -> TabularResult)?
    let close: @Sendable () async -> Void
    let browse: @Sendable (String, Int) async throws -> DatabaseAIBrowsePage
    var sample: (@Sendable (DatabaseAITable, [String], DatabaseAIEvidenceDepth) async throws -> DatabaseAISample)? = nil

    func search(_ terms: [String], _ exact: String?, page: Int = 0, includeComments: Bool = true) async throws -> DatabaseAICatalogPage {
        try await catalog(terms, exact, page, includeComments)
    }

    func browseTables(matching term: String, offset: Int) async throws -> DatabaseAIBrowsePage {
        try await browse(term, offset)
    }

    static func ranked(_ tables: [DatabaseAITable], matching terms: [String], includeComments: Bool,
                       hints: [Int: [DatabaseAICatalogHint]] = [:], includeUnmatched: Bool = false) -> [DatabaseAITable] {
        guard !terms.isEmpty else { return tables }
        let terms = terms.map { $0.lowercased() }
        return tables.compactMap { item -> (DatabaseAITable, Int)? in
            let hints = hints[item.id] ?? []
            let annotation = includeComments ? item.comment?.lowercased() : nil
            let score = terms.reduce(0) { score, term in
                let nameScore = DatabaseAIDiscoveryTerms.score(item.name, term: term)
                let columnScore = hints.map { hint in
                    let match = DatabaseAIDiscoveryTerms.score(hint.name, term: term)
                    if match > 0 { return match / 2 + (hint.key == nil ? 0 : 1) }
                    return hint.type == term ? 2 : 0
                }.max() ?? 0
                return score + nameScore + columnScore + (annotation?.contains(term) == true ? 2 : 0)
            }
            return score > 0 || includeUnmatched ? (item, score) : nil
        }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.id < $1.0.id }.map(\.0)
    }

    static func page(_ tables: [DatabaseAITable], terms: [String], exactTable: String?, page: Int,
                     includeComments: Bool, limited: Bool, hints: [Int: [DatabaseAICatalogHint]] = [:]) -> DatabaseAICatalogPage {
        if let exactTable {
            return .init(tables: tables.filter { $0.name.utf8.elementsEqual(exactTable.utf8) }, limited: limited, inspected: tables.count)
        }
        let ranked = ranked(tables, matching: terms, includeComments: includeComments, hints: hints, includeUnmatched: true)
        guard (0...200).contains(page) else { return .init(tables: [], limited: true, inspected: tables.count) }
        let start = min(page * DatabaseAICatalogPage.size, ranked.count)
        let end = min(start + DatabaseAICatalogPage.size, ranked.count)
        let next = end < ranked.count ? page + 1 : nil
        let candidates = Array(ranked[start..<end])
        let clues = candidates.reduce(into: [Int: [DatabaseAICatalogHint]]()) { result, table in
            guard let columns = hints[table.id], !columns.isEmpty else { return }
            // Prefer task-matching fields, then key evidence and finally a few shape hints.
            let scores = columns.map { hint in
                var score = hint.key == nil ? 0 : 5
                for term in terms { score += DatabaseAIDiscoveryTerms.score(hint.name, term: term) }
                return score
            }
            let ordered = columns.indices.sorted { scores[$0] == scores[$1] ? $0 < $1 : scores[$0] > scores[$1] }
            result[table.id] = ordered.prefix(4).map { columns[$0] }
        }
        return .init(tables: candidates, limited: limited || next != nil, inspected: tables.count, nextPage: next, hints: clues)
    }
}
