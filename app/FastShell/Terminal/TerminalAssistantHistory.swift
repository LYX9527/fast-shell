import CryptoKit
import Darwin
import Foundation

struct TerminalAssistantHistoryScope: Equatable, Codable {
    let key: String
    let title: String

    init(identity: [String], title: String) {
        self.key = Self.fingerprint(identity)
        self.title = title
    }

    static func fingerprint(_ fields: [String]) -> String {
        var bytes = Data()
        for field in fields {
            bytes.append(contentsOf: "\(field.utf8.count):".utf8)
            bytes.append(contentsOf: field.utf8)
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

struct TerminalAssistantConversation<Turn: Codable>: Codable, Identifiable {
    let id: UUID
    let revision: UUID
    let scope: TerminalAssistantHistoryScope
    let title: String
    let updatedAt: Date
    let turns: [Turn]
}

/// Unlike the command audit, conversation files can be deleted by the user. A revision check
/// prevents another open pane from overwriting a newer transcript or recreating a deleted one.
@MainActor final class TerminalAssistantHistoryStore<Turn: Codable> {
    typealias Document = TerminalAssistantConversation<Turn>
    enum Failure: Error { case storage, tooLarge, conflict, corrupt }

    private let directory: URL
    private let limit = 8 * 1024 * 1024

    init(directory: URL) { self.directory = directory }

    func list(scope: TerminalAssistantHistoryScope? = nil) throws -> [Document] {
        try withDirectory { fd in
            let listing = dup(fd)
            guard listing >= 0 else { throw Failure.storage }
            guard let cursor = fdopendir(listing) else { close(listing); throw Failure.storage }
            defer { closedir(cursor) }
            var items: [Document] = []
            while true {
                errno = 0
                guard let entry = readdir(cursor) else {
                    guard errno == 0 else { throw Failure.storage }
                    return items.sorted { ($0.updatedAt, $0.id.uuidString) > ($1.updatedAt, $1.id.uuidString) }
                }
                let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                    String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
                }
                guard name.utf8.count == 106, name.hasSuffix(".json") else { continue }
                let key = String(name.prefix(64))
                guard scope.map({ $0.key == key }) ?? true, Self.validKey(key),
                      let id = UUID(uuidString: String(name.dropFirst(65).dropLast(5))),
                      name == Self.name(id, key: key) else { continue }
                if let item = try read(id, key: key, from: fd) { items.append(item) }
            }
        } ?? []
    }

    func read(_ id: UUID, scope: TerminalAssistantHistoryScope) throws -> Document? {
        try withDirectory { fd in try read(id, key: scope.key, from: fd) } ?? nil
    }

    func save(_ document: Document, replacing revision: UUID?) throws {
        let bytes = try JSONEncoder().encode(document)
        guard !document.turns.isEmpty, bytes.count <= limit else { throw Failure.tooLarge }
        try withDirectory(create: true) { fd in
            let existing = try read(document.id, key: document.scope.key, from: fd)
            guard existing?.revision == revision else { throw Failure.conflict }
            let stage = ".pending-\(UUID().uuidString)"
            let output = openat(fd, stage, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            guard output >= 0 else { throw Failure.storage }
            let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
            defer { try? handle.close(); _ = unlinkat(fd, stage, 0) }
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
            let filename = Self.name(document.id, key: document.scope.key)
            let published = revision == nil
                ? renameatx_np(fd, stage, fd, filename, UInt32(RENAME_EXCL))
                : renameat(fd, stage, fd, filename)
            guard published == 0 else { throw Failure.storage }
        }
    }

    func delete(_ id: UUID, scope: TerminalAssistantHistoryScope) throws {
        guard Self.validKey(scope.key) else { throw Failure.corrupt }
        try withDirectory { fd in
            guard unlinkat(fd, Self.name(id, key: scope.key), 0) == 0 || errno == ENOENT else { throw Failure.storage }
        }
    }

    private static func name(_ id: UUID, key: String) -> String { "\(key)-\(id.uuidString).json" }

    private static func validKey(_ key: String) -> Bool {
        key.utf8.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func withDirectory<T>(create: Bool = false, _ body: (Int32) throws -> T) throws -> T? {
        if create {
            try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST else { throw Failure.storage }
        }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT, !create { return nil }
        guard fd >= 0 else { throw Failure.storage }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.storage }
        return try body(fd)
    }

    private func read(_ id: UUID, key: String, from directoryFD: Int32) throws -> Document? {
        guard Self.validKey(key) else { throw Failure.corrupt }
        let fd = openat(directoryFD, Self.name(id, key: key), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw Failure.storage }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0, info.st_size > 0, info.st_size <= limit,
              let bytes = try file.read(upToCount: limit + 1), bytes.count == info.st_size,
              let entry = try? JSONDecoder().decode(Document.self, from: bytes), entry.id == id, entry.scope.key == key else { throw Failure.corrupt }
        return entry
    }
}
