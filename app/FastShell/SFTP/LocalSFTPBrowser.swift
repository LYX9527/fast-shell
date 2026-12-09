import Darwin
import Foundation
import Observation

// A failed or cancelled read never replaces the last successful listing or destination.
@MainActor @Observable
final class LocalSFTPBrowser {
    nonisolated static let scanLimit = 4_096

    private(set) var folder: URL?
    @ObservationIgnored private var refreshAfterLoad: URL?
    @ObservationIgnored private var load: (id: UUID, task: Task<Void, Never>)?
    private(set) var entries: [LocalSFTPEntry] = []
    private var listedEntries: [LocalSFTPEntry] = []
    private(set) var limited = false
    private(set) var loading = false
    private(set) var failure: LocalizedStringResource?
    var selection = SFTPSelection()
    var query = "" {
        didSet {
            guard oldValue != query else { return }
            selection.clearItems()
            updateFilter()
        }
    }

    deinit { load?.task.cancel() }

    var destination: URL? { loading ? nil : folder }
    var parent: URL? {
        guard let folder, folder.path != "/" else { return nil }
        return folder.deletingLastPathComponent()
    }
    func visibleEntries(hidingHidden: Bool) -> [LocalSFTPEntry] {
        hidingHidden ? listedEntries.filter { !$0.isHidden } : listedEntries
    }
    static var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    func refreshIfNeeded() { if folder == nil { home() } }
    func home() { open(Self.home) }
    func refresh() { open(folder ?? Self.home) }

    func refreshIfShowing(_ requested: URL) {
        guard folder == requested else { return }
        if loading { refreshAfterLoad = requested } else { refresh() }
    }

    func cancelLoading() {
        load?.task.cancel()
        load = nil
        loading = false
        refreshAfterLoad = nil
    }

    @discardableResult func open(_ requested: URL) -> Task<Void, Never>? {
        guard !loading, requested.isFileURL else { return nil }
        loading = true
        failure = nil
        let id = UUID()
        let scan = Task.detached(priority: .userInitiated) { try Self.list(requested) }
        let task = Task { [weak self] in
            let result = await withTaskCancellationHandler {
                await scan.result
            } onCancel: {
                scan.cancel()
            }
            guard let self, self.load?.id == id else { return }
            let pending = self.refreshAfterLoad
            self.refreshAfterLoad = nil
            self.load = nil
            self.loading = false
            guard !Task.isCancelled else { return }
            switch result {
            case let .success(list):
                self.folder = requested
                self.entries = list.entries
                self.limited = list.limited
                self.selection.clearItems()
                self.updateFilter()
            case .failure:
                self.failure = "无法读取此文件夹。请检查权限，或选择其他位置。"
            }
            if let pending { self.refreshIfShowing(pending) }
        }
        load = (id, task)
        return task
    }

    private func updateFilter() {
        let filter = query
        listedEntries = filter.isEmpty ? entries : entries.filter { fileFilterMatches($0.name, query: filter) }
    }

    private struct Listing: Sendable {
        var entries: [LocalSFTPEntry] = []
        var limited = false
    }

    private nonisolated static func list(_ folder: URL) throws -> Listing {
        try Task.checkCancellation()
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let fd = try folder.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw POSIXError(.EINVAL) }
            let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            return fd
        }
        guard let directory = Darwin.fdopendir(fd) else {
            let code = errno
            _ = Darwin.close(fd)
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
        defer { Darwin.closedir(directory) } // The directory stream owns fd.
        var listing = Listing()
        var scanned = 0
        // Bound enumeration itself, not just the number of accepted/displayed rows.
        // One extra entry distinguishes an exactly full directory from a partial view.
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = Darwin.readdir(directory) else {
                if errno != 0 { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
            if name == "." || name == ".." { continue }
            guard scanned < scanLimit else { listing.limited = true; break }
            scanned += 1
            guard let name, RemoteEntry.isSafeText(name) else { continue }
            var info = stat()
            guard Darwin.fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let kind: RemoteEntry.Kind = switch info.st_mode & S_IFMT {
            case S_IFDIR: .folder
            case S_IFREG: .file
            case S_IFLNK: .link
            default: .unknown
            }
            let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
            listing.entries.append(.init(url: folder.appendingPathComponent(name, isDirectory: kind == .folder),
                                         name: name, kind: kind, size: kind == .file ? UInt64(exactly: info.st_size) : nil,
                                         modified: modified, isHidden: name.utf8.first == 46 || info.st_flags & UInt32(UF_HIDDEN) != 0))
        }
        try listing.entries.sort {
            try Task.checkCancellation()
            if ($0.kind == .folder) != ($1.kind == .folder) { return $0.kind == .folder }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.lexicographicallyPrecedes($1.id) : order == .orderedAscending
        }
        return listing
    }
}

struct LocalSFTPEntry: Identifiable, Sendable {
    let url: URL
    let name: String
    let kind: RemoteEntry.Kind
    let size: UInt64?
    let modified: Date?
    let isHidden: Bool
    var id: [UInt8] { Array(name.utf8) }
    var isTransferable: Bool { kind == .file && RemoteEntry.isSafeName(name) }
}
