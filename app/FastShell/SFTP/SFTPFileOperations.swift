import AppKit
import Darwin
import FastShellCore
import Observation
import SwiftUI
import WorkbenchUI

extension RemoteFilesPanel {
    private var remoteDirectoryService: SFTPConnectorSession {
        get throws { try browser.sdkDirectorySession(model: model, session: session) }
    }

    func reconcile() {
        if available {
            // Docker can reveal SFTP and queue a location in the same update.
            if browser.composeRequest != nil { locateComposeFile() }
            if case .locateCompose? = work {
                if browser.followsTerminal { browser.followedReport = terminalReport?.revision }
                return
            }
            if let path = browser.takeFollowDirectory(terminalReport, idle: fileIdle && pendingDrop == nil,
                                                      currentPath: directory?.path) {
                begin(.list(path))
            } else if fileIdle && !browser.attemptedHome {
                begin(.list(model.restoredDirectory(for: session) ?? ""))
            } else if fileIdle && browser.needsTransferRefresh, let directory {
                browser.needsTransferRefresh = false
                begin(.list(directory.path))
            }
            return
        }
        // Dismiss only this view's UI. Do not restart, cancel, or discard the session's
        // already-admitted work merely because another tab or window has focus.
        resetDrop()
        expanded = false
        if let chooser {
            self.chooser = nil
            chooser.cancel(nil)
        }
        edit = nil
        enteringPath = false
        if let deleteAlert {
            self.deleteAlert = nil
            deleteAlert.window.sheetParent?.endSheet(deleteAlert.window, returnCode: .cancel)
        }
    }

    func locateComposeFile() {
        guard let request = browser.composeRequest else { return }
        browser.composeRequest = nil
        guard fileIdle, pendingDrop == nil, !expanded else {
            feedback = FileFeedback(WorkbenchLocalization.string("SFTP 正忙，完成当前操作后可重新定位。"), color: PanelPalette.warning)
            return
        }
        guard Self.canBrowse(request.path.path), RemoteEntry.isSafeName(request.path.name) else {
            feedback = FileFeedback(WorkbenchLocalization.string("Compose 标记中的路径无法在 SFTP 安全浏览。"), color: PanelPalette.warning)
            return
        }
        begin(.locateCompose(request.path))
    }

    func cancelWork() {
        guard let task = browser.task, !cancelling else { return }
        browser.cancelling = true
        task.cancel()
    }

    func begin(_ operation: FileWork) {
        guard fileIdle else { return }
        browser.attemptedHome = true
        browser.work = operation
        feedback = nil
        let currentPath = directory?.path
        browser.task = Task {
            var changeConfirmed = false
            defer {
                browser.task = nil
                browser.work = nil
                browser.textStage = nil
                transferStatus = nil
                browser.reloading = false
                browser.cancelling = false
            }
            switch operation {
            case let .remote(batch):
                await performRemoteBatch(batch, remoteDirectory: currentPath)
                return
            default: break
            }
            do {
                try Task.checkCancellation()
                switch operation {
                case let .list(path):
                    try await load(path)
                case let .locateCompose(file):
                    try await selectComposeFile(file)
                case .nextPage:
                    try await loadNextPage()
                case let .mkdir(path):
                    try await remoteDirectoryService.performOperation(.init(.createDirectory(path: path)))
                case let .rename(source, dest):
                    try await remoteDirectoryService.performOperation(.init(.rename(from: source, to: dest)))
                case let .chmod(path, modeOctal):
                    try await remoteDirectoryService.performOperation(.init(.chmod(path: path, modeOctal: modeOctal)))
                case let .editText(name, path):
                    let fileSession = browser
                    try await SFTPTextEditor.open(in: model, session: session, host: hostName, path: path, name: name,
                                                  onStage: { fileSession.textStage = $0; fileSession.transferStatus = nil },
                                                  progress: { [weak fileSession] progress in
                        fileSession?.transferStatus = FileTransferStatus(index: 0, name: name, progress: progress)
                    }, onUpload: { [weak fileSession] in
                        fileSession?.needsTransferRefresh = true
                    })
                case .remote:
                    return // handled by the batch runners above
                }
                changeConfirmed = operation.changesRemote
                try Task.checkCancellation()
                if operation.changesRemote, let currentPath {
                    browser.needsRefresh = true
                    browser.reloading = true
                    try await load(currentPath)
                }
                feedback = operation.success.map { FileFeedback(WorkbenchLocalization.string($0), color: PanelPalette.good) }
            } catch {
                guard connected else { return }
                let cancelled = Task.isCancelled || error is CancellationError
                if case .nextPage = operation {
                    browser.pageInterrupted = true
                    feedback = FileFeedback(WorkbenchLocalization.string(cancelled
                        ? "已取消后续读取，保留已加载的目录。" : "无法继续读取，已保留部分列表。\(error.localizedDescription)"),
                                            color: PanelPalette.warning)
                    return
                }
                if operation.changesRemote {
                    browser.needsRefresh = true
                    selection.clear()
                }
                if changeConfirmed {
                    let reason = WorkbenchLocalization.string(cancelled ? "已取消刷新，请手动刷新目录。" : "刷新目录失败：\(error.localizedDescription)")
                    let success = WorkbenchLocalization.string(operation.success ?? "远端操作已完成。")
                    feedback = FileFeedback("\(success) \(reason)", color: PanelPalette.warning)
                } else if cancelled {
                    var message = WorkbenchLocalization.string("操作已取消。")
                    if operation.changesRemote { message += " " + WorkbenchLocalization.string("请刷新目录确认结果。") }
                    feedback = FileFeedback(message, color: PanelPalette.warning)
                } else {
                    var message: String
                    if case .locateCompose = operation {
                        message = WorkbenchLocalization.string("未能定位 Compose 配置文件：\((error as? PanelProblem)?.message ?? listingFailure(error))")
                    } else { message = operation.isListing ? listingFailure(error) : error.localizedDescription }
                    if operation.changesRemote { message += " " + WorkbenchLocalization.string("请刷新目录确认远端状态。") }
                    feedback = FileFeedback(message, color: PanelPalette.error)
                }
            }
        }
    }

    func load(_ path: String) async throws {
        browser.located = nil
        browser.lastListPath = path
        if directory?.cursor != nil { browser.pageInterrupted = true }
        let parsed = try await remoteDirectoryService.executeQuery(.directory(path: path))
        guard connected else { throw CancellationError() }
        if path.isEmpty { browser.remoteHomeDirectory = parsed.path }
        browser.directory = parsed
        model.rememberRemoteDirectory(parsed.path, for: session)
        browser.pageInterrupted = false
        selection.clear()
        browser.needsRefresh = false
        browser.needsTransferRefresh = false
    }

    private func selectComposeFile(_ file: DockerComposePath) async throws {
        try await load(file.directory)
        let id = Array(file.name.utf8)
        let deadline = ContinuousClock.now + .seconds(15)
        for page in 0..<8 {
            if let entry = directory?.entries.first(where: { $0.id == id }) {
                guard entry.kind == .file || entry.kind == .link else { throw PanelProblem(WorkbenchLocalization.string("标记路径不是可定位的文件。")) }
                if hidesHiddenFiles && entry.isHidden {
                    throw PanelProblem(WorkbenchLocalization.string("已找到该隐藏文件。请在 SFTP 显示选项中关闭隐藏，再重新定位。"))
                }
                selection.select(entry.id)
                browser.located = (UUID(), entry.id)
                return
            }
            guard let directory, directory.cursor != nil else { throw PanelProblem(WorkbenchLocalization.string("远端目录中找不到该文件。")) }
            guard page < 7, directory.allowsAnotherPage, ContinuousClock.now < deadline else { break }
            do { try await loadNextPage() }
            catch { browser.pageInterrupted = true; throw error }
        }
        throw PanelProblem(WorkbenchLocalization.string("目录较大，已保留已加载的条目。可继续加载以查找该文件。"))
    }

    private func loadNextPage() async throws {
        guard let current = directory, let cursor = current.cursor, current.allowsAnotherPage, !browser.pageInterrupted else { return }
        let page = try await remoteDirectoryService.executeQuery(.continuation(cursor: cursor))
        guard connected else { throw CancellationError() }
        browser.directory = try current.appending(page)
    }

    private func performRemoteBatch(_ batch: RemoteFileBatch, remoteDirectory: String?) async {
        let result = await SFTPTransferBatch.run(batch.items, name: { $0.name }, starting: { index, item in
            if batch.isCopy { transferStatus = FileTransferStatus(index: index, name: item.name) }
        }, transfer: { item in
            guard connected else { throw CancellationError() }
            if let dest = item.destination {
                try await remoteDirectoryService.performOperation(.init(.copy(from: item.path, to: dest)) { progress in
                    transferStatus?.progress = progress
                })
            } else if item.isDirectory {
                let session = try remoteDirectoryService
                try await SFTPDirectoryTransfer.removeDirectoryRecursively(path: item.path, service: session.directoryAccess)
            } else {
                try await remoteDirectoryService.performOperation(.init(.remove(path: item.path)))
            }
        })
        await finishBatch(result, total: batch.items.count, isCopy: batch.isCopy,
                          refresh: remoteDirectory, mayLeaveTemp: batch.isCopy)
        if batch.isCopy, available, !result.cancelled, !Task.isCancelled, result.completed == batch.items.count {
            toasts?.show(.pasted(WorkbenchLocalization.string("已粘贴 \(result.completed) 个文件")))
        }
    }

    private func finishBatch(_ result: SFTPTransferBatch.Outcome, total: Int, isCopy: Bool,
                             refresh remoteDirectory: String?, mayLeaveTemp: Bool) async {
        guard connected else { return }
        var message = result.summary(total: total, isCopy: isCopy)
        var color = result.failed > 0 ? PanelPalette.error : (result.cancelled || result.skipped > 0 ? PanelPalette.warning : PanelPalette.good)
        if let remoteDirectory {
            browser.needsRefresh = true
            selection.clear()
            if result.cancelled {
                message += " " + WorkbenchLocalization.string("请刷新目录确认远端结果。")
            } else {
                browser.reloading = true
                do { try await load(remoteDirectory) }
                catch {
                    message += " " + WorkbenchLocalization.string(Task.isCancelled
                        ? "已取消刷新，请手动刷新目录。" : "刷新目录失败：\(error.localizedDescription)")
                    if result.failed == 0 { color = PanelPalette.warning }
                }
                if result.failed > 0 { message += " " + WorkbenchLocalization.string("请核对远端结果。") }
            }
            if mayLeaveTemp && (result.cancelled || result.failed > 0) { message += " " + WorkbenchLocalization.string("服务器可能留有临时文件。") }
        }
        feedback = FileFeedback(message, color: color)
    }

    private func listingFailure(_ error: any Error) -> String {
        WorkbenchLocalization.string("读取目录失败：\(error.localizedDescription)")
    }
}
