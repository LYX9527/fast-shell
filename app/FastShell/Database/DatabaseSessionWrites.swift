import Foundation
import WorkbenchConnectors

/// Worker-level writes. The session model owns draft state, invalidation, and worker selection.
@MainActor
enum DatabaseSessionWrites {
    struct SchemaFailure: Error {
        let underlying: any Error
        let submitted: Bool
        let stale: Bool

        var requiresRefresh: Bool { submitted || stale }

        var cause: any Error {
            guard submitted else { return underlying }
            let detail = (underlying as? JDBCError)?.workbenchDescription() ?? WorkbenchLocalization.string("执行失败。")
            return JDBCError(localizing: "未能确认表结构变更，请刷新后核对，不要直接重试。\(detail)")
        }
    }

    /// This executor belongs to the schema change, never to the query tab.
    static func applySchema(_ schema: DatabaseSchema, column: DatabaseSchema.Column, statements: [String],
                            key: JDBCRelationIdentity, using executor: JDBCSession) async throws(SchemaFailure) {
        var submitted = false
        var stale = false
        do {
            if schema.dialect == .postgres {
                _ = try await executor.executeQuery("BEGIN")
                _ = try await executor.executeQuery("LOCK TABLE \(schema.relation) IN ACCESS EXCLUSIVE MODE")
            } else {
                // Non-strict MySQL can silently truncate data when changing a column type.
                _ = try await executor.executeQuery("""
                    SET SESSION sql_mode = IF(FIND_IN_SET('STRICT_ALL_TABLES', @@SESSION.sql_mode) > 0,
                        @@SESSION.sql_mode, CONCAT_WS(',', NULLIF(@@SESSION.sql_mode, ''), 'STRICT_ALL_TABLES'))
                    """)
                do { _ = try await executor.executeQuery("LOCK TABLES \(schema.relation) WRITE") }
                catch { throw JDBCError(localizing: "无法锁定目标表。结构编辑需要 LOCK TABLES 权限，请核对权限和连接状态。") }
            }
            guard let live = try await findRelation(key, on: executor) else {
                throw JDBCError(localizing: "目标表已不可用，请刷新对象后重试。")
            }
            let current = try await executor.definition(of: live.id)
            guard !current.truncated, schema.matches(current.text) else {
                stale = true
                throw JDBCError(localizing: "表结构已变化。请在左侧刷新对象，再重新编辑字段。")
            }
            if schema.dialect == .postgres, let original = schema.original,
               !original.comment.utf8.elementsEqual(column.comment.utf8) {
                let fields = try await executor.columns(of: live.id)
                let row = fields.rows.first { $0.first?.value.utf8.elementsEqual(original.name.utf8) == true }
                guard let row, row.count > 4, row[4].kind != .oversized,
                      row[4].value.utf8.elementsEqual(original.comment.utf8) else {
                    stale = true
                    throw JDBCError(localizing: "字段备注已变化。请刷新对象后重新编辑。")
                }
            }
            try Task.checkCancellation()
            submitted = true
            for sql in statements { _ = try await executor.executeQuery(sql) }
            if schema.dialect == .postgres { _ = try await executor.executeQuery("COMMIT") }
        } catch {
            await executor.close() // An uncommitted PostgreSQL transaction rolls back on close.
            throw SchemaFailure(underlying: error, submitted: submitted, stale: stale)
        }
        await executor.close()
    }

    private static func findRelation(_ key: JDBCRelationIdentity, on worker: JDBCSession) async throws -> JDBCObject? {
        var cursor: JDBCTreeCursor?
        repeat {
            try Task.checkCancellation()
            let page = try await worker.objects(after: cursor)
            if let item = page.items.first(where: { $0.identity == key }) { return item }
            cursor = page.next
        } while cursor != nil
        return nil
    }

    struct RowResult {
        let statement: String?
        let confirmation: String
        let deleting: Bool
    }

    static func writeRows(_ action: DatabaseRowDraft.Action, object: UInt32, apply: Bool,
                          using worker: JDBCSession) async throws -> RowResult {
        let statement: String?
        let confirmation: String
        let deleting: Bool
        switch action {
        case let .insert(fields):
            let values = fields.enumerated().compactMap { index, field -> JDBCInsertValue? in
                guard field.mode != .databaseDefault else { return nil }
                return JDBCInsertValue(column: index, value: field.mode == .null ? nil : field.value)
            }
            if apply {
                try await worker.performOperation(.insert(object: object, values: values))
                statement = nil
            } else { statement = try await worker.previewOperation(.insert(object: object, values: values)) }
            confirmation = WorkbenchLocalization.string("已新增 1 行。")
            deleting = false
        case let .delete(snapshot, rows):
            if apply {
                try await worker.performOperation(.delete(snapshot: snapshot, rows: rows))
                statement = nil
            } else { statement = try await worker.previewOperation(.delete(snapshot: snapshot, rows: rows)) }
            confirmation = WorkbenchLocalization.string("已删除 \(rows.count) 行。")
            deleting = true
        }
        return RowResult(statement: statement, confirmation: confirmation, deleting: deleting)
    }
}
