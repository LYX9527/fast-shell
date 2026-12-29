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

    @Environment(\.locale) var locale
    @ObservedObject var session: DatabaseSessionModel
    let document: DatabaseDocument
    let structureDoc: DatabaseStructureDocument

    init(session: DatabaseSessionModel, document: DatabaseDocument, structureDoc: DatabaseStructureDocument) {
        self.session = session
        self.document = document
        self.structureDoc = structureDoc
    }

    @State var activeTab: SectionTab = .columns
    @State var columnDrafts: [StructureColumnDraft] = []
    @State var indexDrafts: [StructureIndexDraft] = []
    @State var fkDrafts: [StructureForeignKeyDraft] = []

    @State var newTableName: String = ""
    @State var newTableSchema: String = ""
    @State var newTableComment: String = ""

    @State var focusedCell: StructureCellFocus?
    @State var cellSnapshotBeforeFocus: (focus: StructureCellFocus, draft: StructureColumnDraft)?
    @State var focusedIndexID: UUID?
    @State var focusedFKID: UUID?
    @State var scrollTargetRowID: UUID?

    @State var showDDLPreview = false
    @State var working = false
    @State var inlineError: String?
    @State var loadedStructureSignature: JDBCTableStructure?
    @State var initializedNewTable = false
    @State var lastHandledAppendNonce: UUID?

    var engine: JDBCEngine { session.profile?.engine ?? .mysql }

    var canMutate: Bool {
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

    var allAvailableColumnNames: [String] {
        columnDrafts
            .filter { !$0.markedForDrop && !$0.trimmedName.isEmpty }
            .map(\.trimmedName)
    }

    // MARK: - Staged Changes & Generated DDL Computation

    struct StagedMutationPlan {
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

    var createTableStatements: [String]? {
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

}
