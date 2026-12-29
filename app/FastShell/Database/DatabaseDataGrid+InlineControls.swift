import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchCore
import WorkbenchUI

extension DatabaseDataGrid {
    func resolveFKPairs(for fk: DatabaseForeignKeyTarget, row: Int, fallbackValue: String) -> [(columnName: String, value: String)] {
        guard !fk.sourceColumns.isEmpty, fk.sourceColumns.count == fk.refColumns.count else {
            return [(columnName: fk.refColumn, value: fallbackValue)]
        }
        var pairs: [(columnName: String, value: String)] = []
        for (srcCol, refCol) in zip(fk.sourceColumns, fk.refColumns) {
            if let colIdx = result.columns.firstIndex(where: { $0.caseInsensitiveCompare(srcCol) == .orderedSame }),
               let c = cell(at: Address(row: row, column: colIdx)),
               c.kind != .null {
                pairs.append((columnName: refCol, value: c.value))
            }
        }
        return pairs.isEmpty ? [(columnName: fk.refColumn, value: fallbackValue)] : pairs
    }

    func buildInspectedCell(at address: Address) -> DatabaseInspectedCell? {
        guard let c = cell(at: address), result.columns.indices.contains(address.column) else { return nil }
        let colName = result.columns[address.column]
        let type = columnMeta.indices.contains(address.column) ? columnMeta[address.column].dataType : ""
        let fk = foreignKeysByColumn[colName]
        let fkPairs = fk.map { resolveFKPairs(for: $0, row: address.row, fallbackValue: c.value) } ?? []
        var pkVals: [String] = []
        var resolvedPKCols: [String] = []
        for pkName in primaryKeyColumns {
            if let idx = result.columns.firstIndex(where: { $0.caseInsensitiveCompare(pkName) == .orderedSame }),
               let pkCell = result.rows.indices.contains(address.row) && result.rows[address.row].indices.contains(idx) ? result.rows[address.row][idx] : nil,
               pkCell.kind != .null {
                resolvedPKCols.append(pkName)
                pkVals.append(pkCell.value)
            }
        }
        return DatabaseInspectedCell(
            columnName: colName,
            dataType: type,
            rowNumber: rowOffset + address.row + 1,
            cell: c,
            foreignKey: fk,
            fkFilterPairs: fkPairs,
            rowIndex: address.row,
            columnIndex: address.column,
            pkColumns: resolvedPKCols,
            pkValues: pkVals,
            canWriteBack: onEdit != nil
        )
    }

    func serializeRowsAsJSON(_ rows: [Int]) -> String {
        var seenKeys: [String: Int] = [:]
        let keys: [String] = result.columns.enumerated().map { idx, raw in
            let base = raw.isEmpty ? "column_\(idx + 1)" : raw
            let count = seenKeys[base, default: 0] + 1
            seenKeys[base] = count
            return count == 1 ? base : "\(base)_\(count)"
        }
        let escapedKeys = keys.map(Self.escapeJSONString)

        var out = "[\n"
        let validRows = rows.filter { (0..<rowCount).contains($0) }
        for (rowIdx, row) in validRows.enumerated() {
            out += "  {\n"
            for col in result.columns.indices {
                let address = Address(row: row, column: col)
                let effectiveCell = cell(at: address) ?? .init(kind: .null, value: "")
                let rawType = columnMeta.indices.contains(col) ? columnMeta[col].dataType.lowercased() : ""
                let encodedValue = Self.encodeJSONCell(effectiveCell, columnType: rawType)
                out += "    \(escapedKeys[col]): \(encodedValue)"
                if col < result.columns.count - 1 { out += "," }
                out += "\n"
            }
            out += "  }"
            if rowIdx < validRows.count - 1 { out += "," }
            out += "\n"
        }
        out += "]"
        return out
    }

    static func encodeJSONCell(_ cell: TabularCell, columnType: String) -> String {
        switch cell.kind {
        case .null:
            return "null"
        case .blob:
            return escapeJSONString("0x" + cell.value)
        case .number:
            if isValidRFC8259Number(cell.value) { return cell.value }
            return escapeJSONString(cell.value)
        case .text, .oversized:
            if cell.kind == .text {
                let isBoolCol = columnType == "bool" || columnType == "boolean" || columnType == "bit(1)"
                if isBoolCol {
                    switch cell.value.lowercased() {
                    case "true", "t", "1": return "true"
                    case "false", "f", "0": return "false"
                    default: break
                    }
                }
                let isNumericCol = ["int", "serial", "dec", "num", "float", "double", "real", "money"]
                    .contains { columnType.contains($0) }
                if isNumericCol, isValidRFC8259Number(cell.value) {
                    return cell.value
                }
                if (columnType == "json" || columnType == "jsonb"),
                   !cell.value.isEmpty,
                   (try? JSONSerialization.jsonObject(with: Data(cell.value.utf8), options: .fragmentsAllowed)) != nil {
                    return cell.value.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            return escapeJSONString(cell.value)
        }
    }

    static func isValidRFC8259Number(_ raw: String) -> Bool {
        let bytes = Array(raw.utf8)
        guard !bytes.isEmpty else { return false }
        var i = 0
        if bytes[i] == 45 {
            i += 1
            guard i < bytes.count else { return false }
        }
        if bytes[i] == 48 {
            i += 1
            if i < bytes.count, (48...57).contains(bytes[i]) { return false }
        } else if (49...57).contains(bytes[i]) {
            while i < bytes.count, (48...57).contains(bytes[i]) { i += 1 }
        } else {
            return false
        }
        if i < bytes.count, bytes[i] == 46 {
            i += 1
            guard i < bytes.count, (48...57).contains(bytes[i]) else { return false }
            while i < bytes.count, (48...57).contains(bytes[i]) { i += 1 }
        }
        if i < bytes.count, bytes[i] == 101 || bytes[i] == 69 {
            i += 1
            if i < bytes.count, bytes[i] == 43 || bytes[i] == 45 { i += 1 }
            guard i < bytes.count, (48...57).contains(bytes[i]) else { return false }
            while i < bytes.count, (48...57).contains(bytes[i]) { i += 1 }
        }
        return i == bytes.count
    }

    static func escapeJSONString(_ value: String) -> String {
        var out = "\""
        out.reserveCapacity(value.count + 2)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5c: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x0c: out += "\\f"
            case 0x0a: out += "\\n"
            case 0x0d: out += "\\r"
            case 0x09: out += "\\t"
            case 0x00..<0x20:
                out += String(format: "\\u%04x", scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
        return out
    }

    func copyText(_ text: String, message: LocalizedStringResource = "已复制到剪贴板") {
        copyDatabaseValue(text, to: clipboard(), toast: toast,
                          message: WorkbenchLocalization.string(message, locale: locale))
    }
}

@MainActor private func copyDatabaseValue(_ value: String, to board: NSPasteboard, toast: WorkbenchToastCenter?,
                                          message: String? = nil) {
    board.clearContents()
    if board.setString(value, forType: .string), let toast {
        toast.show(message.map { .copied($0) } ?? .copied())
    }
}


// MARK: - Zero-Jump Single-Line AppKit Cell Editor (`Tab` / `Shift+Tab` / `Enter` / `Esc` / `⌘⌫`)

struct DatabaseInlineSingleLineField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let editable: Bool
    let onConfirm: () -> Void
    let onCancel: () -> Void
    let onTab: (Bool) -> Void
    let onSetNull: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = InlineCellField()
        field.onSetNull = onSetNull
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        field.textColor = PanelPalette.Native.ink
        field.placeholderString = placeholder
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        if let f = nsView as? InlineCellField {
            f.onSetNull = onSetNull
        }
        nsView.placeholderString = placeholder
        nsView.isEditable = editable
        if nsView.currentEditor() == nil && nsView.stringValue != text {
            nsView.stringValue = text
        } else if nsView.stringValue != text && ((nsView.currentEditor() as? NSTextView)?.hasMarkedText() != true) {
            nsView.stringValue = text
        }
    }

    private final class InlineCellField: NSTextField {
        var onSetNull: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self, let win = self.window else { return }
                win.makeFirstResponder(self)
                if let editor = self.currentEditor() {
                    editor.selectedRange = NSRange(location: 0, length: (self.stringValue as NSString).length)
                }
            }
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if flags == .command && event.keyCode == 51 { // Cmd+Delete -> Set NULL
                onSetNull?()
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: DatabaseInlineSingleLineField
        init(parent: DatabaseInlineSingleLineField) { self.parent = parent }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() { return false }
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onConfirm()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            case #selector(NSResponder.insertTab(_:)):
                parent.onTab(false)
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                parent.onTab(true)
                return true
            default:
                return false
            }
        }
    }
}

// MARK: - Inline Boolean Column Pill Editor

struct DatabaseBooleanInlineControl: View {
    let isTrue: Bool
    let isFalse: Bool
    let isNull: Bool
    let trueLiteral: String
    let falseLiteral: String
    let nullable: Bool
    let onSelectValue: (String) -> Void
    let onSelectNull: () -> Void
    let onConfirm: () -> Void
    let onCancel: () -> Void
    let onTab: (Bool) -> Void

    var body: some View {
        HStack(spacing: 4) {
            StructureNullableKeyResponder(
                onToggle: {
                    onSelectValue(isTrue ? falseLiteral : trueLiteral)
                },
                onConfirm: onConfirm,
                onCancel: onCancel,
                onTab: onTab
            )
            .frame(width: 1, height: 1)
            .opacity(0.01)

            boolChip(trueLiteral, active: isTrue, tint: PanelPalette.good) {
                onSelectValue(trueLiteral)
            }
            boolChip(falseLiteral, active: isFalse, tint: PanelPalette.warning) {
                onSelectValue(falseLiteral)
            }
            if nullable {
                boolChip("NULL", active: isNull, tint: PanelPalette.accent) {
                    onSelectNull()
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func boolChip(_ title: String, active: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.system(size: 9.5, weight: active ? .bold : .medium, design: .monospaced))
                .foregroundStyle(active ? tint : PanelPalette.muted)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(active ? tint.opacity(0.18) : PanelPalette.listing, in: RoundedRectangle(cornerRadius: 3))
        }
        .buttonStyle(.plain)
    }
}

/// Inline single-line NSTextField for inline new row cells (`Tab`, `Shift+Tab`, `Enter` confirm, `Esc` cancel).
struct DatabaseInlineInsertCellField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let editable: Bool
    let onCommit: () -> Void
    let onCancel: () -> Void
    let onTab: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = FocusableInsertField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        field.textColor = PanelPalette.Native.ink
        field.placeholderString = placeholder
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        nsView.placeholderString = placeholder
        nsView.isEditable = editable
        if nsView.currentEditor() == nil && nsView.stringValue != text {
            nsView.stringValue = text
        } else if nsView.stringValue != text && ((nsView.currentEditor() as? NSTextView)?.hasMarkedText() != true) {
            nsView.stringValue = text
        }
    }

    private final class FocusableInsertField: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self, let win = self.window else { return }
                win.makeFirstResponder(self)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: DatabaseInlineInsertCellField
        init(parent: DatabaseInlineInsertCellField) { self.parent = parent }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() { return false }
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onCommit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            case #selector(NSResponder.insertTab(_:)):
                parent.onTab(false)
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                parent.onTab(true)
                return true
            default:
                return false
            }
        }
    }
}

/// AppKit NSTextView responder that captures direct keyboard typing & Chinese IME composition
/// whenever one or multiple cells are selected in the grid, previewing values inline across all
/// selected cells and committing on `⌘S`.
struct DatabaseGridSelectionCaptureView: NSViewRepresentable {
    let focusNonce: UUID
    let isStaging: Bool
    let stagedText: String
    let onTypeText: (String) -> Void
    let onSetNull: () -> Void
    let onCommit: () -> Void
    let onSaveAll: () -> Void
    let onTab: (Bool) -> Void
    let onEscape: () -> Void
    let onMove: (Int, Int, Bool) -> Void
    let onSelectAll: () -> Void
    let onCopy: () -> Void
    let onPaste: () -> Void
    let onAddRow: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> CaptureTextView {
        let container = NSTextContainer(containerSize: NSSize(width: 10_000, height: 10_000))
        let layout = NSLayoutManager()
        layout.addTextContainer(container)
        let storage = NSTextStorage()
        storage.addLayoutManager(layout)
        let tv = CaptureTextView(frame: NSRect(x: 0, y: 0, width: 80, height: 20), textContainer: container)
        tv.backingStorage = storage
        tv.delegate = context.coordinator
        tv.coordinator = context.coordinator
        tv.isEditable = true
        tv.isSelectable = true
        tv.isRichText = false
        tv.drawsBackground = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        return tv
    }

    func updateNSView(_ nsView: CaptureTextView, context: Context) {
        context.coordinator.parent = self
        if !nsView.hasMarkedText() {
            let desired = isStaging ? stagedText : ""
            if nsView.string != desired {
                context.coordinator.suppressChange = true
                nsView.string = desired
                nsView.setSelectedRange(NSRange(location: (desired as NSString).length, length: 0))
                context.coordinator.suppressChange = false
            }
        }
        let nonceChanged = context.coordinator.lastFocusNonce != focusNonce
        context.coordinator.lastFocusNonce = focusNonce
        if let win = nsView.window {
            let inOtherTextInput = (win.firstResponder is NSTextView) && ((win.firstResponder as? CaptureTextView) == nil)
            if nonceChanged || (win.firstResponder !== nsView && !inOtherTextInput) {
                win.makeFirstResponder(nsView)
                DispatchQueue.main.async { [weak nsView] in
                    guard let nsView, let w = nsView.window else { return }
                    let otherText = (w.firstResponder is NSTextView) && ((w.firstResponder as? CaptureTextView) == nil)
                    if w.firstResponder !== nsView && (!otherText || nonceChanged) {
                        w.makeFirstResponder(nsView)
                    }
                }
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: DatabaseGridSelectionCaptureView
        var suppressChange = false
        var lastFocusNonce: UUID?

        init(parent: DatabaseGridSelectionCaptureView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard !suppressChange, let tv = notification.object as? NSTextView else { return }
            parent.onTypeText(tv.string)
        }
    }

    final class CaptureTextView: NSTextView {
        var backingStorage: NSTextStorage?
        weak var coordinator: Coordinator?

        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self, let win = self.window else { return }
                win.makeFirstResponder(self)
            }
        }

        override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
            super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
            if let coord = coordinator, !coord.suppressChange {
                coord.parent.onTypeText(self.string)
            }
        }

        override func keyDown(with event: NSEvent) {
            guard let parent = coordinator?.parent else { super.keyDown(with: event); return }
            if hasMarkedText() {
                super.keyDown(with: event)
                return
            }
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if flags == .command {
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "c": parent.onCopy(); return
                case "v": parent.onPaste(); return
                case "a": parent.onSelectAll(); return
                case "s": parent.onSaveAll(); return
                case "n": parent.onAddRow(); return
                default: break
                }
                if event.keyCode == 51 { // Cmd+Delete -> Set NULL
                    parent.onSetNull()
                    return
                }
            }
            switch event.keyCode {
            case 36, 76: // Return / Keypad Enter
                parent.onCommit()
                return
            case 48: // Tab / Shift+Tab
                if flags.isEmpty || flags == .shift {
                    parent.onTab(flags == .shift)
                    return
                }
            case 53: // Escape
                parent.onEscape()
                return
            case 117: // Forward Delete -> Set NULL when not staging text
                if !parent.isStaging {
                    parent.onSetNull()
                    return
                }
            case 51: // Backspace when not yet staging -> start staging empty string
                if !parent.isStaging && flags.isEmpty {
                    parent.onTypeText("")
                    return
                }
            case 123: // Left
                if !parent.isStaging && (flags.isEmpty || flags == .shift) {
                    parent.onMove(0, -1, flags == .shift); return
                }
            case 124: // Right
                if !parent.isStaging && (flags.isEmpty || flags == .shift) {
                    parent.onMove(0, 1, flags == .shift); return
                }
            case 126: // Up
                if !parent.isStaging && (flags.isEmpty || flags == .shift) {
                    parent.onMove(-1, 0, flags == .shift); return
                }
            case 125: // Down
                if !parent.isStaging && (flags.isEmpty || flags == .shift) {
                    parent.onMove(1, 0, flags == .shift); return
                }
            default:
                break
            }
            super.keyDown(with: event)
        }
    }
}
