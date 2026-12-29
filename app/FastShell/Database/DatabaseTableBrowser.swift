import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchUI

struct DatabaseTableBrowser: View {
    @Environment(\.locale) private var locale
    @Environment(\.workbenchToast) private var toasts
    @Environment(\.databaseGridClipboard) private var clipboard
    @EnvironmentObject private var workspace: WorkspaceModel
    @ObservedObject var session: DatabaseSessionModel
    let document: DatabaseDocument
    let table: DatabaseTableDocument

    @State private var rulesOpen = false
    @State private var rules = JDBCTableRequest()
    @State private var selectedRows: [Int] = []
    @State private var selectedRange: DatabaseGridSelection?
    @State private var selectedPage: UUID?
    @State private var resizedWidths: [Int: CGFloat] = [:]
    @State private var widthColumns: [String] = []
    @State private var hiddenColumns: Set<Int> = []
    @State private var freezePrimaryColumns = true
    @State private var showInGridFind = false
    @State private var showSQLPreview = false
    @State private var previewSQLText: String = ""
    @State private var loadingPreviewSQL = false

    private var busy: Bool { session.operation != nil }
    private var hasPendingChanges: Bool { session.hasPendingInlineChanges(for: document.id) }
    private var idle: Bool { !busy && !hasPendingChanges }
    private var activeChangeset: DatabaseTableChangeset? {
        session.changeset(for: document.id)
    }
    private var ruleCount: Int { table.request.filters.count + table.request.sorts.count }

    private var stagedCounts: (modified: Int, inserted: Int, deleted: Int) {
        var mod = activeChangeset?.modifiedCellCount ?? 0
        let ins = activeChangeset?.insertedRowCount ?? 0
        let del = activeChangeset?.deletedRowCount ?? 0
        if let draft = session.editDraft, draft.document == document.id, draft.hasChanges {
            let coord = DatabaseStagedGridEdit.CellCoord(row: draft.row, column: draft.column)
            if activeChangeset?.cellEdits[coord] == nil && !(activeChangeset?.deletedRows.contains(draft.row) ?? false) {
                mod += 1
            }
        }
        return (mod, ins, del)
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            DatabaseRule()
            if hasPendingChanges {
                stagedChangesetBar
                DatabaseRule()
            }
            if rulesOpen, let columns = table.page?.result.columns, !columns.isEmpty {
                DatabaseRulesEditor(rules: $rules, columns: columns) {
                    session.applyRules(rules, document: document.id)
                }.disabled(!idle)
                DatabaseRule()
            }
            if let page = table.page {
                HSplitView {
                    grid(page)
                    if session.showValueInspector, let inspected = session.inspectedCell {
                        DatabaseValueInspectorDrawer(
                            inspected: inspected,
                            onClose: { session.showValueInspector = false },
                            onJumpForeignKey: { fk, pairs in
                                session.jumpToForeignKeyParent(
                                    database: document.database,
                                    refSchema: fk.refSchema,
                                    refTable: fk.refTable,
                                    filterPairs: pairs
                                )
                            },
                            onWriteBack: { row, col, val, isNull in
                                session.writeBackCellFromInspector(
                                    documentID: document.id,
                                    row: row,
                                    column: col,
                                    value: val,
                                    isNull: isNull
                                )
                            },
                            onFetchFullLob: { cellInfo in
                                try await session.fetchFullCellLob(
                                    inspected: cellInfo,
                                    database: document.database,
                                    schema: table.object.schema,
                                    table: table.object.name
                                )
                            }
                        )
                    }
                }
                DatabaseRule()
                footer(page)
            } else {
                Text(session.operation != nil ? "正在读取数据…" : "没有可显示的数据。可刷新后重试。")
                    .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(PanelPalette.listing)
        .onChange(of: table.request) { rules = table.request }
        .onChange(of: hasPendingChanges) { _, pending in
            if !pending {
                showSQLPreview = false
                previewSQLText = ""
            } else if showSQLPreview {
                refreshPreviewSQL()
            }
        }
        .onChange(of: activeChangeset) { _, _ in
            if showSQLPreview {
                refreshPreviewSQL()
            }
        }
        .onChange(of: session.externalFilterRevealToken) {
            rules = table.request
            if !table.request.filters.isEmpty {
                rulesOpen = true
            }
        }
        .onChange(of: table.page?.result.columns, initial: true) { _, columns in
            rules = table.request
            guard let columns, columns != widthColumns else { return }
            widthColumns = columns
            resizedWidths = [:]
            hiddenColumns = []
        }
    }

    // MARK: - Staged Changeset Bar (`⌘S` Atomic Commit + Inline SQL Preview)

    private var stagedChangesetBar: some View {
        let counts = stagedCounts
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.accent)
                Text("待提交变更：修改 \(counts.modified) 处 · 新增 \(counts.inserted) 行 · 删除 \(counts.deleted) 行")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PanelPalette.ink)
                    .lineLimit(1)

                Spacer(minLength: 8)

                WorkbenchAction(
                    busy ? "正在提交…" : "提交更改 (⌘S)",
                    systemImage: "checkmark",
                    primary: true,
                    compact: true,
                    shortcut: KeyboardShortcut("s", modifiers: .command)
                ) {
                    session.commitInlineChanges(for: document.id)
                }
                .disabled(busy)

                WorkbenchAction(
                    showSQLPreview ? "收起 SQL" : "预览 SQL",
                    systemImage: "doc.text.magnifyingglass",
                    compact: true
                ) {
                    showSQLPreview.toggle()
                    if showSQLPreview {
                        refreshPreviewSQL()
                    }
                }
                .disabled(busy)

                WorkbenchAction(
                    "撤销全部",
                    systemImage: "arrow.uturn.backward",
                    compact: true
                ) {
                    session.discardInlineChanges(for: document.id)
                }
                .disabled(busy)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(PanelPalette.selected.opacity(0.75))

            if showSQLPreview {
                DatabaseRule()
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(loadingPreviewSQL ? "正在生成预览 SQL…" : "即将执行的事务 SQL 预览")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(PanelPalette.muted)
                        Spacer()
                        WorkbenchAction("复制 SQL", compact: true) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(previewSQLText, forType: .string)
                        }
                        .disabled(previewSQLText.isEmpty)
                    }
                    ScrollView([.vertical, .horizontal]) {
                        Text(verbatim: previewSQLText.isEmpty ? "--" : previewSQLText)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(PanelPalette.accent)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 96)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(PanelPalette.listing)
            }
        }
    }

    private func refreshPreviewSQL() {
        loadingPreviewSQL = true
        let docID = document.id
        Task { @MainActor in
            defer { loadingPreviewSQL = false }
            do {
                previewSQLText = try await session.previewStagedChangesSQL(for: docID)
            } catch {
                previewSQLText = "-- SQL 预览失败：\((error as? JDBCError)?.workbenchDescription(locale: locale) ?? error.localizedDescription)"
            }
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        let canAddRow = !busy && !rulesOpen && !session.isClientReadOnlyLocked && !(table.page?.insertColumns.isEmpty ?? true)
        return HStack(spacing: 7) {
            Image(systemName: document.icon).foregroundStyle(PanelPalette.accent)
            Text(verbatim: table.object.schema.isEmpty ? table.object.name : "\(table.object.schema).\(table.object.name)")
                .fontWeight(.semibold).lineLimit(1).truncationMode(.middle)

            if !table.object.type.contains("VIEW") {
                WorkbenchAction("新增行", systemImage: "plus", compact: true) {
                    session.beginInsert(document.id)
                }
                .disabled(!canAddRow)
                .help("在表格末尾直接插入一行可编辑新行 (⌘N)")
            }

            Spacer(minLength: 4)
            if !table.object.type.contains("VIEW") {
                Button {
                    if let item = session.branches[document.database]?.items.first(where: { $0.identity == table.object }) {
                        session.openTableStructure(item, in: document.database)
                    }
                } label: {
                    Label("设计表结构", systemImage: "slider.horizontal.3")
                        .padding(.horizontal, 7).frame(height: 24).fixedSize()
                }
                .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: .clear))
                .disabled(!idle)

                Button {
                    session.activeTransferModal = .importTable(
                        database: document.database,
                        schema: table.object.schema,
                        table: table.object.name
                    )
                } label: {
                    Label("导入", systemImage: "square.and.arrow.down")
                        .padding(.horizontal, 7).frame(height: 24).fixedSize()
                }
                .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: .clear))
                .disabled(!idle || session.isClientReadOnlyLocked)
            }
            Button {
                session.activeTransferModal = .exportTable(
                    database: document.database,
                    schema: table.object.schema,
                    table: table.object.name
                )
            } label: {
                Label("导出", systemImage: "square.and.arrow.up")
                    .padding(.horizontal, 7).frame(height: 24).fixedSize()
            }
            .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: .clear))
            .disabled(!idle)

            if let pageResult = table.page?.result, !pageResult.columns.isEmpty {
                Button {
                    let typeMap = Dictionary(uniqueKeysWithValues: table.columnMeta.map { ($0.name, $0.dataType) })
                    let profName = session.profile?.name ?? document.database
                    FederatedFileSQLCoordinator.shared.mountDatabaseResult(
                        nameHint: table.object.name,
                        displaySource: "\(profName) · \(document.database).\(table.object.name)",
                        result: pageResult,
                        declaredTypes: typeMap
                    )
                } label: {
                    Label("送入联邦 SQL (DuckDB)", systemImage: "cylinder.split.1x2")
                        .padding(.horizontal, 7).frame(height: 24).fixedSize()
                }
                .buttonStyle(WorkbenchButton(ink: PanelPalette.accent, fill: PanelPalette.accent.opacity(0.12)))
                .help("将当前数据库表结果集一键注册为 DuckDB 表，支持与 API / S3 / Excel 跨源 JOIN")
            }

            Button {
                showInGridFind.toggle()
            } label: {
                Label("查找", systemImage: "magnifyingglass")
                    .padding(.horizontal, 7).frame(height: 24).fixedSize()
            }
            .buttonStyle(WorkbenchButton(
                ink: showInGridFind ? PanelPalette.accent : PanelPalette.ink,
                fill: showInGridFind ? PanelPalette.selected : .clear
            ))
            .help("在当前表格页查找单元格 (⌘F)")

            if !table.primaryKeyColumns.isEmpty {
                Button {
                    freezePrimaryColumns.toggle()
                } label: {
                    Label("冻结主键", systemImage: "pin")
                        .padding(.horizontal, 7).frame(height: 24).fixedSize()
                }
                .buttonStyle(WorkbenchButton(
                    ink: freezePrimaryColumns ? PanelPalette.accent : PanelPalette.ink,
                    fill: freezePrimaryColumns ? PanelPalette.selected : .clear
                ))
                .help("横向滚动宽表时固定 # 行号与主键列")
            }

            if let cols = table.page?.result.columns, cols.count > 1 {
                WorkbenchMenuButton(label: WorkbenchLocalization.string("列显示", locale: locale), items: {
                    var items: [WorkbenchPopupItem] = [
                        WorkbenchPopupItem(
                            WorkbenchLocalization.string("显示全部列 (\(cols.count))", locale: locale),
                            icon: "eye",
                            enabled: !hiddenColumns.isEmpty
                        ) {
                            hiddenColumns.removeAll()
                        }
                    ]
                    for (idx, name) in cols.enumerated() {
                        let visible = !hiddenColumns.contains(idx)
                        items.append(WorkbenchPopupItem(
                            name,
                            icon: visible ? "checkmark.square.fill" : "square",
                            enabled: !visible || (cols.count - hiddenColumns.count > 1),
                            separator: idx == 0
                        ) {
                            if visible { hiddenColumns.insert(idx) }
                            else { hiddenColumns.remove(idx) }
                        })
                    }
                    return items
                }) {
                    Label(
                        hiddenColumns.isEmpty ? "列显示" : "列 \(cols.count - hiddenColumns.count)/\(cols.count)",
                        systemImage: "rectangle.split.3x1"
                    )
                    .padding(.horizontal, 7).frame(height: 24).fixedSize()
                }
                .buttonStyle(WorkbenchButton(
                    ink: hiddenColumns.isEmpty ? PanelPalette.ink : PanelPalette.accent,
                    fill: hiddenColumns.isEmpty ? .clear : PanelPalette.selected
                ))
            }

            Button {
                session.showValueInspector.toggle()
            } label: {
                Label("值查看器", systemImage: "sidebar.right")
                    .padding(.horizontal, 7).frame(height: 24).fixedSize()
            }
            .buttonStyle(WorkbenchButton(
                ink: session.showValueInspector ? PanelPalette.accent : PanelPalette.ink,
                fill: session.showValueInspector ? PanelPalette.selected : .clear
            ))

            Button {
                if !rulesOpen { rules = table.request }
                rulesOpen.toggle()
            } label: {
                Label(ruleCount == 0 ? "筛选与排序" : "筛选与排序 · \(ruleCount)", systemImage: "line.3.horizontal.decrease")
                    .padding(.horizontal, 7).frame(height: 24).fixedSize()
            }.buttonStyle(WorkbenchButton(ink: rulesOpen || ruleCount > 0 ? PanelPalette.accent : PanelPalette.ink,
                                          fill: rulesOpen ? PanelPalette.selected : .clear))
                .disabled(!idle || table.page == nil)
        }.font(.system(size: 11)).padding(.horizontal, 9).frame(height: 34).background(PanelPalette.surface)
    }

    // MARK: - Grid & Footer

    private func grid(_ page: JDBCTablePage) -> some View {
        let sort = table.request.sorts.first
        let sortAction: ((Int) -> Void)? = idle && !rulesOpen ? { session.sortTable(document.id, column: $0) } : nil
        let editAction: ((Int, Int) -> Void)? = !busy && !session.isClientReadOnlyLocked ? { session.beginEdit(document.id, row: $0, column: $1) } : nil
        let deleteAction: (([Int]) -> Void)? = page.deletableRows.contains(true) ? { session.toggleMarkDeleteRows(document.id, rows: $0) } : nil
        let canPaste = !busy && !rulesOpen && !session.isClientReadOnlyLocked && (!page.insertColumns.isEmpty || page.snapshot != 0)
        let pasteAction: ((DatabaseGridSelection?) -> Void)? = canPaste ? { sel in
            session.pasteClipboardDirectly(
                document.id,
                selection: sel,
                clipboardText: clipboard().string(forType: .string)
            )
        } : nil
        let stageAction: ((DatabaseGridSelection, String, Bool) -> Void)? = !busy && !rulesOpen && !session.isClientReadOnlyLocked && page.snapshot != 0 ? { sel, val, isNull in
            session.stageSelectionEdit(document.id, selection: sel, value: val, isNull: isNull)
        } : nil
        let addRowAction: (() -> Void)? = !busy && !rulesOpen && !session.isClientReadOnlyLocked && !page.insertColumns.isEmpty ? {
            session.beginInsert(document.id)
        } : nil

        return DatabaseDataGrid(
            result: page.result,
            columnMeta: table.columnMeta,
            tableName: table.object.name,
            schemaName: table.object.schema,
            engine: session.profile?.engine,
            primaryKeyColumns: table.primaryKeyColumns,
            foreignKeysByColumn: table.foreignKeysByColumn,
            onJumpForeignKey: { fk, pairs in
                session.jumpToForeignKeyParent(
                    database: document.database,
                    refSchema: fk.refSchema,
                    refTable: fk.refTable,
                    filterPairs: pairs
                )
            },
            onInspectCell: { inspected, forceOpen in
                session.inspectedCell = inspected
                if forceOpen { session.showValueInspector = true }
            },
            smartEntityActions: { raw in
                workspace.crossPaneEntityActions(rawText: raw, sourceKind: .database, locale: locale)
            },
            hiddenColumns: hiddenColumns,
            freezePrimaryColumns: freezePrimaryColumns,
            showInGridFind: $showInGridFind,
            rowOffset: table.request.offset,
            sortColumn: sort?.column,
            ascending: sort?.ascending ?? true,
            onSort: sortAction,
            onEdit: editAction,
            tableEdit: activeEdit,
            changeset: activeChangeset,
            insertColumnOptions: page.insertColumns,
            activeInsertFocus: session.activeInsertFocus,
            onFocusInsertCell: { focus in
                session.foldActiveEditDraftIntoChangeset()
                session.activeInsertFocus = focus
            },
            onUpdateInsertRowField: { rowID, col, mode, val in
                session.updateStagedInsertField(document.id, rowID: rowID, column: col, mode: mode, value: val)
            },
            onRemoveInsertRow: { rowID in
                session.removeStagedInsertRow(document.id, rowID: rowID)
            },
            onStepEditTab: { reverse, visCols in
                session.stepEditByTab(reverse: reverse, visibleColumns: visCols)
            },
            onStageSelectionEdit: stageAction,
            onCommitInlineChanges: { session.commitInlineChanges(for: document.id) },
            onDiscardInlineChanges: { session.discardInlineChanges(for: document.id) },
            onAddRow: addRowAction,
            onSelectionChange: { selectedPage = page.result.id; selectedRows = $0 },
            onRangeSelectionChange: { selectedPage = page.result.id; selectedRange = $0 },
            editableCellCount: { session.editableCoordinates(in: page, selection: $0).count },
            onPaste: pasteAction,
            onDeleteRows: deleteAction,
            canDeleteRows: { !busy && !rulesOpen && !session.isClientReadOnlyLocked && page.canDelete(rows: $0) },
            selectionEnabled: true,
            resizedWidths: $resizedWidths
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func footer(_ page: JDBCTablePage) -> some View {
        let count = page.result.rows.count
        let rows = selectedPage == page.result.id ? selectedRows : []
        let canDeleteExisting = !busy && !rulesOpen && !session.isClientReadOnlyLocked && page.canDelete(rows: rows)
        let canDeleteFocusedInsert = !busy && session.activeInsertFocus != nil
        let selectionNote: LocalizedStringResource = !rows.isEmpty && !page.canDelete(rows: rows)
            ? "部分所选行无法核对原值，不能标记删除" : "标记删除所选记录（再次点击可撤销标记）"
        return HStack(spacing: 6) {
            DatabaseIconButton("plus", "新增记录 (⌘N)") { session.beginInsert(document.id) }
                .disabled(busy || rulesOpen || session.isClientReadOnlyLocked || page.insertColumns.isEmpty)
            DatabaseIconButton("minus", "标记删除记录") {
                if let focus = session.activeInsertFocus {
                    session.removeStagedInsertRow(document.id, rowID: focus.rowID)
                } else {
                    session.toggleMarkDeleteRows(document.id, rows: rows)
                }
            }
            .disabled(!canDeleteExisting && !canDeleteFocusedInsert)
            .help(Text(selectionNote))

            Rectangle().fill(PanelPalette.track).frame(width: 1, height: 14).padding(.horizontal, 2)

            Button {
                session.commitInlineChanges(for: document.id)
            } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .bold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(WorkbenchButton(
                ink: hasPendingChanges ? PanelPalette.good : PanelPalette.muted,
                fill: hasPendingChanges ? PanelPalette.good.opacity(0.15) : .clear
            ))
            .disabled(busy || !hasPendingChanges)
            .help("提交更改 (⌘S)")

            Button {
                session.discardInlineChanges(for: document.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(WorkbenchButton(
                ink: hasPendingChanges ? PanelPalette.error : PanelPalette.muted,
                fill: hasPendingChanges ? PanelPalette.error.opacity(0.12) : .clear
            ))
            .disabled(busy || !hasPendingChanges)
            .help("撤销全部暂存更改")

            DatabaseIconButton("arrow.clockwise", "刷新数据") { session.refreshTable(document.id) }
                .disabled(busy || hasPendingChanges)

            if !page.sql.isEmpty {
                Rectangle().fill(PanelPalette.track).frame(width: 1, height: 14).padding(.horizontal, 2)
                DatabaseFooterSQLStrip(sql: page.sql)
            } else {
                Spacer(minLength: 6)
            }

            Rectangle().fill(PanelPalette.track).frame(width: 1, height: 14).padding(.horizontal, 2)

            Text(count == 0 ? "共 0 条" : "第 \(table.request.offset + 1)–\(table.request.offset + count) 行")
                .font(.system(size: 11, design: .monospaced))
                .fixedSize()

            Text("每页").fixedSize()
            WorkbenchDropdown(WorkbenchLocalization.string("每页行数", locale: locale), selection: Binding(get: { table.request.size }, set: { size in
                var next = table.request
                next.size = size
                session.applyRules(next, document: document.id)
            }), choices: [50, 100, 200].map { ($0, "\($0)") }).frame(width: 74).disabled(!idle)
            DatabaseIconButton("chevron.left", "上一页") { session.pageTable(document.id, forward: false) }
                .disabled(!idle || table.previousOffsets.isEmpty)
            DatabaseIconButton("chevron.right", "下一页") { session.pageTable(document.id, forward: true) }
                .disabled(!idle || !page.result.truncated || count == 0 || table.request.offset + count > 1_000_000)
        }.font(.system(size: 11)).foregroundStyle(PanelPalette.muted).padding(.horizontal, 9).frame(height: 34).background(PanelPalette.surface)
    }

    private var activeEdit: DatabaseGridEdit? {
        guard let draft = session.editDraft, draft.document == document.id else { return nil }
        return DatabaseGridEdit(
            id: draft.id,
            row: draft.row,
            column: draft.column,
            value: Binding(
                get: {
                    guard let current = session.editDraft, current.id == draft.id else { return draft.value }
                    return current.isNull ? "" : current.value
                },
                set: { value in
                    guard var next = session.editDraft, next.id == draft.id else { return }
                    next.value = value
                    next.isNull = false
                    session.updateEdit(next)
                }
            ),
            isNull: draft.isNull,
            busy: session.operation != nil,
            canLeaveWithoutChanges: session.operation == nil && !draft.needsRefresh && !draft.hasChanges,
            save: session.saveEdit,
            cancel: session.cancelEdit,
            toggleNull: { toggleNull(draft.id) }
        )
    }

    private func toggleNull(_ id: UUID) {
        guard var next = session.editDraft, next.id == id else { return }
        next.isNull.toggle()
        session.updateEdit(next)
    }
}

// MARK: - Isolated Footer SQL Hover Subview (Zero Parent Table/Grid Re-evaluation)

private struct DatabaseFooterSQLStrip: View {
    let sql: String
    @State private var isHovered = false

    var body: some View {
        Text(verbatim: sql)
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(isHovered ? PanelPalette.ink : PanelPalette.muted)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .popover(isPresented: $isHovered, arrowEdge: .top) {
                Text(verbatim: sql)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(PanelPalette.ink)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: 620, alignment: .leading)
                    .background(PanelPalette.surface)
            }
    }
}

private struct DatabaseRulesEditor: View {
    @Environment(\.locale) private var locale
    @Binding var rules: JDBCTableRequest
    let columns: [String]
    let apply: @MainActor @Sendable () -> Void

    private var choices: [(Int, String)] { Array(columns.enumerated()).map { ($0, $1) } }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        label("筛选条件")
                        WorkbenchDropdown(WorkbenchLocalization.string("条件组合", locale: locale), selection: $rules.matchAny, choices: [(false, WorkbenchLocalization.string("满足全部", locale: locale)), (true, WorkbenchLocalization.string("满足任一", locale: locale))])
                            .frame(width: 108)
                        WorkbenchAction("添加条件", compact: true) { rules.filters.append(JDBCFilter()) }.disabled(rules.filters.count >= 16)
                        Spacer(minLength: 2)
                    }
                    if rules.filters.isEmpty { note("未添加筛选条件") }
                    ForEach($rules.filters) { $filter in
                        filterRow($filter)
                    }
                    DatabaseRule()
                    HStack(spacing: 5) {
                        label("排序方式")
                        WorkbenchAction("添加排序", compact: true) {
                            if let next = columns.indices.first(where: { col in !rules.sorts.contains { $0.column == col } }) {
                                rules.sorts.append(JDBCSort(column: next))
                            }
                        }.disabled(rules.sorts.count >= min(8, columns.count))
                        Spacer(minLength: 2)
                    }
                    if rules.sorts.isEmpty { note("点击数据表表头也可切换升序、降序和默认排序。") }
                    ForEach($rules.sorts) { $sort in sortRow($sort) }
                }.padding(.horizontal, 10).padding(.vertical, 7)
            }.frame(height: min(190, 102 + CGFloat(rules.filters.count + rules.sorts.count) * 31))
            DatabaseRule()
            HStack(spacing: 6) {
                WorkbenchAction("清空规则", compact: true) {
                    rules.filters = []
                    rules.sorts = []
                    rules.matchAny = false
                }.disabled(rules.filters.isEmpty && rules.sorts.isEmpty)
                Spacer(minLength: 2)
                WorkbenchAction("应用筛选与排序", primary: true, compact: true, action: apply)
            }.padding(.horizontal, 10).padding(.vertical, 5)
        }.font(.system(size: 11)).background(PanelPalette.surface)
    }

    private func filterRow(_ filter: Binding<JDBCFilter>) -> some View {
        let item = filter.wrappedValue
        return HStack(spacing: 5) {
            WorkbenchDropdown(WorkbenchLocalization.string("筛选字段", locale: locale), selection: filter.column, choices: choices).frame(idealWidth: 128, maxWidth: 180)
            WorkbenchDropdown(WorkbenchLocalization.string("运算符", locale: locale), selection: filter.operation, choices: JDBCFilterOperator.allCases.map { ($0, $0.title) })
                .frame(width: 90)
            if item.operation.takesValue {
                WorkbenchField(label: WorkbenchLocalization.string("筛选值", locale: locale), text: filter.value, placeholder: item.operation == .between ? WorkbenchLocalization.string("下限", locale: locale) : WorkbenchLocalization.string("值", locale: locale))
                if item.operation == .between { WorkbenchField(label: WorkbenchLocalization.string("上限", locale: locale), text: filter.upperValue, placeholder: WorkbenchLocalization.string("上限", locale: locale)) }
            } else { Spacer(minLength: 2) }
            DatabaseIconButton("minus.circle", "移除条件") { rules.filters.removeAll { $0.id == item.id } }
        }
    }

    private func sortRow(_ sort: Binding<JDBCSort>) -> some View {
        let item = sort.wrappedValue
        let occupied = Set(rules.sorts.filter { $0.id != item.id }.map(\.column))
        return HStack(spacing: 5) {
            WorkbenchDropdown(WorkbenchLocalization.string("排序字段", locale: locale), selection: sort.column, choices: choices.filter { !occupied.contains($0.0) })
                .frame(idealWidth: 128, maxWidth: 180)
            WorkbenchDropdown(WorkbenchLocalization.string("排序方向", locale: locale), selection: sort.ascending, choices: [(true, WorkbenchLocalization.string("升序", locale: locale)), (false, WorkbenchLocalization.string("降序", locale: locale))]).frame(width: 90)
            Spacer(minLength: 2)
            DatabaseIconButton("minus.circle", "移除排序") { rules.sorts.removeAll { $0.id == item.id } }
        }
    }

    private func label(_ text: LocalizedStringResource) -> some View { Text(text).fontWeight(.semibold).fixedSize() }
    private func note(_ text: LocalizedStringResource) -> some View { Text(text).foregroundStyle(PanelPalette.muted).padding(.vertical, 3) }
}
