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

    func applyLanguage(_ language: WorkbenchLanguage) {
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
    var acceptsShellInput = false
    var rightClickPasteEnabled = false
    var onReconnectFromInput: (() -> Void)?
    var onNotice: ((String) -> Void)?
    var onClipboard: ((WorkbenchToast) -> Void)?
    var onEntityActions: ((String) -> [WorkbenchPopupItem])?
    var workbenchClipboard = NSPasteboard.general
    var onFocus: (() -> Void)?
    var onGeometrySync: (() -> Void)?
    private var userPaste = false
    private(set) var deliveringTerminalReply = false
    private nonisolated let replyDelivery = ReplyDelivery()

    @MainActor
    private final class ReplyDelivery {
        weak var view: ShellTerminalView?

        nonisolated init() {}

        var isUserPaste: Bool { view?.userPaste == true }

        func deliver(_ bytes: [UInt8], paste: Bool) {
            guard let view else { return }
            view.deliveringTerminalReply = !paste
            view.userPaste = paste
            defer { view.deliveringTerminalReply = false; view.userPaste = false }
            view.terminalDelegate?.send(source: view, data: bytes[...])
        }
    }

    override init(frame: CGRect, font: NSFont?, options: TerminalOptions) {
        super.init(frame: frame, font: font, options: options)
        replyDelivery.view = self
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        replyDelivery.view = self
    }
    private let terminalPopup = WorkbenchPopup()
    private var forwardedRightPress = false
    private var controlContextPress = false
    private let contextClick = WorkbenchContextClick()
    private weak var workbenchFindBar: WorkbenchFindBar?
    private var ordinarySelection: (fill: NSColor, ink: NSColor)?
    private var configuredPalette: TerminalPalette?
    private var appliedPalette: TerminalPalette?
    private var language: WorkbenchLanguage = .system

    func applyLanguage(_ language: WorkbenchLanguage, remoteAddress: String?) {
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

    func setPalette(_ palette: TerminalPalette) {
        configuredPalette = palette
        refreshColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        guard let configuredPalette else { return }
        let isLight = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua
        let palette = configuredPalette.resolved(isLight: isLight)
        let previous = appliedPalette
        guard previous != palette else { return }
        appliedPalette = palette
        nativeBackgroundColor = palette[.background].nsColor
        nativeForegroundColor = palette[.foreground].nsColor
        caretColor = palette[.cursor].nsColor
        caretTextColor = palette[.cursorText].nsColor
        let selection = (fill: palette[.selection].nsColor, ink: palette[.selectionText].nsColor)
        if ordinarySelection != nil { ordinarySelection = selection }
        else {
            selectedTextBackgroundColor = selection.fill
            selectedTextForegroundColor = selection.ink
        }
        (superview as? TerminalContainer)?.matchCanvas(to: self)

        if previous == nil || TerminalColorRole.ansi.contains(where: { palette[$0] != previous?[$0] }) {
            // Do not rewrite explicit xterm 256-color or truecolor values.
            installColors(TerminalColorRole.ansi.map { role in
                let color = palette[role]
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
        if window != nil {
            refreshColors()
            onGeometrySync?()
        }
        if window == nil, workbenchFindBar?.isHidden == false {
            let item = NSMenuItem()
            item.tag = NSTextFinder.Action.hideFindInterface.rawValue
            performTextFinderAction(item)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if window != nil { onGeometrySync?() }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        if window != nil {
            setFrameSize(frame.size)
            onGeometrySync?()
        }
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

    func consumeReconnectKey(_ event: NSEvent) -> Bool {
        guard onReconnectFromInput != nil, allowsReconnectKey(event), !hasMarkedText(),
              event.windowNumber == 0 || event.windowNumber == window?.windowNumber else { return false }
        return reconnectForTypedInput(event.characters ?? "")
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        // AppKit can deliver a delayed IME commit to the previous responder.
        guard window?.isKeyWindow == true, window?.firstResponder === self else { unmarkText(); return }
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        if onReconnectFromInput != nil,
           NSApp.currentEvent.map({ $0.type != .keyDown || allowsReconnectKey($0) }) != false {
            if reconnectForTypedInput(text) { unmarkText(); return }
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    override nonisolated func send(source: Terminal, data: ArraySlice<UInt8>) {
        // Keep the AppKit view on the main actor. Only the payload and the isolated
        // relay cross the queue boundary. Capture the paste origin before it resets.
        let delivery = replyDelivery
        let bytes = Array(data)
        let paste = Thread.isMainThread && MainActor.assumeIsolated { delivery.isUserPaste }
        DispatchQueue.main.async { delivery.deliver(bytes, paste: paste) }
    }

    override func mouseDown(with event: NSEvent) {
        controlContextPress = event.modifierFlags.contains(.control) && !reportsContextClick(event)
        if controlContextPress {
            trackContextClick(event)
            return
        }
        useFindSelection(false)
        if window?.makeFirstResponder(self) == true { onFocus?() }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if !controlContextPress { super.mouseDragged(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        defer { controlContextPress = false }
        if !controlContextPress { super.mouseUp(with: event) }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        if let event, WorkbenchContextClick.Press.Button(event) != nil,
           !reportsContextClick(event) { return true }
        return super.acceptsFirstMouse(for: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        forwardedRightPress = reportsContextClick(event)
        if forwardedRightPress {
            super.rightMouseDown(with: event)
        } else if rightClickPasteEnabled && !event.modifierFlags.contains(.shift) {
            if window?.makeFirstResponder(self) == true { onFocus?() }
            if let selected = getSelection(), !selected.isEmpty {
                copy(self)
            } else if acceptsShellInput {
                paste(self)
            } else {
                trackContextClick(event)
            }
        } else {
            trackContextClick(event)
        }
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
            contextClick.stop()
            terminalPopup.dismiss()
            forwardedRightPress = false
            controlContextPress = false
        }
        super.viewWillMove(toWindow: newWindow)
    }

    // Ordinary right-click still belongs to full-screen programs that request mouse reports.
    // Holding Shift explicitly asks for the local panel instead.
    private func reportsContextClick(_ event: NSEvent) -> Bool {
        acceptsShellInput && allowMouseReporting && currentMouseMode.sendButtonPress() && !event.modifierFlags.contains(.shift)
    }

    private func trackContextClick(_ event: NSEvent) {
        contextClick.start(event, in: self) { [weak self] point in
            self?.showContextActions(at: point)
        }
    }

    private func showContextActions(at location: NSPoint) {
        let selectedText = getSelection() ?? ""
        let canCopy = !selectedText.isEmpty
        let canPaste = acceptsShellInput && workbenchClipboard.availableType(from: [.string]) != nil
        let entityItems = canCopy ? (onEntityActions?(selectedText) ?? []) : []
        guard canCopy || canPaste || !entityItems.isEmpty else { return }
        var items: [WorkbenchPopupItem] = [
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
        ]
        items.append(contentsOf: entityItems)
        terminalPopup.anchor = self
        terminalPopup.show(title: WorkbenchLocalization.string("终端", language: language), items: items, at: location)
    }

    override func copy(_ sender: Any) {
        guard let text = getSelection(), !text.isEmpty else { return }
        workbenchClipboard.clearContents()
        if workbenchClipboard.setString(text, forType: .string) { onClipboard?(.copied()) }
    }

    private func pasteAndNotify(_ text: String) {
        userPaste = true
        defer { userPaste = false }
        pasteText(text)
        onClipboard?(.pasted())
    }

    override func paste(_ sender: Any) {
        guard acceptsShellInput, let text = workbenchClipboard.string(forType: .string), !text.isEmpty else { return }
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
