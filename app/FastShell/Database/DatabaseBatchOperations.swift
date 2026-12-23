import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchCore
import WorkbenchUI

struct DatabaseGridSelection: Equatable, Sendable {
    let rows: ClosedRange<Int>
    let columns: ClosedRange<Int>

    var isSingle: Bool { rows.count == 1 && columns.count == 1 }
    var cellCount: Int { rows.count * columns.count }
}

/// Parses and formats TSV / Excel / FastShell clipboard tabular payloads, preserving quoted newlines and tabs.
enum DatabaseClipboardGrid {
    static func parseTSV(_ raw: String) -> [[String]] {
        guard !raw.isEmpty else { return [] }
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var rows: [[String]] = []
        var currentRow: [String] = []
        var field = ""
        var inQuotes = false
        var fieldStartedWithQuote = false

        var idx = normalized.startIndex
        while idx < normalized.endIndex {
            let ch = normalized[idx]
            if inQuotes {
                if ch == "\"" {
                    let next = normalized.index(after: idx)
                    if next < normalized.endIndex && normalized[next] == "\"" {
                        field.append("\"")
                        idx = normalized.index(after: next)
                        continue
                    } else {
                        inQuotes = false
                        idx = next
                        continue
                    }
                } else {
                    field.append(ch)
                    idx = normalized.index(after: idx)
                    continue
                }
            } else {
                if ch == "\"" && field.isEmpty && !fieldStartedWithQuote {
                    inQuotes = true
                    fieldStartedWithQuote = true
                    idx = normalized.index(after: idx)
                    continue
                } else if ch == "\t" {
                    currentRow.append(field)
                    field = ""
                    fieldStartedWithQuote = false
                    idx = normalized.index(after: idx)
                    continue
                } else if ch == "\n" {
                    currentRow.append(field)
                    rows.append(currentRow)
                    currentRow = []
                    field = ""
                    fieldStartedWithQuote = false
                    idx = normalized.index(after: idx)
                    continue
                } else {
                    field.append(ch)
                    idx = normalized.index(after: idx)
                }
            }
        }
        if !field.isEmpty || !currentRow.isEmpty || fieldStartedWithQuote {
            currentRow.append(field)
            rows.append(currentRow)
        }
        // Trim trailing empty newline row emitted by spreadsheet/grid copy
        if let last = rows.last, last.count == 1, last[0].isEmpty, rows.count > 1 {
            rows.removeLast()
        }
        return rows
    }

    static func looksLikeHeaderRow(_ firstRow: [String], tableColumns: [String]) -> Bool {
        guard firstRow.count >= 2, !tableColumns.isEmpty else { return false }
        let lowerSet = Set(tableColumns.map { $0.lowercased() })
        let matched = firstRow.filter { !$0.isEmpty && lowerSet.contains($0.lowercased()) }.count
        return matched >= min(2, firstRow.count) && matched * 2 >= firstRow.count
    }
}

struct DatabaseBatchEditRequest: Identifiable {
    let id = UUID()
    let documentID: UUID
    let database: String
    let snapshot: UInt32
    let selection: DatabaseGridSelection
    let coordinates: [(row: Int, column: Int)]
    let columnNames: [String]
    let allNullable: Bool
    let initialNull: Bool
}

struct DatabasePasteRequest: Identifiable {
    let id = UUID()
    let documentID: UUID
    let database: String
    let objectID: UInt32
    let tableName: String
    let page: JDBCTablePage
    let selection: DatabaseGridSelection?
    let parsedRows: [[String]]
}

struct DatabaseBatchEditSheet: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: DatabaseSessionModel
    let request: DatabaseBatchEditRequest

    @State private var value = ""
    @State private var setNull: Bool
    @State private var previewSQL: String?
    @State private var errorMessage: String?
    @State private var busy = false

    init(session: DatabaseSessionModel, request: DatabaseBatchEditRequest) {
        self.session = session
        self.request = request
        _setNull = State(initialValue: request.initialNull && request.allNullable)
    }

    private var edits: [JDBCCellEdit] {
        let replacement: String? = setNull ? nil : value
        return request.coordinates.map { JDBCCellEdit(row: $0.row, column: $0.column, value: replacement) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("批量统一编辑单元格").font(.system(size: 15, weight: .semibold))
                Text("将选中的 \(request.coordinates.count) 个可编辑单元格（涉及字段：\(request.columnNames.joined(separator: ", "))）统一修改为同一值。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if request.allNullable {
                Toggle("将所选单元格全部设为 NULL", isOn: $setNull)
                    .toggleStyle(.checkbox).font(.system(size: 12))
                    .onChange(of: setNull) { _, _ in previewSQL = nil; errorMessage = nil }
            }

            if !setNull {
                VStack(alignment: .leading, spacing: 4) {
                    Text("统一新值").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    WorkbenchField(
                        label: WorkbenchLocalization.string("统一新值", locale: locale),
                        text: $value,
                        placeholder: WorkbenchLocalization.string("输入要应用到全部选中单元格的值", locale: locale),
                        autofocus: true
                    )
                    .onChange(of: value) { _, _ in previewSQL = nil; errorMessage = nil }
                }
            }

            if let previewSQL {
                VStack(alignment: .leading, spacing: 4) {
                    Text("将单事务执行的 SQL").font(.system(size: 11, weight: .medium)).foregroundStyle(PanelPalette.muted)
                    ScrollView {
                        Text(verbatim: previewSQL)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(PanelPalette.accent)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(minHeight: 68, maxHeight: 150)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                }
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.error)
                    .fixedSize(horizontal: false, vertical: true)
            }

            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                WorkbenchAction("预览 SQL") { Task { await runPreview() } }.disabled(busy)
                WorkbenchAction("应用到 \(request.coordinates.count) 格", primary: true, shortcut: .defaultAction) {
                    Task { await runApply() }
                }.disabled(busy)
            }
        }
        .padding(16)
        .frame(width: 500)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
    }

    private func runPreview() async {
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            previewSQL = try await session.previewBatchCellEdits(
                database: request.database,
                snapshot: request.snapshot,
                edits: edits
            )
        } catch let error as JDBCError {
            errorMessage = error.workbenchDescription()
        } catch {
            errorMessage = WorkbenchLocalization.string("无法生成批量修改语句，请检查输入值类型。", locale: locale)
        }
    }

    private func runApply() async {
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            try await session.applyBatchCellEdits(
                documentID: request.documentID,
                database: request.database,
                snapshot: request.snapshot,
                edits: edits
            )
            dismiss()
        } catch let error as JDBCError {
            errorMessage = error.workbenchDescription()
        } catch {
            errorMessage = WorkbenchLocalization.string("批量修改未成功提交，事务已自动回滚。", locale: locale)
        }
    }
}

struct DatabasePasteRowsSheet: View {
    enum Mode: String, CaseIterable {
        case insertRows
        case overwriteSelection
    }

    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: DatabaseSessionModel
    let request: DatabasePasteRequest

    @State private var mode: Mode
    @State private var firstRowIsHeader: Bool
    @State private var treatNULLTokenAsNull = true
    @State private var omitAutoGeneratedColumns: Bool
    @State private var previewSQL: String?
    @State private var errorMessage: String?
    @State private var busy = false

    init(session: DatabaseSessionModel, request: DatabasePasteRequest) {
        self.session = session
        self.request = request
        let canInsert = !request.page.insertColumns.isEmpty
        _mode = State(initialValue: canInsert ? .insertRows : .overwriteSelection)
        let hasHeader = DatabaseClipboardGrid.looksLikeHeaderRow(
            request.parsedRows.first ?? [],
            tableColumns: request.page.result.columns
        )
        _firstRowIsHeader = State(initialValue: hasHeader && request.parsedRows.count > 1)
        let hasAutoCol = request.page.insertColumns.contains { !$0.contains(.writable) && $0.contains(.omittable) }
        _omitAutoGeneratedColumns = State(initialValue: hasAutoCol)
    }

    private var dataRows: [[String]] {
        if firstRowIsHeader && request.parsedRows.count > 1 {
            return Array(request.parsedRows.dropFirst())
        }
        return request.parsedRows
    }

    private var headerNames: [String]? {
        guard firstRowIsHeader, let first = request.parsedRows.first else { return nil }
        return first
    }

    private var canInsertRows: Bool { !request.page.insertColumns.isEmpty }
    private var canOverwriteCells: Bool { request.page.snapshot != 0 && request.selection != nil }

    private func normalizedValue(_ raw: String) -> String? {
        if treatNULLTokenAsNull && (raw == "NULL" || raw == "\\N") {
            return nil
        }
        return raw
    }

    /// Maps each pasted column index to a target table column index.
    private var columnMapping: [(sourceIndex: Int, targetColumn: Int)] {
        let targetColumns = request.page.result.columns
        let width = dataRows.map(\.count).max() ?? 0
        guard width > 0, !targetColumns.isEmpty else { return [] }

        if mode == .overwriteSelection, let sel = request.selection {
            let startCol = sel.columns.lowerBound
            return (0..<width).compactMap { offset in
                let dst = startCol + offset
                return targetColumns.indices.contains(dst) ? (offset, dst) : nil
            }
        }

        if let headers = headerNames {
            var used = Set<Int>()
            var pairs: [(Int, Int)] = []
            for (srcIdx, h) in headers.enumerated() {
                let trimmed = h.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if let targetIdx = targetColumns.firstIndex(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }),
                   used.insert(targetIdx).inserted {
                    if omitAutoGeneratedColumns, request.page.insertColumns.indices.contains(targetIdx) {
                        let flags = request.page.insertColumns[targetIdx]
                        if !flags.contains(.writable) && flags.contains(.omittable) { continue }
                    }
                    pairs.append((srcIdx, targetIdx))
                }
            }
            return pairs
        }

        // Positional mapping:
        // 1) If clipboard width == target column count, map 0..<N 1-to-1 (dropping auto-generated PK if toggle is ON).
        // 2) If clipboard width == writable-only column count and omitAutoGeneratedColumns is ON, map directly to writable columns.
        // 3) Otherwise map from column 0 (or selected column) sequentially.
        let ins = request.page.insertColumns
        if width == targetColumns.count {
            return (0..<width).compactMap { idx in
                if omitAutoGeneratedColumns, ins.indices.contains(idx), !ins[idx].contains(.writable) && ins[idx].contains(.omittable) {
                    return nil
                }
                return (idx, idx)
            }
        }
        let writableIndices = ins.indices.filter { ins[$0].contains(.writable) }
        if omitAutoGeneratedColumns && width == writableIndices.count {
            return Array(zip(0..<width, writableIndices))
        }
        let start = (request.selection?.columns.lowerBound ?? 0)
        let effectiveStart = (start + width <= targetColumns.count) ? start : 0
        return (0..<width).compactMap { offset in
            let dst = effectiveStart + offset
            guard targetColumns.indices.contains(dst) else { return nil }
            if omitAutoGeneratedColumns, ins.indices.contains(dst), !ins[dst].contains(.writable) && ins[dst].contains(.omittable) {
                return nil
            }
            return (offset, dst)
        }
    }

    private func buildInsertBatch() -> [[JDBCInsertValue]] {
        let map = columnMapping
        return dataRows.map { row in
            map.map { pair in
                let raw = row.indices.contains(pair.sourceIndex) ? row[pair.sourceIndex] : ""
                return JDBCInsertValue(column: pair.targetColumn, value: normalizedValue(raw))
            }
        }
    }

    private func buildOverwriteEdits() throws -> [JDBCCellEdit] {
        guard let sel = request.selection else {
            throw JDBCError(localizing: "请先在表格中选择粘贴起始单元格。")
        }
        let startRow = sel.rows.lowerBound
        let map = columnMapping
        var edits: [JDBCCellEdit] = []
        for (rOffset, row) in dataRows.enumerated() {
            let targetRow = startRow + rOffset
            guard request.page.result.rows.indices.contains(targetRow) else { break }
            for pair in map {
                guard request.page.canEdit(row: targetRow, column: pair.targetColumn) else {
                    throw JDBCError(localizing: "目标区域包含只读或不可编辑的单元格，可改用「粘贴为新增行」。")
                }
                let raw = row.indices.contains(pair.sourceIndex) ? row[pair.sourceIndex] : ""
                edits.append(JDBCCellEdit(row: targetRow, column: pair.targetColumn, value: normalizedValue(raw)))
            }
        }
        guard !edits.isEmpty else {
            throw JDBCError(localizing: "没有可覆盖写入的单元格。")
        }
        return edits
    }

    var body: some View {
        let mapping = columnMapping
        let rows = dataRows
        VStack(alignment: .leading, spacing: 11) {
            VStack(alignment: .leading, spacing: 4) {
                Text("粘贴数据到「\(request.tableName)」").font(.system(size: 15, weight: .semibold))
                Text("已从剪贴板识别 \(rows.count) 行数据（\(mapping.count) 个目标字段映射）。整批操作将在同一数据库事务中执行，任一行失败会自动全部回滚。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if canInsertRows && canOverwriteCells {
                HStack(spacing: 8) {
                    Text("粘贴方式").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    WorkbenchDropdown(
                        WorkbenchLocalization.string("粘贴方式", locale: locale),
                        selection: $mode,
                        choices: [
                            (.insertRows, WorkbenchLocalization.string("粘贴为新增行（INSERT）", locale: locale)),
                            (.overwriteSelection, WorkbenchLocalization.string("覆盖从所选格开始的现有数据（UPDATE）", locale: locale))
                        ]
                    ).frame(width: 280)
                    Spacer()
                }
                .onChange(of: mode) { _, _ in previewSQL = nil; errorMessage = nil }
            }

            VStack(alignment: .leading, spacing: 6) {
                if request.parsedRows.count > 1 {
                    Toggle("剪贴板首行为字段名表头（按列名自动匹配）", isOn: $firstRowIsHeader)
                        .toggleStyle(.checkbox).font(.system(size: 12))
                        .onChange(of: firstRowIsHeader) { _, _ in previewSQL = nil; errorMessage = nil }
                }
                Toggle("将文本 \"NULL\" 或 \\N 识别为数据库空值 (NULL)", isOn: $treatNULLTokenAsNull)
                    .toggleStyle(.checkbox).font(.system(size: 12))
                    .onChange(of: treatNULLTokenAsNull) { _, _ in previewSQL = nil; errorMessage = nil }
                if mode == .insertRows {
                    Toggle("忽略自增主键列（由数据库自动生成新主键值）", isOn: $omitAutoGeneratedColumns)
                        .toggleStyle(.checkbox).font(.system(size: 12))
                        .onChange(of: omitAutoGeneratedColumns) { _, _ in previewSQL = nil; errorMessage = nil }
                }
            }

            // Column mapping preview table (first 8 rows)
            VStack(alignment: .leading, spacing: 4) {
                Text("字段映射与前 \(min(rows.count, 8)) 行预览").font(.system(size: 11, weight: .medium)).foregroundStyle(PanelPalette.muted)
                if mapping.isEmpty || rows.isEmpty {
                    Text("剪贴板中没有可映射到当前表字段的数据。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.warning).padding(8)
                } else {
                    ScrollView([.horizontal, .vertical]) {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 0) {
                                ForEach(mapping, id: \.targetColumn) { pair in
                                    Text(verbatim: request.page.result.columns[pair.targetColumn])
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .lineLimit(1)
                                        .padding(.horizontal, 8)
                                        .frame(width: 132, height: 24, alignment: .leading)
                                        .background(PanelPalette.selected)
                                }
                            }
                            ForEach(Array(rows.prefix(8).enumerated()), id: \.offset) { rIdx, row in
                                HStack(spacing: 0) {
                                    ForEach(mapping, id: \.targetColumn) { pair in
                                        let raw = row.indices.contains(pair.sourceIndex) ? row[pair.sourceIndex] : ""
                                        let norm = normalizedValue(raw)
                                        Text(verbatim: norm ?? "NULL")
                                            .font(.system(size: 11, design: .monospaced).italic(norm == nil))
                                            .foregroundStyle(norm == nil ? PanelPalette.muted : PanelPalette.ink)
                                            .lineLimit(1)
                                            .padding(.horizontal, 8)
                                            .frame(width: 132, height: 22, alignment: .leading)
                                    }
                                }
                                .background(rIdx.isMultiple(of: 2) ? PanelPalette.listing : PanelPalette.surface)
                            }
                        }
                    }
                    .frame(minHeight: 90, maxHeight: 175)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                }
            }

            if let previewSQL {
                ScrollView {
                    Text(verbatim: previewSQL)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PanelPalette.accent)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(minHeight: 54, maxHeight: 110)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.error)
                    .fixedSize(horizontal: false, vertical: true)
            }

            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                WorkbenchAction("预览 SQL") { Task { await runPreview() } }
                    .disabled(busy || mapping.isEmpty || rows.isEmpty)
                WorkbenchAction(
                    mode == .insertRows ? "确认粘贴 \(rows.count) 行" : "确认覆盖更新",
                    primary: true,
                    shortcut: .defaultAction
                ) {
                    Task { await runApply() }
                }
                .disabled(busy || mapping.isEmpty || rows.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 620)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
    }

    private func runPreview() async {
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            if mode == .insertRows {
                previewSQL = try await session.previewBatchRowInserts(
                    database: request.database,
                    objectID: request.objectID,
                    rows: buildInsertBatch()
                )
            } else {
                let edits = try buildOverwriteEdits()
                previewSQL = try await session.previewBatchCellEdits(
                    database: request.database,
                    snapshot: request.page.snapshot,
                    edits: edits
                )
            }
        } catch let error as JDBCError {
            errorMessage = error.workbenchDescription()
        } catch {
            errorMessage = WorkbenchLocalization.string("无法生成粘贴 SQL，请检查剪贴板列数与目标表字段类型。", locale: locale)
        }
    }

    private func runApply() async {
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            if mode == .insertRows {
                let batch = buildInsertBatch()
                try await session.applyBatchRowInserts(
                    documentID: request.documentID,
                    database: request.database,
                    objectID: request.objectID,
                    rows: batch
                )
            } else {
                let edits = try buildOverwriteEdits()
                try await session.applyBatchCellEdits(
                    documentID: request.documentID,
                    database: request.database,
                    snapshot: request.page.snapshot,
                    edits: edits
                )
            }
            dismiss()
        } catch let error as JDBCError {
            errorMessage = error.workbenchDescription()
        } catch {
            errorMessage = WorkbenchLocalization.string("粘贴失败，数据库事务已自动回滚。", locale: locale)
        }
    }
}

private extension Font {
    func italic(_ active: Bool) -> Font {
        active ? self.italic() : self
    }
}

extension DatabaseSessionModel {
    func editableCoordinates(in page: JDBCTablePage, selection: DatabaseGridSelection) -> [(row: Int, column: Int)] {
        guard page.snapshot != 0 else { return [] }
        var coords: [(row: Int, column: Int)] = []
        for r in selection.rows where page.result.rows.indices.contains(r) {
            for c in selection.columns where page.result.columns.indices.contains(c) {
                let cell = page.result.rows[r][c]
                if page.canEdit(row: r, column: c) && cell.kind != .blob && cell.kind != .oversized {
                    coords.append((r, c))
                }
            }
        }
        return coords
    }

    func makeBatchEditRequest(documentID: UUID, selection: DatabaseGridSelection, initialNull: Bool = false) -> DatabaseBatchEditRequest? {
        guard connected, !hasWriteDraft,
              let doc = documents.first(where: { $0.id == documentID }),
              case let .table(table) = doc.content,
              let page = table.page else { return nil }
        let coords = editableCoordinates(in: page, selection: selection)
        guard !coords.isEmpty else { return nil }
        let colIndices = Array(Set(coords.map(\.column))).sorted()
        let colNames = colIndices.map { page.result.columns[$0] }
        let allNullable: Bool
        if page.insertColumns.count == page.result.columns.count {
            allNullable = colIndices.allSatisfy { page.insertColumns[$0].contains(.nullable) }
        } else {
            allNullable = true
        }
        return DatabaseBatchEditRequest(
            documentID: documentID,
            database: doc.database,
            snapshot: page.snapshot,
            selection: selection,
            coordinates: coords,
            columnNames: colNames,
            allNullable: allNullable,
            initialNull: initialNull
        )
    }

    func makePasteRequest(documentID: UUID, selection: DatabaseGridSelection?, clipboardText: String?) -> DatabasePasteRequest? {
        guard connected, !hasWriteDraft,
              let doc = documents.first(where: { $0.id == documentID }),
              case let .table(table) = doc.content,
              let page = table.page,
              let item = currentObject(for: table.object, in: doc.database) else { return nil }
        guard !page.insertColumns.isEmpty || page.snapshot != 0 else { return nil }
        let raw = clipboardText ?? NSPasteboard.general.string(forType: .string) ?? ""
        let parsed = DatabaseClipboardGrid.parseTSV(raw)
        guard !parsed.isEmpty else { return nil }
        let capped = Array(parsed.prefix(501))
        return DatabasePasteRequest(
            documentID: documentID,
            database: doc.database,
            objectID: item.id,
            tableName: item.name,
            page: page,
            selection: selection,
            parsedRows: capped
        )
    }

    func currentObject(for key: JDBCRelationIdentity, in database: String) -> JDBCObject? {
        branches[database]?.items.first { $0.identity == key }
    }

    func previewBatchCellEdits(database: String, snapshot: UInt32, edits: [JDBCCellEdit]) async throws -> String {
        guard let worker = workerForBrowse(in: database) else {
            throw JDBCError(localizing: "数据库连接已关闭。请重新打开。")
        }
        return try await worker.previewOperation(.batchEdit(snapshot: snapshot, edits: edits))
    }

    func applyBatchCellEdits(documentID: UUID, database: String, snapshot: UInt32, edits: [JDBCCellEdit]) async throws {
        guard let worker = workerForBrowse(in: database) else {
            throw JDBCError(localizing: "数据库连接已关闭。请重新打开。")
        }
        try await worker.performOperation(.batchEdit(snapshot: snapshot, edits: edits))
        await reloadDocumentAfterBatchWrite(documentID: documentID, database: database,
                                            message: WorkbenchLocalization.string("已批量更新 \(edits.count) 个单元格。"))
    }

    func previewBatchRowInserts(database: String, objectID: UInt32, rows: [[JDBCInsertValue]]) async throws -> String {
        guard let worker = workerForBrowse(in: database) else {
            throw JDBCError(localizing: "数据库连接已关闭。请重新打开。")
        }
        return try await worker.previewOperation(.batchInsert(object: objectID, rows: rows))
    }

    func applyBatchRowInserts(documentID: UUID, database: String, objectID: UInt32, rows: [[JDBCInsertValue]]) async throws {
        guard let worker = workerForBrowse(in: database) else {
            throw JDBCError(localizing: "数据库连接已关闭。请重新打开。")
        }
        try await worker.performOperation(.batchInsert(object: objectID, rows: rows))
        await reloadDocumentAfterBatchWrite(documentID: documentID, database: database,
                                            message: WorkbenchLocalization.string("已批量粘贴新增 \(rows.count) 行。"))
    }
}
