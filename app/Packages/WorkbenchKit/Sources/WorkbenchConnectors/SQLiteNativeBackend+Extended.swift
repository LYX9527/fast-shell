import CryptoKit
import Foundation
import SQLite3
import WorkbenchCore

extension SQLiteNativeBackend {
    private static let aiSensitivePattern = try! NSRegularExpression(
        pattern: "(?i)password|passwd|pwd|credential|secret|token|api_key|apikey|private_key|access_key|salt|hash|email|mail|phone|mobile|tel|address|addr|ssn|sin|tax_id|id_card|idcard|identity|passport|credit_card|card_no|card_num|bank_account|iban|cvv|pin|biometric|salary|wage|latitude|longitude|gps"
    )

    func queryEx(_ sql: String, maxRows: Int, offset: Int) throws -> TabularResult {
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw JDBCError(localizing: "请输入 SQL（最多 64 KiB）。") }
        let clampedMax = min(max(maxRows, 1), 10_000)
        let clampedOffset = max(offset, 0)
        if !readWrite && !Self.isReadOnlyStatement(trimmed) {
            throw JDBCError(localizing: "当前 SQLite 连接处于只读保护模式，仅支持 SELECT / WITH / EXPLAIN / PRAGMA 读取。")
        }
        return try runStatement(trimmed, seconds: 45, limit: clampedMax, offset: clampedOffset, userAuthored: true)
    }

    func txControl(_ action: JDBCTxAction) throws -> Bool {
        guard let db else { throw JDBCError(localizing: "数据库连接已关闭。请重新打开。") }
        switch action {
        case .status:
            return sqlite3_get_autocommit(db) == 0
        case .begin:
            guard readWrite else {
                throw JDBCError(localizing: "当前 SQLite 连接处于只读保护模式，请先解锁读写模式。")
            }
            guard sqlite3_get_autocommit(db) != 0 else { return true }
            guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else {
                throw JDBCError("SQLite BEGIN: \(String(cString: sqlite3_errmsg(db)))")
            }
            return sqlite3_get_autocommit(db) == 0
        case .commit:
            guard sqlite3_get_autocommit(db) == 0 else { return false }
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                throw JDBCError("SQLite COMMIT: \(String(cString: sqlite3_errmsg(db)))")
            }
            return sqlite3_get_autocommit(db) == 0
        case .rollback:
            guard sqlite3_get_autocommit(db) == 0 else { return false }
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            return sqlite3_get_autocommit(db) == 0
        }
    }

    func exportData(_ req: JDBCExportRequest) throws -> JDBCExportResponse {
        guard let db else { throw JDBCError(localizing: "数据库连接已关闭。请重新打开。") }
        let querySQL: String
        let targetTable: String
        if let custom = req.sql?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            querySQL = custom
            targetTable = Self.quote(req.tableName?.isEmpty == false ? req.tableName! : "export_data")
        } else if let table = req.tableName?.trimmingCharacters(in: .whitespacesAndNewlines), !table.isEmpty {
            targetTable = Self.quote(table)
            querySQL = "SELECT * FROM \"main\".\(targetTable)"
        } else {
            throw JDBCError(localizing: "请选择要导出的表或提供 SQL 查询。")
        }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, querySQL, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw JDBCError("SQLite: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_stmt_readonly(stmt) != 0 else {
            throw JDBCError(localizing: "导出仅支持只读查询语句。")
        }
        let colCount = Int(sqlite3_column_count(stmt))
        guard colCount > 0 else { throw JDBCError(localizing: "查询未返回任何列。") }
        let columns = (0..<colCount).map { sqlite3_column_name(stmt, Int32($0)).map { String(cString: $0) } ?? "col_\($0)" }
        let maxRows = req.maxRows ?? 0
        var emitted: UInt64 = 0

        return try JDBCStreamingTransfer.exportRows(
            engine: .sqlite,
            targetTable: targetTable,
            columns: columns,
            destPath: req.destPath,
            format: req.format
        ) {
            if maxRows > 0 && emitted >= maxRows { return nil }
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return nil }
            guard rc == SQLITE_ROW else {
                throw JDBCError("SQLite: \(String(cString: sqlite3_errmsg(db)))")
            }
            emitted += 1
            return (0..<colCount).map { readColumnCell(stmt, index: Int32($0)) }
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
                if !readWrite && !Self.isReadOnlyStatement(stmt) {
                    throw JDBCError(localizing: "当前 SQLite 连接处于只读保护模式。")
                }
                _ = try runStatement(stmt, seconds: 60, limit: 1, userAuthored: true)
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
        guard readWrite, let db else {
            throw JDBCError(localizing: "当前 SQLite 连接处于只读保护模式，请先解锁读写模式。")
        }
        let (headers, rows) = try JDBCStreamingTransfer.parseImportRows(
            filePath: req.filePath,
            format: req.format,
            hasHeader: req.hasHeader,
            nullTokens: req.nullTokens
        )
        guard !rows.isEmpty else { return JDBCImportResponse(rowsImported: 0) }
        let tableColsResult = try runStatement(
            "SELECT name FROM pragma_table_xinfo(?1, 'main') WHERE hidden = 0 ORDER BY cid",
            bindings: [.text(req.table)], seconds: 10, limit: 256
        )
        let allTableCols = tableColsResult.rows.compactMap { $0.first?.value }
        guard !allTableCols.isEmpty else { throw JDBCError(localizing: "找不到目标表 \(req.table)。") }

        let targetCols: [String]
        if let headers, !headers.isEmpty {
            targetCols = headers
        } else {
            targetCols = Array(allTableCols.prefix(rows[0].count))
        }
        guard !targetCols.isEmpty else { return JDBCImportResponse(rowsImported: 0) }

        let quotedCols = targetCols.map(Self.quote).joined(separator: ", ")
        let placeholders = (1...targetCols.count).map { "?\($0)" }.joined(separator: ", ")
        let sql = "INSERT INTO \"main\".\(Self.quote(req.table)) (\(quotedCols)) VALUES (\(placeholders))"

        let wasInTx = sqlite3_get_autocommit(db) == 0
        if !wasInTx { _ = sqlite3_exec(db, "BEGIN", nil, nil, nil) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            if !wasInTx { _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
            throw JDBCError("SQLite: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var imported: Int64 = 0
        do {
            for row in rows {
                try Task.checkCancellation()
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                for idx in 0..<targetCols.count {
                    let val = idx < row.count ? row[idx] : nil
                    if let val {
                        sqlite3_bind_text(stmt, Int32(idx + 1), val, -1, transient)
                    } else {
                        sqlite3_bind_null(stmt, Int32(idx + 1))
                    }
                }
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw JDBCError("SQLite: \(String(cString: sqlite3_errmsg(db)))")
                }
                imported += 1
            }
            if !wasInTx {
                guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                    throw JDBCError("SQLite COMMIT: \(String(cString: sqlite3_errmsg(db)))")
                }
            }
        } catch {
            if !wasInTx { _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
            throw error
        }
        return JDBCImportResponse(rowsImported: imported)
    }

    func tableStructure(handle: UInt32?, table: String) throws -> JDBCTableStructure {
        let tableName: String
        if let handle, let obj = objects.first(where: { $0.id == handle }) {
            tableName = obj.name
        } else {
            tableName = table
        }
        let colRaw = try runStatement(
            "SELECT name, type, \"notnull\", dflt_value, pk FROM pragma_table_xinfo(?1, 'main') WHERE hidden <> 1 ORDER BY cid",
            bindings: [.text(tableName)], seconds: 10, limit: 256
        )
        guard !colRaw.rows.isEmpty else {
            throw JDBCError(localizing: "无法读取表 \(tableName) 的结构。")
        }
        let ddlRaw = try runStatement(
            "SELECT UPPER(COALESCE(sql, '')) FROM main.sqlite_schema WHERE name = ?1 AND type = 'table'",
            bindings: [.text(tableName)], seconds: 10, limit: 1
        )
        let upperDDL = ddlRaw.rows.first?.first?.value ?? ""
        let columns: [JDBCTableColumnStructure] = colRaw.rows.map { r in
            let pk = (Int(r[4].value) ?? 0) > 0
            let defVal: String? = r[3].kind == .null ? nil : r[3].value
            let autoInc = pk && (upperDDL.contains("AUTOINCREMENT") || r[1].value.uppercased() == "INTEGER")
            return JDBCTableColumnStructure(
                name: r[0].value,
                dataType: r[1].value,
                nullable: r[2].value == "0" && !pk,
                isPrimaryKey: pk,
                isAutoIncrement: autoInc,
                defaultValue: defVal,
                comment: ""
            )
        }

        let idxList = try runStatement(
            "SELECT name, \"unique\", origin FROM pragma_index_list(?1, 'main') ORDER BY seq",
            bindings: [.text(tableName)], seconds: 10, limit: 128
        )
        var indexes: [JDBCTableIndexStructure] = []
        for idxRow in idxList.rows where idxRow.count >= 3 {
            let idxName = idxRow[0].value
            let unique = idxRow[1].value != "0"
            let primary = idxRow[2].value == "pk"
            let info = try runStatement(
                "SELECT name FROM pragma_index_info(?1, 'main') ORDER BY seqno",
                bindings: [.text(idxName)], seconds: 10, limit: 64
            )
            let cols = info.rows.compactMap { $0.first?.value }.filter { !$0.isEmpty }
            indexes.append(JDBCTableIndexStructure(
                name: idxName,
                unique: unique,
                primary: primary,
                method: "BTREE",
                columns: cols
            ))
        }

        let fkRaw = try runStatement(
            "SELECT id, \"table\", \"from\", \"to\", on_update, on_delete FROM pragma_foreign_key_list(?1, 'main') ORDER BY id, seq",
            bindings: [.text(tableName)], seconds: 10, limit: 128
        )
        var fkOrder: [String] = []
        var fkMap: [String: JDBCTableForeignKeyStructure] = [:]
        for r in fkRaw.rows where r.count >= 6 {
            let keyID = "fk_\(tableName)_\(r[0].value)"
            if var existing = fkMap[keyID] {
                existing = JDBCTableForeignKeyStructure(
                    name: existing.name,
                    columns: existing.columns + [r[2].value],
                    refSchema: "main",
                    refTable: existing.refTable,
                    refColumns: existing.refColumns + [r[3].value],
                    onUpdate: existing.onUpdate,
                    onDelete: existing.onDelete
                )
                fkMap[keyID] = existing
            } else {
                fkOrder.append(keyID)
                fkMap[keyID] = JDBCTableForeignKeyStructure(
                    name: keyID,
                    columns: [r[2].value],
                    refSchema: "main",
                    refTable: r[1].value,
                    refColumns: [r[3].value],
                    onUpdate: r[4].value,
                    onDelete: r[5].value
                )
            }
        }
        return JDBCTableStructure(
            catalog: "",
            schema: "main",
            table: tableName,
            columns: columns,
            indexes: indexes,
            foreignKeys: fkOrder.compactMap { fkMap[$0] }
        )
    }

    func manageIndexOrFK(_ req: JDBCManageIndexOrFKRequest) throws -> String {
        let ddl: String
        switch req.action {
        case "createIndex":
            guard let idx = req.index, !idx.name.isEmpty, !idx.columns.isEmpty else {
                throw JDBCError(localizing: "请填写索引名称并选择索引列。")
            }
            let unique = idx.unique ? "UNIQUE " : ""
            let cols = idx.columns.map(Self.quote).joined(separator: ", ")
            ddl = "CREATE \(unique)INDEX \(Self.quote(idx.name)) ON \"main\".\(Self.quote(req.table)) (\(cols))"
        case "dropIndex":
            guard let idx = req.index, !idx.name.isEmpty else {
                throw JDBCError(localizing: "请选择要删除的索引。")
            }
            ddl = "DROP INDEX \"main\".\(Self.quote(idx.name))"
        default:
            throw JDBCError(localizing: "SQLite 不支持通过 ALTER TABLE 直接增删外键，请重建表。")
        }
        if req.apply {
            guard readWrite else {
                throw JDBCError(localizing: "当前 SQLite 连接处于只读保护模式，请先解锁读写模式。")
            }
            _ = try runStatement(ddl, seconds: 20, limit: 1)
        }
        return ddl + ";"
    }

    func aiSchemaUniversal(maxTables: Int) throws -> JDBCUniversalAISchema {
        let rels = objects.isEmpty ? try listRelations() : objects
        let limit = min(max(maxTables, 1), 500)
        var tables: [JDBCUniversalAITable] = []
        for obj in rels.prefix(limit) {
            let st = try tableStructure(handle: obj.id, table: obj.name)
            tables.append(JDBCUniversalAITable(
                schema: "main",
                name: obj.name,
                type: obj.type,
                comment: "",
                columns: st.columns.map {
                    JDBCUniversalAIColumn(name: $0.name, dataType: $0.dataType, nullable: $0.nullable,
                                          isPrimaryKey: $0.isPrimaryKey, comment: "")
                },
                foreignKeys: st.foreignKeys.map {
                    JDBCUniversalAIForeignKey(name: $0.name, columns: $0.columns, refSchema: $0.refSchema,
                                              refTable: $0.refTable, refColumns: $0.refColumns)
                }
            ))
        }
        return JDBCUniversalAISchema(engine: "SQLITE", database: "main", truncated: rels.count > limit, tables: tables)
    }

    func aiSampleUniversal(table: String, columns: [String], sampleLimit: Int) throws -> JDBCUniversalAISample {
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
            return JDBCUniversalAISample(schema: "main", table: table, sampleLimit: cap, totalRows: 0,
                                         skippedColumns: skipped, columns: [:])
        }
        let quoted = eligible.map(Self.quote).joined(separator: ", ")
        let res = try runStatement("SELECT \(quoted) FROM \"main\".\(Self.quote(table)) LIMIT \(cap)", seconds: 10, limit: cap)
        return Self.aggregateQualitativeSample(schema: "main", table: table, eligible: eligible, skipped: skipped,
                                               limit: cap, rows: res.rows)
    }

    static func aggregateQualitativeSample(schema: String, table: String, eligible: [String], skipped: [String],
                                           limit: Int, rows: [[TabularCell]]) -> JDBCUniversalAISample {
        let total = Int64(rows.count)
        var stats: [String: JDBCUniversalAIColumnSampleStats] = [:]
        for (idx, name) in eligible.enumerated() {
            var nulls: Int64 = 0
            var hasEmpty = false
            var digests: Set<SHA256Digest> = []
            for row in rows where idx < row.count {
                let cell = row[idx]
                if cell.kind == .null {
                    nulls += 1
                } else {
                    if cell.value.isEmpty { hasEmpty = true }
                    digests.insert(SHA256.hash(data: Data(cell.value.utf8)))
                }
            }
            stats[name] = JDBCUniversalAIColumnSampleStats(
                totalRows: total,
                nullCount: nulls,
                distinctCount: Int64(digests.count),
                hasEmptyString: hasEmpty
            )
        }
        return JDBCUniversalAISample(schema: schema, table: table, sampleLimit: limit, totalRows: total,
                                     skippedColumns: skipped, columns: stats)
    }
}
