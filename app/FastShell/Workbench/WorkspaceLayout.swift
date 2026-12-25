import CoreGraphics
import Foundation

/// Named slots in visual reading order; the first four match legacy single/split/grid slots,
/// while `extra1` and `extra2` enable deeper recursive binary-tree pane splits.
enum SessionPane: String, CaseIterable, Codable, Sendable {
    case left, right, bottomLeft, bottomRight, extra1, extra2

    static let legacyCases: [SessionPane] = [.left, .right, .bottomLeft, .bottomRight]
}

enum SessionTabCloseScope { case all, left, right, others }

enum WorkbenchContent: Hashable, Codable, Sendable {
    case terminal, drivers
    case database(UUID), vectorDB(UUID), rdp(UUID)
    case service(UUID), api(UUID), vnc(UUID)

    var isDatabase: Bool {
        if case .database = self { return true }
        return false
    }

    var isVectorDB: Bool {
        if case .vectorDB = self { return true }
        return false
    }
}

/// Unified mixed-type tab item allowing Shell PTYs, Databases, API, Redis/Kafka, RDP/VNC to mix and reorder freely.
enum UnifiedPaneTabItem: Hashable, Sendable {
    case shell(UInt64)
    case auxiliary(WorkbenchContent)

    var idString: String {
        switch self {
        case let .shell(id): "shell-\(id)"
        case let .auxiliary(page): "aux-\(page)"
        }
    }
}

enum SplitAxis: String, Codable, Sendable {
    case horizontal // side-by-side columns (left | right)
    case vertical   // stacked rows (top / bottom)
}

enum WorkbenchSplitPreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case single
    case sideBySide
    case stacked
    case leftOneRightTwo
    case leftTwoRightOne
    case grid2x2

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .single: "rectangle"
        case .sideBySide: "rectangle.split.2x1"
        case .stacked: "rectangle.split.1x2"
        case .leftOneRightTwo: "rectangle.leadinghalf.inset.filled"
        case .leftTwoRightOne: "rectangle.trailinghalf.inset.filled"
        case .grid2x2: "rectangle.split.2x2"
        }
    }

    var titleResource: LocalizedStringResource {
        switch self {
        case .single: "1×1 单窗格"
        case .sideBySide: "2×1 左右分屏"
        case .stacked: "1×2 上下分屏"
        case .leftOneRightTwo: "左1右2 品字形"
        case .leftTwoRightOne: "左2右1 分屏"
        case .grid2x2: "2×2 四宫格"
        }
    }
}

/// Recursive binary-tree pane layout supporting arbitrary splits and presets (`1×1`, `2×1`, `1×2`, `左1右2 品字形`, `左2右1`, `2×2`).
indirect enum SplitNode: Equatable, Codable, Sendable {
    case leaf(SessionPane)
    case split(id: UUID, axis: SplitAxis, fraction: Double, first: SplitNode, second: SplitNode)

    var leaves: [SessionPane] {
        switch self {
        case let .leaf(pane): [pane]
        case let .split(_, _, _, first, second): first.leaves + second.leaves
        }
    }

    func contains(_ pane: SessionPane) -> Bool {
        switch self {
        case let .leaf(p): p == pane
        case let .split(_, _, _, first, second): first.contains(pane) || second.contains(pane)
        }
    }

    func updatingFraction(id targetID: UUID, to newFraction: Double) -> SplitNode {
        let clamped = min(0.90, max(0.10, newFraction))
        switch self {
        case .leaf:
            return self
        case let .split(id, axis, fraction, first, second):
            if id == targetID {
                return .split(id: id, axis: axis, fraction: clamped, first: first, second: second)
            }
            return .split(
                id: id,
                axis: axis,
                fraction: fraction,
                first: first.updatingFraction(id: targetID, to: clamped),
                second: second.updatingFraction(id: targetID, to: clamped)
            )
        }
    }

    func splitting(_ target: SessionPane, with newPane: SessionPane, axis: SplitAxis, fraction: Double = 0.5) -> SplitNode {
        switch self {
        case let .leaf(p):
            guard p == target else { return self }
            return .split(id: UUID(), axis: axis, fraction: fraction, first: .leaf(p), second: .leaf(newPane))
        case let .split(id, curAxis, curFrac, first, second):
            return .split(
                id: id,
                axis: curAxis,
                fraction: curFrac,
                first: first.splitting(target, with: newPane, axis: axis, fraction: fraction),
                second: second.splitting(target, with: newPane, axis: axis, fraction: fraction)
            )
        }
    }

    func removing(_ target: SessionPane) -> SplitNode? {
        switch self {
        case let .leaf(p):
            return p == target ? nil : self
        case let .split(id, axis, fraction, first, second):
            let newFirst = first.removing(target)
            let newSecond = second.removing(target)
            switch (newFirst, newSecond) {
            case (nil, nil): return nil
            case let (some?, nil): return some
            case let (nil, some?): return some
            case let (f?, s?): return .split(id: id, axis: axis, fraction: fraction, first: f, second: s)
            }
        }
    }
}

struct SessionLayout {
    var focused = SessionPane.left
    private var paneIDs: [SessionPane: UUID] = [.left: UUID()]
    private(set) var splitTree: SplitNode = .leaf(.left)
    private(set) var presetHint: WorkbenchSplitPreset = .single

    var activePanes: [SessionPane] {
        let treeOrder = splitTree.leaves.filter { paneIDs[$0] != nil }
        return treeOrder.isEmpty ? [.left] : treeOrder
    }

    var isSplit: Bool { activePanes.count > 1 }
    var isGrid: Bool {
        presetHint == .grid2x2 || (paneIDs[.bottomLeft] != nil && paneIDs[.bottomRight] != nil)
    }
    var isVertical: Bool {
        if case let .split(_, axis, _, .leaf, .leaf) = splitTree {
            return axis == .vertical
        }
        return false
    }
    var isHorizontalSplit: Bool {
        if case let .split(_, axis, _, .leaf, .leaf) = splitTree {
            return axis == .horizontal
        }
        return false
    }
    var isVerticalSplit: Bool { isVertical }

    var currentPreset: WorkbenchSplitPreset? {
        switch splitTree {
        case .leaf:
            return .single
        case let .split(_, .horizontal, _, .leaf, .leaf):
            return .sideBySide
        case let .split(_, .vertical, _, .leaf, .leaf):
            return .stacked
        case let .split(_, .horizontal, _, .leaf, .split(_, .vertical, _, .leaf, .leaf)):
            return .leftOneRightTwo
        case let .split(_, .horizontal, _, .split(_, .vertical, _, .leaf, .leaf), .leaf):
            return .leftTwoRightOne
        case let .split(_, .horizontal, _, .split(_, .vertical, _, .leaf, .leaf), .split(_, .vertical, _, .leaf, .leaf)),
             let .split(_, .vertical, _, .split(_, .horizontal, _, .leaf, .leaf), .split(_, .horizontal, _, .leaf, .leaf)):
            return .grid2x2
        default:
            return nil
        }
    }

    var selectedID: UInt64? { self[focused] }
    var selectedContent: WorkbenchContent { content(in: focused) }
    var hasAuxiliaryTabs: Bool { !auxiliaryPanes.isEmpty }
    var tabCount: Int { tabIDs.count + auxiliaryPanes.count }

    func paneID(for pane: SessionPane) -> UUID? { paneIDs[pane] }

    mutating func restoreSplitTree(_ tree: SplitNode) {
        let leaves = tree.leaves
        guard !leaves.isEmpty else { return }
        for leaf in leaves where paneIDs[leaf] == nil {
            paneIDs[leaf] = UUID()
        }
        let removed = SessionPane.allCases.filter { paneIDs[$0] != nil && !leaves.contains($0) }
        let fallback = leaves[0]
        for old in removed {
            merge(old, into: fallback)
        }
        splitTree = tree
        presetHint = currentPreset ?? .sideBySide
        if !leaves.contains(focused) { focused = fallback }
    }

    mutating func updateSplitNodeFraction(_ nodeID: UUID, fraction: Double) {
        splitTree = splitTree.updatingFraction(id: nodeID, to: fraction)
    }

    mutating func applyPreset(_ preset: WorkbenchSplitPreset, colFraction: Double = 0.5, rowFraction: Double = 0.5) {
        let tree: SplitNode
        switch preset {
        case .single:
            collapseSplit()
            return
        case .sideBySide:
            tree = .split(id: UUID(), axis: .horizontal, fraction: colFraction, first: .leaf(.left), second: .leaf(.right))
        case .stacked:
            tree = .split(id: UUID(), axis: .vertical, fraction: rowFraction, first: .leaf(.left), second: .leaf(.right))
        case .leftOneRightTwo:
            tree = .split(
                id: UUID(),
                axis: .horizontal,
                fraction: colFraction,
                first: .leaf(.left),
                second: .split(id: UUID(), axis: .vertical, fraction: rowFraction, first: .leaf(.right), second: .leaf(.bottomRight))
            )
        case .leftTwoRightOne:
            tree = .split(
                id: UUID(),
                axis: .horizontal,
                fraction: colFraction,
                first: .split(id: UUID(), axis: .vertical, fraction: rowFraction, first: .leaf(.left), second: .leaf(.bottomLeft)),
                second: .leaf(.right)
            )
        case .grid2x2:
            tree = .split(
                id: UUID(),
                axis: .vertical,
                fraction: rowFraction,
                first: .split(id: UUID(), axis: .horizontal, fraction: colFraction, first: .leaf(.left), second: .leaf(.right)),
                second: .split(id: UUID(), axis: .horizontal, fraction: colFraction, first: .leaf(.bottomLeft), second: .leaf(.bottomRight))
            )
        }
        restoreSplitTree(tree)
        presetHint = preset
    }

    @discardableResult
    mutating func splitPane(_ target: SessionPane, axis: SplitAxis) -> SessionPane? {
        guard paneIDs[target] != nil,
              let freePane = SessionPane.allCases.first(where: { paneIDs[$0] == nil }) else { return nil }
        paneIDs[freePane] = UUID()
        splitTree = splitTree.splitting(target, with: freePane, axis: axis, fraction: 0.5)
        presetHint = currentPreset ?? .sideBySide
        return freePane
    }

    mutating func closePane(_ target: SessionPane) {
        let current = activePanes
        guard current.count > 1, current.contains(target) else { return }
        guard let reduced = splitTree.removing(target) else { return }
        let destination = reduced.leaves.first ?? .left
        merge(target, into: destination)
        splitTree = reduced
        presetHint = currentPreset ?? .sideBySide
    }

    mutating func enableSplit(vertical: Bool = false) {
        if !isSplit {
            applyPreset(vertical ? .stacked : .sideBySide)
        } else if currentPreset == .sideBySide || currentPreset == .stacked {
            applyPreset(vertical ? .stacked : .sideBySide)
        }
    }

    mutating func setSplitOrientation(vertical: Bool) {
        guard isSplit, !isGrid else { return }
        applyPreset(vertical ? .stacked : .sideBySide)
    }

    mutating func enableGrid() {
        guard !isGrid else { return }
        applyPreset(.grid2x2)
    }

    mutating func collapseGrid() {
        guard isGrid else { return }
        merge(.bottomLeft, into: .left)
        merge(.bottomRight, into: .right)
        if paneIDs[.extra1] != nil { merge(.extra1, into: .left) }
        if paneIDs[.extra2] != nil { merge(.extra2, into: .right) }
        if paneIDs[.right] == nil { paneIDs[.right] = UUID() }
        splitTree = .split(id: UUID(), axis: .horizontal, fraction: 0.5, first: .leaf(.left), second: .leaf(.right))
        presetHint = .sideBySide
    }

    // MARK: - Unified Mixed-Type Ordering & Auxiliary State

    private var auxiliaryPanes: [WorkbenchContent: SessionPane] = [:]
    private var auxiliaryOrder: [WorkbenchContent] = []
    private var auxiliaryHistory: [SessionPane: [WorkbenchContent]] = [:]
    private var unifiedPaneOrders: [SessionPane: [UnifiedPaneTabItem]] = [:]

    func auxiliaryTabs(in pane: SessionPane) -> [WorkbenchContent] {
        let orderedFromUnified = unifiedTabs(in: pane).compactMap { item -> WorkbenchContent? in
            if case let .auxiliary(page) = item, auxiliaryPanes[page] == pane { return page }
            return nil
        }
        let remaining = auxiliaryOrder.filter { auxiliaryPanes[$0] == pane && !orderedFromUnified.contains($0) }
        return orderedFromUnified + remaining
    }

    func unifiedTabs(in pane: SessionPane) -> [UnifiedPaneTabItem] {
        let validShells = Set(self[tabsIn: pane])
        let validAux = Set(auxiliaryOrder.filter { auxiliaryPanes[$0] == pane })
        var result: [UnifiedPaneTabItem] = []
        var seen: Set<UnifiedPaneTabItem> = []
        for item in unifiedPaneOrders[pane] ?? [] {
            switch item {
            case let .shell(id) where validShells.contains(id):
                if seen.insert(item).inserted { result.append(item) }
            case let .auxiliary(page) where validAux.contains(page):
                if seen.insert(item).inserted { result.append(item) }
            default:
                break
            }
        }
        for shellID in self[tabsIn: pane] where seen.insert(.shell(shellID)).inserted {
            result.append(.shell(shellID))
        }
        for page in auxiliaryOrder where auxiliaryPanes[page] == pane && seen.insert(.auxiliary(page)).inserted {
            result.append(.auxiliary(page))
        }
        return result
    }

    mutating func reorderUnifiedTab(_ moving: UnifiedPaneTabItem, before target: UnifiedPaneTabItem?, in pane: SessionPane) {
        var current = unifiedTabs(in: pane)
        guard let fromIndex = current.firstIndex(of: moving) else { return }
        if moving == target { return }
        current.remove(at: fromIndex)
        if let target, let toIndex = current.firstIndex(of: target) {
            current.insert(moving, at: toIndex)
        } else {
            current.append(moving)
        }
        unifiedPaneOrders[pane] = current
        // Keep underlying shell & auxiliary slices synchronized with unified visual order.
        shells[pane] = current.compactMap { if case let .shell(id) = $0 { return id }; return nil }
        let paneAux = current.compactMap { if case let .auxiliary(p) = $0 { return p }; return nil }
        if !paneAux.isEmpty {
            let others = auxiliaryOrder.filter { auxiliaryPanes[$0] != pane }
            auxiliaryOrder = others + paneAux
        }
    }

    func content(in pane: SessionPane) -> WorkbenchContent { auxiliaryHistory[pane]?.last ?? .terminal }
    func pane(for page: WorkbenchContent) -> SessionPane? { auxiliaryPanes[page] }

    mutating func selectShell(in pane: SessionPane) {
        auxiliaryHistory[pane] = nil
        focused = pane
    }

    mutating func selectContent(_ page: WorkbenchContent, in pane: SessionPane) {
        if page == .terminal { selectShell(in: pane); return }
        if let previous = auxiliaryPanes[page] {
            auxiliaryHistory[previous]?.removeAll { $0 == page }
            if previous != pane {
                unifiedPaneOrders[previous]?.removeAll { $0 == .auxiliary(page) }
            }
        } else {
            auxiliaryOrder.append(page)
        }
        auxiliaryPanes[page] = pane
        var uOrder = unifiedTabs(in: pane)
        if !uOrder.contains(.auxiliary(page)) {
            uOrder.append(.auxiliary(page))
        }
        unifiedPaneOrders[pane] = uOrder
        auxiliaryHistory[pane, default: []].removeAll { $0 == page }
        auxiliaryHistory[pane, default: []].append(page)
        focused = pane
    }

    mutating func addAuxiliaryTab(_ page: WorkbenchContent, in pane: SessionPane, selected: Bool) {
        guard page != .terminal, paneIDs[pane] != nil else { return }
        if let previous = auxiliaryPanes[page], previous != pane {
            auxiliaryHistory[previous]?.removeAll { $0 == page }
            unifiedPaneOrders[previous]?.removeAll { $0 == .auxiliary(page) }
        }
        if !auxiliaryOrder.contains(page) {
            auxiliaryOrder.append(page)
        }
        auxiliaryPanes[page] = pane
        var uOrder = unifiedTabs(in: pane)
        if !uOrder.contains(.auxiliary(page)) {
            uOrder.append(.auxiliary(page))
        }
        unifiedPaneOrders[pane] = uOrder
        if selected {
            auxiliaryHistory[pane, default: []].removeAll { $0 == page }
            auxiliaryHistory[pane, default: []].append(page)
        }
    }

    mutating func removeContent(_ page: WorkbenchContent) {
        guard let pane = auxiliaryPanes.removeValue(forKey: page) else { return }
        auxiliaryOrder.removeAll { $0 == page }
        auxiliaryHistory[pane]?.removeAll { $0 == page }
        unifiedPaneOrders[pane]?.removeAll { $0 == .auxiliary(page) }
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
        set {
            shells[pane] = newValue.isEmpty ? nil : newValue
            if var order = unifiedPaneOrders[pane] {
                let valid = Set(newValue)
                order.removeAll {
                    if case let .shell(id) = $0 { return !valid.contains(id) }
                    return false
                }
                for id in newValue where !order.contains(.shell(id)) {
                    order.append(.shell(id))
                }
                unifiedPaneOrders[pane] = order.isEmpty ? nil : order
            }
        }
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

    mutating func collapseVacatedRightPane() {
        guard activePanes.count == 2, currentPreset == .sideBySide || currentPreset == .stacked,
              !hasTabs(in: .right) else { return }
        focused = .left
        collapseSplit()
    }

    mutating func collapseSplit() {
        let remainingTabs = tabIDs
        let preferredSelection = selectedID ?? activePanes.compactMap { selection[$0] }.first
        let history = auxiliaryHistory[focused]
        let combinedUnified = activePanes.flatMap { unifiedTabs(in: $0) }
        for pane in activePanes where pane != .left { merge(pane, into: .left) }
        paneIDs = [.left: paneIDs[.left] ?? UUID()]
        splitTree = .leaf(.left)
        presetHint = .single
        self[tabsIn: .left] = remainingTabs
        self[.left] = preferredSelection
        auxiliaryHistory[.left] = history
        unifiedPaneOrders = [.left: combinedUnified]
        focused = .left
    }

    private mutating func merge(_ source: SessionPane, into destination: SessionPane) {
        guard source != destination else { return }
        let preferSource = focused == source || !hasTabs(in: destination)
        let mergedUnified = unifiedTabs(in: destination) + unifiedTabs(in: source)
        let allShells = self[tabsIn: destination] + self[tabsIn: source]
        self[tabsIn: destination] = allShells
        self[destination] = preferSource ? (self[source] ?? self[destination]) : (self[destination] ?? self[source])
        self[tabsIn: source] = []
        self[source] = nil
        if preferSource { auxiliaryHistory[destination] = auxiliaryHistory[source] }
        auxiliaryHistory[source] = nil
        for page in auxiliaryOrder where auxiliaryPanes[page] == source {
            auxiliaryPanes[page] = destination
        }
        unifiedPaneOrders[source] = nil
        unifiedPaneOrders[destination] = mergedUnified
        paneIDs[source] = nil
        if focused == source { focused = destination }
    }

    mutating func removeTabs(_ ids: Set<UInt64>, from pane: SessionPane) {
        let previous = self[tabsIn: pane]
        self[tabsIn: pane].removeAll { ids.contains($0) }
        unifiedPaneOrders[pane]?.removeAll {
            if case let .shell(id) = $0 { return ids.contains(id) }
            return false
        }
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

    var storedValue: String {
        switch self {
        case .local: "local"
        case let .ssh(id): "ssh:\(id.uuidString)"
        case let .database(id, catalog): "database:\(id.uuidString)" + (catalog.map { ":\($0)" } ?? "")
        case let .vectorDB(id): "vectordb:\(id.uuidString)"
        }
    }
}
