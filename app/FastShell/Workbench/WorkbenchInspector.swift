import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkbenchUI

extension WorkbenchView {
    func setInspector(_ open: Bool) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { inspectorOpen = open }
    }

    func setTerminalInspector(tools: Bool? = nil, sftp: Bool? = nil) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            if let tools { terminalToolsEnabled = tools }
            if let sftp { terminalSFTPEnabled = sftp }
            if tools == true || sftp == true { inspectorOpen = true }
        }
    }

    private var currentDockerOwnerID: UInt64? {
        let remote = selected.flatMap { $0.phase == .active ? $0.profile : nil }
        let remoteID = remote == nil ? nil : selectedID
        let localDockerOwnerID: UInt64? = (remote == nil && selected?.phase == .active && selected?.isExternalTerminal == false)
            ? selectedID
            : nil
        return remoteID ?? localDockerOwnerID
    }

    private var isShowingDedicatedToolTab: Bool {
        guard terminalToolsEnabled else { return false }
        if forwarding { return true }
        guard let owner = currentDockerOwnerID, dockerInspectorSession == owner else { return false }
        return panels.docker(for: owner).socket != nil
    }

    var terminalInspectorMenu: some View {
        WorkbenchMenuButton(label: localized("右栏布局"), items: {
            let dedicatedToolTab = isShowingDedicatedToolTab
            return [WorkbenchPopupItem(localized("连接工具"), icon: "info.circle", checked: terminalToolsEnabled) {
                setTerminalInspector(tools: !terminalToolsEnabled)
            }, WorkbenchPopupItem(localized("SFTP 文件区"), icon: "folder", checked: terminalSFTPEnabled && !dedicatedToolTab) {
                if dedicatedToolTab {
                    forwarding = false
                    dockerInspectorSession = nil
                    setTerminalInspector(sftp: true)
                } else {
                    setTerminalInspector(sftp: !terminalSFTPEnabled)
                }
            }, WorkbenchPopupItem(localized("恢复默认布局"), icon: "arrow.counterclockwise", separator: true) {
                forwarding = false
                dockerInspectorSession = nil
                setTerminalInspector(tools: true, sftp: true)
            }]
        }) {
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                .frame(width: 19, height: 27)
        }
        .buttonStyle(WorkbenchButton(ink: muted))
    }
    var canToggleInspector: Bool {
        activePage.isDatabase || activePage.isVectorDB ||
            (activePage == .terminal && (terminalToolsEnabled || terminalSFTPEnabled))
    }

    var showsInspector: Bool { inspectorOpen && canToggleInspector }
    private var showsTerminalTools: Bool { activePage == .terminal && inspectorOpen && terminalToolsEnabled }
    private var showsTerminalSFTP: Bool { activePage == .terminal && inspectorOpen && terminalSFTPEnabled }

    @ViewBuilder var workInspector: some View {
        switch activePage {
        case let .database(id):
            if let session = connections.databases[id] {
                JDBCObjectInspector(session: session).id(ObjectIdentifier(session))
            }
        case let .vectorDB(id):
            if let session = connections.vectors[id] {
                VectorDBInspector(session: session).id(ObjectIdentifier(session))
            }
        case .terminal: inspector
        default: EmptyView()
        }
    }
    var inspector: some View {
        GeometryReader { proxy in
            let remote = selected.flatMap { $0.phase == .active ? $0.profile : nil }
            let remoteID = remote == nil ? nil : selectedID
            let localDockerOwnerID: UInt64? = (remote == nil && selected?.phase == .active && selected?.isExternalTerminal == false)
                ? selectedID
                : nil
            let dockerOwnerID = remoteID ?? localDockerOwnerID
            let docker = terminalToolsEnabled ? dockerOwnerID.map { panels.docker(for: $0) } : nil
            let showsDocker = dockerOwnerID != nil && dockerInspectorSession == dockerOwnerID && docker?.socket != nil
            let showsDetails = !forwarding && !showsDocker
            let showsSFTPSplit = terminalSFTPEnabled && (!terminalToolsEnabled || showsDetails)
            let activeSFTP = showsTerminalSFTP && (!terminalToolsEnabled || showsDetails)
            let fraction: CGFloat = remote == nil ? 0.50 : 0.64
            let detailsLimit: CGFloat = remote == nil ? 475 : 540
            let detailsHeight = min(proxy.size.height - 126, min(detailsLimit, proxy.size.height * fraction))
            VStack(spacing: 0) {
                if terminalToolsEnabled {
                    terminalTools(remote: remote, remoteID: remoteID, dockerOwnerID: dockerOwnerID, docker: docker,
                                  showsDocker: showsDocker,
                                  compactTabs: docker?.socket != nil && proxy.size.width < 284)
                        .frame(height: showsSFTPSplit ? max(100, detailsHeight) : nil)
                }
                if terminalToolsEnabled && showsSFTPSplit { rule }
                // Keep this view in the same slot so resizing or switching tools tabs doesn't reset the browser UI.
                terminalFiles(remote: remote, remoteID: remoteID, visible: activeSFTP)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .frame(height: showsSFTPSplit ? nil : 0, alignment: .top)
                    .clipped().allowsHitTesting(activeSFTP).accessibilityHidden(!activeSFTP)
            }
            .task(id: showsTerminalTools ? dockerOwnerID : nil) {
                if showsTerminalTools, let dockerOwnerID, let docker {
                    docker.detect(model: model, session: dockerOwnerID)
                }
            }
        }
        .font(.system(size: 11)).background(surface)
        .accessibilityElement(children: .contain).accessibilityLabel("终端右栏")
    }

    private func terminalTools(remote: ConnectionProfile?, remoteID: UInt64?, dockerOwnerID: UInt64?,
                               docker: DockerInspectorSession?, showsDocker: Bool, compactTabs: Bool) -> some View {
        let showsDetails = !forwarding && !showsDocker
        return VStack(spacing: 0) {
            HStack(spacing: 4) {
                inspectorTab(localized("连接详情"), symbol: "info.circle", selected: showsDetails, compact: compactTabs) {
                    forwarding = false; dockerInspectorSession = nil
                }
                inspectorTab(localized("端口转发"), symbol: "arrow.left.arrow.right", selected: forwarding, compact: compactTabs) {
                    forwarding = true; dockerInspectorSession = nil
                }
                if let dockerOwnerID, docker?.socket != nil {
                    inspectorTab(localized("Docker 容器"), symbol: "shippingbox", selected: showsDocker) {
                        forwarding = false; dockerInspectorSession = dockerOwnerID
                    }
                }
                Spacer(minLength: 0)
                iconButton("xmark", localized("隐藏连接工具"), size: 24) { setTerminalInspector(tools: false) }
            }.padding(.horizontal, 7).frame(height: 35)
            rule
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if showsDocker, let docker, let session = dockerOwnerID {
                        let hostTitle = remote?.name ?? localized("此 Mac")
                        let isLocalDocker = docker.socket?.isLocal == true
                        DockerInspector(
                            model: model,
                            session: session,
                            windowID: windowID,
                            host: hostTitle,
                            docker: docker,
                            isCurrent: {
                                showsTerminalTools
                                    && dockerInspectorSession == session
                                    && model.selected(in: windowID)?.id == session
                                    && (isLocalDocker ? model.hasLocalShellSession(session) : model.hasRemoteSession(session))
                            },
                            locate: { file in
                                if isLocalDocker {
                                    let fileURL = URL(fileURLWithPath: file.path)
                                    if FileManager.default.fileExists(atPath: fileURL.path) {
                                        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                                    }
                                } else {
                                    guard model.selected(in: windowID)?.id == session, model.hasRemoteSession(session) else { return }
                                    forwarding = false
                                    dockerInspectorSession = nil
                                    setTerminalInspector(sftp: true)
                                    panels.files(for: session).locateComposeFile(file)
                                }
                            }
                        ).id(session)
                    } else if forwarding {
                        if let tab = selected, let profile = tab.profile {
                            ForwardingPanel(model: model, session: tab.id, profile: profile, visible: showsTerminalTools && forwarding)
                                .id(tab.id)
                        } else {
                            Text("端口转发只用于 SSH 会话。").foregroundStyle(muted)
                        }
                    } else if let profile = previewedProfile {
                        SavedProfileDetails(profile: profile, groupName: groupName(for: .ssh(profile)),
                                            visible: showsTerminalTools && showsDetails, credentialVersion: model.passwordChange,
                                            canConnect: model.sshAvailable && model.controlsEnabled && !busy,
                                            plan: { try await store.connectionPlan(for: profile) },
                                            checkPassword: {
                                                let via = try await Array(store.connectionPlan(for: profile).dropLast())
                                                return try await store.containsPassword(for: profile, via: via)
                                            }, readPassword: {
                                                let via = try await Array(store.connectionPlan(for: profile).dropLast())
                                                return try await store.readPassword(for: profile, via: via)
                                            },
                                            connect: { connect(profile) },
                                            edit: { draft = ProfileDraft(profile) },
                                            forget: { forgetCandidate = profile })
                            .id(profile.id)
                    } else if let tab = selected {
                        sessionDetails(tab)
                    } else {
                        Text("连接后在这里查看主机与会话。").foregroundStyle(muted)
                    }
                    if showsDetails, let remote, let session = remoteID {
                        rule.padding(.vertical, 4)
                        ServerResourcesPanel(model: model, session: session, hostName: remote.name,
                                             visible: showsTerminalTools && showsDetails, sampler: panels.sampler(for: session))
                            .id(session)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(11)
            }
        }
    }

    @ViewBuilder private func terminalFiles(remote: ConnectionProfile?, remoteID: UInt64?, visible: Bool) -> some View {
        if let remote, let session = remoteID {
            RemoteFilesPanel(model: model, session: session, hostName: remote.name, profileID: remote.id,
                             visible: visible, browser: panels.files(for: session),
                             terminalReport: selected?.surface.directoryReport,
                             terminalDirectory: {
                                 guard let tab = model.selected(in: windowID), tab.id == session else { return nil }
                                 return tab.surface.directoryHint(for: remote.user)
                             }, trackTerminalPrompt: { enabled in
                                 selected?.surface.trackPromptDirectory(for: enabled ? remote.user : nil)
                             })
                .id(session)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                Text("SFTP").font(.system(size: 12, weight: .semibold)).padding(.horizontal, 9).frame(height: 35)
                rule
                Text("连接 SSH 后可浏览远端文件。").foregroundStyle(muted).padding(10)
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder private func sessionDetails(_ tab: SessionTab) -> some View {
        let hop = inspectedHop.flatMap { $0.session == tab.id && tab.route.indices.contains($0.index) ? $0.index : nil }
            ?? tab.route.indices.last
        let endpoint = hop.map { tab.route[$0] }
        HStack(spacing: 7) {
            if tab.dockerTarget != nil { DockerActionIcon(kind: .exec).foregroundStyle(DockerUI.ink) }
            else { ServerIconBadge(preset: endpoint?.icon) }
            Text(endpoint?.name ?? tab.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
            Spacer(minLength: 0)
            if tab.profile != nil, tab.phase == .active || !tab.phase.canStop && tab.phase != .closing {
                iconButton("arrow.clockwise", localized("重新连接"), size: 24) {
                    if tab.phase == .active { reconnectCandidate = tab.id }
                    else { model.reconnect(tab.id) }
                }.disabled(!model.controlsEnabled)
            }
            if tab.phase.canStop {
                iconButton("stop.circle", tab.profile == nil ? localized("结束 Shell") : (tab.shellOpened ? localized("断开连接") : localized("取消连接")), size: 24) {
                    model.stop(tab.id)
                }.disabled(!model.controlsEnabled)
            }
        }
        let location = tab.dockerTarget.map { "\($0.host) / \($0.shortID)" } ?? endpoint?.address
            ?? (tab.restoredEntry?.profileID == nil ? localized("此 Mac") : localized("已保存的连接"))
        Text(verbatim: location).font(.system(size: 11, design: .monospaced)).foregroundStyle(muted)
            .lineLimit(1).truncationMode(.middle).help(location)
        rule.padding(.vertical, 3)
        VStack(alignment: .leading, spacing: 7) {
            if let hop {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    inspectorField(localized("角色")) { Text(hop == tab.route.count - 1 ? localized("最终主机") : localized("跳板 \(hop + 1)")) }
                    inspectorField(localized("主机信任")) {
                        if hop == tab.hop && tab.rejectedKey != nil { Text("密钥不符") }
                        else if tab.hopKeys[hop] != nil { Label("已核对", systemImage: "checkmark").foregroundStyle(good) }
                        else { Text("尚未核对") }
                    }
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                inspectorField(localized("会话")) { Text(tab.phase.caption) }
                inspectorField(localized("编码")) { Text("UTF-8").monospaced() }
            }
            if let failure = tab.failure {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "\(failure.stage) · \(failure.hop)").foregroundStyle(PanelPalette.warning)
                    Text(verbatim: failure.reason).foregroundStyle(muted)
                    if tab.shellOpened { Text("终端中的输出仍可查看。").foregroundStyle(muted) }
                }.fixedSize(horizontal: false, vertical: true)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    sessionActionButtons(tab)
                }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        if tab.previousTerminal != nil {
                            WorkbenchAction("上次输出", compact: true) { previousOutput = tab }
                        }
                        if tab.profile != nil, tab.phase == .active {
                            WorkbenchAction("部署公钥 / 密钥库…", compact: true) {
                                keyVaultDeploySessionID = tab.id
                                showingKeyVault = true
                            }
                        }
                    }
                    if tab.profile != nil, tab.phase == .active {
                        WorkbenchAction("复制 tmux 附着命令", compact: true) {
                            copyTmuxAttachCommand()
                        }.help("粘贴到远端 Shell 后可附着已有 tmux 会话。FastShell 不会代你执行。")
                    }
                }
            }
        }
    }

    @ViewBuilder private func sessionActionButtons(_ tab: SessionTab) -> some View {
        if tab.previousTerminal != nil {
            WorkbenchAction("上次输出", compact: true) { previousOutput = tab }
        }
        if tab.profile != nil, tab.phase == .active {
            WorkbenchAction("部署公钥 / 密钥库…", compact: true) {
                keyVaultDeploySessionID = tab.id
                showingKeyVault = true
            }
            WorkbenchAction("复制 tmux 附着命令", compact: true) {
                copyTmuxAttachCommand()
            }.help("粘贴到远端 Shell 后可附着已有 tmux 会话。FastShell 不会代你执行。")
        }
    }

    private func copyTmuxAttachCommand() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setString("tmux attach-session", forType: .string) {
            toasts.show(.copied(localized("已复制 tmux 附着命令")))
        }
    }

    private func inspectorField<Content: View>(_ label: String, @ViewBuilder value: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(label).foregroundStyle(muted).fixedSize()
            value().lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func inspectorTab(_ title: String, symbol: String, selected: Bool, compact: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if compact { Image(systemName: symbol).frame(minWidth: 14) }
                else { Label(title, systemImage: symbol) }
            }.font(.system(size: 11)).lineLimit(1).padding(.horizontal, 7).frame(height: 25)
        }
        .buttonStyle(WorkbenchButton(ink: selected ? PanelPalette.copperInk : muted,
                                     fill: selected ? PanelPalette.copperFill : .clear))
        .help(title).accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SavedProfileDetails: View {
    @Environment(\.workbenchToast) private var toasts
    let profile: ConnectionProfile
    let groupName: String
    let visible: Bool
    let credentialVersion: UUID
    let canConnect: Bool
    let plan: () async throws -> [ConnectionProfile]
    let checkPassword: () async throws -> Bool
    let readPassword: () async throws -> String?
    let connect: () -> Void
    let edit: () -> Void
    let forget: () -> Void
    @Environment(\.locale) private var locale
    @State private var passwordStatus: Bool?
    @State private var routeLabel: String?
    @State private var passwordMessage: String?
    @State private var revealedPassword: String?
    @State private var revealRequest: UUID?
    @State private var copyRequest: UUID?

    private struct CredentialIdentity: Equatable {
        let profile: ConnectionProfile
        let version: UUID
    }

    private var credentialIdentity: CredentialIdentity { .init(profile: profile, version: credentialVersion) }
    private let muted = PanelPalette.muted

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label { Text(profile.name) } icon: { ServerIconBadge(preset: profile.icon) }
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(PanelPalette.ink)
            Text("已保存的连接配置").foregroundStyle(PanelPalette.muted)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                field(WorkbenchLocalization.string("分组"), groupName)
                field(WorkbenchLocalization.string("主机"), profile.host, monospaced: true)
                field(WorkbenchLocalization.string("端口"), String(profile.port), monospaced: true)
                field(WorkbenchLocalization.string("用户名"), profile.user, monospaced: true)
                field(WorkbenchLocalization.string("认证方式", locale: locale),
                      WorkbenchLocalization.string(profile.authentication.title, locale: locale))
                if let routeLabel { field(WorkbenchLocalization.string("路线"), routeLabel) }
            }
            if profile.authentication == .password {
                credentialRow
            }
            HStack(spacing: 6) {
                WorkbenchAction("连接", primary: true, action: connect).disabled(!canConnect)
                WorkbenchAction("编辑", action: edit)
                if passwordStatus == true {
                    WorkbenchAction("移除密码", action: forget).help("移除此连接已保存的密码")
                }
            }
        }
        .onChange(of: credentialIdentity) { _, _ in resetCredential() }
        .onChange(of: visible) { _, visible in if !visible { hideSecret() } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in hideSecret() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in hideSecret() }
        .onDisappear { resetCredential() }
        .task(id: credentialIdentity) { await refreshPasswordStatus() }
        .task(id: revealRequest) { if let revealRequest { await revealPassword(revealRequest) } }
        .task(id: copyRequest) { if let copyRequest { await copyPassword(copyRequest) } }
    }

    private var credentialRow: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("密码").foregroundStyle(muted)
            if passwordStatus == true {
                HStack(spacing: 5) {
                    if let revealedPassword {
                        ScrollView(.horizontal) {
                            Text(verbatim: revealedPassword).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        }.scrollIndicators(.hidden).privacySensitive()
                    } else {
                        Text("••••••••").frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityLabel("已隐藏的密码")
                    }
                    credentialButton(revealRequest == nil ? "eye" : "eye.slash",
                                     revealRequest == nil ? WorkbenchLocalization.string("显示密码") : WorkbenchLocalization.string("隐藏密码")) {
                        passwordMessage = nil
                        if revealRequest == nil { revealRequest = UUID() }
                        else { hideSecret() }
                    }
                    credentialButton("doc.on.doc", WorkbenchLocalization.string("复制密码")) { copyRequest = UUID() }
                }
                .font(.system(size: 11, design: .monospaced))
                .padding(.leading, 8).padding(.trailing, 3).frame(height: 30)
                .background(PanelPalette.field, in: RoundedRectangle(cornerRadius: 5))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.edge).allowsHitTesting(false) }
            } else if passwordMessage == nil {
                Text(passwordStatus == false ? WorkbenchLocalization.string("未保存") : WorkbenchLocalization.string("正在读取…")).foregroundStyle(muted)
            }
            if let passwordMessage {
                Text(passwordMessage).foregroundStyle(muted)
            }
        }
    }

    private func credentialButton(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11)).frame(width: 24, height: 24)
        }
        .buttonStyle(WorkbenchButton(ink: PanelPalette.accent))
        .tint(PanelPalette.accent).help(title).accessibilityLabel(title)
    }

    private func refreshPasswordStatus() async {
        do {
            let route = try await plan()
            guard !Task.isCancelled else { return }
            routeLabel = route.count > 1 ? route.map(\.name).joined(separator: " → ") : nil
            guard profile.authentication == .password else { return }
            let exists = try await checkPassword()
            guard !Task.isCancelled else { return }
            passwordStatus = exists
        } catch {
            guard !Task.isCancelled else { return }
            passwordMessage = WorkbenchLocalization.string("无法读取密码记录。")
        }
    }

    private func revealPassword(_ request: UUID) async {
        let password = try? await readPassword()
        guard !Task.isCancelled, revealRequest == request else { return }
        guard let password else {
            passwordMessage = WorkbenchLocalization.string("无法解密密码。请重新登录并保存。")
            revealRequest = nil
            return
        }
        revealedPassword = password
        try? await Task.sleep(for: .seconds(30))
        guard !Task.isCancelled, revealRequest == request else { return }
        revealedPassword = nil
        revealRequest = nil
    }

    private func copyPassword(_ request: UUID) async {
        let password = try? await readPassword()
        guard !Task.isCancelled, copyRequest == request else { return }
        copyRequest = nil
        guard let password else {
            passwordMessage = WorkbenchLocalization.string("无法解密密码。请重新登录并保存。")
            return
        }
        guard SavedPasswordClipboard.copy(password) else {
            passwordMessage = WorkbenchLocalization.string("未能写入剪贴板。")
            return
        }
        passwordMessage = nil
        toasts?.show(.copied(WorkbenchLocalization.string("已复制密码")))
    }

    private func hideSecret() {
        revealedPassword = nil
        revealRequest = nil
        copyRequest = nil
    }

    private func resetCredential() {
        hideSecret()
        passwordStatus = nil
        passwordMessage = nil
    }

    private func field(_ label: String, _ value: String, monospaced: Bool = false) -> some View {
        GridRow(alignment: .top) {
            Text(label).foregroundStyle(PanelPalette.muted).fixedSize()
            Text(value).font(.system(size: 11, design: monospaced ? .monospaced : .default))
                .textSelection(.enabled)
        }
    }
}
