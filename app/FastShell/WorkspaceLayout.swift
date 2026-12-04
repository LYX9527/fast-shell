import Foundation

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
    var rightPaneID: UUID?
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

    private var leftTabs: [UInt64] = []
    private var rightTabs: [UInt64] = []
    var tabIDs: [UInt64] { leftTabs + rightTabs }

    subscript(pane: SessionPane) -> UInt64? {
        get { pane == .left ? left : right }
        set { if pane == .left { left = newValue } else { right = newValue } }
    }

    subscript(tabsIn pane: SessionPane) -> [UInt64] {
        get { pane == .left ? leftTabs : rightTabs }
        set { if pane == .left { leftTabs = newValue } else { rightTabs = newValue } }
    }

    func pane(showing id: UInt64) -> SessionPane? {
        if left == id { return .left }
        return isSplit && right == id ? .right : nil
    }

    func pane(containing id: UInt64) -> SessionPane? {
        if leftTabs.contains(id) { return .left }
        return rightTabs.contains(id) ? .right : nil
    }

    mutating func collapseSplit() {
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
