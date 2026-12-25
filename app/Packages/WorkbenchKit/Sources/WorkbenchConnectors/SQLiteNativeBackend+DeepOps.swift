import Foundation
import SQLite3
import WorkbenchCore

extension SQLiteNativeBackend {
    func fetchFullLob(_ req: JDBCFetchFullLobRequest) throws -> JDBCFetchFullLobResponse {
        guard let db else { throw JDBCError(localizing: "数据库连接已关闭。请重新打开。") }
        guard !req.table.isEmpty, !req.column.isEmpty,
              !req.pkColumns.isEmpty, req.pkColumns.count == req.pkValues.count else {
            throw JDBCError(localizing: "无法定位完整大字段：缺少主键条件。")
        }
        let whereClause = req.pkColumns.enumerated().map { idx, col in
            "\(Self.quote(col)) = ?\(idx + 1)"
        }.joined(separator: " AND ")
        let sql = "SELECT \(Self.quote(req.column)) FROM \"main\".\(Self.quote(req.table)) WHERE \(whereClause) LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw JDBCError("SQLite: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (idx, val) in req.pkValues.enumerated() {
            sqlite3_bind_text(stmt, Int32(idx + 1), val, -1, transient)
        }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_ROW else {
            return JDBCFetchFullLobResponse(isNull: true, byteLength: 0, mime: "text/plain", encoding: "utf8", data: "")
        }
        let colType = sqlite3_column_type(stmt, 0)
        if colType == SQLITE_NULL {
            return JDBCFetchFullLobResponse(isNull: true, byteLength: 0, mime: "text/plain", encoding: "utf8", data: "")
        }
        let byteLen = Int(sqlite3_column_bytes(stmt, 0))
        guard byteLen <= 16 * 1024 * 1024 else {
            throw JDBCError(localizing: "大字段超过 16 MiB 预览安全上限。")
        }
        if colType == SQLITE_BLOB {
            let raw: Data = if byteLen > 0, let ptr = sqlite3_column_blob(stmt, 0) {
                Data(bytes: ptr, count: byteLen)
            } else {
                Data()
            }
            return JDBCFetchFullLobResponse(
                isNull: false,
                byteLength: raw.count,
                mime: Self.sniffMimeType(raw),
                encoding: "base64",
                data: raw.base64EncodedString()
            )
        }
        let text: String = if let cstr = sqlite3_column_text(stmt, 0) {
            String(cString: cstr)
        } else {
            ""
        }
        let mime = (text.trimmingCharacters(in: .whitespaces).hasPrefix("{") || text.trimmingCharacters(in: .whitespaces).hasPrefix("["))
            ? "application/json" : "text/plain"
        return JDBCFetchFullLobResponse(
            isNull: false,
            byteLength: text.utf8.count,
            mime: mime,
            encoding: "utf8",
            data: text
        )
    }

    func listExtendedObjects(_ req: JDBCListExtendedObjectsRequest) throws -> JDBCListExtendedObjectsResponse {
        let kind = req.kind.lowercased().trimmingCharacters(in: .whitespaces)
        guard kind.isEmpty || kind == "all" || kind == "triggers" || kind == "trigger" else {
            return JDBCListExtendedObjectsResponse(objects: [])
        }
        let res = try runStatement(
            "SELECT name, tbl_name, COALESCE(sql, '') FROM main.sqlite_schema WHERE type = 'trigger' ORDER BY name LIMIT 500",
            seconds: 10, limit: 500
        )
        let items = res.rows.compactMap { row -> JDBCExtendedObjectItem? in
            guard row.count >= 3 else { return nil }
            return JDBCExtendedObjectItem(
                name: row[0].value,
                schema: "main",
                kind: "trigger",
                detail: "ON \(row[1].value)",
                definition: row[2].value
            )
        }
        return JDBCListExtendedObjectsResponse(objects: items)
    }

    func explainQuery(_ req: JDBCExplainQueryRequest) throws -> JDBCExplainQueryResponse {
        let sql = req.sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sql.isEmpty else { throw JDBCError(localizing: "请输入要分析执行计划的 SQL。") }
        let res = try runStatement("EXPLAIN QUERY PLAN \(sql)", seconds: 15, limit: 500)
        // Rows: id, parent, notused, detail
        struct RawRow {
            let id: Int
            let parent: Int
            let detail: String
        }
        var rawRows: [RawRow] = []
        var rawLines: [String] = []
        for row in res.rows where row.count >= 4 {
            let id = Int(row[0].value) ?? 0
            let parent = Int(row[1].value) ?? 0
            let detail = row[3].value
            rawRows.append(RawRow(id: id, parent: parent, detail: detail))
            rawLines.append("\(id) | parent=\(parent) | \(detail)")
        }
        func buildTree(parentID: Int) -> [JDBCExplainPlanNode] {
            rawRows.filter { $0.parent == parentID }.map { item in
                let upper = item.detail.uppercased()
                let isScan = upper.hasPrefix("SCAN ") && !upper.contains("USING COVERING INDEX") && !upper.contains("USING INDEX")
                let scanType = isScan ? "FULL TABLE SCAN" : (upper.contains("INDEX") ? "INDEX SEARCH" : "PLAN STEP")
                let suggestion = isScan ? "检测到无索引全表扫描 (SCAN)，建议为过滤或连接列建立索引。" : ""
                return JDBCExplainPlanNode(
                    id: String(item.id),
                    operation: item.detail,
                    objectName: "",
                    scanType: scanType,
                    rows: 0,
                    cost: 0,
                    filtered: 100,
                    isHotspot: isScan,
                    extra: "",
                    suggestion: suggestion,
                    children: buildTree(parentID: item.id)
                )
            }
        }

        let roots = buildTree(parentID: 0)
        let scanCounter = rawRows.filter {
            let upper = $0.detail.uppercased()
            return upper.hasPrefix("SCAN ") && !upper.contains("USING COVERING INDEX") && !upper.contains("USING INDEX")
        }.count
        let hasFullScan = scanCounter > 0
        let warnings: [String] = hasFullScan ? ["SQLite EXPLAIN QUERY PLAN 检测到 \(scanCounter) 处全表扫描 (SCAN)。"] : []
        return JDBCExplainQueryResponse(
            dialect: "SQLITE",
            rawText: rawLines.joined(separator: "\n"),
            totalCost: 0,
            hasFullTableScan: hasFullScan,
            warnings: warnings,
            nodes: roots
        )
    }

    func dumpDatabase(_ req: JDBCDumpDatabaseRequest) throws -> JDBCDumpDatabaseResponse {
        guard let db else { throw JDBCError(localizing: "数据库连接已关闭。请重新打开。") }
        let outURL = URL(fileURLWithPath: req.outputPath)
        try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: outURL)
        defer { try? handle.close() }

        var written: Int64 = 0
        func emit(_ text: String) throws {
            let d = Data(text.utf8)
            try handle.write(contentsOf: d)
            written += Int64(d.count)
        }

        let allTablesRes = try runStatement(
            "SELECT name, COALESCE(sql, '') FROM main.sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
            seconds: 15, limit: 2000
        )
        let filterSet = req.tables.map(Set.init)
        let selected = allTablesRes.rows.filter { row in
            guard let name = row.first?.value else { return false }
            return filterSet == nil || filterSet!.isEmpty || filterSet!.contains(name)
        }

        try emit("-- FastShell SQLite Full Dump\n-- Generated at \(Date().ISO8601Format())\nPRAGMA foreign_keys = OFF;\nBEGIN TRANSACTION;\n\n")
        var tablesDumped = 0
        var rowsDumped: Int64 = 0

        for tableRow in selected where tableRow.count >= 2 {
            try Task.checkCancellation()
            let tableName = tableRow[0].value
            let createDDL = tableRow[1].value
            if req.includeDrop {
                try emit("DROP TABLE IF EXISTS \(Self.quote(tableName));\n")
            }
            if !createDDL.isEmpty {
                try emit("\(createDDL);\n\n")
            }
            tablesDumped += 1

            if req.includeData {
                var stmt: OpaquePointer?
                let q = "SELECT * FROM \"main\".\(Self.quote(tableName))"
                if sqlite3_prepare_v2(db, q, -1, &stmt, nil) == SQLITE_OK, let stmt {
                    defer { sqlite3_finalize(stmt) }
                    let colCount = Int(sqlite3_column_count(stmt))
                    let colNames = (0..<colCount).map {
                        Self.quote(sqlite3_column_name(stmt, Int32($0)).map { String(cString: $0) } ?? "c\($0)")
                    }.joined(separator: ", ")
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        try Task.checkCancellation()
                        let vals = (0..<colCount).map { idx in
                            JDBCStreamingTransfer.sqlLiteral(readColumnCell(stmt, index: Int32(idx)), engine: .sqlite)
                        }.joined(separator: ", ")
                        try emit("INSERT INTO \(Self.quote(tableName)) (\(colNames)) VALUES (\(vals));\n")
                        rowsDumped += 1
                    }
                    try emit("\n")
                }
            }
        }
        try emit("COMMIT;\nPRAGMA foreign_keys = ON;\n")
        try handle.synchronize()
        return JDBCDumpDatabaseResponse(
            tablesDumped: tablesDumped,
            rowsDumped: rowsDumped,
            bytesWritten: written,
            outputPath: req.outputPath
        )
    }

    static func sniffMimeType(_ bytes: Data) -> String {
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "image/png" }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
        if bytes.count >= 12, bytes.starts(with: [0x52, 0x49, 0x46, 0x46]),
           bytes[8..<12].elementsEqual([0x57, 0x45, 0x42, 0x50]) { return "image/webp" }
        if bytes.starts(with: [0x25, 0x50, 0x44, 0x46, 0x2D]) { return "application/pdf" }
        return "application/octet-stream"
    }
}
