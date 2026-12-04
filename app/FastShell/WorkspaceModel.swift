import AppKit
import Combine
import FastShellCore
import Foundation

enum LocalPhase: Equatable {
    case starting, connecting, checkingHost, awaitingHost, checkingPassword, awaitingPassword, checkingKey, authenticating
    case restored, active, closing, exited(Int32, Int32), failed(Int32), savedPasswordRejected, privateKeyFailed(String), blocked(String), cancelled

    var caption: String {
        switch self {
        case .starting: "正在启动"
        case .connecting: "正在建立 SSH 连接"
        case .checkingHost: "正在核对主机密钥"
        case .awaitingHost: "等待确认主机身份"
        case .checkingPassword: "正在读取本机密码"
        case .awaitingPassword: "等待输入密码"
        case .checkingKey: "正在读取本机私钥"
        case .authenticating: "正在准备 SSH 会话"
        case .restored: "待打开"
        case .active: "运行中"
        case .closing: "正在关闭"
        case let .exited(_, signal) where signal != 0: "被信号 \(signal) 终止"
        case let .exited(code, _) where code >= 0: "已退出（\(code)）"
        case .exited: "已退出"
        case .failed(FS_FAILURE_START): "无法启动账户的本地 Shell"
        case .failed(FS_FAILURE_RESIZE): "无法应用终端尺寸"
        case .failed(FS_FAILURE_STALLED): "输出处理超时，已结束会话"
        case .failed(FS_FAILURE_DRAIN): "远端或本地终端未及时关闭"
        case .failed(FS_FAILURE_SSH_CONNECT): "无法完成 SSH 握手，请检查地址、端口和网络"
        case .failed(FS_FAILURE_SSH_HOST_REJECTED): "未验证主机密钥，已阻止连接"
        case .failed(FS_FAILURE_SSH_PROMPT_EXPIRED): "确认超时，请重新连接"
        case .savedPasswordRejected: "服务器拒绝了已保存的密码"
        case .failed(FS_FAILURE_SSH_AUTH_REJECTED): "密码认证未成功，请检查服务器设置或凭据"
        case .failed(FS_FAILURE_SSH_SHELL_REJECTED): "未能打开远端 PTY 或 Shell"
        case .failed(FS_FAILURE_SSH_LOST): "SSH 连接已断开"
        case .failed(FS_FAILURE_SSH_HOST_CHANGED): "主机密钥变化，已阻止连接"
        case .failed(FS_FAILURE_SSH_ALGORITHM): "无法协商支持的 SSH 算法"
        case .failed: "终端发生 I/O 错误"
        case let .blocked(reason), let .privateKeyFailed(reason): reason
        case .cancelled: "已结束"
        }
    }

    var canStop: Bool {
        switch self {
        case .starting, .connecting, .checkingHost, .awaitingHost, .checkingPassword, .awaitingPassword, .checkingKey, .authenticating, .active: true
        default: false
        }
    }
    var allowsInput: Bool { self == .active }
}

struct SSHChallenge: Equatable, Identifiable {
    enum Request: Equatable { case host(SSHHostKey), password, privateKey }
    let session: UInt64
    let sequence: Int32
    let hop: Int
    let request: Request
    var id: String { "\(session)/\(sequence)" }
}

enum SessionPane { case left, right }
enum SessionTabCloseScope { case all, left, right, others }

enum WorkbenchContent: Hashable {
    case terminal, database, vectorDB, drivers, rdp
    case service(UUID), api(UUID)

    static let standardAuxiliaryOrder: [Self] = [.database, .vectorDB, .rdp, .drivers]
    var isDocument: Bool {
        switch self { case .service, .api: true; default: false }
    }
}

struct SessionLayout {
    var left: UInt64?
    var right: UInt64?
    var focused = SessionPane.left
    fileprivate var rightPaneID: UUID?
    var isSplit: Bool { rightPaneID != nil }
    var selectedID: UInt64? { self[focused] }
    var selectedContent: WorkbenchContent { content(in: focused) }
    var hasAuxiliaryTabs: Bool { !auxiliaryPanes.isEmpty }
    var tabCount: Int { tabIDs.count + auxiliaryPanes.count }

    func auxiliaryTabs(in pane: SessionPane) -> [WorkbenchContent] {
        (WorkbenchContent.standardAuxiliaryOrder + serviceOrder).filter { auxiliaryPanes[$0] == pane }
    }

    private var auxiliaryPanes: [WorkbenchContent: SessionPane] = [:]
    private var serviceOrder: [WorkbenchContent] = []
    // Each auxiliary page has one home. Each pane remembers its previous auxiliary
    // selections until the user selects a Shell in that pane.
    private var auxiliaryHistory: [SessionPane: [WorkbenchContent]] = [:]

    func content(in pane: SessionPane) -> WorkbenchContent { auxiliaryHistory[pane]?.last ?? .terminal }
    func pane(for page: WorkbenchContent) -> SessionPane? { auxiliaryPanes[page] }

    fileprivate mutating func selectShell(in pane: SessionPane) {
        auxiliaryHistory[pane] = nil
        focused = pane
    }

    fileprivate mutating func selectContent(_ page: WorkbenchContent, in pane: SessionPane) {
        if page == .terminal { selectShell(in: pane); return }
        if let previous = auxiliaryPanes[page] { auxiliaryHistory[previous]?.removeAll { $0 == page } }
        else if page.isDocument { serviceOrder.append(page) }
        auxiliaryPanes[page] = pane
        auxiliaryHistory[pane, default: []].append(page)
        focused = pane
    }

    fileprivate mutating func removeContent(_ page: WorkbenchContent) {
        guard let pane = auxiliaryPanes.removeValue(forKey: page) else { return }
        if page.isDocument { serviceOrder.removeAll { $0 == page } }
        auxiliaryHistory[pane]?.removeAll { $0 == page }
    }

    private var leftTabs: [UInt64] = []
    private var rightTabs: [UInt64] = []
    fileprivate var tabIDs: [UInt64] { leftTabs + rightTabs }

    subscript(pane: SessionPane) -> UInt64? {
        get { pane == .left ? left : right }
        set { if pane == .left { left = newValue } else { right = newValue } }
    }

    fileprivate subscript(tabsIn pane: SessionPane) -> [UInt64] {
        get { pane == .left ? leftTabs : rightTabs }
        set { if pane == .left { leftTabs = newValue } else { rightTabs = newValue } }
    }

    func pane(showing id: UInt64) -> SessionPane? {
        if left == id { return .left }
        return isSplit && right == id ? .right : nil
    }

    fileprivate func pane(containing id: UInt64) -> SessionPane? {
        if leftTabs.contains(id) { return .left }
        return rightTabs.contains(id) ? .right : nil
    }

    fileprivate mutating func collapseSplit() {
        let history = auxiliaryHistory[focused] ?? []
        auxiliaryHistory = [.left: history]
        for page in Array(auxiliaryPanes.keys) { auxiliaryPanes[page] = .left }
        left = selectedID ?? left ?? right
        self[tabsIn: .left] = tabIDs
        self[tabsIn: .right] = []
        right = nil
        rightPaneID = nil
        focused = .left
    }

    fileprivate mutating func removeTabs(_ ids: Set<UInt64>, from pane: SessionPane) {
        let previous = self[tabsIn: pane]
        self[tabsIn: pane].removeAll { ids.contains($0) }
        if let selected = self[pane], ids.contains(selected), let index = previous.firstIndex(of: selected) {
            self[pane] = previous.dropFirst(index + 1).first { !ids.contains($0) }
                ?? previous.prefix(index).last { !ids.contains($0) }
        }
    }
}

struct SessionTab: Identifiable {
    let id: UInt64
    let windowID: UUID
    let title: String
    let surface: TerminalSurface
    var profile: ConnectionProfile? = nil
    var phase = LocalPhase.starting
    var challenge: SSHChallenge?
    var route: [ConnectionProfile] = []
    var hop = 0
    var submittedHop: Int?
    var hopKeys: [Int: SSHHostKey] = [:]
    var verifiedKey: SSHHostKey? { route.indices.last.flatMap { hopKeys[$0] } }
    var expectedKey: SSHHostKey?
    var rejectedKey: SSHHostKey?
    var shellOpened = false
    var canReconnectFromInput = false
    var skipSavedPasswordHop: Int?
    var usedSavedPassword = false
    var passwordMessage: String?
    var restoredEntry: SavedWorkspace.Entry?
    var lastRemoteDirectory: String?
    var previousTerminal: TerminalSurface?
    var failure: SSHFailureDetails?
}

struct SSHFailureDetails {
    let hop: String
    let stage: String
    let reason: String
}

struct LiveForward: Identifiable, Equatable {
    let id: Int32
    let label: String?
    let ipv6: Bool
    let localPort: UInt16
    let remotePort: UInt16
    var connections: UInt32 = 0
    var lastError: Int32 = 0
    var stopping = false

    var localAddress: String { ipv6 ? "[::1]:\(localPort)" : "127.0.0.1:\(localPort)" }
    var browserURL: URL? {
        guard !stopping, localPort > 0 else { return nil }
        return URL(string: "http://\(localAddress)")
    }
}

enum RecentWorkspace: Equatable {
    case local, ssh(UUID), database(UUID, catalog: String? = nil), vectorDB(UUID)

    init?(storedValue: String) {
        if storedValue == "local" { self = .local; return }
        let parts = storedValue.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2, let id = UUID(uuidString: String(parts[1])) else { return nil }
        switch parts[0] {
        case "ssh" where parts.count == 2: self = .ssh(id)
        case "database":
            let name = parts.count == 3 ? String(parts[2]) : ""
            self = .database(id, catalog: !name.isEmpty && name.utf8.count <= 4096 && !name.utf8.contains(0) ? name : nil)
        case "vectordb" where parts.count == 2: self = .vectorDB(id)
        default: return nil
        }
    }

    // References only: never endpoints, passwords, SQL, terminal output, or local paths.
    var storedValue: String {
        switch self {
        case .local: "local"
        case let .ssh(id): "ssh:\(id.uuidString)"
        case let .database(id, catalog): "database:\(id.uuidString)" + (catalog.map { ":\($0)" } ?? "")
        case let .vectorDB(id): "vectordb:\(id.uuidString)"
        }
    }
}

@MainActor
final class WorkspaceModel: ObservableObject {
    @Published private(set) var tabs: [SessionTab] = []
    @Published private(set) var recentWorkspace: RecentWorkspace?
    // Shared by all workbench windows for this run. nil represents the ungrouped connections.
    @Published private(set) var expandedConnectionGroups: Set<UUID?> = []
    private static let recentWorkspaceKey = "workbench.recentWorkspace"
    private let preferences: UserDefaults?
    let store: ProfileStore
    typealias DownloadConflictResolver = @MainActor (SFTPDownload.Conflict) async throws -> SFTPDownload.Decision
    private let resolveDownloadConflict: DownloadConflictResolver?
    private let transferWindows = NSMapTable<NSUUID, NSWindow>.strongToWeakObjects()
    private let downloadConflicts = DownloadConflictPresenter()
    private(set) lazy var transfers = TransferQueue(isConnected: { [weak self] in
        self?.hasRemoteSession($0) == true
    }, run: { [weak self] request, report in
        guard let self else { throw TransferIssue("SSH 会话已关闭。") }
        return try await self.runTransfer(request, report: report)
    })
    var sshAvailable: Bool { CoreBridge.sshAvailable }
    nonisolated static let primaryWindowID = UUID()
    @Published private var windows: [UUID: SessionLayout] = [primaryWindowID: SessionLayout()]
    @Published private var windowNotices: [UUID: String] = [:]
    @Published private var engineNotice: String?
    @Published private(set) var controlsEnabled = true
    @Published private(set) var catalogChange = UUID()

    private var rdpSessions: [UUID: RDPSessionModel] = [:]
    private var initialConnections: [UUID: ConnectionProfile] = [:]
    private var workspaceWindows: [UUID: SavedWorkspace.Window] = [:]
    private var shownWindows: Set<UUID> = []
    private var openingRestored: Set<UInt64> = []
    // Restore-only entries have no core job or PTY. Use the opposite end of the monotonic core IDs.
    private var restoredID = UInt64.max
    private var bridge: CoreBridge?
    private var sequence = 0
    private var pending: [UInt64: [UInt8]] = [:]
    private var afterShutdown: (() -> Void)?
    private let inputLimit = 128 * 1024
    @Published private(set) var passwordChange = UUID()
    private var passwordRevisions: [UUID: UUID] = [:]
    @Published private var removedProfiles: Set<UUID> = []
    @Published private var clearingPasswords: Set<UUID> = []
    private typealias PendingPassword = (scope: PasswordScope, password: String, revision: UUID?)
    private var pendingPasswords: [UInt64: [PendingPassword]] = [:]
    private var passwordWrites: [UUID: (id: UUID, task: Task<Void, Never>)] = [:]
    private var toolSequence: Int32 = 0
    private struct PendingTool {
        let session: UInt64
        let reply: CheckedContinuation<[UInt8], any Error>
        let progress: (@MainActor (SSHTransferProgress) -> Void)?
    }
    private var tools: [Int32: PendingTool] = [:]
    @Published private var pausedMetrics: Set<UInt64> = []
    private var reconnecting: Set<UInt64> = []
    private var releasingLostSessions: Set<UInt64> = []
    @Published private(set) var liveForwards: [UInt64: [LiveForward]] = [:]
    private var forwardSequence: Int32 = 0

    init(store: ProfileStore = ProfileStore(), preferences: UserDefaults? = nil,
         resolveDownloadConflict: DownloadConflictResolver? = nil) {
        self.store = store
        self.preferences = preferences
        self.resolveDownloadConflict = resolveDownloadConflict
        recentWorkspace = preferences?.string(forKey: Self.recentWorkspaceKey).flatMap(RecentWorkspace.init(storedValue:))
    }

    func rememberWorkspace(_ workspace: RecentWorkspace) {
        guard recentWorkspace != workspace else { return }
        recentWorkspace = workspace
        preferences?.set(workspace.storedValue, forKey: Self.recentWorkspaceKey)
    }

    func setConnectionGroup(_ id: UUID?, expanded: Bool) {
        guard expandedConnectionGroups.contains(id) != expanded else { return }
        if expanded { expandedConnectionGroups.insert(id) }
        else { expandedConnectionGroups.remove(id) }
    }

    @discardableResult
    func startForward(_ session: UInt64, ipv6: Bool, localPort: UInt16, remotePort: UInt16,
                      label: String? = nil) throws -> LiveForward {
        guard let bridge, hasRemoteSession(session) else { throw ToolFailure(message: "请先连接 SSH。") }
        guard remotePort > 0 else { throw ToolFailure(message: "请输入 1–65535 之间的远端端口。") }
        guard forwardSequence < .max else { throw ToolFailure(message: "本次运行的转发编号已用完。") }
        forwardSequence += 1
        let id = forwardSequence
        let result = bridge.startForward(session, id: id, ipv6: ipv6, localPort: localPort,
                                         host: ForwardPreset.sessionHost, remotePort: remotePort)
        switch result.status {
        case FS_OK:
            let rule = LiveForward(id: id, label: label, ipv6: ipv6, localPort: result.port, remotePort: remotePort)
            liveForwards[session, default: []].append(rule)
            return rule
        case FS_BUSY: throw ToolFailure(message: "这个本机端口已被占用，请换一个端口或留空自动分配。")
        case FS_LIMIT: throw ToolFailure(message: "转发规则已达上限，请先停止一条规则。")
        case FS_INVALID: throw ToolFailure(message: "远端端口无效。")
        case FS_UNAVAILABLE, FS_CLOSED, FS_NOT_FOUND: throw ToolFailure(message: "当前 SSH 会话无法提供端口转发。")
        default: throw ToolFailure(message: "无法监听本机回环地址，请检查本机网络设置。")
        }
    }

    func stopForward(_ session: UInt64, _ id: Int32) throws {
        guard let bridge, hasRemoteSession(session) else { return }
        let result = bridge.stopForward(session, id: id)
        guard result == FS_OK || result == FS_NOT_FOUND else { throw ToolFailure(message: "无法停止这条转发。") }
        refreshForwards(session)
    }

    func refreshForwards(_ session: UInt64) {
        guard let bridge, hasRemoteSession(session), let rules = liveForwards[session] else { return }
        let refreshed: [LiveForward] = rules.compactMap { rule in
            let result = bridge.forwardStatus(session, id: rule.id)
            if result.status == FS_NOT_FOUND { return nil }
            guard result.status == FS_OK else { return rule }
            var updated = rule
            updated.stopping = result.info.stopping != 0
            updated.connections = result.info.connections
            updated.lastError = result.info.last_error
            return updated
        }
        if refreshed != rules { liveForwards[session] = refreshed }
    }

    func hasRemoteSession(_ session: UInt64) -> Bool {
        controlsEnabled && tabs.contains { $0.id == session && $0.profile != nil && $0.phase == .active }
    }

    func metricsEnabled(for session: UInt64) -> Bool {
        hasRemoteSession(session) && !pausedMetrics.contains(session)
    }

    func setMetrics(_ enabled: Bool, for session: UInt64) {
        guard hasRemoteSession(session) else { return }
        if enabled { pausedMetrics.remove(session) } else { pausedMetrics.insert(session) }
    }

    struct ToolFailure: LocalizedError {
        let message: String
        var admissionStatus: Int32? = nil
        var targetExists = false
        var errorDescription: String? { message }
    }

    func sshTool(_ session: UInt64, operation: Int32, path: String = "", other: String = "", fd: Int32 = -1,
                 progress: (@MainActor (SSHTransferProgress) -> Void)? = nil) async throws -> [UInt8] {
        try Task.checkCancellation()
        guard controlsEnabled, let bridge, tabs.contains(where: { $0.id == session && $0.profile != nil && $0.phase == .active }),
              toolSequence < .max else { throw ToolFailure(message: "SSH 会话未连接。") }
        toolSequence += 1
        let id = toolSequence
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reply in
                let result = bridge.sshTool(session, id: id, operation: operation, path: path, other: other, fd: fd)
                if result == FS_OK { tools[id] = PendingTool(session: session, reply: reply, progress: progress) }
                else {
                    let message = result == FS_BUSY || result == FS_LIMIT ? "请求过于频繁或已有任务，请稍后重试。" : "无法启动 SSH 辅助请求。"
                    reply.resume(throwing: ToolFailure(message: message, admissionStatus: result))
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.bridge?.cancelSSHTool(session, id: id) }
        }
    }

    private func runTransfer(_ request: TransferRequest, report: @escaping TransferQueue.Report) async throws -> URL? {
        guard request.remotePath.utf8.first == 47, SFTPPathSafety.isSafeText(request.remotePath),
              SFTPPathSafety.isSafeName(request.name) else {
            throw TransferIssue("文件名或路径不能安全地用于传输。")
        }
        switch request.direction {
        case .download:
            return try await SFTPDownload.save(named: request.name, to: request.localURL, onConflict: { conflict in
                if let resolveDownloadConflict { return try await resolveDownloadConflict(conflict) }
                return try await downloadConflicts.resolve(conflict) {
                    guard let window = tabs.first(where: { $0.id == request.session })?.windowID else { return nil }
                    return transferWindows.object(forKey: window as NSUUID)
                }
            }) { fd in
                try await transferFile(request, fd: fd, report: report)
                guard hasRemoteSession(request.session) else { throw CancellationError() }
            }
        case .upload:
            try await SFTPUpload.read(request.localURL) { fd in try await transferFile(request, fd: fd, report: report) }
            return nil
        }
    }

    private func transferFile(_ request: TransferRequest, fd: Int32, report: @escaping TransferQueue.Report) async throws {
        let deadline = ContinuousClock.now + .seconds(45)
        while true {
            do {
                _ = try await sshTool(request.session, operation: request.direction == .download ? 4 : 5,
                                      path: request.remotePath, fd: fd, progress: report)
                return
            } catch let error as ToolFailure where error.admissionStatus == FS_BUSY || error.admissionStatus == FS_LIMIT {
                // No bytes moved on rejected admission. Resume without repeating the conflict prompt.
                guard ContinuousClock.now < deadline else { throw TransferIssue("文件通道仍在使用，请稍后重试。") }
                try await Task.sleep(for: .milliseconds(200))
            } catch let error as ToolFailure where request.direction == .upload && error.targetExists {
                throw SFTPDownload.Collision()
            }
        }
    }

    func attachTransferWindow(_ window: NSWindow, id: UUID) {
        transferWindows.setObject(window, forKey: id as NSUUID)
    }

    private func finishTool(_ event: CoreEvent) {
        guard let entry = tools[event.value], entry.session == event.session else { return }
        tools.removeValue(forKey: event.value)
        let messages: [Int32: String] = [1: "该服务器未提供此功能。", 2: "请求超时，远端操作结果可能需要刷新确认。",
            3: "服务器拒绝请求或权限不足。", 4: "目标已存在，未覆盖。", 5: "服务器响应无效或超出大小上限。",
            6: "远端路径不存在。", 7: "无法读取或写入本地文件。", 8: "此操作在当前服务器上不可安全执行。",
            10: "远端文件在编辑期间已发生变化，未覆盖。请重新打开远端文件并合并修改。"]
        if event.signal == 0 { entry.reply.resume(returning: event.bytes) }
        else if event.signal == 9 { entry.reply.resume(throwing: CancellationError()) }
        else {
            entry.reply.resume(throwing: ToolFailure(message: messages[event.signal] ?? "SSH 辅助请求失败。",
                                                     targetExists: event.signal == 4))
        }
    }

    private func reportToolProgress(_ event: CoreEvent) {
        guard let entry = tools[event.value], entry.session == event.session, let progress = event.transferProgress else { return }
        entry.progress?(progress)
    }

    private func clearTools(_ session: UInt64) {
        transfers.endSession(session)
        pausedMetrics.remove(session)
        liveForwards.removeValue(forKey: session)
        for id in tools.keys.filter({ tools[$0]?.session == session }) {
            tools.removeValue(forKey: id)?.reply.resume(throwing: ToolFailure(message: "SSH 会话已关闭。"))
        }
    }

    var selected: SessionTab? { selected(in: Self.primaryWindowID) }
    var notice: String? { notice(in: Self.primaryWindowID) }

    func tabs(in window: UUID) -> [SessionTab] { orderedTabs(layout(in: window).tabIDs, in: window) }
    func tabs(in window: UUID, pane: SessionPane) -> [SessionTab] {
        orderedTabs(layout(in: window)[tabsIn: pane], in: window)
    }
    private func orderedTabs(_ ids: [UInt64], in window: UUID) -> [SessionTab] {
        let owned = Dictionary(uniqueKeysWithValues: tabs.lazy.filter { $0.windowID == window }.map { ($0.id, $0) })
        return ids.compactMap { owned[$0] }
    }
    func layout(in window: UUID) -> SessionLayout { windows[window] ?? SessionLayout() }
    func selected(in window: UUID) -> SessionTab? { tab(in: window, pane: layout(in: window).focused) }
    func tab(in window: UUID, pane: SessionPane) -> SessionTab? {
        guard let id = windows[window]?[pane] else { return nil }
        return tabs.first { $0.id == id && $0.windowID == window }
    }
    func notice(in window: UUID) -> String? { windowNotices[window] ?? engineNotice }
    func catalogDidChange() { catalogChange = UUID() }

    func prepareWindow(for profile: ConnectionProfile) -> UUID {
        let id = UUID()
        initialConnections[id] = profile
        return id
    }

    func workspaceSnapshot(first focused: UUID) -> [SavedWorkspace.Window] {
        let others = windows.keys.filter { id in
            id != focused && (shownWindows.contains(id) || windows[id]?.tabIDs.isEmpty == false)
        }.sorted { $0.uuidString < $1.uuidString }
        return ([focused] + others).filter { windows[$0] != nil }.map { window in
            let layout = layout(in: window)
            @MainActor func capture(_ pane: SessionPane) -> [SavedWorkspace.Entry] {
                tabs(in: window, pane: pane).map { tab in
                    tab.restoredEntry ?? SavedWorkspace.Entry(title: tab.title, profileID: tab.profile?.id,
                                                             remoteDirectory: tab.lastRemoteDirectory,
                                                             routeStamp: tab.lastRemoteDirectory == nil ? nil : SavedWorkspace.routeStamp(tab.route))
                }
            }
            let left = layout[tabsIn: .left], right = layout[tabsIn: .right]
            return SavedWorkspace.Window(left: capture(.left), right: capture(.right),
                                         selectedLeft: layout.left.flatMap { left.firstIndex(of: $0) },
                                         selectedRight: layout.right.flatMap { right.firstIndex(of: $0) },
                                         split: layout.isSplit, focusRight: layout.focused == .right)
        }
    }

    func prepareWorkspace(_ workspace: SavedWorkspace) -> [UUID] {
        guard controlsEnabled, workspaceWindows.count + workspace.windows.count <= 24 else { return [] }
        return workspace.windows.map { state in
            let id = UUID()
            workspaceWindows[id] = state
            return id
        }
    }

    func showWindow(_ window: UUID) {
        shownWindows.insert(window)
        if let saved = workspaceWindows.removeValue(forKey: window) {
            var layout = SessionLayout()
            if saved.split { layout.rightPaneID = UUID() }
            layout.focused = saved.focusRight ? .right : .left
            func entries(_ items: [SavedWorkspace.Entry]) -> [UInt64] {
                items.map { entry in
                    let id = restoredID
                    restoredID -= 1
                    var tab = SessionTab(id: id, windowID: window, title: entry.title, surface: TerminalSurface(), phase: .restored)
                    tab.restoredEntry = entry
                    tabs.append(tab)
                    return id
                }
            }
            let left = entries(saved.left), right = entries(saved.right)
            layout[tabsIn: .left] = left
            layout[tabsIn: .right] = right
            layout.left = saved.selectedLeft.flatMap { left.indices.contains($0) ? left[$0] : nil }
            layout.right = saved.selectedRight.flatMap { right.indices.contains($0) ? right[$0] : nil }
            windows[window] = layout
        } else if windows[window] == nil { windows[window] = SessionLayout() }
        if let profile = initialConnections.removeValue(forKey: window) { openSSH(profile, in: window) }
    }

    /// Activation is always a separate user action; restoration itself opens no transport or shell.
    func openRestored(_ id: UInt64) {
        guard controlsEnabled, let tab = tabs.first(where: { $0.id == id }), let entry = tab.restoredEntry,
              openingRestored.insert(id).inserted else { return }
        if let profileID = entry.profileID {
            Task {
                defer { openingRestored.remove(id) }
                do {
                    let route = try await store.savedConnectionPlan(id: profileID)
                    guard tabs.contains(where: { $0.id == id && $0.phase == .restored }) else { return }
                    guard let route, let profile = route.last else {
                        noticeFor(id, "保存的连接已不存在。请从左栏选择一个连接。")
                        return
                    }
                    openRoute(route, title: profile.name, in: tab.windowID, replacing: id, skipSavedPasswordHop: nil)
                } catch {
                    if tabs.contains(where: { $0.id == id }) { noticeFor(id, "无法读取保存的连接或跳板路线。") }
                }
            }
        } else {
            defer { openingRestored.remove(id) }
            openLocal(in: tab.windowID, replacing: id, title: entry.title)
        }
    }

    func rememberRemoteDirectory(_ path: String, for id: UInt64) {
        guard SavedWorkspace.permitsDirectory(path), let index = tabs.firstIndex(where: { $0.id == id && $0.phase == .active }),
              tabs[index].lastRemoteDirectory?.utf8.elementsEqual(path.utf8) != true else { return }
        tabs[index].lastRemoteDirectory = path
    }

    func restoredDirectory(for id: UInt64) -> String? { tabs.first(where: { $0.id == id })?.lastRemoteDirectory }

    func rdpSession(in window: UUID) -> RDPSessionModel {
        if let session = rdpSessions[window] { return session }
        let session = RDPSessionModel(store: store)
        rdpSessions[window] = session
        return session
    }

    func closeAllRDP() {
        rdpSessions.values.forEach { $0.close() }
    }

    func closeWindow(_ window: UUID) {
        transferWindows.removeObject(forKey: window as NSUUID)
        rdpSessions.removeValue(forKey: window)?.close()
        let ids = layout(in: window).tabIDs
        shownWindows.remove(window)
        windows.removeValue(forKey: window)
        windowNotices.removeValue(forKey: window)
        initialConnections.removeValue(forKey: window)
        workspaceWindows.removeValue(forKey: window)
        closeTabIDs(Set(ids), in: window)
    }

    func toggleSplit(in window: UUID) {
        guard controlsEnabled, var layout = windows[window] else { return }
        if layout.isSplit {
            layout.collapseSplit()
        } else {
            layout.rightPaneID = UUID()
            let shellFocused = layout.selectedContent == .terminal
            let alternative = layout[tabsIn: .left].last { $0 != layout.left }
            if let id = shellFocused ? alternative : (layout.left ?? alternative) {
                layout.removeTabs([id], from: .left)
                layout[tabsIn: .right] = [id]
                layout.right = id
            }
            if shellFocused { layout.focused = .right }
        }
        windows[window] = layout
        updateNotice(in: window, for: layout.selectedID)
    }

    func showContent(_ page: WorkbenchContent, in window: UUID) {
        guard var layout = windows[window] else { return }
        layout.selectContent(page, in: layout.pane(for: page) ?? layout.focused)
        windows[window] = layout
        updateNotice(in: window, for: layout.selectedID)
    }

    func moveContent(_ page: WorkbenchContent, to pane: SessionPane, in window: UUID) {
        guard controlsEnabled, page != .terminal, var layout = windows[window],
              let source = layout.pane(for: page) else { return }
        if !layout.isSplit {
            layout.rightPaneID = UUID()
            if pane == .left, let id = layout.left ?? layout[tabsIn: .left].last {
                layout.removeTabs([id], from: .left)
                layout[tabsIn: .right] = [id]
                layout.right = id
            }
        } else if source == pane { return }
        layout.selectContent(page, in: pane)
        windows[window] = layout
        updateNotice(in: window, for: layout.selectedID)
    }

    func removeContent(_ page: WorkbenchContent, in window: UUID) {
        guard var layout = windows[window], layout.pane(for: page) != nil else { return }
        layout.removeContent(page)
        windows[window] = layout
    }

    func moveTab(_ id: UInt64, to pane: SessionPane, in window: UUID) {
        guard controlsEnabled, var layout = windows[window], let source = layout.pane(containing: id),
              tabs.contains(where: { $0.id == id && $0.windowID == window }) else { return }
        if !layout.isSplit {
            layout.rightPaneID = UUID()
            if pane == .left {
                // Explicitly splitting to the left should create the second pane even with one tab.
                let other = layout.left.flatMap { $0 == id ? nil : $0 }
                    ?? layout[tabsIn: .left].last { $0 != id }
                if let other {
                    layout.removeTabs([other], from: .left)
                    layout[tabsIn: .right] = [other]
                    layout.right = other
                }
            }
        }
        if source != pane {
            layout.removeTabs([id], from: source)
            layout[tabsIn: pane].append(id)
        }
        layout[pane] = id
        layout.selectShell(in: pane)
        windows[window] = layout
        updateNotice(in: window, for: id)
    }

    func focus(_ pane: SessionPane, in window: UUID) {
        guard controlsEnabled, var layout = windows[window], layout.focused != pane,
              pane == .left || layout.isSplit else { return }
        layout.focused = pane
        windows[window] = layout
        updateNotice(in: window, for: layout.selectedID)
    }

    private func ensureBridge() -> CoreBridge? {
        guard controlsEnabled else { return nil }
        if bridge == nil {
            bridge = CoreBridge(receive: { [weak self] in self?.receive($0) },
                                didStop: { [weak self] in self?.didStop($0) },
                                released: { [weak self] in self?.reopenReleasedSessions($0) })
        }
        return bridge
    }

    private enum TabDestination {
        case left, right(UUID)

        init(_ layout: SessionLayout) {
            if layout.focused == .right, let id = layout.rightPaneID { self = .right(id) }
            else { self = .left }
        }
    }

    func openLocal(in window: UUID = WorkspaceModel.primaryWindowID) { openLocal(in: window, replacing: nil, title: nil) }

    private func openLocal(in window: UUID, replacing: UInt64?, title: String?) {
        guard controlsEnabled, let layout = windows[window] else { return }
        guard let bridge = ensureBridge() else { windowNotices[window] = "无法启动终端核心。"; return }
        let opened = bridge.open(.initial)
        guard opened.status == FS_OK else {
            windowNotices[window] = opened.status == FS_LIMIT ? "会话已达上限，关闭一个标签后重试。" : "无法新建本地终端，请重试。"
            return
        }
        sequence += 1
        addTab(opened.session, title: title ?? (sequence == 1 ? "本地 Shell" : "本地 Shell \(sequence)"), in: window,
               destination: TabDestination(layout), replacing: replacing)
    }

    func openSSH(_ saved: ConnectionProfile, in window: UUID = WorkspaceModel.primaryWindowID) {
        guard let layout = windows[window] else { return }
        openSSH(saved, in: window, destination: TabDestination(layout))
    }

    func reopenSavedSSH(_ id: UUID, in window: UUID) {
        guard controlsEnabled, sshAvailable, let layout = windows[window] else { return }
        let destination = TabDestination(layout)
        Task {
            do {
                guard let route = try await store.savedConnectionPlan(id: id), let profile = route.last else {
                    guard windows[window] != nil else { return }
                    windowNotices[window] = "保存的连接已不存在。请选择其他连接。"
                    catalogDidChange()
                    return
                }
                guard profile.authentication.isSupported else {
                    if windows[window] != nil { windowNotices[window] = "请选择密码或私钥文件认证。" }
                    return
                }
                openRoute(route, title: profile.name, in: window, destination: destination, skipSavedPasswordHop: nil)
            } catch {
                if windows[window] != nil {
                    windowNotices[window] = (error as? ProfileValidation)?.message ?? "无法读取保存的连接或跳板路线。"
                }
            }
        }
    }

    func retryWithPassword(_ id: UInt64) {
        guard let tab = tabs.first(where: { $0.id == id }), tab.phase == .savedPasswordRejected,
              let profile = tab.profile else { return }
        openSSH(profile, in: tab.windowID, replacing: id, skipSavedPasswordHop: tab.hop, fixedRoute: tab.route)
    }

    private func openSSH(_ saved: ConnectionProfile, in window: UUID, destination: TabDestination? = nil,
                         replacing: UInt64? = nil, skipSavedPasswordHop: Int? = nil, fixedRoute: [ConnectionProfile]? = nil) {
        guard controlsEnabled else { return }
        guard sshAvailable else { windowNotices[window] = "当前构建未启用 SSH，连接配置未变更。"; return }
        guard saved.authentication.isSupported else { windowNotices[window] = "请选择密码或私钥文件认证。"; return }
        guard let profile = try? ProfileDraft(saved).validated() else {
            windowNotices[window] = "此配置的主机、端口或用户名无效。"
            return
        }
        Task {
            do {
                let route: [ConnectionProfile]
                if let fixedRoute { route = fixedRoute }
                else { route = try await store.connectionPlan(for: profile) }
                if let replacing, !tabs.contains(where: { $0.id == replacing && $0.phase == .savedPasswordRejected }) { return }
                openRoute(route, title: profile.name, in: window, destination: destination, replacing: replacing,
                          skipSavedPasswordHop: skipSavedPasswordHop)
            } catch {
                guard windows[window] != nil else { return }
                windowNotices[window] = (error as? ProfileValidation)?.message ?? "无法读取跳板配置，未发起连接。"
            }
        }
    }

    private func openRoute(_ route: [ConnectionProfile], title: String, in window: UUID, destination: TabDestination? = nil,
                           replacing: UInt64? = nil, skipSavedPasswordHop: Int?) {
        guard controlsEnabled, windows[window] != nil else { return }
        guard let bridge = ensureBridge() else { windowNotices[window] = "无法启动终端核心。"; return }
        let opened = bridge.openSSH(route: route.map { ($0.host, $0.port, $0.user, $0.authentication == .key) }, size: .initial)
        guard opened.status == FS_OK else {
            windowNotices[window] = opened.status == FS_LIMIT ? "会话已达上限，关闭一个标签后重试。" : "无法开始 SSH 连接。"
            return
        }
        addTab(opened.session, title: title, in: window, destination: destination, route: route, replacing: replacing,
               skipSavedPasswordHop: skipSavedPasswordHop)
    }

    private func addTab(_ id: UInt64, title: String, in window: UUID, destination: TabDestination?, route: [ConnectionProfile] = [],
                        replacing: UInt64? = nil, skipSavedPasswordHop: Int? = nil) {
        guard var layout = windows[window] else { bridge?.close(id); return }
        let profile = route.last
        let surface = TerminalSurface()
        surface.onInput = { [weak self] in self?.send($0, to: id) }
        surface.onSize = { [weak self] size in self?.bridge?.resize(id, size) }
        surface.onDirectory = { [weak self] in self?.objectWillChange.send() }
        surface.view.onNotice = { [weak self] message in self?.noticeFor(id, message) }
        if let profile { surface.view.setAccessibilityLabel("SSH 终端：\(profile.address)") }
        var tab = SessionTab(id: id, windowID: window, title: title, surface: surface, profile: profile,
                             phase: profile == nil ? .starting : .connecting, route: route, skipSavedPasswordHop: skipSavedPasswordHop)
        let previousSelection = layout.selectedID
        let isNewWorkspace: Bool
        if let replacing {
            guard let pane = layout.pane(containing: replacing),
                  let slot = layout[tabsIn: pane].firstIndex(of: replacing),
                  let index = tabs.firstIndex(where: { $0.id == replacing && $0.windowID == window }) else {
                bridge?.close(id)
                return
            }
            let previous = tabs[index]
            isNewWorkspace = previous.restoredEntry != nil
            if let entry = previous.restoredEntry {
                if entry.routeStamp == SavedWorkspace.routeStamp(route) { tab.lastRemoteDirectory = entry.remoteDirectory }
            } else {
                tab.lastRemoteDirectory = previous.lastRemoteDirectory
                tab.previousTerminal = previous.shellOpened ? previous.surface : previous.previousTerminal
                if let preserved = tab.previousTerminal {
                    preserved.view.acceptsShellInput = false
                    preserved.view.onReconnectFromInput = nil
                    preserved.onInput = nil
                    preserved.onSize = nil
                }
            }
            layout[tabsIn: pane][slot] = id
            if layout[pane] == replacing { layout[pane] = id }
            tabs[index] = tab
        } else {
            isNewWorkspace = true
            let pane: SessionPane
            let selectInPane: Bool
            switch destination {
            case let .right(rightPaneID) where rightPaneID == layout.rightPaneID:
                pane = .right
                selectInPane = true
            case .right:
                // This launch targeted a right pane that no longer exists. Keep it available without stealing focus.
                pane = .left
                selectInPane = layout.left == nil
            case .left, nil:
                pane = .left
                selectInPane = true
            }
            layout[tabsIn: pane].append(id)
            if selectInPane { layout[pane] = id }
            tabs.append(tab)
        }
        windows[window] = layout
        if isNewWorkspace { rememberWorkspace(profile.map { .ssh($0.id) } ?? .local) }
        if layout.selectedID != previousSelection { updateNotice(in: window, for: layout.selectedID) }
    }

    func reconnect(_ id: UInt64) {
        guard controlsEnabled, let tab = tabs.first(where: { $0.id == id }),
              tab.profile != nil, tab.phase != .closing, !reconnecting.contains(id) else { return }
        if tab.phase.canStop {
            reconnecting.insert(id)
            stop(id)
        } else if releasingLostSessions.contains(id) {
            // The last event is visible but the core still owns the slot until its batch is released.
            reconnecting.insert(id)
        } else {
            openRoute(tab.route, title: tab.title, in: tab.windowID, replacing: id,
                      skipSavedPasswordHop: tab.phase == .savedPasswordRejected ? tab.hop : nil)
        }
    }

    private func reconnectFromInput(_ id: UInt64) {
        guard controlsEnabled, let tab = tabs.first(where: { $0.id == id }), tab.canReconnectFromInput,
              let layout = windows[tab.windowID], layout.left == id || layout.right == id else { return }
        // Reconnect the slot only: neither the triggering key nor pending input from the old shell is replayed.
        reconnect(id)
    }

    private func reopenReleasedSessions(_ sessions: [UInt64]) {
        for id in sessions {
            releasingLostSessions.remove(id)
            if reconnecting.remove(id) != nil { reconnect(id) }
        }
    }

    func select(_ id: UInt64) {
        guard let tab = tabs.first(where: { $0.id == id }), var layout = windows[tab.windowID],
              let target = layout.pane(containing: id) else { return }
        layout[target] = id
        layout.selectShell(in: target)
        windows[tab.windowID] = layout
        updateNotice(in: tab.windowID, for: id)
    }

    func select(number: Int, in window: UUID) {
        guard number > 0 else { return }
        let layout = layout(in: window)
        var offset = number - 1
        for pane in [SessionPane.left, .right] {
            let shells = layout[tabsIn: pane]
            if shells.indices.contains(offset) { select(shells[offset]); return }
            offset -= shells.count
            let auxiliary = layout.auxiliaryTabs(in: pane)
            if auxiliary.indices.contains(offset) { showContent(auxiliary[offset], in: window); return }
            offset -= auxiliary.count
        }
    }

    func tabIDs(toClose scope: SessionTabCloseScope, relativeTo id: UInt64, in window: UUID) -> [UInt64] {
        let ids = layout(in: window).tabIDs
        guard let index = ids.firstIndex(of: id) else { return [] }
        switch scope {
        case .all: return ids
        case .left: return Array(ids.prefix(index))
        case .right: return Array(ids.dropFirst(index + 1))
        case .others: return ids.filter { $0 != id }
        }
    }

    func closeTabs(_ ids: [UInt64], in window: UUID) {
        closeTabIDs(Set(ids), in: window, resetEmptyLayout: true)
    }

    func close(_ id: UInt64) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        closeTabIDs([id], in: tab.windowID)
    }

    private func closeTabIDs(_ ids: Set<UInt64>, in window: UUID, resetEmptyLayout: Bool = false) {
        guard !ids.isEmpty else { return }
        // Use only the confirmed IDs still owned by this window, not a fresh scope calculation.
        let closing = tabs.filter { $0.windowID == window && ids.contains($0.id) }
        guard !closing.isEmpty else { return }
        for tab in closing {
            reconnecting.remove(tab.id)
            releasingLostSessions.remove(tab.id)
            tab.surface.view.onReconnectFromInput = nil
            if tab.restoredEntry == nil { bridge?.close(tab.id) }
            pending.removeValue(forKey: tab.id)
            pendingPasswords.removeValue(forKey: tab.id)
            clearTools(tab.id)
            tab.surface.view.acceptsShellInput = false
        }
        let closedIDs = Set(closing.map(\.id))
        tabs.removeAll { closedIDs.contains($0.id) }
        guard var layout = windows[window] else { return }
        let previousSelection = layout.selectedID
        let hadRightTabs = !layout[tabsIn: .right].isEmpty
        layout.removeTabs(closedIDs, from: .left)
        layout.removeTabs(closedIDs, from: .right)
        let reset = resetEmptyLayout && layout.tabIDs.isEmpty
        if reset && !layout.hasAuxiliaryTabs {
            layout = SessionLayout()
        } else if hadRightTabs, layout[tabsIn: .right].isEmpty, !layout.hasAuxiliaryTabs {
            // Only closing an occupied right pane should undo a split; a new empty split is intentional.
            layout.collapseSplit()
        } else if previousSelection != layout.selectedID, layout.selectedID == nil, layout.isSplit,
                  layout.selectedContent == .terminal {
            let other: SessionPane = layout.focused == .left ? .right : .left
            if layout[other] != nil || layout.content(in: other) != .terminal { layout.focused = other }
        }
        windows[window] = layout
        if reset || previousSelection != layout.selectedID { updateNotice(in: window, for: layout.selectedID) }
    }

    func stop(_ id: UInt64) {
        guard controlsEnabled, let index = tabs.firstIndex(where: { $0.id == id }),
              tabs[index].phase.canStop else { return }
        bridge?.close(id)
        end(index, phase: .closing)
    }

    func beginShutdown(_ completion: @escaping () -> Void) -> Bool {
        guard let bridge else { return false }
        if afterShutdown != nil { return true }
        controlsEnabled = false
        afterShutdown = completion
        pendingPasswords.removeAll()
        for index in tabs.indices {
            clearTools(tabs[index].id)
            tabs[index].challenge = nil
            tabs[index].surface.view.acceptsShellInput = false
            tabs[index].surface.view.onReconnectFromInput = nil
        }
        bridge.shutdown()
        return true
    }

    private func updateNotice(in window: UUID, for session: UInt64?) {
        windowNotices[window] = session.flatMap { pending[$0] } == nil ? nil : "终端暂不可写，已暂存这段输入。"
    }

    private func noticeFor(_ id: UInt64, _ message: String?) {
        guard let window = tabs.first(where: { $0.id == id })?.windowID,
              windows[window]?.selectedID == id, windowNotices[window] != message else { return }
        windowNotices[window] = message
    }

    private func send(_ bytes: [UInt8], to id: UInt64) {
        guard controlsEnabled, !bytes.isEmpty, let bridge,
              tabs.first(where: { $0.id == id })?.phase.allowsInput == true else { return }
        if let existing = pending[id] {
            guard existing.count + bytes.count <= inputLimit else {
                noticeFor(id, "输入积压：额外输入未发送。")
                return
            }
            pending[id] = existing + bytes
            return
        }
        guard bytes.count <= inputLimit else { noticeFor(id, "输入过长，未发送。"); return }
        switch bridge.write(id, bytes) {
        case FS_OK: noticeFor(id, nil)
        case FS_WOULD_BLOCK:
            pending[id] = bytes
            noticeFor(id, "终端暂不可写，已暂存这段输入。")
        default: noticeFor(id, "终端不再接收输入，本次输入未发送。")
        }
    }

    private func retry(_ id: UInt64) {
        guard let bridge, let bytes = pending[id], controlsEnabled else { return }
        let result = bridge.write(id, bytes)
        guard result != FS_WOULD_BLOCK else { return }
        pending.removeValue(forKey: id)
        noticeFor(id, result == FS_OK ? nil : "未发送的输入已丢弃。")
    }

    func decideHost(_ prompt: SSHChallenge, remember: Bool) {
        guard let index = current(prompt), tabs[index].phase == .awaitingHost else { return }
        tabs[index].phase = .checkingHost
        checkHost(prompt, showUnknown: false, remember: remember)
    }

    func providePassword(_ password: String, for prompt: SSHChallenge, remember: Bool = false) {
        submitPassword(password, for: prompt, remember: remember, saved: false)
    }

    private func submitPassword(_ password: String, for prompt: SSHChallenge, remember: Bool, saved: Bool) {
        guard let index = current(prompt), tabs[index].phase == (saved ? .checkingPassword : .awaitingPassword),
              let scope = passwordScope(for: index), let bridge else { return }
        if bridge.submitPassword(password, session: prompt.session, challenge: prompt.sequence) == FS_OK {
            if remember, canSavePassword(for: scope.profile.id) {
                pendingPasswords[prompt.session, default: []].append((scope, password, passwordRevisions[scope.profile.id]))
            }
            tabs[index].usedSavedPassword = saved
            tabs[index].submittedHop = prompt.hop
            tabs[index].challenge = nil
            tabs[index].phase = .authenticating
        } else {
            block(index, "密码挑战已失效，请重新连接。")
        }
    }

    func canSavePassword(for profile: UUID) -> Bool {
        !removedProfiles.contains(profile) && !clearingPasswords.contains(profile)
    }

    func saveConnection(_ profile: ConnectionProfile, credential: ConnectionCredential?) async throws -> [ConnectionProfile] {
        guard canSavePassword(for: profile.id) else { throw ProfileStore.PasswordError.profileChanged }
        guard let credential else { return try await store.save(profile, credential: nil) }
        await invalidatePassword(for: profile.id)
        defer { finishPasswordRemoval(for: profile.id) }
        return try await store.save(profile, credential: credential)
    }

    func removeProfile(_ profile: UUID) async throws -> [ConnectionProfile] {
        guard !clearingPasswords.contains(profile) else { throw ProfileStore.PasswordError.profileChanged }
        await invalidatePassword(for: profile)
        defer { finishPasswordRemoval(for: profile) }
        let profiles = try await store.remove(profile)
        removedProfiles.insert(profile)
        return profiles
    }

    func forgetPassword(for profile: UUID) async throws {
        guard canSavePassword(for: profile) else { throw ProfileStore.PasswordError.profileChanged }
        await invalidatePassword(for: profile)
        defer { finishPasswordRemoval(for: profile) }
        try await store.removePassword(for: profile)
    }

    private func invalidatePassword(for profile: UUID) async {
        clearingPasswords.insert(profile)
        passwordRevisions[profile] = UUID()
        passwordChange = UUID()
        pendingPasswords = pendingPasswords.mapValues { $0.filter { $0.scope.profile.id != profile } }.filter { !$0.value.isEmpty }
        for index in tabs.indices where passwordScope(for: index)?.profile.id == profile {
            if tabs[index].phase == .checkingPassword { tabs[index].phase = .awaitingPassword }
            else if tabs[index].phase == .checkingKey { failPrivateKey(index, "本机私钥配置已更改，请重新连接。") }
        }
        // An already-dispatched write must finish before the deletion, not recreate the item afterward.
        await passwordWrites[profile]?.task.value
    }

    private func finishPasswordRemoval(for profile: UUID) {
        clearingPasswords.remove(profile)
        passwordChange = UUID()
    }

    private func passwordScope(for index: Int) -> PasswordScope? {
        let tab = tabs[index]
        guard tab.route.indices.contains(tab.hop), let key = tab.hopKeys[tab.hop] else { return nil }
        return PasswordScope(profile: tab.route[tab.hop], key: key, via: Array(tab.route.prefix(tab.hop)))
    }

    private func answerPasswordChallenge(_ prompt: SSHChallenge, index: Int) {
        guard tabs[index].skipSavedPasswordHop != prompt.hop, let scope = passwordScope(for: index),
              canSavePassword(for: scope.profile.id) else {
            tabs[index].phase = .awaitingPassword
            return
        }
        tabs[index].phase = .checkingPassword
        let revision = passwordRevisions[scope.profile.id]
        Task { [weak self, store] in
            let result: Result<String?, Error>
            do { result = .success(try await store.readPassword(for: scope.profile, verifiedKey: scope.key, via: scope.via)) }
            catch { result = .failure(error) }
            guard let self, let index = self.current(prompt), self.tabs[index].phase == .checkingPassword,
                  self.passwordRevisions[scope.profile.id] == revision else { return }
            switch result {
            case let .success(password?): self.submitPassword(password, for: prompt, remember: false, saved: true)
            case .success(nil): self.tabs[index].phase = .awaitingPassword
            case .failure:
                self.tabs[index].passwordMessage = "无法读取已保存的密码，请手动输入。"
                self.tabs[index].phase = .awaitingPassword
            }
        }
    }

    private func answerPrivateKeyChallenge(_ prompt: SSHChallenge, index: Int) {
        guard let scope = passwordScope(for: index), canSavePassword(for: scope.profile.id) else {
            failPrivateKey(index, "本机私钥不可用，请在连接设置中重新选择文件。")
            return
        }
        tabs[index].phase = .checkingKey
        let revision = passwordRevisions[scope.profile.id]
        Task { [weak self, store] in
            let result: Result<PrivateKeyCredential?, Error>
            do { result = .success(try await store.readPrivateKey(for: scope)) }
            catch { result = .failure(error) }
            guard let self, let index = self.current(prompt), self.tabs[index].phase == .checkingKey,
                  self.passwordRevisions[scope.profile.id] == revision, let bridge = self.bridge else { return }
            switch result {
            case let .success(credential?):
                guard bridge.submitPrivateKey(credential.key, passphrase: credential.passphrase, session: prompt.session,
                                              challenge: prompt.sequence) == FS_OK else {
                    self.failPrivateKey(index, "私钥挑战已失效，请重新连接。")
                    return
                }
                self.tabs[index].submittedHop = prompt.hop
                self.tabs[index].challenge = nil
                self.tabs[index].phase = .authenticating
            case .success(nil):
                self.failPrivateKey(index, "未找到与此连接匹配的私钥，请在连接设置中重新选择文件。")
            case .failure:
                self.failPrivateKey(index, "无法读取本机加密私钥，请检查连接设置。")
            }
        }
    }

    private func failPrivateKey(_ index: Int, _ message: String) {
        bridge?.close(tabs[index].id)
        end(index, phase: .privateKeyFailed(message))
    }

    private func persistSuccessfulPassword(for session: UInt64) {
        for entry in pendingPasswords.removeValue(forKey: session) ?? [] { persist(entry, for: session) }
    }

    private func persist(_ entry: PendingPassword, for session: UInt64) {
        let profile = entry.scope.profile.id
        let id = UUID()
        let previous = passwordWrites[profile]?.task
        let task = Task { [weak self, store] in
            await previous?.value
            guard let self else { return }
            defer { if self.passwordWrites[profile]?.id == id { self.passwordWrites.removeValue(forKey: profile) } }
            guard self.passwordRevisions[profile] == entry.revision else { return }
            do {
                try await store.savePassword(entry.password, for: entry.scope)
                self.passwordChange = UUID()
            } catch {
                self.noticeFor(session, "登录成功，但未能在本机加密保存密码。")
            }
        }
        passwordWrites[profile] = (id, task)
    }

    private func current(_ prompt: SSHChallenge) -> Int? {
        guard controlsEnabled else { return nil }
        return tabs.firstIndex { $0.id == prompt.session && $0.challenge == prompt }
    }

    private func checkHost(_ prompt: SSHChallenge, showUnknown: Bool, remember: Bool) {
        guard let index = current(prompt), case let .host(offered) = prompt.request,
              tabs[index].route.indices.contains(prompt.hop) else { return }
        let profile = tabs[index].route[prompt.hop]
        let via = Array(tabs[index].route.prefix(prompt.hop))
        Task { [weak self, store] in
            do {
                let result = try await store.checkTrust(for: profile, offered: offered, remember: remember, via: via)
                guard let self, let index = self.current(prompt), let bridge = self.bridge else { return }
                switch result {
                case let .changed(known):
                    self.tabs[index].expectedKey = known
                    self.tabs[index].rejectedKey = offered
                    self.block(index, "主机密钥与已保存记录不符。请联系管理员核对，不能继续连接。")
                case .unknown where showUnknown:
                    self.tabs[index].phase = .awaitingHost
                case .matches, .unknown:
                    guard bridge.approveHost(prompt.session, prompt.sequence) == FS_OK else {
                        self.block(index, "主机密钥挑战已失效，请重新连接。")
                        return
                    }
                    self.tabs[index].hopKeys[prompt.hop] = offered
                    self.tabs[index].challenge = nil
                    self.tabs[index].phase = .authenticating
                }
            } catch {
                guard let self, let index = self.current(prompt) else { return }
                self.block(index, "无法读取或保存主机信任记录，连接已阻止。")
            }
        }
    }

    private func block(_ index: Int, _ reason: String) {
        bridge?.close(tabs[index].id)
        end(index, phase: .blocked(reason))
    }

    private func receiveChallenge(_ event: CoreEvent, index: Int) {
        let tab = tabs[index]
        let nextHost = tab.phase == .connecting ? 0 : (tab.phase == .authenticating ? tab.submittedHop.map { $0 + 1 } : nil)
        if event.signal == FS_SSH_HOST_KEY, tab.challenge == nil, event.hop == nextHost,
           tab.route.indices.contains(event.hop), let key = SSHHostKey(challenge: event.bytes) {
            let prompt = SSHChallenge(session: event.session, sequence: event.value, hop: event.hop, request: .host(key))
            tabs[index].hop = event.hop
            tabs[index].usedSavedPassword = false
            tabs[index].passwordMessage = nil
            tabs[index].challenge = prompt
            tabs[index].phase = .checkingHost
            checkHost(prompt, showUnknown: true, remember: false)
        } else if tab.phase == .authenticating, tab.challenge == nil,
                  event.hop == tab.hop, tab.submittedHop != event.hop, tab.hopKeys[event.hop] != nil,
                  tab.route.indices.contains(event.hop) {
            let method = tab.route[event.hop].authentication
            if event.signal == FS_SSH_PASSWORD, method == .password {
                let prompt = SSHChallenge(session: event.session, sequence: event.value, hop: event.hop, request: .password)
                tabs[index].challenge = prompt
                answerPasswordChallenge(prompt, index: index)
            } else if event.signal == FS_SSH_PRIVATE_KEY, method == .key {
                let prompt = SSHChallenge(session: event.session, sequence: event.value, hop: event.hop, request: .privateKey)
                tabs[index].challenge = prompt
                answerPrivateKeyChallenge(prompt, index: index)
            } else {
                block(index, "收到与连接设置不符的 SSH 认证方式，连接已阻止。")
            }
        } else {
            block(index, "收到无效的 SSH 登录顺序，连接已阻止。")
        }
    }

    private func receive(_ events: [CoreEvent]) {
        guard controlsEnabled else { return }
        for event in events {
            guard let index = tabs.firstIndex(where: { $0.id == event.session }) else { continue }
            let surface = tabs[index].surface
            if case .blocked = tabs[index].phase { continue }
            if case .privateKeyFailed = tabs[index].phase { continue }
            if tabs[index].phase == .closing && event.kind != FS_EVENT_CANCELLED
                && event.kind != FS_EVENT_EXITED && event.kind != FS_EVENT_FAILED { continue }
            switch event.kind {
            case FS_EVENT_STARTED:
                let required: LocalPhase = tabs[index].profile == nil ? .starting : .authenticating
                let tab = tabs[index]
                guard tab.phase == required, tab.challenge == nil,
                      tab.profile == nil || (tab.submittedHop == tab.route.indices.last && tab.hopKeys.count == tab.route.count) else {
                    block(index, "会话未完成准备，连接已阻止。")
                    continue
                }
                tabs[index].phase = .active
                tabs[index].shellOpened = true
                surface.view.acceptsShellInput = true
                persistSuccessfulPassword(for: event.session)
            case FS_EVENT_SSH_CHALLENGE: receiveChallenge(event, index: index)
            case FS_EVENT_SSH_TOOL_RESULT: finishTool(event)
            case FS_EVENT_SSH_TOOL_PROGRESS: reportToolProgress(event)
            case FS_EVENT_OUTPUT:
                if tabs[index].shellOpened { surface.feed(event.bytes) }
            case FS_EVENT_INPUT_READY: retry(event.session)
            case FS_EVENT_EXITED: end(index, phase: .exited(event.value, event.signal))
            case FS_EVENT_CANCELLED: end(index, phase: .cancelled)
            case FS_EVENT_FAILED:
                let tab = tabs[index]
                let savedPasswordRejected = event.value == FS_FAILURE_SSH_AUTH_REJECTED
                    && tab.phase == .authenticating && tab.usedSavedPassword
                if tab.phase == .authenticating, tab.submittedHop == tab.hop,
                   tab.route.indices.contains(tab.hop), tab.route[tab.hop].authentication == .key,
                   let reason = self.privateKeyFailure(event.value) {
                    end(index, phase: .privateKeyFailed(reason))
                } else {
                    end(index, phase: savedPasswordRejected ? .savedPasswordRejected : .failed(event.value))
                }
            default: break
            }
        }
    }

    private func privateKeyFailure(_ status: Int32) -> String? {
        switch status {
        case FS_FAILURE_SSH_AUTH_REJECTED: "服务器未接受此私钥对应的公钥，请核对用户名和服务器授权。"
        case FS_FAILURE_SSH_KEY_INVALID, FS_FAILURE_SSH_KEY_UNSUPPORTED: "私钥格式无效或不受支持，请重新选择文件。"
        case FS_FAILURE_SSH_KEY_PASSPHRASE_REQUIRED, FS_FAILURE_SSH_KEY_DECRYPT_FAILED: "无法解锁私钥，请重新选择文件并核对口令。"
        default: nil
        }
    }

    private func diagnose(_ tab: SessionTab, ending phase: LocalPhase) -> SSHFailureDetails? {
        guard !tab.route.isEmpty else { return nil }
        var hop = tab.hop
        let stage: String
        switch phase {
        case .blocked, .failed(FS_FAILURE_SSH_HOST_CHANGED), .failed(FS_FAILURE_SSH_HOST_REJECTED): stage = "核对主机"
        case .privateKeyFailed, .savedPasswordRejected, .failed(FS_FAILURE_SSH_AUTH_REJECTED): stage = "身份认证"
        case .failed(FS_FAILURE_SSH_SHELL_REJECTED): stage = "打开远端终端"
        case .failed(FS_FAILURE_SSH_CONNECT), .failed(FS_FAILURE_SSH_ALGORITHM):
            stage = "建立 SSH 通道"
            if let submitted = tab.submittedHop, tab.route.indices.contains(submitted + 1) { hop = submitted + 1 }
        case .failed(FS_FAILURE_SSH_PROMPT_EXPIRED):
            stage = tab.challenge?.request == .password ? "等待认证" : "等待确认"
        case .failed:
            if tab.shellOpened || phase == .failed(FS_FAILURE_SSH_LOST) {
                return SSHFailureDetails(hop: "连接链路（具体跳点未知）", stage: tab.shellOpened ? "已连接会话" : "准备会话", reason: phase.caption)
            }
            stage = "准备会话"
        default: return nil
        }
        guard tab.route.indices.contains(hop) else { return nil }
        let label = hop == tab.route.count - 1 ? "最终主机" : "跳板 \(hop + 1)"
        return SSHFailureDetails(hop: "\(label) · \(tab.route[hop].name)", stage: stage, reason: phase.caption)
    }

    private func end(_ index: Int, phase: LocalPhase) {
        let tab = tabs[index]
        let id = tab.id
        let reconnectOnInput = tab.phase == .active && tab.profile != nil && phase == .failed(FS_FAILURE_SSH_LOST)
        if reconnectOnInput { releasingLostSessions.insert(id) }
        tabs[index].failure = diagnose(tab, ending: phase)
        tabs[index].canReconnectFromInput = reconnectOnInput
        tab.surface.view.acceptsShellInput = false
        if reconnectOnInput {
            tab.surface.view.onReconnectFromInput = { [weak self] in self?.reconnectFromInput(id) }
        } else {
            tab.surface.view.onReconnectFromInput = nil
        }
        tabs[index].challenge = nil
        tabs[index].phase = phase
        clearTools(id)
        pendingPasswords.removeValue(forKey: id)
        if pending.removeValue(forKey: id) != nil { noticeFor(id, "会话结束，未发送的输入已丢弃。") }
    }

    private func didStop(_ status: Int32) {
        bridge = nil
        if let done = afterShutdown {
            afterShutdown = nil
            done()
        } else {
            controlsEnabled = false
            for i in tabs.indices where tabs[i].phase.canStop { end(i, phase: .failed(FS_FAILURE_INTERNAL)) }
            engineNotice = "终端核心已停止（\(status)）。请重新打开 FastShell。"
        }
    }
}
