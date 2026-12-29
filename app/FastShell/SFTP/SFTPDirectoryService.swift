import Darwin
import Foundation

/// Directory operations are independent of a panel's selection, dialogs and transfer queue.
/// The host adapts these requests to its SSH bridge; callers never choose native operation IDs.
@MainActor struct SFTPDirectoryService {
    enum Listing {
        case directory(path: String)
        case continuation(cursor: String)
    }

    enum Mutation: Sendable {
        case createDirectory(path: String)
        case rename(from: String, to: String)
        case copy(from: String, to: String)
        case remove(path: String)
        case chmod(path: String, modeOctal: String)
    }

    typealias Progress = @MainActor (SSHTransferProgress) -> Void

    let readBytes: @MainActor (Listing) async throws -> [UInt8]
    let applyMutation: @MainActor (Mutation, Progress?) async throws -> Void

    func page(_ request: Listing) async throws -> RemoteDirectory {
        let bytes = try await readBytes(request)
        try Task.checkCancellation()
        return try RemoteDirectory(bytes)
    }

    func mutate(_ request: Mutation, progress: Progress? = nil) async throws {
        try await applyMutation(request, progress)
    }
}

/// A folder is one queue job. Discover it before creating the destination, then
/// publish its files individually. A failed or cancelled job never rolls back files.
@MainActor enum SFTPDirectoryTransfer {
    typealias CopyFile = @MainActor (String, Int32, @escaping TransferQueue.Report) async throws -> Void
    typealias ConflictResolver = @MainActor (SFTPDownload.Conflict) async throws -> SFTPDownload.Decision

    private struct Node: Sendable {
        let name: String
        let remotePath: String
        let children: [Node]? // nil denotes a regular file
    }

    private struct Budget: Sendable {
        static let maxDepth = 64
        static let maxEntries = 200_000
        static let maxPages = 16_384
        var remainingEntries = maxEntries // including the root
        var remainingPages = maxPages
        let deadline = ContinuousClock.now + .seconds(600)

        func check() throws {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw TransferIssue(WorkbenchLocalization.string("扫描文件夹超时（600 秒）。")) }
        }

        mutating func entry(at depth: Int) throws {
            try check()
            guard depth <= Self.maxDepth, remainingEntries > 0 else {
                throw TransferIssue(WorkbenchLocalization.string("文件夹传输最多支持 \(Self.maxDepth) 层子条目、共 \(Self.maxEntries) 项（包括根文件夹）。"))
            }
            remainingEntries -= 1
        }

        mutating func page() throws {
            try check()
            guard remainingPages > 0 else { throw TransferIssue(WorkbenchLocalization.string("远端目录读取超出 \(Self.maxPages) 页上限。")) }
            remainingPages -= 1
        }
    }

    static func download(_ request: TransferRequest, service: SFTPDirectoryService,
                         onConflict: ConflictResolver, copy: CopyFile,
                         report: @escaping TransferQueue.Report) async throws -> URL {
        guard request.hasSafeRemotePath else { throw TransferIssue(WorkbenchLocalization.string("文件夹路径不能安全地用于下载。")) }
        var budget = Budget()
        try budget.entry(at: 0)
        let root = try await remoteTree(name: request.name, path: request.remotePath, depth: 0,
                                        budget: &budget, service: service)
        try budget.check()
        return try await withLocalDirectory(request.localURL) { parent in
            let name = try await createLocalRoot(request.name, in: parent, shownIn: request.localURL, onConflict: onConflict)
            let url = request.localURL.appendingPathComponent(name, isDirectory: true)
            let fd = try openLocalDirectory(name, in: parent)
            defer { _ = Darwin.close(fd) }
            let tally = Tally(report: report)
            try await downloadChildren(root, in: fd, shownIn: url, service: service, onConflict: onConflict, copy: copy, tally: tally)
            tally.finish()
            return url
        }
    }

    static func upload(_ request: TransferRequest, service: SFTPDirectoryService,
                       copy: CopyFile, report: @escaping TransferQueue.Report) async throws {
        guard request.hasSafeRemotePath, request.localURL.lastPathComponent.utf8.elementsEqual(request.name.utf8) else {
            throw TransferIssue(WorkbenchLocalization.string("文件夹路径不能安全地用于上传。"))
        }
        try await withLocalDirectory(request.localURL) { source in
            // POSIX enumeration can block on local volumes. Keep the source descriptor
            // open until discovery returns, including when the parent job is cancelled.
            let worker = Task.detached(priority: .userInitiated) {
                var budget = Budget()
                let tree = try localTree(name: request.name, path: request.remotePath, fd: source, depth: 0, budget: &budget)
                try budget.check()
                return tree
            }
            let root = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            try Task.checkCancellation()
            try await verifyRemoteParent(request.remoteDirectory, service: service)
            try await service.mutate(.createDirectory(path: root.remotePath))
            let tally = Tally(report: report)
            try await uploadChildren(root, in: source, service: service, copy: copy, tally: tally)
            if tally.skipped > 0 {
                throw TransferIssue(WorkbenchLocalization.string("文件夹未完整上传：已上传 \(tally.files)，同名跳过 \(tally.skipped) 个文件，未覆盖。"))
            }
            tally.finish()
        }
    }

    static func removeDirectoryRecursively(path: String, service: SFTPDirectoryService) async throws {
        guard SFTPPathSafety.isSafeAbsolutePath(path), path != "/" else {
            throw TransferIssue(WorkbenchLocalization.string("文件夹路径不能安全地用于删除。"))
        }
        var budget = Budget()
        try budget.entry(at: 0)
        try await removeTree(path: path, depth: 0, budget: &budget, service: service)
    }

    private static func removeTree(path: String, depth: Int, budget: inout Budget,
                                   service: SFTPDirectoryService) async throws {
        var request = SFTPDirectoryService.Listing.directory(path: path)
        var entries: [RemoteEntry] = []
        var names = Set<[UInt8]>()
        var cursors = Set<String>()
        while true {
            try budget.page()
            let page = try await checkedPage(request, path: path, service: service)
            for entry in page.entries {
                guard names.insert(entry.id).inserted else {
                    throw TransferIssue(WorkbenchLocalization.string("远端目录含重复条目。"))
                }
                try budget.entry(at: depth + 1)
                entries.append(entry)
            }
            guard let cursor = page.cursor else { break }
            guard cursors.insert(cursor).inserted else {
                throw TransferIssue(WorkbenchLocalization.string("远端目录分页未前进。"))
            }
            request = .continuation(cursor: cursor)
        }
        for entry in entries {
            try Task.checkCancellation()
            let child = try childPath(entry.name, in: path)
            if entry.kind == .folder {
                try await removeTree(path: child, depth: depth + 1, budget: &budget, service: service)
            } else {
                try await service.mutate(.remove(path: child))
            }
        }
        try await service.mutate(.remove(path: path))
    }

    private static func remoteTree(name: String, path: String, depth: Int, budget: inout Budget,
                                   service: SFTPDirectoryService) async throws -> Node {
        var request = SFTPDirectoryService.Listing.directory(path: path)
        var entries: [RemoteEntry] = []
        var names = Set<[UInt8]>()
        var cursors = Set<String>()
        while true {
            try budget.page()
            let page = try await checkedPage(request, path: path, service: service)
            for entry in page.entries {
                guard names.insert(entry.id).inserted else { throw TransferIssue(WorkbenchLocalization.string("远端目录含重复条目。")) }
                guard entry.kind.isTransferable else { throw unsupported(entry.name) }
                try budget.entry(at: depth + 1)
                entries.append(entry)
            }
            guard let cursor = page.cursor else { break }
            guard cursors.insert(cursor).inserted else { throw TransferIssue(WorkbenchLocalization.string("远端目录分页未前进。")) }
            request = .continuation(cursor: cursor)
        }
        var children: [Node] = []
        for entry in entries {
            let child = try childPath(entry.name, in: path)
            if entry.kind == .folder {
                children.append(try await remoteTree(name: entry.name, path: child, depth: depth + 1, budget: &budget, service: service))
            } else {
                children.append(Node(name: entry.name, remotePath: child, children: nil))
            }
        }
        return Node(name: name, remotePath: path, children: children)
    }

    private static func checkedPage(_ request: SFTPDirectoryService.Listing, path: String,
                                    service: SFTPDirectoryService) async throws -> RemoteDirectory {
        let page = try await service.page(request)
        guard page.path.utf8.elementsEqual(path.utf8) else {
            throw TransferIssue(WorkbenchLocalization.string("远端目录的实际路径已改变，不会跟随链接。"))
        }
        return page
    }

    private static func verifyRemoteParent(_ path: String, service: SFTPDirectoryService) async throws {
        // Recheck just before using a pathname, including after a download prompt.
        // SFTP v3 cannot pin remote ancestors or make this check-and-use atomic.
        _ = try await checkedPage(.directory(path: path), path: path, service: service)
    }

    private nonisolated static func localTree(name: String, path: String, fd: Int32, depth: Int, budget: inout Budget) throws -> Node {
        try budget.entry(at: depth)
        let scanFD = try openLocalDirectory(".", in: fd)
        guard let directory = Darwin.fdopendir(scanFD) else {
            _ = Darwin.close(scanFD)
            throw TransferIssue(WorkbenchLocalization.string("无法枚举本机文件夹。"))
        }
        defer { Darwin.closedir(directory) }
        var children: [Node] = []
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = Darwin.readdir(directory) else {
                guard errno == 0 else { throw TransferIssue(WorkbenchLocalization.string("无法完整读取本机文件夹。")) }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            let entryName = withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                String(bytes: bytes.prefix(length), encoding: .utf8)
            }
            guard let entryName else { throw TransferIssue(WorkbenchLocalization.string("本机文件夹包含非 UTF-8 名称。")) }
            if entryName == "." || entryName == ".." { continue }
            let child = try childPath(entryName, in: path)
            var info = stat()
            guard Darwin.fstatat(fd, entryName, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw TransferIssue(WorkbenchLocalization.string("无法检查本机条目：\(entryName)"))
            }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                let nested = try openLocalDirectory(entryName, in: fd)
                defer { _ = Darwin.close(nested) }
                children.append(try localTree(name: entryName, path: child, fd: nested, depth: depth + 1, budget: &budget))
            case S_IFREG:
                try budget.entry(at: depth + 1)
                children.append(Node(name: entryName, remotePath: child, children: nil))
            default: throw unsupported(entryName)
            }
        }
        return Node(name: name, remotePath: path, children: children.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) })
    }

    private static func downloadChildren(_ root: Node, in directory: Int32, shownIn url: URL, service: SFTPDirectoryService,
                                         onConflict: ConflictResolver, copy: CopyFile, tally: Tally) async throws {
        for child in root.children ?? [] {
            try Task.checkCancellation()
            if child.children != nil {
                // Never reuse a directory, including a case-folding collision on the local volume.
                guard try makeLocalDirectory(child.name, in: directory) else {
                    throw TransferIssue(WorkbenchLocalization.string("本机子目录已存在，未合并：\(child.name)"))
                }
                let fd = try openLocalDirectory(child.name, in: directory)
                defer { _ = Darwin.close(fd) }
                try await downloadChildren(child, in: fd, shownIn: url.appendingPathComponent(child.name, isDirectory: true),
                                           service: service, onConflict: onConflict, copy: copy, tally: tally)
            } else {
                try await SFTPDownload.save(named: child.name, in: directory, shownIn: url, onConflict: onConflict) { fd in
                    try await verifyRemoteParent(root.remotePath, service: service)
                    try await tally.copy(child.remotePath, fd: fd, using: copy)
                }
            }
        }
    }

    private static func uploadChildren(_ root: Node, in directory: Int32, service: SFTPDirectoryService,
                                       copy: CopyFile, tally: Tally) async throws {
        for child in root.children ?? [] {
            try Task.checkCancellation()
            try await verifyRemoteParent(root.remotePath, service: service)
            if child.children != nil {
                let fd = try openLocalDirectory(child.name, in: directory)
                defer { _ = Darwin.close(fd) }
                do { try await service.mutate(.createDirectory(path: child.remotePath)) }
                catch is SFTPDownload.Collision { throw TransferIssue(WorkbenchLocalization.string("远端子目录已存在，未合并：\(child.name)")) }
                try await uploadChildren(child, in: fd, service: service, copy: copy, tally: tally)
            } else {
                let fd = Darwin.openat(directory, child.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { throw TransferIssue(WorkbenchLocalization.string("无法打开本机普通文件：\(child.name)")) }
                defer { _ = Darwin.close(fd) }
                var info = stat()
                guard Darwin.fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw unsupported(child.name) }
                do { try await tally.copy(child.remotePath, fd: fd, using: copy) }
                catch is SFTPDownload.Collision { tally.skipped += 1 }
            }
        }
    }

    private nonisolated static func childPath(_ name: String, in parent: String) throws -> String {
        guard SFTPPathSafety.isSafeName(name) else { throw TransferIssue(WorkbenchLocalization.string("文件夹包含不安全的条目名称。")) }
        let path = RemoteDirectory.child(name, in: parent)
        guard path.utf8.count <= 4_096 else { throw TransferIssue(WorkbenchLocalization.string("文件夹内的远端路径超过 4096 字节。")) }
        return path
    }

    private nonisolated static func unsupported(_ name: String) -> TransferIssue {
        TransferIssue(WorkbenchLocalization.string("目录含链接或非普通条目：\(name)。仅支持普通文件和文件夹。"))
    }

    private static func withLocalDirectory<T>(_ url: URL, body: (Int32) async throws -> T) async throws -> T {
        guard url.isFileURL, SFTPPathSafety.isSafeAbsolutePath(url.path),
              url.host.map({ $0.isEmpty || $0.lowercased() == "localhost" }) != false else {
            throw TransferIssue(WorkbenchLocalization.string("请选择本机普通文件夹。"))
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { throw TransferIssue(WorkbenchLocalization.string("无法打开所选本机文件夹。请选择不经过符号链接的位置。")) }
        defer { _ = Darwin.close(fd) }
        return try await body(fd)
    }

    private nonisolated static func openLocalDirectory(_ name: String, in parent: Int32) throws -> Int32 {
        let fd = Darwin.openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw TransferIssue(WorkbenchLocalization.string("无法打开本机文件夹（不会跟随链接）：\(name)")) }
        return fd
    }

    private static func makeLocalDirectory(_ name: String, in parent: Int32) throws -> Bool {
        if Darwin.mkdirat(parent, name, mode_t(0o700)) == 0 { return true }
        if errno == EEXIST { return false }
        throw TransferIssue(WorkbenchLocalization.string("无法新建本机文件夹：\(name)"))
    }

    private static func createLocalRoot(_ name: String, in parent: Int32, shownIn url: URL,
                                        onConflict: ConflictResolver) async throws -> String {
        try Task.checkCancellation()
        if try makeLocalDirectory(name, in: parent) { return name }
        let choice = try await onConflict(.init(destination: url.appendingPathComponent(name, isDirectory: true),
                                                canOverwrite: false, isDirectory: true))
        try Task.checkCancellation()
        switch choice {
        case .cancel: throw CancellationError()
        case .overwrite: throw TransferIssue(WorkbenchLocalization.string("不会合并或覆盖已有文件夹。"))
        case .keepBoth:
            for index in 1...1_024 {
                if index.isMultiple(of: 64) { await Task.yield() }
                try Task.checkCancellation()
                let candidate = "\(name) (\(index))"
                if try makeLocalDirectory(candidate, in: parent) { return candidate }
            }
            throw TransferIssue(WorkbenchLocalization.string("无法为下载文件夹找到可用的名称。"))
        }
    }

    @MainActor private final class Tally {
        let report: TransferQueue.Report
        var copied: UInt64 = 0
        var files = 0
        var skipped = 0

        init(report: @escaping TransferQueue.Report) { self.report = report }

        func copy(_ path: String, fd: Int32, using copyFile: CopyFile) async throws {
            var latest: UInt64 = 0
            func adding(_ amount: UInt64) -> UInt64 {
                let (sum, overflow) = copied.addingReportingOverflow(amount)
                return overflow ? .max : sum
            }
            defer { copied = adding(latest) }
            try await copyFile(path, fd) { progress in
                latest = max(latest, progress.copied)
                self.report(.init(copied: adding(latest)))
            }
            files += 1
        }

        func finish() { report(.init(copied: copied, total: copied)) }
    }
}
