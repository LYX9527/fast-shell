import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchUI

extension DatabaseStructureDesignerView {
    // MARK: - 1. Columns Inline Grid Pane (`LazyVStack` + Isolated `Equatable` Rows)

    var columnsPane: some View {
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

    func appendInlineColumnDraft() {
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
