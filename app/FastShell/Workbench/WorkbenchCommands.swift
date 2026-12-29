import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkbenchUI

extension WorkbenchView {
    var palette: some View {
        SuperCommandPaletteView(
            items: buildSuperCommandItems(),
            onDirectCommand: { executeDirectPaletteCommand($0) },
            onNewConnection: { editFromPalette(nil) },
            onNewLocalTerminal: { openLocal() },
            onClose: { paletteOpen = false }
        )
    }

    private func executeDirectPaletteCommand(_ action: DirectConnectCommandParser.Action) {
        switch action {
        case let .ssh(user, host, port):
            if let existing = profiles.first(where: { $0.host.caseInsensitiveCompare(host) == .orderedSame && $0.port == port && $0.user == user }) {
                connect(existing)
            } else {
                var d = ProfileDraft()
                d.name = "\(user)@\(host)"
                d.host = host
                d.port = String(port)
                d.user = user
                pendingDraft = d
            }
        case let .database(engine, user, _, host, port, dbName):
            if let existing = databases.profiles.first(where: {
                $0.engine == engine && (engine == .sqlite ? $0.database == dbName : ($0.host.caseInsensitiveCompare(host) == .orderedSame && $0.port == port))
            }) {
                selectDatabase(existing, reopening: dbName.isEmpty ? nil : dbName)
            } else {
                let isLoopback = host == "127.0.0.1" || host == "::1" || host.caseInsensitiveCompare("localhost") == .orderedSame
                let resolvedTLS = (isLoopback && engine.connectionTLSModes.contains(.local)) ? .local : engine.defaultTLS
                databaseEdit = JDBCProfile(
                    id: UUID(),
                    name: engine == .sqlite ? URL(fileURLWithPath: dbName).lastPathComponent : "\(engine.title) · \(host)",
                    engine: engine,
                    host: engine == .sqlite ? "" : host,
                    port: engine == .sqlite ? 0 : port,
                    database: dbName,
                    user: engine == .sqlite ? "" : user,
                    tls: resolvedTLS,
                    groupID: nil,
                    trustedCA: nil
                )
            }
        case let .service(kind, host, port, _, tls):
            if let existing = serviceProfiles.first(where: { $0.kind == kind && $0.host.caseInsensitiveCompare(host) == .orderedSame && $0.port == port }) {
                selectService(existing)
            } else {
                var sp = ServiceProfile(kind: kind)
                sp.name = "\(kind.title) · \(host):\(port)"
                sp.host = host
                sp.port = port
                sp.transport = tls ? .tls : .tcp
                serviceEdit = sp
            }
        case let .rdp(user, host, port):
            if let existing = rdpProfiles.first(where: { $0.host.caseInsensitiveCompare(host) == .orderedSame && $0.port == port }) {
                selectRDP(existing)
            } else {
                rdpEdit = RDPProfile(id: UUID(), name: "RDP · \(host)", host: host, port: port, user: user, domain: "")
            }
        case let .vnc(host, port):
            if let existing = externalProfiles.first(where: { $0.kind == .vnc && $0.host.caseInsensitiveCompare(host) == .orderedSame && $0.port == port }) {
                selectExternal(existing)
            } else {
                externalEdit = ExternalConnectionProfile(
                    id: UUID(),
                    kind: .vnc,
                    name: "VNC · \(host)",
                    host: host,
                    port: port,
                    user: "",
                    device: "",
                    baud: 115200,
                    groupID: nil
                )
            }
        case let .setEnvironment(tier):
            environmentStore.activeFilter = tier
        case let .applySplit(preset):
            model.applySplitPreset(preset, in: windowID)
            model.focusWorkbenchPane(in: windowID)
        case .openNetworkDiagnostics:
            netDiagOpen = true
        case .openIncidentTimeline:
            incidentTimelineOpen = true
        }
    }

    private func buildSuperCommandItems() -> [SuperCommandItem] {
        var list: [SuperCommandItem] = []

        // 1. Open Tabs (Shell + Auxiliary)
        for tab in tabs {
            let endpoint = tab.profile?.address ?? (tab.externalProfile?.address ?? localized("此 Mac"))
            let tier = environmentStore.effectiveTier(connectionID: tab.profile?.id ?? tab.externalProfile?.id,
                                                      groupID: tab.profile?.groupID ?? tab.externalProfile?.groupID,
                                                      groups: groups)
            list.append(SuperCommandItem(
                id: "open-shell-\(tab.id)",
                category: .openTabs,
                title: tab.title,
                subtitle: endpoint,
                badgeText: localized("已开终端"),
                environmentTier: tier,
                systemIcon: nil,
                serverIcon: tab.profile?.icon ?? tab.externalProfile?.icon ?? .terminal,
                searchFields: [tab.title, endpoint, localized("已开标签")],
                execute: { activate(tab.id) }
            ))
        }
        let openAux = Set(layout.activePanes.flatMap { layout.auxiliaryTabs(in: $0) })
        for page in openAux {
            switch page {
            case let .database(id):
                if let p = connections.databases[id]?.profile {
                    let realID = connections.resolvedProfileID(forTab: id)
                    let ord = connections.ordinal(forTab: id).map { " #\($0)" } ?? ""
                    let tier = environmentStore.effectiveTier(connectionID: realID, groupID: p.groupID, groups: groups)
                    list.append(SuperCommandItem(
                        id: "open-db-\(id)", category: .openTabs, title: "\(p.name)\(ord)", subtitle: p.address,
                        badgeText: localized("已开数据库"), environmentTier: tier, systemIcon: nil, serverIcon: p.icon,
                        searchFields: [p.name, p.address, p.engine.title],
                        execute: { showContent(.database(id)) }
                    ))
                }
            case let .service(id):
                if let t = serviceTabs[id] {
                    let realID = connections.resolvedProfileID(forTab: id)
                    let ord = connections.ordinal(forTab: id).map { " #\($0)" } ?? ""
                    let tier = environmentStore.effectiveTier(connectionID: realID, groupID: t.profile.groupID, groups: groups)
                    list.append(SuperCommandItem(
                        id: "open-svc-\(id)", category: .openTabs, title: "\(t.profile.name)\(ord)", subtitle: t.profile.address,
                        badgeText: t.profile.kind.title, environmentTier: tier, systemIcon: nil, serverIcon: t.profile.icon,
                        searchFields: [t.profile.name, t.profile.address, t.profile.kind.title],
                        execute: { showContent(.service(id)) }
                    ))
                }
            case let .vectorDB(id):
                if let p = connections.vectors[id]?.profile {
                    let tier = environmentStore.effectiveTier(connectionID: p.id, groupID: p.groupID, groups: groups)
                    list.append(SuperCommandItem(
                        id: "open-vdb-\(id)", category: .openTabs, title: p.name, subtitle: p.address,
                        badgeText: localized("已开向量库"), environmentTier: tier, systemIcon: nil, serverIcon: p.icon,
                        searchFields: [p.name, p.address, p.engine.title, "vectordb"],
                        execute: { showContent(.vectorDB(id)) }
                    ))
                }
            case let .rdp(id):
                if let p = connections.rdp[id]?.profile {
                    let tier = environmentStore.effectiveTier(connectionID: p.id, groupID: p.groupID, groups: groups)
                    list.append(SuperCommandItem(
                        id: "open-rdp-\(id)", category: .openTabs, title: p.name, subtitle: p.address,
                        badgeText: "RDP Tab", environmentTier: tier, systemIcon: "display", serverIcon: p.icon,
                        searchFields: [p.name, p.address, "RDP"],
                        execute: { showContent(.rdp(id)) }
                    ))
                }
            case let .vnc(id):
                if let desktop = nativeDesktops[id] {
                    let p = externalProfiles.first(where: { $0.id == id }) ?? desktop.profile
                    let tier = environmentStore.effectiveTier(connectionID: p.id, groupID: p.groupID, groups: groups)
                    list.append(SuperCommandItem(
                        id: "open-vnc-\(id)", category: .openTabs, title: p.name, subtitle: p.address,
                        badgeText: "VNC Tab", environmentTier: tier, systemIcon: "display", serverIcon: p.icon,
                        searchFields: [p.name, p.address, "VNC"],
                        execute: { showContent(.vnc(id)) }
                    ))
                }
            case .drivers:
                list.append(SuperCommandItem(
                    id: "open-drivers", category: .openTabs, title: localized("插件管理"), subtitle: "Native Plugins",
                    badgeText: localized("已开标签"), environmentTier: nil, systemIcon: "shippingbox", serverIcon: nil,
                    searchFields: [localized("插件管理"), "drivers", "plugins"],
                    execute: { showContent(.drivers) }
                ))
            case let .api(id):
                if let t = content.apiTabs.tabs[id] {
                    let apiTier = t.environmentID.flatMap { APILibrary.shared.environment($0)?.environmentTier }
                    list.append(SuperCommandItem(
                        id: "open-api-\(id)", category: .openTabs, title: t.request.name, subtitle: "\(t.request.method) \(t.request.url)",
                        badgeText: "API Tab", environmentTier: apiTier, systemIcon: "bolt.horizontal.circle", serverIcon: nil,
                        searchFields: [t.request.name, t.request.method, t.request.url],
                        execute: { showContent(.api(id)) }
                    ))
                }
            default: break
            }
        }

        // 2. Saved Connections across all engines
        for item in savedConnections {
            let group = groupName(for: item)
            let tier = environmentStore.effectiveTier(connectionID: item.connectionUUID, groupID: item.groupID, groups: groups)
            let tags = metadataStore.tags(for: item.connectionUUID).map { "#\($0)" }
            list.append(SuperCommandItem(
                id: "conn-\(item.id)",
                category: .connections,
                title: item.name,
                subtitle: item.address,
                badgeText: ([group, item.filter.title] + tags.prefix(2)).joined(separator: " · "),
                environmentTier: tier,
                systemIcon: nil,
                serverIcon: item.icon,
                searchFields: [item.name, item.address, group, item.filter.title, tier?.rawValue ?? ""] + tags,
                execute: { chooseFromPalette(item) }
            ))
        }

        // 3. Saved API Requests across Collections
        for collection in APILibrary.shared.collections {
            for (req, inheritedAuth) in collection.flattened() {
                var openCopy = req
                if openCopy.auth.kind == .inherit { openCopy.auth = inheritedAuth }
                let reqTier = req.environmentID.flatMap { APILibrary.shared.environment($0)?.environmentTier }
                list.append(SuperCommandItem(
                    id: "api-req-\(req.id)",
                    category: .api,
                    title: req.name,
                    subtitle: "\(req.method) \(req.url)",
                    badgeText: collection.name,
                    environmentTier: reqTier,
                    systemIcon: "bolt.horizontal.circle",
                    serverIcon: nil,
                    searchFields: [req.name, req.method, req.url, collection.name, "API"],
                    execute: { openAPI(openCopy) }
                ))
            }
        }

        // 4. Saved SQL Queries
        for sq in DatabaseSavedQueriesStore.shared.savedQueries {
            let preview = String(sq.sql.replacingOccurrences(of: "\n", with: " ").prefix(72))
            list.append(SuperCommandItem(
                id: "sql-\(sq.id)",
                category: .sql,
                title: sq.title,
                subtitle: preview,
                badgeText: sq.database.isEmpty ? "SQL" : sq.database,
                environmentTier: nil,
                systemIcon: "cylinder.split.1x2",
                serverIcon: nil,
                searchFields: [sq.title, sq.sql, sq.database, sq.engineRaw, "SQL"],
                execute: {
                    if case let .database(activeDBID) = activePage,
                       let dbSession = connections.databases[activeDBID], dbSession.connected {
                        dbSession.openSQLInQueryTab(sq.sql, title: sq.title, savedQueryID: sq.id)
                    } else if let targetID = sq.connectionID,
                              let profile = databases.profiles.first(where: { $0.id == targetID }) {
                        selectDatabase(profile)
                        connections.databases[profile.id]?.openSQLInQueryTab(sq.sql, title: sq.title, savedQueryID: sq.id)
                    } else if let (_, firstConnected) = connections.databases.first(where: { $0.value.connected }),
                              let pid = firstConnected.profile?.id {
                        showContent(.database(pid))
                        firstConnected.openSQLInQueryTab(sq.sql, title: sq.title, savedQueryID: sq.id)
                    } else {
                        SavedPasswordClipboard.copy(sq.sql)
                        toasts.show(.copied(localized("已复制 SQL 查询")))
                    }
                }
            ))
        }

        // 5. Command Snippets
        for snip in TerminalSnippetStore.shared.items {
            let preview = String(snip.command.replacingOccurrences(of: "\n", with: " ; ").prefix(72))
            list.append(SuperCommandItem(
                id: "snip-\(snip.id)",
                category: .snippets,
                title: snip.title,
                subtitle: preview,
                badgeText: localized("命令片段"),
                environmentTier: nil,
                systemIcon: "text.insert",
                serverIcon: nil,
                searchFields: [snip.title, snip.command, "snippet"],
                execute: {
                    if activePage == .terminal, let tabID = selectedID,
                       selected?.phase.allowsInput == true,
                       TerminalSnippetTemplate.placeholders(in: snip.command).isEmpty {
                        model.sendUserText(snip.command, to: tabID)
                    } else {
                        SavedPasswordClipboard.copy(snip.command)
                        toasts.show(.copied(localized("已复制命令片段")))
                    }
                }
            ))
        }

        // 6. Saved Workspaces
        for ws in cachedSavedWorkspaces {
            let tabCount = ws.windows.reduce(0) { $0 + $1.entries.count }
            list.append(SuperCommandItem(
                id: "ws-\(ws.id)",
                category: .actions,
                title: ws.name,
                subtitle: localized("\(ws.windows.count) 窗口 · \(tabCount) 标签"),
                badgeText: localized("已存工作区"),
                environmentTier: nil,
                systemIcon: "square.stack.3d.up",
                serverIcon: nil,
                searchFields: [ws.name, localized("工作区"), "workspace"],
                execute: {
                    let ids = model.prepareWorkspace(ws)
                    for id in ids { openWindow(id: FastShellApp.workbenchScene, value: id) }
                }
            ))
        }

        // 7. System Quick Actions
        let quickActions: [(String, String, String, String, @MainActor () -> Void)] = [
            ("act-new-api", localized("新建 API 调试请求"), "HTTP / SSE / WebSocket / OpenAPI", "bolt.horizontal.circle", { openAPI() }),
            ("act-keyvault", localized("打开 SSH 密钥保险库"), "Ed25519 / RSA 生成 · 指纹 · 一键部署公钥", "key.fill", {
                keyVaultDeploySessionID = (activePage == .terminal && selected?.isConnectedRemoteTerminal == true) ? selectedID : nil
                showingKeyVault = true
            }),
            ("act-migration", localized("竞品一键搬家 & FSBK1 加密备份"), "Xshell / FinalShell / Termius / SecureCRT / DBeaver / .fsbackup", "square.and.arrow.down", { migrationOpen = true }),
            ("act-cloudsync", localized("打开零知识多端云同步设置 (E2EE Sync)"), "iCloud Drive / Git / WebDAV / S3", "lock.icloud", {
                TerminalSettingsWindow.show(.shared, section: .cloudSync)
            }),
            ("act-workspaces", localized("保存或管理工作区布局"), localized("窗口与分屏快照"), "square.stack.3d.up", { workspacesOpen = true }),
            ("act-split-h", localized("切换左右分屏 (2×1)"), "Split Horizontal", "rectangle.split.2x1", { model.applySplitPreset(.sideBySide, in: windowID) }),
            ("act-split-v", localized("切换上下分屏 (1×2)"), "Split Vertical", "rectangle.split.1x2", { model.applySplitPreset(.stacked, in: windowID) }),
            ("act-split-pin", localized("切换左1右2 品字形分屏"), "Left 1 Right 2 Split", "rectangle.leadinghalf.inset.filled", { model.applySplitPreset(.leftOneRightTwo, in: windowID) }),
            ("act-netdiag", localized("双视角网络与 X.509 证书链诊断"), "Local Mac / SSH Bastion TCP · MTR · Dig · TLS CA", "network", { netDiagOpen = true }),
            ("act-filesql", localized("联邦 SQL 分析台 (内嵌 DuckDB)"), "Parquet (ZSTD) / Excel (.xlsx) / CSV / S3 / API / DB 跨源 JOIN", "cylinder.split.1x2", { FederatedFileSQLCoordinator.shared.present() }),
            ("act-timeline", localized("事故时间线与零信任脱敏复盘导出"), "Incident Pinboard · Markdown / HTML Report", "timeline.selection", { incidentTimelineOpen = true }),
            ("act-drivers", localized("打开数据库与服务插件管理"), "JDBC / Go Wire Plugins", "shippingbox", { showDrivers() })
        ]
        for (aid, title, sub, icon, fn) in quickActions {
            list.append(SuperCommandItem(
                id: aid, category: .actions, title: title, subtitle: sub, badgeText: localized("快捷动作"),
                environmentTier: nil, systemIcon: icon, serverIcon: nil,
                searchFields: [title, sub, "action"], execute: fn
            ))
        }

        return list
    }

    func openPalette() {
        guard draft == nil, groupEdit == nil, rdpEdit == nil, databaseEdit == nil, vectorDBEdit == nil, serviceEdit == nil, externalEdit == nil else { return }
        query = ""
        paletteSelection = 0
        paletteOpen = true
    }

    private func editFromPalette(_ profile: ConnectionProfile?) {
        guard profileReady, !busy else { return }
        pendingDraft = ProfileDraft(profile)
        paletteOpen = false
    }

    private func chooseFromPalette(_ profile: SavedConnection) {
        if case let .ssh(connection) = profile, !model.sshAvailable { editFromPalette(connection); return }
        pendingConnection = profile
        paletteOpen = false
    }

    func paletteDismissed() {
        if let pendingConnection {
            self.pendingConnection = nil
            switch pendingConnection {
            case let .ssh(profile): connect(profile)
            case let .database(profile): selectDatabase(profile)
            case let .vectorDB(profile): selectVectorDB(profile)
            case let .rdp(profile): selectRDP(profile)
            case let .service(profile): selectService(profile)
            case let .native(profile): selectExternal(profile)
            }
        } else if let pendingDraft {
            draft = pendingDraft
            self.pendingDraft = nil
        } else { refreshTerminalFocus() }
    }
    func reload(force: Bool = false) async {
        guard force || !profileReady else { return }
        guard !busy else { catalogRefreshPending = catalogRefreshPending || force; return }
        busy = true
        defer { finishCatalogWork() }
        do { applyCatalog(try await store.catalog()) }
        catch { storageFailure = localized("无法读取本地连接。原数据库未被替换。") }
        do {
            rdpProfiles = try await store.rdpProfiles()
            rdpCatalogFailure = nil
        } catch { rdpCatalogFailure = localized("无法读取已保存的远程桌面连接。") }
        do {
            serviceProfiles = try await store.serviceProfiles()
            serviceCatalogFailure = nil
        } catch { serviceCatalogFailure = localized("无法读取已保存的 Redis、MQTT 或 Kafka 连接。") }
        do { applyExternalProfiles(try await store.externalProfiles()); externalCatalogFailure = nil }
        catch { externalCatalogFailure = localized("无法读取已保存的终端与 VNC 连接。") }
        cachedSavedWorkspaces = (try? await store.savedWorkspaces()) ?? []
        allCatalogsLoaded = true
    }

    func saveService(_ profile: ServiceProfile, _ original: ServiceProfile?,
                             _ password: ProfileStore.ServicePasswordChange) async throws {
        guard !busy else { throw ProfileValidation(message: localized("正在处理另一项连接操作。")) }
        busy = true
        defer { finishCatalogWork() }
        serviceProfiles = try await store.saveServiceProfile(profile, editing: original, password: password)
        revealGroup(serviceProfiles.first { $0.id == profile.id }?.groupID)
        serviceCatalogFailure = nil
        model.catalogDidChange()
    }

    func removeService(_ profile: ServiceProfile) async {
        guard !busy else { return }
        busy = true
        defer { finishCatalogWork() }
        do {
            serviceProfiles = try await store.deleteServiceProfile(profile)
            metadataStore.recordTombstone(kind: "profile", id: profile.id.uuidString)
            serviceCatalogFailure = nil
            model.catalogDidChange()
        } catch let validation as ProfileValidation {
            toasts.show(.init(text: validation.message, icon: "exclamationmark.circle"))
        } catch { serviceCatalogFailure = localized("未删除连接。请检查本地连接目录是否可写。") }
    }

    func saveExternal(_ profile: ExternalConnectionProfile, _ original: ExternalConnectionProfile?,
                      _ password: ProfileStore.ServicePasswordChange) async throws {
        guard !busy else { throw ProfileValidation(message: localized("正在处理另一项连接操作。")) }
        busy = true
        defer { finishCatalogWork() }
        do {
            try await store.saveExternal(profile, replacing: original, password: password)
        } catch let validation as ProfileValidation { throw validation }
        catch { throw ProfileValidation(message: localized("未保存连接。请检查本地连接目录和密码密钥。")) }
        await refreshExternalProfiles()
        revealGroup(externalProfiles.first { $0.id == profile.id }?.groupID)
        model.catalogDidChange()
    }

    @discardableResult
    func removeExternal(_ profile: ExternalConnectionProfile) async -> Bool {
        guard !busy else { return false }
        busy = true
        defer { finishCatalogWork() }
        do {
            try await store.removeExternal(profile)
            metadataStore.recordTombstone(kind: "profile", id: profile.id.uuidString)
            nativeConnecting.remove(profile.id)
            await refreshExternalProfiles()
            model.catalogDidChange()
            return true
        } catch {
            toasts.show(.init(text: localized("未删除连接。请检查本地连接目录或刷新后重试。"), icon: "exclamationmark.circle"))
            await refreshExternalProfiles()
            return false
        }
    }

    private func refreshExternalProfiles() async {
        do { applyExternalProfiles(try await store.externalProfiles()); externalCatalogFailure = nil }
        catch { externalCatalogFailure = localized("无法读取已保存的终端与 VNC 连接。") }
        cachedSavedWorkspaces = (try? await store.savedWorkspaces()) ?? []
        allCatalogsLoaded = true
    }

    func saveRDP(_ profile: RDPProfile) async throws {
        guard !busy else { throw ProfileValidation(message: localized("正在处理另一项连接操作。")) }
        busy = true
        defer { finishCatalogWork() }
        do {
            rdpProfiles = try await store.saveRDPProfile(profile)
            let savedGroup = rdpProfiles.first { $0.id == profile.id }?.groupID
            revealGroup(savedGroup)
            rdpCatalogFailure = nil
            model.catalogDidChange()
        } catch let validation as ProfileValidation { throw validation }
        catch { throw ProfileValidation(message: localized("未保存远程桌面连接。请检查本地连接目录是否可写。")) }
    }

    func removeRDP(_ profile: RDPProfile) async {
        guard !busy else { return }
        busy = true
        defer { finishCatalogWork() }
        do {
            rdpProfiles = try await store.deleteRDPProfile(profile.id)
            metadataStore.recordTombstone(kind: "profile", id: profile.id.uuidString)
            rdpCatalogFailure = nil
            model.catalogDidChange()
        } catch { rdpCatalogFailure = localized("未删除远程桌面连接。请检查本地连接目录是否可写。") }
    }

    func applyCatalog(_ catalog: ConnectionCatalog) {
        profiles = catalog.profiles
        groups = catalog.groups
        if let previewedProfileID, !profiles.contains(where: { $0.id == previewedProfileID }) { showSessionDetails() }
        profileReady = true
        storageFailure = nil
    }

    func finishCatalogWork() {
        busy = false
        if catalogRefreshPending {
            catalogRefreshPending = false
            Task { await reload(force: true) }
        }
    }

    func saveGroup(_ name: String, parentID: UUID?, icon: ConnectionGroup.Icon, edit: GroupEdit) async throws {
        guard !busy else { throw ProfileValidation(message: localized("正在处理另一项连接操作。")) }
        busy = true
        defer { finishCatalogWork() }
        do {
            switch edit {
            case .create: applyCatalog(try await store.createGroup(named: name, parentID: parentID, icon: icon))
            case let .edit(group): applyCatalog(try await store.updateGroup(group.id, named: name, parentID: parentID, icon: icon))
            }
            if let parentID { revealGroup(parentID) }
            model.catalogDidChange()
        } catch let validation as ProfileValidation { throw validation }
        catch { throw ProfileValidation(message: localized("未保存分组。请检查本地数据库是否可写。")) }
    }

    func removeGroup(_ group: ConnectionGroup) async {
        guard !busy else { return }
        busy = true
        defer { finishCatalogWork() }
        do {
            applyCatalog(try await store.deleteGroup(group.id))
            metadataStore.recordTombstone(kind: "group", id: group.id.uuidString)
            model.setConnectionGroup(group.id, expanded: false)
            model.catalogDidChange()
            await databases.ungroup(group.id)
            await vectorDBs.ungroup(group.id)
        } catch let error as ProfileValidation { storageFailure = error.message }
        catch { storageFailure = localized("未删除分组。请检查本地数据库是否可写。") }
    }

    func save(_ profile: ConnectionProfile, credential: ConnectionCredential?) async throws {
        guard !busy else { throw ProfileValidation(message: localized("正在处理另一项连接操作。")) }
        busy = true
        defer { finishCatalogWork() }
        do {
            profiles = try await model.saveConnection(profile, credential: credential)
            revealGroup(resolvedGroupID(.ssh(profile)))
            storageFailure = nil
            model.catalogDidChange()
        }
        catch let validation as ProfileValidation { throw validation }
        catch ProfileStore.PasswordError.keyUnavailable {
            throw ProfileValidation(message: localized("未保存连接。本机加密密钥不可用，请检查 FastShell 数据目录。"))
        }
        catch { throw ProfileValidation(message: localized("未保存连接。请检查本地数据库是否可写。")) }
    }

    @discardableResult
    func remove(_ profile: ConnectionProfile, requireUnchanged: Bool = false) async -> Bool {
        guard !busy else { return false }
        busy = true
        defer { finishCatalogWork() }
        do {
            profiles = try await model.removeProfile(profile.id, matching: requireUnchanged ? profile : nil)
            metadataStore.recordTombstone(kind: "profile", id: profile.id.uuidString)
            model.catalogDidChange()
            if previewedProfileID == profile.id { showSessionDetails() }
            storageFailure = nil
            return true
        } catch let validation as ProfileValidation {
            storageFailure = validation.message
        } catch {
            storageFailure = localized("未删除连接配置或其密码。请检查本地数据库是否可写。")
        }
        return false
    }

    func copyStoredPassword(_ read: () async throws -> String?) async {
        do {
            guard let password = try await read() else {
                credentialFailure = localized("这条连接没有可复制的已保存密码。")
                return
            }
            guard SavedPasswordClipboard.copy(password) else {
                credentialFailure = localized("未能写入剪贴板。")
                return
            }
            toasts.show(.copied(localized("已复制密码")))
        } catch {
            credentialFailure = localized("无法读取已保存的密码。请检查本机凭据存储。")
        }
    }

    func forgetPassword(_ profile: ConnectionProfile) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do { try await model.forgetPassword(for: profile.id) }
        catch { credentialFailure = localized("无法移除已保存的密码。请检查本地数据库是否可写。") }
    }
}

private struct PaletteSearchField: View {
    let label: String
    @Binding var text: String
    let placeholder: String
    let onMove: @MainActor (Int) -> Void
    let onSubmit: @MainActor () -> Void
    let onCancel: @MainActor () -> Void
    @State private var focused = true

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(PanelPalette.muted).accessibilityHidden(true)
            PaletteKeyTextField(
                label: label,
                text: $text,
                placeholder: placeholder,
                focused: $focused,
                onMove: onMove,
                onSubmit: onSubmit,
                onCancel: onCancel
            )
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(label)
            }
        }
        .modifier(WorkbenchControlChrome(focused: focused))
    }
}

private struct PaletteKeyTextField: NSViewRepresentable {
    let label: String
    @Binding var text: String
    let placeholder: String
    @Binding var focused: Bool
    let onMove: @MainActor (Int) -> Void
    let onSubmit: @MainActor () -> Void
    let onCancel: @MainActor () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.font = .systemFont(ofSize: 12)
        field.textColor = PanelPalette.Native.ink
        field.delegate = context.coordinator
        field.setAccessibilityLabel(label)
        updatePlaceholder(field)
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            field.stringValue = text
        }
        field.textColor = PanelPalette.Native.ink
        field.setAccessibilityLabel(label)
        updatePlaceholder(field)
    }

    private func updatePlaceholder(_ field: NSTextField) {
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: PanelPalette.Native.muted,
                .font: NSFont.systemFont(ofSize: 12),
            ]
        )
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PaletteKeyTextField

        init(parent: PaletteKeyTextField) {
            self.parent = parent
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            parent.focused = true
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            parent.focused = false
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            if commandSelector == #selector(NSResponder.moveDown(_:)) {
                parent.onMove(1)
                return true
            }
            if commandSelector == #selector(NSResponder.moveUp(_:)) {
                parent.onMove(-1)
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:))
                || commandSelector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) {
                parent.onSubmit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onCancel()
                return true
            }
            return false
        }
    }
}
