import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchUI

extension DatabaseStructureDesignerView {
    // MARK: - 2. Indexes Inline Table Pane

    func appendInlineIndexDraft() {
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

    var indexesPane: some View {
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

    func appendInlineForeignKeyDraft() {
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

    func foreignKeysPane(_ structure: JDBCTableStructure) -> some View {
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

    func ddlPane(overrideText: String?) -> some View {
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

    func discardAllDrafts() {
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

    func applyExistingTablePlan(plan: StagedMutationPlan, structure: JDBCTableStructure) {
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

    func executeCreateNewTable() {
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
