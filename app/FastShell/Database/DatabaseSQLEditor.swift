import AppKit
import SwiftUI
import WorkbenchConnectors

struct DatabaseSQLEditor: View {
    @Binding var sql: String
    let dialect: DatabaseSQLDialect
    let relations: [DatabaseSQLRelation]
    let metadataRevision: UUID?
    let loadColumns: @MainActor (JDBCObject) async -> [String]
    let onRun: (String) -> Void

    var body: some View {
        SQLTextSurface(sql: $sql, dialect: dialect, relations: relations, metadataRevision: metadataRevision,
                       loadColumns: loadColumns, onRun: onRun)
    }
}

private struct SQLTextSurface: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    @Binding var sql: String
    let dialect: DatabaseSQLDialect
    let relations: [DatabaseSQLRelation]
    let metadataRevision: UUID?
    let loadColumns: @MainActor (JDBCObject) async -> [String]
    let onRun: (String) -> Void

    func makeNSView(context: Context) -> SQLTextPane { SQLTextPane() }

    func updateNSView(_ view: SQLTextPane, context: Context) {
        let binding = $sql
        view.onChange = { binding.wrappedValue = $0 }
        view.onRun = onRun
        view.loadColumns = loadColumns
        view.update(sql: sql, dialect: dialect, relations: relations, metadataRevision: metadataRevision, enabled: isEnabled)
    }
}

private final class SQLTextPane: NSView, NSTextViewDelegate {
    private let scroll = NSScrollView()
    private let editor = SQLNativeTextView(usingTextLayoutManager: false)
    private let history = UndoManager()
    private let popup = SQLCompletionPopup()
    private let completionCount = NSTextField(labelWithString: "")
    private let outline = CALayer()
    private lazy var rows = (0..<8).map { _ in SQLCompletionRow() }
    private var firstChoice = 0
    private var visibleChoices = 0
    private var scrollRemainder: CGFloat = 0
    private let ink = PanelPalette.Native.ink
    private let accent = PanelPalette.Native.accent
    private let track = PanelPalette.Native.track
    private var dialect: DatabaseSQLDialect = .sqlite
    private var document = SQLLexedText("", dialect: .sqlite)
    private var relations: [DatabaseSQLRelation] = []
    private var metadataRevision: UUID?
    private var columnObjects: Set<JDBCObject> = []
    private var columns: [JDBCObject: [String]] = [:]
    private var columnTask: Task<Void, Never>?
    private var deferredSQL: String?
    private var replacing = false
    private var wantsCompletions = false
    private var completion: SQLLexedText.Completion?
    private var choices: [SQLChoice] = []
    private var uniqueTable: SQLChoice?
    private var selectedChoice: Int?
    var onChange: ((String) -> Void)?
    var onRun: ((String) -> Void)?
    var loadColumns: (@MainActor (JDBCObject) async -> [String])?

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true

        // Use TextKit 1 temporary attributes: highlighting stays out of the document and undo stack.
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.lineFragmentPadding = 0
        editor.delegate = self
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isAutomaticTextCompletionEnabled = false
        editor.smartInsertDeleteEnabled = false
        editor.drawsBackground = false
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        editor.font = font
        editor.textColor = ink
        editor.insertionPointColor = accent
        editor.selectedTextAttributes = [.backgroundColor: PanelPalette.Native.selected]
        editor.textContainerInset = NSSize(width: 12, height: 10)
        editor.defaultParagraphStyle = {
            let style = NSMutableParagraphStyle()
            style.tabStops = []
            style.defaultTabInterval = ceil(("    " as NSString).size(withAttributes: [.font: font]).width)
            return style
        }()
        editor.minSize = .zero
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.setAccessibilityLabel(WorkbenchLocalization.string("SQL 编辑器"))
        editor.setAccessibilityHelp(WorkbenchLocalization.string("按 Command-Return 运行所选 SQL；未选择时运行全部。"))
        editor.handleKey = { [weak self] event in self?.handleKey(event) ?? false }
        editor.compositionChanged = { [weak self] in self?.compositionChanged() }
        editor.focusChanged = { [weak self] focused in
            self?.updateOutline(focused: focused)
            if !focused { self?.closeCompletions() }
        }

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = editor
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        addSubview(scroll)

        popup.wantsLayer = true
        popup.layer?.borderWidth = 1
        popup.layer?.cornerRadius = 6
        popup.isHidden = true
        addSubview(popup)
        for row in rows { popup.addSubview(row) }
        completionCount.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        completionCount.textColor = PanelPalette.Native.muted
        completionCount.alignment = .right
        popup.addSubview(completionCount)
        popup.onScroll = { [weak self] event in self?.scrollChoices(event) ?? false }

        outline.cornerRadius = 6
        outline.borderWidth = 1
        layer?.addSublayer(outline)
        updateLayerColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLayerColors()
        editor.needsDisplay = true
    }

    private func updateLayerColors() {
        // Core Animation retains concrete CGColors, not appearance-aware NSColors.
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = PanelPalette.Native.listing.cgColor
            popup.layer?.backgroundColor = PanelPalette.Native.surface.cgColor
            popup.layer?.borderColor = track.cgColor
        }
        updateOutline(focused: window?.firstResponder === editor)
    }

    private func updateOutline(focused: Bool) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            outline.borderColor = (focused ? accent : track).cgColor
        }
    }

    required init?(coder: NSCoder) { nil }

    func update(sql: String, dialect: DatabaseSQLDialect, relations: [DatabaseSQLRelation], metadataRevision: UUID?, enabled: Bool) {
        self.dialect = dialect
        let catalogChanged = self.relations != relations || self.metadataRevision != metadataRevision
        if catalogChanged {
            self.relations = relations
            self.metadataRevision = metadataRevision
            requestColumns(for: [])
        }
        if editor.isEditable != enabled {
            editor.isEditable = enabled
            if !enabled { closeCompletions() }
        }
        if editor.isComposing {
            deferredSQL = document.hasSource(sql) ? nil : sql
        } else if !document.hasSource(sql) {
            replaceDocument(with: sql)
        } else if document.dialect != dialect {
            document = SQLLexedText(sql, dialect: dialect)
            recolor()
            refreshCompletions()
        } else if catalogChanged {
            refreshCompletions()
        }
    }

    private func replaceDocument(with sql: String) {
        deferredSQL = nil
        replacing = true
        defer { replacing = false }
        closeCompletions()
        let oldSelection = editor.selectedRanges
        let origin = scroll.contentView.bounds.origin
        editor.string = sql
        document = SQLLexedText(sql, dialect: dialect)
        let text = sql as NSString
        editor.selectedRanges = oldSelection.map { selection in
            let range = selection.rangeValue
            func boundary(_ position: Int, roundUp: Bool) -> Int {
                guard position < text.length else { return text.length }
                let cluster = text.rangeOfComposedCharacterSequence(at: position)
                if position == cluster.location { return position }
                return roundUp ? NSMaxRange(cluster) : cluster.location
            }
            let start = boundary(range.location, roundUp: false)
            let end = range.length == 0 ? start : boundary(NSMaxRange(range), roundUp: true)
            return NSValue(range: NSRange(location: start, length: end - start))
        }
        recolor()
        scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(NSRect(origin: origin, size: scroll.contentView.bounds.size)).origin)
        scroll.reflectScrolledClipView(scroll.contentView)
        history.removeAllActions()
    }

    func undoManager(for view: NSTextView) -> UndoManager? { history }

    func textDidChange(_ notification: Notification) {
        guard !editor.isComposing else { closeCompletions(); return }
        acceptEditorChange()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !replacing else { return }
        refreshCompletions()
    }

    private func compositionChanged() {
        if editor.isComposing { closeCompletions() }
        else if let deferredSQL { replaceDocument(with: deferredSQL) }
        else { acceptEditorChange() }
    }

    private func acceptEditorChange() {
        let sql = editor.string
        guard !replacing else { return }
        let textChanged = !document.hasSource(sql)
        guard textChanged || document.dialect != dialect else { return }
        document = SQLLexedText(sql, dialect: dialect)
        recolor()
        if textChanged { wantsCompletions = true }
        refreshCompletions()
        if textChanged { onChange?(sql) }
    }

    private func recolor() {
        guard let layout = editor.layoutManager else { return }
        let entire = NSRange(location: 0, length: document.length)
        layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: entire)
        let comment = PanelPalette.Native.syntaxComment
        let literal = PanelPalette.Native.good
        let number = PanelPalette.Native.warning
        for token in document.tokens {
            let color: NSColor
            switch token.kind {
            case .keyword: color = accent
            case .comment: color = comment
            case .string: color = literal
            case .number: color = number
            default: continue
            }
            layout.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: token.range)
        }
    }

    private func refreshCompletions() {
        let previous = completion
        let previouslySelected = selectedChoice.flatMap { choices.indices.contains($0) ? choices[$0] : nil }
        completion = nil
        choices = []
        uniqueTable = nil
        selectedChoice = nil
        defer { needsLayout = true }
        let selection = editor.selectedRange()
        guard wantsCompletions, editor.isEditable, !editor.isComposing,
              editor.selectedRanges.count == 1, selection.length == 0,
              let context = document.completion(at: selection.location) else {
            requestColumns(for: [])
            return
        }
        completion = context
        let relationChoices = context.relationChoices(from: relations, dialect: document.dialect)
        if !context.prefix.isEmpty, relationChoices.count == 1, let candidate = relationChoices.first {
            uniqueTable = candidate
        }
        let fields = context.fieldSources(from: relations, dialect: document.dialect)
        requestColumns(for: fields.map(\.relation.object))
        let fieldChoices = context.fieldChoices(from: fields, columns: columns, dialect: document.dialect)
        choices = relationChoices + fieldChoices + context.keywordChoices
        if previous == context {
            if let previouslySelected { selectedChoice = choices.firstIndex(of: previouslySelected) }
        } else {
            firstChoice = 0
            scrollRemainder = 0
        }
    }

    private func requestColumns(for objects: [JDBCObject]) {
        let wanted = Set(objects)
        guard wanted != columnObjects else { return }
        columnTask?.cancel()
        columnObjects = wanted
        columns = columns.filter { wanted.contains($0.key) }
        var seen: Set<JDBCObject> = []
        let pending = objects.filter { columns[$0] == nil && seen.insert($0).inserted }
        guard let loadColumns, !pending.isEmpty else { return }
        columnTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            for object in pending {
                guard !Task.isCancelled, self != nil else { return }
                let names = await loadColumns(object)
                guard !Task.isCancelled, let self else { return }
                self.columns[object] = names
                self.refreshCompletions()
            }
        }
    }

    private func closeCompletions() {
        wantsCompletions = false
        refreshCompletions()
        popup.isHidden = true
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard editor.isEditable, !editor.isComposing else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isReturn, modifiers == .command {
            let selection = editor.selectedRange()
            let selected = selection.length == 0 ? "" : (editor.string as NSString).substring(with: selection)
            let statement = selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? editor.string : selected
            closeCompletions()
            onRun?(statement)
            return true
        }
        guard modifiers.isEmpty else { return false }
        if event.keyCode == 48, let uniqueTable { return apply(uniqueTable) }
        guard !popup.isHidden, !choices.isEmpty else { return false }
        switch event.keyCode {
        case 53: closeCompletions()
        case 125, 126:
            let step = event.keyCode == 125 ? 1 : -1
            let current = selectedChoice ?? (step > 0 ? firstChoice - 1 : firstChoice + visibleChoices)
            let next = (current + step + choices.count) % choices.count
            selectedChoice = next
            if next < firstChoice { firstChoice = next }
            if next >= firstChoice + visibleChoices { firstChoice = next - visibleChoices + 1 }
            needsLayout = true
        case 36, 76:
            guard let selectedChoice else { return false }
            return apply(choices[selectedChoice])
        default: return false
        }
        return true
    }

    private func apply(_ choice: SQLChoice) -> Bool {
        guard let completion, !editor.isComposing, choices.contains(choice) || uniqueTable == choice else { return false }
        let insertion = choice.replacement
        if !document.substring(completion.range).utf8.elementsEqual(insertion.utf8) {
            // insertText keeps completion in AppKit's normal editing/undo path.
            editor.breakUndoCoalescing()
            editor.insertText(insertion, replacementRange: completion.range)
            editor.breakUndoCoalescing()
        }
        closeCompletions()
        return true
    }

    @objc private func scrolled() { needsLayout = true }

    override func layout() {
        super.layout()
        scroll.frame = bounds.insetBy(dx: 1, dy: 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        outline.frame = bounds
        CATransaction.commit()
        positionCompletions()
    }

    private func positionCompletions() {
        guard !choices.isEmpty, let window, window.firstResponder === editor, bounds.width >= 105 else {
            popup.isHidden = true
            return
        }
        let screenCaret = editor.firstRect(forCharacterRange: editor.selectedRange(), actualRange: nil)
        let caret = convert(window.convertFromScreen(screenCaret), from: nil)
        let viewport = convert(scroll.contentView.bounds, from: scroll.contentView)
        guard caret.height > 0, caret.minY < viewport.maxY, caret.maxY > viewport.minY else {
            popup.isHidden = true
            return
        }
        let rowHeight: CGFloat = 23
        let margin: CGFloat = 5
        let chrome: CGFloat = 8
        let below = bounds.maxY - caret.maxY - 2 * margin
        let above = caret.minY - bounds.minY - 2 * margin
        let idealCount = min(rows.count, choices.count)
        let idealHeight = CGFloat(idealCount) * rowHeight + chrome + (choices.count > idealCount ? 16 : 0)
        let openBelow = below >= idealHeight || below >= above
        let available = openBelow ? below : above
        var count = min(idealCount, max(0, Int((available - chrome) / rowHeight)))
        let footer: CGFloat = choices.count > count && available >= rowHeight + chrome + 16 ? 16 : 0
        if footer > 0 { count = min(idealCount, max(0, Int((available - chrome - footer) / rowHeight))) }
        guard count > 0 else { popup.isHidden = true; return }
        visibleChoices = count
        firstChoice = min(firstChoice, choices.count - count)
        let width = min(292, bounds.width - 2 * margin)
        let height = CGFloat(count) * rowHeight + chrome + footer
        completionCount.isHidden = footer == 0
        completionCount.frame = NSRect(x: 8, y: 3, width: width - 16, height: footer)
        completionCount.stringValue = "\(firstChoice + 1)–\(firstChoice + count) / \(choices.count)  ·  ↑↓"
        popup.frame = NSRect(x: min(max(margin, caret.minX), bounds.maxX - width - margin),
                             y: openBelow ? caret.maxY + margin : caret.minY - height - margin,
                             width: width, height: height)
        for (i, row) in rows.enumerated() {
            row.isHidden = i >= count
            guard i < count else { continue }
            let index = firstChoice + i
            let choice = choices[index]
            row.frame = NSRect(x: 4, y: height - 4 - CGFloat(i + 1) * rowHeight, width: width - 8, height: rowHeight)
            row.update(choice, selected: index == selectedChoice, tab: choice == uniqueTable)
            row.actionHandler = { [weak self] in _ = self?.apply(choice) }
        }
        popup.isHidden = false
    }

    private func scrollChoices(_ event: NSEvent) -> Bool {
        guard !popup.isHidden, visibleChoices < choices.count else { return false }
        if event.phase == .began { scrollRemainder = 0 }
        let delta = -event.scrollingDeltaY
        if event.hasPreciseScrollingDeltas {
            scrollRemainder += delta / 23
        } else if delta != 0 {
            scrollRemainder += delta > 0 ? 1 : -1
        }
        let rows = Int(scrollRemainder)
        guard rows != 0 else { return true }
        scrollRemainder -= CGFloat(rows)
        firstChoice = min(choices.count - visibleChoices, max(0, firstChoice + rows))
        selectedChoice = nil
        needsLayout = true
        return true
    }
}

private final class SQLCompletionPopup: NSView {
    var onScroll: ((NSEvent) -> Bool)?
    override func scrollWheel(with event: NSEvent) {
        if onScroll?(event) != true { super.scrollWheel(with: event) }
    }
}

private final class SQLNativeTextView: NSTextView {
    var handleKey: ((NSEvent) -> Bool)?
    var compositionChanged: (() -> Void)?
    var focusChanged: ((Bool) -> Void)?
    private var compositionDepth = 0
    var isComposing: Bool { compositionDepth > 0 || hasMarkedText() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, event.modifierFlags.contains(.command), handleKey?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if handleKey?(event) != true { super.keyDown(with: event) }
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        focusChanged?(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        focusChanged?(false)
        return true
    }

    // AppKit can notify the delegate before it establishes or clears the marked range.
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        duringComposition { super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange) }
    }

    override func unmarkText() {
        duringComposition { super.unmarkText() }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        if isComposing { duringComposition { super.insertText(string, replacementRange: replacementRange) } }
        else { super.insertText(string, replacementRange: replacementRange) }
    }

    private func duringComposition(_ edit: () -> Void) {
        compositionDepth += 1
        edit()
        compositionDepth -= 1
        if compositionDepth == 0 { compositionChanged?() }
    }
}

private final class SQLCompletionRow: NSButton {
    var actionHandler: (() -> Void)?
    private let marker = CALayer()

    override var acceptsFirstResponder: Bool { false }

    init() {
        super.init(frame: .zero)
        isBordered = false
        alignment = .left
        lineBreakMode = .byTruncatingTail
        wantsLayer = true
        layer?.cornerRadius = 3
        marker.isHidden = true
        marker.cornerRadius = 1
        layer?.addSublayer(marker)
        target = self
        action = #selector(activate)
    }

    required init?(coder: NSCoder) { nil }

    func update(_ choice: SQLChoice, selected: Bool, tab: Bool) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let title = NSMutableAttributedString(string: "\u{2002}\(choice.title)", attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: choice.kind == .keyword ? PanelPalette.Native.accent : PanelPalette.Native.ink,
            .paragraphStyle: paragraph
        ])
        title.append(NSAttributedString(string: "\(tab ? "  ⇥" : "")\u{2002}\u{2002}\(choice.detail)", attributes: [
            .font: NSFont.systemFont(ofSize: 10), .foregroundColor: PanelPalette.Native.muted
        ]))
        attributedTitle = title
        marker.frame = CGRect(x: 1, y: 5, width: 2, height: bounds.height - 10)
        marker.isHidden = !selected
        updateLayerColors()
        toolTip = "\(choice.title) · \(choice.detail)"
        setAccessibilityLabel(WorkbenchLocalization.string("\(choice.title)，\(choice.detail)"))
        setAccessibilityHelp(tab ? WorkbenchLocalization.string("按 Tab 补全") : nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLayerColors()
        needsDisplay = true
    }

    private func updateLayerColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            marker.backgroundColor = PanelPalette.Native.accent.cgColor
            layer?.backgroundColor = marker.isHidden ? nil : PanelPalette.Native.selected.cgColor
        }
    }

    @objc private func activate() { actionHandler?() }
}
