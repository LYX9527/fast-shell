import AppKit
import Combine
import FastShellCore
import Foundation

/// One slot per logical connection, not per document, JDBC worker, or HTTP request.
/// Unique tokens let an asynchronous teardown release only its own reservation.
@MainActor final class WorkbenchConnectionSlots {
    private let limit: Int
    private var leases: Set<UUID> = []

    init(limit: Int) { self.limit = limit }

    func acquire() -> UUID? {
        guard leases.count < limit else { return nil }
        let lease = UUID()
        leases.insert(lease)
        return lease
    }

    func release(_ lease: UUID) { leases.remove(lease) }
}

/// Profile IDs are tab identities inside a window. A second window can use the
/// same saved profile independently, while sharing the app's admission limits.
@MainActor final class WorkbenchWindowConnections: ObservableObject {
    @Published private(set) var databases: [UUID: DatabaseSessionModel] = [:]
    @Published private(set) var vectors: [UUID: VectorDBSessionModel] = [:]
    @Published private(set) var rdp: [UUID: RDPSessionModel] = [:]
    private var observations: [WorkbenchContent: AnyCancellable] = [:]
    private let store: ProfileStore
    private let databaseSlots: WorkbenchConnectionSlots
    private let rdpSlots: WorkbenchConnectionSlots
    private weak var window: NSWindow?
    var didSelectCatalog: ((UUID, String?) -> Void)?

    init(store: ProfileStore, databaseSlots: WorkbenchConnectionSlots, rdpSlots: WorkbenchConnectionSlots) {
        self.store = store
        self.databaseSlots = databaseSlots
        self.rdpSlots = rdpSlots
    }

    func databaseTab(_ id: UUID) -> DatabaseSessionModel {
        if let existing = databases[id] { return existing }
        let session = DatabaseSessionModel(slots: databaseSlots)
        session.didSelectCatalog = { [weak self, weak session] name in
            guard let self, let session, databases[id] === session else { return }
            didSelectCatalog?(id, name)
        }
        observe(session, on: .database(id))
        databases[id] = session
        return session
    }

    func vectorTab(_ id: UUID) -> VectorDBSessionModel {
        if let existing = vectors[id] { return existing }
        let session = VectorDBSessionModel(slots: databaseSlots)
        observe(session, on: .vectorDB(id))
        vectors[id] = session
        return session
    }

    func rdpTab(_ id: UUID) -> RDPSessionModel {
        if let existing = rdp[id] { return existing }
        let session = RDPSessionModel(store: store, slots: rdpSlots)
        if let window { session.attachWindow(window) }
        observe(session, on: .rdp(id))
        rdp[id] = session
        return session
    }

    func attachWindow(_ window: NSWindow) {
        self.window = window
        for session in rdp.values { session.attachWindow(window) }
    }

    func close(_ page: WorkbenchContent) {
        observations.removeValue(forKey: page)
        switch page {
        case let .database(id): databases.removeValue(forKey: id)?.close()
        case let .vectorDB(id): vectors.removeValue(forKey: id)?.close()
        case let .rdp(id): rdp.removeValue(forKey: id)?.close()
        default: break
        }
    }

    func closeAll() {
        for page in Array(observations.keys) { close(page) }
    }

    private func observe<Session: ObservableObject>(_ session: Session, on page: WorkbenchContent)
    where Session.ObjectWillChangePublisher == ObservableObjectPublisher {
        observations[page] = session.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }
}

@MainActor
final class WorkspaceModel: ObservableObject {
    @Published var tabs: [SessionTab] = []
    @Published private(set) var recentWorkspace: RecentWorkspace?
    // Shared by all workbench windows for this run. nil represents the ungrouped connections.
    @Published private(set) var expandedConnectionGroups: Set<UUID?> = []
    private static let recentWorkspaceKey = "workbench.recentWorkspace"
    private let preferences: UserDefaults?
    let store: ProfileStore
    typealias DownloadConflictResolver = @MainActor (SFTPDownload.Conflict) async throws -> SFTPDownload.Decision
    let resolveDownloadConflict: DownloadConflictResolver?
    let transferWindows = NSMapTable<NSUUID, NSWindow>.strongToWeakObjects()
    let downloadConflicts = DownloadConflictPresenter()
    private(set) lazy var transfers = TransferQueue(isConnected: { [weak self] in
        self?.hasRemoteSession($0) == true
    }, run: { [weak self] request, report in
        guard let self else { throw TransferIssue(WorkbenchLocalization.string("SSH 会话已关闭。")) }
        return try await self.runTransfer(request, report: report)
    })
    var sshAvailable: Bool { CoreBridge.sshAvailable }
    nonisolated static let primaryWindowID = UUID()
    @Published var windows: [UUID: SessionLayout] = [primaryWindowID: SessionLayout()]
    @Published var windowNotices: [UUID: String] = [:]
    @Published var engineNotice: String?
    @Published var controlsEnabled = true
    @Published private(set) var catalogChange = UUID()

    let databaseSlots = WorkbenchConnectionSlots(limit: 10)
    private let rdpSlots = WorkbenchConnectionSlots(limit: 5)
    private var windowConnections: [UUID: WorkbenchWindowConnections] = [:]
    private var initialConnections: [UUID: ConnectionProfile] = [:]
    private var workspaceWindows: [UUID: SavedWorkspace.Window] = [:]
    private var shownWindows: Set<UUID> = []
    private var openingRestored: Set<UInt64> = []
    // Restore-only entries have no core job or PTY. Use the opposite end of the monotonic core IDs.
    // App-owned tabs count down; Rust-owned IDs are allocated from the other end.
    private var nextAppTabID = UInt64.max

    func allocateAppTabID() -> UInt64 {
        defer { nextAppTabID -= 1 }
        return nextAppTabID
    }
    var bridge: CoreBridge?
    var terminalSessions: [UInt64: TerminalConnectorSession] = [:]
    var dockerLogWindows: [UInt64: DockerLogsWindow] = [:]
    var sequence = 0
    var pending: [UInt64: [UInt8]] = [:]
    var afterShutdown: (() -> Void)?
    let inputLimit = 128 * 1024
    @Published var passwordChange = UUID()
    var passwordRevisions: [UUID: UUID] = [:]
    @Published var removedProfiles: Set<UUID> = []
    @Published var clearingPasswords: Set<UUID> = []
    typealias PendingPassword = (scope: PasswordScope, password: String, revision: UUID?)
    var pendingPasswords: [UInt64: [PendingPassword]] = [:]
    var passwordWrites: [UUID: (id: UUID, task: Task<Void, Never>)] = [:]
    var toolSequence: Int32 = 0
    struct PendingTool {
        let session: UInt64
        let reply: CheckedContinuation<[UInt8], any Error>
        let progress: (@MainActor (SSHTransferProgress) -> Void)?
    }
    var tools: [Int32: PendingTool] = [:]
    @Published var pausedMetrics: Set<UInt64> = []
    var reconnecting: Set<UInt64> = []
    var releasingLostSessions: Set<UInt64> = []
    @Published var liveForwards: [UInt64: [LiveForward]] = [:]
    var forwardSequence: Int32 = 0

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
            @MainActor func capture(_ pane: SessionPane) -> SavedWorkspace.Window.Pane {
                let ordered = tabs(in: window, pane: pane)
                let shells = ordered.filter { !$0.isExternalTerminal }
                let entries = shells.map { tab in
                    tab.restoredEntry ?? SavedWorkspace.Entry(title: tab.title, profileID: tab.profile?.id,
                                                             remoteDirectory: tab.lastRemoteDirectory,
                                                             routeStamp: tab.lastRemoteDirectory == nil ? nil : SavedWorkspace.routeStamp(tab.route))
                }
                let preceding = ordered.firstIndex { $0.id == layout[pane] }.map { index in
                    ordered[..<index].filter { !$0.isExternalTerminal }.count
                } ?? 0
                // Keep the selected tab's index after filtering, or fall back to its next/previous neighbor.
                let selected = shells.indices.last.map { min(preceding, $0) }
                return SavedWorkspace.Window.Pane(entries: entries, selected: selected)
            }
            let left = capture(.left), right = capture(.right)
            let grid = layout.isGrid ? SavedWorkspace.Window.Grid(bottomLeft: capture(.bottomLeft), bottomRight: capture(.bottomRight),
                                                                  focused: layout.focused) : nil
            return SavedWorkspace.Window(left: left.entries, right: right.entries,
                                         selectedLeft: left.selected, selectedRight: right.selected,
                                         split: layout.isSplit, focusRight: layout.focused == .right, grid: grid)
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
            if saved.grid != nil { layout.enableGrid() }
            else if saved.split { layout.enableSplit() }
            layout.focused = saved.focused
            func entries(_ items: [SavedWorkspace.Entry]) -> [UInt64] {
                items.map { entry in
                    let id = allocateAppTabID()
                    var tab = SessionTab(id: id, windowID: window, title: entry.title, surface: TerminalSurface(), phase: .restored)
                    tab.restoredEntry = entry
                    tabs.append(tab)
                    return id
                }
            }
            for pane in layout.activePanes {
                let state = saved[pane]
                let ids = entries(state.entries)
                layout[tabsIn: pane] = ids
                layout[pane] = state.selected.flatMap { ids.indices.contains($0) ? ids[$0] : nil }
            }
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
                        noticeFor(id, WorkbenchLocalization.string("保存的连接已不存在。请从左栏选择一个连接。"))
                        return
                    }
                    openRestoredRoute(route, title: profile.name, in: tab.windowID, replacing: id)
                } catch {
                    if tabs.contains(where: { $0.id == id }) { noticeFor(id, WorkbenchLocalization.string("无法读取保存的连接或跳板路线。")) }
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

    func connectionSessions(in window: UUID) -> WorkbenchWindowConnections {
        if let connections = windowConnections[window] { return connections }
        let connections = WorkbenchWindowConnections(store: store, databaseSlots: databaseSlots, rdpSlots: rdpSlots)
        connections.didSelectCatalog = { [weak self, weak connections] id, name in
            guard let self, let connections, self.windowConnections[window] === connections,
                  self.windows[window]?.selectedContent == .database(id) else { return }
            self.rememberWorkspace(.database(id, catalog: name))
        }
        windowConnections[window] = connections
        return connections
    }

    func rdpSession(_ profileID: UUID, in window: UUID) -> RDPSessionModel? {
        windowConnections[window]?.rdp[profileID]
    }

    func refreshRDPPasswordStatus(_ profileID: UUID) async {
        let sessions = windowConnections.values.compactMap { $0.rdp[profileID] }
        for session in sessions { await session.refreshPasswordStatus() }
    }

    func closeAllConnections() {
        windowConnections.values.forEach { $0.closeAll() }
    }

    func closeWindow(_ window: UUID) {
        transferWindows.removeObject(forKey: window as NSUUID)
        windowConnections.removeValue(forKey: window)?.closeAll()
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
            layout.enableSplit()
            let shellFocused = layout.selectedContent == .terminal
            let alternative = layout[tabsIn: .left].last { $0 != layout[.left] }
            if let id = shellFocused ? alternative : (layout[.left] ?? alternative) {
                layout.removeTabs([id], from: .left)
                layout[tabsIn: .right] = [id]
                layout[.right] = id
            }
            if shellFocused { layout.focused = .right }
        }
        windows[window] = layout
        updateNotice(in: window, for: layout.selectedID)
    }

    func enableGrid(in window: UUID) {
        guard controlsEnabled, var layout = windows[window], !layout.isGrid else { return }
        layout.enableGrid()
        windows[window] = layout
    }

    func disableGrid(in window: UUID) {
        guard controlsEnabled, var layout = windows[window], layout.isGrid else { return }
        layout.collapseGrid()
        windows[window] = layout
        updateNotice(in: window, for: layout.selectedID)
    }

    func showContent(_ page: WorkbenchContent, in window: UUID) {
        guard var layout = windows[window] else { return }
        layout.selectContent(page, in: layout.pane(for: page) ?? layout.focused)
        windows[window] = layout
        switch page {
        case let .database(id):
            rememberWorkspace(.database(id, catalog: windowConnections[window]?.databases[id]?.recentCatalog))
        case let .vectorDB(id): rememberWorkspace(.vectorDB(id))
        default: break
        }
        updateNotice(in: window, for: layout.selectedID)
    }

    func moveContent(_ page: WorkbenchContent, to pane: SessionPane, in window: UUID) {
        guard controlsEnabled, page != .terminal, var layout = windows[window],
              let source = layout.pane(for: page) else { return }
        if pane == .bottomLeft || pane == .bottomRight { layout.enableGrid() }
        if !layout.isSplit {
            guard pane == .left || pane == .right else { return }
            layout.enableSplit()
            if pane == .left, let id = layout[.left] ?? layout[tabsIn: .left].last {
                layout.removeTabs([id], from: .left)
                layout[tabsIn: .right] = [id]
                layout[.right] = id
            }
        } else if source == pane || layout.paneID(for: pane) == nil { return }
        layout.selectContent(page, in: pane)
        windows[window] = layout
        updateNotice(in: window, for: layout.selectedID)
    }

    func removeContent(_ page: WorkbenchContent, in window: UUID) {
        guard var layout = windows[window], let pane = layout.pane(for: page) else { return }
        layout.removeContent(page)
        if pane == .right { layout.collapseVacatedRightPane() }
        windows[window] = layout
        updateNotice(in: window, for: layout.selectedID)
    }

    func moveTab(_ id: UInt64, to pane: SessionPane, in window: UUID) {
        guard controlsEnabled, var layout = windows[window], let source = layout.pane(containing: id),
              tabs.contains(where: { $0.id == id && $0.windowID == window }) else { return }
        if pane == .bottomLeft || pane == .bottomRight { layout.enableGrid() }
        if !layout.isSplit {
            guard pane == .left || pane == .right else { return }
            layout.enableSplit()
            if pane == .left {
                // Explicitly splitting to the left should create the second pane even with one tab.
                let other = layout[.left].flatMap { $0 == id ? nil : $0 }
                    ?? layout[tabsIn: .left].last { $0 != id }
                if let other {
                    layout.removeTabs([other], from: .left)
                    layout[tabsIn: .right] = [other]
                    layout[.right] = other
                }
            }
        } else if layout.paneID(for: pane) == nil { return }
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
              layout.paneID(for: pane) != nil else { return }
        layout.focused = pane
        windows[window] = layout
        updateNotice(in: window, for: layout.selectedID)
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
        for pane in layout.activePanes {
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
            tab.surface.assistant.connectionEnded()
            tab.nativeConnection?.close()
            reconnecting.remove(tab.id)
            releasingLostSessions.remove(tab.id)
            tab.surface.view.onReconnectFromInput = nil
            terminalSessions.removeValue(forKey: tab.id)?.close()
            pending.removeValue(forKey: tab.id)
            pendingPasswords.removeValue(forKey: tab.id)
            clearTools(tab.id)
            tab.surface.view.acceptsShellInput = false
        }
        let closedIDs = Set(closing.map(\.id))
        tabs.removeAll { closedIDs.contains($0.id) }
        guard var layout = windows[window] else { return }
        let previousSelection = layout.selectedID
        let previousFocus = layout.focused
        let closedRightShell = layout[tabsIn: .right].contains { closedIDs.contains($0) }
        for pane in layout.activePanes { layout.removeTabs(closedIDs, from: pane) }
        let reset = resetEmptyLayout && !layout.isGrid && layout.tabIDs.isEmpty && !layout.hasAuxiliaryTabs
        if reset {
            layout = SessionLayout()
        } else {
            if closedRightShell { layout.collapseVacatedRightPane() }
            if previousSelection != nil, layout.selectedID == nil, layout.selectedContent == .terminal,
               let other = layout.activePanes.first(where: { layout[$0] != nil || layout.content(in: $0) != .terminal }) {
                layout.focused = other
            }
        }
        windows[window] = layout
        if reset || previousSelection != layout.selectedID || previousFocus != layout.focused {
            updateNotice(in: window, for: layout.selectedID)
        }
    }

    func updateNotice(in window: UUID, for session: UInt64?) {
        windowNotices[window] = session.flatMap { pending[$0] } == nil ? nil : WorkbenchLocalization.string("终端暂不可写，已暂存这段输入。")
    }

    func noticeFor(_ id: UInt64, _ message: String?) {
        guard let window = tabs.first(where: { $0.id == id })?.windowID,
              windows[window]?.selectedID == id, windowNotices[window] != message else { return }
        windowNotices[window] = message
    }
}
