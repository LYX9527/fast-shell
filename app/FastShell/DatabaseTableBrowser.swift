import SwiftUI

struct DatabaseTableBrowser: View {
    @ObservedObject var session: DatabaseSessionModel
    let document: DatabaseDocument
    let table: DatabaseTableDocument
    @State private var rulesOpen = false
    @State private var rules = JDBCTableRequest()
    @State private var selectedRows: [Int] = []
    @State private var selectedPage: UUID?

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
                if let draft = session.editDraft, draft.document == document.id {
                    DatabaseRule()
                    editBar(draft)
                } else if let draft = activeRowDraft {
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
        .onChange(of: table.page?.result.columns) { rules = table.request }
    }

    private var toolbar: some View {
        HStack(spacing: 7) {
            Image(systemName: document.icon).foregroundStyle(PanelPalette.accent)
            Text(verbatim: table.object.schema.isEmpty ? table.object.name : "\(table.object.schema).\(table.object.name)")
                .fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if let page = table.page, page.snapshot == 0, page.insertColumns.isEmpty {
                Text("只读查看").foregroundStyle(PanelPalette.muted).lineLimit(1)
            }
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
        let editAction: ((Int, Int) -> Void)? = idle && !rulesOpen && page.snapshot != 0
            ? { session.beginEdit(document.id, row: $0, column: $1) } : nil
        let deleteAction: (([Int]) -> Void)? = page.deletableRows.contains(true) ? { session.beginDelete(document.id, rows: $0) } : nil
        let exitRows: (() -> Void)? = activeRowDraft == nil ? nil : { session.cancelRows() }
        return DatabaseDataGrid(result: page.result, rowOffset: table.request.offset,
                                sortColumn: sort?.column, ascending: sort?.ascending ?? true,
                                onSort: sortAction, onEdit: editAction, canEdit: page.canEdit(row:column:), inlineEdit: activeEdit,
                                onSelectionChange: { selectedPage = page.result.id; selectedRows = $0 },
                                onDeleteRows: deleteAction, canDeleteRows: { idle && !rulesOpen && page.canDelete(rows: $0) },
                                selectionEnabled: activeRowDraft == nil, onExitRowDraft: exitRows)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func footer(_ page: JDBCTablePage) -> some View {
        let count = page.result.rows.count
        let rows = selectedPage == page.result.id ? selectedRows : []
        let canDelete = idle && !rulesOpen && page.canDelete(rows: rows)
        let selectionNote = !rows.isEmpty && !page.canDelete(rows: rows)
            ? "部分所选行无法核对原值，不能删除" : "删除所选行…"
        return HStack(spacing: 7) {
            DatabaseIconButton("plus", "新增一行") { session.beginInsert(document.id) }
                .disabled(!idle || rulesOpen || page.insertColumns.isEmpty)
            DatabaseIconButton("minus", "删除所选行…") { session.beginDelete(document.id, rows: rows) }
                .disabled(!canDelete).help(selectionNote)
            Text(count == 0 ? "0 行" : "第 \(table.request.offset + 1)–\(table.request.offset + count) 行")
                .font(.system(size: 11, design: .monospaced))
            if page.result.shortened { Text("部分值已缩短").foregroundStyle(PanelPalette.warning) }
            Spacer(minLength: 2)
            Text("每页").fixedSize()
            WorkbenchDropdown("每页行数", selection: Binding(get: { table.request.size }, set: { size in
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
                    let numbers = rows.prefix(8).map { String(table.request.offset + $0 + 1) }.joined(separator: "、")
                    Text("当前页中的行号：\(numbers)\(rows.count > 8 ? " 等" : "")。任一行发生变化，整批不提交。")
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

    @ViewBuilder private func rowActions(_ draft: DatabaseRowDraft, confirm: String, review: String, destructive: Bool = false) -> some View {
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
            Text(verbatim: options.contains(.omittable) ? name : "\(name) · 必填")
                .lineLimit(1).help(name).foregroundStyle(PanelPalette.ink)
            if modes.count > 1 {
                WorkbenchDropdown("\(name) 输入方式", selection: Binding(get: { field.mode }, set: {
                    session.updateInsertField(draft.id, column: index, mode: $0)
                }), choices: modes.map { ($0, $0.title) })
            }
            if field.mode == .value {
                WorkbenchField(label: "新增值 \(name)", text: Binding(get: { field.value }, set: {
                    session.updateInsertField(draft.id, column: index, value: $0)
                }), placeholder: "输入值")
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
                                value: Binding(get: { session.editDraft?.value ?? draft.value }, set: { value in
                                    guard var next = session.editDraft, next.id == draft.id else { return }
                                    next.value = value
                                    session.updateEdit(next)
                                }), isNull: draft.isNull, busy: session.operation != nil, canReview: canReview(draft),
                                canLeaveWithoutChanges: session.operation == nil && !draft.needsRefresh && draft.original == draft.replacement,
                                review: session.reviewEdit, cancel: session.cancelEdit, toggleNull: { toggleNull(draft.id) })
    }

    private func canReview(_ draft: DatabaseEditDraft) -> Bool {
        !draft.needsRefresh && session.operation == nil && session.editStatement == nil && draft.original != draft.replacement
            && (draft.isNull || draft.value.utf8.count <= 4096)
    }

    private func toggleNull(_ id: UUID) {
        guard var next = session.editDraft, next.id == id, !next.needsRefresh else { return }
        next.isNull.toggle()
        session.updateEdit(next)
    }

    private func editBar(_ draft: DatabaseEditDraft) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                Image(systemName: "pencil").foregroundStyle(PanelPalette.accent)
                Text("第 \(table.request.offset + draft.row + 1) 行").foregroundStyle(PanelPalette.muted).fixedSize()
                Text(verbatim: draft.field).foregroundStyle(PanelPalette.accent).lineLimit(1)
                    .help(draft.original.map { $0.isEmpty ? "原值为空字符串" : "原值：\($0)" } ?? "原值为 NULL")
                Spacer(minLength: 3)
                if draft.needsRefresh {
                    WorkbenchAction("放弃草稿并刷新", primary: true, compact: true) {
                        session.cancelEdit()
                        session.refreshTable(document.id)
                    }.disabled(session.operation != nil)
                } else {
                    if !draft.isNull, draft.value.utf8.count > 4096 {
                        Text("新值过长").foregroundStyle(PanelPalette.warning)
                    }
                    WorkbenchAction(draft.isNull ? "输入值" : "设为 NULL", compact: true) { toggleNull(draft.id) }
                        .disabled(session.operation != nil)
                    if session.editStatement != nil {
                        WorkbenchAction("确认更新 1 行", primary: true, compact: true, action: session.confirmEdit)
                            .disabled(session.operation != nil)
                    } else {
                        WorkbenchAction("查看更新语句", primary: true, compact: true, action: session.reviewEdit)
                            .disabled(!canReview(draft))
                    }
                }
                DatabaseIconButton("xmark", "取消编辑", action: session.cancelEdit).disabled(session.operation != nil)
            }
            if let statement = session.editStatement {
                Text(verbatim: statement).font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.accent)
                    .textSelection(.enabled).lineLimit(3)
                Text("确认后按主键更新一行。原值有变化时不覆盖；触发器仍会执行。")
                    .foregroundStyle(PanelPalette.muted).fixedSize(horizontal: false, vertical: true)
            }
        }.font(.system(size: 11)).padding(.horizontal, 9).padding(.vertical, 5).background(PanelPalette.surface)
    }
}

private struct DatabaseRulesEditor: View {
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
                        WorkbenchDropdown("条件组合", selection: $rules.matchAny, choices: [(false, "满足全部"), (true, "满足任一")])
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
            WorkbenchDropdown("筛选字段", selection: filter.column, choices: choices).frame(idealWidth: 128, maxWidth: 180)
            WorkbenchDropdown("运算符", selection: filter.operation, choices: JDBCFilterOperator.allCases.map { ($0, $0.title) })
                .frame(width: 90)
            if item.operation.takesValue {
                WorkbenchField(label: "筛选值", text: filter.value, placeholder: item.operation == .between ? "下限" : "值")
                if item.operation == .between { WorkbenchField(label: "上限", text: filter.upperValue, placeholder: "上限") }
            } else { Spacer(minLength: 2) }
            DatabaseIconButton("minus.circle", "移除条件") { rules.filters.removeAll { $0.id == item.id } }
        }
    }

    private func sortRow(_ sort: Binding<JDBCSort>) -> some View {
        let item = sort.wrappedValue
        let occupied = Set(rules.sorts.filter { $0.id != item.id }.map(\.column))
        return HStack(spacing: 5) {
            WorkbenchDropdown("排序字段", selection: sort.column, choices: choices.filter { !occupied.contains($0.0) })
                .frame(idealWidth: 128, maxWidth: 180)
            WorkbenchDropdown("排序方向", selection: sort.ascending, choices: [(true, "升序"), (false, "降序")]).frame(width: 90)
            Spacer(minLength: 2)
            DatabaseIconButton("minus.circle", "移除排序") { rules.sorts.removeAll { $0.id == item.id } }
        }
    }

    private func label(_ text: String) -> some View { Text(text).fontWeight(.semibold).fixedSize() }
    private func note(_ text: String) -> some View { Text(text).foregroundStyle(PanelPalette.muted).padding(.vertical, 3) }
}
