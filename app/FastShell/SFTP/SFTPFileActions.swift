import AppKit
import Darwin
import FastShellCore
import Observation
import SwiftUI
import WorkbenchUI

extension RemoteFilesPanel {
    func acceptUploadDrop(_ providers: [NSItemProvider], inSheet: Bool) -> Bool {
        guard canSelectFiles, expanded == inSheet, let destination = directory, !providers.isEmpty else { return false }
        guard providers.count <= TransferQueue.capacity else {
            dropError(WorkbenchLocalization.string("一次最多选择 \(TransferQueue.capacity) 项，请分批传输。"))
            return false
        }
        let token = UUID()
        pendingDrop = token
        if inSheet, providers.count == 1, let provider = providers.first,
           provider.hasItemConformingToTypeIdentifier(SFTPDragStore.Kind.local.type) {
            readSelection(provider, kind: .local, token: token) { source in
                guard case let .local(folder, ids) = source, local.destination == folder else {
                    rejectDrop(token, WorkbenchLocalization.string("本机目录已改变，请重新拖放。"))
                    return
                }
                let wanted = Set(ids)
                let files = local.entries.filter { $0.kind.isTransferable && wanted.contains($0.id) }
                guard files.count == ids.count else {
                    rejectDrop(token, WorkbenchLocalization.string("所选本机文件已改变，请重新拖放。"))
                    return
                }
                prepareUpload(files.map(\.url), to: destination, inSheet: inSheet, token: token)
            }
        } else {
            SFTPFileDrop.read(providers) { urls in
                guard let urls else {
                    rejectDrop(token, WorkbenchLocalization.string("无法读取拖入的本机文件。"))
                    return
                }
                prepareUpload(urls, to: destination, inSheet: inSheet, token: token)
            }
        }
        return true
    }

    func prepareSelectedUpload(_ urls: [URL], to destination: RemoteDirectory) {
        let token = UUID()
        pendingDrop = token
        prepareUpload(urls, to: destination, inSheet: expanded, token: token)
    }

    private func prepareUpload(_ urls: [URL], to destination: RemoteDirectory, inSheet: Bool, token: UUID) {
        guard pendingDrop == token else { return }
        guard !urls.isEmpty, urls.count <= TransferQueue.capacity else {
            rejectDrop(token, WorkbenchLocalization.string("一次最多选择 \(TransferQueue.capacity) 项，请分批传输。"))
            return
        }
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try SFTPFileDrop.transferSources(urls) }
            }.value
            guard pendingDrop == token else { return }
            guard canSelectFiles, expanded == inSheet, sameDirectory(as: destination.path) else {
                rejectDrop(token, WorkbenchLocalization.string("远端目录或会话已改变，请重新拖放。"))
                return
            }
            switch result {
            case let .success(sources):
                pendingDrop = nil
                enqueue(sources.map { request(.upload, $0.name, in: destination, url: $0.url, size: $0.size, kind: $0.kind) })
            case let .failure(error): rejectDrop(token, error.localizedDescription)
            }
        }
    }

    func acceptDownloadDrop(_ providers: [NSItemProvider]) -> Bool {
        guard expanded, canDownloadInExpanded, let directory, let folder = local.destination,
              providers.count == 1, let provider = providers.first,
              provider.hasItemConformingToTypeIdentifier(SFTPDragStore.Kind.remote.type) else { return false }
        let token = UUID()
        pendingDrop = token
        readSelection(provider, kind: .remote, token: token) { source in
            guard case let .remote(path, ids) = source, expanded, canDownloadInExpanded, local.destination == folder,
                  path.utf8.elementsEqual(directory.path.utf8), sameDirectory(as: path),
                  let current = self.directory else {
                rejectDrop(token, WorkbenchLocalization.string("目录或会话已改变，请重新拖放。"))
                return
            }
            let wanted = Set(ids)
            let files = current.entries.filter { $0.kind.isTransferable && wanted.contains($0.id) }
            guard files.count == ids.count else {
                rejectDrop(token, WorkbenchLocalization.string("所选远端文件已改变，请重新拖放。"))
                return
            }
            pendingDrop = nil
            download(files, from: current, into: folder)
        }
        return true
    }

    private func readSelection(_ provider: NSItemProvider, kind: SFTPDragStore.Kind, token: UUID,
                               resolved: @escaping @MainActor (SFTPDragStore.Source) -> Void) {
        provider.loadDataRepresentation(forTypeIdentifier: kind.type) { data, error in
            let bytes = error == nil ? data : nil
            Task { @MainActor in
                guard pendingDrop == token else { return }
                guard let bytes, let source = browser.dragStore.take(bytes, kind: kind) else {
                    rejectDrop(token, WorkbenchLocalization.string("拖放来源与当前会话不匹配，请重新拖放。"))
                    return
                }
                let ids: [[UInt8]]
                switch source { case let .local(_, files), let .remote(_, files): ids = files }
                guard !ids.isEmpty, ids.count <= TransferQueue.capacity else {
                    rejectDrop(token, WorkbenchLocalization.string("一次最多选择 \(TransferQueue.capacity) 项，请分批传输。"))
                    return
                }
                resolved(source)
            }
        }
    }

    private func sameDirectory(as path: String) -> Bool {
        directory?.path.utf8.elementsEqual(path.utf8) == true
    }

    func resetDrop() {
        pendingDrop = nil
        browser.dragStore.clear()
    }

    private func rejectDrop(_ token: UUID, _ message: String) {
        guard pendingDrop == token else { return }
        pendingDrop = nil
        dropError(message)
    }

    private func dropError(_ message: String) {
        feedback = FileFeedback(message, color: PanelPalette.warning)
    }

    func chooseUpload() {
        guard canSelectFiles, let directory, let host = window.value else { return }
        let panel = NSOpenPanel()
        panel.title = WorkbenchLocalization.string("上传文件或文件夹")
        panel.prompt = WorkbenchLocalization.string("上传")
        panel.message = WorkbenchLocalization.string("文件夹会递归上传；单文件遇到同名目标时可选择覆盖或保留两份。")
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        choose(panel, in: host) { urls in prepareSelectedUpload(urls, to: directory) }
    }

    func chooseDownload(_ entries: [RemoteEntry]) {
        guard canSelectFiles, !entries.isEmpty, let directory else { return }
        if expanded {
            if let folder = local.destination { download(entries, from: directory, into: folder) }
            return
        }
        guard let host = window.value else { return }
        let panel = NSOpenPanel()
        panel.title = WorkbenchLocalization.string(entries.count == 1 ? "下载 \(entries[0].name)" : "下载 \(entries.count) 项")
        panel.prompt = WorkbenchLocalization.string("下载到此处")
        panel.message = WorkbenchLocalization.string("选择本机保存位置。若有同名条目，将询问如何处理。")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.resolvesAliases = false
        panel.allowsMultipleSelection = false
        choose(panel, in: host) { urls in
            if let folder = urls.first { download(entries, from: directory, into: folder) }
        }
    }

    func download(_ entries: [RemoteEntry], from directory: RemoteDirectory, into folder: URL) {
        guard entries.allSatisfy({ $0.kind.isTransferable }) else { return }
        enqueue(entries.map { entry in
            request(.download, entry.name, in: directory, url: folder, size: entry.kind == .file ? entry.size : nil,
                    kind: entry.kind == .folder ? .directory : .file)
        })
    }

    private func request(_ direction: TransferRequest.Direction, _ name: String, in directory: RemoteDirectory,
                         url: URL, size: UInt64?, kind: TransferRequest.Kind) -> TransferRequest {
        TransferRequest(session: session, profileID: profileID, hostName: hostName, direction: direction,
                        name: name, remotePath: directory.child(name), remoteDirectory: directory.path,
                        localURL: url, sizeHint: size, kind: kind)
    }

    private func enqueue(_ requests: [TransferRequest]) {
        guard canSelectFiles, !requests.isEmpty else { return }
        guard requests.allSatisfy(\.hasSafeRemotePath) else {
            dropError(WorkbenchLocalization.string("远端路径过长或包含不安全的名称。"))
            return
        }
        do {
            try model.transfers.enqueue(requests) { [weak browser] job in browser?.transferSettled(job) }
            selection.clear()
            feedback = nil
            toasts?.show(.init(text: WorkbenchLocalization.string("已加入传输队列（\(requests.count) 项）"), icon: "arrow.up.arrow.down"))
        } catch { feedback = FileFeedback(error.localizedDescription, color: PanelPalette.error) }
    }

    func copyFiles(_ entries: [RemoteEntry]) {
        guard canMutate, let directory, !entries.isEmpty else { return }
        clipboard = SFTPRemoteClipboard(session: session, directory: directory.path, names: entries.map(\.name))
        toasts?.show(.copied(WorkbenchLocalization.string("已复制 \(entries.count) 个文件，可在远端目录粘贴")))
        feedback = nil
        if selection.isBatch { selection.clear() }
    }

    func pasteFiles(in target: String? = nil) {
        guard let path = target ?? directory?.path, canPaste(in: path), let clipboard = clipboardForSession,
              let items = clipboard.pastes(in: path, session: session) else { return }
        begin(.remote(RemoteFileBatch(items: items, isCopy: true)))
    }

    func copyPath(_ path: String) {
        guard available, Self.canBrowse(path) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setString(path, forType: .string) {
            toasts?.show(.copied(WorkbenchLocalization.string("已复制远端路径")))
        }
    }

    func confirmDelete(_ entries: [RemoteEntry]) {
        guard canMutate, let host = activeWindow, let directory, !entries.isEmpty else { return }
        let items = entries.map {
            RemoteFileBatch.Item(name: $0.name, path: directory.child($0.name), destination: nil, isDirectory: $0.kind == .folder)
        }
        guard items.allSatisfy({ RemoteEntry.isSafeText($0.path) }) else {
            feedback = FileFeedback(WorkbenchLocalization.string("文件路径超出长度上限。"), color: PanelPalette.error)
            return
        }
        let hasFolder = items.contains(where: \.isDirectory)
        let alert = NSAlert()
        alert.alertStyle = .warning
        if items.count == 1 {
            alert.messageText = WorkbenchLocalization.string(hasFolder ? "永久删除此远端文件夹？" : "永久删除此远端文件？")
        } else {
            alert.messageText = WorkbenchLocalization.string(hasFolder ? "永久删除 \(items.count) 个远端条目？" : "永久删除 \(items.count) 个远端文件？")
        }
        let target = items.count == 1 ? items[0].path : directory.path
        let detail = WorkbenchLocalization.string(hasFolder
            ? "将永久删除所选条目（包括文件夹内的所有子目录与文件），不会移入废纸篓，也无法撤销。"
            : "只删除选中的普通文件，不会移入废纸篓，也无法撤销。")
        alert.informativeText = "\(target)\n\n\(detail)"
        let delete = alert.addButton(withTitle: WorkbenchLocalization.string("删除"))
        delete.hasDestructiveAction = true
        // Return and Escape both choose the safe action.
        delete.keyEquivalent = ""
        let cancel = alert.addButton(withTitle: WorkbenchLocalization.string("取消"))
        cancel.keyEquivalent = "\u{1b}"
        alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
        deleteAlert = alert
        alert.beginSheetModal(for: host) { [weak alert] response in
            guard let alert, deleteAlert === alert else { return }
            deleteAlert = nil
            guard response == .alertFirstButtonReturn, canMutate,
                  self.directory?.path.utf8.elementsEqual(directory.path.utf8) == true else { return }
            begin(.remote(RemoteFileBatch(items: items, isCopy: false)))
        }
    }

    func choose(_ panel: NSOpenPanel, in host: NSWindow, picked: @escaping @MainActor ([URL]) -> Void) {
        chooser = panel
        panel.beginSheetModal(for: host) { [weak panel] response in
            guard let panel, chooser === panel else { return }
            chooser = nil
            guard available else { return }
            if response == .OK, !panel.urls.isEmpty { picked(panel.urls) }
            else { feedback = FileFeedback(WorkbenchLocalization.string("已取消选择本机位置。"), color: PanelPalette.muted) }
        }
    }
}
