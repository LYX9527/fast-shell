import AppKit
import Combine
import FastShellCore
import Foundation
import WorkbenchConnectors

extension WorkspaceModel {
    private func ensureBridge() -> CoreBridge? {
        guard controlsEnabled else { return nil }
        if bridge == nil {
            bridge = CoreBridge(receive: { [weak self] in self?.receive($0) },
                                didStop: { [weak self] in self?.didStop($0) },
                                released: { [weak self] in self?.reopenReleasedSessions($0) })
        }
        return bridge
    }

    private struct TabDestination {
        let pane: SessionPane
        let incarnation: UUID?

        init(_ layout: SessionLayout) {
            pane = layout.focused
            incarnation = layout.paneID(for: pane)
        }
    }

    private func preferredTerminalSize(in window: UUID, destination: TabDestination? = nil,
                                       replacing: UInt64? = nil) -> TerminalSize {
        if let replacing, let existing = tabs.first(where: { $0.id == replacing })?.surface.currentSize {
            return existing
        }
        if let layout = windows[window] {
            let pane = destination?.pane ?? layout.focused
            if let activeID = layout[pane],
               let size = tabs.first(where: { $0.id == activeID })?.surface.currentSize {
                return size
            }
            for tabID in layout[tabsIn: pane].reversed() {
                if let size = tabs.first(where: { $0.id == tabID })?.surface.currentSize {
                    return size
                }
            }
        }
        return .initial
    }

    func openLocal(in window: UUID = WorkspaceModel.primaryWindowID) { openLocal(in: window, replacing: nil, title: nil) }

    func openLocal(in window: UUID, replacing: UInt64?, title: String?) {
        guard controlsEnabled, let layout = windows[window] else { return }
        guard let bridge = ensureBridge() else { windowNotices[window] = WorkbenchLocalization.string("无法启动终端核心。"); return }
        let shell = TerminalSettingsStore.shared.current.shellPath
        let destination = TabDestination(layout)
        let initialSize = preferredTerminalSize(in: window, destination: destination, replacing: replacing)
        do {
            let connector = try WorkbenchConnectorCatalog.require(LocalTerminalConnector.self)
            let session = try connector.connect((bridge, initialSize, shell), credential: ())
            sequence += 1
            let defaultTitle = sequence == 1 ? WorkbenchLocalization.string("本地 Shell")
                : WorkbenchLocalization.string("本地 Shell \(sequence)")
            addTab(session, title: title ?? defaultTitle, in: window, destination: destination, replacing: replacing)
        } catch {
            switch (error as? TerminalAdmissionError)?.status {
            case FS_LIMIT: windowNotices[window] = WorkbenchLocalization.string("会话已达上限，关闭一个标签后重试。")
            case FS_INVALID where shell != nil:
                windowNotices[window] = WorkbenchLocalization.string("所选 Shell 不可用。请在设置中选择其他 Shell 或使用系统默认。")
            default: windowNotices[window] = WorkbenchLocalization.string("无法新建本地终端，请重试。")
            }
        }
    }

    func openSSH(_ saved: ConnectionProfile, in window: UUID = WorkspaceModel.primaryWindowID) {
        guard let layout = windows[window] else { return }
        openSSH(saved, in: window, destination: TabDestination(layout))
    }

    func reopenSavedSSH(_ id: UUID, in window: UUID) {
        guard controlsEnabled, sshAvailable, let layout = windows[window] else { return }
        let destination = TabDestination(layout)
        Task {
            do {
                guard let route = try await store.savedConnectionPlan(id: id), let profile = route.last else {
                    guard windows[window] != nil else { return }
                    windowNotices[window] = WorkbenchLocalization.string("保存的连接已不存在。请选择其他连接。")
                    catalogDidChange()
                    return
                }
                openRoute(route, title: profile.name, in: window, destination: destination, skipSavedPasswordHop: nil)
            } catch {
                if windows[window] != nil {
                    windowNotices[window] = (error as? ProfileValidation)?.message ?? WorkbenchLocalization.string("无法读取保存的连接或跳板路线。")
                }
            }
        }
    }

    func retryWithPassword(_ id: UInt64) {
        guard let tab = tabs.first(where: { $0.id == id }), tab.phase == .savedPasswordRejected else { return }
        if tab.externalProfile?.kind == .mosh { retryMosh(tab, useSavedPassword: false); return }
        guard let profile = tab.profile else { return }
        openSSH(profile, in: tab.windowID, replacing: id, skipSavedPasswordHop: tab.hop, fixedRoute: tab.route)
    }

    private func openSSH(_ saved: ConnectionProfile, in window: UUID, destination: TabDestination? = nil,
                         replacing: UInt64? = nil, skipSavedPasswordHop: Int? = nil, fixedRoute: [ConnectionProfile]? = nil) {
        guard controlsEnabled else { return }
        guard sshAvailable else { windowNotices[window] = WorkbenchLocalization.string("当前构建未启用 SSH，连接配置未变更。"); return }
        guard let profile = try? ProfileDraft(saved).validated() else {
            windowNotices[window] = WorkbenchLocalization.string("此配置的主机、端口或用户名无效。")
            return
        }
        Task {
            do {
                let route: [ConnectionProfile]
                if let fixedRoute { route = fixedRoute }
                else { route = try await store.connectionPlan(for: profile) }
                if let replacing, !tabs.contains(where: { $0.id == replacing && $0.phase == .savedPasswordRejected }) { return }
                openRoute(route, title: profile.name, in: window, destination: destination, replacing: replacing,
                          skipSavedPasswordHop: skipSavedPasswordHop)
            } catch {
                guard windows[window] != nil else { return }
                windowNotices[window] = (error as? ProfileValidation)?.message ?? WorkbenchLocalization.string("无法读取跳板配置，未发起连接。")
            }
        }
    }

    func openRestoredRoute(_ route: [ConnectionProfile], title: String, in window: UUID, replacing: UInt64) {
        openRoute(route, title: title, in: window, replacing: replacing, skipSavedPasswordHop: nil)
    }

    func startSSHRouteForTunnel(_ route: [ConnectionProfile], title: String, in window: UUID) throws -> UInt64 {
        guard controlsEnabled, windows[window] != nil else {
            throw JDBCError(localizing: "SSH 工作区不可用，无法建立数据库隧道。")
        }
        guard let bridge = ensureBridge() else {
            throw JDBCError(localizing: "SSH 引擎未就绪，无法建立数据库隧道。")
        }
        let initialSize = preferredTerminalSize(in: window)
        do {
            let connector = try WorkbenchConnectorCatalog.require(SSHTerminalConnector.self)
            let session = try connector.connect((bridge, route, initialSize), credential: ())
            addTab(session, title: title, in: window, destination: nil, route: route,
                   replacing: nil, skipSavedPasswordHop: nil)
            return session.id
        } catch {
            if (error as? TerminalAdmissionError)?.status == FS_LIMIT {
                throw JDBCError(localizing: "SSH 会话已达上限，请先关闭一个标签后重试。")
            }
            throw JDBCError(localizing: "无法启动 SSH 隧道会话。")
        }
    }

    private func openRoute(_ route: [ConnectionProfile], title: String, in window: UUID, destination: TabDestination? = nil,
                           replacing: UInt64? = nil, skipSavedPasswordHop: Int?) {
        guard controlsEnabled, windows[window] != nil else { return }
        guard let bridge = ensureBridge() else { windowNotices[window] = WorkbenchLocalization.string("无法启动终端核心。"); return }
        let initialSize = preferredTerminalSize(in: window, destination: destination, replacing: replacing)
        do {
            let connector = try WorkbenchConnectorCatalog.require(SSHTerminalConnector.self)
            let session = try connector.connect((bridge, route, initialSize), credential: ())
            addTab(session, title: title, in: window, destination: destination, route: route, replacing: replacing,
                   skipSavedPasswordHop: skipSavedPasswordHop)
        } catch {
            windowNotices[window] = (error as? TerminalAdmissionError)?.status == FS_LIMIT
                ? WorkbenchLocalization.string("会话已达上限，关闭一个标签后重试。") : WorkbenchLocalization.string("无法开始 SSH 连接。")
        }
    }

    func hasLocalShellSession(_ id: UInt64) -> Bool {
        tabs.contains { tab in
            tab.id == id && tab.profile == nil && !tab.isExternalTerminal && tab.phase == .active
        }
    }

    func openDockerExec(_ target: DockerChannelTarget, parent: UInt64, in window: UUID) {
        guard controlsEnabled, var layout = windows[window], layout.selectedID == parent else { return }
        let destination = TabDestination(layout)
        let initialSize = preferredTerminalSize(in: window, destination: destination, replacing: parent)

        if case let .local(socketPath, _) = target.socket {
            guard hasLocalShellSession(parent) else { return }
            let id = allocateAppTabID()
            let surface = TerminalSurface(remoteAddress: nil)
            surface.view.acceptsShellInput = false
            let connection = NativeTerminalConnection(
                endpoint: .localDockerExec(socketPath: socketPath, containerID: target.containerID),
                initialSize: initialSize,
                onData: { [weak surface] bytes in
                    surface?.feed(bytes)
                },
                onReady: { [weak self] in
                    guard let self, let index = self.tabs.firstIndex(where: { $0.id == id }) else { return }
                    self.tabs[index].phase = .active
                    self.tabs[index].surface.view.acceptsShellInput = true
                },
                onFailure: { [weak self] failure in
                    self?.endNativeTerminal(id, phase: .blocked(failure.localizedDescription))
                },
                onEnd: { [weak self] in
                    self?.endNativeTerminal(id, phase: .exited(0, 0))
                }
            )
            surface.onInput = { [weak self, weak connection] bytes in
                self?.auditInteractiveInputBytes(bytes, sourceSessionID: id)
                connection?.send(bytes)
            }
            surface.onSize = { [weak connection] in connection?.resize($0) }
            surface.view.onNotice = { [weak self] in self?.noticeFor(id, $0) }
            let title = WorkbenchLocalization.string("Docker Exec：\(target.name)")
            var tab = SessionTab(id: id, windowID: window, title: title, surface: surface, profile: nil, phase: .starting)
            tab.shellOpened = true
            tab.dockerTarget = target
            tab.nativeConnection = connection
            let pane = destination.pane
            layout[tabsIn: pane].append(id)
            layout[pane] = id
            layout.selectContent(.terminal, in: pane)
            tabs.append(tab)
            windows[window] = layout
            updateNotice(in: window, for: id)
            focusWorkbenchPane(in: window)
            connection.start()
            return
        }

        guard hasRemoteSession(parent), let bridge else { return }
        let opened = bridge.openDocker(parent, container: target.containerID, socket: target.socket.sshWireValue,
                                       interactive: true, size: initialSize)
        guard opened.status == FS_OK else {
            windowNotices[window] = DockerChannelNotice.admission(opened.status, interactive: true)
            return
        }
        let terminal = TerminalConnectorSession(opened.session, bridge: bridge)
        let title = WorkbenchLocalization.string("Docker Exec：\(target.name)")
        addTab(terminal, title: title, in: window, destination: destination, docker: target)
        focusWorkbenchPane(in: window)
    }

    private func addTab(_ terminal: TerminalConnectorSession, title: String, in window: UUID, destination: TabDestination?, route: [ConnectionProfile] = [],
                        replacing: UInt64? = nil, skipSavedPasswordHop: Int? = nil, external: ExternalConnectionProfile? = nil,
                        docker: DockerChannelTarget? = nil) {
        guard var layout = windows[window] else { terminal.close(); return }
        let id = terminal.id
        // A Mosh tab needs an SSH trust route, but its lifetime and capabilities are not those of an SSH shell.
        let profile = external == nil ? route.last : nil
        let surface = TerminalSurface(remoteAddress: external?.address ?? profile?.address)
        surface.onInput = { [weak self] in self?.send($0, to: id) }
        surface.onSize = { [weak terminal] size in terminal?.resize(size) }
        surface.onDirectory = { [weak self] in self?.objectWillChange.send() }
        surface.view.onNotice = { [weak self] message in self?.noticeFor(id, message) }
        var tab = SessionTab(id: id, windowID: window, title: title, surface: surface, profile: profile,
                             phase: route.isEmpty ? .starting : .connecting, route: route, skipSavedPasswordHop: skipSavedPasswordHop)
        tab.externalProfile = external
        tab.dockerTarget = docker
        let previousSelection = layout.selectedID
        let isNewWorkspace: Bool
        if let replacing {
            guard let pane = layout.pane(containing: replacing),
                  let slot = layout[tabsIn: pane].firstIndex(of: replacing),
                  let index = tabs.firstIndex(where: { $0.id == replacing && $0.windowID == window }) else {
                terminal.close()
                return
            }
            let previous = tabs[index]
            isNewWorkspace = previous.restoredEntry != nil
            if let entry = previous.restoredEntry {
                if entry.routeStamp == SavedWorkspace.routeStamp(route) { tab.lastRemoteDirectory = entry.remoteDirectory }
            } else {
                tab.lastRemoteDirectory = previous.lastRemoteDirectory
                tab.previousTerminal = previous.shellOpened ? previous.surface : previous.previousTerminal
                if let preserved = tab.previousTerminal {
                    preserved.view.acceptsShellInput = false
                    preserved.view.onReconnectFromInput = nil
                    preserved.onInput = nil
                    preserved.onSize = nil
                }
            }
            layout[tabsIn: pane][slot] = id
            if layout[pane] == replacing { layout[pane] = id }
            tabs[index] = tab
        } else {
            isNewWorkspace = true
            let pane: SessionPane
            let selectInPane: Bool
            if let destination, destination.pane != .left {
                if let incarnation = destination.incarnation, incarnation == layout.paneID(for: destination.pane) {
                    pane = destination.pane
                    selectInPane = true
                } else {
                    // Do not steal focus if an asynchronous launch outlived its pane.
                    pane = .left
                    selectInPane = layout[.left] == nil
                }
            } else {
                pane = .left
                selectInPane = true
            }
            layout[tabsIn: pane].append(id)
            if selectInPane {
                layout[pane] = id
                if tab.isExternalTerminal { layout.selectContent(.terminal, in: pane) }
            }
            tabs.append(tab)
        }
        terminalSessions[id] = terminal
        windows[window] = layout
        if isNewWorkspace && !tab.isExternalTerminal { rememberWorkspace(profile.map { .ssh($0.id) } ?? .local) }
        if layout.selectedID != previousSelection { updateNotice(in: window, for: layout.selectedID) }
    }

    func openMosh(_ profile: ExternalConnectionProfile, in window: UUID, replacing: UInt64? = nil,
                  skipSavedPasswordHop: Int? = nil) {
        guard controlsEnabled, let layout = windows[window], profile.kind == .mosh else { return }
        guard sshAvailable else {
            windowNotices[window] = WorkbenchLocalization.string("当前构建未启用 Mosh 所需的 SSH 支持。")
            return
        }
        let destination = TabDestination(layout)
        Task { [weak self, store] in
            let route: [ConnectionProfile]
            do { route = try await store.moshConnectionPlan(for: profile) }
            catch {
                guard let self, windows[window] != nil else { return }
                let message = (error as? ProfileValidation)?.message ?? WorkbenchLocalization.string("无法读取跳板配置，未发起连接。")
                if let replacing { noticeFor(replacing, message) } else { windowNotices[window] = message }
                return
            }
            guard let self, controlsEnabled, windows[window] != nil else { return }
            if let replacing {
                guard let previous = tabs.first(where: { $0.id == replacing && !$0.phase.canStop }) else { return }
                // A manual password retry must address the same credential and predecessor chain.
                if skipSavedPasswordHop != nil && previous.route != route {
                    noticeFor(replacing, WorkbenchLocalization.string("Mosh 连接配置已更改或删除，请从连接列表重新打开。"))
                    return
                }
            } else {
                guard !tabs.contains(where: { $0.windowID == window && $0.externalProfile?.id == profile.id && $0.phase.canStop }) else { return }
            }
            guard let bridge = ensureBridge() else { windowNotices[window] = WorkbenchLocalization.string("无法启动终端核心。"); return }
            let initialSize = preferredTerminalSize(in: window, destination: destination, replacing: replacing)
            do {
                let connector = try WorkbenchConnectorCatalog.require(MoshTerminalConnector.self)
                let session = try connector.connect((bridge, route, initialSize), credential: ())
                addTab(session, title: profile.name, in: window, destination: destination, route: route,
                       replacing: replacing, skipSavedPasswordHop: skipSavedPasswordHop, external: profile)
            } catch {
                windowNotices[window] = switch (error as? TerminalAdmissionError)?.status {
                case FS_LIMIT: WorkbenchLocalization.string("会话已达上限，关闭一个标签后重试。")
                case FS_UNAVAILABLE: WorkbenchLocalization.string("此构建未包含内置 Mosh 客户端。")
                default: WorkbenchLocalization.string("无法开始 Mosh 连接。")
                }
            }
        }
    }

    private func retryMosh(_ tab: SessionTab, useSavedPassword: Bool = true) {
        guard let profile = tab.externalProfile, profile.kind == .mosh else { return }
        openMosh(profile, in: tab.windowID, replacing: tab.id, skipSavedPasswordHop: useSavedPassword ? nil : tab.hop)
    }

    func openNativeTerminal(_ profile: ExternalConnectionProfile, in window: UUID, replacing: UInt64? = nil) {
        guard controlsEnabled, windows[window] != nil else { return }
        if profile.kind == .telnet, let sshID = profile.sshProfileID {
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let lease = try await SSHTunnelBroker.shared.acquire(
                        sshProfileID: sshID,
                        remoteHost: profile.host,
                        remotePort: profile.port,
                        label: "Telnet · \(profile.name)"
                    )
                    guard self.controlsEnabled, self.windows[window] != nil else {
                        lease.release()
                        return
                    }
                    self.startNativeTerminalSession(profile, in: window, replacing: replacing,
                                                    tunneledPort: lease.localPort,
                                                    tunnelRelease: { lease.release() })
                } catch {
                    self.windowNotices[window] = error.localizedDescription
                }
            }
            return
        }
        startNativeTerminalSession(profile, in: window, replacing: replacing, tunneledPort: nil, tunnelRelease: nil)
    }

    private func startNativeTerminalSession(_ profile: ExternalConnectionProfile, in window: UUID,
                                            replacing: UInt64?, tunneledPort: UInt16?,
                                            tunnelRelease: (@Sendable () -> Void)?) {
        guard controlsEnabled, var layout = windows[window] else { tunnelRelease?(); return }
        let endpoint: NativeTerminalConnection.Endpoint
        switch profile.kind {
        case .telnet:
            endpoint = .telnet(host: tunneledPort != nil ? "127.0.0.1" : profile.host,
                               port: tunneledPort ?? profile.port)
        case .serial:
            endpoint = .serial(devicePath: profile.device, baudRate: profile.baud,
                               settings: profile.serialSettings ?? SerialSettings())
        case .vnc, .mosh:
            tunnelRelease?()
            return
        }
        let id = allocateAppTabID()
        let surface = TerminalSurface(remoteAddress: profile.kind == .telnet ? profile.address : nil)
        surface.view.acceptsShellInput = false
        final class OnceRelease: @unchecked Sendable {
            private let lock = NSLock()
            private var action: (@Sendable () -> Void)?
            init(_ action: (@Sendable () -> Void)?) { self.action = action }
            func fire() {
                let block = lock.withLock { () -> (@Sendable () -> Void)? in
                    defer { action = nil }
                    return action
                }
                block?()
            }
        }
        let releaseBox = OnceRelease(tunnelRelease)
        let connection = NativeTerminalConnection(endpoint: endpoint, onData: { [weak surface] bytes in
            surface?.feed(bytes)
        }, onReady: { [weak self] in
            guard let self, let index = tabs.firstIndex(where: { $0.id == id }) else { return }
            tabs[index].phase = .active
            tabs[index].surface.view.acceptsShellInput = true
        }, onFailure: { [weak self] failure in
            releaseBox.fire()
            self?.endNativeTerminal(id, phase: .blocked(failure.localizedDescription))
        }, onEnd: { [weak self] in
            releaseBox.fire()
            self?.endNativeTerminal(id, phase: .exited(0, 0))
        })
        surface.onInput = { [weak self, weak connection] bytes in
            self?.auditInteractiveInputBytes(bytes, sourceSessionID: id)
            connection?.send(bytes)
        }
        surface.onSize = { [weak connection] in connection?.resize($0) }
        surface.view.onNotice = { [weak self] in self?.noticeFor(id, $0) }
        var tab = SessionTab(id: id, windowID: window, title: profile.name, surface: surface, profile: nil, phase: .starting)
        tab.shellOpened = true
        tab.externalProfile = profile
        tab.nativeConnection = connection
        if let replacing,
           let pane = layout.pane(containing: replacing),
           let slot = layout[tabsIn: pane].firstIndex(of: replacing),
           let index = tabs.firstIndex(where: { $0.id == replacing && $0.windowID == window }) {
            layout[tabsIn: pane][slot] = id
            if layout[pane] == replacing { layout[pane] = id }
            tabs[index] = tab
        } else {
            let pane = layout.focused
            layout[tabsIn: pane].append(id)
            layout[pane] = id
            layout.selectContent(.terminal, in: pane)
            tabs.append(tab)
        }
        windows[window] = layout
        updateNotice(in: window, for: id)
        connection.start()
    }

    private func endNativeTerminal(_ id: UInt64, phase: LocalPhase) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[index].nativeConnection = nil
        tabs[index].surface.assistant.connectionEnded()
        tabs[index].surface.view.acceptsShellInput = false
        tabs[index].phase = phase
    }

    func reconnect(_ id: UInt64) {
        guard controlsEnabled, let tab = tabs.first(where: { $0.id == id }),
              tab.phase != .closing, tab.phase != .awaitingHostRemoval else { return }
        if tab.isMosh {
            if !tab.phase.canStop { retryMosh(tab) }
            return
        }
        guard tab.profile != nil, !reconnecting.contains(id) else { return }
        if tab.phase.canStop {
            reconnecting.insert(id)
            stop(id)
        } else if releasingLostSessions.contains(id) {
            // The last event is visible but the core still owns the slot until its batch is released.
            reconnecting.insert(id)
        } else {
            openRoute(tab.route, title: tab.title, in: tab.windowID, replacing: id,
                      skipSavedPasswordHop: tab.phase == .savedPasswordRejected ? tab.hop : nil)
        }
    }

    private func reconnectFromInput(_ id: UInt64) {
        guard controlsEnabled, let tab = tabs.first(where: { $0.id == id }), tab.canReconnectFromInput,
              let layout = windows[tab.windowID], layout.pane(showing: id) != nil else { return }
        // Reconnect the slot only: neither the triggering key nor pending input from the old shell is replayed.
        reconnect(id)
    }

    private func reopenReleasedSessions(_ sessions: [UInt64]) {
        for id in sessions {
            releasingLostSessions.remove(id)
            if reconnecting.remove(id) != nil { reconnect(id) }
        }
    }

    func stop(_ id: UInt64) {
        guard controlsEnabled, let index = tabs.firstIndex(where: { $0.id == id }),
              tabs[index].phase.canStop else { return }
        if let native = tabs[index].nativeConnection {
            native.close()
            tabs[index].nativeConnection = nil
            tabs[index].surface.assistant.connectionEnded()
            tabs[index].surface.view.acceptsShellInput = false
            tabs[index].phase = .cancelled
            return
        }
        terminalSessions[id]?.close()
        end(index, phase: .closing)
    }

    func beginShutdown(_ completion: @escaping () -> Void) -> Bool {
        for logs in Array(dockerLogWindows.values) { logs.window?.close() }
        for tab in tabs {
            tab.surface.assistant.connectionEnded()
            tab.nativeConnection?.close()
        }
        guard let bridge else { return false }
        if afterShutdown != nil { return true }
        controlsEnabled = false
        afterShutdown = completion
        pendingPasswords.removeAll()
        for index in tabs.indices {
            clearTools(tabs[index].id)
            tabs[index].challenge = nil
            tabs[index].surface.view.acceptsShellInput = false
            tabs[index].surface.view.onReconnectFromInput = nil
        }
        for terminal in terminalSessions.values { terminal.markEnded() }
        terminalSessions.removeAll()
        bridge.shutdown()
        return true
    }

    /// Single explicit operation against the exact live IDs approved by the user.
    /// Do not queue: delayed input could land at a different shell prompt.
    func dispatchTerminalText(_ text: String, to ids: Set<UInt64>, in window: UUID, submit: Bool) -> Int {
        guard controlsEnabled, TerminalCommandText.acceptsMultiline(text) else { return 0 }
        var accepted = 0
        var acceptedTabs: [SessionTab] = []
        for tab in tabs where tab.windowID == window && ids.contains(tab.id) {
            guard tab.phase.allowsInput, tab.shellOpened, tab.supportsCommandInsertion, !submit || tab.profile != nil,
                  pending[tab.id] == nil, let terminal = terminalSessions[tab.id],
                  let bytes = tab.surface.commandBytes(text, submit: submit),
                  (try? terminal.performOperation(.init(bytes: bytes))) == FS_OK else { continue }
            accepted += 1
            acceptedTabs.append(tab)
        }
        if submit && !acceptedTabs.isEmpty {
            let source: TerminalCommandAuditEvent.Source = (ids.count > 1 || acceptedTabs.count > 1)
                ? .multiHostBroadcast
                : .humanInteractive
            let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            for tab in acceptedTabs {
                let ctx = makeAuditContext(for: tab)
                for cmdLine in lines {
                    Task {
                        await TerminalCommandAudit.shared.recordUserOrBroadcastCommand(
                            rawCommand: cmdLine,
                            source: source,
                            context: ctx
                        )
                    }
                }
            }
        }
        return accepted
    }

    func isLiveBroadcasting(_ sessionID: UInt64, in windowID: UUID) -> Bool {
        guard let set = liveBroadcastTargets[windowID], set.count >= 2 else { return false }
        return set.contains(sessionID)
    }

    func liveBroadcastHasProdTarget(in windowID: UUID, groups: [ConnectionGroup]) -> Bool {
        guard let set = liveBroadcastTargets[windowID], set.count >= 2 else { return false }
        return tabs.contains { tab in
            guard tab.windowID == windowID, set.contains(tab.id), let profile = tab.profile else { return false }
            return EnvironmentContextStore.shared.effectiveTier(connectionID: profile.id, groupID: profile.groupID, groups: groups) == .prod
        }
    }

    func setLiveBroadcastTargets(_ targets: Set<UInt64>, in windowID: UUID) {
        let valid = Set(tabs.filter { $0.windowID == windowID && $0.phase.allowsInput && $0.shellOpened }.map(\.id))
        let filtered = targets.intersection(valid)
        if filtered.count < 2 {
            liveBroadcastTargets.removeValue(forKey: windowID)
        } else {
            liveBroadcastTargets[windowID] = filtered
        }
    }

    func sendUserText(_ text: String, to id: UInt64) {
        send(Array(text.utf8), to: id)
    }

    private func send(_ bytes: [UInt8], to id: UInt64) {
        auditInteractiveInputBytes(bytes, sourceSessionID: id)
        sendSingle(bytes, to: id)
        if let sourceTab = tabs.first(where: { $0.id == id }),
           let broadcastSet = liveBroadcastTargets[sourceTab.windowID],
           broadcastSet.count >= 2, broadcastSet.contains(id) {
            for peerID in broadcastSet where peerID != id {
                sendSingle(bytes, to: peerID)
            }
        }
    }

    private func auditInteractiveInputBytes(_ bytes: [UInt8], sourceSessionID: UInt64) {
        guard controlsEnabled,
              !bytes.isEmpty,
              let sourceTab = tabs.first(where: { $0.id == sourceSessionID }),
              sourceTab.phase.allowsInput else { return }

        let submittedCommands = sourceTab.surface.captureSubmittedCommands(from: bytes)
        guard !submittedCommands.isEmpty else { return }

        if let broadcastSet = liveBroadcastTargets[sourceTab.windowID],
           broadcastSet.count >= 2,
           broadcastSet.contains(sourceSessionID) {
            let targetTabs = tabs.filter {
                $0.windowID == sourceTab.windowID && broadcastSet.contains($0.id) && $0.phase.allowsInput
            }
            for tab in targetTabs {
                let ctx = makeAuditContext(for: tab)
                for cmd in submittedCommands {
                    Task {
                        await TerminalCommandAudit.shared.recordUserOrBroadcastCommand(
                            rawCommand: cmd,
                            source: .multiHostBroadcast,
                            context: ctx
                        )
                    }
                }
            }
        } else {
            let ctx = makeAuditContext(for: sourceTab)
            for cmd in submittedCommands {
                Task {
                    await TerminalCommandAudit.shared.recordUserOrBroadcastCommand(
                        rawCommand: cmd,
                        source: .humanInteractive,
                        context: ctx
                    )
                }
            }
        }
    }

    private func makeAuditContext(for tab: SessionTab) -> TerminalCommandAuditContext {
        if let profile = tab.profile {
            let cwd = tab.surface.currentRemoteDirectory ?? tab.lastRemoteDirectory
            return TerminalCommandAuditContext(
                sessionID: tab.id,
                transport: tab.isMosh ? "mosh" : "ssh",
                platform: "posix",
                host: profile.host,
                port: Int(profile.port),
                user: profile.user,
                isRoot: profile.user == "root",
                workingDirectory: cwd,
                workingDirectorySource: tab.surface.currentRemoteDirectory != nil ? "probe_or_osc7" : "unknown"
            )
        }
        if let docker = tab.dockerTarget {
            return TerminalCommandAuditContext(
                sessionID: tab.id,
                transport: docker.socket.isLocal ? "docker_local" : "docker_ssh",
                platform: "linux",
                host: "\(docker.host)/\(docker.name)",
                port: nil,
                user: nil,
                isRoot: nil,
                workingDirectory: nil,
                workingDirectorySource: "container"
            )
        }
        if let ext = tab.externalProfile {
            return TerminalCommandAuditContext(
                sessionID: tab.id,
                transport: ext.kind.rawValue,
                platform: "external",
                host: ext.host.isEmpty ? ext.device : ext.host,
                port: ext.port > 0 ? Int(ext.port) : nil,
                user: nil,
                isRoot: nil,
                workingDirectory: nil,
                workingDirectorySource: "none"
            )
        }
        let localCwd = tab.surface.currentRemoteDirectory
        return TerminalCommandAuditContext(
            sessionID: tab.id,
            transport: "local_pty",
            platform: "macos",
            host: "localhost",
            port: nil,
            user: NSUserName(),
            isRoot: geteuid() == 0,
            workingDirectory: localCwd,
            workingDirectorySource: localCwd != nil ? "osc7" : "local"
        )
    }

    private func sendSingle(_ bytes: [UInt8], to id: UInt64) {
        guard controlsEnabled, !bytes.isEmpty, let terminal = terminalSessions[id],
              tabs.first(where: { $0.id == id })?.phase.allowsInput == true else { return }
        if let existing = pending[id] {
            guard existing.count + bytes.count <= inputLimit else {
                noticeFor(id, WorkbenchLocalization.string("输入积压：额外输入未发送。"))
                return
            }
            pending[id] = existing + bytes
            return
        }
        guard bytes.count <= inputLimit else { noticeFor(id, WorkbenchLocalization.string("输入过长，未发送。")); return }
        switch (try? terminal.performOperation(.init(bytes: bytes))) ?? FS_CLOSED {
        case FS_OK:
            noticeFor(id, nil)
            if bytes.contains(0x0d) || bytes.contains(0x0a) {
                schedulePostEnterCwdProbe(for: id)
            }
        case FS_WOULD_BLOCK:
            pending[id] = bytes
            noticeFor(id, WorkbenchLocalization.string("终端暂不可写，已暂存这段输入。"))
        default: noticeFor(id, WorkbenchLocalization.string("终端不再接收输入，本次输入未发送。"))
        }
    }

    private func schedulePostEnterCwdProbe(for sessionID: UInt64) {
        guard let tab = tabs.first(where: { $0.id == sessionID }),
              tab.profile != nil, tab.phase == .active, tab.shellOpened,
              !tab.surface.isAlternateBuffer else { return }
        Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(320)) } catch { return }
            guard let self,
                  self.hasRemoteSession(sessionID),
                  let currentTab = self.tabs.first(where: { $0.id == sessionID }),
                  !currentTab.surface.isAlternateBuffer else { return }
            guard let bytes = try? await self.sshTool(sessionID, operation: Int32(FS_SSH_CWD_PROBE)) else { return }
            let text = String(decoding: bytes, as: UTF8.self)
            guard text.hasPrefix("fastshell-cwd-v1\n") else { return }
            let path = text.dropFirst("fastshell-cwd-v1\n".count)
                .split(separator: "\n", maxSplits: 1)
                .first
                .map(String.init) ?? ""
            if path.hasPrefix("/") {
                currentTab.surface.reportProbedDirectory(path)
            }
        }
    }

    private func retry(_ id: UInt64) {
        guard let terminal = terminalSessions[id], let bytes = pending[id], controlsEnabled else { return }
        let result = (try? terminal.performOperation(.init(bytes: bytes))) ?? FS_CLOSED
        guard result != FS_WOULD_BLOCK else { return }
        pending.removeValue(forKey: id)
        noticeFor(id, result == FS_OK ? nil : WorkbenchLocalization.string("未发送的输入已丢弃。"))
    }

    private func receive(_ events: [CoreEvent]) {
        guard controlsEnabled else { return }
        for event in events {
            if let logs = dockerLogWindows[event.session] {
                logs.receive(event)
                continue
            }
            guard let index = tabs.firstIndex(where: { $0.id == event.session }) else { continue }
            let surface = tabs[index].surface
            if tabs[index].phase == .awaitingHostRemoval { continue }
            if case .blocked = tabs[index].phase { continue }
            if case .privateKeyFailed = tabs[index].phase { continue }
            if tabs[index].phase == .closing && event.kind != FS_EVENT_CANCELLED
                && event.kind != FS_EVENT_EXITED && event.kind != FS_EVENT_FAILED { continue }
            switch event.kind {
            case FS_EVENT_STARTED:
                let tab = tabs[index]
                let required: LocalPhase = tab.route.isEmpty ? .starting : .authenticating
                guard tab.phase == required, tab.challenge == nil,
                      tab.route.isEmpty || (tab.submittedHop == tab.route.indices.last && tab.hopKeys.count == tab.route.count) else {
                    block(index, WorkbenchLocalization.string("会话未完成准备，连接已阻止。"))
                    continue
                }
                terminalSessions[event.session]?.markStarted()
                tabs[index].phase = .active
                tabs[index].shellOpened = true
                surface.view.acceptsShellInput = true
                persistSuccessfulPassword(for: event.session)
                if let connectedProfile = tabs[index].profile {
                    startAutoForwardPresets(for: event.session, profileID: connectedProfile.id)
                    schedulePostEnterCwdProbe(for: event.session)
                }
            case FS_EVENT_SSH_CHALLENGE: receiveChallenge(event, index: index)
            case FS_EVENT_SSH_TOOL_RESULT: finishTool(event)
            case FS_EVENT_SSH_TOOL_PROGRESS: reportToolProgress(event)
            case FS_EVENT_OUTPUT:
                if tabs[index].shellOpened { surface.feed(event.bytes) }
            case FS_EVENT_INPUT_READY: retry(event.session)
            case FS_EVENT_EXITED: end(index, phase: .exited(event.value, event.signal))
            case FS_EVENT_CANCELLED: end(index, phase: .cancelled)
            case FS_EVENT_FAILED:
                let tab = tabs[index]
                let savedPasswordRejected = event.value == FS_FAILURE_SSH_AUTH_REJECTED
                    && tab.phase == .authenticating && tab.usedSavedPassword
                if tab.phase == .authenticating, tab.submittedHop == tab.hop,
                   tab.route.indices.contains(tab.hop), tab.route[tab.hop].authentication == .key,
                   let reason = self.privateKeyFailure(event.value) {
                    end(index, phase: .privateKeyFailed(reason))
                } else {
                    end(index, phase: savedPasswordRejected ? .savedPasswordRejected : .failed(event.value))
                }
            default: break
            }
        }
    }

    private func privateKeyFailure(_ status: Int32) -> String? {
        switch status {
        case FS_FAILURE_SSH_AUTH_REJECTED: WorkbenchLocalization.string("服务器未接受此私钥对应的公钥，请核对用户名和服务器授权。")
        case FS_FAILURE_SSH_KEY_INVALID, FS_FAILURE_SSH_KEY_UNSUPPORTED: WorkbenchLocalization.string("私钥格式无效或不受支持，请重新选择文件。")
        case FS_FAILURE_SSH_KEY_PASSPHRASE_REQUIRED, FS_FAILURE_SSH_KEY_DECRYPT_FAILED: WorkbenchLocalization.string("无法解锁私钥，请重新选择文件并核对口令。")
        default: nil
        }
    }

    private func diagnose(_ tab: SessionTab, ending phase: LocalPhase) -> SSHFailureDetails? {
        guard !tab.route.isEmpty else { return nil }
        var hop = tab.hop
        let stage: String
        switch phase {
        case .blocked, .failed(FS_FAILURE_SSH_HOST_CHANGED), .failed(FS_FAILURE_SSH_HOST_REJECTED): stage = WorkbenchLocalization.string("核对主机")
        case .privateKeyFailed, .savedPasswordRejected, .failed(FS_FAILURE_SSH_AUTH_REJECTED),
             .failed(FS_FAILURE_SSH_AGENT_UNAVAILABLE): stage = WorkbenchLocalization.string("身份认证")
        case .failed(FS_FAILURE_SSH_SHELL_REJECTED): stage = WorkbenchLocalization.string("打开远端终端")
        case .failed(FS_FAILURE_SSH_CONNECT), .failed(FS_FAILURE_SSH_ALGORITHM):
            stage = WorkbenchLocalization.string("建立 SSH 通道")
            if let submitted = tab.submittedHop, tab.route.indices.contains(submitted + 1) { hop = submitted + 1 }
        case .failed(FS_FAILURE_SSH_PROMPT_EXPIRED):
            switch tab.phase {
            case .awaitingPassword, .awaitingKeyboard, .awaitingAgent, .authenticating: stage = WorkbenchLocalization.string("等待认证")
            default: stage = WorkbenchLocalization.string("等待确认")
            }
        case .failed:
            if tab.shellOpened || phase == .failed(FS_FAILURE_SSH_LOST) {
                return SSHFailureDetails(hop: WorkbenchLocalization.string("连接链路（具体跳点未知）"),
                                         stage: tab.shellOpened ? WorkbenchLocalization.string("已连接会话")
                                             : WorkbenchLocalization.string("准备会话"), reason: phase.caption)
            }
            stage = WorkbenchLocalization.string("准备会话")
        default: return nil
        }
        guard tab.route.indices.contains(hop) else { return nil }
        let label = hop == tab.route.count - 1 ? WorkbenchLocalization.string("最终主机") : WorkbenchLocalization.string("跳板 \(hop + 1)")
        return SSHFailureDetails(hop: "\(label) · \(tab.route[hop].name)", stage: stage, reason: phase.caption)
    }

    func end(_ index: Int, phase: LocalPhase) {
        let tab = tabs[index]
        tab.surface.assistant.connectionEnded()
        let id = tab.id
        terminalSessions.removeValue(forKey: id)?.markEnded()
        let reconnectOnInput = tab.phase == .active && tab.profile != nil && phase == .failed(FS_FAILURE_SSH_LOST)
        if reconnectOnInput { releasingLostSessions.insert(id) }
        tabs[index].failure = diagnose(tab, ending: phase)
        tabs[index].canReconnectFromInput = reconnectOnInput
        tab.surface.view.acceptsShellInput = false
        if reconnectOnInput {
            tab.surface.view.onReconnectFromInput = { [weak self] in self?.reconnectFromInput(id) }
            if TerminalSettingsStore.shared.current.autoReconnectSSH {
                tab.surface.injectLocalVisualBookmark(WorkbenchLocalization.string("SSH 连接意外中断，正在自动原位重连…"))
                Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
                    guard let self,
                          let current = self.tabs.first(where: { $0.id == id }),
                          current.canReconnectFromInput else { return }
                    self.reconnect(id)
                }
            }
        } else {
            tab.surface.view.onReconnectFromInput = nil
        }
        tabs[index].challenge = nil
        tabs[index].phase = phase
        if var bset = liveBroadcastTargets[tab.windowID] {
            bset.remove(id)
            if bset.count < 2 { liveBroadcastTargets.removeValue(forKey: tab.windowID) }
            else { liveBroadcastTargets[tab.windowID] = bset }
        }
        clearTools(id)
        pendingPasswords.removeValue(forKey: id)
        if pending.removeValue(forKey: id) != nil { noticeFor(id, WorkbenchLocalization.string("会话结束，未发送的输入已丢弃。")) }
    }

    private func didStop(_ status: Int32) {
        bridge = nil
        if let done = afterShutdown {
            afterShutdown = nil
            done()
        } else {
            controlsEnabled = false
            for logs in dockerLogWindows.values { logs.engineStopped() }
            for i in tabs.indices where tabs[i].phase.canStop { end(i, phase: .failed(FS_FAILURE_INTERNAL)) }
            engineNotice = WorkbenchLocalization.string("终端核心已停止（\(status)）。请重新打开 FastShell。")
        }
    }

    private func startAutoForwardPresets(for session: UInt64, profileID: UUID) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let presets = try? await store.forwardPresets(for: profileID) else { return }
            let autoPresets = presets.filter(\.autoStart)
            guard !autoPresets.isEmpty, hasRemoteSession(session) else { return }
            let existing = liveForwards[session] ?? []
            for preset in autoPresets {
                let alreadyRunning = existing.contains {
                    $0.mode == .local && $0.remoteHost == preset.host && $0.remotePort == preset.remotePort
                        && (preset.localPort == 0 || $0.localPort == preset.localPort)
                }
                guard !alreadyRunning else { continue }
                _ = try? startForward(session, ipv6: preset.ipv6, localPort: preset.localPort,
                                      remoteHost: preset.host, remotePort: preset.remotePort,
                                      label: preset.name, mode: .local)
            }
        }
    }
}
