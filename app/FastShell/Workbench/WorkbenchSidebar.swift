import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkbenchConnectors

extension WorkbenchView {
    func toggleSidebar() {
        if sidebarOpen { focusedProfileID = nil }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { sidebarOpen.toggle() }
    }
    var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 3) {
                Text("连接").font(.system(size: 12, weight: .semibold))
                Spacer()
                WorkbenchMenuButton(label: localized("新建"), items: {
                    [WorkbenchPopupItem(localized("新建连接"), icon: "server.rack", enabled: profileReady && !busy) { draft = ProfileDraft() },
                     WorkbenchPopupItem(localized("新建 API 请求"), icon: "bolt.horizontal.circle") { openAPI() },
                     WorkbenchPopupItem(localized("SSH 密钥保险库…"), icon: "key.fill", separator: true) {
                         keyVaultDeploySessionID = (activePage == .terminal && selected?.isConnectedRemoteTerminal == true) ? selectedID : nil
                         showingKeyVault = true
                     }]
                }) {
                    Image(systemName: "plus").font(.system(size: 13)).frame(width: 24, height: 24)
                }.buttonStyle(WorkbenchButton(ink: accent))
                iconButton("folder.badge.plus", localized("新建分组"), size: 24) { groupEdit = .create(parent: nil) }.disabled(!profileReady || busy)
                iconButton("speedometer", localized("对当前列表按需测速 (TCP RTT)"), size: 24) {
                    let targets = savedConnections.compactMap { item -> (id: UUID, host: String, port: UInt16)? in
                        guard let ep = item.tcpEndpointForLatencyProbe else { return nil }
                        return (item.connectionUUID, ep.host, ep.port)
                    }
                    ConnectionLatencyProber.shared.probeBatch(targets)
                }.disabled(!profileReady)
                iconButton("square.and.arrow.down", localized("配置导入与导出"), size: 24) { migrationOpen = true }.disabled(!profileReady || busy)
                connectionFilterButton
            }.padding(.horizontal, 9).frame(height: 35)
            rule
            sidebarSearchBox
            if !metadataStore.allTags.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(metadataStore.allTags, id: \.self) { tag in
                            let active = activeTagFilter?.caseInsensitiveCompare(tag) == .orderedSame
                            Button {
                                activeTagFilter = active ? nil : tag
                            } label: {
                                Text(verbatim: "#\(tag)")
                                    .font(.system(size: 10, weight: active ? .semibold : .regular))
                                    .padding(.horizontal, 6)
                                    .frame(height: 19)
                            }
                            .buttonStyle(WorkbenchButton(
                                ink: active ? accent : muted,
                                fill: active ? PanelPalette.selected : PanelPalette.listing
                            ))
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.bottom, 5)
                }
                .scrollIndicators(.hidden)
            }
            rule
            ScrollView {
                LazyVStack(spacing: 4) {
                    let sidebarSearch = ConnectionSearch(sidebarQuery)
                    let isSearching = !sidebarSearch.isEmpty
                    let allSaved = savedConnections
                    let tree = ConnectionGroupTree(groups)
                    if !isSearching {
                        let pinnedList = pinnedSavedConnections(from: allSaved)
                        if !pinnedList.isEmpty {
                            HStack(spacing: 4) {
                                WorkbenchSVGIcon("star", size: 10.5).foregroundStyle(copper)
                                Text("置顶").font(.system(size: 10, weight: .semibold)).foregroundStyle(copper)
                                Spacer()
                                Text(verbatim: "\(pinnedList.count)").font(.system(size: 10, design: .monospaced)).foregroundStyle(dim)
                            }
                            .padding(.horizontal, 6).padding(.top, 2)
                            ForEach(pinnedList) { item in
                                connectionRow(item, depth: 0)
                            }
                        }
                        let recentList = topRecentSavedConnections(from: allSaved)
                        if !recentList.isEmpty {
                            HStack(spacing: 4) {
                                WorkbenchSVGIcon("clock", size: 10.5).foregroundStyle(muted)
                                Text("最近连接").font(.system(size: 10, weight: .semibold)).foregroundStyle(muted)
                                Spacer()
                                Text(verbatim: "Top \(recentList.count)").font(.system(size: 10, design: .monospaced)).foregroundStyle(dim)
                            }
                            .padding(.horizontal, 6).padding(.top, 3)
                            ForEach(recentList) { item in
                                connectionRow(item, depth: 0)
                            }
                        }
                    }
                    let allLocalTabs = tabs.filter { $0.profile == nil && !$0.isExternalTerminal && $0.restoredEntry?.profileID == nil }
                    let localTabs = isSearching
                        ? allLocalTabs.filter { sidebarSearch.matches([$0.title, localized("此 Mac")]) }
                        : allLocalTabs
                    if !isSearching || !localTabs.isEmpty {
                        let showLocal = isSearching ? true : localGroupOpen
                        groupHeader(localized("此 Mac"), count: localTabs.count, open: showLocal) {
                            if !isSearching { localGroupOpen.toggle() }
                        }
                        if showLocal {
                            ForEach(localTabs) { tab in
                                localRow(tab.title, selected: activePage == .terminal && previewedProfileID == nil && tab.id == selectedID,
                                         phase: tab.phase) { activate(tab.id) }
                                    .accessibilityValue(tab.phase.caption)
                            }
                        }
                    }
                    let groupIDs = Set(groups.map(\.id))
                    let filteredSaved = allSaved.filter { item in
                        matchesFilter(item)
                            && matchesActiveTag(item)
                            && environmentStore.matchesActiveFilter(connectionID: item.connectionUUID, groupID: item.groupID, groups: groups)
                            && matchesSidebarSearch(item, search: sidebarSearch, tree: tree)
                    }
                    let itemsByGroup = Dictionary(grouping: filteredSaved) { item in
                        item.groupID.flatMap { groupIDs.contains($0) ? $0 : nil }
                    }
                    ForEach(connectionRows(itemsByGroup, tree: tree, searching: isSearching)) { row in
                        switch row {
                        case let .group(group, count, depth, hasChildren):
                            profileGroup(group?.name ?? localized("未分组"), id: group?.id, count: count,
                                         editable: group, depth: depth, hasChildren: hasChildren,
                                         forceExpanded: isSearching)
                        case let .connection(item, depth): connectionRow(item, depth: depth)
                        }
                    }
                    if let storageFailure {
                        Text(storageFailure).foregroundStyle(muted).frame(maxWidth: .infinity, alignment: .leading)
                    } else if profiles.isEmpty && !profileReady {
                        Text("正在读取连接…").foregroundStyle(dim).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 6)
                    }
                    if let failure = databases.loadingFailure {
                        Text(failure).foregroundStyle(dim).padding(.horizontal, 5)
                    } else if let failure = vectorDBs.loadingFailure {
                        Text(failure).foregroundStyle(dim).padding(.horizontal, 5)
                    } else if isSearching && filteredSaved.isEmpty && localTabs.isEmpty {
                        Text("没有匹配的连接。").foregroundStyle(dim).padding(.horizontal, 5)
                    } else if !connectionFilter.isEmpty && itemsByGroup.isEmpty {
                        Text("没有符合筛选条件的连接").foregroundStyle(dim).padding(.horizontal, 5)
                    }
                    if let rdpCatalogFailure {
                        Text(rdpCatalogFailure).foregroundStyle(muted).padding(.horizontal, 5)
                    }
                    if let externalCatalogFailure {
                        Text(verbatim: externalCatalogFailure).foregroundStyle(muted).padding(.horizontal, 5)
                    }
                    if let serviceCatalogFailure {
                        Text(serviceCatalogFailure).foregroundStyle(muted).padding(.horizontal, 5)
                    }
                }.font(.system(size: 11)).padding(6)
            }
            .overlayPreferenceValue(DatabaseSidebarSections.self) { sections in
                if case let .database(id) = activePage, let session = connections.databases[id] {
                    stickyDatabasePath(sections.filter { $0.profileID == id }, session: session)
                }
            }
            rule
            sidebarBatchActionBar
            HStack(spacing: 6) {
                Text("\(savedConnectionCount) 个已保存连接").lineLimit(1)
                Spacer(minLength: 4)
                Label("顶层", systemImage: "arrow.up.to.line").foregroundStyle(accent).fixedSize()
            }
            .font(.system(size: 11)).foregroundStyle(muted).padding(.horizontal, 9).frame(height: 30)
            .modifier(sidebarDropTarget(nil))
            .help("拖到这里：分组移到顶层，连接移到未分组")
            .accessibilityHint("可将分组移到顶层，或将连接移到未分组")
        }
        .sheet(isPresented: Binding(get: { editingTagsTarget != nil }, set: { if !$0 { editingTagsTarget = nil } })) {
            if let targetID = editingTagsTarget {
                ConnectionTagsAndRoleSheet(connectionID: targetID)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("已保存的连接")
    }

    private func stickyDatabasePath(_ sections: [DatabaseSidebarSections.Section], session: DatabaseSessionModel) -> some View {
        GeometryReader { proxy in
            let paths = sections.map { ($0, proxy[$0.bounds]) }
            if let (section, frame) = paths.last(where: { $0.1.minY < 0 && $0.1.maxY > 0 }) {
                let height: CGFloat = 27
                Button {
                    guard session.operation == nil, !session.hasWriteDraft else { return }
                    session.chooseDatabase(section.database)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "cylinder").foregroundStyle(good)
                        Text(verbatim: section.connection).foregroundStyle(muted)
                        Text("/").foregroundStyle(dim)
                        Text(verbatim: section.title).fontWeight(.semibold).layoutPriority(1)
                        Spacer(minLength: 0)
                    }
                    .lineLimit(1).truncationMode(.middle).font(.system(size: 11))
                    .padding(.horizontal, 9).frame(height: height - 1).contentShape(Rectangle())
                }
                .buttonStyle(WorkbenchButton(ink: ink, fill: surface))
                .padding(.bottom, 1).background(hair, alignment: .bottom)
                .offset(y: min(0, frame.maxY - height))
                .help("\(section.connection) / \(section.title)")
                .accessibilityLabel("\(section.connection) / \(section.title)")
            }
        }.clipped()
    }

    private var connectionFilterButton: some View {
        WorkbenchMenuButton(label: localized("筛选连接"), items: connectionFilterItems) {
            Image(systemName: connectionFilter.isEmpty ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                .font(.system(size: 11)).frame(width: 24, height: 24)
        }
        .buttonStyle(WorkbenchButton(ink: connectionFilter.isEmpty ? muted : accent,
                                    fill: connectionFilter.isEmpty ? .clear : PanelPalette.selected))
        .accessibilityValue(localized(connectionFilter.isEmpty ? "全部类型" : "已筛选 \(connectionFilter.count) 种类型"))
    }

    private func connectionFilterItems() -> [WorkbenchPopupItem] {
        let types: [ConnectionFilter] = [.ssh, .rdp]
            + JDBCEngine.allCases.map(ConnectionFilter.database)
            + VectorDBEngine.allCases.map(ConnectionFilter.vectorDB)
            + ServiceKind.allCases.map(ConnectionFilter.service)
            + ExternalConnectionKind.allCases.map(ConnectionFilter.native)
        return [WorkbenchPopupItem(localized("全部连接"), icon: "line.3.horizontal.decrease", checked: connectionFilter.isEmpty) {
            connectionFilter = []
        }] + types.map { type in
            WorkbenchPopupItem(type.title, icon: type.symbol, checked: connectionFilter.contains(type), separator: type == .ssh) {
                if connectionFilter.remove(type) == nil { connectionFilter.insert(type) }
            }
        } + [WorkbenchPopupItem(localized("插件管理"), icon: "shippingbox", separator: true, action: showDrivers)]
    }

    private var sidebarSearchBox: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10.5))
                .foregroundStyle(sidebarQuery.isEmpty ? muted : accent)
                .accessibilityHidden(true)
            TextField(localized("搜索连接"), text: $sidebarQuery,
                      prompt: Text(localized("搜索名称、主机、库名或分组…")).foregroundStyle(muted))
                .textFieldStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(ink)
            if !sidebarQuery.isEmpty {
                Button {
                    sidebarQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(muted)
                }
                .buttonStyle(.plain)
                .help(localized("清除搜索"))
                .accessibilityLabel(localized("清除搜索"))
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 24)
        .background(PanelPalette.field, in: RoundedRectangle(cornerRadius: 5))
        .overlay {
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(sidebarQuery.isEmpty ? hair : accent.opacity(0.65))
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
    }

    private func matchesSidebarSearch(_ item: SavedConnection, search: ConnectionSearch, tree: ConnectionGroupTree) -> Bool {
        guard !search.isEmpty else { return true }
        let tags = metadataStore.tags(for: item.connectionUUID).flatMap { [$0, "#\($0)"] }
        let resolvedGroupName = item.groupID.flatMap { tree.path($0) } ?? localized("未分组")
        var fields: [String] = [item.name, item.address, resolvedGroupName, item.filter.title] + tags
        switch item {
        case let .ssh(p):
            fields += [p.host, p.user]
        case let .database(p):
            fields += [p.host, p.database, p.user]
            if let openDBs = connections.databases[p.id]?.databases {
                fields += openDBs
            }
        case let .vectorDB(p):
            fields += [p.host, p.database, p.username]
            if let openDBs = connections.vectors[p.id]?.databases {
                fields += openDBs
            }
        case let .rdp(p):
            fields += [p.host, p.user, p.domain]
        case let .service(p):
            fields += [p.host, p.user]
        case let .native(p):
            fields += [p.host, p.user, p.device]
        }
        return search.matches(fields)
    }

    func matchesFilter(_ item: SavedConnection) -> Bool {
        connectionFilter.isEmpty || connectionFilter.contains(item.filter)
    }

    func resolvedGroupID(_ item: SavedConnection) -> UUID? {
        guard let id = item.groupID, groups.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    private var savedConnectionCount: Int {
        profiles.count + databases.profiles.count + vectorDBs.profiles.count + rdpProfiles.count + serviceProfiles.count + externalProfiles.count
    }

    var savedConnections: [SavedConnection] {
        let items = profiles.map(SavedConnection.ssh)
            + databases.profiles.map(SavedConnection.database)
            + vectorDBs.profiles.map(SavedConnection.vectorDB)
            + rdpProfiles.map(SavedConnection.rdp)
            + serviceProfiles.map(SavedConnection.service)
            + externalProfiles.map(SavedConnection.native)
        return items.sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
    }
    var groupTree: ConnectionGroupTree { ConnectionGroupTree(groups) }

    func groupName(for item: SavedConnection) -> String {
        item.groupID.flatMap { groupTree.path($0) } ?? localized("未分组")
    }

    func revealGroup(_ id: UUID?) {
        if let id, let line = groupTree.lineage(id) {
            for group in line { model.setConnectionGroup(group.id, expanded: true) }
        } else { model.setConnectionGroup(nil, expanded: true) }
    }

    private enum SidebarConnectionRow: Identifiable {
        case group(ConnectionGroup?, Int, Int, Bool)
        case connection(SavedConnection, Int)
        var id: String {
            switch self {
            case let .group(group, _, _, _): group.map { "group-\($0.id)" } ?? "group-ungrouped"
            case let .connection(item, _): item.id
            }
        }
    }

    private func connectionRows(_ itemsByGroup: [UUID?: [SavedConnection]], tree: ConnectionGroupTree, searching: Bool = false) -> [SidebarConnectionRow] {
        let expanded = model.expandedConnectionGroups
        var nonEmptyAncestors: Set<UUID> = []
        if searching {
            for groupID in itemsByGroup.keys.compactMap({ $0 }) where !(itemsByGroup[groupID] ?? []).isEmpty {
                if let lineage = tree.lineage(groupID) {
                    for ancestor in lineage { nonEmptyAncestors.insert(ancestor.id) }
                }
            }
        }
        var rows: [SidebarConnectionRow] = []
        for entry in tree.depthFirst(expanded: { searching ? nonEmptyAncestors.contains($0) : expanded.contains($0) }) {
            if searching && !nonEmptyAncestors.contains(entry.group.id) { continue }
            let items = itemsByGroup[entry.group.id] ?? []
            let isOpen = searching ? true : expanded.contains(entry.group.id)
            rows.append(.group(entry.group, items.count, entry.depth, tree.children[entry.group.id] != nil))
            if isOpen {
                rows.append(contentsOf: items.map { .connection($0, entry.depth) })
            }
        }
        if let ungrouped = itemsByGroup[nil], !ungrouped.isEmpty {
            let isOpen = searching ? true : expanded.contains(nil)
            rows.append(.group(nil, ungrouped.count, 0, false))
            if isOpen { rows.append(contentsOf: ungrouped.map { .connection($0, 0) }) }
        }
        return rows
    }

    @ViewBuilder private func profileGroup(_ title: String, id: UUID?, count: Int,
                                           editable: ConnectionGroup? = nil, depth: Int = 0,
                                           hasChildren: Bool = false, forceExpanded: Bool = false) -> some View {
        let open = forceExpanded || model.expandedConnectionGroups.contains(id)
        let leading = CGFloat(depth) * 10
        let groupTier = editable.flatMap { environmentStore.directTier(forGroup: $0.id) }
        let header = groupHeader(title, count: count, open: open, icon: editable?.icon ?? .folder, tier: groupTier) {
            if !forceExpanded { model.setConnectionGroup(id, expanded: !open) }
        }
        if let editable {
            let isProjectGrp = environmentStore.isProjectGroup(editable.id)
            header
                .modifier(SidebarMoveSource(enabled: profileReady && !busy) { sidebarDragProvider(.group(editable.id)) })
                .workbenchContextMenu(title) {
                    [
                        WorkbenchPopupItem(localized("在此组新建连接"), icon: "plus", enabled: !busy) {
                            var connection = ProfileDraft()
                            connection.groupID = editable.id
                            draft = connection
                        },
                        WorkbenchPopupItem(localized("新建子分组"), icon: "folder.badge.plus", enabled: !busy && depth + 1 < ConnectionGroup.maxDepth) {
                            groupEdit = .create(parent: editable.id)
                        },
                        WorkbenchPopupItem(
                            localized("项目环境矩阵分组 (Project Group)"),
                            icon: "square.grid.3x2.fill",
                            checked: isProjectGrp,
                            separator: true
                        ) {
                            environmentStore.setProjectGroup(!isProjectGrp, for: editable.id)
                        },
                        WorkbenchPopupItem(localized("编辑分组"), icon: "pencil", enabled: !busy) { groupEdit = .edit(editable) },
                        WorkbenchPopupItem(localized("删除分组…"), icon: "trash", enabled: !busy && !hasChildren, destructive: true, separator: true) {
                            groupDelete = editable
                        },
                    ]
                }
                .modifier(sidebarDropTarget(editable.id))
                .padding(.leading, leading)
        } else { header.modifier(sidebarDropTarget(nil)) }
    }

    private func connectionRow(_ item: SavedConnection, depth: Int) -> some View {
        VStack(spacing: 3) {
            switch item {
            case let .ssh(profile):
                let active = selected?.profile?.id == profile.id
                let selected = activePage == .terminal && (previewedProfileID.map { $0 == profile.id } ?? active)
                profileRow(profile, selected: selected, phase: active ? self.selected?.phase : nil)
                    .modifier(sidebarConnectionSource(item))
                    .workbenchContextMenu(profile.name) { profileActions(profile) }
                    .help(connectionEndpointHelp(host: profile.host, port: profile.port)).disabled(busy)
            case let .database(profile):
                databaseRow(profile).modifier(sidebarConnectionSource(item))
                if let session = connections.databases[profile.id], session.connected, !collapsedDatabaseTrees.contains(profile.id) {
                    DatabaseConnectionBranches(session: session, showWorkspace: { showContent(.database(profile.id)) },
                                               showInspector: { setInspector(true) }).id(ObjectIdentifier(session))
                }
            case let .vectorDB(profile):
                vectorDBRow(profile).modifier(sidebarConnectionSource(item))
                if let session = connections.vectors[profile.id], session.connected, !collapsedVectorDBTrees.contains(profile.id) {
                    VectorDBConnectionBranches(session: session, showWorkspace: { showContent(.vectorDB(profile.id)) },
                                               showInspector: { setInspector(true) }).id(ObjectIdentifier(session))
                }
            case let .rdp(profile):
                rdpRow(profile).modifier(sidebarConnectionSource(item))
            case let .service(profile):
                serviceRow(profile).modifier(sidebarConnectionSource(item))
            case let .native(profile):
                externalRow(profile).modifier(sidebarConnectionSource(item))
            }
        }
        .background(selectedConnectionIDs.contains(item.id) ? PanelPalette.accent.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 5))
        .overlay {
            if selectedConnectionIDs.contains(item.id) {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(accent.opacity(0.75), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .padding(.leading, CGFloat(depth) * 10)
    }

    private func sidebarConnectionSource(_ item: SavedConnection) -> SidebarMoveSource {
        SidebarMoveSource(enabled: profileReady && !busy) { sidebarDragProvider(.connection(item.id)) }
    }

    private func sidebarDragProvider(_ item: SidebarMoveDrag.Item) -> NSItemProvider {
        let drag = SidebarMoveDrag(item: item)
        sidebarDrag = drag
        return drag.provider()
    }

    private func sidebarDropTarget(_ groupID: UUID?) -> SidebarMoveTarget {
        SidebarMoveTarget(tint: accent, eligibleDrag: {
            guard let drag = sidebarDrag, canMoveSidebarItem(drag.item, to: groupID) else { return nil }
            return drag
        }) { drag in
            guard sidebarDrag == drag else { return }
            sidebarDrag = nil
            Task { await moveSidebarItem(drag.item, to: groupID) }
        }
    }

    private func canMoveSidebarItem(_ item: SidebarMoveDrag.Item, to groupID: UUID?) -> Bool {
        guard profileReady, !busy, groupID == nil || groups.contains(where: { $0.id == groupID }) else { return false }
        switch item {
        case let .group(id):
            let tree = groupTree
            guard let group = tree.byID[id], group.parentID != groupID else { return false }
            return (try? tree.validateMove(id, to: groupID)) != nil
        case let .connection(id):
            return savedConnections.first(where: { $0.id == id }).map { resolvedGroupID($0) != groupID } ?? false
        }
    }

    private func moveSidebarItem(_ item: SidebarMoveDrag.Item, to groupID: UUID?) async {
        guard canMoveSidebarItem(item, to: groupID) else { return }
        busy = true
        defer { finishCatalogWork() }
        do {
            switch item {
            case let .group(id):
                applyCatalog(try await store.moveGroup(id, to: groupID))
                if let groupID { revealGroup(groupID) }
            case let .connection(id):
                guard let item = savedConnections.first(where: { $0.id == id }) else { return }
                switch item {
                case let .ssh(profile):
                    try await store.moveConnection(profile.id, kind: .ssh, to: groupID)
                    applyCatalog(try await store.catalog())
                case let .rdp(profile):
                    try await store.moveConnection(profile.id, kind: .rdp, to: groupID)
                    rdpProfiles = try await store.rdpProfiles()
                    rdpCatalogFailure = nil
                case let .service(profile):
                    try await store.moveConnection(profile.id, kind: .service, to: groupID)
                    serviceProfiles = try await store.serviceProfiles()
                    serviceCatalogFailure = nil
                case let .native(profile):
                    try await store.moveConnection(profile.id, kind: .native, to: groupID)
                    externalProfiles = try await store.externalProfiles()
                    externalCatalogFailure = nil
                case let .database(profile):
                    if let groupID {
                        guard try await store.catalog().groups.contains(where: { $0.id == groupID }) else {
                            throw ProfileValidation(message: localized("目标分组已不存在。"))
                        }
                    }
                    try await databases.moveConnection(profile.id, to: groupID)
                case let .vectorDB(profile):
                    if let groupID {
                        guard try await store.catalog().groups.contains(where: { $0.id == groupID }) else {
                            throw ProfileValidation(message: localized("目标分组已不存在。"))
                        }
                    }
                    try await vectorDBs.moveConnection(profile.id, to: groupID)
                }
                revealGroup(groupID)
            }
            model.catalogDidChange()
        } catch let error as ProfileValidation {
            toasts.show(.init(text: error.message, icon: "exclamationmark.circle"))
        } catch let error as JDBCError {
            toasts.show(.init(text: error.workbenchDescription(), icon: "exclamationmark.circle"))
        } catch let error as VectorDBError {
            toasts.show(.init(text: error.localizedDescription, icon: "exclamationmark.circle"))
        } catch {
            toasts.show(.init(text: localized("未能移动，请检查本地连接目录是否可写。"), icon: "exclamationmark.circle"))
        }
    }

    private func profileActions(_ profile: ConnectionProfile) -> [WorkbenchPopupItem] {
        let canConnect = !busy && model.sshAvailable && model.controlsEnabled
        let activeSessionForProfile = tabs.first(where: { $0.profile?.id == profile.id && $0.isConnectedRemoteTerminal })?.id
        return [
            WorkbenchPopupItem(localized("连接"), icon: "bolt.horizontal", enabled: canConnect) { connect(profile) },
            WorkbenchPopupItem(localized("在新窗口连接"), icon: "macwindow.badge.plus", enabled: canConnect) { connectInNewWindow(profile) },
            WorkbenchPopupItem(localized("SSH 密钥保险库 / 部署公钥…"), icon: "key.fill", enabled: !busy) {
                keyVaultDeploySessionID = activeSessionForProfile
                showingKeyVault = true
            },
            WorkbenchPopupItem(localized("查看保存的配置"), icon: "info.circle", enabled: !busy && !showingConnectedSSH) { preview(profile) },
            WorkbenchPopupItem(localized("编辑"), icon: "pencil", enabled: !busy) { draft = ProfileDraft(profile) },
            WorkbenchPopupItem(localized("复制"), icon: "plus.square.on.square", enabled: !busy) { draft = ProfileDraft(profile, copying: true) },
        ] + metadataMenuItems(for: profile.id, endpoint: (profile.host, profile.port)) + [
            WorkbenchPopupItem(localized("删除…"), icon: "trash", enabled: !busy, destructive: true, separator: true) {
                removeCandidate = profile
            },
        ]
    }

    private func groupHeader(_ title: String, count: Int, open: Bool, icon: ConnectionGroup.Icon = .folder,
                             tier: EnvironmentTier? = nil,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .semibold)).frame(width: 10)
                Image(systemName: icon.symbol).font(.system(size: 14)).frame(width: 16).accessibilityHidden(true)
                Text(title).lineLimit(1)
                if let tier { EnvironmentBadge(tier: tier, compact: true) }
                Spacer(minLength: 3)
                Text("\(count)").font(.system(size: 11, design: .monospaced)).foregroundStyle(dim)
            }.padding(.horizontal, 5).frame(height: 27)
        }
        .buttonStyle(WorkbenchButton(ink: PanelPalette.ink))
        .accessibilityValue(open ? localized("已展开") : localized("已折叠"))
    }

    private func localRow(_ title: String, selected: Bool, phase: LocalPhase, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                ServerIconBadge()
                Text(title).lineLimit(1)
                Spacer(minLength: 1)
                phaseMark(phase)
            }.padding(.leading, 19).padding(.trailing, 6).frame(height: 28)
        }
        .buttonStyle(WorkbenchButton(ink: ink, fill: selected ? PanelPalette.selected : .clear))
        .overlay(alignment: .leading) {
            if selected { Capsule().fill(copper).frame(width: 2).padding(.vertical, 2).allowsHitTesting(false) }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func profileRow(_ profile: ConnectionProfile, selected: Bool, phase: LocalPhase?) -> some View {
        let canConnect = model.sshAvailable && model.controlsEnabled
        let tier = environmentStore.effectiveTier(connectionID: profile.id, groupID: profile.groupID, groups: groups)
        let item = SavedConnection.ssh(profile)
        return HStack(spacing: 6) {
            ServerIconBadge(preset: profile.icon)
            Text(profile.name).lineLimit(1)
            Spacer(minLength: 1)
            connectionMetadataBadges(for: profile.id)
            if let tier { EnvironmentBadge(tier: tier, compact: true) }
            if let phase { phaseMark(phase) }
        }
        .padding(.leading, 19).padding(.trailing, 6).frame(height: 28)
        .background(selected ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 5))
        .overlay {
            if focusedProfileID == profile.id {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(accent.opacity(selected ? 0.48 : 0.72), lineWidth: 1)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .overlay(alignment: .leading) {
            if selected { Capsule().fill(copper).frame(width: 2).padding(.vertical, 3).allowsHitTesting(false) }
        }
        .contentShape(Rectangle())
        .gesture(TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { click in
            guard !busy else { return }
            if NSEvent.modifierFlags.contains(.command) {
                toggleMultiSelect(item)
                return
            }
            if !selectedConnectionIDs.isEmpty { selectedConnectionIDs.removeAll() }
            switch click {
            case .first: if canConnect { connect(profile) } else { preview(profile) }
            case .second: preview(profile)
            }
        })
        .focusable()
        .focused($focusedProfileID, equals: profile.id)
        .focusEffectDisabled()
        .onKeyPress(.space) { guard !busy else { return .ignored }; preview(profile); return .handled }
        .onKeyPress(.return) { guard canConnect, !busy else { return .ignored }; connect(profile); return .handled }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(profile.name)
        .accessibilityValue(profile.address)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { if !busy { preview(profile) } }
        .accessibilityAction(named: Text("连接")) { if canConnect && !busy { connect(profile) } }
    }
}

enum ConnectionFilter: Hashable {
    case ssh, database(JDBCEngine), vectorDB(VectorDBEngine), rdp, service(ServiceKind), native(ExternalConnectionKind)

    var title: String {
        switch self {
        case .ssh: WorkbenchLocalization.string("SSH 服务器")
        case let .database(engine): engine.title
        case let .vectorDB(engine): WorkbenchLocalization.string("\(engine.title)（向量库）")
        case .rdp: WorkbenchLocalization.string("远程桌面 (RDP)")
        case let .service(kind): kind.title
        case let .native(kind): kind.title
        }
    }
    var symbol: String {
        switch self {
        case .ssh: "terminal"
        case let .database(engine): engine.symbol
        case let .vectorDB(engine): engine.symbol
        case .rdp: "display"
        case let .service(kind): kind.symbol
        case let .native(kind): kind.symbol
        }
    }
}

struct SidebarMoveDrag: Equatable, Sendable {
    enum Item: Equatable, Sendable { case group(UUID), connection(String) }
    static let type = UTType(exportedAs: "com.fastshell.workbench.sidebar-move", conformingTo: .data)
    let item: Item
    private let token = UUID()
    var data: Data { Data(token.uuidString.utf8) }

    func provider() -> NSItemProvider {
        let provider = NSItemProvider()
        let payload = data
        provider.registerDataRepresentation(forTypeIdentifier: Self.type.identifier, visibility: .ownProcess) { completion in
            completion(payload, nil)
            return nil
        }
        return provider
    }
}

private struct SidebarMoveSource: ViewModifier {
    let enabled: Bool
    let provider: @MainActor () -> NSItemProvider

    func body(content: Content) -> some View {
        if enabled { content.onDrag(provider) }
        else { content }
    }
}

private struct SidebarMoveTarget: ViewModifier {
    let tint: Color
    let eligibleDrag: @MainActor () -> SidebarMoveDrag?
    let move: @MainActor (SidebarMoveDrag) -> Void
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .background(targeted ? tint.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: 5).strokeBorder(tint.opacity(0.85))
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
            .onDrop(of: [SidebarMoveDrag.type], delegate: Target(eligibleDrag: eligibleDrag, move: move, targeted: $targeted))
    }

    @MainActor private struct Target: DropDelegate {
        let eligibleDrag: @MainActor () -> SidebarMoveDrag?
        let move: @MainActor (SidebarMoveDrag) -> Void
        @Binding var targeted: Bool

        func validateDrop(info: DropInfo) -> Bool { eligibleDrag() != nil }
        func dropEntered(info: DropInfo) { targeted = validateDrop(info: info) }
        func dropExited(info: DropInfo) { targeted = false }
        func dropUpdated(info: DropInfo) -> DropProposal? {
            let allowed = validateDrop(info: info)
            if targeted != allowed { targeted = allowed }
            return DropProposal(operation: allowed ? .move : .forbidden)
        }

        func performDrop(info: DropInfo) -> Bool {
            targeted = false
            guard let drag = eligibleDrag(), let provider = info.itemProviders(for: [SidebarMoveDrag.type]).first else { return false }
            let move = move
            provider.loadDataRepresentation(forTypeIdentifier: SidebarMoveDrag.type.identifier) { data, _ in
                guard data == drag.data else { return }
                Task { @MainActor in move(drag) }
            }
            return true
        }
    }
}

enum SavedConnection: Identifiable {
    case ssh(ConnectionProfile), database(JDBCProfile), vectorDB(VectorDBProfile), rdp(RDPProfile), service(ServiceProfile), native(ExternalConnectionProfile)

    var id: String {
        switch self {
        case let .ssh(p): "ssh-\(p.id)"
        case let .database(p): "jdbc-\(p.id)"
        case let .vectorDB(p): "vdb-\(p.id)"
        case let .rdp(p): "rdp-\(p.id)"
        case let .service(p): "\(p.kind.rawValue)-\(p.id)"
        case let .native(p): "native-\(p.id)"
        }
    }
    var name: String {
        switch self {
        case let .ssh(p): p.name
        case let .database(p): p.name
        case let .vectorDB(p): p.name
        case let .rdp(p): p.name
        case let .service(p): p.name
        case let .native(p): p.name
        }
    }
    var address: String {
        switch self {
        case let .ssh(p): p.address
        case let .database(p): p.address
        case let .vectorDB(p): p.address
        case let .rdp(p): p.address
        case let .service(p): p.address
        case let .native(p): p.address
        }
    }
    var groupID: UUID? {
        switch self {
        case let .ssh(p): p.groupID
        case let .database(p): p.groupID
        case let .vectorDB(p): p.groupID
        case let .rdp(p): p.groupID
        case let .service(p): p.groupID
        case let .native(p): p.groupID
        }
    }
    var icon: ServerIconPreset {
        switch self {
        case let .ssh(p): p.icon
        case let .database(p): p.icon
        case let .vectorDB(p): p.icon
        case let .rdp(p): p.icon
        case let .service(p): p.icon
        case let .native(p): p.icon
        }
    }
    var connectionUUID: UUID {
        switch self {
        case let .ssh(p): p.id
        case let .database(p): p.id
        case let .vectorDB(p): p.id
        case let .rdp(p): p.id
        case let .service(p): p.id
        case let .native(p): p.id
        }
    }
    var filter: ConnectionFilter {
        switch self {
        case .ssh: .ssh
        case let .database(p): .database(p.engine)
        case let .vectorDB(p): .vectorDB(p.engine)
        case .rdp: .rdp
        case let .service(p): .service(p.kind)
        case let .native(p): .native(p.kind)
        }
    }
}
