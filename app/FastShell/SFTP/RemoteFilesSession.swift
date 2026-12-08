import Foundation
import Observation
import SwiftUI

// Lives with the authenticated session instead of the selected SwiftUI view. A hidden
// panel's request still has one owner, and the next panel sees its cached directory and result.
@MainActor @Observable
final class RemoteFilesSession {
    var directory: RemoteDirectory?
    var selection = SFTPSelection()
    var clipboard: SFTPRemoteClipboard?
    var work: FileWork?
    var transferStatus: FileTransferStatus?
    var textStage: LocalizedStringResource?
    @ObservationIgnored var task: Task<Void, Never>?
    @ObservationIgnored private var connector: SFTPConnectorSession?
    var cancelling = false
    var reloading = false
    var needsRefresh = false
    var needsTransferRefresh = false
    var attemptedHome = false
    var lastListPath = ""
    var followsTerminal = false {
        didSet { if !followsTerminal { followedReport = nil } }
    }
    var followedReport: UInt64?
    var composeRequest: (token: UUID, path: DockerComposePath)?
    var located: (token: UUID, entry: [UInt8])?

    func locateComposeFile(_ file: DockerComposePath) {
        composeRequest = (UUID(), file)
    }

    func takeFollowDirectory(_ report: TerminalDirectoryReport?, idle: Bool, currentPath: String?) -> String? {
        guard followsTerminal, idle, let report, report.revision != followedReport,
              report.path.utf8.first == 47, RemoteEntry.isSafeText(report.path) else { return nil }
        followedReport = report.revision // Consume before listing, even if the server rejects the path.
        return currentPath?.utf8.elementsEqual(report.path.utf8) == true ? nil : report.path
    }

    var pageInterrupted = false
    var feedback: FileFeedback?
    let local = LocalSFTPBrowser()
    @ObservationIgnored let dragStore = SFTPDragStore()

    func transferSettled(_ job: TransferJob) {
        let request = job.request
        if request.kind == .directory, job.started != nil, directory?.cursor != nil {
            // The native Files lane retains one cursor; discovery may have retired the browser's.
            pageInterrupted = true
        }
        if request.direction == .download {
            if job.state == .completed || (request.kind == .directory && job.started != nil) {
                local.refreshIfShowing(request.localURL)
            }
        } else if job.started != nil, job.state != .skipped,
                  directory?.path.utf8.elementsEqual(request.remoteDirectory.utf8) == true {
            needsRefresh = true
            needsTransferRefresh = true
        }
    }

    func sdkDirectorySession(model: WorkspaceModel, session: UInt64) throws -> SFTPConnectorSession {
        if let connector { return connector }
        let connector = try model.openSFTPConnector(for: session)
        self.connector = connector
        return connector
    }

    func stop() {
        task?.cancel()
        connector?.close()
        connector = nil
        dragStore.clear()
        directory = nil
        clipboard = nil
        selection.clear()
        feedback = nil
        composeRequest = nil
        located = nil
    }
}

/// Ordinary selection never accumulates; entering or exiting batch mode starts empty.
struct SFTPSelection {
    private var single: [UInt8]?
    private var checked: Set<[UInt8]>?

    var isBatch: Bool { checked != nil }
    func contains(_ id: [UInt8]) -> Bool { checked?.contains(id) ?? (single == id) }

    mutating func select(_ id: [UInt8]) {
        if isBatch {
            if checked?.remove(id) == nil { checked?.insert(id) }
        } else { single = id }
    }

    mutating func startBatch() { single = nil; checked = [] }
    mutating func clearItems() { if isBatch { startBatch() } else { single = nil } }
    mutating func clear() { self = Self() }
}

/// Workspace-local path references, never terminal text or a system pasteboard payload.
struct SFTPRemoteClipboard {
    let session: UInt64
    let directory: String
    let names: [String]

    func canPaste(in destination: String, session: UInt64) -> Bool {
        self.session == session && !directory.utf8.elementsEqual(destination.utf8) && !names.isEmpty &&
            names.allSatisfy { name in
                RemoteEntry.isSafeName(name) &&
                    RemoteEntry.isSafeText(RemoteDirectory.child(name, in: directory)) &&
                    RemoteEntry.isSafeText(RemoteDirectory.child(name, in: destination))
            }
    }

    func pastes(in destination: String, session: UInt64) -> [RemoteFileBatch.Item]? {
        guard canPaste(in: destination, session: session) else { return nil }
        return names.map {
            RemoteFileBatch.Item(name: $0, path: RemoteDirectory.child($0, in: directory),
                                 destination: RemoteDirectory.child($0, in: destination))
        }
    }
}

struct RemoteFileBatch {
    struct Item {
        let name: String
        let path: String
        let destination: String?
    }
    let items: [Item]
    let isCopy: Bool
}

enum FileWork {
    case list(String), nextPage, mkdir(String), rename(String, String), remote(RemoteFileBatch)
    case editText(name: String, path: String)
    case locateCompose(DockerComposePath)

    var isListing: Bool { switch self { case .list, .nextPage, .locateCompose: true; default: false } }
    var isTextEdit: Bool { if case .editText = self { return true }; return false }
    var changesRemote: Bool {
        switch self { case .mkdir, .rename: true; default: false }
    }
    var transferDisplay: (LocalizedStringResource, Int)? {
        switch self {
        case let .remote(batch) where batch.isCopy: ("正在复制", batch.items.count)
        case .editText: ("正在下载文本", 1)
        default: nil
        }
    }
    var activity: LocalizedStringResource {
        switch self {
        case .list: "正在读取目录…"
        case .nextPage: "正在加载更多条目…"
        case .locateCompose: "正在定位 Compose 配置文件…"
        case .mkdir: "正在新建文件夹…"
        case .rename: "正在重命名文件…"
        case .editText: "正在读取文件开头，识别文本编码…"
        case let .remote(batch): batch.isCopy ? "正在复制文件…" : "正在删除文件…"
        }
    }
    var success: LocalizedStringResource? {
        switch self {
        case .list, .nextPage, .remote, .editText: nil
        case .locateCompose: "已在 SFTP 定位 Compose 配置文件。"
        case .mkdir: "文件夹已新建。"
        case .rename: "文件已重命名。"
        }
    }
}

struct FileTransferStatus {
    let index: Int
    let name: String
    var progress: SSHTransferProgress?

    var fraction: Double? {
        guard let progress, let total = progress.total, total > 0 else { return nil }
        if progress.copied == total { return 1 }
        return min(Double(1).nextDown, Double(progress.copied) / Double(total))
    }

    var percent: String? {
        guard let fraction else { return nil }
        // Do not round to 100% while bytes remain. A full bar still awaits the result event.
        let display = fraction == 1 ? 1 : min(fraction, 0.999)
        return display.formatted(.percent.precision(.fractionLength(0...1)))
    }

    var detail: String {
        guard let progress else { return WorkbenchLocalization.string("正在准备传输…") }
        let copied = Self.format(progress.copied)
        guard let total = progress.total else { return WorkbenchLocalization.string("已传输 \(copied) · 总大小未知") }
        if progress.copied == total { return WorkbenchLocalization.string("\(copied) / \(Self.format(total)) · 等待确认") }
        return "\(copied) / \(Self.format(total))"
    }

    static func format(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
}

enum SFTPTransferBatch {
    struct Outcome {
        var completed = 0
        var skipped = 0
        var failed = 0
        var cancelled = false
        var firstFailure: String?

        func summary(total: Int, isCopy: Bool) -> String {
            var parts = [WorkbenchLocalization.string(cancelled ? "已停止。" : isCopy ? "复制结束。" : "删除结束。"),
                         WorkbenchLocalization.string("完成 \(completed) / \(total) 项。")]
            if skipped > 0 { parts.append(WorkbenchLocalization.string("同名跳过 \(skipped) 项（未覆盖）。")) }
            if failed > 0 { parts.append(WorkbenchLocalization.string("失败 \(failed) 项。")) }
            if cancelled {
                parts.append(WorkbenchLocalization.string("未完成 \(total - completed - skipped - failed) 项。"))
            }
            if let firstFailure { parts.append(firstFailure) }
            return parts.joined(separator: " ")
        }
    }

    @MainActor
    static func run<T>(_ items: [T], name: (T) -> String, starting: (Int, T) -> Void,
                       transfer: @MainActor (T) async throws -> Void) async -> Outcome {
        var outcome = Outcome()
        for (index, item) in items.enumerated() {
            guard !Task.isCancelled else { break }
            starting(index, item)
            do {
                try await transfer(item)
                outcome.completed += 1
            } catch is CancellationError {
                outcome.cancelled = true
                break
            } catch is SFTPDownload.Collision {
                outcome.skipped += 1
            } catch let error as WorkspaceModel.ToolFailure where error.targetExists {
                outcome.skipped += 1
            } catch {
                guard !Task.isCancelled else { break }
                outcome.failed += 1
                if outcome.firstFailure == nil { outcome.firstFailure = WorkbenchLocalization.string("\(name(item))：\(error.localizedDescription)") }
            }
        }
        outcome.cancelled = outcome.cancelled || Task.isCancelled
        return outcome
    }
}

enum NameEdit: Identifiable {
    case mkdir, rename(RemoteEntry)
    var id: Int { entry == nil ? 0 : 1 }
    var entry: RemoteEntry? { if case let .rename(entry) = self { entry } else { nil } }
    var title: LocalizedStringResource { entry == nil ? "新建文件夹" : "重命名文件" }
}

struct FileFeedback {
    let message: String
    let color: Color
    init(_ message: String, color: Color) { self.message = message; self.color = color }
}
