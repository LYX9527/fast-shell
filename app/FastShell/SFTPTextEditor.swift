import AppKit
import Darwin
import SwiftUI

/// Documents belong to the original authenticated session, not to the selected tab or profile.
@MainActor
final class SFTPTextEditor: NSObject, ObservableObject, NSWindowDelegate {
    // The limit applies only to one editing buffer, not the file or its saved result.
    static let maximumSegmentUTF16 = 256 * 1024

    private struct Key: Hashable {
        let workspace: ObjectIdentifier
        let session: UInt64
        // String equality folds Unicode canonical equivalents; SFTP path bytes do not.
        let pathBytes: Data
    }
    private static var editors: [Key: SFTPTextEditor] = [:]
    private static var opening: Set<Key> = []

    static func open(in model: WorkspaceModel, session: UInt64, host: String, path: String, name: String,
                     onStage: @MainActor (String) -> Void,
                     progress: @escaping @MainActor (SSHTransferProgress) -> Void,
                     onUpload: @escaping @MainActor () -> Void) async throws {
        let key = Key(workspace: ObjectIdentifier(model), session: session, pathBytes: Data(path.utf8))
        if let existing = editors[key] {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        guard opening.insert(key).inserted else { throw TransferIssue("此文件正在打开，请稍候。") }
        defer { opening.remove(key) }
        guard path.utf8.first == 47, SFTPPathSafety.isSafeText(path), SFTPPathSafety.isSafeName(name) else {
            throw TransferIssue("无法安全地打开此文件路径。")
        }
        let temporary = try privateDirectory(in: FileManager.default.temporaryDirectory, prefix: "FastShell-edit-")
        var keepTemporary = false
        defer { if !keepTemporary { try? FileManager.default.removeItem(at: temporary) } }
        let probe = temporary.appendingPathComponent("prefix")
        let raw = temporary.appendingPathComponent("download")
        try await receive(probe, model: model, session: session, operation: 10, path: path)
        try await diskWork { _ = try detect(probe) }
        try Task.checkCancellation()
        onStage("正在下载文本…")
        try await receive(raw, model: model, session: session, operation: 4, path: path, progress: progress)
        onStage("正在校验编码并建立行索引…")
        let (document, first) = try await diskWork {
            // Probe the downloaded bytes again; the remote path may have changed since the prefix read.
            let document = try SFTPTextBacking.build(in: temporary, original: raw, codec: detect(raw))
            return (document, try document.page(0))
        }
        try Task.checkCancellation()
        guard model.hasRemoteSession(session) else { throw CancellationError() }
        let editor = SFTPTextEditor(model: model, key: key, host: host, path: path, name: name,
                                    document: document, first: first, onUpload: onUpload)
        editors[key] = editor
        keepTemporary = true
        editor.show()
    }

    private static func receive(_ target: URL, model: WorkspaceModel, session: UInt64, operation: Int32,
                                path: String, progress: (@MainActor (SSHTransferProgress) -> Void)? = nil) async throws {
        let file = try SFTPTextBacking.privateOutput(target)
        defer { try? file.close() }
        _ = try await model.sshTool(session, operation: operation, path: path, fd: file.fileDescriptor, progress: progress)
    }

    private nonisolated static func detect(_ url: URL) throws -> SFTPTextCodec {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let prefix = try file.read(upToCount: SFTPTextBacking.probeSize) ?? Data()
        return try SFTPTextCodec.detect(prefix, complete: prefix.count < SFTPTextBacking.probeSize)
    }

    private nonisolated static func diskWork<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated, operation: body)
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private weak var model: WorkspaceModel?
    private let key: Key
    let host: String
    let path: String
    let name: String
    let syntax: SFTPTextSyntax
    private let document: SFTPTextBacking
    private let onUpload: @MainActor () -> Void
    private var baseline: String
    private var page: SFTPTextBacking.Page
    private var patches: [Int: SFTPTextBacking.Patch] = [:]
    private var revision = 0
    private var uploadedRevision = 0
    private var snapshotRevision: Int?
    private var snapshot: SFTPTextBacking.Draft?
    private var draftDirectory: URL?
    private var window: SFTPTextWindow?
    private weak var input: NSTextView?
    private var closeAlert: NSAlert?
    fileprivate var onPageChange: (() -> Void)?

    @Published private(set) var uploading = false
    @Published private(set) var changingPage = false
    @Published private(set) var status = "保存时会上传到原远端路径。"
    @Published private(set) var failed = false
    @Published private(set) var hasDraft = false
    @Published private(set) var positionLabel = "第 1 行，第 1 列"
    @Published private(set) var pageIndex = 0

    var pageCount: Int { document.pageCount }
    var encoding: String { document.codec.label }
    var busy: Bool { uploading || changingPage }
    var firstLine: Int { page.segment.firstLine + patches.values.lazy.filter { $0.segment.index < self.pageIndex }.reduce(0) { $0 + $1.lineDelta } }
    var continuedLine: Bool {
        var previous = pageIndex - 1
        var continued = page.segment.continued
        while previous >= 0, let patch = patches[previous] {
            if !patch.isEmpty { return !patch.endsAtBreak }
            continued = patch.segment.continued
            previous -= 1
        }
        return continued
    }

    private init(model: WorkspaceModel, key: Key, host: String, path: String, name: String,
                 document: SFTPTextBacking, first: SFTPTextBacking.Page, onUpload: @escaping @MainActor () -> Void) {
        self.model = model
        self.key = key
        self.host = host
        self.path = path
        self.name = name
        self.syntax = SFTPTextSyntax(filename: name, sample: first.text)
        self.document = document
        self.baseline = document.baseline
        self.page = first
        self.onUpload = onUpload
    }

    private func show() {
        let window = SFTPTextWindow(contentRect: NSRect(x: 0, y: 0, width: 740, height: 520),
                                    styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "远端文本编辑 — \(name)"
        configureSFTPTextChrome(window)
        window.contentMinSize = NSSize(width: 540, height: 320)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.onSave = { [weak self] in self?.save() }
        window.onPage = { [weak self] offset in
            guard let self else { return }
            goToPage(pageIndex + offset)
        }
        self.window = window
        window.contentView = NSHostingView(rootView: SFTPTextWindowChrome(window: window, fileName: name) {
            SFTPTextEditorView(editor: self)
        })
        window.center()
        // Offset newly opened documents; the custom strip is still part of an independent window.
        if let previous = NSApp.orderedWindows.first(where: { $0 is SFTPTextWindow && $0 !== window && $0.isVisible }),
           let screen = previous.screen {
            let topLeft = NSPoint(x: previous.frame.minX + 24, y: previous.frame.maxY - 24)
            if screen.visibleFrame.contains(NSRect(x: topLeft.x, y: topLeft.y - window.frame.height,
                                                   width: window.frame.width, height: window.frame.height)) {
                window.setFrameTopLeftPoint(topLeft)
            }
        }
        window.makeKeyAndOrderFront(nil)
    }

    func install(_ textView: NSTextView) {
        input = textView
        textView.string = page.text
    }

    func edited() {
        guard !busy, let input else { return }
        let modified = revision != uploadedRevision || !input.string.utf8.elementsEqual(page.text.utf8)
        window?.isDocumentEdited = modified
        if !failed { status = modified ? "有未上传的修改。" : "保存时会上传到原远端路径。" }
    }

    func totalLines(onPage: Int) -> Int {
        // The edited buffer can have a more recent line count than the last on-disk patch.
        document.lineCount + patches.values.lazy.filter { $0.segment.index != self.pageIndex }.reduce(0) { $0 + $1.lineDelta }
            + onPage - 1 - page.segment.breaks
    }

    func showPosition(line: Int, column: Int, lineCount: Int) {
        let columnLabel = line == 0 && continuedLine ? "段内第 \(column) 列" : "第 \(column) 列"
        let label = "第 \(firstLine + line) 行，\(columnLabel) · 共 \(totalLines(onPage: lineCount)) 行"
        if positionLabel != label { positionLabel = label }
    }

    private func commitBuffer() async throws {
        guard let input else { throw TransferIssue("无法读取编辑缓冲区。") }
        let text = input.string
        // Swift String equality ignores Unicode canonical form; byte equality is needed here.
        guard !text.utf8.elementsEqual(page.text.utf8) else { return }
        let (document, page) = (document, page)
        let patch = try await Self.diskWork { try document.patch(page, text: text) }
        patches[pageIndex] = patch
        self.page = SFTPTextBacking.Page(segment: page.segment, text: text)
        revision += 1
    }

    func goToPage(_ index: Int) {
        guard (0..<pageCount).contains(index), index != pageIndex, !busy, closeAlert == nil, let input else { return }
        if input.hasMarkedText() { input.unmarkText() }
        changingPage = true
        input.isEditable = false
        Task {
            defer { changingPage = false; input.isEditable = true }
            do {
                try await commitBuffer()
                let document = document, patch = patches[index]
                let next = try await Self.diskWork { try document.page(index, patched: patch) }
                page = next
                pageIndex = index
                input.undoManager?.removeAllActions()
                input.string = next.text
                input.setSelectedRange(NSRange(location: 0, length: 0))
                input.scrollRangeToVisible(NSRange(location: 0, length: 0))
                onPageChange?()
                window?.makeFirstResponder(input)
            } catch {
                fail("无法切换段落：\(error.localizedDescription)")
            }
        }
    }

    func save() {
        guard !busy, closeAlert == nil, let input else { return }
        if input.hasMarkedText() { input.unmarkText() }
        uploading = true
        input.isEditable = false
        failed = false
        status = "正在保存本地草稿…"
        Task {
            defer { uploading = false; input.isEditable = true }
            do {
                try await commitBuffer()
                if revision == uploadedRevision && !hasDraft {
                    noChanges()
                    return
                }
                let pending = hasDraft
                let draft = try await persist()
                guard let digest = draft.digest else {
                    fail("\(draft.encodingError ?? "无法按原编码保存。") 未上传；修改已保存为本地 UTF-8 草稿。")
                    return
                }
                // A pending draft may already have reached the server before a lost ACK.
                if digest == baseline && !pending {
                    uploadedRevision = revision
                    discardUploadedDraft()
                    noChanges()
                    return
                }
                guard let model, model.hasRemoteSession(key.session) else {
                    fail("上传失败：原 SSH 会话已断开。本地草稿已保留；请在新会话打开远端文件后合并修改。")
                    return
                }
                status = "正在上传到原位置…"
                do {
                    try await SFTPUpload.read(draft.url) { fd in
                        _ = try await model.sshTool(key.session, operation: 11, path: path, other: baseline, fd: fd) { progress in
                            let transfer = FileTransferStatus(index: 0, name: self.name, progress: progress)
                            self.status = "正在上传 · \(transfer.detail)"
                        }
                    }
                    baseline = digest
                    uploadedRevision = revision
                    window?.isDocumentEdited = false
                    discardUploadedDraft()
                    status = hasDraft ? "已上传到原位置。本地副本未能清理。" : "已上传到原位置。"
                    onUpload()
                } catch {
                    fail("上传失败：\(error.localizedDescription) 本地草稿已保留。")
                }
            } catch {
                fail("无法保存本地草稿：\(error.localizedDescription) 请勿关闭窗口，以免丢失当前修改。")
            }
        }
    }

    private func noChanges() {
        window?.isDocumentEdited = false
        status = "没有需要上传的修改。"
        failed = false
    }

    func revealDraft() {
        guard hasDraft, !busy, let snapshot else { return }
        NSWorkspace.shared.activateFileViewerSelecting([snapshot.url])
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !busy, closeAlert == nil, let input else { return false }
        if input.hasMarkedText() { input.unmarkText() }
        let preserved = revision == snapshotRevision && snapshot.map { FileManager.default.fileExists(atPath: $0.url.path) } == true
        if (revision == uploadedRevision || preserved), input.string.utf8.elementsEqual(page.text.utf8) { return true }
        let alert = NSAlert()
        alert.messageText = "当前修改尚未上传"
        alert.informativeText = "关闭前可保留一份本地草稿。关闭不会覆盖远端文件。"
        alert.addButton(withTitle: "保留草稿并关闭")
        alert.addButton(withTitle: "继续编辑").keyEquivalent = "\u{1b}"
        closeAlert = alert
        alert.beginSheetModal(for: sender) { [weak self, weak sender] response in
            guard let self else { return }
            closeAlert = nil
            guard response == .alertFirstButtonReturn else { return }
            uploading = true
            input.isEditable = false
            failed = false
            status = "正在保存本地草稿…"
            Task {
                do {
                    try await commitBuffer()
                    _ = try await persist()
                    uploading = false
                    input.isEditable = true
                    revealDraft()
                    sender?.close()
                } catch {
                    uploading = false
                    input.isEditable = true
                    fail("无法保存本地草稿。窗口保持打开；请检查磁盘空间或本机权限。")
                }
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        try? FileManager.default.removeItem(at: document.directory)
        window?.contentView = nil
        window = nil
        Self.editors.removeValue(forKey: key)
    }

    fileprivate func fail(_ message: String) {
        failed = true
        status = message
    }

    private func persist() async throws -> SFTPTextBacking.Draft {
        if draftDirectory == nil {
            let fm = FileManager.default
            let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                     appropriateFor: nil, create: true)
            let root = support.appendingPathComponent("FastShell-Remote-Drafts", isDirectory: true)
            if Darwin.mkdir(root.path, 0o700) != 0 && errno != EEXIST { throw posixFailure() }
            var info = stat()
            guard Darwin.lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
                throw TransferIssue("本地草稿目录不是当前用户的私有目录。")
            }
            var privateRoot = root
            var resource = URLResourceValues()
            resource.isExcludedFromBackup = true
            try? privateRoot.setResourceValues(resource)
            draftDirectory = try Self.privateDirectory(in: root, prefix: "Draft-")
        }
        guard let dir = draftDirectory else { throw TransferIssue("无法创建本地草稿目录。") }
        let target = dir.appendingPathComponent(name, isDirectory: false)
        let document = document, patches = Array(patches.values)
        let draft = try await Self.diskWork { try document.saveDraft(patches: patches, to: target) }
        snapshotRevision = revision
        snapshot = draft
        hasDraft = true
        return draft
    }

    private func discardUploadedDraft() {
        guard let draftDirectory else { return }
        do {
            try FileManager.default.removeItem(at: draftDirectory)
            self.draftDirectory = nil
            hasDraft = false
            snapshotRevision = nil
            snapshot = nil
        } catch { /* The upload succeeded; still allow the user to locate the local copy. */ }
    }

    private static func privateDirectory(in parent: URL, prefix: String) throws -> URL {
        var template = parent.appendingPathComponent(prefix + "XXXXXX", isDirectory: true).path.utf8CString
        return try template.withUnsafeMutableBufferPointer { bytes in
            guard let path = Darwin.mkdtemp(bytes.baseAddress!) else { throw posixFailure() }
            return URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
        }
    }
}

private func posixFailure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

private final class SFTPTextWindow: NSWindow {
    var onSave: (() -> Void)?
    var onPage: ((Int) -> Void)?
    weak var textInput: NSTextView?
    private var setInitialFocus = false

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
    @State private var requestedPage = ""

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
                Text(verbatim: editor.syntax.label)
                    .font(.system(size: 10, weight: .medium)).foregroundStyle(PanelPalette.accent)
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 4))
                    .fixedSize().accessibilityLabel("文件类型：\(editor.syntax.label)")
                WorkbenchAction(editor.failed && editor.hasDraft ? "重试上传" : "保存并上传", primary: true) { editor.save() }
                    .disabled(editor.busy).help("⌘S · 保存到原远端路径")
            }.padding(.horizontal, 16).padding(.vertical, 11)
            Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true)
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
                Text(verbatim: editor.positionLabel)
                    .lineLimit(1).fixedSize().monospacedDigit()
                Text(verbatim: editor.encoding).font(.system(size: 10, design: .monospaced)).fixedSize()
                    .padding(.leading, 4)
            }
            .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            .padding(.horizontal, 14).padding(.vertical, 8)
        }.background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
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
        Text(verbatim: editor.status)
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
        text.textColor = NSColor(PanelPalette.ink)
        text.insertionPointColor = NSColor(PanelPalette.accent)
        text.backgroundColor = NSColor(PanelPalette.listing)
        text.textContainerInset = NSSize(width: 10, height: 11)
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.isAutomaticLinkDetectionEnabled = false
        text.isContinuousSpellCheckingEnabled = false
        text.smartInsertDeleteEnabled = false
        text.setAccessibilityLabel("远端文件文本")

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

    func updateNSView(_ nsView: NSScrollView, context: Context) {}

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: SFTPTextDecoration) {
        coordinator.detach()
    }
}

private final class SFTPCodeTextView: NSTextView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window = window as? SFTPTextWindow else { return }
        window.textInput = self
        window.focusInputIfReady()
    }
}

@MainActor
private final class SFTPTextDecoration: NSObject, NSTextViewDelegate {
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
        guard length <= SFTPTextEditor.maximumSegmentUTF16 else {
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

    private static let keys = NSColor(srgbRed: 0.62, green: 0.81, blue: 0.95, alpha: 1)
    private static let keywords = NSColor(PanelPalette.accent)
    private static let strings = NSColor(PanelPalette.good)
    private static let numbers = NSColor(PanelPalette.warning)
    private static let comments = NSColor(srgbRed: 0.55, green: 0.56, blue: 0.62, alpha: 1)
}

final class WorkbenchLineGutter: NSRulerView {
    struct Folding {
        let sourceLineCount: Int
        let sourceLines: [Int]?
        let isFolded: (Int) -> Bool?
        let toggle: (Int) -> Void
    }

    private weak var text: NSTextView?
    private var lines: SFTPTextLines?
    private var firstLine = 1
    private var lastPage = true
    private var lineCount = 1
    private let foldLane: CGFloat = 19
    var folding: Folding? {
        didSet {
            updateThickness()
            needsDisplay = true
        }
    }
    private let labelFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    var activeLine = 0 {
        didSet { if oldValue != activeLine { needsDisplay = true } }
    }

    init(scroll: NSScrollView, text: NSTextView) {
        self.text = text
        super.init(scrollView: scroll, orientation: .verticalRuler)
        clientView = text
        ruleThickness = 42
        setAccessibilityElement(false)
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    func clearLines() {
        lines = nil
        needsDisplay = true
    }

    func setLines(_ lines: SFTPTextLines, firstLine: Int, total: Int, lastPage: Bool) {
        self.lines = lines
        self.firstLine = firstLine
        self.lastPage = lastPage
        self.lineCount = total
        updateThickness()
        needsDisplay = true
    }

    private func updateThickness() {
        let digits = max(3, String(folding?.sourceLineCount ?? lineCount).count)
        let base = ceil(CGFloat(digits) * ("0" as NSString).size(withAttributes: [.font: labelFont]).width) + 20
        let width = base + (folding == nil ? 0 : foldLane)
        if ruleThickness != width { ruleThickness = width }
    }

    @discardableResult
    func toggleFold(atCharacter index: Int, collapse: Bool? = nil) -> Bool {
        guard let lines, lines.length == text?.textStorage?.length, (0..<lines.length).contains(index),
              let folding else { return false }
        let line = sourceLine(for: lines.index(at: index))
        guard let closed = folding.isFolded(line), closed != collapse else { return false }
        folding.toggle(line)
        return true
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if folding != nil, point.x < bounds.minX + foldLane, let text, let layout = text.layoutManager,
           let container = text.textContainer, layout.numberOfGlyphs > 0 {
            let y = text.convert(point, from: self).y - text.textContainerOrigin.y
            let glyph = layout.glyphIndex(for: NSPoint(x: container.lineFragmentPadding, y: y), in: container,
                                          fractionOfDistanceThroughGlyph: nil)
            if glyph < layout.numberOfGlyphs {
                let fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                if (fragment.minY..<fragment.maxY).contains(y), toggleFold(atCharacter: layout.characterIndexForGlyph(at: glyph)) { return }
            }
        }
        super.mouseDown(with: event)
    }

    private func sourceLine(for line: Int) -> Int {
        guard let mapped = folding?.sourceLines, mapped.indices.contains(line) else { return line }
        return mapped[line]
    }

    override func draw(_ dirtyRect: NSRect) {
        // Keep drawing inside the gutter even when a window-wide redraw shares the graphics context.
        let rect = dirtyRect.intersection(bounds)
        guard !rect.isEmpty else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: bounds).addClip()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSColor(PanelPalette.surface).setFill()
        rect.fill()
        NSColor(PanelPalette.track).setFill()
        NSRect(x: bounds.maxX - 1, y: rect.minY, width: 1, height: rect.height).fill()
        guard let text, let scrollView, let layout = text.layoutManager, let container = text.textContainer,
              let lines, lines.length == text.textStorage?.length else { return }
        let origin = text.textContainerOrigin
        let visible = scrollView.documentVisibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        layout.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, range, _ in
            guard range.length > 0 else { return }
            let offset = layout.characterIndexForGlyph(at: range.location)
            let line = lines.index(at: offset)
            guard lines.starts[line] == offset else { return } // Soft wraps don't get a second line number.
            self.drawLabel(line, fragment: fragment, origin: origin, text: text, dirty: rect)
        }
        if lines.starts.last == lines.length && (lastPage || lines.length == 0) {
            // Empty documents and the blank line after a trailing newline have no glyphs.
            let extra = layout.extraLineFragmentRect
            if layout.extraLineFragmentTextContainer === container, extra.height > 0 {
                drawLabel(lines.starts.count - 1, fragment: extra, origin: origin, text: text, dirty: rect)
            } else if lines.length == 0, let font = text.font {
                let empty = NSRect(x: 0, y: 0, width: 0, height: layout.defaultLineHeight(for: font))
                drawLabel(0, fragment: empty, origin: origin, text: text, dirty: rect)
            }
        }
    }

    private func drawLabel(_ line: Int, fragment: NSRect, origin: NSPoint, text: NSTextView, dirty: NSRect) {
        let y = convert(NSPoint(x: 0, y: fragment.minY + origin.y), from: text).y
        let row = NSRect(x: bounds.minX, y: y, width: bounds.width - 1, height: fragment.height)
        guard row.intersects(dirty) else { return }
        if line == activeLine {
            NSColor(PanelPalette.selected).setFill()
            row.fill()
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: labelFont, .foregroundColor: NSColor(line == activeLine ? PanelPalette.accent : PanelPalette.muted),
        ]
        let original = sourceLine(for: line)
        let label = String(firstLine + original) as NSString
        let size = label.size(withAttributes: attributes)
        label.draw(at: NSPoint(x: row.maxX - 9 - size.width, y: y + (fragment.height - size.height) / 2), withAttributes: attributes)
        guard let closed = folding?.isFolded(original) else { return }
        let x = row.minX + foldLane / 2
        let mid = row.midY
        let marker = NSBezierPath()
        marker.lineWidth = 1.35
        marker.lineCapStyle = .round
        marker.lineJoinStyle = .round
        if closed {
            marker.move(to: NSPoint(x: x - 2, y: mid - 3))
            marker.line(to: NSPoint(x: x + 1, y: mid))
            marker.line(to: NSPoint(x: x - 2, y: mid + 3))
        } else {
            marker.move(to: NSPoint(x: x - 3, y: mid - 1.5))
            marker.line(to: NSPoint(x: x, y: mid + 1.5))
            marker.line(to: NSPoint(x: x + 3, y: mid - 1.5))
        }
        NSColor(closed ? PanelPalette.accent : PanelPalette.muted).setStroke()
        marker.stroke()
    }
}
