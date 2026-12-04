import AppKit
import Darwin
import FastShellCore
import Observation
import SwiftUI

@MainActor
struct ServerResourcesPanel: View {
    @ObservedObject var model: WorkspaceModel
    let session: UInt64
    let hostName: String
    let visible: Bool

    let sampler: ResourceSampler
    @State private var windowActive = false
    @State private var presentation = UUID()

    private var connected: Bool { model.hasRemoteSession(session) }
    private var enabled: Bool { model.metricsEnabled(for: session) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if connected {
                serverFacts(sampler.facts)
                PanelRule().padding(.vertical, 3)
            }
            HStack(spacing: 4) {
                Text("服务器资源").font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if connected {
                    if sampler.started {
                        PanelIconButton("arrow.clockwise", "刷新资源") { sampler.refresh(model, session) }
                            .disabled(!sampler.canRequest || sampler.refreshQueued || sampler.sampling)
                    }
                    if enabled {
                        PanelIconButton("pause.fill", "暂停采集") { model.setMetrics(false, for: session) }
                    } else {
                        PanelIconButton("play.fill", "继续采集") { model.setMetrics(true, for: session) }
                            .disabled(!visible || !windowActive)
                    }
                }
            }
            HStack(spacing: 6) {
                Text(verbatim: hostName).lineLimit(1).truncationMode(.middle).help(hostName)
                Spacer(minLength: 0)
                if connected && !enabled { Text("已暂停").fixedSize() }
            }.font(.system(size: 10)).foregroundStyle(PanelPalette.muted)

            if connected {
                let current = sampler.current
                meter("CPU", fraction: current?.cpuLoad ?? 0, detail: percent(current?.cpuLoad ?? 0))
                capacityMeter("内存", current?.memory)
                capacityMeter("磁盘 /", current?.disk)
                PanelRule()
                network(current)
                if let updated = sampler.updated {
                    Text("最后更新 \(updated.formatted(date: .abbreviated, time: .standard))")
                        .font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                        .monospacedDigit()
                }
            }
        }
        .foregroundStyle(PanelPalette.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
        .overlay(alignment: .top) { PanelRule() }
        .background(PanelWindowProbe { _, active in
            windowActive = active
            reconcile()
        })
        .onAppear { sampler.presentation = presentation; reconcile() }
        .onDisappear {
            guard sampler.presentation == presentation else { return }
            sampler.presentation = nil
            sampler.update(model, session, connected: connected, allowed: false, automatic: enabled)
        }
        .onChange(of: visible) { reconcile() }
        .onChange(of: enabled) { reconcile() }
        .onChange(of: connected) { reconcile() }
        .accessibilityElement(children: .contain)
    }

    private func reconcile() {
        guard sampler.presentation == presentation else { return }
        sampler.update(model, session, connected: connected, allowed: visible && windowActive, automatic: enabled)
    }

    private func serverFacts(_ facts: ServerFacts?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("系统信息").font(.system(size: 11, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 4) {
                fact("操作系统", facts?.os)
                fact("内核", facts?.kernel)
                fact("OpenSSL", facts?.openssl)
                fact("主机名", facts?.hostname)
                fact("架构", facts?.architecture)
                fact("逻辑 CPU", facts?.logicalCPUs.map(String.init))
            }.font(.system(size: 10))
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func fact(_ name: String, _ value: String?) -> some View {
        GridRow {
            Text(name).fixedSize().foregroundStyle(PanelPalette.muted)
            Text(verbatim: value ?? "—").lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(value ?? "服务器未报告此项")
        }.accessibilityElement(children: .combine)
    }

    private func meter(_ name: String, fraction: Double?, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(name).fixedSize()
                Spacer(minLength: 0)
                Text(detail).monospacedDigit().foregroundStyle(PanelPalette.muted)
            }
            GeometryReader { geometry in
                Capsule().fill(PanelPalette.track)
                    .overlay(alignment: .leading) {
                        if let fraction {
                            Capsule().fill(PanelPalette.accent)
                                .frame(width: geometry.size.width * min(1, max(0, fraction)))
                        }
                    }
            }.frame(height: 3).accessibilityHidden(true)
        }
        .font(.system(size: 11))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name).accessibilityValue(detail)
    }

    private func capacityMeter(_ name: String, _ size: ResourceFrame.Capacity?) -> some View {
        meter(name, fraction: size?.fraction, detail: size.map {
            String(format: "%.1f / %.1f GiB  %@", Double($0.used) / 1_048_576, Double($0.total) / 1_048_576, percent($0.fraction))
        } ?? "0 GiB  0%")
    }

    private func percent(_ fraction: Double) -> String { fraction.formatted(.percent.precision(.fractionLength(0))) }

    private func network(_ current: ResourceFrame?) -> some View {
        let rate = current?.rate ?? (rx: 0, tx: 0)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text("网络")
                Spacer(minLength: 0)
                if let interface = current?.networkInterface {
                    Text(verbatim: interface).monospaced().foregroundStyle(PanelPalette.muted)
                        .accessibilityLabel("自动选用网卡 \(interface)")
                }
            }
            HStack(spacing: 12) {
                Label("上行 \(Self.rateText(rate.tx))", systemImage: "arrow.up")
                Label("下行 \(Self.rateText(rate.rx))", systemImage: "arrow.down")
            }.monospacedDigit().foregroundStyle(PanelPalette.muted)
        }.font(.system(size: 11))
    }

    private static func rateText(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond >= 1_048_576 { return String(format: "%.1f MiB/s", bytesPerSecond / 1_048_576) }
        if bytesPerSecond >= 1024 { return String(format: "%.1f KiB/s", bytesPerSecond / 1024) }
        return String(format: "%.0f B/s", bytesPerSecond)
    }
}

@MainActor
final class SessionPanelCache {
    private var samplers: [UInt64: ResourceSampler] = [:]
    private var browsers: [UInt64: RemoteFilesSession] = [:]
    private var dockerSessions: [UInt64: DockerInspectorSession] = [:]

    func docker(for session: UInt64) -> DockerInspectorSession {
        if let existing = dockerSessions[session] { return existing }
        let docker = DockerInspectorSession()
        dockerSessions[session] = docker
        return docker
    }

    func sampler(for session: UInt64) -> ResourceSampler {
        if let existing = samplers[session] { return existing }
        let sampler = ResourceSampler()
        samplers[session] = sampler
        return sampler
    }

    func files(for session: UInt64) -> RemoteFilesSession {
        if let existing = browsers[session] { return existing }
        let browser = RemoteFilesSession()
        browsers[session] = browser
        return browser
    }

    func retain(_ sessions: [UInt64]) {
        let remaining = Set(sessions)
        for key in samplers.keys.filter({ !remaining.contains($0) }) { samplers.removeValue(forKey: key)?.stop() }
        for key in browsers.keys.filter({ !remaining.contains($0) }) { browsers.removeValue(forKey: key)?.stop() }
        for key in dockerSessions.keys.filter({ !remaining.contains($0) }) { dockerSessions.removeValue(forKey: key)?.stop() }
    }
}

@MainActor @Observable
final class ResourceSampler {
    @ObservationIgnored fileprivate var presentation: UUID?
    private(set) var started = false
    private(set) var sampling = false
    private(set) var refreshQueued = false
    private(set) var current: ResourceFrame?
    private(set) var updated: Date?
    private(set) var facts: ServerFacts?
    private(set) var failure: String?
    private var allowed = false
    private var automatic = false
    private var request: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var earliest: ContinuousClock.Instant?
    private var retryAfter: ContinuousClock.Instant?
    private var resumedAfter: ContinuousClock.Instant?
    private var lastSample: ContinuousClock.Instant?
    private var factsRequest: Task<Void, Never>?
    private var factsTimer: Task<Void, Never>?
    private var factsAfter: ContinuousClock.Instant?
    private var factsAttempts = 0
    private var cpuBaseline: (counters: [UInt64], uptime: Double?)?
    private var networkActivity = NetworkActivity()
    private let interval: Duration
    private let factsInterval: Duration
    private let fetchFacts: @MainActor (WorkspaceModel, UInt64) async throws -> [UInt8]
    private let fetch: @MainActor (WorkspaceModel, UInt64) async throws -> [UInt8]

    init(interval: Duration = .milliseconds(5050), factsInterval: Duration = .seconds(61),
         fetchFacts: @escaping @MainActor (WorkspaceModel, UInt64) async throws -> [UInt8] = {
             try await $0.sshTool($1, operation: 8)
         }, fetch: @escaping @MainActor (WorkspaceModel, UInt64) async throws -> [UInt8] = {
             try await $0.sshTool($1, operation: 0)
         }) {
        self.interval = interval
        self.factsInterval = factsInterval
        self.fetchFacts = fetchFacts
        self.fetch = fetch
    }

    var canRequest: Bool { allowed && started && request == nil }

    // Facts have their own admission clock and do not depend on live metrics being enabled.
    // A failed snapshot may retry twice, never once per visibility change.
    private func scheduleFacts(_ model: WorkspaceModel, _ session: UInt64) {
        guard allowed, model.hasRemoteSession(session), facts == nil, factsAttempts < 3,
              factsRequest == nil, factsTimer == nil else { return }
        if let deadline = factsAfter, deadline > .now {
            factsTimer = Task { [weak self] in
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.factsTimer = nil
                self.scheduleFacts(model, session)
            }
            return
        }
        factsRequest = Task { [weak self] in
            guard let self else { return }
            defer {
                self.factsRequest = nil
                self.scheduleFacts(model, session)
            }
            guard !Task.isCancelled, self.allowed, model.hasRemoteSession(session) else { return }
            self.factsAttempts += 1
            self.factsAfter = ContinuousClock.now.advanced(by: self.factsInterval)
            guard let bytes = try? await self.fetchFacts(model, session), !Task.isCancelled,
                  model.hasRemoteSession(session) else { return }
            self.facts = ServerFacts(bytes: Data(bytes))
        }
    }

    func stop() {
        allowed = false
        automatic = false
        timer?.cancel()
        timer = nil
        factsTimer?.cancel()
        factsTimer = nil
        request?.cancel()
        factsRequest?.cancel()
        refreshQueued = false
        sampling = false
        started = false
        current = nil
        updated = nil
        failure = nil
        facts = nil
        factsAttempts = 0
        factsAfter = nil
        earliest = nil
        retryAfter = nil
        resumedAfter = nil
        lastSample = nil
        resetBaselines()
    }

    func update(_ model: WorkspaceModel, _ session: UInt64, connected: Bool, allowed: Bool, automatic: Bool) {
        guard connected else { stop(); return }
        if self.allowed != allowed || self.automatic != automatic {
            // Browsing away stops future polling, not the outstanding bounded probe. Its result
            // can still populate this session's cache; revisiting doesn't produce a burst.
            if allowed, !self.allowed, started {
                resumedAfter = ContinuousClock.now.advanced(by: interval)
            }
            timer?.cancel()
            timer = nil
            if !allowed {
                refreshQueued = false
                factsTimer?.cancel()
                factsTimer = nil
            }
            self.allowed = allowed
            self.automatic = automatic
        }
        if automatic { started = true }
        schedule(model, session)
        scheduleFacts(model, session)
    }

    func refresh(_ model: WorkspaceModel, _ session: UInt64) {
        guard canRequest else { return }
        refreshQueued = true
        retryAfter = nil
        timer?.cancel()
        timer = nil
        schedule(model, session)
    }

    private func resetBaselines() {
        cpuBaseline = nil
        networkActivity.reset()
    }

    private func schedule(_ model: WorkspaceModel, _ session: UInt64) {
        guard allowed, model.hasRemoteSession(session), automatic || refreshQueued, timer == nil, request == nil else { return }
        let deadline = max(earliest ?? .now, retryAfter ?? .now, refreshQueued ? .now : (resumedAfter ?? .now))
        if deadline > .now {
            timer = Task { [weak self] in
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.timer = nil
                self.schedule(model, session)
            }
            return
        }
        let manualRefresh = refreshQueued
        refreshQueued = false
        sampling = true
        request = Task { [weak self] in
            guard let self else { return }
            defer {
                self.request = nil
                self.sampling = false
                self.schedule(model, session)
            }
            do {
                try Task.checkCancellation()
                guard self.allowed, self.automatic || manualRefresh, model.hasRemoteSession(session) else { return }
                // Leave a small margin for the core's independent five-second admission clock.
                self.earliest = ContinuousClock.now.advanced(by: self.interval)
                let bytes = try await self.fetch(model, session)
                try Task.checkCancellation()
                guard model.hasRemoteSession(session) else { return }
                try self.accept(ResourceFrame(bytes), sampledAt: Date())
            } catch is CancellationError {
                // Cancellation invalidates the epoch, not the last successful sample.
            } catch let error as WorkspaceModel.ToolFailure where error.admissionStatus == FS_BUSY {
                guard !Task.isCancelled, self.allowed, model.hasRemoteSession(session) else { return }
                // The native slot may still be draining or inside its rate limit.
                // No sample was taken; leave the last good baseline and retry soon.
                self.earliest = ContinuousClock.now.advanced(by: .milliseconds(600))
                self.retryAfter = nil
                self.refreshQueued = manualRefresh
            } catch {
                guard !Task.isCancelled, model.hasRemoteSession(session) else { return }
                self.failure = error.localizedDescription
                self.resetBaselines()
                self.retryAfter = ContinuousClock.now.advanced(by: .seconds(10))
            }
        }
    }

    private func accept(_ input: ResourceFrame, sampledAt: Date) {
        let instant = ContinuousClock.now
        if let lastSample, lastSample.duration(to: instant) > .seconds(25) { resetBaselines() }
        lastSample = instant
        var frame = input
        if let cpu = frame.cpu, let previous = cpuBaseline,
           !(frame.uptime.flatMap { now in previous.uptime.map { now < $0 } } ?? false) {
            frame.cpuLoad = ResourceFrame.load(cpu, since: previous.counters)
        }
        cpuBaseline = frame.cpu.map { ($0, frame.uptime) }

        let network = networkActivity.sample(frame.interfaces, uptime: frame.uptime, preferred: frame.preferredInterface)
        frame.networkInterface = network.interface
        frame.rate = network.rate
        current = frame.fillingMissingReadings(from: current)
        updated = sampledAt
        failure = nil
        retryAfter = nil
    }
}

struct ResourceFrame {
    struct Capacity {
        let used: UInt64
        let total: UInt64
        var fraction: Double { Double(used) / Double(total) }
    }
    var cpu: [UInt64]?
    var memory: Capacity?
    var disk: Capacity?
    var uptime: Double?
    var interfaces: [String: NetworkActivity.Counters] = [:]
    var preferredInterface: String?
    var networkInterface: String?
    var cpuLoad: Double?
    var rate: NetworkActivity.Rate?

    init(_ bytes: [UInt8]) throws {
        guard bytes.count <= 16 * 1024, let text = String(bytes: bytes, encoding: .utf8) else {
            throw PanelProblem("资源响应无效或超出大小上限。")
        }
        for row in text.split(separator: "\n") {
            let fields = row.split(separator: "\t", omittingEmptySubsequences: false)
            switch fields[0] {
            case "cpu" where fields.count == 9:
                let counters = fields.dropFirst().compactMap { UInt64($0) }
                if counters.count == 8 { cpu = counters }
            case "mem", "disk":
                guard fields.count == 3, let used = UInt64(fields[1]), let total = UInt64(fields[2]),
                      total > 0, used <= total else { continue }
                if fields[0] == "mem" { memory = Capacity(used: used, total: total) }
                else { disk = Capacity(used: used, total: total) }
            case "uptime" where fields.count == 2:
                if let seconds = Double(fields[1]), seconds.isFinite, seconds >= 0 { uptime = seconds }
            case "nic" where fields.count == 2:
                preferredInterface = String(fields[1])
            case "net" where fields.count == 4:
                let name = String(fields[1])
                guard name != "lo", !name.isEmpty, let rx = UInt64(fields[2]), let tx = UInt64(fields[3]) else { continue }
                interfaces[name] = (rx, tx)
            default: continue
            }
        }
        guard cpu != nil || memory != nil || disk != nil || !interfaces.isEmpty else {
            throw PanelProblem("服务器未返回可用的资源指标。")
        }
    }

    /// Retain only display values; counters and uptime always come from the new sample.
    func fillingMissingReadings(from previous: Self?) -> Self {
        guard let previous else { return self }
        var displayed = self
        displayed.cpuLoad = cpuLoad ?? previous.cpuLoad
        displayed.memory = memory ?? previous.memory
        displayed.disk = disk ?? previous.disk
        if rate == nil, previous.rate != nil {
            displayed.rate = previous.rate
            displayed.networkInterface = previous.networkInterface
        }
        return displayed
    }

    static func load(_ counters: [UInt64], since previous: [UInt64]) -> Double? {
        var total = 0.0
        var busy = 0.0
        for index in counters.indices {
            guard counters[index] >= previous[index] else { return nil }
            let delta = Double(counters[index] - previous[index])
            total += delta
            if index != 3 && index != 4 { busy += delta }
        }
        return total > 0 ? busy / total : nil
    }
}

// Lives with the authenticated session instead of the selected SwiftUI view. A hidden
// panel's request still has one owner, and the next panel sees its cached directory and result.
@MainActor @Observable
final class RemoteFilesSession {
    fileprivate var directory: RemoteDirectory?
    fileprivate var selection = SFTPSelection()
    fileprivate var clipboard: SFTPRemoteClipboard?
    fileprivate var work: FileWork?
    fileprivate var transferStatus: FileTransferStatus?
    fileprivate var textStage: String?
    @ObservationIgnored fileprivate var task: Task<Void, Never>?
    fileprivate var cancelling = false
    fileprivate var reloading = false
    fileprivate var needsRefresh = false
    fileprivate var needsTransferRefresh = false
    fileprivate var attemptedHome = false
    fileprivate var lastListPath = ""
    fileprivate var followsTerminal = false {
        didSet { if !followsTerminal { followedReport = nil } }
    }
    fileprivate var followedReport: UInt64?
    fileprivate var composeRequest: (token: UUID, path: DockerComposePath)?
    fileprivate var located: (token: UUID, entry: [UInt8])?

    func locateComposeFile(_ file: DockerComposePath) {
        composeRequest = (UUID(), file)
    }

    func takeFollowDirectory(_ report: TerminalDirectoryReport?, idle: Bool, currentPath: String?) -> String? {
        guard followsTerminal, idle, let report, report.revision != followedReport,
              report.path.utf8.first == 47, RemoteEntry.isSafeText(report.path) else { return nil }
        followedReport = report.revision // Consume before listing, even if the server rejects the path.
        return currentPath?.utf8.elementsEqual(report.path.utf8) == true ? nil : report.path
    }

    fileprivate var pageInterrupted = false
    fileprivate var feedback: FileFeedback?
    fileprivate let local = LocalSFTPBrowser()
    @ObservationIgnored fileprivate let dragStore = SFTPDragStore()

    fileprivate func transferSettled(_ job: TransferJob) {
        let request = job.request
        if request.direction == .download {
            if job.state == .completed { local.refreshIfShowing(request.localURL) }
        } else if job.started != nil, job.state != .skipped,
                  directory?.path.utf8.elementsEqual(request.remoteDirectory.utf8) == true {
            needsRefresh = true
            needsTransferRefresh = true
        }
    }

    func stop() {
        task?.cancel()
        dragStore.clear()
        directory = nil
        clipboard = nil
        selection.clear()
        feedback = nil
        composeRequest = nil
        located = nil
    }
}

func workbenchSheetSize(for host: CGSize, minimum: CGSize, maximum: CGSize) -> CGSize {
    CGSize(width: min(maximum.width, max(minimum.width, host.width - 32)),
           height: min(maximum.height, max(minimum.height, host.height - 36)))
}

@MainActor
struct RemoteFilesPanel: View {
    @ObservedObject var model: WorkspaceModel
    let session: UInt64
    let hostName: String
    let profileID: UUID
    let visible: Bool
    let browser: RemoteFilesSession
    let terminalReport: TerminalDirectoryReport?
    let terminalDirectory: @MainActor () -> String?
    let trackTerminalPrompt: @MainActor (Bool) -> Void

    @Environment(\.workbenchToast) private var windowToasts
    @State private var expandedToasts = WorkbenchToastCenter()
    private var toasts: WorkbenchToastCenter? { expanded ? expandedToasts : windowToasts }
    @State private var deleteAlert: NSAlert?
    @State private var appeared = false
    @State private var edit: NameEdit?
    @State private var name = ""
    @State private var enteringPath = false
    @State private var manualPath = ""
    @State private var chooser: NSOpenPanel?
    @State private var window = PanelWindow()
    @State private var expandedWindow = PanelWindow()
    @State private var expanded = false
    @State private var expandedSize = CGSize(width: 940, height: 580)
    @State private var remoteFilter = ""
    @State private var enteringExplicitPath = false
    @State private var pendingDrop: UUID?
    @State private var followAnchorHovered = false
    @State private var expandedFollowAnchorHovered = false

    private var directory: RemoteDirectory? { browser.directory }
    private var work: FileWork? { browser.work }
    private var cancelling: Bool { browser.cancelling }
    private var reloading: Bool { browser.reloading }
    private var needsRefresh: Bool { browser.needsRefresh }
    private var local: LocalSFTPBrowser { browser.local }
    private var clipboard: SFTPRemoteClipboard? {
        get { browser.clipboard }
        nonmutating set { browser.clipboard = newValue }
    }
    private var selection: SFTPSelection {
        get { browser.selection }
        nonmutating set { browser.selection = newValue }
    }
    private var feedback: FileFeedback? {
        get { browser.feedback }
        nonmutating set { browser.feedback = newValue }
    }
    private var transferStatus: FileTransferStatus? {
        get { browser.transferStatus }
        nonmutating set { browser.transferStatus = newValue }
    }

    private var activeWindow: NSWindow? { expanded ? expandedWindow.value : window.value }
    private var connected: Bool { model.hasRemoteSession(session) }
    private var available: Bool { appeared && visible && connected }
    private var idle: Bool { available && work == nil && edit == nil && !enteringPath && chooser == nil && deleteAlert == nil }
    private var transferActive: Bool { model.transfers.activeSessions.contains(session) }
    private var fileIdle: Bool { idle && !transferActive }
    private var canSelectFiles: Bool { idle && directory != nil && !needsRefresh }
    private var canMutate: Bool { fileIdle && canSelectFiles }
    private var selectedFiles: [RemoteEntry] {
        directory?.entries.filter { $0.kind == .file && selection.contains($0.id) } ?? []
    }
    private var clipboardForSession: SFTPRemoteClipboard? { clipboard?.session == session ? clipboard : nil }
    private var canPaste: Bool { directory.map { canPaste(in: $0.path) } == true }

    private func canPaste(in path: String) -> Bool {
        canMutate && clipboardForSession?.canPaste(in: path, session: session) == true
    }
    private static func canBrowse(_ path: String) -> Bool {
        path.utf8.first == 47 && RemoteEntry.isSafeText(path)
    }

    private var followsTerminal: Binding<Bool> {
        Binding(get: { browser.followsTerminal }, set: { browser.followsTerminal = $0 })
    }

    private func terminalDirectoryControl(inExpanded: Bool = false) -> some View {
        TerminalDirectoryControl(canJump: fileIdle, following: followsTerminal, jump: jumpToTerminalDirectory) { inside in
            if inExpanded { expandedFollowAnchorHovered = inside }
            else { followAnchorHovered = inside }
        }
    }

    private func followOverlay(_ anchor: Anchor<CGRect>?, inExpanded: Bool) -> some View {
        GeometryReader { proxy in
            if let anchor {
                let button = proxy[anchor]
                let width = min(186, max(0, proxy.size.width - 12))
                let x = min(max(6, button.midX - width / 2), max(6, proxy.size.width - width - 6))
                TerminalDirectoryFollowCard(anchorHovered: inExpanded ? expandedFollowAnchorHovered : followAnchorHovered,
                                            following: followsTerminal, width: width)
                    .offset(x: x, y: button.maxY + 2)
            }
        }
    }

    private func jumpToTerminalDirectory() {
        guard fileIdle else { return }
        if let path = terminalDirectory(), Self.canBrowse(path) {
            begin(.list(path))
        } else {
            enteringExplicitPath = false
            manualPath = ""
            enteringPath = true
        }
    }

    private var pathSheet: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("前往远端目录").font(.headline)
            Text(enteringExplicitPath ? "输入服务器上的绝对路径。" : "未识别到终端目录。可将终端里 pwd 显示的绝对路径粘贴到这里。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            WorkbenchField(label: "远端目录", text: $manualPath, placeholder: "/path/to/folder", autofocus: true)
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { enteringPath = false }
                WorkbenchAction("前往", primary: true, shortcut: .defaultAction) {
                    guard !transferActive, Self.canBrowse(manualPath) else { return }
                    enteringPath = false
                    begin(.list(manualPath))
                }.disabled(transferActive || !Self.canBrowse(manualPath))
            }
        }.padding(16).frame(width: 360).background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, 8).frame(minHeight: 34).zIndex(1)
            PanelRule()
            VStack(alignment: .leading, spacing: 0) {
                location.padding(.horizontal, 8).frame(minHeight: 30)
                PanelRule()
                if selection.isBatch {
                    batchTools.padding(.horizontal, 8).padding(.vertical, 4)
                    PanelRule()
                }
                contents.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                paginationBar
            }.modifier(uploadZone(expanded: false))
            PanelRule()
            footer.padding(.horizontal, 8).padding(.vertical, 6).frame(minHeight: 32)
        }
        .foregroundStyle(PanelPalette.ink)
        .background(PanelPalette.surface)
        .background(PanelWindowProbe { host, _ in window.value = host })
        .overlayPreferenceValue(TerminalDirectoryAnchor.self) { followOverlay($0, inExpanded: false) }
        .onAppear { appeared = true; reconcile() }
        .onDisappear { appeared = false; reconcile() }
        .onChange(of: visible) { reconcile() }
        .onChange(of: connected) { reconcile() }
        .onChange(of: fileIdle) { reconcile() }
        .onChange(of: browser.needsTransferRefresh) { reconcile() }
        .onChange(of: terminalReport) { reconcile() }
        .onChange(of: browser.composeRequest?.token) { reconcile() }
        .onChange(of: browser.followsTerminal) { _, enabled in
            trackTerminalPrompt(enabled)
            reconcile()
        }
        .onChange(of: pendingDrop) { reconcile() }
        .sheet(item: editBinding(inExpanded: false)) { editing in nameSheet(editing) }
        .sheet(isPresented: pathBinding(inExpanded: false)) { pathSheet }
        .sheet(isPresented: $expanded, onDismiss: {
            expandedWindow.value = nil
            resetDrop()
        }) { expandedBrowser }
        .onChange(of: expanded) { followAnchorHovered = false; expandedFollowAnchorHovered = false }
        .accessibilityElement(children: .contain)
    }

    private func editBinding(inExpanded: Bool) -> Binding<NameEdit?> {
        Binding(get: { expanded == inExpanded ? edit : nil }, set: { if expanded == inExpanded { edit = $0 } })
    }

    private func pathBinding(inExpanded: Bool) -> Binding<Bool> {
        Binding(get: { expanded == inExpanded && enteringPath }, set: { if expanded == inExpanded { enteringPath = $0 } })
    }

    private var header: some View {
        HStack(spacing: 2) {
            Text("SFTP").font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text(verbatim: hostName).font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                .lineLimit(1).truncationMode(.middle).help(hostName)
            Spacer(minLength: 0)
            terminalDirectoryControl()
            PanelIconButton("folder.badge.plus", "新建文件夹") { editName(.mkdir) }.disabled(!canMutate)
            PanelIconButton("arrow.up.to.line", "上传文件（可多选）") { chooseUpload() }.disabled(!canSelectFiles || window.value == nil)
            if !selection.isBatch {
                PanelIconButton("arrow.down.to.line", "下载所选文件") {
                    if let selected = selectedFiles.first { chooseDownload([selected]) }
                }.disabled(!canSelectFiles || selectedFiles.isEmpty || window.value == nil)
                PanelIconButton("checklist", "批量下载") { selection.startBatch() }
                    .disabled(!canSelectFiles || directory?.entries.contains(where: { $0.kind == .file }) != true)
            }
            PanelIconButton("arrow.up.left.and.arrow.down.right", "打开放大版 SFTP 文件管理器", action: openExpanded)
                .disabled(!idle || window.value == nil)
        }
    }

    private func openExpanded() {
        guard idle, let host = window.value else { return }
        let hostSize = host.contentView?.bounds.size ?? host.frame.size
        expandedSize = workbenchSheetSize(for: hostSize, minimum: CGSize(width: 524, height: 396),
                                          maximum: CGSize(width: 1120, height: 690))
        remoteFilter = ""
        resetDrop()
        expanded = true
        local.refreshIfNeeded()
    }

    private var expandedBrowser: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "rectangle.split.2x1").font(.system(size: 15)).foregroundStyle(PanelPalette.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("SFTP 文件管理器").font(.system(size: 15, weight: .semibold))
                    Text("在本机与当前 SSH 会话之间传输文件").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
                Spacer(minLength: 8)
                WorkbenchAction("关闭", shortcut: .cancelAction) { expanded = false }
                    .disabled(work != nil || chooser != nil || edit != nil || enteringPath || deleteAlert != nil)
            }.padding(.horizontal, 14).frame(height: 56)
            PanelRule()
            HStack(spacing: 0) {
                LocalSFTPFilePane(browser: local, canUpload: canSelectFiles, canChoose: work == nil && activeWindow != nil,
                                  canDrop: canDownloadInExpanded, upload: sendLocalFiles, chooseFolder: chooseLocalFolder,
                                  dragStore: browser.dragStore, acceptDownload: acceptDownloadDrop)
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                Rectangle().fill(PanelPalette.track).frame(width: 1).accessibilityHidden(true)
                expandedRemotePane.frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            }.frame(maxHeight: .infinity)
            PanelRule()
            HStack(alignment: .center, spacing: 10) {
                if work == nil && !transferActive && feedback == nil && connected && chooser == nil {
                    PanelNote("文件可在双栏间拖放，也可从访达拖到右栏。下载同名文件时会询问如何处理。")
                } else {
                    footer.frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer(minLength: 0)
            }.padding(.horizontal, 13).padding(.vertical, 8).frame(minHeight: 36)
        }
        .frame(width: expandedSize.width, height: expandedSize.height)
        .font(.system(size: 11)).foregroundStyle(PanelPalette.ink).background(PanelPalette.surface)
        .environment(\.fileTableWide, expandedSize.width >= 770)
        .preferredColorScheme(.dark)
        .background(PanelWindowProbe { host, _ in expandedWindow.value = host })
        .modifier(WorkbenchToastHost(center: expandedToasts))
        .sheet(item: editBinding(inExpanded: true)) { editing in nameSheet(editing) }
        .sheet(isPresented: pathBinding(inExpanded: true)) { pathSheet }
        .interactiveDismissDisabled()
        .onChange(of: remoteFilter) { selection.clearItems() }
        .accessibilityElement(children: .contain).accessibilityLabel("SFTP 文件管理器")
    }

    private var expandedRemotePane: some View {
        VStack(alignment: .leading, spacing: 0) {
            FilePaneToolbar(title: hostName, subtitle: "服务器", symbol: "server.rack") {
                terminalDirectoryControl(inExpanded: true)
                PanelIconButton("folder.badge.plus", "新建远端文件夹") { editName(.mkdir) }.disabled(!canMutate)
                PanelIconButton("checklist", selection.isBatch ? "退出远端批量选择" : "批量选取远端文件") {
                    if selection.isBatch { selection.clear() } else { selection.startBatch() }
                }.disabled(!canSelectFiles || directory?.entries.contains(where: { $0.kind == .file }) != true)
            }.zIndex(1)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 2) {
                    PanelIconButton("arrow.up", "远端上一级目录") {
                        if let parent = directory?.parent { begin(.list(parent)) }
                    }.disabled(!fileIdle || directory?.parent == nil)
                    PanelIconButton("house", "返回远端起始目录") { begin(.list("")) }.disabled(!fileIdle)
                    PanelIconButton("arrow.clockwise", "刷新远端目录") { begin(.list(directory?.path ?? "")) }.disabled(!fileIdle)
                    Button {
                        enteringExplicitPath = true
                        manualPath = directory?.path ?? ""
                        enteringPath = true
                    } label: {
                        FilePathLabel(path: directory?.path ?? "未打开远端目录", editable: true)
                    }.buttonStyle(.plain).disabled(!fileIdle).help("输入远端绝对路径")
                        .accessibilityHint("输入远端绝对路径")
                }.padding(.horizontal, 9).frame(height: 33)
                HStack(spacing: 6) {
                    WorkbenchField(label: "筛选远端文件", text: $remoteFilter, placeholder: "筛选文件名", icon: "magnifyingglass")
                    WorkbenchAction(downloadTitle, compact: true) { chooseDownload(selectedFiles) }
                        .disabled(!canDownloadInExpanded || selectedFiles.isEmpty)
                }.padding(.horizontal, 11).padding(.vertical, 6)
                FileTableHead()
                expandedRemoteContents
                paginationBar
            }.modifier(uploadZone(expanded: true))
        }.background(PanelPalette.surface)
            .overlayPreferenceValue(TerminalDirectoryAnchor.self) { followOverlay($0, inExpanded: true) }
            .accessibilityElement(children: .contain).accessibilityLabel("服务器文件")
    }

    private var canDownloadInExpanded: Bool { canSelectFiles && local.destination != nil }

    private var downloadTitle: String {
        let count = selectedFiles.count
        return count > 1 ? "下载 \(count) 项 ←" : "下载到本机 ←"
    }

    @ViewBuilder private var expandedRemoteContents: some View {
        let entries = directory?.entries.filter { fileFilterMatches($0.name, query: remoteFilter) } ?? []
        Group {
            if !connected {
                PanelNote("SSH 会话已断开。")
            } else if directory == nil {
                directoryPlaceholder
            } else if entries.isEmpty {
                PanelNote(directory?.cursor != nil ? "已加载的条目中没有匹配的文件。" : (remoteFilter.isEmpty ? "此文件夹为空。" : "没有匹配的文件。"))
            } else {
                ScrollView {
                    if let directory {
                        LazyVStack(spacing: 1) {
                            ForEach(entries) { entry in fileRow(entry, in: directory, wide: true) }
                        }.padding(4)
                    }
                }.accessibilityLabel("远端文件列表")
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(4).background(PanelPalette.listing)
    }

    private func chooseLocalFolder() {
        guard work == nil, chooser == nil, let host = activeWindow else { return }
        let panel = NSOpenPanel()
        panel.title = "选择本机目录"
        panel.prompt = "打开"
        panel.directoryURL = local.destination
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.resolvesAliases = false
        choose(panel, in: host) { urls in
            if let folder = urls.first { local.open(folder) }
        }
    }

    private func sendLocalFiles(_ files: [LocalSFTPEntry]) {
        guard expanded, canSelectFiles, let directory, !files.isEmpty else { return }
        enqueue(files.filter { $0.kind == .file }.map {
            request(.upload, $0.name, in: directory, url: $0.url, size: $0.size)
        })
    }

    private func uploadZone(expanded inSheet: Bool) -> SFTPDropZone {
        SFTPDropZone(enabled: canSelectFiles && expanded == inSheet, direction: .upload,
                     types: inSheet ? [SFTPDragStore.Kind.local.type, SFTPFileDrop.fileType] : [SFTPFileDrop.fileType],
                     accept: { acceptUploadDrop($0, inSheet: inSheet) })
    }

    private func acceptUploadDrop(_ providers: [NSItemProvider], inSheet: Bool) -> Bool {
        guard canSelectFiles, expanded == inSheet, let destination = directory, !providers.isEmpty else { return false }
        guard providers.count <= TransferQueue.capacity else {
            dropError("一次最多拖入 \(TransferQueue.capacity) 个文件，请分批拖放。")
            return false
        }
        let token = UUID()
        pendingDrop = token
        if inSheet, providers.count == 1, let provider = providers.first,
           provider.hasItemConformingToTypeIdentifier(SFTPDragStore.Kind.local.type) {
            readSelection(provider, kind: .local, token: token) { source in
                guard case let .local(folder, ids) = source, local.destination == folder else {
                    rejectDrop(token, "本机目录已改变，请重新拖放。")
                    return
                }
                let wanted = Set(ids)
                let files = local.entries.filter { $0.isTransferable && wanted.contains($0.id) }
                guard files.count == ids.count else {
                    rejectDrop(token, "所选本机文件已改变，请重新拖放。")
                    return
                }
                prepareUpload(files.map(\.url), to: destination, inSheet: inSheet, token: token)
            }
        } else {
            SFTPFileDrop.read(providers) { urls in
                guard let urls else {
                    rejectDrop(token, "无法读取拖入的本机文件。")
                    return
                }
                prepareUpload(urls, to: destination, inSheet: inSheet, token: token)
            }
        }
        return true
    }

    private func prepareUpload(_ urls: [URL], to destination: RemoteDirectory, inSheet: Bool, token: UUID) {
        guard pendingDrop == token else { return }
        guard !urls.isEmpty, urls.count <= TransferQueue.capacity else {
            rejectDrop(token, "一次最多拖入 \(TransferQueue.capacity) 个文件，请分批拖放。")
            return
        }
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try SFTPFileDrop.regularFiles(urls) }
            }.value
            guard pendingDrop == token else { return }
            guard canSelectFiles, expanded == inSheet, sameDirectory(as: destination.path) else {
                rejectDrop(token, "远端目录或会话已改变，请重新拖放。")
                return
            }
            switch result {
            case let .success(files):
                guard files.allSatisfy({ RemoteEntry.isSafeText(destination.child($0.name)) }) else {
                    rejectDrop(token, "远端目标路径过长或不受支持。")
                    return
                }
                pendingDrop = nil
                enqueue(files.map { request(.upload, $0.name, in: destination, url: $0.url, size: $0.size) })
            case let .failure(error): rejectDrop(token, error.localizedDescription)
            }
        }
    }

    private func acceptDownloadDrop(_ providers: [NSItemProvider]) -> Bool {
        guard expanded, canDownloadInExpanded, let directory, let folder = local.destination,
              providers.count == 1, let provider = providers.first,
              provider.hasItemConformingToTypeIdentifier(SFTPDragStore.Kind.remote.type) else { return false }
        let token = UUID()
        pendingDrop = token
        readSelection(provider, kind: .remote, token: token) { source in
            guard case let .remote(path, ids) = source, expanded, canDownloadInExpanded, local.destination == folder,
                  path.utf8.elementsEqual(directory.path.utf8), sameDirectory(as: path),
                  let current = self.directory else {
                rejectDrop(token, "目录或会话已改变，请重新拖放。")
                return
            }
            let wanted = Set(ids)
            let files = current.entries.filter {
                $0.kind == .file && wanted.contains($0.id) &&
                    RemoteEntry.isSafeName($0.name) && RemoteEntry.isSafeText(current.child($0.name))
            }
            guard files.count == ids.count else {
                rejectDrop(token, "所选远端文件已改变，请重新拖放。")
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
                    rejectDrop(token, "拖放来源与当前会话不匹配，请重新拖放。")
                    return
                }
                let ids: [[UInt8]]
                switch source { case let .local(_, files), let .remote(_, files): ids = files }
                guard !ids.isEmpty, ids.count <= TransferQueue.capacity else {
                    rejectDrop(token, "一次最多拖入 \(TransferQueue.capacity) 个文件，请分批拖放。")
                    return
                }
                resolved(source)
            }
        }
    }

    private func sameDirectory(as path: String) -> Bool {
        directory?.path.utf8.elementsEqual(path.utf8) == true
    }

    private func resetDrop() {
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

    private var location: some View {
        HStack(spacing: 2) {
            PanelIconButton("arrow.up", "上一级目录") {
                if let parent = directory?.parent { begin(.list(parent)) }
            }.disabled(!fileIdle || directory?.parent == nil)
            PanelIconButton("house", "返回远端起始目录") { begin(.list("")) }.disabled(!fileIdle)
            PanelIconButton("arrow.clockwise", "刷新目录") { begin(.list(directory?.path ?? "")) }.disabled(!fileIdle)
            if clipboardForSession != nil {
                PanelIconButton("clipboard", "粘贴到当前目录") { pasteFiles() }.disabled(!canPaste)
            }
            let path = directory?.path
            Text(verbatim: displayPath)
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                .lineLimit(1).truncationMode(.middle).padding(.leading, 4)
                .help(displayPath)
                .workbenchContextMenu(path ?? "远端目录") {
                    guard let path else { return [] }
                    return [
                        WorkbenchPopupItem("复制路径", icon: "link") { copyPath(path) },
                        WorkbenchPopupItem("粘贴到当前目录", icon: "clipboard", enabled: canPaste) { pasteFiles() },
                    ]
                }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private var paginationBar: some View {
        if let directory, directory.cursor != nil {
            PanelRule()
            HStack(spacing: 6) {
                PanelNote(browser.pageInterrupted ? "目录只加载了一部分" : "已加载 \(directory.entries.count) 项 · 部分列表")
                Spacer(minLength: 2)
                if browser.pageInterrupted {
                    WorkbenchAction("重新读取", compact: true) { begin(.list(directory.path)) }.disabled(!fileIdle)
                } else if directory.allowsAnotherPage {
                    WorkbenchAction("加载更多", compact: true) { begin(.nextPage) }.disabled(!fileIdle || needsRefresh)
                } else {
                    PanelNote("已达缓存上限", color: PanelPalette.warning)
                }
            }.padding(.horizontal, 8).padding(.vertical, 4)
        }
    }

    private var displayPath: String {
        if let directory { return directory.path }
        if case let .list(target)? = work { return target.isEmpty ? "远端起始目录" : target }
        return "未打开远端目录"
    }

    private var batchTools: some View {
        let entries = selectedFiles
        let canAct = canMutate && !entries.isEmpty
        return HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                Text("批量选择 · 已勾选 \(entries.count) 项").font(.system(size: 11, weight: .semibold))
                PanelNote("请勾选要下载的文件。")
            }
            Spacer(minLength: 3)
            PanelIconButton("arrow.down.to.line", "下载勾选的文件") { chooseDownload(entries) }
                .disabled(!canSelectFiles || entries.isEmpty || window.value == nil)
            PanelIconButton("plus.square.on.square", "复制勾选的文件") { copyFiles(entries) }.disabled(!canAct)
            PanelIconButton("trash", "删除勾选的文件") { confirmDelete(entries) }.disabled(!canAct || window.value == nil)
            PanelIconButton("xmark", "退出批量选择并清空勾选") { selection.clear() }.disabled(!idle)
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var contents: some View {
        if !connected {
            PanelNote("SSH 连接就绪后可浏览远端文件。").padding(9)
        } else if let directory {
            if directory.entries.isEmpty {
                PanelNote(directory.cursor == nil ? "没有可显示的条目。" : "这批没有可显示的条目，可继续加载。").padding(9)
            } else {
                GeometryReader { proxy in
                    ScrollViewReader { scroll in
                        ScrollView {
                            LazyVStack(spacing: 1) {
                                ForEach(directory.entries) { entry in fileRow(entry, in: directory, listWidth: proxy.size.width) }
                            }.padding(4)
                        }.accessibilityLabel("远端文件")
                        .onChange(of: browser.located?.token, initial: true) { _, _ in
                            if let located = browser.located { scroll.scrollTo(located.entry, anchor: .center) }
                        }
                    }
                }
            }
        } else {
            directoryPlaceholder
        }
    }

    private var directoryPlaceholder: some View {
        let loading = work?.isListing == true
        return VStack(spacing: 6) {
            Image(systemName: loading ? "folder" : "folder.badge.questionmark")
                .font(.system(size: 15, weight: .medium)).foregroundStyle(PanelPalette.accent)
                .frame(width: 30, height: 30)
                .background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 7))
                .accessibilityHidden(true)
            Text(loading ? (cancelling ? "正在取消…" : "正在读取目录") : "未打开远端目录")
                .font(.system(size: 11, weight: .semibold))
            if loading && !cancelling {
                WorkbenchActivityLine().frame(width: 73).padding(.top, 2)
                PanelNote("可先切换到其他会话。")
            } else if !loading && feedback != nil {
                WorkbenchAction("重试", compact: true) { begin(.list(browser.lastListPath)) }.disabled(!fileIdle)
            }
        }
        .multilineTextAlignment(.center).padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fileRow(_ entry: RemoteEntry, in directory: RemoteDirectory, wide: Bool = false, listWidth: CGFloat = 0) -> some View {
        fileRowContent(entry, in: directory, wide: wide, listWidth: listWidth).help(entry.metadataHelp)
    }

    @ViewBuilder private func fileRowContent(_ entry: RemoteEntry, in directory: RemoteDirectory, wide: Bool, listWidth: CGFloat) -> some View {
        switch entry.kind {
        case .folder:
            let path = directory.child(entry.name)
            Button { begin(.list(path)) } label: { rowLabel(entry, wide: wide, listWidth: listWidth) }
                .buttonStyle(PanelRowStyle(selected: false, wide: wide)).disabled(!fileIdle || !Self.canBrowse(path))
                .accessibilityHint("打开此文件夹。右键查看文件夹操作。")
                .workbenchContextMenu(entry.name) {
                    [
                        WorkbenchPopupItem("打开文件夹", icon: "folder", enabled: fileIdle && Self.canBrowse(path)) { begin(.list(path)) },
                        WorkbenchPopupItem("复制路径", icon: "link", enabled: available && Self.canBrowse(path)) { copyPath(path) },
                        WorkbenchPopupItem("粘贴到此文件夹", icon: "clipboard", enabled: canPaste(in: path)) { pasteFiles(in: path) },
                    ]
                }
        case .file:
            let selected = selection.contains(entry.id)
            let canEditText = canMutate && !selection.isBatch
            let editText: @MainActor @Sendable () -> Void = { begin(.editText(name: entry.name, path: directory.child(entry.name))) }
            Button { browser.located = nil; selection.select(entry.id) } label: {
                HStack(spacing: 5) {
                    if selection.isBatch {
                        Image(systemName: selected ? "checkmark.square.fill" : "square")
                            .font(.system(size: 11)).foregroundStyle(selected ? PanelPalette.accent : PanelPalette.muted)
                            .accessibilityHidden(true)
                    }
                    rowLabel(entry, wide: wide, listWidth: listWidth)
                }
            }
            .buttonStyle(PanelRowStyle(selected: selected, wide: wide))
            .disabled(!canSelectFiles)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityHint(selection.isBatch ? "切换此文件的勾选状态" :
                "单击选择，双击尝试以文本打开。")
            .simultaneousGesture(TapGesture(count: 2).onEnded { editText() }, including: canEditText ? .all : .none)
            .modifier(SFTPDragSource(enabled: wide && canDownloadInExpanded, provider: {
                guard canDownloadInExpanded else { return NSItemProvider() }
                let ids = selection.isBatch && selection.contains(entry.id) ? selectedFiles.map(\.id) : [entry.id]
                return browser.dragStore.provider(for: .remote(path: directory.path, files: ids))
            }))
            .workbenchContextMenu(entry.name) {
                [WorkbenchPopupItem("以文本打开", icon: "square.and.pencil", enabled: canEditText, action: editText)] + [
                    WorkbenchPopupItem(wide ? "下载到本机当前目录" : "下载", icon: "arrow.down.to.line",
                                       enabled: wide ? canDownloadInExpanded : canSelectFiles && activeWindow != nil) { chooseDownload([entry]) },
                    WorkbenchPopupItem("重命名", icon: "pencil", enabled: canMutate) { editName(.rename(entry)) },
                    WorkbenchPopupItem("复制", icon: "plus.square.on.square", enabled: canMutate) { copyFiles([entry]) },
                    WorkbenchPopupItem("复制路径", icon: "link", enabled: available) { copyPath(directory.child(entry.name)) },
                    WorkbenchPopupItem("粘贴到当前目录", icon: "clipboard", enabled: canPaste) { pasteFiles() },
                    WorkbenchPopupItem("删除…", icon: "trash", enabled: canMutate && activeWindow != nil,
                                       destructive: true, separator: true) { confirmDelete([entry]) },
                ]
            }
        case .link, .unknown:
            let located = browser.located?.entry == entry.id
            rowLabel(entry, wide: wide, listWidth: listWidth).padding(.horizontal, 5).frame(minHeight: wide ? 28 : 23)
                .foregroundStyle(PanelPalette.muted)
                .background(located ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 4))
                .accessibilityAddTraits(located ? .isSelected : [])
        }
    }

    @ViewBuilder private func rowLabel(_ entry: RemoteEntry, wide: Bool, listWidth: CGFloat) -> some View {
        if wide {
            FileTableRow(name: entry.name, kind: entry.kind, size: entry.size, modified: entry.modified, metadataHelp: entry.metadataHelp)
        } else {
            compactRowLabel(entry, listWidth: listWidth)
        }
    }

    private func compactRowLabel(_ entry: RemoteEntry, listWidth: CGFloat) -> some View {
        HStack(spacing: 6) {
            Image(systemName: entry.kind.symbol)
                .foregroundStyle(entry.kind == .folder ? PanelPalette.accent : PanelPalette.muted)
                .frame(width: 13).accessibilityHidden(true)
            Text(verbatim: entry.name).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            if listWidth >= 305 {
                fileMetadata(entry.modified?.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute()) ?? "—", width: 92)
            }
            if listWidth >= 396 {
                fileMetadata(entry.ownerText ?? "—", width: 84)
            }
            fileMetadata(entry.kind == .file ? entry.size.map {
                ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file)
            } ?? "—" : "", width: 65, alignment: .trailing)
            if entry.kind == .folder {
                Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(PanelPalette.muted)
                    .accessibilityHidden(true)
            }
        }
        .font(.system(size: 11)).frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine).accessibilityLabel(Text(verbatim: "\(entry.name)，\(entry.kind.caption)"))
        .accessibilityValue(Text(verbatim: entry.fileAttributes))
    }

    private func fileMetadata(_ text: String, width: CGFloat, alignment: Alignment = .leading) -> some View {
        Text(verbatim: text).font(.system(size: 10)).monospacedDigit().foregroundStyle(PanelPalette.muted)
            .lineLimit(1).frame(width: width, alignment: alignment)
    }

    @ViewBuilder private var footer: some View {
        if let work {
            if let status = transferStatus, let (activity, count) = work.transferDisplay, !reloading {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        PanelNote(cancelling ? "正在停止传输…" : (work.isTextEdit ? activity : "\(activity) \(status.index + 1) / \(count)"))
                        Spacer(minLength: 0)
                        cancelButton
                    }
                    Text(verbatim: status.name).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                        .help(status.name)
                    FileTransferMeter(fraction: status.fraction).accessibilityHidden(true)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        PanelNote(status.detail)
                        if let percent = status.percent {
                            Spacer(minLength: 0)
                            Text(verbatim: percent).font(.system(size: 10, weight: .semibold))
                                .fixedSize().foregroundStyle(PanelPalette.ink)
                        }
                    }
                    .monospacedDigit()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("当前文件传输进度")
                    .accessibilityValue(status.percent.map { "\($0)，\(status.detail)" } ?? status.detail)
                }
            } else if directory == nil && work.isListing {
                HStack {
                    Spacer(minLength: 0)
                    cancelButton
                }
            } else {
                HStack(spacing: 6) {
                    if !cancelling { WorkbenchActivityLine().frame(width: 27) }
                    PanelNote(cancelling ? "正在取消…" : (reloading ? "正在刷新目录…" : (browser.textStage ?? work.activity)))
                    Spacer(minLength: 0)
                    cancelButton
                }
            }
        } else if chooser != nil {
            PanelNote("等待选择本机文件或目录。")
        } else if !connected {
            PanelNote("未连接")
        } else if let feedback {
            PanelNote(feedback.message, color: feedback.color)
        } else if transferActive {
            PanelNote("本会话正在传输文件")
        } else if let clipboard = clipboardForSession {
            PanelNote(canPaste ? "已复制 \(clipboard.names.count) 个文件，可粘贴到此目录。" : "已复制 \(clipboard.names.count) 个文件。打开另一个目录以粘贴。")
        } else {
            PanelNote("右键点击普通文件可查看操作。")
        }
    }

    private var cancelButton: some View {
        WorkbenchAction("取消", compact: true) { cancelWork() }.disabled(cancelling)
    }

    private func reconcile() {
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

    private func locateComposeFile() {
        guard let request = browser.composeRequest else { return }
        browser.composeRequest = nil
        guard fileIdle, pendingDrop == nil, !expanded else {
            feedback = FileFeedback("SFTP 正忙，完成当前操作后可重新定位。", color: PanelPalette.warning)
            return
        }
        guard Self.canBrowse(request.path.path), RemoteEntry.isSafeName(request.path.name) else {
            feedback = FileFeedback("Compose 标记中的路径无法在 SFTP 安全浏览。", color: PanelPalette.warning)
            return
        }
        begin(.locateCompose(request.path))
    }

    private func cancelWork() {
        guard let task = browser.task, !cancelling else { return }
        browser.cancelling = true
        task.cancel()
    }

    private func begin(_ operation: FileWork) {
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
                    _ = try await model.sshTool(session, operation: 2, path: path)
                case let .rename(source, dest):
                    _ = try await model.sshTool(session, operation: 3, path: source, other: dest)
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
                feedback = operation.success.map { FileFeedback($0, color: PanelPalette.good) }
            } catch {
                guard connected else { return }
                let cancelled = Task.isCancelled || error is CancellationError
                if case .nextPage = operation {
                    browser.pageInterrupted = true
                    feedback = FileFeedback(cancelled ? "已取消后续读取，保留已加载的目录。" : "无法继续读取，已保留部分列表。\(error.localizedDescription)",
                                            color: PanelPalette.warning)
                    return
                }
                if operation.changesRemote {
                    browser.needsRefresh = true
                    selection.clear()
                }
                if changeConfirmed {
                    let reason = cancelled ? "已取消刷新，请手动刷新目录。" : "刷新目录失败：\(listingFailure(error))"
                    feedback = FileFeedback("\(operation.success ?? "远端操作已完成。") \(reason)", color: PanelPalette.warning)
                } else if cancelled {
                    var message = "操作已取消。"
                    if operation.changesRemote { message += "请刷新目录确认结果。" }
                    feedback = FileFeedback(message, color: PanelPalette.warning)
                } else {
                    var message: String
                    if case .locateCompose = operation {
                        message = "未能定位 Compose 配置文件：\((error as? PanelProblem)?.message ?? listingFailure(error))"
                    } else { message = operation.isListing ? listingFailure(error) : error.localizedDescription }
                    if operation.changesRemote { message += " 请刷新目录确认远端状态。" }
                    feedback = FileFeedback(message, color: PanelPalette.error)
                }
            }
        }
    }

    private func load(_ path: String) async throws {
        browser.located = nil
        browser.lastListPath = path
        if directory?.cursor != nil { browser.pageInterrupted = true }
        let bytes = try await model.sshTool(session, operation: 9, path: path)
        try Task.checkCancellation()
        let parsed = try RemoteDirectory(bytes)
        guard connected else { throw CancellationError() }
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
                guard entry.kind == .file || entry.kind == .link else { throw PanelProblem("标记路径不是可定位的文件。") }
                selection.select(entry.id)
                browser.located = (UUID(), entry.id)
                return
            }
            guard let directory, directory.cursor != nil else { throw PanelProblem("远端目录中找不到该文件。") }
            guard page < 7, directory.allowsAnotherPage, ContinuousClock.now < deadline else { break }
            do { try await loadNextPage() }
            catch { browser.pageInterrupted = true; throw error }
        }
        throw PanelProblem("目录较大，已保留已加载的条目。可继续加载以查找该文件。")
    }

    private func loadNextPage() async throws {
        guard let current = directory, let cursor = current.cursor, current.allowsAnotherPage, !browser.pageInterrupted else { return }
        let bytes = try await model.sshTool(session, operation: 9, other: cursor)
        try Task.checkCancellation()
        let page = try RemoteDirectory(bytes)
        guard connected else { throw CancellationError() }
        browser.directory = try current.appending(page)
    }

    private func performRemoteBatch(_ batch: RemoteFileBatch, remoteDirectory: String?) async {
        let result = await SFTPTransferBatch.run(batch.items, name: { $0.name }, starting: { index, item in
            if batch.isCopy { transferStatus = FileTransferStatus(index: index, name: item.name) }
        }, transfer: { item in
            guard connected else { throw CancellationError() }
            if let dest = item.destination {
                _ = try await model.sshTool(session, operation: 7, path: item.path, other: dest) { progress in
                    transferStatus?.progress = progress
                }
            } else {
                _ = try await model.sshTool(session, operation: 6, path: item.path)
            }
        })
        await finishBatch(result, total: batch.items.count, label: batch.isCopy ? "复制" : "删除",
                          refresh: remoteDirectory, mayLeaveTemp: batch.isCopy)
        if batch.isCopy, available, !result.cancelled, !Task.isCancelled, result.completed == batch.items.count {
            toasts?.show(.pasted("已粘贴 \(result.completed) 个文件"))
        }
    }

    private func finishBatch(_ result: SFTPTransferBatch.Outcome, total: Int, label: String = "传输",
                             refresh remoteDirectory: String?, mayLeaveTemp: Bool) async {
        guard connected else { return }
        var message = result.summary(total: total, label: label)
        var color = result.failed > 0 ? PanelPalette.error : (result.cancelled || result.skipped > 0 ? PanelPalette.warning : PanelPalette.good)
        if let remoteDirectory {
            browser.needsRefresh = true
            selection.clear()
            if result.cancelled {
                message += " 请刷新目录确认远端结果。"
            } else {
                browser.reloading = true
                do { try await load(remoteDirectory) }
                catch {
                    message += Task.isCancelled ? " 已取消刷新，请手动刷新目录。" : " 刷新目录失败：\(listingFailure(error))"
                    if result.failed == 0 { color = PanelPalette.warning }
                }
                if result.failed > 0 { message += " 请核对远端结果。" }
            }
            if mayLeaveTemp && (result.cancelled || result.failed > 0) { message += " 服务器可能留有临时文件。" }
        }
        feedback = FileFeedback(message, color: color)
    }

    private func listingFailure(_ error: any Error) -> String {
        "读取目录失败：\(error.localizedDescription)"
    }

    private func editName(_ editing: NameEdit) {
        guard canMutate else { return }
        name = editing.entry?.name ?? ""
        edit = editing
    }

    private func nameSheet(_ editing: NameEdit) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(editing.title).font(.headline)
            WorkbenchField(label: editing.entry == nil ? "文件夹名称" : "新文件名", text: $name,
                           placeholder: editing.entry == nil ? "文件夹名称" : "新文件名", autofocus: true)
            Text("只输入名称，不要输入路径。不会覆盖现有条目。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { edit = nil }
                WorkbenchAction(editing.entry == nil ? "新建" : "重命名", primary: true, shortcut: .defaultAction) {
                    guard available, !transferActive, let directory else { return }
                    let destination = directory.child(name)
                    guard RemoteEntry.isSafeName(name), destination.utf8.count <= 4096 else { return }
                    edit = nil
                    if let entry = editing.entry { begin(.rename(directory.child(entry.name), destination)) }
                    else { begin(.mkdir(destination)) }
                }
                .disabled(transferActive || !RemoteEntry.isSafeName(name) || directory.map { $0.child(name).utf8.count > 4096 } != false ||
                          editing.entry.map { $0.name.utf8.elementsEqual(name.utf8) } == true)
            }
        }.padding(16).frame(width: 340).background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
    }

    private func chooseUpload() {
        guard canSelectFiles, let directory, let host = window.value else { return }
        let panel = NSOpenPanel()
        panel.title = "上传文件"
        panel.prompt = "上传"
        panel.message = "选择要上传到当前远端目录的文件。同名条目会被跳过，不会覆盖。"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        choose(panel, in: host) { urls in
            enqueue(urls.map { request(.upload, $0.lastPathComponent, in: directory, url: $0, size: nil) })
        }
    }

    private func chooseDownload(_ entries: [RemoteEntry]) {
        guard canSelectFiles, !entries.isEmpty, let directory else { return }
        if expanded {
            if let folder = local.destination { download(entries, from: directory, into: folder) }
            return
        }
        guard let host = window.value else { return }
        let panel = NSOpenPanel()
        panel.title = entries.count == 1 ? "下载 \(entries[0].name)" : "下载 \(entries.count) 个文件"
        panel.prompt = "下载到此处"
        panel.message = "选择保存所选文件的本机文件夹。若有同名条目，将询问如何处理。"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        choose(panel, in: host) { urls in
            if let folder = urls.first { download(entries, from: directory, into: folder) }
        }
    }

    private func download(_ entries: [RemoteEntry], from directory: RemoteDirectory, into folder: URL) {
        enqueue(entries.map { request(.download, $0.name, in: directory, url: folder, size: $0.size) })
    }

    private func request(_ direction: TransferRequest.Direction, _ name: String, in directory: RemoteDirectory,
                         url: URL, size: UInt64?) -> TransferRequest {
        TransferRequest(session: session, profileID: profileID, hostName: hostName, direction: direction,
                        name: name, remotePath: directory.child(name), remoteDirectory: directory.path,
                        localURL: url, sizeHint: size)
    }

    private func enqueue(_ requests: [TransferRequest]) {
        guard canSelectFiles, !requests.isEmpty else { return }
        do {
            try model.transfers.enqueue(requests) { [weak browser] job in browser?.transferSettled(job) }
            selection.clear()
            feedback = nil
            toasts?.show(.init(text: "已加入传输队列（\(requests.count) 项）", icon: "arrow.up.arrow.down"))
        } catch { feedback = FileFeedback(error.localizedDescription, color: PanelPalette.error) }
    }

    private func copyFiles(_ entries: [RemoteEntry]) {
        guard canMutate, let directory, !entries.isEmpty else { return }
        clipboard = SFTPRemoteClipboard(session: session, directory: directory.path, names: entries.map(\.name))
        toasts?.show(.copied("已复制 \(entries.count) 个文件，可在远端目录粘贴"))
        feedback = nil
        if selection.isBatch { selection.clear() }
    }

    private func pasteFiles(in target: String? = nil) {
        guard let path = target ?? directory?.path, canPaste(in: path), let clipboard = clipboardForSession,
              let items = clipboard.pastes(in: path, session: session) else { return }
        begin(.remote(RemoteFileBatch(items: items, isCopy: true)))
    }

    private func copyPath(_ path: String) {
        guard available, Self.canBrowse(path) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setString(path, forType: .string) {
            toasts?.show(.copied("已复制远端路径"))
        }
    }

    private func confirmDelete(_ entries: [RemoteEntry]) {
        guard canMutate, let host = activeWindow, let directory, !entries.isEmpty else { return }
        let items = entries.map { RemoteFileBatch.Item(name: $0.name, path: directory.child($0.name), destination: nil) }
        guard items.allSatisfy({ RemoteEntry.isSafeText($0.path) }) else {
            feedback = FileFeedback("文件路径超出长度上限。", color: PanelPalette.error)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = items.count == 1 ? "永久删除此远端文件？" : "永久删除 \(items.count) 个远端文件？"
        let target = items.count == 1 ? items[0].path : directory.path
        alert.informativeText = "\(target)\n\n只删除选中的普通文件，不会移入废纸篓，也无法撤销。"
        let delete = alert.addButton(withTitle: "删除")
        delete.hasDestructiveAction = true
        // Return and Escape both choose the safe action.
        delete.keyEquivalent = ""
        let cancel = alert.addButton(withTitle: "取消")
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

    private func choose(_ panel: NSOpenPanel, in host: NSWindow, picked: @escaping @MainActor ([URL]) -> Void) {
        chooser = panel
        panel.beginSheetModal(for: host) { [weak panel] response in
            guard let panel, chooser === panel else { return }
            chooser = nil
            guard available else { return }
            if response == .OK, !panel.urls.isEmpty { picked(panel.urls) }
            else { feedback = FileFeedback("已取消选择本机位置。", color: PanelPalette.muted) }
        }
    }


}

// The local pane is only browsed while the user is in the file manager. An unreadable
// folder leaves the last successful listing visible; it is never used as a destination.
@MainActor @Observable
final class LocalSFTPBrowser {
    private(set) var folder: URL?
    @ObservationIgnored private var refreshAfterLoad: URL?
    private(set) var entries: [LocalSFTPEntry] = []
    private(set) var loading = false
    private(set) var failure: String?
    var selection = SFTPSelection()
    var query = "" { didSet { if oldValue != query { selection.clearItems() } } }

    var destination: URL? { loading ? nil : folder }
    var parent: URL? {
        guard let folder, folder.path != "/" else { return nil }
        return folder.deletingLastPathComponent()
    }
    var selectedFiles: [LocalSFTPEntry] { entries.filter { $0.isTransferable && selection.contains($0.id) } }
    private static var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    func refreshIfNeeded() { if folder == nil { home() } }
    func home() { open(Self.home) }
    func refresh() { open(folder ?? Self.home) }

    fileprivate func refreshIfShowing(_ requested: URL) {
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

    private nonisolated static func list(_ folder: URL) throws -> [LocalSFTPEntry] {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let folderValues = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard folderValues.isDirectory == true, folderValues.isSymbolicLink == false else {
            throw PanelProblem("请选择本机普通文件夹。")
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
    fileprivate let kind: RemoteEntry.Kind
    let size: UInt64?
    let modified: Date?
    var id: [UInt8] { Array(name.utf8) }
    var isTransferable: Bool { kind == .file && RemoteEntry.isSafeName(name) }
}

@MainActor
private struct LocalSFTPFilePane: View {
    @Bindable var browser: LocalSFTPBrowser
    let canUpload: Bool
    let canChoose: Bool
    let canDrop: Bool
    let upload: @MainActor ([LocalSFTPEntry]) -> Void
    let chooseFolder: @MainActor () -> Void
    let dragStore: SFTPDragStore
    let acceptDownload: @MainActor ([NSItemProvider]) -> Bool

    private var canBrowse: Bool { canChoose && !browser.loading }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            FilePaneToolbar(title: "本机", subtitle: "此 Mac", symbol: "laptopcomputer") {
                PanelIconButton("folder", "选择本机目录", action: chooseFolder).disabled(!canBrowse)
                PanelIconButton("checklist", browser.selection.isBatch ? "退出本机批量选择" : "批量选取本机文件") {
                    if browser.selection.isBatch { browser.selection.clear() } else { browser.selection.startBatch() }
                }.disabled(!canBrowse || !browser.entries.contains(where: \.isTransferable))
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 2) {
                    PanelIconButton("arrow.up", "本机上一级目录") {
                        if let parent = browser.parent { browser.open(parent) }
                    }.disabled(!canBrowse || browser.parent == nil)
                    PanelIconButton("house", "返回本机个人目录") { browser.home() }.disabled(!canBrowse)
                    PanelIconButton("arrow.clockwise", "刷新本机目录") { browser.refresh() }.disabled(!canBrowse)
                    FilePathLabel(path: browser.folder?.path ?? "未打开本机目录")
                }.padding(.horizontal, 9).frame(height: 33)
                HStack(spacing: 6) {
                    WorkbenchField(label: "筛选本机文件", text: $browser.query, placeholder: "筛选文件名", icon: "magnifyingglass")
                    let files = browser.selectedFiles
                    WorkbenchAction(files.count > 1 ? "上传 \(files.count) 项 →" : "上传到服务器 →", compact: true) { upload(files) }
                        .disabled(!canUpload || !canBrowse || files.isEmpty)
                }.padding(.horizontal, 11).padding(.vertical, 6)
                FileTableHead()
                VStack(alignment: .leading, spacing: 3) {
                    if let failure = browser.failure {
                        PanelNote(failure, color: PanelPalette.warning).padding(7)
                    }
                    localContents
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(4).background(PanelPalette.listing)
            }.modifier(SFTPDropZone(enabled: canDrop && canBrowse, direction: .download,
                                    types: [SFTPDragStore.Kind.remote.type], accept: acceptDownload))
        }.background(PanelPalette.surface)
            .accessibilityElement(children: .contain).accessibilityLabel("本机文件")
    }

    @ViewBuilder private var localContents: some View {
        let listed = browser.entries.filter { fileFilterMatches($0.name, query: browser.query) }
        if browser.loading {
            PanelNote("正在读取本机目录…").padding(7)
        } else if listed.isEmpty {
            if browser.failure == nil {
                PanelNote(browser.query.isEmpty ? "此文件夹为空。" : "没有匹配的文件。").padding(7)
            }
        } else {
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(listed) { entry in localRow(entry) }
                }.padding(4)
            }.accessibilityLabel("本机文件列表")
        }
    }

    @ViewBuilder private func localRow(_ entry: LocalSFTPEntry) -> some View {
        let selected = browser.selection.contains(entry.id)
        let label = FileTableRow(name: entry.name, kind: entry.kind, size: entry.size, modified: entry.modified,
                                 marked: browser.selection.isBatch && entry.isTransferable ? selected : nil)
        if entry.kind == .folder {
            Button { browser.open(entry.url) } label: { label }
                .buttonStyle(PanelRowStyle(selected: false, wide: true)).disabled(!canBrowse)
                .accessibilityHint("打开本机文件夹")
        } else if entry.isTransferable {
            Button { browser.selection.select(entry.id) } label: { label }
                .buttonStyle(PanelRowStyle(selected: selected, wide: true)).disabled(!canBrowse)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .modifier(SFTPDragSource(enabled: canBrowse && canUpload, provider: {
                    guard canBrowse, canUpload, let folder = browser.destination else { return NSItemProvider() }
                    let ids = browser.selection.isBatch && selected ? browser.selectedFiles.map(\.id) : [entry.id]
                    return dragStore.provider(for: .local(folder: folder, files: ids))
                }))
                .workbenchContextMenu(entry.name) {
                    [WorkbenchPopupItem("上传到服务器当前目录", icon: "arrow.up.to.line", enabled: canBrowse && canUpload) {
                        upload([entry])
                    }]
                }
        } else {
            label.padding(.horizontal, 5).frame(minHeight: 28)
                .foregroundStyle(PanelPalette.muted)
                .help(entry.kind == .link ? "不跟随本机符号链接" : "不支持传输此条目")
        }
    }
}

private func fileFilterMatches(_ name: String, query: String) -> Bool {
    query.isEmpty || name.localizedStandardContains(query)
}

private struct FilePaneToolbar<Actions: View>: View {
    let title: String
    let subtitle: String
    let symbol: String
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(PanelPalette.accent)
                .frame(width: 26, height: 26).background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 6))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader)
                Text(subtitle).font(.system(size: 10)).foregroundStyle(PanelPalette.muted).lineLimit(1)
            }
            Spacer(minLength: 0)
            HStack(spacing: 0) { actions }
        }.padding(.horizontal, 11).frame(height: 44)
    }
}

private struct TerminalDirectoryAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

private struct TerminalDirectoryControl: View {
    let canJump: Bool
    @Binding var following: Bool
    let jump: @MainActor () -> Void
    let hover: (Bool) -> Void

    var body: some View {
        Button(action: jump) {
            Image(systemName: following ? "arrow.triangle.2.circlepath" : "terminal")
                .font(.system(size: 11)).frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).controlSize(.small).foregroundStyle(PanelPalette.accent)
        .disabled(!canJump)
        .overlay { DirectoryButtonTracking(hover: hover) }
        .anchorPreference(key: TerminalDirectoryAnchor.self, value: .bounds) { $0 }
        .padding(2)
        .accessibilityLabel("跳转到终端当前目录")
        .accessibilityValue(following ? "自动跟随已开启" : "自动跟随已关闭")
        .accessibilityAction(named: Text(following ? "关闭自动跟随" : "开启自动跟随")) { following.toggle() }
    }
}

/// Track the button's visible native bounds, independent of the floating card's layout.
private struct DirectoryButtonTracking: NSViewRepresentable {
    let hover: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView { TrackingView() }
    func updateNSView(_ view: TrackingView, context: Context) { view.hover = hover }

    final class TrackingView: NSView {
        var hover: ((Bool) -> Void)?
        private var area: NSTrackingArea?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            // A SwiftUI host's visibleRect can extend beyond this representable's bounds.
            let rect = bounds.intersection(visibleRect)
            guard area?.rect != rect else { return }
            if let area { removeTrackingArea(area) }
            area = nil
            guard !rect.isEmpty else { return }
            let tracking = NSTrackingArea(rect: rect, options: [.mouseEnteredAndExited, .activeInKeyWindow],
                                          owner: self, userInfo: nil)
            addTrackingArea(tracking)
            area = tracking
        }
        override func mouseEntered(with event: NSEvent) {
            guard bounds.intersection(visibleRect).contains(convert(event.locationInWindow, from: nil)) else { return }
            hover?(true)
        }
        override func mouseExited(with event: NSEvent) { hover?(false) }
    }
}

private struct TerminalDirectoryFollowCard: View {
    let anchorHovered: Bool
    @Binding var following: Bool
    let width: CGFloat
    @State private var cardHovered = false
    @State private var revealed = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            if revealed {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("自动跟随终端目录", isOn: $following).toggleStyle(.switch).controlSize(.mini)
                    Text("仅当前 Shell · 无法识别时可手动跳转")
                        .font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                }
                .font(.system(size: 11)).padding(9).frame(width: width, alignment: .leading)
                .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(PanelPalette.track) }
                .shadow(color: .black.opacity(0.35), radius: 7, y: 3)
                .contentShape(Rectangle()).onHover { cardHovered = $0 }
            }
        }
        .task(id: anchorHovered || cardHovered) {
            if anchorHovered || cardHovered { revealed = true }
            else {
                do { try await Task.sleep(for: .milliseconds(140)); revealed = false }
                catch {} // Let the pointer cross the two-point gap into the card.
            }
        }
    }
}

private struct FilePathLabel: View {
    let path: String
    var editable = false

    var body: some View {
        HStack(spacing: 5) {
            Text(verbatim: path).font(.system(size: 10, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            if editable { Image(systemName: "pencil").font(.system(size: 9)).accessibilityHidden(true) }
        }
        .foregroundStyle(PanelPalette.muted).padding(.horizontal, 7).frame(height: 23)
        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4)).help(path)
    }
}

private enum FileTableWidth: EnvironmentKey { static let defaultValue = true }

private extension EnvironmentValues {
    var fileTableWide: Bool {
        get { self[FileTableWidth.self] }
        set { self[FileTableWidth.self] = newValue }
    }
}

private enum FileColumns {
    static let date: CGFloat = 105
    static let size: CGFloat = 67
    static let kind: CGFloat = 44
    static let spacing: CGFloat = 7
}

private struct FileTableHead: View {
    @Environment(\.fileTableWide) private var wide

    var body: some View {
        VStack(spacing: 0) {
            PanelRule()
            HStack(spacing: FileColumns.spacing) {
                Text("名称").frame(maxWidth: .infinity, alignment: .leading)
                if wide { Text("修改日期").frame(width: FileColumns.date, alignment: .leading) }
                Text("大小").frame(width: FileColumns.size, alignment: .trailing)
                if wide { Text("类型").frame(width: FileColumns.kind, alignment: .leading).padding(.leading, 6) }
            }.padding(.horizontal, 13).frame(height: 26)
                .font(.system(size: 10, weight: .semibold)).foregroundStyle(PanelPalette.muted)
            PanelRule()
        }.background(PanelPalette.track.opacity(0.28)).accessibilityHidden(true)
    }
}

private struct FileTableRow: View {
    @Environment(\.fileTableWide) private var wide
    let name: String
    let kind: RemoteEntry.Kind
    let size: UInt64?
    let modified: Date?
    var marked: Bool?
    var metadataHelp: String?

    var body: some View {
        HStack(spacing: FileColumns.spacing) {
            HStack(spacing: 6) {
                if let marked {
                    Image(systemName: marked ? "checkmark.square.fill" : "square")
                        .foregroundStyle(marked ? PanelPalette.accent : PanelPalette.muted).accessibilityHidden(true)
                }
                Image(systemName: kind.symbol).foregroundStyle(kind == .folder ? PanelPalette.accent : PanelPalette.muted)
                    .frame(width: 14).accessibilityHidden(true)
                Text(verbatim: name).lineLimit(1).truncationMode(.middle).help(metadataHelp ?? name)
            }.frame(maxWidth: .infinity, alignment: .leading)
            if wide {
                Text(verbatim: modified?.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute()) ?? "—")
                    .frame(width: FileColumns.date, alignment: .leading).monospacedDigit().foregroundStyle(PanelPalette.muted)
            }
            Text(verbatim: size.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file) } ?? "—")
                .frame(width: FileColumns.size, alignment: .trailing).monospacedDigit().foregroundStyle(PanelPalette.muted)
            if wide {
                Text(typeName).frame(width: FileColumns.kind, alignment: .leading).padding(.leading, 6)
                    .foregroundStyle(PanelPalette.muted)
            }
        }.lineLimit(1).accessibilityElement(children: .combine)
            .accessibilityLabel(Text(verbatim: "\(name)，\(kind.caption)"))
            .accessibilityValue(Text(verbatim: size.map { "\($0) 字节" } ?? ""))
    }

    private var typeName: String {
        switch kind {
        case .folder: "文件夹"
        case .file:
            if let dot = name.lastIndex(of: "."), dot != name.startIndex, name.index(after: dot) != name.endIndex {
                String(name[name.index(after: dot)...])
            } else { "文件" }
        case .link: "链接"
        case .unknown: "其他"
        }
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

private enum FileWork {
    case list(String), nextPage, mkdir(String), rename(String, String), remote(RemoteFileBatch)
    case editText(name: String, path: String)
    case locateCompose(DockerComposePath)

    var isListing: Bool { switch self { case .list, .nextPage, .locateCompose: true; default: false } }
    var isTextEdit: Bool { if case .editText = self { return true }; return false }
    var changesRemote: Bool {
        switch self { case .mkdir, .rename: true; default: false }
    }
    var transferDisplay: (String, Int)? {
        switch self {
        case let .remote(batch) where batch.isCopy: ("正在复制", batch.items.count)
        case .editText: ("正在下载文本", 1)
        default: nil
        }
    }
    var activity: String {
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
    var success: String? {
        switch self {
        case .list, .nextPage, .remote, .editText: nil
        case .locateCompose: "已在 SFTP 定位 Compose 配置文件。"
        case .mkdir: "文件夹已新建。"
        case .rename: "文件已重命名。"
        }
    }
}

/// Linear, byte-proportional fill. An unknown total keeps the track empty.
struct FileTransferMeter: View {
    let fraction: Double?

    var body: some View {
        GeometryReader { geometry in
            Rectangle().fill(PanelPalette.track)
                .overlay(alignment: .leading) {
                    Rectangle().fill(PanelPalette.accent)
                        .frame(width: geometry.size.width * (fraction ?? 0))
                }
                .clipShape(Capsule())
        }
        .frame(height: 5)
        .transaction { $0.disablesAnimations = true; $0.animation = nil }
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
        guard let progress else { return "正在准备传输…" }
        let copied = Self.format(progress.copied)
        guard let total = progress.total else { return "已传输 \(copied) · 总大小未知" }
        if progress.copied == total { return "\(copied) / \(Self.format(total)) · 等待确认" }
        return "\(copied) / \(Self.format(total))"
    }

    private static func format(_ bytes: UInt64) -> String {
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

        func summary(total: Int, label: String = "传输") -> String {
            let prefix = cancelled ? "已停止。" : "\(label)结束。"
            var message = "\(prefix) 完成 \(completed) / \(total) 个"
            if skipped > 0 { message += "，同名跳过 \(skipped) 个（未覆盖）" }
            if failed > 0 { message += "，失败 \(failed) 个" }
            if cancelled { message += "，未完成 \(total - completed - skipped - failed) 个" }
            if let firstFailure { message += "。\(firstFailure)" } else { message += "。" }
            return message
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
                if outcome.firstFailure == nil { outcome.firstFailure = "\(name(item))：\(error.localizedDescription)" }
            }
        }
        outcome.cancelled = outcome.cancelled || Task.isCancelled
        return outcome
    }
}

private enum NameEdit: Identifiable {
    case mkdir, rename(RemoteEntry)
    var id: Int { entry == nil ? 0 : 1 }
    var entry: RemoteEntry? { if case let .rename(entry) = self { entry } else { nil } }
    var title: String { entry == nil ? "新建文件夹" : "重命名文件" }
}

private struct FileFeedback {
    let message: String
    let color: Color
    init(_ message: String, color: Color) { self.message = message; self.color = color }
}

struct RemoteDirectory {
    let path: String
    let entries: [RemoteEntry]
    let cursor: String?
    let encodedBytes: Int

    // Reserve room for a full next page. A partial list is always identified as such.
    var allowsAnotherPage: Bool { entries.count <= 8_192 - 512 && encodedBytes <= 4 * 1024 * 1024 - 8 * 1024 }

    init(_ bytes: [UInt8]) throws {
        guard bytes.count <= 8 * 1024 else { throw PanelProblem("目录响应超出大小上限。") }
        var lines = bytes.split(separator: 10, omittingEmptySubsequences: false)
        guard bytes.last == 10, lines.count >= 3, let path = String(bytes: lines.removeFirst(), encoding: .utf8),
              path.utf8.first == 47, RemoteEntry.isSafeText(path),
              (path == "/" || path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })) else {
            throw PanelProblem("服务器未返回有效的远端绝对路径。")
        }
        let token = lines.removeFirst()
        let cursor: String?
        if token.elementsEqual([45]) { cursor = nil }
        else {
            let value = String(decoding: token, as: UTF8.self)
            guard (1...20).contains(token.count), token.allSatisfy({ (48...57).contains($0) }),
                  let number = UInt64(value), number > 0 else { throw PanelProblem("目录继续读取标识无效。") }
            cursor = value
        }
        lines.removeLast()
        guard lines.count <= 512 else { throw PanelProblem("单批目录条目数超出上限。") }
        var entries: [RemoteEntry] = []
        var names = Set<[UInt8]>()
        for row in lines {
            let fields = row.split(separator: 9, omittingEmptySubsequences: false)
            guard (3...5).contains(fields.count),
                  let kind = RemoteEntry.Kind(rawValue: String(decoding: fields[0], as: UTF8.self)),
                  let nameBytes = fields.last, let name = String(bytes: nameBytes, encoding: .utf8), RemoteEntry.isSafeName(name),
                  names.insert(Array(nameBytes)).inserted else {
                throw PanelProblem("目录包含无法安全识别的条目。")
            }
            let rawSize = String(decoding: fields[1], as: UTF8.self)
            let size = UInt64(rawSize)
            guard rawSize == "-" || size != nil else { throw PanelProblem("目录条目的文件大小无效。") }
            let rawModified = fields.count >= 4 ? String(decoding: fields[2], as: UTF8.self) : "-"
            let rawOwner = fields.count == 5 ? String(decoding: fields[3], as: UTF8.self) : "-"
            let seconds = UInt32(rawModified), uid = UInt32(rawOwner)
            guard rawModified == "-" || seconds != nil else { throw PanelProblem("目录条目的修改时间无效。") }
            guard rawOwner == "-" || uid != nil else { throw PanelProblem("目录条目的属主 UID 无效。") }
            let modified = seconds.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            entries.append(RemoteEntry(name: name, kind: kind, size: size, modified: modified, ownerUID: uid))
        }
        self.init(path: path, entries: entries, cursor: cursor, encodedBytes: bytes.count)
    }

    private init(path: String, entries: [RemoteEntry], cursor: String?, encodedBytes: Int) {
        self.path = path
        self.cursor = cursor
        self.encodedBytes = encodedBytes
        self.entries = entries.sorted {
            if ($0.kind == .folder) != ($1.kind == .folder) { return $0.kind == .folder }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.lexicographicallyPrecedes($1.id) : order == .orderedAscending
        }
    }

    func appending(_ page: Self) throws -> Self {
        guard cursor != nil, page.cursor != cursor, path.utf8.elementsEqual(page.path.utf8) else {
            throw PanelProblem("远端目录已变化，请重新读取。")
        }
        var names = Set(entries.map(\.id))
        guard page.entries.allSatisfy({ names.insert($0.id).inserted }) else {
            throw PanelProblem("目录含重复条目，请重新读取。")
        }
        return Self(path: path, entries: entries + page.entries, cursor: page.cursor, encodedBytes: encodedBytes + page.encodedBytes)
    }

    var parent: String? {
        guard path != "/", let slash = path.utf8.lastIndex(of: 47) else { return nil }
        return slash == path.utf8.startIndex ? "/" : String(decoding: path.utf8[..<slash], as: UTF8.self)
    }

    func child(_ name: String) -> String { Self.child(name, in: path) }
    static func child(_ name: String, in path: String) -> String { path == "/" ? "/" + name : path + "/" + name }
}

struct RemoteEntry: Identifiable {
    enum Kind: String, Sendable {
        case folder = "d", file = "f", link = "l", unknown = "?"
        var symbol: String {
            switch self { case .folder: "folder"; case .file: "doc"; case .link: "link"; case .unknown: "questionmark.square" }
        }
        var caption: String {
            switch self { case .folder: "文件夹"; case .file: "普通文件"; case .link: "符号链接，不跟随"; case .unknown: "未知类型" }
        }
    }
    let name: String
    let kind: Kind
    let size: UInt64?
    let modified: Date?
    let ownerUID: UInt32?

    var ownerText: String? { ownerUID.map { "UID \($0)" } }

    var metadataDescription: String {
        let time = modified?.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits)
            .hour().minute().second().timeZone(.specificName(.short)))
        return "修改时间：\(time ?? "未提供")\n属主：\(ownerText ?? "未提供")"
    }

    var fileAttributes: String {
        let sizeLine = kind == .file ? "大小：\(size.map { "\($0) 字节" } ?? "未提供")\n" : ""
        return sizeLine + metadataDescription
    }

    var metadataHelp: String { "\(name) · \(kind.caption)\n\(fileAttributes)" }

    // Swift String equality folds canonically equivalent Unicode; remote names are byte identities.
    var id: [UInt8] { Array(name.utf8) }

    static func isSafeName(_ name: String) -> Bool { SFTPPathSafety.isSafeName(name) }
    static func isSafeText(_ text: String) -> Bool { SFTPPathSafety.isSafeText(text) }
}

private struct PanelProblem: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum PanelPalette {
    static let surface = rgb(0x262628)
    static let listing = rgb(0x212125)
    static let ink = rgb(0xece9ee)
    static let muted = rgb(0xb9b5bf)
    static let track = rgb(0x3b3a40)
    static let accent = rgb(0xb8a7d9)
    static let selected = rgb(0x3b334b)
    static let hover = rgb(0x35343a)
    static let good = rgb(0x87cbb0)
    static let warning = rgb(0xf2cb8e)
    static let error = rgb(0xf6a49c)

    private static func rgb(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255)
    }
}

private struct PanelRule: View {
    var body: some View { Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true) }
}

private struct PanelNote: View {
    let text: String
    let color: Color
    init(_ text: String, color: Color = PanelPalette.muted) { self.text = text; self.color = color }
    var body: some View {
        Text(text).font(.system(size: 10)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }
}

private struct PanelIconButton: View {
    let symbol: String
    let title: String
    let action: @MainActor () -> Void
    init(_ symbol: String, _ title: String, action: @escaping @MainActor () -> Void) {
        self.symbol = symbol
        self.title = title
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11)).frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).controlSize(.small).foregroundStyle(PanelPalette.accent)
        .padding(2).help(title).accessibilityLabel(title)
    }
}

private struct PanelRowStyle: ButtonStyle {
    let selected: Bool
    var wide = false
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.padding(.horizontal, 5).frame(minHeight: wide ? 28 : 23).contentShape(Rectangle())
            .background(selected || (enabled && (hovering || configuration.isPressed)) ? PanelPalette.selected : .clear,
                        in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(enabled ? PanelPalette.ink : PanelPalette.muted)
            .onHover { hovering = $0 }
    }
}

@MainActor @Observable
private final class PanelWindow {
    weak var value: NSWindow?
}

/// Tracks the hosting window rather than NSApp.keyWindow, which can belong to another workspace.
private struct PanelWindowProbe: NSViewRepresentable {
    let report: @MainActor (NSWindow?, Bool) -> Void

    func makeNSView(context: Context) -> Probe { Probe(frame: .zero) }
    func updateNSView(_ view: Probe, context: Context) { view.report = report }

    final class Probe: NSView {
        var report: (@MainActor (NSWindow?, Bool) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let notifications = NotificationCenter.default
            notifications.removeObserver(self)
            if let window {
                for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                             NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                             NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
                    let source: AnyObject = (name == NSApplication.didBecomeActiveNotification || name == NSApplication.didResignActiveNotification)
                        ? NSApplication.shared : window
                    notifications.addObserver(self, selector: #selector(activityChanged(_:)), name: name, object: source)
                }
            }
            // Attachment can happen during a SwiftUI update; defer its first state report.
            Task { @MainActor [weak self] in self?.reportActivity() }
        }

        @objc private func activityChanged(_ notification: Notification) {
            if notification.name == NSWindow.didResignKeyNotification || notification.name == NSWindow.didMiniaturizeNotification ||
                notification.name == NSApplication.didResignActiveNotification {
                report?(window, false)
            } else { reportActivity() }
        }

        private func reportActivity() {
            report?(window, window?.isKeyWindow == true && window?.isMiniaturized == false && NSApp.isActive)
        }
    }
}
