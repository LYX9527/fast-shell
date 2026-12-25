import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension WorkbenchView {
    func showContent(_ page: WorkbenchContent) {
        let previousPane = layout.focused
        let previousPage = activePage
        model.showContent(page, in: windowID)
        if previousPane != layout.focused || previousPage != activePage {
            model.focusWorkbenchPane(in: windowID)
        }
    }

    func selectRDP(_ profile: RDPProfile) {
        guard model.controlsEnabled, model.windows[windowID] != nil else { return }
        ConnectionMetadataStore.shared.recordRecent(kind: .rdp, profileID: profile.id, title: profile.name, subtitle: profile.address)
        connections.rdpTab(profile.id).open(profile)
        showContent(.rdp(profile.id))
    }

    func selectDatabase(_ profile: JDBCProfile, reopening catalog: String? = nil) {
        guard model.controlsEnabled, model.windows[windowID] != nil else { return }
        ConnectionMetadataStore.shared.recordRecent(kind: .database, profileID: profile.id, title: profile.name, subtitle: profile.address)
        let session = connections.databaseTab(profile.id, profileID: profile.id)
        collapsedDatabaseTrees.remove(profile.id)
        // Selecting a live connection focuses its home pane without reconnecting.
        session.select(profile, catalog: databases, reopening: catalog)
        showContent(.database(profile.id))
    }

    func finishDatabaseEdit(_ profile: JDBCProfile) {
        revealGroup(profile.groupID)
    }

    func selectVectorDB(_ profile: VectorDBProfile) {
        guard model.controlsEnabled, model.windows[windowID] != nil else { return }
        ConnectionMetadataStore.shared.recordRecent(kind: .vectorDB, profileID: profile.id, title: profile.name, subtitle: profile.address)
        collapsedVectorDBTrees.remove(profile.id)
        connections.vectorTab(profile.id).select(profile, catalog: vectorDBs)
        showContent(.vectorDB(profile.id))
    }

    func finishVectorDBEdit(_ profile: VectorDBProfile) {
        revealGroup(profile.groupID)
    }

    func selectExternal(_ profile: ExternalConnectionProfile) {
        guard model.controlsEnabled, let current = externalProfiles.first(where: { $0.id == profile.id }) else { return }
        ConnectionMetadataStore.shared.recordRecent(
            kind: current.kind == .vnc ? .vnc : .external,
            profileID: current.id,
            title: current.name,
            subtitle: current.address
        )
        switch current.kind {
        case .telnet, .serial, .mosh:
            if let tab = tabs.first(where: { $0.externalProfile?.id == current.id && $0.phase.canStop }) {
                activate(tab.id)
            } else {
                showSessionDetails()
                if current.kind == .mosh {
                    showContent(.terminal)
                    model.openMosh(current, in: windowID)
                } else {
                    model.openNativeTerminal(current, in: windowID)
                }
                refreshTerminalFocus()
            }
        case .vnc:
            if nativeDesktops[current.id] != nil { showContent(.vnc(current.id)); return }
            guard !nativeConnecting.contains(current.id) else { return }
            guard nativeDesktops.count + nativeConnecting.count < 4 else {
                toasts.show(.init(text: localized("此窗口最多可打开 4 个 VNC 标签，请先关闭一个。"), icon: "exclamationmark.circle"))
                return
            }
            nativeConnecting.insert(current.id)
            Task { await openVNC(current) }
        }
    }

    func applyExternalProfiles(_ profiles: [ExternalConnectionProfile]) {
        externalProfiles = profiles
        // The workbench's reconnect button retains its session settings. Close
        // old tabs when the transport mode changes, rather than reconnecting
        // with stale security settings from before the edit.
        for profile in profiles where profile.kind == .vnc {
            guard let desktop = nativeDesktops[profile.id],
                  (desktop.profile.vncRequiresTLS == true) != (profile.vncRequiresTLS == true) else { continue }
            closeContent(.vnc(profile.id))
        }
    }

    private func openVNC(_ profile: ExternalConnectionProfile) async {
        defer { nativeConnecting.remove(profile.id) }
        do {
            let password = try await store.externalPassword(profile)
            var connectHost = profile.host
            var connectPort = profile.port
            var tlsServerName: String?
            var tunnelRelease: (@Sendable () -> Void)?
            if let sshID = profile.sshProfileID {
                let lease = try await SSHTunnelBroker.shared.acquire(
                    sshProfileID: sshID,
                    remoteHost: profile.host,
                    remotePort: profile.port,
                    label: "VNC · \(profile.name)"
                )
                connectHost = "127.0.0.1"
                connectPort = lease.localPort
                tlsServerName = profile.host
                tunnelRelease = { lease.release() }
            }
            guard nativeConnecting.contains(profile.id), model.controlsEnabled, model.windows[windowID] != nil,
                  externalProfiles.contains(profile), nativeDesktops[profile.id] == nil else {
                tunnelRelease?()
                return
            }
            let session = VNCSession(host: connectHost, port: connectPort, password: password,
                                     requiresTLS: profile.vncRequiresTLS == true,
                                     tlsServerName: tlsServerName, tunnelRelease: tunnelRelease)
            nativeDesktops[profile.id] = NativeDesktopSession(profile: profile, session: session)
            model.noteVNCTab(profile.id, title: profile.name, in: windowID)
            showContent(.vnc(profile.id))
            session.connect()
        } catch {
            guard nativeConnecting.contains(profile.id) else { return }
            toasts.show(.init(text: error.localizedDescription.isEmpty
                              ? localized("无法读取 VNC 凭据或建立 SSH 隧道，请重新打开或编辑连接。")
                              : error.localizedDescription,
                              icon: "exclamationmark.circle"))
        }
    }

    private func hydrateRestoredVNCSession(_ profile: ExternalConnectionProfile) async {
        let password = try? await store.externalPassword(profile)
        guard model.windows[windowID] != nil,
              let current = nativeDesktops[profile.id],
              case .idle = current.session.phase else { return }
        let hydrated = VNCSession(host: profile.host, port: profile.port, password: password,
                                  requiresTLS: profile.vncRequiresTLS == true)
        nativeDesktops[profile.id] = NativeDesktopSession(profile: profile, session: hydrated)
    }

    func materializeTransferredAuxiliaryIfReady() {
        guard allCatalogsLoaded,
              let transferred = model.consumePendingTransferredAuxiliary(for: windowID) else { return }
        switch transferred.page {
        case let .service(tabID):
            if connections.secondaryServices[tabID] == nil,
               let realID = transferred.realProfileID ?? Optional(tabID),
               let profile = serviceProfiles.first(where: { $0.id == realID }) {
                _ = content.services.open(profile, using: store)
            }
        case .api:
            if let req = transferred.apiRequest {
                _ = content.apiTabs.open(req)
            }
        case let .vnc(id):
            if let profile = externalProfiles.first(where: { $0.id == id && $0.kind == .vnc }) {
                let idleSession = VNCSession(host: profile.host, port: profile.port, password: nil,
                                             requiresTLS: profile.vncRequiresTLS == true)
                nativeDesktops[profile.id] = NativeDesktopSession(profile: profile, session: idleSession)
                model.noteVNCTab(profile.id, title: profile.name, in: windowID)
                Task { await hydrateRestoredVNCSession(profile) }
            }
        default:
            break
        }
    }

    func materializePendingWorkspaceRestoreIfReady() {
        materializeTransferredAuxiliaryIfReady()
        guard allCatalogsLoaded, databases.isLoaded, vectorDBs.isLoaded,
              let pending = model.consumePendingAuxiliaryRestore(for: windowID) else { return }
        var placements: [(pane: SessionPane, page: WorkbenchContent, selected: Bool)] = []
        var pendingVNCProfiles: [ExternalConnectionProfile] = []
        var restoredDBProfileIDs: Set<UUID> = []
        var restoredServiceProfileIDs: Set<UUID> = []

        for pane in SessionPane.allCases {
            guard let paneState = pending.panes[pane] else { continue }
            for (index, entry) in paneState.entries.enumerated() {
                let isSelected = paneState.selectedAuxiliaryIndex == index
                switch entry.resolvedKind {
                case .database:
                    guard let id = entry.profileID,
                          let profile = databases.profiles.first(where: { $0.id == id }) else { continue }
                    collapsedDatabaseTrees.remove(profile.id)
                    if restoredDBProfileIDs.insert(profile.id).inserted {
                        connections.databaseTab(profile.id, profileID: profile.id).prepareRestored(profile, catalog: databases, reopening: entry.databaseCatalog)
                        placements.append((pane, .database(profile.id), isSelected))
                    } else {
                        let (secTabID, secSession) = connections.openSecondaryDatabaseTab(for: profile.id)
                        secSession.prepareRestored(profile, catalog: databases, reopening: entry.databaseCatalog)
                        placements.append((pane, .database(secTabID), isSelected))
                    }
                case .vectorDB:
                    guard let id = entry.profileID,
                          let profile = vectorDBs.profiles.first(where: { $0.id == id }) else { continue }
                    collapsedVectorDBTrees.remove(profile.id)
                    connections.vectorTab(profile.id).select(profile, catalog: vectorDBs)
                    placements.append((pane, .vectorDB(profile.id), isSelected))
                case .redis, .kafka, .mqtt, .mongodb, .kubernetes, .objectStorage:
                    guard let id = entry.profileID,
                          let profile = serviceProfiles.first(where: { $0.id == id }) else { continue }
                    if restoredServiceProfileIDs.insert(profile.id).inserted {
                        guard content.services.open(profile, using: store) else { continue }
                        placements.append((pane, .service(profile.id), isSelected))
                    } else if let secTabID = connections.openSecondaryServiceTab(profile, primaryTabs: content.services, using: store) {
                        placements.append((pane, .service(secTabID), isSelected))
                    }
                case .rdp:
                    guard let id = entry.profileID,
                          let profile = rdpProfiles.first(where: { $0.id == id }) else { continue }
                    connections.rdpTab(profile.id).open(profile)
                    placements.append((pane, .rdp(profile.id), isSelected))
                case .vnc:
                    guard let id = entry.profileID,
                          let profile = externalProfiles.first(where: { $0.id == id && $0.kind == .vnc }),
                          nativeDesktops[profile.id] != nil || nativeDesktops.count < 4 else { continue }
                    if nativeDesktops[profile.id] == nil {
                        let idleSession = VNCSession(host: profile.host, port: profile.port, password: nil,
                                                     requiresTLS: profile.vncRequiresTLS == true)
                        nativeDesktops[profile.id] = NativeDesktopSession(profile: profile, session: idleSession)
                        model.noteVNCTab(profile.id, title: profile.name, in: windowID)
                        pendingVNCProfiles.append(profile)
                    }
                    placements.append((pane, .vnc(profile.id), isSelected))
                case .api:
                    let request: APIRequest
                    if let id = entry.profileID, let (saved, _) = APILibrary.shared.request(id) {
                        request = saved
                    } else {
                        var fallback = APIRequest(url: entry.apiURL ?? "")
                        if let id = entry.profileID { fallback.id = id }
                        fallback.name = entry.title
                        if let rawMethod = entry.apiMethod, !rawMethod.isEmpty {
                            fallback.method = rawMethod
                        }
                        request = fallback
                    }
                    guard content.apiTabs.open(request) else { continue }
                    placements.append((pane, .api(request.id), isSelected))
                case .local, .ssh, .mosh, .telnet, .serial:
                    break
                }
            }
        }
        if !placements.isEmpty {
            model.placeRestoredAuxiliaryTabs(placements, focused: pending.focused, in: windowID)
        }
        for profile in pendingVNCProfiles {
            Task { await hydrateRestoredVNCSession(profile) }
        }
    }

    func cleanupWindowSessions() {
        nativeConnecting.removeAll()
        for desktop in nativeDesktops.values { desktop.session.disconnect() }
        nativeDesktops.removeAll()
        panels.retain([])
        content.services.closeAll()
        connections.closeAllSecondaryServices()
    }

    func requestDatabaseReset(_ profile: JDBCProfile, reconnect: Bool) {
        guard let session = connections.databases[profile.id] else { return }
        let request = DatabaseResetRequest(profile: profile, session: session, reconnect: reconnect)
        if session.documents.isEmpty { resetDatabase(request) }
        else { databaseReset = request }
    }

    func resetDatabase(_ request: DatabaseResetRequest) {
        let session = request.session
        guard connections.databases[request.profile.id] === session, session.connected,
              session.operation == nil, !session.hasWriteDraft else { return }
        let name = session.recentCatalog
        session.disconnect()
        if request.reconnect {
            collapsedDatabaseTrees.remove(request.profile.id)
            session.select(request.profile, catalog: databases, reopening: name)
        }
    }

    func showDrivers() { showContent(.drivers) }

    func showDrivers(_ category: DriverCategory) {
        driverCategory = category
        showDrivers()
    }

    func selectService(_ profile: ServiceProfile) {
        guard model.controlsEnabled, let current = serviceProfiles.first(where: { $0.id == profile.id }) else { return }
        ConnectionMetadataStore.shared.recordRecent(kind: .service, profileID: current.id, title: current.name, subtitle: current.address)
        guard content.services.open(current, using: store) else {
            toasts.show(.init(text: localized("此窗口最多可打开 12 个 Redis、MQTT 或 Kafka 标签，请先关闭一个。"), icon: "exclamationmark.circle"))
            return
        }
        showContent(.service(current.id))
    }

    func openAPI(_ request: APIRequest = APIRequest()) {
        if content.apiTabs.open(request) { showContent(.api(request.id)) }
        else { toasts.show(.init(text: localized("每个窗口最多打开 8 个 API 标签，请先关闭一个。"), icon: "exclamationmark.circle")) }
    }

    func closeContent(_ page: WorkbenchContent) {
        switch page {
        case .terminal: return
        case let .database(id):
            collapsedDatabaseTrees.remove(id)
            connections.close(page)
        case let .vectorDB(id):
            collapsedVectorDBTrees.remove(id)
            connections.close(page)
        case .rdp: connections.close(page)
        case let .service(id):
            content.services.close(id)
            connections.close(page)
        case let .api(id): content.apiTabs.close(id)
        case let .vnc(id):
            nativeDesktops.removeValue(forKey: id)?.session.disconnect()
            model.noteVNCTab(id, title: nil, in: windowID)
        case .drivers: break
        }
        model.removeContent(page, in: windowID)
    }
    var showingConnectedSSH: Bool { selected?.profile != nil && selected?.phase == .active }

    var previewedProfile: ConnectionProfile? {
        guard !showingConnectedSSH else { return nil }
        return profiles.first { $0.id == previewedProfileID }
    }

    func preview(_ profile: ConnectionProfile) {
        showContent(.terminal)
        guard !showingConnectedSSH else { return }
        previewedProfileID = profile.id
        inspectedHop = nil
        if terminalToolsEnabled { setInspector(true) }
        forwarding = false
    }

    func showSessionDetails() {
        previewedProfileID = nil
        inspectedHop = nil
        forwarding = false
        dockerInspectorSession = nil
    }

    func inspectHop(_ hop: Int, of session: UInt64) {
        showSessionDetails()
        inspectedHop = (session, hop)
        setTerminalInspector(tools: true)
    }

    func activate(_ session: UInt64) {
        showSessionDetails()
        model.select(session)
        model.focusWorkbenchPane(in: windowID)
    }

    func connect(_ profile: ConnectionProfile) {
        ConnectionMetadataStore.shared.recordRecent(kind: .ssh, profileID: profile.id, title: profile.name, subtitle: profile.address)
        showContent(.terminal)
        showSessionDetails()
        model.openSSH(profile, in: windowID)
    }

    func connectInNewWindow(_ profile: ConnectionProfile) {
        guard model.controlsEnabled, model.sshAvailable else { return }
        ConnectionMetadataStore.shared.recordRecent(kind: .ssh, profileID: profile.id, title: profile.name, subtitle: profile.address)
        openWindow(id: FastShellApp.workbenchScene, value: model.prepareWindow(for: profile))
    }

    func openLocal() {
        showContent(.terminal)
        showSessionDetails()
        model.openLocal(in: windowID)
    }
    func refreshTerminalFocus() { if activePage == .terminal { model.focusTerminal(in: windowID) } }
}

struct NativeDesktopSession {
    let profile: ExternalConnectionProfile
    let session: VNCSession
}

struct DatabaseResetRequest {
    let profile: JDBCProfile
    let session: DatabaseSessionModel
    let reconnect: Bool
}
