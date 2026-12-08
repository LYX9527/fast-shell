import Dispatch
import Foundation
import WorkbenchCore

/// One ordered JDBC session on a shared worker. Cancellation retires only this session.
public actor JDBCSession: ObjectTreeSession, QuerySession, ObjectDetailSession, OperationPreviewSession {
    private let queue = DispatchSerialQueue(label: "com.fastshell.workbench.jdbc-session", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private var transport: JDBCTransport
    private let treeSessionID = UUID()

    init(_ launch: JDBCLaunch) { transport = JDBCTransport(launch) }

    func open(_ profile: JDBCConnection, password: String) throws {
        guard transport.closed, transport.engine == profile.engine, password.utf8.count <= 4096, !password.utf8.contains(0) else {
            throw JDBCError(localizing: "连接参数无效。")
        }
        try Task.checkCancellation()
        var payload = JDBCWire()
        payload.text(profile.host)
        payload.integer(profile.port)
        payload.text(profile.engine == .sqlite ? URL(fileURLWithPath: profile.database).resolvingSymlinksInPath().path : profile.database)
        payload.text(profile.user)
        payload.text(password)
        payload.integer(UInt8(profile.tls.rawValue))
        if let trustedCA = profile.trustedCA {
            guard profile.engine.acceptsCustomCA, profile.tls == .verify, (1...JDBCConnection.maximumCABytes).contains(trustedCA.count) else {
                throw JDBCError(localizing: "自定义 CA 仅与证书验证模式一起使用。")
            }
            payload.integer(UInt32(trustedCA.count))
            payload.data.append(trustedCA)
        }
        try transport.start()
        do { _ = try transport.exchange(1, payload, seconds: 16) }
        catch { close(); throw error }
    }

    private func definition(of object: UInt32) throws -> JDBCDDL {
        var body = JDBCWire()
        body.integer(object)
        body.integer(UInt8(1)) // Preserve snapshots when inspecting read-only metadata.
        var wire = try transport.exchange(8, body)
        let result = try JDBCDDL(approximate: wire.boolean(), truncated: wire.boolean(), text: wire.text())
        try wire.end()
        return result
    }

    private func columns(of object: UInt32) throws -> TabularResult {
        var input = JDBCWire()
        input.integer(object)
        input.integer(UInt8(1)) // Metadata only: keep existing grid edit snapshots.
        return try decode(transport.exchange(3, input))
    }

    public func completionColumns(of object: UInt32) throws -> [String] {
        try columns(of: object).rows.compactMap { $0.first }.filter { $0.kind == .text && !$0.value.isEmpty }.map(\.value)
    }

    public func mysqlAISchema(of object: UInt32) throws -> JDBCMySQLAISchema {
        guard transport.engine == .mysql else { throw JDBCWire.invalid }
        var input = JDBCWire()
        input.integer(object)
        var wire = try transport.exchange(18, input, seconds: 8)
        func name() throws -> String {
            let text = try wire.text(atMost: 128)
            guard !text.isEmpty, !text.utf8.contains(0) else { throw JDBCWire.invalid }
            return text
        }
        func isLowerASCII(_ byte: UInt8) -> Bool { (97...122).contains(byte) }
        func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
            isLowerASCII(byte) || (65...90).contains(byte) || (48...57).contains(byte)
        }
        let columnCount = try wire.count(atMost: 80)
        guard columnCount > 0 else { throw JDBCWire.invalid }
        var columns: [JDBCMySQLAISchema.Column] = []
        var seenColumns: Set<Data> = []
        var positions: Set<Int> = []
        for _ in 0..<columnCount {
            let label = try name(), numeric = try wire.boolean(), position = try wire.count(atMost: 80)
            let type = try wire.text(atMost: 32), comment = try wire.text(atMost: 512)
            guard let first = type.utf8.first, isLowerASCII(first),
                  type.utf8.dropFirst().allSatisfy({ isLowerASCII($0) || (48...57).contains($0) || $0 == 95 }),
                  !comment.unicodeScalars.contains(where: {
                      switch $0.properties.generalCategory {
                      case .control, .format, .lineSeparator, .paragraphSeparator: true
                      default: false
                      }
                  }),
                  seenColumns.insert(Data(label.utf8)).inserted,
                  position == 0 || positions.insert(position).inserted else { throw JDBCWire.invalid }
            let statusCount = try wire.count(atMost: 16)
            var declaredStatusValues: [String] = []
            if statusCount > 0 {
                let suffixStart = label.utf8.lastIndex(of: 95).map { label.utf8.index(after: $0) } ?? label.utf8.startIndex
                let suffix = String(decoding: label.utf8[suffixStart...], as: UTF8.self).lowercased()
                guard type == "enum", !numeric, suffix == "status" || suffix == "state" else { throw JDBCWire.invalid }
                var seenValues: Set<String> = []
                for _ in 0..<statusCount {
                    let value = try wire.text(atMost: 32)
                    guard let first = value.utf8.first, isASCIIAlphanumeric(first),
                          value.utf8.dropFirst().allSatisfy({ isASCIIAlphanumeric($0) || $0 == 95 || $0 == 45 }),
                          seenValues.insert(value).inserted else { throw JDBCWire.invalid }
                    declaredStatusValues.append(value)
                }
            }
            columns.append(.init(name: label, numeric: numeric, primaryPosition: position, type: type, comment: comment,
                                 declaredStatusValues: declaredStatusValues))
        }
        let primaryArity = try wire.count(atMost: 80)
        guard positions.allSatisfy({ $0 <= primaryArity }) else { throw JDBCWire.invalid }
        var keys: [JDBCMySQLAISchema.ForeignKey] = []
        for _ in 0..<(try wire.count(atMost: 32)) {
            let target = try name(), count = try wire.count(atMost: 6)
            guard count > 0 else { throw JDBCWire.invalid }
            var pairs: [JDBCMySQLAISchema.ForeignKey.Pair] = []
            var sources: Set<Data> = [], targets: Set<Data> = []
            for _ in 0..<count {
                let from = try name(), to = try name()
                let fromBytes = Data(from.utf8)
                guard seenColumns.contains(fromBytes), sources.insert(fromBytes).inserted,
                      targets.insert(Data(to.utf8)).inserted else { throw JDBCWire.invalid }
                pairs.append(.init(sourceColumn: from, referencedColumn: to))
            }
            keys.append(.init(referencedTable: target, pairs: pairs))
        }
        try wire.end()
        return .init(columns: columns, primaryArity: primaryArity, foreignKeys: keys)
    }

    public func mysqlAIDiscovery(tables: [UInt32], terms: [String]) throws -> JDBCMySQLAIDiscovery {
        guard transport.engine == .mysql, tables.count <= 12, terms.count <= 8,
              terms.allSatisfy({ (1...60).contains($0.utf8.count) && !$0.utf8.contains(0) }) else { throw JDBCWire.invalid }
        var input = JDBCWire()
        input.integer(UInt8(tables.count))
        for table in tables { input.integer(table) }
        input.integer(UInt8(terms.count))
        for term in terms { input.text(term) }
        var wire = try transport.exchange(19, input, seconds: 6)
        let limited = try wire.boolean()
        var columns: [JDBCMySQLAIDiscovery.ColumnHint] = []
        for _ in 0..<(try wire.count(atMost: 352)) {
            let table = try wire.text(atMost: 128), column = try wire.text(atMost: 128), type = try wire.text(atMost: 32)
            let key: UInt8 = try wire.integer()
            guard !table.isEmpty, !column.isEmpty, !type.isEmpty, key <= 2 else { throw JDBCWire.invalid }
            columns.append(.init(table: table, column: column, type: type, key: key))
        }
        try wire.end()
        return .init(columns: columns, limited: limited)
    }

    /// A nil row limit asks MySQL for a time-bounded whole-table aggregate, without returning individual rows.
    public func mysqlAISample(of object: UInt32, columns: [String], rowLimit: Int?) throws -> JDBCMySQLAISample {
        guard transport.engine == .mysql, (1...80).contains(columns.count), rowLimit.map({ (1...4096).contains($0) }) != false,
              Set(columns.map { Data($0.utf8) }).count == columns.count,
              columns.allSatisfy({ (1...128).contains($0.utf8.count) && !$0.utf8.contains(0) }) else { throw JDBCWire.invalid }
        var input = JDBCWire()
        input.integer(object)
        input.integer(UInt16(rowLimit ?? 0))
        input.integer(UInt8(columns.count))
        for column in columns { input.text(column) }
        var wire = try transport.exchange(21, input, seconds: 5)
        func counter(_ wire: inout JDBCWire) throws -> Int {
            let value: UInt64 = try wire.integer()
            guard let count = Int(exactly: value) else { throw JDBCWire.invalid }
            return count
        }
        let rows = try counter(&wire), hasMore = try wire.boolean(), count = Int(try wire.integer() as UInt8)
        guard rowLimit.map({ rows <= $0 }) != false, !hasMore || rows == rowLimit,
              count <= columns.count, count != 0 || rows == 0 else { throw JDBCWire.invalid }
        var summaries: [JDBCMySQLAISample.Column] = []
        var indices = Set<Int>()
        for _ in 0..<count {
            let index = Int(try wire.integer() as UInt8), nulls = try counter(&wire)
            let distinct = try counter(&wire), signs: UInt8 = try wire.integer()
            guard columns.indices.contains(index), indices.insert(index).inserted, nulls <= rows, distinct <= rows - nulls,
                  (distinct == 0) == (nulls == rows), signs <= 7, signs.nonzeroBitCount <= distinct else { throw JDBCWire.invalid }
            summaries.append(.init(index: index, nulls: nulls, distinct: distinct, numericSigns: signs))
        }
        try wire.end()
        return .init(rows: rows, hasMore: hasMore, columns: summaries)
    }

    public func executeQuery(_ sql: String) throws -> TabularResult {
        guard !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, sql.utf8.count <= 65536, !sql.utf8.contains(0) else {
            throw JDBCError(localizing: "请输入 SQL（最多 64 KiB）。")
        }
        var input = JDBCWire()
        input.text(sql)
        return try decode(transport.exchange(5, input))
    }

    public func browse(_ object: UInt32, _ options: JDBCTableRequest) throws -> JDBCTablePage {
        guard (0...1_000_000).contains(options.offset), (1...200).contains(options.size),
              options.filters.count <= 16, options.sorts.count <= 8,
              options.filters.allSatisfy({ (0..<128).contains($0.column) && validTableValue($0.value) && validTableValue($0.upperValue) }),
              options.sorts.allSatisfy({ (0..<128).contains($0.column) }) else { throw JDBCError(localizing: "筛选、排序或分页参数无效。") }
        var request = JDBCWire()
        request.integer(object)
        request.integer(UInt32(options.offset))
        request.integer(UInt32(options.size))
        request.integer(options.matchAny ? UInt8(1) : UInt8(0))
        request.integer(UInt32(options.filters.count))
        for item in options.filters {
            request.integer(UInt32(item.column))
            request.integer(item.operation.rawValue)
            request.text(item.value)
            request.text(item.upperValue)
        }
        request.integer(UInt32(options.sorts.count))
        for item in options.sorts {
            request.integer(UInt32(item.column))
            request.integer(item.ascending ? UInt8(1) : UInt8(0))
        }
        request.integer(UInt8(1)) // Exact prepared statement used for this page.
        request.integer(UInt8(1)) // Per-cell edit flags, not guesses based on display text.
        request.integer(UInt8(1)) // Row insertion and snapshot deletion capabilities.
        var reply = try transport.exchange(9, request)
        let snapshot: UInt32 = try reply.integer()
        let count = try reply.count(atMost: 128)
        var editable: [Bool] = []
        for _ in 0..<count { editable.append(try reply.boolean()) }
        let sql = try reply.text()
        let maskRows = try reply.count(atMost: options.size)
        guard snapshot == 0 ? count == 0 && maskRows == 0 : count > 0 && maskRows > 0 else { throw JDBCWire.invalid }
        var editableCells: [Bool] = []
        editableCells.reserveCapacity(maskRows * count)
        for _ in 0..<(maskRows * count) { editableCells.append(try reply.boolean()) }
        let insertCapable = try reply.boolean()
        let insertCount = try reply.count(atMost: 128)
        guard insertCapable == (insertCount > 0) else { throw JDBCWire.invalid }
        var insertColumns: [JDBCInsertColumn] = []
        for _ in 0..<insertCount {
            let raw: UInt8 = try reply.integer()
            guard (1...7).contains(raw) else { throw JDBCWire.invalid }
            insertColumns.append(.init(rawValue: raw))
        }
        let deleteCount = try reply.count(atMost: options.size)
        var deletableRows: [Bool] = []
        for _ in 0..<deleteCount { deletableRows.append(try reply.boolean()) }
        let result = try decode(reply)
        guard snapshot == 0 || (count == result.columns.count && maskRows == result.rows.count),
              insertCount == 0 || insertCount == result.columns.count,
              deleteCount == 0 || (snapshot != 0 && deleteCount == result.rows.count) else { throw JDBCWire.invalid }
        return JDBCTablePage(snapshot: snapshot, editable: editable, editableCells: editableCells,
                             insertColumns: insertColumns, deletableRows: deletableRows, sql: sql, result: result)
    }

    private func planInsert(object: UInt32, values: [JDBCInsertValue]) throws -> String {
        try mutationPlan(12, payload: insertPayload(object: object, values: values))
    }

    private func applyInsert(object: UInt32, values: [JDBCInsertValue]) throws {
        try applyMutation(13, payload: insertPayload(object: object, values: values), expected: 1)
    }

    private func planDelete(snapshot: UInt32, rows: [Int]) throws -> String {
        try mutationPlan(14, payload: deletePayload(snapshot: snapshot, rows: rows), seconds: 25 + 0.3 * Double(rows.count))
    }

    private func applyDelete(snapshot: UInt32, rows: [Int]) throws {
        // Revalidating every row can require several round trips per row over a remote connection.
        try applyMutation(15, payload: deletePayload(snapshot: snapshot, rows: rows), expected: rows.count,
                          seconds: 25 + 0.7 * Double(rows.count))
    }

    private func mutationPlan(_ op: UInt8, payload: JDBCWire, seconds: Double = 25) throws -> String {
        var reply = try transport.exchange(op, payload, seconds: seconds)
        let sql = try reply.text()
        try reply.end()
        return sql
    }

    private func applyMutation(_ op: UInt8, payload: JDBCWire, expected: Int, seconds: Double = 25) throws {
        var reply = try transport.exchange(op, payload, seconds: seconds)
        let count: Int64 = try reply.integer()
        try reply.end()
        guard count == Int64(expected) else { throw JDBCError(localizing: "无法确认写入结果。请刷新数据后核对，不要重复提交。") }
    }

    private func insertPayload(object: UInt32, values: [JDBCInsertValue]) throws -> JDBCWire {
        guard values.count <= 128, Set(values.map(\.column)).count == values.count,
              values.allSatisfy({ (0..<128).contains($0.column) && validTableValue($0.value ?? "") }),
              values.reduce(0, { $0 + ($1.value?.utf8.count ?? 0) }) <= 240 * 1024 else {
            throw JDBCError(localizing: "新增数据超出大小上限。每个字段最多 4096 字节。")
        }
        var input = JDBCWire()
        input.integer(object)
        input.integer(UInt32(values.count))
        for item in values {
            input.integer(UInt32(item.column))
            input.integer(item.value == nil ? UInt8(1) : UInt8(0))
            if let value = item.value { input.text(value) }
        }
        return input
    }

    private func deletePayload(snapshot: UInt32, rows: [Int]) throws -> JDBCWire {
        guard snapshot > 0, (1...200).contains(rows.count), Set(rows).count == rows.count,
              rows.allSatisfy({ (0..<200).contains($0) }) else { throw JDBCError(localizing: "请选择当前页内要删除的行。") }
        var input = JDBCWire()
        input.integer(snapshot)
        input.integer(UInt32(rows.count))
        for row in rows { input.integer(UInt32(row)) }
        return input
    }

    private func planEdit(snapshot: UInt32, row: Int, column: Int, value: String?) throws -> String {
        var result = try transport.exchange(10, tableEdit(snapshot: snapshot, row: row, column: column, value: value))
        let sql = try result.text()
        try result.end()
        return sql
    }

    private func applyEdit(snapshot: UInt32, row: Int, column: Int, value: String?) throws {
        var result = try transport.exchange(11, tableEdit(snapshot: snapshot, row: row, column: column, value: value))
        let updated: Int64 = try result.integer()
        try result.end()
        guard updated == 1 else { throw JDBCError(localizing: "未能确认恰好一行已更新。请刷新数据后核对。") }
    }

    private func validTableValue(_ value: String) -> Bool {
        value.utf8.count <= 4096 && !value.utf8.contains(0)
    }

    private func tableEdit(snapshot: UInt32, row: Int, column: Int, value: String?) throws -> JDBCWire {
        guard snapshot > 0, (0..<200).contains(row), (0..<128).contains(column) else {
            throw JDBCError(localizing: "单元格更新参数无效。")
        }
        guard (value?.utf8.count ?? 0) <= JDBCGridLimits.cellBytes else {
            throw JDBCError(localizing: "新值超过 4 MiB，未更新。")
        }
        var request = JDBCWire()
        request.integer(snapshot)
        request.integer(UInt32(row))
        request.integer(UInt32(column))
        request.integer(value == nil ? UInt8(1) : UInt8(0))
        request.text(value ?? "")
        return request
    }

    public var closed: Bool { transport.closed }
    public func close() { transport.close() }

    private func decode(_ wire: JDBCWire) throws -> TabularResult {
        var body = wire
        let truncated = try body.boolean()
        let updated: Int64 = try body.integer()
        var columns: [String] = []
        for _ in 0..<(try body.count(atMost: 128)) { columns.append(try body.text()) }
        var rows: [[TabularCell]] = []
        for _ in 0..<(try body.count(atMost: 500)) {
            var row: [TabularCell] = []
            for _ in columns {
                guard let kind = TabularCell.Kind(rawValue: try body.integer()) else { throw JDBCWire.invalid }
                let value = try body.text(atMost: JDBCGridLimits.cellBytes)
                guard (kind != .oversized && kind != .null) || value.isEmpty else { throw JDBCWire.invalid }
                row.append(.init(kind: kind, value: value))
            }
            rows.append(row)
        }
        try body.end()
        return .init(columns: columns, rows: rows, truncated: truncated, updates: updated)
    }
}


public enum JDBCTreeRequest: Equatable, Sendable { case catalogs, relations }

/// A single-use continuation for one captured catalog listing.
public struct JDBCTreeCursor: Sendable {
    fileprivate let session: UUID
    fileprivate let request: JDBCTreeRequest
    fileprivate let token: UInt64
}

public enum JDBCTreeItem: Sendable {
    case catalog(String)
    case relation(JDBCObject) // The worker handle in JDBCObject is only valid in the listing session.
}

public enum JDBCDetailRequest: Sendable {
    case columns(UInt32), definition(UInt32)
}

public enum JDBCDetail: Sendable {
    case columns(TabularResult), definition(JDBCDDL)
}

public enum JDBCOperation: ConnectorOperation {
    case edit(snapshot: UInt32, row: Int, column: Int, value: String?)
    case insert(object: UInt32, values: [JDBCInsertValue])
    case delete(snapshot: UInt32, rows: [Int])

    public var effect: ConnectorOperationEffect {
        switch self {
        case .edit, .insert: .modifies
        case .delete: .destructive
        }
    }
}

extension JDBCSession {
    public func listObjects(_ request: JDBCTreeRequest, after cursor: JDBCTreeCursor?) throws -> ConnectorPage<JDBCTreeItem, JDBCTreeCursor> {
        if let cursor, cursor.session != treeSessionID || cursor.request != request { throw JDBCWire.invalid }
        var input = JDBCWire()
        input.integer(cursor?.token ?? 0)
        var wire = try transport.exchange(request == .relations ? 16 : 17, input)
        let limited = try wire.boolean()
        let token: UInt64 = try wire.integer()
        let count = try wire.count(atMost: 1000)
        guard token == 0 || (!limited && count > 0 && token != cursor?.token) else { throw JDBCWire.invalid }
        var items: [JDBCTreeItem] = []
        items.reserveCapacity(count)
        for _ in 0..<count {
            switch request {
            case .catalogs:
                let name = try wire.text()
                guard !name.isEmpty, !name.utf8.contains(0) else { throw JDBCWire.invalid }
                items.append(.catalog(name))
            case .relations:
                items.append(.relation(try JDBCObject(id: wire.integer(), catalog: wire.text(), schema: wire.text(),
                                                       name: wire.text(), type: wire.text(), comment: wire.text())))
            }
        }
        try wire.end()
        let next = token == 0 ? nil : JDBCTreeCursor(session: treeSessionID, request: request, token: token)
        return .init(items: items, next: next, limited: limited)
    }

    public func readDetail(_ request: JDBCDetailRequest) throws -> JDBCDetail {
        switch request {
        case .columns(let object): .columns(try columns(of: object))
        case .definition(let object): .definition(try definition(of: object))
        }
    }

    public func previewOperation(_ operation: JDBCOperation) throws -> String {
        switch operation {
        case let .edit(snapshot, row, column, value): try planEdit(snapshot: snapshot, row: row, column: column, value: value)
        case let .insert(object, values): try planInsert(object: object, values: values)
        case let .delete(snapshot, rows): try planDelete(snapshot: snapshot, rows: rows)
        }
    }

    public func performOperation(_ operation: JDBCOperation) throws {
        switch operation {
        case let .edit(snapshot, row, column, value): try applyEdit(snapshot: snapshot, row: row, column: column, value: value)
        case let .insert(object, values): try applyInsert(object: object, values: values)
        case let .delete(snapshot, rows): try applyDelete(snapshot: snapshot, rows: rows)
        }
    }
}
