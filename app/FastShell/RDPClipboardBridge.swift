import AppKit
import FastShellCore

/// Bridges the remote clipboard only after an explicit gesture and while its scope permits it.
@MainActor
final class RDPClipboardBridge {
    enum Status: Equatable {
        case idle, sending, receiving, sent, received, unavailable, invalid, rejected, timeout, changed

        var busy: Bool { self == .sending || self == .receiving }
        var caption: LocalizedStringResource {
            switch self {
            case .idle: "支持在此远程桌面中直接复制和粘贴纯文本及普通文件"
            case .sending: "正在共享 Mac 剪贴板…"
            case .receiving: "正在读取 Windows 剪贴板…"
            case .sent: "已共享 Mac 剪贴板"
            case .received: "已写入 Mac 剪贴板，可以在本机粘贴"
            case .unavailable: "没有可共享的纯文本或文件，或服务器未启用剪贴板重定向"
            case .invalid: "仅支持纯文本和普通文件（最多 16 个，合计 64 MiB），不支持文件夹或链接"
            case .rejected: "远程剪贴板已更改，或文件未通过校验。请重新复制后重试。"
            case .timeout: "等待远程剪贴板超时"
            case .changed: "Mac 剪贴板已更改，未覆盖新的内容"
            }
        }

        var icon: String {
            switch self {
            case .idle: "clipboard"
            case .sending, .receiving: "arrow.left.arrow.right"
            case .sent, .received: "checkmark.circle"
            default: "exclamationmark.circle"
            }
        }
    }

    private let pasteboard: NSPasteboard
    private let currentHandle: () -> RDPHandle?
    private let sendShortcut: (UInt16) -> Void
    private let statusChanged: (Status) -> Void
    private var status: Status = .idle {
        didSet { statusChanged(status) }
    }
    private struct CopyIntent {
        let revision: UInt64
        let change: Int
        let deadline: TimeInterval
        let keyboard: Bool
        let serial: UInt64
    }
    private enum ClipboardOperation {
        case send(change: Int)
        case receive(CopyIntent)
    }
    private static var copySerial: UInt64 = 0
    private var clipboardScope: RDPClipboardScope = .revoked
    private var clipboardIntent: CopyIntent?
    private var clipboardOperation: ClipboardOperation?
    private var windowsClipboardChange: Int?

    init(pasteboard: NSPasteboard, currentHandle: @escaping () -> RDPHandle?,
         sendShortcut: @escaping (UInt16) -> Void, statusChanged: @escaping (Status) -> Void) {
        self.pasteboard = pasteboard
        self.currentHandle = currentHandle
        self.sendShortcut = sendShortcut
        self.statusChanged = statusChanged
    }

    func reset() {
        revoke()
        status = .idle
        windowsClipboardChange = nil
    }

    func revoke() { setScope(.revoked) }

    func updateScope(_ scope: RDPClipboardScope, handle: RDPHandle, canBridge: () -> Bool) {
        switch scope {
        case .foreground:
            if canBridge() { setScope(.foreground) }
        case .revoked:
            setScope(.revoked)
        case .background:
            if clipboardScope == .foreground { poll(handle, canBridge: canBridge) }
            // A keyboard copy may announce just after switching to a Mac app. Never
            // carry speculative mouse intent or a local offer into the background.
            if clipboardIntent?.keyboard != true { clipboardIntent = nil }
            if case .receive = clipboardOperation {
                setScope(.background)
            } else if clipboardIntent != nil {
                setScope(.background)
            } else {
                setScope(.revoked)
            }
        }
    }

    private func setScope(_ scope: RDPClipboardScope) {
        if scope != .foreground, case .send = clipboardOperation {
            clipboardOperation = nil
        }
        if scope == .revoked {
            clipboardIntent = nil
            clipboardOperation = nil
        }
        guard clipboardScope != scope else { return }
        clipboardScope = scope
        guard let handle = currentHandle() else { return }
        if scope == .background {
            fs_rdp_clipboard_suspend(handle.pointer)
        } else {
            fs_rdp_clipboard_focus(handle.pointer, scope == .foreground)
        }
    }

    func perform(_ action: RDPClipboardAction, handle: RDPHandle, canBridge: () -> Bool) {
        setScope(.foreground)
        switch action {
        case .copyInWindows:
            armWindowsCopy(handle, keyboard: true)
            sendShortcut(6)
        case .observeCopy: armWindowsCopy(handle, keyboard: true)
        case .observeClick: armWindowsCopy(handle, keyboard: false)
        case .pasteInWindows: pasteInWindows(handle, canBridge: canBridge)
        }
    }

    private func armWindowsCopy(_ handle: RDPHandle, keyboard: Bool) {
        guard fs_rdp_clipboard_capabilities(handle.pointer) != 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let revision = fs_rdp_clipboard_revision(handle.pointer)
        if !keyboard, let previous = clipboardIntent, previous.deadline > now,
           (previous.keyboard || previous.revision != revision) { return }
        Self.copySerial &+= 1
        clipboardIntent = CopyIntent(revision: revision, change: pasteboard.changeCount,
                                     deadline: now + (keyboard ? 1.5 : 0.75), keyboard: keyboard, serial: Self.copySerial)
    }

    private func pasteInWindows(_ handle: RDPHandle, canBridge: () -> Bool) {
        poll(handle, canBridge: canBridge)
        let change = pasteboard.changeCount
        let copy = clipboardIntent
        let fetching: Bool
        if case .receive(let intent) = clipboardOperation { fetching = intent.change == change }
        else { fetching = false }
        // If Windows was the source, paste there directly instead of offering its
        // data back to it, even if the user's copy is still being fetched.
        let waitingForCopy = copy.map {
            $0.keyboard && $0.change == change && $0.deadline > ProcessInfo.processInfo.systemUptime
        } ?? false
        if windowsClipboardChange == change || fetching || waitingForCopy {
            sendShortcut(5)
            return
        }
        guard clipboardOperation == nil else { return }
        clipboardIntent = nil
        let capabilities = fs_rdp_clipboard_capabilities(handle.pointer)
        guard capabilities & UInt8(FS_RDP_CLIP_TEXT) != 0 else { sendShortcut(5); return }
        let items = pasteboard.pasteboardItems ?? []
        let fileItems = items.filter { $0.types.contains(.fileURL) }
        let sent: Bool
        if !fileItems.isEmpty {
            guard capabilities & UInt8(FS_RDP_CLIP_FILES) != 0 else { status = .unavailable; return }
            guard fileItems.count <= Int(FS_RDP_CLIP_MAX_FILES) else { status = .invalid; return }
            let paths = fileItems.compactMap { item -> UnsafeMutablePointer<CChar>? in
                guard let value = item.string(forType: .fileURL), let url = URL(string: value), url.isFileURL,
                      url.host == nil || url.host == "" || url.host == "localhost" else { return nil }
                return url.withUnsafeFileSystemRepresentation { address in address.flatMap { strdup($0) } }
            }
            defer { for path in paths { free(path) } }
            guard paths.count == fileItems.count, pasteboard.changeCount == change else { status = .invalid; return }
            let input: [UnsafePointer<CChar>?] = paths.map { UnsafePointer($0) }
            sent = input.withUnsafeBufferPointer { fs_rdp_clipboard_send_files(handle.pointer, $0.baseAddress, $0.count, true) }
        } else if let value = pasteboard.string(forType: .string) {
            guard !value.utf8.contains(0), value.utf8.count <= Int(FS_RDP_CLIP_MAX_TEXT), pasteboard.changeCount == change
            else { status = .invalid; return }
            sent = Array(value.utf8).withUnsafeBufferPointer {
                fs_rdp_clipboard_send_text(handle.pointer, $0.baseAddress, $0.count, true)
            }
        } else {
            // Windows still supports pasting its own content when the Mac has
            // nothing compatible (e.g. an image kept entirely on the remote).
            sendShortcut(5)
            return
        }
        status = sent ? .sending : .unavailable
        if sent { clipboardOperation = .send(change: change) }
    }

    func poll(_ handle: RDPHandle, canBridge: () -> Bool) {
        pollResult(handle, canBridge: canBridge)
        if let intent = clipboardIntent {
            let now = ProcessInfo.processInfo.systemUptime
            if intent.serial != Self.copySerial || now >= intent.deadline || pasteboard.changeCount != intent.change {
                clipboardIntent = nil
            } else if clipboardScope != .revoked && clipboardOperation == nil {
                let revision = fs_rdp_clipboard_revision(handle.pointer)
                if revision != intent.revision, revision != 0,
                   fs_rdp_clipboard_receive_revision(handle.pointer, revision) {
                    windowsClipboardChange = intent.change
                    clipboardIntent = nil
                    clipboardOperation = .receive(intent)
                    status = .receiving
                }
            }
        }
        if clipboardScope == .background && clipboardIntent == nil && clipboardOperation == nil {
            setScope(.revoked)
        }
        if clipboardOperation == nil && status.busy { status = .idle }
    }

    private func pollResult(_ handle: RDPHandle, canBridge: () -> Bool) {
        guard clipboardScope != .revoked else { return }
        var kind: UInt8 = 0
        var count = 0
        guard let lease = fs_rdp_clipboard_take(handle.pointer, &kind, &count) else { return }
        var release = true
        defer { if release { fs_rdp_clipboard_release(lease) } }
        let operation = clipboardOperation
        clipboardOperation = nil
        switch Int32(kind) {
        case FS_RDP_CLIP_SENT:
            status = .sent
        case FS_RDP_CLIP_PASTE:
            guard case .send(let change) = operation, pasteboard.changeCount == change,
                  clipboardScope == .foreground, canBridge() else { status = .changed; return }
            sendShortcut(5)
            status = .sent
        case FS_RDP_CLIP_RECEIVED_TEXT:
            guard case .receive(let intent) = operation, intent.serial == Self.copySerial,
                  pasteboard.changeCount == intent.change else { status = .changed; return }
            guard let bytes = fs_rdp_clipboard_text(lease), let text = String(validatingCString: bytes)
            else { status = .rejected; return }
            pasteboard.prepareForNewContents(with: .currentHostOnly)
            if pasteboard.setString(text, forType: .string) {
                windowsClipboardChange = pasteboard.changeCount
                status = .received
            } else { status = .rejected }
        case FS_RDP_CLIP_RECEIVED_FILES:
            guard case .receive(let intent) = operation, intent.serial == Self.copySerial,
                  pasteboard.changeCount == intent.change else { status = .changed; return }
            guard (1...Int(FS_RDP_CLIP_MAX_FILES)).contains(count) else { status = .rejected; return }
            let urls = (0..<count).compactMap { index in
                fs_rdp_clipboard_path(lease, index).map {
                    URL(fileURLWithFileSystemRepresentation: $0, isDirectory: false, relativeTo: nil) as NSURL
                }
            }
            guard urls.count == count else { status = .rejected; return }
            pasteboard.prepareForNewContents(with: .currentHostOnly)
            if pasteboard.writeObjects(urls) {
                windowsClipboardChange = pasteboard.changeCount
                RDPClipboardFiles.shared.hold(lease, on: pasteboard)
                release = false
                status = .received
            } else {
                status = .rejected
            }
        case FS_RDP_CLIP_TIMEOUT: status = .timeout
        case FS_RDP_CLIP_INVALID: status = .invalid
        case FS_RDP_CLIP_REJECTED: status = .rejected
        default: status = .unavailable
        }
    }
}

// A published Finder file URL must remain valid even if its RDP session closes.
// Retain only the batch currently on the Mac pasteboard; never poll its contents.
@MainActor
private final class RDPClipboardFiles: NSObject {
    static let shared = RDPClipboardFiles()
    private var lease: OpaquePointer?
    private var board: NSPasteboard?
    private var changeCount = 0
    private var timer: Timer?

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(clear),
                                               name: NSApplication.willTerminateNotification, object: NSApp)
    }

    func hold(_ lease: OpaquePointer, on board: NSPasteboard) {
        clear()
        self.lease = lease
        self.board = board
        changeCount = board.changeCount
        timer = Timer.scheduledTimer(timeInterval: 2, target: self, selector: #selector(check), userInfo: nil, repeats: true)
    }

    @objc private func check() {
        if board?.changeCount != changeCount { clear() }
    }

    @objc private func clear() {
        timer?.invalidate()
        timer = nil
        if let lease { fs_rdp_clipboard_release(lease) }
        lease = nil
        board = nil
    }
}
