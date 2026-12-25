import AppKit
import SwiftUI

@propertyWrapper
struct APIViewLocalization: DynamicProperty {
    @Environment(\.locale) var locale

    var wrappedValue: Self { self }

    func callAsFunction(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }
}

struct APITextInput: View {
    @APIViewLocalization private var localized
    @Binding var text: String
    let label: LocalizedStringResource
    var body: some View {
        TextEditor(text: $text).font(.system(size: 12, design: .monospaced)).scrollContentBackground(.hidden)
            .padding(5).background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 5))
            .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track).allowsHitTesting(false) }
            .accessibilityLabel(Text(label))
    }
}

@MainActor
private final class APICodeMenuActionBox: NSObject {
    let action: @MainActor () -> Void
    init(_ action: @escaping @MainActor () -> Void) {
        self.action = action
    }
    @objc func invoke(_ sender: NSMenuItem) {
        action()
    }
}

private final class APICodeTextView: NSTextView {
    var unfoldedText: String?
    var toggleFold: ((Bool?) -> Bool)?
    var entityActions: ((String) -> [WorkbenchPopupItem])?
    private var menuActionBoxes: [APICodeMenuActionBox] = []

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .option, .shift, .control]) == [.command, .option],
           let key = event.charactersIgnoringModifiers, key == "[" || key == "]",
           toggleFold?(key == "[") == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func copy(_ sender: Any?) {
        if let unfoldedText, selectedRange() == NSRange(location: 0, length: textStorage?.length ?? 0) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(unfoldedText, forType: .string)
        } else { super.copy(sender) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let baseMenu = super.menu(for: event)
        menuActionBoxes.removeAll()
        let range = selectedRange()
        guard let entityActions, range.length > 0,
              let storageLength = textStorage?.length,
              NSMaxRange(range) <= storageLength else {
            return baseMenu
        }
        let selectedText = (string as NSString).substring(with: range)
        let extraItems = entityActions(selectedText)
        guard !extraItems.isEmpty else { return baseMenu }

        let menu = baseMenu ?? NSMenu()
        if !menu.items.isEmpty {
            menu.addItem(.separator())
        }
        for (idx, item) in extraItems.enumerated() {
            if idx > 0 && item.separator {
                menu.addItem(.separator())
            }
            let box = APICodeMenuActionBox(item.action)
            menuActionBoxes.append(box)
            let menuItem = NSMenuItem(title: item.title, action: #selector(APICodeMenuActionBox.invoke(_:)), keyEquivalent: "")
            menuItem.target = box
            menuItem.isEnabled = item.enabled
            if let symbol = item.icon {
                menuItem.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            }
            menu.addItem(menuItem)
        }
        return menu
    }
}

struct APICodeEditor: NSViewRepresentable {
    @Binding var text: String
    let syntax: SFTPTextSyntax
    let label: LocalizedStringResource
    var readOnly = false
    var folding: WorkbenchLineGutter.Folding?
    var unfoldedText: String?
    var entityActions: ((String) -> [WorkbenchPopupItem])? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let input = APICodeTextView(usingTextLayoutManager: false)
        input.layoutManager?.allowsNonContiguousLayout = true
        input.isEditable = !readOnly
        input.isSelectable = true
        input.isRichText = false
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.isAutomaticTextReplacementEnabled = false
        input.isAutomaticLinkDetectionEnabled = false
        input.isContinuousSpellCheckingEnabled = false
        input.allowsUndo = !readOnly
        input.isVerticallyResizable = true
        input.autoresizingMask = [.width]
        input.textContainer?.widthTracksTextView = true
        input.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        input.textContainerInset = NSSize(width: 6, height: 7)
        input.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        input.textColor = PanelPalette.Native.ink
        input.insertionPointColor = PanelPalette.Native.ink
        input.backgroundColor = PanelPalette.Native.listing
        input.setAccessibilityLabel(WorkbenchLocalization.string(label, locale: context.environment.locale))
        scroll.documentView = input
        let gutter = WorkbenchLineGutter(scroll: scroll, text: input)
        scroll.verticalRulerView = gutter
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        if readOnly { gutter.activeLine = -1 }
        context.coordinator.attach(input: input, scroll: scroll, gutter: gutter)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let input = scroll.documentView as? APICodeTextView else { return }
        let coordinator = context.coordinator
        coordinator.text = readOnly ? nil : $text
        let syntaxChanged = coordinator.syntax != syntax
        let foldingChanged = coordinator.configure(folding: folding, input: input, locale: context.environment.locale)
        coordinator.syntax = syntax
        input.unfoldedText = unfoldedText
        input.entityActions = entityActions
        input.setAccessibilityLabel(WorkbenchLocalization.string(label, locale: context.environment.locale))
        if input.string != text {
            let selection = input.selectedRange()
            let origin = scroll.contentView.bounds.origin
            input.string = text
            coordinator.undo.removeAllActions()
            input.setSelectedRange(NSRange(location: min(selection.location, input.textStorage?.length ?? 0), length: 0))
            if folding != nil, origin.y > 0 {
                let clip = scroll.contentView
                clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
                scroll.reflectScrolledClipView(clip)
            }
            coordinator.decorate(input)
        } else if syntaxChanged || foldingChanged { coordinator.decorate(input) }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>?
        var syntax: SFTPTextSyntax?
        let undo = UndoManager()
        private weak var input: NSTextView?
        private weak var scroll: NSScrollView?
        private weak var gutter: WorkbenchLineGutter?
        private var analysis: Task<Void, Never>?
        private var tokens: [SFTPTextSyntax.Token] = []
        private var painted: NSRange?

        func attach(input: NSTextView, scroll: NSScrollView, gutter: WorkbenchLineGutter) {
            self.input = input; self.scroll = scroll; self.gutter = gutter
            input.delegate = self
            let clip = scroll.contentView
            clip.postsBoundsChangedNotifications = true
            clip.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged), name: NSView.boundsDidChangeNotification, object: clip)
            NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged), name: NSView.frameDidChangeNotification, object: clip)
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            analysis?.cancel()
            input?.delegate = nil
        }

        private var accessibilityLocale: Locale?

        fileprivate func configure(folding: WorkbenchLineGutter.Folding?, input: APICodeTextView, locale: Locale) -> Bool {
            let changed = (gutter?.folding != nil) != (folding != nil)
            gutter?.folding = folding
            if changed || accessibilityLocale != locale {
                accessibilityLocale = locale
                if folding != nil {
                    input.toggleFold = { [weak gutter, weak input] collapse in
                        guard let input else { return false }
                        return gutter?.toggleFold(atCharacter: input.selectedRange().location, collapse: collapse) ?? false
                    }
                    input.setAccessibilityHelp(WorkbenchLocalization.string("点击行号旁的箭头折叠或展开当前 JSON 块。也可按 ⌥⌘[ 或 ⌥⌘]。", locale: locale))
                    input.setAccessibilityCustomActions([
                        NSAccessibilityCustomAction(name: WorkbenchLocalization.string("切换当前 JSON 块", locale: locale)) { [weak input] in input?.toggleFold?(nil) ?? false }
                    ])
                } else {
                    input.toggleFold = nil
                    input.setAccessibilityHelp(nil)
                    input.setAccessibilityCustomActions(nil)
                }
            }
            return changed
        }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        func textDidChange(_ notification: Notification) {
            guard let input, let text else { return }
            text.wrappedValue = input.string
            decorate(input)
        }

        func decorate(_ input: NSTextView) {
            analysis?.cancel()
            tokens = []
            let length = input.textStorage?.length ?? 0
            if painted != nil {
                input.layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: length))
                painted = nil
            }
            guard length <= 2 * 1024 * 1024 else { gutter?.clearLines(); return }
            let source = input.string
            let syntax = self.syntax ?? .plain
            let literalLineBreaks = gutter?.folding != nil
            analysis = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
                let worker = Task.detached(priority: .userInitiated) {
                    let lines = literalLineBreaks ? SFTPTextLines(lfSeparated: source) : SFTPTextLines(source)
                    return (lines, syntax.tokens(in: source))
                }
                let (lines, tokens) = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                guard let self, !Task.isCancelled else { return }
                self.tokens = tokens
                self.gutter?.setLines(lines, firstLine: 1, total: lines.starts.count, lastPage: true)
                self.viewportChanged()
            }
        }

        @objc private func viewportChanged() {
            gutter?.needsDisplay = true
            guard !tokens.isEmpty, let input, let scroll, let layout = input.layoutManager,
                  let container = input.textContainer, let length = input.textStorage?.length else { return }
            let visible = scroll.documentVisibleRect.offsetBy(dx: -input.textContainerOrigin.x, dy: -input.textContainerOrigin.y)
            guard visible.width > 0, visible.height > 0 else { return }
            let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
            guard glyphs.length > 0 else { return }
            let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            if let painted, painted.location <= characters.location, NSMaxRange(painted) >= NSMaxRange(characters) { return }
            if let painted { layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: painted) }
            let start = max(0, characters.location - 1024)
            let end = min(length, NSMaxRange(characters) + 1024)
            let range = NSRange(location: start, length: end - start)
            painted = range
            var low = 0, high = tokens.count
            while low < high {
                let mid = low + (high - low) / 2
                if NSMaxRange(tokens[mid].range) <= start { low = mid + 1 } else { high = mid }
            }
            while low < tokens.count, tokens[low].range.location < end {
                let token = tokens[low]
                layout.addTemporaryAttribute(.foregroundColor, value: Self.color(token.role), forCharacterRange: NSIntersectionRange(range, token.range))
                low += 1
            }
        }

        private static func color(_ role: SFTPTextSyntax.ColorRole) -> NSColor {
            switch role {
            case .key, .section, .keyword: PanelPalette.Native.accent
            case .string: PanelPalette.Native.good
            case .number: PanelPalette.Native.warning
            case .comment: PanelPalette.Native.muted
            }
        }
    }
}

struct APIFieldRows: View {
    @APIViewLocalization private var localized
    let label: LocalizedStringResource
    @Binding var items: [APIField]
    var files = false
    var automatic: [APITransport.Header] = []
    @State private var showAutomatic = true
    @State private var draft = APIField()
    private let limit = 256

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(label).fontWeight(.semibold)
                Spacer(minLength: 0)
                if !automatic.isEmpty {
                    WorkbenchAction(showAutomatic ? "隐藏自动请求头" : "显示自动请求头 (\(automatic.count))", compact: true) {
                        showAutomatic.toggle()
                    }
                }
            }
            LazyVStack(spacing: 0) {
                columns {
                    Color.clear
                } key: {
                    Text("名称")
                } value: {
                    Text("值")
                } note: {
                    Text("说明")
                } action: {
                    Color.clear
                }.fontWeight(.medium).foregroundStyle(PanelPalette.muted).background(PanelPalette.surface)
                rule
                if showAutomatic {
                    ForEach(automatic, id: \.name) { header in
                        columns {
                            Image(systemName: "checkmark").accessibilityHidden(true)
                        } key: {
                            Text(verbatim: header.name).lineLimit(1).textSelection(.enabled)
                        } value: {
                            Text(verbatim: header.value).lineLimit(1).help(header.value).textSelection(.enabled)
                        } note: {
                            Text("自动生成").lineLimit(1)
                        } action: {
                            Color.clear
                        }.foregroundStyle(PanelPalette.muted)
                        rule
                    }
                }
                ForEach(items + (items.count < limit ? [draft] : [])) { row in
                    editRow(row, item: binding(for: row), adding: row.id == draft.id)
                    if row.id != draft.id { rule }
                }
            }.background(PanelPalette.listing)
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track).allowsHitTesting(false) }
            if items.count >= limit { Text("最多可编辑 256 行；可删除不用的字段。").foregroundStyle(PanelPalette.muted) }
        }
    }

    private var rule: some View { Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true) }

    private func columns<Check: View, Key: View, Value: View, Note: View, Action: View>(
        @ViewBuilder check: () -> Check, @ViewBuilder key: () -> Key, @ViewBuilder value: () -> Value,
        @ViewBuilder note: () -> Note, @ViewBuilder action: () -> Action
    ) -> some View {
        APITableRowLayout {
            ZStack { check() }
            cell(key())
            cell(value())
            cell(note())
            ZStack { action() }
        }
    }

    private func cell<Content: View>(_ content: Content) -> some View {
        content.padding(.horizontal, 7).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .overlay(alignment: .leading) { Rectangle().fill(PanelPalette.track).frame(width: 1).allowsHitTesting(false) }
    }

    private func editRow(_ row: APIField, item: Binding<APIField>, adding: Bool) -> some View {
        columns {
            if !adding {
                WorkbenchCheckToggleButton(
                    isOn: item.enabled,
                    accessibilityLabel: "启用字段"
                )
            } else { Image(systemName: "plus").foregroundStyle(PanelPalette.muted).accessibilityHidden(true) }
        } key: {
            APITableInput(label: "名称", text: item.key)
        } value: {
            HStack(spacing: 4) {
                if files, let path = row.filePath {
                    Text(verbatim: URL(fileURLWithPath: path).lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Button("移除文件", systemImage: "xmark") { item.wrappedValue.filePath = nil }
                        .labelStyle(.iconOnly).buttonStyle(.plain).help("移除文件")
                } else {
                    if row.suppressesHeader == true {
                        Text("cURL 请求头抑制").foregroundStyle(PanelPalette.muted).lineLimit(1)
                    } else {
                        APITableInput(label: "值", text: Binding(get: { item.wrappedValue.value }, set: { value in
                            item.wrappedValue.value = value
                            item.wrappedValue.usesLiteralHeaderValue = nil
                        }))
                    }
                    if files {
                        Button("选择文件", systemImage: "paperclip") {
                            let panel = NSOpenPanel(); panel.allowsMultipleSelection = false
                            panel.canChooseDirectories = false; panel.resolvesAliases = false
                            if panel.runModal() == .OK, let url = panel.url {
                                var updated = item.wrappedValue
                                updated.filePath = url.path; updated.enabled = true
                                item.wrappedValue = updated
                            }
                        }.labelStyle(.iconOnly).buttonStyle(.plain).help("选择文件")
                    }
                }
            }
        } note: {
            APITableInput(label: "说明", text: Binding(get: { item.wrappedValue.note ?? "" }, set: {
                item.wrappedValue.note = $0.isEmpty ? nil : $0
            }))
        } action: {
            if !adding {
                Button("删除字段", systemImage: "trash") { items.removeAll { $0.id == row.id } }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(PanelPalette.muted).help("删除字段")
            }
        }.foregroundStyle(row.enabled ? PanelPalette.ink : PanelPalette.muted)
    }

    private func binding(for row: APIField) -> Binding<APIField> {
        Binding {
            items.first { $0.id == row.id } ?? (draft.id == row.id ? draft : row)
        } set: { updated in
            if let index = items.firstIndex(where: { $0.id == row.id }) {
                items[index] = updated
            } else if draft.id == row.id, items.count < limit {
                if updated.isEmpty && updated.note == nil { draft = updated }
                else { items.append(updated); draft = APIField() }
            }
        }
    }
}

/// All rows share the same column geometry; placeholder text never moves the dividers.
private struct APITableRowLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 360, height: 28)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let edge = min(28, bounds.width / 5)
        let field = (bounds.width - 2 * edge) / 3
        var x = bounds.minX
        for (index, view) in subviews.enumerated() {
            let isEdge = index == 0 || index == 4
            let width = isEdge ? edge : field
            view.place(at: CGPoint(x: isEdge ? x + width / 2 : x, y: bounds.midY),
                       anchor: isEdge ? .center : .leading, proposal: .init(width: width, height: bounds.height))
            x += width
        }
    }
}

private struct APITableInput: View {
    let label: LocalizedStringResource
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        TextField(label, text: $text, prompt: Text(label).foregroundStyle(PanelPalette.muted.opacity(0.7)))
            .textFieldStyle(.plain).focused($focused).padding(.vertical, 4)
            .overlay(alignment: .bottom) {
                Rectangle().fill(focused ? PanelPalette.accent : .clear).frame(height: 1).allowsHitTesting(false)
            }
    }
}
