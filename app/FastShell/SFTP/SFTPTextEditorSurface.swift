import AppKit
import SwiftUI

final class SFTPTextWindow: NSWindow {
    private var onSave: (() -> Void)?
    private var onFind: (() -> Void)?
    private var onPage: ((Int) -> Void)?
    weak var textInput: NSTextView?
    private var setInitialFocus = false

    init(editor: SFTPTextEditor) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 780, height: 540),
                   styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        configureEditorWindowChrome(self)
        contentMinSize = NSSize(width: 540, height: 320)
        isReleasedWhenClosed = false
        tabbingMode = .disallowed
        delegate = editor
        onSave = { [weak editor] in editor?.save() }
        onFind = { [weak editor] in editor?.toggleFindBar() }
        onPage = { [weak editor] offset in
            guard let editor else { return }
            editor.goToPage(editor.pageIndex + offset)
        }
    }

    func present(editor: SFTPTextEditor) {
        let name = editor.name
        contentView = NSHostingView(rootView: EditorWindowChrome(window: self, title: { locale in
            WorkbenchLocalization.string("远端文本编辑 — \(name)", locale: locale)
        }, caption: name) {
            SFTPTextEditorView(editor: editor)
        }.workbenchLocale())
        center()
        // Offset newly opened documents; the custom strip is still part of an independent window.
        if let previous = NSApp.orderedWindows.first(where: { $0 is SFTPTextWindow && $0 !== self && $0.isVisible }),
           let screen = previous.screen {
            let topLeft = NSPoint(x: previous.frame.minX + 24, y: previous.frame.maxY - 24)
            if screen.visibleFrame.contains(NSRect(x: topLeft.x, y: topLeft.y - frame.height,
                                                   width: frame.width, height: frame.height)) {
                setFrameTopLeftPoint(topLeft)
            }
        }
        makeKeyAndOrderFront(nil)
    }

    override func becomeKey() {
        super.becomeKey()
        focusInputIfReady()
    }

    func focusInputIfReady() {
        guard !setInitialFocus, let textInput, textInput.window === self else { return }
        initialFirstResponder = textInput
        if isKeyWindow { setInitialFocus = makeFirstResponder(textInput) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "s" {
            if !event.isARepeat { onSave?() }
            return true
        }
        if event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "f" {
            if !event.isARepeat { onFind?() }
            return true
        }
        if event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command, .option],
           event.keyCode == 126 || event.keyCode == 125 {
            if !event.isARepeat { onPage?(event.keyCode == 126 ? -1 : 1) }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct SFTPTextEditorView: View {
    @ObservedObject var editor: SFTPTextEditor
    @Environment(\.locale) private var locale
    @State private var requestedPage = ""

    private var saveTitle: LocalizedStringResource {
        editor.failed && editor.hasDraft ? "重试上传" : "保存并上传"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "doc.text").font(.system(size: 19)).foregroundStyle(PanelPalette.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: editor.host).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Text(verbatim: editor.path).font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted).lineLimit(1).truncationMode(.middle).help(editor.path)
                }
                Spacer(minLength: 12)
                Text(editor.syntax.label)
                    .font(.system(size: 10, weight: .medium)).foregroundStyle(PanelPalette.accent)
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 4))
                    .fixedSize().accessibilityLabel("文件类型：\(editor.syntax.label)")
                WorkbenchAction("查找替换", compact: true) { editor.toggleFindBar() }
                    .help("⌘F · 查找与替换")
                WorkbenchAction("对比变更", compact: true) { editor.showingDiffPreview = true }
                    .disabled(editor.busy)
                    .help("保存前查看与远端基线的 Unified Diff 差异")
                WorkbenchAction(saveTitle, primary: true) { editor.save() }
                    .disabled(editor.busy).help("⌘S · 保存到原远端路径")
            }.padding(.horizontal, 16).padding(.vertical, 11)
            Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true)
            if editor.showingFindBar {
                SFTPEditorFindReplaceBar(editor: editor)
                Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true)
            }
            SFTPPlainTextInput(editor: editor)
            Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true)
            if editor.pageCount > 1 {
                pageControls
                Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true)
            }
            if editor.failed {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(PanelPalette.error).accessibilityHidden(true)
                    uploadStatus.foregroundStyle(PanelPalette.error)
                    Spacer(minLength: 0)
                    if editor.hasDraft && !editor.uploading {
                        WorkbenchAction("在 Finder 显示草稿", compact: true) { editor.revealDraft() }.fixedSize()
                    }
                }.padding(.horizontal, 14).padding(.vertical, 8)
                Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true)
            }
            HStack(spacing: 8) {
                if editor.uploading {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                } else if !editor.failed {
                    Image(systemName: "arrow.up.document").foregroundStyle(PanelPalette.muted).accessibilityHidden(true)
                }
                if !editor.failed { uploadStatus }
                Spacer(minLength: 8)
                Text(editor.positionLabel)
                    .lineLimit(1).fixedSize().monospacedDigit()
                Text(verbatim: editor.encodingLabel(locale: locale))
                    .font(.system(size: 10, design: .monospaced)).fixedSize()
                    .padding(.leading, 4)
            }
            .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            .padding(.horizontal, 14).padding(.vertical, 8)
        }.background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .sheet(isPresented: $editor.showingDiffPreview) {
            SFTPPreSaveDiffSheet(
                path: editor.path,
                originalText: editor.originalPageBaselineText,
                currentText: editor.currentBufferText,
                onConfirmSave: { editor.save() }
            )
        }
    }

    private var pageControls: some View {
        HStack(spacing: 8) {
            Image(systemName: "text.page").foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
            Text("分段编辑").foregroundStyle(PanelPalette.muted)
                .help("一次只加载一段文本。保存会合并所有段落的修改。撤销记录仅保留在当前段落。")
            Spacer(minLength: 0)
            WorkbenchAction("上一段", compact: true) { editor.goToPage(editor.pageIndex - 1) }
                .disabled(editor.busy || editor.pageIndex == 0).help("⌘⌥↑")
            TextField("段号", text: $requestedPage)
                .labelsHidden().multilineTextAlignment(.trailing).monospacedDigit()
                .frame(width: CGFloat(max(3, String(editor.pageCount).count) * 7 + 12))
                .accessibilityLabel("当前段号，输入后按回车跳转")
                .onAppear { requestedPage = String(editor.pageIndex + 1) }
                .onChange(of: editor.pageIndex) { _, index in requestedPage = String(index + 1) }
                .onSubmit {
                    if let number = Int(requestedPage), (1...editor.pageCount).contains(number) {
                        editor.goToPage(number - 1)
                    }
                    requestedPage = String(editor.pageIndex + 1)
                }
                .disabled(editor.busy)
            Text("/ \(editor.pageCount)").foregroundStyle(PanelPalette.muted).monospacedDigit().fixedSize()
            WorkbenchAction("下一段", compact: true) { editor.goToPage(editor.pageIndex + 1) }
                .disabled(editor.busy || editor.pageIndex + 1 == editor.pageCount).help("⌘⌥↓")
        }
        .font(.system(size: 11)).padding(.horizontal, 14).padding(.vertical, 6)
    }

    private var uploadStatus: some View {
        Text(editor.status)
            .font(.system(size: 11)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }
}

private struct SFTPPlainTextInput: NSViewRepresentable {
    let editor: SFTPTextEditor

    func makeCoordinator() -> SFTPTextDecoration { SFTPTextDecoration(editor) }

    func makeNSView(context: Context) -> NSScrollView {
        // An explicit TextKit 1 stack keeps syntax colors out of attributed storage,
        // and gives the gutter the exact layout fragments used by the edit view.
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        layout.allowsNonContiguousLayout = true
        storage.addLayoutManager(layout)
        let container = NSTextContainer(containerSize: NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        let text = SFTPCodeTextView(frame: .zero, textContainer: container)
        text.isRichText = false
        text.importsGraphics = false
        text.allowsUndo = true
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.autoresizingMask = [.width]
        text.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        text.textColor = PanelPalette.Native.ink
        text.insertionPointColor = PanelPalette.Native.accent
        text.backgroundColor = PanelPalette.Native.listing
        text.textContainerInset = NSSize(width: 10, height: 11)
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.isAutomaticLinkDetectionEnabled = false
        text.isContinuousSpellCheckingEnabled = false
        text.smartInsertDeleteEnabled = false

        let scroll = NSScrollView()
        scroll.borderType = .noBorder
        scroll.backgroundColor = text.backgroundColor
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = text
        let gutter = WorkbenchLineGutter(scroll: scroll, text: text)
        scroll.verticalRulerView = gutter
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true

        editor.install(text)
        context.coordinator.attach(text: text, scroll: scroll, gutter: gutter)
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        (nsView.documentView as? SFTPCodeTextView)?.updateAccessibilityLocale(context.environment.locale)
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: SFTPTextDecoration) {
        coordinator.detach()
    }
}

final class SFTPCodeTextView: NSTextView {
    private var accessibilityLocale: Locale?

    func updateAccessibilityLocale(_ locale: Locale) {
        guard accessibilityLocale != locale else { return }
        accessibilityLocale = locale
        setAccessibilityLabel(WorkbenchLocalization.string("远端文件文本", locale: locale))
    }

    func finishComposition() {
        if hasMarkedText() { unmarkText() }
    }

    func replacePage(with text: String) {
        undoManager?.removeAllActions()
        string = text
        let start = NSRange(location: 0, length: 0)
        setSelectedRange(start)
        scrollRangeToVisible(start)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window = window as? SFTPTextWindow else { return }
        window.textInput = self
        window.focusInputIfReady()
    }
}

@MainActor
private final class SFTPTextDecoration: NSObject, NSTextViewDelegate {
    // The limit applies only to one editing buffer, not the file or its saved result.
    private static let maximumSegmentUTF16 = 4 * 1024 * 1024

    private weak var editor: SFTPTextEditor?
    private weak var text: NSTextView?
    private weak var scroll: NSScrollView?
    private weak var gutter: WorkbenchLineGutter?
    private var analysis: Task<Void, Never>?
    private var repaint: Task<Void, Never>?
    private var lines = SFTPTextLines("")
    private var tokens: [SFTPTextSyntax.Token] = []
    private var painted: NSRange?
    private var linesCurrent = false
    private var syntaxCurrent = false

    init(_ editor: SFTPTextEditor) { self.editor = editor }

    func attach(text: NSTextView, scroll: NSScrollView, gutter: WorkbenchLineGutter) {
        self.text = text
        self.scroll = scroll
        self.gutter = gutter
        text.delegate = self
        editor?.onPageChange = { [weak self] in self?.analyze(debounce: false) }
        let clip = scroll.contentView
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(viewportChanged), name: NSView.boundsDidChangeNotification, object: clip)
        center.addObserver(self, selector: #selector(viewportChanged), name: NSView.frameDidChangeNotification, object: clip)
        analyze(debounce: false)
    }

    func detach() {
        NotificationCenter.default.removeObserver(self)
        analysis?.cancel()
        repaint?.cancel()
        text?.delegate = nil
        editor?.onPageChange = nil
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
        guard let replacementString else { return true }
        let length = (textView.textStorage?.length ?? 0) - affectedCharRange.length + replacementString.utf16.count
        guard length <= Self.maximumSegmentUTF16 else {
            editor?.fail("粘贴或输入的内容超出单段编辑容量。请分段修改；文件本身没有这项大小限制。")
            return false
        }
        return true
    }

    func textDidChange(_ notification: Notification) {
        editor?.edited()
        analyze(debounce: true)
    }

    func textViewDidChangeSelection(_ notification: Notification) { updatePosition() }

    private func analyze(debounce: Bool) {
        analysis?.cancel()
        linesCurrent = false
        syntaxCurrent = false
        guard let text, let syntax = editor?.syntax else { return }
        let source = text.string
        let shortDocument = (text.textStorage?.length ?? 0) <= 64 * 1024
        analysis = Task { [weak self] in
            guard !Task.isCancelled else { return }
            if shortDocument {
                self?.updateLines(SFTPTextLines(source))
            } else {
                let worker = Task.detached(priority: .userInitiated) { SFTPTextLines(source) }
                let lines = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                guard !Task.isCancelled else { return }
                self?.updateLines(lines)
            }
            if debounce {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
            let worker = Task.detached(priority: .userInitiated) { syntax.tokens(in: source) }
            let tokens = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, let text = self.text else { return }
            self.tokens = tokens
            syntaxCurrent = true
            // Edits can shift the previous ranges. Clear only the display attribute;
            // the document, typing attributes, selection and undo history are unchanged.
            if painted != nil {
                text.layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: lines.length))
                painted = nil
            }
            viewportChanged()
        }
    }

    private func updateLines(_ lines: SFTPTextLines) {
        self.lines = lines
        linesCurrent = true
        if let editor {
            gutter?.setLines(lines, firstLine: editor.firstLine, total: editor.totalLines(onPage: lines.starts.count),
                             lastPage: editor.pageIndex + 1 == editor.pageCount)
        }
        updatePosition()
    }

    private func updatePosition() {
        guard linesCurrent, let text else { return }
        let selection = text.selectedRange()
        guard selection.location != NSNotFound else { return }
        let offset = min(lines.length, selection.location)
        let line = lines.index(at: offset)
        let start = lines.starts[line]
        // AppKit positions are UTF-16 offsets, but a composed character is one column.
        let column = (text.string as NSString).substring(with: NSRange(location: start, length: offset - start)).count + 1
        gutter?.activeLine = line
        editor?.showPosition(line: line, column: column, lineCount: lines.starts.count)
    }

    @objc private func viewportChanged() {
        gutter?.needsDisplay = true
        guard repaint == nil else { return }
        repaint = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            repaint = nil
            paintViewport()
        }
    }

    private func paintViewport() {
        guard syntaxCurrent, !tokens.isEmpty, let text, let scroll, let layout = text.layoutManager,
              let container = text.textContainer else { return }
        let visible = scroll.documentVisibleRect.offsetBy(dx: -text.textContainerOrigin.x, dy: -text.textContainerOrigin.y)
        guard visible.width > 0, visible.height > 0 else { return }
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        guard glyphs.length > 0 else { return }
        let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        if let painted, painted.location <= characters.location, NSMaxRange(painted) >= NSMaxRange(characters) { return }
        if let painted { layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: painted) }
        let start = max(0, characters.location - 1024)
        let end = min(lines.length, NSMaxRange(characters) + 1024)
        let range = NSRange(location: start, length: end - start)
        painted = range
        var low = 0, high = tokens.count
        while low < high {
            let mid = low + (high - low) / 2
            if NSMaxRange(tokens[mid].range) <= start { low = mid + 1 } else { high = mid }
        }
        while low < tokens.count, tokens[low].range.location < end {
            let token = tokens[low]
            let color: NSColor = switch token.role {
            case .key: Self.keys
            case .keyword: Self.keywords
            case .string: Self.strings
            case .number: Self.numbers
            case .comment: Self.comments
            case .section: Self.keywords
            }
            layout.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: NSIntersectionRange(range, token.range))
            low += 1
        }
    }

    private static let keys = PanelPalette.Native.syntaxKey
    private static let keywords = PanelPalette.Native.accent
    private static let strings = PanelPalette.Native.good
    private static let numbers = PanelPalette.Native.warning
    private static let comments = PanelPalette.Native.syntaxComment
}
