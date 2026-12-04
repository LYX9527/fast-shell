import Foundation
import Observation

// The local pane is only browsed while the user is in the file manager. An unreadable
// folder leaves the last successful listing visible; it is never used as a destination.
@MainActor @Observable
final class LocalSFTPBrowser {
    private(set) var folder: URL?
    @ObservationIgnored private var refreshAfterLoad: URL?
    private(set) var entries: [LocalSFTPEntry] = []
    private(set) var loading = false
    private(set) var failure: LocalizedStringResource?
    var selection = SFTPSelection()
    var query = "" { didSet { if oldValue != query { selection.clearItems() } } }

    var destination: URL? { loading ? nil : folder }
    var parent: URL? {
        guard let folder, folder.path != "/" else { return nil }
        return folder.deletingLastPathComponent()
    }
    var selectedFiles: [LocalSFTPEntry] { entries.filter { $0.isTransferable && selection.contains($0.id) } }
    static var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    func refreshIfNeeded() { if folder == nil { home() } }
    func home() { open(Self.home) }
    func refresh() { open(folder ?? Self.home) }

    func refreshIfShowing(_ requested: URL) {
        guard folder == requested else { return }
        if loading { refreshAfterLoad = requested } else { refresh() }
    }

    @discardableResult func open(_ requested: URL) -> Task<Void, Never>? {
        guard !loading, requested.isFileURL else { return nil }
        loading = true
        failure = nil
        return Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try Self.list(requested) }
            }.value
            guard let self else { return }
            defer {
                self.loading = false
                if let pending = self.refreshAfterLoad {
                    self.refreshAfterLoad = nil
                    self.refreshIfShowing(pending)
                }
            }
            switch result {
            case let .success(list):
                self.folder = requested
                self.entries = list
                self.selection.clearItems()
            case .failure:
                self.failure = "无法读取此文件夹。请检查权限，或选择其他位置。"
            }
        }
    }

    nonisolated static func list(_ folder: URL) throws -> [LocalSFTPEntry] {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let folderValues = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard folderValues.isDirectory == true, folderValues.isSymbolicLink == false else {
            throw PanelProblem(WorkbenchLocalization.string("请选择本机普通文件夹。"))
        }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey,
                                          .fileSizeKey, .contentModificationDateKey]
        let children = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
        return children.compactMap { url -> LocalSFTPEntry? in
            let name = url.lastPathComponent
            guard RemoteEntry.isSafeText(name), let values = try? url.resourceValues(forKeys: keys) else { return nil }
            let kind: RemoteEntry.Kind = values.isSymbolicLink == true ? .link : values.isDirectory == true ? .folder :
                values.isRegularFile == true ? .file : .unknown
            return LocalSFTPEntry(url: url, name: name, kind: kind,
                                  size: kind == .file ? values.fileSize.flatMap { UInt64(exactly: $0) } : nil,
                                  modified: values.contentModificationDate)
        }.sorted {
            if ($0.kind == .folder) != ($1.kind == .folder) { return $0.kind == .folder }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.lexicographicallyPrecedes($1.id) : order == .orderedAscending
        }
    }
}

struct LocalSFTPEntry: Identifiable, Sendable {
    let url: URL
    let name: String
    let kind: RemoteEntry.Kind
    let size: UInt64?
    let modified: Date?
    var id: [UInt8] { Array(name.utf8) }
    var isTransferable: Bool { kind == .file && RemoteEntry.isSafeName(name) }
}
