import Darwin
import Foundation

struct TerminalCommandAuditContext: Codable, Sendable {
    let sessionID: UInt64
    let transport: String
    let platform: String
    let host: String?
    let port: Int?
    let user: String?
    let isRoot: Bool?
    let workingDirectory: String?
    let workingDirectorySource: String
}

struct TerminalCommandAuditEvent: Codable, Sendable {
    enum Source: String, CaseIterable, Codable, Sendable {
        case aiAssistant = "ai_agent"
        case humanInteractive = "human_terminal"
        case multiHostBroadcast = "broadcast"

        var titleResource: LocalizedStringResource {
            switch self {
            case .aiAssistant: "AI 助手"
            case .humanInteractive: "终端真人"
            case .multiHostBroadcast: "多机广播"
            }
        }
    }
    enum Kind: String, CaseIterable, Codable, Sendable {
        case proposed, reviewRequest, decision, userChoice, executionIntent, executionFinished
        var order: Int { Self.allCases.firstIndex(of: self)! }
    }
    enum Decision: String, CaseIterable, Codable, Sendable { case allow, ask, deny }
    enum DecisionSource: String, Codable, Sendable { case reviewer, manualMode, reviewFallback, directUserInput, broadcastDispatch }
    enum UserChoice: String, Codable, Sendable { case approved, declined, notRequired, cancelled }
    enum ChannelState: String, Codable, Sendable { case available, unavailable, exited, failed, cancelled }

    let formatVersion: Int
    let id: UUID
    var timestamp: Date
    let kind: Kind
    var source: Source?
    var context: TerminalCommandAuditContext?
    var mode: String?
    var argv: [String]?
    var command: String?
    var purpose: String?
    var reviewInput: String?
    var rawReviewOutput: String?
    var promptVersion: String?
    var promptSHA256: String?
    var model: String?
    var decision: Decision?
    var decisionSource: DecisionSource?
    var reason: String?
    var risk: String?
    var fallbackReason: String?
    var userChoice: UserChoice?
    var channelState: ChannelState?
    var executionError: String?
    var exitCode: UInt32?
    var outputEncoding: String?
    var stdout: Data?
    var stderr: Data?
    var stdoutOmission: String?
    var stderrOmission: String?
    var elapsedMilliseconds: Int64?

    init(id: UUID, kind: Kind, timestamp: Date = .now) {
        formatVersion = 1
        self.id = id
        self.kind = kind
        self.timestamp = timestamp
    }

    var effectiveSource: Source {
        if let source { return source }
        switch mode {
        case Source.humanInteractive.rawValue: return .humanInteractive
        case Source.multiHostBroadcast.rawValue: return .multiHostBroadcast
        default: return .aiAssistant
        }
    }
}

/// Automatic zero-trust credential & secret parameter redactor for human terminal and broadcast commands
/// before persisting them to `TerminalCommandAudit-v1`.
enum TerminalCommandRedactor {
    private static let uriPasswordPattern = try? NSRegularExpression(
        pattern: #"([A-Za-z][A-Za-z0-9+.-]*://[^:@/\s'"]+:)(?:[^@/\s'"]+)(@)"#,
        options: []
    )
    private static let envSecretPattern = try? NSRegularExpression(
        pattern: #"\b([A-Za-z_][A-Za-z0-9_]*(?:PASSWORD|PASSWD|SECRET|TOKEN|API_KEY|APIKEY|ACCESS_KEY|PRIVATE_KEY|PASSPHRASE|AUTH)[A-Za-z0-9_]*)=("[^"]*"|'[^']*'|\S+)"#,
        options: [.caseInsensitive]
    )
    private static let eqFlagSecretPattern = try? NSRegularExpression(
        pattern: #"(--(?:password|pass|passwd|token|api-key|apikey|secret|secret-key|access-key-secret|client-secret|passphrase|auth-token|bearer)=)("[^"]*"|'[^']*'|\S+)"#,
        options: [.caseInsensitive]
    )
    private static let spaceFlagSecretPattern = try? NSRegularExpression(
        pattern: #"((?:^|\s)--(?:password|pass|passwd|token|api-key|apikey|secret|secret-key|access-key-secret|client-secret|passphrase|auth-token|bearer)\s+)("[^"]*"|'[^']*'|\S+)"#,
        options: [.caseInsensitive]
    )
    private static let curlUserPattern = try? NSRegularExpression(
        pattern: #"((?:^|\s)(?:-u|--user)\s+["']?[^:\s"']+:)(?:[^\s"']+)(["']?)"#,
        options: []
    )
    private static let authHeaderPattern = try? NSRegularExpression(
        pattern: #"(Authorization\s*:\s*(?:Bearer|Basic|Token|ApiKey)\s+)([^\s"']+)"#,
        options: [.caseInsensitive]
    )
    private static let sshpassFlagPattern = try? NSRegularExpression(
        pattern: #"(\bsshpass\s+-p\s*)("[^"]*"|'[^']*'|\S+)"#,
        options: [.caseInsensitive]
    )
    private static let mysqlShortPassPattern = try? NSRegularExpression(
        pattern: #"(\b(?:mysql|mysqldump|mysqladmin|mariadb)\b[^\n]*?\s-p)([^\s"']+)"#,
        options: [.caseInsensitive]
    )
    private static let redisAuthFlagPattern = try? NSRegularExpression(
        pattern: #"(\bredis-cli\b[^\n]*?\s-a\s+)("[^"]*"|'[^']*'|\S+)"#,
        options: [.caseInsensitive]
    )
    private static let redisInlineAuthCmdPattern = try? NSRegularExpression(
        pattern: #"(\bAUTH\s+(?:[^\s"']+\s+)?)("[^"]*"|'[^']*'|\S+)"#,
        options: [.caseInsensitive]
    )
    private static let knownSecretTokenPattern = try? NSRegularExpression(
        pattern: #"\b(?:sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]+)\b"#,
        options: []
    )

    static func redact(_ rawCommand: String) -> String {
        var out = rawCommand.trimmingCharacters(in: .newlines)
        guard !out.isEmpty else { return "" }

        if let re = uriPasswordPattern {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1<REDACTED>$2")
        }
        if let re = envSecretPattern {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1=<REDACTED>")
        }
        if let re = eqFlagSecretPattern {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1<REDACTED>")
        }
        if let re = spaceFlagSecretPattern {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1<REDACTED>")
        }
        if let re = curlUserPattern {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1<REDACTED>$2")
        }
        if let re = authHeaderPattern {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1<REDACTED>")
        }
        if let re = sshpassFlagPattern {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1<REDACTED>")
        }
        if let re = mysqlShortPassPattern {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1<REDACTED>")
        }
        if let re = redisAuthFlagPattern {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1<REDACTED>")
        }
        if out.lowercased().contains("redis-cli"), let re = redisInlineAuthCmdPattern {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1<REDACTED>")
        }
        if let re = knownSecretTokenPattern {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "<REDACTED_TOKEN>")
        }
        if out.utf8.count > 8_192 {
            out = String(decoding: out.utf8.prefix(8_192), as: UTF8.self) + " …[truncated]"
        }
        return out
    }

    static func isPasswordOrSecretPromptLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return false }
        let needles = [
            "password:", "password for ", "passphrase", "enter pin", "verification code",
            "otp:", "one-time password", "secret key:", "token:", "密码:", "密码：", "口令:", "口令："
        ]
        if needles.contains(where: { trimmed.contains($0) }) && (trimmed.hasSuffix(":") || trimmed.hasSuffix("：")) {
            return true
        }
        return false
    }
}

/// Separate from opt-in, rotating diagnostics. One new private file per event: no in-app replacement,
/// deletion, or rotation. Staged writes prevent publishing a partially written event after a crash.
actor TerminalCommandAudit {
    static let directory = URL.applicationSupportDirectory
        .appendingPathComponent("com.fastshell.workbench/TerminalCommandAudit-v1", isDirectory: true)
    static let shared = TerminalCommandAudit(directory: directory)
    private static let maxEventBytes = 256 * 1024
    enum Failure: Error { case storage, corrupt, invalidDestination }

    struct Query: Sendable {
        var since: Date?
        var decision: TerminalCommandAuditEvent.Decision?
        var source: TerminalCommandAuditEvent.Source?
        var keyword = ""
    }

    private let directory: URL
    private(set) var hadWriteFailure = false

    init(directory: URL) { self.directory = directory }

    func append(_ event: TerminalCommandAuditEvent) throws {
        do {
            let bytes = try Self.encoder().encode(event)
            guard bytes.count <= Self.maxEventBytes else { throw Failure.storage }
            try withDirectory(create: true) { fd in
                try Self.publish(bytes, directoryFD: fd, as: "\(UUID().uuidString).json")
            }
        } catch {
            hadWriteFailure = true
            throw error
        }
    }

    /// Records a human interactive terminal command or multi-host broadcast command after automatic secret redaction.
    func recordUserOrBroadcastCommand(
        rawCommand: String,
        source: TerminalCommandAuditEvent.Source,
        context: TerminalCommandAuditContext
    ) {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let redacted = TerminalCommandRedactor.redact(trimmed)
        guard !redacted.isEmpty else { return }

        let id = UUID()
        let now = Date()
        var proposed = TerminalCommandAuditEvent(id: id, kind: .proposed, timestamp: now)
        proposed.source = source
        proposed.mode = source.rawValue
        proposed.context = context
        proposed.command = redacted
        proposed.decision = .allow
        proposed.decisionSource = (source == .multiHostBroadcast) ? .broadcastDispatch : .directUserInput
        proposed.userChoice = .approved
        proposed.channelState = .available
        try? append(proposed)
    }

    func search(_ query: Query) throws -> [TerminalCommandAuditEvent] {
        let events = try withDirectory(create: false) { fd in
            try Self.readEvents(fd)
        } ?? []
        // Match at decision level, but return the whole timeline for every match.
        let ids = Set(Dictionary(grouping: events, by: \.id).compactMap { id, group -> UUID? in
            guard let proposal = group.first(where: { $0.kind == .proposed }),
                  query.since.map({ proposal.timestamp >= $0 }) ?? true,
                  query.source.map({ proposal.effectiveSource == $0 }) ?? true,
                  query.keyword.isEmpty || proposal.command?.localizedCaseInsensitiveContains(query.keyword) == true
                    || proposal.argv?.joined(separator: " ").localizedCaseInsensitiveContains(query.keyword) == true
                    || proposal.context?.host?.localizedCaseInsensitiveContains(query.keyword) == true,
                  query.decision.map({ decision in group.contains { $0.decision == decision } }) ?? true else { return nil }
            return id
        })
        return events.filter { ids.contains($0.id) }.sorted {
            if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
            return $0.kind.order < $1.kind.order
        }
    }

    func export(_ events: [TerminalCommandAuditEvent], to destination: URL) throws {
        guard destination.isFileURL, !Self.isInside(destination, directory: directory) else { throw Failure.invalidDestination }
        let bytes = try Self.encoder(pretty: true).encode(events)
        let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath()
        let fd = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.invalidDestination }
        defer { close(fd) }
        try Self.publish(bytes, directoryFD: fd, as: destination.lastPathComponent)
    }

    nonisolated static func isInside(_ url: URL, directory: URL) -> Bool {
        let root = directory.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
        let candidate = URL(fileURLWithPath: parent).appendingPathComponent(url.lastPathComponent)
        return [candidate, url.resolvingSymlinksInPath()].contains {
            let path = $0.standardizedFileURL.path.lowercased()
            return path == root || path.hasPrefix(root + "/")
        }
    }

    private static func encoder(pretty: Bool = false) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.sortedKeys, .prettyPrinted] : [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var value = encoder.singleValueContainer()
            try value.encode(formatter.string(from: date))
        }
        return encoder
    }

    private func withDirectory<T>(create: Bool, _ body: (Int32) throws -> T) throws -> T? {
        if create {
            try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST else { throw Failure.storage }
        }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT, !create { return nil }
        guard fd >= 0 else { throw Failure.storage }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw Failure.storage }
        return try body(fd)
    }

    private static func publish(_ bytes: Data, directoryFD: Int32, as name: String) throws {
        let stage = ".pending-\(UUID().uuidString)"
        let fd = openat(directoryFD, stage, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw Failure.storage }
        defer { close(fd); _ = unlinkat(directoryFD, stage, 0) }
        let written = bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Bool in
            guard let base = buffer.baseAddress else { return false }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
                if count < 0, errno == EINTR { continue }
                if count <= 0 { return false }
                offset += count
            }
            return true
        }
        guard written, fsync(fd) == 0,
              renameatx_np(directoryFD, stage, directoryFD, name, UInt32(RENAME_EXCL)) == 0,
              fsync(directoryFD) == 0 else { throw Failure.storage }
    }

    private static func readEvents(_ directoryFD: Int32) throws -> [TerminalCommandAuditEvent] {
        let listingFD = dup(directoryFD)
        guard listingFD >= 0 else { throw Failure.storage }
        guard let listing = fdopendir(listingFD) else { close(listingFD); throw Failure.storage }
        defer { closedir(listing) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let encoded = try decoder.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard let date = formatter.date(from: encoded) else { throw Failure.corrupt }
            return date
        }
        var events: [TerminalCommandAuditEvent] = []
        while true {
            errno = 0
            guard let entry = readdir(listing) else {
                guard errno == 0 else { throw Failure.storage }
                return events
            }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard name.hasSuffix(".json"), UUID(uuidString: String(name.dropLast(5))) != nil else { continue }
            let fd = openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw Failure.storage }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
                  info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0,
                  info.st_size > 0, info.st_size <= maxEventBytes,
                  let bytes = try handle.read(upToCount: maxEventBytes + 1), bytes.count == info.st_size,
                  let event = try? decoder.decode(TerminalCommandAuditEvent.self, from: bytes), event.formatVersion == 1 else {
                throw Failure.corrupt
            }
            events.append(event)
        }
    }
}
