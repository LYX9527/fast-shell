import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchCore
import WorkbenchUI

extension DatabaseDataGrid {
    func header(rail: CGFloat, columns: [Int], allWidths: [CGFloat], edges: [CGFloat], width: CGFloat) -> some View {
        HStack(spacing: 0) {
            if rail > 0 {
                Text(verbatim: "#")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted)
                    .padding(.trailing, 7)
                    .frame(width: rail, height: headerHeight, alignment: .trailing)
                    .overlay(alignment: .trailing) { divider }
                    .accessibilityLabel("行号")
                    .accessibilityHint("点击任意行号复制整行")
                    .accessibilityAddTraits(.isHeader)
            }
            ForEach(Array(columns.enumerated()), id: \.element) { _, column in
                let name = result.columns[column]
                let colWidth = allWidths[column]
                let meta = columnMeta.indices.contains(column) ? columnMeta[column] : nil
                let sorted = column == sortColumn
                let selected = selection?.columns.contains(column) == true ||
                    (inlineInsert != nil && activeInsertColumn == column) ||
                    (activeInsertFocus?.column == column)
                let isPK = primaryKeyColumns.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame })
                let colBody = VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        if isPK {
                            Image(systemName: "key.fill")
                                .font(.system(size: 8.5))
                                .foregroundStyle(PanelPalette.warning)
                        }
                        Text(verbatim: name)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                    }
                    if let meta {
                        HStack(spacing: 4) {
                            Text(verbatim: columnTypeBadge(meta.dataType))
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(PanelPalette.accent)
                            Text(verbatim: meta.dataType)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(PanelPalette.accent.opacity(0.9))
                                .lineLimit(1)
                        }
                        if hasHeaderComments {
                            Text(verbatim: meta.comment.isEmpty ? " " : meta.comment)
                                .font(.system(size: 10))
                                .foregroundStyle(PanelPalette.muted)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.leading, 8)
                .padding(.trailing, 4)
                .padding(.vertical, meta == nil ? 0 : 4)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())

                HStack(spacing: 0) {
                    Button {
                        selectEntireColumn(column)
                    } label: {
                        colBody
                    }
                    .buttonStyle(WorkbenchButton(ink: sorted ? PanelPalette.accent : PanelPalette.ink))
                    .accessibilityHint("选择整列单元格")

                    if let onSort {
                        Button {
                            onSort(column)
                        } label: {
                            Image(systemName: sorted ? (ascending ? "chevron.up" : "chevron.down") : "arrow.up.arrow.down")
                                .font(.system(size: sorted ? 9 : 8.5, weight: sorted ? .bold : .medium))
                                .frame(width: 22, height: min(24, headerHeight - 4))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(WorkbenchButton(
                            ink: sorted ? PanelPalette.accent : PanelPalette.muted,
                            fill: sorted ? PanelPalette.accent.opacity(0.14) : .clear
                        ))
                        .padding(.trailing, 4)
                        .help("按 \(name) 排序")
                        .accessibilityLabel("按 \(name) 排序")
                    }
                }
                .frame(width: colWidth, height: headerHeight)
                .background(selected ? PanelPalette.selected : .clear)
                .overlay(alignment: .bottom) {
                    if selected {
                        Rectangle().fill(PanelPalette.accent).frame(height: 2).allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .trailing) { divider }
                .help(meta.map { $0.comment.isEmpty ? "\(name) (\($0.dataType))" : "\(name) (\($0.dataType))\n\($0.comment)" } ?? name)
                .accessibilityLabel(Text(verbatim: name))
                .accessibilityValue(sorted ? (ascending ? Text("升序") : Text("降序")) : Text(""))
                .accessibilityAddTraits(.isHeader)
            }
        }
        .frame(width: width, alignment: .leading)
        .background(PanelPalette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(PanelPalette.track).frame(height: 1)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .overlay(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                ForEach(Array(columns.enumerated()), id: \.element) { idx, column in
                    let edge = edges[idx + 1]
                    let hit = DatabaseColumnResizeTarget.hitWidth
                    let start = max(min(edge - hit / 2, width - hit), edges[idx] + hit / 2 + 8)
                    DatabaseColumnResizeTarget(name: result.columns[column], width: allWidths[column],
                                               boundary: edge - start, hitWidth: min(hit, width - start),
                                               height: headerHeight) { newWidth in
                        if allWidths[column] != newWidth { resizedWidths[column] = newWidth }
                    }
                    .offset(x: start)
                }
            }
            .frame(width: width, height: headerHeight, alignment: .topLeading)
        }
        .workbenchContextMenu(at: { point in
            guard let point, let localIdx = column(at: point.x, edges: edges), columns.indices.contains(localIdx) else {
                return (WorkbenchLocalization.string("行号", locale: locale), [])
            }
            let col = columns[localIdx]
            var actions = [WorkbenchPopupItem(WorkbenchLocalization.string("复制列名", locale: locale), icon: "doc.on.doc") { copyText(result.columns[col]) }]
            if let onSort {
                actions.append(WorkbenchPopupItem(WorkbenchLocalization.string("按此列排序", locale: locale), icon: "arrow.up.arrow.down") { onSort(col) })
            }
            return (result.columns[col], actions)
        })
        .zIndex(1)
    }

    func dataRow(
        _ row: Int,
        rail: CGFloat,
        columns: [Int],
        allWidths: [CGFloat],
        edges: [CGFloat],
        width: CGFloat,
        edit: DatabaseGridEdit?,
        snapshot: PrecomputedGridSnapshot
    ) -> some View {
        let rowNumber = rowOffset + row + 1
        let cells = result.rows[row]
        let rowEdits = snapshot.cellEditsByRow[row]
        let rowLocals = snapshot.localOverridesByRow[row]
        let isMarkedDeleted = snapshot.deletedRows.contains(row)
        let rowSelection = selection.flatMap { $0.rows.contains(row) ? $0 : nil }
        let selectedColumns = rowSelection?.columns
        let activeColumn = rowSelection?.end.row == row ? rowSelection?.end.column : nil
        let rowEdit = edit.flatMap { $0.row == row ? $0 : nil }
        let isDirtyRow = isMarkedDeleted || rowEdits != nil || rowLocals != nil || rowEdit != nil
        let findQuery = isFindBarVisible ? gridFindQuery : ""

        return HStack(alignment: .top, spacing: 0) {
            if rail > 0 {
                Button { selectOrCopyRow(row) } label: {
                    Group {
                        if isMarkedDeleted {
                            Text(verbatim: "DEL")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(PanelPalette.error)
                        } else {
                            Text(verbatim: String(rowNumber))
                                .font(.system(size: 10, design: .monospaced))
                        }
                    }
                    .padding(.trailing, 7)
                    .frame(width: rail, height: rowHeight, alignment: .trailing)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WorkbenchButton(
                    ink: isMarkedDeleted ? PanelPalette.error : (isDirtyRow ? PanelPalette.accent : PanelPalette.muted),
                    fill: isMarkedDeleted ? PanelPalette.error.opacity(0.14) : (rowSelection != nil ? PanelPalette.selected : PanelPalette.surface)
                ))
                .overlay(alignment: .leading) {
                    if isMarkedDeleted {
                        Rectangle().fill(PanelPalette.error).frame(width: 2.5).allowsHitTesting(false)
                    } else if isDirtyRow {
                        Rectangle().fill(PanelPalette.accent).frame(width: 2.5).allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .trailing) { divider }
                .help("复制第 \(rowNumber) 行；按住 Shift 选择多行")
                .accessibilityLabel("复制第 \(rowNumber) 行")
            }

            ForEach(columns, id: \.self) { column in
                if cells.indices.contains(column) {
                    let address = Address(row: row, column: column)
                    if let rowEdit, rowEdit.column == column {
                        editCell(rowEdit, address: address, width: allWidths[column]).id(address)
                    } else {
                        let isStagedCell = !isMarkedDeleted && (rowEdits?.keys.contains(column) == true || rowLocals?[column] != nil)
                        let displayCell: TabularCell = if let rowEdits, let stagedOpt = rowEdits[column] {
                            if let val = stagedOpt {
                                .init(kind: .text, value: val)
                            } else {
                                .init(kind: .null, value: "")
                            }
                        } else if let localCell = rowLocals?[column] {
                            localCell
                        } else {
                            cells[column]
                        }
                        let colName = result.columns.indices.contains(column) ? result.columns[column] : ""
                        let fkTarget = (!isMarkedDeleted && displayCell.kind != .null && !displayCell.value.isEmpty) ? foreignKeysByColumn[colName] : nil
                        let canInspectLarge = isLargeOrInspectableCell(displayCell, column: column)
                        DatabaseGridDisplayCellView(
                            previewText: cellPreview(displayCell, width: allWidths[column]),
                            isPlaceholder: displayCell.kind == .null || (displayCell.kind == .oversized && displayCell.value.isEmpty),
                            isMarkedDeleted: isMarkedDeleted,
                            selected: selectedColumns?.contains(column) == true,
                            staged: isStagedCell,
                            active: activeColumn == column,
                            isFindMatch: !findQuery.isEmpty && displayCell.kind != .null && displayCell.value.localizedStandardContains(findQuery),
                            hasFKButton: fkTarget != nil && onJumpForeignKey != nil,
                            showLargeInspectButton: activeColumn == column && canInspectLarge && onInspectCell != nil,
                            width: allWidths[column],
                            rowHeight: rowHeight,
                            onJumpFK: {
                                if let fkTarget, let onJumpForeignKey {
                                    onJumpForeignKey(fkTarget, resolveFKPairs(for: fkTarget, row: row, fallbackValue: displayCell.value))
                                }
                            },
                            onExpandLargeField: {
                                if let inspected = buildInspectedCell(at: address) {
                                    onInspectCell?(inspected, true)
                                }
                            }
                        )
                        .equatable()
                        .id(address)
                    }
                } else {
                    Color.clear.frame(width: allWidths[column], height: rowHeight).accessibilityHidden(true)
                }
            }
        }
        .frame(width: width, alignment: .leading)
        .background(
            isMarkedDeleted
                ? PanelPalette.error.opacity(0.08)
                : (rowNumber.isMultiple(of: 2) ? PanelPalette.surface : PanelPalette.listing)
        )
        .overlay {
            if selectionEnabled {
                let excluded = rowEdit.flatMap { edit -> Range<CGFloat>? in
                    guard let localIdx = columns.firstIndex(of: edit.column) else { return nil }
                    return edges[localIdx]..<edges[localIdx + 1]
                }
                DatabaseGridPointer(
                    dataBounds: edges[0]..<(edges.last ?? edges[0]),
                    excluded: excluded,
                    onInteractionEnded: {
                        if inlineEdit == nil && activeInsertFocus == nil {
                            claimGridInputFocus()
                        }
                    }
                ) { start, end, clicks, extending in
                    guard let startLocal = column(at: start.x, edges: edges), columns.indices.contains(startLocal) else { return }
                    let startColumn = columns[startLocal]
                    let address = Address(row: row, column: startColumn)

                    // Fold any active single-cell editor into staged changeset (NEVER wipe existing staged changes!)
                    if let currentEdit = inlineEdit, !(currentEdit.row == row && currentEdit.column == startColumn) {
                        if currentEdit.canLeaveWithoutChanges {
                            currentEdit.cancel()
                        } else {
                            currentEdit.save()
                        }
                    }
                    if activeInsertFocus != nil {
                        onFocusInsertCell?(nil)
                    }
                    activeRangeTyping = false
                    rangeTypingBuffer = ""

                    if let end {
                        let targetRow = max(0, min(rowCount - 1, row + Int(floor(end.y / rowHeight))))
                        let x = max(edges[0], min(edges[edges.count - 1] - 0.5, end.x))
                        guard let targetLocal = column(at: x, edges: edges), columns.indices.contains(targetLocal) else { return }
                        let targetColumn = columns[targetLocal]
                        selection = Selection(
                            anchor: extending ? selection?.anchor ?? address : address,
                            end: Address(row: targetRow, column: targetColumn)
                        )
                        claimGridInputFocus()
                    } else if clicks != 2 || extending || !activateCell(address) {
                        select(address, extend: extending)
                    }
                }
                .accessibilityHidden(true)
            }
        }
        .workbenchContextMenu(at: { point in
            let rowTitle = WorkbenchLocalization.string("第 \(rowNumber) 行", locale: locale)
            let multiRows = selection?.rows.contains(row) == true ? selection.map { Array($0.rows) } ?? [row] : [row]
            var rowActions: [WorkbenchPopupItem] = []
            if multiRows.count > 1, !result.columns.isEmpty {
                let fullRows = Selection(
                    anchor: Address(row: multiRows.first!, column: 0),
                    end: Address(row: multiRows.last!, column: result.columns.count - 1)
                )
                rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制所选 \(multiRows.count) 行", locale: locale), icon: "list.bullet") {
                    copy(fullRows, entireRow: true)
                })
                rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制所选 \(multiRows.count) 行（含表头）", locale: locale), icon: "tablecells") {
                    copy(fullRows, entireRow: true, includeHeader: true)
                })
                rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制为 JSON", locale: locale), icon: "curlybraces") {
                    copyRowsAsJSON(multiRows)
                })
                rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制为 SQL INSERT", locale: locale), icon: "doc.badge.plus") {
                    copyRowsAsSQL(multiRows, asUpdate: false)
                })
                rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制为 SQL UPDATE", locale: locale), icon: "arrow.triangle.2.circlepath") {
                    copyRowsAsSQL(multiRows, asUpdate: true)
                })
            } else {
                rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制整行", locale: locale), icon: "list.bullet") { copyRow(row) })
                if !result.columns.isEmpty {
                    let singleFull = Selection(anchor: Address(row: row, column: 0), end: Address(row: row, column: result.columns.count - 1))
                    rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制整行（含表头）", locale: locale), icon: "tablecells") {
                        copy(singleFull, entireRow: true, includeHeader: true)
                    })
                    rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制为 JSON", locale: locale), icon: "curlybraces") {
                        copyRowsAsJSON([row])
                    })
                    rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制为 SQL INSERT", locale: locale), icon: "doc.badge.plus") {
                        copyRowsAsSQL([row], asUpdate: false)
                    })
                    rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("复制为 SQL UPDATE", locale: locale), icon: "arrow.triangle.2.circlepath") {
                        copyRowsAsSQL([row], asUpdate: true)
                    })
                }
            }
            if let onPaste {
                let range = selection.map { DatabaseGridSelection(rows: $0.rows, columns: $0.columns) }
                rowActions.append(WorkbenchPopupItem(WorkbenchLocalization.string("粘贴", locale: locale), icon: "doc.on.clipboard", separator: true, shortcutHint: "⌘V") {
                    onPaste(range)
                })
            }
            if let onDeleteRows {
                let allMarked = multiRows.allSatisfy { snapshot.deletedRows.contains($0) }
                let label = allMarked
                    ? WorkbenchLocalization.string("撤销删除标记 (\(multiRows.count) 行)", locale: locale)
                    : WorkbenchLocalization.string("标记删除所选 \(multiRows.count) 行", locale: locale)
                rowActions.append(WorkbenchPopupItem(
                    label,
                    icon: allMarked ? "arrow.uturn.backward" : "trash",
                    enabled: canDeleteRows?(multiRows) == true,
                    destructive: !allMarked,
                    separator: true
                ) {
                    onDeleteRows(multiRows)
                })
            }
            guard let point, let localIdx = column(at: point.x, edges: edges), columns.indices.contains(localIdx) else { return (rowTitle, rowActions) }
            let column = columns[localIdx]
            let address = Address(row: row, column: column)
            guard let cell = cell(at: address) else { return (rowTitle, rowActions) }
            return (result.columns[column], cellActions(cell, at: address) + rowActions)
        })
    }

    // MARK: - Zero-Jump Inline Cell Editor (Boolean / Enum / Single-Line + Optional Large Field Button)

    func isLargeOrInspectableCell(_ cell: TabularCell, column: Int) -> Bool {
        if cell.kind == .blob || cell.kind == .oversized { return true }
        let metaType = columnMeta.indices.contains(column) ? columnMeta[column].dataType.lowercased() : ""
        if metaType.contains("json") || metaType.contains("text") || metaType.contains("clob") {
            return true
        }
        let val = cell.value
        if val.count >= 80 || val.contains("\n") || val.contains("\r") { return true }
        let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]"))
    }

    private func isBooleanColumn(_ column: Int) -> Bool {
        guard columnMeta.indices.contains(column) else { return false }
        let t = columnMeta[column].dataType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return t == "bool" || t == "boolean" || t == "bit" || t == "bit(1)" || t == "tinyint(1)"
    }

    private func usesNumericBoolean(_ column: Int) -> Bool {
        guard columnMeta.indices.contains(column) else { return false }
        let t = columnMeta[column].dataType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return t == "tinyint(1)" || t == "bit" || t == "bit(1)"
    }

    private func enumChoices(for column: Int) -> [String] {
        guard columnMeta.indices.contains(column) else { return [] }
        let raw = columnMeta[column].dataType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.lowercased().hasPrefix("enum("), raw.hasSuffix(")") else { return [] }
        let inner = raw.dropFirst(5).dropLast(1)
        var items: [String] = []
        var current = ""
        var inQuote = false
        var idx = inner.startIndex
        while idx < inner.endIndex {
            let ch = inner[idx]
            if inQuote {
                if ch == "'" {
                    let next = inner.index(after: idx)
                    if next < inner.endIndex && inner[next] == "'" {
                        current.append("'")
                        idx = inner.index(after: next)
                        continue
                    } else {
                        inQuote = false
                    }
                } else {
                    current.append(ch)
                }
            } else if ch == "'" {
                inQuote = true
                current = ""
            } else if ch == "," {
                items.append(current)
                current = ""
            }
            idx = inner.index(after: idx)
        }
        if !current.isEmpty || inner.hasSuffix("''") {
            items.append(current)
        }
        return items
    }

    private func isColumnNullable(_ column: Int) -> Bool {
        if insertColumnOptions.indices.contains(column) {
            return insertColumnOptions[column].contains(.nullable)
        }
        if columnMeta.indices.contains(column) {
            return columnMeta[column].nullable
        }
        return true
    }

    @ViewBuilder
    private func editCell(_ edit: DatabaseGridEdit, address: Address, width: CGFloat) -> some View {
        let col = address.column
        let nullable = isColumnNullable(col)
        let boolCol = isBooleanColumn(col)
        let enums = enumChoices(for: col)
        let baseCell = cell(at: address) ?? TabularCell(kind: .text, value: edit.value.wrappedValue)
        let showExpand = isLargeOrInspectableCell(
            TabularCell(kind: edit.isNull ? .null : baseCell.kind, value: edit.value.wrappedValue),
            column: col
        ) && onInspectCell != nil

        HStack(spacing: 3) {
            if boolCol {
                let numeric = usesNumericBoolean(col)
                let trueLit = numeric ? "1" : "true"
                let falseLit = numeric ? "0" : "false"
                let curLower = edit.value.wrappedValue.lowercased()
                let isTrue = !edit.isNull && (curLower == "true" || curLower == "1" || curLower == "t")
                let isFalse = !edit.isNull && (curLower == "false" || curLower == "0" || curLower == "f")

                DatabaseBooleanInlineControl(
                    isTrue: isTrue,
                    isFalse: isFalse,
                    isNull: edit.isNull,
                    trueLiteral: trueLit,
                    falseLiteral: falseLit,
                    nullable: nullable,
                    onSelectValue: { val in
                        edit.value.wrappedValue = val
                    },
                    onSelectNull: {
                        if !edit.isNull { edit.toggleNull() }
                    },
                    onConfirm: {
                        confirmInlineCellAndAdvanceDown(edit)
                    },
                    onCancel: edit.cancel,
                    onTab: { reverse in
                        stepInlineCellByTab(from: edit, reverse: reverse)
                    }
                )
            } else {
                ZStack(alignment: .leading) {
                    DatabaseInlineSingleLineField(
                        text: edit.value,
                        placeholder: edit.isNull ? "NULL" : "",
                        editable: !edit.busy,
                        onConfirm: {
                            confirmInlineCellAndAdvanceDown(edit)
                        },
                        onCancel: edit.cancel,
                        onTab: { reverse in
                            stepInlineCellByTab(from: edit, reverse: reverse)
                        },
                        onSetNull: {
                            if nullable && !edit.isNull {
                                edit.toggleNull()
                            }
                        }
                    )
                    .id(edit.id)
                }

                if !enums.isEmpty {
                    WorkbenchMenuButton(label: WorkbenchLocalization.string("选择枚举值", locale: locale), items: {
                        var menu = enums.map { opt in
                            WorkbenchPopupItem(opt, checked: !edit.isNull && edit.value.wrappedValue == opt) {
                                edit.value.wrappedValue = opt
                                edit.save()
                            }
                        }
                        if nullable {
                            menu.append(WorkbenchPopupItem("NULL", icon: "nosign", checked: edit.isNull, separator: true) {
                                if !edit.isNull { edit.toggleNull() }
                                edit.save()
                            })
                        }
                        return menu
                    }) {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(PanelPalette.accent)
                            .frame(width: 17, height: 18)
                    }
                    .buttonStyle(.plain)
                } else if nullable {
                    Button {
                        edit.toggleNull()
                    } label: {
                        Text(verbatim: "NULL")
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(edit.isNull ? PanelPalette.accent : PanelPalette.muted)
                            .padding(.horizontal, 3.5)
                            .padding(.vertical, 1)
                            .background(
                                edit.isNull ? PanelPalette.accent.opacity(0.18) : PanelPalette.listing,
                                in: RoundedRectangle(cornerRadius: 2.5)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(edit.isNull ? "切换为文本输入" : "一键设为 NULL (⌘⌫)")
                }
            }

            if showExpand {
                Button {
                    let currentVal = edit.value.wrappedValue
                    let curNull = edit.isNull
                    edit.save()
                    if var inspected = buildInspectedCell(at: address) {
                        inspected = DatabaseInspectedCell(
                            columnName: inspected.columnName,
                            dataType: inspected.dataType,
                            rowNumber: inspected.rowNumber,
                            cell: TabularCell(kind: curNull ? .null : .text, value: curNull ? "" : currentVal),
                            foreignKey: inspected.foreignKey,
                            fkFilterPairs: inspected.fkFilterPairs,
                            rowIndex: inspected.rowIndex,
                            columnIndex: inspected.columnIndex,
                            pkColumns: inspected.pkColumns,
                            pkValues: inspected.pkValues,
                            canWriteBack: inspected.canWriteBack
                        )
                        onInspectCell?(inspected, true)
                    }
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(PanelPalette.accent)
                        .frame(width: 17, height: 18)
                        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 3))
                }
                .buttonStyle(.plain)
                .help("展开大字段查看器（多行文本 / JSON）")
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .frame(width: width, height: rowHeight, alignment: .leading)
        .background(PanelPalette.surface)
        .overlay {
            Rectangle().strokeBorder(PanelPalette.accent, lineWidth: 1.5).allowsHitTesting(false)
        }
        .help("Enter 确认，Tab / Shift+Tab 跳相邻单元格，Esc 退出当前格编辑")
    }

    private func confirmInlineCellAndAdvanceDown(_ edit: DatabaseGridEdit) {
        let nextRow = min(max(0, rowCount - 1), edit.row + 1)
        let col = edit.column
        edit.save()
        select(Address(row: nextRow, column: col))
    }

    private func stepInlineCellByTab(from edit: DatabaseGridEdit, reverse: Bool) {
        let visCols = visibleColumnIndices
        if let onStepEditTab {
            if let jumped = onStepEditTab(reverse, visCols) {
                selection = Selection(
                    anchor: Address(row: jumped.row, column: jumped.column),
                    end: Address(row: jumped.row, column: jumped.column)
                )
            }
            return
        }
        // Local query result edits Tab navigation
        let curRow = edit.row
        let curCol = edit.column
        edit.save()
        guard !visCols.isEmpty, rowCount > 0 else { return }
        let pos = visCols.firstIndex(of: curCol) ?? 0
        var r = curRow
        var cPos = pos + (reverse ? -1 : 1)
        if !visCols.indices.contains(cPos) {
            r += reverse ? -1 : 1
            cPos = reverse ? visCols.count - 1 : 0
        }
        guard (0..<rowCount).contains(r), visCols.indices.contains(cPos) else { return }
        let nextAddr = Address(row: r, column: visCols[cPos])
        _ = activateCell(nextAddr)
    }

}

// MARK: - Isolated Equatable Cell View (Prevents Grid-Wide Body Recomputation)

private struct DatabaseGridDisplayCellView: View, Equatable {
    let previewText: String
    let isPlaceholder: Bool
    let isMarkedDeleted: Bool
    let selected: Bool
    let staged: Bool
    let active: Bool
    let isFindMatch: Bool
    let hasFKButton: Bool
    let showLargeInspectButton: Bool
    let width: CGFloat
    let rowHeight: CGFloat
    let onJumpFK: () -> Void
    let onExpandLargeField: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.previewText == rhs.previewText &&
            lhs.isPlaceholder == rhs.isPlaceholder &&
            lhs.isMarkedDeleted == rhs.isMarkedDeleted &&
            lhs.selected == rhs.selected &&
            lhs.staged == rhs.staged &&
            lhs.active == rhs.active &&
            lhs.isFindMatch == rhs.isFindMatch &&
            lhs.hasFKButton == rhs.hasFKButton &&
            lhs.showLargeInspectButton == rhs.showLargeInspectButton &&
            lhs.width == rhs.width
    }

    var body: some View {
        let font = Font.system(size: 11, design: .monospaced)
        HStack(spacing: 3) {
            Text(verbatim: previewText)
                .font(isPlaceholder ? font.italic() : (staged ? font.weight(.medium) : font))
                .foregroundStyle(
                    isMarkedDeleted ? PanelPalette.muted :
                        (isPlaceholder ? PanelPalette.muted : PanelPalette.ink)
                )
                .strikethrough(isMarkedDeleted)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            if showLargeInspectButton {
                Button(action: onExpandLargeField) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(PanelPalette.accent)
                        .frame(width: 16, height: 16)
                        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 3))
                }
                .buttonStyle(.plain)
                .help("展开大字段查看器")
            }

            if hasFKButton {
                Button(action: onJumpFK) {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(PanelPalette.accent)
                        .padding(.horizontal, 3.5)
                        .padding(.vertical, 2)
                        .background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 3))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .frame(width: width, height: rowHeight, alignment: .leading)
        .background(
            staged ? PanelPalette.accent.opacity(0.24) :
                (isFindMatch ? PanelPalette.warning.opacity(0.24) : (selected ? PanelPalette.selected : .clear))
        )
        .overlay(alignment: .trailing) {
            Rectangle().fill(PanelPalette.track).frame(width: 1).allowsHitTesting(false)
        }
        .overlay {
            if active {
                Rectangle().strokeBorder(PanelPalette.accent, lineWidth: 1.5).allowsHitTesting(false)
            }
        }
    }
}
