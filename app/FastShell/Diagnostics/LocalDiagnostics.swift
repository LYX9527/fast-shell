import Darwin
import Foundation

/// No producer can attach caller-controlled text, identifiers, or an Error to a record.
struct LocalDiagnosticRecord: Codable, Equatable, Sendable {
    enum Component: String, Codable, Sendable { case app, terminalAI, sqlAI }
    enum Phase: String, Codable, Sendable { case launch, generation }
    enum Outcome: String, Codable, Sendable { case succeeded, failed, cancelled }
    enum Feature: String, Codable, Sendable { case terminalDraft, sqlDraft }
    enum Action: String, Codable, Sendable { case adopted }
    // Reserved typed namespace; nothing in this release produces MCP audit events.
    enum AuditTool: String, Codable, Sendable { case appVersion, publicCapabilities }
    enum AuditDecision: String, Codable, Sendable { case allowed, denied }
    enum CrashKind: String, Codable, Sendable {
        case abort = "EXC_CRASH", access = "EXC_BAD_ACCESS", breakpoint = "EXC_BREAKPOINT"
        case badInstruction = "EXC_BAD_INSTRUCTION", arithmetic = "EXC_ARITHMETIC"
        case resource = "EXC_RESOURCE", guardViolation = "EXC_GUARD", software = "EXC_SOFTWARE"
    }
    enum Signal: String, Codable, Sendable {
        case abort = "SIGABRT", segmentation = "SIGSEGV", bus = "SIGBUS", trap = "SIGTRAP"
        case illegal = "SIGILL", floatingPoint = "SIGFPE", kill = "SIGKILL", term = "SIGTERM"
    }
    enum Event: Codable, Equatable, Sendable {
        case runtime(component: Component, phase: Phase, outcome: Outcome)
        case usage(feature: Feature, action: Action)
        case crash(build: UInt32, kind: CrashKind, signal: Signal?)
        case audit(tool: AuditTool, leaseAlias: UInt16, decision: AuditDecision, outcome: Outcome, elapsed100ms: UInt16)
    }
    let utcHour: Int
    let event: Event

    init(event: Event, date: Date = .now) {
        utcHour = Int(exactly: floor(date.timeIntervalSince1970 / 3600)) ?? -1
        self.event = event
    }

    var valid: Bool {
        guard (0...1_000_000).contains(utcHour) else { return false }
        switch event {
        case let .crash(build, _, _): return (1...1_000_000_000).contains(build)
        case let .audit(_, alias, _, _, duration): return alias > 0 && duration <= 600
        default: return true
        }
    }
}

enum LocalDiagnosticsError: Error, Equatable { case storage, invalidCrashReport, noRecords, invalidDestination }

/// Bounded, in-memory export. It contains re-encoded typed records, never raw disk or crash report text.
struct LocalDiagnosticPreview: Sendable {
    fileprivate let data: Data
    fileprivate let revision: UUID
    var text: String { String(decoding: data, as: UTF8.self) }
}

actor LocalDiagnostics {
    static let limit = 50_000_000
    private static let enabledKey = "workbench.local-diagnostics.enabled.v1"
    static let shared = LocalDiagnostics(
        directory: URL.applicationSupportDirectory.appendingPathComponent("com.fastshell.workbench/Diagnostics-v1", isDirectory: true),
        bundleID: Bundle.main.bundleIdentifier ?? "com.fastshell.workbench",
        preferences: .standard
    )

    struct Status: Sendable {
        let enabled: Bool
        let bytes: Int
        let storageFailed: Bool
    }

    private let ledger: Ledger
    private let bundleID: String
    private let preferences: UserDefaults?
    private var enabled: Bool
    private var writeFailed = false
    private var previewRevision = UUID()

    // The small limits and separate root let tests exercise rotation without filling the user's disk.
    init(directory: URL, bundleID: String, preferences: UserDefaults? = nil,
         limit: Int = LocalDiagnostics.limit, segmentBytes: Int = 32 * 1024) {
        precondition(segmentBytes >= 1024 && limit / 2 >= segmentBytes)
        ledger = Ledger(directory: directory, bytesLimit: limit, segmentBytes: segmentBytes)
        self.bundleID = bundleID
        self.preferences = preferences
        enabled = preferences?.bool(forKey: Self.enabledKey) ?? false
    }

    static func note(_ event: LocalDiagnosticRecord.Event) {
        guard UserDefaults.standard.bool(forKey: enabledKey) else { return }
        Task(priority: .utility) { await shared.record(event) }
    }

    func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
        preferences?.set(enabled, forKey: Self.enabledKey)
    }

    func record(_ event: LocalDiagnosticRecord.Event) {
        guard enabled else { return }
        try? append(LocalDiagnosticRecord(event: event))
    }

    func status() -> Status {
        do { return Status(enabled: enabled, bytes: try ledger.bytes(), storageFailed: writeFailed) }
        catch { return Status(enabled: enabled, bytes: 0, storageFailed: true) }
    }

    /// Explicitly selected reports are accepted independently of automatic local recording.
    func importCrashReport(_ url: URL, now: Date = .now) throws {
        let entry = try CrashReport.read(url, bundleID: bundleID, now: now)
        // Avoid duplicating recent imports; only the normalized tuple participates.
        guard try !ledger.recent().contains(entry) else { return }
        try append(entry)
    }

    func clear() throws {
        previewRevision = UUID()
        try ledger.clear()
        writeFailed = false
    }

    func preview() throws -> LocalDiagnosticPreview {
        struct Export: Encodable {
            let formatVersion = 1
            let records: [LocalDiagnosticRecord]
        }
        let records = try ledger.recent()
        guard !records.isEmpty else { throw LocalDiagnosticsError.noRecords }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(Export(records: records))
        data.append(0x0a)
        return LocalDiagnosticPreview(data: data, revision: previewRevision)
    }

    func export(_ snapshot: LocalDiagnosticPreview, to url: URL) throws {
        guard snapshot.revision == previewRevision else { throw LocalDiagnosticsError.noRecords }
        guard url.isFileURL else { throw LocalDiagnosticsError.invalidDestination }
        // Resolve the parent separately so this also protects a new file under a directory alias.
        let root = ledger.directory.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
        let atParent = url.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(url.lastPathComponent).standardizedFileURL.path.lowercased()
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
        guard [atParent, resolved].allSatisfy({ $0 != root && !$0.hasPrefix(root + "/") }),
              !TerminalCommandAudit.isInside(url, directory: TerminalCommandAudit.directory) else {
            throw LocalDiagnosticsError.invalidDestination
        }
        do { try snapshot.data.write(to: url, options: .atomic) }
        catch { throw LocalDiagnosticsError.storage }
    }

    private func append(_ entry: LocalDiagnosticRecord) throws {
        do {
            guard entry.valid else { throw LocalDiagnosticsError.storage }
            try ledger.append(entry)
            writeFailed = false
        } catch {
            writeFailed = true
            throw LocalDiagnosticsError.storage
        }
    }
}

/// All persistent writes are serialized under a directory lock. Only owned, single-link files are opened.
/// Replacement bytes are included in the budget before staging; only a complete segment is ever published.
private struct Ledger: Sendable {
    let directory: URL
    let bytesLimit: Int
    let segmentBytes: Int
    private let stage = "pending"
    private let limitPreview = 100

    private struct Segment {
        let name: String
        let order: UInt64
        let size: Int
    }

    func bytes() throws -> Int {
        try locked(missing: 0) { fd in try entries(fd).reduce(0) { $0 + $1.size } }
    }

    func append(_ entry: LocalDiagnosticRecord) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var line = try encoder.encode(entry)
        line.append(0x0a)
        guard line.count <= segmentBytes else { throw LocalDiagnosticsError.storage }
        try locked(create: true, missing: ()) { fd in
            let files = try entries(fd)
            var occupied = files.reduce(0) { $0 + $1.size }
            let last = files.last
            var bytes = Data()
            let target: String
            if let last, last.size <= segmentBytes - line.count,
               let active = try? read(fd, last), active.count == last.size, active.last == 0x0a {
                bytes = active
                target = last.name
            } else {
                let lastOrder = last?.order ?? 0
                guard lastOrder < UInt64.max else { throw LocalDiagnosticsError.storage }
                target = Self.filename(lastOrder + 1)
            }
            bytes.append(line)
            for oldest in files where occupied > bytesLimit - bytes.count {
                guard oldest.name != target, unlinkat(fd, oldest.name, 0) == 0 else { throw LocalDiagnosticsError.storage }
                occupied -= oldest.size
            }
            guard occupied <= bytesLimit - bytes.count else { throw LocalDiagnosticsError.storage }
            try publish(bytes, fd: fd, to: target)
        }
    }

    func recent() throws -> [LocalDiagnosticRecord] {
        try locked(missing: []) { fd in
            let decoder = JSONDecoder()
            var result: [LocalDiagnosticRecord] = []
            // Even a damaged store cannot cause a full store read or an oversized export.
            for entry in try entries(fd).suffix(8).reversed() {
                let bytes = try read(fd, entry)
                guard bytes.last == 0x0a else { continue }
                for line in bytes.split(separator: 0x0a).reversed() where line.count <= 1024 {
                    guard let record = try? decoder.decode(LocalDiagnosticRecord.self, from: Data(line)), record.valid else { continue }
                    result.append(record)
                    if result.count == limitPreview { return Array(result.reversed()) }
                }
            }
            return Array(result.reversed())
        }
    }

    func clear() throws {
        try locked(missing: ()) { fd in
            // List only our named regular files; never recursively delete the parent or unknown files.
            for file in try entries(fd, clearing: true) {
                guard unlinkat(fd, file.name, 0) == 0 else { throw LocalDiagnosticsError.storage }
            }
            guard fsync(fd) == 0, try entries(fd).isEmpty else { throw LocalDiagnosticsError.storage }
        }
    }

    private func locked<T>(create: Bool = false, missing: T, _ body: (Int32) throws -> T) throws -> T {
        if create {
            do {
                try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
                if mkdir(directory.path, 0o700) != 0, errno != EEXIST { throw LocalDiagnosticsError.storage }
            } catch { throw LocalDiagnosticsError.storage }
        }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT, !create { return missing }
        guard fd >= 0 else { throw LocalDiagnosticsError.storage }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw LocalDiagnosticsError.storage }
        // Recover only our own private staging file after an interrupted publication.
        if fstatat(fd, stage, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard Self.privateFile(info), unlinkat(fd, stage, 0) == 0 else { throw LocalDiagnosticsError.storage }
        } else if errno != ENOENT { throw LocalDiagnosticsError.storage }
        return try body(fd)
    }

    private static func filename(_ order: UInt64) -> String { "segment-\(order).jsonl" }

    private func entries(_ fd: Int32, clearing: Bool = false) throws -> [Segment] {
        let listing = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard listing >= 0 else { throw LocalDiagnosticsError.storage }
        guard let dir = fdopendir(listing) else { close(listing); throw LocalDiagnosticsError.storage }
        defer { closedir(dir) }
        var segments: [Segment] = []
        var total = 0
        while true {
            errno = 0
            guard let item = readdir(dir) else {
                guard errno == 0 else { throw LocalDiagnosticsError.storage }
                break
            }
            let name = withUnsafeBytes(of: &item.pointee.d_name) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            guard name.hasPrefix("segment-"), name.hasSuffix(".jsonl"),
                  let order = UInt64(name.dropFirst(8).dropLast(6)), order > 0, Self.filename(order) == name else {
                if clearing { continue }
                throw LocalDiagnosticsError.storage
            }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, Self.privateFile(info), info.st_size >= 0 else {
                if clearing { continue }
                throw LocalDiagnosticsError.storage
            }
            let size = Int(info.st_size)
            if !clearing {
                guard size > 0, size <= segmentBytes, total <= bytesLimit - size else { throw LocalDiagnosticsError.storage }
                total += size
            }
            segments.append(Segment(name: name, order: order, size: size))
        }
        return segments.sorted { $0.order < $1.order }
    }

    private static func privateFile(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o077 == 0 && info.st_uid == geteuid() && info.st_nlink == 1
    }

    private func read(_ directory: Int32, _ file: Segment) throws -> Data {
        let fd = openat(directory, file.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw LocalDiagnosticsError.storage }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, Self.privateFile(info), info.st_size == file.size else { throw LocalDiagnosticsError.storage }
        return try readBounded(fd, limit: file.size)
    }

    private func publish(_ bytes: Data, fd: Int32, to name: String) throws {
        let output = openat(fd, stage, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard output >= 0 else { throw LocalDiagnosticsError.storage }
        defer { close(output); _ = unlinkat(fd, stage, 0) }
        let written = bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Bool in
            guard let base = buffer.baseAddress else { return false }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(output, base.advanced(by: offset), buffer.count - offset)
                if count < 0, errno == EINTR { continue }
                if count <= 0 { return false }
                offset += count
            }
            return true
        }
        guard written, fsync(output) == 0, renameat(fd, stage, fd, name) == 0, fsync(fd) == 0 else {
            throw LocalDiagnosticsError.storage
        }
    }
}

private func readBounded(_ fd: Int32, limit: Int) throws -> Data {
    var buffer = [UInt8](repeating: 0, count: 8192)
    var data = Data()
    while true {
        let length = min(buffer.count, limit - data.count + 1)
        let count = buffer.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in Darwin.read(fd, raw.baseAddress, length) }
        if count < 0, errno == EINTR { continue }
        guard count >= 0, count <= limit - data.count else { throw LocalDiagnosticsError.storage }
        if count == 0 { return data }
        data.append(contentsOf: buffer.prefix(count))
    }
}

private enum CrashReport {
    private static let maxBytes = 1_048_576

    private struct Header: Decodable {
        let bundleID: String
        let build_version: String
        let timestamp: String
        let bug_type: String
    }
    private struct Body: Decodable {
        struct BundleInfo: Decodable { let CFBundleIdentifier: String; let CFBundleVersion: String }
        struct Exception: Decodable { let type: LocalDiagnosticRecord.CrashKind; let signal: LocalDiagnosticRecord.Signal? }
        let bundleInfo: BundleInfo
        let exception: Exception
        let captureTime: String
    }

    static func read(_ url: URL, bundleID: String, now: Date) throws -> LocalDiagnosticRecord {
        do {
            guard url.isFileURL, url.pathExtension.lowercased() == "ips" else { throw LocalDiagnosticsError.invalidCrashReport }
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw LocalDiagnosticsError.invalidCrashReport }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_size > 0, info.st_size <= maxBytes else { throw LocalDiagnosticsError.invalidCrashReport }
            let bytes = try readBounded(fd, limit: maxBytes)
            guard let separator = bytes.firstIndex(of: 0x0a), separator < 8192 else { throw LocalDiagnosticsError.invalidCrashReport }
            let decoder = JSONDecoder()
            let header = try decoder.decode(Header.self, from: bytes.prefix(upTo: separator))
            let body = try decoder.decode(Body.self, from: bytes.suffix(from: bytes.index(after: separator)))
            guard header.bug_type == "309", header.bundleID == bundleID, body.bundleInfo.CFBundleIdentifier == bundleID,
                  header.build_version == body.bundleInfo.CFBundleVersion, header.build_version.utf8.count <= 10,
                  header.build_version.utf8.allSatisfy({ (48...57).contains($0) }),
                  let build = UInt32(header.build_version), let reported = date(header.timestamp), let captured = date(body.captureTime),
                  captured <= now.addingTimeInterval(600), abs(reported.timeIntervalSince(captured)) <= 600 else {
                throw LocalDiagnosticsError.invalidCrashReport
            }
            let entry = LocalDiagnosticRecord(event: .crash(build: build, kind: body.exception.type, signal: body.exception.signal), date: captured)
            guard entry.valid else { throw LocalDiagnosticsError.invalidCrashReport }
            return entry
        } catch { throw LocalDiagnosticsError.invalidCrashReport }
    }

    private static func date(_ source: String) -> Date? {
        guard (20...40).contains(source.utf8.count) else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let result = iso.date(from: source) { return result }
        iso.formatOptions = [.withInternetDateTime]
        if let result = iso.date(from: source) { return result }
        let legacy = DateFormatter()
        legacy.locale = Locale(identifier: "en_US_POSIX")
        legacy.calendar = Calendar(identifier: .gregorian)
        legacy.isLenient = false
        for format in ["yyyy-MM-dd HH:mm:ss.SSS Z", "yyyy-MM-dd HH:mm:ss Z"] {
            legacy.dateFormat = format
            if let result = legacy.date(from: source) { return result }
        }
        return nil
    }
}
