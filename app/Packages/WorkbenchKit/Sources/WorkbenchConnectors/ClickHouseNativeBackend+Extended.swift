import Foundation
import WorkbenchCore

extension ClickHouseNativeBackend {
    private static let aiSensitivePattern = try! NSRegularExpression(
        pattern: "(?i)password|passwd|pwd|credential|secret|token|api_key|apikey|private_key|access_key|salt|hash|email|mail|phone|mobile|tel|address|addr|ssn|sin|tax_id|id_card|idcard|identity|passport|credit_card|card_no|card_num|bank_account|iban|cvv|pin|biometric|salary|wage|latitude|longitude|gps"
    )

    func queryEx(_ sql: String, maxRows: Int, offset: Int) throws -> TabularResult {
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw JDBCError(localizing: "请输入 SQL（最多 64 KiB）。") }
        let clampedMax = min(max(maxRows, 1), 10_000)
        if Self.isTabularQuery(trimmed) {
            if offset > 0 {
                let wrapped = "SELECT * FROM (\(trimmed)) LIMIT \(clampedMax + 1) OFFSET \(offset)"
                return try queryTabular(wrapped, seconds: 45, maxRows: clampedMax)
            }
            return try queryTabular(trimmed, seconds: 45, maxRows: clampedMax)
        }
        try executeNonQuery(trimmed, seconds: 45)
        return TabularResult(columns: [], rows: [], truncated: false, updates: 0)
    }

    func exportData(_ req: JDBCExportRequest) throws -> JDBCExportResponse {
        let querySQL: String
        let targetTable: String
        let schemaName = (req.tableSchema?.isEmpty == false ? req.tableSchema! : database)
        if let custom = req.sql?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            querySQL = custom
            targetTable = Self.quoteIdent(req.tableName?.isEmpty == false ? req.tableName! : "export_data")
        } else if let table = req.tableName?.trimmingCharacters(in: .whitespacesAndNewlines), !table.isEmpty {
            targetTable = "\(Self.quoteIdent(schemaName)).\(Self.quoteIdent(table))"
            querySQL = "SELECT * FROM \(targetTable)"
        } else {
            throw JDBCError(localizing: "请选择要导出的表或提供 SQL 查询。")
        }

        // Uncapped paged ClickHouse export (streams 10,000-row chunks without hitting 50,000 truncation or single-reply memory limits).
        let explicitMax = req.maxRows.flatMap { $0 > 0 ? Int64($0) : nil }
        let chunkSize = 10_000
        let firstChunkCap = explicitMax.map { Int(min(Int64(chunkSize), $0)) } ?? chunkSize
        let cleanBaseSQL = querySQL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ";"))
        var currentChunk = try queryTabular(
            "SELECT * FROM (\(cleanBaseSQL)) LIMIT \(firstChunkCap)",
            seconds: 180,
            maxRows: firstChunkCap
        )
        let columns = currentChunk.columns
        var chunkIndex = 0
        var totalEmitted: Int64 = 0
        var nextOffset = currentChunk.rows.count
        var reachedEnd = currentChunk.rows.count < firstChunkCap

        return try JDBCStreamingTransfer.exportRows(
            engine: .clickHouse,
            targetTable: targetTable,
            columns: columns,
            destPath: req.destPath,
            format: req.format
        ) {
            if let explicitMax, totalEmitted >= explicitMax { return nil }
            if chunkIndex >= currentChunk.rows.count {
                guard !reachedEnd else { return nil }
                let remainingNeeded = explicitMax.map { Int(min(Int64(chunkSize), $0 - totalEmitted)) } ?? chunkSize
                guard remainingNeeded > 0 else { return nil }
                currentChunk = try self.queryTabular(
                    "SELECT * FROM (\(cleanBaseSQL)) LIMIT \(remainingNeeded) OFFSET \(nextOffset)",
                    seconds: 180,
                    maxRows: remainingNeeded
                )
                chunkIndex = 0
                nextOffset += currentChunk.rows.count
                if currentChunk.rows.count < remainingNeeded {
                    reachedEnd = true
                }
                guard !currentChunk.rows.isEmpty else { return nil }
            }
            defer {
                chunkIndex += 1
                totalEmitted += 1
            }
            return currentChunk.rows[chunkIndex]
        }
    }

    func runSQLFile(path: String, continueOnError: Bool) throws -> JDBCRunSQLFileResponse {
        let content = try String(contentsOfFile: path, encoding: .utf8)
        let statements = JDBCSQLStatementSplitter.split(content)
        let started = ContinuousClock.now
        var succeeded = 0
        var failed = 0
        var errors: [String] = []

        for (index, stmt) in statements.enumerated() {
            try Task.checkCancellation()
            do {
                _ = try executeQuery(stmt)
                succeeded += 1
            } catch {
                failed += 1
                if errors.count < 50 {
                    errors.append("#\(index + 1): \(error.localizedDescription)")
                }
                if !continueOnError { break }
            }
        }
        let elapsed = started.duration(to: .now)
        let ms = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
        return JDBCRunSQLFileResponse(
            totalStatements: statements.count,
            succeeded: succeeded,
            failed: failed,
            durationMs: max(0, ms),
            errors: errors
        )
    }

    func importData(_ req: JDBCImportRequest) throws -> JDBCImportResponse {
        let (headers, rows) = try JDBCStreamingTransfer.parseImportRows(
            filePath: req.filePath,
            format: req.format,
            hasHeader: req.hasHeader,
            nullTokens: req.nullTokens
        )
        guard !rows.isEmpty else { return JDBCImportResponse(rowsImported: 0) }
        let dbName = req.schema.isEmpty ? database : req.schema
        let colRes = try queryTabular("""
            SELECT name FROM system.columns
            WHERE database = \(Self.sqlLiteral(dbName)) AND table = \(Self.sqlLiteral(req.table))
            ORDER BY position LIMIT 256
            """, seconds: 12, maxRows: 256)
        let tableCols = colRes.rows.compactMap { $0.first?.value }
        guard !tableCols.isEmpty else { throw JDBCError(localizing: "找不到目标表 \(req.table)。") }

        let targetCols = (headers?.isEmpty == false) ? headers! : Array(tableCols.prefix(rows[0].count))
        let quotedCols = targetCols.map(Self.quoteIdent).joined(separator: ", ")
        let qualified = "\(Self.quoteIdent(dbName)).\(Self.quoteIdent(req.table))"

        var imported: Int64 = 0
        let batchSize = 200
        for batchStart in stride(from: 0, to: rows.count, by: batchSize) {
            try Task.checkCancellation()
            let slice = rows[batchStart..<min(batchStart + batchSize, rows.count)]
            let tuples = slice.map { row -> String in
                let literals = (0..<targetCols.count).map { idx -> String in
                    guard idx < row.count, let v = row[idx] else { return "NULL" }
                    return Self.sqlLiteral(v)
                }
                return "(" + literals.joined(separator: ", ") + ")"
            }.joined(separator: ", ")
            try executeNonQuery("INSERT INTO \(qualified) (\(quotedCols)) VALUES \(tuples)", seconds: 60)
            imported += Int64(slice.count)
        }
        return JDBCImportResponse(rowsImported: imported)
    }

    func tableStructure(handle: UInt32?, schema: String, table: String) throws -> JDBCTableStructure {
        let dbName: String
        let tableName: String
        if let handle, let obj = objects.first(where: { $0.id == handle }) {
            dbName = obj.catalog.isEmpty ? database : obj.catalog
            tableName = obj.name
        } else {
            dbName = schema.isEmpty ? database : schema
            tableName = table
        }
        let colRaw = try queryTabular("""
            SELECT name, type,
                   if(startsWith(type, 'Nullable(') OR startsWith(type, 'LowCardinality(Nullable('), '1', '0'),
                   toString(is_in_primary_key), default_expression, comment
            FROM system.columns
            WHERE database = \(Self.sqlLiteral(dbName)) AND table = \(Self.sqlLiteral(tableName))
            ORDER BY position LIMIT 256
            """, seconds: 15, maxRows: 256)
        guard !colRaw.rows.isEmpty else {
            throw JDBCError(localizing: "无法读取 ClickHouse 表结构。")
        }
        let columns: [JDBCTableColumnStructure] = colRaw.rows.map { r in
            let defExpr = r[4].value.isEmpty ? nil : r[4].value
            return JDBCTableColumnStructure(
                name: r[0].value,
                dataType: r[1].value,
                nullable: r[2].value == "1",
                isPrimaryKey: r[3].value == "1",
                isAutoIncrement: false,
                defaultValue: defExpr,
                comment: r[5].value
            )
        }
        var indexes: [JDBCTableIndexStructure] = []
        if let idxRaw = try? queryTabular("""
            SELECT name, type, expr FROM system.data_skipping_indices
            WHERE database = \(Self.sqlLiteral(dbName)) AND table = \(Self.sqlLiteral(tableName))
            LIMIT 128
            """, seconds: 10, maxRows: 128) {
            indexes = idxRaw.rows.map { r in
                JDBCTableIndexStructure(name: r[0].value, unique: false, primary: false, method: r[1].value, columns: [r[2].value])
            }
        }
        return JDBCTableStructure(catalog: dbName, schema: dbName, table: tableName, columns: columns, indexes: indexes, foreignKeys: [])
    }

    func processList() throws -> [JDBCProcessItem] {
        let res = try queryTabular("""
            SELECT query_id, user, toString(address), current_database, 'Query', 'Running',
                   toString(CAST(elapsed AS Int64)), query
            FROM system.processes
            ORDER BY elapsed DESC
            LIMIT 200
            """, seconds: 12, maxRows: 200)
        return res.rows.compactMap { r in
            guard r.count >= 8, !r[0].value.isEmpty else { return nil }
            return JDBCProcessItem(
                id: r[0].value,
                user: r[1].value,
                host: r[2].value,
                database: r[3].value,
                command: r[4].value,
                state: r[5].value,
                timeSeconds: Int64(r[6].value) ?? 0,
                sql: r[7].value
            )
        }
    }

    func killProcess(id: String) throws -> JDBCKillProcessResponse {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128 else {
            throw JDBCError(localizing: "查询 ID 无效。")
        }
        try executeNonQuery("KILL QUERY WHERE query_id = \(Self.sqlLiteral(trimmed)) SYNC", seconds: 15)
        return JDBCKillProcessResponse(ok: true, id: trimmed, queryOnly: true)
    }

    func aiSchemaUniversal(schema: String?, maxTables: Int) throws -> JDBCUniversalAISchema {
        let dbName = (schema?.isEmpty == false) ? schema! : database
        let limit = min(max(maxTables, 1), 300)
        let rels = try queryTabular("""
            SELECT name, multiIf(engine = 'MaterializedView', 'MATERIALIZED VIEW', endsWith(engine, 'View'), 'VIEW', 'TABLE'), comment
            FROM system.tables
            WHERE database = \(Self.sqlLiteral(dbName))
            ORDER BY name LIMIT \(limit + 1)
            """, seconds: 15, maxRows: limit + 1)
        let truncated = rels.rows.count > limit
        let colRaw = try queryTabular("""
            SELECT table, name, type,
                   if(startsWith(type, 'Nullable(') OR startsWith(type, 'LowCardinality(Nullable('), '1', '0'),
                   toString(is_in_primary_key), comment
            FROM system.columns
            WHERE database = \(Self.sqlLiteral(dbName))
            ORDER BY table, position LIMIT 8000
            """, seconds: 15, maxRows: 8000)
        var colsByTable: [String: [JDBCUniversalAIColumn]] = [:]
        for r in colRaw.rows where r.count >= 6 {
            colsByTable[r[0].value, default: []].append(JDBCUniversalAIColumn(
                name: r[1].value,
                dataType: r[2].value,
                nullable: r[3].value == "1",
                isPrimaryKey: r[4].value == "1",
                comment: r[5].value
            ))
        }
        let tables: [JDBCUniversalAITable] = rels.rows.prefix(limit).map { r in
            JDBCUniversalAITable(
                schema: dbName,
                name: r[0].value,
                type: r[1].value,
                comment: r[2].value,
                columns: colsByTable[r[0].value] ?? [],
                foreignKeys: []
            )
        }
        return JDBCUniversalAISchema(engine: "CLICKHOUSE", database: dbName, truncated: truncated, tables: tables)
    }

    func aiSampleUniversal(schema: String, table: String, columns: [String], sampleLimit: Int) throws -> JDBCUniversalAISample {
        let dbName = schema.isEmpty ? database : schema
        let cap = min(max(sampleLimit, 1), 512)
        var skipped: [String] = []
        var eligible: [String] = []
        for col in columns {
            let range = NSRange(col.startIndex..<col.endIndex, in: col)
            if Self.aiSensitivePattern.firstMatch(in: col, range: range) != nil {
                skipped.append(col)
            } else {
                eligible.append(col)
            }
        }
        guard !eligible.isEmpty else {
            return JDBCUniversalAISample(schema: dbName, table: table, sampleLimit: cap, totalRows: 0,
                                         skippedColumns: skipped, columns: [:])
        }
        let quoted = eligible.map(Self.quoteIdent).joined(separator: ", ")
        let qualified = "\(Self.quoteIdent(dbName)).\(Self.quoteIdent(table))"
        let res = try queryTabular("SELECT \(quoted) FROM \(qualified) LIMIT \(cap)", seconds: 12, maxRows: cap)
        return SQLiteNativeBackend.aggregateQualitativeSample(
            schema: dbName,
            table: table,
            eligible: eligible,
            skipped: skipped,
            limit: cap,
            rows: res.rows
        )
    }

    func fetchFullLob(_ req: JDBCFetchFullLobRequest) throws -> JDBCFetchFullLobResponse {
        let dbName = req.schema.isEmpty ? (req.database.isEmpty ? database : req.database) : req.schema
        guard !req.table.isEmpty, !req.column.isEmpty,
              !req.pkColumns.isEmpty, req.pkColumns.count == req.pkValues.count else {
            throw JDBCError(localizing: "无法定位完整大字段：缺少排序键/主键条件。")
        }
        let whereClause = zip(req.pkColumns, req.pkValues).map { col, val in
            "\(Self.quoteIdent(col)) = \(Self.sqlLiteral(val))"
        }.joined(separator: " AND ")
        let sql = "SELECT \(Self.quoteIdent(req.column)) FROM \(Self.quoteIdent(dbName)).\(Self.quoteIdent(req.table)) WHERE \(whereClause) LIMIT 1"
        let res = try queryTabular(sql, seconds: 25, maxRows: 1, cellLimit: 8 * 1024 * 1024)
        guard let cell = res.rows.first?.first, cell.kind != .null else {
            return JDBCFetchFullLobResponse(isNull: true, byteLength: 0, mime: "text/plain", encoding: "utf8", data: "")
        }
        let trimmed = cell.value.trimmingCharacters(in: .whitespaces)
        let mime = (trimmed.hasPrefix("{") || trimmed.hasPrefix("[")) ? "application/json" : "text/plain"
        return JDBCFetchFullLobResponse(isNull: false, byteLength: cell.value.utf8.count, mime: mime, encoding: "utf8", data: cell.value)
    }

    func listExtendedObjects(_ req: JDBCListExtendedObjectsRequest) throws -> JDBCListExtendedObjectsResponse {
        let dbName = req.schema.isEmpty ? (req.database.isEmpty ? database : req.database) : req.schema
        var items: [JDBCExtendedObjectItem] = []
        let kind = req.kind.lowercased()
        if kind.isEmpty || kind == "all" || kind.hasPrefix("matview") {
            if let mvs = try? queryTabular("""
                SELECT name, engine, create_table_query FROM system.tables
                WHERE database = \(Self.sqlLiteral(dbName)) AND engine = 'MaterializedView'
                ORDER BY name LIMIT 300
                """, seconds: 12, maxRows: 300) {
                for r in mvs.rows where r.count >= 3 {
                    items.append(JDBCExtendedObjectItem(name: r[0].value, schema: dbName, kind: "matview", detail: r[1].value, definition: r[2].value))
                }
            }
        }
        if kind.isEmpty || kind == "all" || kind.hasPrefix("function") {
            if let fns = try? queryTabular("""
                SELECT name, origin, create_query FROM system.functions
                WHERE origin = 'SQLUserDefined' ORDER BY name LIMIT 200
                """, seconds: 10, maxRows: 200) {
                for r in fns.rows where r.count >= 3 {
                    items.append(JDBCExtendedObjectItem(name: r[0].value, schema: dbName, kind: "function", detail: r[1].value, definition: r[2].value))
                }
            }
        }
        return JDBCListExtendedObjectsResponse(objects: items)
    }

    func explainQuery(_ req: JDBCExplainQueryRequest) throws -> JDBCExplainQueryResponse {
        let sql = req.sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sql.isEmpty else { throw JDBCError(localizing: "请输入要分析执行计划的 SQL。") }
        let res = try queryTabular("EXPLAIN indexes = 1 \(sql)", seconds: 20, maxRows: 500)
        let lines = res.rows.compactMap { $0.first?.value }
        let nodes = lines.enumerated().map { idx, line in
            JDBCExplainPlanNode(
                id: String(idx + 1),
                operation: line.trimmingCharacters(in: .whitespaces),
                objectName: "",
                scanType: line.contains("ReadFromMergeTree") ? "MERGE TREE READ" : "PIPELINE STEP",
                rows: 0,
                cost: 0,
                filtered: 100,
                isHotspot: false,
                extra: "",
                suggestion: "",
                children: []
            )
        }
        return JDBCExplainQueryResponse(
            dialect: "CLICKHOUSE",
            rawText: lines.joined(separator: "\n"),
            totalCost: 0,
            hasFullTableScan: false,
            warnings: [],
            nodes: nodes
        )
    }
}
