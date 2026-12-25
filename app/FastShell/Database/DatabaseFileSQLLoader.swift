import Foundation
import SQLite3
import WorkbenchCore

struct MountedFileSQLTable: Identifiable, Equatable, Sendable {
    let id = UUID()
    let tableName: String
    let sourceURL: URL
    let formatLabel: String
    let columns: [String]
    let rowCount: Int
}

/// In-memory zero-import SQL analytics loader supporting Parquet, CSV, TSV, JSONL/NDJSON, and JSON array files.
final class DatabaseFileSQLEngine: @unchecked Sendable {
    struct EngineError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private var db: OpaquePointer?

    init() throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(":memory:", &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let handle else {
            throw EngineError(message: WorkbenchLocalization.string("无法初始化内存 SQL 分析引擎。"))
        }
        self.db = handle
    }

    deinit {
        if let db { sqlite3_close_v2(db) }
    }

    func mountFile(at url: URL, preferredTableName: String? = nil) throws -> MountedFileSQLTable {
        guard let db else { throw EngineError(message: WorkbenchLocalization.string("内存引擎未就绪。")) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let ext = url.pathExtension.lowercased()
        let baseName = sanitizeTableName(preferredTableName ?? url.deletingPathExtension().lastPathComponent)
        let (formatLabel, headers, rows) = try readDataset(url: url, ext: ext)
        guard !headers.isEmpty else {
            throw EngineError(message: WorkbenchLocalization.string("文件「\(url.lastPathComponent)」未包含可识别的列。"))
        }

        let cleanHeaders = deduplicateColumns(headers)
        let colTypes = inferColumnTypes(columns: cleanHeaders.count, rows: rows)
        _ = sqlite3_exec(db, "DROP TABLE IF EXISTS \(quote(baseName))", nil, nil, nil)

        let colDefs = zip(cleanHeaders, colTypes).map { "\(quote($0)) \($1)" }.joined(separator: ", ")
        let createSQL = "CREATE TABLE \(quote(baseName)) (\(colDefs))"
        guard sqlite3_exec(db, createSQL, nil, nil, nil) == SQLITE_OK else {
            throw EngineError(message: String(cString: sqlite3_errmsg(db)))
        }

        if !rows.isEmpty {
            let placeholders = (1...cleanHeaders.count).map { "?\($0)" }.joined(separator: ", ")
            let insertSQL = "INSERT INTO \(quote(baseName)) VALUES (\(placeholders))"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw EngineError(message: String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            _ = sqlite3_exec(db, "BEGIN", nil, nil, nil)
            for row in rows {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                for idx in 0..<cleanHeaders.count {
                    let val = idx < row.count ? row[idx] : nil
                    if let val {
                        if colTypes[idx] == "INTEGER", let iv = Int64(val) {
                            sqlite3_bind_int64(stmt, Int32(idx + 1), iv)
                        } else if colTypes[idx] == "REAL", let dv = Double(val), dv.isFinite {
                            sqlite3_bind_double(stmt, Int32(idx + 1), dv)
                        } else {
                            sqlite3_bind_text(stmt, Int32(idx + 1), val, -1, transient)
                        }
                    } else {
                        sqlite3_bind_null(stmt, Int32(idx + 1))
                    }
                }
                _ = sqlite3_step(stmt)
            }
            _ = sqlite3_exec(db, "COMMIT", nil, nil, nil)
        }

        return MountedFileSQLTable(
            tableName: baseName,
            sourceURL: url,
            formatLabel: formatLabel,
            columns: cleanHeaders,
            rowCount: rows.count
        )
    }

    func query(_ sql: String, maxRows: Int = 2_000) throws -> TabularResult {
        guard let db else { throw EngineError(message: WorkbenchLocalization.string("内存引擎未就绪。")) }
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw EngineError(message: WorkbenchLocalization.string("请输入 SQL 查询语句。")) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, trimmed, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw EngineError(message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        let colCount = Int(sqlite3_column_count(stmt))
        if colCount == 0 {
            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
                throw EngineError(message: String(cString: sqlite3_errmsg(db)))
            }
            return TabularResult(columns: [], rows: [], truncated: false, updates: Int64(sqlite3_changes(db)))
        }
        let cols = (0..<colCount).map {
            sqlite3_column_name(stmt, Int32($0)).map { String(cString: $0) } ?? "col_\($0 + 1)"
        }
        var rows: [[TabularCell]] = []
        var truncated = false
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                throw EngineError(message: String(cString: sqlite3_errmsg(db)))
            }
            if rows.count >= maxRows {
                truncated = true
                break
            }
            let cells: [TabularCell] = (0..<colCount).map { idx in
                let t = sqlite3_column_type(stmt, Int32(idx))
                switch t {
                case SQLITE_NULL:
                    return TabularCell(kind: .null, value: "")
                case SQLITE_INTEGER:
                    return TabularCell(kind: .number, value: String(sqlite3_column_int64(stmt, Int32(idx))))
                case SQLITE_FLOAT:
                    return TabularCell(kind: .number, value: String(sqlite3_column_double(stmt, Int32(idx))))
                default:
                    let str = sqlite3_column_text(stmt, Int32(idx)).map { String(cString: $0) } ?? ""
                    return TabularCell(kind: .text, value: str)
                }
            }
            rows.append(cells)
        }
        return TabularResult(columns: cols, rows: rows, truncated: truncated, updates: -1)
    }

    // MARK: - Multi-Format Dataset Readers (Parquet / CSV / TSV / JSONL / JSON)

    private func readDataset(url: URL, ext: String) throws -> (String, [String], [[String?]]) {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        if ext == "parquet" || (data.count >= 8 && data.prefix(4) == Data("PAR1".utf8) && data.suffix(4) == Data("PAR1".utf8)) {
            let (cols, rows) = try readParquetFile(url: url, data: data)
            return ("Parquet", cols, rows)
        }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw EngineError(message: WorkbenchLocalization.string("无法按文本或 Parquet 解码文件。"))
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if ext == "json" || trimmed.hasPrefix("[") {
            let (cols, rows) = try parseJSONObjects(data: Data(trimmed.utf8), isLines: false)
            return ("JSON", cols, rows)
        }
        if ext == "jsonl" || ext == "ndjson" || trimmed.hasPrefix("{") {
            let (cols, rows) = try parseJSONObjects(data: Data(trimmed.utf8), isLines: true)
            return ("JSONL", cols, rows)
        }
        let delimiter: Character = (ext == "tsv" || (!trimmed.contains(",") && trimmed.contains("\t"))) ? "\t" : ","
        let parsed = parseDelimited(text, delimiter: delimiter)
        guard let header = parsed.first else { return (delimiter == "\t" ? "TSV" : "CSV", [], []) }
        let rows: [[String?]] = parsed.dropFirst().map { r in
            r.map { $0.isEmpty || $0 == "NULL" || $0 == "\\N" ? nil : $0 }
        }
        return (delimiter == "\t" ? "TSV" : "CSV", header, rows)
    }

    private func parseJSONObjects(data: Data, isLines: Bool) throws -> ([String], [[String?]]) {
        var objects: [[String: Any]] = []
        if !isLines, let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            objects = arr
        } else if let text = String(data: data, encoding: .utf8) {
            for line in text.split(whereSeparator: \.isNewline) {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.isEmpty { continue }
                if let obj = (try? JSONSerialization.jsonObject(with: Data(t.utf8))) as? [String: Any] {
                    objects.append(obj)
                }
            }
        }
        guard let first = objects.first else { return ([], []) }
        var keys = Array(first.keys).sorted()
        var seen = Set(keys)
        for item in objects.dropFirst().prefix(500) {
            for k in item.keys.sorted() where seen.insert(k).inserted { keys.append(k) }
        }
        let rows: [[String?]] = objects.map { obj in
            keys.map { k -> String? in
                guard let v = obj[k], !(v is NSNull) else { return nil }
                if let s = v as? String { return s }
                if let n = v as? NSNumber { return n.stringValue }
                if JSONSerialization.isValidJSONObject(v), let d = try? JSONSerialization.data(withJSONObject: v) {
                    return String(decoding: d, as: UTF8.self)
                }
                return "\(v)"
            }
        }
        return (keys, rows)
    }

    private func readParquetFile(url: URL, data: Data) throws -> ([String], [[String?]]) {
        guard data.count >= 12, data.prefix(4) == Data("PAR1".utf8), data.suffix(4) == Data("PAR1".utf8) else {
            throw EngineError(message: WorkbenchLocalization.string("无效的 Apache Parquet 文件魔数 (PAR1)。"))
        }
        // Try local duckdb / python3 pyarrow/pandas/parquet converter first if installed for compressed ZSTD/Snappy blocks,
        // and fall back to pure-Swift uncompressed PLAIN Parquet column decoder!
        if let converted = tryExternalParquetToJSONL(url: url), !converted.0.isEmpty {
            return converted
        }
        return try ParquetPlainDecoder.decode(data)
    }

    private func tryExternalParquetToJSONL(url: URL) -> ([String], [[String?]])? {
        if FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/duckdb") || FileManager.default.isExecutableFile(atPath: "/usr/local/bin/duckdb") {
            let bin = FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/duckdb") ? "/opt/homebrew/bin/duckdb" : "/usr/local/bin/duckdb"
            let escaped = url.path.replacingOccurrences(of: "'", with: "''")
            if let out = runCLI(bin, args: ["-json", "-c", "SELECT * FROM read_parquet('\(escaped)') LIMIT 50000"]),
               let res = try? parseJSONObjects(data: out, isLines: false), !res.0.isEmpty {
                return res
            }
        }
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") {
            let script = """
            import sys, json
            p = sys.argv[1]
            try:
                import pyarrow.parquet as pq
                t = pq.read_table(p).slice(0, 50000)
                for r in t.to_pylist(): print(json.dumps(r, default=str))
            except Exception:
                import duckdb
                rel = duckdb.sql("SELECT * FROM read_parquet(" + repr(p) + ") LIMIT 50000")
                cols = rel.columns
                for row in rel.fetchall():
                    print(json.dumps(dict(zip(cols, row)), default=str))
            """
            if let out = runCLI("/usr/bin/python3", args: ["-c", script, url.path]),
               let res = try? parseJSONObjects(data: out, isLines: true), !res.0.isEmpty {
                return res
            }
        }
        return nil
    }

    private func runCLI(_ bin: String, args: [String]) -> Data? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 && !data.isEmpty ? data : nil
    }

    private func parseDelimited(_ text: String, delimiter: Character) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if inQuotes {
                if c == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" { field.append("\""); i += 2; continue }
                    inQuotes = false
                } else { field.append(c) }
            } else if c == "\"" && field.isEmpty {
                inQuotes = true
            } else if c == delimiter {
                row.append(field); field = ""
            } else if c == "\r\n" || c == "\n" || c == "\r" {
                row.append(field); field = ""
                if !(row.count == 1 && row[0].isEmpty) { rows.append(row) }
                row = []
            } else {
                field.append(c)
            }
            i += 1
        }
        if !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
        return rows
    }

    private func sanitizeTableName(_ raw: String) -> String {
        let cleaned = raw.map { ($0.isLetter || $0.isNumber || $0 == "_") ? $0 : Character("_") }
        var name = String(cleaned)
        if name.isEmpty || name.first?.isNumber == true { name = "t_" + name }
        return String(name.prefix(64))
    }

    private func deduplicateColumns(_ cols: [String]) -> [String] {
        var seen: [String: Int] = [:]
        return cols.enumerated().map { idx, raw in
            let base = raw.trimmingCharacters(in: .whitespaces).isEmpty ? "col_\(idx + 1)" : raw.trimmingCharacters(in: .whitespaces)
            let count = seen[base.lowercased(), default: 0] + 1
            seen[base.lowercased()] = count
            return count == 1 ? base : "\(base)_\(count)"
        }
    }

    private func inferColumnTypes(columns: Int, rows: [[String?]]) -> [String] {
        let sample = rows.prefix(200)
        return (0..<columns).map { col in
            var sawValue = false
            var allInt = true
            var allReal = true
            for row in sample where col < row.count {
                guard let val = row[col], !val.isEmpty else { continue }
                sawValue = true
                if Int64(val) == nil { allInt = false }
                if Double(val)?.isFinite != true { allReal = false }
            }
            guard sawValue else { return "TEXT" }
            if allInt { return "INTEGER" }
            if allReal { return "REAL" }
            return "TEXT"
        }
    }

    private func quote(_ ident: String) -> String {
        "\"" + ident.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
