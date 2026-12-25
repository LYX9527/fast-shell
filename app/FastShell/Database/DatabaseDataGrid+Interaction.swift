import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchCore
import WorkbenchUI

extension DatabaseDataGrid {
    func claimGridInputFocus() {
        selectionFocusNonce = UUID()
        if onStageSelectionEdit == nil {
            hasKeyboardFocus = true
        } else {
            hasKeyboardFocus = false
        }
    }

    func selectEntireColumn(_ column: Int) {
        guard selectionEnabled, rowCount > 0, result.columns.indices.contains(column) else { return }
        if stagedEdit != nil { onDiscardInlineChanges?() }
        if inlineInsert != nil { onDiscardInlineChanges?() }
        inlineEdit?.cancel()
        let extending = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
        let anchorCol = (extending ? selection?.anchor.column : nil) ?? column
        selection = Selection(
            anchor: Address(row: 0, column: anchorCol),
            end: Address(row: rowCount - 1, column: column)
        )
        claimGridInputFocus()
    }

    func handleSmartPaste(for sel: Selection?) {
        let range = sel.map { DatabaseGridSelection(rows: $0.rows, columns: $0.columns) }
        onPaste?(range)
    }

    var inlineEdit: DatabaseGridEdit? {
        if let tableEdit { return tableEdit }
        guard let draft = localDraft else { return nil }
        let original = draft.original.kind == .oversized ? "" : displayText(draft.original)
        let unchanged = draft.isNull ? draft.original.kind == .null
            : draft.original.kind != .null && draft.value.utf8.elementsEqual(original.utf8)
        return DatabaseGridEdit(id: draft.id, row: draft.address.row, column: draft.address.column,
            value: Binding(get: { localDraft?.isNull == false ? localDraft?.value ?? "" : "" }, set: { value in
                guard localDraft?.id == draft.id else { return }
                localDraft?.value = value
                localDraft?.isNull = false
            }), isNull: draft.isNull, busy: false, canLeaveWithoutChanges: unchanged,
            save: { saveLocalDraft(draft.id) }, cancel: { localDraft = nil },
            toggleNull: { localDraft?.isNull.toggle() })
    }

    func saveLocalDraft(_ id: UUID) {
        guard let draft = localDraft, draft.id == id else { return }
        if inlineEdit?.canLeaveWithoutChanges == true { localDraft = nil; return }
        guard draft.isNull || draft.value.utf8.count <= JDBCGridLimits.cellBytes else {
            localNotice = WorkbenchLocalization.string("新值超过 4 MiB，未保存。", locale: locale)
            return
        }
        localValues[draft.address] = .init(kind: draft.isNull ? .null : .text, value: draft.isNull ? "" : draft.value)
        localDraft = nil
        localNotice = WorkbenchLocalization.string("已修改当前查询结果，未写入数据库。", locale: locale)
    }

    func inlineInsertRowView(_ ins: DatabaseInlineInsertRow, rail: CGFloat, columns: [Int], allWidths: [CGFloat], width: CGFloat) -> some View {
        let writableIndices = ins.options.indices.filter { ins.options[$0].contains(.writable) }
        return HStack(alignment: .top, spacing: 0) {
            if rail > 0 {
                Text(verbatim: "+")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(PanelPalette.accent)
                    .padding(.trailing, 9)
                    .frame(width: rail, height: rowHeight, alignment: .trailing)
                    .background(PanelPalette.selected)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(PanelPalette.accent).frame(width: 2.5)
                    }
                    .overlay(alignment: .trailing) { divider }
            }

            ForEach(columns, id: \.self) { col in
                let colWidth = allWidths[col]
                let opt = ins.options.indices.contains(col) ? ins.options[col] : JDBCInsertColumn(rawValue: 4)
                let field = ins.fields.indices.contains(col) ? ins.fields[col] : DatabaseInsertField(mode: .databaseDefault)
                let writable = opt.contains(.writable)
                let omittable = opt.contains(.omittable)
                let nullable = opt.contains(.nullable)
                let isFocused = writable && activeInsertColumn == col

                ZStack(alignment: .leading) {
                    if isFocused {
                        DatabaseInlineInsertCellField(
                            text: Binding(
                                get: { field.mode == .value ? field.value : "" },
                                set: { newVal in
                                    ins.updateField(col, .value, newVal)
                                }
                            ),
                            placeholder: field.mode == .null ? "NULL" : (omittable ? "(Default)" : ""),
                            editable: !ins.busy,
                            onCommit: ins.commit,
                            onCancel: ins.cancel,
                            onTab: { reverse in
                                guard !writableIndices.isEmpty else { return }
                                if let pos = writableIndices.firstIndex(of: col) {
                                    let nextPos = reverse
                                        ? (pos - 1 + writableIndices.count) % writableIndices.count
                                        : (pos + 1) % writableIndices.count
                                    activeInsertColumn = writableIndices[nextPos]
                                } else {
                                    activeInsertColumn = writableIndices[0]
                                }
                            }
                        )
                        .id("\(ins.draftID)-\(col)")
                        .padding(.horizontal, 6)
                        .frame(width: colWidth, height: rowHeight)
                        .background(PanelPalette.surface)
                        .overlay {
                            Rectangle().strokeBorder(PanelPalette.accent, lineWidth: 1.5).allowsHitTesting(false)
                        }
                    } else {
                        let labelText: String = switch field.mode {
                        case .databaseDefault: "(Default)"
                        case .null: "NULL"
                        case .value: field.value.isEmpty && omittable ? "(Default)" : field.value
                        }
                        let isMuted = field.mode != .value || (field.value.isEmpty && omittable)
                        Text(verbatim: labelText)
                            .font(.system(size: 11, design: .monospaced).italic(isMuted))
                            .foregroundStyle(isMuted ? PanelPalette.muted : PanelPalette.ink)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .frame(width: colWidth, height: rowHeight, alignment: .leading)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if writable { activeInsertColumn = col }
                            }
                    }
                }
                .frame(width: colWidth, height: rowHeight)
                .background(PanelPalette.selected.opacity(0.65))
                .overlay(alignment: .trailing) { divider }
                .workbenchContextMenu(result.columns.indices.contains(col) ? result.columns[col] : "") {
                    var items: [WorkbenchPopupItem] = [
                        WorkbenchPopupItem(WorkbenchLocalization.string("保存新增行", locale: locale), icon: "checkmark", enabled: !ins.busy, shortcutHint: "↩", action: ins.commit),
                        WorkbenchPopupItem(WorkbenchLocalization.string("放弃新增行", locale: locale), icon: "xmark", enabled: !ins.busy, shortcutHint: "Esc", action: ins.cancel)
                    ]
                    if writable && omittable {
                        items.append(WorkbenchPopupItem(WorkbenchLocalization.string("设为默认值 (Default)", locale: locale), icon: "arrow.uturn.backward", separator: true) {
                            ins.updateField(col, .databaseDefault, "")
                        })
                    }
                    if writable && nullable {
                        items.append(WorkbenchPopupItem(WorkbenchLocalization.string("设为 NULL", locale: locale), icon: "nosign") {
                            ins.updateField(col, .null, "")
                        })
                    }
                    return items
                }
            }
        }
        .frame(width: width, alignment: .leading)
        .overlay(alignment: .bottom) {
            Rectangle().fill(PanelPalette.accent.opacity(0.45)).frame(height: 1).allowsHitTesting(false)
        }
    }

    func cellActions(_ cell: TabularCell, at address: Address) -> [WorkbenchPopupItem] {
        var actions: [WorkbenchPopupItem] = []
        if stagedEdit != nil {
            actions.append(WorkbenchPopupItem(WorkbenchLocalization.string("保存当前修改", locale: locale), icon: "checkmark", shortcutHint: "↩") {
                onCommitInlineChanges?()
            })
            actions.append(WorkbenchPopupItem(WorkbenchLocalization.string("放弃当前修改", locale: locale), icon: "xmark", shortcutHint: "Esc") {
                onDiscardInlineChanges?()
            })
        }
        if let selection, selection.contains(address) {
            let range = DatabaseGridSelection(rows: selection.rows, columns: selection.columns)
            let batchCount = editableCellCount?(range) ?? 0
            if let onStageSelectionEdit, batchCount > 0 {
                actions.append(WorkbenchPopupItem(WorkbenchLocalization.string("设为 NULL", locale: locale), icon: "nosign") {
                    onStageSelectionEdit(range, "", true)
                })
                let colType = columnMeta.indices.contains(address.column) ? columnMeta[address.column].dataType : ""
                if colType.localizedCaseInsensitiveContains("date") || colType.localizedCaseInsensitiveContains("time") {
                    actions.append(WorkbenchPopupItem(WorkbenchLocalization.string("填入当前时间 NOW()", locale: locale), icon: "clock") {
                        let nowStr = DatabaseValueInspectorDrawer.currentTimestampLiteral(for: colType)
                        onStageSelectionEdit(range, nowStr, false)
                    })
                }
            }
            if !selection.isSingle {
                actions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制选中区域", locale: locale), icon: "selection.pin.in.out", shortcutHint: "⌘C") { copy(selection) })
                actions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制选中区域（含表头）", locale: locale), icon: "tablecells") { copy(selection, includeHeader: true) })
            }
        }
        if cell.kind != .oversized || !cell.value.isEmpty {
            actions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制单元格", locale: locale), icon: "doc.on.doc") { copyText(displayText(cell)) })
        }
        if let inspected = buildInspectedCell(at: address), let onInspectCell {
            actions.append(WorkbenchPopupItem(WorkbenchLocalization.string("在值查看器中展开", locale: locale), icon: "doc.text.magnifyingglass") {
                onInspectCell(inspected, true)
            })
        }
        let colName = result.columns.indices.contains(address.column) ? result.columns[address.column] : ""
        if cell.kind != .null, !cell.value.isEmpty, let fk = foreignKeysByColumn[colName], let onJumpForeignKey {
            actions.append(WorkbenchPopupItem(WorkbenchLocalization.string("跳转父表 \(fk.refTable) ↗", locale: locale), icon: "arrow.turn.up.right") {
                onJumpForeignKey(fk, resolveFKPairs(for: fk, row: address.row, fallbackValue: cell.value))
            })
        }
        if cell.kind != .null, cell.kind != .blob, !cell.value.isEmpty, let smartEntityActions {
            let smart = smartEntityActions(cell.value)
            if !smart.isEmpty {
                actions.append(contentsOf: smart)
            }
        }
        if let onAddRow {
            actions.append(WorkbenchPopupItem(WorkbenchLocalization.string("新增记录", locale: locale), icon: "plus", separator: true, shortcutHint: "⌘N") {
                onAddRow()
            })
        }
        if let edit = inlineEdit, edit.row == address.row, edit.column == address.column {
            actions = [
                WorkbenchPopupItem(WorkbenchLocalization.string("保存编辑", locale: locale), icon: "checkmark", enabled: !edit.busy, shortcutHint: "↩", action: edit.save),
                WorkbenchPopupItem(WorkbenchLocalization.string("复制编辑值", locale: locale), icon: "doc.on.doc") { copyText(edit.isNull ? "NULL" : edit.value.wrappedValue) },
                WorkbenchPopupItem(edit.isNull ? WorkbenchLocalization.string("输入值", locale: locale) : WorkbenchLocalization.string("设为 NULL", locale: locale), icon: "pencil", enabled: !edit.busy, action: edit.toggleNull),
                WorkbenchPopupItem(WorkbenchLocalization.string("取消编辑", locale: locale), icon: "xmark", enabled: !edit.busy, action: edit.cancel)
            ]
        } else if isEditable(address), (selection == nil || selection?.isSingle == true || selection?.contains(address) == false) {
            actions.insert(WorkbenchPopupItem(WorkbenchLocalization.string("编辑单元格", locale: locale), icon: "pencil") { activateCell(address) }, at: 0)
        }
        return actions
    }

    func column(at x: CGFloat, edges: [CGFloat]) -> Int? {
        guard edges.count > 1, edges[0] <= x, x < edges[edges.count - 1] else { return nil }
        var first = 1
        var last = edges.count - 1
        while first < last {
            let mid = first + (last - first) / 2
            if x < edges[mid] { last = mid }
            else { first = mid + 1 }
        }
        return first - 1
    }

    func cell(at address: Address) -> TabularCell? {
        guard (0..<rowCount).contains(address.row), result.columns.indices.contains(address.column),
              result.rows[address.row].indices.contains(address.column) else { return nil }
        return localValues[address] ?? result.rows[address.row][address.column]
    }

    func exitSelection() {
        selection = nil
        hasKeyboardFocus = false
        inlineEdit?.cancel()
    }

    func isEditable(_ address: Address) -> Bool {
        selectionEnabled && inlineEdit == nil && (onEdit != nil || allowsLocalEdits) && cell(at: address) != nil
    }

    @discardableResult
    func activateCell(_ address: Address) -> Bool {
        guard isEditable(address), let cell = cell(at: address) else { return false }
        select(address)
        if let onEdit { onEdit(address.row, address.column) }
        else {
            localDraft = LocalDraft(address: address, original: cell,
                                    value: cell.kind == .null || cell.kind == .oversized ? "" : displayText(cell),
                                    isNull: cell.kind == .null)
            localNotice = cell.kind == .oversized ? WorkbenchLocalization.string("原值超过读取上限，未载入编辑格。", locale: locale) : nil
        }
        return true
    }

    func select(_ address: Address, extend: Bool = false) {
        selection = Selection(anchor: extend ? selection?.anchor ?? address : address, end: address)
        claimGridInputFocus()
    }

    func move(row: Int, column: Int, extend: Bool, scroll: ScrollViewProxy) -> KeyPress.Result {
        guard rowCount > 0, !result.columns.isEmpty else { return .ignored }
        let current = selection?.end
        let next = current.map {
            Address(row: min(rowCount - 1, max(0, $0.row + row)),
                    column: min(result.columns.count - 1, max(0, $0.column + column)))
        } ?? Address(row: 0, column: 0)
        guard cell(at: next) != nil else { return .ignored }
        select(next, extend: extend)
        if current?.row != next.row { scroll.scrollTo(next.row) }
        if current?.column != next.column { scroll.scrollTo(next) }
        return .handled
    }

    func cellPreview(_ cell: TabularCell, width: CGFloat) -> String {
        switch cell.kind {
        case .null:
            return "NULL"
        case .oversized where cell.value.isEmpty:
            return "[BLOB]"
        default:
            // Only a display preview; the backing cell remains untouched for editing and copying.
            let scalars = cell.value.unicodeScalars
            let line = scalars.prefix(Int(width / 4) + 12).prefix { !CharacterSet.newlines.contains($0) }
            return (cell.kind == .blob ? "0x" : "") + String(line) + (line.endIndex != scalars.endIndex || cell.kind == .oversized ? "…" : "")
        }
    }

    func displayText(_ cell: TabularCell) -> String {
        switch cell.kind {
        case .null: "NULL"
        case .blob: "0x" + cell.value
        default: cell.value
        }
    }

    func selectOrCopyRow(_ row: Int) {
        guard selectionEnabled else { copyRow(row); return }
        if inlineEdit?.canLeaveWithoutChanges == true { inlineEdit?.cancel() }
        if !result.columns.isEmpty, inlineEdit == nil || inlineEdit?.canLeaveWithoutChanges == true,
           NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
            let anchor = selection?.anchor.row ?? row
            selection = Selection(anchor: Address(row: anchor, column: 0), end: Address(row: row, column: result.columns.count - 1))
            claimGridInputFocus()
        } else { copyRow(row) }
    }

    func copyRow(_ row: Int) {
        guard !result.columns.isEmpty else { return }
        let wholeRow = Selection(anchor: Address(row: row, column: 0),
                                 end: Address(row: row, column: result.columns.count - 1))
        if selectionEnabled, inlineEdit == nil || inlineEdit?.canLeaveWithoutChanges == true {
            selection = wholeRow
            claimGridInputFocus()
        }
        copy(wholeRow, entireRow: true)
    }

    func copy(_ selection: Selection, entireRow: Bool = false, includeHeader: Bool = false) {
        if selection.isSingle, !entireRow, !includeHeader {
            if let cell = cell(at: selection.anchor) { copyText(displayText(cell)) }
            return
        }
        func quoteField(_ value: String) -> String {
            guard value.contains(where: { $0.isNewline || $0 == "\t" || $0 == "\"" }) else { return value }
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        var lines: [String] = []
        if includeHeader {
            let headerLine = selection.columns.map { col in
                result.columns.indices.contains(col) ? quoteField(result.columns[col]) : ""
            }.joined(separator: "\t")
            lines.append(headerLine)
        }
        // Quote fields containing whitespace delimiters so each record keeps its original shape.
        lines += selection.rows.map { row in
            selection.columns.map { column in
                let value = cell(at: Address(row: row, column: column)).map(displayText) ?? ""
                return quoteField(value)
            }.joined(separator: "\t")
        }
        copyText(lines.joined(separator: "\n"), message: entireRow ? "已复制整行" : "已复制选中区域")
    }

    func copyRowsAsJSON(_ rows: [Int]) {
        guard !rows.isEmpty, !result.columns.isEmpty else { return }
        let json = serializeRowsAsJSON(rows)
        copyText(json, message: "已复制为 JSON")
    }

    func copyRowsAsSQL(_ rows: [Int], asUpdate: Bool) {
        let validRows = rows.filter { (0..<rowCount).contains($0) }.map { r in
            result.columns.indices.map { c in
                cell(at: Address(row: r, column: c)) ?? TabularCell(kind: .null, value: "")
            }
        }
        guard !validRows.isEmpty, !result.columns.isEmpty else { return }
        let sql: String
        if asUpdate {
            sql = DatabaseSQLRowExporter.updateStatements(
                tableName: tableName,
                schemaName: schemaName,
                columns: result.columns,
                rows: validRows,
                columnMeta: columnMeta,
                primaryKeyColumns: primaryKeyColumns,
                engine: engine
            )
            copyText(sql, message: "已复制为 SQL UPDATE")
        } else {
            sql = DatabaseSQLRowExporter.insertStatements(
                tableName: tableName,
                schemaName: schemaName,
                columns: result.columns,
                rows: validRows,
                columnMeta: columnMeta,
                engine: engine
            )
            copyText(sql, message: "已复制为 SQL INSERT")
        }
    }

    func resolveFKPairs(for fk: DatabaseForeignKeyTarget, row: Int, fallbackValue: String) -> [(columnName: String, value: String)] {
        guard !fk.sourceColumns.isEmpty, fk.sourceColumns.count == fk.refColumns.count else {
            return [(columnName: fk.refColumn, value: fallbackValue)]
        }
        var pairs: [(columnName: String, value: String)] = []
        for (srcCol, refCol) in zip(fk.sourceColumns, fk.refColumns) {
            if let colIdx = result.columns.firstIndex(where: { $0.caseInsensitiveCompare(srcCol) == .orderedSame }),
               let c = cell(at: Address(row: row, column: colIdx)),
               c.kind != .null {
                pairs.append((columnName: refCol, value: c.value))
            }
        }
        return pairs.isEmpty ? [(columnName: fk.refColumn, value: fallbackValue)] : pairs
    }

    func buildInspectedCell(at address: Address) -> DatabaseInspectedCell? {
        guard let c = cell(at: address), result.columns.indices.contains(address.column) else { return nil }
        let colName = result.columns[address.column]
        let type = columnMeta.indices.contains(address.column) ? columnMeta[address.column].dataType : ""
        let fk = foreignKeysByColumn[colName]
        let fkPairs = fk.map { resolveFKPairs(for: $0, row: address.row, fallbackValue: c.value) } ?? []
        var pkVals: [String] = []
        var resolvedPKCols: [String] = []
        for pkName in primaryKeyColumns {
            if let idx = result.columns.firstIndex(where: { $0.caseInsensitiveCompare(pkName) == .orderedSame }),
               let pkCell = cell(at: Address(row: address.row, column: idx)),
               pkCell.kind != .null {
                resolvedPKCols.append(pkName)
                pkVals.append(pkCell.value)
            }
        }
        return DatabaseInspectedCell(
            columnName: colName,
            dataType: type,
            rowNumber: rowOffset + address.row + 1,
            cell: c,
            foreignKey: fk,
            fkFilterPairs: fkPairs,
            rowIndex: address.row,
            columnIndex: address.column,
            pkColumns: resolvedPKCols,
            pkValues: pkVals,
            canWriteBack: onEdit != nil
        )
    }

    func serializeRowsAsJSON(_ rows: [Int]) -> String {
        var seenKeys: [String: Int] = [:]
        let keys: [String] = result.columns.enumerated().map { idx, raw in
            let base = raw.isEmpty ? "column_\(idx + 1)" : raw
            let count = seenKeys[base, default: 0] + 1
            seenKeys[base] = count
            return count == 1 ? base : "\(base)_\(count)"
        }
        let escapedKeys = keys.map(Self.escapeJSONString)

        var out = "[\n"
        let validRows = rows.filter { (0..<rowCount).contains($0) }
        for (rowIdx, row) in validRows.enumerated() {
            out += "  {\n"
            for col in result.columns.indices {
                let address = Address(row: row, column: col)
                let coord = DatabaseStagedGridEdit.CellCoord(row: row, column: col)
                let effectiveCell: TabularCell
                if stagedCoordSet.contains(coord), let stagedEdit {
                    if let stagedVal = stagedEdit.resolvedValue(for: coord) {
                        effectiveCell = .init(kind: .text, value: stagedVal)
                    } else {
                        effectiveCell = .init(kind: .null, value: "")
                    }
                } else {
                    effectiveCell = cell(at: address) ?? .init(kind: .null, value: "")
                }
                let rawType = columnMeta.indices.contains(col) ? columnMeta[col].dataType.lowercased() : ""
                let encodedValue = Self.encodeJSONCell(effectiveCell, columnType: rawType)
                out += "    \(escapedKeys[col]): \(encodedValue)"
                if col < result.columns.count - 1 { out += "," }
                out += "\n"
            }
            out += "  }"
            if rowIdx < validRows.count - 1 { out += "," }
            out += "\n"
        }
        out += "]"
        return out
    }

    static func encodeJSONCell(_ cell: TabularCell, columnType: String) -> String {
        switch cell.kind {
        case .null:
            return "null"
        case .blob:
            return escapeJSONString("0x" + cell.value)
        case .number:
            if isValidRFC8259Number(cell.value) { return cell.value }
            return escapeJSONString(cell.value)
        case .text, .oversized:
            if cell.kind == .text {
                let isBoolCol = columnType == "bool" || columnType == "boolean" || columnType == "bit(1)"
                if isBoolCol {
                    switch cell.value.lowercased() {
                    case "true", "t", "1": return "true"
                    case "false", "f", "0": return "false"
                    default: break
                    }
                }
                let isNumericCol = ["int", "serial", "dec", "num", "float", "double", "real", "money"]
                    .contains { columnType.contains($0) }
                if isNumericCol, isValidRFC8259Number(cell.value) {
                    return cell.value
                }
                if (columnType == "json" || columnType == "jsonb"),
                   !cell.value.isEmpty,
                   (try? JSONSerialization.jsonObject(with: Data(cell.value.utf8), options: .fragmentsAllowed)) != nil {
                    return cell.value.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            return escapeJSONString(cell.value)
        }
    }

    static func isValidRFC8259Number(_ raw: String) -> Bool {
        let bytes = Array(raw.utf8)
        guard !bytes.isEmpty else { return false }
        var i = 0
        if bytes[i] == 45 { // '-'
            i += 1
            guard i < bytes.count else { return false }
        }
        if bytes[i] == 48 { // '0'
            i += 1
            if i < bytes.count, (48...57).contains(bytes[i]) { return false } // leading zero
        } else if (49...57).contains(bytes[i]) {
            while i < bytes.count, (48...57).contains(bytes[i]) { i += 1 }
        } else {
            return false
        }
        if i < bytes.count, bytes[i] == 46 { // '.'
            i += 1
            guard i < bytes.count, (48...57).contains(bytes[i]) else { return false }
            while i < bytes.count, (48...57).contains(bytes[i]) { i += 1 }
        }
        if i < bytes.count, bytes[i] == 101 || bytes[i] == 69 { // 'e' or 'E'
            i += 1
            if i < bytes.count, bytes[i] == 43 || bytes[i] == 45 { i += 1 }
            guard i < bytes.count, (48...57).contains(bytes[i]) else { return false }
            while i < bytes.count, (48...57).contains(bytes[i]) { i += 1 }
        }
        return i == bytes.count
    }

    static func escapeJSONString(_ value: String) -> String {
        var out = "\""
        out.reserveCapacity(value.count + 2)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5c: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x0c: out += "\\f"
            case 0x0a: out += "\\n"
            case 0x0d: out += "\\r"
            case 0x09: out += "\\t"
            case 0x00..<0x20:
                out += String(format: "\\u%04x", scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
        return out
    }

    func copyText(_ text: String, message: LocalizedStringResource = "已复制到剪贴板") {
        copyDatabaseValue(text, to: clipboard(), toast: toast,
                          message: WorkbenchLocalization.string(message, locale: locale))
    }
}

@MainActor private func copyDatabaseValue(_ value: String, to board: NSPasteboard, toast: WorkbenchToastCenter?,
                                          message: String? = nil) {
    board.clearContents()
    if board.setString(value, forType: .string), let toast {
        toast.show(message.map { .copied($0) } ?? .copied())
    }
}

/// A native editor occupies the selected cell and receives the full, unformatted value.
struct DatabaseCellTextEditor: NSViewRepresentable {
    @Binding var value: String
    let editable: Bool
    let label: String
    let clipboard: @MainActor () -> NSPasteboard
    let save: @MainActor @Sendable () -> Void
    let cancel: @MainActor @Sendable () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(value: $value) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = makeEditor(coordinator: context.coordinator)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        return scroll
    }

    private func makeEditor(coordinator: Coordinator) -> NSTextView {
        let container = NSTextContainer(containerSize: NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        let layout = NSLayoutManager()
        layout.allowsNonContiguousLayout = true
        layout.addTextContainer(container)
        let storage = NSTextStorage()
        storage.addLayoutManager(layout)
        let editor = Editor(frame: NSRect(x: 0, y: 0, width: 1, height: 1), textContainer: container)
        editor.editStorage = storage
        editor.delegate = coordinator
        editor.drawsBackground = false
        editor.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        editor.textColor = PanelPalette.Native.ink
        editor.insertionPointColor = PanelPalette.Native.accent
        editor.textContainerInset = NSSize(width: 3, height: 4)
        editor.autoresizingMask = [.width]
        // With a custom text container, AppKit otherwise caps the document view at the clip view height.
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isAutomaticDataDetectionEnabled = false
        return editor
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        guard let editor = view.documentView as? Editor else { return }
        let coordinator = context.coordinator
        coordinator.value = $value
        editor.clipboard = clipboard
        editor.save = save
        editor.cancel = cancel
        if !coordinator.text.utf8.elementsEqual(value.utf8) {
            coordinator.text = value
            editor.string = value
        }
        editor.isEditable = editable
        editor.setAccessibilityLabel(label)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var value: Binding<String>
        var text = ""
        init(value: Binding<String>) { self.value = value }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, editor.isEditable else { return }
            text = editor.string
            value.wrappedValue = text
        }
    }

    private final class Editor: NSTextView {
        var editStorage: NSTextStorage? // NSTextView only retains the objects it creates itself.
        var clipboard: (@MainActor () -> NSPasteboard)?
        var save: (() -> Void)?
        var cancel: (() -> Void)?

        override func copy(_ sender: Any?) {
            // Write the raw UTF-16 selection as plain text, without AppKit export transformations.
            guard let board = clipboard?() else { super.copy(sender); return }
            let source = string as NSString
            let ranges = selectedRanges.map(\.rangeValue).filter { $0.length > 0 && NSMaxRange($0) <= source.length }
            guard !ranges.isEmpty else { return }
            let selectedText = ranges.map { source.substring(with: $0) }.joined(separator: "\n")
            copyDatabaseValue(selectedText, to: board, toast: nil)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.makeFirstResponder(self)
        }

        override func keyDown(with event: NSEvent) {
            if isEditable, !hasMarkedText() {
                let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
                if modifiers.isEmpty {
                    if event.keyCode == 36 || event.keyCode == 76 { save?(); return }
                    if event.keyCode == 53 { cancel?(); return }
                } else if modifiers == .shift, event.keyCode == 36 || event.keyCode == 76 {
                    insertNewline(nil)
                    return
                }
            }
            super.keyDown(with: event)
        }
    }
}

private extension Font {
    func italic(_ active: Bool) -> Font {
        active ? self.italic() : self
    }
}

/// Inline single-line NSTextField for Navicat-style inline new row cells (`Tab`, `Shift+Tab`, `Enter` save, `Esc` cancel).
private struct DatabaseInlineInsertCellField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let editable: Bool
    let onCommit: @MainActor @Sendable () -> Void
    let onCancel: @MainActor @Sendable () -> Void
    let onTab: @MainActor @Sendable (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = FocusableInsertField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        field.textColor = PanelPalette.Native.ink
        field.placeholderString = placeholder
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        nsView.placeholderString = placeholder
        nsView.isEditable = editable
        if nsView.currentEditor() == nil && nsView.stringValue != text {
            nsView.stringValue = text
        } else if nsView.stringValue != text && ((nsView.currentEditor() as? NSTextView)?.hasMarkedText() != true) {
            nsView.stringValue = text
        }
    }

    private final class FocusableInsertField: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self, let win = self.window else { return }
                win.makeFirstResponder(self)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: DatabaseInlineInsertCellField
        init(parent: DatabaseInlineInsertCellField) { self.parent = parent }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() { return false }
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onCommit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            case #selector(NSResponder.insertTab(_:)):
                parent.onTab(false)
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                parent.onTab(true)
                return true
            default:
                return false
            }
        }
    }
}

/// AppKit NSTextView responder that captures direct keyboard typing & Chinese IME composition
/// whenever one or multiple cells are selected in the grid, previewing values inline across all
/// selected cells and committing on Return/Enter — exact Navicat Grid View UX.
struct DatabaseGridSelectionCaptureView: NSViewRepresentable {
    let focusNonce: UUID
    let isStaging: Bool
    let stagedText: String
    let onTypeText: (String) -> Void
    let onSetNull: () -> Void
    let onCommit: () -> Void
    let onEscape: () -> Void
    let onMove: (Int, Int, Bool) -> Void
    let onSelectAll: () -> Void
    let onCopy: () -> Void
    let onPaste: () -> Void
    let onAddRow: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> CaptureTextView {
        let container = NSTextContainer(containerSize: NSSize(width: 10_000, height: 10_000))
        let layout = NSLayoutManager()
        layout.addTextContainer(container)
        let storage = NSTextStorage()
        storage.addLayoutManager(layout)
        let tv = CaptureTextView(frame: NSRect(x: 0, y: 0, width: 80, height: 20), textContainer: container)
        tv.backingStorage = storage
        tv.delegate = context.coordinator
        tv.coordinator = context.coordinator
        tv.isEditable = true
        tv.isSelectable = true
        tv.isRichText = false
        tv.drawsBackground = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        return tv
    }

    func updateNSView(_ nsView: CaptureTextView, context: Context) {
        context.coordinator.parent = self
        if !nsView.hasMarkedText() {
            let desired = isStaging ? stagedText : ""
            if nsView.string != desired {
                context.coordinator.suppressChange = true
                nsView.string = desired
                nsView.setSelectedRange(NSRange(location: (desired as NSString).length, length: 0))
                context.coordinator.suppressChange = false
            }
        }
        let nonceChanged = context.coordinator.lastFocusNonce != focusNonce
        context.coordinator.lastFocusNonce = focusNonce
        if let win = nsView.window {
            let inOtherTextInput = (win.firstResponder is NSTextView) && ((win.firstResponder as? CaptureTextView) == nil)
            if nonceChanged || (win.firstResponder !== nsView && !inOtherTextInput) {
                win.makeFirstResponder(nsView)
                DispatchQueue.main.async { [weak nsView] in
                    guard let nsView, let w = nsView.window else { return }
                    let otherText = (w.firstResponder is NSTextView) && ((w.firstResponder as? CaptureTextView) == nil)
                    if w.firstResponder !== nsView && (!otherText || nonceChanged) {
                        w.makeFirstResponder(nsView)
                    }
                }
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: DatabaseGridSelectionCaptureView
        var suppressChange = false
        var lastFocusNonce: UUID?

        init(parent: DatabaseGridSelectionCaptureView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard !suppressChange, let tv = notification.object as? NSTextView else { return }
            parent.onTypeText(tv.string)
        }
    }

    final class CaptureTextView: NSTextView {
        var backingStorage: NSTextStorage?
        weak var coordinator: Coordinator?

        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self, let win = self.window else { return }
                win.makeFirstResponder(self)
            }
        }

        override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
            super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
            if let coord = coordinator, !coord.suppressChange {
                coord.parent.onTypeText(self.string)
            }
        }

        override func keyDown(with event: NSEvent) {
            guard let parent = coordinator?.parent else { super.keyDown(with: event); return }
            if hasMarkedText() {
                super.keyDown(with: event)
                return
            }
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if flags == .command {
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "c": parent.onCopy(); return
                case "v": parent.onPaste(); return
                case "a": parent.onSelectAll(); return
                case "s": parent.onCommit(); return
                case "n": parent.onAddRow(); return
                default: break
                }
                if event.keyCode == 51 { // Cmd+Delete -> Set NULL
                    parent.onSetNull()
                    return
                }
            }
            switch event.keyCode {
            case 36, 76: // Return / Keypad Enter
                parent.onCommit()
                return
            case 53: // Escape
                parent.onEscape()
                return
            case 117: // Forward Delete -> Set NULL when not staging text
                if !parent.isStaging {
                    parent.onSetNull()
                    return
                }
            case 51: // Backspace when not yet staging -> start staging empty string!
                if !parent.isStaging && flags.isEmpty {
                    parent.onTypeText("")
                    return
                }
            case 123: // Left
                if !parent.isStaging && (flags.isEmpty || flags == .shift) {
                    parent.onMove(0, -1, flags == .shift); return
                }
            case 124: // Right
                if !parent.isStaging && (flags.isEmpty || flags == .shift) {
                    parent.onMove(0, 1, flags == .shift); return
                }
            case 126: // Up
                if !parent.isStaging && (flags.isEmpty || flags == .shift) {
                    parent.onMove(-1, 0, flags == .shift); return
                }
            case 125: // Down
                if !parent.isStaging && (flags.isEmpty || flags == .shift) {
                    parent.onMove(1, 0, flags == .shift); return
                }
            default:
                break
            }
            super.keyDown(with: event)
        }
    }
}
