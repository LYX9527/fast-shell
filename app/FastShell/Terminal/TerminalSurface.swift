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
    let zmodem = TerminalZmodemController()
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
    var currentRemoteDirectory: String? { probedRemoteDirectory ?? filter.remoteDirectory }
    var currentSize: TerminalSize? { lastSize }
    var isAlternateBuffer: Bool { view.terminalInputStateSnapshot()?.isAlternateBuffer == true }
    private(set) var directoryReport: TerminalDirectoryReport?
    private var probedRemoteDirectory: String?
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
    private var humanCommandTracker = TerminalHumanCommandTracker()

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

    /// Updates remote directory from an out-of-band `FS_SSH_CWD_PROBE` (`op = 23`) response.
    func reportProbedDirectory(_ rawPath: String) {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"), trimmed.utf8.count <= 4096,
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return }
        probedRemoteDirectory = trimmed
        recordDirectory(trimmed)
    }

    private static func mapCursorStyle(_ preset: TerminalCursorPreset) -> CursorStyle {
        switch preset {
        case .steadyBar: .steadyBar
        case .blinkBar: .blinkBar
        case .steadyBlock: .steadyBlock
        case .blinkBlock: .blinkBlock
        case .steadyUnderline: .steadyUnderline
        case .blinkUnderline: .blinkUnderline
        }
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
        options.cursorStyle = Self.mapCursorStyle(settings.cursorStyle)
        options.ansi256PaletteStrategy = .xterm
        options.enableSixelReported = false
        options.kittyGraphics = KittyGraphicsConfiguration(storageLimitBytesPerScreen: 0)
        options.enableOsc8Hyperlinks = false
        options.enableRectangularAreaChecksum = false
        options.maximumOscBytes = 4 * 1024
        filter.allowOsc52Write = settings.allowOsc52Clipboard
        view = ShellTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 400),
                                 font: settings.resolvedFont, options: options)
        view.terminalDelegate = self
        view.onGeometrySync = { [weak self] in self?.syncSize() }
        view.linkReporting = .implicit
        view.linkHighlightMode = .hoverWithModifier
        view.semanticPromptClickBehavior = .disabled
        view.bellStyle = .none
        view.copyOnSelect = settings.copyOnSelect ? .clipboard : .off
        view.rightClickPasteEnabled = settings.rightClickPaste
        view.configureFind()
        view.collapseBrightColorsToBase = false
        view.setPalette(settings.palette)
        view.applyLanguage(settings.language, remoteAddress: remoteAddress)
        zmodem.hostView = view
        zmodem.onSendBytes = { [weak self] wire in self?.onInput?(wire) }
        zmodem.onNotice = { [weak self] msg in
            guard let self else { return }
            if let msg { self.view.onNotice?(msg) }
        }
        zmodem.onBookmark = { [weak self] label in self?.injectLocalVisualBookmark(label) }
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
        if settings.cursorStyle != appliedSettings.cursorStyle {
            view.setCursorStyle(Self.mapCursorStyle(settings.cursorStyle))
        }
        view.copyOnSelect = settings.copyOnSelect ? .clipboard : .off
        view.rightClickPasteEnabled = settings.rightClickPaste
        filter.allowOsc52Write = settings.allowOsc52Clipboard
        appliedSettings = settings
    }

    func feed(_ bytes: [UInt8]) {
        let nonZmodemBytes = zmodem.processIncoming(bytes)
        guard !nonZmodemBytes.isEmpty else { return }
        let previousOsc7 = filter.remoteDirectory
        var printable = filter.process(nonZmodemBytes)
        if filter.remoteDirectory != nil, filter.remoteDirectory != previousOsc7 {
            probedRemoteDirectory = nil
        }
        if let osc52Text = filter.takePendingOsc52Clipboard() {
            let pb = view.workbenchClipboard
            pb.clearContents()
            if pb.setString(osc52Text, forType: .string) {
                view.onClipboard?(.copied())
            }
        }
        if !printable.isEmpty, capture != nil, capture?.truncated == false {
            let elapsed = (ProcessInfo.processInfo.systemUptime - captureStart) * 1000
            capture?.append(printable, at: UInt32(max(0, min(Double(UInt32.max), elapsed))))
        }
        if !printable.isEmpty {
            if appliedSettings.keywordHighlighting && !isAlternateBuffer {
                printable = TerminalKeywordHighlighter.highlightIfPlain(printable)
            }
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
        guard view.acceptsShellInput, !view.hasMarkedText(), TerminalCommandText.acceptsMultiline(text),
              let state = view.terminalInputStateSnapshot(),
              !state.isAlternateBuffer, !state.applicationCursor, !state.applicationKeypad,
              state.mouseMode == .off, state.keyboardEnhancementFlags.isEmpty else { return nil }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let payload = state.bracketedPasteMode
            ? "\u{1b}[200~\(normalized)\u{1b}[201~"
            : normalized.replacingOccurrences(of: "\n", with: "\r")
        return Array((payload + (submit ? "\r" : "")).utf8)
    }

    /// Injects a purely local visual bookmark line into the terminal renderer without touching the remote PTY.
    func injectLocalVisualBookmark(_ label: String) {
        let safe = String(label.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(180))
        guard !safe.isEmpty else { return }
        let stamp = Date().formatted(.dateTime.hour().minute().second())
        let line = "\r\n\u{1b}[38;5;75m── [\(stamp)] \(safe) ──\u{1b}[0m\r\n"
        feedingTerminal = true
        view.feed(byteArray: Array(line.utf8)[...])
        feedingTerminal = false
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

    /// Reconstructs human-submitted shell commands on Enter while ignoring TUI/alternate-screen apps
    /// (`vim`, `htop`, `less`) and no-echo password/passphrase/OTP prompts.
    func captureSubmittedCommands(from inputBytes: [UInt8]) -> [String] {
        guard view.acceptsShellInput, !feedingTerminal, !view.deliveringTerminalReply,
              let state = view.terminalInputStateSnapshot() else {
            return []
        }
        guard !state.isAlternateBuffer,
              !state.applicationCursor,
              !state.applicationKeypad,
              state.mouseMode == .off else {
            humanCommandTracker.reset()
            return []
        }

        let cursorLine = currentCursorLineText() ?? ""
        if TerminalCommandRedactor.isPasswordOrSecretPromptLine(cursorLine) {
            humanCommandTracker.reset()
            return []
        }

        return humanCommandTracker.consume(inputBytes) {
            Self.extractCommandAfterPrompt(from: cursorLine)
        }
    }

    private func currentCursorLineText() -> String? {
        guard let snapshot = view.terminalContentSnapshot(region: .history(maximumScrollbackRows: 0), buffer: .normal) else {
            return nil
        }
        let idx = snapshot.cursorRow - snapshot.liveTopRow
        guard snapshot.rows.indices.contains(idx) else { return nil }
        let cells = snapshot.rows[idx].cells
        return cells.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractCommandAfterPrompt(from rowText: String) -> String? {
        guard !rowText.isEmpty else { return nil }
        let chevron = String(UnicodeScalar(10095)!)
        let heavyArrow = String(UnicodeScalar(10140)!)
        let delimiters = [
            " % ", " $ ", " # ", " \(chevron) ", " \(heavyArrow) ",
            "% ", "$ ", "# ", "\(chevron) ", "\(heavyArrow) ", "> "
        ]
        for delim in delimiters {
            if let range = rowText.range(of: delim) {
                let cmd = rowText[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !cmd.isEmpty { return cmd }
            }
        }
        return nil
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
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let directory, !directory.isEmpty else { return }
        if directory.hasPrefix("/"), !directory.contains("..") {
            probedRemoteDirectory = directory
            recordDirectory(directory)
        } else if let url = URL(string: directory), url.scheme == "file", url.path.hasPrefix("/") {
            probedRemoteDirectory = url.path
            recordDirectory(url.path)
        }
    }
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        let candidate = request.link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host, !host.isEmpty else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}

private struct TerminalHumanCommandTracker {
    private enum EscapeState {
        case none
        case esc
        case csi([UInt8])
        case ss3
        case osc
        case oscEsc
    }

    private var buffer: [UInt8] = []
    private var escapeState: EscapeState = .none
    private var usedShellEditing = false
    private var lastWasCR = false

    mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
        escapeState = .none
        usedShellEditing = false
        lastWasCR = false
    }

    mutating func consume(_ bytes: [UInt8], echoedFallback: () -> String?) -> [String] {
        var submitted: [String] = []

        for b in bytes {
            switch escapeState {
            case .none:
                if b == 0x1B {
                    escapeState = .esc
                    lastWasCR = false
                    continue
                }
            case .esc:
                if b == 0x5B { // '[' -> CSI
                    escapeState = .csi([])
                } else if b == 0x4F { // 'O' -> SS3
                    escapeState = .ss3
                } else if b == 0x5D { // ']' -> OSC
                    escapeState = .osc
                } else {
                    escapeState = .none
                    usedShellEditing = true
                }
                continue
            case var .csi(params):
                if (0x40...0x7E).contains(b) {
                    // Ignore bracketed paste delimiters `200~` and `201~`; mark arrow/cursor CSI as shell editing
                    let paramStr = String(decoding: params, as: UTF8.self)
                    if !(b == 0x7E && (paramStr == "200" || paramStr == "201")) {
                        usedShellEditing = true
                    }
                    escapeState = .none
                } else {
                    if params.count < 16 { params.append(b) }
                    escapeState = .csi(params)
                }
                continue
            case .ss3:
                usedShellEditing = true
                escapeState = .none
                continue
            case .osc:
                if b == 0x07 { escapeState = .none }
                else if b == 0x1B { escapeState = .oscEsc }
                continue
            case .oscEsc:
                escapeState = .none
                continue
            }

            if b == 0x0A && lastWasCR {
                lastWasCR = false
                continue
            }
            lastWasCR = (b == 0x0D)

            switch b {
            case 0x0D, 0x0A: // Enter
                let typed = String(decoding: buffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let echoed = echoedFallback()?.trimmingCharacters(in: .whitespacesAndNewlines)
                let candidate: String
                if usedShellEditing || typed.isEmpty {
                    candidate = (echoed?.isEmpty == false) ? echoed! : typed
                } else if let echoed, !echoed.isEmpty, echoed.count >= typed.count, echoed.hasPrefix(typed) {
                    candidate = echoed
                } else {
                    candidate = typed
                }
                buffer.removeAll(keepingCapacity: true)
                usedShellEditing = false
                if !candidate.isEmpty {
                    submitted.append(candidate)
                }
            case 0x03, 0x04, 0x07: // Ctrl+C, Ctrl+D, Ctrl+G cancel current draft
                buffer.removeAll(keepingCapacity: true)
                usedShellEditing = false
            case 0x15: // Ctrl+U kill line
                buffer.removeAll(keepingCapacity: true)
                usedShellEditing = false
            case 0x17: // Ctrl+W backward kill word
                while buffer.last == 0x20 { buffer.removeLast() }
                while let last = buffer.last, last != 0x20 { buffer.removeLast() }
            case 0x7F, 0x08: // Backspace
                // Pop one full UTF-8 scalar
                while let popped = buffer.popLast() {
                    if (popped & 0xC0) != 0x80 { break }
                }
            case 0x09: // Tab completion
                usedShellEditing = true
            default:
                if b >= 0x20 && buffer.count < 16_384 {
                    buffer.append(b)
                } else if b < 0x20 {
                    usedShellEditing = true
                }
            }
        }
        return submitted
    }
}
