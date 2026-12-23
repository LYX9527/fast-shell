import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchCore
import WorkbenchUI

struct JDBCObjectInspector: View {
    @Environment(\.locale) private var locale
    @ObservedObject var session: DatabaseSessionModel
    @Environment(\.workbenchToast) private var toasts
    @State private var showingDDL = false
    @State private var pendingSchemaAction: DatabaseSchema.Action?
    @State private var schemaSheet: SchemaSheet?
    @State private var schemaFailure: String?

    private struct SchemaSheet: Identifiable {
        let id = UUID()
        let schema: DatabaseSchema
    }

    private var isEditableTable: Bool {
        guard let object = session.object, !object.isView else { return false }
        if session.profile?.engine == .sqlite && !session.sqliteReadWrite { return false }
        return true
    }

    private var schemaDialect: DatabaseSchema.Dialect? {
        guard isEditableTable, let object = session.object, ["TABLE", "BASE TABLE"].contains(object.type) else { return nil }
        return switch session.profile?.engine {
        case .mysql, .mariadb: .mysql
        case .postgres, .kingbase: .postgres
        default: nil
        }
    }

    private var canEditSchema: Bool { session.operation == nil && !session.hasWriteDraft }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: session.object == nil ? "cylinder" : "sidebar.right").foregroundStyle(PanelPalette.accent)
                Text(session.object == nil ? "连接信息" : "对象详情").font(.system(size: 12, weight: .semibold))
            }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
            DatabaseRule()
            if let object = session.object {
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: object.name).font(.system(size: 13, weight: .semibold)).lineLimit(2).help(object.name)
                    if !object.schema.isEmpty {
                        Text(verbatim: object.schema).font(.system(size: 11)).foregroundStyle(PanelPalette.muted).lineLimit(1)
                    }
                    HStack(spacing: 5) {
                        modeButton("列结构", symbol: "list.bullet", active: !showingDDL) { showingDDL = false }
                        modeButton("DDL", symbol: "doc.text", active: showingDDL) {
                            showingDDL = true
                            session.loadDefinition()
                        }.disabled(session.operation != nil && session.definition == nil)
                        Spacer(minLength: 0)
                        if showingDDL {
                            WorkbenchAction("复制 DDL", compact: true, action: copyDefinition)
                                .disabled(session.definition == nil)
                        } else if isEditableTable {
                            DatabaseIconButton("plus", "新增字段") {
                                if schemaDialect != nil {
                                    beginSchemaEdit(.add)
                                } else if let db = session.inspectedDatabase, let obj = session.object {
                                    session.activeTableModal = .addColumn(database: db, object: obj)
                                }
                            }
                            .disabled(!canEditSchema)
                        }
                    }
                }.padding(9)
                DatabaseRule()
                if showingDDL { ddlBody }
                else { columnBody }
                if let failure = schemaFailure ?? session.detailFailure {
                    Label(failure, systemImage: "exclamationmark.circle").font(.system(size: 11)).foregroundStyle(PanelPalette.error).padding(9)
                }
            } else { connectionDetails }
        }.background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .onChange(of: session.object) { resetInspector() }
        .onChange(of: session.inspectedDatabase) { resetInspector() }
        .onChange(of: session.requestedInspectorDDL) { _, wanted in
            if wanted {
                showingDDL = true
                session.requestedInspectorDDL = false
            }
        }
        .onChange(of: session.definition) { _, definition in
            if let definition, let action = pendingSchemaAction { presentSchema(action, definition: definition) }
        }
        .onChange(of: session.detailFailure) { _, failure in if failure != nil { pendingSchemaAction = nil } }
        .sheet(item: $schemaSheet) { draft in
            DatabaseSchemaEditor(schema: draft.schema) { column in session.applySchema(draft.schema, column: column) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func copyDefinition() {
        guard let ddl = session.definition else { return }
        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        if clipboard.setString(ddl.text, forType: .string) {
            toasts?.show(.copied(ddl.truncated ? WorkbenchLocalization.string("已复制当前显示的 DDL（已截断）", locale: locale) : WorkbenchLocalization.string("已复制 DDL", locale: locale)))
        }
    }

    private func beginSchemaEdit(_ action: DatabaseSchema.Action) {
        guard schemaDialect != nil, canEditSchema else { return }
        schemaFailure = nil
        if let definition = session.definition { presentSchema(action, definition: definition) }
        else { pendingSchemaAction = action; session.loadDefinition() }
    }

    private func presentSchema(_ action: DatabaseSchema.Action, definition: JDBCDDL) {
        pendingSchemaAction = nil
        guard let dialect = schemaDialect, let object = session.object, let database = session.inspectedDatabase else { return }
        let namespace = dialect == .postgres ? object.schema : (object.catalog.isEmpty ? database : object.catalog)
        guard !definition.truncated,
              let schema = DatabaseSchema(dialect: dialect, namespace: namespace, table: object.name, database: database,
                                          ddl: definition.text, action: action) else {
            switch action {
            case .add:
                session.activeTableModal = .addColumn(database: database, object: object)
            case let .edit(colName, _):
                session.activeTableModal = .renameColumn(database: database, object: object, columnName: colName)
            case let .drop(colName):
                session.activeTableModal = .dropColumn(database: database, object: object, columnName: colName)
            }
            return
        }
        schemaSheet = SchemaSheet(schema: schema)
    }

    private func resetInspector() {
        showingDDL = session.requestedInspectorDDL
        if session.requestedInspectorDDL { session.requestedInspectorDDL = false }
        pendingSchemaAction = nil
        schemaSheet = nil
        schemaFailure = nil
    }

    @ViewBuilder private var ddlBody: some View {
        if let ddl = session.definition {
            if ddl.approximate || ddl.truncated {
                Label(ddl.approximate ? (ddl.truncated ? "按元数据重建，已截断" : "按元数据重建，不是完整备份") : "定义过长，已截断",
                      systemImage: "info.circle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.warning).padding(8)
            }
            ScrollView {
                Text(verbatim: ddl.text).font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.background(PanelPalette.listing)
        } else {
            inspectorHint(session.operation != nil ? "正在读取定义…" : "没有可显示的定义。")
        }
    }

    @ViewBuilder private var columnBody: some View {
        if let columns = session.columns, !columns.rows.isEmpty {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(columns.rows.indices, id: \.self) { index in
                        columnRow(columns.rows[index], index: index)
                    }
                }
                if columns.truncated { Text("只显示部分列").font(.system(size: 11)).foregroundStyle(PanelPalette.warning).padding(7) }
            }.background(PanelPalette.listing)
        } else { inspectorHint(session.operation != nil ? "正在读取列结构…" : "没有可显示的列。") }
    }

    private func columnRow(_ row: [TabularCell], index: Int) -> some View {
        let name = row.first?.value ?? ""
        let comment = row.count > 4 ? row[4] : nil
        return HStack(alignment: .top, spacing: 8) {
            Text(verbatim: row.count > 3 ? row[3].value : String(index + 1))
                .font(.system(size: 10, design: .monospaced)).foregroundStyle(PanelPalette.muted).frame(width: 21, alignment: .trailing)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: name).font(.system(size: 11, weight: .medium, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(name)
                Text(verbatim: row.count > 1 ? row[1].value : "").font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(PanelPalette.accent).lineLimit(1)
                if let comment, comment.kind == .text, !comment.value.isEmpty {
                    Text(verbatim: comment.value).font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                        .lineLimit(4).textSelection(.enabled).help(comment.value)
                } else if comment?.kind == .oversized {
                    Text("备注过长").font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                }
            }
            Spacer(minLength: 1)
            if row.count > 2, row[2].value == "NO" {
                Text("NOT NULL").font(.system(size: 8, weight: .medium, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                    .fixedSize().padding(.horizontal, 4).padding(.vertical, 2)
                    .background(PanelPalette.track, in: RoundedRectangle(cornerRadius: 3))
            }
            if isEditableTable, !name.isEmpty {
                WorkbenchMenuButton(label: WorkbenchLocalization.string("字段操作：\(name)", locale: locale), items: {
                    var menu: [WorkbenchPopupItem] = []
                    if schemaDialect != nil {
                        menu.append(WorkbenchPopupItem(WorkbenchLocalization.string("编辑字段…", locale: locale), icon: "pencil", enabled: comment?.kind != .oversized) {
                            beginSchemaEdit(.edit(name, comment: comment?.value ?? ""))
                        })
                    }
                    menu.append(WorkbenchPopupItem(WorkbenchLocalization.string("重命名字段…", locale: locale), icon: "character.cursor.ibeam") {
                        if let db = session.inspectedDatabase, let obj = session.object {
                            session.activeTableModal = .renameColumn(database: db, object: obj, columnName: name)
                        }
                    })
                    menu.append(WorkbenchPopupItem(WorkbenchLocalization.string("删除字段…", locale: locale), icon: "trash", destructive: true) {
                        if schemaDialect != nil {
                            beginSchemaEdit(.drop(name))
                        } else if let db = session.inspectedDatabase, let obj = session.object {
                            session.activeTableModal = .dropColumn(database: db, object: obj, columnName: name)
                        }
                    })
                    return menu
                }) {
                    Image(systemName: "ellipsis").font(.system(size: 10, weight: .semibold)).frame(width: 19, height: 18)
                }.buttonStyle(WorkbenchButton(ink: PanelPalette.muted)).disabled(!canEditSchema)
            }
        }.padding(.horizontal, 8).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
            .background(index.isMultiple(of: 2) ? PanelPalette.listing : PanelPalette.surface)
    }

    private var connectionDetails: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                if let profile = session.profile {
                    info("类型", profile.isServer ? WorkbenchLocalization.string("\(profile.engine.title) 服务器", locale: locale) : profile.engine.title)
                    info("连接", profile.name)
                    if profile.engine != .sqlite {
                        info("地址", profile.address)
                        info("用户名", profile.user)
                        info("TLS", profile.tls.title)
                    }
                    if let database = session.databaseTitle { info("数据库", database) }
                    if session.connected, session.activeDatabase != nil { inspectorHint("选择表或视图，查看列结构和 DDL。") }
                }
            }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func info(_ label: LocalizedStringResource, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            Text(verbatim: value).font(.system(size: 12)).textSelection(.enabled)
        }
    }

    private func inspectorHint(_ message: LocalizedStringResource) -> some View {
        Text(message).font(.system(size: 12)).foregroundStyle(PanelPalette.muted).padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct DatabaseSchemaEditor: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    let schema: DatabaseSchema
    let apply: (DatabaseSchema.Column) -> Void
    @State private var column: DatabaseSchema.Column
    @State private var reviewing: Bool

    init(schema: DatabaseSchema, apply: @escaping (DatabaseSchema.Column) -> Void) {
        self.schema = schema
        self.apply = apply
        _column = State(initialValue: schema.initialColumn)
        _reviewing = State(initialValue: schema.action.isDrop)
    }

    var body: some View {
        let sql = schema.statements(for: column)?.joined(separator: "\n")
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(schema.action.title).font(.system(size: 15, weight: .semibold))
                Text(verbatim: "\(schema.namespace).\(schema.table)")
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                    .textSelection(.enabled).lineLimit(2)
            }
            if reviewing, let sql {
                Label(schema.action.isDrop ? "删除字段会永久移除该字段的数据。" : "确认 SQL 和目标表后执行。修改类型或约束可能影响现有数据。",
                      systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    Text(verbatim: sql).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }.frame(minHeight: 85, idealHeight: 135, maxHeight: 210).background(PanelPalette.listing)
            } else {
                field("字段名", $column.name, "例如 status", autofocus: true)
                field("数据类型", $column.type, "例如 varchar(64)")
                Toggle("允许 NULL", isOn: $column.nullable).toggleStyle(.checkbox).font(.system(size: 12))
                field("默认值（SQL）", $column.defaultSQL, "留空 = 无默认值；例如 0、'待处理'、CURRENT_TIMESTAMP")
                field("字段备注", $column.comment, "留空 = 无备注")
                if sql == nil {
                    Text("请填写有效字段名和类型，避免重名。复杂表达式或特殊字段可在 SQL 查询中处理。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
            }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }
                if reviewing {
                    if !schema.action.isDrop { WorkbenchAction("返回编辑") { reviewing = false } }
                    WorkbenchAction(schema.action.isDrop ? "确认删除字段" : "执行 SQL", primary: true) {
                        guard sql != nil else { return }
                        apply(column)
                        dismiss()
                    }.disabled(sql == nil)
                } else {
                    WorkbenchAction("预览 SQL", primary: true) { reviewing = true }.disabled(sql == nil)
                }
            }
        }.padding(16).frame(width: 520).background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
    }

    private func field(_ label: LocalizedStringResource, _ value: Binding<String>, _ hint: LocalizedStringResource, autofocus: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            WorkbenchField(label: WorkbenchLocalization.string(label, locale: locale), text: value,
                           placeholder: WorkbenchLocalization.string(hint, locale: locale), autofocus: autofocus)
        }
    }
}

@MainActor private func modeButton(_ title: LocalizedStringResource, symbol: String, active: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Label(title, systemImage: symbol).font(.system(size: 11, weight: .medium)).lineLimit(1)
            .padding(.horizontal, 8).frame(height: 25).contentShape(Rectangle())
    }.buttonStyle(WorkbenchButton(ink: active ? PanelPalette.ink : PanelPalette.muted,
                                  fill: active ? PanelPalette.selected : .clear))
        .accessibilityAddTraits(active ? .isSelected : [])
}
