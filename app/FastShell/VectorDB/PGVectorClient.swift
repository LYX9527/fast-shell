import Foundation
import WorkbenchCore

actor PGVectorClient: VectorDBClient {
    typealias TransportFactory = @Sendable (VectorDBProfile, String) async throws -> any PGWireTransport

    private let profile: VectorDBProfile
    private let password: String
    private let transportFactory: TransportFactory
    private var connections: [String: PGWireConnection] = [:]
    private var closed = false

    init(profile: VectorDBProfile, secret: String, transportFactory: TransportFactory? = nil) {
        self.profile = profile
        self.password = secret
        self.transportFactory = transportFactory ?? { prof, _ in
            if let localPort = prof.runtimeTunnelLocalPort, localPort > 0 {
                return try await connectPGWireTransport(host: "127.0.0.1", port: localPort,
                                                        scheme: prof.scheme, trustedCA: prof.trustedCA,
                                                        tlsServerName: prof.host)
            }
            return try await connectPGWireTransport(host: prof.host, port: prof.port,
                                                    scheme: prof.scheme, trustedCA: prof.trustedCA)
        }
    }

    func close() async {
        closed = true
        let all = Array(connections.values)
        connections = [:]
        for conn in all { await conn.close() }
    }

    func testConnection() async throws {
        let db = profile.database.isEmpty ? profile.engine.defaultDatabase : profile.database
        let conn = try await connection(for: db)
        _ = try await conn.query("SELECT 1")
    }

    func listDatabases() async throws -> [String] {
        let initialDB = profile.database.isEmpty ? profile.engine.defaultDatabase : profile.database
        let conn = try await connection(for: initialDB)
        do {
            let res = try await conn.query("""
                SELECT datname FROM pg_database
                WHERE datistemplate = false AND datallowconn = true
                ORDER BY (datname = current_database()) DESC, datname ASC
                """)
            let names = res.rows.compactMap { $0.first ?? nil }
            return names.isEmpty ? [initialDB] : names
        } catch {
            return [initialDB]
        }
    }

    func listCollections(in database: String) async throws -> [String] {
        let conn = try await connection(for: database)
        let res = try await conn.query("""
            SELECT CASE WHEN n.nspname = 'public' AND strpos(c.relname, '.') = 0 THEN c.relname ELSE n.nspname || '.' || c.relname END AS table_name
            FROM pg_class c
            JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE c.relkind IN ('r', 'p')
              AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND strpos(n.nspname, '.') = 0
              AND EXISTS (
                SELECT 1 FROM pg_attribute a
                JOIN pg_type t ON t.oid = a.atttypid
                WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
                  AND t.typname IN ('vector', 'halfvec', 'sparsevec')
              )
            ORDER BY 1
            """)
        return res.rows.compactMap { $0.first ?? nil }
    }

    func describeCollection(_ name: String, in database: String) async throws -> VectorCollectionDetail {
        let conn = try await connection(for: database)
        let (schema, table) = Self.splitQualifiedName(name)
        let sLit = Self.sqlLiteral(schema)
        let tLit = Self.sqlLiteral(table)

        let colRes = try await conn.query("""
            SELECT a.attname,
                   format_type(a.atttypid, a.atttypmod) AS full_type,
                   t.typname AS base_type,
                   CASE WHEN pk.is_pk THEN 't' ELSE 'f' END AS is_pk,
                   CASE WHEN (a.attidentity <> '' OR COALESCE(pg_get_expr(ad.adbin, ad.adrelid), '') LIKE 'nextval(%') THEN 't' ELSE 'f' END AS is_auto,
                   COALESCE(col_description(c.oid, a.attnum), '') AS comment
            FROM pg_class c
            JOIN pg_namespace n ON n.oid = c.relnamespace
            JOIN pg_attribute a ON a.attrelid = c.oid
            JOIN pg_type t ON t.oid = a.atttypid
            LEFT JOIN pg_attrdef ad ON ad.adrelid = c.oid AND ad.adnum = a.attnum
            LEFT JOIN (
              SELECT i.indrelid, key.attnum, true AS is_pk
              FROM pg_index i CROSS JOIN LATERAL unnest(i.indkey) WITH ORDINALITY AS key(attnum, pos)
              WHERE i.indisprimary AND key.pos <= i.indnkeyatts
            ) pk ON pk.indrelid = c.oid AND pk.attnum = a.attnum
            WHERE n.nspname = \(sLit) AND c.relname = \(tLit)
              AND a.attnum > 0 AND NOT a.attisdropped
            ORDER BY a.attnum
            """)

        var fields: [VectorFieldSchema] = []
        for row in colRes.rows {
            guard row.count >= 6, let colName = row[0] else { continue }
            let fullType = row[1] ?? "text"
            let baseType = (row[2] ?? "").lowercased()
            let isPK = row[3] == "t" || row[3] == "true"
            let isAuto = row[4] == "t" || row[4] == "true"
            let comment = row[5] ?? ""
            let isVec = ["vector", "halfvec", "sparsevec"].contains(baseType)
            let dim = isVec ? Self.extractVectorDimension(fullType) : nil
            fields.append(VectorFieldSchema(
                name: colName,
                dataType: fullType,
                isPrimary: isPK,
                autoID: isAuto,
                isVector: isVec,
                dimension: dim,
                maxLength: nil,
                description: comment
            ))
        }

        let idxRes = try? await conn.query("""
            SELECT i.relname AS index_name,
                   am.amname AS index_type,
                   COALESCE(a.attname, '') AS column_name,
                   pg_get_indexdef(ix.indexrelid) AS index_def
            FROM pg_class t
            JOIN pg_namespace n ON n.oid = t.relnamespace
            JOIN pg_index ix ON ix.indrelid = t.oid
            JOIN pg_class i ON i.oid = ix.indexrelid
            JOIN pg_am am ON am.oid = i.relam
            LEFT JOIN pg_attribute a ON a.attrelid = t.oid AND a.attnum = ix.indkey[0]
            WHERE n.nspname = \(sLit) AND t.relname = \(tLit)
            ORDER BY i.relname
            """)

        var indexes: [VectorIndexInfo] = []
        for row in idxRes?.rows ?? [] {
            guard row.count >= 4, let idxName = row[0] else { continue }
            let idxType = (row[1] ?? "").uppercased()
            let colName = row[2] ?? ""
            let idxDef = row[3] ?? ""
            let metric = Self.detectMetric(fromIndexDef: idxDef)
            indexes.append(VectorIndexInfo(
                indexName: idxName,
                fieldName: colName,
                indexType: idxType,
                metricType: metric,
                params: idxDef.isEmpty ? [:] : ["definition": idxDef]
            ))
        }

        let qualified = Self.quoteQualified(schema: schema, table: table)
        let countRes = try? await conn.query("""
            SELECT CASE
              WHEN c.reltuples > 100000 THEN c.reltuples::bigint
              ELSE (SELECT count(*) FROM \(qualified))
            END
            FROM pg_class c
            JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = \(sLit) AND c.relname = \(tLit)
            """)
        let parsedCount = (countRes?.rows.first?.first ?? nil).flatMap(Int64.init)

        let extRes = try? await conn.query("SELECT extversion FROM pg_extension WHERE extname = 'vector'")
        let extVersion = extRes?.rows.first?.first ?? nil
        let desc = extVersion.map { "pgvector \($0) · \(schema).\(table)" } ?? "\(schema).\(table)"

        let metaSummary: VectorJSONValue = .object([
            "database": .string(database),
            "schema": .string(schema),
            "table": .string(table),
            "pgvectorVersion": extVersion.map(VectorJSONValue.string) ?? .null,
            "rowCount": parsedCount.map(VectorJSONValue.int) ?? .null,
            "columns": .array(fields.map { f in
                .object([
                    "name": .string(f.name),
                    "type": .string(f.dataType),
                    "primaryKey": .bool(f.isPrimary),
                    "autoID": .bool(f.autoID),
                    "dimension": f.dimension.map { .int(Int64($0)) } ?? .null,
                ])
            }),
            "indexes": .array(indexes.map { idx in
                .object([
                    "name": .string(idx.indexName),
                    "field": .string(idx.fieldName),
                    "type": .string(idx.indexType),
                    "metric": .string(idx.metricType),
                    "definition": .string(idx.params["definition"] ?? ""),
                ])
            }),
        ])

        return VectorCollectionDetail(
            database: database,
            name: name,
            description: desc,
            loadState: "READY",
            rowCount: parsedCount,
            shardsNum: nil,
            enableDynamicField: false,
            fields: fields,
            indexes: indexes,
            partitions: [],
            rawJSON: metaSummary.prettyJSON()
        )
    }

    func loadCollection(_ name: String, in database: String) async throws {}
    func releaseCollection(_ name: String, in database: String) async throws {}

    func createCollection(_ request: VectorCreateCollectionRequest) async throws {
        let name = request.collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("请输入向量表名称。")) }
        guard (1...16_000).contains(request.dimension) else {
            throw VectorDBError(WorkbenchLocalization.string("pgvector 向量维度必须在 1 到 16000 之间。"))
        }
        let pkName = request.primaryFieldName.trimmingCharacters(in: .whitespacesAndNewlines)
        let vecName = request.vectorFieldName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pkName.isEmpty, !vecName.isEmpty else {
            throw VectorDBError(WorkbenchLocalization.string("请填写主键字段名和向量字段名。"))
        }

        let conn = try await connection(for: request.database)
        _ = try await conn.query("CREATE EXTENSION IF NOT EXISTS vector")

        let (schema, table) = Self.splitQualifiedName(name)
        let qualified = Self.quoteQualified(schema: schema, table: table)
        let pkType: String
        if request.idType == "VarChar" {
            pkType = "TEXT PRIMARY KEY"
        } else if request.autoID {
            pkType = "BIGSERIAL PRIMARY KEY"
        } else {
            pkType = "BIGINT PRIMARY KEY"
        }

        let createSQL = """
            CREATE TABLE \(qualified) (
              \(Self.quoteIdent(pkName)) \(pkType),
              content TEXT,
              metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
              \(Self.quoteIdent(vecName)) vector(\(request.dimension))
            )
            """
        _ = try await conn.query(createSQL)

        let opsClass = Self.opsClass(for: request.metricType)
        let indexSQL = "CREATE INDEX ON \(qualified) USING hnsw (\(Self.quoteIdent(vecName)) \(opsClass))"
        _ = try? await conn.query(indexSQL)
    }

    func dropCollection(_ name: String, in database: String) async throws {
        let conn = try await connection(for: database)
        let (schema, table) = Self.splitQualifiedName(name)
        _ = try await conn.query("DROP TABLE \(Self.quoteQualified(schema: schema, table: table))")
    }

    func queryEntities(collection: String, in database: String, request: VectorBrowseRequest,
                       detail: VectorCollectionDetail?) async throws -> VectorQueryResult {
        let conn = try await connection(for: database)
        let (schema, table) = Self.splitQualifiedName(collection)
        let qualified = Self.quoteQualified(schema: schema, table: table)
        let limit = max(1, min(request.limit, 500))
        let offset = max(0, request.offset)

        let selectedCols = Self.selectList(detail: detail, includeVectors: request.includeVectors)
        var sql = "SELECT \(selectedCols) FROM \(qualified)"
        let filter = request.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !filter.isEmpty {
            sql += " WHERE (\(filter)\n)"
        }
        if let pk = detail?.primaryKeyField?.name {
            sql += " ORDER BY \(Self.quoteIdent(pk)) ASC"
        }
        sql += " LIMIT \(limit) OFFSET \(offset)"

        let start = ContinuousClock.now
        let res = try await conn.queryReadOnly(sql)
        let latencyMs = Self.elapsedMs(since: start)
        return Self.buildResult(pgResult: res, detail: detail, includeDistance: false,
                                requestedLimit: limit, latencyMs: latencyMs, sql: sql)
    }

    func searchVectors(in database: String, request: VectorSearchRequest,
                       detail: VectorCollectionDetail?) async throws -> VectorQueryResult {
        let collection = request.collection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collection.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("请选择要检索的向量表。")) }
        let targetField = request.vectorField.isEmpty
            ? (detail?.vectorFields.first?.name ?? "")
            : request.vectorField
        guard !targetField.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("请选择目标向量列。")) }

        let expectedDim = detail?.fields.first(where: { $0.name == targetField })?.dimension
        let vector = try VectorInputParser.parse(request.vectorText, expectedDimension: expectedDim)
        let limit = max(1, min(request.limit, 500))
        let offset = max(0, request.offset)

        let conn = try await connection(for: database)
        let (schema, table) = Self.splitQualifiedName(collection)
        let qualified = Self.quoteQualified(schema: schema, table: table)

        let metric = detail?.metricType(for: targetField) ?? "COSINE"
        let op = Self.distanceOperator(for: metric)
        let vecCol = Self.quoteIdent(targetField)
        let vecLiteral = "'[" + vector.map { String($0) }.joined(separator: ",") + "]'::vector"

        var colExprs: [String] = []
        if let pk = detail?.primaryKeyField?.name {
            colExprs.append(Self.quoteIdent(pk))
        }
        colExprs.append("(\(vecCol) \(op) \(vecLiteral)) AS distance")
        if let detail {
            let pkName = detail.primaryKeyField?.name
            for field in detail.fields where field.name != pkName {
                if field.isVector && !request.includeVectors { continue }
                colExprs.append(field.isVector ? "\(Self.quoteIdent(field.name))::text AS \(Self.quoteIdent(field.name))" : Self.quoteIdent(field.name))
            }
        }

        var sql = "SELECT \(colExprs.joined(separator: ", ")) FROM \(qualified)"
        let filter = request.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !filter.isEmpty {
            sql += " WHERE (\(filter)\n)"
        }
        sql += " ORDER BY \(vecCol) \(op) \(vecLiteral) LIMIT \(limit) OFFSET \(offset)"

        let start = ContinuousClock.now
        let res = try await conn.queryReadOnly(sql)
        let latencyMs = Self.elapsedMs(since: start)
        return Self.buildResult(pgResult: res, detail: detail, includeDistance: true,
                                requestedLimit: limit, latencyMs: latencyMs, sql: sql)
    }

    func insertEntities(collection: String, in database: String,
                        rows: [[String: VectorJSONValue]], detail: VectorCollectionDetail?) async throws -> Int {
        guard !rows.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("没有可插入的记录。")) }
        let conn = try await connection(for: database)
        let (schema, table) = Self.splitQualifiedName(collection)
        let qualified = Self.quoteQualified(schema: schema, table: table)

        var colOrder: [String] = []
        var seen: Set<String> = []
        for row in rows {
            for key in row.keys.sorted() where seen.insert(key).inserted {
                colOrder.append(key)
            }
        }
        guard !colOrder.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("插入记录没有有效字段。")) }

        let vectorCols = Set(detail?.vectorFields.map(\.name) ?? [])
        let fieldTypes = Dictionary(uniqueKeysWithValues: (detail?.fields ?? []).map { ($0.name, $0.dataType.lowercased()) })

        var tuples: [String] = []
        for row in rows {
            let vals = colOrder.map { col -> String in
                let val = row[col] ?? .null
                return Self.sqlValue(val, isVector: vectorCols.contains(col), columnType: fieldTypes[col])
            }
            tuples.append("(\(vals.joined(separator: ", ")))")
        }

        let colList = colOrder.map(Self.quoteIdent).joined(separator: ", ")
        let sql = "INSERT INTO \(qualified) (\(colList)) VALUES \(tuples.joined(separator: ", "))"
        let res = try await conn.query(sql)
        return res.affectedRows > 0 ? res.affectedRows : rows.count
    }

    func deleteEntities(collection: String, in database: String,
                        primaryKeys: [VectorPrimaryKey], detail: VectorCollectionDetail?) async throws -> Int {
        guard let detail, let pkName = detail.primaryKeyField?.name else {
            throw VectorDBError(WorkbenchLocalization.string("删除需要单列主键；不支持复合主键。"))
        }
        guard !primaryKeys.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("没有可删除的主键值。")) }
        let conn = try await connection(for: database)
        let (schema, table) = Self.splitQualifiedName(collection)
        let qualified = Self.quoteQualified(schema: schema, table: table)
        let literals = primaryKeys.map { key -> String in
            switch key {
            case let .int64(v): return String(v)
            case let .uint64(v): return String(v)
            case let .string(v): return Self.sqlLiteral(v)
            }
        }.joined(separator: ", ")
        // Recheck the primary key on the server in case cached metadata has changed.
        let relation = Self.sqlLiteral(qualified)
        let keyName = Self.sqlLiteral(pkName)
        let sql = """
            DELETE FROM \(qualified) WHERE \(Self.quoteIdent(pkName)) IN (\(literals))
              AND EXISTS (SELECT 1 FROM pg_index i JOIN pg_attribute a
                            ON a.attrelid = i.indrelid AND a.attnum = i.indkey[0]
                          WHERE i.indrelid = \(relation)::regclass AND i.indisprimary
                            AND i.indnkeyatts = 1 AND a.attname = \(keyName))
            """
        let res = try await conn.query(sql)
        return res.affectedRows
    }

    // MARK: - Connection Pool & SQL Helpers

    private func connection(for database: String) async throws -> PGWireConnection {
        guard !closed else { throw CancellationError() }
        let db = database.isEmpty ? profile.engine.defaultDatabase : database
        if let existing = connections[db] {
            return existing
        }
        let user = profile.username.isEmpty ? "postgres" : profile.username
        let transport = try await transportFactory(profile, db)
        let conn = PGWireConnection(transport: transport)
        do {
            try await conn.startup(user: user, database: db, password: password)
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            connections[db] = conn
            return conn
        } catch {
            await conn.close()
            throw error
        }
    }

    static func splitQualifiedName(_ raw: String) -> (schema: String, table: String) {
        if let dot = raw.firstIndex(of: ".") {
            let s = String(raw[..<dot])
            let t = String(raw[raw.index(after: dot)...])
            if !s.isEmpty && !t.isEmpty { return (s, t) }
        }
        return ("public", raw)
    }

    static func quoteIdent(_ ident: String) -> String {
        "\"\(ident.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    static func quoteQualified(schema: String, table: String) -> String {
        "\(quoteIdent(schema)).\(quoteIdent(table))"
    }

    static func sqlLiteral(_ text: String) -> String {
        "E'\(text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "''"))'"
    }

    static func extractVectorDimension(_ fullType: String) -> Int? {
        guard let open = fullType.firstIndex(of: "("),
              let close = fullType.firstIndex(of: ")"), open < close else { return nil }
        return Int(fullType[fullType.index(after: open)..<close].trimmingCharacters(in: .whitespaces))
    }

    static func detectMetric(fromIndexDef def: String) -> String {
        let lower = def.lowercased()
        if lower.contains("_cosine_ops") { return "COSINE" }
        if lower.contains("_l2_ops") { return "L2" }
        if lower.contains("_ip_ops") { return "IP" }
        if lower.contains("_l1_ops") { return "L1" }
        if lower.contains("_hamming_ops") { return "HAMMING" }
        if lower.contains("_jaccard_ops") { return "JACCARD" }
        return ""
    }

    static func distanceOperator(for metric: String) -> String {
        switch metric.uppercased() {
        case "L2": return "<->"
        case "IP": return "<#>"
        case "L1": return "<+>"
        case "HAMMING": return "<~>"
        case "JACCARD": return "<%>"
        default: return "<=>" // COSINE
        }
    }

    private static func opsClass(for metric: String) -> String {
        switch metric.uppercased() {
        case "L2": return "vector_l2_ops"
        case "IP": return "vector_ip_ops"
        case "L1": return "vector_l1_ops"
        default: return "vector_cosine_ops"
        }
    }

    private static func selectList(detail: VectorCollectionDetail?, includeVectors: Bool) -> String {
        guard let detail, !detail.fields.isEmpty else { return "*" }
        let cols = detail.fields.compactMap { field -> String? in
            if field.isVector {
                return includeVectors ? "\(quoteIdent(field.name))::text AS \(quoteIdent(field.name))" : nil
            }
            return quoteIdent(field.name)
        }
        return cols.isEmpty ? "*" : cols.joined(separator: ", ")
    }

    private static func sqlValue(_ value: VectorJSONValue, isVector: Bool, columnType: String?) -> String {
        switch value {
        case .null:
            return "NULL"
        case let .bool(b):
            return b ? "TRUE" : "FALSE"
        case let .int(v):
            return String(v)
        case let .uint(v):
            return String(v)
        case let .double(v):
            return v.isFinite ? String(v) : "NULL"
        case let .string(s):
            if isVector { return "\(sqlLiteral(s))::vector" }
            if columnType?.contains("jsonb") == true { return "\(sqlLiteral(s))::jsonb" }
            return sqlLiteral(s)
        case let .array(items):
            if isVector {
                let nums = items.compactMap(\.doubleValue).map { String($0) }.joined(separator: ",")
                return "'[\(nums)]'::vector"
            }
            let jsonText = value.compactJSON()
            return columnType?.contains("json") == true ? "\(sqlLiteral(jsonText))::jsonb" : sqlLiteral(jsonText)
        case .object:
            let jsonText = value.compactJSON()
            return columnType?.contains("json") == true ? "\(sqlLiteral(jsonText))::jsonb" : sqlLiteral(jsonText)
        }
    }

    private static func buildResult(pgResult: PGQueryResult, detail: VectorCollectionDetail?,
                                    includeDistance: Bool, requestedLimit: Int,
                                    latencyMs: Int, sql: String) -> VectorQueryResult {
        let columns = pgResult.columns.map(\.name)
        let pkName = detail?.primaryKeyField?.name
        let vectorCols = Set(detail?.vectorFields.map(\.name) ?? [])

        var entityRows: [VectorEntityRow] = []
        entityRows.reserveCapacity(pgResult.rows.count)
        var gridRows: [[TabularCell]] = []
        gridRows.reserveCapacity(pgResult.rows.count)

        for (rowIdx, rawRow) in pgResult.rows.enumerated() {
            var fieldDict: [String: VectorJSONValue] = [:]
            var cells: [TabularCell] = []
            var pkValue: VectorPrimaryKey?
            var distance: Double?

            for (colIdx, colName) in columns.enumerated() {
                let rawVal = rawRow.indices.contains(colIdx) ? rawRow[colIdx] : nil
                guard let rawVal else {
                    fieldDict[colName] = .null
                    cells.append(TabularCell(kind: .null, value: ""))
                    continue
                }

                if includeDistance, colIdx == (pkName == nil ? 0 : 1), let d = Double(rawVal), d.isFinite {
                    distance = d
                    fieldDict[colName] = .double(d)
                    cells.append(TabularCell(kind: .number, value: String(format: "%.6f", d)))
                    continue
                }

                if colName == pkName {
                    let integerOIDs: Set<UInt32> = [20, 21, 23]
                    if integerOIDs.contains(pgResult.columns[colIdx].typeOID) {
                        pkValue = Int64(rawVal).map(VectorPrimaryKey.int64)
                    } else {
                        pkValue = .string(rawVal)
                    }
                }

                if vectorCols.contains(colName), let parsedVec = try? VectorInputParser.parse(rawVal) {
                    let val = VectorJSONValue.array(parsedVec.map(VectorJSONValue.double))
                    fieldDict[colName] = val
                    cells.append(val.toGridCell())
                } else if rawVal.hasPrefix("{") || rawVal.hasPrefix("["),
                          let data = rawVal.data(using: .utf8),
                          let jsonObj = try? JSONSerialization.jsonObject(with: data) {
                    let val = VectorJSONValue(foundation: jsonObj)
                    fieldDict[colName] = val
                    cells.append(val.toGridCell())
                } else if let intVal = Int64(rawVal) {
                    fieldDict[colName] = .int(intVal)
                    cells.append(TabularCell(kind: .number, value: rawVal))
                } else if let dblVal = Double(rawVal), rawVal.contains(".") {
                    fieldDict[colName] = .double(dblVal)
                    cells.append(TabularCell(kind: .number, value: rawVal))
                } else {
                    fieldDict[colName] = .string(rawVal)
                    cells.append(TabularCell(kind: .text, value: rawVal))
                }
            }

            let rowJSON = VectorJSONValue.object(fieldDict).prettyJSON()
            entityRows.append(VectorEntityRow(
                id: pkValue.map { "\($0.display)#\(rowIdx)" } ?? "row-\(rowIdx)",
                primaryKeyValue: pkValue,
                distance: distance,
                fields: fieldDict,
                rawJSON: rowJSON
            ))
            gridRows.append(cells)
        }

        let gridResult = TabularResult(
            columns: columns,
            rows: gridRows,
            truncated: entityRows.count >= requestedLimit,
            updates: -1
        )
        return VectorQueryResult(
            columns: columns,
            rows: entityRows,
            gridResult: gridResult,
            hasMore: entityRows.count >= requestedLimit,
            nextCursor: nil,
            latencyMs: latencyMs,
            requestPreview: sql
        )
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: .now)
        let ms = Double(duration.components.seconds) * 1000.0
            + Double(duration.components.attoseconds) / 1e15
        return max(0, Int(ms.rounded()))
    }
}
