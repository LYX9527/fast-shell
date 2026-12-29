import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchUI

struct DatabaseStructureDocument: Equatable {
    let object: JDBCRelationIdentity
    var structure: JDBCTableStructure?
    var ddlText: String?
    var isNewTable: Bool = false
    var pendingAppendColumnNonce: UUID? = nil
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
    @State private var columnDrafts: [StructureColumnDraft] = []
    @State private var indexDrafts: [StructureIndexDraft] = []
    @State private var fkDrafts: [StructureForeignKeyDraft] = []

    @State private var newTableName: String = ""
    @State private var newTableSchema: String = ""
    @State private var newTableComment: String = ""

    @State private var focusedCell: StructureCellFocus?
    @State private var cellSnapshotBeforeFocus: (focus: StructureCellFocus, draft: StructureColumnDraft)?
    @State private var focusedIndexID: UUID?
    @State private var focusedFKID: UUID?
    @State private var scrollTargetRowID: UUID?

    @State private var showDDLPreview = false
    @State private var working = false
    @State private var inlineError: String?
    @State private var loadedStructureSignature: JDBCTableStructure?
    @State private var initializedNewTable = false
    @State private var lastHandledAppendNonce: UUID?

    private var engine: JDBCEngine { session.profile?.engine ?? .mysql }

    private var canMutate: Bool {
        if structureDoc.isNewTable {
            return session.connected && session.operation == nil && !working &&
                !session.isClientReadOnlyLocked &&
                !(engine == .sqlite && !session.sqliteReadWrite)
        }
        return session.connected && session.operation == nil && !working &&
            !session.isClientReadOnlyLocked &&
            !(engine == .sqlite && !session.sqliteReadWrite) &&
            engine != .clickHouse
    }

    private var usesSchemaField: Bool {
        [.postgres, .kingbase, .sqlServer].contains(engine)
    }

    private var allAvailableColumnNames: [String] {
        columnDrafts
            .filter { !$0.markedForDrop && !$0.trimmedName.isEmpty }
            .map(\.trimmedName)
    }

    // MARK: - Staged Changes & Generated DDL Computation

    private struct StagedMutationPlan {
        var changeCount: Int = 0
        var ddlStatements: [String] = []
        var indexRequests: [JDBCManageIndexOrFKRequest] = []
        var fkRequests: [JDBCManageIndexOrFKRequest] = []
        var hasInvalidDraft: Bool = false

        var allPreviewLines: [String] {
            ddlStatements
        }
    }

    private func computeExistingTablePlan(_ structure: JDBCTableStructure) -> StagedMutationPlan {
        var plan = StagedMutationPlan()

        // 1) Dropped foreign keys & indexes first
        for fk in fkDrafts where !fk.isNew && fk.markedForDrop {
            if let orig = fk.original {
                plan.changeCount += 1
                let rel = DatabaseAdminSQL.qualifiedRelation(database: document.database, schema: structure.schema, name: structure.table, engine: engine)
                let qFK = DatabaseAdminSQL.quoteIdent(orig.name, engine: engine)
                let dropSQL = (engine == .mysql || engine == .mariadb)
                    ? "ALTER TABLE \(rel) DROP FOREIGN KEY \(qFK)"
                    : "ALTER TABLE \(rel) DROP CONSTRAINT \(qFK)"
                plan.ddlStatements.append(dropSQL)
                plan.fkRequests.append(JDBCManageIndexOrFKRequest(
                    schema: structure.schema,
                    table: structure.table,
                    action: .dropForeignKey,
                    apply: true,
                    foreignKey: JDBCManageForeignKeySpec(
                        name: orig.name,
                        columns: orig.columns,
                        refSchema: orig.refSchema,
                        refTable: orig.refTable,
                        refColumns: orig.refColumns
                    )
                ))
            }
        }

        for idx in indexDrafts where !idx.isNew && idx.markedForDrop && !idx.primary {
            if let orig = idx.original {
                plan.changeCount += 1
                plan.ddlStatements.append(DatabaseStructureColumnEditSheet.buildDropIndexPreview(
                    engine: engine,
                    database: document.database,
                    schema: structure.schema,
                    table: structure.table,
                    indexName: orig.name
                ))
                plan.indexRequests.append(JDBCManageIndexOrFKRequest(
                    schema: structure.schema,
                    table: structure.table,
                    action: .dropIndex,
                    apply: true,
                    index: JDBCManageIndexSpec(name: orig.name, unique: orig.unique, method: orig.method, columns: orig.columns)
                ))
            }
        }

        // 2) Column drops, modifications, and additions
        var pureColDDL: [String] = []
        for col in columnDrafts {
            if !col.isNew && col.markedForDrop, let orig = col.original {
                plan.changeCount += 1
                let sql = DatabaseStructureColumnEditSheet.buildDropColumnStatement(
                    engine: engine,
                    database: document.database,
                    schema: structure.schema,
                    table: structure.table,
                    column: orig.name
                )
                pureColDDL.append(sql)
            } else if !col.isNew, let orig = col.original, col.hasModifications {
                plan.changeCount += 1
                let stmts = DatabaseStructureColumnEditSheet.buildAlterColumnStatements(
                    engine: engine,
                    database: document.database,
                    schema: structure.schema,
                    table: structure.table,
                    original: orig,
                    newName: col.trimmedName,
                    newType: col.trimmedType,
                    newNullable: col.nullable,
                    newAutoIncrement: col.isAutoIncrement,
                    newDefault: col.trimmedDefault,
                    newComment: col.trimmedComment
                )
                if stmts.isEmpty {
                    plan.hasInvalidDraft = true
                } else {
                    pureColDDL.append(contentsOf: stmts)
                }
            } else if col.isNew && !col.isBlankUntouchedNewRow {
                plan.changeCount += 1
                let stmts = DatabaseStructureColumnEditSheet.buildAddColumnStatements(
                    engine: engine,
                    database: document.database,
                    schema: structure.schema,
                    table: structure.table,
                    draft: col
                )
                if stmts.isEmpty {
                    plan.hasInvalidDraft = true
                } else {
                    pureColDDL.append(contentsOf: stmts)
                }
            }
        }

        // 3) New indexes & new foreign keys
        var postPreviewDDL: [String] = []
        for idx in indexDrafts where idx.isNew && !idx.markedForDrop {
            if idx.trimmedName.isEmpty && idx.columns.isEmpty { continue }
            plan.changeCount += 1
            if let sql = DatabaseStructureColumnEditSheet.buildCreateIndexPreview(
                engine: engine,
                database: document.database,
                schema: structure.schema,
                table: structure.table,
                index: idx
            ) {
                postPreviewDDL.append(sql)
                plan.indexRequests.append(JDBCManageIndexOrFKRequest(
                    schema: structure.schema,
                    table: structure.table,
                    action: .createIndex,
                    apply: true,
                    index: JDBCManageIndexSpec(
                        name: idx.trimmedName,
                        unique: idx.unique,
                        method: idx.method.trimmingCharacters(in: .whitespacesAndNewlines),
                        columns: idx.columns
                    )
                ))
            } else {
                plan.hasInvalidDraft = true
            }
        }

        for fk in fkDrafts where fk.isNew && !fk.markedForDrop {
            if fk.trimmedName.isEmpty && fk.trimmedRefTable.isEmpty { continue }
            plan.changeCount += 1
            if fk.isValidNew {
                let rel = DatabaseAdminSQL.qualifiedRelation(database: document.database, schema: structure.schema, name: structure.table, engine: engine)
                let refRel = DatabaseAdminSQL.qualifiedRelation(database: document.database, schema: fk.refSchema, name: fk.trimmedRefTable, engine: engine)
                let qName = DatabaseAdminSQL.quoteIdent(fk.trimmedName, engine: engine)
                let qSrc = DatabaseAdminSQL.quoteIdent(fk.sourceColumn, engine: engine)
                let qRef = DatabaseAdminSQL.quoteIdent(fk.trimmedRefColumn, engine: engine)
                postPreviewDDL.append("ALTER TABLE \(rel) ADD CONSTRAINT \(qName) FOREIGN KEY (\(qSrc)) REFERENCES \(refRel) (\(qRef)) ON DELETE \(fk.onDelete) ON UPDATE \(fk.onUpdate)")
                plan.fkRequests.append(JDBCManageIndexOrFKRequest(
                    schema: structure.schema,
                    table: structure.table,
                    action: .createForeignKey,
                    apply: true,
                    foreignKey: JDBCManageForeignKeySpec(
                        name: fk.trimmedName,
                        columns: [fk.sourceColumn],
                        refSchema: fk.refSchema.trimmingCharacters(in: .whitespacesAndNewlines),
                        refTable: fk.trimmedRefTable,
                        refColumns: [fk.trimmedRefColumn],
                        onUpdate: fk.onUpdate,
                        onDelete: fk.onDelete
                    )
                ))
            } else {
                plan.hasInvalidDraft = true
            }
        }

        // Store pure column DDL separately via tag or keep ordered execution in `applyExistingTablePlan`
        plan.ddlStatements.append(contentsOf: pureColDDL)
        plan.ddlStatements.append(contentsOf: postPreviewDDL)
        return plan
    }

    private var createTableStatements: [String]? {
        guard structureDoc.isNewTable else { return nil }
        return DatabaseStructureColumnEditSheet.buildCreateTableStatements(
            engine: engine,
            database: document.database,
            schema: newTableSchema,
            tableName: newTableName,
            tableComment: newTableComment,
            columns: columnDrafts,
            indexes: indexDrafts
        )
    }

    // MARK: - Body

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            DatabaseRule()

            if structureDoc.isNewTable {
                newTableHeaderBar
                DatabaseRule()
                newTableContent
            } else if let structure = structureDoc.structure {
                let plan = computeExistingTablePlan(structure)
                if plan.changeCount > 0 {
                    stagedChangesBar(plan: plan, structure: structure)
                    DatabaseRule()
                }
                if let inlineError {
                    inlineErrorBanner(inlineError)
                    DatabaseRule()
                }
                switch activeTab {
                case .columns:
                    columnsPane
                case .indexes:
                    indexesPane
                case .foreignKeys:
                    foreignKeysPane(structure)
                case .ddl:
                    ddlPane(overrideText: nil)
                }
            } else {
                Text(session.operation != nil ? "正在读取表结构…" : "未能读取表结构，可点击右上角刷新重试。")
                    .font(.system(size: 12))
                    .foregroundStyle(PanelPalette.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(PanelPalette.listing)
        .onAppear {
            syncStateFromDocument()
        }
        .onChange(of: structureDoc.structure) { _, _ in
            syncStateFromDocument()
        }
        .onChange(of: structureDoc.pendingAppendColumnNonce) { _, nonce in
            if let nonce, nonce != lastHandledAppendNonce {
                lastHandledAppendNonce = nonce
                activeTab = .columns
                appendInlineColumnDraft()
            }
        }
    }

    private func syncStateFromDocument() {
        if structureDoc.isNewTable {
            guard !initializedNewTable else { return }
            initializedNewTable = true
            newTableSchema = DatabaseAdminSQL.defaultSchema(for: engine, fallbackDatabase: document.database)
            columnDrafts = DatabaseStructureColumnEditSheet.defaultStarterColumns(for: engine)
            indexDrafts = []
            fkDrafts = []
            return
        }
        if let st = structureDoc.structure, loadedStructureSignature != st {
            loadedStructureSignature = st
            columnDrafts = st.columns.map(StructureColumnDraft.init(from:))
            indexDrafts = st.indexes.map(StructureIndexDraft.init(from:))
            fkDrafts = st.foreignKeys.map(StructureForeignKeyDraft.init(from:))
            focusedCell = nil
            cellSnapshotBeforeFocus = nil
            focusedIndexID = nil
            focusedFKID = nil
            inlineError = nil
        }
        if let nonce = structureDoc.pendingAppendColumnNonce, nonce != lastHandledAppendNonce {
            lastHandledAppendNonce = nonce
            activeTab = .columns
            appendInlineColumnDraft()
        }
    }

    // MARK: - Toolbar & New Table Metadata Strip

    private var toolbar: some View {
        let colCount = columnDrafts.filter { !$0.markedForDrop && !$0.isBlankUntouchedNewRow }.count
        let idxCount = indexDrafts.filter { !$0.markedForDrop }.count
        let fkCount = fkDrafts.filter { !$0.markedForDrop }.count
        let titleText: String = if structureDoc.isNewTable {
            newTableName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? WorkbenchLocalization.string("新建数据表", locale: locale)
                : newTableName.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            structureDoc.object.schema.isEmpty ? structureDoc.object.name : "\(structureDoc.object.schema).\(structureDoc.object.name)"
        }

        return HStack(spacing: 8) {
            Image(systemName: structureDoc.isNewTable ? "plus.rectangle.on.rectangle" : "slider.horizontal.3")
                .foregroundStyle(PanelPalette.accent)
            Text(verbatim: titleText)
                .fontWeight(.semibold)
                .lineLimit(1)
            DatabaseRule().frame(width: 1, height: 14)

            tabButton("字段 (\(colCount))", tab: .columns)
            tabButton("索引 (\(idxCount))", tab: .indexes)
            if !structureDoc.isNewTable {
                tabButton("外键 (\(fkCount))", tab: .foreignKeys)
            }
            tabButton("DDL", tab: .ddl)

            Spacer()

            if activeTab == .columns {
                WorkbenchAction("新增字段", systemImage: "plus", primary: true, compact: true) {
                    appendInlineColumnDraft()
                }
                .disabled(!canMutate || (!structureDoc.isNewTable && structureDoc.structure == nil))
            } else if activeTab == .indexes {
                WorkbenchAction("新增索引", systemImage: "plus", primary: true, compact: true) {
                    appendInlineIndexDraft()
                }
                .disabled(!canMutate || (!structureDoc.isNewTable && structureDoc.structure == nil))
            } else if activeTab == .foreignKeys && !structureDoc.isNewTable {
                WorkbenchAction("新增外键", systemImage: "plus", primary: true, compact: true) {
                    appendInlineForeignKeyDraft()
                }
                .disabled(!canMutate || structureDoc.structure == nil || engine == .sqlite)
            } else if activeTab == .ddl {
                let effectiveDDL = structureDoc.isNewTable
                    ? (createTableStatements?.map { $0 + ";" }.joined(separator: "\n") ?? "")
                    : (structureDoc.ddlText ?? "")
                WorkbenchAction("复制 DDL", compact: true) {
                    if !effectiveDDL.isEmpty {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(effectiveDDL, forType: .string)
                    }
                }
                .disabled(effectiveDDL.isEmpty)
                WorkbenchAction("在查询页打开", compact: true) {
                    if !effectiveDDL.isEmpty {
                        session.openSQLInQueryTab(effectiveDDL, title: nil, in: document.database, createNew: true)
                    }
                }
                .disabled(effectiveDDL.isEmpty)
            }

            if !structureDoc.isNewTable {
                DatabaseIconButton("arrow.clockwise", "刷新表结构") {
                    loadedStructureSignature = nil
                    session.reloadStructureDocument(document.id)
                }
                .disabled(session.operation != nil || working)
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10)
        .frame(height: 35)
        .background(PanelPalette.surface)
    }

    private var newTableHeaderBar: some View {
        HStack(spacing: 10) {
            if usesSchemaField {
                HStack(spacing: 5) {
                    Text("Schema").font(.system(size: 11, weight: .medium)).foregroundStyle(PanelPalette.muted)
                    WorkbenchField(
                        label: WorkbenchLocalization.string("模式", locale: locale),
                        text: $newTableSchema,
                        placeholder: "public"
                    )
                    .frame(width: 110)
                }
            }
            HStack(spacing: 5) {
                Text("表名").font(.system(size: 11, weight: .semibold)).foregroundStyle(PanelPalette.ink)
                WorkbenchField(
                    label: WorkbenchLocalization.string("表名", locale: locale),
                    text: $newTableName,
                    placeholder: WorkbenchLocalization.string("输入新表名称，如 user_orders", locale: locale),
                    autofocus: true
                )
                .frame(width: 220)
            }
            if engine != .sqlite && engine != .sqlServer {
                HStack(spacing: 5) {
                    Text("表注释").font(.system(size: 11, weight: .medium)).foregroundStyle(PanelPalette.muted)
                    WorkbenchField(
                        label: WorkbenchLocalization.string("表注释", locale: locale),
                        text: $newTableComment,
                        placeholder: WorkbenchLocalization.string("选填表用途说明", locale: locale)
                    )
                    .frame(maxWidth: 280)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(PanelPalette.surface.opacity(0.85))
    }

    @ViewBuilder
    private var newTableContent: some View {
        let stmts = createTableStatements
        VStack(spacing: 0) {
            createTableCommitBar(statements: stmts)
            DatabaseRule()
            if let inlineError {
                inlineErrorBanner(inlineError)
                DatabaseRule()
            }
            switch activeTab {
            case .columns:
                columnsPane
            case .indexes:
                indexesPane
            case .foreignKeys, .ddl:
                ddlPane(overrideText: stmts?.map { $0 + ";" }.joined(separator: "\n") ?? "-- 请先填写有效表名与至少 1 个字段")
            }
        }
    }

    // MARK: - Staged DDL Commit Bars

    private func stagedChangesBar(plan: StagedMutationPlan, structure: JDBCTableStructure) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.accent)
                Text("已暂存 \(plan.changeCount) 项结构变更")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PanelPalette.ink)
                if plan.hasInvalidDraft {
                    Text("（存在未填完整或格式无效的字段/索引草稿）")
                        .font(.system(size: 11))
                        .foregroundStyle(PanelPalette.warning)
                }
                Spacer(minLength: 8)

                WorkbenchAction(working ? "正在保存…" : "保存修改 (⌘S)", systemImage: "checkmark", primary: true, compact: true, shortcut: KeyboardShortcut("s", modifiers: .command)) {
                    focusedCell = nil
                    applyExistingTablePlan(plan: plan, structure: structure)
                }
                .disabled(!canMutate || plan.hasInvalidDraft || plan.allPreviewLines.isEmpty)

                WorkbenchAction(showDDLPreview ? "收起 DDL" : "预览 DDL", systemImage: "doc.text.magnifyingglass", compact: true) {
                    showDDLPreview.toggle()
                }

                WorkbenchAction("放弃修改", systemImage: "arrow.uturn.backward", compact: true) {
                    discardAllDrafts()
                }
                .disabled(working)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(PanelPalette.selected.opacity(0.75))

            if showDDLPreview {
                DatabaseRule()
                ddlPreviewBox(lines: plan.allPreviewLines)
            }
        }
    }

    private func createTableCommitBar(statements: [String]?) -> some View {
        let validColCount = columnDrafts.filter { !$0.markedForDrop && !$0.isBlankUntouchedNewRow }.count
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "tablecells.badge.ellipsis")
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.accent)
                Text("新建表草稿 · \(validColCount) 个字段")
                    .font(.system(size: 11.5, weight: .semibold))
                if statements == nil {
                    Text("（请填写有效表名与字段定义）")
                        .font(.system(size: 11))
                        .foregroundStyle(PanelPalette.muted)
                }
                Spacer(minLength: 8)

                WorkbenchAction(working ? "正在建表…" : "创建数据表 (⌘S)", systemImage: "checkmark", primary: true, compact: true, shortcut: KeyboardShortcut("s", modifiers: .command)) {
                    focusedCell = nil
                    executeCreateNewTable()
                }
                .disabled(!canMutate || statements == nil)

                WorkbenchAction(showDDLPreview ? "收起 DDL" : "预览 DDL", systemImage: "doc.text.magnifyingglass", compact: true) {
                    showDDLPreview.toggle()
                }

                WorkbenchAction("重置", systemImage: "arrow.uturn.backward", compact: true) {
                    newTableName = ""
                    newTableComment = ""
                    columnDrafts = DatabaseStructureColumnEditSheet.defaultStarterColumns(for: engine)
                    indexDrafts = []
                    inlineError = nil
                }
                .disabled(working)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(PanelPalette.selected.opacity(0.6))

            if showDDLPreview {
                DatabaseRule()
                ddlPreviewBox(lines: statements ?? ["-- 请先填写有效的表名与字段名"])
            }
        }
    }

    private func ddlPreviewBox(lines: [String]) -> some View {
        let sqlText = lines.map { $0.hasSuffix(";") || $0.hasPrefix("--") ? $0 : $0 + ";" }.joined(separator: "\n")
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("即将执行的 DDL 语句").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(PanelPalette.muted)
                Spacer()
                WorkbenchAction("复制 SQL", compact: true) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(sqlText, forType: .string)
                }
            }
            ScrollView([.vertical, .horizontal]) {
                Text(verbatim: sqlText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(PanelPalette.accent)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 110)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(PanelPalette.listing)
    }

    private func inlineErrorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(PanelPalette.error)
            Text(verbatim: message)
                .font(.system(size: 11.5))
                .foregroundStyle(PanelPalette.ink)
                .textSelection(.enabled)
                .lineLimit(3)
            Spacer()
            DatabaseIconButton("xmark", "关闭错误提示") { inlineError = nil }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(PanelPalette.error.opacity(0.14))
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

    // MARK: - 1. Columns Inline Grid Pane (`LazyVStack` + Isolated `Equatable` Rows)

    private var columnsPane: some View {
        let typeChoices = DatabaseAdminSQL.commonTypes(for: engine)
        let activeRowCount = columnDrafts.filter { !$0.markedForDrop }.count
        return ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        ForEach(Array(columnDrafts.enumerated()), id: \.element.id) { idx, draft in
                            StructureColumnRowView(
                                index: idx,
                                draft: draft,
                                isNewTable: structureDoc.isNewTable,
                                engine: engine,
                                canMutate: canMutate,
                                canMarkDrop: activeRowCount > 1 && (structureDoc.isNewTable || draft.isNew || !draft.isPrimaryKey),
                                activeField: focusedCell?.rowID == draft.id ? focusedCell?.field : nil,
                                typeChoices: typeChoices,
                                onActivateField: { field in
                                    activateColumnField(rowID: draft.id, field: field)
                                },
                                onUpdateDraft: { updated in
                                    if let pos = columnDrafts.firstIndex(where: { $0.id == draft.id }) {
                                        columnDrafts[pos] = updated
                                    }
                                },
                                onRemoveNewRow: {
                                    if focusedCell?.rowID == draft.id { focusedCell = nil }
                                    columnDrafts.removeAll { $0.id == draft.id }
                                },
                                onConfirmCell: {
                                    cellSnapshotBeforeFocus = nil
                                    focusedCell = nil
                                },
                                onCancelCell: {
                                    cancelActiveCellEdit(rowID: draft.id)
                                },
                                onTabFromCell: { field, reverse in
                                    stepColumnTab(fromRowID: draft.id, field: field, reverse: reverse)
                                }
                            )
                            .equatable()
                            .id(draft.id)
                        }

                        if canMutate {
                            Button {
                                appendInlineColumnDraft()
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "plus")
                                        .font(.system(size: 10, weight: .bold))
                                    Text("点击或按新增字段直接在表尾插入一行")
                                        .font(.system(size: 11))
                                    Spacer()
                                }
                                .foregroundStyle(PanelPalette.muted)
                                .padding(.horizontal, 12)
                                .frame(height: 28)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    } header: {
                        columnsHeader
                    }
                }
            }
            .onChange(of: scrollTargetRowID) { _, target in
                if let target {
                    DispatchQueue.main.async {
                        scroll.scrollTo(target, anchor: .bottom)
                        scrollTargetRowID = nil
                    }
                }
            }
        }
    }

    private var columnsHeader: some View {
        HStack(spacing: 8) {
            Text("#").frame(width: 38, alignment: .leading)
            Text("字段名").frame(width: 164, alignment: .leading)
            Text("类型").frame(width: 164, alignment: .leading)
            Text("键 / 属性").frame(width: 96, alignment: .leading)
            Text("可空").frame(width: 54, alignment: .leading)
            Text("默认值").frame(width: 144, alignment: .leading)
            Text("注释").frame(maxWidth: .infinity, alignment: .leading)
            if canMutate {
                Text("操作").frame(width: 58, alignment: .trailing)
            }
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(PanelPalette.muted)
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(PanelPalette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(PanelPalette.track).frame(height: 1)
        }
    }

    // MARK: - Column Focus & Keyboard Navigation (`Tab` / `Shift+Tab` / `Enter` / `Esc`)

    private func appendInlineColumnDraft() {
        guard canMutate else { return }
        let row = DatabaseStructureColumnEditSheet.defaultNewColumn(
            for: engine,
            suggestedIndex: columnDrafts.count + 1,
            autoName: false
        )
        columnDrafts.append(row)
        let focus = StructureCellFocus(rowID: row.id, field: .name)
        cellSnapshotBeforeFocus = (focus, row)
        focusedCell = focus
        scrollTargetRowID = row.id
    }

    private func activateColumnField(rowID: UUID, field: StructureColumnField) {
        guard canMutate, let pos = columnDrafts.firstIndex(where: { $0.id == rowID }) else { return }
        let draft = columnDrafts[pos]
        guard !draft.markedForDrop else { return }
        if !draft.isNew && engine == .sqlite && field != .name { return }
        if field == .comment && engine == .sqlServer { return }
        if field == .nullable && draft.isPrimaryKey { return }
        let nextFocus = StructureCellFocus(rowID: rowID, field: field)
        cellSnapshotBeforeFocus = (nextFocus, draft)
        focusedCell = nextFocus
    }

    private func cancelActiveCellEdit(rowID: UUID) {
        if let snap = cellSnapshotBeforeFocus, snap.focus.rowID == rowID,
           let pos = columnDrafts.firstIndex(where: { $0.id == rowID }) {
            if columnDrafts[pos].isBlankUntouchedNewRow && snap.draft.isBlankUntouchedNewRow {
                columnDrafts.remove(at: pos)
            } else {
                columnDrafts[pos] = snap.draft
            }
        } else if let pos = columnDrafts.firstIndex(where: { $0.id == rowID }),
                  columnDrafts[pos].isBlankUntouchedNewRow {
            columnDrafts.remove(at: pos)
        }
        cellSnapshotBeforeFocus = nil
        focusedCell = nil
    }

    private func stepColumnTab(fromRowID rowID: UUID, field: StructureColumnField, reverse: Bool) {
        guard let pos = columnDrafts.firstIndex(where: { $0.id == rowID }) else { return }
        let current = columnDrafts[pos]
        let skipNullable = current.isPrimaryKey || (!current.isNew && engine == .sqlite)
        let skipComment = engine == .sqlServer || (!current.isNew && engine == .sqlite)

        if !current.isNew && engine == .sqlite {
            // SQLite existing column only supports RENAME COLUMN
            moveTabToAdjacentRow(fromIndex: pos, reverse: reverse)
            return
        }

        if let nextField = field.next(reverse: reverse, skipNullable: skipNullable, skipComment: skipComment) {
            activateColumnField(rowID: rowID, field: nextField)
        } else {
            moveTabToAdjacentRow(fromIndex: pos, reverse: reverse)
        }
    }

    private func moveTabToAdjacentRow(fromIndex index: Int, reverse: Bool) {
        let step = reverse ? -1 : 1
        var cursor = index + step
        while columnDrafts.indices.contains(cursor) {
            let candidate = columnDrafts[cursor]
            if !candidate.markedForDrop {
                let skipComment = engine == .sqlServer || (!candidate.isNew && engine == .sqlite)
                let targetField: StructureColumnField = reverse
                    ? (skipComment ? .defaultValue : .comment)
                    : .name
                activateColumnField(rowID: candidate.id, field: targetField)
                return
            }
            cursor += step
        }
        focusedCell = nil
        cellSnapshotBeforeFocus = nil
    }

    // MARK: - 2. Indexes Inline Table Pane

    private func appendInlineIndexDraft() {
        guard canMutate else { return }
        let tbl = structureDoc.isNewTable
            ? (newTableName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "tbl" : newTableName.trimmingCharacters(in: .whitespacesAndNewlines))
            : structureDoc.object.name
        let firstCol = allAvailableColumnNames.first
        let draft = StructureIndexDraft(
            name: "idx_\(tbl)_\(indexDrafts.count + 1)",
            unique: false,
            method: "BTREE",
            columns: firstCol.map { [$0] } ?? []
        )
        indexDrafts.append(draft)
        focusedIndexID = draft.id
    }

    private var indexesPane: some View {
        let colNames = allAvailableColumnNames
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    if indexDrafts.isEmpty {
                        HStack {
                            Text("当前未定义二级索引。点击右上角「新增索引」直接在表格内插入可编辑行。")
                                .font(.system(size: 11.5))
                                .foregroundStyle(PanelPalette.muted)
                            Spacer()
                        }
                        .padding(16)
                    } else {
                        ForEach(Array(indexDrafts.enumerated()), id: \.element.id) { idx, item in
                            indexRow(idx: idx, item: item, availableColumns: colNames)
                        }
                    }
                } header: {
                    HStack(spacing: 10) {
                        Text("索引名称").frame(width: 190, alignment: .leading)
                        Text("类型").frame(width: 86, alignment: .leading)
                        Text("方法").frame(width: 82, alignment: .leading)
                        Text("包含字段（点击勾选按序组合）").frame(maxWidth: .infinity, alignment: .leading)
                        if canMutate {
                            Text("操作").frame(width: 56, alignment: .trailing)
                        }
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PanelPalette.muted)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(PanelPalette.surface)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(PanelPalette.track).frame(height: 1)
                    }
                }
            }
        }
    }

    private func indexRow(idx: Int, item: StructureIndexDraft, availableColumns: [String]) -> some View {
        let rowBg: Color = item.markedForDrop
            ? PanelPalette.error.opacity(0.10)
            : (item.isNew ? PanelPalette.good.opacity(0.10) : (idx.isMultiple(of: 2) ? PanelPalette.listing : PanelPalette.surface))
        return HStack(spacing: 10) {
            // Index Name
            HStack(spacing: 5) {
                if item.isNew {
                    badge("NEW", color: PanelPalette.good)
                } else if item.markedForDrop {
                    badge("DEL", color: PanelPalette.error)
                } else if item.primary {
                    Image(systemName: "key.fill").font(.system(size: 9.5)).foregroundStyle(PanelPalette.warning)
                }
                if item.isNew && canMutate {
                    if focusedIndexID == item.id {
                        StructureInlineTextField(
                            text: Binding(
                                get: { item.name },
                                set: { val in updateIndex(item.id) { $0.name = val } }
                            ),
                            placeholder: "idx_name",
                            monospaced: true,
                            fontWeight: .medium,
                            textColor: PanelPalette.Native.ink,
                            editable: true,
                            onConfirm: { focusedIndexID = nil },
                            onCancel: {
                                if item.columns.isEmpty && item.trimmedName.isEmpty {
                                    indexDrafts.removeAll { $0.id == item.id }
                                }
                                focusedIndexID = nil
                            },
                            onTab: { _ in focusedIndexID = nil }
                        )
                        .padding(.horizontal, 5)
                        .frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22)
                        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 3))
                        .overlay { RoundedRectangle(cornerRadius: 3).strokeBorder(PanelPalette.accent, lineWidth: 1.2) }
                    } else {
                        Text(verbatim: item.trimmedName.isEmpty ? "点击输入索引名" : item.name)
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(item.trimmedName.isEmpty ? PanelPalette.muted : PanelPalette.ink)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .onTapGesture { focusedIndexID = item.id }
                    }
                } else {
                    Text(verbatim: item.name)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .strikethrough(item.markedForDrop)
                        .foregroundStyle(item.markedForDrop ? PanelPalette.muted : PanelPalette.ink)
                        .lineLimit(1)
                }
            }
            .frame(width: 190, alignment: .leading)

            // Type (PRIMARY / UNIQUE / NORMAL toggle)
            Group {
                if item.primary {
                    badge("PRIMARY", color: PanelPalette.warning)
                } else if item.isNew && canMutate {
                    Button {
                        updateIndex(item.id) { $0.unique.toggle() }
                    } label: {
                        badge(item.unique ? "UNIQUE" : "NORMAL", color: item.unique ? PanelPalette.good : PanelPalette.muted)
                    }
                    .buttonStyle(.plain)
                    .help("点击切换唯一索引 (UNIQUE) / 普通索引")
                } else {
                    badge(item.unique ? "UNIQUE" : "NORMAL", color: item.unique ? PanelPalette.good : PanelPalette.muted)
                }
            }
            .frame(width: 86, alignment: .leading)

            // Method
            Group {
                if item.isNew && canMutate {
                    WorkbenchMenuButton(label: WorkbenchLocalization.string("索引方法", locale: locale), items: {
                        ["BTREE", "HASH"].map { m in
                            WorkbenchPopupItem(m, checked: item.method.uppercased() == m) {
                                updateIndex(item.id) { $0.method = m }
                            }
                        }
                    }) {
                        HStack(spacing: 3) {
                            Text(verbatim: item.method.isEmpty ? "BTREE" : item.method.uppercased())
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                        }
                        .foregroundStyle(PanelPalette.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(PanelPalette.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(verbatim: item.method.isEmpty ? "BTREE" : item.method.uppercased())
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted)
                }
            }
            .frame(width: 82, alignment: .leading)

            // Columns
            if item.isNew && canMutate {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(availableColumns, id: \.self) { colName in
                            let pos = item.columns.firstIndex(of: colName)
                            Button {
                                updateIndex(item.id) { draft in
                                    if let p = draft.columns.firstIndex(of: colName) {
                                        draft.columns.remove(at: p)
                                    } else {
                                        draft.columns.append(colName)
                                    }
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: pos != nil ? "checkmark.square.fill" : "square")
                                        .font(.system(size: 9.5))
                                    Text(verbatim: colName)
                                        .font(.system(size: 10.5, design: .monospaced))
                                    if let pos {
                                        Text(verbatim: "#\(pos + 1)")
                                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    }
                                }
                                .foregroundStyle(pos != nil ? PanelPalette.accent : PanelPalette.muted)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2.5)
                                .background(
                                    pos != nil ? PanelPalette.selected : PanelPalette.surface,
                                    in: RoundedRectangle(cornerRadius: 4)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(verbatim: "(" + item.columns.joined(separator: ", ") + ")")
                    .font(.system(size: 11, design: .monospaced))
                    .strikethrough(item.markedForDrop)
                    .foregroundStyle(PanelPalette.muted)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if canMutate {
                HStack(spacing: 3) {
                    if item.isNew {
                        DatabaseIconButton("xmark", "移除索引草稿") {
                            indexDrafts.removeAll { $0.id == item.id }
                        }
                    } else if !item.primary {
                        if item.markedForDrop {
                            DatabaseIconButton("arrow.uturn.backward", "撤销删除索引") {
                                updateIndex(item.id) { $0.markedForDrop = false }
                            }
                        } else {
                            DatabaseIconButton("trash", "标记删除索引") {
                                updateIndex(item.id) { $0.markedForDrop = true }
                            }
                        }
                    }
                }
                .frame(width: 56, alignment: .trailing)
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 32)
        .background(rowBg)
        .overlay(alignment: .bottom) {
            Rectangle().fill(PanelPalette.track.opacity(0.6)).frame(height: 0.5)
        }
    }

    private func updateIndex(_ id: UUID, mutate: (inout StructureIndexDraft) -> Void) {
        guard let pos = indexDrafts.firstIndex(where: { $0.id == id }) else { return }
        mutate(&indexDrafts[pos])
    }

    // MARK: - 3. Foreign Keys Inline Table Pane

    private func appendInlineForeignKeyDraft() {
        guard canMutate, let structure = structureDoc.structure else { return }
        let candidateTables = (session.branches[document.database]?.items ?? []).filter { !$0.isView }.map(\.name)
        let draft = StructureForeignKeyDraft(
            name: "fk_\(structure.table)_\(fkDrafts.count + 1)",
            sourceColumn: allAvailableColumnNames.first ?? "",
            refSchema: structure.schema,
            refTable: candidateTables.first ?? "",
            refColumn: "id"
        )
        fkDrafts.append(draft)
        focusedFKID = draft.id
    }

    private func foreignKeysPane(_ structure: JDBCTableStructure) -> some View {
        let candidateTables = (session.branches[document.database]?.items ?? []).filter { !$0.isView }.map(\.name)
        let fkActions = ["NO ACTION", "RESTRICT", "CASCADE", "SET NULL"]
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    if fkDrafts.isEmpty {
                        HStack {
                            Text("当前表未声明外键约束。点击右上角「新增外键」直接在表格内插入可编辑行。")
                                .font(.system(size: 11.5))
                                .foregroundStyle(PanelPalette.muted)
                            Spacer()
                        }
                        .padding(16)
                    } else {
                        ForEach(Array(fkDrafts.enumerated()), id: \.element.id) { idx, fk in
                            foreignKeyRow(idx: idx, fk: fk, candidateTables: candidateTables, actions: fkActions)
                        }
                    }
                } header: {
                    HStack(spacing: 8) {
                        Text("外键名称").frame(width: 170, alignment: .leading)
                        Text("源字段").frame(width: 130, alignment: .leading)
                        Text("关联父表 · 主键列").frame(maxWidth: .infinity, alignment: .leading)
                        Text("ON DELETE / UPDATE").frame(width: 196, alignment: .leading)
                        Text("操作").frame(width: 84, alignment: .trailing)
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PanelPalette.muted)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(PanelPalette.surface)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(PanelPalette.track).frame(height: 1)
                    }
                }
            }
        }
    }

    private func foreignKeyRow(idx: Int, fk: StructureForeignKeyDraft, candidateTables: [String], actions: [String]) -> some View {
        let rowBg: Color = fk.markedForDrop
            ? PanelPalette.error.opacity(0.10)
            : (fk.isNew ? PanelPalette.good.opacity(0.10) : (idx.isMultiple(of: 2) ? PanelPalette.listing : PanelPalette.surface))
        return HStack(spacing: 8) {
            HStack(spacing: 4) {
                if fk.isNew { badge("NEW", color: PanelPalette.good) }
                else if fk.markedForDrop { badge("DEL", color: PanelPalette.error) }
                if fk.isNew && canMutate {
                    WorkbenchField(label: WorkbenchLocalization.string("外键名", locale: locale), text: Binding(
                        get: { fk.name },
                        set: { val in updateFK(fk.id) { $0.name = val } }
                    ), placeholder: "fk_name")
                } else {
                    Text(verbatim: fk.name)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .strikethrough(fk.markedForDrop)
                        .lineLimit(1)
                }
            }
            .frame(width: 170, alignment: .leading)

            Group {
                if fk.isNew && canMutate {
                    WorkbenchDropdown(
                        WorkbenchLocalization.string("源字段", locale: locale),
                        selection: Binding(
                            get: { fk.sourceColumn },
                            set: { val in updateFK(fk.id) { $0.sourceColumn = val } }
                        ),
                        choices: allAvailableColumnNames.map { ($0, $0) }
                    )
                } else {
                    Text(verbatim: fk.original?.columns.joined(separator: ", ") ?? fk.sourceColumn)
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(1)
                }
            }
            .frame(width: 130, alignment: .leading)

            Group {
                if fk.isNew && canMutate {
                    HStack(spacing: 4) {
                        if candidateTables.isEmpty {
                            WorkbenchField(label: WorkbenchLocalization.string("父表", locale: locale), text: Binding(
                                get: { fk.refTable },
                                set: { val in updateFK(fk.id) { $0.refTable = val } }
                            ), placeholder: "parent_table")
                        } else {
                            WorkbenchDropdown(
                                WorkbenchLocalization.string("父表", locale: locale),
                                selection: Binding(
                                    get: { fk.refTable },
                                    set: { val in updateFK(fk.id) { $0.refTable = val } }
                                ),
                                choices: candidateTables.map { ($0, $0) }
                            )
                        }
                        Text(verbatim: ".").font(.system(size: 11, weight: .bold, design: .monospaced))
                        WorkbenchField(label: WorkbenchLocalization.string("父表列", locale: locale), text: Binding(
                            get: { fk.refColumn },
                            set: { val in updateFK(fk.id) { $0.refColumn = val } }
                        ), placeholder: "id")
                        .frame(width: 90)
                    }
                } else {
                    let refTarget = fk.refSchema.isEmpty ? fk.refTable : "\(fk.refSchema).\(fk.refTable)"
                    let refCols = fk.original?.refColumns.joined(separator: ", ") ?? fk.refColumn
                    Text(verbatim: "\(refTarget) (\(refCols))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PanelPalette.accent)
                        .strikethrough(fk.markedForDrop)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Group {
                if fk.isNew && canMutate {
                    HStack(spacing: 4) {
                        WorkbenchDropdown("DELETE", selection: Binding(
                            get: { fk.onDelete },
                            set: { val in updateFK(fk.id) { $0.onDelete = val } }
                        ), choices: actions.map { ($0, $0) })
                        WorkbenchDropdown("UPDATE", selection: Binding(
                            get: { fk.onUpdate },
                            set: { val in updateFK(fk.id) { $0.onUpdate = val } }
                        ), choices: actions.map { ($0, $0) })
                    }
                } else {
                    Text(verbatim: "DEL \(fk.onDelete) · UPD \(fk.onUpdate)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted)
                        .lineLimit(1)
                }
            }
            .frame(width: 196, alignment: .leading)

            HStack(spacing: 3) {
                if !fk.isNew && !fk.markedForDrop {
                    DatabaseIconButton("arrow.up.right.square", "打开关联父表") {
                        session.jumpToForeignKeyParent(
                            database: document.database,
                            refSchema: fk.refSchema,
                            refTable: fk.refTable,
                            filterPairs: []
                        )
                    }
                }
                if canMutate && engine != .sqlite {
                    if fk.isNew {
                        DatabaseIconButton("xmark", "移除外键草稿") {
                            fkDrafts.removeAll { $0.id == fk.id }
                        }
                    } else if fk.markedForDrop {
                        DatabaseIconButton("arrow.uturn.backward", "撤销删除外键") {
                            updateFK(fk.id) { $0.markedForDrop = false }
                        }
                    } else {
                        DatabaseIconButton("trash", "标记删除外键") {
                            updateFK(fk.id) { $0.markedForDrop = true }
                        }
                    }
                }
            }
            .frame(width: 84, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 32)
        .background(rowBg)
        .overlay(alignment: .bottom) {
            Rectangle().fill(PanelPalette.track.opacity(0.6)).frame(height: 0.5)
        }
    }

    private func updateFK(_ id: UUID, mutate: (inout StructureForeignKeyDraft) -> Void) {
        guard let pos = fkDrafts.firstIndex(where: { $0.id == id }) else { return }
        mutate(&fkDrafts[pos])
    }

    private func ddlPane(overrideText: String?) -> some View {
        ScrollView([.vertical, .horizontal]) {
            Text(verbatim: overrideText ?? structureDoc.ddlText ?? "-- DDL unavailable")
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(PanelPalette.ink)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
        }
    }

    // MARK: - Execution & Discard

    private func discardAllDrafts() {
        focusedCell = nil
        cellSnapshotBeforeFocus = nil
        focusedIndexID = nil
        focusedFKID = nil
        inlineError = nil
        if let st = structureDoc.structure {
            columnDrafts = st.columns.map(StructureColumnDraft.init(from:))
            indexDrafts = st.indexes.map(StructureIndexDraft.init(from:))
            fkDrafts = st.foreignKeys.map(StructureForeignKeyDraft.init(from:))
        }
    }

    private func applyExistingTablePlan(plan: StagedMutationPlan, structure: JDBCTableStructure) {
        guard !plan.allPreviewLines.isEmpty, !plan.hasInvalidDraft, session.checkWritableOrFail() else { return }
        let combinedSQL = plan.allPreviewLines.joined(separator: ";\n")
        guard session.confirmProdMutationIfNeeded(
            actionDescription: "ALTER TABLE \(structure.table) (\(plan.changeCount) changes)",
            sql: combinedSQL
        ) else { return }

        // Separate column-only statements from index/FK connector requests so each uses its native driver path
        var colStatements: [String] = []
        for col in columnDrafts {
            if !col.isNew && col.markedForDrop, let orig = col.original {
                colStatements.append(DatabaseStructureColumnEditSheet.buildDropColumnStatement(
                    engine: engine, database: document.database, schema: structure.schema, table: structure.table, column: orig.name
                ))
            } else if !col.isNew, let orig = col.original, col.hasModifications {
                colStatements.append(contentsOf: DatabaseStructureColumnEditSheet.buildAlterColumnStatements(
                    engine: engine, database: document.database, schema: structure.schema, table: structure.table,
                    original: orig, newName: col.trimmedName, newType: col.trimmedType, newNullable: col.nullable,
                    newAutoIncrement: col.isAutoIncrement, newDefault: col.trimmedDefault, newComment: col.trimmedComment
                ))
            } else if col.isNew && !col.isBlankUntouchedNewRow {
                colStatements.append(contentsOf: DatabaseStructureColumnEditSheet.buildAddColumnStatements(
                    engine: engine, database: document.database, schema: structure.schema, table: structure.table, draft: col
                ))
            }
        }

        let dropFKReqs = plan.fkRequests.filter { $0.action == JDBCManageIndexOrFKRequest.Action.dropForeignKey.rawValue }
        let dropIdxReqs = plan.indexRequests.filter { $0.action == JDBCManageIndexOrFKRequest.Action.dropIndex.rawValue }
        let createIdxReqs = plan.indexRequests.filter { $0.action == JDBCManageIndexOrFKRequest.Action.createIndex.rawValue }
        let createFKReqs = plan.fkRequests.filter { $0.action == JDBCManageIndexOrFKRequest.Action.createForeignKey.rawValue }

        working = true
        inlineError = nil
        Task { @MainActor in
            defer { working = false }
            do {
                let worker = try await session.openDedicatedWorker(for: document.database)
                defer { Task { await worker.close() } }

                for req in dropFKReqs { _ = try await worker.manageIndexOrFK(req) }
                for req in dropIdxReqs { _ = try await worker.manageIndexOrFK(req) }
                for sql in colStatements { _ = try await worker.executeQuery(sql) }
                for req in createIdxReqs { _ = try await worker.manageIndexOrFK(req) }
                for req in createFKReqs { _ = try await worker.manageIndexOrFK(req) }

                loadedStructureSignature = nil
                session.invalidateCompletion(in: document.database)
                session.invalidatePages(in: document.database)
                try await session.loadStructure(id: document.id, database: document.database, objectKey: structureDoc.object)
                session.notice = WorkbenchLocalization.string("已保存 \(plan.changeCount) 项表结构变更。")
            } catch {
                inlineError = (error as? JDBCError)?.workbenchDescription(locale: locale) ?? error.localizedDescription
            }
        }
    }

    private func executeCreateNewTable() {
        guard let statements = createTableStatements, session.checkWritableOrFail() else { return }
        let createdName = newTableName.trimmingCharacters(in: .whitespacesAndNewlines)
        let combinedSQL = statements.joined(separator: ";\n")
        guard session.confirmProdMutationIfNeeded(actionDescription: "CREATE TABLE \(createdName)", sql: combinedSQL) else { return }

        working = true
        inlineError = nil
        let docID = document.id
        let db = document.database
        Task { @MainActor in
            defer { working = false }
            do {
                try await session.executeTableDDL(in: db, statements: statements, openTableNamed: createdName)
                session.closeDocument(docID)
            } catch {
                inlineError = (error as? JDBCError)?.workbenchDescription(locale: locale) ?? error.localizedDescription
            }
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

// MARK: - Isolated Equatable Column Row Subview (Zero Parent Hover Re-renders)

private struct StructureColumnRowView: View, Equatable {
    @Environment(\.locale) private var locale
    let index: Int
    let draft: StructureColumnDraft
    let isNewTable: Bool
    let engine: JDBCEngine
    let canMutate: Bool
    let canMarkDrop: Bool
    let activeField: StructureColumnField?
    let typeChoices: [String]

    let onActivateField: (StructureColumnField) -> Void
    let onUpdateDraft: (StructureColumnDraft) -> Void
    let onRemoveNewRow: () -> Void
    let onConfirmCell: () -> Void
    let onCancelCell: () -> Void
    let onTabFromCell: (StructureColumnField, Bool) -> Void

    @State private var isHovered = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.index == rhs.index &&
            lhs.draft == rhs.draft &&
            lhs.isNewTable == rhs.isNewTable &&
            lhs.engine == rhs.engine &&
            lhs.canMutate == rhs.canMutate &&
            lhs.canMarkDrop == rhs.canMarkDrop &&
            lhs.activeField == rhs.activeField
    }

    private var sqliteExistingLocked: Bool {
        !isNewTable && !draft.isNew && engine == .sqlite
    }

    private var rowBackground: Color {
        if draft.markedForDrop { return PanelPalette.error.opacity(0.10) }
        if draft.isNew { return PanelPalette.good.opacity(0.09) }
        if draft.hasModifications { return PanelPalette.accent.opacity(0.08) }
        if isHovered { return PanelPalette.selected.opacity(0.35) }
        return index.isMultiple(of: 2) ? PanelPalette.listing : PanelPalette.surface
    }

    var body: some View {
        HStack(spacing: 8) {
            statusRailCell
            nameCell
            typeCell
            keyAttributesCell
            nullableCell
            defaultValueCell
            commentCell
            if canMutate {
                actionsCell
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(rowBackground)
        .overlay(alignment: .leading) {
            if draft.markedForDrop {
                Rectangle().fill(PanelPalette.error).frame(width: 2.5)
            } else if draft.isNew {
                Rectangle().fill(PanelPalette.good).frame(width: 2.5)
            } else if draft.hasModifications {
                Rectangle().fill(PanelPalette.accent).frame(width: 2.5)
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(PanelPalette.track.opacity(0.55)).frame(height: 0.5)
        }
        .onHover { isHovered = $0 }
    }

    private var statusRailCell: some View {
        Group {
            if draft.markedForDrop {
                pill("DEL", color: PanelPalette.error)
            } else if draft.isNew {
                pill("NEW", color: PanelPalette.good)
            } else if draft.hasModifications {
                pill("MOD", color: PanelPalette.accent)
            } else {
                Text(verbatim: "\(index + 1)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted)
            }
        }
        .frame(width: 38, alignment: .leading)
    }

    private var nameCell: some View {
        let isEditing = activeField == .name && canMutate && !draft.markedForDrop
        let modified = !draft.isNew && draft.isFieldModified(.name)
        return HStack(spacing: 5) {
            if draft.isPrimaryKey {
                Image(systemName: "key.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(PanelPalette.warning)
            }
            if isEditing {
                StructureInlineTextField(
                    text: Binding(
                        get: { draft.name },
                        set: { val in var next = draft; next.name = val; onUpdateDraft(next) }
                    ),
                    placeholder: "字段名称",
                    monospaced: true,
                    fontWeight: draft.isPrimaryKey ? .semibold : .regular,
                    textColor: PanelPalette.Native.ink,
                    editable: true,
                    onConfirm: onConfirmCell,
                    onCancel: onCancelCell,
                    onTab: { rev in onTabFromCell(.name, rev) }
                )
            } else {
                Text(verbatim: draft.trimmedName.isEmpty ? "输入字段名" : draft.name)
                    .font(.system(size: 11.5, weight: draft.isPrimaryKey ? .semibold : .regular, design: .monospaced))
                    .foregroundStyle(
                        draft.markedForDrop ? PanelPalette.muted :
                            (draft.trimmedName.isEmpty ? PanelPalette.muted : PanelPalette.ink)
                    )
                    .strikethrough(draft.markedForDrop)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 5)
        .frame(width: 164, height: 23, alignment: .leading)
        .background(cellBackground(editing: isEditing, modified: modified))
        .overlay { cellBorder(editing: isEditing, modified: modified) }
        .contentShape(Rectangle())
        .onTapGesture {
            if canMutate && !draft.markedForDrop { onActivateField(.name) }
        }
    }

    private var typeCell: some View {
        let isEditing = activeField == .dataType && canMutate && !draft.markedForDrop && !sqliteExistingLocked
        let modified = !draft.isNew && draft.isFieldModified(.dataType)
        return HStack(spacing: 2) {
            if isEditing {
                StructureInlineTextField(
                    text: Binding(
                        get: { draft.dataType },
                        set: { val in var next = draft; next.dataType = val; onUpdateDraft(next) }
                    ),
                    placeholder: "varchar(255)",
                    monospaced: true,
                    fontWeight: .regular,
                    textColor: PanelPalette.Native.accent,
                    editable: true,
                    onConfirm: onConfirmCell,
                    onCancel: onCancelCell,
                    onTab: { rev in onTabFromCell(.dataType, rev) }
                )
            } else {
                Text(verbatim: draft.trimmedType.isEmpty ? "选择类型" : draft.dataType)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(draft.markedForDrop ? PanelPalette.muted : PanelPalette.accent)
                    .strikethrough(draft.markedForDrop)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if canMutate && !draft.markedForDrop && !sqliteExistingLocked {
                            onActivateField(.dataType)
                        }
                    }
            }
            if canMutate && !draft.markedForDrop && !sqliteExistingLocked {
                WorkbenchMenuButton(label: WorkbenchLocalization.string("常用数据类型", locale: locale), items: {
                    typeChoices.map { t in
                        WorkbenchPopupItem(t, checked: draft.dataType.caseInsensitiveCompare(t) == .orderedSame) {
                            var next = draft
                            next.dataType = t
                            onUpdateDraft(next)
                        }
                    }
                }) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(PanelPalette.muted)
                        .frame(width: 18, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, 5)
        .padding(.trailing, 2)
        .frame(width: 164, height: 23, alignment: .leading)
        .background(cellBackground(editing: isEditing, modified: modified))
        .overlay { cellBorder(editing: isEditing, modified: modified) }
    }

    private var keyAttributesCell: some View {
        let canTogglePK = canMutate && !draft.markedForDrop && (isNewTable || draft.isNew)
        let canToggleAuto = canMutate && !draft.markedForDrop && engine != .clickHouse &&
            (isNewTable || draft.isNew || engine == .mysql || engine == .mariadb)
        return HStack(spacing: 4) {
            if canTogglePK {
                Button {
                    var next = draft
                    next.isPrimaryKey.toggle()
                    if next.isPrimaryKey { next.nullable = false }
                    onUpdateDraft(next)
                } label: {
                    toggleCapsule("PK", active: draft.isPrimaryKey, activeColor: PanelPalette.warning, showInactive: isNewTable || draft.isNew || isHovered)
                }
                .buttonStyle(.plain)
                .help("切换主键 (Primary Key)")
            } else if draft.isPrimaryKey {
                pill("PK", color: PanelPalette.warning)
            }

            if canToggleAuto {
                Button {
                    var next = draft
                    next.isAutoIncrement.toggle()
                    onUpdateDraft(next)
                } label: {
                    toggleCapsule("AUTO", active: draft.isAutoIncrement, activeColor: PanelPalette.accent, showInactive: isNewTable || draft.isNew || isHovered || draft.isPrimaryKey)
                }
                .buttonStyle(.plain)
                .help("切换自增 (Auto Increment)")
            } else if draft.isAutoIncrement {
                pill("AUTO", color: PanelPalette.accent)
            }
        }
        .frame(width: 96, alignment: .leading)
    }

    private var nullableCell: some View {
        let canToggle = canMutate && !draft.markedForDrop && !draft.isPrimaryKey && !sqliteExistingLocked
        let isFocused = activeField == .nullable && canToggle
        let modified = !draft.isNew && draft.isFieldModified(.nullable)
        return ZStack(alignment: .leading) {
            if isFocused {
                StructureNullableKeyResponder(
                    onToggle: {
                        var next = draft
                        next.nullable.toggle()
                        onUpdateDraft(next)
                    },
                    onConfirm: onConfirmCell,
                    onCancel: onCancelCell,
                    onTab: { rev in onTabFromCell(.nullable, rev) }
                )
                .frame(width: 1, height: 1)
                .opacity(0.01)
            }
            Button {
                guard canToggle else { return }
                var next = draft
                next.nullable.toggle()
                onUpdateDraft(next)
            } label: {
                Text(draft.nullable ? "YES" : "NO")
                    .font(.system(size: 10, weight: draft.nullable ? .medium : .bold, design: .monospaced))
                    .foregroundStyle(draft.nullable ? PanelPalette.muted : PanelPalette.ink)
                    .padding(.horizontal, 6)
                    .frame(height: 20)
                    .background(
                        modified ? PanelPalette.accent.opacity(0.18) :
                            (draft.nullable ? PanelPalette.surface.opacity(0.5) : PanelPalette.selected),
                        in: RoundedRectangle(cornerRadius: 3)
                    )
                    .overlay {
                        if isFocused {
                            RoundedRectangle(cornerRadius: 3).strokeBorder(PanelPalette.accent, lineWidth: 1.4)
                        }
                    }
            }
            .buttonStyle(.plain)
            .disabled(!canToggle)
            .help(draft.isPrimaryKey ? "主键字段不可为空" : "点击或按空格一键切换可空 (NULL / NOT NULL)")
        }
        .frame(width: 54, alignment: .leading)
    }

    private var defaultValueCell: some View {
        let canEditDef = canMutate && !draft.markedForDrop && !sqliteExistingLocked
        let isEditing = activeField == .defaultValue && canEditDef
        let modified = !draft.isNew && draft.isFieldModified(.defaultValue)
        return HStack(spacing: 2) {
            if isEditing {
                StructureInlineTextField(
                    text: Binding(
                        get: { draft.defaultValue },
                        set: { val in var next = draft; next.defaultValue = val; onUpdateDraft(next) }
                    ),
                    placeholder: "无默认值",
                    monospaced: true,
                    fontWeight: .regular,
                    textColor: PanelPalette.Native.ink,
                    editable: true,
                    onConfirm: onConfirmCell,
                    onCancel: onCancelCell,
                    onTab: { rev in onTabFromCell(.defaultValue, rev) }
                )
            } else {
                let empty = draft.trimmedDefault.isEmpty
                Text(verbatim: empty ? (isHovered && canEditDef ? "无" : "—") : draft.defaultValue)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(empty || draft.markedForDrop ? PanelPalette.muted : PanelPalette.ink)
                    .strikethrough(draft.markedForDrop)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if canEditDef { onActivateField(.defaultValue) }
                    }
            }
            if canEditDef && (isHovered || isEditing || !draft.trimmedDefault.isEmpty) {
                WorkbenchMenuButton(label: WorkbenchLocalization.string("默认值快捷预设", locale: locale), items: {
                    [
                        WorkbenchPopupItem(WorkbenchLocalization.string("无默认值（置空）", locale: locale), icon: "eraser") {
                            var next = draft; next.defaultValue = ""; onUpdateDraft(next)
                        },
                        WorkbenchPopupItem("NULL", icon: "nosign") {
                            var next = draft; next.defaultValue = "NULL"; onUpdateDraft(next)
                        },
                        WorkbenchPopupItem("CURRENT_TIMESTAMP", icon: "clock") {
                            var next = draft; next.defaultValue = "CURRENT_TIMESTAMP"; onUpdateDraft(next)
                        },
                        WorkbenchPopupItem("0", icon: "number", separator: true) {
                            var next = draft; next.defaultValue = "0"; onUpdateDraft(next)
                        },
                        WorkbenchPopupItem("'' (空字符串)", icon: "quote.opening") {
                            var next = draft; next.defaultValue = "''"; onUpdateDraft(next)
                        }
                    ]
                }) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(PanelPalette.muted)
                        .frame(width: 17, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, 5)
        .padding(.trailing, 2)
        .frame(width: 144, height: 23, alignment: .leading)
        .background(cellBackground(editing: isEditing, modified: modified))
        .overlay { cellBorder(editing: isEditing, modified: modified) }
    }

    private var commentCell: some View {
        let canEditComment = canMutate && !draft.markedForDrop && !sqliteExistingLocked && engine != .sqlServer
        let isEditing = activeField == .comment && canEditComment
        let modified = !draft.isNew && draft.isFieldModified(.comment)
        let isEmpty = draft.comment.isEmpty
        return HStack(spacing: 0) {
            if isEditing {
                StructureInlineTextField(
                    text: Binding(
                        get: { draft.comment },
                        set: { val in var next = draft; next.comment = val; onUpdateDraft(next) }
                    ),
                    placeholder: "输入字段注释…",
                    monospaced: false,
                    fontWeight: .regular,
                    textColor: PanelPalette.Native.ink,
                    editable: true,
                    onConfirm: onConfirmCell,
                    onCancel: onCancelCell,
                    onTab: { rev in onTabFromCell(.comment, rev) }
                )
            } else {
                Text(verbatim: isEmpty ? (isHovered && canEditComment ? "点击添加注释…" : "") : draft.comment)
                    .font(.system(size: 11))
                    .foregroundStyle(isEmpty || draft.markedForDrop ? PanelPalette.muted.opacity(isEmpty ? 0.72 : 1) : PanelPalette.ink)
                    .strikethrough(draft.markedForDrop)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, minHeight: 23, maxHeight: 23, alignment: .leading)
        .background(cellBackground(editing: isEditing, modified: modified))
        .overlay { cellBorder(editing: isEditing, modified: modified) }
        .contentShape(Rectangle())
        .onTapGesture {
            if canEditComment { onActivateField(.comment) }
        }
    }

    private var actionsCell: some View {
        HStack(spacing: 2) {
            if !draft.isNew && draft.hasModifications {
                DatabaseIconButton("arrow.uturn.backward", "还原该行修改") {
                    var next = draft
                    next.revertToOriginal()
                    onUpdateDraft(next)
                }
            }
            if draft.isNew {
                if !isNewTable || canMarkDrop {
                    DatabaseIconButton("xmark", "移除新增字段行") {
                        onRemoveNewRow()
                    }
                }
            } else if canMarkDrop && !draft.markedForDrop {
                DatabaseIconButton("trash", "标记删除字段") {
                    var next = draft
                    next.markedForDrop = true
                    onUpdateDraft(next)
                }
            }
        }
        .frame(width: 58, alignment: .trailing)
    }

    private func cellBackground(editing: Bool, modified: Bool) -> some ShapeStyle {
        if editing { return AnyShapeStyle(PanelPalette.surface) }
        if modified { return AnyShapeStyle(PanelPalette.accent.opacity(0.14)) }
        return AnyShapeStyle(Color.clear)
    }

    @ViewBuilder
    private func cellBorder(editing: Bool, modified: Bool) -> some View {
        if editing {
            RoundedRectangle(cornerRadius: 3).strokeBorder(PanelPalette.accent, lineWidth: 1.3).allowsHitTesting(false)
        } else if modified {
            RoundedRectangle(cornerRadius: 3).strokeBorder(PanelPalette.accent.opacity(0.45), lineWidth: 1).allowsHitTesting(false)
        }
    }

    private func pill(_ text: String, color: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
    }

    @ViewBuilder
    private func toggleCapsule(_ text: String, active: Bool, activeColor: Color, showInactive: Bool) -> some View {
        if active {
            pill(text, color: activeColor)
        } else if showInactive {
            Text(verbatim: text)
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundStyle(PanelPalette.muted.opacity(0.75))
                .padding(.horizontal, 4.5)
                .padding(.vertical, 1.5)
                .background(PanelPalette.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 3))
                .overlay {
                    RoundedRectangle(cornerRadius: 3).strokeBorder(PanelPalette.track, lineWidth: 0.8)
                }
        }
    }
}
