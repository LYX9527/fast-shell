import Foundation
import WorkbenchCore

public enum JDBCTreeRequest: Equatable, Sendable { case catalogs, relations }

public struct JDBCTreeCursor: Sendable {
    fileprivate let session: UUID
    fileprivate let request: JDBCTreeRequest
    fileprivate let token: UInt64
}

public enum JDBCTreeItem: Sendable {
    case catalog(String)
    case relation(JDBCObject)
}

public enum JDBCDetailRequest: Sendable {
    case columns(UInt32), definition(UInt32)
}

public enum JDBCDetail: Sendable {
    case columns(TabularResult), definition(JDBCDDL)
}

public enum JDBCOperation: ConnectorOperation {
    case edit(snapshot: UInt32, row: Int, column: Int, value: String?)
    case batchEdit(snapshot: UInt32, edits: [JDBCCellEdit])
    case insert(object: UInt32, values: [JDBCInsertValue])
    case batchInsert(object: UInt32, rows: [[JDBCInsertValue]])
    case delete(snapshot: UInt32, rows: [Int])

    public var effect: ConnectorOperationEffect {
        switch self {
        case .edit, .batchEdit, .insert, .batchInsert: .modifies
        case .delete: .destructive
        }
    }
}

extension JDBCSession {
    public func listObjects(_ request: JDBCTreeRequest, after cursor: JDBCTreeCursor?) throws -> ConnectorPage<JDBCTreeItem, JDBCTreeCursor> {
        if let cursor, cursor.session != treeSessionID || cursor.request != request { throw JDBCWire.invalid }

        switch backend {
        case .sqlite(let sqlite):
            if cursor == nil {
                switch request {
                case .catalogs:
                    localCatalogItems = []
                case .relations:
                    localCatalogItems = try sqlite.listRelations().map(JDBCTreeItem.relation)
                }
            }
            return pageLocalItems(request: request, after: cursor)

        case .clickHouse(let ch):
            if cursor == nil {
                switch request {
                case .catalogs:
                    localCatalogItems = try ch.listDatabases().map(JDBCTreeItem.catalog)
                case .relations:
                    localCatalogItems = try ch.listRelations().map(JDBCTreeItem.relation)
                }
            }
            return pageLocalItems(request: request, after: cursor)

        case .plugin(var transport):
            var input = JDBCWire()
            input.integer(cursor?.token ?? 0)
            var wire = try withTransport(&transport) { try $0.exchange(request == .relations ? 16 : 17, input) }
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
    }

    private func pageLocalItems(request: JDBCTreeRequest, after cursor: JDBCTreeCursor?) -> ConnectorPage<JDBCTreeItem, JDBCTreeCursor> {
        let start = Int(cursor?.token ?? 0)
        guard start <= localCatalogItems.count else { return .init(items: [], next: nil, limited: false) }
        let pageSize = 1000
        let end = min(start + pageSize, localCatalogItems.count)
        let slice = Array(localCatalogItems[start..<end])
        let next = end < localCatalogItems.count ? JDBCTreeCursor(session: treeSessionID, request: request, token: UInt64(end)) : nil
        return .init(items: slice, next: next, limited: false)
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
        case let .batchEdit(snapshot, edits): try planBatchEdit(snapshot: snapshot, edits: edits)
        case let .insert(object, values): try planInsert(object: object, values: values)
        case let .batchInsert(object, rows): try planBatchInsert(object: object, rows: rows)
        case let .delete(snapshot, rows): try planDelete(snapshot: snapshot, rows: rows)
        }
    }

    public func performOperation(_ operation: JDBCOperation) throws {
        switch operation {
        case let .edit(snapshot, row, column, value): try applyEdit(snapshot: snapshot, row: row, column: column, value: value)
        case let .batchEdit(snapshot, edits): try applyBatchEdit(snapshot: snapshot, edits: edits)
        case let .insert(object, values): try applyInsert(object: object, values: values)
        case let .batchInsert(object, rows): try applyBatchInsert(object: object, rows: rows)
        case let .delete(snapshot, rows): try applyDelete(snapshot: snapshot, rows: rows)
        }
    }
}

extension JDBCSession {
    private func planInsert(object: UInt32, values: [JDBCInsertValue]) throws -> String {
        _ = try insertPayload(object: object, values: values)
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.previewInsert(object: object, values: values)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持表格内直接插入行，请通过 SQL 编辑器执行 INSERT。")
        case .plugin:
            return try mutationPlan(12, payload: insertPayload(object: object, values: values))
        }
    }

    private func applyInsert(object: UInt32, values: [JDBCInsertValue]) throws {
        _ = try insertPayload(object: object, values: values)
        switch backend {
        case .sqlite(let sqlite):
            try sqlite.applyInsert(object: object, values: values)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持表格内直接插入行。")
        case .plugin:
            try applyMutation(13, payload: insertPayload(object: object, values: values), expected: 1)
        }
    }

    private func planDelete(snapshot: UInt32, rows: [Int]) throws -> String {
        _ = try deletePayload(snapshot: snapshot, rows: rows)
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.previewDelete(snapshot: snapshot, rows: rows)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持表格内直接删除行。")
        case .plugin:
            return try mutationPlan(14, payload: deletePayload(snapshot: snapshot, rows: rows), seconds: 25 + 0.3 * Double(rows.count))
        }
    }

    private func applyDelete(snapshot: UInt32, rows: [Int]) throws {
        _ = try deletePayload(snapshot: snapshot, rows: rows)
        switch backend {
        case .sqlite(let sqlite):
            try sqlite.applyDelete(snapshot: snapshot, rows: rows)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持表格内直接删除行。")
        case .plugin:
            try applyMutation(15, payload: deletePayload(snapshot: snapshot, rows: rows), expected: rows.count,
                              seconds: 25 + 0.7 * Double(rows.count))
        }
    }

    private func planEdit(snapshot: UInt32, row: Int, column: Int, value: String?) throws -> String {
        _ = try tableEdit(snapshot: snapshot, row: row, column: column, value: value)
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.previewEdit(snapshot: snapshot, row: row, column: column, value: value)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持单元格直接修改。")
        case .plugin(var transport):
            var result = try withTransport(&transport) {
                try $0.exchange(10, tableEdit(snapshot: snapshot, row: row, column: column, value: value))
            }
            let sql = try result.text()
            try result.end()
            return sql
        }
    }

    private func applyEdit(snapshot: UInt32, row: Int, column: Int, value: String?) throws {
        _ = try tableEdit(snapshot: snapshot, row: row, column: column, value: value)
        switch backend {
        case .sqlite(let sqlite):
            try sqlite.applyEdit(snapshot: snapshot, row: row, column: column, value: value)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持单元格直接修改。")
        case .plugin(var transport):
            var result = try withTransport(&transport) {
                try $0.exchange(11, tableEdit(snapshot: snapshot, row: row, column: column, value: value))
            }
            let updated: Int64 = try result.integer()
            try result.end()
            guard updated == 1 else { throw JDBCError(localizing: "未能确认恰好一行已更新。请刷新数据后核对。") }
        }
    }

    private func planBatchEdit(snapshot: UInt32, edits: [JDBCCellEdit]) throws -> String {
        let payload = try batchEditPayload(snapshot: snapshot, edits: edits)
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.previewBatchEdit(snapshot: snapshot, edits: edits)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持单元格直接修改。")
        case .plugin:
            return try mutationPlan(23, payload: payload, seconds: 30 + 0.05 * Double(edits.count))
        }
    }

    private func applyBatchEdit(snapshot: UInt32, edits: [JDBCCellEdit]) throws {
        let payload = try batchEditPayload(snapshot: snapshot, edits: edits)
        switch backend {
        case .sqlite(let sqlite):
            try sqlite.applyBatchEdit(snapshot: snapshot, edits: edits)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持单元格直接修改。")
        case .plugin:
            try applyMutation(24, payload: payload, expected: edits.count, seconds: 45 + 0.05 * Double(edits.count))
        }
    }

    private func planBatchInsert(object: UInt32, rows: [[JDBCInsertValue]]) throws -> String {
        let payload = try batchInsertPayload(object: object, rows: rows)
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.previewBatchInsert(object: object, rows: rows)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持表格内直接插入行，请通过 SQL 编辑器执行 INSERT。")
        case .plugin:
            return try mutationPlan(25, payload: payload, seconds: 30 + 0.05 * Double(rows.count))
        }
    }

    private func applyBatchInsert(object: UInt32, rows: [[JDBCInsertValue]]) throws {
        let payload = try batchInsertPayload(object: object, rows: rows)
        switch backend {
        case .sqlite(let sqlite):
            try sqlite.applyBatchInsert(object: object, rows: rows)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持表格内直接插入行。")
        case .plugin:
            try applyMutation(26, payload: payload, expected: rows.count, seconds: 45 + 0.08 * Double(rows.count))
        }
    }

    private func mutationPlan(_ op: UInt8, payload: JDBCWire, seconds: Double = 25) throws -> String {
        guard case .plugin(var transport) = backend else { throw JDBCWire.invalid }
        var reply = try withTransport(&transport) { try $0.exchange(op, payload, seconds: seconds) }
        let sql = try reply.text()
        try reply.end()
        return sql
    }

    private func applyMutation(_ op: UInt8, payload: JDBCWire, expected: Int, seconds: Double = 25) throws {
        guard case .plugin(var transport) = backend else { throw JDBCWire.invalid }
        var reply = try withTransport(&transport) { try $0.exchange(op, payload, seconds: seconds) }
        let count: Int64 = try reply.integer()
        try reply.end()
        guard count == Int64(expected) else { throw JDBCError(localizing: "无法确认写入结果。请刷新数据后核对，不要重复提交。") }
    }

    private func insertPayload(object: UInt32, values: [JDBCInsertValue]) throws -> JDBCWire {
        guard values.count <= 128, Set(values.map(\.column)).count == values.count,
              values.allSatisfy({ (0..<128).contains($0.column) && validInsertCellValue($0.value ?? "") }),
              values.reduce(0, { $0 + ($1.value?.utf8.count ?? 0) }) <= JDBCGridLimits.cellBytes else {
            throw JDBCError(localizing: "新增数据超出大小上限。")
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

    private func validInsertCellValue(_ value: String) -> Bool {
        value.utf8.count <= JDBCGridLimits.cellBytes
    }

    private func validBatchCellValue(_ value: String) -> Bool {
        value.utf8.count <= 4 * 1024 * 1024 && !value.utf8.contains(0)
    }

    private func batchEditPayload(snapshot: UInt32, edits: [JDBCCellEdit]) throws -> JDBCWire {
        guard snapshot > 0, (1...1000).contains(edits.count) else {
            throw JDBCError(localizing: "单元格更新参数无效。")
        }
        var totalBytes = 8
        var input = JDBCWire()
        input.integer(snapshot)
        input.integer(UInt32(edits.count))
        for item in edits {
            guard (0..<200).contains(item.row), (0..<128).contains(item.column),
                  validBatchCellValue(item.value ?? "") else {
                throw JDBCError(localizing: "单元格更新参数无效。")
            }
            let text = item.value ?? ""
            totalBytes += 13 + text.utf8.count
            guard totalBytes <= JDBCGridLimits.cellBytes else {
                throw JDBCError(localizing: "新值超过 4 MiB，未更新。")
            }
            input.integer(UInt32(item.row))
            input.integer(UInt32(item.column))
            input.integer(item.value == nil ? UInt8(1) : UInt8(0))
            input.text(text)
        }
        return input
    }

    private func batchInsertPayload(object: UInt32, rows: [[JDBCInsertValue]]) throws -> JDBCWire {
        guard (1...500).contains(rows.count) else {
            throw JDBCError(localizing: "单次最多粘贴新增 500 行。")
        }
        var totalBytes = 8
        var input = JDBCWire()
        input.integer(object)
        input.integer(UInt32(rows.count))
        for values in rows {
            guard values.count <= 128, Set(values.map(\.column)).count == values.count,
                  values.allSatisfy({ (0..<128).contains($0.column) && validBatchCellValue($0.value ?? "") }) else {
                throw JDBCError(localizing: "新增数据超出大小上限。每个字段最多 64 KiB。")
            }
            input.integer(UInt32(values.count))
            totalBytes += 4
            for item in values {
                totalBytes += 5 + (item.value?.utf8.count ?? 0)
                guard totalBytes <= JDBCGridLimits.cellBytes else {
                    throw JDBCError(localizing: "新增数据超出大小上限。单批最多 4 MiB。")
                }
                input.integer(UInt32(item.column))
                input.integer(item.value == nil ? UInt8(1) : UInt8(0))
                if let value = item.value { input.text(value) }
            }
        }
        return input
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

}
