import AppKit
import Foundation
import SwiftUI
import WorkbenchConnectors
import WorkbenchCore

extension DatabaseSessionModel {
    /// Modal-free Navicat-style direct paste (`⌘V`):
    /// 1) Single value -> stages inline across all selected editable cells (1 cell, multi-cell, or full column).
    /// 2) 2D block fitting inside existing rows starting at selection (without table header) -> stages per-cell inline preview.
    /// 3) Multi-row table records (with header, empty table, or extending past existing rows) -> directly inserts in one transaction.
    func pasteClipboardDirectly(_ id: UUID, selection: DatabaseGridSelection?, clipboardText: String?) {
        guard checkWritableOrFail() else { return }
        guard job == nil, connected,
              let doc = documents.first(where: { $0.id == id }),
              case let .table(table) = doc.content,
              let page = table.page else { return }
        let raw = clipboardText ?? NSPasteboard.general.string(forType: .string) ?? ""
        guard !raw.isEmpty else { return }

        // Strip a single trailing line break added by terminal/spreadsheet copy before checking scalar vs matrix.
        var trimmedSingle = raw
        if trimmedSingle.hasSuffix("\r\n") {
            trimmedSingle.removeLast(2)
        } else if trimmedSingle.hasSuffix("\n") || trimmedSingle.hasSuffix("\r") {
            trimmedSingle.removeLast()
        }

        if !trimmedSingle.contains("\t") && !trimmedSingle.contains("\n") && !trimmedSingle.contains("\r") {
            if let selection, page.snapshot != 0 {
                stageSelectionEdit(id, selection: selection, value: trimmedSingle, isNull: false)
                return
            }
        }

        let parsed = Array(DatabaseClipboardGrid.parseTSV(raw).prefix(501))
        guard !parsed.isEmpty else { return }

        if parsed.count == 1 && parsed[0].count == 1, let selection, page.snapshot != 0 {
            stageSelectionEdit(id, selection: selection, value: parsed[0][0], isNull: false)
            return
        }

        let hasHeader = parsed.count > 1 && DatabaseClipboardGrid.looksLikeHeaderRow(
            parsed[0],
            tableColumns: page.result.columns
        )
        let dataRows = hasHeader ? Array(parsed.dropFirst()) : parsed
        guard !dataRows.isEmpty else { return }

        func normalizeCell(_ token: String) -> String? {
            (token == "NULL" || token == "\\N") ? nil : token
        }

        // Inline cell-matrix overwrite preview when selection exists and pasted block fits inside current page rows.
        if !hasHeader, let sel = selection, page.snapshot != 0,
           !page.result.rows.isEmpty,
           sel.rows.lowerBound + dataRows.count <= page.result.rows.count {
            let startRow = sel.rows.lowerBound
            let startCol = sel.columns.lowerBound
            var coords: [DatabaseStagedGridEdit.CellCoord] = []
            var overrides: [DatabaseStagedGridEdit.CellCoord: String?] = [:]
            for (rOff, rVals) in dataRows.enumerated() {
                let targetR = startRow + rOff
                guard page.result.rows.indices.contains(targetR) else { break }
                for (cOff, rawVal) in rVals.enumerated() {
                    let targetC = startCol + cOff
                    guard page.result.columns.indices.contains(targetC) else { break }
                    let cell = page.result.rows[targetR][targetC]
                    guard page.canEdit(row: targetR, column: targetC), cell.kind != .blob, cell.kind != .oversized else {
                        continue
                    }
                    let val = normalizeCell(rawVal)
                    if val == nil, page.insertColumns.indices.contains(targetC),
                       !page.insertColumns[targetC].contains(.nullable) {
                        continue
                    }
                    let coord = DatabaseStagedGridEdit.CellCoord(row: targetR, column: targetC)
                    coords.append(coord)
                    overrides[coord] = val
                }
            }
            if !coords.isEmpty {
                foldActiveEditDraftIntoChangeset()
                var cs = ensureChangeset(for: id, snapshot: page.snapshot)
                for coord in coords where !cs.deletedRows.contains(coord.row) {
                    let val = overrides[coord] ?? nil
                    let orig = originalCellString(in: page, row: coord.row, column: coord.column)
                    if isSameDatabaseString(orig, val) {
                        cs.cellEdits.removeValue(forKey: coord)
                    } else {
                        cs.cellEdits[coord] = val
                    }
                }
                storeChangeset(cs, for: id)
                failure = nil
                notice = nil
                return
            }
        }

        // Direct atomic batch row insert with zero confirmation popup.
        guard !page.insertColumns.isEmpty,
              let item = currentObject(for: table.object, in: doc.database) else {
            failure = WorkbenchLocalization.string("当前表或所选区域不支持直接粘贴写入。")
            return
        }

        let targetColumns = page.result.columns
        let insFlags = page.insertColumns
        let width = dataRows.map(\.count).max() ?? 0
        guard width > 0, !targetColumns.isEmpty else { return }

        var mapping: [(src: Int, dst: Int)] = []
        if hasHeader {
            var used = Set<Int>()
            for (srcIdx, h) in parsed[0].enumerated() {
                let clean = h.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { continue }
                if let dstIdx = targetColumns.firstIndex(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }),
                   used.insert(dstIdx).inserted {
                    if insFlags.indices.contains(dstIdx),
                       !insFlags[dstIdx].contains(.writable) && insFlags[dstIdx].contains(.omittable) {
                        continue
                    }
                    mapping.append((srcIdx, dstIdx))
                }
            }
        } else if width == targetColumns.count {
            for idx in 0..<width {
                if insFlags.indices.contains(idx),
                   !insFlags[idx].contains(.writable) && insFlags[idx].contains(.omittable) {
                    continue
                }
                mapping.append((idx, idx))
            }
        } else {
            let writableCols = insFlags.indices.filter { insFlags[$0].contains(.writable) }
            if width == writableCols.count {
                mapping = Array(zip(0..<width, writableCols))
            } else {
                let start = (selection?.columns.lowerBound ?? 0)
                let effStart = (start + width <= targetColumns.count) ? start : 0
                for off in 0..<width {
                    let dst = effStart + off
                    guard targetColumns.indices.contains(dst) else { break }
                    if insFlags.indices.contains(dst),
                       !insFlags[dst].contains(.writable) && insFlags[dst].contains(.omittable) {
                        continue
                    }
                    mapping.append((off, dst))
                }
            }
        }

        guard !mapping.isEmpty else {
            failure = WorkbenchLocalization.string("剪贴板列数与当前表可写字段不匹配。")
            return
        }

        let batchRows: [[JDBCInsertValue]] = dataRows.map { row in
            mapping.map { pair in
                let rawCell = row.indices.contains(pair.src) ? row[pair.src] : ""
                return JDBCInsertValue(column: pair.dst, value: normalizeCell(rawCell))
            }
        }

        editDraft = nil
        rowDraft = nil
        stagedGridEdit = nil
        work("正在粘贴数据") {
            try await self.applyBatchRowInserts(
                documentID: id,
                database: doc.database,
                objectID: item.id,
                rows: batchRows
            )
        }
    }

    func toggleMarkDeleteRows(_ id: UUID, rows: [Int]) {
        guard checkWritableOrFail() else { return }
        guard job == nil,
              let doc = documents.first(where: { $0.id == id }),
              case let .table(table) = doc.content,
              let page = table.page else { return }

        if rows.isEmpty, let focusedInsert = activeInsertFocus {
            removeStagedInsertRow(id, rowID: focusedInsert.rowID)
            return
        }

        let validRows = rows.filter { page.deletableRows.indices.contains($0) && page.deletableRows[$0] }
        guard !validRows.isEmpty else { return }
        foldActiveEditDraftIntoChangeset()

        var cs = ensureChangeset(for: id, snapshot: page.snapshot)
        let allAlreadyMarked = validRows.allSatisfy { cs.deletedRows.contains($0) }
        for r in validRows {
            if allAlreadyMarked {
                cs.deletedRows.remove(r)
            } else {
                cs.deletedRows.insert(r)
            }
        }
        storeChangeset(cs, for: id)
        failure = nil
        notice = nil
    }

    func confirmAndDeleteRows(_ id: UUID, rows: [Int]) {
        toggleMarkDeleteRows(id, rows: rows)
    }

    func previewStagedChangesSQL(for documentID: UUID) async throws -> String {
        foldActiveEditDraftIntoChangeset()
        guard let cs = tableChangesets[documentID], !cs.isEmpty,
              let doc = documents.first(where: { $0.id == documentID }),
              case let .table(table) = doc.content,
              let worker = browseWorkers[doc.database] else {
            return "-- 当前没有待提交的变更"
        }

        var previews: [String] = []

        let activeEdits = cs.cellEdits
            .filter { !cs.deletedRows.contains($0.key.row) }
            .sorted { ($0.key.row, $0.key.column) < ($1.key.row, $1.key.column) }
            .map { JDBCCellEdit(row: $0.key.row, column: $0.key.column, value: $0.value) }

        if activeEdits.count == 1 {
            let e = activeEdits[0]
            let sql = try await worker.previewOperation(.edit(snapshot: cs.snapshot, row: e.row, column: e.column, value: e.value))
            previews.append(sql)
        } else if activeEdits.count > 1 {
            let sql = try await worker.previewOperation(.batchEdit(snapshot: cs.snapshot, edits: activeEdits))
            previews.append(sql)
        }

        if !cs.insertedRows.isEmpty, let item = liveObject(table.object, in: doc.database) {
            let insertPayloads: [[JDBCInsertValue]] = cs.insertedRows.map { row in
                row.fields.enumerated().compactMap { idx, f -> JDBCInsertValue? in
                    guard f.mode != .databaseDefault else { return nil }
                    return JDBCInsertValue(column: idx, value: f.mode == .null ? nil : f.value)
                }
            }
            if insertPayloads.count == 1 {
                let sql = try await worker.previewOperation(.insert(object: item.id, values: insertPayloads[0]))
                previews.append(sql)
            } else {
                let sql = try await worker.previewOperation(.batchInsert(object: item.id, rows: insertPayloads))
                previews.append(sql)
            }
        }

        if !cs.deletedRows.isEmpty {
            let sortedDel = cs.deletedRows.sorted()
            let sql = try await worker.previewOperation(.delete(snapshot: cs.snapshot, rows: sortedDel))
            previews.append(sql)
        }

        return previews.isEmpty ? "-- 当前没有待提交的变更" : previews.joined(separator: "\n")
    }

    func commitInlineChanges(for documentID: UUID) {
        guard checkWritableOrFail(), job == nil else { return }
        foldActiveEditDraftIntoChangeset()
        guard let cs = tableChangesets[documentID], !cs.isEmpty,
              let document = documents.first(where: { $0.id == documentID }),
              case let .table(table) = document.content,
              let worker = browseWorkers[document.database] else { return }

        let activeEdits = cs.cellEdits
            .filter { !cs.deletedRows.contains($0.key.row) }
            .sorted { ($0.key.row, $0.key.column) < ($1.key.row, $1.key.column) }
            .map { JDBCCellEdit(row: $0.key.row, column: $0.key.column, value: $0.value) }
        let sortedDel = cs.deletedRows.sorted()
        let insertPayloads: [[JDBCInsertValue]] = cs.insertedRows.map { row in
            row.fields.enumerated().compactMap { idx, f -> JDBCInsertValue? in
                guard f.mode != .databaseDefault else { return nil }
                return JDBCInsertValue(column: idx, value: f.mode == .null ? nil : f.value)
            }
        }

        guard !activeEdits.isEmpty || !insertPayloads.isEmpty || !sortedDel.isEmpty else {
            tableChangesets.removeValue(forKey: documentID)
            return
        }

        let summaryDesc = "修改 \(activeEdits.count) 处 · 新增 \(insertPayloads.count) 行 · 删除 \(sortedDel.count) 行"
        if effectiveEnvironmentTier == .prod {
            guard confirmProdMutationIfNeeded(actionDescription: "\(table.object.name): \(summaryDesc)") else {
                return
            }
        }

        let liveItem = liveObject(table.object, in: document.database)
        if !insertPayloads.isEmpty && liveItem == nil {
            failure = WorkbenchLocalization.string("该表不再可用，请刷新左侧对象树。")
            return
        }

        work("正在提交更改") {
            if activeEdits.count == 1 {
                let single = activeEdits[0]
                try await worker.performOperation(.edit(snapshot: cs.snapshot, row: single.row, column: single.column, value: single.value))
            } else if activeEdits.count > 1 {
                try await worker.performOperation(.batchEdit(snapshot: cs.snapshot, edits: activeEdits))
            }

            if !insertPayloads.isEmpty, let liveItem {
                if insertPayloads.count == 1 {
                    try await worker.performOperation(.insert(object: liveItem.id, values: insertPayloads[0]))
                } else {
                    try await worker.performOperation(.batchInsert(object: liveItem.id, rows: insertPayloads))
                }
            }

            if !sortedDel.isEmpty {
                try await worker.performOperation(.delete(snapshot: cs.snapshot, rows: sortedDel))
            }

            try Task.checkCancellation()
            self.tableChangesets.removeValue(forKey: documentID)
            self.activeInsertFocus = nil
            self.stagedGridEdit = nil
            self.rowDraft = nil
            self.editDraft = nil
            self.notice = WorkbenchLocalization.string("已提交变更（\(summaryDesc)）。")

            try await self.readPage(document.id, database: document.database, table: table)
            if !sortedDel.isEmpty, table.request.offset > 0, self.activeTable(document.id)?.page?.result.rows.isEmpty == true {
                var first = table
                first.request.offset = 0
                first.previousOffsets = []
                try await self.readPage(document.id, database: document.database, table: first)
            }
            self.invalidatePages(in: document.database, except: document.id)
        }
    }

    func discardInlineChanges(for documentID: UUID) {
        if let editDraft, editDraft.document == documentID {
            cancelEdit()
        }
        if let stagedGridEdit, stagedGridEdit.document == documentID {
            self.stagedGridEdit = nil
        }
        if let rowDraft, rowDraft.document == documentID {
            self.rowDraft = nil
        }
        tableChangesets.removeValue(forKey: documentID)
        activeInsertFocus = nil
        failure = nil
    }

    func beginDelete(_ id: UUID, rows: [Int]) {
        toggleMarkDeleteRows(id, rows: rows)
    }

    func updateInsertField(_ id: UUID, column: Int, mode: DatabaseInsertMode? = nil, value: String? = nil) {
        if let activeDocID = activeDocumentID, tableChangesets[activeDocID]?.insertedRows.contains(where: { $0.id == id }) == true {
            updateStagedInsertField(activeDocID, rowID: id, column: column, mode: mode, value: value)
            return
        }
        guard job == nil, var draft = rowDraft, draft.id == id, !draft.needsRefresh,
              case var .insert(fields) = draft.action, fields.indices.contains(column) else { return }
        if let mode { fields[column].mode = mode }
        if let value { fields[column].value = value }
        draft.action = .insert(fields)
        draft.statement = nil
        rowDraft = draft
        failure = nil
    }

    func cancelRows(refresh: Bool = false) {
        if let activeDocID = activeDocumentID, let focus = activeInsertFocus {
            removeStagedInsertRow(activeDocID, rowID: focus.rowID)
            return
        }
        guard job == nil, let draft = rowDraft else { return }
        rowDraft = nil
        failure = nil
        if refresh || draft.needsRefresh { refreshTable(draft.document) }
    }

    func reviewRows() { executeRows(apply: false) }
    func confirmRows() { executeRows(apply: true) }

    private func activeTable(_ id: UUID) -> DatabaseTableDocument? {
        guard let document = activeDocument, document.id == id, case let .table(table) = document.content else { return nil }
        return table
    }

    private func executeRows(apply: Bool) {
        guard job == nil, let draft = rowDraft, !draft.needsRefresh,
              apply == (draft.statement != nil), let document = activeDocument,
              let table = activeTable(draft.document), let item = liveObject(table.object, in: document.database),
              let worker = browseWorkers[document.database] else { return }
        if apply { rowDraft?.statement = nil } // Never offer the same write again after an uncertain result.
        work(apply ? "正在提交行操作" : "正在核对行操作") {
            let result: DatabaseSessionWrites.RowResult
            do {
                result = try await DatabaseSessionWrites.writeRows(draft.action, object: item.id, apply: apply, using: worker)
                try Task.checkCancellation()
            } catch {
                try Task.checkCancellation()
                if apply || (error as? JDBCError)?.requiresEditRefresh == true { self.rowDraft?.needsRefresh = true }
                throw error
            }
            if apply {
                self.rowDraft = nil
                self.invalidatePages(in: document.database)
                self.notice = result.confirmation
                try await self.readPage(document.id, database: document.database, table: table)
                if result.deleting, table.request.offset > 0, self.activeTable(document.id)?.page?.result.rows.isEmpty == true {
                    var first = table
                    first.request.offset = 0
                    first.previousOffsets = []
                    try await self.readPage(document.id, database: document.database, table: first)
                }
            } else {
                self.rowDraft?.statement = result.statement
            }
        }
    }

    func toggleSQLiteReadWrite() {
        guard connected, job == nil, !hasWriteDraft, let profile, profile.engine == .sqlite, let catalog else { return }
        let targetMode = !sqliteReadWrite
        let dbName = profile.database
        work(targetMode ? "正在切换为读写模式" : "正在切换为只读保护") {
            let replacement = try await catalog.openWorker(for: profile, password: "", sqliteWritableOverride: targetMode)
            let page = try await replacement.objects()
            try Task.checkCancellation()
            let oldBrowse = self.browseWorkers[dbName]
            let oldQuery = self.queryWorkers.removeValue(forKey: dbName)
            self.browseWorkers[dbName] = replacement
            self.branches[dbName] = DatabaseTreeBranch(page)
            self.sqliteReadWrite = targetMode
            let updatedProfile = profile.using(sqliteWritable: targetMode)
            self.profile = updatedProfile
            try? await catalog.save(updatedProfile, password: nil)
            self.invalidatePages(in: dbName, resetRules: false)
            if let document = self.activeDocument, document.database == dbName, case let .table(table) = document.content {
                try await self.readPage(document.id, database: dbName, table: table)
            }
            if let oldBrowse { await oldBrowse.close() }
            if let oldQuery { await oldQuery.close() }
            self.notice = WorkbenchLocalization.string(targetMode ? "已解锁 SQLite 读写模式，可直接修改主键表数据或执行写入 SQL。" : "已切回 SQLite 只读保护模式。")
        }
    }

    // MARK: - Admin & Batch Extension Hooks

    var canRunAdminOperations: Bool { connected && job == nil && !hasWriteDraft }

    func workerForBrowse(in database: String) -> JDBCSession? {
        browseWorkers[database]
    }

    func openDedicatedWorker(for database: String? = nil) async throws -> JDBCSession {
        guard let profile, let catalog, let password = sessionPassword else {
            throw JDBCError(localizing: "数据库连接已关闭。")
        }
        let target: JDBCProfile
        if let database, profile.isServer {
            target = profile.using(database: database)
        } else {
            target = profile
        }
        return try await catalog.openWorker(
            for: target,
            password: password,
            sqliteWritableOverride: profile.engine == .sqlite ? sqliteReadWrite : nil
        )
    }

    func reloadDocumentAfterBatchWrite(documentID: UUID, database: String, message: String) async {
        notice = message
        failure = nil
        invalidatePages(in: database, except: documentID)
        if let doc = documents.first(where: { $0.id == documentID }), case let .table(table) = doc.content {
            try? await readPage(documentID, database: database, table: table)
        }
    }

    func applyRefreshedCatalogs(names: [String], next: JDBCTreeCursor?, limited: Bool) {
        let listed = Set(names)
        let openButUnlisted = databases.filter { branches[$0] != nil && !listed.contains($0) }
        databases = names + openButUnlisted
        databaseCursor = next
        databasesLimited = limited
    }

    func reloadDatabaseBranchSynchronously(in name: String) async throws {
        guard let worker = browseWorkers[name] else { return }
        let retained = branches[name]?.items.count ?? 0
        invalidateCompletion(in: name)
        branches[name] = try await refreshBranch(on: worker, retaining: retained)
        invalidatePages(in: name, resetRules: false)
        if inspectedDatabase == name { clearInspection() }
    }

    func closeDocumentsForRelation(_ key: JDBCRelationIdentity, in database: String) {
        let matchingIDs = Set(documents.compactMap { doc -> UUID? in
            guard doc.database == database, case let .table(table) = doc.content, table.object == key else { return nil }
            return doc.id
        })
        guard !matchingIDs.isEmpty || (inspectedDatabase == database && object?.identity == key) else { return }
        if let draft = editDraft, matchingIDs.contains(draft.document) { editDraft = nil }
        if let draft = rowDraft, matchingIDs.contains(draft.document) { rowDraft = nil }
        if let staged = stagedGridEdit, matchingIDs.contains(staged.document) { stagedGridEdit = nil }
        for id in matchingIDs { tableChangesets.removeValue(forKey: id) }
        activeInsertFocus = nil
        documents.removeAll { matchingIDs.contains($0.id) }
        if let current = activeDocumentID, matchingIDs.contains(current) {
            activeDocumentID = documents.last?.id
        }
        if inspectedDatabase == database, object?.identity == key {
            clearInspection()
        }
    }
}
