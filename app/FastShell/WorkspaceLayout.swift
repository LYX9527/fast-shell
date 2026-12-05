import Foundation

/// Named slots in visual reading order; the first two are also the legacy single/split slots.
enum SessionPane: String, CaseIterable, Codable, Sendable {
    case left, right, bottomLeft, bottomRight
}
enum SessionTabCloseScope { case all, left, right, others }

enum WorkbenchContent: Hashable {
    case terminal, database, vectorDB, drivers, rdp
    case service(UUID), api(UUID), vnc(UUID)

    static let standardAuxiliaryOrder: [Self] = [.database, .vectorDB, .rdp, .drivers]
    var isDocument: Bool {
        switch self { case .service, .api, .vnc: true; default: false }
    }
}

struct SessionLayout {
    var focused = SessionPane.left
    // An async launch targets the current incarnation of its slot, not a later pane in the same position.
    private var paneIDs: [SessionPane: UUID] = [.left: UUID()]
    var activePanes: [SessionPane] { SessionPane.allCases.filter { paneIDs[$0] != nil } }
    var isSplit: Bool { paneIDs[.right] != nil }
    var isGrid: Bool { paneIDs[.bottomLeft] != nil }
    var selectedID: UInt64? { self[focused] }
    var selectedContent: WorkbenchContent { content(in: focused) }
    var hasAuxiliaryTabs: Bool { !auxiliaryPanes.isEmpty }
    var tabCount: Int { tabIDs.count + auxiliaryPanes.count }

    func paneID(for pane: SessionPane) -> UUID? { paneIDs[pane] }

    mutating func enableSplit() {
        if !isSplit { paneIDs[.right] = UUID() }
    }

    mutating func enableGrid() {
        guard !isGrid else { return }
        enableSplit()
        paneIDs[.bottomLeft] = UUID()
        paneIDs[.bottomRight] = UUID()
    }

    mutating func collapseGrid() {
        guard isGrid else { return }
        merge(.bottomLeft, into: .left)
        merge(.bottomRight, into: .right)
    }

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

    mutating func selectShell(in pane: SessionPane) {
        auxiliaryHistory[pane] = nil
        focused = pane
    }

    mutating func selectContent(_ page: WorkbenchContent, in pane: SessionPane) {
        if page == .terminal { selectShell(in: pane); return }
        if let previous = auxiliaryPanes[page] { auxiliaryHistory[previous]?.removeAll { $0 == page } }
        else if page.isDocument { serviceOrder.append(page) }
        auxiliaryPanes[page] = pane
        auxiliaryHistory[pane, default: []].append(page)
        focused = pane
    }

    mutating func removeContent(_ page: WorkbenchContent) {
        guard let pane = auxiliaryPanes.removeValue(forKey: page) else { return }
        if page.isDocument { serviceOrder.removeAll { $0 == page } }
        auxiliaryHistory[pane]?.removeAll { $0 == page }
    }

    private var selection: [SessionPane: UInt64] = [:]
    private var shells: [SessionPane: [UInt64]] = [:]
    var tabIDs: [UInt64] { activePanes.flatMap { self[tabsIn: $0] } }

    subscript(pane: SessionPane) -> UInt64? {
        get { selection[pane] }
        set { selection[pane] = newValue }
    }

    subscript(tabsIn pane: SessionPane) -> [UInt64] {
        get { shells[pane, default: []] }
        set { shells[pane] = newValue.isEmpty ? nil : newValue }
    }

    func pane(showing id: UInt64) -> SessionPane? {
        activePanes.first { self[$0] == id }
    }

    func pane(containing id: UInt64) -> SessionPane? {
        activePanes.first { self[tabsIn: $0].contains(id) }
    }

    func hasTabs(in pane: SessionPane) -> Bool {
        !self[tabsIn: pane].isEmpty || auxiliaryPanes.values.contains(pane)
    }

    /// Close only a vacated right pane in the legacy split; the grid has four intentional slots.
    mutating func collapseVacatedRightPane() {
        guard isSplit, !isGrid, !hasTabs(in: .right) else { return }
        // Preserve the active workbench or terminal on the surviving side.
        focused = .left
        collapseSplit()
    }

    mutating func collapseSplit() {
        let remainingTabs = tabIDs
        let preferredSelection = selectedID ?? activePanes.compactMap { selection[$0] }.first
        let history = auxiliaryHistory[focused]
        for pane in activePanes.dropFirst() { merge(pane, into: .left) }
        // Keep visual reading order and the page visible before collapsing, even if it was an empty pane.
        self[tabsIn: .left] = remainingTabs
        self[.left] = preferredSelection
        auxiliaryHistory[.left] = history
    }

    private mutating func merge(_ source: SessionPane, into destination: SessionPane) {
        let preferSource = focused == source || !hasTabs(in: destination)
        let allShells = self[tabsIn: destination] + self[tabsIn: source]
        self[tabsIn: destination] = allShells
        self[destination] = preferSource ? (self[source] ?? self[destination]) : (self[destination] ?? self[source])
        self[tabsIn: source] = []
        self[source] = nil
        if preferSource { auxiliaryHistory[destination] = auxiliaryHistory[source] }
        auxiliaryHistory[source] = nil
        for page in auxiliaryTabs(in: source) { auxiliaryPanes[page] = destination }
        paneIDs[source] = nil
        if focused == source { focused = destination }
    }

    mutating func removeTabs(_ ids: Set<UInt64>, from pane: SessionPane) {
        let previous = self[tabsIn: pane]
        self[tabsIn: pane].removeAll { ids.contains($0) }
        if let selected = self[pane], ids.contains(selected), let index = previous.firstIndex(of: selected) {
            self[pane] = previous.dropFirst(index + 1).first { !ids.contains($0) }
                ?? previous.prefix(index).last { !ids.contains($0) }
        }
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
