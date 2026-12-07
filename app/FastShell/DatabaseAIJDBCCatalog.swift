import Foundation
import WorkbenchConnectors

/// Server dialects intentionally receive metadata-only access. Never expose the JDBC query
/// method here: the selected server account has not proven read-only transaction enforcement.
actor DatabaseAIJDBCCatalog {
    let worker: JDBCSession
    let dialect: DatabaseSQLDialect
    let database: String
    private var handles: [Int: UInt32] = [:]
    private var tables: [DatabaseAITable]?
    private var cursor: JDBCTreeCursor?
    private var pages = 0
    private var finished = false
    private var limited = false

    init(worker: JDBCSession, dialect: DatabaseSQLDialect, database: String) {
        self.worker = worker; self.dialect = dialect; self.database = database
    }

    nonisolated func access() -> DatabaseAIAccess {
        .init(catalog: { try await self.search($0, table: $1, page: $2, includeComments: $3) }, describe: { try await self.describe($0) },
              query: nil, close: { await self.worker.close() }, browse: { try await self.browse($0, offset: $1) })
    }

    private func search(_ terms: [String], table: String?, page: Int, includeComments: Bool) async throws -> DatabaseAICatalogPage {
        try await loadTables()
        return DatabaseAIAccess.page(tables ?? [], terms: terms, exactTable: table, page: page,
                                     includeComments: includeComments, limited: limited || !finished)
    }

    private func browse(_ term: String, offset: Int) async throws -> DatabaseAIBrowsePage {
        let earliestStop = dialect == .mysql && term.isEmpty ? offset + DatabaseAIBrowsePage.size + 1 : nil
        try await loadTables(enough: earliestStop)
        return .page(tables ?? [], matching: term, offset: offset, limited: limited || !finished)
    }

    private func loadTables(enough: Int? = nil) async throws {
        guard !finished else { return }
        let capacity = dialect == .mysql ? 4_000 : 512
        var found = tables ?? []
        while pages < 4 && found.count < capacity && (enough.map { found.count < $0 } ?? true) {
            try Task.checkCancellation()
            let page = try await worker.objects(after: cursor)
            try Task.checkCancellation()
            let remaining = capacity - found.count
            var accepted = 0
            for item in page.items {
                guard let namespace = namespace(for: item) else { continue }
                guard accepted < remaining else { limited = true; break }
                let table = DatabaseAITable(id: found.count, namespace: namespace, name: item.name,
                                            comment: DatabaseAIMetadata.comment(item.comment, max: 168))
                found.append(table)
                handles[table.id] = item.id
                accepted += 1
            }
            pages += 1
            cursor = page.next
            limited = limited || page.limited
            if cursor == nil { finished = true; break }
        }
        if pages >= 4 || found.count >= capacity {
            limited = limited || cursor != nil
            finished = true
        }
        if dialect == .postgres {
            // The model must not see indistinguishable names from different schemas.
            let grouped = Dictionary(grouping: found, by: { Data($0.name.utf8) })
            found = found.filter { grouped[Data($0.name.utf8)]?.count == 1 }
        }
        tables = found
    }

    private func namespace(for item: JDBCObject) -> String? {
        guard ["TABLE", "BASE TABLE", "PARTITIONED TABLE"].contains(item.type), DatabaseAITable.acceptsName(item.name),
              item.catalog.isEmpty || item.catalog.utf8.elementsEqual(database.utf8) else { return nil }
        let namespace: String
        switch dialect {
        case .sqlite: return nil
        case .postgres:
            namespace = item.schema
            guard namespace.lowercased() != "information_schema", !namespace.lowercased().hasPrefix("pg_") else { return nil }
        case .mysql:
            namespace = database
            // Mirror the worker's exact catalog and base-table requirement.
            guard item.catalog.utf8.elementsEqual(database.utf8), item.schema.isEmpty,
                  ["TABLE", "BASE TABLE"].contains(item.type) else { return nil }
        case .mariadb:
            namespace = database
            guard item.schema.isEmpty || item.schema.utf8.elementsEqual(database.utf8) else { return nil }
        }
        if dialect.usesMySQLSyntax && ["information_schema", "performance_schema", "mysql", "sys"].contains(namespace.lowercased()) { return nil }
        return DatabaseAITable.acceptsName(namespace) ? namespace : nil
    }

    private func describe(_ table: DatabaseAITable) async throws -> DatabaseAITableShape {
        guard tables?.contains(table) == true, let handle = handles[table.id] else { throw DatabaseAIError.scopeChanged }
        if dialect == .mysql {
            let schema = try await worker.mysqlAISchema(of: handle)
            try Task.checkCancellation()
            let columns: [DatabaseAIColumn] = schema.columns.enumerated().compactMap { index, item in
                guard DatabaseAITable.acceptsName(item.name) else { return nil }
                let type = DatabaseAIMetadata.type(item.type)
                // JDBC clipping at 512 bytes may leave up to four bytes unused (a space and a scalar).
                // Do not interpret a potentially clipped suffix as a complete status mapping.
                let fullComment = item.comment.utf8.count <= 507 ? DatabaseAIMetadata.comment(item.comment, max: 512) : nil
                return .init(id: index, name: item.name, numeric: item.numeric, primaryPosition: item.primaryPosition,
                             type: type, comment: DatabaseAIMetadata.comment(item.comment, max: 120),
                             documentedStatus: fullComment.map { DatabaseAISuccessCode.documented(in: $0, type: type) } ?? .init(),
                             declaredStatusValues: item.declaredStatusValues)
            }
            guard columns.count == schema.columns.count else { throw DatabaseAIError.noMetadata }
            let foreignKeys: [DatabaseAIForeignKey] = schema.foreignKeys.compactMap { key in
                guard DatabaseAITable.acceptsName(key.referencedTable),
                      key.pairs.allSatisfy({ DatabaseAITable.acceptsName($0.referencedColumn) }) else { return nil }
                return .init(target: key.referencedTable, pairs: key.pairs.map { .init(from: $0.sourceColumn, to: $0.referencedColumn) })
            }
            return .init(table: table, columns: columns, foreignKeys: foreignKeys, primaryArity: schema.primaryArity)
        }
        let fields = try await worker.columns(of: handle)
        try Task.checkCancellation()
        guard !fields.truncated, fields.rows.count <= 80, fields.columns.prefix(2).elementsEqual(["Name", "Type"]) else {
            throw DatabaseAIError.noMetadata
        }
        let numericTypes: Set<String> = ["TINYINT", "SMALLINT", "MEDIUMINT", "INTEGER", "INT", "BIGINT", "INT2", "INT4", "INT8",
                                         "NUMERIC", "DECIMAL", "FLOAT", "FLOAT4", "FLOAT8", "DOUBLE", "REAL"]
        let columns: [DatabaseAIColumn] = fields.rows.enumerated().compactMap { index, row in
            guard row.count >= 2, row[0].kind == .text, DatabaseAITable.acceptsName(row[0].value) else { return nil }
            let type = row[1].value.uppercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).first.map(String.init)
            return .init(id: index, name: row[0].value, numeric: type.map(numericTypes.contains) ?? false, primaryPosition: nil,
                         type: type.flatMap(DatabaseAIMetadata.type))
        }
        // The remaining server dialects have no verified FK metadata in this path.
        return .init(table: table, columns: columns, foreignKeys: [])
    }
}
