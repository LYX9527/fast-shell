import AppKit
import Combine
import FastShellCore
import SwiftUI

// All FFI calls except destruction happen on the main actor. The handle is moved to the
// retirement queue only after being removed from the model, and never used by Swift again.
private struct RDPHandle: @unchecked Sendable {
    let pointer: OpaquePointer

    init?(profile: RDPProfile, password: String) {
        let value = profile.host.withCString { host in
            profile.user.withCString { user in
                profile.domain.withCString { domain in
                    password.withCString { password in
                        (profile.caPEM ?? "").withCString { ca in
                            func open(_ fingerprint: UnsafePointer<CChar>?) -> OpaquePointer? {
                                var options = FS_RDPOptions(host: host, port: profile.port, user: user,
                                                            domain: domain, password: password, ca_pem: ca,
                                                            trust_mode: UInt8(profile.trustMode.rawValue), fingerprint: fingerprint)
                                return fs_rdp_open(&options)
                            }
                            if let fingerprint = profile.fingerprint { return fingerprint.withCString { open($0) } }
                            return open(nil)
                        }
                    }
                }
            }
        }
        guard let value else { return nil }
        pointer = value
    }

    func pendingFingerprint() -> String? {
        var buffer = [CChar](repeating: 0, count: Int(FS_RDP_FINGERPRINT_LENGTH) + 1)
        return buffer.withUnsafeMutableBufferPointer { bytes in
            guard let address = bytes.baseAddress,
                  fs_rdp_pending_fingerprint(pointer, address, bytes.count) == 1 else { return nil }
            return String(cString: address)
        }
    }

    func confirmFingerprint(_ fingerprint: String) -> Bool {
        fingerprint.withCString { fs_rdp_confirm_fingerprint(pointer, $0) == 1 }
    }

    func stats() -> FS_RDPStats? {
        var result = FS_RDPStats()
        return fs_rdp_stats(pointer, &result) == 1 ? result : nil
    }

    func frame() -> CGImage? {
        var info = FS_RDPFrameInfo()
        guard let lease = fs_rdp_take_frame(pointer, &info) else { return nil }
        let width = Int(info.width), height = Int(info.height)
        guard let bytes = info.bytes, (1...1_920).contains(width), (1...1_080).contains(height),
              info.length == width * height * 4,
              let provider = CGDataProvider(dataInfo: UnsafeMutableRawPointer(lease), data: bytes,
                                            size: info.length, releaseData: { lease, _, _ in
                  if let lease { fs_rdp_frame_release(OpaquePointer(lease)) }
              }) else {
            fs_rdp_frame_release(lease)
            return nil
        }
        // RDP bitmap alpha is not display transparency. Paint opaque RGB regardless of padding.
        let bitmap = CGBitmapInfo.byteOrder32Big.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue))
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: bitmap, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

@MainActor
final class RDPWorkers {
    static let shared = RDPWorkers()
    private var idleWaiters: [@MainActor @Sendable () -> Void] = []
    private var pending = 0
    var hasPending: Bool { pending > 0 }

    fileprivate func retire(_ handle: RDPHandle, finished: @escaping @MainActor @Sendable () -> Void) {
        fs_rdp_cancel(handle.pointer)
        pending += 1
        DispatchQueue.global(qos: .userInitiated).async {
            fs_rdp_destroy(handle.pointer)
            Task { @MainActor in
                self.pending -= 1
                finished()
                if !self.hasPending {
                    let waiters = self.idleWaiters
                    self.idleWaiters.removeAll()
                    for waiter in waiters { waiter() }
                }
            }
        }
    }

    func whenIdle(_ finish: @escaping @MainActor @Sendable () -> Void) {
        if hasPending { idleWaiters.append(finish) }
        else { Task { @MainActor in finish() } }
    }
}

@MainActor
private final class RDPDetachedWindow: NSWindow {
    var exit: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .shift, .option])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if (flags == [.command, .control] && key == "f") || (flags == .command && key == "w") {
            if !event.isARepeat { exit?() }
            return true
        }
        return super.performKeyEquivalent(with: event)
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

@MainActor
final class RDPSessionModel: NSObject, ObservableObject, NSWindowDelegate {
    struct Stats: Equatable {
        let width: UInt16
        let height: UInt16
        var receiveRate: Int64?
        var sendRate: Int64?
        var framesPerSecond: Int?
    }

    enum Phase: Equatable {
        case ready, connecting, negotiating, verifying, authenticating, active
        case confirmCertificate, trustNotSaved, profileUnavailable, profileChanged, credentialUnavailable
        case disconnected, network, protocolError, certificate, authentication, timeout, invalidStart

        init(native: Int32) {
            switch native {
            case FS_RDP_CONNECTING: self = .connecting
            case FS_RDP_NEGOTIATING: self = .negotiating
            case FS_RDP_VERIFYING: self = .verifying
            case FS_RDP_CONFIRM_CERTIFICATE: self = .confirmCertificate
            case FS_RDP_AUTHENTICATING: self = .authenticating
            case FS_RDP_ACTIVE: self = .active
            case FS_RDP_DISCONNECTED: self = .disconnected
            case FS_RDP_NETWORK: self = .network
            case FS_RDP_CERTIFICATE: self = .certificate
            case FS_RDP_AUTHENTICATION: self = .authentication
            case FS_RDP_TIMEOUT: self = .timeout
            default: self = .protocolError
            }
        }

        var caption: String {
            switch self {
            case .ready: "准备连接远程桌面"
            case .connecting: "正在连接远程桌面"
            case .negotiating: "正在协商 RDP 安全协议"
            case .verifying: "正在验证服务器证书"
            case .authenticating: "正在进行网络级别身份验证 (NLA)"
            case .active: "远程桌面已连接"
            case .disconnected: "远程桌面已断开"
            case .network: "无法连接远程桌面，请检查网络、地址和端口"
            case .protocolError: "无法建立或继续 RDP 会话，请确认服务器支持 NLA"
            case .certificate: "无法验证服务器证书"
            case .confirmCertificate: "请核对服务器证书指纹"
            case .trustNotSaved: "未能保存证书信任，请重新连接"
            case .profileUnavailable: "无法读取已保存的远程桌面连接"
            case .profileChanged: "连接设置已更改，请确认地址后重新连接"
            case .credentialUnavailable: "无法读取已保存的密码，请重新输入"
            case .authentication: "NLA 身份验证失败，请检查用户、域和密码"
            case .timeout: "远程桌面连接超时"
            case .invalidStart: "无法启动会话，请检查配置和密码长度"
            }
        }

        var inProgress: Bool {
            switch self {
            case .connecting, .negotiating, .verifying, .authenticating: true
            default: false
            }
        }
    }

    @Published private(set) var profile: RDPProfile?
    @Published private(set) var phase: Phase = .ready
    @Published private(set) var isRetiring = false
    @Published private(set) var pendingFingerprint: String?
    @Published private(set) var isSavingTrust = false
    @Published private(set) var hasSavedPassword = false
    @Published private(set) var passwordSaveFailed = false
    @Published private(set) var stats: Stats?
    enum ClipboardStatus: Equatable {
        case idle, sending, receiving, sent, received, unavailable, invalid, rejected, timeout, changed

        var busy: Bool { self == .sending || self == .receiving }
        var caption: String {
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

    @Published private(set) var isFullScreen = false
    @Published private(set) var hasDesktopImage = false
    @Published private(set) var clipboardStatus: ClipboardStatus = .idle
    private var desktopImage: CGImage?
    private var displayedFrames: UInt64 = 0
    private let store: ProfileStore
    private var isVisible = false
    private var handle: RDPHandle?
    private var startup: Task<Void, Never>?
    private var poll: Task<Void, Never>?
    private var trustSave: Task<Void, Never>?
    private var pendingPassword: (profile: RDPProfile, value: String)?
    private var statsSample: (time: TimeInterval, values: FS_RDPStats, displayed: UInt64)?
    private weak var window: NSWindow?
    private var detachedWindow: RDPDetachedWindow?
    private var fullScreenTransition: Task<Void, Never>?
    private var enteringFullScreen = false
    private var exitingFullScreen = false
    private var closeAfterEntering = false
    private let pasteboard: NSPasteboard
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

    init(store: ProfileStore, pasteboard: NSPasteboard = .general) {
        self.store = store
        self.pasteboard = pasteboard
        super.init()
    }

    func attachWindow(_ window: NSWindow) { self.window = window }

    func toggleFullScreen() {
        if detachedWindow != nil { leaveFullScreen(); return }
        guard phase == .active, isVisible, let window else { return }
        let detached = RDPDetachedWindow(contentRect: window.contentRect(forFrameRect: window.frame),
                                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        detached.title = profile?.name ?? "远程桌面"
        detached.tabbingMode = .disallowed
        detached.collectionBehavior = [.fullScreenPrimary]
        detached.isReleasedWhenClosed = false
        detached.backgroundColor = .black
        detached.delegate = self
        detached.exit = { [weak self] in self?.leaveFullScreen() }
        detachedWindow = detached
        enteringFullScreen = true
        setClipboardScope(.revoked)
        isFullScreen = true
        detached.contentView = NSHostingView(rootView: RDPWorkbench(session: self, detached: true))
        detached.makeKeyAndOrderFront(nil)
        detached.toggleFullScreen(nil)
        watchFullScreenTransition(detached)
    }

    func showFullScreenWindow() { detachedWindow?.makeKeyAndOrderFront(nil) }

    func leaveFullScreen() {
        guard let detachedWindow, !exitingFullScreen else { return }
        if enteringFullScreen { closeAfterEntering = true; return }
        setClipboardScope(.revoked)
        if detachedWindow.styleMask.contains(.fullScreen) {
            exitingFullScreen = true
            detachedWindow.toggleFullScreen(nil)
            watchFullScreenTransition(detachedWindow)
        } else {
            closeDetached(restoreFocus: true)
        }
    }

    private func watchFullScreenTransition(_ detached: NSWindow) {
        fullScreenTransition?.cancel()
        fullScreenTransition = Task { [weak self, weak detached] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard let self, let detached, detachedWindow === detached else { return }
            if enteringFullScreen && detached.styleMask.contains(.fullScreen) {
                windowDidEnterFullScreen(Notification(name: NSWindow.didEnterFullScreenNotification, object: detached))
            } else {
                closeDetached(restoreFocus: true)
            }
        }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        guard let target = notification.object as? NSWindow, target === detachedWindow else { return }
        fullScreenTransition?.cancel()
        fullScreenTransition = nil
        enteringFullScreen = false
        if closeAfterEntering { leaveFullScreen() }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard let target = notification.object as? NSWindow, target === detachedWindow else { return }
        closeDetached(restoreFocus: true)
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        if window === detachedWindow { closeDetached(restoreFocus: true) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === detachedWindow else { return true }
        leaveFullScreen()
        return false
    }

    private func closeDetached(restoreFocus: Bool) {
        guard let detached = detachedWindow else { return }
        let restore = restoreFocus && NSApp.isActive && (NSApp.keyWindow == nil || NSApp.keyWindow === detached)
        fullScreenTransition?.cancel()
        fullScreenTransition = nil
        enteringFullScreen = false
        exitingFullScreen = false
        closeAfterEntering = false
        setClipboardScope(.revoked)
        detachedWindow = nil
        detached.delegate = nil
        detached.contentView = nil
        detached.close()
        isFullScreen = false
        if restore { window?.makeKeyAndOrderFront(nil) }
    }

    func open(_ profile: RDPProfile) {
        if self.profile?.id == profile.id {
            // Re-selecting a desktop never reconnects or replays credentials. Edits take effect on the
            // next connection, without changing the peer that is already carrying this session.
            if handle == nil, startup == nil, self.profile != profile { self.profile = profile }
            return
        }
        close()
        self.profile = profile
    }

    func setVisible(_ visible: Bool) {
        isVisible = visible
        statsSample = nil
        if !visible && !isFullScreen { setClipboardScope(.revoked) }
        if visible && phase == .active, let handle { updateStats(handle) }
    }

    // Called on the canvas's display link, not on the model's connection-state poll.
    // Keep the last frame so a tab that becomes visible again can immediately redraw.
    func currentDesktopFrame() -> CGImage? {
        guard isVisible || isFullScreen, phase == .active, let handle else { return nil }
        if let image = handle.frame() {
            desktopImage = image
            displayedFrames &+= 1
            if !hasDesktopImage { hasDesktopImage = true }
        }
        return desktopImage
    }

    func refreshPasswordStatus() async {
        guard let requested = profile else { hasSavedPassword = false; return }
        let exists = (try? await store.hasRDPPassword(for: requested)) == true
        guard !Task.isCancelled, profile?.sameAccount(as: requested) == true else { return }
        hasSavedPassword = exists
    }

    func connect(password: String, remember: Bool = false) {
        guard let requested = profile, handle == nil, startup == nil, !isRetiring else { return }
        guard !password.utf8.contains(0), password.utf8.count <= 4_096 else {
            phase = .invalidStart
            return
        }
        passwordSaveFailed = false
        phase = .connecting
        startup = Task { [weak self, store] in
            let latest = try? await store.rdpProfile(requested.id)
            let saved = if let latest, password.isEmpty, requested.sameAccount(as: latest),
                           requested.trustMode == latest.trustMode, requested.caPEM == latest.caPEM {
                try? await store.readRDPPassword(for: latest)
            } else { nil as String? }
            guard let self, !Task.isCancelled else { return }
            startup = nil
            guard let latest else { phase = .profileUnavailable; return }
            profile = latest
            guard requested.sameAccount(as: latest),
                  requested.trustMode == latest.trustMode, requested.caPEM == latest.caPEM else {
                hasSavedPassword = false
                phase = .profileChanged
                return
            }
            if password.isEmpty, saved == nil {
                hasSavedPassword = false
                phase = .credentialUnavailable
                return
            }
            guard let handle = RDPHandle(profile: latest, password: saved ?? password) else { phase = .invalidStart; return }
            if remember && !password.isEmpty { pendingPassword = (latest, password) }
            self.handle = handle
            startPolling()
        }
    }

    private func startPolling() {
        poll = Task { [weak self] in
            while !Task.isCancelled {
                if self?.tick() != true { return }
                let delay = (self?.isVisible == true || self?.isFullScreen == true) ? 50 : 150
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            }
        }
    }

    private func tick() -> Bool {
        guard let handle else { return false }
        let next = Phase(native: fs_rdp_phase(handle.pointer))
        if next == .confirmCertificate {
            if let fingerprint = handle.pendingFingerprint(), pendingFingerprint != fingerprint {
                pendingFingerprint = fingerprint
                phase = .confirmCertificate
            }
            return true
        }
        if pendingFingerprint != nil { pendingFingerprint = nil }
        if next != phase { phase = next }
        if next == .active {
            saveSuccessfulPassword()
            if isVisible || isFullScreen { updateStats(handle) }
            pollClipboard(handle)
        } else if !next.inProgress {
            stopWorker()
            return false
        }
        return true
    }

    private func updateStats(_ handle: RDPHandle) {
        let now = ProcessInfo.processInfo.systemUptime
        if let sample = statsSample, now - sample.time < 1 { return }
        guard let values = handle.stats() else { return }
        var next = Stats(width: values.width, height: values.height)
        if let sample = statsSample {
            let elapsed = now - sample.time
            func rate(_ total: UInt64, _ previous: UInt64) -> Int64 {
                Int64((Double(total &- previous) / elapsed).rounded())
            }
            next.receiveRate = rate(values.received_bytes, sample.values.received_bytes)
            next.sendRate = rate(values.sent_bytes, sample.values.sent_bytes)
            next.framesPerSecond = Int(rate(displayedFrames, sample.displayed))
        }
        statsSample = (now, values, displayedFrames)
        if stats != next { stats = next }
    }

    private func saveSuccessfulPassword() {
        guard let entry = pendingPassword else { return }
        pendingPassword = nil
        Task { [weak self, store] in
            do {
                try await store.saveRDPPassword(entry.value, for: entry.profile)
                if self?.profile?.sameAccount(as: entry.profile) == true { self?.hasSavedPassword = true }
            } catch {
                if self?.profile?.sameAccount(as: entry.profile) == true { self?.passwordSaveFailed = true }
            }
        }
    }

    func trustCertificate() {
        guard phase == .confirmCertificate, let fingerprint = pendingFingerprint, let profile,
              let handle, handle.pendingFingerprint() == fingerprint, trustSave == nil else { return }
        isSavingTrust = true
        trustSave = Task { [weak self, store] in
            let saved = (try? await store.confirmRDPCertificate(fingerprint, for: profile)) == true
            guard let self, !Task.isCancelled, self.handle?.pointer == handle.pointer else { return }
            trustSave = nil
            isSavingTrust = false
            if !saved || !handle.confirmFingerprint(fingerprint) {
                stopWorker()
                phase = saved ? .timeout : .trustNotSaved
            }
        }
    }

    func cancelConnection() {
        stopWorker()
        phase = .disconnected
    }

    func close() {
        stopWorker()
        phase = .ready
        profile = nil
        hasSavedPassword = false
        passwordSaveFailed = false
    }

    private func stopWorker() {
        closeDetached(restoreFocus: false)
        setClipboardScope(.revoked)
        clipboardStatus = .idle
        windowsClipboardChange = nil
        pendingPassword = nil
        statsSample = nil
        stats = nil
        startup?.cancel()
        startup = nil
        trustSave?.cancel()
        trustSave = nil
        pendingFingerprint = nil
        isSavingTrust = false
        poll?.cancel()
        poll = nil
        if let handle {
            self.handle = nil
            isRetiring = true
            RDPWorkers.shared.retire(handle) { [weak self] in self?.isRetiring = false }
        }
        desktopImage = nil
        displayedFrames = 0
        hasDesktopImage = false
    }

    private var canBridgeClipboard: Bool {
        let target = isFullScreen ? detachedWindow : window
        return phase == .active && (isVisible || isFullScreen) && !exitingFullScreen && NSApp.isActive
            && target?.isKeyWindow == true && target?.attachedSheet == nil
    }

    func desktopClipboardScope(_ scope: RDPClipboardScope, detached: Bool) {
        guard detached == isFullScreen, let handle else { return }
        switch scope {
        case .foreground:
            if canBridgeClipboard { setClipboardScope(.foreground) }
        case .revoked:
            setClipboardScope(.revoked)
        case .background:
            if clipboardScope == .foreground { pollClipboard(handle) }
            // A keyboard copy may announce just after switching to a Mac app. Never
            // carry speculative mouse intent or a local offer into the background.
            if clipboardIntent?.keyboard != true { clipboardIntent = nil }
            if case .receive = clipboardOperation {
                setClipboardScope(.background)
            } else if clipboardIntent != nil {
                setClipboardScope(.background)
            } else {
                setClipboardScope(.revoked)
            }
        }
    }

    private func setClipboardScope(_ scope: RDPClipboardScope) {
        if scope != .foreground, case .send = clipboardOperation {
            clipboardOperation = nil
        }
        if scope == .revoked {
            clipboardIntent = nil
            clipboardOperation = nil
        }
        guard clipboardScope != scope else { return }
        clipboardScope = scope
        guard let handle else { return }
        if scope == .background {
            fs_rdp_clipboard_suspend(handle.pointer)
        } else {
            fs_rdp_clipboard_focus(handle.pointer, scope == .foreground)
        }
    }

    func clipboard(_ action: RDPClipboardAction) {
        guard canBridgeClipboard, let handle else { return }
        setClipboardScope(.foreground)
        switch action {
        case .copyInWindows:
            armWindowsCopy(handle, keyboard: true)
            shortcut(6)
        case .observeCopy: armWindowsCopy(handle, keyboard: true)
        case .observeClick: armWindowsCopy(handle, keyboard: false)
        case .pasteInWindows: pasteInWindows(handle)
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

    private func pasteInWindows(_ handle: RDPHandle) {
        pollClipboard(handle)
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
            shortcut(5)
            return
        }
        guard clipboardOperation == nil else { return }
        clipboardIntent = nil
        let capabilities = fs_rdp_clipboard_capabilities(handle.pointer)
        guard capabilities & UInt8(FS_RDP_CLIP_TEXT) != 0 else { shortcut(5); return }
        let items = pasteboard.pasteboardItems ?? []
        let fileItems = items.filter { $0.types.contains(.fileURL) }
        let sent: Bool
        if !fileItems.isEmpty {
            guard capabilities & UInt8(FS_RDP_CLIP_FILES) != 0 else { clipboardStatus = .unavailable; return }
            guard fileItems.count <= Int(FS_RDP_CLIP_MAX_FILES) else { clipboardStatus = .invalid; return }
            let paths = fileItems.compactMap { item -> UnsafeMutablePointer<CChar>? in
                guard let value = item.string(forType: .fileURL), let url = URL(string: value), url.isFileURL,
                      url.host == nil || url.host == "" || url.host == "localhost" else { return nil }
                return url.withUnsafeFileSystemRepresentation { address in address.flatMap { strdup($0) } }
            }
            defer { for path in paths { free(path) } }
            guard paths.count == fileItems.count, pasteboard.changeCount == change else { clipboardStatus = .invalid; return }
            let input: [UnsafePointer<CChar>?] = paths.map { UnsafePointer($0) }
            sent = input.withUnsafeBufferPointer { fs_rdp_clipboard_send_files(handle.pointer, $0.baseAddress, $0.count, true) }
        } else if let value = pasteboard.string(forType: .string) {
            guard !value.utf8.contains(0), value.utf8.count <= Int(FS_RDP_CLIP_MAX_TEXT), pasteboard.changeCount == change
            else { clipboardStatus = .invalid; return }
            sent = Array(value.utf8).withUnsafeBufferPointer {
                fs_rdp_clipboard_send_text(handle.pointer, $0.baseAddress, $0.count, true)
            }
        } else {
            // Windows still supports pasting its own content when the Mac has
            // nothing compatible (e.g. an image kept entirely on the remote).
            shortcut(5)
            return
        }
        clipboardStatus = sent ? .sending : .unavailable
        if sent { clipboardOperation = .send(change: change) }
    }

    private func pollClipboard(_ handle: RDPHandle) {
        pollClipboardResult(handle)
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
                    clipboardStatus = .receiving
                }
            }
        }
        if clipboardScope == .background && clipboardIntent == nil && clipboardOperation == nil {
            setClipboardScope(.revoked)
        }
        if clipboardOperation == nil && clipboardStatus.busy { clipboardStatus = .idle }
    }

    private func pollClipboardResult(_ handle: RDPHandle) {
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
            clipboardStatus = .sent
        case FS_RDP_CLIP_PASTE:
            guard case .send(let change) = operation, pasteboard.changeCount == change,
                  clipboardScope == .foreground, canBridgeClipboard else { clipboardStatus = .changed; return }
            shortcut(5)
            clipboardStatus = .sent
        case FS_RDP_CLIP_RECEIVED_TEXT:
            guard case .receive(let intent) = operation, intent.serial == Self.copySerial,
                  pasteboard.changeCount == intent.change else { clipboardStatus = .changed; return }
            guard let bytes = fs_rdp_clipboard_text(lease), let text = String(validatingCString: bytes)
            else { clipboardStatus = .rejected; return }
            pasteboard.prepareForNewContents(with: .currentHostOnly)
            if pasteboard.setString(text, forType: .string) {
                windowsClipboardChange = pasteboard.changeCount
                clipboardStatus = .received
            } else { clipboardStatus = .rejected }
        case FS_RDP_CLIP_RECEIVED_FILES:
            guard case .receive(let intent) = operation, intent.serial == Self.copySerial,
                  pasteboard.changeCount == intent.change else { clipboardStatus = .changed; return }
            guard (1...Int(FS_RDP_CLIP_MAX_FILES)).contains(count) else { clipboardStatus = .rejected; return }
            let urls = (0..<count).compactMap { index in
                fs_rdp_clipboard_path(lease, index).map {
                    URL(fileURLWithFileSystemRepresentation: $0, isDirectory: false, relativeTo: nil) as NSURL
                }
            }
            guard urls.count == count else { clipboardStatus = .rejected; return }
            pasteboard.prepareForNewContents(with: .currentHostOnly)
            if pasteboard.writeObjects(urls) {
                windowsClipboardChange = pasteboard.changeCount
                RDPClipboardFiles.shared.hold(lease, on: pasteboard)
                release = false
                clipboardStatus = .received
            } else {
                clipboardStatus = .rejected
            }
        case FS_RDP_CLIP_TIMEOUT: clipboardStatus = .timeout
        case FS_RDP_CLIP_INVALID: clipboardStatus = .invalid
        case FS_RDP_CLIP_REJECTED: clipboardStatus = .rejected
        default: clipboardStatus = .unavailable
        }
    }

    func send(_ input: RDPInput) {
        guard phase == .active, let handle else { return }
        func packet(_ kind: Int32, _ flag: Bool = false, _ code: UInt16 = 0,
                    _ x: UInt16 = 0, _ y: UInt16 = 0, _ delta: Int16 = 0) {
            fs_rdp_input(handle.pointer, FS_RDPInput(kind: UInt8(kind), flags: flag ? 1 : 0, code: code,
                                                    x: x, y: y, delta: delta))
        }
        switch input {
        case let .mouseMove(x, y): packet(FS_RDP_MOVE, false, 0, x, y)
        case let .mouseButton(x, y, button, down): packet(FS_RDP_BUTTON, down, UInt16(button), x, y)
        case let .wheel(x, y, delta, horizontal): packet(FS_RDP_WHEEL, horizontal, 0, x, y, delta)
        case let .scanCode(code, down): packet(FS_RDP_SCAN, down, code)
        case let .unicode(code, down): packet(FS_RDP_UNICODE, down, code)
        case .releaseAll: packet(FS_RDP_RELEASE_ALL)
        }
    }

    func shortcut(_ code: UInt16) {
        guard phase == .active, let handle else { return }
        fs_rdp_input(handle.pointer, FS_RDPInput(kind: UInt8(FS_RDP_SHORTCUT), flags: 0, code: code, x: 0, y: 0, delta: 0))
    }
}

struct RDPWorkbench: View {
    @ObservedObject var session: RDPSessionModel
    var detached = false
    @State private var password = ""
    @State private var rememberPassword = true
    @FocusState private var passwordFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let profile = session.profile {
                toolbar(profile).zIndex(1)
                Divider().zIndex(1)
                if session.phase == .active {
                    if detached || !session.isFullScreen {
                        RDPDesktopView(currentFrame: session.currentDesktopFrame, send: session.send,
                                       clipboard: session.clipboard,
                                       scopeChanged: { session.desktopClipboardScope($0, detached: detached) },
                                       focusOnAttach: detached)
                            .clipped()
                            .overlay {
                                if !session.hasDesktopImage {
                                    Label("等待远程画面…", systemImage: "display")
                                        .font(.callout).foregroundStyle(.white.opacity(0.72)).allowsHitTesting(false)
                                }
                            }
                    } else {
                        VStack(spacing: 12) {
                            Label("会话正在独立的全屏窗口中运行", systemImage: "macwindow")
                            Button("切换到全屏窗口", action: session.showFullScreenWindow)
                                .buttonStyle(.bordered)
                        }
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else if !detached {
                    login(profile)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { if !detached { session.setVisible(true) } }
        .onDisappear { if !detached { session.setVisible(false); password = "" } }
        .onChange(of: session.profile?.id) { password = ""; rememberPassword = true }
        .task(id: session.profile) { if !detached { await session.refreshPasswordStatus() } }
    }

    private func toolbar(_ profile: RDPProfile) -> some View {
        HStack(spacing: 7) {
            if session.phase == .active {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 9) {
                        metrics
                        Text(profile.name).fontWeight(.semibold)
                        Text(profile.address).foregroundStyle(.secondary)
                        Text("TLS · NLA").foregroundStyle(.secondary)
                    }.fixedSize()
                    Text(profile.name).fontWeight(.semibold).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .help("\(profile.name) · \(profile.address) · TLS / NLA")
                if session.passwordSaveFailed {
                    Image(systemName: "exclamationmark.lock").foregroundStyle(.orange)
                        .help("已连接，但未能在本机加密保存密码。")
                        .accessibilityLabel("未能保存密码")
                }
                if detached || !session.isFullScreen {
                    clipboardMenu
                    Menu {
                        Button("Ctrl + Alt + Delete") { session.shortcut(1) }
                        Button("Windows 键") { session.shortcut(2) }
                        Button("Windows + R") { session.shortcut(3) }
                        Button("Alt + Tab") { session.shortcut(4) }
                    } label: {
                        Image(systemName: "keyboard").accessibilityLabel("发送 Windows 按键")
                    }.fixedSize().help("发送 Windows 按键")
                }
                let fullScreenTitle = session.isFullScreen ? "退出远程桌面全屏" : "远程桌面全屏"
                Button { session.toggleFullScreen() } label: {
                    Label(session.isFullScreen ? "退出全屏" : "全屏",
                          systemImage: session.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 4))
                }.fixedSize().help("\(fullScreenTitle)（⌃⌘F）").accessibilityLabel(fullScreenTitle)
            } else {
                Label(profile.name, systemImage: "display").fontWeight(.semibold).lineLimit(1)
                Spacer()
            }
        }
        .font(.system(size: 11)).buttonStyle(.borderless)
        .foregroundStyle(.white.opacity(0.91)).environment(\.colorScheme, .dark)
        .padding(.horizontal, 10).frame(height: 34)
        .frame(maxWidth: .infinity)
        .background(Color(red: 0.15, green: 0.15, blue: 0.17))
    }

    private var clipboardMenu: some View {
        Menu {
            Text("在 Windows 复制后，回到 Mac 直接粘贴。")
            Text("在 Mac 复制后，在远程桌面按 ⌘V 或 Ctrl+V 粘贴。")
            Divider()
            Text(session.clipboardStatus.caption)
        } label: {
            Image(systemName: session.clipboardStatus.icon)
                .accessibilityLabel("远程剪贴板")
                .accessibilityValue(session.clipboardStatus.caption)
        }.fixedSize().help(session.clipboardStatus.caption)
    }

    private var metrics: some View {
        let stats = session.stats
        let resolution = stats.map { "\($0.width)×\($0.height)" } ?? "—"
        let fps = stats?.framesPerSecond.map(String.init) ?? "—"
        return HStack(spacing: 11) {
            Label(speed(stats?.receiveRate), systemImage: "arrow.down").help("下载速度")
                .accessibilityLabel("下载速度：\(speed(stats?.receiveRate))")
            Label(speed(stats?.sendRate), systemImage: "arrow.up").help("上传速度")
                .accessibilityLabel("上传速度：\(speed(stats?.sendRate))")
            Text("\(fps) FPS").help("本机每秒呈现的新画面帧数；画面静止时可为 0")
            Text(resolution).help("远程桌面分辨率")
        }.monospacedDigit().fixedSize()
    }

    private func speed(_ bytes: Int64?) -> String {
        guard let bytes else { return "—" }
        if bytes < 1_024 { return "\(bytes) B/s" }
        let (value, unit) = bytes >= 1_048_576 ? (Double(bytes) / 1_048_576, "MiB/s") : (Double(bytes) / 1_024, "KiB/s")
        return "\(value.formatted(.number.precision(.fractionLength(1)))) \(unit)"
    }

    private func login(_ profile: RDPProfile) -> some View {
        VStack(spacing: 13) {
            let checkingCertificate = session.phase == .confirmCertificate || session.phase == .certificate
            Image(systemName: checkingCertificate ? "exclamationmark.shield" : "display")
                .font(.system(size: 29)).foregroundStyle(.secondary)
            Text(session.phase.caption).font(.headline).multilineTextAlignment(.center)
            Text(verbatim: profile.endpoint).font(.system(.subheadline, design: .monospaced))
                .foregroundStyle(.secondary).textSelection(.enabled)
            if session.phase == .confirmCertificate, let fingerprint = session.pendingFingerprint {
                certificateConfirmation(fingerprint, previous: profile.fingerprint)
            } else if session.phase.inProgress {
                ProgressView().controlSize(.small)
                Button("取消") { session.cancelConnection() }
            } else {
                SecureField(session.hasSavedPassword ? "已保存密码，留空沿用" : "Windows 密码", text: $password)
                    .focused($passwordFocused).onSubmit(connect).frame(maxWidth: 280)
                    .accessibilityLabel("Windows 密码")
                if !password.isEmpty || !session.hasSavedPassword {
                    Toggle("登录成功后在本机加密保存密码", isOn: $rememberPassword)
                        .toggleStyle(.checkbox).font(.caption)
                }
                Button(session.phase == .ready ? "连接" : "重新连接", action: connect)
                    .buttonStyle(.borderedProminent)
                    .disabled((password.isEmpty && !session.hasSavedPassword) || session.isRetiring)
                if session.phase == .certificate {
                    Text(profile.trustMode == .strictCA
                         ? "请检查证书链、有效期和主机名/IP。使用私有 CA 时，可在连接的高级设置中导入。"
                         : "无法读取或验证服务器提供的证书。请向服务器管理员确认 RDP 证书配置。")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                } else {
                    Text(session.hasSavedPassword ? "可在连接编辑器中复制或移除已保存的密码。" : "只有成功登录后才会保存。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(20).frame(maxWidth: 480)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { if !session.phase.inProgress { passwordFocused = true } }
    }

    private func certificateConfirmation(_ fingerprint: String, previous: String?) -> some View {
        VStack(spacing: 10) {
            Text(previous == nil
                 ? "此连接尚未信任任何证书。请通过独立的可信渠道向管理员核对 SHA-256 指纹。"
                 : "服务器证书与已保存的证书不同。若未预期换证，请取消，并向管理员核实。")
                .font(.callout).multilineTextAlignment(.center)
            if let previous { fingerprintText(previous, title: "已保存的 SHA-256 指纹") }
            fingerprintText(fingerprint, title: "服务器当前的 SHA-256 指纹")
            Text("核对一致后再信任。确认前不会发送 Windows 帐号或密码。")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            HStack {
                Button("取消连接") { session.cancelConnection() }
                Button(session.isSavingTrust ? "正在保存…" : "已核对，信任并连接") { session.trustCertificate() }
                    .buttonStyle(.borderedProminent).disabled(session.isSavingTrust)
            }
        }
    }

    private func fingerprintText(_ fingerprint: String, title: String) -> some View {
        let characters = Array(fingerprint.uppercased())
        let bytes = stride(from: 0, to: characters.count, by: 2).map { String(characters[$0 ..< $0 + 2]) }
        let display = bytes.prefix(16).joined(separator: ":") + "\n" + bytes.dropFirst(16).joined(separator: ":")
        return VStack(spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: display).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
    }

    private func connect() {
        guard (!password.isEmpty || session.hasSavedPassword), !session.isRetiring else { return }
        session.connect(password: password, remember: rememberPassword)
        password = ""
    }
}
