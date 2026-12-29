import AppKit
import FastShellCore
import Foundation

extension WorkspaceModel {
    func consumePendingAuxiliaryRestore(for window: UUID) -> PendingWindowAuxiliaryRestore? {
        pendingAuxiliaryRestores.removeValue(forKey: window)
    }

    func placeRestoredAuxiliaryTabs(
        _ placements: [(pane: SessionPane, page: WorkbenchContent, selected: Bool)],
        focused: SessionPane,
        in window: UUID
    ) {
        guard var layout = windows[window] else { return }
        for item in placements {
            layout.addAuxiliaryTab(item.page, in: item.pane, selected: item.selected)
        }
        if layout.paneID(for: focused) != nil {
            layout.focused = focused
        }
        windows[window] = layout
        updateNotice(in: window, for: layout.selectedID)
    }

    func workspaceSnapshot(first focused: UUID) -> [SavedWorkspace.Window] {
        let others = windows.keys.filter { id in
            id != focused && (shownWindows.contains(id) || (windows[id]?.tabCount ?? 0) > 0)
        }.sorted { $0.uuidString < $1.uuidString }
        return ([focused] + others).filter { windows[$0] != nil }.map { window in
            let layout = layout(in: window)
            let router = windowRouters[window]?.value
            let connections = windowConnections[window]
            let ratios = windowSplitRatios[window] ?? WindowSplitRatios()

            @MainActor func capture(_ pane: SessionPane) -> SavedWorkspace.Window.Pane {
                let orderedShells = tabs(in: window, pane: pane).filter { $0.dockerTarget == nil }
                let shellEntries: [SavedWorkspace.Entry] = orderedShells.compactMap { tab in
                    if let restored = tab.restoredEntry { return restored }
                    if let external = tab.externalProfile {
                        let extKind: SavedWorkspace.EntryKind
                        switch external.kind {
                        case .mosh: extKind = .mosh
                        case .telnet: extKind = .telnet
                        case .serial: extKind = .serial
                        case .vnc: return nil
                        }
                        return SavedWorkspace.Entry(
                            title: tab.title,
                            profileID: external.id,
                            remoteDirectory: nil,
                            routeStamp: nil,
                            kind: extKind
                        )
                    }
                    if let ssh = tab.profile {
                        return SavedWorkspace.Entry(
                            title: tab.title,
                            profileID: ssh.id,
                            remoteDirectory: tab.lastRemoteDirectory,
                            routeStamp: tab.lastRemoteDirectory == nil ? nil : SavedWorkspace.routeStamp(tab.route),
                            kind: .ssh
                        )
                    }
                    return SavedWorkspace.Entry(
                        title: tab.title,
                        profileID: nil,
                        remoteDirectory: nil,
                        routeStamp: nil,
                        kind: .local
                    )
                }

                var auxiliaryPairs: [(WorkbenchContent, SavedWorkspace.Entry)] = []
                for page in layout.auxiliaryTabs(in: pane) {
                    switch page {
                    case let .database(id):
                        let dbSession = connections?.databases[id]
                        let realProfileID = dbSession?.profile?.id ?? connections?.resolvedProfileID(forTab: id) ?? id
                        let title = dbSession?.profile?.name ?? "Database"
                        auxiliaryPairs.append((page, SavedWorkspace.Entry(
                            title: title,
                            profileID: realProfileID,
                            remoteDirectory: nil,
                            routeStamp: nil,
                            kind: .database,
                            databaseCatalog: dbSession?.recentCatalog
                        )))
                    case let .vectorDB(id):
                        let title = connections?.vectors[id]?.profile?.name ?? "VectorDB"
                        auxiliaryPairs.append((page, SavedWorkspace.Entry(
                            title: title,
                            profileID: id,
                            remoteDirectory: nil,
                            routeStamp: nil,
                            kind: .vectorDB
                        )))
                    case let .rdp(id):
                        let title = connections?.rdp[id]?.profile?.name ?? "RDP"
                        auxiliaryPairs.append((page, SavedWorkspace.Entry(
                            title: title,
                            profileID: id,
                            remoteDirectory: nil,
                            routeStamp: nil,
                            kind: .rdp
                        )))
                    case let .service(id):
                        guard let serviceTab = connections?.serviceTab(for: id, primary: router?.services ?? ServiceWorkbenchTabs()) ?? router?.services.tabs[id] else { continue }
                        let realProfileID = serviceTab.profile.id
                        let kind: SavedWorkspace.EntryKind = switch serviceTab.profile.kind {
                        case .redis: .redis
                        case .kafka: .kafka
                        case .mqtt: .mqtt
                        case .mongodb: .mongodb
                        case .kubernetes: .kubernetes
                        case .objectStorage: .objectStorage
                        }
                        auxiliaryPairs.append((page, SavedWorkspace.Entry(
                            title: serviceTab.profile.name,
                            profileID: realProfileID,
                            remoteDirectory: nil,
                            routeStamp: nil,
                            kind: kind
                        )))
                    case let .api(id):
                        guard let apiTab = router?.apiTabs.tabs[id] else { continue }
                        let trimmedName = apiTab.request.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        auxiliaryPairs.append((page, SavedWorkspace.Entry(
                            title: trimmedName.isEmpty ? "API" : trimmedName,
                            profileID: id,
                            remoteDirectory: nil,
                            routeStamp: nil,
                            kind: .api,
                            apiMethod: apiTab.request.method,
                            apiURL: apiTab.request.url
                        )))
                    case let .vnc(id):
                        let title = windowVNCTitles[window]?[id] ?? "VNC"
                        auxiliaryPairs.append((page, SavedWorkspace.Entry(
                            title: title,
                            profileID: id,
                            remoteDirectory: nil,
                            routeStamp: nil,
                            kind: .vnc
                        )))
                    case .terminal, .drivers:
                        break
                    }
                }

                let entries = shellEntries + auxiliaryPairs.map(\.1)
                let selected: Int?
                if entries.isEmpty {
                    selected = nil
                } else {
                    let activeContent = layout.content(in: pane)
                    if activeContent != .terminal,
                       let auxIndex = auxiliaryPairs.firstIndex(where: { $0.0 == activeContent }) {
                        selected = shellEntries.count + auxIndex
                    } else if let selectedShellID = layout[pane],
                              let shellIndex = orderedShells.firstIndex(where: { $0.id == selectedShellID }) {
                        selected = min(shellIndex, entries.count - 1)
                    } else {
                        selected = entries.count - 1
                    }
                }
                return SavedWorkspace.Window.Pane(entries: entries, selected: selected)
            }

            let left = capture(.left), right = capture(.right)
            let grid = layout.isGrid ? SavedWorkspace.Window.Grid(bottomLeft: capture(.bottomLeft), bottomRight: capture(.bottomRight),
                                                                  focused: layout.focused) : nil
            var extraMap: [String: SavedWorkspace.Window.Pane] = [:]
            for extraSlot in [SessionPane.bottomLeft, .bottomRight, .extra1, .extra2] where layout.paneID(for: extraSlot) != nil {
                if layout.isGrid && (extraSlot == .bottomLeft || extraSlot == .bottomRight) { continue }
                let captured = capture(extraSlot)
                if !captured.entries.isEmpty || layout.focused == extraSlot {
                    extraMap[extraSlot.rawValue] = captured
                }
            }
            let colRatio = (layout.isSplit && !layout.isVerticalSplit) ? min(0.95, max(0.05, ratios.column)) : nil
            let rowRatio = (layout.isGrid || layout.isVerticalSplit) ? min(0.95, max(0.05, ratios.row)) : nil
            return SavedWorkspace.Window(
                left: left.entries,
                right: right.entries,
                selectedLeft: left.selected,
                selectedRight: right.selected,
                split: layout.isSplit,
                focusRight: layout.focused == .right,
                grid: grid,
                vertical: layout.isVerticalSplit ? true : nil,
                columnFraction: colRatio,
                rowFraction: rowRatio,
                splitTree: layout.isSplit ? layout.splitTree : nil,
                extraPanes: extraMap.isEmpty ? nil : extraMap,
                focusedPaneRaw: layout.focused.rawValue
            )
        }
    }

    func prepareWorkspace(_ workspace: SavedWorkspace) -> [UUID] {
        guard controlsEnabled, workspaceWindows.count + workspace.windows.count <= 24 else { return [] }
        return workspace.windows.map { state in
            let id = UUID()
            applySavedWindowState(state, to: id)
            return id
        }
    }

    private func applySavedWindowState(_ saved: SavedWorkspace.Window, to window: UUID) {
        var layout = SessionLayout()
        if let tree = saved.splitTree {
            layout.restoreSplitTree(tree)
        } else if saved.grid != nil {
            layout.enableGrid()
        } else if saved.split {
            layout.enableSplit(vertical: saved.vertical == true)
        }
        layout.focused = saved.focused

        let ratios = WindowSplitRatios(
            column: min(0.95, max(0.05, saved.columnFraction ?? 0.5)),
            row: min(0.95, max(0.05, saved.rowFraction ?? 0.5))
        )
        restoredSplitRatios[window] = ratios
        windowSplitRatios[window] = ratios

        var pendingPanes: [SessionPane: PendingAuxiliaryPaneRestore] = [:]
        for pane in layout.activePanes {
            let state = saved[pane]
            var shellIDs: [UInt64] = []
            var selectedShellID: UInt64?
            var auxEntries: [SavedWorkspace.Entry] = []
            var selectedAuxIndex: Int?

            for (index, entry) in state.entries.enumerated() {
                let isSelected = state.selected == index
                if entry.resolvedKind.isShellTab {
                    let id = allocateAppTabID()
                    var tab = SessionTab(id: id, windowID: window, title: entry.title, surface: TerminalSurface(), phase: .restored)
                    tab.restoredEntry = entry
                    tabs.append(tab)
                    shellIDs.append(id)
                    if isSelected { selectedShellID = id }
                } else {
                    if isSelected { selectedAuxIndex = auxEntries.count }
                    auxEntries.append(entry)
                }
            }

            layout[tabsIn: pane] = shellIDs
            layout[pane] = selectedShellID ?? shellIDs.last
            if !auxEntries.isEmpty {
                pendingPanes[pane] = PendingAuxiliaryPaneRestore(
                    entries: auxEntries,
                    selectedAuxiliaryIndex: selectedAuxIndex
                )
            }
        }

        windows[window] = layout
        if !pendingPanes.isEmpty {
            pendingAuxiliaryRestores[window] = PendingWindowAuxiliaryRestore(panes: pendingPanes, focused: saved.focused)
        }
    }

    func showWindow(_ window: UUID) {
        shownWindows.insert(window)
        if let saved = workspaceWindows.removeValue(forKey: window) {
            applySavedWindowState(saved, to: window)
        } else if windows[window] == nil {
            windows[window] = SessionLayout()
        }
        if let profile = initialConnections.removeValue(forKey: window) { openSSH(profile, in: window) }
    }

    /// Activation is always a separate user action; restoration itself opens no transport or shell.
    func openRestored(_ id: UInt64) {
        guard controlsEnabled, let tab = tabs.first(where: { $0.id == id }), let entry = tab.restoredEntry,
              openingRestored.insert(id).inserted else { return }
        switch entry.resolvedKind {
        case .local:
            defer { openingRestored.remove(id) }
            openLocal(in: tab.windowID, replacing: id, title: entry.title)
        case .mosh, .telnet, .serial:
            guard let profileID = entry.profileID else {
                openingRestored.remove(id)
                noticeFor(id, WorkbenchLocalization.string("保存的连接已不存在。请从左栏选择一个连接。"))
                return
            }
            Task {
                defer { openingRestored.remove(id) }
                do {
                    let external = try await store.externalProfile(id: profileID)
                    guard tabs.contains(where: { $0.id == id && $0.phase == .restored }) else { return }
                    guard let external else {
                        noticeFor(id, WorkbenchLocalization.string("保存的连接已不存在。请从左栏选择一个连接。"))
                        return
                    }
                    if external.kind == .mosh {
                        openMosh(external, in: tab.windowID, replacing: id)
                    } else {
                        openNativeTerminal(external, in: tab.windowID, replacing: id)
                    }
                } catch {
                    if tabs.contains(where: { $0.id == id }) {
                        noticeFor(id, WorkbenchLocalization.string("无法读取已保存的终端连接。"))
                    }
                }
            }
        default:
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
    }

    func rememberRemoteDirectory(_ path: String, for id: UInt64) {
        guard SavedWorkspace.permitsDirectory(path), let index = tabs.firstIndex(where: { $0.id == id && $0.phase == .active }),
              tabs[index].lastRemoteDirectory?.utf8.elementsEqual(path.utf8) != true else { return }
        tabs[index].lastRemoteDirectory = path
    }

    func restoredDirectory(for id: UInt64) -> String? { tabs.first(where: { $0.id == id })?.lastRemoteDirectory }


    private func populateInitialSecondPane(_ layout: inout SessionLayout) {
        let shellFocused = layout.selectedContent == .terminal
        let alternative = layout[tabsIn: .left].last { $0 != layout[.left] }
        if let id = shellFocused ? alternative : (layout[.left] ?? alternative) {
            layout.removeTabs([id], from: .left)
            layout[tabsIn: .right] = [id]
            layout[.right] = id
        }
        if shellFocused { layout.focused = .right }
    }

    func toggleSplit(in window: UUID) {
        guard controlsEnabled, var layout = windows[window] else { return }
        if layout.isGrid {
            layout.collapseSplit()
        } else if layout.isHorizontalSplit {
            layout.collapseSplit()
        } else if layout.isVerticalSplit {
            layout.setSplitOrientation(vertical: false)
        } else {
            layout.enableSplit(vertical: false)
            populateInitialSecondPane(&layout)
        }
        windows[window] = layout
        updateNotice(in: window, for: layout.selectedID)
    }

    func toggleVerticalSplit(in window: UUID) {
        guard controlsEnabled, var layout = windows[window] else { return }
        if layout.isGrid {
            layout.collapseGrid()
            layout.setSplitOrientation(vertical: true)
        } else if layout.isVerticalSplit {
            layout.collapseSplit()
        } else if layout.isHorizontalSplit {
            layout.setSplitOrientation(vertical: true)
        } else {
            layout.enableSplit(vertical: true)
            populateInitialSecondPane(&layout)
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

    func applySplitPreset(_ preset: WorkbenchSplitPreset, in window: UUID) {
        guard controlsEnabled, var layout = windows[window] else { return }
        let wasSingle = !layout.isSplit
        let ratios = windowSplitRatios[window] ?? WindowSplitRatios()
        layout.applyPreset(preset, colFraction: ratios.column, rowFraction: ratios.row)
        if wasSingle && layout.isSplit {
            populateInitialSecondPane(&layout)
        }
        windows[window] = layout
        updateNotice(in: window, for: layout.selectedID)
    }

    func splitPane(_ pane: SessionPane, axis: SplitAxis, in window: UUID) {
        guard controlsEnabled, var layout = windows[window],
              let created = layout.splitPane(pane, axis: axis) else { return }
        layout.focused = created
        windows[window] = layout
        updateNotice(in: window, for: layout.selectedID)
    }

    func closeSplitPane(_ pane: SessionPane, in window: UUID) {
        guard controlsEnabled, var layout = windows[window], layout.isSplit else { return }
        layout.closePane(pane)
        windows[window] = layout
        updateNotice(in: window, for: layout.selectedID)
    }

    func updateSplitNodeFraction(_ nodeID: UUID, fraction: CGFloat, in window: UUID) {
        guard var layout = windows[window] else { return }
        layout.updateSplitNodeFraction(nodeID, fraction: Double(fraction))
        windows[window] = layout
    }

    func reorderPaneTab(_ moving: UnifiedPaneTabItem, before target: UnifiedPaneTabItem?, in pane: SessionPane, window: UUID) {
        guard controlsEnabled, var layout = windows[window] else { return }
        layout.reorderUnifiedTab(moving, before: target, in: pane)
        windows[window] = layout
    }

    func detachShellTabToNewWindow(_ id: UInt64) -> UUID? {
        guard controlsEnabled, let tabIdx = tabs.firstIndex(where: { $0.id == id }) else { return nil }
        let sourceWindow = tabs[tabIdx].windowID
        guard var sourceLayout = windows[sourceWindow],
              sourceLayout.tabCount > 1 || windows.count > 1 else { return nil }
        for pane in sourceLayout.activePanes {
            sourceLayout.removeTabs([id], from: pane)
        }
        sourceLayout.collapseVacatedRightPane()
        windows[sourceWindow] = sourceLayout
        updateNotice(in: sourceWindow, for: sourceLayout.selectedID)

        let newWindow = UUID()
        tabs[tabIdx].windowID = newWindow
        var newLayout = SessionLayout()
        newLayout[tabsIn: .left] = [id]
        newLayout[.left] = id
        windows[newWindow] = newLayout
        return newWindow
    }

    func detachAuxiliaryTabToNewWindow(_ page: WorkbenchContent, from sourceWindow: UUID) -> UUID? {
        guard controlsEnabled, page != .terminal, var sourceLayout = windows[sourceWindow],
              sourceLayout.pane(for: page) != nil else { return nil }
        let newWindow = UUID()
        let srcConnections = connectionSessions(in: sourceWindow)
        let dstConnections = connectionSessions(in: newWindow)
        let srcRouter = windowRouters[sourceWindow]?.value

        var realProfileID: UUID?
        var apiReq: APIRequest?
        switch page {
        case let .database(id):
            realProfileID = srcConnections.resolvedProfileID(forTab: id)
            if let obj = srcConnections.detachSession(for: page) {
                dstConnections.adoptTransferredSession(obj, for: page, realProfileID: realProfileID)
            }
        case .vectorDB, .rdp:
            if let obj = srcConnections.detachSession(for: page) {
                dstConnections.adoptTransferredSession(obj, for: page, realProfileID: nil)
            }
        case let .service(id):
            realProfileID = srcConnections.resolvedProfileID(forTab: id)
            if let obj = srcConnections.detachSession(for: page) {
                dstConnections.adoptTransferredSession(obj, for: page, realProfileID: realProfileID)
            } else {
                srcRouter?.services.close(id)
            }
        case let .api(id):
            if let tab = srcRouter?.apiTabs.tabs[id] {
                apiReq = tab.request
                srcRouter?.apiTabs.close(id)
            }
        case let .vnc(id):
            realProfileID = id
        case .drivers, .terminal:
            break
        }

        sourceLayout.removeContent(page)
        sourceLayout.collapseVacatedRightPane()
        windows[sourceWindow] = sourceLayout

        var newLayout = SessionLayout()
        newLayout.selectContent(page, in: .left)
        windows[newWindow] = newLayout
        pendingTransferredAuxiliaries[newWindow] = PendingTransferredAuxiliary(
            page: page,
            realProfileID: realProfileID,
            apiRequest: apiReq
        )
        return newWindow
    }

    func consumePendingTransferredAuxiliary(for window: UUID) -> PendingTransferredAuxiliary? {
        pendingTransferredAuxiliaries.removeValue(forKey: window)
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
            let unified = layout.unifiedTabs(in: pane)
            if unified.indices.contains(offset) {
                switch unified[offset] {
                case let .shell(shellID): select(shellID)
                case let .auxiliary(page): showContent(page, in: window)
                }
                return
            }
            offset -= unified.count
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

    func closeTabIDs(_ ids: Set<UInt64>, in window: UUID, resetEmptyLayout: Bool = false) {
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

}
