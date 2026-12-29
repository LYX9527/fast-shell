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

/// Tab IDs inside a window may equal the primary profile ID or be distinct secondary
/// split session UUIDs (`TabID != ProfileID`) mapped back to `realProfileID`.
@MainActor final class WorkbenchWindowConnections: ObservableObject {
    @Published private(set) var databases: [UUID: DatabaseSessionModel] = [:]
    @Published private(set) var vectors: [UUID: VectorDBSessionModel] = [:]
    @Published private(set) var rdp: [UUID: RDPSessionModel] = [:]
    @Published private(set) var secondaryServices: [UUID: ServiceWorkbenchTab] = [:]
    @Published private(set) var tabProfileIDs: [UUID: UUID] = [:]
    @Published private(set) var tabOrdinals: [UUID: Int] = [:]

    private struct ServiceRetirement {
        let token = UUID()
        let completion: Task<Void, Never>
    }
    private var secondaryServiceRetirements: [UUID: ServiceRetirement] = [:]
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

    func resolvedProfileID(forTab tabID: UUID) -> UUID {
        tabProfileIDs[tabID] ?? EnvironmentContextStore.shared.resolvedConnectionID(tabID) ?? tabID
    }

    func ordinal(forTab tabID: UUID) -> Int? {
        guard let ord = tabOrdinals[tabID], ord >= 2 else { return nil }
        return ord
    }

    private func assignNextOrdinal(forTab tabID: UUID, realProfileID: UUID, hasPrimaryOpen: Bool) {
        var usedOrdinals = Set<Int>()
        if hasPrimaryOpen || tabID == realProfileID {
            usedOrdinals.insert(1)
        }
        for (existingTab, mappedProfile) in tabProfileIDs where mappedProfile == realProfileID && existingTab != tabID {
            usedOrdinals.insert(tabOrdinals[existingTab] ?? 1)
        }
        if tabID == realProfileID {
            tabOrdinals[tabID] = 1
            return
        }
        var next = 2
        while usedOrdinals.contains(next) { next += 1 }
        tabOrdinals[tabID] = next
    }

    func databaseTab(_ id: UUID, profileID: UUID? = nil) -> DatabaseSessionModel {
        let realProfileID = profileID ?? tabProfileIDs[id] ?? id
        tabProfileIDs[id] = realProfileID
        if realProfileID != id {
            EnvironmentContextStore.shared.registerTabProfileAlias(tabID: id, profileID: realProfileID)
        }
        if let existing = databases[id] { return existing }
        assignNextOrdinal(forTab: id, realProfileID: realProfileID, hasPrimaryOpen: databases[realProfileID] != nil)
        let session = DatabaseSessionModel(slots: databaseSlots)
        session.didSelectCatalog = { [weak self, weak session] name in
            guard let self, let session, self.databases[id] === session else { return }
            self.didSelectCatalog?(realProfileID, name)
        }
        observeDatabase(session, on: .database(id))
        databases[id] = session
        return session
    }

    func openSecondaryDatabaseTab(for profileID: UUID) -> (tabID: UUID, session: DatabaseSessionModel) {
        let tabID = UUID()
        let session = databaseTab(tabID, profileID: profileID)
        return (tabID, session)
    }

    func openSecondaryServiceTab(
        _ profile: ServiceProfile,
        primaryTabs: ServiceWorkbenchTabs,
        using store: ProfileStore
    ) -> UUID? {
        guard primaryTabs.tabs.count + secondaryServices.count < 16 else { return nil }
        let tabID = UUID()
        tabProfileIDs[tabID] = profile.id
        EnvironmentContextStore.shared.registerTabProfileAlias(tabID: tabID, profileID: profile.id)
        assignNextOrdinal(
            forTab: tabID,
            realProfileID: profile.id,
            hasPrimaryOpen: primaryTabs.tabs[profile.id] != nil
        )
        secondaryServices[tabID] = ServiceWorkbenchTab(profile, using: store)
        return tabID
    }

    func serviceTab(for tabID: UUID, primary: ServiceWorkbenchTabs) -> ServiceWorkbenchTab? {
        primary.tabs[tabID] ?? secondaryServices[tabID]
    }

    func allServiceTabs(combining primary: ServiceWorkbenchTabs) -> [UUID: ServiceWorkbenchTab] {
        var combined = primary.tabs
        for (k, v) in secondaryServices { combined[k] = v }
        return combined
    }

    func isDisconnectingService(tabID: UUID, router: WorkbenchContentRouter) -> Bool {
        if secondaryServices[tabID] != nil {
            return secondaryServiceRetirements[tabID] != nil
        }
        return router.services.isDisconnecting(tabID)
    }

    func connectService(
        tabID: UUID,
        profile: ServiceProfile,
        router: WorkbenchContentRouter,
        store: ProfileStore,
        drivers: DatabaseWorkbenchModel
    ) {
        if let secondary = secondaryServices[tabID] {
            secondary.connect(profile, using: store, drivers: drivers, after: secondaryServiceRetirements[tabID]?.completion)
            objectWillChange.send()
        } else {
            router.services.connect(profile, using: store, drivers: drivers)
        }
    }

    func disconnectService(tabID: UUID, router: WorkbenchContentRouter) {
        if let secondary = secondaryServices[tabID] {
            guard let completion = secondary.disconnect() else {
                objectWillChange.send()
                return
            }
            let entry = ServiceRetirement(completion: completion)
            secondaryServiceRetirements[tabID] = entry
            objectWillChange.send()
            Task { [weak self] in
                await completion.value
                guard self?.secondaryServiceRetirements[tabID]?.token == entry.token else { return }
                self?.secondaryServiceRetirements.removeValue(forKey: tabID)
            }
        } else {
            router.services.disconnect(tabID)
        }
    }

    func vectorTab(_ id: UUID) -> VectorDBSessionModel {
        if let existing = vectors[id] { return existing }
        let session = VectorDBSessionModel(slots: databaseSlots)
        observeVectorDB(session, on: .vectorDB(id))
        vectors[id] = session
        return session
    }

    func rdpTab(_ id: UUID) -> RDPSessionModel {
        if let existing = rdp[id] { return existing }
        let session = RDPSessionModel(store: store, slots: rdpSlots)
        if let window { session.attachWindow(window) }
        observeRDP(session, on: .rdp(id))
        rdp[id] = session
        return session
    }

    func attachWindow(_ window: NSWindow) {
        self.window = window
        for session in rdp.values { session.attachWindow(window) }
    }

    func detachSession(for page: WorkbenchContent) -> AnyObject? {
        observations.removeValue(forKey: page)
        switch page {
        case let .database(id):
            return databases.removeValue(forKey: id)
        case let .vectorDB(id):
            return vectors.removeValue(forKey: id)
        case let .rdp(id):
            return rdp.removeValue(forKey: id)
        case let .service(id):
            return secondaryServices.removeValue(forKey: id)
        default:
            return nil
        }
    }

    func adoptTransferredSession(_ object: AnyObject, for page: WorkbenchContent, realProfileID: UUID?) {
        switch page {
        case let .database(id):
            guard let session = object as? DatabaseSessionModel else { return }
            let realID = realProfileID ?? session.profile?.id ?? id
            tabProfileIDs[id] = realID
            if realID != id { EnvironmentContextStore.shared.registerTabProfileAlias(tabID: id, profileID: realID) }
            assignNextOrdinal(forTab: id, realProfileID: realID, hasPrimaryOpen: databases[realID] != nil)
            observeDatabase(session, on: .database(id))
            databases[id] = session
        case let .vectorDB(id):
            guard let session = object as? VectorDBSessionModel else { return }
            observeVectorDB(session, on: .vectorDB(id))
            vectors[id] = session
        case let .rdp(id):
            guard let session = object as? RDPSessionModel else { return }
            if let window { session.attachWindow(window) }
            observeRDP(session, on: .rdp(id))
            rdp[id] = session
        case let .service(id):
            guard let tab = object as? ServiceWorkbenchTab else { return }
            let realID = realProfileID ?? tab.profile.id
            tabProfileIDs[id] = realID
            if realID != id { EnvironmentContextStore.shared.registerTabProfileAlias(tabID: id, profileID: realID) }
            assignNextOrdinal(forTab: id, realProfileID: realID, hasPrimaryOpen: false)
            secondaryServices[id] = tab
        default:
            break
        }
    }

    func close(_ page: WorkbenchContent) {
        observations.removeValue(forKey: page)
        switch page {
        case let .database(id):
            databases.removeValue(forKey: id)?.close()
            cleanupTabAlias(id)
        case let .vectorDB(id):
            vectors.removeValue(forKey: id)?.close()
            cleanupTabAlias(id)
        case let .rdp(id):
            rdp.removeValue(forKey: id)?.close()
            cleanupTabAlias(id)
        case let .service(id):
            if let secondary = secondaryServices.removeValue(forKey: id) {
                _ = secondary.disconnect()
            }
            secondaryServiceRetirements.removeValue(forKey: id)
            cleanupTabAlias(id)
        default:
            break
        }
    }

    func closeAllSecondaryServices() {
        for id in Array(secondaryServices.keys) {
            close(.service(id))
        }
    }

    private func cleanupTabAlias(_ tabID: UUID) {
        tabProfileIDs.removeValue(forKey: tabID)
        tabOrdinals.removeValue(forKey: tabID)
        EnvironmentContextStore.shared.unregisterTabProfileAlias(tabID: tabID)
    }

    func closeAll() {
        for page in Array(observations.keys) { close(page) }
        closeAllSecondaryServices()
    }

    private func observeDatabase(_ session: DatabaseSessionModel, on page: WorkbenchContent) {
        observations[page] = Publishers.CombineLatest3(session.$connected, session.$profile, session.$databases)
            .removeDuplicates { lhs, rhs in
                lhs.0 == rhs.0 && lhs.1 == rhs.1 && lhs.2 == rhs.2
            }
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    private func observeVectorDB(_ session: VectorDBSessionModel, on page: WorkbenchContent) {
        observations[page] = Publishers.CombineLatest3(session.$connected, session.$profile, session.$databases)
            .removeDuplicates { lhs, rhs in
                lhs.0 == rhs.0 && lhs.1 == rhs.1 && lhs.2 == rhs.2
            }
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    private func observeRDP(_ session: RDPSessionModel, on page: WorkbenchContent) {
        observations[page] = Publishers.CombineLatest(session.$phase, session.$profile)
            .removeDuplicates { lhs, rhs in
                lhs.0 == rhs.0 && lhs.1 == rhs.1
            }
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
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
    @Published var liveBroadcastTargets: [UUID: Set<UInt64>] = [:]
    @Published var engineNotice: String?
    @Published var controlsEnabled = true
    @Published private(set) var catalogChange = UUID()

    let databaseSlots = WorkbenchConnectionSlots(limit: 10)
    private let rdpSlots = WorkbenchConnectionSlots(limit: 5)
    var windowConnections: [UUID: WorkbenchWindowConnections] = [:]
    var initialConnections: [UUID: ConnectionProfile] = [:]
    var workspaceWindows: [UUID: SavedWorkspace.Window] = [:]
    var shownWindows: Set<UUID> = []
    var openingRestored: Set<UInt64> = []

    struct WindowSplitRatios: Equatable, Sendable {
        var column: Double = 0.5
        var row: Double = 0.5
    }

    struct PendingAuxiliaryPaneRestore: Sendable {
        let entries: [SavedWorkspace.Entry]
        let selectedAuxiliaryIndex: Int?
    }

    struct PendingWindowAuxiliaryRestore: Sendable {
        let panes: [SessionPane: PendingAuxiliaryPaneRestore]
        let focused: SessionPane
    }

    struct WeakContentRouter {
        weak var value: WorkbenchContentRouter?
    }

    struct PendingTransferredAuxiliary: Sendable {
        let page: WorkbenchContent
        let realProfileID: UUID?
        let apiRequest: APIRequest?
    }

    var windowRouters: [UUID: WeakContentRouter] = [:]
    var windowSplitRatios: [UUID: WindowSplitRatios] = [:]
    var restoredSplitRatios: [UUID: WindowSplitRatios] = [:]
    var windowVNCTitles: [UUID: [UUID: String]] = [:]
    @Published var pendingAuxiliaryRestores: [UUID: PendingWindowAuxiliaryRestore] = [:]
    @Published var pendingTransferredAuxiliaries: [UUID: PendingTransferredAuxiliary] = [:]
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

    func registerContentRouter(_ router: WorkbenchContentRouter, for window: UUID) {
        windowRouters[window] = WeakContentRouter(value: router)
    }

    func contentRouter(for window: UUID) -> WorkbenchContentRouter? {
        windowRouters[window]?.value
    }

    static func normalizedSmartEntity(_ rawSelection: String) -> String? {
        var text = rawSelection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 512,
              !text.contains("\n"), !text.contains("\r"),
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return nil
        }
        if text.count >= 3,
           ((text.first == "\"" && text.last == "\"") || (text.first == "'" && text.last == "'")) {
            let quote = text.first!
            let inner = String(text.dropFirst().dropLast())
            if !inner.isEmpty && !inner.contains(quote) {
                text = inner
            }
        }
        return text.isEmpty ? nil : text
    }

    func crossPaneEntityActions(for rawSelection: String, in window: UUID) -> [WorkbenchPopupItem] {
        crossPaneEntityActions(rawText: rawSelection, sourceKind: .terminal, in: window)
    }

    func updateSplitRatios(column: CGFloat, row: CGFloat, in window: UUID) {
        windowSplitRatios[window] = WindowSplitRatios(column: Double(column), row: Double(row))
    }

    func consumeRestoredSplitRatios(for window: UUID) -> WindowSplitRatios? {
        restoredSplitRatios.removeValue(forKey: window)
    }

    func noteVNCTab(_ profileID: UUID, title: String?, in window: UUID) {
        if let title {
            windowVNCTitles[window, default: [:]][profileID] = title
        } else {
            windowVNCTitles[window]?[profileID] = nil
        }
    }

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
        windowRouters.removeValue(forKey: window)
        windowSplitRatios.removeValue(forKey: window)
        restoredSplitRatios.removeValue(forKey: window)
        windowVNCTitles.removeValue(forKey: window)
        pendingAuxiliaryRestores.removeValue(forKey: window)
        let ids = layout(in: window).tabIDs
        shownWindows.remove(window)
        windows.removeValue(forKey: window)
        windowNotices.removeValue(forKey: window)
        initialConnections.removeValue(forKey: window)
        workspaceWindows.removeValue(forKey: window)
        closeTabIDs(Set(ids), in: window)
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
