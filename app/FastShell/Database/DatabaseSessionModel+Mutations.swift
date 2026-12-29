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

    // MARK: - Unified Staged Changeset (Multi-Cell Edits + Multi-Row Inline Inserts + Staged Row Deletes)

    func originalCellString(in page: JDBCTablePage, row: Int, column: Int) -> String? {
        guard page.result.rows.indices.contains(row),
              page.result.rows[row].indices.contains(column) else { return nil }
        let cell = page.result.rows[row][column]
        switch cell.kind {
        case .null: return nil
        case .blob: return "0x" + cell.value
        default: return cell.value
        }
    }

    func isSameDatabaseString(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case let (a?, b?): a.utf8.elementsEqual(b.utf8)
        default: false
        }
    }

    func ensureChangeset(for docID: UUID, snapshot: UInt32) -> DatabaseTableChangeset {
        if let existing = tableChangesets[docID], (snapshot == 0 || existing.snapshot == snapshot || existing.snapshot == 0) {
            if existing.snapshot == 0 && snapshot != 0 {
                return DatabaseTableChangeset(
                    document: docID,
                    snapshot: snapshot,
                    cellEdits: existing.cellEdits,
                    insertedRows: existing.insertedRows,
                    deletedRows: existing.deletedRows
                )
            }
            return existing
        }
        return DatabaseTableChangeset(document: docID, snapshot: snapshot)
    }

    func storeChangeset(_ cs: DatabaseTableChangeset, for docID: UUID) {
        if cs.isEmpty {
            tableChangesets.removeValue(forKey: docID)
        } else {
            tableChangesets[docID] = cs
        }
    }

    /// Folds any open `editDraft` into `tableChangesets` without firing a network request.
    func foldActiveEditDraftIntoChangeset() {
        guard let draft = editDraft else { return }
        defer { editDraft = nil }
        guard draft.canWrite,
              let doc = documents.first(where: { $0.id == draft.document }),
              case let .table(table) = doc.content,
              let page = table.page,
              page.snapshot != 0 else { return }
        let orig = originalCellString(in: page, row: draft.row, column: draft.column)
        var cs = ensureChangeset(for: draft.document, snapshot: page.snapshot)
        let coord = DatabaseStagedGridEdit.CellCoord(row: draft.row, column: draft.column)
        if isSameDatabaseString(orig, draft.replacement) {
            cs.cellEdits.removeValue(forKey: coord)
        } else {
            cs.cellEdits[coord] = draft.replacement
        }
        storeChangeset(cs, for: draft.document)
    }

    func beginEdit(_ id: UUID, row: Int, column: Int) {
        guard checkWritableOrFail() else { return }
        guard job == nil,
              let document = documents.first(where: { $0.id == id }), case let .table(table) = document.content,
              let page = table.page, page.result.rows.indices.contains(row), page.result.columns.indices.contains(column),
              page.result.rows[row].indices.contains(column) else { return }
        if tableChangesets[id]?.deletedRows.contains(row) == true { return }
        if let active = editDraft, active.document == id, active.row == row, active.column == column {
            return
        }
        foldActiveEditDraftIntoChangeset()
        stagedGridEdit = nil
        activeInsertFocus = nil

        let cell = page.result.rows[row][column]
        let coord = DatabaseStagedGridEdit.CellCoord(row: row, column: column)
        let effectiveVal: String?
        if let cs = tableChangesets[id], cs.snapshot == page.snapshot, let staged = cs.cellEdits[coord] {
            effectiveVal = staged
        } else {
            effectiveVal = originalCellString(in: page, row: row, column: column)
        }

        editDraft = DatabaseEditDraft(
            document: id,
            snapshot: page.snapshot,
            row: row,
            column: column,
            field: page.result.columns[column],
            original: effectiveVal,
            value: effectiveVal ?? "",
            isNull: effectiveVal == nil,
            canWrite: page.canEdit(row: row, column: column) && cell.kind != .blob && cell.kind != .oversized
        )
        failure = cell.kind == .oversized ? WorkbenchLocalization.string("该字段超过 1 MiB（当前为只读预览），请在右侧值查看器或 SQL 查询中按主键修改。") : nil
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

    /// Confirms the active inline cell edit into the local staged changeset (`⌘S` commits all).
    func saveEdit() {
        guard job == nil, let draft = editDraft else { return }
        guard draft.canWrite else {
            failure = WorkbenchLocalization.string("当前单元格为只读列（缺少主键快照或类型不可直接编辑）。")
            return
        }
        foldActiveEditDraftIntoChangeset()
        failure = nil
    }

    /// Confirms active inline cell edit and steps to the adjacent editable cell (`Tab` / `Shift+Tab`).
    @discardableResult
    func stepEditByTab(reverse: Bool, visibleColumns: [Int]) -> (row: Int, column: Int)? {
        guard job == nil, let draft = editDraft,
              let doc = documents.first(where: { $0.id == draft.document }),
              case let .table(table) = doc.content,
              let page = table.page else { return nil }
        let docID = draft.document
        let startRow = draft.row
        let startCol = draft.column
        foldActiveEditDraftIntoChangeset()

        let cols = visibleColumns.isEmpty ? Array(page.result.columns.indices) : visibleColumns
        guard !cols.isEmpty, !page.result.rows.isEmpty else { return nil }
        let deleted = tableChangesets[docID]?.deletedRows ?? []

        let startColPos = cols.firstIndex(of: startCol) ?? (reverse ? cols.count - 1 : 0)
        var r = startRow
        var cPos = startColPos + (reverse ? -1 : 1)

        while (0..<page.result.rows.count).contains(r) {
            while cols.indices.contains(cPos) {
                let candidateCol = cols[cPos]
                if !deleted.contains(r),
                   page.result.rows[r].indices.contains(candidateCol) {
                    let c = page.result.rows[r][candidateCol]
                    if page.canEdit(row: r, column: candidateCol) && c.kind != .blob && c.kind != .oversized {
                        beginEdit(docID, row: r, column: candidateCol)
                        return (r, candidateCol)
                    }
                }
                cPos += reverse ? -1 : 1
            }
            r += reverse ? -1 : 1
            cPos = reverse ? cols.count - 1 : 0
        }

        // If tabbing forward past the last existing row and there are staged NEW rows, jump into the first NEW row!
        if !reverse,
           let firstInsert = tableChangesets[docID]?.insertedRows.first,
           let firstWritable = page.insertColumns.firstIndex(where: { $0.contains(.writable) }) {
            activeInsertFocus = DatabaseInsertCellFocus(rowID: firstInsert.id, column: firstWritable)
        }
        return nil
    }

    func beginInsert(_ id: UUID) {
        guard checkWritableOrFail() else { return }
        guard job == nil,
              let doc = documents.first(where: { $0.id == id }),
              case let .table(table) = doc.content,
              let page = table.page, !page.insertColumns.isEmpty else { return }
        foldActiveEditDraftIntoChangeset()
        stagedGridEdit = nil
        rowDraft = nil

        let fields = page.insertColumns.map { DatabaseInsertField(mode: $0.contains(.omittable) ? .databaseDefault : .value) }
        let newRow = DatabaseStagedInsertRow(fields: fields)
        var cs = ensureChangeset(for: id, snapshot: page.snapshot)
        cs.insertedRows.append(newRow)
        storeChangeset(cs, for: id)

        let firstWritable = page.insertColumns.firstIndex(where: { $0.contains(.writable) }) ?? 0
        activeInsertFocus = DatabaseInsertCellFocus(rowID: newRow.id, column: firstWritable)
        failure = nil
        notice = nil
    }

    func updateStagedInsertField(_ documentID: UUID, rowID: UUID, column: Int, mode: DatabaseInsertMode?, value: String?) {
        guard job == nil, var cs = tableChangesets[documentID],
              let rowIdx = cs.insertedRows.firstIndex(where: { $0.id == rowID }),
              cs.insertedRows[rowIdx].fields.indices.contains(column) else { return }
        if let mode { cs.insertedRows[rowIdx].fields[column].mode = mode }
        if let value { cs.insertedRows[rowIdx].fields[column].value = value }
        storeChangeset(cs, for: documentID)
        failure = nil
    }

    func removeStagedInsertRow(_ documentID: UUID, rowID: UUID) {
        guard job == nil, var cs = tableChangesets[documentID] else { return }
        cs.insertedRows.removeAll { $0.id == rowID }
        if activeInsertFocus?.rowID == rowID {
            activeInsertFocus = nil
        }
        storeChangeset(cs, for: documentID)
    }

    func stageSelectionEdit(_ id: UUID, selection: DatabaseGridSelection, value: String, isNull: Bool) {
        guard checkWritableOrFail() else { return }
        guard job == nil,
              let doc = documents.first(where: { $0.id == id }),
              case let .table(table) = doc.content,
              let page = table.page, page.snapshot != 0 else { return }
        foldActiveEditDraftIntoChangeset()
        activeInsertFocus = nil

        let deleted = tableChangesets[id]?.deletedRows ?? []
        let rawCoords = editableCoordinates(in: page, selection: selection).filter { !deleted.contains($0.row) }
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

        let newVal: String? = isNull ? nil : value
        var cs = ensureChangeset(for: id, snapshot: page.snapshot)
        for item in filtered {
            let coord = DatabaseStagedGridEdit.CellCoord(row: item.row, column: item.column)
            let orig = originalCellString(in: page, row: item.row, column: item.column)
            if isSameDatabaseString(orig, newVal) {
                cs.cellEdits.removeValue(forKey: coord)
            } else {
                cs.cellEdits[coord] = newVal
            }
        }
        storeChangeset(cs, for: id)
        failure = nil
        notice = nil
    }

}
