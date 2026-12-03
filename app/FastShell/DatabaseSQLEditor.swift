import AppKit
import SwiftUI

enum DatabaseSQLDialect {
    case sqlite, postgres, mysql, mariadb

    var usesMySQLSyntax: Bool { self == .mysql || self == .mariadb }

    func quote(_ identifier: String) -> String {
        let delimiter = usesMySQLSyntax ? "`" : "\""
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

// Completion vocabulary is separate from the lexer's highlighting and scope rules. This is an
// engine-family reference, not a grammar or a check of the connected server's version/SQL mode.
private struct SQLKeywordCatalog: Sendable {
    struct Entry: Sendable {
        let title: String
        let words: [String]
    }

    let entries: [Entry]
    let byTitle: [String: Entry]
    let continuations: [[String]: [Entry]]
    let maxPhraseWords: Int

    private init(words: [String], phrases: [String]) {
        let singles = words.flatMap { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
        let phrases = phrases.flatMap { $0.split(separator: "|").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } }
        var index: [String: Entry] = [:]
        var entries: [Entry] = []
        var continuations: [[String]: [Entry]] = [:]
        for title in singles + phrases where !title.isEmpty && index[title] == nil {
            let entry = Entry(title: title, words: title.split(separator: " ").map(String.init))
            index[title] = entry
            entries.append(entry)
            for length in 1..<entry.words.count {
                continuations[Array(entry.words.prefix(length)), default: []].append(entry)
            }
        }
        self.entries = entries
        byTitle = index
        self.continuations = continuations
        maxPhraseWords = entries.map(\.words.count).max() ?? 1
    }

    static func forDialect(_ dialect: DatabaseSQLDialect) -> Self {
        switch dialect {
        case .sqlite: sqlite
        case .postgres: postgres
        case .mysql: mysql
        case .mariadb: mariadb
        }
    }

    private static let commonWords = """
        SELECT WITH RECURSIVE INSERT UPDATE DELETE CREATE ALTER DROP EXPLAIN VALUES BEGIN COMMIT ROLLBACK
        FROM JOIN WHERE GROUP BY HAVING ORDER LIMIT OFFSET UNION INTERSECT EXCEPT SET ON USING AS INTO DISTINCT ALL
        ASC DESC AND OR NOT IN IS NULL TRUE FALSE LIKE BETWEEN EXISTS CASE WHEN THEN ELSE END ESCAPE
        OVER PARTITION WINDOW ROW ROWS RANGE CURRENT PRECEDING FOLLOWING UNBOUNDED
        INNER LEFT RIGHT CROSS NATURAL OUTER TABLE VIEW INDEX TEMPORARY TRIGGER DATABASE
        ADD RENAME TO COLUMN DEFAULT PRIMARY KEY FOREIGN REFERENCES UNIQUE CHECK CONSTRAINT IF CASCADE RESTRICT
        COLLATE NO ACTION SAVEPOINT RELEASE TRANSACTION WORK BEFORE AFTER FOR EACH OF DO MATCH GENERATED ALWAYS
        ABS AVG CAST COALESCE COUNT CUME_DIST CURRENT_DATE CURRENT_TIME CURRENT_TIMESTAMP DENSE_RANK FIRST_VALUE
        LAG LAST_VALUE LEAD LENGTH LOWER
        LTRIM MAX MIN NULLIF NTILE NTH_VALUE PERCENT_RANK RANK REPLACE ROUND ROW_NUMBER RTRIM SUBSTR SUBSTRING
        SUM TRIM UPPER
        """
    private static let commonPhrases = """
        SELECT DISTINCT | WITH RECURSIVE | INSERT INTO | DELETE FROM |
        INNER JOIN | LEFT JOIN | LEFT OUTER JOIN | RIGHT JOIN | RIGHT OUTER JOIN | CROSS JOIN |
        NATURAL JOIN | NATURAL INNER JOIN | NATURAL LEFT JOIN | NATURAL LEFT OUTER JOIN |
        NATURAL RIGHT JOIN | NATURAL RIGHT OUTER JOIN |
        GROUP BY | ORDER BY | PARTITION BY | UNION ALL | IS NULL | IS NOT NULL | IS TRUE | IS NOT TRUE |
        IS FALSE | IS NOT FALSE | NOT IN | NOT BETWEEN | NOT LIKE | NOT EXISTS | CASE WHEN | ELSE NULL |
        ROWS BETWEEN | RANGE BETWEEN | CURRENT ROW | UNBOUNDED PRECEDING | UNBOUNDED FOLLOWING |
        CREATE TABLE | CREATE TABLE IF NOT EXISTS | CREATE TEMPORARY TABLE | CREATE TEMPORARY TABLE IF NOT EXISTS |
        CREATE VIEW | CREATE INDEX | CREATE UNIQUE INDEX | CREATE TRIGGER | ALTER TABLE | DROP TABLE |
        DROP TABLE IF EXISTS | DROP VIEW | DROP VIEW IF EXISTS | DROP TRIGGER | DROP TRIGGER IF EXISTS |
        ADD COLUMN | DROP COLUMN | RENAME COLUMN | RENAME TO | PRIMARY KEY | FOREIGN KEY |
        NOT NULL | ON DELETE | ON UPDATE | ON DELETE CASCADE | ON UPDATE CASCADE |
        ON DELETE RESTRICT | ON UPDATE RESTRICT | ON DELETE SET NULL | ON UPDATE SET NULL |
        ON DELETE NO ACTION | ON UPDATE NO ACTION | GENERATED ALWAYS AS | FOR EACH ROW |
        BEFORE INSERT | BEFORE UPDATE | BEFORE DELETE | AFTER INSERT | AFTER UPDATE | AFTER DELETE |
        ROLLBACK TO | ROLLBACK TO SAVEPOINT | RELEASE SAVEPOINT
        """
    private static let fullJoins = "FULL JOIN | FULL OUTER JOIN | NATURAL FULL JOIN | NATURAL FULL OUTER JOIN"
    private static let conflictInsert = """
        ON CONFLICT | DO NOTHING | DO UPDATE | DO UPDATE SET | ON CONFLICT DO NOTHING |
        AS MATERIALIZED | AS NOT MATERIALIZED | CREATE INDEX IF NOT EXISTS | CREATE UNIQUE INDEX IF NOT EXISTS |
        CREATE TEMP TABLE | CREATE TEMP TABLE IF NOT EXISTS | DROP INDEX IF EXISTS |
        INSTEAD OF | INSTEAD OF INSERT | INSTEAD OF UPDATE | INSTEAD OF DELETE |
        ON DELETE SET DEFAULT | ON UPDATE SET DEFAULT | IS DISTINCT FROM | IS NOT DISTINCT FROM |
        NULLS FIRST | NULLS LAST | ASC NULLS FIRST | ASC NULLS LAST | DESC NULLS FIRST | DESC NULLS LAST |
        GROUPS BETWEEN | EXCLUDE CURRENT ROW | EXCLUDE GROUP | EXCLUDE TIES | EXCLUDE NO OTHERS |
        DEFERRABLE INITIALLY DEFERRED | DEFERRABLE INITIALLY IMMEDIATE | NOT DEFERRABLE
        """
    private static let sqlite = Self(words: [commonWords, """
        ABORT ACTION ANALYZE ATTACH AUTOINCREMENT BLOB CONFLICT DATABASE DEFERRED DEFERRABLE DETACH EACH EXCLUDE
        EXCLUSIVE FAIL FILTER FIRST FULL GLOB GROUPS IGNORE IMMEDIATE INDEXED INITIALLY INSTEAD INT INTEGER ISNULL LAST
        MATERIALIZED NOTHING NOTNULL NULLS NUMERIC OTHERS PLAN PRAGMA QUERY RAISE REAL REGEXP REINDEX REPLACE RETURNING
        SQL STRICT STORED TEMP TEXT
        TIES VACUUM VIRTUAL WITHOUT
        CHANGES DATE DATETIME FORMAT GLOB GROUP_CONCAT HEX IFNULL IIF INSTR JSON JSON_ARRAY JSON_ARRAY_LENGTH
        JSON_EACH JSON_EXTRACT JSON_GROUP_ARRAY JSON_GROUP_OBJECT JSON_INSERT JSON_OBJECT JSON_PATCH JSON_QUOTE
        JSON_REMOVE JSON_REPLACE JSON_SET JSON_TREE JSON_TYPE JSON_VALID JSONB JULIANDAY LAST_INSERT_ROWID
        LIKELIHOOD LIKELY OCTET_LENGTH PRINTF QUOTE RANDOM RANDOMBLOB SIGN SOUNDEX SQLITE_SOURCE_ID SQLITE_VERSION
        STRFTIME TIME TIMEDIFF TOTAL TOTAL_CHANGES TYPEOF UNHEX UNICODE UNIXEPOCH UNLIKELY ZEROBLOB
        """], phrases: [commonPhrases, fullJoins, conflictInsert, """
        EXPLAIN QUERY PLAN | ATTACH DATABASE | DETACH DATABASE | VACUUM INTO |
        PRAGMA TABLE_INFO | PRAGMA TABLE_XINFO | PRAGMA INDEX_LIST | PRAGMA INDEX_INFO | PRAGMA FOREIGN_KEYS |
        PRAGMA DATABASE_LIST | PRAGMA INTEGRITY_CHECK | PRAGMA JOURNAL_MODE | PRAGMA USER_VERSION |
        INSERT OR ABORT | INSERT OR FAIL | INSERT OR IGNORE | INSERT OR REPLACE | INSERT OR ROLLBACK |
        INSERT OR IGNORE INTO | INSERT OR REPLACE INTO | REPLACE INTO | UPDATE OR ABORT | UPDATE OR FAIL |
        UPDATE OR IGNORE | UPDATE OR REPLACE | UPDATE OR ROLLBACK | INDEXED BY | NOT INDEXED |
        CREATE VIRTUAL TABLE | CREATE VIRTUAL TABLE IF NOT EXISTS | CREATE VIEW IF NOT EXISTS |
        CREATE TRIGGER IF NOT EXISTS | WITHOUT ROWID | ON CONFLICT DO UPDATE SET | NOT GLOB | NOT REGEXP |
        BEGIN TRANSACTION | BEGIN DEFERRED | BEGIN IMMEDIATE | BEGIN EXCLUSIVE | COMMIT TRANSACTION | ROLLBACK TRANSACTION
        """])
    private static let postgres = Self(words: [commonWords, """
        ABORT AGGREGATE ALSO ANALYZE ARRAY AT AUTHORIZATION BINARY BIGINT BIT BOOLEAN BOTH BYPASSRLS CALL CASCADED CATALOG
        CLUSTER COMMENT COMMENTS CONCURRENTLY CONFIGURATION CONFLICT CONNECTION CONSTRAINTS CONVERSION COPY COST CUBE
        CURRENT_DATE CURRENT_ROLE CURRENT_SCHEMA CURRENT_TIME CURRENT_TIMESTAMP CURRENT_USER DEALLOCATE DECLARE DEFERRABLE
        DEFERRED DEFINER DISCARD DOCUMENT DOMAIN DOUBLE ENABLE ENCODING ENUM EVENT EXCLUDE EXECUTE EXTENSION EXTRACT FETCH
        FILTER FIRST FORCE FREEZE FULL FUNCTION FUNCTIONS GRANT GROUPING GROUPS IDENTITY ILIKE IMMEDIATE IMMUTABLE IMPLICIT IMPORT
        INCLUDE INHERIT INHERITS INITIALLY INSTEAD INT INTEGER INTERVAL JSON JSONB LABEL LANGUAGE LAST LATERAL LEADING LEAKPROOF
        LISTEN LOAD LOCAL LOCALTIME LOCALTIMESTAMP LOCK LOCKED LOGGED MAPPING MATERIALIZED MERGE MODE MOVE NAME NAMES NEXT
        NOBYPASSRLS NOCREATEDB NOCREATEROLE NOINHERIT NOLOGIN NOTHING NOTIFY NOWAIT NULLS NUMERIC OBJECT OF OIDS ONLY OPERATOR
        OPTION ORDINALITY OTHERS OVERLAPS OVERRIDING OWNER PARALLEL PARAMETER PLACING POLICY PREPARE PREPARED PROCEDURE
        PUBLICATION QUOTE REAL REASSIGN RECHECK REFRESH REINDEX REPLICA RESET RESTART RETURN RETURNING REVOKE ROLE ROLLUP
        ROUTINE RULE SCHEMA SCHEMAS SCROLL SEARCH SECURITY SEQUENCE SERIAL SERIALIZABLE SERVER SESSION SESSION_USER SHARE
        SIMILAR SKIP SMALLINT SNAPSHOT STABLE STATISTICS STDIN STDOUT STORED STRICT SUBSCRIPTION SYMMETRIC SYSTEM TABLESAMPLE
        TABLESPACE TEMP TEXT TIES TIMESTAMP TIMESTAMPTZ TRAILING TRUNCATE TRUSTED TYPE TYPES UNCOMMITTED UNLISTEN UNLOGGED
        UNTIL USER VACUUM VALID VALIDATE VALIDATOR VARIADIC VERBOSE VOLATILE WAL WHITESPACE XML ZONE
        ARRAY_AGG BTRIM CARDINALITY CHAR_LENGTH CONCAT CONCAT_WS DATE_BIN DATE_PART DATE_TRUNC FORMAT GENERATE_SERIES GREATEST
        JSON_AGG JSON_BUILD_ARRAY JSON_BUILD_OBJECT JSON_EXISTS JSON_OBJECT_AGG JSON_QUERY JSON_TABLE JSON_VALUE
        JSONB_AGG JSONB_ARRAY_ELEMENTS JSONB_BUILD_OBJECT JSONB_EACH JSONB_SET LEAST NOW PG_TYPEOF REGEXP_MATCH
        REGEXP_REPLACE SPLIT_PART STRING_AGG TO_CHAR TO_DATE
        TO_JSON TO_JSONB TO_NUMBER TO_TIMESTAMP UNNEST
        """], phrases: [commonPhrases, fullJoins, conflictInsert, """
        DISTINCT ON | INTERSECT ALL | EXCEPT ALL | NOT ILIKE | SIMILAR TO | NOT SIMILAR TO |
        AT TIME ZONE | WITH TIME ZONE | WITHOUT TIME ZONE | DOUBLE PRECISION |
        FETCH FIRST | FETCH NEXT | ROW ONLY | ROWS ONLY | ROWS WITH TIES | LIMIT ALL |
        WITH ORDINALITY | WITHIN GROUP | GROUPING SETS |
        CROSS JOIN LATERAL | INNER JOIN LATERAL | LEFT JOIN LATERAL | LEFT OUTER JOIN LATERAL | JOIN LATERAL | FROM LATERAL | FROM ONLY |
        FOR UPDATE | FOR NO KEY UPDATE | FOR SHARE | FOR KEY SHARE | FOR UPDATE NOWAIT | FOR UPDATE SKIP LOCKED | SKIP LOCKED |
        UPDATE ONLY | DELETE FROM ONLY | OVERRIDING SYSTEM VALUE | OVERRIDING USER VALUE |
        MERGE INTO | WHEN MATCHED | WHEN NOT MATCHED | WHEN NOT MATCHED BY SOURCE | WHEN NOT MATCHED BY TARGET |
        CREATE DATABASE | DROP DATABASE | DROP DATABASE IF EXISTS | CREATE SCHEMA | CREATE SCHEMA IF NOT EXISTS |
        ALTER SCHEMA | DROP SCHEMA | DROP SCHEMA IF EXISTS | CREATE TYPE | ALTER TYPE | DROP TYPE |
        CREATE EXTENSION | CREATE EXTENSION IF NOT EXISTS | DROP EXTENSION | DROP EXTENSION IF EXISTS |
        CREATE MATERIALIZED VIEW | CREATE MATERIALIZED VIEW IF NOT EXISTS | DROP MATERIALIZED VIEW | REFRESH MATERIALIZED VIEW |
        REFRESH MATERIALIZED VIEW CONCURRENTLY | CREATE OR REPLACE VIEW | CREATE OR REPLACE FUNCTION |
        CREATE OR REPLACE PROCEDURE | CREATE FUNCTION | CREATE PROCEDURE | CREATE SEQUENCE | DROP SEQUENCE |
        CREATE INDEX CONCURRENTLY | DROP INDEX CONCURRENTLY | CREATE UNLOGGED TABLE | CREATE POLICY | DROP POLICY |
        ENABLE ROW LEVEL SECURITY | DISABLE ROW LEVEL SECURITY | GENERATED ALWAYS AS IDENTITY | GENERATED BY DEFAULT AS IDENTITY |
        ALTER COLUMN | ALTER COLUMN TYPE | SET DATA TYPE | SET DEFAULT | DROP DEFAULT | SET NOT NULL | DROP NOT NULL |
        ALTER TABLE IF EXISTS | ADD COLUMN IF NOT EXISTS | DROP COLUMN IF EXISTS | ADD CONSTRAINT | VALIDATE CONSTRAINT |
        DROP CONSTRAINT | TRUNCATE TABLE | RESTART IDENTITY | CONTINUE IDENTITY | FROM STDIN | TO STDOUT |
        COMMENT ON | EXPLAIN ANALYZE |
        SECURITY DEFINER | SECURITY INVOKER | LANGUAGE SQL | LANGUAGE PLPGSQL | ON COMMIT DROP |
        BEGIN TRANSACTION | BEGIN WORK | START TRANSACTION | SET TRANSACTION | SET TRANSACTION ISOLATION LEVEL |
        SET CONSTRAINTS | PREPARE TRANSACTION |
        READ COMMITTED | READ UNCOMMITTED | REPEATABLE READ | READ ONLY | READ WRITE | SET ROLE | RESET ROLE |
        GRANT SELECT | GRANT ALL PRIVILEGES | WITH GRANT OPTION | REVOKE SELECT | REVOKE ALL PRIVILEGES
        """])

    private static let mysqlFamilyWords = """
        ACCESSIBLE ACCOUNT ADD ADMIN ALGORITHM ANALYZE AUTO_INCREMENT BIGINT BINARY BINLOG BIT BLOB BOTH BTREE CALL CHANGE
        CHARACTER CHARSET CHECKSUM CLOSE COLLATION CONDITION CONNECTION CONTINUE CONVERT CURRENT_DATE CURRENT_TIME
        CURRENT_TIMESTAMP CURRENT_USER CURSOR DATA DATABASES DECIMAL DECLARE DEFINER DELAYED DESCRIBE DETERMINISTIC DISTINCTROW
        DIV DOUBLE DUPLICATE DYNAMIC ELSEIF ENGINE ENGINES ENUM ERROR ERRORS EVENT EVENTS EXECUTE EXIT EXTRACT FALSE FIXED FLOAT
        FLUSH FORCE FORMAT FOUND FULLTEXT FUNCTION GENERAL GET GRANT GRANTS HANDLER HASH HIGH_PRIORITY HOUR IDENTIFIED IGNORE
        INDEXES INFILE INNODB INOUT INT INTEGER INTERVAL INVISIBLE IO JSON JSON_TABLE KEYS KILL LEADING LEAVE LEVEL LINEAR LINES
        LOAD LOCAL LOCALTIME LOCK LOCKED LOGFILE LOGS LONGBLOB LONGTEXT LOOP LOW_PRIORITY MASTER MAXVALUE MEDIUMBLOB MEDIUMINT
        MEDIUMTEXT MINUTE MOD MODE NATURAL NO_WRITE_TO_BINLOG NOWAIT NUMERIC OPTIMIZE OPTION OPTIONALLY OUT OUTFILE PASSWORD
        PERSISTENT PLUGINS PRECISION PREPARE PROCEDURE PROCESSLIST PURGE READ REFERENCES REGEXP RELOAD REORGANIZE REPAIR REPEAT
        RESIGNAL RETURN REVOKE RLIKE ROLE ROLLUP SCHEMA SCHEMAS SECOND SECURITY SENSITIVE SEPARATOR SERIAL SERIALIZABLE SESSION
        SHARE SHOW SIGNAL SKIP SMALLINT SPATIAL SQL SQL_BIG_RESULT SQL_BUFFER_RESULT SQL_CALC_FOUND_ROWS SQL_SMALL_RESULT
        SQLEXCEPTION SQLSTATE SQLWARNING START STATUS STORED STRAIGHT_JOIN SYSTEM TABLES TABLESPACE TERMINATED TEXT TIMESTAMP
        TINYBLOB TINYINT TINYTEXT TRAILING TRIGGER TRIGGERS TRUNCATE TYPES UNCOMMITTED UNDO UNLOCK UNSIGNED UPGRADE USAGE USE USER
        VARIABLES VARBINARY VARCHAR VIRTUAL VISIBLE WARNINGS WHILE WRITE XOR YEAR ZEROFILL
        ADDDATE CHAR_LENGTH CONCAT CONCAT_WS CURDATE CURTIME DATE DATE_ADD DATE_FORMAT DATE_SUB DATEDIFF DAY GROUP_CONCAT GREATEST IFNULL
        INSTR JSON_ARRAY JSON_ARRAYAGG JSON_CONTAINS JSON_EXTRACT JSON_KEYS JSON_LENGTH JSON_OBJECT JSON_OBJECTAGG JSON_QUOTE
        JSON_REMOVE JSON_REPLACE JSON_SET JSON_TYPE JSON_UNQUOTE JSON_VALID LEAST LOCATE NOW RAND REGEXP_REPLACE TIME TIMESTAMPADD
        TIMESTAMPDIFF UNIX_TIMESTAMP UUID WEEK
        """
    private static let mysqlFamilyPhrases = """
        SELECT DISTINCTROW | SELECT STRAIGHT_JOIN | SELECT SQL_CALC_FOUND_ROWS | SELECT HIGH_PRIORITY |
        SELECT SQL_BIG_RESULT | SELECT SQL_SMALL_RESULT | STRAIGHT_JOIN | GROUP BY | WITH ROLLUP |
        IS UNKNOWN | IS NOT UNKNOWN | NOT REGEXP | NOT RLIKE |
        ON DUPLICATE KEY UPDATE | INSERT IGNORE | INSERT IGNORE INTO | INSERT LOW_PRIORITY | INSERT LOW_PRIORITY INTO |
        INSERT HIGH_PRIORITY | INSERT HIGH_PRIORITY INTO | UPDATE IGNORE | UPDATE LOW_PRIORITY | DELETE IGNORE |
        DELETE LOW_PRIORITY | DELETE QUICK | REPLACE INTO | REPLACE LOW_PRIORITY | REPLACE LOW_PRIORITY INTO |
        CREATE DATABASE | CREATE DATABASE IF NOT EXISTS | DROP DATABASE | DROP DATABASE IF EXISTS |
        CREATE SCHEMA | CREATE SCHEMA IF NOT EXISTS | DROP SCHEMA | DROP SCHEMA IF EXISTS |
        CREATE OR REPLACE VIEW | ALTER VIEW | CREATE FULLTEXT INDEX | CREATE SPATIAL INDEX | DROP PRIMARY KEY |
        MODIFY COLUMN | CHANGE COLUMN | ADD INDEX | DROP FOREIGN KEY | DROP KEY | RENAME INDEX | RENAME TABLE |
        DEFAULT CHARACTER SET | CHARACTER SET | SET CHARACTER SET | DEFAULT COLLATE | AUTO_INCREMENT |
        USE INDEX | FORCE INDEX | IGNORE INDEX | USE KEY | FORCE KEY | IGNORE KEY | FOR JOIN | FOR ORDER BY | FOR GROUP BY |
        PARTITION BY RANGE | PARTITION BY LIST | PARTITION BY HASH | PARTITION BY KEY | TRUNCATE TABLE |
        CREATE PROCEDURE | DROP PROCEDURE | CREATE FUNCTION | DROP FUNCTION | CREATE EVENT | DROP EVENT | CREATE USER |
        ALTER USER | DROP USER | CREATE ROLE | DROP ROLE | SET PASSWORD | IDENTIFIED BY | WITH GRANT OPTION |
        GRANT SELECT | GRANT ALL PRIVILEGES | REVOKE SELECT | REVOKE ALL PRIVILEGES |
        BEGIN WORK | START TRANSACTION | SET TRANSACTION | SET SESSION TRANSACTION | SET GLOBAL TRANSACTION |
        SET TRANSACTION ISOLATION LEVEL | READ COMMITTED | READ UNCOMMITTED | REPEATABLE READ | READ ONLY | READ WRITE |
        FOR UPDATE | FOR UPDATE NOWAIT | FOR UPDATE SKIP LOCKED | SKIP LOCKED | LOCK IN SHARE MODE | LOCK TABLES | UNLOCK TABLES |
        SHOW DATABASES | SHOW SCHEMAS | SHOW TABLES | SHOW FULL TABLES | SHOW COLUMNS | SHOW FULL COLUMNS | SHOW FIELDS |
        SHOW INDEX | SHOW INDEXES | SHOW KEYS | SHOW TABLE STATUS | SHOW CREATE TABLE | SHOW CREATE VIEW | SHOW CREATE DATABASE |
        SHOW CREATE TRIGGER | SHOW CREATE PROCEDURE | SHOW CREATE FUNCTION | SHOW TRIGGERS | SHOW EVENTS | SHOW ENGINES |
        SHOW PROCESSLIST | SHOW FULL PROCESSLIST | SHOW WARNINGS | SHOW ERRORS | SHOW GRANTS | SHOW STATUS | SHOW VARIABLES |
        SHOW SESSION VARIABLES | SHOW GLOBAL VARIABLES | SHOW CHARACTER SET | SHOW COLLATION | SHOW ENGINE INNODB STATUS |
        DESCRIBE | EXPLAIN FORMAT | ANALYZE TABLE | CHECK TABLE | CHECKSUM TABLE | OPTIMIZE TABLE | REPAIR TABLE | FLUSH TABLES |
        LOAD DATA | LOAD DATA INFILE | LOAD DATA LOCAL INFILE | LOAD XML | INTO OUTFILE | INTO DUMPFILE |
        FIELDS TERMINATED BY | OPTIONALLY ENCLOSED BY | LINES TERMINATED BY
        """
    private static let mysql = Self(words: [commonWords, mysqlFamilyWords, """
        ATTRIBUTE AUTHENTICATION BUCKETS CLONE COMPONENT EMPTY ENFORCED EXCEPT GEOMCOLLECTION HISTOGRAM INACTIVE INTERSECT LATERAL
        MEMBER NESTED NETWORK_NAMESPACE OFF OPTIONAL ORDINALITY PERSIST PERSIST_ONLY PRIVILEGES RANDOM RECURSIVE REFERENCE
        REPLICA REPLICAS REPLICATION RESOURCE RESTART RETAIN SECONDARY SECONDARY_ENGINE SOURCE SRID TLS TREE VCPU
        ANY_VALUE GROUPING JSON_OVERLAPS JSON_SCHEMA_VALID JSON_VALUE REGEXP_INSTR REGEXP_LIKE REGEXP_SUBSTR ST_DISTANCE
        """], phrases: [commonPhrases, mysqlFamilyPhrases, """
        EXPLAIN ANALYZE | FORMAT TREE | INTERSECT ALL | EXCEPT ALL | FOR UPDATE OF |
        FOR SHARE | FOR SHARE OF | FOR SHARE NOWAIT | FOR SHARE SKIP LOCKED |
        JOIN LATERAL | INNER JOIN LATERAL | CROSS JOIN LATERAL | LEFT JOIN LATERAL | MEMBER OF | NOT ENFORCED |
        UPDATE HISTOGRAM | DROP HISTOGRAM | INSTALL COMPONENT | UNINSTALL COMPONENT | SET PERSIST | SET PERSIST_ONLY |
        RESET PERSIST | SET DEFAULT ROLE | CHANGE REPLICATION SOURCE TO | START REPLICA | STOP REPLICA | SHOW REPLICA STATUS
        """])
    private static let mariadb = Self(words: [commonWords, mysqlFamilyWords, """
        BODY EXCEPTION FETCH FIRST HISTORY LAST MINUS NEXT NOCYCLE OFFSET OTHERS OVERLAPS PERIOD PORTION RETURNING ROWCOUNT
        ROWTYPE SEQUENCE SYSTEM_TIME SYSTEM_VERSIONING TIES VERSIONING WAIT WITHOUT
        COLUMN_ADD COLUMN_CREATE COLUMN_DELETE COLUMN_EXISTS COLUMN_GET COLUMN_JSON COLUMN_LIST MEDIAN PERCENTILE_CONT
        PERCENTILE_DISC
        """], phrases: [commonPhrases, mysqlFamilyPhrases, """
        SELECT SQL_NO_CACHE | INSERT DELAYED | INSERT DELAYED INTO | REPLACE DELAYED | REPLACE DELAYED INTO |
        CREATE OR REPLACE TABLE | CREATE OR REPLACE DATABASE | CREATE SEQUENCE | CREATE SEQUENCE IF NOT EXISTS |
        ALTER SEQUENCE | DROP SEQUENCE | NEXT VALUE FOR | PREVIOUS VALUE FOR | FOR UPDATE WAIT | LOCK IN SHARE MODE NOWAIT |
        WITH SYSTEM VERSIONING | WITHOUT SYSTEM VERSIONING | ADD SYSTEM VERSIONING | DROP SYSTEM VERSIONING |
        FOR SYSTEM_TIME | FOR SYSTEM_TIME AS OF | FOR SYSTEM_TIME BETWEEN | FOR SYSTEM_TIME ALL | FOR PORTION OF |
        ADD COLUMN IF NOT EXISTS | DROP COLUMN IF EXISTS | CREATE INDEX IF NOT EXISTS | DROP INDEX IF EXISTS |
        FETCH FIRST | FETCH NEXT | ROW ONLY | ROWS ONLY | ROWS WITH TIES | WITHIN GROUP | ANALYZE FORMAT
        """])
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
        let keywordChoices: [SQLChoice]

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
                        dialect.usesMySQLSyntax ? identifier.name.caseInsensitiveCompare(column) == .orderedSame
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
        let line = dialect.usesMySQLSyntax ? #"(?:--(?=[\s\p{Cc}]|\z)|\x23)"# : "--"
        let single = dialect.usesMySQLSyntax ? #"(?:\\[\s\S]|''|[^'\\])*"# : #"(?:''|[^'])*"#
        let double = dialect.usesMySQLSyntax ? #"(?:\\[\s\S]|""|[^"\\])*"# : #"(?:""|[^"])*"#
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
        case .mysql, .mariadb: Self.mysqlPattern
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
                else if has("double") { kind = dialect.usesMySQLSyntax ? .string : .quoted("\""); isClosed = closed("doubleEnd") }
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
        let keywords = inQuotedIdentifier || !qualifier.isEmpty ? [] : keywordChoices(
            at: range, prefix: prefix, before: previous, last: last, scope: scope, expectsTable: expectsTable)
        let sources = Self.expressionClauses.contains(scope.clause) ? scope.sources : []
        return Completion(range: range, prefix: prefix, typed: typed, qualifier: qualifier, expectsRelation: expectsTable,
                          sources: sources, shadowed: scope.shadowed, keywordChoices: keywords)
    }

    private func keywordChoices(at range: NSRange, prefix: String, before previous: Int, last: String,
                                scope: Scope, expectsTable: Bool) -> [SQLChoice] {
        guard !expectsTable || !prefix.isEmpty else { return [] }
        let catalog = SQLKeywordCatalog.forDialect(dialect)
        let prefix = prefix.uppercased()
        let currentText = substring(range)

        // Match preceding words nearest the caret first, stopping at punctuation or a literal.
        // Ignore comments as SQL does, but replace only the active token so comments and spacing survive.
        var preceding: [String] = []
        for token in tokens[..<previous].reversed() {
            if isComment(token) { continue }
            guard preceding.count < catalog.maxPhraseWords - 1, let word = bareWord(token) else { break }
            preceding.insert(word, at: 0)
        }
        let nextIndex = previous + (range.length > 0 ? 1 : 0)
        let nextTouchesCaret = range.length == 0 && tokens.indices.contains(nextIndex) &&
            tokens[nextIndex].range.location == range.location && bareWord(tokens[nextIndex]) != nil
        var following: [String] = []
        for token in tokens.dropFirst(nextIndex) {
            if isComment(token) { continue }
            guard following.count < catalog.maxPhraseWords - 1, let word = bareWord(token) else { break }
            following.append(word)
        }

        var choices: [SQLChoice] = []
        var titles: Set<String> = []
        var replacements: Set<String> = []
        func append(_ entry: SQLKeywordCatalog.Entry, dropping entered: Int = 0) {
            let suffix = entry.words.dropFirst(entered)
            guard suffix.first?.hasPrefix(prefix) == true else { return }
            // While editing existing SQL, reuse matching trailing words instead of inserting them twice.
            var reuse = min(following.count, suffix.count - (range.length > 0 ? 1 : 0))
            while reuse > 0, !suffix.suffix(reuse).elementsEqual(following.prefix(reuse)) { reuse -= 1 }
            var replacement = suffix.dropLast(reuse).joined(separator: " ")
            guard !replacement.isEmpty, currentText.caseInsensitiveCompare(replacement) != .orderedSame,
                  !titles.contains(entry.title), replacements.insert(replacement).inserted else { return }
            titles.insert(entry.title)
            if nextTouchesCaret { replacement += " " }
            choices.append(SQLChoice(title: entry.title, kind: .keyword, detail: "关键字", replacement: replacement))
        }
        for start in preceding.indices {
            let words = Array(preceding[start...])
            for entry in catalog.continuations[words] ?? [] { append(entry, dropping: words.count) }
        }
        guard !expectsTable else { return choices } // Keep the table-name slot focused on actual catalog objects.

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
        default:
            if Self.sourceClauses.contains(scope.clause) || ["ON", "USING"].contains(scope.clause) {
                likely = ["WHERE", "ON", "JOIN", "INNER JOIN", "LEFT JOIN", "LEFT OUTER JOIN", "RIGHT JOIN",
                          "FULL JOIN", "CROSS JOIN", "GROUP BY", "ORDER BY", "LIMIT", "AS"]
            } else {
                likely = ["FROM", "WHERE", "JOIN", "ORDER BY", "GROUP BY", "LIMIT", "AS"]
            }
        }
        for title in likely { if let entry = catalog.byTitle[title] { append(entry) } }
        if !prefix.isEmpty {
            for entry in catalog.entries { append(entry) }
        }
        return choices
    }

    private func bareWord(_ token: Token) -> String? {
        switch token.kind {
        case .keyword, .word: return syntax(token)
        default: return nil
        }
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
