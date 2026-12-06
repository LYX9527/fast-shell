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

    private func showRDP() { showContent(.rdp) }

    func selectRDP(_ profile: RDPProfile) {
        guard model.controlsEnabled else { return }
        if let current = rdp.profile {
            if current.id == profile.id { showRDP() }
            else { rdpReplacement = RDPReplacement(current: current, target: profile) }
        } else {
            rdp.open(profile)
            showRDP()
        }
    }

    func replaceRDP(_ request: RDPReplacement) {
        guard model.controlsEnabled, let target = rdpProfiles.first(where: { $0.id == request.target.id }) else { return }
        let currentID = rdp.profile?.id
        if currentID == target.id { showRDP() }
        else if currentID == nil || currentID == request.current.id {
            rdp.open(target)
            showRDP()
        }
    }

    func selectDatabase(_ profile: JDBCProfile, reopening catalog: String? = nil) {
        let current = databaseSession.profile?.id == profile.id
        guard current || (databaseSession.operation == nil && !databaseSession.hasWriteDraft) else { return }
        if !current { recentCatalogToOpen = profile.isServer ? catalog : nil }
        databaseTreeCollapsed = false
        showContent(.database)
        let activeCatalog = current ? databaseSession.activeDatabase ?? recentCatalogToOpen : recentCatalogToOpen
        model.rememberWorkspace(.database(profile.id, catalog: profile.isServer ? activeCatalog : nil))
        // Selecting a live connection shows it. Only an explicit reconnect applies edited settings.
        guard !current || (!databaseSession.connected && databaseSession.operation == nil && !databaseSession.hasWriteDraft) else { return }
        databaseSession.select(profile, catalog: databases)
    }

    func finishDatabaseEdit(_ profile: JDBCProfile) {
        revealGroup(profile.groupID)
    }

    func selectVectorDB(_ profile: VectorDBProfile) {
        let current = vectorDBSession.profile?.id == profile.id
        guard current || vectorDBSession.operation == nil else { return }
        vectorDBTreeCollapsed = false
        showContent(.vectorDB)
        model.rememberWorkspace(.vectorDB(profile.id))
        guard !current || (!vectorDBSession.connected && vectorDBSession.operation == nil) else { return }
        vectorDBSession.select(profile, catalog: vectorDBs)
    }

    func finishVectorDBEdit(_ profile: VectorDBProfile) {
        revealGroup(profile.groupID)
    }

    func selectExternal(_ profile: ExternalConnectionProfile) {
        guard model.controlsEnabled, let current = externalProfiles.first(where: { $0.id == profile.id }) else { return }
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
            guard nativeConnecting.contains(profile.id), model.controlsEnabled, model.windows[windowID] != nil,
                  externalProfiles.contains(profile), nativeDesktops[profile.id] == nil else { return }
            let session = VNCSession(host: profile.host, port: profile.port, password: password,
                                     requiresTLS: profile.vncRequiresTLS == true)
            nativeDesktops[profile.id] = NativeDesktopSession(profile: profile, session: session)
            showContent(.vnc(profile.id))
            session.connect()
        } catch {
            guard nativeConnecting.contains(profile.id) else { return }
            toasts.show(.init(text: localized("无法读取 VNC 凭据，请重新打开或编辑连接。"), icon: "exclamationmark.circle"))
        }
    }

    func cleanupWindowSessions() {
        nativeConnecting.removeAll()
        for desktop in nativeDesktops.values { desktop.session.disconnect() }
        nativeDesktops.removeAll()
        panels.retain([])
        databaseSession.close()
        vectorDBSession.close()
        content.services.closeAll()
    }

    func requestDatabaseReset(_ profile: JDBCProfile, reconnect: Bool) {
        let request = DatabaseResetRequest(profile: profile, reconnect: reconnect)
        if databaseSession.documents.isEmpty { resetDatabase(request) }
        else { databaseReset = request }
    }

    func resetDatabase(_ request: DatabaseResetRequest) {
        guard databaseSession.profile?.id == request.profile.id, databaseSession.connected,
              databaseSession.operation == nil, !databaseSession.hasWriteDraft else { return }
        recentCatalogToOpen = request.reconnect && request.profile.isServer ? databaseSession.activeDatabase : nil
        databaseSession.disconnect()
        if request.reconnect {
            databaseTreeCollapsed = false
            databaseSession.select(request.profile, catalog: databases)
        }
    }

    func showDrivers() { showContent(.drivers) }

    func showDrivers(_ category: DriverCategory) {
        driverCategory = category
        showDrivers()
    }

    func selectService(_ profile: ServiceProfile) {
        guard model.controlsEnabled, let current = serviceProfiles.first(where: { $0.id == profile.id }) else { return }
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
        case .database:
            recentCatalogToOpen = nil
            databaseSession.close()
        case .vectorDB:
            vectorDBSession.close()
        case .rdp: rdp.close()
        case let .service(id): content.services.close(id)
        case let .api(id): content.apiTabs.close(id)
        case let .vnc(id): nativeDesktops.removeValue(forKey: id)?.session.disconnect()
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
        showContent(.terminal)
        showSessionDetails()
        model.openSSH(profile, in: windowID)
    }

    func connectInNewWindow(_ profile: ConnectionProfile) {
        guard model.controlsEnabled, model.sshAvailable else { return }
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
    let reconnect: Bool
}

struct RDPReplacement {
    let current: RDPProfile
    let target: RDPProfile
}
