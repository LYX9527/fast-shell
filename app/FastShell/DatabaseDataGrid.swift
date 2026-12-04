import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchCore
import WorkbenchUI

extension EnvironmentValues {
    @Entry var databaseGridClipboard: @MainActor () -> NSPasteboard = { .general }
}

struct DatabaseGridEdit {
    let id: UUID
    let row: Int
    let column: Int
    let value: Binding<String>
    let isNull: Bool
    let busy: Bool
    let canLeaveWithoutChanges: Bool
    let save: @MainActor @Sendable () -> Void
    let cancel: @MainActor @Sendable () -> Void
    let toggleNull: @MainActor @Sendable () -> Void
}

/// The caller owns the SQL and edit lifecycle; a grid selection only addresses this result snapshot.
struct DatabaseDataGrid: View {
    @Environment(\.locale) private var locale
    let result: TabularResult
    var rowOffset = 0
    var sortColumn: Int? = nil
    var ascending = true
    var onSort: ((Int) -> Void)? = nil
    var onEdit: ((Int, Int) -> Void)? = nil
    var tableEdit: DatabaseGridEdit? = nil
    var allowsLocalEdits = false
    var onSelectionChange: (([Int]) -> Void)? = nil
    var onDeleteRows: (([Int]) -> Void)? = nil
    var canDeleteRows: (([Int]) -> Bool)? = nil
    var selectionEnabled = true
    var onExitRowDraft: (() -> Void)? = nil

    @Environment(\.workbenchToast) private var toast
    @Environment(\.databaseGridClipboard) private var clipboard
    @FocusState private var hasKeyboardFocus: Bool
    @Binding var resizedWidths: [Int: CGFloat]
    @State private var selection: Selection?
    @State private var localDraft: LocalDraft?
    @State private var localValues: [Address: TabularCell] = [:]
    @State private var localNotice: String?
    @State private var measuredWidths: ColumnWidthSample?

    private struct ColumnWidthSample {
        let resultID: UUID
        let widths: [CGFloat]
    }

    private struct LocalDraft {
        let id = UUID()
        let address: Address
        let original: TabularCell
        var value: String
        var isNull: Bool
    }

    private struct Address: Hashable {
        let row: Int
        let column: Int
    }

    private struct Selection: Equatable {
        let anchor: Address
        var end: Address
        var rows: ClosedRange<Int> { min(anchor.row, end.row)...max(anchor.row, end.row) }
        var columns: ClosedRange<Int> { min(anchor.column, end.column)...max(anchor.column, end.column) }
        var isSingle: Bool { anchor == end }
        func contains(_ address: Address) -> Bool { rows.contains(address.row) && columns.contains(address.column) }
    }

    private let rowHeight: CGFloat = 23
    private let headerHeight: CGFloat = 27
    private var rowCount: Int { min(result.rows.count, 500) }

    var body: some View {
        // Comparing a draft to its original value can scan up to the full cell limit.
        let edit = inlineEdit
        VStack(spacing: 0) {
            grid(edit: edit)
            if let localNotice {
                Text(localNotice).font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(7)
            }
        }
        .background(PanelPalette.listing)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("数据库结果表")
        .onChange(of: result.id) {
            selection = nil
            localDraft = nil
            localValues = [:]
            localNotice = nil
            onSelectionChange?([])
        }
        .onChange(of: result.id, initial: true) {
            measuredWidths = ColumnWidthSample(resultID: result.id, widths: sampleColumnWidths())
        }
        .onChange(of: result.columns) { resizedWidths = [:] }
        .onChange(of: selection) { _, new in onSelectionChange?(new.map { Array($0.rows) } ?? []) }
        .onChange(of: edit?.id) { old, new in
            if old != nil && new == nil && selection != nil { hasKeyboardFocus = true }
        }
    }

    private func grid(edit: DatabaseGridEdit?) -> some View {
        let defaults = measuredWidths.flatMap { $0.resultID == result.id ? $0.widths : nil } ?? sampleColumnWidths()
        let widths = defaults.indices.map { resizedWidths[$0] ?? defaults[$0] }
        return GeometryReader { geometry in
            let rail = max(32, CGFloat(String(rowOffset + rowCount).count) * 7 + 14)
            let edges = widths.reduce(into: [rail]) { $0.append($0[$0.count - 1] + $1) }
            let width = max(geometry.size.width, edges.last ?? rail)
            ScrollViewReader { scroll in
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        if widths.isEmpty {
                            emptyMessage("没有结果列", width: width)
                        } else {
                            Section {
                                if rowCount == 0 { emptyMessage("没有数据行", width: width) }
                                ForEach(0..<rowCount, id: \.self) { row in
                                    dataRow(row, rail: rail, widths: widths, edges: edges, width: width, edit: edit)
                                }
                            } header: {
                                header(rail: rail, widths: widths, edges: edges, width: width)
                            }
                        }
                    }
                }
                .focusable()
                .focused($hasKeyboardFocus)
                .focusEffectDisabled()
                .overlay {
                    if hasKeyboardFocus && selection == nil {
                        Rectangle().strokeBorder(PanelPalette.accent, lineWidth: 1)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .onKeyPress(.escape) {
                    if let onExitRowDraft { onExitRowDraft(); return .handled }
                    guard inlineEdit?.busy != true, inlineEdit != nil || selection != nil else { return .ignored }
                    exitSelection()
                    return .handled
                }
                .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                    guard selectionEnabled, inlineEdit == nil, press.modifiers.isEmpty || press.modifiers == .shift else { return .ignored }
                    let row = press.key == .upArrow ? -1 : press.key == .downArrow ? 1 : 0
                    let column = press.key == .leftArrow ? -1 : press.key == .rightArrow ? 1 : 0
                    return move(row: row, column: column, extend: press.modifiers == .shift, scroll: scroll)
                }
                .onKeyPress(.return) {
                    guard inlineEdit == nil, let selection, selection.isSingle else { return .ignored }
                    return activateCell(selection.anchor) ? .handled : .ignored
                }
                .onKeyPress("c", phases: .down) { press in
                    guard inlineEdit == nil, press.modifiers == .command, let selection else { return .ignored }
                    copy(selection)
                    return .handled
                }
            }
        }
    }

    private var inlineEdit: DatabaseGridEdit? {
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

    private func saveLocalDraft(_ id: UUID) {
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

    private func sampleColumnWidths() -> [CGFloat] {
        let sample = result.rows.prefix(20)
        let cap: CGFloat = 264
        return result.columns.enumerated().map { index, name in
            var width = max(112, CGFloat(name.utf16.prefix(36).count) * 8 + 36)
            if width >= cap { return cap }
            for row in sample where row.indices.contains(index) {
                width = max(width, CGFloat(row[index].value.utf16.prefix(36).count) * 7 + 23)
                if width >= cap { return cap }
            }
            return width
        }
    }

    private func header(rail: CGFloat, widths: [CGFloat], edges: [CGFloat], width: CGFloat) -> some View {
        HStack(spacing: 0) {
            Text(verbatim: "#")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(PanelPalette.muted)
                .padding(.trailing, 7)
                .frame(width: rail, height: headerHeight, alignment: .trailing)
                .overlay(alignment: .trailing) { divider }
                .accessibilityLabel("行号")
                .accessibilityHint("点击任意行号复制整行")
                .accessibilityAddTraits(.isHeader)
            ForEach(widths.indices, id: \.self) { column in
                let name = result.columns[column]
                let sorted = column == sortColumn
                let selected = selection?.columns.contains(column) == true
                let label = HStack(spacing: 5) {
                    Text(verbatim: name).lineLimit(1)
                    if sorted {
                        Spacer(minLength: 0)
                        Image(systemName: ascending ? "chevron.up" : "chevron.down")
                            .font(.system(size: 8, weight: .semibold)).accessibilityHidden(true)
                    }
                }
                .font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 8)
                .frame(width: widths[column], height: headerHeight, alignment: .leading)
                .contentShape(Rectangle())
                Group {
                    if let onSort {
                        Button { onSort(column) } label: { label }
                            .buttonStyle(WorkbenchButton(ink: sorted ? PanelPalette.accent : PanelPalette.ink))
                            .accessibilityHint("按此列排序")
                    } else { label.foregroundStyle(sorted ? PanelPalette.accent : PanelPalette.ink) }
                }
                .background(selected ? PanelPalette.selected : .clear)
                .overlay(alignment: .trailing) { divider }
                .help(name)
                .accessibilityLabel(Text(verbatim: name))
                .accessibilityValue(sorted ? (ascending ? Text("升序") : Text("降序")) : Text(""))
                .accessibilityAddTraits(.isHeader)
            }
        }
        .frame(width: width, alignment: .leading)
        .background(PanelPalette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(PanelPalette.track).frame(height: 1)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .overlay(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                ForEach(widths.indices, id: \.self) { column in
                    let edge = edges[column + 1]
                    let hit = DatabaseColumnResizeTarget.hitWidth
                    // Shift the last target inward, but leave a clickable area between adjacent grips.
                    let start = max(min(edge - hit / 2, width - hit), edges[column] + hit / 2 + 8)
                    DatabaseColumnResizeTarget(name: result.columns[column], width: widths[column],
                                               boundary: edge - start, hitWidth: min(hit, width - start),
                                               height: headerHeight) { newWidth in
                        if widths[column] != newWidth { resizedWidths[column] = newWidth }
                    }
                    .offset(x: start)
                }
            }
            .frame(width: width, height: headerHeight, alignment: .topLeading)
        }
        .workbenchContextMenu(at: { point in
            guard let point, let column = column(at: point.x, edges: edges) else { return (WorkbenchLocalization.string("行号", locale: locale), []) }
            var actions = [WorkbenchPopupItem(WorkbenchLocalization.string("复制列名", locale: locale), icon: "doc.on.doc") { copyText(result.columns[column]) }]
            if let onSort {
                actions.append(WorkbenchPopupItem(WorkbenchLocalization.string("按此列排序", locale: locale), icon: "arrow.up.arrow.down") { onSort(column) })
            }
            return (result.columns[column], actions)
        })
        .zIndex(1)
    }

    private func dataRow(_ row: Int, rail: CGFloat, widths: [CGFloat], edges: [CGFloat], width: CGFloat, edit: DatabaseGridEdit?) -> some View {
        let rowNumber = rowOffset + row + 1
        let cells = result.rows[row]
        let overrides = localValues
        let rowSelection = selection.flatMap { $0.rows.contains(row) ? $0 : nil }
        let selectedColumns = rowSelection?.columns
        let activeColumn = rowSelection?.end.row == row ? rowSelection?.end.column : nil
        let rowEdit = edit.flatMap { $0.row == row ? $0 : nil }
        let editable = selectionEnabled && edit == nil && (onEdit != nil || allowsLocalEdits)
        return HStack(alignment: .top, spacing: 0) {
            Button { selectOrCopyRow(row) } label: {
                Text(verbatim: String(rowNumber))
                    .font(.system(size: 10, design: .monospaced))
                    .padding(.trailing, 7)
                    .frame(width: rail, height: rowHeight, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WorkbenchButton(ink: PanelPalette.muted, fill: rowSelection != nil ? PanelPalette.selected : PanelPalette.surface))
            .overlay(alignment: .trailing) { divider }
            .help("复制第 \(rowNumber) 行；按住 Shift 选择多行")
            .accessibilityLabel("复制第 \(rowNumber) 行")
            ForEach(widths.indices, id: \.self) { column in
                if cells.indices.contains(column) {
                    let address = Address(row: row, column: column)
                    let cell = overrides[address] ?? cells[column]
                    dataCell(cell, at: address, width: widths[column], edit: rowEdit,
                             selected: selectedColumns?.contains(column) == true, active: activeColumn == column,
                             editable: editable).id(address)
                } else {
                    Color.clear.frame(width: widths[column], height: rowHeight).accessibilityHidden(true)
                }
            }
        }
        .frame(width: width, alignment: .leading)
        .background(rowNumber.isMultiple(of: 2) ? PanelPalette.surface : PanelPalette.listing)
        .overlay {
            if selectionEnabled, edit == nil || edit?.canLeaveWithoutChanges == true {
                let excluded = rowEdit.flatMap { edit in
                    widths.indices.contains(edit.column) ? edges[edit.column]..<edges[edit.column + 1] : nil
                }
                DatabaseGridPointer(dataBounds: edges[0]..<(edges.last ?? edges[0]), excluded: excluded) { start, end, clicks, extending in
                    guard let startColumn = column(at: start.x, edges: edges) else { return }
                    inlineEdit?.cancel()
                    let address = Address(row: row, column: startColumn)
                    if let end {
                        let targetRow = max(0, min(rowCount - 1, row + Int(floor(end.y / rowHeight))))
                        let x = max(edges[0], min(edges[edges.count - 1] - 0.5, end.x))
                        guard let targetColumn = column(at: x, edges: edges) else { return }
                        selection = Selection(anchor: extending ? selection?.anchor ?? address : address,
                                              end: Address(row: targetRow, column: targetColumn))
                        hasKeyboardFocus = true
                    } else if clicks != 2 || extending || !activateCell(address) {
                        select(address, extend: extending)
                    }
                }.accessibilityHidden(true)
            }
        }
        .workbenchContextMenu(at: { point in
            let rowTitle = WorkbenchLocalization.string("第 \(rowNumber) 行", locale: locale)
            var rowActions = [WorkbenchPopupItem(WorkbenchLocalization.string("复制整行", locale: locale), icon: "list.bullet") { copyRow(row) }]
            if let onDeleteRows {
                let rows = selection?.rows.contains(row) == true ? selection.map { Array($0.rows) } ?? [row] : [row]
                rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("删除所选 \(rows.count) 行…", locale: locale), icon: "trash",
                                                     enabled: canDeleteRows?(rows) == true, separator: true) { onDeleteRows(rows) })
            }
            guard let point, let column = column(at: point.x, edges: edges) else { return (rowTitle, rowActions) }
            let address = Address(row: row, column: column)
            guard let cell = cell(at: address) else { return (rowTitle, rowActions) }
            return (result.columns[column], cellActions(cell, at: address) + rowActions)
        })
    }

    @ViewBuilder private func dataCell(_ cell: TabularCell, at address: Address, width: CGFloat, edit: DatabaseGridEdit?,
                                       selected: Bool, active: Bool, editable: Bool) -> some View {
        if let edit, edit.column == address.column {
            editCell(edit, column: result.columns[address.column], width: width)
        } else {
            let text = cellPreview(cell, width: width)
            let font = Font.system(size: 11, design: .monospaced)
            let isPlaceholder = cell.kind == .null || cell.kind == .oversized
            Text(verbatim: text)
                .font(isPlaceholder ? font.italic() : font)
                .foregroundStyle(isPlaceholder ? PanelPalette.muted : PanelPalette.ink)
                .lineLimit(1).padding(.horizontal, 8)
                .frame(width: width, height: rowHeight, alignment: .leading)
                .background(selected ? PanelPalette.selected : .clear)
                .overlay(alignment: .trailing) { divider }
                .overlay {
                    if active {
                        Rectangle().strokeBorder(PanelPalette.accent, lineWidth: hasKeyboardFocus ? 1.5 : 1)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("第 \(rowOffset + address.row + 1) 行，\(result.columns[address.column])"))
                .accessibilityValue(text.isEmpty ? Text("空字符串") : Text(verbatim: text))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityAction { if inlineEdit == nil { select(address) } }
                .accessibilityActions {
                    if cell.kind != .oversized { Button("复制单元格") { copyText(displayText(cell)) } }
                    if editable { Button("编辑单元格") { activateCell(address) } }
                }
        }
    }

    private func editCell(_ edit: DatabaseGridEdit, column: String, width: CGFloat) -> some View {
        let sample = edit.value.wrappedValue.utf8.prefix(100)
        let multiline = sample.count == 100 || sample.contains(10) || sample.contains(13)
        return DatabaseCellTextEditor(value: edit.value, editable: !edit.busy, label: WorkbenchLocalization.string("编辑 \(column)", locale: locale),
                                      clipboard: clipboard, save: edit.save, cancel: edit.cancel)
            .id(edit.id)
            .frame(width: width, height: multiline ? 144 : rowHeight)
            .background(PanelPalette.selected)
            .overlay(alignment: .topLeading) {
                if edit.isNull {
                    Text("NULL").font(.system(size: 11, design: .monospaced).italic()).foregroundStyle(PanelPalette.muted)
                        .padding(.leading, 10).padding(.top, 4).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .overlay { Rectangle().strokeBorder(PanelPalette.accent, lineWidth: 1.5).allowsHitTesting(false) }
            .help("Enter 保存，Shift+Enter 换行，Esc 取消")
    }

    private func cellActions(_ cell: TabularCell, at address: Address) -> [WorkbenchPopupItem] {
        var actions: [WorkbenchPopupItem] = []
        if cell.kind != .oversized {
            actions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制单元格", locale: locale), icon: "doc.on.doc") { copyText(displayText(cell)) })
        }
        if let selection, !selection.isSingle, selection.contains(address) {
            actions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制选中区域", locale: locale), icon: "selection.pin.in.out", shortcutHint: "⌘C") { copy(selection) })
        }
        if let edit = inlineEdit, edit.row == address.row, edit.column == address.column {
            actions = [
                WorkbenchPopupItem(WorkbenchLocalization.string("保存编辑", locale: locale), icon: "checkmark", enabled: !edit.busy, shortcutHint: "↩", action: edit.save),
                WorkbenchPopupItem(WorkbenchLocalization.string("复制编辑值", locale: locale), icon: "doc.on.doc") { copyText(edit.isNull ? "NULL" : edit.value.wrappedValue) },
                WorkbenchPopupItem(edit.isNull ? WorkbenchLocalization.string("输入值", locale: locale) : WorkbenchLocalization.string("设为 NULL", locale: locale), icon: "pencil", enabled: !edit.busy, action: edit.toggleNull),
                WorkbenchPopupItem(WorkbenchLocalization.string("取消编辑", locale: locale), icon: "xmark", enabled: !edit.busy, action: edit.cancel)
            ]
        } else if isEditable(address) {
            actions.insert(WorkbenchPopupItem(WorkbenchLocalization.string("编辑单元格", locale: locale), icon: "pencil") { activateCell(address) }, at: 0)
        }
        return actions
    }

    private var divider: some View {
        Rectangle().fill(PanelPalette.track).frame(width: 1)
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func emptyMessage(_ message: LocalizedStringResource, width: CGFloat) -> some View {
        Text(message).font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            .padding(12).frame(width: width, alignment: .leading)
    }

    private func column(at x: CGFloat, edges: [CGFloat]) -> Int? {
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

    private func cell(at address: Address) -> TabularCell? {
        guard (0..<rowCount).contains(address.row), result.columns.indices.contains(address.column),
              result.rows[address.row].indices.contains(address.column) else { return nil }
        return localValues[address] ?? result.rows[address.row][address.column]
    }

    private func exitSelection() {
        selection = nil
        hasKeyboardFocus = false
        inlineEdit?.cancel()
    }

    private func isEditable(_ address: Address) -> Bool {
        selectionEnabled && inlineEdit == nil && (onEdit != nil || allowsLocalEdits) && cell(at: address) != nil
    }

    @discardableResult
    private func activateCell(_ address: Address) -> Bool {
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

    private func select(_ address: Address, extend: Bool = false) {
        selection = Selection(anchor: extend ? selection?.anchor ?? address : address, end: address)
        hasKeyboardFocus = true
    }

    private func move(row: Int, column: Int, extend: Bool, scroll: ScrollViewProxy) -> KeyPress.Result {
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

    private func cellPreview(_ cell: TabularCell, width: CGFloat) -> String {
        switch cell.kind {
        case .null: return "NULL"
        case .oversized: return WorkbenchLocalization.string("值超过 4 MiB", locale: locale)
        default:
            // Only a display preview; the backing cell remains untouched for editing and copying.
            let scalars = cell.value.unicodeScalars
            let line = scalars.prefix(Int(width / 4) + 8).prefix { !CharacterSet.newlines.contains($0) }
            return (cell.kind == .blob ? "0x" : "") + String(line) + (line.endIndex != scalars.endIndex ? "…" : "")
        }
    }

    private func displayText(_ cell: TabularCell) -> String {
        switch cell.kind {
        case .null: "NULL"
        case .blob: "0x" + cell.value
        default: cell.value
        }
    }

    private func selectOrCopyRow(_ row: Int) {
        guard selectionEnabled else { copyRow(row); return }
        if inlineEdit?.canLeaveWithoutChanges == true { inlineEdit?.cancel() }
        if !result.columns.isEmpty, inlineEdit == nil || inlineEdit?.canLeaveWithoutChanges == true,
           NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
            let anchor = selection?.anchor.row ?? row
            selection = Selection(anchor: Address(row: anchor, column: 0), end: Address(row: row, column: result.columns.count - 1))
            hasKeyboardFocus = true
        } else { copyRow(row) }
    }

    private func copyRow(_ row: Int) {
        guard !result.columns.isEmpty else { return }
        let wholeRow = Selection(anchor: Address(row: row, column: 0),
                                 end: Address(row: row, column: result.columns.count - 1))
        if selectionEnabled, inlineEdit == nil || inlineEdit?.canLeaveWithoutChanges == true {
            selection = wholeRow
            hasKeyboardFocus = true
        }
        copy(wholeRow, entireRow: true)
    }

    private func copy(_ selection: Selection, entireRow: Bool = false) {
        guard selection.rows.allSatisfy({ row in
            selection.columns.allSatisfy { column in cell(at: Address(row: row, column: column))?.kind != .oversized }
        }) else {
            toast?.show(.init(text: WorkbenchLocalization.string("选区含超过读取上限的值，未复制", locale: locale), icon: "exclamationmark.circle"))
            return
        }
        if selection.isSingle, !entireRow {
            if let cell = cell(at: selection.anchor) { copyText(displayText(cell)) }
            return
        }
        // Quote fields containing whitespace delimiters so each record keeps its original shape.
        let lines = selection.rows.map { row in
            selection.columns.map { column in
                let value = cell(at: Address(row: row, column: column)).map(displayText) ?? ""
                guard value.contains(where: { $0.isNewline || $0 == "\t" || $0 == "\"" }) else { return value }
                return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }.joined(separator: "\t")
        }
        copyText(lines.joined(separator: "\n"), message: entireRow ? "已复制整行" : "已复制选中区域")
    }

    private func copyText(_ text: String, message: LocalizedStringResource = "已复制到剪贴板") {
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
private struct DatabaseCellTextEditor: NSViewRepresentable {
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
        editor.textColor = NSColor(PanelPalette.ink)
        editor.insertionPointColor = NSColor(PanelPalette.accent)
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

private struct DatabaseColumnResizeTarget: View {
    static let hitWidth: CGFloat = 24
    let name: String
    let width: CGFloat
    let boundary: CGFloat
    let hitWidth: CGFloat
    let height: CGFloat
    let resize: (CGFloat) -> Void
    @State private var hovered = false
    @State private var dragging = false

    var body: some View {
        DatabaseColumnResizer(width: width, resize: resize, setHovered: { hovered = $0 }, setDragging: { dragging = $0 })
            .frame(width: hitWidth, height: height)
            .overlay(alignment: .leading) {
                if hovered || dragging {
                    Capsule().fill(PanelPalette.accent)
                        .frame(width: 2, height: dragging ? height : 15)
                        .offset(x: boundary - 2)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("调整 \(name) 列宽")
            .accessibilityValue("\(Int(width)) 点")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: resize(DatabaseColumnResizer.clamp(width + 24))
                case .decrement: resize(DatabaseColumnResizer.clamp(width - 24))
                @unknown default: break
                }
            }
    }
}

private struct DatabaseColumnResizer: NSViewRepresentable {
    let width: CGFloat
    let resize: (CGFloat) -> Void
    let setHovered: (Bool) -> Void
    let setDragging: (Bool) -> Void

    static func clamp(_ width: CGFloat) -> CGFloat { min(16_384, max(36, width.rounded())) }

    func makeNSView(context: Context) -> Handle { Handle(frame: .zero) }

    func updateNSView(_ view: Handle, context: Context) {
        view.width = width
        view.resize = resize
        view.setHovered = setHovered
        view.setDragging = setDragging
    }

    final class Handle: NSView {
        var width: CGFloat = 0
        var resize: ((CGFloat) -> Void)?
        var setHovered: ((Bool) -> Void)?
        var setDragging: ((Bool) -> Void)?
        private var dragStart: (x: CGFloat, width: CGFloat)?
        private var hoverArea: NSTrackingArea?

        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let hoverArea { removeTrackingArea(hoverArea) }
            let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            hoverArea = area
        }

        override func mouseEntered(with event: NSEvent) { setHovered?(true) }
        override func mouseExited(with event: NSEvent) { setHovered?(false) }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, event.type == .leftMouseDown,
                  !event.modifierFlags.contains(.control) else { return nil }
            return bounds.contains(convert(point, from: superview)) ? self : nil
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            dragStart = (event.locationInWindow.x, width)
            setDragging?(true)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let dragStart else { return }
            resize?(DatabaseColumnResizer.clamp(dragStart.width + event.locationInWindow.x - dragStart.x))
        }

        override func mouseUp(with event: NSEvent) {
            if let dragStart, dragStart.x != event.locationInWindow.x { mouseDragged(with: event) }
            dragStart = nil
            setDragging?(false)
        }
    }
}

/// A row-sized pointer target keeps a drag attached to its origin across cell boundaries.
/// It leaves the row rail, menus, wheel events and the inline text field to their own responders.
private struct DatabaseGridPointer: NSViewRepresentable {
    typealias Handle = (CGPoint, CGPoint?, Int, Bool) -> Void
    let dataBounds: Range<CGFloat>
    let excluded: Range<CGFloat>?
    let handle: Handle

    func makeNSView(context: Context) -> Target { Target(frame: .zero) }
    func updateNSView(_ view: Target, context: Context) {
        view.dataBounds = dataBounds
        view.excluded = excluded
        view.handle = handle
    }

    final class Target: NSView {
        var dataBounds: Range<CGFloat> = 0..<0
        var excluded: Range<CGFloat>?
        var handle: Handle?
        private var origin: CGPoint?
        private var extending = false
        private var dragged = false
        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, event.type == .leftMouseDown,
                  !event.modifierFlags.contains(.control) else { return nil }
            let local = convert(point, from: superview)
            return bounds.contains(local) && dataBounds.contains(local.x) && excluded?.contains(local.x) != true ? self : nil
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            origin = event.clickCount == 2 ? nil : point
            extending = event.modifierFlags.contains(.shift)
            dragged = false
            handle?(point, nil, event.clickCount, extending)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let origin else { return }
            let point = convert(event.locationInWindow, from: nil)
            guard dragged || abs(point.x - origin.x) >= 4 || abs(point.y - origin.y) >= 4 else { return }
            dragged = true
            handle?(origin, point, 1, extending)
        }

        override func mouseUp(with event: NSEvent) {
            if dragged { mouseDragged(with: event) }
            origin = nil
            dragged = false
        }
    }
}
