import AppKit
import Combine
import SwiftTerm

struct TerminalDirectoryReport: Equatable {
    let path: String
    let revision: UInt64
}

@MainActor
final class TerminalSurface: TerminalViewDelegate {
    let view: ShellTerminalView
    let assistant = TerminalAssistantSession()
    private var feedingTerminal = false
    private var appliedSettings: TerminalSettings
    private let remoteAddress: String?
    private var settingsSubscription: AnyCancellable?
    var onInput: (([UInt8]) -> Void)?
    var onSize: ((TerminalSize) -> Void)? {
        didSet {
            if let lastSize { onSize?(lastSize) }
            else { syncSize() }
        }
    }
    var onDirectory: (() -> Void)?
    var currentRemoteDirectory: String? { filter.remoteDirectory }
    var currentSize: TerminalSize? { lastSize }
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

    init(settingsStore: TerminalSettingsStore = .shared, remoteAddress: String? = nil) {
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
        view.onGeometrySync = { [weak self] in self?.syncSize() }
        view.linkReporting = .none
        view.semanticPromptClickBehavior = .disabled
        view.bellStyle = .none
        view.copyOnSelect = .off
        view.configureFind()
        view.collapseBrightColorsToBase = false
        view.setPalette(settings.palette)
        view.applyLanguage(settings.language, remoteAddress: remoteAddress)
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
            if font != view.font { view.font = font }
        }
        if settings.palette != appliedSettings.palette {
            view.setPalette(settings.palette)
        }
        appliedSettings = settings
    }

    func feed(_ bytes: [UInt8]) {
        let printable = filter.process(bytes)
        if !printable.isEmpty, capture != nil, capture?.truncated == false {
            let elapsed = (ProcessInfo.processInfo.systemUptime - captureStart) * 1000
            capture?.append(printable, at: UInt32(max(0, min(Double(UInt32.max), elapsed))))
        }
        if !printable.isEmpty {
            feedingTerminal = true
            view.feed(byteArray: printable[...])
            feedingTerminal = false
            awaitingInputEcho = false
        }
        if let reported = currentRemoteDirectory { recordDirectory(reported) }
        else if !printable.isEmpty { samplePromptDirectory() }
    }

    func copyAssistantCommand(_ text: String) {
        guard view.window != nil, TerminalCommandText.accepts(text) else { return }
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
        guard view.acceptsShellInput, !view.hasMarkedText(), TerminalCommandText.accepts(text),
              let state = view.terminalInputStateSnapshot(),
              !state.isAlternateBuffer, !state.applicationCursor, !state.applicationKeypad,
              state.mouseMode == .off, state.keyboardEnhancementFlags.isEmpty else { return nil }
        let payload = state.bracketedPasteMode ? "\u{1b}[200~\(text)\u{1b}[201~" : text
        return Array((payload + (submit ? "\r" : "")).utf8)
    }

    func openShellAI() {
        guard view.acceptsShellInput, view.window?.attachedSheet == nil else { return }
        assistant.open()
    }

    /// Deliberate attachment of a bounded viewport excerpt, not background telemetry.
    func assistantExcerpt(preferSelection: Bool = true) -> String? {
        guard view.window?.isKeyWindow == true,
              let state = view.terminalInputStateSnapshot(), !state.isAlternateBuffer else { return nil }
        if preferSelection, view.selectionActive, let selected = view.getSelection() {
            return AIReviewedText.accepts(selected) ? selected : nil
        }
        guard let snapshot = view.terminalContentSnapshot(region: .viewport, buffer: .normal) else { return nil }
        return TerminalAssistantViewport.excerpt(from: snapshot.rows)
    }

    func showFind() {
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        view.performTextFinderAction(item)
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard view.acceptsShellInput, !data.isEmpty else { return }
        // A terminal reply is not typed input and does not invalidate an SFTP path hint.
        if !feedingTerminal && !view.deliveringTerminalReply { awaitingInputEcho = true }
        onInput?(Array(data))
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        syncSize(cols: newCols, rows: newRows)
    }

    func syncSize(cols: Int? = nil, rows: Int? = nil) {
        guard view.window != nil,
              view.bounds.width > 1, view.bounds.height > 1 else { return }
        if let container = view.superview as? TerminalContainer {
            guard container.hasValidTerminalGeometry else { return }
        }
        if cols == nil || rows == nil {
            guard !view.inLiveResize else { return }
        }
        let dimensions = (cols != nil && rows != nil)
            ? TerminalDimensions(cols: cols!, rows: rows!)
            : view.terminalDimensions
        guard dimensions.cols > 0, dimensions.rows > 0 else { return }
        let pixels = view.convertToBacking(view.bounds).size
        let size = TerminalSize(rows: UInt16(min(512, dimensions.rows)),
                                cols: UInt16(min(512, dimensions.cols)),
                                width: UInt16(clamping: Int(pixels.width)),
                                height: UInt16(clamping: Int(pixels.height)))
        guard lastSize != size else { return }
        lastSize = size
        onSize?(size)
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {}
}
