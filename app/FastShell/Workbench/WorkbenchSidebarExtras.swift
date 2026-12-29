import AppKit
import SwiftUI

struct ProjectEnvironmentSwitchCandidate: Identifiable, Equatable {
    enum ReplacementTarget: Equatable {
        case ssh(sourceTabID: UInt64, targetProfile: ConnectionProfile)
        case database(sourcePage: WorkbenchContent, targetProfile: JDBCProfile)
        case service(sourcePage: WorkbenchContent, targetProfile: ServiceProfile)
        case vectorDB(sourcePage: WorkbenchContent, targetProfile: VectorDBProfile)
        case rdp(sourcePage: WorkbenchContent, targetProfile: RDPProfile)
    }

    let id = UUID()
    let sourceName: String
    let targetName: String
    let projectGroupName: String
    let target: ReplacementTarget
}

extension SavedConnection {
    var tcpEndpointForLatencyProbe: (host: String, port: UInt16)? {
        switch self {
        case let .ssh(p):
            return (p.host, p.port)
        case let .database(p):
            guard p.engine != .sqlite, p.port > 0, !p.host.isEmpty else { return nil }
            return (p.host, p.port)
        case let .vectorDB(p):
            guard p.port > 0, !p.host.isEmpty else { return nil }
            return (p.host, p.port)
        case let .rdp(p):
            return (p.host, p.port)
        case let .service(p):
            return (p.host, p.port)
        case let .native(p):
            guard p.kind != .serial, p.port > 0, !p.host.isEmpty else { return nil }
            return (p.host, p.port)
        }
    }

    var recentKind: RecentConnectionRecord.ProtocolKind {
        switch self {
        case .ssh: .ssh
        case .database: .database
        case .service: .service
        case .vectorDB: .vectorDB
        case .rdp: .rdp
        case let .native(p): p.kind == .vnc ? .vnc : .external
        }
    }
}

extension WorkbenchView {
    func openSavedConnection(_ item: SavedConnection) {
        switch item {
        case let .ssh(p): connect(p)
        case let .database(p): selectDatabase(p)
        case let .vectorDB(p): selectVectorDB(p)
        case let .rdp(p): selectRDP(p)
        case let .service(p): selectService(p)
        case let .native(p): selectExternal(p)
        }
    }

    func handleSidebarRowPrimaryAction(_ item: SavedConnection, defaultOpen: @MainActor () -> Void) {
        if NSEvent.modifierFlags.contains(.command) {
            toggleMultiSelect(item)
        } else {
            if !selectedConnectionIDs.isEmpty { selectedConnectionIDs.removeAll() }
            defaultOpen()
        }
    }

    func toggleMultiSelect(_ item: SavedConnection) {
        if selectedConnectionIDs.contains(item.id) {
            selectedConnectionIDs.remove(item.id)
        } else {
            selectedConnectionIDs.insert(item.id)
        }
    }

    var pinnedSavedConnections: [SavedConnection] {
        pinnedSavedConnections(from: savedConnections)
    }

    func pinnedSavedConnections(from list: [SavedConnection]) -> [SavedConnection] {
        guard !metadataStore.pinnedIDs.isEmpty else { return [] }
        return list.filter { item in
            metadataStore.isPinned(item.connectionUUID)
                && matchesFilter(item)
                && matchesActiveTag(item)
                && environmentStore.matchesActiveFilter(connectionID: item.connectionUUID, groupID: item.groupID, groups: groups)
        }
    }

    var topRecentSavedConnections: [SavedConnection] {
        topRecentSavedConnections(from: savedConnections)
    }

    func topRecentSavedConnections(from list: [SavedConnection]) -> [SavedConnection] {
        guard !metadataStore.recentConnections.isEmpty else { return [] }
        let byKindAndUUID: [String: SavedConnection] = Dictionary(
            uniqueKeysWithValues: list.map { ("\($0.recentKind.rawValue):\($0.connectionUUID.uuidString)", $0) }
        )
        var out: [SavedConnection] = []
        for rec in metadataStore.recentConnections {
            guard let found = byKindAndUUID[rec.id],
                  matchesFilter(found),
                  matchesActiveTag(found),
                  environmentStore.matchesActiveFilter(connectionID: found.connectionUUID, groupID: found.groupID, groups: groups) else {
                continue
            }
            out.append(found)
            if out.count >= 5 { break }
        }
        return out
    }

    func matchesActiveTag(_ item: SavedConnection) -> Bool {
        guard let activeTagFilter, !activeTagFilter.isEmpty else { return true }
        return metadataStore.tags(for: item.connectionUUID).contains {
            $0.caseInsensitiveCompare(activeTagFilter) == .orderedSame
        }
    }

    func metadataMenuItems(for id: UUID, endpoint: (host: String, port: UInt16)?) -> [WorkbenchPopupItem] {
        let pinned = metadataStore.isPinned(id)
        var items: [WorkbenchPopupItem] = [
            WorkbenchPopupItem(
                pinned ? localized("取消置顶") : localized("置顶连接"),
                icon: pinned ? "pin.slash" : "star.fill",
                separator: true
            ) {
                metadataStore.togglePinned(id)
            },
            WorkbenchPopupItem(localized("编辑 #标签 与项目角色…"), icon: "tag") {
                editingTagsDraft = metadataStore.tags(for: id).joined(separator: ", ")
                editingTagsTarget = id
            }
        ]
        if let endpoint {
            items.append(WorkbenchPopupItem(localized("测速 TCP 延迟 (RTT)"), icon: "speedometer") {
                ConnectionLatencyProber.shared.probe(id: id, host: endpoint.host, port: endpoint.port)
            })
        }
        return items
    }

    @ViewBuilder
    func connectionMetadataBadges(for id: UUID, showTags: Bool = true) -> some View {
        if metadataStore.isPinned(id) {
            WorkbenchSVGIcon("star", size: 9.5)
                .foregroundStyle(PanelPalette.copper)
        }
        if showTags, let firstTag = metadataStore.tags(for: id).first {
            let extra = metadataStore.tags(for: id).count - 1
            Text(verbatim: extra > 0 ? "#\(firstTag)+\(extra)" : "#\(firstTag)")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(accent)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 3))
                .lineLimit(1)
        }
        ConnectionLatencyBadgeHost(connectionID: id)
    }

    @ViewBuilder
    var sidebarBatchActionBar: some View {
        if !selectedConnectionIDs.isEmpty {
            let chosen = savedConnections.filter { selectedConnectionIDs.contains($0.id) }
            let chosenUUIDs = Set(chosen.map(\.connectionUUID))
            VStack(spacing: 5) {
                HStack(spacing: 6) {
                    Text(localized("已选 \(chosen.count) 项"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(accent)
                    Spacer()
                    WorkbenchAction("打开", primary: true, compact: true) {
                        for item in chosen.prefix(6) { openSavedConnection(item) }
                        selectedConnectionIDs.removeAll()
                    }
                    WorkbenchAction("置顶", compact: true) {
                        let allPinned = chosenUUIDs.allSatisfy { metadataStore.isPinned($0) }
                        for id in chosenUUIDs { metadataStore.setPinned(!allPinned, for: id) }
                    }
                    WorkbenchMenuButton(label: localized("环境"), items: {
                        [WorkbenchPopupItem(localized("清除直接环境标记"), icon: "slash.circle") {
                            for id in chosenUUIDs { environmentStore.setConnectionTier(nil, for: id) }
                        }] + EnvironmentTier.allCases.map { tier in
                            WorkbenchPopupItem(tier.title(locale: interfaceLocale), icon: "circle.fill") {
                                for id in chosenUUIDs { environmentStore.setConnectionTier(tier, for: id) }
                            }
                        }
                    }) {
                        HStack(spacing: 3) {
                            Text("环境").font(.system(size: 10.5, weight: .medium))
                            WorkbenchSVGIcon("chevron-down", size: 10)
                        }
                        .padding(.horizontal, 6).frame(height: 22)
                    }
                    .buttonStyle(WorkbenchButton(ink: ink, fill: PanelPalette.action))

                    WorkbenchMenuButton(label: localized("移组"), items: {
                        [WorkbenchPopupItem(localized("移到未分组"), icon: "tray") {
                            batchMoveSelected(chosen, to: nil)
                        }] + groups.map { grp in
                            WorkbenchPopupItem(grp.name, icon: grp.icon.symbol) {
                                batchMoveSelected(chosen, to: grp.id)
                            }
                        }
                    }) {
                        HStack(spacing: 3) {
                            Text("移组").font(.system(size: 10.5, weight: .medium))
                            WorkbenchSVGIcon("chevron-down", size: 10)
                        }
                        .padding(.horizontal, 6).frame(height: 22)
                    }
                    .buttonStyle(WorkbenchButton(ink: ink, fill: PanelPalette.action))

                    iconButton("xmark", localized("取消多选"), size: 20) {
                        selectedConnectionIDs.removeAll()
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(PanelPalette.selected)
        }
    }

    private func batchMoveSelected(_ items: [SavedConnection], to groupID: UUID?) {
        selectedConnectionIDs.removeAll()
        Task {
            for item in items {
                switch item {
                case let .ssh(p): try? await store.moveConnection(p.id, kind: .ssh, to: groupID)
                case let .rdp(p): try? await store.moveConnection(p.id, kind: .rdp, to: groupID)
                case let .service(p): try? await store.moveConnection(p.id, kind: .service, to: groupID)
                case let .native(p): try? await store.moveConnection(p.id, kind: .native, to: groupID)
                case let .database(p): try? await databases.moveConnection(p.id, to: groupID)
                case let .vectorDB(p): try? await vectorDBs.moveConnection(p.id, to: groupID)
                }
            }
            await reload(force: true)
            model.catalogDidChange()
        }
    }

    // MARK: - Project Environment Matrix Switch Evaluation & Banner

    private func normalizedRoleKey(id: UUID, name: String) -> String {
        if let explicit = environmentStore.projectRole(forConnection: id), !explicit.isEmpty {
            return explicit.lowercased()
        }
        var lower = name.lowercased()
        for token in ["prod", "production", "staging", "stage", "pre", "dev", "local", "test", "生产", "预发", "开发", "测试", "本地"] {
            lower = lower.replacingOccurrences(of: token, with: "")
        }
        let trimmed = lower.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        return trimmed.isEmpty ? name.lowercased() : trimmed
    }

    func evaluateProjectEnvironmentSwitch(_ signal: EnvironmentContextStore.EnvironmentSwitchSignal) {
        let targetTier = signal.targetTier
        var matches: [ProjectEnvironmentSwitchCandidate] = []

        func inSameProject(_ groupA: UUID?, _ groupB: UUID?) -> ConnectionGroup? {
            guard let projA = environmentStore.enclosingProjectGroup(for: groupA, groups: groups),
                  let projB = environmentStore.enclosingProjectGroup(for: groupB, groups: groups),
                  projA.id == projB.id else { return nil }
            return projA
        }

        // 1. Open SSH terminal tabs
        for pane in layout.activePanes {
            if let shellID = layout[pane],
               let tab = tabs.first(where: { $0.id == shellID }),
               let cur = tab.profile {
                let curTier = environmentStore.effectiveTier(connectionID: cur.id, groupID: cur.groupID, groups: groups)
                guard curTier != nil && curTier != targetTier else { continue }
                let role = normalizedRoleKey(id: cur.id, name: cur.name)
                if let counterpart = profiles.first(where: { cand in
                    cand.id != cur.id
                        && environmentStore.effectiveTier(connectionID: cand.id, groupID: cand.groupID, groups: groups) == targetTier
                        && inSameProject(cur.groupID, cand.groupID) != nil
                        && normalizedRoleKey(id: cand.id, name: cand.name) == role
                }), let proj = inSameProject(cur.groupID, counterpart.groupID) {
                    matches.append(.init(
                        sourceName: cur.name,
                        targetName: counterpart.name,
                        projectGroupName: proj.name,
                        target: .ssh(sourceTabID: shellID, targetProfile: counterpart)
                    ))
                }
            }
        }

        // 2. Open Auxiliary tabs (Database, Service, VectorDB, RDP)
        let openAux = Set(layout.activePanes.flatMap { layout.auxiliaryTabs(in: $0) })
        for page in openAux {
            switch page {
            case let .database(tabID):
                guard let cur = connections.databases[tabID]?.profile else { continue }
                let realID = connections.resolvedProfileID(forTab: tabID)
                let curTier = environmentStore.effectiveTier(connectionID: realID, groupID: cur.groupID, groups: groups)
                guard curTier != nil && curTier != targetTier else { continue }
                let role = normalizedRoleKey(id: realID, name: cur.name)
                if let counterpart = databases.profiles.first(where: { cand in
                    cand.id != realID && cand.engine == cur.engine
                        && environmentStore.effectiveTier(connectionID: cand.id, groupID: cand.groupID, groups: groups) == targetTier
                        && inSameProject(cur.groupID, cand.groupID) != nil
                        && normalizedRoleKey(id: cand.id, name: cand.name) == role
                }), let proj = inSameProject(cur.groupID, counterpart.groupID) {
                    matches.append(.init(
                        sourceName: cur.name,
                        targetName: counterpart.name,
                        projectGroupName: proj.name,
                        target: .database(sourcePage: page, targetProfile: counterpart)
                    ))
                }
            case let .service(tabID):
                guard let tab = serviceTabs[tabID] else { continue }
                let realID = connections.resolvedProfileID(forTab: tabID)
                let cur = serviceProfiles.first(where: { $0.id == realID }) ?? tab.profile
                let curTier = environmentStore.effectiveTier(connectionID: realID, groupID: cur.groupID, groups: groups)
                guard curTier != nil && curTier != targetTier else { continue }
                let role = normalizedRoleKey(id: realID, name: cur.name)
                if let counterpart = serviceProfiles.first(where: { cand in
                    cand.id != realID && cand.kind == cur.kind
                        && environmentStore.effectiveTier(connectionID: cand.id, groupID: cand.groupID, groups: groups) == targetTier
                        && inSameProject(cur.groupID, cand.groupID) != nil
                        && normalizedRoleKey(id: cand.id, name: cand.name) == role
                }), let proj = inSameProject(cur.groupID, counterpart.groupID) {
                    matches.append(.init(
                        sourceName: cur.name,
                        targetName: counterpart.name,
                        projectGroupName: proj.name,
                        target: .service(sourcePage: page, targetProfile: counterpart)
                    ))
                }
            default:
                break
            }
        }

        if !matches.isEmpty {
            envSwitchTargetTier = targetTier
            envSwitchCandidates = matches
        } else {
            envSwitchCandidates = []
            envSwitchTargetTier = nil
        }
    }

    func applyProjectEnvironmentSwitchCandidates() {
        let pending = envSwitchCandidates
        envSwitchCandidates = []
        envSwitchTargetTier = nil
        for item in pending {
            switch item.target {
            case let .ssh(sourceTabID, targetProfile):
                let pane = layout.pane(containing: sourceTabID) ?? layout.focused
                focusPane(pane)
                connect(targetProfile)
            case let .database(sourcePage, targetProfile):
                let pane = layout.pane(for: sourcePage) ?? layout.focused
                focusPane(pane)
                selectDatabase(targetProfile)
            case let .service(sourcePage, targetProfile):
                let pane = layout.pane(for: sourcePage) ?? layout.focused
                focusPane(pane)
                selectService(targetProfile)
            case let .vectorDB(sourcePage, targetProfile):
                let pane = layout.pane(for: sourcePage) ?? layout.focused
                focusPane(pane)
                selectVectorDB(targetProfile)
            case let .rdp(sourcePage, targetProfile):
                let pane = layout.pane(for: sourcePage) ?? layout.focused
                focusPane(pane)
                selectRDP(targetProfile)
            }
        }
    }
}

struct ConnectionTagsAndRoleSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    let connectionID: UUID
    @State private var tagsText: String
    @State private var projectRoleText: String

    init(connectionID: UUID) {
        self.connectionID = connectionID
        _tagsText = State(initialValue: ConnectionMetadataStore.shared.tags(for: connectionID).joined(separator: ", "))
        _projectRoleText = State(initialValue: EnvironmentContextStore.shared.projectRole(forConnection: connectionID) ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("连接标签与项目矩阵角色")
                .font(.system(size: 14, weight: .semibold))
            VStack(alignment: .leading, spacing: 4) {
                Text("#标签（逗号或空格分隔，如 #core, #payment, #k8s）")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                WorkbenchField(
                    label: WorkbenchLocalization.string("标签", locale: locale),
                    text: $tagsText,
                    placeholder: "core, db-master, edge",
                    autofocus: true
                )
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("项目环境矩阵角色 (Project Role)")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                WorkbenchField(
                    label: WorkbenchLocalization.string("项目角色", locale: locale),
                    text: $projectRoleText,
                    placeholder: "例如 primary-db / redis-cache / app-node"
                )
                Text("在同一「项目矩阵分组」内，切换顶部全局 ENV（如 DEV → PROD）时会自动提示一键切换同角色对端实例。")
                    .font(.system(size: 10.5)).foregroundStyle(PanelPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }
                WorkbenchAction("保存", primary: true, shortcut: .defaultAction) {
                    ConnectionMetadataStore.shared.setTags(ConnectionMetadataStore.parseTagsInput(tagsText), for: connectionID)
                    EnvironmentContextStore.shared.setProjectRole(projectRoleText, for: connectionID)
                    dismiss()
                }
            }
        }
        .padding(16)
        .frame(width: 420)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
    }
}
