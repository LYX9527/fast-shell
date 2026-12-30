import Darwin
import Foundation
import SQLite3
import WorkbenchCore

final class SQLiteNativeBackend {
    struct ColumnMeta {
        let name: String
        let position: Int
        let nativeType: String
        let affinity: Affinity
        let nullable: Bool
        let pkOrder: Int
        let hasDefault: Bool
        let isHiddenOrGenerated: Bool
    }

    enum Affinity {
        case integer, text, real, numeric, boolean, date, time, dateTime, blob
    }

    struct TableMeta {
        let object: JDBCObject
        let columns: [ColumnMeta]
        let keyIndices: [Int]
        let editCapable: Bool
    }

    struct Snapshot {
        let id: UInt32
        let table: TableMeta
        let rows: [[TabularCell]]
        let editableCells: [[Bool]]
        let deletableRows: [Bool]
        let createdAt: ContinuousClock.Instant
    }

    enum PendingMutation {
        case insert(table: TableMeta, columns: [Int], values: [String?], sql: String, payload: [JDBCInsertValue])
        case delete(snapshotID: UInt32, table: TableMeta, rows: [Int], keys: [[String]], originals: [[TabularCell]], sql: String)
    }

    private final class OperationGuard {
        let deadline: ContinuousClock.Instant
        init(seconds: Int) { self.deadline = .now + .seconds(seconds) }
        var stopped: Bool { Task.isCancelled || ContinuousClock.now >= deadline }
    }

    var db: OpaquePointer?
    var readWrite = false
    var editsAllowed = true
    var objects: [JDBCObject] = []
    private var nextHandle: UInt32 = 1
    var snapshots: [UInt32: Snapshot] = [:]
    var nextSnapshot: UInt32 = 1
    var pendingMutation: (plan: PendingMutation, createdAt: ContinuousClock.Instant)?

    var isClosed: Bool { db == nil }

    deinit { close() }

    func open(path rawPath: String, readWrite: Bool) throws {
        guard db == nil else { throw JDBCError(localizing: "连接参数无效。") }
        guard rawPath.hasPrefix("/"), !rawPath.utf8.contains(0) else {
            throw JDBCError(localizing: "请选择有效的 SQLite 数据库文件。")
        }
        // Foundation URLs on macOS preserve /var and /tmp symlinks instead of /private/var and /private/tmp,
        // which causes SQLITE_OPEN_NOFOLLOW to fail with SQLITE_CANTOPEN unless canonicalized via realpath.
        guard let resolvedPtr = Darwin.realpath(rawPath, nil) else {
            throw JDBCError(localizing: "无法打开 SQLite 文件。请确认文件存在、非符号链接且有读取权限。")
        }
        defer { Darwin.free(resolvedPtr) }
        guard let canonicalPath = String(validatingCString: resolvedPtr) else {
            throw JDBCError(localizing: "请选择有效的 SQLite 数据库文件。")
        }
        let fd = Darwin.open(canonicalPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw JDBCError(localizing: "无法打开 SQLite 文件。请确认文件存在、非符号链接且有读取权限。")
        }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw JDBCError(localizing: "请选择普通的 SQLite 数据库文件。")
        }
        var magic = [UInt8](repeating: 0, count: 16)
        let n = magic.withUnsafeMutableBytes { (ptr: UnsafeMutableRawBufferPointer) in
            Darwin.read(fd, ptr.baseAddress, 16)
        }
        let expected = Array("SQLite format 3\0".utf8)
        guard n == 16, magic == expected else {
            throw JDBCError(localizing: "所选文件不是有效的 SQLite 3 数据库。")
        }

        var handle: OpaquePointer?
        let openFlags = (readWrite ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY)
            | SQLITE_OPEN_PRIVATECACHE | SQLITE_OPEN_NOFOLLOW
        let rc = sqlite3_open_v2(canonicalPath, &handle, openFlags, nil)
        guard rc == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw JDBCError(localizing: readWrite ? "无法以读写模式打开 SQLite 文件，请检查文件写权限。" : "无法打开 SQLite 文件。")
        }

        sqlite3_busy_timeout(handle, 2500)
        sqlite3_limit(handle, SQLITE_LIMIT_ATTACHED, 0)
        let pragmas = readWrite
            ? "PRAGMA trusted_schema = OFF; PRAGMA query_only = OFF; PRAGMA foreign_keys = ON; PRAGMA temp_store = MEMORY;"
            : "PRAGMA trusted_schema = OFF; PRAGMA query_only = ON; PRAGMA temp_store = MEMORY;"
        guard sqlite3_exec(handle, pragmas, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            throw JDBCError(localizing: "无法初始化 SQLite 安全连接配置。")
        }

        self.db = handle
        self.readWrite = readWrite
        self.editsAllowed = readWrite
        // Verify readable schema header immediately
        _ = try runStatement("SELECT count(*) FROM main.sqlite_schema", seconds: 8, limit: 1)
    }

    func close() {
        snapshots.removeAll()
        pendingMutation = nil
        objects.removeAll()
        if let current = db {
            db = nil
            sqlite3_close_v2(current)
        }
    }

    func listRelations() throws -> [JDBCObject] {
        let res = try runStatement("""
            SELECT name, UPPER(type) FROM main.sqlite_schema
            WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%'
            ORDER BY name LIMIT 16000
            """, seconds: 15, limit: 16_000)
        snapshots.removeAll()
        pendingMutation = nil
        var list: [JDBCObject] = []
        list.reserveCapacity(res.rows.count)
        for row in res.rows where row.count >= 2 {
            let id = nextHandle
            nextHandle &+= 1
            if nextHandle == 0 { nextHandle = 1 }
            list.append(JDBCObject(id: id, catalog: "", schema: "main", name: row[0].value, type: row[1].value))
        }
        self.objects = list
        return list
    }

    func requireObject(_ id: UInt32) throws -> JDBCObject {
        guard let found = objects.first(where: { $0.id == id }) else {
            throw JDBCError(localizing: "该表或视图不再可用。请刷新左侧对象树。")
        }
        return found
    }

    func columns(of id: UInt32, preserveSnapshots: Bool) throws -> TabularResult {
        if !preserveSnapshots {
            snapshots.removeAll()
            pendingMutation = nil
        }
        let obj = try requireObject(id)
        let raw = try runStatement(
            "SELECT name, type, \"notnull\", cid + 1 FROM pragma_table_xinfo(?1, 'main') WHERE hidden <> 1 ORDER BY cid LIMIT 500",
            bindings: [.text(obj.name)], seconds: 15, limit: 500
        )
        let rows: [[TabularCell]] = raw.rows.map { r in
            let nullable = (r[2].value == "0") ? "YES" : "NO"
            return [
                TabularCell(kind: .text, value: r[0].value),
                TabularCell(kind: .text, value: r[1].value),
                TabularCell(kind: .text, value: nullable),
                TabularCell(kind: .number, value: r[3].value),
                TabularCell(kind: .text, value: "")
            ]
        }
        return TabularResult(columns: ["Name", "Type", "Nullable", "Position", "Comment"],
                             rows: rows, truncated: raw.truncated, updates: -1)
    }

    func definition(of id: UInt32, preserveSnapshots: Bool) throws -> JDBCDDL {
        if !preserveSnapshots {
            snapshots.removeAll()
            pendingMutation = nil
        }
        let obj = try requireObject(id)
        let kind: String
        switch obj.type {
        case "TABLE", "BASE TABLE": kind = "table"
        case "VIEW": kind = "view"
        default: throw JDBCError(localizing: "此数据库对象不能显示建表或建视图语句。")
        }
        let res = try runStatement(
            "SELECT sql FROM main.sqlite_schema WHERE name = ?1 AND type = ?2",
            bindings: [.text(obj.name), .text(kind)], seconds: 15, limit: 1
        )
        guard let text = res.rows.first?.first?.value, !text.isEmpty else {
            throw JDBCError(localizing: "无法读取此对象的建表或建视图语句。")
        }
        let utf8 = Array(text.utf8)
        let cap = 64 * 1024
        if utf8.count <= cap {
            return JDBCDDL(approximate: false, truncated: false, text: text)
        }
        var len = cap
        while len > 0 && (utf8[len] & 0xc0) == 0x80 { len -= 1 }
        return JDBCDDL(approximate: false, truncated: true, text: String(decoding: utf8[0..<len], as: UTF8.self))
    }

    func executeQuery(_ sql: String) throws -> TabularResult {
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw JDBCError(localizing: "请输入 SQL（最多 64 KiB）。") }
        if !readWrite && !Self.isReadOnlyStatement(trimmed) {
            throw JDBCError(localizing: "当前 SQLite 连接处于只读保护模式，仅支持 SELECT / WITH / EXPLAIN / PRAGMA 读取。可在新建或编辑连接时开启读写模式。")
        }
        snapshots.removeAll()
        pendingMutation = nil
        if readWrite {
            // Keep table browser mutations available unless user explicitly started an open transaction
        }
        return try runStatement(sql, seconds: 22, limit: 500, userAuthored: true)
    }

    func browse(_ id: UInt32, _ options: JDBCTableRequest) throws -> JDBCTablePage {
        pendingMutation = nil
        let obj = try requireObject(id)
        let meta = try inspectTable(obj)
        let colList = meta.columns.map { Self.quote($0.name) }.joined(separator: ", ")
        var sql = "SELECT \(colList) FROM \"main\".\(Self.quote(obj.name))"
        var bindings: [BindValue] = []

        if !options.filters.isEmpty {
            var clauses: [String] = []
            for f in options.filters {
                guard meta.columns.indices.contains(f.column) else {
                    throw JDBCError(localizing: "筛选或编辑值与字段类型不匹配。请核对输入和运算符。")
                }
                let col = meta.columns[f.column]
                let qcol = Self.quote(col.name)
                switch f.operation {
                case .isNull:
                    clauses.append("\(qcol) IS NULL")
                case .isNotNull:
                    clauses.append("\(qcol) IS NOT NULL")
                case .contains, .startsWith, .endsWith, .doesNotContain:
                    guard col.affinity == .text else {
                        throw JDBCError(localizing: "筛选或编辑值与字段类型不匹配。请核对输入和运算符。")
                    }
                    let escaped = f.value
                        .replacingOccurrences(of: "!", with: "!!")
                        .replacingOccurrences(of: "%", with: "!%")
                        .replacingOccurrences(of: "_", with: "!_")
                    let pat = (f.operation == .startsWith ? "" : "%") + escaped + (f.operation == .endsWith ? "" : "%")
                    bindings.append(.text(pat))
                    let op = f.operation == .doesNotContain ? "NOT LIKE" : "LIKE"
                    clauses.append("\(qcol) \(op) ?\(bindings.count) ESCAPE '!'")
                case .between:
                    let b1 = try Self.parseTyped(col, f.value)
                    let b2 = try Self.parseTyped(col, f.upperValue)
                    bindings.append(b1)
                    let i1 = bindings.count
                    bindings.append(b2)
                    let i2 = bindings.count
                    clauses.append("\(qcol) BETWEEN ?\(i1) AND ?\(i2)")
                default:
                    let b1 = try Self.parseTyped(col, f.value)
                    bindings.append(b1)
                    let opStr: String = switch f.operation {
                    case .equal: "="
                    case .notEqual: "<>"
                    case .less: "<"
                    case .lessOrEqual: "<="
                    case .greater: ">"
                    case .greaterOrEqual: ">="
                    default: "="
                    }
                    clauses.append("\(qcol) \(opStr) ?\(bindings.count)")
                }
            }
            let joiner = options.matchAny ? " OR " : " AND "
            sql += " WHERE (" + clauses.joined(separator: joiner) + ")"
        }

        var orderClauses: [String] = []
        if !options.sorts.isEmpty {
            var ordered = Set<Int>()
            for s in options.sorts {
                guard meta.columns.indices.contains(s.column) else {
                    throw JDBCError(localizing: "筛选、排序或分页参数无效。")
                }
                if ordered.insert(s.column).inserted {
                    orderClauses.append("\(Self.quote(meta.columns[s.column].name)) \(s.ascending ? "ASC" : "DESC")")
                }
            }
            for k in meta.keyIndices where ordered.insert(k).inserted {
                orderClauses.append("\(Self.quote(meta.columns[k].name)) ASC")
            }
        }
        if !orderClauses.isEmpty {
            sql += " ORDER BY " + orderClauses.joined(separator: ", ")
        }
        let displaySQL = sql + " LIMIT \(options.size + 1) OFFSET \(options.offset)"
        let result = try runStatement(displaySQL, bindings: bindings, seconds: 35, limit: options.size, cellLimit: 1_048_576)

        guard readWrite && editsAllowed && meta.editCapable else {
            return JDBCTablePage(snapshot: 0, editable: [], editableCells: [], insertColumns: [],
                                 deletableRows: [], sql: displaySQL, result: result)
        }

        let colCount = meta.columns.count
        var colEditable = Array(repeating: false, count: colCount)
        var cellMatrix: [[Bool]] = []
        var flatEditableCells: [Bool] = []
        var deletableRows: [Bool] = []
        var anyCellEditable = false
        var anyRowDeletable = false

        let keySet = Set(meta.keyIndices)
        for row in result.rows {
            let hasValidPK = meta.keyIndices.allSatisfy { idx in
                idx < row.count && (row[idx].kind == .text || row[idx].kind == .number) && row[idx].value.utf8.count <= 512
            }
            let completeRow = row.count == colCount && row.allSatisfy { $0.kind != .oversized }
            let rowDeletable = hasValidPK && completeRow
            deletableRows.append(rowDeletable)
            if rowDeletable { anyRowDeletable = true }

            var rowFlags = Array(repeating: false, count: colCount)
            if hasValidPK {
                for c in 0..<colCount {
                    let colMeta = meta.columns[c]
                    if !colMeta.isHiddenOrGenerated && colMeta.affinity != .blob && !keySet.contains(c) && row[c].kind != .oversized {
                        rowFlags[c] = true
                        colEditable[c] = true
                        anyCellEditable = true
                    }
                }
            }
            cellMatrix.append(rowFlags)
            flatEditableCells.append(contentsOf: rowFlags)
        }

        var insertCols: [JDBCInsertColumn] = []
        for (idx, col) in meta.columns.enumerated() {
            let supply = !col.isHiddenOrGenerated && col.affinity != .blob
            // SQLite INTEGER PRIMARY KEY auto-generates rowid when omitted
            let autoRowID = keySet.contains(idx) && meta.keyIndices.count == 1 && col.affinity == .integer
            let omit = !supply || col.nullable || col.hasDefault || autoRowID
            if !supply && !omit {
                insertCols.removeAll()
                break
            }
            var flag = JDBCInsertColumn(rawValue: 0)
            if supply {
                flag.insert(.writable)
                if col.nullable || autoRowID { flag.insert(.nullable) }
            }
            if omit { flag.insert(.omittable) }
            insertCols.append(flag)
        }

        var snapID: UInt32 = 0
        if anyCellEditable || anyRowDeletable {
            if snapshots.count >= 8, let oldest = snapshots.min(by: { $0.value.createdAt < $1.value.createdAt })?.key {
                snapshots.removeValue(forKey: oldest)
            }
            snapID = nextSnapshot
            nextSnapshot &+= 1
            if nextSnapshot == 0 { nextSnapshot = 1 }
            snapshots[snapID] = Snapshot(id: snapID, table: meta, rows: result.rows,
                                         editableCells: cellMatrix, deletableRows: deletableRows,
                                         createdAt: .now)
        }

        return JDBCTablePage(
            snapshot: snapID,
            editable: snapID == 0 ? [] : colEditable,
            editableCells: snapID == 0 ? [] : flatEditableCells,
            insertColumns: insertCols,
            deletableRows: (snapID != 0 && anyRowDeletable) ? deletableRows : [],
            sql: displaySQL,
            result: result
        )
    }

    // MARK: - Helpers

    enum BindValue {
        case null
        case int64(Int64)
        case double(Double)
        case text(String)
    }

    func inspectTable(_ obj: JDBCObject) throws -> TableMeta {
        let raw = try runStatement(
            "SELECT cid, name, type, \"notnull\", dflt_value IS NOT NULL, pk, hidden FROM pragma_table_xinfo(?1, 'main') WHERE hidden <> 1 ORDER BY cid",
            bindings: [.text(obj.name)], seconds: 12, limit: 128
        )
        guard !raw.rows.isEmpty else {
            throw JDBCError(localizing: "无法读取此对象的列结构。")
        }
        var cols: [ColumnMeta] = []
        var pkPairs: [(order: Int, index: Int)] = []
        for (idx, r) in raw.rows.enumerated() {
            let nativeType = r[2].value
            let notNull = r[3].value != "0"
            let hasDef = r[4].value != "0"
            let pkOrd = Int(r[5].value) ?? 0
            let hidden = (Int(r[6].value) ?? 0) != 0
            let aff = Self.affinity(for: nativeType)
            cols.append(ColumnMeta(
                name: r[1].value,
                position: idx + 1,
                nativeType: nativeType,
                affinity: aff,
                nullable: !notNull && pkOrd == 0,
                pkOrder: pkOrd,
                hasDefault: hasDef,
                isHiddenOrGenerated: hidden
            ))
            if pkOrd > 0 { pkPairs.append((pkOrd, idx)) }
        }
        pkPairs.sort { $0.order < $1.order }
        let keys = pkPairs.map(\.index)
        let isBaseTable = obj.type == "TABLE" || obj.type == "BASE TABLE"
        let usableKeys = !keys.isEmpty && keys.allSatisfy { cols[$0].affinity != .blob }
        return TableMeta(object: obj, columns: cols, keyIndices: keys, editCapable: isBaseTable && usableKeys)
    }

    func runStatement(_ sql: String, bindings: [BindValue] = [], seconds: Int, limit: Int,
                      offset: Int = 0, userAuthored: Bool = false,
                      cellLimit: Int = JDBCGridLimits.cellBytes) throws -> TabularResult {
        try Task.checkCancellation()
        guard let db else { throw JDBCError(localizing: "数据库连接已关闭。请重新打开。") }

        let op = OperationGuard(seconds: seconds)
        let context = Unmanaged.passUnretained(op).toOpaque()
        sqlite3_progress_handler(db, 1024, { ctx in
            guard let ctx else { return 1 }
            return Unmanaged<OperationGuard>.fromOpaque(ctx).takeUnretainedValue().stopped ? 1 : 0
        }, context)
        defer { sqlite3_progress_handler(db, 0, nil, nil) }

        var stmt: OpaquePointer?
        var tail: UnsafePointer<CChar>?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, &tail)
        defer { if let stmt { sqlite3_finalize(stmt) } }
        if prepRC != SQLITE_OK {
            if op.stopped { try handleInterrupt(op) }
            let msg = String(cString: sqlite3_errmsg(db))
            if userAuthored {
                throw JDBCError(localizing: "SQLite 错误：\(msg)")
            }
            throw JDBCError(localizing: "SQLite 未执行该操作：\(msg)")
        }
        guard let stmt else {
            return TabularResult(columns: [], rows: [], truncated: false, updates: 0)
        }
        if userAuthored, let tail {
            let remaining = String(cString: tail).trimmingCharacters(in: .whitespacesAndNewlines)
            if !remaining.isEmpty && remaining != ";" {
                throw JDBCError(localizing: "每次只支持执行单条 SQL 语句。请选中单条语句分别执行。")
            }
        }
        if !readWrite && sqlite3_stmt_readonly(stmt) == 0 {
            throw JDBCError(localizing: "当前 SQLite 连接处于只读保护模式，仅支持只读查询。")
        }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (idx, b) in bindings.enumerated() {
            let pos = Int32(idx + 1)
            let rc: Int32 = switch b {
            case .null: sqlite3_bind_null(stmt, pos)
            case .int64(let n): sqlite3_bind_int64(stmt, pos, n)
            case .double(let d): sqlite3_bind_double(stmt, pos, d)
            case .text(let s): sqlite3_bind_text(stmt, pos, s, -1, transient)
            }
            guard rc == SQLITE_OK else {
                throw JDBCError(localizing: "SQLite 参数绑定失败。")
            }
        }

        let colCount = Int(sqlite3_column_count(stmt))
        guard colCount <= 128 else { throw JDBCError(localizing: "结果列数超过上限（最多 128 列）。") }

        if colCount == 0 {
            let stepRC = sqlite3_step(stmt)
            if stepRC == SQLITE_INTERRUPT { try handleInterrupt(op) }
            guard stepRC == SQLITE_DONE || stepRC == SQLITE_ROW else {
                let msg = String(cString: sqlite3_errmsg(db))
                throw JDBCError(localizing: "SQLite 执行失败：\(msg)")
            }
            let changes = Int64(sqlite3_changes64(db))
            return TabularResult(columns: [], rows: [], truncated: false, updates: changes)
        }

        var budget = JDBCGridLimits.replyBytes - 64
        var columns: [String] = []
        columns.reserveCapacity(colCount)
        for i in 0..<colCount {
            let name = sqlite3_column_name(stmt, Int32(i)).map { String(cString: $0) } ?? ""
            columns.append(name)
            budget -= 4 + name.utf8.count
            if budget < 0 { throw JDBCError(localizing: "单行数据超过读取上限。请查询较少的列再试。") }
        }

        var skipped = 0
        var rows: [[TabularCell]] = []
        var truncated = false
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            if rc == SQLITE_INTERRUPT { try handleInterrupt(op) }
            guard rc == SQLITE_ROW else {
                let msg = String(cString: sqlite3_errmsg(db))
                throw JDBCError(localizing: "SQLite 读取失败：\(msg)")
            }
            if skipped < offset {
                skipped += 1
                continue
            }
            if rows.count == limit {
                truncated = true
                break
            }
            var row: [TabularCell] = []
            row.reserveCapacity(colCount)
            var rowOverBudget = false
            for i in 0..<colCount {
                var cell = readColumnCell(stmt, index: Int32(i), cellLimit: cellLimit)
                var cost = 5 + cell.value.utf8.count
                if budget - cost < 0 {
                    if rows.isEmpty && budget >= 5 * (colCount - i) {
                        cell = TabularCell(kind: .oversized, value: "")
                        cost = 5
                    } else if rows.isEmpty {
                        throw JDBCError(localizing: "单行数据超过读取上限。请查询较少的列再试。")
                    } else {
                        truncated = true
                        rowOverBudget = true
                        break
                    }
                }
                budget -= cost
                row.append(cell)
            }
            if rowOverBudget { break }
            rows.append(row)
        }
        return TabularResult(columns: columns, rows: rows, truncated: truncated, updates: -1)
    }

    func readColumnCell(_ stmt: OpaquePointer, index: Int32, cellLimit: Int = JDBCGridLimits.cellBytes) -> TabularCell {
        switch sqlite3_column_type(stmt, index) {
        case SQLITE_NULL:
            return TabularCell(kind: .null, value: "")
        case SQLITE_INTEGER:
            return TabularCell(kind: .number, value: String(sqlite3_column_int64(stmt, index)))
        case SQLITE_FLOAT:
            let d = sqlite3_column_double(stmt, index)
            let s = d.isFinite ? String(d) : String(describing: d)
            return TabularCell(kind: .number, value: s)
        case SQLITE_BLOB:
            let byteCount = Int(sqlite3_column_bytes(stmt, index))
            if byteCount > cellLimit / 2 {
                return TabularCell(kind: .oversized, value: "")
            }
            guard byteCount > 0, let ptr = sqlite3_column_blob(stmt, index) else {
                return TabularCell(kind: .blob, value: "")
            }
            let buf = UnsafeRawBufferPointer(start: ptr, count: byteCount)
            let hex = buf.map { String(format: "%02x", $0) }.joined()
            return TabularCell(kind: .blob, value: hex)
        default:
            let byteCount = Int(sqlite3_column_bytes(stmt, index))
            guard let ptr = sqlite3_column_text(stmt, index) else {
                return TabularCell(kind: .text, value: "")
            }
            if byteCount > cellLimit {
                let cap = min(byteCount, 65_536)
                let raw = UnsafeBufferPointer(start: ptr, count: cap)
                var validLen = cap
                while validLen > 0 && (raw[validLen - 1] & 0xc0) == 0x80 { validLen -= 1 }
                if validLen > 0, raw[validLen - 1] >= 0xc0 { validLen -= 1 }
                let preview = String(decoding: UnsafeBufferPointer(start: ptr, count: max(0, validLen)), as: UTF8.self)
                return TabularCell(kind: .oversized, value: preview)
            }
            let raw = UnsafeBufferPointer(start: ptr, count: byteCount)
            guard let str = String(bytes: raw, encoding: .utf8) else {
                return TabularCell(kind: .oversized, value: "")
            }
            return TabularCell(kind: .text, value: str)
        }
    }

    private func handleInterrupt(_ op: OperationGuard) throws -> Never {
        try Task.checkCancellation()
        throw JDBCError(localizing: "数据库操作超时。")
    }

    static func quote(_ ident: String) -> String {
        "\"" + ident.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func affinity(for typeName: String) -> Affinity {
        let upper = typeName.uppercased().trimmingCharacters(in: .whitespaces)
        if upper.contains("INT") { return .integer }
        if upper.contains("CHAR") || upper.contains("CLOB") || upper.contains("TEXT") { return .text }
        if upper.contains("BLOB") { return .blob }
        if upper.contains("REAL") || upper.contains("FLOA") || upper.contains("DOUB") { return .real }
        switch upper {
        case "BOOLEAN", "BOOL": return .boolean
        case "DATE": return .date
        case "TIME": return .time
        case "DATETIME", "TIMESTAMP": return .dateTime
        case "": return .text
        default: return .numeric
        }
    }

    static func parseTyped(_ col: ColumnMeta, _ text: String) throws -> BindValue {
        switch col.affinity {
        case .text, .date, .time, .dateTime:
            return .text(text)
        case .integer:
            guard let n = Int64(text.trimmingCharacters(in: .whitespaces)) else {
                throw JDBCError(localizing: "筛选或编辑值与字段类型不匹配。请核对输入和运算符。")
            }
            return .int64(n)
        case .boolean:
            switch text.lowercased().trimmingCharacters(in: .whitespaces) {
            case "1", "true", "t": return .int64(1)
            case "0", "false", "f": return .int64(0)
            default: throw JDBCError(localizing: "筛选或编辑值与字段类型不匹配。请核对输入和运算符。")
            }
        case .real, .numeric:
            if let n = Int64(text.trimmingCharacters(in: .whitespaces)) {
                return .int64(n)
            }
            guard let d = Double(text.trimmingCharacters(in: .whitespaces)), d.isFinite else {
                throw JDBCError(localizing: "筛选或编辑值与字段类型不匹配。请核对输入和运算符。")
            }
            return .double(d)
        case .blob:
            throw JDBCError(localizing: "筛选或编辑值与字段类型不匹配。请核对输入和运算符。")
        }
    }

    static func isReadOnlyStatement(_ sql: String) -> Bool {
        var s = sql[...]
        while true {
            s = s.drop(while: \.isWhitespace)
            if s.hasPrefix("--") {
                if let nl = s.firstIndex(of: "\n") { s = s[s.index(after: nl)...]; continue }
                return true
            }
            if s.hasPrefix("/*") {
                if let end = s.range(of: "*/") { s = s[end.upperBound...]; continue }
                return false
            }
            break
        }
        let prefix = String(s.prefix(12)).uppercased()
        for kw in ["SELECT", "WITH", "EXPLAIN", "PRAGMA"] {
            if prefix.hasPrefix(kw) {
                let after = prefix.dropFirst(kw.count)
                if after.isEmpty || !after.first!.isLetter { return true }
            }
        }
        return false
    }
}
