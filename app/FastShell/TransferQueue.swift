import AppKit
import Darwin
import Foundation
import Observation

struct TransferRequest {
    enum Direction: Hashable, CaseIterable {
        case download, upload
        var title: String { self == .download ? "下载" : "上传" }
        var symbol: String { self == .download ? "arrow.down.to.line" : "arrow.up.to.line" }
    }

    let session: UInt64
    let profileID: UUID
    let hostName: String
    let direction: Direction
    let name: String
    let remotePath: String
    let remoteDirectory: String
    // A chosen directory for downloads, a chosen regular file for uploads.
    let localURL: URL
    let sizeHint: UInt64?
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

/// One queue per application, never per panel. SFTP uses one file lane per SSH
/// session; matching the core's global cap keeps separate sessions independent.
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
    @ObservationIgnored private var running: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var settlements: [UUID: Settlement] = [:]
    static let capacity = 512
    private let limit = TransferQueue.capacity

    init(isConnected: @escaping @MainActor (UInt64) -> Bool, run: @escaping Runner) {
        self.isConnected = isConnected
        self.run = run
    }

    func enqueue(_ requests: [TransferRequest], settled: @escaping Settlement) throws {
        guard !requests.isEmpty, requests.allSatisfy({ isConnected($0.session) }) else {
            throw TransferIssue("SSH 会话未连接，无法加入传输。")
        }
        guard requests.count <= limit - pendingCount else {
            throw TransferIssue("最多保留 \(limit) 个未结束的任务，请分批加入。")
        }
        for request in requests {
            let job = TransferJob(request: request)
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
            running[id]?.cancel()
        default: break
        }
    }

    func endSession(_ session: UInt64) {
        let affected = jobs.filter { $0.request.session == session && !$0.state.terminal }
        for job in affected {
            if job.state == .queued {
                finish(job.id, state: .failed("SSH 会话已结束，未开始传输。"))
            } else if let index = jobs.firstIndex(where: { $0.id == job.id }) {
                jobs[index].sessionEnded = true
                running[job.id]?.cancel()
            }
        }
        pump()
    }

    func canRetry(_ job: TransferJob) -> Bool {
        guard job.state.terminal, job.state != .completed else { return false }
        return isConnected(job.request.session)
    }

    // Retry only on the original authenticated session. Never follow a replaced tab.
    func retry(_ id: UUID) throws {
        guard let index = jobs.firstIndex(where: { $0.id == id }), canRetry(jobs[index]) else {
            throw TransferIssue("原 SSH 会话已结束，请重新选择文件传输。")
        }
        guard pendingCount < limit else { throw TransferIssue("队列已满，请稍后重试。") }
        let job = jobs.remove(at: index)
        jobs.append(TransferJob(request: job.request))
        let newID = jobs[jobs.count - 1].id
        settlements[newID] = settlements.removeValue(forKey: id)
        pendingCount += 1
        pump()
    }

    func remove(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id && $0.state.terminal }) else { return }
        jobs.remove(at: index)
        settlements.removeValue(forKey: id)
    }

    func clearHistory() {
        for job in jobs where job.state.terminal { settlements.removeValue(forKey: job.id) }
        jobs.removeAll { $0.state.terminal }
    }

    private func pruneHistory() {
        let history = jobs.filter { $0.state.terminal }
        for job in history.prefix(max(0, history.count - limit)) { remove(job.id) }
    }

    private func pump() {
        guard !paused else { return }
        while running.count < 3,
              let index = jobs.firstIndex(where: { $0.state == .queued && !activeSessions.contains($0.request.session) }) {
            let job = jobs[index]
            guard isConnected(job.request.session) else {
                finish(job.id, state: .failed("SSH 会话已结束，未开始传输。"))
                continue
            }
            jobs[index].state = .running
            jobs[index].started = .now
            activeSessions.insert(job.request.session)
            running[job.id] = Task { [weak self] in await self?.execute(job) }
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
            else if current?.sessionEnded == true { state = .failed("SSH 会话已结束，传输中断。") }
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
        if running.removeValue(forKey: id) != nil { activeSessions.remove(jobs[index].request.session) }
        pendingCount -= 1
        jobs[index].state = state
        jobs[index].savedDownloadURL = savedDownloadURL
        if let started = jobs[index].started { jobs[index].elapsed = started.duration(to: .now) }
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

enum SFTPPathSafety {
    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." &&
            !name.utf8.contains(47) && !name.utf8.contains(92) && isSafeText(name)
    }

    static func isSafeText(_ text: String) -> Bool {
        text.utf8.count <= 4096 && !text.unicodeScalars.contains { c in
            if c.properties.generalCategory == .control { return true }
            switch c.value {
            case 0x061c, 0x200e...0x200f, 0x2028...0x202e, 0x2066...0x2069: return true
            default: return false
            }
        }
    }
}

/// Stage on the destination filesystem, exposing only finished downloads. Publication
/// is exclusive unless the user explicitly approves replacing a regular file.
enum SFTPDownload {
    struct Collision: Error {}

    enum Decision: Equatable { case overwrite, cancel, keepBoth }

    struct Conflict {
        let destination: URL
        let canOverwrite: Bool
    }

    private struct Entry: Equatable {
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

    @discardableResult @MainActor
    static func save(named name: String, to folder: URL,
                     onConflict: (Conflict) async throws -> Decision = { _ in throw Collision() },
                     receive: (Int32) async throws -> Void) async throws -> URL {
        guard folder.isFileURL, SFTPPathSafety.isSafeName(name) else { throw TransferIssue("请选择有效的本机保存位置。") }
        try Task.checkCancellation()
        let destination = folder.appendingPathComponent(name, isDirectory: false)
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let directory = folder.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard directory >= 0 else { throw TransferIssue("无法打开所选本机文件夹。") }
        defer { _ = Darwin.close(directory) }

        func resolve(_ entry: Entry) async throws -> Policy {
            let choice = try await onConflict(Conflict(destination: destination, canOverwrite: entry.isRegular))
            try Task.checkCancellation()
            switch choice {
            case .cancel: throw CancellationError()
            case .keepBoth: return .keepBoth
            case .overwrite:
                guard entry.isRegular else { throw TransferIssue("只能覆盖普通文件，不会替换文件夹或链接。") }
                return .overwrite(entry)
            }
        }

        var policy: Policy = .exclusive
        if let existing = try entry(in: directory, named: name) { policy = try await resolve(existing) }
        let staging = ".fastshell-\(UUID().uuidString).part"
        let fd = Darwin.openat(directory, staging, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw TransferIssue("无法在所选目录创建临时文件。请检查本机权限和可用空间。") }
        var published = false
        defer {
            _ = Darwin.close(fd)
            if !published { _ = Darwin.unlinkat(directory, staging, 0) }
        }
        try await receive(fd)
        while true {
            try Task.checkCancellation()
            switch policy {
            case .exclusive:
                if try publishExclusively(directory, staging, name) { published = true; return destination }
                if let existing = try entry(in: directory, named: name) { policy = try await resolve(existing) }
            case let .overwrite(confirmed):
                // Recheck without following links, after receiving the bytes and all prompts.
                // If that entry vanished, fall back to exclusive publication.
                guard let current = try entry(in: directory, named: name) else { policy = .exclusive; continue }
                guard current == confirmed else { policy = try await resolve(current); continue }
                // macOS has no compare-and-replace rename by inode. Do not suspend between
                // checking the entry and atomically replacing the explicitly confirmed path.
                guard Darwin.renameat(directory, staging, directory, name) == 0 else {
                    throw TransferIssue("无法覆盖所选本机文件；原文件未被替换。")
                }
                published = true
                return destination
            case .keepBoth:
                let candidate = try await publishCopy(directory, staging, name)
                published = true
                return folder.appendingPathComponent(candidate, isDirectory: false)
            }
        }
    }

    private static func entry(in directory: Int32, named name: String) throws -> Entry? {
        var info = stat()
        if Darwin.fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return Entry(info: info) }
        if errno == ENOENT { return nil }
        throw TransferIssue("无法检查本机目标。")
    }

    private static func publishExclusively(_ directory: Int32, _ staging: String, _ name: String) throws -> Bool {
        if Darwin.renameatx_np(directory, staging, directory, name, UInt32(RENAME_EXCL)) == 0 { return true }
        if errno == EEXIST { return false }
        throw TransferIssue("无法在此位置以不覆盖的方式保存文件。请选择其他位置。")
    }

    @MainActor
    private static func publishCopy(_ directory: Int32, _ staging: String, _ name: String) async throws -> String {
        let dot = name.lastIndex(of: ".").flatMap { $0 != name.startIndex && name.index(after: $0) != name.endIndex ? $0 : nil }
        let stem = dot.map { name[..<$0] } ?? name[...]
        let suffix = dot.map { name[$0...] } ?? ""
        for number in 1..<Int.max {
            if number.isMultiple(of: 128) { await Task.yield() }
            try Task.checkCancellation()
            let candidate = "\(stem) (\(number))\(suffix)"
            if try publishExclusively(directory, staging, candidate) { return candidate }
        }
        throw TransferIssue("无法为下载文件找到可用的名称。")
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
            guard var host = window() else { throw TransferIssue("无法显示同名确认；未覆盖目标文件。") }
            while let child = host.attachedSheet { host = child }
            // A just-dismissed folder picker can still be attached for an animation frame.
            if active == nil, !(host is NSSavePanel) { parent = host; break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let id = UUID()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "本机已有同名条目"
        let detail = conflict.canOverwrite ? "覆盖会替换现有文件。保留两份会用新名称保存下载。" : "目标不是普通文件，不能覆盖。请选择保留两份或取消。"
        alert.informativeText = "\(conflict.destination.path)\n\n\(detail)"
        let keepBoth = alert.addButton(withTitle: "保留两份")
        keepBoth.keyEquivalent = ""
        let cancel = alert.addButton(withTitle: "取消")
        cancel.keyEquivalent = "\u{1b}"
        let overwrite = alert.addButton(withTitle: "覆盖")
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
    @MainActor
    static func read(_ source: URL, send: (Int32) async throws -> Void) async throws {
        guard source.isFileURL else { throw TransferIssue("请选择本机普通文件。") }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let fd = source.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { throw TransferIssue("无法打开本机文件。请选择可读取的普通文件，不要选择链接。") }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw TransferIssue("只支持上传普通文件，不支持链接、文件夹或设备。")
        }
        try await send(fd)
    }
}
