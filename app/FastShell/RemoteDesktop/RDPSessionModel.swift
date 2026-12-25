import AppKit
import Combine
import FastShellCore
import WorkbenchCore

@MainActor
final class RDPSessionModel: ObservableObject {
    enum PreConnectResolutionPreset: String, CaseIterable, Identifiable, Sendable {
        case autoFit
        case fhd1080
        case qhd1440

        var id: String { rawValue }

        var titleResource: LocalizedStringResource {
            switch self {
            case .autoFit: "自适应窗口"
            case .fhd1080: "1920×1080"
            case .qhd1440: "2560×1440"
            }
        }

        var fixedDimensions: (width: UInt16, height: UInt16)? {
            switch self {
            case .autoFit: nil
            case .fhd1080: (1920, 1080)
            case .qhd1440: (2560, 1440)
            }
        }
    }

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
        case disconnected, network, protocolError, certificate, authentication, timeout, invalidStart, capacityReached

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

        var caption: String { WorkbenchLocalization.string(captionResource) }

        var captionResource: LocalizedStringResource {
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
            case .capacityReached: "最多可同时连接 5 个 RDP 远程桌面。请先断开一个，再重试。"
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
    @Published private(set) var isFullScreen = false
    @Published private(set) var hasDesktopImage = false
    @Published private(set) var clipboardStatus: RDPClipboardBridge.Status = .idle
    @Published var preConnectPreset: PreConnectResolutionPreset = .autoFit
    @Published var autoFitResolution: Bool = false {
        didSet {
            if autoFitResolution, let last = lastViewportSize {
                notifyViewportResized(last, immediate: true)
            }
        }
    }
    @Published var remoteScalePercent: UInt16 = 100
    private var appliedInitialResolution = false
    private var lastViewportSize: CGSize?
    private var lastRequestedResolution: (w: UInt16, h: UInt16, scale: UInt16)?
    private var resizeDebounceTask: Task<Void, Never>?
    private var desktopImage: CGImage?
    private var displayedFrames: UInt64 = 0
    private let store: ProfileStore
    private let slots: WorkbenchConnectionSlots
    private var slot: UUID?
    private var isVisible = false
    private var session: RDPConnectorSession?
    private var handle: RDPHandle? { session?.handle }
    private var startup: Task<Void, Never>?
    private var poll: Task<Void, Never>?
    private var trustSave: Task<Void, Never>?
    private var tunnelLease: SSHTunnelBroker.Lease?
    private var pendingPassword: (profile: RDPProfile, value: String)?
    private var statsSample: (time: TimeInterval, values: FS_RDPStats, displayed: UInt64)?
    private let pasteboard: NSPasteboard
    private lazy var clipboardBridge = RDPClipboardBridge(
        pasteboard: pasteboard,
        currentHandle: { [weak self] in self?.handle },
        sendShortcut: { [weak self] in self?.shortcut($0) },
        statusChanged: { [weak self] in self?.clipboardStatus = $0 }
    )
    private lazy var desktopWindow = RDPDesktopWindow(
        revokeClipboard: { [weak self] in self?.clipboardBridge.revoke() },
        setFullScreen: { [weak self] in self?.isFullScreen = $0 }
    )

    init(store: ProfileStore, slots: WorkbenchConnectionSlots, pasteboard: NSPasteboard = .general) {
        self.store = store
        self.slots = slots
        self.pasteboard = pasteboard
    }

    func attachWindow(_ window: NSWindow) { desktopWindow.attachWindow(window) }

    func toggleFullScreen() {
        if desktopWindow.hasDetachedWindow { desktopWindow.leaveFullScreen(); return }
        guard phase == .active, isVisible else { return }
        desktopWindow.enter(title: profile?.name ?? WorkbenchLocalization.string("远程桌面")) { RDPWorkbench(session: self, detached: true) }
    }

    func showFullScreenWindow() { desktopWindow.showFullScreenWindow() }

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
        if !visible && !isFullScreen { clipboardBridge.revoke() }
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

    func connect(password: String, remember: Bool = false) -> Bool {
        guard let requested = profile, handle == nil, startup == nil, !isRetiring else { return false }
        guard !password.utf8.contains(0), password.utf8.count <= 4_096 else {
            phase = .invalidStart
            return false
        }
        guard let slot = slots.acquire() else {
            phase = .capacityReached
            return false
        }
        self.slot = slot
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
            guard let latest else { failStartup(.profileUnavailable); return }
            profile = latest
            guard requested.sameAccount(as: latest),
                  requested.trustMode == latest.trustMode, requested.caPEM == latest.caPEM else {
                hasSavedPassword = false
                failStartup(.profileChanged)
                return
            }
            if password.isEmpty, saved == nil {
                hasSavedPassword = false
                failStartup(.credentialUnavailable)
                return
            }
            do {
                var targetOverride: (host: String, port: UInt16)?
                if let sshID = latest.sshProfileID {
                    let lease = try await SSHTunnelBroker.shared.acquire(
                        sshProfileID: sshID,
                        remoteHost: latest.host,
                        remotePort: latest.port,
                        label: "RDP · \(latest.name)"
                    )
                    guard !Task.isCancelled else { lease.release(); return }
                    self.tunnelLease = lease
                    targetOverride = ("127.0.0.1", lease.localPort)
                }
                let connector = try WorkbenchConnectorCatalog.require(RDPConnector.self)
                let session = try connector.connect(
                    RDPConnector.Configuration(
                        profile: latest,
                        connectHost: targetOverride?.host,
                        connectPort: targetOverride?.port,
                        tlsServerName: targetOverride != nil ? latest.host : nil
                    ),
                    credential: saved ?? password
                )
                self.appliedInitialResolution = false
                if remember && !password.isEmpty { pendingPassword = (latest, password) }
                self.session = session
                startPolling()
            } catch { failStartup(.network) }
        }
        return true
    }

    private func failStartup(_ phase: Phase) {
        stopWorker()
        self.phase = phase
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
        let next = Phase(native: handle.phase())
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
            applyPreConnectResolutionIfNeeded()
            if isVisible || isFullScreen { updateStats(handle) }
            clipboardBridge.poll(handle) { canBridgeClipboard }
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
            guard let self, !Task.isCancelled, self.handle?.matches(handle) == true else { return }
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
        desktopWindow.closeDetached(restoreFocus: false)
        clipboardBridge.reset()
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
        resizeDebounceTask?.cancel()
        resizeDebounceTask = nil
        lastRequestedResolution = nil
        appliedInitialResolution = false
        let leaseToRelease = tunnelLease
        tunnelLease = nil
        let slot = slot
        self.slot = nil
        if let session {
            self.session = nil
            isRetiring = true
            session.didRetire = { [weak self, slots] in
                leaseToRelease?.release()
                if let slot { slots.release(slot) }
                self?.isRetiring = false
            }
            session.close()
        } else {
            leaseToRelease?.release()
            if let slot { slots.release(slot) }
        }
        desktopImage = nil
        displayedFrames = 0
        hasDesktopImage = false
    }

    private var canBridgeClipboard: Bool {
        phase == .active && (isVisible || isFullScreen) && desktopWindow.allowsClipboard(detached: isFullScreen)
    }

    func desktopClipboardScope(_ scope: RDPClipboardScope, detached: Bool) {
        guard detached == isFullScreen, let handle else { return }
        clipboardBridge.updateScope(scope, handle: handle) { canBridgeClipboard }
    }

    func clipboard(_ action: RDPClipboardAction) {
        guard canBridgeClipboard, let handle else { return }
        clipboardBridge.perform(action, handle: handle) { canBridgeClipboard }
    }

    func send(_ input: RDPInput) {
        guard phase == .active else { return }
        _ = try? session?.performOperation(.input(input))
    }

    func shortcut(_ code: UInt16) {
        guard phase == .active else { return }
        _ = try? session?.performOperation(.shortcut(code))
    }

    private func applyPreConnectResolutionIfNeeded() {
        guard !appliedInitialResolution, phase == .active else { return }
        appliedInitialResolution = true
        if let fixed = preConnectPreset.fixedDimensions {
            requestPresetResolution(width: fixed.width, height: fixed.height)
        } else {
            autoFitResolution = true
            if let size = lastViewportSize {
                notifyViewportResized(size, immediate: true)
            }
        }
    }

    func latestSnapshotPNGData() -> Data? {
        guard let cgImage = currentDesktopFrame() ?? desktopImage else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        return rep.representation(using: .png, properties: [:])
    }

    @discardableResult
    func copyScreenshotToClipboard() -> Bool {
        guard let png = latestSnapshotPNGData(), let image = NSImage(data: png) else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([image])
    }

    @discardableResult
    func saveScreenshotToDisk(locale: Locale = .current) -> URL? {
        guard let png = latestSnapshotPNGData() else { return nil }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        let hostSlug = (profile?.name ?? profile?.host ?? "RDP")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let stamp = Int(Date().timeIntervalSince1970)
        panel.nameFieldStringValue = "FastShell-RDP-\(hostSlug)-\(stamp).png"
        panel.title = WorkbenchLocalization.string("保存远程桌面截屏存证", locale: locale)
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            try png.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    func requestPresetResolution(width: UInt16, height: UInt16, scale: UInt16? = nil) {
        let evenW = UInt16(min(4096, max(320, Int(width) & ~1)))
        let evenH = UInt16(min(4096, max(240, Int(height) & ~1)))
        let effScale = scale ?? remoteScalePercent
        remoteScalePercent = effScale
        autoFitResolution = false
        guard phase == .active, let handle else { return }
        if handle.requestResolution(width: evenW, height: evenH, scale: effScale) {
            lastRequestedResolution = (evenW, evenH, effScale)
        }
    }

    func notifyViewportResized(_ size: CGSize, immediate: Bool = false) {
        guard size.width >= 320, size.height >= 240 else { return }
        lastViewportSize = size
        guard autoFitResolution, phase == .active else { return }
        let targetW = UInt16(min(4096, max(640, Int(size.width.rounded()) & ~1)))
        let targetH = UInt16(min(4096, max(480, Int(size.height.rounded()) & ~1)))
        let scale = remoteScalePercent
        if let prev = lastRequestedResolution,
           abs(Int(prev.w) - Int(targetW)) < 8,
           abs(Int(prev.h) - Int(targetH)) < 8,
           prev.scale == scale {
            return
        }
        resizeDebounceTask?.cancel()
        if immediate {
            if handle?.requestResolution(width: targetW, height: targetH, scale: scale) == true {
                lastRequestedResolution = (targetW, targetH, scale)
            }
            return
        }
        resizeDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(320))
            guard let self, !Task.isCancelled, self.autoFitResolution, self.phase == .active else { return }
            if self.handle?.requestResolution(width: targetW, height: targetH, scale: scale) == true {
                self.lastRequestedResolution = (targetW, targetH, scale)
            }
        }
    }
}

struct RDPConnector: Connector {
    static let id = ConnectorID(rawValue: "rdp")
    enum StartError: Error { case rejected }

    struct Configuration: Sendable {
        let profile: RDPProfile
        var connectHost: String? = nil
        var connectPort: UInt16? = nil
        var tlsServerName: String? = nil
    }

    // Admission starts the native negotiation. The host still presents its trust challenge
    // and keeps UI input disabled until the RDP state is active.
    @MainActor func connect(_ configuration: Configuration, credential: String) throws -> RDPConnectorSession {
        guard let handle = RDPHandle(profile: configuration.profile, password: credential,
                                     connectHost: configuration.connectHost, connectPort: configuration.connectPort,
                                     tlsServerName: configuration.tlsServerName) else {
            throw StartError.rejected
        }
        return RDPConnectorSession(handle)
    }
}

@MainActor final class RDPConnectorSession: OperationSession {
    enum Operation: ConnectorOperation {
        case input(RDPInput), shortcut(UInt16)
        var effect: ConnectorOperationEffect { .unknown }
    }

    private(set) var handle: RDPHandle?
    var didRetire: (@MainActor @Sendable () -> Void)?

    init(_ handle: RDPHandle) { self.handle = handle }

    func performOperation(_ operation: Operation) throws {
        guard let handle, handle.phase() == FS_RDP_ACTIVE else { throw ConnectorSessionError.closed }
        switch operation {
        case .input(let input): handle.send(input)
        case .shortcut(let code): handle.shortcut(code)
        }
    }

    func close() {
        guard let handle else { return }
        self.handle = nil
        let finished = didRetire
        didRetire = nil
        RDPWorkers.shared.retire(handle) { finished?() }
    }
}
