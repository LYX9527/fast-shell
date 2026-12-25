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

struct DatabaseInlineInsertRow {
    let draftID: UUID
    let fields: [DatabaseInsertField]
    let options: [JDBCInsertColumn]
    let busy: Bool
    let updateField: @MainActor @Sendable (Int, DatabaseInsertMode?, String?) -> Void
    let commit: @MainActor @Sendable () -> Void
    let cancel: @MainActor @Sendable () -> Void
}

/// The caller owns the SQL and edit lifecycle; a grid selection only addresses this result snapshot.
struct DatabaseDataGrid: View {
    @Environment(\.locale) var locale
    let result: TabularResult
    var columnMeta: [DatabaseColumnMeta] = []
    var tableName: String = ""
    var schemaName: String = ""
    var engine: JDBCEngine? = nil
    var primaryKeyColumns: [String] = []
    var foreignKeysByColumn: [String: DatabaseForeignKeyTarget] = [:]
    var onJumpForeignKey: ((DatabaseForeignKeyTarget, [(columnName: String, value: String)]) -> Void)? = nil
    var onInspectCell: ((DatabaseInspectedCell, Bool) -> Void)? = nil
    var smartEntityActions: ((String) -> [WorkbenchPopupItem])? = nil
    var hiddenColumns: Set<Int> = []
    var freezePrimaryColumns: Bool = false
    var showInGridFind: Binding<Bool>? = nil
    var rowOffset = 0
    var sortColumn: Int? = nil
    var ascending = true
    var onSort: ((Int) -> Void)? = nil
    var onEdit: ((Int, Int) -> Void)? = nil
    var tableEdit: DatabaseGridEdit? = nil
    var inlineInsert: DatabaseInlineInsertRow? = nil
    var stagedEdit: DatabaseStagedGridEdit? = nil
    var onStageSelectionEdit: ((DatabaseGridSelection, String, Bool) -> Void)? = nil
    var onCommitInlineChanges: (() -> Void)? = nil
    var onDiscardInlineChanges: (() -> Void)? = nil
    var onAddRow: (() -> Void)? = nil
    var allowsLocalEdits = false
    var onSelectionChange: (([Int]) -> Void)? = nil
    var onRangeSelectionChange: ((DatabaseGridSelection?) -> Void)? = nil
    var editableCellCount: ((DatabaseGridSelection) -> Int)? = nil
    var onPaste: ((DatabaseGridSelection?) -> Void)? = nil
    var onDeleteRows: (([Int]) -> Void)? = nil
    var canDeleteRows: (([Int]) -> Bool)? = nil
    var selectionEnabled = true
    var onExitRowDraft: (() -> Void)? = nil

    @Environment(\.workbenchToast) var toast
    @Environment(\.databaseGridClipboard) var clipboard
    @FocusState var hasKeyboardFocus: Bool
    @Binding var resizedWidths: [Int: CGFloat]
    @State var selection: Selection?
    @State var selectionFocusNonce = UUID()
    @State var activeInsertColumn: Int = 0
    @State var localDraft: LocalDraft?
    @State var localValues: [Address: TabularCell] = [:]
    @State var localNotice: String?
    @State var measuredWidths: ColumnWidthSample?
    @State var internalShowFind = false
    @State var gridFindQuery = ""
    @State var gridFindIndex = 0

    struct ColumnWidthSample {
        let resultID: UUID
        let widths: [CGFloat]
    }

    struct LocalDraft {
        let id = UUID()
        let address: Address
        let original: TabularCell
        var value: String
        var isNull: Bool
    }

    struct Address: Hashable {
        let row: Int
        let column: Int
    }

    struct Selection: Equatable {
        let anchor: Address
        var end: Address
        var rows: ClosedRange<Int> { min(anchor.row, end.row)...max(anchor.row, end.row) }
        var columns: ClosedRange<Int> { min(anchor.column, end.column)...max(anchor.column, end.column) }
        var isSingle: Bool { anchor == end }
        func contains(_ address: Address) -> Bool { rows.contains(address.row) && columns.contains(address.column) }
    }

    let rowHeight: CGFloat = 24
    private var hasHeaderTypes: Bool { columnMeta.count == result.columns.count && !columnMeta.isEmpty }
    private var hasHeaderComments: Bool { hasHeaderTypes && columnMeta.contains { !$0.comment.isEmpty } }
    private var headerHeight: CGFloat {
        if hasHeaderComments { return 56 }
        if hasHeaderTypes { return 42 }
        return 27
    }
    var rowCount: Int { min(result.rows.count, 10_000) }

    var stagedCoordSet: Set<DatabaseStagedGridEdit.CellCoord> {
        guard let stagedEdit else { return [] }
        return Set(stagedEdit.coordinates)
    }

    var stagedDirtyRows: Set<Int> {
        guard let stagedEdit else { return [] }
        return Set(stagedEdit.coordinates.map(\.row))
    }

    var isFindBarVisible: Bool {
        showInGridFind?.wrappedValue ?? internalShowFind
    }

    func setFindBarVisible(_ open: Bool) {
        if let showInGridFind {
            showInGridFind.wrappedValue = open
        } else {
            internalShowFind = open
        }
    }

    private var visibleColumnIndices: [Int] {
        result.columns.indices.filter { !hiddenColumns.contains($0) }
    }

    private var frozenPKColumnIndices: [Int] {
        guard freezePrimaryColumns, !primaryKeyColumns.isEmpty else { return [] }
        let pkLower = Set(primaryKeyColumns.map { $0.lowercased() })
        let candidates = visibleColumnIndices.filter { pkLower.contains(result.columns[$0].lowercased()) }
        return candidates.count < visibleColumnIndices.count ? candidates : []
    }

    private var gridFindMatches: [Address] {
        let q = gridFindQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isFindBarVisible, !q.isEmpty else { return [] }
        var hits: [Address] = []
        let cols = visibleColumnIndices
        for r in 0..<rowCount {
            for c in cols {
                if let cell = cell(at: Address(row: r, column: c)),
                   cell.kind != .null,
                   cell.value.localizedStandardContains(q) {
                    hits.append(Address(row: r, column: c))
                    if hits.count >= 5_000 { return hits }
                }
            }
        }
        return hits
    }

    var body: some View {
        // Comparing a draft to its original value can scan up to the full cell limit.
        let edit = inlineEdit
        VStack(spacing: 0) {
            if isFindBarVisible {
                inGridFindBar
                Rectangle().fill(PanelPalette.track).frame(height: 1)
            }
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
            onRangeSelectionChange?(nil)
        }
        .onChange(of: result.id, initial: true) {
            measuredWidths = ColumnWidthSample(resultID: result.id, widths: sampleColumnWidths())
        }
        .onChange(of: result.columns) { resizedWidths = [:] }
        .onChange(of: selection) { _, new in
            onSelectionChange?(new.map { Array($0.rows) } ?? [])
            onRangeSelectionChange?(new.map { DatabaseGridSelection(rows: $0.rows, columns: $0.columns) })
            if let new, let inspected = buildInspectedCell(at: new.end) {
                onInspectCell?(inspected, false)
            }
        }
        .onChange(of: edit?.id) { old, new in
            if old != nil && new == nil && selection != nil {
                claimGridInputFocus()
            }
        }
        .onChange(of: inlineInsert?.draftID) { _, newID in
            guard let ins = inlineInsert, newID != nil else { return }
            if let firstWritable = ins.options.firstIndex(where: { $0.contains(.writable) }) {
                activeInsertColumn = firstWritable
            } else {
                activeInsertColumn = 0
            }
        }
    }

    private var inGridFindBar: some View {
        let matches = gridFindMatches
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(PanelPalette.accent)
            WorkbenchField(
                label: WorkbenchLocalization.string("表格内查找", locale: locale),
                text: $gridFindQuery,
                placeholder: WorkbenchLocalization.string("在当前页单元格中查找 (⌘F)…", locale: locale),
                autofocus: true,
                onSubmit: { stepGridFind(forward: true, matches: matches) }
            )
            .frame(maxWidth: 240)
            WorkbenchAction("上一处", compact: true) { stepGridFind(forward: false, matches: matches) }
                .disabled(matches.isEmpty)
            WorkbenchAction("下一处", compact: true) { stepGridFind(forward: true, matches: matches) }
                .disabled(matches.isEmpty)
            Text(verbatim: gridFindQuery.isEmpty ? "" : (matches.isEmpty ? "0 / 0" : "\(min(gridFindIndex + 1, matches.count)) / \(matches.count)"))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(PanelPalette.muted)
            Spacer()
            DatabaseIconButton("xmark", "关闭表格查找") { setFindBarVisible(false) }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(PanelPalette.surface)
        .onChange(of: gridFindQuery) { _, _ in
            gridFindIndex = 0
            if let first = gridFindMatches.first {
                select(first)
            }
        }
    }

    private func stepGridFind(forward: Bool, matches: [Address]) {
        guard !matches.isEmpty else { return }
        if forward {
            gridFindIndex = (gridFindIndex + 1) % matches.count
        } else {
            gridFindIndex = (gridFindIndex - 1 + matches.count) % matches.count
        }
        select(matches[gridFindIndex])
    }

    private func grid(edit: DatabaseGridEdit?) -> some View {
        let defaults = measuredWidths.flatMap { $0.resultID == result.id ? $0.widths : nil } ?? sampleColumnWidths()
        let allWidths = defaults.indices.map { resizedWidths[$0] ?? defaults[$0] }
        let visCols = visibleColumnIndices
        let frozenCols = frozenPKColumnIndices
        return GeometryReader { geometry in
            let rail = max(34, CGFloat(String(rowOffset + max(rowCount, 1)).count) * 7 + 16)
            let visWidths = visCols.map { allWidths[$0] }
            let edges = visWidths.reduce(into: [rail]) { $0.append($0[$0.count - 1] + $1) }
            let width = max(geometry.size.width, edges.last ?? rail)
            ScrollViewReader { scroll in
                Group {
                    if !frozenCols.isEmpty {
                        frozenSplitGrid(
                            rail: rail,
                            allWidths: allWidths,
                            frozenCols: frozenCols,
                            scrollCols: visCols.filter { !frozenCols.contains($0) },
                            viewportWidth: geometry.size.width,
                            edit: edit
                        )
                    } else {
                        ScrollView([.horizontal, .vertical]) {
                            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                                if visCols.isEmpty {
                                    emptyMessage("没有可见结果列", width: width)
                                } else {
                                    Section {
                                        if rowCount == 0 && inlineInsert == nil {
                                            emptyMessage("没有数据行（点击左下角 + 新增记录）", width: width)
                                        }
                                        ForEach(0..<rowCount, id: \.self) { row in
                                            dataRow(row, rail: rail, columns: visCols, allWidths: allWidths, edges: edges, width: width, edit: edit)
                                        }
                                        if let ins = inlineInsert {
                                            inlineInsertRowView(ins, rail: rail, columns: visCols, allWidths: allWidths, width: width)
                                                .id("inline-insert-row")
                                        }
                                    } header: {
                                        header(rail: rail, columns: visCols, allWidths: allWidths, edges: edges, width: width)
                                    }
                                }
                            }
                        }
                    }
                }
                .onChange(of: inlineInsert?.draftID) { _, newID in
                    if newID != nil {
                        DispatchQueue.main.async {
                            scroll.scrollTo("inline-insert-row", anchor: .bottom)
                        }
                    }
                }
                .background {
                    if selectionEnabled, let sel = selection, edit == nil, inlineInsert == nil, onStageSelectionEdit != nil {
                        DatabaseGridSelectionCaptureView(
                            focusNonce: selectionFocusNonce,
                            isStaging: stagedEdit != nil,
                            stagedText: (stagedEdit?.isNull == true || !(stagedEdit?.cellOverrides.isEmpty ?? true)) ? "" : (stagedEdit?.value ?? ""),
                            onTypeText: { typed in
                                let range = DatabaseGridSelection(rows: sel.rows, columns: sel.columns)
                                onStageSelectionEdit?(range, typed, false)
                            },
                            onSetNull: {
                                let range = DatabaseGridSelection(rows: sel.rows, columns: sel.columns)
                                onStageSelectionEdit?(range, "", true)
                            },
                            onCommit: {
                                if stagedEdit != nil {
                                    onCommitInlineChanges?()
                                } else if sel.isSingle {
                                    _ = activateCell(sel.anchor)
                                }
                            },
                            onEscape: {
                                if stagedEdit != nil {
                                    onDiscardInlineChanges?()
                                } else {
                                    exitSelection()
                                }
                            },
                            onMove: { dRow, dCol, extend in
                                _ = move(row: dRow, column: dCol, extend: extend, scroll: scroll)
                            },
                            onSelectAll: {
                                guard rowCount > 0, !result.columns.isEmpty else { return }
                                selection = Selection(
                                    anchor: Address(row: 0, column: 0),
                                    end: Address(row: rowCount - 1, column: result.columns.count - 1)
                                )
                                claimGridInputFocus()
                            },
                            onCopy: { copy(sel) },
                            onPaste: { handleSmartPaste(for: sel) },
                            onAddRow: { onAddRow?() }
                        )
                        .frame(width: 2, height: 2)
                        .clipped()
                        .opacity(0.01)
                    }
                }
                .focusable(onStageSelectionEdit == nil)
                .focused($hasKeyboardFocus)
                .focusEffectDisabled()
                .overlay {
                    if hasKeyboardFocus && selection == nil {
                        Rectangle().strokeBorder(PanelPalette.accent, lineWidth: 1)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .onKeyPress(.escape) {
                    if stagedEdit != nil { onDiscardInlineChanges?(); return .handled }
                    if let onExitRowDraft { onExitRowDraft(); return .handled }
                    guard inlineEdit?.busy != true, inlineEdit != nil || selection != nil else { return .ignored }
                    exitSelection()
                    return .handled
                }
                .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                    guard selectionEnabled, inlineEdit == nil, stagedEdit == nil,
                          press.modifiers.isEmpty || press.modifiers == .shift else { return .ignored }
                    let row = press.key == .upArrow ? -1 : press.key == .downArrow ? 1 : 0
                    let column = press.key == .leftArrow ? -1 : press.key == .rightArrow ? 1 : 0
                    return move(row: row, column: column, extend: press.modifiers == .shift, scroll: scroll)
                }
                .onKeyPress(.return) {
                    if stagedEdit != nil {
                        onCommitInlineChanges?()
                        return .handled
                    }
                    guard inlineEdit == nil, let selection else { return .ignored }
                    if selection.isSingle {
                        return activateCell(selection.anchor) ? .handled : .ignored
                    }
                    return .ignored
                }
                .onKeyPress("s", phases: .down) { press in
                    guard press.modifiers == .command, stagedEdit != nil || inlineInsert != nil else { return .ignored }
                    onCommitInlineChanges?()
                    return .handled
                }
                .onKeyPress("f", phases: .down) { press in
                    guard press.modifiers == .command else { return .ignored }
                    setFindBarVisible(!isFindBarVisible)
                    return .handled
                }
                .onKeyPress("n", phases: .down) { press in
                    guard press.modifiers == .command, let onAddRow else { return .ignored }
                    onAddRow()
                    return .handled
                }
                .onKeyPress("a", phases: .down) { press in
                    guard selectionEnabled, inlineEdit == nil, press.modifiers == .command,
                          rowCount > 0, !result.columns.isEmpty else { return .ignored }
                    selection = Selection(
                        anchor: Address(row: 0, column: 0),
                        end: Address(row: rowCount - 1, column: result.columns.count - 1)
                    )
                    claimGridInputFocus()
                    return .handled
                }
                .onKeyPress("c", phases: .down) { press in
                    guard inlineEdit == nil, press.modifiers == .command, let selection else { return .ignored }
                    copy(selection)
                    return .handled
                }
                .onKeyPress("v", phases: .down) { press in
                    guard inlineEdit == nil, press.modifiers == .command else { return .ignored }
                    handleSmartPaste(for: selection)
                    return .handled
                }
                .onKeyPress(phases: .down) { press in
                    guard selectionEnabled, inlineEdit == nil, inlineInsert == nil,
                          let sel = selection, let onStageSelectionEdit,
                          press.modifiers.subtracting([.shift]).isEmpty,
                          !press.characters.isEmpty,
                          press.characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
                        return .ignored
                    }
                    let range = DatabaseGridSelection(rows: sel.rows, columns: sel.columns)
                    let base = (stagedEdit != nil && stagedEdit?.isNull == false && (stagedEdit?.cellOverrides.isEmpty ?? true)) ? (stagedEdit?.value ?? "") : ""
                    onStageSelectionEdit(range, base + press.characters, false)
                    claimGridInputFocus()
                    return .handled
                }
            }
        }
    }

    private func sampleColumnWidths() -> [CGFloat] {
        let sample = result.rows.prefix(20)
        let cap: CGFloat = 280
        return result.columns.enumerated().map { index, name in
            var width = max(124, CGFloat(name.utf16.prefix(36).count) * 8 + 36)
            if columnMeta.indices.contains(index) {
                let meta = columnMeta[index]
                width = max(width, CGFloat(meta.dataType.utf16.prefix(28).count) * 7 + 34)
                if !meta.comment.isEmpty {
                    width = max(width, min(200, CGFloat(meta.comment.utf16.prefix(18).count) * 10 + 24))
                }
            }
            if width >= cap { return cap }
            for row in sample where row.indices.contains(index) {
                width = max(width, CGFloat(row[index].value.utf16.prefix(36).count) * 7 + 23)
                if width >= cap { return cap }
            }
            return width
        }
    }

    private func columnTypeBadge(_ rawType: String) -> String {
        let lower = rawType.lowercased()
        if lower.contains("int") || lower.contains("dec") || lower.contains("num") ||
            lower.contains("float") || lower.contains("double") || lower.contains("real") || lower.contains("serial") {
            return "#"
        }
        if lower.contains("date") || lower.contains("time") || lower.contains("year") {
            return "◷"
        }
        return "Abc"
    }

    private func frozenSplitGrid(
        rail: CGFloat,
        allWidths: [CGFloat],
        frozenCols: [Int],
        scrollCols: [Int],
        viewportWidth: CGFloat,
        edit: DatabaseGridEdit?
    ) -> some View {
        let frozenEdges = frozenCols.map { allWidths[$0] }.reduce(into: [rail]) { $0.append($0[$0.count - 1] + $1) }
        let frozenWidth = frozenEdges.last ?? rail
        let scrollEdges = scrollCols.map { allWidths[$0] }.reduce(into: [CGFloat(0)]) { $0.append($0[$0.count - 1] + $1) }
        let scrollWidth = max(max(120, viewportWidth - frozenWidth - 1), scrollEdges.last ?? 120)
        return ScrollView(.vertical) {
            HStack(alignment: .top, spacing: 0) {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        ForEach(0..<rowCount, id: \.self) { row in
                            dataRow(row, rail: rail, columns: frozenCols, allWidths: allWidths, edges: frozenEdges, width: frozenWidth, edit: edit)
                        }
                        if let ins = inlineInsert {
                            inlineInsertRowView(ins, rail: rail, columns: frozenCols, allWidths: allWidths, width: frozenWidth)
                        }
                    } header: {
                        header(rail: rail, columns: frozenCols, allWidths: allWidths, edges: frozenEdges, width: frozenWidth)
                    }
                }
                .frame(width: frozenWidth)
                .overlay(alignment: .trailing) {
                    Rectangle().fill(PanelPalette.accent.opacity(0.45)).frame(width: 1.5).allowsHitTesting(false)
                }

                ScrollView(.horizontal) {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            ForEach(0..<rowCount, id: \.self) { row in
                                dataRow(row, rail: 0, columns: scrollCols, allWidths: allWidths, edges: scrollEdges, width: scrollWidth, edit: edit)
                            }
                            if let ins = inlineInsert {
                                inlineInsertRowView(ins, rail: 0, columns: scrollCols, allWidths: allWidths, width: scrollWidth)
                            }
                        } header: {
                            header(rail: 0, columns: scrollCols, allWidths: allWidths, edges: scrollEdges, width: scrollWidth)
                        }
                    }
                }
            }
        }
    }

    private func header(rail: CGFloat, columns: [Int], allWidths: [CGFloat], edges: [CGFloat], width: CGFloat) -> some View {
        HStack(spacing: 0) {
            if rail > 0 {
                Text(verbatim: "#")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted)
                    .padding(.trailing, 7)
                    .frame(width: rail, height: headerHeight, alignment: .trailing)
                    .overlay(alignment: .trailing) { divider }
                    .accessibilityLabel("行号")
                    .accessibilityHint("点击任意行号复制整行")
                    .accessibilityAddTraits(.isHeader)
            }
            ForEach(Array(columns.enumerated()), id: \.element) { _, column in
                let name = result.columns[column]
                let colWidth = allWidths[column]
                let meta = columnMeta.indices.contains(column) ? columnMeta[column] : nil
                let sorted = column == sortColumn
                let selected = selection?.columns.contains(column) == true ||
                    (inlineInsert != nil && activeInsertColumn == column)
                let isPK = primaryKeyColumns.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame })
                let colBody = VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        if isPK {
                            Image(systemName: "key.fill")
                                .font(.system(size: 8.5))
                                .foregroundStyle(PanelPalette.warning)
                        }
                        Text(verbatim: name)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                    }
                    if let meta {
                        HStack(spacing: 4) {
                            Text(verbatim: columnTypeBadge(meta.dataType))
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(PanelPalette.accent)
                            Text(verbatim: meta.dataType)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(PanelPalette.accent.opacity(0.9))
                                .lineLimit(1)
                        }
                        if hasHeaderComments {
                            Text(verbatim: meta.comment.isEmpty ? " " : meta.comment)
                                .font(.system(size: 10))
                                .foregroundStyle(PanelPalette.muted)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.leading, 8)
                .padding(.trailing, 4)
                .padding(.vertical, meta == nil ? 0 : 4)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())

                HStack(spacing: 0) {
                    Button {
                        selectEntireColumn(column)
                    } label: {
                        colBody
                    }
                    .buttonStyle(WorkbenchButton(ink: sorted ? PanelPalette.accent : PanelPalette.ink))
                    .accessibilityHint("选择整列单元格")

                    if let onSort {
                        Button {
                            onSort(column)
                        } label: {
                            Image(systemName: sorted ? (ascending ? "chevron.up" : "chevron.down") : "arrow.up.arrow.down")
                                .font(.system(size: sorted ? 9 : 8.5, weight: sorted ? .bold : .medium))
                                .frame(width: 22, height: min(24, headerHeight - 4))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(WorkbenchButton(
                            ink: sorted ? PanelPalette.accent : PanelPalette.muted,
                            fill: sorted ? PanelPalette.accent.opacity(0.14) : .clear
                        ))
                        .padding(.trailing, 4)
                        .help("按 \(name) 排序")
                        .accessibilityLabel("按 \(name) 排序")
                    }
                }
                .frame(width: colWidth, height: headerHeight)
                .background(selected ? PanelPalette.selected : .clear)
                .overlay(alignment: .bottom) {
                    if selected {
                        Rectangle().fill(PanelPalette.accent).frame(height: 2).allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .trailing) { divider }
                .help(meta.map { $0.comment.isEmpty ? "\(name) (\($0.dataType))" : "\(name) (\($0.dataType))\n\($0.comment)" } ?? name)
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
                ForEach(Array(columns.enumerated()), id: \.element) { idx, column in
                    let edge = edges[idx + 1]
                    let hit = DatabaseColumnResizeTarget.hitWidth
                    let start = max(min(edge - hit / 2, width - hit), edges[idx] + hit / 2 + 8)
                    DatabaseColumnResizeTarget(name: result.columns[column], width: allWidths[column],
                                               boundary: edge - start, hitWidth: min(hit, width - start),
                                               height: headerHeight) { newWidth in
                        if allWidths[column] != newWidth { resizedWidths[column] = newWidth }
                    }
                    .offset(x: start)
                }
            }
            .frame(width: width, height: headerHeight, alignment: .topLeading)
        }
        .workbenchContextMenu(at: { point in
            guard let point, let localIdx = column(at: point.x, edges: edges), columns.indices.contains(localIdx) else {
                return (WorkbenchLocalization.string("行号", locale: locale), [])
            }
            let col = columns[localIdx]
            var actions = [WorkbenchPopupItem(WorkbenchLocalization.string("复制列名", locale: locale), icon: "doc.on.doc") { copyText(result.columns[col]) }]
            if let onSort {
                actions.append(WorkbenchPopupItem(WorkbenchLocalization.string("按此列排序", locale: locale), icon: "arrow.up.arrow.down") { onSort(col) })
            }
            return (result.columns[col], actions)
        })
        .zIndex(1)
    }

    private func dataRow(_ row: Int, rail: CGFloat, columns: [Int], allWidths: [CGFloat], edges: [CGFloat], width: CGFloat, edit: DatabaseGridEdit?) -> some View {
        let rowNumber = rowOffset + row + 1
        let cells = result.rows[row]
        let overrides = localValues
        let rowSelection = selection.flatMap { $0.rows.contains(row) ? $0 : nil }
        let selectedColumns = rowSelection?.columns
        let activeColumn = rowSelection?.end.row == row ? rowSelection?.end.column : nil
        let rowEdit = edit.flatMap { $0.row == row ? $0 : nil }
        let isDirtyRow = stagedDirtyRows.contains(row) || rowEdit != nil
        let editable = selectionEnabled && edit == nil && (onEdit != nil || allowsLocalEdits)
        return HStack(alignment: .top, spacing: 0) {
            if rail > 0 {
                Button { selectOrCopyRow(row) } label: {
                    Text(verbatim: String(rowNumber))
                        .font(.system(size: 10, design: .monospaced))
                        .padding(.trailing, 7)
                        .frame(width: rail, height: rowHeight, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WorkbenchButton(ink: isDirtyRow ? PanelPalette.accent : PanelPalette.muted,
                                             fill: rowSelection != nil ? PanelPalette.selected : PanelPalette.surface))
                .overlay(alignment: .leading) {
                    if isDirtyRow {
                        Rectangle().fill(PanelPalette.accent).frame(width: 2.5).allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .trailing) { divider }
                .help("复制第 \(rowNumber) 行；按住 Shift 选择多行")
                .accessibilityLabel("复制第 \(rowNumber) 行")
            }
            ForEach(columns, id: \.self) { column in
                if cells.indices.contains(column) {
                    let address = Address(row: row, column: column)
                    let coord = DatabaseStagedGridEdit.CellCoord(row: row, column: column)
                    let isStagedCell = stagedCoordSet.contains(coord)
                    let baseCell = overrides[address] ?? cells[column]
                    let displayCell: TabularCell = if isStagedCell, let stagedEdit {
                        if let val = stagedEdit.resolvedValue(for: coord) {
                            .init(kind: .text, value: val)
                        } else {
                            .init(kind: .null, value: "")
                        }
                    } else {
                        baseCell
                    }
                    dataCell(displayCell, at: address, width: allWidths[column], edit: rowEdit,
                             selected: selectedColumns?.contains(column) == true,
                             staged: isStagedCell,
                             active: activeColumn == column,
                             editable: editable).id(address)
                } else {
                    Color.clear.frame(width: allWidths[column], height: rowHeight).accessibilityHidden(true)
                }
            }
        }
        .frame(width: width, alignment: .leading)
        .background(rowNumber.isMultiple(of: 2) ? PanelPalette.surface : PanelPalette.listing)
        .overlay {
            if selectionEnabled, edit == nil || edit?.canLeaveWithoutChanges == true {
                let excluded = rowEdit.flatMap { edit -> Range<CGFloat>? in
                    guard let localIdx = columns.firstIndex(of: edit.column) else { return nil }
                    return edges[localIdx]..<edges[localIdx + 1]
                }
                DatabaseGridPointer(
                    dataBounds: edges[0]..<(edges.last ?? edges[0]),
                    excluded: excluded,
                    onInteractionEnded: { claimGridInputFocus() }
                ) { start, end, clicks, extending in
                    guard let startLocal = column(at: start.x, edges: edges), columns.indices.contains(startLocal) else { return }
                    let startColumn = columns[startLocal]
                    if stagedEdit != nil { onDiscardInlineChanges?() }
                    if inlineInsert != nil { onDiscardInlineChanges?() }
                    inlineEdit?.cancel()
                    let address = Address(row: row, column: startColumn)
                    if let end {
                        let targetRow = max(0, min(rowCount - 1, row + Int(floor(end.y / rowHeight))))
                        let x = max(edges[0], min(edges[edges.count - 1] - 0.5, end.x))
                        guard let targetLocal = column(at: x, edges: edges), columns.indices.contains(targetLocal) else { return }
                        let targetColumn = columns[targetLocal]
                        selection = Selection(anchor: extending ? selection?.anchor ?? address : address,
                                              end: Address(row: targetRow, column: targetColumn))
                        claimGridInputFocus()
                    } else if clicks != 2 || extending || !activateCell(address) {
                        select(address, extend: extending)
                    }
                }.accessibilityHidden(true)
            }
        }
        .workbenchContextMenu(at: { point in
            let rowTitle = WorkbenchLocalization.string("第 \(rowNumber) 行", locale: locale)
            let multiRows = selection?.rows.contains(row) == true ? selection.map { Array($0.rows) } ?? [row] : [row]
            var rowActions: [WorkbenchPopupItem] = []
            if multiRows.count > 1, !result.columns.isEmpty {
                let fullRows = Selection(
                    anchor: Address(row: multiRows.first!, column: 0),
                    end: Address(row: multiRows.last!, column: result.columns.count - 1)
                )
                rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制所选 \(multiRows.count) 行", locale: locale), icon: "list.bullet") {
                    copy(fullRows, entireRow: true)
                })
                rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制所选 \(multiRows.count) 行（含表头）", locale: locale), icon: "tablecells") {
                    copy(fullRows, entireRow: true, includeHeader: true)
                })
                rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制为 JSON", locale: locale), icon: "curlybraces") {
                    copyRowsAsJSON(multiRows)
                })
                rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制为 SQL INSERT", locale: locale), icon: "doc.badge.plus") {
                    copyRowsAsSQL(multiRows, asUpdate: false)
                })
                rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制为 SQL UPDATE", locale: locale), icon: "arrow.triangle.2.circlepath") {
                    copyRowsAsSQL(multiRows, asUpdate: true)
                })
            } else {
                rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制整行", locale: locale), icon: "list.bullet") { copyRow(row) })
                if !result.columns.isEmpty {
                    let singleFull = Selection(anchor: Address(row: row, column: 0), end: Address(row: row, column: result.columns.count - 1))
                    rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制整行（含表头）", locale: locale), icon: "tablecells") {
                        copy(singleFull, entireRow: true, includeHeader: true)
                    })
                    rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制为 JSON", locale: locale), icon: "curlybraces") {
                        copyRowsAsJSON([row])
                    })
                    rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制为 SQL INSERT", locale: locale), icon: "doc.badge.plus") {
                        copyRowsAsSQL([row], asUpdate: false)
                    })
                    rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制为 SQL UPDATE", locale: locale), icon: "arrow.triangle.2.circlepath") {
                        copyRowsAsSQL([row], asUpdate: true)
                    })
                }
            }
            if let onPaste {
                let range = selection.map { DatabaseGridSelection(rows: $0.rows, columns: $0.columns) }
                rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("粘贴", locale: locale), icon: "doc.on.clipboard", separator: true, shortcutHint: "⌘V") {
                    onPaste(range)
                })
            }
            if let onDeleteRows {
                rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("删除所选 \(multiRows.count) 行…", locale: locale), icon: "trash",
                                                     enabled: canDeleteRows?(multiRows) == true, destructive: true, separator: true) { onDeleteRows(multiRows) })
            }
            guard let point, let localIdx = column(at: point.x, edges: edges), columns.indices.contains(localIdx) else { return (rowTitle, rowActions) }
            let column = columns[localIdx]
            let address = Address(row: row, column: column)
            guard let cell = cell(at: address) else { return (rowTitle, rowActions) }
            return (result.columns[column], cellActions(cell, at: address) + rowActions)
        })
    }

    @ViewBuilder private func dataCell(_ cell: TabularCell, at address: Address, width: CGFloat, edit: DatabaseGridEdit?,
                                       selected: Bool, staged: Bool = false, active: Bool, editable: Bool) -> some View {
        if let edit, edit.column == address.column {
            editCell(edit, column: result.columns[address.column], width: width)
        } else {
            let text = cellPreview(cell, width: width)
            let font = Font.system(size: 11, design: .monospaced)
            let isPlaceholder = cell.kind == .null || (cell.kind == .oversized && cell.value.isEmpty)
            let colName = result.columns.indices.contains(address.column) ? result.columns[address.column] : ""
            let fkTarget = (cell.kind != .null && !cell.value.isEmpty) ? foreignKeysByColumn[colName] : nil
            let isFindMatch = isFindBarVisible && !gridFindQuery.isEmpty && cell.kind != .null && cell.value.localizedStandardContains(gridFindQuery)
            HStack(spacing: 2) {
                Text(verbatim: text)
                    .font(isPlaceholder ? font.italic() : (staged ? font.weight(.medium) : font))
                    .foregroundStyle(isPlaceholder ? PanelPalette.muted : PanelPalette.ink)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let fkTarget, let onJumpForeignKey {
                    Button {
                        onJumpForeignKey(fkTarget, resolveFKPairs(for: fkTarget, row: address.row, fallbackValue: cell.value))
                    } label: {
                        Text(verbatim: "↗")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(PanelPalette.accent)
                            .padding(.horizontal, 3)
                            .padding(.vertical, 1)
                            .background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 3))
                    }
                    .buttonStyle(.plain)
                    .help("跳转到外键父表 \(fkTarget.refTable)")
                }
            }
            .padding(.horizontal, 8)
            .frame(width: width, height: rowHeight, alignment: .leading)
            .background(
                staged ? PanelPalette.accent.opacity(0.26) :
                    (isFindMatch ? PanelPalette.warning.opacity(0.24) : (selected ? PanelPalette.selected : .clear))
            )
            .overlay(alignment: .trailing) { divider }
            .overlay {
                if active {
                    Rectangle().strokeBorder(PanelPalette.accent, lineWidth: hasKeyboardFocus || staged ? 1.5 : 1)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("第 \(rowOffset + address.row + 1) 行，\(result.columns[address.column])"))
            .accessibilityValue(text.isEmpty ? Text("空字符串") : Text(verbatim: text))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityAction { if inlineEdit == nil { select(address) } }
            .accessibilityActions {
                if !cell.value.isEmpty || cell.kind == .null { Button("复制单元格") { copyText(displayText(cell)) } }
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

    var divider: some View {
        Rectangle().fill(PanelPalette.track).frame(width: 1)
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func emptyMessage(_ message: LocalizedStringResource, width: CGFloat) -> some View {
        Text(message).font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            .padding(12).frame(width: width, alignment: .leading)
    }
}
