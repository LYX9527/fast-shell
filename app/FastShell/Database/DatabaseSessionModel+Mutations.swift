import AppKit
import Foundation
import SwiftUI
import WorkbenchConnectors
import WorkbenchCore

extension DatabaseSessionModel {
    /// Use a fresh worker so this operation cannot commit or roll back a handwritten SQL tab.
    func applySchema(_ schema: DatabaseSchema, column: DatabaseSchema.Column) {
        let name = schema.database
        guard connected, job == nil, !hasWriteDraft, let object, let browse = browseWorkers[name],
              let branch = branches[name], inspectedDatabase == name, object.name == schema.table,
              (schema.dialect == .mysql ? (object.catalog.isEmpty ? name : object.catalog) : object.schema) == schema.namespace,
              let definition, !definition.truncated, schema.matches(definition.text),
              let statements = schema.statements(for: column) else { return }
        let key = object.identity
        work("正在变更表结构") {
            let executor = try await self.connect(to: name)
            do throws(DatabaseSessionWrites.SchemaFailure) {
                try await DatabaseSessionWrites.applySchema(schema, column: column, statements: statements, key: key, using: executor)
            } catch {
                try Task.checkCancellation()
                if error.requiresRefresh {
                    self.clearInspection()
                    self.invalidateCompletion(in: name)
                    self.invalidatePages(in: name, resetRules: true)
                }
                throw error.cause
            }
            try Task.checkCancellation()
            self.invalidateCompletion(in: name)
            self.invalidatePages(in: name, resetRules: true)
            self.clearInspection()
            self.notice = WorkbenchLocalization.string("表结构已更新。")
            do {
                self.branches[name] = try await self.refreshBranch(on: browse, retaining: branch.items.count)
                if let live = self.liveObject(key, in: name) { try await self.inspect(live, in: name, using: browse) }
                if let document = self.activeDocument, document.database == name, case let .table(table) = document.content {
                    try await self.readPage(document.id, database: name, table: table)
                }
            } catch {
                try Task.checkCancellation()
                self.failure = WorkbenchLocalization.string("表结构已更新，但读取新结构或数据失败。请刷新对象。")
            }
        }
    }

    // MARK: - Cross-Pane Smart Entity Lens

    func applySmartEntityLens(_ entity: String) {
        guard connected, job == nil, !hasWriteDraft, !entity.isEmpty else { return }
        if let active = activeDocument {
            switch active.content {
            case let .table(table):
                applySmartFilter(entity, to: table, documentID: active.id)
                return
            case let .query(query):
                insertSmartSQLDraft(entity, into: query, database: active.database, documentID: active.id)
                return
            case .structure, .users:
                break
            }
        }
        if let tableDoc = documents.first(where: { if case .table = $0.content { return true } else { return false } }),
           case let .table(table) = tableDoc.content {
            activateDocument(tableDoc.id)
            applySmartFilter(entity, to: table, documentID: tableDoc.id)
            return
        }
        if let queryDoc = documents.first(where: { if case .query = $0.content { return true } else { return false } }),
           case let .query(query) = queryDoc.content {
            activateDocument(queryDoc.id)
            insertSmartSQLDraft(entity, into: query, database: queryDoc.database, documentID: queryDoc.id)
            return
        }
        if let db = activeDatabase ?? databases.first(where: { branches[$0] != nil }) {
            createQuery(in: db)
            if let created = activeDocument, case let .query(query) = created.content {
                insertSmartSQLDraft(entity, into: query, database: created.database, documentID: created.id)
            }
        }
    }

    private func applySmartFilter(_ entity: String, to table: DatabaseTableDocument, documentID: UUID) {
        let columnNames = table.page?.result.columns ?? table.columnMeta.map(\.name)
        guard !columnNames.isEmpty else {
            notice = WorkbenchLocalization.string("当前表尚未加载列结构，请刷新后再试。")
            return
        }

        let isNumericEntity = Self.looksLikeNumericLiteral(entity)
        let isUUIDEntity = UUID(uuidString: entity) != nil
        var primaryFilters: [JDBCFilter] = []
        var secondaryFilters: [JDBCFilter] = []

        for col in columnNames.indices {
            let nameLower = columnNames[col].lowercased()
            let typeLower = table.columnMeta.indices.contains(col) ? table.columnMeta[col].dataType.lowercased() : ""
            let isKeyLikeName = nameLower == "id" || nameLower.hasSuffix("_id") || nameLower.hasSuffix("id")
                || nameLower == "uuid" || nameLower == "key" || nameLower == "code"
                || nameLower.contains("token") || nameLower.contains("trace")
                || nameLower.contains("user") || nameLower.contains("name") || nameLower.contains("email")

            if !typeLower.isEmpty {
                let isExcluded = ["blob", "bytea", "binary", "varbinary", "geom", "point", "polygon",
                                  "array", "map", "tuple", "nested", "bool", "bit"].contains { typeLower.contains($0) }
                if isExcluded { continue }

                if (typeLower.contains("uuid") || typeLower.contains("uniqueidentifier")) {
                    if isUUIDEntity {
                        var filter = JDBCFilter()
                        filter.column = col
                        filter.operation = .equal
                        filter.value = entity
                        primaryFilters.append(filter)
                    }
                    continue
                }

                let isNumericCol = ["int", "serial", "dec", "num", "float", "double", "real", "money"]
                    .contains { typeLower.contains($0) }
                if isNumericCol {
                    if isNumericEntity && (isKeyLikeName || col == 0) {
                        var filter = JDBCFilter()
                        filter.column = col
                        filter.operation = .equal
                        filter.value = entity
                        primaryFilters.append(filter)
                    }
                    continue
                }

                let isTextCol = ["char", "text", "string", "clob", "json", "enum", "set", "xml", "citext"]
                    .contains { typeLower.contains($0) }
                if isTextCol {
                    var filter = JDBCFilter()
                    filter.column = col
                    filter.operation = .contains
                    filter.value = entity
                    if isKeyLikeName { primaryFilters.append(filter) }
                    else { secondaryFilters.append(filter) }
                }
            } else {
                // Column metadata still loading: inspect sample row cell kinds safely.
                let sampleKind = table.page?.result.rows.lazy.compactMap { $0.indices.contains(col) ? $0[col] : nil }
                    .first { $0.kind != .null }?.kind
                if sampleKind == .blob { continue }
                if sampleKind == .number {
                    if isNumericEntity && (isKeyLikeName || col == 0) {
                        var filter = JDBCFilter()
                        filter.column = col
                        filter.operation = .equal
                        filter.value = entity
                        primaryFilters.append(filter)
                    }
                } else {
                    var filter = JDBCFilter()
                    filter.column = col
                    filter.operation = .contains
                    filter.value = entity
                    if isKeyLikeName { primaryFilters.append(filter) }
                    else { secondaryFilters.append(filter) }
                }
            }
        }

        let combined = Array((primaryFilters + secondaryFilters).prefix(12))
        guard !combined.isEmpty else {
            failure = nil
            notice = WorkbenchLocalization.string("当前表没有可匹配此值的文本或主键列。")
            return
        }

        var nextRequest = table.request
        nextRequest.offset = 0
        nextRequest.matchAny = true
        nextRequest.filters = combined
        applyRules(nextRequest, document: documentID)
        externalFilterRevealToken = UUID()
        failure = nil
        notice = WorkbenchLocalization.string("已按「\(entity)」筛选 \(combined.count) 个匹配列（满足任一条件）。")
    }

    private func insertSmartSQLDraft(_ entity: String, into query: DatabaseQueryDocument, database: String, documentID: UUID) {
        let engine = profile?.engine
        let useBacktick = engine == .mysql || engine == .mariadb || engine == .clickHouse
        func quoteIdent(_ raw: String) -> String {
            if useBacktick {
                return "`" + raw.replacingOccurrences(of: "`", with: "``") + "`"
            }
            return "\"" + raw.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        let escapedLiteral = entity
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "'", with: "''")

        let candidateObject: JDBCObject? = {
            if inspectedDatabase == database, let object { return object }
            let items = branches[database]?.items ?? []
            return items.first(where: { !$0.isView }) ?? items.first
        }()

        let relationSQL: String
        if let candidateObject {
            if !candidateObject.schema.isEmpty && engine != .mysql && engine != .mariadb && engine != .sqlite {
                relationSQL = "\(quoteIdent(candidateObject.schema)).\(quoteIdent(candidateObject.name))"
            } else {
                relationSQL = quoteIdent(candidateObject.name)
            }
        } else {
            relationSQL = quoteIdent("table_name")
        }

        let knownCols: [String] = candidateObject.flatMap { completionFields[database]?[$0.identity] } ?? []
        let whereClause: String
        if !knownCols.isEmpty {
            let escapedLike = escapedLiteral
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            let predicates = knownCols.prefix(6).map { "\(quoteIdent($0)) LIKE '%\(escapedLike)%'" }
            whereClause = predicates.joined(separator: " OR ")
        } else {
            whereClause = "\(quoteIdent("id")) = '\(escapedLiteral)'"
        }

        let limitClause: String
        switch engine {
        case .sqlServer:
            let topDraft = "SELECT TOP 100 * FROM \(relationSQL) WHERE \(whereClause);"
            let trimmed = query.sql.trimmingCharacters(in: .whitespacesAndNewlines)
            setSQL(trimmed.isEmpty ? topDraft : query.sql + "\n\n" + topDraft, document: documentID)
            failure = nil
            notice = WorkbenchLocalization.string("已插入「\(entity)」的 SQL 查询草稿，未自动执行。")
            return
        case .oracle:
            limitClause = " FETCH FIRST 100 ROWS ONLY;"
        default:
            limitClause = " LIMIT 100;"
        }

        let draft = "SELECT * FROM \(relationSQL) WHERE \(whereClause)\(limitClause)"
        let trimmed = query.sql.trimmingCharacters(in: .whitespacesAndNewlines)
        setSQL(trimmed.isEmpty ? draft : query.sql + "\n\n" + draft, document: documentID)
        failure = nil
        notice = WorkbenchLocalization.string("已插入「\(entity)」的 SQL 查询草稿，未自动执行。")
    }

    private static func looksLikeNumericLiteral(_ text: String) -> Bool {
        var slice = text[...]
        if slice.first == "-" { slice = slice.dropFirst() }
        guard !slice.isEmpty else { return false }
        var sawDot = false
        var sawDigit = false
        for byte in slice.utf8 {
            if (48...57).contains(byte) {
                sawDigit = true
            } else if byte == 46 && !sawDot {
                sawDot = true
            } else {
                return false
            }
        }
        return sawDigit
    }

    func beginEdit(_ id: UUID, row: Int, column: Int) {
        guard checkWritableOrFail() else { return }
        guard job == nil, rowDraft == nil,
              let document = documents.first(where: { $0.id == id }), case let .table(table) = document.content,
              let page = table.page, page.result.rows.indices.contains(row), page.result.columns.indices.contains(column),
              page.result.rows[row].indices.contains(column) else { return }
        stagedGridEdit = nil
        let cell = page.result.rows[row][column]
        let old = cell.kind == .null ? nil : cell.kind == .blob ? "0x" + cell.value : cell.value
        editDraft = DatabaseEditDraft(document: id, snapshot: page.snapshot, row: row, column: column,
                                     field: page.result.columns[column], original: old, value: old ?? "", isNull: old == nil,
                                     canWrite: page.canEdit(row: row, column: column) && cell.kind != .blob && cell.kind != .oversized)
        failure = cell.kind == .oversized ? WorkbenchLocalization.string("该字段超过 1 MiB（当前为只读预览），请在 SQL 查询中按主键修改。") : nil
        notice = nil
    }

    func updateEdit(_ draft: DatabaseEditDraft) {
        guard editDraft?.id == draft.id, job == nil else { return }
        editDraft = draft
        if !draft.needsRefresh { failure = nil }
    }

    func cancelEdit() {
        guard job == nil else { return }
        let refresh = editDraft.flatMap { $0.needsRefresh ? $0.document : nil }
        editDraft = nil
        failure = nil
        if let refresh { refreshTable(refresh) }
    }

    func saveEdit() {
        guard job == nil, let draft = editDraft else { return }
        guard draft.hasChanges else { cancelEdit(); return }
        guard !draft.needsRefresh else {
            failure = WorkbenchLocalization.string("请先复制修改，按 Esc 刷新，再编辑后保存。")
            return
        }
        guard draft.canWrite,
              let document = documents.first(where: { $0.id == draft.document }), case let .table(table) = document.content,
              let worker = browseWorkers[document.database] else {
            failure = WorkbenchLocalization.string("未写入数据库：无法确认可更新的原始行。可以复制编辑后的值。")
            return
        }
        work("正在保存单元格") {
            do {
                try await worker.performOperation(.edit(snapshot: draft.snapshot, row: draft.row, column: draft.column, value: draft.replacement))
                try Task.checkCancellation()
            } catch {
                try Task.checkCancellation()
                if (error as? JDBCError)?.requiresEditRefresh == true, self.editDraft?.id == draft.id {
                    var retained = draft
                    retained.needsRefresh = true
                    self.editDraft = retained
                }
                throw error
            }
            self.editDraft = nil
            self.notice = WorkbenchLocalization.string("已更新 1 行。")
            do {
                try await self.readPage(document.id, database: document.database, table: table)
                self.invalidatePages(in: document.database, except: document.id)
            } catch {
                self.invalidatePages(in: document.database)
                throw error
            }
        }
    }

    func beginInsert(_ id: UUID) {
        guard checkWritableOrFail() else { return }
        guard job == nil, let table = activeTable(id),
              let page = table.page, !page.insertColumns.isEmpty else { return }
        editDraft = nil
        stagedGridEdit = nil
        let fields = page.insertColumns.map { DatabaseInsertField(mode: $0.contains(.omittable) ? .databaseDefault : .value) }
        rowDraft = DatabaseRowDraft(document: id, action: .insert(fields))
        failure = nil
        notice = nil
    }

    func stageSelectionEdit(_ id: UUID, selection: DatabaseGridSelection, value: String, isNull: Bool) {
        guard checkWritableOrFail() else { return }
        guard job == nil, rowDraft == nil, editDraft == nil,
              let table = activeTable(id), let page = table.page, page.snapshot != 0 else { return }
        let rawCoords = editableCoordinates(in: page, selection: selection)
        let filtered: [(row: Int, column: Int)]
        if isNull && page.insertColumns.count == page.result.columns.count {
            filtered = rawCoords.filter { page.insertColumns[$0.column].contains(.nullable) }
        } else {
            filtered = rawCoords
        }
        guard !filtered.isEmpty else {
            if isNull && !rawCoords.isEmpty {
                failure = WorkbenchLocalization.string("所选字段不允许为 NULL。")
            }
            return
        }
        let coords = filtered.map { DatabaseStagedGridEdit.CellCoord(row: $0.row, column: $0.column) }
        if var existing = stagedGridEdit, existing.document == id, existing.snapshot == page.snapshot,
           existing.coordinates == coords, existing.cellOverrides.isEmpty {
            existing.value = isNull ? "" : value
            existing.isNull = isNull
            stagedGridEdit = existing
        } else {
            stagedGridEdit = DatabaseStagedGridEdit(
                document: id,
                snapshot: page.snapshot,
                coordinates: coords,
                value: isNull ? "" : value,
                isNull: isNull,
                cellOverrides: [:]
            )
        }
        failure = nil
        notice = nil
    }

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
                editDraft = nil
                rowDraft = nil
                stagedGridEdit = DatabaseStagedGridEdit(
                    document: id,
                    snapshot: page.snapshot,
                    coordinates: coords,
                    value: "",
                    isNull: false,
                    cellOverrides: overrides
                )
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

    func discardStagedGridEdit() {
        guard job == nil else { return }
        stagedGridEdit = nil
        failure = nil
    }

    func commitStagedGridEdit() {
        guard job == nil, let staged = stagedGridEdit,
              let document = documents.first(where: { $0.id == staged.document }),
              case let .table(table) = document.content,
              let worker = browseWorkers[document.database] else { return }
        let edits = staged.coordinates.map { coord in
            JDBCCellEdit(row: coord.row, column: coord.column, value: staged.resolvedValue(for: coord))
        }
        guard !edits.isEmpty else {
            stagedGridEdit = nil
            return
        }
        work("正在保存修改") {
            if edits.count == 1 {
                let single = edits[0]
                try await worker.performOperation(.edit(snapshot: staged.snapshot, row: single.row, column: single.column, value: single.value))
            } else {
                try await worker.performOperation(.batchEdit(snapshot: staged.snapshot, edits: edits))
            }
            try Task.checkCancellation()
            self.stagedGridEdit = nil
            self.notice = edits.count == 1
                ? WorkbenchLocalization.string("已更新 1 个单元格。")
                : WorkbenchLocalization.string("已批量更新 \(edits.count) 个单元格。")
            try await self.readPage(document.id, database: document.database, table: table)
            self.invalidatePages(in: document.database, except: document.id)
        }
    }

    func commitInlineInsert() {
        guard job == nil, let draft = rowDraft,
              case .insert = draft.action,
              let document = activeDocument,
              let table = activeTable(draft.document),
              let item = liveObject(table.object, in: document.database),
              let worker = browseWorkers[document.database] else { return }
        work("正在保存新增行") {
            let result = try await DatabaseSessionWrites.writeRows(draft.action, object: item.id, apply: true, using: worker)
            try Task.checkCancellation()
            self.rowDraft = nil
            self.invalidatePages(in: document.database)
            self.notice = result.confirmation
            try await self.readPage(document.id, database: document.database, table: table)
        }
    }

    func confirmAndDeleteRows(_ id: UUID, rows: [Int]) {
        guard checkWritableOrFail() else { return }
        guard job == nil, let document = activeDocument, document.id == id,
              let table = activeTable(id), let page = table.page else { return }
        if rowDraft != nil, rows.isEmpty {
            cancelRows()
            return
        }
        guard page.canDelete(rows: rows),
              let item = liveObject(table.object, in: document.database),
              let worker = browseWorkers[document.database] else { return }
        let sorted = rows.sorted()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = WorkbenchLocalization.string("确定要删除所选 \(sorted.count) 条记录吗？")
        alert.informativeText = WorkbenchLocalization.string("删除操作将立即在数据库中提交，无法撤销。")
        alert.addButton(withTitle: WorkbenchLocalization.string("删除"))
        alert.addButton(withTitle: WorkbenchLocalization.string("取消"))
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        editDraft = nil
        stagedGridEdit = nil
        rowDraft = nil
        work("正在删除记录") {
            let result = try await DatabaseSessionWrites.writeRows(
                .delete(snapshot: page.snapshot, rows: sorted),
                object: item.id,
                apply: true,
                using: worker
            )
            try Task.checkCancellation()
            self.invalidatePages(in: document.database)
            self.notice = result.confirmation
            try await self.readPage(document.id, database: document.database, table: table)
            if table.request.offset > 0, self.activeTable(document.id)?.page?.result.rows.isEmpty == true {
                var first = table
                first.request.offset = 0
                first.previousOffsets = []
                try await self.readPage(document.id, database: document.database, table: first)
            }
        }
    }

    func commitInlineChanges(for documentID: UUID) {
        if let editDraft, editDraft.document == documentID {
            saveEdit()
        } else if let stagedGridEdit, stagedGridEdit.document == documentID {
            commitStagedGridEdit()
        } else if let rowDraft, rowDraft.document == documentID {
            commitInlineInsert()
        }
    }

    func discardInlineChanges(for documentID: UUID) {
        if let editDraft, editDraft.document == documentID {
            cancelEdit()
        }
        if let stagedGridEdit, stagedGridEdit.document == documentID {
            discardStagedGridEdit()
        }
        if let rowDraft, rowDraft.document == documentID {
            cancelRows()
        }
    }

    func beginDelete(_ id: UUID, rows: [Int]) {
        confirmAndDeleteRows(id, rows: rows)
    }

    func updateInsertField(_ id: UUID, column: Int, mode: DatabaseInsertMode? = nil, value: String? = nil) {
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
        documents.removeAll { matchingIDs.contains($0.id) }
        if let current = activeDocumentID, matchingIDs.contains(current) {
            activeDocumentID = documents.last?.id
        }
        if inspectedDatabase == database, object?.identity == key {
            clearInspection()
        }
    }
}
