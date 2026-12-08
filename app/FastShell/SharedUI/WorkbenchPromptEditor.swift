import AppKit
import SwiftUI

/// A multiline prompt that submits only for an unmodified Return handled by AppKit, after IME processing.
struct WorkbenchPromptEditor: NSViewRepresentable {
    @Binding var text: String
    let focusRequest: UUID
    let label: String
    let identifier: String
    let shortcutHelp: String
    let onFocusChange: @MainActor (Bool) -> Void
    let onSubmit: @MainActor () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay

        let editor = WorkbenchPromptTextView(usingTextLayoutManager: false)
        editor.delegate = context.coordinator
        editor.font = .systemFont(ofSize: 12)
        editor.textColor = NSColor(PanelPalette.ink)
        editor.insertionPointColor = NSColor(PanelPalette.accent)
        editor.selectedTextAttributes = [.backgroundColor: NSColor(PanelPalette.selected)]
        editor.drawsBackground = false
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.textContainerInset = NSSize(width: 5, height: 5)
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainer?.widthTracksTextView = true
        editor.isHorizontallyResizable = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let editor = scroll.documentView as? WorkbenchPromptTextView else { return }
        if editor.string != text, !editor.hasMarkedText() { editor.string = text }
        editor.setAccessibilityIdentifier(identifier)
        editor.setAccessibilityLabel(label)
        editor.setAccessibilityHelp(shortcutHelp)
        editor.onSubmit = { [weak editor, weak coordinator] in
            guard let editor, let coordinator else { return }
            coordinator.parent.text = editor.string
            coordinator.parent.onSubmit()
        }
        editor.onFocusChange = onFocusChange
        editor.requestFocus(focusRequest)
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: WorkbenchPromptEditor
        init(parent: WorkbenchPromptEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, !editor.hasMarkedText() else { return }
            parent.text = editor.string
        }
    }
}

final class WorkbenchPromptTextView: NSTextView {
    enum ReturnAction: Equatable { case system, submit, lineBreak, consumeRepeat }

    var onSubmit: (@MainActor () -> Void)?
    var onFocusChange: (@MainActor (Bool) -> Void)?
    private var returnAction: ReturnAction = .system
    private var lastFocusRequest: UUID?
    private var pendingFocusRequest: UUID?

    static func returnAction(for event: NSEvent, isComposing: Bool) -> ReturnAction {
        guard !isComposing, event.keyCode == 36 || event.keyCode == 76 else { return .system }
        let modifiers = event.modifierFlags.intersection([.shift, .command, .option, .control, .function])
        if modifiers == .shift { return .lineBreak }
        guard modifiers.isEmpty else { return .system }
        return event.isARepeat ? .consumeRepeat : .submit
    }

    override func keyDown(with event: NSEvent) {
        let previous = returnAction
        returnAction = Self.returnAction(for: event, isComposing: hasMarkedText())
        defer { returnAction = previous }
        super.keyDown(with: event)
    }

    override func doCommand(by selector: Selector) {
        guard !hasMarkedText(), selector == #selector(NSResponder.insertNewline(_:))
            || selector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))
            || selector == #selector(NSResponder.insertLineBreak(_:)) else {
            super.doCommand(by: selector)
            return
        }
        switch returnAction {
        case .system: super.doCommand(by: selector)
        case .submit: onSubmit?()
        case .lineBreak: insertNewline(nil)
        case .consumeRepeat: break
        }
    }

    func requestFocus(_ id: UUID) {
        guard id != lastFocusRequest else { return }
        lastFocusRequest = id
        pendingFocusRequest = id
        focusWhenAttached()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusWhenAttached()
    }

    private func focusWhenAttached() {
        guard window != nil, let request = pendingFocusRequest else { return }
        Task { @MainActor [weak self] in
            guard let self, self.pendingFocusRequest == request, let window = self.window else { return }
            self.pendingFocusRequest = nil
            window.makeFirstResponder(self)
        }
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        notifyFocusChange()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        notifyFocusChange()
        return true
    }

    private func notifyFocusChange() {
        // AppKit is still updating firstResponder while inside become/resign.
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.onFocusChange?(self.window?.firstResponder === self)
        }
    }
}
