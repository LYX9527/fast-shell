import AppKit
import SwiftUI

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
    let canReview: Bool
    let canLeaveWithoutChanges: Bool
    let review: @MainActor @Sendable () -> Void
    let cancel: @MainActor @Sendable () -> Void
    let toggleNull: @MainActor @Sendable () -> Void
}

/// The caller owns the SQL and edit lifecycle; a grid selection only addresses this result snapshot.
struct DatabaseDataGrid: View {
    let result: JDBCResult
    var rowOffset = 0
    var sortColumn: Int? = nil
    var ascending = true
    var onSort: ((Int) -> Void)? = nil
    var onEdit: ((Int, Int) -> Void)? = nil
    var canEdit: ((Int, Int) -> Bool)? = nil
    var inlineEdit: DatabaseGridEdit? = nil
    var onSelectionChange: (([Int]) -> Void)? = nil
    var onDeleteRows: (([Int]) -> Void)? = nil
    var canDeleteRows: (([Int]) -> Bool)? = nil
    var selectionEnabled = true
    var onExitRowDraft: (() -> Void)? = nil

    @Environment(\.workbenchToast) private var toast
    @Environment(\.databaseGridClipboard) private var clipboard
    @FocusState private var hasKeyboardFocus: Bool
    @FocusState private var editorFocused: Bool
    @State private var selection: Selection?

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
        GeometryReader { geometry in
            let rail = max(32, CGFloat(String(rowOffset + rowCount).count) * 7 + 14)
            let widths = columnWidths()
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
                                    dataRow(row, rail: rail, widths: widths, edges: edges, width: width)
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
                    guard inlineEdit == nil, let selection, selection.isSingle, isEditable(selection.anchor) else { return .ignored }
                    openEditor(selection.anchor)
                    return .handled
                }
                .onKeyPress("c", phases: .down) { press in
                    guard inlineEdit == nil, press.modifiers == .command, let selection else { return .ignored }
                    copy(selection)
                    return .handled
                }
            }
        }
        .background(PanelPalette.listing)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("数据库结果表")
        .onChange(of: result.id) { selection = nil; onSelectionChange?([]) }
        .onChange(of: selection) { _, new in onSelectionChange?(new.map { Array($0.rows) } ?? []) }
        .onChange(of: inlineEdit?.id) { old, new in
            if old != nil && new == nil && selection != nil { hasKeyboardFocus = true }
        }
    }

    private func columnWidths() -> [CGFloat] {
        let sample = result.rows.prefix(20)
        return result.columns.enumerated().map { index, name in
            let valueWidth = sample.reduce(0) { width, row in
                guard row.indices.contains(index) else { return width }
                return max(width, min(36, row[index].value.utf16.count))
            }
            return min(264, max(112, CGFloat(name.utf16.count) * 8 + 36, CGFloat(valueWidth) * 7 + 23))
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
        .workbenchContextMenu(at: { point in
            guard let point, let column = column(at: point.x, edges: edges) else { return ("行号", []) }
            var actions = [WorkbenchPopupItem("复制列名", icon: "doc.on.doc") { copyText(result.columns[column]) }]
            if let onSort {
                actions.append(WorkbenchPopupItem("按此列排序", icon: "arrow.up.arrow.down") { onSort(column) })
            }
            return (result.columns[column], actions)
        })
        .zIndex(1)
    }

    private func dataRow(_ row: Int, rail: CGFloat, widths: [CGFloat], edges: [CGFloat], width: CGFloat) -> some View {
        let rowNumber = rowOffset + row + 1
        return HStack(spacing: 0) {
            Button { selectOrCopyRow(row) } label: {
                Text(verbatim: String(rowNumber))
                    .font(.system(size: 10, design: .monospaced))
                    .padding(.trailing, 7)
                    .frame(width: rail, height: rowHeight, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WorkbenchButton(ink: PanelPalette.muted, fill: selection?.rows.contains(row) == true ? PanelPalette.selected : PanelPalette.surface))
            .overlay(alignment: .trailing) { divider }
            .help("复制第 \(rowNumber) 行；按住 Shift 选择多行")
            .accessibilityLabel("复制第 \(rowNumber) 行")
            ForEach(widths.indices, id: \.self) { column in
                let address = Address(row: row, column: column)
                if let cell = cell(at: address) {
                    dataCell(cell, at: address, width: widths[column]).id(address)
                } else {
                    Color.clear.frame(width: widths[column], height: rowHeight).accessibilityHidden(true)
                }
            }
        }
        .frame(width: width, alignment: .leading)
        .background(rowNumber.isMultiple(of: 2) ? PanelPalette.surface : PanelPalette.listing)
        .overlay {
            if selectionEnabled, inlineEdit == nil || inlineEdit?.canLeaveWithoutChanges == true {
                let excluded = inlineEdit.flatMap { edit in
                    edit.row == row && widths.indices.contains(edit.column) ? edges[edit.column]..<edges[edit.column + 1] : nil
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
                    } else if clicks == 2, !extending, isEditable(address) {
                        openEditor(address)
                    } else {
                        select(address, extend: extending)
                    }
                }.accessibilityHidden(true)
            }
        }
        .workbenchContextMenu(at: { point in
            let rowTitle = "第 \(rowNumber) 行"
            var rowActions = [WorkbenchPopupItem("复制整行", icon: "list.bullet") { copyRow(row) }]
            if let onDeleteRows {
                let rows = selection?.rows.contains(row) == true ? selection.map { Array($0.rows) } ?? [row] : [row]
                rowActions.append(WorkbenchPopupItem("删除所选 \(rows.count) 行…", icon: "trash",
                                                     enabled: canDeleteRows?(rows) == true, separator: true) { onDeleteRows(rows) })
            }
            guard let point, let column = column(at: point.x, edges: edges) else { return (rowTitle, rowActions) }
            let address = Address(row: row, column: column)
            guard let cell = cell(at: address) else { return (rowTitle, rowActions) }
            return (result.columns[column], cellActions(cell, at: address) + rowActions)
        })
    }

    @ViewBuilder private func dataCell(_ cell: JDBCCell, at address: Address, width: CGFloat) -> some View {
        if let edit = inlineEdit, edit.row == address.row, edit.column == address.column {
            editCell(edit, column: result.columns[address.column], width: width)
        } else {
            let selected = selection?.contains(address) == true
            let active = selection?.end == address
            let text = displayText(cell)
            let font = Font.system(size: 11, design: .monospaced)
            Text(verbatim: text)
                .font(cell.kind == .null ? font.italic() : font)
                .foregroundStyle(cell.kind == .null ? PanelPalette.muted : PanelPalette.ink)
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
                    Button("复制单元格") { copyText(text) }
                    if isEditable(address) { Button("编辑单元格") { openEditor(address) } }
                }
        }
    }

    private func editCell(_ edit: DatabaseGridEdit, column: String, width: CGFloat) -> some View {
        Group {
            if edit.isNull {
                Text("NULL").italic().foregroundStyle(PanelPalette.muted)
            } else {
                TextField("", text: edit.value)
                    .textFieldStyle(.plain).foregroundStyle(PanelPalette.ink).tint(PanelPalette.accent)
                    .focused($editorFocused).disabled(edit.busy)
                    .accessibilityLabel("编辑 \(column)")
                    .onSubmit { if edit.canReview { edit.review() } }
                    .onExitCommand { if !edit.busy { exitSelection() } }
                    .task(id: edit.id) { editorFocused = true }
            }
        }
        .font(.system(size: 11, design: .monospaced))
        .padding(.horizontal, 7).frame(width: width, height: rowHeight, alignment: .leading)
        .background(PanelPalette.selected)
        .overlay { Rectangle().strokeBorder(PanelPalette.accent, lineWidth: 1.5).allowsHitTesting(false) }
    }

    private func cellActions(_ cell: JDBCCell, at address: Address) -> [WorkbenchPopupItem] {
        var actions = [WorkbenchPopupItem("复制单元格", icon: "doc.on.doc") { copyText(displayText(cell)) }]
        if let selection, !selection.isSingle, selection.contains(address) {
            actions.append(WorkbenchPopupItem("复制选中区域", icon: "selection.pin.in.out", shortcutHint: "⌘C") { copy(selection) })
        }
        if let edit = inlineEdit, edit.row == address.row, edit.column == address.column {
            actions.insert(WorkbenchPopupItem("查看更新语句", icon: "chevron.left.forwardslash.chevron.right", enabled: edit.canReview, action: edit.review), at: 0)
            actions.append(WorkbenchPopupItem(edit.isNull ? "输入值" : "设为 NULL", icon: "pencil", enabled: !edit.busy, separator: true, action: edit.toggleNull))
            actions.append(WorkbenchPopupItem("取消编辑", icon: "xmark", enabled: !edit.busy, action: edit.cancel))
        } else if isEditable(address) {
            actions.insert(WorkbenchPopupItem("编辑单元格", icon: "pencil") { openEditor(address) }, at: 0)
        }
        return actions
    }

    private var divider: some View {
        Rectangle().fill(PanelPalette.track).frame(width: 1)
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func emptyMessage(_ message: String, width: CGFloat) -> some View {
        Text(message).font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            .padding(12).frame(width: width, alignment: .leading)
    }

    private func column(at x: CGFloat, edges: [CGFloat]) -> Int? {
        guard edges.count > 1, edges[0] <= x, x < edges[edges.count - 1] else { return nil }
        return edges.dropFirst().firstIndex(where: { x < $0 }).map { $0 - 1 }
    }

    private func cell(at address: Address) -> JDBCCell? {
        guard (0..<rowCount).contains(address.row), result.columns.indices.contains(address.column),
              result.rows[address.row].indices.contains(address.column) else { return nil }
        return result.rows[address.row][address.column]
    }

    private func exitSelection() {
        selection = nil
        editorFocused = false
        hasKeyboardFocus = false
        inlineEdit?.cancel()
    }

    private func isEditable(_ address: Address) -> Bool {
        selectionEnabled && inlineEdit == nil && onEdit != nil && (canEdit?(address.row, address.column) ?? true)
    }

    private func openEditor(_ address: Address) {
        guard isEditable(address) else { return }
        select(address)
        onEdit?(address.row, address.column)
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

    private func displayText(_ cell: JDBCCell) -> String {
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

    private func copyText(_ text: String, message: String = "已复制到剪贴板") {
        let board = clipboard()
        board.clearContents()
        if board.setString(text, forType: .string) { toast?.show(.copied(message)) }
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
