import Foundation
import WorkbenchConnectors

/// Server SQL stays draft-only. MySQL adds a fixed sampler built and enforced by the worker;
/// this access never exposes the JDBC query method to the assistant.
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
    private var discoveries: [DiscoveryKey: Discovery] = [:]
    private var verifiedShapes: [Int: DatabaseAITableShape] = [:]

    private struct DiscoveryKey: Hashable {
        let terms: [String]
        let includeComments: Bool
    }
    private struct Discovery {
        var hints: [Int: [DatabaseAICatalogHint]] = [:]
        var limited = false
        var failed = false
    }

    init(worker: JDBCSession, dialect: DatabaseSQLDialect, database: String) {
        self.worker = worker; self.dialect = dialect; self.database = database
    }

    private var universalSchemaCache: JDBCUniversalAISchema?

    nonisolated func access() -> DatabaseAIAccess {
        var access = DatabaseAIAccess(catalog: { try await self.search($0, table: $1, page: $2, includeComments: $3) },
            describe: { try await self.describe($0) }, query: nil, close: { await self.worker.close() },
            browse: { try await self.browse($0, offset: $1) })
        // All 8 server engines support local zero-trust qualitative sampling (raw rows never leave the worker).
        if dialect != .sqlite {
            access.sample = { try await self.sample($0, columns: $1, depth: $2) }
        }
        return access
    }

    private func loadUniversalSchemaIfNeeded() async -> JDBCUniversalAISchema? {
        if let cached = universalSchemaCache { return cached }
        if let fetched = try? await worker.aiSchemaUniversal(schema: nil, maxTables: 200) {
            universalSchemaCache = fetched
            return fetched
        }
        return nil
    }

    private func search(_ terms: [String], table: String?, page: Int, includeComments: Bool) async throws -> DatabaseAICatalogPage {
        try await loadTables()
        let indexed = tables ?? []
        guard table == nil, !indexed.isEmpty else {
            return DatabaseAIAccess.page(indexed, terms: terms, exactTable: table, page: page,
                                         includeComments: includeComments, limited: limited || !finished)
        }
        if dialect != .mysql {
            let key = DiscoveryKey(terms: terms, includeComments: includeComments)
            if discoveries[key] == nil {
                if let uni = await loadUniversalSchemaIfNeeded() {
                    let ids = Dictionary(indexed.map { (Data(($0.namespace + "." + $0.name).utf8), $0.id) }, uniquingKeysWith: { first, _ in first })
                    let byBareName = Dictionary(indexed.map { (Data($0.name.utf8), $0.id) }, uniquingKeysWith: { first, _ in first })
                    var hints: [Int: [DatabaseAICatalogHint]] = [:]
                    for tbl in uni.tables {
                        let nsKey = Data(((tbl.schema.isEmpty ? database : tbl.schema) + "." + tbl.name).utf8)
                        guard let id = ids[nsKey] ?? byBareName[Data(tbl.name.utf8)] else { continue }
                        for col in tbl.columns where DatabaseAITable.acceptsName(col.name) {
                            guard let type = DatabaseAIMetadata.type(col.dataType) else { continue }
                            hints[id, default: []].append(.init(
                                name: col.name,
                                type: type,
                                key: col.isPrimaryKey ? "primary" : nil
                            ))
                        }
                    }
                    discoveries[key] = .init(hints: hints, limited: uni.truncated)
                } else {
                    discoveries[key] = .init(failed: false)
                }
            }
            let discovery = discoveries[key] ?? .init()
            var result = DatabaseAIAccess.page(indexed, terms: terms, exactTable: nil, page: page,
                                               includeComments: includeComments, limited: limited || !finished, hints: discovery.hints)
            result.schemaLookedUp = !discovery.hints.isEmpty
            result.schemaLimited = discovery.limited
            return result
        }
        let key = DiscoveryKey(terms: terms, includeComments: includeComments)
        if discoveries[key] == nil {
            let initial = DatabaseAIAccess.ranked(indexed, matching: terms, includeComments: includeComments, includeUnmatched: true)
            let fallback = initial.prefix(12).compactMap { handles[$0.id] }
            let fragments = terms.map { $0.lowercased() }.filter { (2...60).contains($0.utf8.count) }
            do {
                let result = try await worker.mysqlAIDiscovery(tables: fallback, terms: Array(fragments.prefix(8)))
                try Task.checkCancellation()
                let ids = Dictionary(indexed.map { (Data($0.name.utf8), $0.id) }, uniquingKeysWith: { first, _ in first })
                var hints: [Int: [DatabaseAICatalogHint]] = [:]
                for row in result.columns {
                    guard let id = ids[Data(row.table.utf8)], DatabaseAITable.acceptsName(row.column),
                          let type = DatabaseAIMetadata.type(row.type) else { continue }
                    hints[id, default: []].append(.init(name: row.column, type: type,
                        key: row.key == 1 ? "primary" : row.key == 2 ? "indexed" : nil))
                }
                discoveries[key] = .init(hints: hints, limited: result.limited)
            } catch {
                try Task.checkCancellation()
                discoveries[key] = .init(failed: true)
            }
        }
        let discovery = discoveries[key] ?? .init()
        var result = DatabaseAIAccess.page(indexed, terms: terms, exactTable: nil, page: page,
            includeComments: includeComments, limited: limited || !finished, hints: discovery.hints)
        result.schemaLookedUp = !discovery.failed
        result.schemaLookupFailed = discovery.failed
        result.schemaLimited = discovery.limited
        return result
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
        if dialect == .postgres || dialect == .kingbase || dialect == .sqlServer || dialect == .oracle || dialect == .dm {
            // Avoid ambiguous bare table names across schemas in multi-schema catalogs.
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
        case .postgres, .kingbase:
            namespace = item.schema.isEmpty ? "public" : item.schema
            guard namespace.lowercased() != "information_schema", !namespace.lowercased().hasPrefix("pg_"), !namespace.lowercased().hasPrefix("sys_") else { return nil }
        case .mysql:
            namespace = database
            guard item.catalog.utf8.elementsEqual(database.utf8), item.schema.isEmpty,
                  ["TABLE", "BASE TABLE"].contains(item.type) else { return nil }
        case .mariadb, .clickHouse:
            namespace = item.schema.isEmpty ? database : item.schema
        case .sqlServer:
            namespace = item.schema.isEmpty ? "dbo" : item.schema
            guard !["information_schema", "sys"].contains(namespace.lowercased()) else { return nil }
        case .oracle, .dm:
            namespace = item.schema.isEmpty ? database : item.schema
            guard !["sys", "system", "ctxsys", "mdsys", "xdb"].contains(namespace.lowercased()) else { return nil }
        }
        if dialect.usesMySQLSyntax && ["information_schema", "performance_schema", "mysql", "sys", "system"].contains(namespace.lowercased()) { return nil }
        return DatabaseAITable.acceptsName(namespace) ? namespace : nil
    }

    private func sample(_ table: DatabaseAITable, columns: [String], depth: DatabaseAIEvidenceDepth) async throws -> DatabaseAISample {
        let names = Set(columns.map { Data($0.utf8) })
        guard dialect != .sqlite, !columns.isEmpty, names.count == columns.count,
              tables?.contains(table) == true, let shape = verifiedShapes[table.id], shape.table == table,
              names.isSubset(of: Set(shape.columns.filter { DatabaseAIEvidenceSnapshot.eligible($0, in: shape) }.map { Data($0.name.utf8) })),
              let handle = handles[table.id] else { throw DatabaseAIError.scopeChanged }
        if dialect == .mysql {
            let result = try await worker.mysqlAISample(of: handle, columns: columns, rowLimit: depth.rowLimit)
            try Task.checkCancellation()
            return .init(rows: result.rows, columns: result.columns.map {
                .init(name: columns[$0.index], nulls: $0.nulls, distinct: $0.distinct, numericSigns: $0.numericSigns)
            }, hasMore: result.hasMore)
        }
        let sampleLimit = min(max(depth.rowLimit ?? 4_096, 64), 4_096)
        let schemaArg = (dialect == .mariadb || dialect == .clickHouse) ? "" : table.namespace
        let uni = try await worker.aiSampleUniversal(schema: schemaArg, table: table.name, columns: columns, sampleLimit: sampleLimit)
        try Task.checkCancellation()
        let mapped: [DatabaseAISample.Column] = columns.compactMap { colName in
            guard let stats = uni.columns[colName] else { return nil }
            return .init(
                name: colName,
                nulls: Int(stats.nullCount),
                distinct: Int(stats.distinctCount),
                numericSigns: 0
            )
        }
        return .init(rows: Int(uni.totalRows), columns: mapped, hasMore: Int(uni.totalRows) >= sampleLimit)
    }

    private func describe(_ table: DatabaseAITable) async throws -> DatabaseAITableShape {
        guard tables?.contains(table) == true, let handle = handles[table.id] else { throw DatabaseAIError.scopeChanged }
        if dialect == .mysql {
            let schema = try await worker.mysqlAISchema(of: handle)
            try Task.checkCancellation()
            let columns: [DatabaseAIColumn] = schema.columns.enumerated().compactMap { index, item in
                guard DatabaseAITable.acceptsName(item.name) else { return nil }
                let type = DatabaseAIMetadata.type(item.type)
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
            let shape = DatabaseAITableShape(table: table, columns: columns, foreignKeys: foreignKeys, primaryArity: schema.primaryArity)
            verifiedShapes[table.id] = shape
            return shape
        }

        let numericTypes: Set<String> = [
            "TINYINT", "SMALLINT", "MEDIUMINT", "INTEGER", "INT", "BIGINT", "INT2", "INT4", "INT8",
            "INT16", "INT32", "INT64", "UINT8", "UINT16", "UINT32", "UINT64", "NUMBER", "MONEY",
            "NUMERIC", "DECIMAL", "FLOAT", "FLOAT4", "FLOAT8", "FLOAT32", "FLOAT64", "DOUBLE", "REAL"
        ]

        if let structure = try? await worker.tableStructure(handle: handle, schema: table.namespace, table: table.name),
           !structure.columns.isEmpty, structure.columns.count <= 120 {
            try Task.checkCancellation()
            var pkOrdinal = 0
            let cols: [DatabaseAIColumn] = structure.columns.enumerated().compactMap { index, col in
                guard DatabaseAITable.acceptsName(col.name) else { return nil }
                let upper = col.dataType.uppercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).first.map(String.init)
                let type = DatabaseAIMetadata.type(col.dataType)
                let pkPos: Int?
                if col.isPrimaryKey {
                    pkOrdinal += 1
                    pkPos = pkOrdinal
                } else {
                    pkPos = nil
                }
                let fullComment = col.comment.utf8.count <= 507 ? DatabaseAIMetadata.comment(col.comment, max: 512) : nil
                return .init(
                    id: index,
                    name: col.name,
                    numeric: upper.map(numericTypes.contains) ?? false,
                    primaryPosition: pkPos,
                    type: type,
                    comment: DatabaseAIMetadata.comment(col.comment, max: 120),
                    documentedStatus: fullComment.map { DatabaseAISuccessCode.documented(in: $0, type: type) } ?? .init()
                )
            }
            if cols.count == structure.columns.count {
                let fks: [DatabaseAIForeignKey] = structure.foreignKeys.compactMap { fk in
                    guard DatabaseAITable.acceptsName(fk.refTable),
                          fk.columns.count == fk.refColumns.count,
                          !fk.columns.isEmpty else { return nil }
                    let pairs = zip(fk.columns, fk.refColumns).map { DatabaseAIForeignKey.Pair(from: $0.0, to: $0.1) }
                    return .init(target: fk.refTable, pairs: pairs)
                }
                let shape = DatabaseAITableShape(table: table, columns: cols, foreignKeys: fks, primaryArity: pkOrdinal > 0 ? pkOrdinal : nil)
                verifiedShapes[table.id] = shape
                return shape
            }
        }

        let fields = try await worker.columns(of: handle)
        try Task.checkCancellation()
        guard !fields.truncated, fields.rows.count <= 80, fields.columns.prefix(2).elementsEqual(["Name", "Type"]) else {
            throw DatabaseAIError.noMetadata
        }
        let columns: [DatabaseAIColumn] = fields.rows.enumerated().compactMap { index, row in
            guard row.count >= 2, row[0].kind == .text, DatabaseAITable.acceptsName(row[0].value) else { return nil }
            let type = row[1].value.uppercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).first.map(String.init)
            return .init(id: index, name: row[0].value, numeric: type.map(numericTypes.contains) ?? false, primaryPosition: nil,
                         type: type.flatMap(DatabaseAIMetadata.type))
        }
        let shape = DatabaseAITableShape(table: table, columns: columns, foreignKeys: [])
        verifiedShapes[table.id] = shape
        return shape
    }
}
