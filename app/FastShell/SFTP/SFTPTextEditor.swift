import AppKit
import Combine
import Darwin
import FastShellCore

/// Documents belong to the original authenticated session, not to the selected tab or profile.
@MainActor
final class SFTPTextEditor: NSObject, ObservableObject, NSWindowDelegate {
    private struct Key: Hashable {
        let workspace: ObjectIdentifier
        let session: UInt64
        // String equality folds Unicode canonical equivalents; SFTP path bytes do not.
        let pathBytes: Data
    }
    private static var editors: [Key: SFTPTextEditor] = [:]
    private static var opening: Set<Key> = []

    static func open(in model: WorkspaceModel, session: UInt64, host: String, path: String, name: String,
                     onStage: @MainActor (LocalizedStringResource) -> Void,
                     progress: @escaping @MainActor @Sendable (SSHTransferProgress) -> Void,
                     onUpload: @escaping @MainActor () -> Void) async throws {
        let key = Key(workspace: ObjectIdentifier(model), session: session, pathBytes: Data(path.utf8))
        if let existing = editors[key] {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        guard opening.insert(key).inserted else { throw TransferIssue(WorkbenchLocalization.string("此文件正在打开，请稍候。")) }
        defer { opening.remove(key) }
        guard path.utf8.first == 47, SFTPPathSafety.isSafeText(path), SFTPPathSafety.isSafeName(name) else {
            throw TransferIssue(WorkbenchLocalization.string("无法安全地打开此文件路径。"))
        }
        // Pre-flight remote size check via `FS_SSH_FILE_TAIL_SLICE` (`op = 24`, `"stat"`) before full download.
        if let statBytes = try? await model.sshTool(session, operation: Int32(FS_SSH_FILE_TAIL_SLICE), path: path, other: "stat") {
            let statText = String(decoding: statBytes, as: UTF8.self)
            if statText.hasPrefix("fastshell-slice-v1\n") {
                let header = statText.dropFirst("fastshell-slice-v1\n".count).split(separator: "\n", maxSplits: 1).first ?? ""
                let cols = header.split(separator: "\t")
                if let remoteBytes = cols.first.flatMap({ UInt64($0) }), remoteBytes > 32 * 1024 * 1024 {
                    let formatted = ByteCountFormatter.string(fromByteCount: Int64(clamping: remoteBytes), countStyle: .file)
                    throw TransferIssue(WorkbenchLocalization.string("远端文件大小为 \(formatted)（超过 32 MiB 在线文本编辑安全上限）。请在文件右键菜单使用「实时流式日志分析 (Tail -f)」查看大文件，或下载到本机编辑。"))
                }
            }
        }
        let temporary = try privateDirectory(in: FileManager.default.temporaryDirectory, prefix: "FastShell-edit-")
        var keepTemporary = false
        defer { if !keepTemporary { try? FileManager.default.removeItem(at: temporary) } }
        let probe = temporary.appendingPathComponent("prefix")
        let raw = temporary.appendingPathComponent("download")
        let connector = try model.openSFTPConnector(for: session)
        defer { connector.close() }
        try await receive(probe, connector: connector, mode: .probe, path: path)
        try await diskWork { _ = try detect(probe) }
        try Task.checkCancellation()
        onStage("正在下载文本…")
        try await receive(raw, connector: connector, mode: .stream, path: path, progress: progress)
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

    private static func receive(_ target: URL, connector: SFTPConnectorSession, mode: SFTPConnectorSession.Download,
                                path: String, progress: (@MainActor @Sendable (SSHTransferProgress) -> Void)? = nil) async throws {
        let file = try SFTPTextBacking.privateOutput(target)
        defer { try? file.close() }
        try await connector.performOperation(.init(.download(mode), path: path, descriptor: file.fileDescriptor, progress: progress))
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
    private weak var input: SFTPCodeTextView?
    private var closeAlert: NSAlert?
    var onPageChange: (() -> Void)?

    @Published private(set) var uploading = false
    @Published private(set) var changingPage = false
    @Published private(set) var status: LocalizedStringResource = "保存时会上传到原远端路径。"
    @Published private(set) var failed = false
    @Published private(set) var hasDraft = false
    @Published private(set) var positionLabel: LocalizedStringResource = "第 \(1) 行，第 \(1) 列"
    @Published private(set) var pageIndex = 0
    @Published var showingFindBar = false
    @Published var showingDiffPreview = false
    @Published var findQuery = ""
    @Published var replaceQuery = ""
    @Published var findCaseSensitive = false
    @Published private(set) var findMatchSummary = ""

    var pageCount: Int { document.pageCount }
    func encodingLabel(locale: Locale) -> String { document.codec.label(locale: locale) }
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
        let window = SFTPTextWindow(editor: self)
        self.window = window
        window.present(editor: self)
    }

    func install(_ textView: SFTPCodeTextView) {
        input = textView
        textView.string = page.text
    }

    func edited() {
        guard !busy, let input else { return }
        let modified = revision != uploadedRevision || !input.string.utf8.elementsEqual(page.text.utf8)
        window?.isDocumentEdited = modified
        if !failed { status = modified ? "有未上传的修改。" : "保存时会上传到原远端路径。" }
        if showingFindBar && !findQuery.isEmpty { refreshFindCount() }
    }

    var currentBufferText: String { input?.string ?? page.text }

    var originalPageBaselineText: String {
        (try? document.page(pageIndex, patched: nil).text) ?? page.text
    }

    func toggleFindBar() {
        showingFindBar.toggle()
        if showingFindBar {
            if let input {
                let sel = input.selectedRange()
                if sel.length > 0, sel.length <= 120,
                   let sub = (input.string as NSString?)?.substring(with: sel), !sub.contains("\n") {
                    findQuery = sub
                }
            }
            refreshFindCount()
        }
    }

    func refreshFindCount() {
        guard !findQuery.isEmpty, let input else {
            findMatchSummary = ""
            return
        }
        let nsText = input.string as NSString
        let options: NSString.CompareOptions = findCaseSensitive ? [] : [.caseInsensitive]
        var count = 0
        var searchRange = NSRange(location: 0, length: nsText.length)
        while searchRange.length > 0 {
            let found = nsText.range(of: findQuery, options: options, range: searchRange)
            if found.location == NSNotFound { break }
            count += 1
            let nextLoc = found.location + max(1, found.length)
            if nextLoc >= nsText.length { break }
            searchRange = NSRange(location: nextLoc, length: nsText.length - nextLoc)
            if count >= 9_999 { break }
        }
        findMatchSummary = count == 0
            ? WorkbenchLocalization.string("0 处")
            : (count >= 9_999 ? "9999+" : "\(count)")
    }

    func findNext(forward: Bool) {
        guard !findQuery.isEmpty, let input else { return }
        let nsText = input.string as NSString
        guard nsText.length > 0 else { return }
        var options: NSString.CompareOptions = findCaseSensitive ? [] : [.caseInsensitive]
        let sel = input.selectedRange()
        let found: NSRange
        if forward {
            let start = min(nsText.length, sel.location + sel.length)
            let primary = nsText.range(of: findQuery, options: options, range: NSRange(location: start, length: nsText.length - start))
            found = primary.location != NSNotFound
                ? primary
                : nsText.range(of: findQuery, options: options, range: NSRange(location: 0, length: nsText.length))
        } else {
            options.insert(.backwards)
            let end = min(nsText.length, sel.location)
            let primary = nsText.range(of: findQuery, options: options, range: NSRange(location: 0, length: end))
            found = primary.location != NSNotFound
                ? primary
                : nsText.range(of: findQuery, options: options, range: NSRange(location: 0, length: nsText.length))
        }
        if found.location != NSNotFound {
            input.setSelectedRange(found)
            input.scrollRangeToVisible(found)
        }
        refreshFindCount()
    }

    func replaceCurrentMatch() {
        guard !busy, !findQuery.isEmpty, let input else { return }
        let nsText = input.string as NSString
        let sel = input.selectedRange()
        let options: NSString.CompareOptions = findCaseSensitive ? [] : [.caseInsensitive]
        if sel.location != NSNotFound, sel.location + sel.length <= nsText.length, sel.length > 0 {
            let selectedStr = nsText.substring(with: sel)
            if selectedStr.compare(findQuery, options: options) == .orderedSame {
                if input.shouldChangeText(in: sel, replacementString: replaceQuery) {
                    input.replaceCharacters(in: sel, with: replaceQuery)
                    input.didChangeText()
                    let newCursor = NSRange(location: sel.location + (replaceQuery as NSString).length, length: 0)
                    input.setSelectedRange(newCursor)
                }
            }
        }
        findNext(forward: true)
    }

    func replaceAllMatches() {
        guard !busy, !findQuery.isEmpty, let input else { return }
        let current = input.string
        let options: String.CompareOptions = findCaseSensitive ? [] : [.caseInsensitive]
        let updated = current.replacingOccurrences(of: findQuery, with: replaceQuery, options: options)
        guard updated != current else { return }
        let fullRange = NSRange(location: 0, length: (current as NSString).length)
        if input.shouldChangeText(in: fullRange, replacementString: updated) {
            input.replaceCharacters(in: fullRange, with: updated)
            input.didChangeText()
        }
        refreshFindCount()
    }

    func totalLines(onPage: Int) -> Int {
        // The edited buffer can have a more recent line count than the last on-disk patch.
        document.lineCount + patches.values.lazy.filter { $0.segment.index != self.pageIndex }.reduce(0) { $0 + $1.lineDelta }
            + onPage - 1 - page.segment.breaks
    }

    func showPosition(line: Int, column: Int, lineCount: Int) {
        let currentLine = firstLine + line, total = totalLines(onPage: lineCount)
        let label: LocalizedStringResource = if line == 0 && continuedLine {
            "第 \(currentLine) 行，段内第 \(column) 列 · 共 \(total) 行"
        } else {
            "第 \(currentLine) 行，第 \(column) 列 · 共 \(total) 行"
        }
        if positionLabel != label { positionLabel = label }
    }

    private func commitBuffer() async throws {
        guard let input else { throw TransferIssue(WorkbenchLocalization.string("无法读取编辑缓冲区。")) }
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
        input.finishComposition()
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
                input.replacePage(with: next.text)
                onPageChange?()
                window?.makeFirstResponder(input)
            } catch {
                fail("无法切换段落：\(error.localizedDescription)")
            }
        }
    }

    func save() {
        guard !busy, closeAlert == nil, let input else { return }
        input.finishComposition()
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
                    let reason = draft.encodingError?.localizedResource ?? "无法按原编码保存。"
                    fail("\(reason) 未上传；修改已保存为本地 UTF-8 草稿。")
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
                    let connector = try model.openSFTPConnector(for: key.session)
                    defer { connector.close() }
                    try await SFTPUpload.read(draft.url) { fd in
                        try await connector.performOperation(.init(.replaceEdit(baseline: baseline), path: path, descriptor: fd) { progress in
                            let transfer = FileTransferStatus(index: 0, name: self.name, progress: progress)
                            self.status = "正在上传 · \(transfer.detail)"
                        })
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
        input.finishComposition()
        let preserved = revision == snapshotRevision && snapshot.map { FileManager.default.fileExists(atPath: $0.url.path) } == true
        if (revision == uploadedRevision || preserved), input.string.utf8.elementsEqual(page.text.utf8) { return true }
        let alert = NSAlert()
        alert.messageText = WorkbenchLocalization.string("当前修改尚未上传")
        alert.informativeText = WorkbenchLocalization.string("关闭前可保留一份本地草稿。关闭不会覆盖远端文件。")
        alert.addButton(withTitle: WorkbenchLocalization.string("保留草稿并关闭"))
        alert.addButton(withTitle: WorkbenchLocalization.string("继续编辑")).keyEquivalent = "\u{1b}"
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

    func fail(_ message: LocalizedStringResource) {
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
                throw TransferIssue(WorkbenchLocalization.string("本地草稿目录不是当前用户的私有目录。"))
            }
            var privateRoot = root
            var resource = URLResourceValues()
            resource.isExcludedFromBackup = true
            try? privateRoot.setResourceValues(resource)
            draftDirectory = try Self.privateDirectory(in: root, prefix: "Draft-")
        }
        guard let dir = draftDirectory else { throw TransferIssue(WorkbenchLocalization.string("无法创建本地草稿目录。")) }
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
