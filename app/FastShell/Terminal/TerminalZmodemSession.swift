import AppKit
import FastShellCore
import Foundation

/// Bridges the pure-Rust ZMODEM (`rz` / `sz`) stream detector and frame state machine
/// into `TerminalSurface`, enabling seamless file upload (`rz`) and download (`sz`)
/// across SSH, jump hosts, `sudo su -`, and `docker exec` PTYs without external binaries.
@MainActor
final class TerminalZmodemController {
    nonisolated(unsafe) private var detector: OpaquePointer?
    nonisolated(unsafe) private var session: OpaquePointer?
    private var awaitingFileDialog = false
    private var pendingChunksWhilePrompting: [[UInt8]] = []
    private var activeDirection: Int32 = FS_ZMODEM_NONE
    private var lastProgressNoticeAt: ContinuousClock.Instant = .now - .seconds(5)

    var onSendBytes: (([UInt8]) -> Void)?
    var onNotice: ((String?) -> Void)?
    var onBookmark: ((String) -> Void)?
    weak var hostView: NSView?

    init() {
        detector = fs_zmodem_detector_create()
    }

    deinit {
        if let session {
            fs_zmodem_session_destroy(session)
        }
        if let detector {
            fs_zmodem_detector_destroy(detector)
        }
    }

    var isTransferringOrPrompting: Bool {
        session != nil || awaitingFileDialog
    }

    /// Processes incoming PTY bytes. Returns the slice of terminal bytes that should still be
    /// rendered by `SwiftTerm` (empty while a ZMODEM frame transfer is actively consuming binary packets).
    func processIncoming(_ bytes: [UInt8]) -> [UInt8] {
        guard !bytes.isEmpty else { return [] }

        if awaitingFileDialog {
            // Buffer bounded incoming retransmit headers while the user chooses files/folder.
            if pendingChunksWhilePrompting.reduce(0, { $0 + $1.count }) < 64 * 1024 {
                pendingChunksWhilePrompting.append(bytes)
            }
            return []
        }

        if let activeSession = session {
            feedSession(activeSession, bytes: bytes)
            return []
        }

        guard let detector else { return bytes }
        var zf0: UInt8 = 0
        var prefixLen: Int = 0
        let detected = bytes.withUnsafeBufferPointer { ptr in
            fs_zmodem_detector_feed(detector, ptr.baseAddress, ptr.count, &zf0, &prefixLen)
        }

        guard detected == FS_ZMODEM_DOWNLOAD || detected == FS_ZMODEM_UPLOAD else {
            return bytes
        }

        let safePrefix = min(max(0, prefixLen), bytes.count)
        let printablePrefix = safePrefix > 0 ? Array(bytes.prefix(safePrefix)) : []
        presentTransferDialog(direction: detected, receiverFlagsZf0: zf0)
        return printablePrefix
    }

    func cancelActiveTransfer() {
        if let activeSession = session {
            fs_zmodem_session_destroy(activeSession)
            session = nil
        }
        if let detector {
            fs_zmodem_detector_reset(detector)
        }
        awaitingFileDialog = false
        pendingChunksWhilePrompting.removeAll()
        activeDirection = FS_ZMODEM_NONE
        sendAbortSequence()
        onNotice?(nil)
    }

    private func presentTransferDialog(direction: Int32, receiverFlagsZf0: UInt8) {
        awaitingFileDialog = true
        activeDirection = direction
        pendingChunksWhilePrompting.removeAll()

        let panel = NSOpenPanel()
        panel.resolvesAliases = true
        if direction == FS_ZMODEM_DOWNLOAD {
            panel.title = WorkbenchLocalization.string("Zmodem 下载 (sz) — 选择保存目录")
            panel.message = WorkbenchLocalization.string("检测到远端发起 Zmodem (sz) 文件发送，请选择本机保存文件夹：")
            panel.prompt = WorkbenchLocalization.string("保存到此文件夹")
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
        } else {
            panel.title = WorkbenchLocalization.string("Zmodem 上传 (rz) — 选择要发送的文件")
            panel.message = WorkbenchLocalization.string("检测到远端等待 Zmodem (rz) 接收文件，请选择一个或多个本机文件：")
            panel.prompt = WorkbenchLocalization.string("发送文件")
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = true
        }

        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.awaitingFileDialog = false
                let buffered = self.pendingChunksWhilePrompting
                self.pendingChunksWhilePrompting.removeAll()

                guard response == .OK, !panel.urls.isEmpty else {
                    self.activeDirection = FS_ZMODEM_NONE
                    if let det = self.detector { fs_zmodem_detector_reset(det) }
                    self.sendAbortSequence()
                    self.onBookmark?(WorkbenchLocalization.string("已取消 Zmodem 文件传输"))
                    return
                }

                if direction == FS_ZMODEM_DOWNLOAD, let folderURL = panel.urls.first {
                    self.startReceiveSession(folderURL: folderURL, bufferedChunks: buffered)
                } else if direction == FS_ZMODEM_UPLOAD {
                    self.startSendSession(fileURLs: panel.urls, receiverFlagsZf0: receiverFlagsZf0, bufferedChunks: buffered)
                }
            }
        }

        if let window = hostView?.window, window.attachedSheet == nil {
            panel.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            let response = panel.runModal()
            handleResponse(response)
        }
    }

    private func startReceiveSession(folderURL: URL, bufferedChunks: [[UInt8]]) {
        var newSession: OpaquePointer?
        let dirBytes = Array(folderURL.path.utf8)
        let rc = dirBytes.withUnsafeBufferPointer { ptr in
            fs_zmodem_start_receive(ptr.baseAddress, ptr.count, 0, &newSession)
        }
        guard rc == FS_OK, let newSession else {
            sendAbortSequence()
            onNotice?(WorkbenchLocalization.string("无法在所选目录启动 Zmodem 接收会话。"))
            return
        }
        session = newSession
        onBookmark?(WorkbenchLocalization.string("Zmodem 开始接收文件至 \(folderURL.lastPathComponent)…"))
        flushOutgoing(newSession)
        for chunk in bufferedChunks where session != nil {
            feedSession(newSession, bytes: chunk)
        }
    }

    private func startSendSession(fileURLs: [URL], receiverFlagsZf0: UInt8, bufferedChunks: [[UInt8]]) {
        let joinedPaths = fileURLs.map(\.path).joined(separator: "\n")
        var newSession: OpaquePointer?
        let pathBytes = Array(joinedPaths.utf8)
        let rc = pathBytes.withUnsafeBufferPointer { ptr in
            fs_zmodem_start_send(ptr.baseAddress, ptr.count, receiverFlagsZf0, &newSession)
        }
        guard rc == FS_OK, let newSession else {
            sendAbortSequence()
            onNotice?(WorkbenchLocalization.string("无法读取所选本机文件以启动 Zmodem 上传。"))
            return
        }
        session = newSession
        let names = fileURLs.map(\.lastPathComponent).joined(separator: ", ")
        onBookmark?(WorkbenchLocalization.string("Zmodem 开始上传：\(names)…"))
        flushOutgoing(newSession)
        for chunk in bufferedChunks where session != nil {
            feedSession(newSession, bytes: chunk)
        }
    }

    private func feedSession(_ activeSession: OpaquePointer, bytes: [UInt8]) {
        var status: Int32 = FS_ZMODEM_STATUS_RUNNING
        let rc = bytes.withUnsafeBufferPointer { ptr in
            fs_zmodem_session_feed(activeSession, ptr.baseAddress, ptr.count, &status)
        }
        flushOutgoing(activeSession)
        guard rc == FS_OK else {
            finishSession(status: FS_ZMODEM_STATUS_FAILED)
            return
        }
        if status == FS_ZMODEM_STATUS_RUNNING {
            reportProgressIfNeeded(activeSession)
        } else {
            finishSession(status: status)
        }
    }

    private func flushOutgoing(_ activeSession: OpaquePointer) {
        var needed: Int = 0
        let probe = fs_zmodem_session_take_outgoing(activeSession, nil, 0, &needed)
        guard needed > 0, (probe == FS_LIMIT || probe == FS_OK) else { return }
        var buffer = [UInt8](repeating: 0, count: needed)
        var copied: Int = 0
        let status = buffer.withUnsafeMutableBufferPointer { ptr in
            fs_zmodem_session_take_outgoing(activeSession, ptr.baseAddress, ptr.count, &copied)
        }
        if status == FS_OK, copied > 0 {
            onSendBytes?(Array(buffer.prefix(copied)))
        }
    }

    private func reportProgressIfNeeded(_ activeSession: OpaquePointer) {
        let now = ContinuousClock.now
        guard lastProgressNoticeAt.duration(to: now) >= .milliseconds(180) else { return }
        lastProgressNoticeAt = now

        var prog = FS_ZmodemProgress()
        var nameBuf = [UInt8](repeating: 0, count: 256)
        var nameLen: Int = 0
        let rc = nameBuf.withUnsafeMutableBufferPointer { ptr in
            fs_zmodem_session_progress(activeSession, &prog, ptr.baseAddress, ptr.count, &nameLen)
        }
        guard rc == FS_OK else { return }
        let fileName = String(decoding: nameBuf.prefix(nameLen), as: UTF8.self)
        let action = activeDirection == FS_ZMODEM_DOWNLOAD
            ? WorkbenchLocalization.string("Zmodem 下载中")
            : WorkbenchLocalization.string("Zmodem 上传中")
        let byteStr = ByteCountFormatter.string(fromByteCount: Int64(prog.file_bytes_done), countStyle: .file)
        if prog.file_bytes_total > 0 {
            let totalStr = ByteCountFormatter.string(fromByteCount: Int64(prog.file_bytes_total), countStyle: .file)
            let pct = Int((Double(prog.file_bytes_done) / Double(prog.file_bytes_total) * 100).rounded())
            onNotice?("\(action)：\(fileName) (\(byteStr) / \(totalStr), \(min(100, pct))%)")
        } else {
            onNotice?("\(action)：\(fileName) (\(byteStr))")
        }
    }

    private func finishSession(status: Int32) {
        var prog = FS_ZmodemProgress()
        var nameBuf = [UInt8](repeating: 0, count: 256)
        var nameLen: Int = 0
        if let activeSession = session {
            _ = nameBuf.withUnsafeMutableBufferPointer { ptr in
                fs_zmodem_session_progress(activeSession, &prog, ptr.baseAddress, ptr.count, &nameLen)
            }
            fs_zmodem_session_destroy(activeSession)
        }
        session = nil
        if let detector {
            fs_zmodem_detector_reset(detector)
        }
        let dirLabel = activeDirection == FS_ZMODEM_DOWNLOAD
            ? WorkbenchLocalization.string("下载")
            : WorkbenchLocalization.string("上传")
        activeDirection = FS_ZMODEM_NONE
        onNotice?(nil)

        let lastFile = String(decoding: nameBuf.prefix(nameLen), as: UTF8.self)
        switch status {
        case FS_ZMODEM_STATUS_COMPLETED:
            let count = max(1, prog.files_completed)
            let summary = lastFile.isEmpty ? "\(count) 个文件" : "\(lastFile)（共 \(count) 个文件）"
            onBookmark?(WorkbenchLocalization.string("Zmodem \(dirLabel)完成：\(summary)"))
        case FS_ZMODEM_STATUS_ABORTED:
            onBookmark?(WorkbenchLocalization.string("Zmodem \(dirLabel)已中止"))
        default:
            onBookmark?(WorkbenchLocalization.string("Zmodem \(dirLabel)失败"))
        }
    }

    private func sendAbortSequence() {
        var buf = [UInt8](repeating: 0, count: 32)
        var len: Int = 0
        let rc = buf.withUnsafeMutableBufferPointer { ptr in
            fs_zmodem_abort_sequence(ptr.baseAddress, ptr.count, &len)
        }
        if rc == FS_OK, len > 0 {
            onSendBytes?(Array(buf.prefix(len)))
        }
    }
}
