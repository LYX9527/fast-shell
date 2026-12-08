import Foundation
import SQLite3
import WorkbenchCore

/// A dedicated SQLite lane: the URL comes only from the live profile. Every operation uses a
/// short read transaction, with the same file identity and schema cookie across the task.
actor DatabaseAISQLite {
    struct Source: Equatable, Sendable {
        let path: String
        fileprivate let identity: FileIdentity

        init(path: String) throws {
            // Foundation URLs can still display /var instead of /private/var on macOS.
            guard path.hasPrefix("/"), !path.utf8.contains(0), let resolved = realpath(path, nil) else {
                throw DatabaseAIError.readOnlyUnavailable
            }
            defer { free(resolved) }
            guard let canonical = String(validatingCString: resolved) else { throw DatabaseAIError.readOnlyUnavailable }
            self.path = canonical
            self.identity = try Self.fileIdentity(canonical)
        }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity && lhs.path.utf8.elementsEqual(rhs.path.utf8) }

        fileprivate func verify() throws {
            guard (try? Self.fileIdentity(path)) == identity else { throw DatabaseAIError.scopeChanged }
        }

        private static func fileIdentity(_ path: String) throws -> FileIdentity {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  let device = attrs[.systemNumber] as? NSNumber, let inode = attrs[.systemFileNumber] as? NSNumber else {
                throw DatabaseAIError.readOnlyUnavailable
            }
            return .init(device: device.uint64Value, inode: inode.uint64Value)
        }
    }

    private let source: Source
    private var schemaVersion: Int64?
    private var tables: [DatabaseAITable]?
    private var catalogLimited = false
    private var closed = false

    init(source: Source) { self.source = source }

    nonisolated func access() -> DatabaseAIAccess {
        .init(catalog: { try await self.search($0, table: $1, page: $2, includeComments: $3) }, describe: { try await self.describe($0) },
              query: { try await self.query($0) }, close: { await self.close() },
              browse: { try await self.browse($0, offset: $1) })
    }

    private func close() { closed = true; tables = nil }

    fileprivate struct FileIdentity: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
    }
    private final class Operation {
        let deadline: ContinuousClock.Instant
        var allowedReads: [Data: Set<Data>]? // nil for fixed, app-owned infrastructure statements
        init(seconds: Int) { deadline = .now + .seconds(seconds) }
        var expired: Bool { ContinuousClock.now >= deadline }
        var stopped: Bool { Task.isCancelled || expired }
        func check() throws {
            try Task.checkCancellation()
            if expired { throw DatabaseAIError.queryDeadline }
        }
    }

    private func inSnapshot<T>(seconds: Int, _ work: (OpaquePointer, Operation) throws -> T) throws -> T {
        guard !closed else { throw DatabaseAIError.scopeChanged }
        let op = Operation(seconds: seconds)
        try op.check()
        try source.verify()
        var pointer: OpaquePointer?
        let status = sqlite3_open_v2(source.path, &pointer, SQLITE_OPEN_READONLY | SQLITE_OPEN_PRIVATECACHE | SQLITE_OPEN_NOFOLLOW, nil)
        defer { if let pointer { sqlite3_close(pointer) } }
        guard status == SQLITE_OK, let db = pointer, sqlite3_db_readonly(db, "main") == 1 else { throw DatabaseAIError.readOnlyUnavailable }
        try source.verify()
        sqlite3_busy_timeout(db, 150)
        sqlite3_limit(db, SQLITE_LIMIT_ATTACHED, 0)
        sqlite3_limit(db, SQLITE_LIMIT_SQL_LENGTH, 8192)
        sqlite3_limit(db, SQLITE_LIMIT_EXPR_DEPTH, 40)
        sqlite3_limit(db, SQLITE_LIMIT_COMPOUND_SELECT, 1)
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 2 * 1024 * 1024)
        let context = Unmanaged.passUnretained(op).toOpaque()
        sqlite3_progress_handler(db, 1024, { context in
            guard let context else { return 1 }
            return Unmanaged<Operation>.fromOpaque(context).takeUnretainedValue().stopped ? 1 : 0
        }, context)
        defer { sqlite3_progress_handler(db, 0, nil, nil) }
        guard sqlite3_exec(db, "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON; PRAGMA temp_store=MEMORY; BEGIN DEFERRED", nil, nil, nil) == SQLITE_OK,
              try Self.integer(db, "PRAGMA query_only", op) == 1,
              try Self.integer(db, "PRAGMA trusted_schema", op) == 0 else {
            try op.check(); throw DatabaseAIError.readOnlyUnavailable
        }
        let schema = try Self.integer(db, "PRAGMA main.schema_version", op)
        if let schemaVersion, schemaVersion != schema { throw DatabaseAIError.scopeChanged }
        // The transactions do not stay open during model requests.
        let result = try work(db, op)
        try op.check()
        try source.verify()
        schemaVersion = schema
        return result
    }

    private func search(_ terms: [String], table: String?, page: Int, includeComments: Bool) throws -> DatabaseAICatalogPage {
        try loadTables()
        return DatabaseAIAccess.page(tables ?? [], terms: terms, exactTable: table, page: page,
                                     includeComments: includeComments, limited: catalogLimited)
    }

    private func browse(_ term: String, offset: Int) throws -> DatabaseAIBrowsePage {
        try loadTables()
        return .page(tables ?? [], matching: term, offset: offset, limited: catalogLimited)
    }

    private func loadTables() throws {
        try Task.checkCancellation()
        guard !closed else { throw DatabaseAIError.scopeChanged }
        if tables == nil {
            let (found, limited) = try inSnapshot(seconds: 2) { db, op in
                try Self.rows(db, "PRAGMA main.table_list", op) { statement in
                    var found: [DatabaseAITable] = []
                    var visited = 0
                    while try Self.next(statement, op) {
                        visited += 1
                        if visited > 512 { return (found, true) }
                        guard Self.text(statement, 0, max: 16) == "main", Self.text(statement, 2, max: 16) == "table",
                              let name = Self.text(statement, 1, max: 128), DatabaseAITable.acceptsName(name),
                              !name.lowercased().hasPrefix("sqlite_") else { continue }
                        found.append(.init(id: found.count, namespace: "main", name: name))
                    }
                    return (found, false)
                }
            }
            tables = found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            catalogLimited = limited
        }
    }

    private func describe(_ table: DatabaseAITable) throws -> DatabaseAITableShape {
        guard tables?.contains(table) == true else { throw DatabaseAIError.scopeChanged }
        return try inSnapshot(seconds: 2) { db, op in
            // Names originate only from catalog, not the model. Delimit in the SQLite dialect.
            let name = DatabaseSQLDialect.sqlite.quote(table.name)
            let columns = try Self.rows(db, "PRAGMA main.table_xinfo(\(name))", op) { statement in
                var columns: [DatabaseAIColumn] = []
                var visited = 0
                while try Self.next(statement, op) {
                    visited += 1
                    if visited > 80 { throw DatabaseAIError.budget }
                    // Skip hidden and generated columns: expressions are neither disclosed nor evaluated.
                    guard sqlite3_column_int(statement, 6) == 0, let column = Self.text(statement, 1, max: 128),
                          DatabaseAITable.acceptsName(column) else { continue }
                    let type = Self.text(statement, 2, max: 64)?.uppercased() ?? ""
                    let numeric = type.contains("INT") || (!type.contains("CHAR") && !type.contains("TEXT") && !type.contains("CLOB") &&
                        ["REAL", "FLOA", "DOUB", "NUMERIC", "DECIMAL"].contains { type.contains($0) })
                    columns.append(.init(id: columns.count, name: column, numeric: numeric,
                                         primaryPosition: Int(sqlite3_column_int(statement, 5)), type: DatabaseAIMetadata.type(type)))
                }
                return columns
            }
            let keys = try Self.rows(db, "PRAGMA main.foreign_key_list(\(name))", op) { statement in
                var keys: [Int32: (target: String, pairs: [Int32: DatabaseAIForeignKey.Pair], valid: Bool)] = [:]
                var visited = 0
                while try Self.next(statement, op) {
                    visited += 1
                    if visited > 48 { throw DatabaseAIError.budget }
                    let id = sqlite3_column_int(statement, 0), order = sqlite3_column_int(statement, 1)
                    guard let target = Self.text(statement, 2, max: 128), DatabaseAITable.acceptsName(target),
                          let from = Self.text(statement, 3, max: 128), DatabaseAITable.acceptsName(from) else {
                        keys[id] = ("", [:], false); continue
                    }
                    let to = Self.text(statement, 4, max: 128)
                    var entry = keys[id] ?? (target, [:], true)
                    entry.valid = entry.valid && entry.target.utf8.elementsEqual(target.utf8) && entry.pairs[order] == nil &&
                        (sqlite3_column_type(statement, 4) == SQLITE_NULL || (to.map(DatabaseAITable.acceptsName) ?? false))
                    entry.pairs[order] = .init(from: from, to: to)
                    keys[id] = entry
                }
                return keys.keys.sorted().compactMap { id -> DatabaseAIForeignKey? in
                    guard let entry = keys[id], entry.valid else { return nil }
                    return .init(target: entry.target, pairs: entry.pairs.keys.sorted().compactMap { entry.pairs[$0] })
                }
            }
            return .init(table: table, columns: columns, foreignKeys: keys)
        }
    }

    private func query(_ plan: DatabaseAISelect) throws -> TabularResult {
        guard plan.dialect == .sqlite, let tables, !plan.columnsByTable.isEmpty,
              plan.columnsByTable.keys.allSatisfy({ name in tables.contains { Data($0.name.utf8) == name } }) else {
            throw DatabaseAIError.queryRejected
        }
        return try inSnapshot(seconds: 2) { db, op in
            op.allowedReads = plan.columnsByTable
            let context = Unmanaged.passUnretained(op).toOpaque()
            guard sqlite3_set_authorizer(db, { context, code, first, second, database, origin in
                guard let context, origin == nil else { return SQLITE_DENY }
                let op = Unmanaged<Operation>.fromOpaque(context).takeUnretainedValue()
                guard let reads = op.allowedReads, !op.stopped else { return SQLITE_DENY }
                switch code {
                case SQLITE_SELECT: return SQLITE_OK
                case SQLITE_READ:
                    guard let first, let second, let database, String(cString: database) == "main",
                          let approved = reads[Data(bytes: first, count: strlen(first))] else { return SQLITE_DENY }
                    // SQLite emits an empty column for COUNT(*) and table existence reads.
                    return second.pointee == 0 || approved.contains(Data(bytes: second, count: strlen(second))) ? SQLITE_OK : SQLITE_DENY
                case SQLITE_FUNCTION:
                    guard let second else { return SQLITE_DENY }
                    switch String(cString: second) {
                    case "count", "sum", "avg", "min", "max": return SQLITE_OK
                    default: return SQLITE_DENY
                    }
                default: return SQLITE_DENY
                }
            }, context) == SQLITE_OK else { throw DatabaseAIError.readOnlyUnavailable }
            defer { sqlite3_set_authorizer(db, nil, nil) }
            var statement: OpaquePointer?
            defer { if let statement { sqlite3_finalize(statement) } }
            let prepared = plan.sql.withCString { bytes -> Bool in
                var tail: UnsafePointer<CChar>?
                let status = sqlite3_prepare_v3(db, bytes, -1, UInt32(SQLITE_PREPARE_NO_VTAB), &statement, &tail)
                return status == SQLITE_OK && tail?.pointee == 0
            }
            try op.check()
            guard prepared, let statement, sqlite3_stmt_readonly(statement) == 1, sqlite3_bind_parameter_count(statement) == 0 else {
                throw DatabaseAIError.queryRejected
            }
            let count = sqlite3_column_count(statement)
            guard (1...12).contains(count) else { throw DatabaseAIError.queryRejected }
            let columns = (0..<count).map { index in sqlite3_column_name(statement, index).map { String(cString: $0) } ?? "" }
            var bytes = columns.reduce(0) { $0 + $1.utf8.count }
            var rows: [[TabularCell]] = []
            var truncated = false
            while try Self.next(statement, op) {
                guard rows.count < plan.limit else { throw DatabaseAIError.queryRejected }
                let row = (0..<count).map { index -> TabularCell in
                    switch sqlite3_column_type(statement, index) {
                    case SQLITE_NULL: return .init(kind: .null, value: "")
                    case SQLITE_BLOB: return .init(kind: .blob, value: "")
                    case SQLITE_FLOAT, SQLITE_INTEGER: return .init(kind: .number, value: Self.text(statement, index, max: 96) ?? "")
                    default:
                        if let value = Self.text(statement, index, max: 2048) { return .init(kind: .text, value: value) }
                        return .init(kind: .oversized, value: "")
                    }
                }
                bytes += row.reduce(0) { $0 + $1.value.utf8.count }
                if bytes > 96 * 1024 { truncated = true; break }
                if row.contains(where: { $0.kind == .oversized }) { truncated = true }
                rows.append(row)
            }
            return .init(columns: columns, rows: rows, truncated: truncated || rows.count == plan.limit, updates: 0)
        }
    }

    private static func rows<T>(_ db: OpaquePointer, _ sql: String, _ op: Operation, _ body: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        defer { if let statement { sqlite3_finalize(statement) } }
        let status = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        try op.check()
        guard status == SQLITE_OK, let statement else { throw DatabaseAIError.readOnlyUnavailable }
        return try body(statement)
    }

    private static func integer(_ db: OpaquePointer, _ sql: String, _ op: Operation) throws -> Int64 {
        try rows(db, sql, op) { statement in
            guard try next(statement, op), sqlite3_column_type(statement, 0) == SQLITE_INTEGER else { throw DatabaseAIError.readOnlyUnavailable }
            return sqlite3_column_int64(statement, 0)
        }
    }

    private static func next(_ statement: OpaquePointer, _ op: Operation) throws -> Bool {
        try op.check()
        let status = sqlite3_step(statement)
        try op.check()
        switch status {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw DatabaseAIError.queryRejected
        }
    }

    private static func text(_ statement: OpaquePointer, _ index: Int32, max: Int) -> String? {
        guard let raw = sqlite3_column_text(statement, index) else { return nil }
        let bytes = Int(sqlite3_column_bytes(statement, index))
        guard bytes <= max else { return nil }
        return String(bytes: UnsafeBufferPointer(start: raw, count: bytes), encoding: .utf8)
    }
}
