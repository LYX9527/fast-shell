import AppKit
import Combine
import os
import SwiftTerm
import SwiftUI
import WorkbenchUI

@MainActor
final class WorkbenchFindBar: NSView, TerminalFindBar, NSTextFieldDelegate {
    weak var findBarDelegate: TerminalFindBarDelegate?
    var onMatch: ((Bool) -> Void)?
    var onDismiss: (() -> Void)?
    let showsMatchCount = true
    private(set) var status = TerminalFindStatus.none

    private let field = NSTextField()
    private let input = NSView()
    private let previous = NSButton()
    private let next = NSButton()
    private let close = NSButton()
    private let matchCase = NSButton()
    private let regex = NSButton()
    private let wholeWord = NSButton()
    private let result = NSTextField(labelWithString: "")
    private var navigating = false
    private var language: WorkbenchLanguage

    var searchText: String {
        get { field.stringValue }
        set { field.stringValue = newValue }
    }

    var options: SearchOptions {
        SearchOptions(caseSensitive: matchCase.state == .on, regex: regex.state == .on, wholeWord: wholeWord.state == .on)
    }

    init(frame: NSRect, language: WorkbenchLanguage) {
        self.language = language
        super.init(frame: frame)
        let color = WorkbenchSearchAppearance.color
        wantsLayer = true
        layer?.backgroundColor = color(0x2b292f).cgColor
        layer?.borderColor = color(0x53485e).cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 8

        input.wantsLayer = true
        input.layer?.backgroundColor = color(0x212125).cgColor
        input.layer?.cornerRadius = 5
        input.layer?.borderWidth = 1
        styleInput(focused: false)
        field.isBordered = false
        field.isBezeled = false
        field.usesSingleLineMode = true
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.textColor = color(0xece9ee)
        field.delegate = self
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let searchIcon = NSImageView()
        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        searchIcon.contentTintColor = color(0xb8a7d9)
        searchIcon.setAccessibilityElement(false)
        let inputRow = NSStackView(views: [searchIcon, field])
        inputRow.spacing = 7
        inputRow.alignment = .centerY
        inputRow.translatesAutoresizingMaskIntoConstraints = false
        input.addSubview(inputRow)
        NSLayoutConstraint.activate([
            inputRow.leadingAnchor.constraint(equalTo: input.leadingAnchor, constant: 8),
            inputRow.trailingAnchor.constraint(equalTo: input.trailingAnchor, constant: -8),
            inputRow.centerYAnchor.constraint(equalTo: input.centerYAnchor),
            input.heightAnchor.constraint(equalToConstant: 30),
            searchIcon.widthAnchor.constraint(equalToConstant: 13),
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 8),
        ])

        button(previous, "chevron.up", #selector(previousMatch))
        button(next, "chevron.down", #selector(nextMatch))
        button(close, "xmark", #selector(dismiss))
        let top = NSStackView(views: [input, previous, next, close])
        top.spacing = 4
        top.alignment = .centerY

        option(matchCase, "Aa")
        option(regex, ".*")
        option(wholeWord, "")
        result.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        result.lineBreakMode = .byTruncatingTail
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let bottom = NSStackView(views: [matchCase, regex, wholeWord, spacer, result])
        bottom.spacing = 4
        bottom.alignment = .centerY
        let body = NSStackView(views: [top, bottom])
        body.orientation = .vertical
        body.alignment = .width
        body.spacing = 6
        body.translatesAutoresizingMaskIntoConstraints = false
        addSubview(body)
        let preferred = widthAnchor.constraint(equalToConstant: 376)
        preferred.priority = .defaultHigh
        NSLayoutConstraint.activate([
            preferred, body.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            body.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
            body.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            body.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
        applyLanguage(language)
        setFindStatus(.none)
    }

    required init?(coder: NSCoder) { nil }

    fileprivate func applyLanguage(_ language: WorkbenchLanguage) {
        self.language = language
        let placeholder = WorkbenchLocalization.string("查找终端输出…", language: language)
        field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
            .foregroundColor: WorkbenchSearchAppearance.color(0xa9a3b0),
        ])
        field.setAccessibilityLabel(WorkbenchLocalization.string("查找终端输出", language: language))
        label(previous, "上一处（⇧↩）")
        label(next, "下一处（↩）")
        label(close, "关闭查找（Esc）")
        label(matchCase, "区分大小写")
        label(regex, "正则表达式")
        label(wholeWord, "仅匹配全词")
        wholeWord.title = WorkbenchLocalization.string("全词", language: language)
        syncOptions()
        updateResultText()
    }

    private func label(_ button: NSButton, _ resource: LocalizedStringResource) {
        let label = WorkbenchLocalization.string(resource, language: language)
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }

    func focusSearchField() {
        guard window?.makeFirstResponder(field) == true else { return }
        styleInput(focused: true)
        field.currentEditor()?.selectAll(nil)
    }

    func setFindStatus(_ status: TerminalFindStatus) {
        self.status = status
        let hasMatches: Bool
        let selection: Bool?
        switch status {
        case .none, .notFound, .message: hasMatches = false; selection = false
        case .found: hasMatches = true; selection = true
        case let .matches(current, _, _):
            hasMatches = true
            selection = navigating ? true : (current == 0 ? false : nil)
        }
        updateResultText()
        result.textColor = status == .none || hasMatches ? WorkbenchSearchAppearance.color(0xcfc2df) : WorkbenchSearchAppearance.hit
        previous.isEnabled = hasMatches
        next.isEnabled = hasMatches
        if let selection { onMatch?(selection) }
    }

    private func updateResultText() {
        result.stringValue = switch status {
        case .none: ""
        case .found: WorkbenchLocalization.string("已找到", language: language)
        case let .matches(current, total, capped):
            formattedMatches(current: current, total: total, capped: capped)
        case .notFound: WorkbenchLocalization.string("未找到", language: language)
        case .message: WorkbenchLocalization.string("正则无效", language: language)
        }
    }

    private func formattedMatches(current: Int, total: Int, capped: Bool) -> String {
        let format = IntegerFormatStyle<Int>.number.locale(language.locale)
        let count = total.formatted(format) + (capped ? "+" : "")
        if current > 0 { return "\(current.formatted(format)) / \(count)" }
        return WorkbenchLocalization.string("\(count) 处匹配", language: language)
    }

    private func styleInput(focused: Bool) {
        input.layer?.borderColor = WorkbenchSearchAppearance.color(focused ? 0xb8a7d9 : 0x504659).cgColor
    }

    private func button(_ button: NSButton, _ symbol: String, _ action: Selector) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        button.contentTintColor = WorkbenchSearchAppearance.color(0xd5c9e7)
        button.setButtonType(.momentaryLight)
        configure(button, action, width: 28, height: 28)
    }

    private func option(_ button: NSButton, _ title: String) {
        button.title = title
        button.font = .systemFont(ofSize: 11, weight: .medium)
        button.setButtonType(.toggle)
        configure(button, #selector(changeOptions), width: 34, height: 23)
    }

    private func configure(_ button: NSButton, _ action: Selector, width: CGFloat, height: CGFloat) {
        button.isBordered = false
        button.target = self
        button.action = action
        button.wantsLayer = true
        button.layer?.cornerRadius = 4
        let preferredWidth = button.widthAnchor.constraint(equalToConstant: width)
        preferredWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([preferredWidth, button.widthAnchor.constraint(greaterThanOrEqualToConstant: 22),
                                     button.heightAnchor.constraint(equalToConstant: height)])
    }

    private func syncOptions() {
        for button in [matchCase, regex, wholeWord] {
            let active = button.state == .on
            button.layer?.backgroundColor = WorkbenchSearchAppearance.color(active ? 0x574467 : 0x343039).cgColor
            button.attributedTitle = NSAttributedString(string: button.title, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: active ? .semibold : .medium),
                .foregroundColor: WorkbenchSearchAppearance.color(active ? 0xf3e5ff : 0xc5becd),
            ])
            button.alternateTitle = button.title
            button.setAccessibilityValue(active ? 1 : 0)
        }
    }

    @objc private func changeOptions() {
        syncOptions()
        navigating = true
        defer { navigating = false }
        findBarDelegate?.findBarOptionsChanged(self)
    }

    @objc private func previousMatch() { step(forward: false) }
    @objc private func nextMatch() { step(forward: true) }
    private func step(forward: Bool) {
        guard next.isEnabled else { return }
        navigating = true
        defer { navigating = false }
        findBarDelegate?.findBar(self, findNext: forward)
    }

    @objc private func dismiss() {
        onDismiss?()
        findBarDelegate?.findBarClose(self)
    }

    func controlTextDidChange(_ notification: Notification) {
        // Do not move the terminal viewport to an unfinished IME composition.
        guard (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        findBarDelegate?.findBarSearchTextChanged(self)
    }
    func controlTextDidBeginEditing(_ notification: Notification) { styleInput(focused: true) }
    func controlTextDidEndEditing(_ notification: Notification) { styleInput(focused: false) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        if command == #selector(NSResponder.cancelOperation(_:)) { dismiss(); return true }
        if command == #selector(NSResponder.insertNewline(_:)) || command == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) {
            step(forward: NSApp.currentEvent?.modifierFlags.contains(.shift) != true)
            return true
        }
        return false
    }
}

@MainActor
final class ShellTerminalView: TerminalView {
    var acceptsShellInput = false {
        didSet { if oldValue && !acceptsShellInput { onShellInputClosed?() } }
    }
    fileprivate var onShellInputClosed: (() -> Void)?
    var onReconnectFromInput: (() -> Void)?
    var onNotice: ((String) -> Void)?
    var onClipboard: ((WorkbenchToast) -> Void)?
    var workbenchClipboard = NSPasteboard.general
    var onFocus: (() -> Void)?
    var onPrivatePaste: ((String) -> Bool)?
    fileprivate var mayEditPrivateInput: (() -> Bool)?
    fileprivate var onPrivateFocusLost: (() -> Void)?
    fileprivate var onAnnotationGeometryChanged: (() -> Void)?
    fileprivate var onTroubleshootingPointer: ((NSPoint?) -> Void)?

    private var nativeText = false
    private var userPaste = false
    fileprivate private(set) var deliveringTerminalReply = false
    private let terminalPopup = WorkbenchPopup()
    private var forwardedRightPress = false
    private weak var workbenchFindBar: WorkbenchFindBar?
    private var ordinarySelection: (fill: NSColor, ink: NSColor)?
    private var language: WorkbenchLanguage = .system

    fileprivate func applyLanguage(_ language: WorkbenchLanguage, remoteAddress: String?) {
        self.language = language
        workbenchFindBar?.applyLanguage(language)
        setAccessibilityLabel(remoteAddress.map {
            WorkbenchLocalization.string("SSH 终端：\($0)", language: language)
        } ?? WorkbenchLocalization.string("本地 Shell 终端", language: language))
    }

    func configureFind() {
        highlightsAllSearchMatches = true
        searchMatchBackgroundColor = WorkbenchSearchAppearance.color(0x665381)
        searchMatchForegroundColor = WorkbenchSearchAppearance.color(0xfff4ff)
        findBarProvider = { [weak self] in
            let bar = WorkbenchFindBar(frame: .zero, language: self?.language ?? .system)
            self?.workbenchFindBar = bar
            bar.onMatch = { [weak self] active in self?.useFindSelection(active) }
            bar.onDismiss = { [weak self] in self?.finishFind() }
            return bar
        }
    }

    private func useFindSelection(_ active: Bool) {
        // SwiftTerm renders the current find result as a selection. Do not recolor ordinary selections.
        if active, ordinarySelection == nil {
            ordinarySelection = (selectedTextBackgroundColor, selectedTextForegroundColor)
            selectedTextBackgroundColor = WorkbenchSearchAppearance.hit
            selectedTextForegroundColor = WorkbenchSearchAppearance.hitInk
        } else if !active, let saved = ordinarySelection {
            ordinarySelection = nil
            selectedTextBackgroundColor = saved.fill
            selectedTextForegroundColor = saved.ink
        }
    }

    fileprivate func applyColors(_ settings: TerminalSettings, comparedTo previous: TerminalSettings? = nil) {
        let background = settings[.background].nsColor
        nativeBackgroundColor = background
        nativeForegroundColor = settings[.foreground].nsColor
        caretColor = settings[.cursor].nsColor
        caretTextColor = settings[.cursorText].nsColor
        let selection = (fill: settings[.selection].nsColor, ink: settings[.selectionText].nsColor)
        if ordinarySelection != nil { ordinarySelection = selection }
        else {
            selectedTextBackgroundColor = selection.fill
            selectedTextForegroundColor = selection.ink
        }
        (superview as? TerminalContainer)?.matchCanvas(to: self)

        if previous == nil || TerminalColorRole.ansi.contains(where: { settings[$0] != previous?[$0] }) {
            // Do not rewrite explicit xterm 256-color or truecolor values.
            installColors(TerminalColorRole.ansi.map { role in
                let color = settings[role]
                return SwiftTerm.Color(red: UInt16(color.red) * 257, green: UInt16(color.green) * 257,
                                       blue: UInt16(color.blue) * 257)
            })
        }
    }

    private func finishFind() {
        if ordinarySelection != nil { clearSearch() }
        useFindSelection(false)
    }

    override func performTextFinderAction(_ sender: Any?) {
        if (sender as? NSMenuItem)?.tag == NSTextFinder.Action.hideFindInterface.rawValue { finishFind() }
        super.performTextFinderAction(sender)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onAnnotationGeometryChanged?()
        if window == nil, workbenchFindBar?.isHidden == false {
            let item = NSMenuItem()
            item.tag = NSTextFinder.Action.hideFindInterface.rawValue
            performTextFinderAction(item)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed { onAnnotationGeometryChanged?() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        onAnnotationGeometryChanged?()
    }

    // SwiftTerm's copied content does not include DEC cursor visibility.
    private let cursorShown = OSAllocatedUnfairLock(initialState: true)
    var isTerminalCursorShown: Bool { cursorShown.withLock { $0 } }

    override nonisolated func showCursor(source: Terminal) {
        cursorShown.withLock { $0 = true }
        super.showCursor(source: source)
    }

    override nonisolated func hideCursor(source: Terminal) {
        cursorShown.withLock { $0 = false }
        super.hideCursor(source: source)
    }

    private func reconnectForTypedInput(_ text: String) -> Bool {
        guard !acceptsShellInput, let reconnect = onReconnectFromInput, let window, window.isKeyWindow,
              window.firstResponder === self, window.attachedSheet == nil,
              TerminalReconnectInput.isCommandEntry(text) else { return false }
        reconnect()
        return true
    }

    private func allowsReconnectKey(_ event: NSEvent) -> Bool {
        !event.isARepeat && event.modifierFlags.intersection([.command, .control]).isEmpty
    }

    func consumePrivateKey(_ event: NSEvent) -> Bool {
        let privacy = TerminalPrivateInput.shared
        guard privacy.isLocked, let window, window.isKeyWindow, window.firstResponder === self,
              event.windowNumber == 0 || event.windowNumber == window.windowNumber else { return false }
        if event.keyCode == 53, event.modifierFlags.intersection([.command, .control, .shift, .option]).isEmpty {
            if !event.isARepeat {
                privacy.sealEditing()
                // A native IME can commit synchronously while being discarded. Keep
                // the privacy lock in force until the marked state is cleared.
                inputContext?.discardMarkedText()
                unmarkText()
                privacy.cancel()
            }
            return true
        }
        if mayEditPrivateInput?() == true { return false }
        privacy.sealEditing()
        // Keep workbench navigation shortcuts usable. All terminal-facing input
        // routes still check the lock; in particular Cmd-V cannot bypass it.
        return !event.modifierFlags.contains(.command)
    }

    func consumeReconnectKey(_ event: NSEvent) -> Bool {
        guard !TerminalPrivateInput.shared.isLocked, onReconnectFromInput != nil, allowsReconnectKey(event), !hasMarkedText(),
              event.windowNumber == 0 || event.windowNumber == window?.windowNumber else { return false }
        return reconnectForTypedInput(event.characters ?? "")
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if TerminalPrivateInput.shared.isLocked && mayEditPrivateInput?() != true {
            TerminalPrivateInput.shared.sealEditing()
            unmarkText()
            return
        }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    fileprivate func discardPrivateComposition() {
        guard hasMarkedText() else { return }
        inputContext?.discardMarkedText()
        unmarkText()
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        // AppKit can deliver a delayed commit to the previous responder. It
        // must never send input there, even after Escape in another terminal.
        guard window?.isKeyWindow == true, window?.firstResponder === self else { unmarkText(); return }
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        if TerminalPrivateInput.shared.isLocked {
            unmarkText()
            nativeText = true
            defer { nativeText = false }
            terminalDelegate?.send(source: self, data: Array(text.utf8)[...])
            return
        }
        if onReconnectFromInput != nil,
           NSApp.currentEvent.map({ $0.type != .keyDown || allowsReconnectKey($0) }) != false {
            if reconnectForTypedInput(text) { unmarkText(); return }
        }
        nativeText = true
        defer { nativeText = false }
        super.insertText(string, replacementRange: replacementRange)
    }

    override nonisolated func send(source: Terminal, data: ArraySlice<UInt8>) {
        // SwiftTerm delivers this path asynchronously, including both emulator replies and
        // paste. Carry its origin across the hop; a stale NSEvent can look like a user key.
        let bytes = Array(data)
        let paste = Thread.isMainThread && MainActor.assumeIsolated { userPaste }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.deliveringTerminalReply = !paste
            self.userPaste = paste
            defer { self.deliveringTerminalReply = false; self.userPaste = false }
            self.terminalDelegate?.send(source: self, data: bytes[...])
        }
    }

    fileprivate func inputOrigin(for bytes: [UInt8]) -> NativeTerminalSuggestions.Input {
        guard !userPaste, !deliveringTerminalReply, let window, window.isKeyWindow,
              window.firstResponder === self else { return .other }
        let event = NSApp.currentEvent.flatMap { event in
            event.type == .keyDown && (event.windowNumber == 0 || event.windowNumber == window.windowNumber)
                && !event.modifierFlags.contains(.command) ? event : nil
        }
        if nativeText { return .text }
        if let event, (event.keyCode == 36 || event.keyCode == 76), bytes == [13] || bytes == [10],
           event.modifierFlags.intersection([.control, .shift, .option]).isEmpty, !hasMarkedText() {
            return event.isARepeat ? .repeatedReturn : .returnKey
        }
        if let event, !hasMarkedText(), !event.modifierFlags.contains(.control),
           let characters = event.characters, characters.utf8.elementsEqual(bytes),
           characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) { return .text }
        return event == nil ? .other : .edit
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), !reportsContextClick(event) {
            showContextActions(at: event.locationInWindow)
            return
        }
        useFindSelection(false)
        if window?.makeFirstResponder(self) == true { onFocus?() }
        super.mouseDown(with: event)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        if let event, event.type == .rightMouseDown || event.modifierFlags.contains(.control),
           !reportsContextClick(event) { return true }
        return super.acceptsFirstMouse(for: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        forwardedRightPress = reportsContextClick(event)
        if forwardedRightPress { super.rightMouseDown(with: event) }
        else { showContextActions(at: event.locationInWindow) }
    }

    override func rightMouseUp(with event: NSEvent) {
        if forwardedRightPress { super.rightMouseUp(with: event) }
        forwardedRightPress = false
    }

    override func rightMouseDragged(with event: NSEvent) {
        if forwardedRightPress { super.rightMouseDragged(with: event) }
    }

    override func menu(for event: NSEvent) -> NSMenu? { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow {
            onPrivateFocusLost?()
            terminalPopup.dismiss()
            forwardedRightPress = false
        }
        super.viewWillMove(toWindow: newWindow)
    }

    // Ordinary right-click still belongs to full-screen programs that request mouse reports.
    // Holding Shift explicitly asks for the local panel instead.
    private func reportsContextClick(_ event: NSEvent) -> Bool {
        acceptsShellInput && allowMouseReporting && currentMouseMode.sendButtonPress() && !event.modifierFlags.contains(.shift)
    }

    private func showContextActions(at location: NSPoint) {
        let canCopy = getSelection()?.isEmpty == false
        let canPaste = acceptsShellInput && workbenchClipboard.availableType(from: [.string]) != nil
        guard canCopy || canPaste else { return }
        terminalPopup.anchor = self
        terminalPopup.show(title: WorkbenchLocalization.string("终端", language: language), items: [
            WorkbenchPopupItem(WorkbenchLocalization.string("复制", language: language), icon: "doc.on.doc",
                               enabled: canCopy, shortcutHint: "⌘C") { [weak self] in
                guard let self, self.window != nil, self.getSelection()?.isEmpty == false else { return }
                self.copy(self)
            },
            WorkbenchPopupItem(WorkbenchLocalization.string("粘贴", language: language), icon: "clipboard",
                               enabled: canPaste, shortcutHint: "⌘V") { [weak self] in
                guard let self, self.window != nil else { return }
                self.paste(self)
            },
        ], at: location)
    }

    override func copy(_ sender: Any) {
        guard let text = getSelection(), !text.isEmpty else { return }
        workbenchClipboard.clearContents()
        if workbenchClipboard.setString(text, forType: .string) { onClipboard?(.copied()) }
    }

    private func pasteAndNotify(_ text: String) {
        if onPrivatePaste?(text) == true { return }
        userPaste = true
        defer { userPaste = false }
        pasteText(text)
        onClipboard?(.pasted())
    }

    override func paste(_ sender: Any) {
        guard acceptsShellInput, let text = workbenchClipboard.string(forType: .string), !text.isEmpty else { return }
        if onPrivatePaste?(text) == true { return }
        switch TerminalPastePolicy.decision(for: text) {
        case .rejected:
            onNotice?(WorkbenchLocalization.string("未粘贴：文本过长或含终端控制字符。", language: language))
        case .direct:
            pasteAndNotify(text)
        case .confirm:
            guard let window, window.attachedSheet == nil else { return }
            let alert = NSAlert()
            alert.messageText = WorkbenchLocalization.string("粘贴多行文本？", language: language)
            let preview = String(text.prefix(320))
            let suffix = preview.count < text.count ? "\n…" : ""
            alert.informativeText = WorkbenchLocalization.string("Shell 可能逐行执行。请核对后再粘贴。\n\n\(preview + suffix)", language: language)
            alert.addButton(withTitle: WorkbenchLocalization.string("粘贴", language: language))
            alert.addButton(withTitle: WorkbenchLocalization.string("取消", language: language)).keyEquivalent = "\r"
            alert.buttons.first?.keyEquivalent = ""
            alert.beginSheetModal(for: window) { [weak self] choice in
                guard choice == .alertFirstButtonReturn else { return }
                Task { @MainActor [weak self] in
                    // Paste the inspected snapshot, not whatever may now be on the clipboard.
                    guard let self, self.acceptsShellInput, self.window != nil else { return }
                    self.pasteAndNotify(text)
                }
            }
        }
    }
}

struct TerminalDirectoryReport: Equatable {
    let path: String
    let revision: UInt64
}

@MainActor
final class TerminalSurface: TerminalViewDelegate {
    static let canvas = TerminalColorRole.background.defaultColor.nsColor

    let view: ShellTerminalView
    let nativeSuggestions: NativeTerminalSuggestions
    private struct BashAnchor {
        let row: Int
        let column: Int
        let cells: [String]
        let isWrapped: Bool
    }
    private var bashAnchor: BashAnchor?
    private var submittedAnchor: BashAnchor?
    private struct ErrorAnchor {
        let id: UUID
        var rows: ClosedRange<Int>
        var columns: Int
        let prompt: [String]
    }
    private var errorAnchor: ErrorAnchor?
    private struct CommandBlock {
        let id = UUID()
        let serial: UInt64
        let status: UInt8
        let displayRows: Range<Int>
        let proof: Int
    }
    // Retain only the verified block's boundaries and status, not its text.
    private var commandBlocks: [CommandBlock] = []
    private var blockDimensions: TerminalDimensions?
    private var newestBlockSerial: UInt64?
    private var hoverPoint: NSPoint?
    private var pointerExit: Task<Void, Never>?
    private var hoverOverHelp = false
    private var annotationRefreshQueued = false
    private var feedingTerminal = false
    private let supportsNativeSuggestions: Bool
    private var appliedSettings: TerminalSettings
    private let remoteAddress: String?
    private var settingsSubscription: AnyCancellable?
    var onInput: (([UInt8]) -> Void)?
    var onDraftInput: (([UInt8]) -> Bool)?
    var onSize: ((TerminalSize) -> Void)?
    var onDirectory: (() -> Void)?
    var currentRemoteDirectory: String? { filter.remoteDirectory }
    private(set) var directoryReport: TerminalDirectoryReport?
    private var filter = TerminalOutputFilter()
    private var lastSize: TerminalSize?
    private var capture: TerminalRecording?
    private var captureStart: TimeInterval = 0
    var recordingStatus: (isRecording: Bool, bytes: Int, truncated: Bool) {
        (capture != nil, capture?.byteCount ?? 0, capture?.truncated ?? false)
    }
    private var awaitingInputEcho = false
    private var promptDirectoryUser: String?
    private var promptDirectoryTask: Task<Void, Never>?

    func trackPromptDirectory(for user: String?) {
        guard promptDirectoryUser != user else { return }
        promptDirectoryUser = user
        promptDirectoryTask?.cancel()
        promptDirectoryTask = nil
        if user != nil { samplePromptDirectory() }
        else if currentRemoteDirectory == nil { directoryReport = nil }
    }

    private func samplePromptDirectory() {
        guard currentRemoteDirectory == nil, let user = promptDirectoryUser, promptDirectoryTask == nil else { return }
        // Sample at most once per output burst instead of inspecting each terminal chunk.
        promptDirectoryTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
            guard let self else { return }
            promptDirectoryTask = nil
            guard currentRemoteDirectory == nil, let path = directoryHint(for: user) else { return }
            recordDirectory(path)
        }
    }

    private func recordDirectory(_ path: String) {
        // The server may distinguish canonically equivalent Unicode filenames.
        guard directoryReport?.path.utf8.elementsEqual(path.utf8) != true else { return }
        directoryReport = TerminalDirectoryReport(path: path, revision: (directoryReport?.revision ?? 0) &+ 1)
        onDirectory?()
    }

    /// A best-effort SFTP path hint, never a command or proof of the remote cwd.
    func directoryHint(for user: String) -> String? {
        guard view.acceptsShellInput else { return nil }
        if let reported = currentRemoteDirectory { return reported }

        // Bash's bracketed paste mode is normal at an idle prompt. In contrast,
        // mouse tracking and application key modes are typical of foreground TUIs.
        guard !awaitingInputEcho, !view.hasMarkedText(), view.isTerminalCursorShown,
              let snapshot = view.terminalContentSnapshot(region: .history(maximumScrollbackRows: 0), buffer: .normal),
              !snapshot.inputState.isAlternateBuffer, !snapshot.inputState.applicationCursor,
              !snapshot.inputState.applicationKeypad, snapshot.inputState.mouseMode == .off,
              snapshot.inputState.keyboardEnhancementFlags.isEmpty, !snapshot.inputState.focusReportingEnabled else { return nil }

        // Look at only the live cursor row, never a visible/history row chosen by its text.
        let index = snapshot.cursorRow - snapshot.liveTopRow
        let column = snapshot.cursorColumn
        guard snapshot.rows.indices.contains(index) else { return nil }
        let row = snapshot.rows[index]
        guard row.absoluteRow == snapshot.cursorRow, !row.isWrapped,
              index + 1 == snapshot.rows.count || !snapshot.rows[index + 1].isWrapped,
              column > 0, column < row.cells.count, row.cells.dropFirst(column).allSatisfy(\.isBlank) else { return nil }

        let prefix = row.cells.prefix(column)
        guard prefix.allSatisfy({ $0.width == 1 && !$0.isBlank && !$0.attribute.style.contains(.invisible) }) else { return nil }
        return TerminalPromptDirectory.absolutePath(beforeCursor: prefix.map(\.text).joined(), user: user)
    }

    init(settingsStore: TerminalSettingsStore = .shared, remoteAddress: String? = nil, bash: IntegratedBashStartup? = nil) {
        supportsNativeSuggestions = bash != nil
        nativeSuggestions = NativeTerminalSuggestions(startup: bash)
        let settings = settingsStore.current
        appliedSettings = settings
        self.remoteAddress = remoteAddress
        var options = TerminalOptions.default
        // The startup limit is intentional: lowering it must not trim existing terminal history.
        options.scrollback = settings.scrollback
        options.cursorStyle = .steadyBar
        options.ansi256PaletteStrategy = .xterm
        options.enableSixelReported = false
        options.kittyGraphics = KittyGraphicsConfiguration(storageLimitBytesPerScreen: 0)
        options.enableOsc8Hyperlinks = false
        options.enableRectangularAreaChecksum = false
        options.maximumOscBytes = 4 * 1024
        view = ShellTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 400),
                                 font: settings.resolvedFont, options: options)
        view.terminalDelegate = self
        view.linkReporting = .none
        view.semanticPromptClickBehavior = .disabled
        view.bellStyle = .none
        view.copyOnSelect = .off
        view.configureFind()
        view.collapseBrightColorsToBase = false
        view.applyColors(settings)
        view.applyLanguage(settings.language, remoteAddress: remoteAddress)
        view.onAnnotationGeometryChanged = { [weak self] in self?.scheduleAnnotationRefresh() }
        if supportsNativeSuggestions {
            view.onTroubleshootingPointer = { [weak self] point in self?.updateTroubleshootingPointer(point) }
            view.onShellInputClosed = { [weak self] in
                guard let self else { return }
                bashAnchor = nil
                errorAnchor = nil
                submittedAnchor = nil
                commandBlocks.removeAll()
                newestBlockSerial = nil
                hoverPoint = nil
                pointerExit?.cancel()
                nativeSuggestions.setTroubleshootingAnchor(nil)
                nativeSuggestions.disable()
            }
        }
        view.mayEditPrivateInput = { [weak self] in
            guard let self else { return false }
            return TerminalPrivateInput.shared.canEdit(nativeSuggestions) && hasTerminalKeyboardFocus && bashEchoIsCurrent()
        }
        view.onPrivateFocusLost = { [weak self] in
            guard let self else { return }
            TerminalPrivateInput.shared.seal(owner: nativeSuggestions)
        }
        nativeSuggestions.onDiscardPrivateComposition = { [weak view] in view?.discardPrivateComposition() }
        view.onPrivatePaste = { [weak self] text in
            let privacy = TerminalPrivateInput.shared
            guard let self else { return privacy.isLocked }
            if privacy.isLocked && !privacy.canEdit(nativeSuggestions) {
                privacy.sealEditing()
                return true
            }
            guard supportsNativeSuggestions else { return privacy.isLocked }
            return nativeSuggestions.pastePrivate(text, echoVerified: hasTerminalKeyboardFocus && bashEchoIsCurrent())
        }
        settingsSubscription = settingsStore.$current.dropFirst().sink { [weak self] settings in
            self?.updateSettings(settings)
        }
    }

    private func updateSettings(_ settings: TerminalSettings) {
        if settings.language != appliedSettings.language {
            view.applyLanguage(settings.language, remoteAddress: remoteAddress)
        }
        if settings.fontSize != appliedSettings.fontSize || settings.fontFamily != appliedSettings.fontFamily {
            let font = settings.resolvedFont
            if font != view.font {
                view.font = font
                scheduleAnnotationRefresh()
            }
        }
        if TerminalColorRole.allCases.contains(where: { settings[$0] != appliedSettings[$0] }) {
            view.applyColors(settings, comparedTo: appliedSettings)
        }
        appliedSettings = settings
    }

    func feed(_ bytes: [UInt8]) {
        let printable = filter.process(bytes)
        if !printable.isEmpty, capture != nil, capture?.truncated == false {
            let elapsed = (ProcessInfo.processInfo.systemUptime - captureStart) * 1000
            capture?.append(printable, at: UInt32(max(0, min(Double(UInt32.max), elapsed))))
        }
        var offset = 0
        feedingTerminal = true
        defer { feedingTerminal = false }
        for report in filter.promptReports where supportsNativeSuggestions && nativeSuggestions.accepts(report) {
            render(printable[offset..<report.offset])
            offset = report.offset
            bashAnchor = currentBashCursor(expected: "", checkingMarker: true)
            let verifiedRow = verifiedSubmittedRow(before: bashAnchor)
            recordCompletedBlock(report, through: verifiedRow)
            if let diagnostic = nativeSuggestions.ready(report, atValidCursor: bashAnchor != nil, submittedEchoVerified: verifiedRow != nil),
               let bashAnchor, let verifiedRow {
                anchorDiagnostic(diagnostic, after: verifiedRow, before: bashAnchor)
            }
            submittedAnchor = nil
            if bashAnchor != nil { awaitingInputEcho = false }
        }
        render(printable[offset...])
        if !printable.isEmpty { awaitingInputEcho = false }
        scheduleAnnotationRefresh()
        if let reported = currentRemoteDirectory { recordDirectory(reported) }
        else if !printable.isEmpty { samplePromptDirectory() }
    }

    private func render(_ bytes: ArraySlice<UInt8>) {
        guard !bytes.isEmpty else { return }
        if supportsNativeSuggestions { nativeSuggestions.observe(Array(bytes)) }
        view.feed(byteArray: bytes)
    }

    private func recordCompletedBlock(_ report: TerminalPromptReport, through verifiedRow: Int?) {
        newestBlockSerial = nil
        guard let start = submittedAnchor, let end = bashAnchor, verifiedRow != nil,
              nativeSuggestions.submittedSerial == report.serial - 1,
              let dimensions = view.terminalInputStateSnapshot()?.dimensions,
              let proof = blockProof(start: start.row, end: end.row) else { return }
        if blockDimensions != dimensions || commandBlocks.last.map({ $0.displayRows.upperBound > start.row }) == true {
            commandBlocks.removeAll()
        }
        blockDimensions = dimensions
        newestBlockSerial = report.serial
        commandBlocks.append(.init(serial: report.serial, status: report.status, displayRows: start.row..<end.row, proof: proof))
        if commandBlocks.count > 48 { commandBlocks.removeFirst() }
    }

    private func blockProof(start: Int, end: Int) -> Int? {
        // Buffer indexes are recycled on scrollback eviction. Never trust them
        // alone: require both original boundary rows before offering/sending help.
        guard start < end,
              let first = view.terminalContentSnapshot(region: .rows(start..<(start + 1)), buffer: .normal)?.rows.first,
              let last = view.terminalContentSnapshot(region: .rows((end - 1)..<end), buffer: .normal)?.rows.first,
              first.absoluteRow == start, last.absoluteRow == end - 1 else { return nil }
        var proof = Hasher()
        for row in [first, last] {
            proof.combine(row.isWrapped)
            for cell in row.cells { proof.combine(cell.text); proof.combine(cell.width) }
        }
        return proof.finalize()
    }

    private func updateTroubleshootingPointer(_ point: NSPoint?) {
        pointerExit?.cancel()
        if let point {
            hoverPoint = point
            scheduleAnnotationRefresh()
        } else {
            // Give the pointer time to cross from AppKit into the SwiftUI chip.
            pointerExit = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                guard let self, !hoverOverHelp else { return }
                hoverPoint = nil
                scheduleAnnotationRefresh()
            }
        }
    }

    func hoveringTroubleshootingButton(_ active: Bool) {
        hoverOverHelp = active
        if !active, let window = view.window {
            updateTroubleshootingPointer(window.mouseLocationOutsideOfEventStream)
        }
    }

    private func troubleshootingPlacement() -> NativeTerminalSuggestions.TroubleshootingAnchor? {
        guard !commandBlocks.isEmpty, let container = view.superview as? TerminalContainer,
              view.window?.isKeyWindow == true, view.acceptsShellInput,
              let state = view.terminalInputStateSnapshot(), !state.isAlternateBuffer, state.mouseMode == .off,
              state.dimensions == blockDimensions else { return nil }
        let newest = commandBlocks.last.flatMap { $0.serial == newestBlockSerial && $0.status != 0 ? $0 : nil }
        guard hoverPoint != nil || newest != nil else { return nil }
        guard let viewport = view.terminalContentSnapshot(region: .viewport, buffer: .normal),
              state.dimensions.rows > 0 else { return nil }
        let height = view.getOptimalFrameSize().height / CGFloat(state.dimensions.rows)
        guard height > 0 else { return nil }
        let frame = view.convert(view.bounds, to: container)
        let left = frame.minX - container.bounds.minX
        let top = container.isFlipped ? frame.minY - container.bounds.minY : container.bounds.maxY - frame.maxY
        var target: (CommandBlock, Int)?
        if let point = hoverPoint {
            let local = view.convert(point, from: nil)
            let y = view.isFlipped ? local.y - view.bounds.minY : view.bounds.maxY - local.y
            if y >= 0, y < view.bounds.height, local.x >= view.bounds.minX, local.x < view.bounds.maxX {
                let row = viewport.capturedRange.lowerBound + Int(y / height)
                if viewport.capturedRange.contains(row), let block = commandBlocks.last(where: { $0.displayRows.contains(row) }) {
                    target = (block, row)
                }
            }
        }
        if target == nil, let newest, viewport.capturedRange.contains(newest.displayRows.upperBound - 1) {
            target = (newest, newest.displayRows.upperBound - 1)
        }
        guard let (block, row) = target,
              blockProof(start: block.displayRows.lowerBound, end: block.displayRows.upperBound) == block.proof else { return nil }
        let scroller = NSScroller.scrollerWidth(for: view.scrollerStyle == .overlay ? .small : .regular, scrollerStyle: view.scrollerStyle)
        let width = min(114, frame.width - scroller)
        guard width >= 42 else { return nil }
        let y = top + CGFloat(row - viewport.capturedRange.lowerBound) * height
        return .init(id: block.id, status: block.status,
                     frame: CGRect(x: left + frame.width - scroller - width, y: y, width: width, height: height))
    }

    func troubleshootingCategory(for id: UUID) -> TerminalTroubleshootingCategory? {
        guard troubleshootingPlacement()?.id == id,
              let block = commandBlocks.last(where: { $0.id == id }) else { return nil }
        if block.status == 0 { return .successfulExit }
        if let diagnostic = nativeSuggestions.diagnostic, diagnostic.serial == block.serial,
           annotationPlacement()?.canAnalyze == true, let category = diagnostic.evidence.analysisCategory {
            return .verifiedError(category)
        }
        return .unknownFailure
    }

    /// Match the full diagnostic block, with exact soft-wrap boundaries and a
    /// verified following prompt. Helper output is never used to construct a command.
    private func errorMatches(_ diagnostic: NativeTerminalSuggestions.Diagnostic, in snapshot: TerminalContentSnapshot,
                              prompt: [String], firstRows: Range<Int>) -> [ClosedRange<Int>] {
        let lines = diagnostic.evidence.renderedLines.map { Array($0.utf8) }
        let columns = snapshot.dimensions.cols
        guard columns > 0, !lines.isEmpty else { return [] }
        let rowCount = lines.reduce(0) { $0 + max(1, ($1.count + columns - 1) / columns) }
        let rows = snapshot.rows
        return rows.indices.compactMap { start in
            guard firstRows.contains(rows[start].absoluteRow), start + rowCount < rows.count else { return nil }
            var index = start
            for text in lines {
                var offset = 0
                repeat {
                    let row = rows[index]
                    let count = min(columns, text.count - offset)
                    guard row.isWrapped == (offset > 0), row.cells.count >= count,
                          zip(row.cells.prefix(count), text[offset..<(offset + count)]).allSatisfy({ cell, byte in
                              cell.width == 1 && cell.text.utf8.elementsEqual(CollectionOfOne(byte))
                                  && !cell.attribute.style.contains(.invisible)
                          }), row.cells.dropFirst(count).allSatisfy(\.isBlank) else { return nil }
                    offset += count
                    index += 1
                } while offset < text.count
            }
            let next = rows[index]
            guard !next.isWrapped, next.cells.count >= prompt.count,
                  next.cells.prefix(prompt.count).map(\.text) == prompt else { return nil }
            return rows[start].absoluteRow...rows[index - 1].absoluteRow
        }
    }

    private func anchorDiagnostic(_ diagnostic: NativeTerminalSuggestions.Diagnostic, after submitted: Int, before prompt: BashAnchor) {
        errorAnchor = nil
        guard submitted < prompt.row, prompt.row - submitted <= 36 else { return }
        let eligible = (submitted + 1)..<prompt.row
        guard let snapshot = view.terminalContentSnapshot(region: .rows(eligible.lowerBound..<(prompt.row + 1)), buffer: .normal) else { return }
        let matches = errorMatches(diagnostic, in: snapshot, prompt: prompt.cells, firstRows: eligible)
        guard matches.count == 1, let rows = matches.first, rows.upperBound == prompt.row - 1 else { return }
        errorAnchor = ErrorAnchor(id: diagnostic.id, rows: rows, columns: snapshot.dimensions.cols, prompt: prompt.cells)
    }

    private func scheduleAnnotationRefresh() {
        guard !annotationRefreshQueued,
              errorAnchor != nil || nativeSuggestions.annotation != nil || !commandBlocks.isEmpty
                || nativeSuggestions.troubleshootingAnchor != nil else { return }
        annotationRefreshQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            annotationRefreshQueued = false
            refreshAnnotation()
        }
    }

    private func refreshAnnotation() {
        let next = annotationPlacement()
        nativeSuggestions.setAnnotation(next)
        nativeSuggestions.setTroubleshootingAnchor(troubleshootingPlacement())
    }

    private func annotationPlacement() -> NativeTerminalSuggestions.Annotation? {
        guard let diagnostic = nativeSuggestions.diagnostic, var anchor = errorAnchor, anchor.id == diagnostic.id,
              let container = view.superview as? TerminalContainer, view.window != nil, view.acceptsShellInput,
              let state = view.terminalInputStateSnapshot(), !state.isAlternateBuffer else { return nil }
        let columns = state.dimensions.cols
        let rows = state.dimensions.rows
        guard columns > 0, rows > 0 else { return nil }
        if anchor.columns != columns {
            let range: Range<Int>
            let promptRow: Int?
            if nativeSuggestions.currentSerial == diagnostic.serial, !awaitingInputEcho,
               let echo = nativeSuggestions.expectedEcho(), let cursor = currentBashCursor(expected: echo),
               cursor.cells == anchor.prompt {
                // Reflow can change many rows above the live prompt. When it is still
                // the same observed prompt, look immediately before its verified echo.
                range = max(0, cursor.row - 36)..<cursor.row
                promptRow = cursor.row
            } else {
                // For scrollback, never chase the same error text across the buffer.
                range = max(0, anchor.rows.lowerBound - 32)..<(anchor.rows.upperBound + 33)
                promptRow = nil
            }
            let end = promptRow.map { $0 + 1 } ?? range.upperBound + 36
            let snapshot = view.terminalContentSnapshot(region: .rows(range.lowerBound..<end), buffer: .normal)
            let matches = snapshot.map { errorMatches(diagnostic, in: $0, prompt: anchor.prompt, firstRows: range) } ?? []
            let eligible = matches.filter { match in promptRow.map { match.upperBound == $0 - 1 } ?? true }
            guard eligible.count == 1, let match = eligible.first else { return nil }
            anchor.rows = match
            anchor.columns = columns
            errorAnchor = anchor
        }
        let proof = view.terminalContentSnapshot(region: .rows(anchor.rows.lowerBound..<(anchor.rows.upperBound + 2)), buffer: .normal)
        guard let proof, errorMatches(diagnostic, in: proof, prompt: anchor.prompt,
                                     firstRows: anchor.rows.lowerBound..<(anchor.rows.lowerBound + 1)) == [anchor.rows] else {
            errorAnchor = nil
            return nil
        }
        guard let viewport = view.terminalContentSnapshot(region: .viewport, buffer: .normal),
              viewport.capturedRange.contains(anchor.rows.upperBound) else { return nil }
        let recommended = view.getOptimalFrameSize().size
        let scroller = NSScroller.scrollerWidth(for: view.scrollerStyle == .overlay ? .small : .regular, scrollerStyle: view.scrollerStyle)
        let cellWidth = (recommended.width - (view.scrollerStyle == .legacy ? scroller : 0)) / CGFloat(columns)
        let cellHeight = recommended.height / CGFloat(rows)
        guard cellWidth > 0, cellHeight > 0 else { return nil }
        // SwiftTerm is top-aligned inside the inset AppKit canvas. Convert to the
        // top-leading coordinate system of the overlay, including actual split sizing.
        let frame = view.convert(view.bounds, to: container)
        let top = container.isFlipped ? frame.minY - container.bounds.minY : container.bounds.maxY - frame.maxY
        let left = frame.minX - container.bounds.minX
        let edge = min(left + max(0, frame.width - scroller), left + cellWidth * CGFloat(columns))
        let bottom = container.bounds.height
        let index = anchor.rows.upperBound - viewport.capturedRange.lowerBound
        let rowTop = top + CGFloat(index) * cellHeight
        let lastLineLength = diagnostic.evidence.renderedLines.last?.utf8.count ?? 0
        let length = lastLineLength == 0 ? 0 : (lastLineLength - 1) % columns + 1
        let rightX = left + CGFloat(length) * cellWidth + 7
        let right = CGRect(x: rightX, y: rowTop, width: max(0, edge - rightX), height: cellHeight)
        var below: CGRect?
        if viewport.rows.indices.contains(index + 1) {
            let next = viewport.rows[index + 1]
            var used = 0
            for (i, cell) in next.cells.enumerated() where !cell.isBlank { used = max(used, i + cell.width) }
            let caretEdge = next.absoluteRow == viewport.cursorRow ? CGFloat(viewport.cursorColumn) * cellWidth + 3 : 0
            let x = left + max(CGFloat(used) * cellWidth, caretEdge) + 6
            let y = rowTop + cellHeight
            let available = viewport.rows.indices.contains(index + 2) ? cellHeight : bottom - y
            below = CGRect(x: x, y: y, width: max(0, edge - x), height: max(0, available))
        }
        let canAnalyze = nativeSuggestions.currentSerial == diagnostic.serial && bashEchoIsCurrent()
            && viewport.capturedRange.contains(viewport.cursorRow)
        let canFill = canAnalyze && nativeSuggestions.canFill(diagnostic) && view.window?.firstResponder === view
        return .init(diagnostic: diagnostic, row: anchor.rows.upperBound, right: right, below: below,
                     canAnalyze: canAnalyze, canFill: canFill)
    }

    func isVisibleDiagnostic(_ diagnostic: NativeTerminalSuggestions.Diagnostic) -> Bool {
        annotationPlacement()?.diagnostic == diagnostic
    }

    func canAnalyzeDiagnostic(_ diagnostic: NativeTerminalSuggestions.Diagnostic) -> Bool {
        guard let annotation = annotationPlacement() else { return false }
        return annotation.diagnostic == diagnostic && annotation.canAnalyze
    }

    func fillShellDiagnostic(_ diagnostic: NativeTerminalSuggestions.Diagnostic, recipe: TerminalErrorAIRecipe? = nil) -> Bool {
        guard view.window?.isKeyWindow == true, annotationPlacement()?.canFill == true, nativeSuggestions.annotation?.diagnostic == diagnostic,
              let onDraftInput else { return false }
        return nativeSuggestions.fillDiagnostic(diagnostic, recipe: recipe, echoVerified: bashEchoIsCurrent(), send: onDraftInput)
    }

    func copyShellDraft(_ text: String) {
        guard view.window != nil, TerminalSuggestionHistory.acceptsCommand(text) else { return }
        let clipboard = view.workbenchClipboard
        clipboard.clearContents()
        if clipboard.setString(text, forType: .string) { view.onClipboard?(.copied()) }
    }

    func startRecording() {
        guard capture == nil, view.acceptsShellInput else { return }
        captureStart = ProcessInfo.processInfo.systemUptime
        capture = TerminalRecording(rows: lastSize?.rows ?? 24, columns: lastSize?.cols ?? 80)
    }

    func stopRecording() -> TerminalRecording? {
        let result = capture
        capture = nil
        return result
    }

    func jumpToPrompt(previous: Bool) {
        if let row = previous ? view.previousSemanticPromptRow() : view.nextSemanticPromptRow() {
            view.scrollTo(row: row)
        } else {
            view.onNotice?(WorkbenchLocalization.string("没有可跳转的命令标记。请确认 Shell 已启用 OSC 133 集成。"))
        }
    }

    func selectCommandOutput() {
        if !view.selectSemanticCommandOutput() {
            view.onNotice?(WorkbenchLocalization.string("当前没有可选择的命令输出。"))
        }
    }

    func commandBytes(_ text: String, submit: Bool) -> [UInt8]? {
        guard !TerminalPrivateInput.shared.isLocked, view.acceptsShellInput, !view.hasMarkedText(), TerminalCommandText.accepts(text),
              let state = view.terminalInputStateSnapshot(),
              !state.isAlternateBuffer, !state.applicationCursor, !state.applicationKeypad,
              state.mouseMode == .off, state.keyboardEnhancementFlags.isEmpty else { return nil }
        let payload = state.bracketedPasteMode ? "\u{1b}[200~\(text)\u{1b}[201~" : text
        return Array((payload + (submit ? "\r" : "")).utf8)
    }

    private var hasTerminalKeyboardFocus: Bool {
        view.window?.isKeyWindow == true && view.window?.firstResponder === view
    }

    private var normalBashInput: Bool {
        view.window != nil && view.isTerminalCursorShown && bashTerminalMode
            && (!view.hasMarkedText() || nativeSuggestions.capture != nil || nativeSuggestions.clipPrefix == "/ai")
    }

    private var bashTerminalMode: Bool {
        guard supportsNativeSuggestions, view.acceptsShellInput,
              let state = view.terminalInputStateSnapshot() else { return false }
        return !state.isAlternateBuffer && !state.applicationCursor && !state.applicationKeypad
            && state.mouseMode == .off && state.keyboardEnhancementFlags.isEmpty && !state.focusReportingEnabled
    }

    private func currentBashCursor(expected: String, checkingMarker: Bool = false) -> BashAnchor? {
        // A freshly authenticated startup can produce the first marker before the
        // view is mounted. It never grants keyboard or draft access without focus.
        guard checkingMarker ? bashTerminalMode : normalBashInput,
              let snapshot = view.terminalContentSnapshot(region: .history(maximumScrollbackRows: 0), buffer: .normal) else { return nil }
        let index = snapshot.cursorRow - snapshot.liveTopRow
        let column = snapshot.cursorColumn
        let start = column - expected.utf8.count
        guard snapshot.rows.indices.contains(index), (0...512).contains(start) else { return nil }
        let row = snapshot.rows[index]
        // Bash may clear the old tail and show the cursor immediately after
        // printing its marker. Bind the cursor here; require the blank tail
        // when actually intercepting input or adopting a draft.
        guard row.absoluteRow == snapshot.cursorRow, column < row.cells.count,
              checkingMarker || row.cells.dropFirst(column).allSatisfy(\.isBlank) else { return nil }
        let entered = row.cells[start..<column]
        guard entered.allSatisfy({ $0.width == 1 && !$0.attribute.style.contains(.invisible) }),
              entered.map(\.text).joined().utf8.elementsEqual(expected.utf8) else { return nil }
        return BashAnchor(row: snapshot.cursorRow, column: start, cells: row.cells.prefix(start).map(\.text), isWrapped: row.isWrapped)
    }

    func bashEchoIsCurrent() -> Bool {
        guard !awaitingInputEcho, let bashAnchor, let expected = nativeSuggestions.expectedEcho(),
              let cursor = currentBashCursor(expected: expected) else { return false }
        return bashAnchor.row == cursor.row && bashAnchor.column == cursor.column && bashAnchor.cells == cursor.cells
            && bashAnchor.isWrapped == cursor.isWrapped
    }

    private func verifiedSubmittedRow(before prompt: BashAnchor?) -> Int? {
        guard let prompt, let submittedAnchor, let command = nativeSuggestions.submittedCommand else { return nil }
        return verifiedSubmittedRow(command: command, from: submittedAnchor, before: prompt)
    }

    private func verifiedSubmittedRow(command: String, from submittedAnchor: BashAnchor, before prompt: BashAnchor) -> Int? {
        // The proof only needs the command and its following wrap state, not the
        // whole output. Long runs with many lines use the same check as short runs.
        let end = min(prompt.row + 1, submittedAnchor.row + command.utf8.count + 2)
        guard prompt.row > submittedAnchor.row,
              let snapshot = view.terminalContentSnapshot(region: .rows(submittedAnchor.row..<end), buffer: .normal),
              let first = snapshot.rows.first, first.absoluteRow == submittedAnchor.row,
              first.isWrapped == submittedAnchor.isWrapped, first.cells.count >= submittedAnchor.column,
              first.cells.prefix(submittedAnchor.column).map(\.text) == submittedAnchor.cells else { return nil }
        let expected = Array(command.utf8)
        var consumed = 0
        for (index, row) in snapshot.rows.enumerated() {
            let start = index == 0 ? submittedAnchor.column : 0
            guard index == 0 || row.isWrapped, row.cells.count > start else { return nil }
            let count = min(row.cells.count - start, expected.count - consumed)
            guard zip(row.cells[start..<(start + count)], expected[consumed..<(consumed + count)]).allSatisfy({ cell, byte in
                cell.width == 1 && !cell.attribute.style.contains(.invisible) && cell.text.utf8.elementsEqual(CollectionOfOne(byte))
            }) else { return nil }
            consumed += count
            if consumed == expected.count {
                guard row.cells.dropFirst(start + count).allSatisfy(\.isBlank),
                      index + 1 == snapshot.rows.count || !snapshot.rows[index + 1].isWrapped else { return nil }
                return row.absoluteRow
            }
        }
        return nil
    }

    func insertShellSuggestion(_ candidate: NativeTerminalSuggestions.Candidate) -> Bool {
        guard let onDraftInput else { return false }
        return nativeSuggestions.draft(candidate, echoVerified: bashEchoIsCurrent(), send: onDraftInput)
    }

    func openShellAI() {
        guard view.acceptsShellInput, view.window?.attachedSheet == nil else { return }
        nativeSuggestions.openReview(atVerifiedPrompt: bashEchoIsCurrent())
    }

    func canInsertShellAI(_ review: NativeTerminalSuggestions.Review) -> Bool {
        guard review.serial != nil, nativeSuggestions.review == review, nativeSuggestions.currentSerial == review.serial,
              nativeSuggestions.expectedEcho() == "", bashEchoIsCurrent() else { return false }
        return true
    }

    func insertShellAIDraft(_ command: String, review: NativeTerminalSuggestions.Review) -> Bool {
        guard canInsertShellAI(review), let onDraftInput else { return false }
        return nativeSuggestions.insertAI(command, from: review, echoVerified: true, send: onDraftInput)
    }

    func sentExternalInput() {
        bashAnchor = nil
        nativeSuggestions.invalidate(clearLocal: true)
        scheduleAnnotationRefresh()
    }

    func showFind() {
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        view.performTextFinderAction(item)
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard !data.isEmpty else { return }
        let bytes = Array(data)
        if feedingTerminal || view.deliveringTerminalReply {
            if view.acceptsShellInput { onInput?(bytes) }
            return
        }
        let privacy = TerminalPrivateInput.shared
        if privacy.isLocked {
            if bytes == [27], view.inputOrigin(for: bytes) == .edit,
               let event = NSApp.currentEvent, view.consumePrivateKey(event) { return }
            guard view.mayEditPrivateInput?() == true else {
                privacy.sealEditing()
                scheduleAnnotationRefresh()
                return
            }
        }
        guard view.acceptsShellInput else { return }
        var outgoing = bytes
        if supportsNativeSuggestions, nativeSuggestions.connected {
            if nativeSuggestions.submittedCommand != nil {
                // Input to a running command can include interactive secrets.
                // It is not an ordinary, single-line Bash invocation anymore.
                submittedAnchor = nil
                nativeSuggestions.invalidate(clearLocal: false)
            }
            let origin = view.inputOrigin(for: bytes)
            let needsEcho = origin.isReturn || bytes.first == 47 || !nativeSuggestions.clipPrefix.isEmpty || nativeSuggestions.capture != nil
            let focused = view.window?.isKeyWindow == true && view.window?.firstResponder === view
            let verified = needsEcho && focused && bashEchoIsCurrent()
            let before = nativeSuggestions.currentSerial
            outgoing = nativeSuggestions.process(bytes, origin: origin, normal: focused && normalBashInput,
                                                 echoVerified: verified, echoPending: awaitingInputEcho)
            if origin.isReturn, !outgoing.isEmpty, before != nil, nativeSuggestions.submittedCommand != nil {
                submittedAnchor = bashAnchor
            }
            scheduleAnnotationRefresh()
        }
        guard !outgoing.isEmpty else { return }
        // The cursor may still look idle until the next PTY output arrives.
        awaitingInputEcho = true
        onInput?(outgoing)
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        if let dimensions = blockDimensions, dimensions.cols != newCols || dimensions.rows != newRows {
            // Reflow can move rows. Never reattach an old request to an inferred row.
            commandBlocks.removeAll()
            blockDimensions = nil
            newestBlockSerial = nil
        }
        scheduleAnnotationRefresh()
        guard source.window != nil, newCols > 0, newRows > 0, source.bounds.width > 1, source.bounds.height > 1 else { return }
        let pixels = source.convertToBacking(source.bounds).size
        let size = TerminalSize(rows: UInt16(min(512, newRows)), cols: UInt16(min(512, newCols)),
                                width: UInt16(clamping: Int(pixels.width)), height: UInt16(clamping: Int(pixels.height)))
        guard lastSize != size else { return }
        lastSize = size
        onSize?(size)
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) { scheduleAnnotationRefresh() }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) { scheduleAnnotationRefresh() }
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {}
}

@MainActor
final class TerminalContainer: NSView {
    private weak var mounted: ShellTerminalView?
    private var wantsTerminalFocus = false
    private var troubleshootingTracking: NSTrackingArea?
    private var troubleshootingMonitor: Any?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = troubleshootingTracking { removeTrackingArea(area) }
        troubleshootingTracking = nil
        guard mounted?.onTroubleshootingPointer != nil else { return }
        // Like SwiftTerm, avoid .mouseMoved tracking areas, which can synthesize
        // spurious clicks on recent macOS versions. Never consume the local event.
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        troubleshootingTracking = area
    }

    private func updateTroubleshootingMonitor() {
        if let monitor = troubleshootingMonitor { NSEvent.removeMonitor(monitor); troubleshootingMonitor = nil }
        guard let window, mounted?.onTroubleshootingPointer != nil else { return }
        window.acceptsMouseMovedEvents = true
        troubleshootingMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            guard let self, event.window === self.window,
                  self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return event }
            self.mounted?.onTroubleshootingPointer?(event.locationInWindow)
            return event
        }
    }

    override func mouseEntered(with event: NSEvent) {
        window?.acceptsMouseMovedEvents = true
        mounted?.onTroubleshootingPointer?(event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        mounted?.onTroubleshootingPointer?(nil)
    }
    var onTerminalFocus: (() -> Void)?

    func update(_ terminal: ShellTerminalView, focused: Bool, onClipboard: ((WorkbenchToast) -> Void)?, onFocus: @escaping () -> Void) {
        let changed = mounted !== terminal || focused != wantsTerminalFocus
        onTerminalFocus = onFocus
        wantsTerminalFocus = focused
        mount(terminal)
        terminal.onClipboard = onClipboard
        if changed && focused { requestFocus() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateTroubleshootingMonitor()
        if wantsTerminalFocus { requestFocus() }
    }

    private func requestFocus() {
        DispatchQueue.main.async { [weak self] in
            guard let self, wantsTerminalFocus, let terminal = mounted, let window,
                  window.isKeyWindow, window.attachedSheet == nil, terminal.window === window,
                  window.firstResponder !== terminal else { return }
            window.makeFirstResponder(terminal)
            terminal.onAnnotationGeometryChanged?()
        }
    }

    fileprivate func matchCanvas(to view: ShellTerminalView) {
        layer?.backgroundColor = view.nativeBackgroundColor.cgColor
    }

    private func mount(_ view: ShellTerminalView) {
        guard mounted !== view || view.superview !== self else { return }
        unmount()
        view.removeFromSuperview()
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        matchCanvas(to: view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 15),
            view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            view.topAnchor.constraint(equalTo: topAnchor, constant: 11),
            view.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
        mounted = view
        updateTrackingAreas()
        updateTroubleshootingMonitor()
        view.onFocus = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, let mounted, let window = mounted.window, window.firstResponder === mounted else { return }
                onTerminalFocus?()
            }
        }
    }

    func unmount() {
        if let mounted, mounted.superview === self {
            mounted.onFocus = nil
            mounted.onClipboard = nil
            mounted.removeFromSuperview()
        }
        mounted = nil
        updateTroubleshootingMonitor()
        if let area = troubleshootingTracking { removeTrackingArea(area); troubleshootingTracking = nil }
    }
}

struct TerminalHost: NSViewRepresentable {
    let terminal: ShellTerminalView
    let focused: Bool
    var onClipboard: ((WorkbenchToast) -> Void)? = nil
    let onFocus: () -> Void

    func makeNSView(context: Context) -> TerminalContainer {
        let container = TerminalContainer()
        container.wantsLayer = true
        container.layer?.backgroundColor = TerminalSurface.canvas.cgColor
        container.update(terminal, focused: focused, onClipboard: onClipboard, onFocus: onFocus)
        return container
    }

    func updateNSView(_ view: TerminalContainer, context: Context) {
        view.update(terminal, focused: focused, onClipboard: onClipboard, onFocus: onFocus)
    }

    static func dismantleNSView(_ view: TerminalContainer, coordinator: ()) { view.unmount() }
}
