import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchUI

struct DatabaseStructureDocument: Equatable {
    let object: JDBCRelationIdentity
    var structure: JDBCTableStructure?
    var ddlText: String?
}

struct DatabaseStructureDesignerView: View {
    enum SectionTab: String, CaseIterable {
        case columns
        case indexes
        case foreignKeys
        case ddl
    }

    @Environment(\.locale) private var locale
    @ObservedObject var session: DatabaseSessionModel
    let document: DatabaseDocument
    let structureDoc: DatabaseStructureDocument

    @State private var activeTab: SectionTab = .columns
    @State private var showCreateIndex = false
    @State private var showCreateFK = false
    @State private var editingColumn: JDBCTableColumnStructure?
    @State private var droppingColumn: JDBCTableColumnStructure?

    private var canMutate: Bool {
        session.canRunAdminOperations && !session.isClientReadOnlyLocked &&
            !(session.profile?.engine == .sqlite && !session.sqliteReadWrite) &&
            session.profile?.engine != .clickHouse
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            DatabaseRule()
            if let structure = structureDoc.structure {
                switch activeTab {
                case .columns:
                    columnsPane(structure)
                case .indexes:
                    indexesPane(structure)
                case .foreignKeys:
                    foreignKeysPane(structure)
                case .ddl:
                    ddlPane
                }
            } else {
                Text(session.operation != nil ? "正在读取表结构…" : "未能读取表结构，可点击右上角刷新重试。")
                    .font(.system(size: 12))
                    .foregroundStyle(PanelPalette.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(PanelPalette.listing)
        .sheet(isPresented: $showCreateIndex) {
            if let structure = structureDoc.structure {
                CreateIndexSheet(session: session, documentID: document.id, database: document.database, structure: structure)
            }
        }
        .sheet(isPresented: $showCreateFK) {
            if let structure = structureDoc.structure {
                CreateForeignKeySheet(session: session, documentID: document.id, database: document.database, structure: structure)
            }
        }
        .sheet(item: $editingColumn) { col in
            if let structure = structureDoc.structure {
                DatabaseStructureColumnEditSheet(
                    session: session,
                    documentID: document.id,
                    database: document.database,
                    structure: structure,
                    original: col
                )
            }
        }
        .workbenchConfirm(
            item: $droppingColumn,
            title: { _ in WorkbenchLocalization.string("删除表字段？", locale: locale) },
            message: { col in WorkbenchLocalization.string("即将执行 ALTER TABLE 删除字段「\(col.name)」及其整列数据，此操作不可撤销。", locale: locale) },
            confirmTitle: { col in WorkbenchLocalization.string("删除字段 \(col.name)", locale: locale) },
            cancelTitle: WorkbenchLocalization.string("取消", locale: locale),
            destructive: true
        ) { col in
            guard let structure = structureDoc.structure,
                  let engine = session.profile?.engine,
                  session.checkWritableOrFail() else { return }
            let ddl = DatabaseStructureColumnEditSheet.buildDropColumnStatement(
                engine: engine,
                database: document.database,
                schema: structure.schema,
                table: structure.table,
                column: col.name
            )
            guard session.confirmProdMutationIfNeeded(actionDescription: ddl, sql: ddl) else { return }
            Task {
                if let worker = try? await session.openDedicatedWorker(for: document.database) {
                    defer { Task { await worker.close() } }
                    _ = try? await worker.executeQuery(ddl)
                    session.reloadStructureDocument(document.id)
                }
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Image(systemName: "slider.horizontal.3").foregroundStyle(PanelPalette.accent)
            Text(verbatim: structureDoc.object.schema.isEmpty ? structureDoc.object.name : "\(structureDoc.object.schema).\(structureDoc.object.name)")
                .fontWeight(.semibold)
                .lineLimit(1)
            DatabaseRule().frame(width: 1, height: 14)
            tabButton("字段 (\(structureDoc.structure?.columns.count ?? 0))", tab: .columns)
            tabButton("索引 (\(structureDoc.structure?.indexes.count ?? 0))", tab: .indexes)
            tabButton("外键 (\(structureDoc.structure?.foreignKeys.count ?? 0))", tab: .foreignKeys)
            tabButton("DDL", tab: .ddl)
            Spacer()
            if activeTab == .columns {
                WorkbenchAction("新增字段…", compact: true) {
                    if let live = session.branches[document.database]?.items.first(where: { $0.identity == structureDoc.object }) {
                        session.activeTableModal = .addColumn(database: document.database, object: live)
                    }
                }
                .disabled(!canMutate)
            } else if activeTab == .indexes {
                WorkbenchAction("新建索引…", primary: true, compact: true) { showCreateIndex = true }
                    .disabled(!canMutate || structureDoc.structure == nil)
            } else if activeTab == .foreignKeys {
                WorkbenchAction("新建外键…", primary: true, compact: true) { showCreateFK = true }
                    .disabled(!canMutate || structureDoc.structure == nil || session.profile?.engine == .sqlite)
            } else if activeTab == .ddl {
                WorkbenchAction("复制 DDL", compact: true) {
                    if let ddl = structureDoc.ddlText {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(ddl, forType: .string)
                    }
                }
                .disabled((structureDoc.ddlText ?? "").isEmpty)
                WorkbenchAction("在查询页打开", compact: true) {
                    if let ddl = structureDoc.ddlText {
                        session.openSQLInQueryTab(ddl, title: nil, in: document.database, createNew: true)
                    }
                }
                .disabled((structureDoc.ddlText ?? "").isEmpty)
            }
            DatabaseIconButton("arrow.clockwise", "刷新表结构") {
                session.reloadStructureDocument(document.id)
            }
            .disabled(session.operation != nil)
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10)
        .frame(height: 35)
        .background(PanelPalette.surface)
    }

    private func tabButton(_ title: LocalizedStringResource, tab: SectionTab) -> some View {
        Button { activeTab = tab } label: {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 9)
                .frame(height: 24)
        }
        .buttonStyle(WorkbenchButton(
            ink: activeTab == tab ? PanelPalette.accent : PanelPalette.muted,
            fill: activeTab == tab ? PanelPalette.selected : .clear
        ))
    }

    private func columnsPane(_ structure: JDBCTableStructure) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text("字段名").frame(width: 160, alignment: .leading)
                    Text("类型").frame(width: 140, alignment: .leading)
                    Text("键 / 属性").frame(width: 100, alignment: .leading)
                    Text("可空").frame(width: 48, alignment: .leading)
                    Text("默认值").frame(width: 120, alignment: .leading)
                    Text("注释").frame(maxWidth: .infinity, alignment: .leading)
                    if canMutate {
                        Text("操作").frame(width: 98, alignment: .trailing)
                    }
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(PanelPalette.muted)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(PanelPalette.surface)

                DatabaseRule()

                ForEach(Array(structure.columns.enumerated()), id: \.offset) { idx, col in
                    HStack(spacing: 8) {
                        HStack(spacing: 5) {
                            if col.isPrimaryKey {
                                Image(systemName: "key.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(PanelPalette.warning)
                            }
                            Text(verbatim: col.name)
                                .font(.system(size: 11.5, weight: col.isPrimaryKey ? .semibold : .regular, design: .monospaced))
                                .lineLimit(1)
                        }
                        .frame(width: 160, alignment: .leading)

                        Text(verbatim: col.dataType)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(PanelPalette.accent)
                            .lineLimit(1)
                            .frame(width: 140, alignment: .leading)

                        HStack(spacing: 4) {
                            if col.isPrimaryKey { badge("PK", color: PanelPalette.warning) }
                            if col.isAutoIncrement { badge("AUTO", color: PanelPalette.accent) }
                        }
                        .frame(width: 100, alignment: .leading)

                        Text(col.nullable ? "YES" : "NO")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(col.nullable ? PanelPalette.muted : PanelPalette.ink)
                            .frame(width: 48, alignment: .leading)

                        Text(verbatim: col.defaultValue ?? "—")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(col.defaultValue == nil ? PanelPalette.muted : PanelPalette.ink)
                            .lineLimit(1)
                            .frame(width: 120, alignment: .leading)

                        Text(verbatim: col.comment)
                            .font(.system(size: 11))
                            .foregroundStyle(PanelPalette.muted)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if canMutate {
                            HStack(spacing: 4) {
                                WorkbenchAction("编辑", compact: true) { editingColumn = col }
                                if structure.columns.count > 1 && !col.isPrimaryKey {
                                    WorkbenchAction("删除", compact: true) { droppingColumn = col }
                                }
                            }
                            .frame(width: 98, alignment: .trailing)
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(idx.isMultiple(of: 2) ? PanelPalette.listing : PanelPalette.surface)
                }
            }
        }
    }

    private func indexesPane(_ structure: JDBCTableStructure) -> some View {
        ScrollView {
            if structure.indexes.isEmpty {
                Text("当前表未定义二级索引。")
                    .font(.system(size: 12))
                    .foregroundStyle(PanelPalette.muted)
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(structure.indexes) { idx in
                        HStack(spacing: 10) {
                            Image(systemName: idx.primary ? "key.fill" : "list.number")
                                .foregroundStyle(idx.primary ? PanelPalette.warning : PanelPalette.accent)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(verbatim: idx.name).font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    if idx.primary { badge("PRIMARY", color: PanelPalette.warning) }
                                    else if idx.unique { badge("UNIQUE", color: PanelPalette.good) }
                                    if !idx.method.isEmpty { badge(idx.method.uppercased(), color: PanelPalette.accent) }
                                }
                                Text(verbatim: "(" + idx.columns.joined(separator: ", ") + ")")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(PanelPalette.muted)
                            }
                            Spacer()
                            if !idx.primary {
                                WorkbenchAction("删除索引", compact: true) {
                                    let req = JDBCManageIndexOrFKRequest(
                                        schema: structure.schema,
                                        table: structure.table,
                                        action: .dropIndex,
                                        apply: true,
                                        index: JDBCManageIndexSpec(name: idx.name, unique: idx.unique, method: idx.method, columns: idx.columns)
                                    )
                                    session.executeIndexOrFKMutation(req, documentID: document.id, database: document.database)
                                }
                                .disabled(!canMutate)
                            }
                        }
                        .padding(10)
                        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                .padding(12)
            }
        }
    }

    private func foreignKeysPane(_ structure: JDBCTableStructure) -> some View {
        ScrollView {
            if structure.foreignKeys.isEmpty {
                Text("当前表未声明外键约束。")
                    .font(.system(size: 12))
                    .foregroundStyle(PanelPalette.muted)
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(structure.foreignKeys.enumerated()), id: \.offset) { _, fk in
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.turn.up.right")
                                .foregroundStyle(PanelPalette.accent)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: fk.name).font(.system(size: 12, weight: .semibold, design: .monospaced))
                                let refTarget = fk.refSchema.isEmpty ? fk.refTable : "\(fk.refSchema).\(fk.refTable)"
                                Text(verbatim: "(\(fk.columns.joined(separator: ", "))) → \(refTarget) (\(fk.refColumns.joined(separator: ", ")))")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(PanelPalette.ink)
                                Text(verbatim: "ON UPDATE \(fk.onUpdate) · ON DELETE \(fk.onDelete)")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(PanelPalette.muted)
                            }
                            Spacer()
                            WorkbenchAction("打开父表 ↗", compact: true) {
                                session.jumpToForeignKeyParent(
                                    database: document.database,
                                    refSchema: fk.refSchema,
                                    refTable: fk.refTable,
                                    filterPairs: []
                                )
                            }
                            if session.profile?.engine != .sqlite {
                                WorkbenchAction("删除外键", compact: true) {
                                    let req = JDBCManageIndexOrFKRequest(
                                        schema: structure.schema,
                                        table: structure.table,
                                        action: .dropForeignKey,
                                        apply: true,
                                        foreignKey: JDBCManageForeignKeySpec(
                                            name: fk.name,
                                            columns: fk.columns,
                                            refSchema: fk.refSchema,
                                            refTable: fk.refTable,
                                            refColumns: fk.refColumns
                                        )
                                    )
                                    session.executeIndexOrFKMutation(req, documentID: document.id, database: document.database)
                                }
                                .disabled(!canMutate)
                            }
                        }
                        .padding(10)
                        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                .padding(12)
            }
        }
    }

    private var ddlPane: some View {
        ScrollView([.vertical, .horizontal]) {
            Text(verbatim: structureDoc.ddlText ?? "-- DDL unavailable")
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(PanelPalette.ink)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
    }
}

private struct CreateIndexSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @ObservedObject var session: DatabaseSessionModel
    let documentID: UUID
    let database: String
    let structure: JDBCTableStructure

    @State private var name = ""
    @State private var unique = false
    @State private var method = ""
    @State private var selectedColumns: [String] = []
    @State private var previewDDL: String?
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("新建索引").font(.system(size: 14, weight: .semibold))
            WorkbenchField(label: WorkbenchLocalization.string("索引名称", locale: locale), text: $name, placeholder: "idx_\(structure.table)_col")
            HStack(spacing: 12) {
                WorkbenchCheckbox("唯一索引 (UNIQUE)", isOn: $unique)
                WorkbenchField(label: WorkbenchLocalization.string("索引方法（可选，如 BTREE）", locale: locale), text: $method, placeholder: "BTREE")
            }
            Text("选择索引列（按点击顺序组合）").font(.system(size: 11, weight: .medium))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(structure.columns) { col in
                        let pos = selectedColumns.firstIndex(of: col.name)
                        Button {
                            if let pos { selectedColumns.remove(at: pos) }
                            else { selectedColumns.append(col.name) }
                        } label: {
                            HStack {
                                Image(systemName: pos != nil ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(pos != nil ? PanelPalette.accent : PanelPalette.muted)
                                Text(verbatim: col.name).font(.system(size: 11.5, design: .monospaced))
                                Text(verbatim: col.dataType).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                                Spacer()
                                if let pos {
                                    Text("#\(pos + 1)").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(PanelPalette.accent)
                                }
                            }
                            .padding(.horizontal, 8).frame(height: 24)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(height: 150)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))

            if let previewDDL {
                Text(verbatim: previewDDL)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(PanelPalette.accent)
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
            }
            if let errorText {
                Text(verbatim: errorText).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            }
            HStack {
                WorkbenchAction("预览 DDL", compact: true) { run(apply: false) }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || selectedColumns.isEmpty)
                Spacer()
                WorkbenchAction("取消", compact: true) { dismiss() }
                WorkbenchAction("创建索引", primary: true, compact: true) { run(apply: true) }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || selectedColumns.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 460)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
    }

    private func run(apply: Bool) {
        errorText = nil
        let req = JDBCManageIndexOrFKRequest(
            schema: structure.schema,
            table: structure.table,
            action: .createIndex,
            apply: apply,
            index: JDBCManageIndexSpec(
                name: name.trimmingCharacters(in: .whitespaces),
                unique: unique,
                method: method.trimmingCharacters(in: .whitespaces),
                columns: selectedColumns
            )
        )
        if apply {
            session.executeIndexOrFKMutation(req, documentID: documentID, database: database)
            dismiss()
        } else {
            Task { @MainActor in
                do { previewDDL = try await session.previewIndexOrFKDDL(req, database: database) }
                catch { errorText = (error as? JDBCError)?.workbenchDescription() ?? error.localizedDescription }
            }
        }
    }
}

private struct CreateForeignKeySheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @ObservedObject var session: DatabaseSessionModel
    let documentID: UUID
    let database: String
    let structure: JDBCTableStructure

    @State private var name = ""
    @State private var sourceColumn = ""
    @State private var refSchema = ""
    @State private var refTable = ""
    @State private var refColumn = "id"
    @State private var onDelete = "NO ACTION"
    @State private var onUpdate = "NO ACTION"
    @State private var previewDDL: String?
    @State private var errorText: String?

    private static let actions = ["NO ACTION", "RESTRICT", "CASCADE", "SET NULL"]

    var body: some View {
        let candidateTables = (session.branches[database]?.items ?? []).filter { !$0.isView }.map(\.name)
        return VStack(alignment: .leading, spacing: 10) {
            Text("新建外键约束").font(.system(size: 14, weight: .semibold))
            WorkbenchField(label: WorkbenchLocalization.string("外键名称", locale: locale), text: $name, placeholder: "fk_\(structure.table)_ref")
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("当前表外键列").font(.system(size: 11, weight: .medium))
                    WorkbenchDropdown(
                        WorkbenchLocalization.string("源列", locale: locale),
                        selection: $sourceColumn,
                        choices: structure.columns.map { ($0.name, $0.name) }
                    )
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("父表名称").font(.system(size: 11, weight: .medium))
                    if candidateTables.isEmpty {
                        WorkbenchField(label: WorkbenchLocalization.string("父表", locale: locale), text: $refTable, placeholder: "parent_table")
                    } else {
                        WorkbenchDropdown(
                            WorkbenchLocalization.string("父表", locale: locale),
                            selection: $refTable,
                            choices: candidateTables.map { ($0, $0) }
                        )
                    }
                }
            }
            HStack(spacing: 8) {
                WorkbenchField(label: WorkbenchLocalization.string("父表 Schema（可留空同库）", locale: locale), text: $refSchema, placeholder: structure.schema)
                WorkbenchField(label: WorkbenchLocalization.string("父表主键列", locale: locale), text: $refColumn, placeholder: "id")
            }
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("ON DELETE").font(.system(size: 11, weight: .medium))
                    WorkbenchDropdown("ON DELETE", selection: $onDelete, choices: Self.actions.map { ($0, $0) })
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("ON UPDATE").font(.system(size: 11, weight: .medium))
                    WorkbenchDropdown("ON UPDATE", selection: $onUpdate, choices: Self.actions.map { ($0, $0) })
                }
            }
            if let previewDDL {
                Text(verbatim: previewDDL)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(PanelPalette.accent)
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
            }
            if let errorText {
                Text(verbatim: errorText).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            }
            HStack {
                WorkbenchAction("预览 DDL", compact: true) { run(apply: false) }
                    .disabled(!valid)
                Spacer()
                WorkbenchAction("取消", compact: true) { dismiss() }
                WorkbenchAction("创建外键", primary: true, compact: true) { run(apply: true) }
                    .disabled(!valid)
            }
        }
        .padding(16)
        .frame(width: 480)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .onAppear {
            if sourceColumn.isEmpty { sourceColumn = structure.columns.first?.name ?? "" }
            if refSchema.isEmpty { refSchema = structure.schema }
            if refTable.isEmpty { refTable = candidateTables.first ?? "" }
        }
    }

    private var valid: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty &&
            !sourceColumn.isEmpty &&
            !refTable.trimmingCharacters(in: .whitespaces).isEmpty &&
            !refColumn.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func run(apply: Bool) {
        errorText = nil
        let req = JDBCManageIndexOrFKRequest(
            schema: structure.schema,
            table: structure.table,
            action: .createForeignKey,
            apply: apply,
            foreignKey: JDBCManageForeignKeySpec(
                name: name.trimmingCharacters(in: .whitespaces),
                columns: [sourceColumn],
                refSchema: refSchema.trimmingCharacters(in: .whitespaces),
                refTable: refTable.trimmingCharacters(in: .whitespaces),
                refColumns: [refColumn.trimmingCharacters(in: .whitespaces)],
                onUpdate: onUpdate,
                onDelete: onDelete
            )
        )
        if apply {
            session.executeIndexOrFKMutation(req, documentID: documentID, database: database)
            dismiss()
        } else {
            Task { @MainActor in
                do { previewDDL = try await session.previewIndexOrFKDDL(req, database: database) }
                catch { errorText = (error as? JDBCError)?.workbenchDescription() ?? error.localizedDescription }
            }
        }
    }
}
