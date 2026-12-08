import Combine
import Darwin
import Foundation

@MainActor
final class TerminalSettingsStore: ObservableObject {
    static let shared = TerminalSettingsStore(directory: URL.applicationSupportDirectory
        .appendingPathComponent("com.fastshell.workbench", isDirectory: true), publishesLanguage: true)

    @Published private(set) var current = TerminalSettings.defaults
    @Published private(set) var loadIssue: TerminalSettingsError?
    @Published private(set) var backupWriteFailed = false

    let jsonURL: URL
    let lastGoodURL: URL
    private var loadedBytes: Data?
    private var primaryInvalid = false
    private var hasGoodSettings = false
    private let publishesLanguage: Bool

    init(directory: URL, publishesLanguage: Bool = false) {
        self.publishesLanguage = publishesLanguage
        jsonURL = directory.appendingPathComponent("terminal-settings.json")
        lastGoodURL = directory.appendingPathComponent("terminal-settings.last-good.json")
        reload()
        if publishesLanguage { WorkbenchLocalization.publish(current.language) }
    }

    func reload() {
        do {
            guard let bytes = try TerminalSettingsFile.read(jsonURL, limit: TerminalSettings.maxJSONBytes) else {
                restoreLastGoodIfNeeded()
                loadedBytes = nil
                primaryInvalid = false
                loadIssue = hasGoodSettings ? .missingJSON : nil
                return
            }
            let settings = try TerminalSettings.decodeJSON(bytes)
            accept(settings, primaryBytes: bytes)
        } catch {
            // Leave an invalid primary untouched, and keep the active settings even across restarts.
            restoreLastGoodIfNeeded()
            primaryInvalid = true
            loadIssue = error as? TerminalSettingsError ?? .readFailed
        }
    }

    func save(_ settings: TerminalSettings) throws {
        let bytes = try settings.encodeJSON()
        // Don't replace invalid or externally edited JSON with a stale form draft.
        guard !primaryInvalid,
              try TerminalSettingsFile.read(jsonURL, limit: TerminalSettings.maxJSONBytes) == loadedBytes else {
            throw TerminalSettingsError.changedOnDisk
        }
        try TerminalSettingsFile.write(bytes, to: jsonURL)
        accept(settings, primaryBytes: bytes)
    }

    func openableJSON() throws -> URL {
        if let handle = try TerminalSettingsFile.openRegularFile(jsonURL) { try? handle.close() }
        else { try save(current) }
        return jsonURL
    }

    private func activate(_ settings: TerminalSettings) {
        if publishesLanguage, settings.language != current.language { WorkbenchLocalization.publish(settings.language) }
        if current != settings { current = settings }
    }

    private func restoreLastGoodIfNeeded() {
        guard !hasGoodSettings, let bytes = try? TerminalSettingsFile.read(lastGoodURL, limit: TerminalSettings.maxJSONBytes),
              let settings = try? TerminalSettings.decodeJSON(bytes) else { return }
        hasGoodSettings = true
        activate(settings)
    }

    private func accept(_ settings: TerminalSettings, primaryBytes: Data) {
        loadedBytes = primaryBytes
        primaryInvalid = false
        hasGoodSettings = true
        loadIssue = nil
        activate(settings)
        do {
            let backup = try settings.encodeJSON()
            if (try? TerminalSettingsFile.read(lastGoodURL, limit: TerminalSettings.maxJSONBytes)) != backup {
                try TerminalSettingsFile.write(backup, to: lastGoodURL)
            }
            backupWriteFailed = false
        } catch {
            backupWriteFailed = true
        }
    }
}

enum TerminalSettingsFile {
    static func openRegularFile(_ url: URL) throws -> FileHandle? {
        // Validate the opened descriptor rather than trusting metadata from a preflight path lookup.
        guard url.isFileURL else { throw TerminalSettingsError.notRegularFile }
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) } ?? -1
        }
        guard descriptor >= 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw code == ELOOP ? TerminalSettingsError.notRegularFile : TerminalSettingsError.readFailed
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(descriptor)
            throw TerminalSettingsError.notRegularFile
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    static func read(_ url: URL, limit: Int) throws -> Data? {
        guard let handle = try openRegularFile(url) else { return nil }
        defer { try? handle.close() }
        let bytes: Data
        do { bytes = try handle.read(upToCount: limit + 1) ?? Data() }
        catch { throw TerminalSettingsError.readFailed }
        guard bytes.count <= limit else { throw TerminalSettingsError.tooLarge }
        return bytes
    }

    static func write(_ bytes: Data, to url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try bytes.write(to: url, options: .atomic)
        } catch {
            throw TerminalSettingsError.writeFailed
        }
    }
}
