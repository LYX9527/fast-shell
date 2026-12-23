import SwiftUI
import WorkbenchConnectors
import WorkbenchUI

struct DatabaseTableBrowser: View {
    @Environment(\.locale) private var locale
    @Environment(\.workbenchToast) private var toasts
    @Environment(\.databaseGridClipboard) private var clipboard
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
    @State private var batchEditRequest: DatabaseBatchEditRequest?
    @State private var pasteRequest: DatabasePasteRequest?

    private var idle: Bool { session.operation == nil && !session.hasWriteDraft }
    private var activeRowDraft: DatabaseRowDraft? {
        session.rowDraft.flatMap { $0.document == document.id ? $0 : nil }
    }
    private var ruleCount: Int { table.request.filters.count + table.request.sorts.count }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            DatabaseRule()
            if rulesOpen, let columns = table.page?.result.columns, !columns.isEmpty {
                DatabaseRulesEditor(rules: $rules, columns: columns) {
                    session.applyRules(rules, document: document.id)
                }.disabled(!idle)
                DatabaseRule()
            }
            if let page = table.page {
                grid(page)
                if let draft = activeRowDraft {
                    DatabaseRule()
                    rowEditor(draft, page: page)
                } else {
                    DatabaseSQLPreview(sql: page.sql, parameterized: true)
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
        .onChange(of: table.page?.result.columns, initial: true) { _, columns in
            rules = table.request
            guard let columns, columns != widthColumns else { return }
            widthColumns = columns
            resizedWidths = [:]
        }
        .sheet(item: $batchEditRequest) { req in
            DatabaseBatchEditSheet(session: session, request: req)
        }
        .sheet(item: $pasteRequest) { req in
            DatabasePasteRowsSheet(session: session, request: req)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 7) {
            Image(systemName: document.icon).foregroundStyle(PanelPalette.accent)
            Text(verbatim: table.object.schema.isEmpty ? table.object.name : "\(table.object.schema).\(table.object.name)")
                .fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            Button {
                if !rulesOpen { rules = table.request }
                rulesOpen.toggle()
            } label: {
                Label(ruleCount == 0 ? "筛选与排序" : "筛选与排序 · \(ruleCount)", systemImage: "line.3.horizontal.decrease")
                    .padding(.horizontal, 7).frame(height: 24).fixedSize()
            }.buttonStyle(WorkbenchButton(ink: rulesOpen || ruleCount > 0 ? PanelPalette.accent : PanelPalette.ink,
                                          fill: rulesOpen ? PanelPalette.selected : .clear))
                .disabled(!idle || table.page == nil)
            DatabaseIconButton("arrow.clockwise", "刷新数据") { session.refreshTable(document.id) }.disabled(!idle)
        }.font(.system(size: 11)).padding(.horizontal, 9).frame(height: 34).background(PanelPalette.surface)
    }

    private func grid(_ page: JDBCTablePage) -> some View {
        let sort = table.request.sorts.first
        let sortAction: ((Int) -> Void)? = idle && !rulesOpen ? { session.sortTable(document.id, column: $0) } : nil
        let editAction: ((Int, Int) -> Void)? = idle ? { session.beginEdit(document.id, row: $0, column: $1) } : nil
        let deleteAction: (([Int]) -> Void)? = page.deletableRows.contains(true) ? { session.beginDelete(document.id, rows: $0) } : nil
        let canPaste = idle && !rulesOpen && (!page.insertColumns.isEmpty || page.snapshot != 0)
        let pasteAction: ((DatabaseGridSelection?) -> Void)? = canPaste ? { openPasteDialog(selection: $0) } : nil
        let batchAction: ((DatabaseGridSelection, Bool) -> Void)? = idle && !rulesOpen && page.snapshot != 0 ? { sel, toNull in
            openBatchEditDialog(selection: sel, initialNull: toNull)
        } : nil
        let exitRows: (() -> Void)? = activeRowDraft == nil ? nil : { session.cancelRows() }
        return DatabaseDataGrid(result: page.result, rowOffset: table.request.offset,
                                sortColumn: sort?.column, ascending: sort?.ascending ?? true,
                                onSort: sortAction, onEdit: editAction, tableEdit: activeEdit,
                                onSelectionChange: { selectedPage = page.result.id; selectedRows = $0 },
                                onRangeSelectionChange: { selectedPage = page.result.id; selectedRange = $0 },
                                editableCellCount: { session.editableCoordinates(in: page, selection: $0).count },
                                onBatchEdit: batchAction,
                                onPaste: pasteAction,
                                onDeleteRows: deleteAction, canDeleteRows: { idle && !rulesOpen && page.canDelete(rows: $0) },
                                selectionEnabled: activeRowDraft == nil, onExitRowDraft: exitRows,
                                resizedWidths: $resizedWidths)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func openBatchEditDialog(selection: DatabaseGridSelection, initialNull: Bool = false) {
        if let req = session.makeBatchEditRequest(documentID: document.id, selection: selection, initialNull: initialNull) {
            batchEditRequest = req
        }
    }

    private func openPasteDialog(selection: DatabaseGridSelection?) {
        let clipText = clipboard().string(forType: .string)
        if let req = session.makePasteRequest(documentID: document.id, selection: selection, clipboardText: clipText) {
            pasteRequest = req
        } else {
            toasts?.show(.init(text: WorkbenchLocalization.string("剪贴板中没有可粘贴的表格数据", locale: locale), icon: "exclamationmark.circle"))
        }
    }

    private func footer(_ page: JDBCTablePage) -> some View {
        let count = page.result.rows.count
        let rows = selectedPage == page.result.id ? selectedRows : []
        let range = selectedPage == page.result.id ? selectedRange : nil
        let batchCount = range.flatMap { !$0.isSingle ? session.editableCoordinates(in: page, selection: $0).count : nil } ?? 0
        let canDelete = idle && !rulesOpen && page.canDelete(rows: rows)
        let canPaste = idle && !rulesOpen && (!page.insertColumns.isEmpty || page.snapshot != 0)
        let selectionNote: LocalizedStringResource = !rows.isEmpty && !page.canDelete(rows: rows)
            ? "部分所选行无法核对原值，不能删除" : "删除所选行…"
        return HStack(spacing: 7) {
            DatabaseIconButton("plus", "新增一行") { session.beginInsert(document.id) }
                .disabled(!idle || rulesOpen || page.insertColumns.isEmpty)
            DatabaseIconButton("doc.on.clipboard", "粘贴多行数据…") { openPasteDialog(selection: range) }
                .disabled(!canPaste)
            DatabaseIconButton("minus", "删除所选行…") { session.beginDelete(document.id, rows: rows) }
                .disabled(!canDelete).help(Text(selectionNote))
            if batchCount >= 2, let range {
                WorkbenchAction("统一编辑 \(batchCount) 格…", primary: true, compact: true) {
                    openBatchEditDialog(selection: range)
                }
                .disabled(!idle || rulesOpen)
            }
            Text(count == 0 ? "0 行" : "第 \(table.request.offset + 1)–\(table.request.offset + count) 行")
                .font(.system(size: 11, design: .monospaced))
            Spacer(minLength: 2)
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
        }.font(.system(size: 11)).foregroundStyle(PanelPalette.muted).padding(.horizontal, 9).frame(height: 36).background(PanelPalette.surface)
    }

    @ViewBuilder private func rowEditor(_ draft: DatabaseRowDraft, page: JDBCTablePage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            switch draft.action {
            case let .insert(fields):
                HStack(spacing: 7) {
                    Label("新增一行", systemImage: "plus.rectangle").foregroundStyle(PanelPalette.accent)
                    Spacer(minLength: 4)
                    rowActions(draft, confirm: "确认新增 1 行", review: "查看新增语句")
                }
                insertFields(draft, fields: fields, page: page)
            case let .delete(_, rows):
                HStack(spacing: 7) {
                    Label("删除所选 \(rows.count) 行", systemImage: "trash").foregroundStyle(PanelPalette.error)
                    Spacer(minLength: 4)
                    rowActions(draft, confirm: "确认删除 \(rows.count) 行", review: "查看删除语句", destructive: true)
                }
                if draft.statement != nil {
                    let numbers = rows.prefix(8).map { String(table.request.offset + $0 + 1) }.joined(separator: WorkbenchLocalization.string("、", locale: locale))
                    Text("当前页中的行号：\(numbers)\(rows.count > 8 ? WorkbenchLocalization.string(" 等", locale: locale) : "")。任一行发生变化，整批不提交。")
                        .foregroundStyle(PanelPalette.muted).lineLimit(2)
                }
            }
            if let statement = draft.statement {
                ScrollView(.horizontal) {
                    Text(verbatim: statement).font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PanelPalette.accent).textSelection(.enabled)
                }
                Text("确认后才执行。数据库触发器和级联规则仍会生效。")
                    .foregroundStyle(PanelPalette.muted)
            }
        }
        .font(.system(size: 11)).padding(.horizontal, 9).padding(.vertical, 6).background(PanelPalette.surface)
        .onExitCommand { session.cancelRows() }
    }

    @ViewBuilder private func rowActions(_ draft: DatabaseRowDraft, confirm: LocalizedStringResource, review: LocalizedStringResource, destructive: Bool = false) -> some View {
        if draft.needsRefresh {
            WorkbenchAction("放弃操作并刷新", primary: true, compact: true) { session.cancelRows(refresh: true) }
                .disabled(session.operation != nil)
        } else {
            if draft.statement != nil {
                if destructive {
                    Button(action: session.confirmRows) {
                        Text(confirm).fontWeight(.semibold).padding(.horizontal, 8).frame(height: 24)
                    }
                        .buttonStyle(WorkbenchButton(ink: PanelPalette.error, fill: PanelPalette.hover))
                        .disabled(session.operation != nil)
                } else {
                    WorkbenchAction(confirm, primary: true, compact: true, action: session.confirmRows)
                        .disabled(session.operation != nil)
                }
            } else {
                WorkbenchAction(review, primary: true, compact: true, action: session.reviewRows)
                    .disabled(session.operation != nil)
            }
            DatabaseIconButton("xmark", "取消行操作") { session.cancelRows() }
                .disabled(session.operation != nil)
        }
    }

    private func insertFields(_ draft: DatabaseRowDraft, fields: [DatabaseInsertField], page: JDBCTablePage) -> some View {
        ScrollView([.horizontal, .vertical]) {
            LazyHStack(alignment: .top, spacing: 1) {
                ForEach(fields.indices, id: \.self) { index in
                    insertField(draft, field: fields[index], index: index,
                                name: page.result.columns[index], options: page.insertColumns[index])
                }
            }
        }
        .frame(height: 80)
    }

    private func insertField(_ draft: DatabaseRowDraft, field: DatabaseInsertField, index: Int,
                             name: String, options: JDBCInsertColumn) -> some View {
        let modes: [DatabaseInsertMode] = options.contains(.writable)
            ? (options.contains(.omittable) ? [.databaseDefault] : []) + [.value] + (options.contains(.nullable) ? [.null] : [])
            : [.databaseDefault]
        return VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: options.contains(.omittable) ? name : WorkbenchLocalization.string("\(name) · 必填", locale: locale))
                .lineLimit(1).help(name).foregroundStyle(PanelPalette.ink)
            if modes.count > 1 {
                WorkbenchDropdown(WorkbenchLocalization.string("\(name) 输入方式", locale: locale), selection: Binding(get: { field.mode }, set: {
                    session.updateInsertField(draft.id, column: index, mode: $0)
                }), choices: modes.map { ($0, $0.title) })
            }
            if field.mode == .value {
                WorkbenchField(label: WorkbenchLocalization.string("新增值 \(name)", locale: locale), text: Binding(get: { field.value }, set: {
                    session.updateInsertField(draft.id, column: index, value: $0)
                }), placeholder: WorkbenchLocalization.string("输入值", locale: locale))
            } else if modes.count == 1 {
                Text("由数据库填充").foregroundStyle(PanelPalette.muted)
            }
        }
        .padding(5).frame(width: 155, alignment: .leading)
        .disabled(draft.needsRefresh || session.operation != nil)
    }

    private var activeEdit: DatabaseGridEdit? {
        guard let draft = session.editDraft, draft.document == document.id else { return nil }
        return DatabaseGridEdit(id: draft.id, row: draft.row, column: draft.column,
                                value: Binding(get: {
                                    guard let current = session.editDraft, current.id == draft.id else { return draft.value }
                                    return current.isNull ? "" : current.value
                                }, set: { value in
                                    guard var next = session.editDraft, next.id == draft.id else { return }
                                    next.value = value
                                    next.isNull = false
                                    session.updateEdit(next)
                                }), isNull: draft.isNull, busy: session.operation != nil,
                                canLeaveWithoutChanges: session.operation == nil && !draft.needsRefresh && !draft.hasChanges,
                                save: session.saveEdit, cancel: session.cancelEdit, toggleNull: { toggleNull(draft.id) })
    }

    private func toggleNull(_ id: UUID) {
        guard var next = session.editDraft, next.id == id else { return }
        next.isNull.toggle()
        session.updateEdit(next)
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
