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

    var downloadURL: URL? {
        direction == .download ? localURL.appendingPathComponent(name, isDirectory: false) : nil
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
    typealias Runner = @MainActor (TransferRequest, @escaping Report) async throws -> Void
    typealias Settlement = @MainActor (TransferJob) -> Void
    struct AdmissionBusy: Error {}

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
        let deadline = ContinuousClock.now.advanced(by: .seconds(45))
        do {
            while true {
                try Task.checkCancellation()
                do {
                    try await run(job.request) { [weak self] progress in self?.report(progress, for: job.id) }
                    break
                } catch is AdmissionBusy {
                    // Only retry rejected admission: no remote work has started on this attempt.
                    guard ContinuousClock.now < deadline else { throw TransferIssue("文件通道仍在使用，请稍后重试。") }
                    try await Task.sleep(for: .milliseconds(200))
                }
            }
            finish(job.id, state: .completed)
        } catch {
            let current = jobs.first { $0.id == job.id }
            let state: TransferJob.State
            if current?.state == .cancelling { state = .cancelled }
            else if current?.sessionEnded == true { state = .failed("SSH 会话已结束，传输中断。") }
            else if error is SFTPDownload.Collision { state = .skipped }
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

    private func finish(_ id: UUID, state: TransferJob.State) {
        guard let index = jobs.firstIndex(where: { $0.id == id && !$0.state.terminal }) else { return }
        if running.removeValue(forKey: id) != nil { activeSessions.remove(jobs[index].request.session) }
        pendingCount -= 1
        jobs[index].state = state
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

/// A staged download never exposes partial bytes at the destination and cannot replace any entry.
enum SFTPDownload {
    struct Collision: Error {}

    @MainActor
    static func save(named name: String, to folder: URL, receive: (Int32) async throws -> Void) async throws {
        guard folder.isFileURL, SFTPPathSafety.isSafeName(name) else { throw TransferIssue("请选择有效的本机保存位置。") }
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let directory = folder.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard directory >= 0 else { throw TransferIssue("无法打开所选本机文件夹。") }
        defer { _ = Darwin.close(directory) }

        var existing = stat()
        if Darwin.fstatat(directory, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 { throw Collision() }
        guard errno == ENOENT else { throw TransferIssue("无法检查本机目标。") }
        let staging = ".fastshell-\(UUID().uuidString).part"
        let fd = Darwin.openat(directory, staging, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw TransferIssue("无法在所选目录创建临时文件。请检查本机权限和可用空间。") }
        var published = false
        defer {
            _ = Darwin.close(fd)
            if !published { _ = Darwin.unlinkat(directory, staging, 0) }
        }
        try await receive(fd)
        try Task.checkCancellation()
        if Darwin.renameatx_np(directory, staging, directory, name, UInt32(RENAME_EXCL)) != 0 {
            if errno == EEXIST { throw Collision() }
            throw TransferIssue("无法在此位置以不覆盖的方式保存文件。请选择其他位置。")
        }
        published = true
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
