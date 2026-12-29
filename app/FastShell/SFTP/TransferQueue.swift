import AppKit
import Darwin
import Foundation
import Observation

struct TransferRequest {
    enum Direction: Hashable, CaseIterable {
        case download, upload
        var title: LocalizedStringResource { self == .download ? "下载" : "上传" }
        var symbol: String { self == .download ? "arrow.down.to.line" : "arrow.up.to.line" }
    }

    let session: UInt64
    let profileID: UUID
    let hostName: String
    let direction: Direction
    let name: String
    let remotePath: String
    let remoteDirectory: String
    // A chosen destination directory for downloads, a selected source for uploads.
    let localURL: URL
    let sizeHint: UInt64?
    var kind: Kind = .file
    // The queue gives each single-file transfer a private, in-memory checkpoint.
    var downloadCheckpoint: SFTPDownload.Checkpoint? = nil
    var resumesDownload = false
    var uploadCheckpoint: SFTPUpload.Checkpoint? = nil
    var resumesUpload = false

    enum Kind: Sendable { case file, directory }

    var hasSafeRemotePath: Bool {
        SFTPPathSafety.isSafeName(name) && SFTPPathSafety.isSafeAbsolutePath(remoteDirectory) &&
            SFTPPathSafety.isSafeAbsolutePath(remotePath) &&
            remotePath.utf8.elementsEqual(RemoteDirectory.child(name, in: remoteDirectory).utf8)
    }
}

struct TransferJob: Identifiable {
    enum State: Equatable {
        case queued, running, cancelling, completed, failed(String), skipped, cancelled

        var terminal: Bool {
            switch self { case .queued, .running, .cancelling: false; default: true }
        }
    }

    let id = UUID()
    let request: TransferRequest
    var state = State.queued
    var progress: SSHTransferProgress?
    var started: ContinuousClock.Instant?
    var elapsed: Duration?
    var sampleTime: ContinuousClock.Instant?
    var bytesPerSecond: Double?
    var sessionEnded = false
    var savedDownloadURL: URL?

    var fraction: Double? {
        guard let progress, let total = progress.total else { return nil }
        if total == 0 { return state == .completed ? 1 : nil }
        return min(1, Double(progress.copied) / Double(total))
    }

    mutating func report(_ next: SSHTransferProgress, at now: ContinuousClock.Instant) {
        if let previous = progress, let sampleTime {
            guard next.copied >= previous.copied else { return }
            let interval = sampleTime.duration(to: now).secondsDouble
            if interval > 0 {
                let sample = Double(next.copied - previous.copied) / interval
                if sample > 0 { bytesPerSecond = bytesPerSecond.map { $0 * 0.65 + sample * 0.35 } ?? sample }
            }
        }
        progress = next
        sampleTime = now
    }

    func rate(at now: ContinuousClock.Instant) -> Double? {
        guard state == .running, let sampleTime, sampleTime.duration(to: now) < .seconds(3) else { return nil }
        return bytesPerSecond
    }
}

extension Duration {
    fileprivate var secondsDouble: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

/// One queue per application, never per panel. Only distinct single-file
/// downloads may overlap within a session; the core also caps transfers globally.
@MainActor @Observable
final class TransferQueue {
    typealias Report = @MainActor (SSHTransferProgress) -> Void
    // Downloads return the path actually published; uploads have no local result.
    typealias Runner = @MainActor (TransferRequest, @escaping Report) async throws -> URL?
    typealias Settlement = @MainActor (TransferJob) -> Void

    private(set) var jobs: [TransferJob] = []
    private(set) var activeSessions: Set<UInt64> = []
    private(set) var pendingCount = 0
    private(set) var paused = false
    private let isConnected: @MainActor (UInt64) -> Bool
    private let run: Runner
    @ObservationIgnored private var running: [UUID: Running] = [:]
    @ObservationIgnored private var settlements: [UUID: Settlement] = [:]
    static let capacity = 512

    private struct Running {
        let request: TransferRequest
        let task: Task<Void, Never>
    }
    private let limit = TransferQueue.capacity

    init(isConnected: @escaping @MainActor (UInt64) -> Bool, run: @escaping Runner) {
        self.isConnected = isConnected
        self.run = run
    }

    func enqueue(_ requests: [TransferRequest], settled: @escaping Settlement) throws {
        guard !requests.isEmpty, requests.allSatisfy({ isConnected($0.session) }) else {
            throw TransferIssue(WorkbenchLocalization.string("SSH 会话未连接，无法加入传输。"))
        }
        guard requests.count <= limit - pendingCount else {
            throw TransferIssue(WorkbenchLocalization.string("最多保留 \(limit) 个未结束的任务，请分批加入。"))
        }
        for request in requests {
            let job = TransferJob(request: fresh(request))
            jobs.append(job)
            settlements[job.id] = settled
        }
        pendingCount += requests.count
        pruneHistory()
        pump()
    }

    func setPaused(_ pause: Bool) {
        paused = pause
        if !pause { pump() }
    }

    func cancel(_ id: UUID) {
        cancelOne(id)
        pump()
    }

    func cancelAll() {
        for id in jobs.filter({ !$0.state.terminal }).map(\.id) { cancelOne(id) }
    }

    private func cancelOne(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        switch jobs[index].state {
        case .queued: finish(id, state: .cancelled)
        case .running:
            jobs[index].state = .cancelling
            running[id]?.task.cancel()
        default: break
        }
    }

    func endSession(_ session: UInt64) {
        for job in jobs where job.request.session == session && job.state.terminal {
            job.request.downloadCheckpoint?.discard()
            job.request.uploadCheckpoint?.discard()
        }
        let affected = jobs.filter { $0.request.session == session && !$0.state.terminal }
        for job in affected {
            if job.state == .queued {
                job.request.downloadCheckpoint?.discard()
                job.request.uploadCheckpoint?.discard()
                finish(job.id, state: .failed(WorkbenchLocalization.string("SSH 会话已结束，未开始传输。")))
            } else if let index = jobs.firstIndex(where: { $0.id == job.id }) {
                jobs[index].sessionEnded = true
                running[job.id]?.task.cancel()
            }
        }
        pump()
    }

    func canRetry(_ job: TransferJob) -> Bool {
        // A partially transferred directory is not resumable and its new root is never merged.
        guard job.request.kind == .file, job.state.terminal, job.state != .completed else { return false }
        return isConnected(job.request.session)
    }

    func canResume(_ job: TransferJob) -> Bool {
        canRetry(job) && (job.request.downloadCheckpoint?.canResume == true || job.request.uploadCheckpoint?.canResume == true)
    }

    // Retry only on the original authenticated session. Never follow a replaced tab.
    func retry(_ id: UUID) throws { try requeue(id, resume: false) }
    func resume(_ id: UUID) throws { try requeue(id, resume: true) }

    private func requeue(_ id: UUID, resume: Bool) throws {
        if jobs.first(where: { $0.id == id })?.request.kind == .directory {
            throw TransferIssue(WorkbenchLocalization.string("文件夹任务不支持重试。请检查已传输的内容后重新选择位置。"))
        }
        guard let index = jobs.firstIndex(where: { $0.id == id }), canRetry(jobs[index]) else {
            throw TransferIssue(WorkbenchLocalization.string("原 SSH 会话已结束，请重新选择文件传输。"))
        }
        guard !resume || canResume(jobs[index]) else { throw TransferIssue(WorkbenchLocalization.string("没有可续传的数据，请从头重试。")) }
        guard pendingCount < limit else { throw TransferIssue(WorkbenchLocalization.string("队列已满，请稍后重试。")) }
        var request = jobs.remove(at: index).request
        if resume {
            if request.direction == .download { request.resumesDownload = true }
            else { request.resumesUpload = true }
        } else {
            request.downloadCheckpoint?.discard()
            request.uploadCheckpoint?.discard()
            request = fresh(request)
        }
        jobs.append(TransferJob(request: request))
        let newID = jobs[jobs.count - 1].id
        settlements[newID] = settlements.removeValue(forKey: id)
        pendingCount += 1
        pump()
    }

    private func fresh(_ incoming: TransferRequest) -> TransferRequest {
        var request = incoming
        request.resumesDownload = false
        request.resumesUpload = false
        request.downloadCheckpoint = request.direction == .download && request.kind == .file ? SFTPDownload.Checkpoint() : nil
        request.uploadCheckpoint = request.direction == .upload && request.kind == .file ? SFTPUpload.Checkpoint() : nil
        return request
    }

    func remove(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id && $0.state.terminal }) else { return }
        let removed = jobs.remove(at: index)
        removed.request.downloadCheckpoint?.discard()
        removed.request.uploadCheckpoint?.discard()
        settlements.removeValue(forKey: id)
    }

    func clearHistory() {
        for job in jobs where job.state.terminal {
            job.request.downloadCheckpoint?.discard()
            job.request.uploadCheckpoint?.discard()
            settlements.removeValue(forKey: job.id)
        }
        jobs.removeAll { $0.state.terminal }
    }

    private func pruneHistory() {
        let history = jobs.filter { $0.state.terminal }
        for job in history.prefix(max(0, history.count - limit)) { remove(job.id) }
    }

    private func pruneCheckpoints() {
        // Each download checkpoint owns two descriptors until resumed or discarded.
        let retained = jobs.filter { $0.request.downloadCheckpoint?.canResume == true }
        for job in retained.lazy.filter({ $0.state.terminal }).prefix(max(0, retained.count - 16)) {
            job.request.downloadCheckpoint?.discard()
        }
        let retainedUploads = jobs.filter { $0.request.uploadCheckpoint?.canResume == true }
        for job in retainedUploads.lazy.filter({ $0.state.terminal }).prefix(max(0, retainedUploads.count - 32)) {
            job.request.uploadCheckpoint?.discard()
        }
    }

    private func canStart(_ request: TransferRequest) -> Bool {
        let siblings = running.values.filter { $0.request.session == request.session }
        if siblings.isEmpty { return true }
        guard request.kind == .file, siblings.count < 4,
              siblings.allSatisfy({ $0.request.kind == .file }) else { return false }
        let incomingName = Self.downloadName(request.name)
        return siblings.allSatisfy { sibling in
            sibling.request.direction != request.direction || Self.downloadName(sibling.request.name) != incomingName
        }
    }

    private static func downloadName(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    }

    private func pump() {
        guard !paused else { return }
        while running.count < 8 {
            // An exclusive task or a conflicting destination remains ahead of later
            // requests on its session, but need not block another connection.
            var seen: Set<UInt64> = []
            guard let index = jobs.firstIndex(where: {
                $0.state == .queued && seen.insert($0.request.session).inserted && canStart($0.request)
            }) else { return }
            let job = jobs[index]
            guard isConnected(job.request.session) else {
                finish(job.id, state: .failed(WorkbenchLocalization.string("SSH 会话已结束，未开始传输。")))
                continue
            }
            jobs[index].state = .running
            jobs[index].started = .now
            if !activeSessions.contains(job.request.session) { activeSessions.insert(job.request.session) }
            running[job.id] = Running(request: job.request, task: Task { [weak self] in await self?.execute(job) })
        }
    }

    private func execute(_ job: TransferJob) async {
        do {
            try Task.checkCancellation()
            let url = try await run(job.request) { [weak self] progress in self?.report(progress, for: job.id) }
            finish(job.id, state: .completed, savedDownloadURL: url)
        } catch {
            let current = jobs.first { $0.id == job.id }
            let state: TransferJob.State
            if current?.state == .cancelling { state = .cancelled }
            else if current?.sessionEnded == true { state = .failed(WorkbenchLocalization.string("SSH 会话已结束，传输中断。")) }
            else if job.request.direction == .upload, error is SFTPDownload.Collision { state = .skipped }
            else if error is CancellationError { state = .cancelled }
            else { state = .failed(error.localizedDescription) }
            finish(job.id, state: state)
        }
        pump()
    }

    private func report(_ progress: SSHTransferProgress, for id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id && $0.state == .running }) else { return }
        jobs[index].report(progress, at: .now)
    }

    private func finish(_ id: UUID, state: TransferJob.State, savedDownloadURL: URL? = nil) {
        guard let index = jobs.firstIndex(where: { $0.id == id && !$0.state.terminal }) else { return }
        let session = jobs[index].request.session
        if running.removeValue(forKey: id) != nil, !running.values.contains(where: { $0.request.session == session }) {
            activeSessions.remove(session)
        }
        pendingCount -= 1
        jobs[index].state = state
        jobs[index].savedDownloadURL = savedDownloadURL
        if state == .completed || jobs[index].sessionEnded || !isConnected(jobs[index].request.session) {
            jobs[index].request.downloadCheckpoint?.discard()
            jobs[index].request.uploadCheckpoint?.discard()
        }
        if let started = jobs[index].started { jobs[index].elapsed = started.duration(to: .now) }
        pruneCheckpoints()
        let job = jobs[index]
        let settled = settlements[id]
        if state == .completed || job.sessionEnded { settlements.removeValue(forKey: id) }
        settled?(job)
        pruneHistory()
    }
}

struct TransferIssue: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Stage on the destination filesystem, exposing only finished downloads. Publication
/// is exclusive unless the user explicitly approves replacing a regular file.
enum SFTPDownload {
    struct Collision: Error {}

    enum Decision: Equatable { case overwrite, cancel, keepBoth }

    struct Conflict {
        let destination: URL
        let canOverwrite: Bool
        var isDirectory = false
        var isRemote = false
        var remotePath: String? = nil
    }

    fileprivate struct Entry: Equatable {
        let info: stat
        var isRegular: Bool { info.st_mode & S_IFMT == S_IFREG }

        static func == (lhs: Self, rhs: Self) -> Bool {
            let a = lhs.info, b = rhs.info
            return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode == b.st_mode && a.st_size == b.st_size &&
                a.st_birthtimespec.tv_sec == b.st_birthtimespec.tv_sec && a.st_birthtimespec.tv_nsec == b.st_birthtimespec.tv_nsec &&
                a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
                a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
        }
    }

    private enum Policy { case exclusive, overwrite(Entry), keepBoth }

    @MainActor final class Checkpoint {
        var sourceIdentity: String?
        fileprivate var stage: Stage?
        private(set) var canResume = false

        func retainIfUseful() {
            if sourceIdentity != nil, let stage, stage.current()?.info.st_size ?? 0 > 0 {
                canResume = true
            } else { discard() }
        }

        func discard() {
            canResume = false
            sourceIdentity = nil
            stage = nil
        }
    }

    fileprivate final class Stage {
        let directory: Int32
        let fd: Int32
        let name: String
        var published = false
        private let folder: URL
        private let scoped: Bool

        init(in directory: Int32, folder: URL) throws {
            let parent = Darwin.fcntl(directory, F_DUPFD_CLOEXEC, 0)
            guard parent >= 0 else { throw TransferIssue(WorkbenchLocalization.string("无法打开所选本机文件夹。")) }
            let name = ".fastshell-\(UUID().uuidString).part"
            let file = Darwin.openat(parent, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            guard file >= 0 else {
                _ = Darwin.close(parent)
                throw TransferIssue(WorkbenchLocalization.string("无法在所选目录创建临时文件。请检查本机权限和可用空间。"))
            }
            self.directory = parent
            self.fd = file
            self.name = name
            self.folder = folder
            scoped = folder.startAccessingSecurityScopedResource()
        }

        func current(in parent: Int32? = nil) -> Entry? {
            if let parent {
                var expected = stat()
                var actual = stat()
                guard Darwin.fstat(directory, &expected) == 0, Darwin.fstat(parent, &actual) == 0,
                      expected.st_dev == actual.st_dev, expected.st_ino == actual.st_ino else { return nil }
            }
            var opened = stat()
            var linked = stat()
            guard Darwin.fstat(fd, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG,
                  opened.st_mode & 0o077 == 0, opened.st_nlink == 1,
                  Darwin.fstatat(parent ?? directory, name, &linked, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
            let entry = Entry(info: opened)
            return entry == Entry(info: linked) ? entry : nil
        }

        deinit {
            if !published, current() != nil { _ = Darwin.unlinkat(directory, name, 0) }
            _ = Darwin.close(fd)
            _ = Darwin.close(directory)
            if scoped { folder.stopAccessingSecurityScopedResource() }
        }
    }

    @discardableResult @MainActor
    static func save(named name: String, to folder: URL,
                     onConflict: (Conflict) async throws -> Decision = { _ in throw Collision() },
                     checkpoint: Checkpoint? = nil, resume: Bool = false,
                     receive: (Int32) async throws -> Void) async throws -> URL {
        guard folder.isFileURL, SFTPPathSafety.isSafeName(name) else { throw TransferIssue(WorkbenchLocalization.string("请选择有效的本机保存位置。")) }
        try Task.checkCancellation()
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let directory = folder.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard directory >= 0 else { throw TransferIssue(WorkbenchLocalization.string("无法打开所选本机文件夹。")) }
        defer { _ = Darwin.close(directory) }
        return try await save(named: name, in: directory, shownIn: folder, onConflict: onConflict,
                              checkpoint: checkpoint, resume: resume, receive: receive)
    }

    @discardableResult @MainActor
    static func save(named name: String, in directory: Int32, shownIn folder: URL,
                     onConflict: (Conflict) async throws -> Decision,
                     checkpoint: Checkpoint? = nil, resume: Bool = false,
                     receive: (Int32) async throws -> Void) async throws -> URL {
        guard SFTPPathSafety.isSafeName(name) else { throw TransferIssue(WorkbenchLocalization.string("文件名不能安全地用于保存。")) }
        try Task.checkCancellation()
        let destination = folder.appendingPathComponent(name, isDirectory: false)

        func resolve(_ entry: Entry) async throws -> Policy {
            let choice = try await onConflict(Conflict(destination: destination, canOverwrite: entry.isRegular))
            try Task.checkCancellation()
            switch choice {
            case .cancel: throw CancellationError()
            case .keepBoth: return .keepBoth
            case .overwrite:
                guard entry.isRegular else { throw TransferIssue(WorkbenchLocalization.string("只能覆盖普通文件，不会替换文件夹或链接。")) }
                return .overwrite(entry)
            }
        }

        var policy: Policy = .exclusive
        if let existing = try entry(in: directory, named: name) { policy = try await resolve(existing) }
        let stage: Stage
        if resume {
            guard let checkpoint, checkpoint.canResume, let retained = checkpoint.stage,
                  let retainedInfo = retained.current(in: directory), retainedInfo.info.st_size > 0 else {
                throw TransferIssue(WorkbenchLocalization.string("本机临时文件已变化或不再可用，请从头重试。"))
            }
            stage = retained
        } else {
            stage = try Stage(in: directory, folder: folder)
            checkpoint?.stage = stage
        }
        try await receive(stage.fd)
        guard let received = stage.current(in: directory) else {
            throw TransferIssue(WorkbenchLocalization.string("本机临时文件已变化，未保存下载。"))
        }
        func checkStaging() throws {
            guard stage.current(in: directory) == received else { throw TransferIssue(WorkbenchLocalization.string("本机临时文件已变化，未保存下载。")) }
        }
        while true {
            try Task.checkCancellation()
            try checkStaging()
            switch policy {
            case .exclusive:
                if try publishExclusively(directory, stage.name, name) { stage.published = true; return destination }
                if let existing = try entry(in: directory, named: name) { policy = try await resolve(existing) }
            case let .overwrite(confirmed):
                // Recheck without following links, after receiving the bytes and all prompts.
                // If that entry vanished, fall back to exclusive publication.
                guard let current = try entry(in: directory, named: name) else { policy = .exclusive; continue }
                guard current == confirmed else { policy = try await resolve(current); continue }
                // macOS has no compare-and-replace rename by inode. Do not suspend between
                // checking the entry and atomically replacing the explicitly confirmed path.
                guard Darwin.renameat(directory, stage.name, directory, name) == 0 else {
                    throw TransferIssue(WorkbenchLocalization.string("无法覆盖所选本机文件；原文件未被替换。"))
                }
                stage.published = true
                return destination
            case .keepBoth:
                let candidate = try await publishCopy(directory, stage.name, name, checkStaging: checkStaging)
                stage.published = true
                return folder.appendingPathComponent(candidate, isDirectory: false)
            }
        }
    }

    private static func entry(in directory: Int32, named name: String) throws -> Entry? {
        var info = stat()
        if Darwin.fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return Entry(info: info) }
        if errno == ENOENT { return nil }
        throw TransferIssue(WorkbenchLocalization.string("无法检查本机目标。"))
    }

    private static func publishExclusively(_ directory: Int32, _ staging: String, _ name: String) throws -> Bool {
        if Darwin.renameatx_np(directory, staging, directory, name, UInt32(RENAME_EXCL)) == 0 { return true }
        if errno == EEXIST { return false }
        throw TransferIssue(WorkbenchLocalization.string("无法在此位置以不覆盖的方式保存文件。请选择其他位置。"))
    }

    @MainActor
    private static func publishCopy(_ directory: Int32, _ staging: String, _ name: String,
                                    checkStaging: () throws -> Void) async throws -> String {
        let dot = name.lastIndex(of: ".").flatMap { $0 != name.startIndex && name.index(after: $0) != name.endIndex ? $0 : nil }
        let stem = dot.map { name[..<$0] } ?? name[...]
        let suffix = dot.map { name[$0...] } ?? ""
        for number in 1..<Int.max {
            if number.isMultiple(of: 128) { await Task.yield() }
            try Task.checkCancellation()
            try checkStaging()
            let candidate = "\(stem) (\(number))\(suffix)"
            if try publishExclusively(directory, staging, candidate) { return candidate }
        }
        throw TransferIssue(WorkbenchLocalization.string("无法为下载文件找到可用的名称。"))
    }
}

/// Serialize prompts across transfer lanes, not the transfers themselves. Attach to
/// the session's current workbench (or its open sheet, e.g. the transfer center).
@MainActor
final class DownloadConflictPresenter {
    private var active: (id: UUID, window: NSWindow, alert: NSAlert)?

    func resolve(_ conflict: SFTPDownload.Conflict, window: () -> NSWindow?) async throws -> SFTPDownload.Decision {
        let parent: NSWindow
        while true {
            try Task.checkCancellation()
            guard var host = window() else { throw TransferIssue(WorkbenchLocalization.string("无法显示同名确认；未覆盖目标文件。")) }
            while let child = host.attachedSheet { host = child }
            // A just-dismissed folder picker can still be attached for an animation frame.
            if active == nil, !(host is NSSavePanel) { parent = host; break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let id = UUID()
        let alert = NSAlert()
        alert.alertStyle = .warning
        if conflict.isRemote {
            alert.messageText = WorkbenchLocalization.string("远端已有同名条目")
            let detail: LocalizedStringResource = if conflict.isDirectory { "上传的文件夹不会合并或覆盖现有条目。请选择保留两份或取消。" }
                else if conflict.canOverwrite { "覆盖会替换远端现有文件。保留两份会用新名称上传文件。" }
                else { "目标不是普通文件，不能覆盖。请选择保留两份或取消。" }
            let targetPath = conflict.remotePath ?? conflict.destination.path
            alert.informativeText = "\(targetPath)\n\n\(WorkbenchLocalization.string(detail))"
        } else {
            alert.messageText = WorkbenchLocalization.string("本机已有同名条目")
            let detail: LocalizedStringResource = if conflict.isDirectory { "下载的文件夹不会合并或覆盖现有条目。请选择保留两份或取消。" }
                else if conflict.canOverwrite { "覆盖会替换现有文件。保留两份会用新名称保存下载。" }
                else { "目标不是普通文件，不能覆盖。请选择保留两份或取消。" }
            alert.informativeText = "\(conflict.destination.path)\n\n\(WorkbenchLocalization.string(detail))"
        }
        let keepBoth = alert.addButton(withTitle: WorkbenchLocalization.string("保留两份"))
        keepBoth.keyEquivalent = ""
        let cancel = alert.addButton(withTitle: WorkbenchLocalization.string("取消"))
        cancel.keyEquivalent = "\u{1b}"
        let overwrite = alert.addButton(withTitle: WorkbenchLocalization.string("覆盖"))
        overwrite.keyEquivalent = ""
        overwrite.hasDestructiveAction = true
        overwrite.isEnabled = conflict.canOverwrite
        alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
        return try await withTaskCancellationHandler {
            let response = await withCheckedContinuation { continuation in
                active = (id, parent, alert)
                alert.beginSheetModal(for: parent) { response in continuation.resume(returning: response) }
            }
            active = nil
            try Task.checkCancellation()
            switch response {
            case .alertFirstButtonReturn: return .keepBoth
            case .alertThirdButtonReturn where conflict.canOverwrite: return .overwrite
            default: return .cancel
            }
        } onCancel: {
            Task { @MainActor in self.dismiss(id) }
        }
    }

    private func dismiss(_ id: UUID) {
        guard let active, active.id == id else { return }
        active.window.endSheet(active.alert.window, returnCode: .cancel)
    }
}

enum SFTPUpload {
    @MainActor final class Checkpoint {
        let stageToken: String
        var copiedBytes: UInt64 = 0
        var overwriteConfirmed = false
        var targetRemotePath: String?
        private(set) var canResume = false

        init() {
            stageToken = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        }

        func retainIfUseful() {
            if copiedBytes > 0 {
                canResume = true
            } else {
                discard()
            }
        }

        func discard() {
            canResume = false
            copiedBytes = 0
        }
    }

    @MainActor
    static func read(_ source: URL, send: (Int32) async throws -> Void) async throws {
        guard source.isFileURL else { throw TransferIssue(WorkbenchLocalization.string("请选择本机普通文件。")) }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let fd = source.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { throw TransferIssue(WorkbenchLocalization.string("无法打开本机文件。请选择可读取的普通文件，不要选择链接。")) }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw TransferIssue(WorkbenchLocalization.string("只支持上传普通文件，不支持链接、文件夹或设备。"))
        }
        try await send(fd)
    }
}
