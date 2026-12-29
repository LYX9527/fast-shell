import Foundation
import SQLite3
import WorkbenchCore

extension SQLiteNativeBackend {
    func previewEdit(snapshot id: UInt32, row: Int, column: Int, value: String?) throws -> String {
        let (sql, _) = try prepareEdit(snapshot: id, row: row, column: column, value: value)
        return sql
    }

    func applyEdit(snapshot id: UInt32, row: Int, column: Int, value: String?) throws {
        let (sql, bindings) = try prepareEdit(snapshot: id, row: row, column: column, value: value)
        guard let db else { throw JDBCError(localizing: "数据库连接已关闭。") }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            throw JDBCError(localizing: "SQLite 文件正被其他进程锁定，请稍后重试。")
        }
        var committed = false
        defer {
            if !committed { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        }
        // Re-verify inside transaction
        _ = try prepareEdit(snapshot: id, row: row, column: column, value: value)
        let res = try runStatement(sql, bindings: bindings, seconds: 15, limit: 1)
        guard res.updates == 1 else {
            snapshots.removeAll()
            throw JDBCError(localizing: "数据在读取后已改变，更新未提交。请刷新后再试。", requiresEditRefresh: true)
        }
        guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
            snapshots.removeAll()
            throw JDBCError(localizing: "提交 SQLite 事务失败。", requiresEditRefresh: true)
        }
        committed = true
        snapshots.removeAll()
    }

    private func prepareEdit(snapshot id: UInt32, row: Int, column: Int, value: String?) throws -> (String, [BindValue]) {
        guard readWrite && editsAllowed else {
            throw JDBCError(localizing: "当前 SQLite 连接处于只读模式，无法修改数据。")
        }
        guard let snap = snapshots[id], ContinuousClock.now - snap.createdAt < .seconds(600) else {
            snapshots.removeValue(forKey: id)
            throw JDBCError(localizing: "这次编辑的数据已过期，未写入。可先复制新值，再刷新数据重试。", requiresEditRefresh: true)
        }
        guard snap.rows.indices.contains(row), snap.table.columns.indices.contains(column),
              snap.editableCells[row][column] else {
            throw JDBCError(localizing: "未写入数据库：无法确认可更新的原始行。")
        }
        let col = snap.table.columns[column]
        if value == nil && !col.nullable {
            throw JDBCError(localizing: "筛选或编辑值与字段类型不匹配。请核对输入和运算符。")
        }
        let newBind: BindValue = if let value { try Self.parseTyped(col, value) } else { .null }
        let origRow = snap.rows[row]
        var keyBinds: [BindValue] = []
        var whereParts: [String] = []
        for (i, kIdx) in snap.table.keyIndices.enumerated() {
            let kCol = snap.table.columns[kIdx]
            keyBinds.append(try Self.parseTyped(kCol, origRow[kIdx].value))
            whereParts.append("\(Self.quote(kCol.name)) = ?\(i + 2)")
        }
        let whereVerify = snap.table.keyIndices.enumerated().map { idx, kIdx in
            "\(Self.quote(snap.table.columns[kIdx].name)) = ?\(idx + 1)"
        }.joined(separator: " AND ")

        let check = try runStatement(
            "SELECT \(Self.quote(col.name)) FROM \"main\".\(Self.quote(snap.table.object.name)) WHERE \(whereVerify) LIMIT 2",
            bindings: keyBinds, seconds: 10, limit: 2
        )
        guard check.rows.count == 1, check.rows[0][0].kind == origRow[column].kind,
              check.rows[0][0].value == origRow[column].value else {
            throw JDBCError(localizing: "数据在读取后已改变，更新未提交。请刷新后再试。", requiresEditRefresh: true)
        }
        let updateSQL = "UPDATE \"main\".\(Self.quote(snap.table.object.name)) SET \(Self.quote(col.name)) = ?1 WHERE " + whereParts.joined(separator: " AND ")
        return (updateSQL, [newBind] + keyBinds)
    }

    func previewInsert(object id: UInt32, values: [JDBCInsertValue]) throws -> String {
        guard readWrite && editsAllowed else {
            throw JDBCError(localizing: "当前 SQLite 连接处于只读模式，无法新增数据。")
        }
        let obj = try requireObject(id)
        let meta = try inspectTable(obj)
        guard meta.editCapable else {
            throw JDBCError(localizing: "无法安全执行此行操作。")
        }
        let sorted = values.sorted { $0.column < $1.column }
        var cols: [Int] = []
        var strVals: [String?] = []
        for item in sorted {
            guard meta.columns.indices.contains(item.column) else {
                throw JDBCError(localizing: "新增数据参数无效。")
            }
            let c = meta.columns[item.column]
            if let v = item.value {
                _ = try Self.parseTyped(c, v)
            } else if !c.nullable && !(meta.keyIndices == [item.column] && c.affinity == .integer) {
                throw JDBCError(localizing: "请填写所有必填字段，并确认不允许为空的字段没有设为 NULL。")
            }
            cols.append(item.column)
            strVals.append(item.value)
        }
        let keySet = Set(meta.keyIndices)
        let suppliedSet = Set(cols)
        for (idx, c) in meta.columns.enumerated() where !suppliedSet.contains(idx) {
            let autoRowID = keySet.contains(idx) && meta.keyIndices.count == 1 && c.affinity == .integer
            if !c.nullable && !c.hasDefault && !c.isHiddenOrGenerated && !autoRowID {
                throw JDBCError(localizing: "请填写所有必填字段，并确认不允许为空的字段没有设为 NULL。")
            }
        }
        let sql: String
        if cols.isEmpty {
            sql = "INSERT INTO \"main\".\(Self.quote(obj.name)) DEFAULT VALUES"
        } else {
            let cNames = cols.map { Self.quote(meta.columns[$0].name) }.joined(separator: ", ")
            let phs = (1...cols.count).map { "?\($0)" }.joined(separator: ", ")
            sql = "INSERT INTO \"main\".\(Self.quote(obj.name)) (\(cNames)) VALUES (\(phs))"
        }
        pendingMutation = (.insert(table: meta, columns: cols, values: strVals, sql: sql, payload: values), .now)
        return sql
    }

    func applyInsert(object id: UInt32, values: [JDBCInsertValue]) throws {
        if pendingMutation == nil || {
            guard let pending = pendingMutation, ContinuousClock.now - pending.createdAt < .seconds(600),
                  case let .insert(meta, _, _, _, expectedPayload) = pending.plan else { return true }
            return meta.object.id != id || expectedPayload != values
        }() {
            _ = try previewInsert(object: id, values: values)
        }
        guard let pending = pendingMutation, ContinuousClock.now - pending.createdAt < .seconds(600),
              case let .insert(meta, cols, strVals, sql, expectedPayload) = pending.plan,
              meta.object.id == id, expectedPayload == values else {
            pendingMutation = nil
            throw JDBCError(localizing: "这次行操作的预览或数据已过期，未写入。请刷新后重试。", requiresEditRefresh: true)
        }
        pendingMutation = nil
        var binds: [BindValue] = []
        for (i, colIdx) in cols.enumerated() {
            if let v = strVals[i] {
                binds.append(try Self.parseTyped(meta.columns[colIdx], v))
            } else {
                binds.append(.null)
            }
        }
        let res = try runStatement(sql, bindings: binds, seconds: 15, limit: 1)
        snapshots.removeAll()
        guard res.updates == 1 else {
            throw JDBCError(localizing: "新增未提交：值无法原样写入，或表结构已改变。请核对字段后重试。", requiresEditRefresh: true)
        }
    }

    func previewDelete(snapshot id: UInt32, rows: [Int]) throws -> String {
        guard readWrite && editsAllowed else {
            throw JDBCError(localizing: "当前 SQLite 连接处于只读模式，无法删除数据。")
        }
        guard let snap = snapshots[id], ContinuousClock.now - snap.createdAt < .seconds(600) else {
            snapshots.removeValue(forKey: id)
            throw JDBCError(localizing: "这次行操作的预览或数据已过期，未写入。请刷新后重试。", requiresEditRefresh: true)
        }
        let sorted = rows.sorted()
        var keys: [[String]] = []
        var originals: [[TabularCell]] = []
        for r in sorted {
            guard snap.deletableRows.indices.contains(r), snap.deletableRows[r] else {
                throw JDBCError(localizing: "无法安全执行此行操作。")
            }
            let rowCells = snap.rows[r]
            originals.append(rowCells)
            keys.append(snap.table.keyIndices.map { rowCells[$0].value })
        }
        let whereSQL = snap.table.keyIndices.enumerated().map { i, kIdx in
            "\(Self.quote(snap.table.columns[kIdx].name)) = ?\(i + 1)"
        }.joined(separator: " AND ")
        let colList = snap.table.columns.map { Self.quote($0.name) }.joined(separator: ", ")
        for (idx, rowKey) in keys.enumerated() {
            let binds = try zip(snap.table.keyIndices, rowKey).map { kIdx, val in
                try Self.parseTyped(snap.table.columns[kIdx], val)
            }
            let check = try runStatement(
                "SELECT \(colList) FROM \"main\".\(Self.quote(snap.table.object.name)) WHERE \(whereSQL) LIMIT 2",
                bindings: binds, seconds: 10, limit: 2
            )
            guard check.rows.count == 1, Self.rowsMatch(check.rows[0], originals[idx]) else {
                throw JDBCError(localizing: "所选行或表结构已改变，删除未提交。请刷新后重新选择。", requiresEditRefresh: true)
            }
        }
        let delSQL = "DELETE FROM \"main\".\(Self.quote(snap.table.object.name)) WHERE " + whereSQL
        pendingMutation = (.delete(snapshotID: id, table: snap.table, rows: sorted, keys: keys, originals: originals, sql: delSQL), snap.createdAt)
        return delSQL
    }

    func applyDelete(snapshot id: UInt32, rows: [Int]) throws {
        let sorted = rows.sorted()
        if pendingMutation == nil || {
            guard let pending = pendingMutation, ContinuousClock.now - pending.createdAt < .seconds(600),
                  case let .delete(snapID, _, expectedRows, _, _, _) = pending.plan else { return true }
            return snapID != id || expectedRows != sorted
        }() {
            _ = try previewDelete(snapshot: id, rows: sorted)
        }
        guard let pending = pendingMutation, ContinuousClock.now - pending.createdAt < .seconds(600),
              case let .delete(snapID, table, expectedRows, keys, originals, sql) = pending.plan,
              snapID == id, expectedRows == sorted, let db else {
            pendingMutation = nil
            throw JDBCError(localizing: "这次行操作的预览或数据已过期，未写入。请刷新后重试。", requiresEditRefresh: true)
        }
        pendingMutation = nil
        snapshots.removeAll()

        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            throw JDBCError(localizing: "SQLite 文件正被其他进程锁定，请稍后重试。")
        }
        var committed = false
        defer { if !committed { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }

        let whereSQL = table.keyIndices.enumerated().map { i, kIdx in
            "\(Self.quote(table.columns[kIdx].name)) = ?\(i + 1)"
        }.joined(separator: " AND ")
        let colList = table.columns.map { Self.quote($0.name) }.joined(separator: ", ")

        for (idx, rowKey) in keys.enumerated() {
            let binds = try zip(table.keyIndices, rowKey).map { kIdx, val in
                try Self.parseTyped(table.columns[kIdx], val)
            }
            let check = try runStatement(
                "SELECT \(colList) FROM \"main\".\(Self.quote(table.object.name)) WHERE \(whereSQL) LIMIT 2",
                bindings: binds, seconds: 10, limit: 2
            )
            guard check.rows.count == 1, Self.rowsMatch(check.rows[0], originals[idx]) else {
                throw JDBCError(localizing: "所选行或表结构已改变，删除未提交。请刷新后重新选择。", requiresEditRefresh: true)
            }
            let delRes = try runStatement(sql, bindings: binds, seconds: 10, limit: 1)
            guard delRes.updates == 1 else {
                throw JDBCError(localizing: "所选行或表结构已改变，删除未提交。请刷新后重新选择。", requiresEditRefresh: true)
            }
        }
        guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
            throw JDBCError(localizing: "提交 SQLite 删除事务失败。", requiresEditRefresh: true)
        }
        committed = true
    }

    func previewBatchEdit(snapshot id: UInt32, edits: [JDBCCellEdit]) throws -> String {
        let plans = try prepareBatchEdits(snapshot: id, edits: edits)
        return Self.collapsePreviewStatements(plans.map(\.sql))
    }

    func applyBatchEdit(snapshot id: UInt32, edits: [JDBCCellEdit]) throws {
        guard let db else { throw JDBCError(localizing: "数据库连接已关闭。") }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            throw JDBCError(localizing: "SQLite 文件正被其他进程锁定，请稍后重试。")
        }
        var committed = false
        defer {
            if !committed { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        }
        let plans = try prepareBatchEdits(snapshot: id, edits: edits)
        for item in plans {
            let res = try runStatement(item.sql, bindings: item.bindings, seconds: 20, limit: 1)
            guard res.updates == 1 else {
                snapshots.removeAll()
                throw JDBCError(localizing: "数据在读取后已改变，更新未提交。请刷新后再试。", requiresEditRefresh: true)
            }
        }
        guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
            snapshots.removeAll()
            throw JDBCError(localizing: "提交 SQLite 事务失败。", requiresEditRefresh: true)
        }
        committed = true
        snapshots.removeAll()
    }

    private func prepareBatchEdits(snapshot id: UInt32, edits: [JDBCCellEdit]) throws -> [(sql: String, bindings: [BindValue])] {
        guard readWrite && editsAllowed else {
            throw JDBCError(localizing: "当前 SQLite 连接处于只读模式，无法修改数据。")
        }
        guard (1...1000).contains(edits.count) else {
            throw JDBCError(localizing: "单元格更新参数无效。")
        }
        guard let snap = snapshots[id], ContinuousClock.now - snap.createdAt < .seconds(600) else {
            snapshots.removeValue(forKey: id)
            throw JDBCError(localizing: "这次编辑的数据已过期，未写入。可先复制新值，再刷新数据重试。", requiresEditRefresh: true)
        }
        struct Coord: Hashable { let r: Int; let c: Int }
        var seen = Set<Coord>()
        var grouped: [Int: [JDBCCellEdit]] = [:]
        for item in edits {
            guard snap.rows.indices.contains(item.row), snap.table.columns.indices.contains(item.column),
                  snap.editableCells[item.row][item.column],
                  seen.insert(Coord(r: item.row, c: item.column)).inserted else {
                throw JDBCError(localizing: "未写入数据库：无法确认可更新的原始行。")
            }
            let col = snap.table.columns[item.column]
            if item.value == nil && !col.nullable {
                throw JDBCError(localizing: "筛选或编辑值与字段类型不匹配。请核对输入和运算符。")
            }
            grouped[item.row, default: []].append(item)
        }

        let sortedRows = grouped.keys.sorted()
        var out: [(sql: String, bindings: [BindValue])] = []
        out.reserveCapacity(sortedRows.count)

        for rowIdx in sortedRows {
            let rowEdits = grouped[rowIdx]!.sorted { $0.column < $1.column }
            let origRow = snap.rows[rowIdx]
            var keyBinds: [BindValue] = []
            for kIdx in snap.table.keyIndices {
                keyBinds.append(try Self.parseTyped(snap.table.columns[kIdx], origRow[kIdx].value))
            }
            let whereVerify = snap.table.keyIndices.enumerated().map { idx, kIdx in
                "\(Self.quote(snap.table.columns[kIdx].name)) = ?\(idx + 1)"
            }.joined(separator: " AND ")
            let checkCols = rowEdits.map { Self.quote(snap.table.columns[$0.column].name) }.joined(separator: ", ")
            let check = try runStatement(
                "SELECT \(checkCols) FROM \"main\".\(Self.quote(snap.table.object.name)) WHERE \(whereVerify) LIMIT 2",
                bindings: keyBinds, seconds: 10, limit: 2
            )
            guard check.rows.count == 1 else {
                throw JDBCError(localizing: "数据在读取后已改变，更新未提交。请刷新后再试。", requiresEditRefresh: true)
            }
            for (idx, edit) in rowEdits.enumerated() {
                guard check.rows[0][idx].kind == origRow[edit.column].kind,
                      check.rows[0][idx].value == origRow[edit.column].value else {
                    throw JDBCError(localizing: "数据在读取后已改变，更新未提交。请刷新后再试。", requiresEditRefresh: true)
                }
            }

            var setBinds: [BindValue] = []
            var setClauses: [String] = []
            for (idx, edit) in rowEdits.enumerated() {
                let col = snap.table.columns[edit.column]
                let b: BindValue = if let v = edit.value { try Self.parseTyped(col, v) } else { .null }
                setBinds.append(b)
                setClauses.append("\(Self.quote(col.name)) = ?\(idx + 1)")
            }
            let whereUpdate = snap.table.keyIndices.enumerated().map { idx, kIdx in
                "\(Self.quote(snap.table.columns[kIdx].name)) = ?\(setBinds.count + idx + 1)"
            }.joined(separator: " AND ")
            let sql = "UPDATE \"main\".\(Self.quote(snap.table.object.name)) SET " +
                setClauses.joined(separator: ", ") + " WHERE " + whereUpdate
            out.append((sql, setBinds + keyBinds))
        }
        return out
    }

    func previewBatchInsert(object id: UInt32, rows: [[JDBCInsertValue]]) throws -> String {
        let plans = try prepareBatchInserts(object: id, rows: rows)
        return Self.collapsePreviewStatements(plans.map(\.sql))
    }

    func applyBatchInsert(object id: UInt32, rows: [[JDBCInsertValue]]) throws {
        guard let db else { throw JDBCError(localizing: "数据库连接已关闭。") }
        let plans = try prepareBatchInserts(object: id, rows: rows)
        pendingMutation = nil
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            throw JDBCError(localizing: "SQLite 文件正被其他进程锁定，请稍后重试。")
        }
        var committed = false
        defer {
            if !committed { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        }
        for item in plans {
            let res = try runStatement(item.sql, bindings: item.bindings, seconds: 20, limit: 1)
            guard res.updates == 1 else {
                snapshots.removeAll()
                throw JDBCError(localizing: "新增未提交：值无法原样写入，或表结构已改变。请核对字段后重试。", requiresEditRefresh: true)
            }
        }
        guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
            snapshots.removeAll()
            throw JDBCError(localizing: "提交 SQLite 事务失败。", requiresEditRefresh: true)
        }
        committed = true
        snapshots.removeAll()
    }

    private func prepareBatchInserts(object id: UInt32, rows: [[JDBCInsertValue]]) throws -> [(sql: String, bindings: [BindValue])] {
        guard readWrite && editsAllowed else {
            throw JDBCError(localizing: "当前 SQLite 连接处于只读模式，无法新增数据。")
        }
        guard (1...500).contains(rows.count) else {
            throw JDBCError(localizing: "新增数据参数无效。")
        }
        let obj = try requireObject(id)
        let meta = try inspectTable(obj)
        guard meta.editCapable else {
            throw JDBCError(localizing: "无法安全执行此行操作。")
        }
        let keySet = Set(meta.keyIndices)
        var plans: [(sql: String, bindings: [BindValue])] = []
        plans.reserveCapacity(rows.count)

        for values in rows {
            let sorted = values.sorted { $0.column < $1.column }
            var cols: [Int] = []
            var binds: [BindValue] = []
            for item in sorted {
                guard meta.columns.indices.contains(item.column) else {
                    throw JDBCError(localizing: "新增数据参数无效。")
                }
                let c = meta.columns[item.column]
                if let v = item.value {
                    binds.append(try Self.parseTyped(c, v))
                } else if !c.nullable && !(meta.keyIndices == [item.column] && c.affinity == .integer) {
                    throw JDBCError(localizing: "请填写所有必填字段，并确认不允许为空的字段没有设为 NULL。")
                } else {
                    binds.append(.null)
                }
                cols.append(item.column)
            }
            let suppliedSet = Set(cols)
            guard suppliedSet.count == cols.count else {
                throw JDBCError(localizing: "新增数据参数无效。")
            }
            for (idx, c) in meta.columns.enumerated() where !suppliedSet.contains(idx) {
                let autoRowID = keySet.contains(idx) && meta.keyIndices.count == 1 && c.affinity == .integer
                if !c.nullable && !c.hasDefault && !c.isHiddenOrGenerated && !autoRowID {
                    throw JDBCError(localizing: "请填写所有必填字段，并确认不允许为空的字段没有设为 NULL。")
                }
            }
            let sql: String
            if cols.isEmpty {
                sql = "INSERT INTO \"main\".\(Self.quote(obj.name)) DEFAULT VALUES"
            } else {
                let cNames = cols.map { Self.quote(meta.columns[$0].name) }.joined(separator: ", ")
                let phs = (1...cols.count).map { "?\($0)" }.joined(separator: ", ")
                sql = "INSERT INTO \"main\".\(Self.quote(obj.name)) (\(cNames)) VALUES (\(phs))"
            }
            plans.append((sql, binds))
        }
        return plans
    }

    private static func collapsePreviewStatements(_ statements: [String]) -> String {
        guard let first = statements.first else { return "" }
        if statements.count == 1 {
            return "\(first);"
        }
        if statements.dropFirst().allSatisfy({ $0 == first }) {
            return "BEGIN;\n\(first); -- × \(statements.count)\nCOMMIT;"
        }
        let head = statements.prefix(20).map { $0 + ";" }.joined(separator: "\n")
        let body = statements.count > 20 ? (head + "\n-- … +\(statements.count - 20)") : head
        return "BEGIN;\n\(body)\nCOMMIT;"
    }

    private static func rowsMatch(_ a: [TabularCell], _ b: [TabularCell]) -> Bool {
        guard a.count == b.count else { return false }
        for (ca, cb) in zip(a, b) where ca.kind != cb.kind || ca.value != cb.value { return false }
        return true
    }

}
