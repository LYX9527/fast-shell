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
    var changeset: DatabaseTableChangeset? = nil
    var insertColumnOptions: [JDBCInsertColumn] = []
    var activeInsertFocus: DatabaseInsertCellFocus? = nil
    var onFocusInsertCell: ((DatabaseInsertCellFocus?) -> Void)? = nil
    var onUpdateInsertRowField: ((UUID, Int, DatabaseInsertMode?, String?) -> Void)? = nil
    var onRemoveInsertRow: ((UUID) -> Void)? = nil
    var onStepEditTab: ((Bool, [Int]) -> (row: Int, column: Int)?)? = nil
    var onStageSelectionEdit: ((DatabaseGridSelection, String, Bool) -> Void)? = nil
    var onCommitInlineChanges: (() -> Void)? = nil
    var onDiscardInlineChanges: (() -> Void)? = nil
    var onAddRow: (() -> Void)? = nil
    var allowsLocalEdits = false
    var executedQuerySQL: String? = nil
    var onApplyQueryResultSQL: (([String], @escaping @MainActor () -> Void) -> Void)? = nil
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
    @State var activeRangeTyping = false
    @State var rangeTypingBuffer = ""
    @State var localDraft: LocalDraft?
    @State var localValues: [Address: TabularCell] = [:]
    @State var showLocalSQLPreview = false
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

    struct PrecomputedGridSnapshot {
        let cellEditsByRow: [Int: [Int: String?]]
        let deletedRows: Set<Int>
        let localOverridesByRow: [Int: [Int: TabularCell]]
    }

    let rowHeight: CGFloat = 24
    var hasHeaderTypes: Bool { columnMeta.count == result.columns.count && !columnMeta.isEmpty }
    var hasHeaderComments: Bool { hasHeaderTypes && columnMeta.contains { !$0.comment.isEmpty } }
    var headerHeight: CGFloat {
        if hasHeaderComments { return 56 }
        if hasHeaderTypes { return 42 }
        return 27
    }
    var rowCount: Int { min(result.rows.count, 10_000) }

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

    var visibleColumnIndices: [Int] {
        result.columns.indices.filter { !hiddenColumns.contains($0) }
    }

    private var frozenPKColumnIndices: [Int] {
        guard freezePrimaryColumns, !primaryKeyColumns.isEmpty else { return [] }
        let pkLower = Set(primaryKeyColumns.map { $0.lowercased() })
        let candidates = visibleColumnIndices.filter { pkLower.contains(result.columns[$0].lowercased()) }
        return candidates.count < visibleColumnIndices.count ? candidates : []
    }

    private var effectiveStagedInserts: [DatabaseStagedInsertRow] {
        changeset?.insertedRows ?? []
    }

    private func buildPrecomputedSnapshot() -> PrecomputedGridSnapshot {
        var editsByRow: [Int: [Int: String?]] = [:]
        if let cs = changeset {
            for (coord, val) in cs.cellEdits {
                editsByRow[coord.row, default: [:]][coord.column] = val
            }
        } else if let stagedEdit {
            for coord in stagedEdit.coordinates {
                editsByRow[coord.row, default: [:]][coord.column] = stagedEdit.resolvedValue(for: coord)
            }
        }
        var localsByRow: [Int: [Int: TabularCell]] = [:]
        if !localValues.isEmpty {
            for (addr, cell) in localValues {
                localsByRow[addr.row, default: [:]][addr.column] = cell
            }
        }
        return PrecomputedGridSnapshot(
            cellEditsByRow: editsByRow,
            deletedRows: changeset?.deletedRows ?? [],
            localOverridesByRow: localsByRow
        )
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
        let edit = inlineEdit
        VStack(spacing: 0) {
            if allowsLocalEdits && onEdit == nil && !localValues.isEmpty {
                localQueryEditsBar
                Rectangle().fill(PanelPalette.track).frame(height: 1)
            }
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
            activeRangeTyping = false
            rangeTypingBuffer = ""
            localDraft = nil
            localValues = [:]
            showLocalSQLPreview = false
            localNotice = nil
            onSelectionChange?([])
            onRangeSelectionChange?(nil)
        }
        .onChange(of: result.id, initial: true) {
            measuredWidths = ColumnWidthSample(resultID: result.id, widths: sampleColumnWidths())
        }
        .onChange(of: result.columns) { resizedWidths = [:] }
        .onChange(of: selection) { _, new in
            activeRangeTyping = false
            rangeTypingBuffer = ""
            onSelectionChange?(new.map { Array($0.rows) } ?? [])
            onRangeSelectionChange?(new.map { DatabaseGridSelection(rows: $0.rows, columns: $0.columns) })
            if let new, let inspected = buildInspectedCell(at: new.end) {
                onInspectCell?(inspected, false)
            }
        }
        .onChange(of: edit?.id) { old, new in
            if old != nil && new == nil && selection != nil && activeInsertFocus == nil {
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

    // MARK: - Query Result Inline Changeset Bar

    private var localQueryEditsBar: some View {
        let statements = buildLocalUpdateSQLStatements()
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.accent)
                Text("待提交变更：修改 \(localValues.count) 处")
                    .font(.system(size: 11.5, weight: .semibold))
                Spacer(minLength: 8)

                if let onApplyQueryResultSQL, !statements.isEmpty {
                    WorkbenchAction(
                        "提交更改 (⌘S)",
                        systemImage: "checkmark",
                        primary: true,
                        compact: true,
                        shortcut: KeyboardShortcut("s", modifiers: .command)
                    ) {
                        localDraft.map { saveLocalDraft($0.id) }
                        let latest = buildLocalUpdateSQLStatements()
                        guard !latest.isEmpty else { return }
                        onApplyQueryResultSQL(latest) {
                            localValues = [:]
                            showLocalSQLPreview = false
                            localNotice = nil
                        }
                    }
                }

                WorkbenchAction(
                    showLocalSQLPreview ? "收起 SQL" : "预览 SQL",
                    systemImage: "doc.text.magnifyingglass",
                    compact: true
                ) {
                    showLocalSQLPreview.toggle()
                }
                .disabled(statements.isEmpty)

                WorkbenchAction("复制 UPDATE", systemImage: "doc.on.doc", compact: true) {
                    let sql = statements.joined(separator: "\n")
                    copyText(sql, message: "已复制 SQL UPDATE")
                }
                .disabled(statements.isEmpty)

                WorkbenchAction("撤销全部", systemImage: "arrow.uturn.backward", compact: true) {
                    localDraft = nil
                    localValues = [:]
                    showLocalSQLPreview = false
                    localNotice = nil
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(PanelPalette.selected.opacity(0.75))

            if showLocalSQLPreview && !statements.isEmpty {
                Rectangle().fill(PanelPalette.track).frame(height: 1)
                ScrollView([.vertical, .horizontal]) {
                    Text(verbatim: statements.joined(separator: "\n"))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PanelPalette.accent)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 88)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(PanelPalette.listing)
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
        let snapshot = buildPrecomputedSnapshot()
        let stagedInserts = effectiveStagedInserts

        return GeometryReader { geometry in
            let rail = max(36, CGFloat(String(rowOffset + max(rowCount, 1)).count) * 7 + 16)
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
                            edit: edit,
                            snapshot: snapshot,
                            stagedInserts: stagedInserts
                        )
                    } else {
                        ScrollView([.horizontal, .vertical]) {
                            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                                if visCols.isEmpty {
                                    emptyMessage("没有可见结果列", width: width)
                                } else {
                                    Section {
                                        if rowCount == 0 && inlineInsert == nil && stagedInserts.isEmpty {
                                            emptyMessage("没有数据行（点击上方或左下角 + 新增行）", width: width)
                                        }
                                        ForEach(0..<rowCount, id: \.self) { row in
                                            dataRow(
                                                row,
                                                rail: rail,
                                                columns: visCols,
                                                allWidths: allWidths,
                                                edges: edges,
                                                width: width,
                                                edit: edit,
                                                snapshot: snapshot
                                            )
                                        }
                                        ForEach(stagedInserts) { insRow in
                                            stagedInsertRowView(
                                                insRow,
                                                allInserts: stagedInserts,
                                                rail: rail,
                                                columns: visCols,
                                                allWidths: allWidths,
                                                width: width
                                            )
                                            .id("staged-insert-\(insRow.id)")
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
                .onChange(of: activeInsertFocus?.rowID) { _, rowID in
                    if let rowID {
                        DispatchQueue.main.async {
                            scroll.scrollTo("staged-insert-\(rowID)", anchor: .bottom)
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
                    if selectionEnabled,
                       let sel = selection,
                       edit == nil,
                       inlineInsert == nil,
                       activeInsertFocus == nil,
                       onStageSelectionEdit != nil {
                        DatabaseGridSelectionCaptureView(
                            focusNonce: selectionFocusNonce,
                            isStaging: activeRangeTyping,
                            stagedText: activeRangeTyping ? rangeTypingBuffer : "",
                            onTypeText: { typed in
                                activeRangeTyping = true
                                rangeTypingBuffer = typed
                                let range = DatabaseGridSelection(rows: sel.rows, columns: sel.columns)
                                onStageSelectionEdit?(range, typed, false)
                            },
                            onSetNull: {
                                activeRangeTyping = false
                                rangeTypingBuffer = ""
                                let range = DatabaseGridSelection(rows: sel.rows, columns: sel.columns)
                                onStageSelectionEdit?(range, "", true)
                            },
                            onCommit: {
                                if activeRangeTyping {
                                    activeRangeTyping = false
                                    rangeTypingBuffer = ""
                                    if sel.isSingle {
                                        _ = move(row: 1, column: 0, extend: false, scroll: scroll)
                                    }
                                } else if sel.isSingle {
                                    _ = activateCell(sel.anchor)
                                }
                            },
                            onSaveAll: {
                                activeRangeTyping = false
                                rangeTypingBuffer = ""
                                onCommitInlineChanges?()
                            },
                            onTab: { reverse in
                                activeRangeTyping = false
                                rangeTypingBuffer = ""
                                _ = stepSelectionByTab(reverse: reverse, visibleColumns: visCols, scroll: scroll)
                            },
                            onEscape: {
                                if activeRangeTyping {
                                    activeRangeTyping = false
                                    rangeTypingBuffer = ""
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
                    if activeRangeTyping {
                        activeRangeTyping = false
                        rangeTypingBuffer = ""
                        return .handled
                    }
                    if let edit = inlineEdit, !edit.busy {
                        edit.cancel()
                        return .handled
                    }
                    if activeInsertFocus != nil {
                        onFocusInsertCell?(nil)
                        return .handled
                    }
                    if let onExitRowDraft { onExitRowDraft(); return .handled }
                    guard selection != nil else { return .ignored }
                    exitSelection()
                    return .handled
                }
                .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                    guard selectionEnabled, inlineEdit == nil, !activeRangeTyping, activeInsertFocus == nil,
                          press.modifiers.isEmpty || press.modifiers == .shift else { return .ignored }
                    let row = press.key == .upArrow ? -1 : press.key == .downArrow ? 1 : 0
                    let column = press.key == .leftArrow ? -1 : press.key == .rightArrow ? 1 : 0
                    return move(row: row, column: column, extend: press.modifiers == .shift, scroll: scroll)
                }
                .onKeyPress(.tab) {
                    guard selectionEnabled, inlineEdit == nil, activeInsertFocus == nil else { return .ignored }
                    let rev = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
                    return stepSelectionByTab(reverse: rev, visibleColumns: visCols, scroll: scroll)
                }
                .onKeyPress(.return) {
                    if activeRangeTyping {
                        activeRangeTyping = false
                        rangeTypingBuffer = ""
                        if selection?.isSingle == true {
                            _ = move(row: 1, column: 0, extend: false, scroll: scroll)
                        }
                        return .handled
                    }
                    guard inlineEdit == nil, activeInsertFocus == nil, let selection else { return .ignored }
                    if selection.isSingle {
                        return activateCell(selection.anchor) ? .handled : .ignored
                    }
                    return .ignored
                }
                .onKeyPress("s", phases: .down) { press in
                    guard press.modifiers == .command else { return .ignored }
                    if changeset?.isEmpty == false || stagedEdit != nil || inlineInsert != nil || inlineEdit != nil {
                        onCommitInlineChanges?()
                        return .handled
                    }
                    if allowsLocalEdits, !localValues.isEmpty, let onApplyQueryResultSQL {
                        let stmts = buildLocalUpdateSQLStatements()
                        if !stmts.isEmpty {
                            onApplyQueryResultSQL(stmts) {
                                localValues = [:]
                                showLocalSQLPreview = false
                            }
                            return .handled
                        }
                    }
                    return .ignored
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
                    guard selectionEnabled, inlineEdit == nil, inlineInsert == nil, activeInsertFocus == nil,
                          let sel = selection, let onStageSelectionEdit,
                          press.modifiers.subtracting([.shift]).isEmpty,
                          !press.characters.isEmpty,
                          press.characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
                        return .ignored
                    }
                    let range = DatabaseGridSelection(rows: sel.rows, columns: sel.columns)
                    let base = activeRangeTyping ? rangeTypingBuffer : ""
                    let nextText = base + press.characters
                    activeRangeTyping = true
                    rangeTypingBuffer = nextText
                    onStageSelectionEdit(range, nextText, false)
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

    func columnTypeBadge(_ rawType: String) -> String {
        let lower = rawType.lowercased()
        if lower.contains("int") || lower.contains("dec") || lower.contains("num") ||
            lower.contains("float") || lower.contains("double") || lower.contains("real") || lower.contains("serial") {
            return "#"
        }
        if lower.contains("date") || lower.contains("time") || lower.contains("year") {
            return "T"
        }
        if lower == "bool" || lower == "boolean" || lower == "bit(1)" {
            return "0/1"
        }
        return "Abc"
    }

    private func frozenSplitGrid(
        rail: CGFloat,
        allWidths: [CGFloat],
        frozenCols: [Int],
        scrollCols: [Int],
        viewportWidth: CGFloat,
        edit: DatabaseGridEdit?,
        snapshot: PrecomputedGridSnapshot,
        stagedInserts: [DatabaseStagedInsertRow]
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
                            dataRow(row, rail: rail, columns: frozenCols, allWidths: allWidths, edges: frozenEdges, width: frozenWidth, edit: edit, snapshot: snapshot)
                        }
                        ForEach(stagedInserts) { insRow in
                            stagedInsertRowView(insRow, allInserts: stagedInserts, rail: rail, columns: frozenCols, allWidths: allWidths, width: frozenWidth)
                                .id("staged-insert-\(insRow.id)")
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
                                dataRow(row, rail: 0, columns: scrollCols, allWidths: allWidths, edges: scrollEdges, width: scrollWidth, edit: edit, snapshot: snapshot)
                            }
                            ForEach(stagedInserts) { insRow in
                                stagedInsertRowView(insRow, allInserts: stagedInserts, rail: 0, columns: scrollCols, allWidths: allWidths, width: scrollWidth)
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

    var divider: some View {
        Rectangle().fill(PanelPalette.track).frame(width: 1)
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func emptyMessage(_ message: LocalizedStringResource, width: CGFloat) -> some View {
        Text(message).font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            .padding(12).frame(width: width, alignment: .leading)
    }
}

