import AppKit
import SwiftUI

enum DatabaseSQLDialect {
    case sqlite, postgres, mysql

    func quote(_ identifier: String) -> String {
        let delimiter = self == .mysql ? "`" : "\""
        return delimiter + identifier.replacingOccurrences(of: delimiter, with: delimiter + delimiter) + delimiter
    }
}

struct DatabaseSQLRelation: Hashable {
    let object: JDBCObject
    let qualifier: String?

    var name: String { object.name }
    var detail: String {
        let comment = object.comment.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return comment.isEmpty ? (object.isView ? "视图" : "表") : comment
    }
}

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
    private let ink = NSColor(PanelPalette.ink)
    private let accent = NSColor(PanelPalette.accent)
    private let track = NSColor(PanelPalette.track)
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
        layer?.backgroundColor = NSColor(PanelPalette.listing).cgColor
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
        editor.selectedTextAttributes = [.backgroundColor: NSColor(PanelPalette.selected)]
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
        editor.setAccessibilityLabel("SQL 编辑器")
        editor.setAccessibilityHelp("按 Command-Return 运行所选 SQL；未选择时运行全部。")
        editor.handleKey = { [weak self] event in self?.handleKey(event) ?? false }
        editor.compositionChanged = { [weak self] in self?.compositionChanged() }
        editor.focusChanged = { [weak self] focused in
            self?.outline.borderColor = (focused ? self?.accent : self?.track)?.cgColor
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
        popup.layer?.backgroundColor = NSColor(PanelPalette.surface).cgColor
        popup.layer?.borderColor = track.cgColor
        popup.layer?.borderWidth = 1
        popup.layer?.cornerRadius = 6
        popup.isHidden = true
        addSubview(popup)
        for row in rows { popup.addSubview(row) }
        completionCount.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        completionCount.textColor = NSColor(PanelPalette.muted)
        completionCount.alignment = .right
        popup.addSubview(completionCount)
        popup.onScroll = { [weak self] event in self?.scrollChoices(event) ?? false }

        outline.cornerRadius = 6
        outline.borderWidth = 1
        outline.borderColor = track.cgColor
        layer?.addSublayer(outline)
    }

    required init?(coder: NSCoder) { nil }

    func update(sql: String, dialect: DatabaseSQLDialect, relations: [DatabaseSQLRelation], metadataRevision: UUID?, enabled: Bool) {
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
            replaceDocument(with: sql, dialect: dialect)
        } else if document.dialect != dialect {
            document = SQLLexedText(sql, dialect: dialect)
            recolor()
            refreshCompletions()
        } else if catalogChanged {
            refreshCompletions()
        }
    }

    private func replaceDocument(with sql: String, dialect: DatabaseSQLDialect? = nil) {
        deferredSQL = nil
        replacing = true
        defer { replacing = false }
        closeCompletions()
        let oldSelection = editor.selectedRanges
        let origin = scroll.contentView.bounds.origin
        editor.string = sql
        document = SQLLexedText(sql, dialect: dialect ?? document.dialect)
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
        guard !replacing, !document.hasSource(sql) else { return }
        document = SQLLexedText(sql, dialect: document.dialect)
        recolor()
        wantsCompletions = true
        refreshCompletions()
        onChange?(sql)
    }

    private func recolor() {
        guard let layout = editor.layoutManager else { return }
        let entire = NSRange(location: 0, length: document.length)
        layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: entire)
        let comment = NSColor(PanelPalette.muted).blended(withFraction: 0.26, of: NSColor(PanelPalette.listing)) ?? ink
        let literal = NSColor(PanelPalette.good)
        let number = NSColor(PanelPalette.warning)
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
        let currentText = document.substring(context.range)
        let relationChoices = context.relationChoices(from: relations, dialect: document.dialect)
        if !context.prefix.isEmpty, relationChoices.count == 1, let candidate = relationChoices.first {
            uniqueTable = candidate
        }
        let fields = context.fieldSources(from: relations, dialect: document.dialect)
        requestColumns(for: fields.map(\.relation.object))
        let fieldChoices = context.fieldChoices(from: fields, columns: columns, dialect: document.dialect)
        let keywords = context.keywords.lazy.filter {
            context.matches($0) && currentText.caseInsensitiveCompare($0) != .orderedSame
        }.prefix(rows.count).map { SQLChoice(title: $0, kind: .keyword, detail: "关键字", replacement: $0) }
        choices = relationChoices + fieldChoices + keywords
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

private struct SQLChoice: Equatable {
    enum Kind { case relation, field, keyword }
    let title: String
    let kind: Kind
    let detail: String
    let replacement: String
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
        marker.backgroundColor = NSColor(PanelPalette.accent).cgColor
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
            .foregroundColor: NSColor(choice.kind == .keyword ? PanelPalette.accent : PanelPalette.ink),
            .paragraphStyle: paragraph
        ])
        title.append(NSAttributedString(string: "\(tab ? "  ⇥" : "")\u{2002}\u{2002}\(choice.detail)", attributes: [
            .font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor(PanelPalette.muted)
        ]))
        attributedTitle = title
        layer?.backgroundColor = selected ? NSColor(PanelPalette.selected).cgColor : nil
        marker.frame = CGRect(x: 1, y: 5, width: 2, height: bounds.height - 10)
        marker.isHidden = !selected
        toolTip = "\(choice.title) · \(choice.detail)"
        setAccessibilityLabel("\(choice.title)，\(choice.detail)")
        setAccessibilityHelp(tab ? "按 Tab 补全" : nil)
    }

    @objc private func activate() { actionHandler?() }
}

private struct SQLLexedText {
    struct Token {
        enum Kind {
            case keyword, word, quoted(Character), string, number, comment, symbol
        }

        let kind: Kind
        let range: NSRange
        let closed: Bool
    }

    struct Identifier: Equatable {
        let name: String
        let spelling: String
        let quoted: Bool

        func key(in dialect: DatabaseSQLDialect) -> String {
            if dialect == .sqlite || (dialect == .postgres && !quoted) {
                return String(decoding: name.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }, as: UTF8.self)
            }
            // MySQL table/alias case sensitivity depends on server settings. Only resolve exact spelling.
            return name
        }
    }

    struct Source: Equatable {
        let path: [Identifier]
        let alias: Identifier?
        let start: Int

        var selector: [Identifier] { alias.map { [$0] } ?? path }
    }

    struct FieldSource {
        let relation: DatabaseSQLRelation
        let selector: [Identifier]
        let usesAlias: Bool
    }

    struct Completion: Equatable {
        let range: NSRange
        let prefix: String
        let typed: Identifier?
        let qualifier: [Identifier]
        let expectsRelation: Bool
        let sources: [Source]
        let shadowed: Set<String>?
        let keywords: [String]

        func matches(_ candidate: String) -> Bool {
            prefix.isEmpty || candidate.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil
        }

        private func catalogKey(_ name: String, dialect: DatabaseSQLDialect) -> String {
            Identifier(name: name, spelling: name, quoted: true).key(in: dialect)
        }

        func relationChoices(from relations: [DatabaseSQLRelation], dialect: DatabaseSQLDialect) -> [SQLChoice] {
            guard expectsRelation, qualifier.count <= 1 else { return [] }
            return relations.compactMap { relation in
                guard matches(relation.name) else { return nil }
                if let requested = qualifier.last {
                    guard relation.qualifier.map({ catalogKey($0, dialect: dialect) }) == requested.key(in: dialect) else { return nil }
                }
                let nameKey = catalogKey(relation.name, dialect: dialect)
                guard typed?.key(in: dialect) != nameKey else { return nil }
                let needsQualification = qualifier.isEmpty && shadowed?.contains(nameKey) != false
                if needsQualification && relation.qualifier == nil { return nil }
                let components = qualifier.isEmpty && (dialect == .postgres || needsQualification)
                    ? [relation.qualifier, relation.name].compactMap { $0 } : [relation.name]
                return SQLChoice(title: components.joined(separator: "."), kind: .relation, detail: relation.detail,
                                 replacement: components.map(dialect.quote).joined(separator: "."))
            }
        }

        func fieldSources(from relations: [DatabaseSQLRelation], dialect: DatabaseSQLDialect) -> [FieldSource] {
            guard !expectsRelation, !sources.isEmpty, sources.allSatisfy({ !$0.selector.isEmpty }) else { return [] }
            let requested = qualifier.map { $0.key(in: dialect) }
            func canSelect(_ path: [String], source: Source) -> Bool {
                let key = source.selector.map { $0.key(in: dialect) }
                return key == path || (path.count == 1 && key.last == path.last)
            }
            return sources.compactMap { source in
                guard let table = source.path.last, source.path.count <= 2 else { return nil }
                let tableKey = table.key(in: dialect)
                let schema = source.path.count == 2 ? source.path.first?.key(in: dialect) : nil
                guard schema != nil || shadowed?.contains(tableKey) == false else { return nil }
                if !requested.isEmpty {
                    guard canSelect(requested, source: source),
                          sources.filter({ canSelect(requested, source: $0) }).count == 1 else { return nil }
                } else if sources.count > 1 {
                    let key = source.selector.map { $0.key(in: dialect) }
                    guard sources.filter({ canSelect(key, source: $0) }).count == 1 else { return nil }
                }
                let matched = relations.filter { relation in
                    catalogKey(relation.name, dialect: dialect) == tableKey &&
                        (schema == nil || relation.qualifier.map { catalogKey($0, dialect: dialect) } == schema)
                }
                guard matched.count == 1, let relation = matched.first else { return nil }
                return FieldSource(relation: relation, selector: source.selector, usesAlias: source.alias != nil)
            }
        }

        func fieldChoices(from resolved: [FieldSource], columns: [JDBCObject: [String]], dialect: DatabaseSQLDialect) -> [SQLChoice] {
            var choices: [SQLChoice] = []
            var seen: Set<String> = []
            for fieldSource in resolved {
                let selector = qualifier.isEmpty ? fieldSource.selector : qualifier
                let label = selector.map(\.spelling).joined(separator: ".")
                let prepend = qualifier.isEmpty && (sources.count > 1 || fieldSource.usesAlias)
                for column in columns[fieldSource.relation.object] ?? [] where matches(column) {
                    let typedMatches = typed.map { identifier in
                        // MySQL column names (unlike table names) are case insensitive.
                        dialect == .mysql ? identifier.name.caseInsensitiveCompare(column) == .orderedSame
                            : identifier.key(in: dialect) == catalogKey(column, dialect: dialect)
                    } ?? false
                    guard !typedMatches || (prepend && sources.count > 1) else { continue }
                    let replacement = (prepend ? label + "." : "") + dialect.quote(column)
                    guard seen.insert(replacement).inserted else { continue }
                    choices.append(SQLChoice(title: label + "." + column, kind: .field, detail: "字段", replacement: replacement))
                }
            }
            return choices
        }
    }

    let source: String
    let dialect: DatabaseSQLDialect
    private let text: NSString
    let tokens: [Token]
    private let groups: [Int: Int]
    var length: Int { text.length }

    private static let sqlitePattern = pattern(for: .sqlite)
    private static let postgresPattern = pattern(for: .postgres)
    private static let mysqlPattern = pattern(for: .mysql)

    // MySQL normally treats double quotes as strings, not identifiers (ANSI_QUOTES is not known here).
    private static func pattern(for dialect: DatabaseSQLDialect) -> NSRegularExpression {
        let line = dialect == .mysql ? #"(?:--(?=[\s\p{Cc}]|\z)|\x23)"# : "--"
        let single = dialect == .mysql ? #"(?:\\[\s\S]|''|[^'\\])*"# : #"(?:''|[^'])*"#
        let double = dialect == .mysql ? #"(?:\\[\s\S]|""|[^"\\])*"# : #"(?:""|[^"])*"#
        return try! NSRegularExpression(pattern: #"""
            (?<line>\#(line)[^\r\n\u0085\p{Zl}\p{Zp}]*)
            |(?<block>/\*[\s\S]*?(?<blockEnd>\*/|\z))
            |(?<escapeString>[Ee]'(?:\\[\s\S]|''|[^'\\])*(?<escapeEnd>'|\\?\z))
            |(?<string>'\#(single)(?<stringEnd>'|\\?\z))
            |(?<dollarString>(?<dollar>\$(?:[\p{L}_][\p{L}\p{N}_]*)?\$)[\s\S]*?(?<dollarEnd>\k<dollar>|\z))
            |(?<double>"\#(double)(?<doubleEnd>"|\\?\z))
            |(?<backtick>`(?:``|[^`])*(?<backtickEnd>`|\z))
            |(?<bracket>\[(?:\]\]|[^\]])*(?<bracketEnd>\]|\z))
            |(?<number>0[xX][0-9a-fA-F]+|0[bB][01]+|(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?)
            |(?<word>[\p{L}\p{Nl}_][\p{L}\p{N}\p{M}\p{Join_Control}_$]*)
            |[^\s]
            """#.split(separator: "\n").filter { line in
                if dialect != .postgres, line.contains("?<escapeString>") || line.contains("?<dollarString>") { return false }
                if dialect != .sqlite, line.contains("?<bracket>") { return false }
                if dialect == .postgres, line.contains("?<backtick>") { return false }
                return true
            }.joined(separator: "\n"), options: [.allowCommentsAndWhitespace])
    }

    private static let statements = "SELECT WITH INSERT UPDATE DELETE CREATE ALTER DROP TRUNCATE EXPLAIN REPLACE VALUES PRAGMA BEGIN COMMIT ROLLBACK".split(separator: " ").map(String.init)
    private static let clauses = "FROM JOIN WHERE GROUP BY HAVING ORDER LIMIT OFFSET FETCH UNION INTERSECT EXCEPT RETURNING SET ON USING AS INTO DISTINCT ALL ASC DESC AND OR NOT IN IS NULL LIKE BETWEEN EXISTS CASE WHEN THEN ELSE END OVER PARTITION INNER LEFT RIGHT FULL CROSS NATURAL OUTER TABLE VIEW INDEX DATABASE SCHEMA TEMP TEMPORARY RECURSIVE TRUE FALSE DEFAULT PRIMARY KEY FOREIGN REFERENCES UNIQUE CHECK CONSTRAINT IF ADD COLUMN CASCADE RESTRICT COALESCE COUNT SUM AVG MIN MAX".split(separator: " ").map(String.init)
    private static let vocabulary = Set(statements + clauses)
    private static let relations: Set<String> = ["FROM", "JOIN", "INTO", "UPDATE", "TABLE", "REFERENCES", "TRUNCATE"]
    private static let setOperators: Set<String> = ["UNION", "INTERSECT", "EXCEPT"]
    private static let expressionClauses: Set<String> = ["SELECT", "ON", "WHERE", "GROUP", "HAVING", "ORDER", "QUALIFY"]
    private static let sourceClauses: Set<String> = ["FROM", "JOIN"]
    private static let otherClauses: Set<String> = ["USING", "LIMIT", "OFFSET", "FETCH", "WINDOW", "FOR", "SET", "VALUES", "RETURNING", "INTO"]
    private static let aliasStops = expressionClauses.union(sourceClauses).union(otherClauses).union(setOperators).union([
        "AS", "WITH", "INNER", "LEFT", "RIGHT", "FULL", "OUTER", "CROSS", "NATURAL", "STRAIGHT_JOIN", "INDEXED", "NOT", "USE", "FORCE", "IGNORE", "TABLESAMPLE", "PARTITION", "LATERAL", "ONLY", "PROCEDURE", "LOCK"
    ])

    init(_ source: String, dialect: DatabaseSQLDialect) {
        self.source = source
        self.dialect = dialect
        let text = source as NSString
        self.text = text
        let pattern = switch dialect {
        case .sqlite: Self.sqlitePattern
        case .postgres: Self.postgresPattern
        case .mysql: Self.mysqlPattern
        }
        var lexed: [Token] = []
        var start = 0
        while start < text.length {
            var restart: Int?
            pattern.enumerateMatches(in: source, range: NSRange(location: start, length: text.length - start)) { match, _, stop in
                guard let match else { return }
                func has(_ group: String) -> Bool { match.range(withName: group).location != NSNotFound }
                func closed(_ group: String) -> Bool {
                    let range = match.range(withName: group)
                    return range.length > 0 && text.character(at: range.location) != 92 // trailing escape, not a delimiter
                }
                let kind: Token.Kind
                let isClosed: Bool
                if has("line") { kind = .comment; isClosed = false }
                else if has("block") {
                    if dialect == .postgres, let extended = Self.nestedComment(text, range: match.range) {
                        lexed.append(extended)
                        restart = NSMaxRange(extended.range)
                        stop.pointee = true
                        return
                    }
                    kind = .comment; isClosed = closed("blockEnd")
                } else if has("string") { kind = .string; isClosed = closed("stringEnd") }
                else if has("escapeString") { kind = .string; isClosed = closed("escapeEnd") }
                else if has("dollarString") { kind = .string; isClosed = closed("dollarEnd") }
                else if has("double") { kind = dialect == .mysql ? .string : .quoted("\""); isClosed = closed("doubleEnd") }
                else if has("backtick") { kind = .quoted("`"); isClosed = closed("backtickEnd") }
                else if has("bracket") { kind = .quoted("["); isClosed = closed("bracketEnd") }
                else if has("number") { kind = .number; isClosed = true }
                else if has("word") {
                    kind = Self.vocabulary.contains(text.substring(with: match.range).uppercased()) ? .keyword : .word
                    isClosed = true
                } else { kind = .symbol; isClosed = true }
                lexed.append(Token(kind: kind, range: match.range, closed: isClosed))
            }
            guard let restart else { break }
            start = restart
        }
        tokens = lexed
        var opens: [Int] = []
        var pairs: [Int: Int] = [:]
        for (index, token) in lexed.enumerated() {
            guard case .symbol = token.kind else { continue }
            switch text.character(at: token.range.location) {
            case 40: opens.append(index)
            case 41: if let open = opens.popLast() { pairs[open] = index }
            default: break
            }
        }
        groups = pairs
    }

    private static func nestedComment(_ text: NSString, range: NSRange) -> Token? {
        guard range.length > 2, text.range(of: "/*", range: NSRange(location: range.location + 2, length: range.length - 2)).location != NSNotFound else { return nil }
        var offset = range.location + 2
        var depth = 1
        while offset + 1 < text.length {
            let pair = (text.character(at: offset), text.character(at: offset + 1))
            switch pair {
            case (47, 42): depth += 1; offset += 2
            case (42, 47):
                depth -= 1
                offset += 2
                if depth == 0 { return Token(kind: .comment, range: NSRange(location: range.location, length: offset - range.location), closed: true) }
            default: offset += 1
            }
        }
        return Token(kind: .comment, range: NSRange(location: range.location, length: text.length - range.location), closed: false)
    }

    func hasSource(_ sql: String) -> Bool { source.utf8.elementsEqual(sql.utf8) }
    func substring(_ range: NSRange) -> String { text.substring(with: range) }

    func completion(at caret: Int) -> Completion? {
        guard (0...length).contains(caret) else { return nil }
        var low = 0, high = tokens.count
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(tokens[mid].range) < caret { low = mid + 1 } else { high = mid }
        }
        var previous = low
        var range = NSRange(location: caret, length: 0)
        var prefix = ""
        var inQuotedIdentifier = false
        var typed: Identifier?
        if tokens.indices.contains(low), tokens[low].range.location <= caret {
            let token = tokens[low]
            let end = NSMaxRange(token.range)
            let interior = caret < end || !token.closed
            switch token.kind {
            case .comment, .string:
                if interior { return nil }
                previous += 1
            case .number: return nil
            case .quoted(let delimiter) where caret > token.range.location && interior:
                inQuotedIdentifier = true
                range = token.range
                let close = delimiter == "[" ? "]" : String(delimiter)
                prefix = substring(NSRange(location: range.location + 1, length: caret - range.location - 1))
                    .replacingOccurrences(of: close + close, with: close)
                if caret + 1 == end, token.closed { typed = identifier(token) }
            case .keyword, .word:
                range = token.range
                prefix = substring(NSRange(location: range.location, length: caret - range.location))
                if caret == end { typed = identifier(token) }
            default:
                if caret == end { previous += 1 }
                if tokens.indices.contains(previous), tokens[previous].range.location == caret {
                    if let next = identifier(tokens[previous]) { range = tokens[previous].range; inQuotedIdentifier = next.quoted }
                    else if case .comment = tokens[previous].kind { return nil }
                    else if case .string = tokens[previous].kind { return nil }
                }
                if case .quoted = token.kind, caret == end, range.length == 0 { return nil }
            }
        }
        if range.length > 0, let next = tokens.dropFirst(previous + 1).first(where: { !isComment($0) }), syntax(next) == "." {
            return nil // The token being edited is a qualifier, not the final table or field name.
        }

        var scanner = tokens[..<previous].reversed().lazy.filter { !isComment($0) }.makeIterator()
        let lastToken = scanner.next()
        let last = lastToken.map(syntax) ?? ""
        var anchor = last
        var qualifier: [Identifier] = []
        while anchor == "." {
            guard let component = scanner.next(), let identifier = identifier(component) else { return nil }
            qualifier.insert(identifier, at: 0)
            anchor = scanner.next().map(syntax) ?? ""
        }

        let scope = scope(before: range.location)
        let isSourceClause = Self.sourceClauses.contains(scope.clause)
        let expectsTable: Bool
        switch anchor {
        case "FROM", "JOIN", "STRAIGHT_JOIN":
            expectsTable = scope.immediate && (isSourceClause || ["DELETE", "UPDATE", "EXPLAIN"].contains(scope.statement))
        case ",": expectsTable = scope.immediate && (isSourceClause || ["ON", "USING"].contains(scope.clause))
        case "UPDATE": expectsTable = scope.statement == "UPDATE"
        default: expectsTable = Self.relations.contains(anchor)
        }
        if prefix.isEmpty, !expectsTable, !inQuotedIdentifier, last.isEmpty || last == ";" { return nil }
        let likely: [String]
        switch last {
        case "", ";", "(": likely = Self.statements
        case "SELECT": likely = ["DISTINCT", "ALL", "CASE", "COUNT", "NULL", "FROM"]
        case "GROUP", "ORDER", "PARTITION": likely = ["BY"]
        case "LEFT", "RIGHT", "FULL": likely = ["JOIN", "OUTER"]
        case "INNER", "CROSS", "NATURAL", "OUTER": likely = ["JOIN"]
        case "UNION", "INTERSECT", "EXCEPT": likely = ["SELECT", "ALL"]
        case "IS": likely = ["NULL", "NOT", "TRUE", "FALSE"]
        case "INSERT", "REPLACE": likely = ["INTO"]
        case "DELETE": likely = ["FROM"]
        case "CREATE", "ALTER", "DROP": likely = ["TABLE", "VIEW", "INDEX", "SCHEMA", "DATABASE"]
        case "WHERE", "AND", "OR", "HAVING", "WHEN", "ON": likely = ["NOT", "EXISTS", "NULL", "CASE", "TRUE", "FALSE"]
        default: likely = expectsTable ? [] : ["FROM", "WHERE", "JOIN", "ORDER", "GROUP", "LIMIT", "AS"]
        }
        let candidates: [String]
        if inQuotedIdentifier || !qualifier.isEmpty { candidates = [] }
        else if prefix.isEmpty { candidates = likely }
        else if last.isEmpty || last == ";" { candidates = Self.statements }
        else if !likely.isEmpty { candidates = likely + (Self.clauses + Self.statements).filter { !likely.contains($0) } }
        else { candidates = [] }
        let sources = Self.expressionClauses.contains(scope.clause) ? scope.sources : []
        return Completion(range: range, prefix: prefix, typed: typed, qualifier: qualifier, expectsRelation: expectsTable,
                          sources: sources, shadowed: scope.shadowed, keywords: candidates)
    }

    private func isComment(_ token: Token) -> Bool {
        if case .comment = token.kind { return true }
        return false
    }

    private func syntax(_ token: Token) -> String {
        switch token.kind {
        case .keyword, .word: return substring(token.range).uppercased()
        case .symbol: return substring(token.range)
        default: return ""
        }
    }

    private func identifier(_ token: Token) -> Identifier? {
        let value = substring(token.range)
        switch token.kind {
        case .keyword, .word: return Identifier(name: value, spelling: value, quoted: false)
        case .quoted(let open) where token.closed:
            let close = open == "[" ? "]" : String(open)
            let name = String(value.dropFirst().dropLast()).replacingOccurrences(of: close + close, with: close)
            return Identifier(name: name, spelling: value, quoted: true)
        default: return nil
        }
    }

    private struct Scope {
        var immediate = true
        var statement = ""
        var clause = ""
        var sources: [Source] = []
        var shadowed: Set<String>? = []
    }

    // A group is one token at its parent's level. Skip complete groups while locating the
    // cursor so their clauses and semicolons cannot become the surrounding query's clauses.
    private func scope(before position: Int) -> Scope {
        var starts = [0]
        var index = 0
        while index < tokens.count, tokens[index].range.location < position {
            if case .symbol = tokens[index].kind {
                switch syntax(tokens[index]) {
                case "(":
                    if let end = groups[index], tokens[end].range.location < position { index = end }
                    else { starts.append(index + 1) }
                case ";" where starts.count == 1: starts[0] = index + 1
                default: break
                }
            }
            index += 1
        }
        let levels = starts.map { topLevel(from: $0) }
        var result = Scope()
        for level in levels {
            guard let first = level.first, syntax(first) == "WITH" else { continue }
            if let entries = commonTables(in: level) { result.shadowed?.formUnion(entries.names) }
            else { result.shadowed = nil }
        }
        for (depth, level) in levels.enumerated().reversed() {
            result.immediate = depth == levels.count - 1
            let anchor = result.immediate ? position : tokens[starts[depth + 1] - 1].range.location
            let first = level.first.map(syntax) ?? ""
            result.statement = first
            let start: Int
            if first == "WITH" {
                guard let entries = commonTables(in: level) else { return result }
                start = entries.end
            } else if first == "SELECT" || first == "(" { start = 0 }
            else if depth == 0 || Self.statements.contains(first) { return result }
            else { continue } // ordinary expression parentheses inherit the outer expression's sources

            // UNION/INTERSECT/EXCEPT each introduce independent SELECT sources.
            var head = start, tail = level.count
            for i in start..<level.count where Self.setOperators.contains(syntax(level[i])) {
                if level[i].range.location >= anchor { tail = i; break }
                head = i + 1
            }
            while head < tail, ["ALL", "DISTINCT"].contains(syntax(level[head])) { head += 1 }
            guard head < tail, syntax(level[head]) == "SELECT", level[head].range.location < anchor else { return result }
            result.statement = "SELECT"
            var clause = "SELECT"
            var previous = "SELECT"
            for i in (head + 1)..<tail {
                let word = syntax(level[i])
                let inFrom = Self.sourceClauses.contains(clause) || ["ON", "USING"].contains(clause)
                if (word == "FROM" && clause == "SELECT" && previous != "DISTINCT") ||
                    (["JOIN", "STRAIGHT_JOIN"].contains(word) && inFrom) || (word == "," && inFrom) {
                    clause = word == "FROM" ? "FROM" : "JOIN"
                    result.sources.append(readSource(after: i, in: level[..<tail]))
                } else if word == "GROUP" || word == "ORDER" {
                    clause = word + " (await BY)"
                } else if word == "BY", previous == "GROUP" || previous == "ORDER" {
                    clause = previous
                } else if Self.expressionClauses.contains(word), word != "SELECT" {
                    if word != "ON" || inFrom { clause = word }
                } else if Self.otherClauses.contains(word) {
                    clause = word
                }
                if level[i].range.location < anchor { result.clause = clause }
                previous = word
            }
            if result.clause.isEmpty { result.clause = "SELECT" }
            if result.clause == "ORDER", head != start { result.sources = [] } // Compound ORDER BY uses output columns.
            if ["ON", "WHERE", "GROUP", "HAVING", "ORDER", "QUALIFY"].contains(result.clause) {
                // A JOIN condition cannot see sources introduced by a subsequent JOIN.
                result.sources.removeAll { $0.start >= anchor }
            }
            return result
        }
        return result
    }

    private func topLevel(from start: Int) -> [Token] {
        var result: [Token] = []
        var i = start
        while i < tokens.count {
            let token = tokens[i]
            if isComment(token) { i += 1; continue }
            let marker = syntax(token)
            if marker == ")" || marker == ";" { break }
            result.append(token)
            if marker == "(" {
                guard let end = groups[i] else { break }
                i = end
            }
            i += 1
        }
        return result
    }

    private func commonTables(in level: [Token]) -> (names: Set<String>, end: Int)? {
        var i = 1
        if i < level.count, syntax(level[i]) == "RECURSIVE" { i += 1 }
        var names: Set<String> = []
        while i < level.count {
            guard let name = identifier(level[i]) else { return nil }
            names.insert(name.key(in: dialect))
            i += 1
            if i < level.count, syntax(level[i]) == "(" { i += 1 }
            guard i < level.count, syntax(level[i]) == "AS" else { return nil }
            i += 1
            if i < level.count, syntax(level[i]) == "NOT" { i += 1 }
            if i < level.count, syntax(level[i]) == "MATERIALIZED" { i += 1 }
            guard i < level.count, syntax(level[i]) == "(" else { return nil }
            i += 1
            if i >= level.count || syntax(level[i]) != "," { return (names, i) }
            i += 1
        }
        return nil
    }

    private func readSource(after index: Int, in level: ArraySlice<Token>) -> Source {
        var i = index + 1
        let start = level[index].range.location
        func word() -> String { i < level.endIndex ? syntax(level[i]) : "" }
        var path: [Identifier] = []
        if word() == "LATERAL" || word() == "ONLY" { i += 1 }
        if i < level.endIndex, !Self.aliasStops.contains(word()), let first = identifier(level[i]) {
            path = [first]
            i += 1
            while word() == "." {
                i += 1
                guard i < level.endIndex, let next = identifier(level[i]) else { path = []; break }
                path.append(next)
                i += 1
            }
        }
        if word() == "(" { path = []; i += 1 } // derived table, table-valued function, or nested join
        if word() == "AS" { i += 1 }
        let alias = i < level.endIndex && !Self.aliasStops.contains(word()) ? identifier(level[i]) : nil
        if alias != nil {
            i += 1
            if word() == "(" { path = [] } // An alias column list can rename the catalog fields.
        }
        return Source(path: path, alias: alias, start: start)
    }
}
