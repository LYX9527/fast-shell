import AppKit
import FastShellCore
import SwiftUI
import UniformTypeIdentifiers

extension WorkbenchView {
    func emptyTerminal(_ pane: SessionPane) -> some View {
        GeometryReader { geometry in
            if layout.isSplit {
                let compactGrid = layout.isGrid && geometry.size.height < 148
                let symbol = layout.isGrid ? "rectangle.split.2x2" : (pane == .left ? "rectangle.lefthalf.inset.filled" : "rectangle.righthalf.inset.filled")
                VStack(spacing: compactGrid ? 5 : 10) {
                    if !compactGrid {
                        Image(systemName: symbol).font(.system(size: 22, weight: .light))
                            .foregroundStyle(accent).accessibilityHidden(true)
                    }
                    Text("\(layout.title(for: pane))还没有会话").font(.system(size: 15, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("把标签拖到这里，或打开新会话。").font(.system(size: 11)).foregroundStyle(muted)
                        .fixedSize(horizontal: false, vertical: true)
                    if !compactGrid {
                        if layout.focused == pane { recentWorkspaceAction(in: pane) }
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 6) { emptyPaneActions(pane, compact: true) }
                            VStack(spacing: 6) { emptyPaneActions(pane, compact: true) }
                        }.padding(.top, 3)
                    }
                }.multilineTextAlignment(.center).padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture().onEnded { focusPane(pane) })
            } else {
                welcome(pane, showSaved: geometry.size.height >= 398)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.horizontal, 20)
            }
        }
    }

    private func welcome(_ pane: SessionPane, showSaved: Bool) -> some View {
        let pinnedItems = pinnedSavedConnections
        let recentItems = topRecentSavedConnections
        let fallbackItems = Array(savedConnections.prefix(5))
        let displayItems = !recentItems.isEmpty ? recentItems : fallbackItems
        let displayHeader: LocalizedStringResource = !recentItems.isEmpty ? "最近连接 (全协议 Top 5)" : "已保存的连接"

        return VStack(alignment: .leading, spacing: 13) {
            TerminalWelcomeMark()
            VStack(alignment: .leading, spacing: 6) {
                Text("打开工作区").font(.system(size: 26, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text("打开 SSH、数据库、Redis/Kafka、向量库、远程桌面连接，或在此 Mac 上启动 Shell。")
                    .font(.system(size: 12)).foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
            }
            recentWorkspaceAction(in: pane)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { emptyPaneActions(pane, compact: false) }
                VStack(alignment: .leading, spacing: 6) { emptyPaneActions(pane, compact: false) }
            }
            if showSaved && !pinnedItems.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        WorkbenchSVGIcon("star", size: 10.5)
                        Text("置顶连接")
                    }
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(copper)
                    .accessibilityAddTraits(.isHeader).padding(.bottom, 2)
                    ForEach(Array(pinnedItems.prefix(4))) { item in
                        welcomeConnectionButton(item, in: pane)
                    }
                }.padding(.top, 2)
            }
            if showSaved && !displayItems.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        if !recentItems.isEmpty {
                            WorkbenchSVGIcon("clock", size: 10.5)
                        }
                        Text(displayHeader)
                    }
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(muted)
                    .accessibilityAddTraits(.isHeader).padding(.bottom, 2)
                    ForEach(Array(displayItems.prefix(5))) { item in
                        welcomeConnectionButton(item, in: pane)
                    }
                }.padding(.top, 2)
            } else {
                Text("⌘K  全局命令面板 / URI 直连     ⌘T  本地终端")
                    .font(.system(size: 10)).foregroundStyle(dim)
            }
        }.frame(maxWidth: 400, alignment: .leading)
    }

    private func welcomeConnectionButton(_ item: SavedConnection, in pane: SessionPane) -> some View {
        let tier = environmentStore.effectiveTier(connectionID: item.connectionUUID, groupID: item.groupID, groups: groups)
        return Button {
            focusPane(pane)
            openSavedConnection(item)
        } label: {
            HStack(spacing: 8) {
                ServerIconBadge(preset: item.icon)
                Text(verbatim: item.name).lineLimit(1)
                Spacer(minLength: 6)
                if let tier { EnvironmentBadge(tier: tier, compact: true) }
                Text(verbatim: item.filter.title).font(.system(size: 10)).foregroundStyle(muted).lineLimit(1)
                Image(systemName: "arrow.right").font(.system(size: 9)).foregroundStyle(accent)
            }.padding(.horizontal, 9).frame(height: 28)
        }
        .buttonStyle(WorkbenchButton(ink: ink, fill: surface))
        .disabled(!model.controlsEnabled || busy)
    }

    @ViewBuilder private func recentWorkspaceAction(in pane: SessionPane) -> some View {
        // Resolve saved IDs against the current catalogs. Missing profiles leave the normal welcome actions.
        if tabs.isEmpty, connections.databases.isEmpty, connections.vectors.isEmpty, layout.pane(for: .drivers) == nil,
           let recent = model.recentWorkspace {
            switch recent {
            case .local:
                reopenWorkspaceButton(localized("本地终端"), icon: "terminal") {
                    focusPane(pane)
                    openLocal()
                }
            case let .ssh(id):
                if let profile = profiles.first(where: { $0.id == id }) {
                    reopenWorkspaceButton(profile.name, icon: "terminal") {
                        focusPane(pane)
                        model.reopenSavedSSH(id, in: windowID)
                    }.disabled(busy || !model.sshAvailable)
                }
            case let .database(id, catalog):
                if let profile = databases.profiles.first(where: { $0.id == id }) {
                    let name = profile.isServer ? catalog.map { "\(profile.name) › \($0)" } ?? profile.name : profile.name
                    reopenWorkspaceButton(name, icon: profile.engine.symbol) {
                        guard let current = databases.profiles.first(where: { $0.id == id }) else { return }
                        selectDatabase(current, reopening: catalog)
                    }
                }
            case let .vectorDB(id):
                if let profile = vectorDBs.profiles.first(where: { $0.id == id }) {
                    reopenWorkspaceButton(profile.name, icon: profile.engine.symbol) {
                        guard let current = vectorDBs.profiles.first(where: { $0.id == id }) else { return }
                        selectVectorDB(current)
                    }
                }
            }
        }
    }

    private func reopenWorkspaceButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(accent).accessibilityHidden(true)
                Text("重新打开：\(title)").lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Image(systemName: "arrow.right").font(.system(size: 9)).foregroundStyle(accent).accessibilityHidden(true)
            }.font(.system(size: 12, weight: .medium)).padding(.horizontal, 9).frame(height: 33)
        }
        .buttonStyle(WorkbenchButton(ink: ink, fill: PanelPalette.selected))
        .disabled(!model.controlsEnabled)
        .help("上次打开的工作区：\(title)")
    }

    @ViewBuilder private func emptyPaneActions(_ pane: SessionPane, compact: Bool) -> some View {
        let create = !compact && profileReady && savedConnections.isEmpty && storageFailure == nil
        actionButton(create ? localized("新建连接") : compact ? localized("连接…") : localized("快速连接"), primary: true) {
            focusPane(pane)
            if create { draft = ProfileDraft() } else { openPalette() }
        }.disabled(create && busy)
        actionButton(compact ? localized("本地终端") : localized("新建本地终端")) { focusPane(pane); openLocal() }.disabled(!model.controlsEnabled)
    }

    private func setupCaption(_ tab: SessionTab) -> String {
        if tab.phase == .awaitingPassword { return localized("登录 SSH") }
        if tab.isMosh && tab.phase == .authenticating && tab.submittedHop == tab.route.count - 1 {
            return localized("正在准备 Mosh 会话…")
        }
        return tab.phase.caption
    }

    func sshSetup(_ tab: SessionTab, profile: ConnectionProfile, pane: SessionPane, focused: Bool) -> some View {
        let step = SSHSetupStep(phase: tab.phase)
        let awaitingInput = tab.phase == .awaitingHost || tab.phase == .awaitingHostReplacement || tab.phase == .awaitingPassword
            || tab.phase == .awaitingKeyboard || tab.phase == .awaitingAgent
        let running = (step != nil && !awaitingInput) || tab.phase == .closing
        let warning = tab.phase == .awaitingHostReplacement || (step == nil && !running && tab.phase != .cancelled)
        let indicator = warning ? PanelPalette.warning : accent
        return VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 9) {
                ServerIconBadge(preset: profile.icon)
                Text(verbatim: profile.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Spacer(minLength: 0)
                if tab.route.count > 1 {
                    Text("第 \(tab.hop + 1) / \(tab.route.count) 跳").monospacedDigit().fixedSize()
                } else {
                    Text(verbatim: tab.isMosh ? "Mosh" : "SSH").monospaced().fixedSize()
                }
            }.foregroundStyle(muted)
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: setupCaption(tab))
                    .font(.system(size: 19, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: profile.address).font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(muted).textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle).help(profile.address)
            }
            if let failure = tab.failure {
                Text(verbatim: "\(failure.stage) · \(failure.hop)").foregroundStyle(PanelPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if running {
                WorkbenchActivityLine()
            } else if step != nil {
                Capsule().fill(indicator.opacity(0.45)).frame(height: 3).accessibilityHidden(true)
            }
            if let step {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) { sshSteps(step, awaitingInput: awaitingInput) }
                    VStack(alignment: .leading, spacing: 6) { sshSteps(step, awaitingInput: awaitingInput) }
                }
            }
            if tab.phase == .awaitingHost, let challenge = tab.challenge, case let .host(key) = challenge.request {
                Text("请通过可信渠道核对此主机的完整指纹。FastShell 不读取系统 known_hosts。").foregroundStyle(muted)
                hostFingerprint(key: key)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { trustActions(challenge) }
                    VStack(alignment: .leading, spacing: 6) { trustActions(challenge) }
                }
            } else if tab.phase == .awaitingHostReplacement, let challenge = tab.challenge,
                      let expected = tab.expectedKey, case let .host(offered) = challenge.request {
                hostReplacementPrompt(tab, challenge: challenge, expected: expected, offered: offered)
            } else if tab.phase == .awaitingHostRemoval {
                hostRemovalPrompt(tab)
            } else if tab.phase == .awaitingPassword, let challenge = tab.challenge {
                PasswordEntry(canRemember: !tab.isMosh && model.canSavePassword(for: profile.id), message: tab.passwordMessage,
                              autoFocus: focused, onFocus: { if layout.focused != pane { focusPane(pane) } },
                              cancel: { model.stop(tab.id) }) { password, remember in
                    model.providePassword(password, for: challenge, remember: remember)
                }.id(challenge.id)
            } else if tab.phase == .awaitingKeyboard, let challenge = tab.challenge,
                      case let .keyboard(round) = challenge.request {
                SSHKeyboardEntry(round: round, autoFocus: focused, onFocus: { if layout.focused != pane { focusPane(pane) } },
                                 cancel: { model.stop(tab.id) }) { responses in
                    model.provideKeyboardResponses(responses, for: challenge)
                }.id(challenge.id)
            } else if tab.phase == .awaitingAgent, let challenge = tab.challenge, challenge.request == .agent {
                SSHAgentEntry(cancel: { model.stop(tab.id) }) { path in
                    model.chooseAgentSocket(path, for: challenge)
                }.id(challenge.id)
            } else if tab.phase == .savedPasswordRejected {
                actionButton(localized("手动输入密码"), primary: true) { model.retryWithPassword(tab.id) }
            } else if case .privateKeyFailed = tab.phase {
                HStack(spacing: 6) {
                    if let stored = profiles.first(where: { $0.id == profile.id }) {
                        actionButton(localized("编辑连接"), primary: true) { draft = ProfileDraft(stored) }.disabled(busy)
                    }
                    actionButton(localized("重新连接")) { model.reconnect(tab.id) }
                }
            } else if tab.phase.canStop {
                if tab.phase == .authenticating, profile.authentication == .agent, tab.submittedHop == tab.hop {
                    Text("正在使用本机 SSH Agent。如果 Agent 请求确认，请核对连接后批准。").foregroundStyle(muted)
                }
                HStack {
                    Spacer(minLength: 0)
                    actionButton(localized("取消连接")) { model.stop(tab.id) }
                }.padding(.top, 2)
            } else {
                if let expected = tab.expectedKey, let rejected = tab.rejectedKey {
                    hostFingerprint(localized("已保存"), key: expected)
                    hostFingerprint(localized("服务器提供"), key: rejected)
                }
                if tab.profile != nil || tab.isMosh {
                    actionButton(localized("重新连接")) { model.reconnect(tab.id) }
                }
            }
        }
        .font(.system(size: 11)).padding(17)
        .frame(maxWidth: 392, alignment: .leading)
        .background(raised, in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(hair).allowsHitTesting(false) }
        .overlay(alignment: .topLeading) {
            Capsule().fill(indicator).frame(width: 24, height: 2).padding(.leading, 17)
                .accessibilityHidden(true).allowsHitTesting(false)
        }
        .padding(.horizontal, 16).padding(.vertical, 20)
    }

    @ViewBuilder private func sshSteps(_ current: SSHSetupStep, awaitingInput: Bool) -> some View {
        ForEach(SSHSetupStep.allCases, id: \.self) { step in
            let done = step.rawValue < current.rawValue
            let status = localized(done ? "已完成" : step == current ? (awaitingInput ? "等待确认" : "进行中") : "未开始")
            Label(localized(step.title), systemImage: done ? "checkmark.circle.fill" : step == current ? "circle.inset.filled" : "circle")
                .font(.system(size: 10, weight: step == current ? .semibold : .regular))
                .foregroundStyle(done ? good : step == current ? ink : dim)
                .fixedSize()
                .accessibilityValue(status)
        }
    }

    @ViewBuilder private func trustActions(_ challenge: SSHChallenge) -> some View {
        actionButton(localized("取消")) { model.stop(challenge.session) }
        actionButton(localized("仅本次信任")) { model.decideHost(challenge, remember: false) }
        actionButton(localized("保存信任并连接"), primary: true) { model.decideHost(challenge, remember: true) }
    }

    private enum HostRemovalCandidate: Equatable {
        case ssh(ConnectionProfile), mosh(ExternalConnectionProfile)

        var name: String {
            switch self {
            case let .ssh(profile): profile.name
            case let .mosh(profile): profile.name
            }
        }
    }

    private func hostRemovalCandidate(_ tab: SessionTab) -> HostRemovalCandidate? {
        if let profile = tab.externalProfile, profile.kind == .mosh, externalProfiles.contains(profile) { return .mosh(profile) }
        if let profile = tab.profile, profiles.contains(profile) { return .ssh(profile) }
        return nil
    }

    @ViewBuilder private func hostReplacementPrompt(_ tab: SessionTab, challenge: SSHChallenge,
                                                    expected: SSHHostKey, offered: SSHHostKey) -> some View {
        if tab.route.indices.contains(challenge.hop) {
            let changed = tab.route[challenge.hop]
            Text("密钥变更的主机：\(changed.name)（\(changed.address)）")
                .foregroundStyle(PanelPalette.warning).fixedSize(horizontal: false, vertical: true)
        }
        Text("主机密钥变更可能是服务器重装，也可能是第三方冒充。请先通过可信渠道核对新指纹。")
            .foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
        hostFingerprint(localized("已保存"), key: expected)
        hostFingerprint(localized("服务器提供"), key: offered)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { hostReplacementActions(tab, challenge: challenge, expected: expected) }
            VStack(alignment: .leading, spacing: 6) { hostReplacementActions(tab, challenge: challenge, expected: expected) }
        }
    }

    @ViewBuilder private func hostReplacementActions(_ tab: SessionTab, challenge: SSHChallenge, expected: SSHHostKey) -> some View {
        WorkbenchAction("不信任") {
            model.declineHostReplacement(challenge, askToRemove: hostRemovalCandidate(tab) != nil)
            refreshTerminalFocus()
        }
        WorkbenchAction("已核对，替换密钥并连接") { model.confirmHostReplacement(challenge, replacing: expected) }
    }

    @ViewBuilder private func hostRemovalPrompt(_ tab: SessionTab) -> some View {
        if let candidate = hostRemovalCandidate(tab) {
            Text("删除「\(candidate.name)」的本机配置和凭据，不会删除远程数据或共享的主机信任记录。")
                .foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { hostRemovalActions(tab, candidate: candidate) }
                VStack(alignment: .leading, spacing: 6) { hostRemovalActions(tab, candidate: candidate) }
            }
        } else {
            WorkbenchAction("退出连接") { closeHostRemoval(tab.id) }
        }
    }

    @ViewBuilder private func hostRemovalActions(_ tab: SessionTab, candidate: HostRemovalCandidate) -> some View {
        WorkbenchAction("保留并退出", primary: true) { closeHostRemoval(tab.id) }
        WorkbenchAction("删除并退出") {
            guard !busy, let current = tabs.first(where: { $0.id == tab.id && $0.phase == .awaitingHostRemoval }),
                  hostRemovalCandidate(current) == candidate else { return }
            Task {
                let removed = switch candidate {
                case let .ssh(profile): await remove(profile, requireUnchanged: true)
                case let .mosh(profile): await removeExternal(profile)
                }
                if removed { closeHostRemoval(tab.id) }
                else if case .ssh = candidate, let storageFailure {
                    toasts.show(.init(text: storageFailure, icon: "exclamationmark.circle"))
                }
            }
        }.disabled(busy)
    }

    private func closeHostRemoval(_ id: UInt64) {
        guard tabs.contains(where: { $0.id == id && $0.phase == .awaitingHostRemoval }) else { return }
        model.close(id)
        refreshTerminalFocus()
    }

    private func hostFingerprint(_ title: String? = nil, key: SSHHostKey) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title.map { "\($0) · \(key.algorithmLabel)" } ?? key.algorithmLabel).foregroundStyle(muted)
            Text(key.fingerprint).font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private enum SSHSetupStep: Int, CaseIterable {
    case channel, host, login

    init?(phase: LocalPhase) {
        switch phase {
        case .starting, .connecting: self = .channel
        case .checkingHost, .awaitingHost, .awaitingHostReplacement: self = .host
        case .checkingPassword, .awaitingPassword, .checkingKey, .awaitingKeyboard, .awaitingAgent, .authenticating: self = .login
        default: return nil
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .channel: "建立通道"
        case .host: "核对主机"
        case .login: "登录终端"
        }
    }
}

private struct TerminalWelcomeMark: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Circle().fill(PanelPalette.accent).frame(width: 4, height: 4)
                Circle().fill(PanelPalette.track).frame(width: 4, height: 4)
                Circle().fill(PanelPalette.track).frame(width: 4, height: 4)
                Spacer(minLength: 0)
            }.padding(.horizontal, 8).frame(height: 13)
            Rectangle().fill(PanelPalette.track).frame(height: 1)
            Image(systemName: "chevron.right").font(.system(size: 16, weight: .semibold))
                .overlay(alignment: .bottomTrailing) {
                    Rectangle().fill(PanelPalette.accent).frame(width: 10, height: 1).offset(x: 13, y: -1)
                }
                .foregroundStyle(PanelPalette.accent).padding(.leading, 13)
                .frame(maxHeight: .infinity)
        }
        .frame(width: 62, height: 52)
        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(PanelPalette.track) }
        .accessibilityHidden(true)
    }
}
private struct SSHKeyboardEntry: View {
    @Environment(\.locale) private var locale
    let round: SSHKeyboardRound
    let autoFocus: Bool
    let onFocus: () -> Void
    let cancel: () -> Void
    let submit: ([String]) -> Void
    @State private var answers: [String]
    @FocusState private var focusedField: Int?

    init(round: SSHKeyboardRound, autoFocus: Bool, onFocus: @escaping () -> Void,
         cancel: @escaping () -> Void, submit: @escaping ([String]) -> Void) {
        self.round = round
        self.autoFocus = autoFocus
        self.onFocus = onFocus
        self.cancel = cancel
        self.submit = submit
        _answers = State(initialValue: Array(repeating: "", count: round.prompts.count))
    }

    private var exceedsLimit: Bool {
        answers.contains { $0.utf8.count > 4096 }
            || answers.reduce(0) { $0 + $1.utf8.count + 2 } > Int(FS_SSH_MAX_AUTH_PAYLOAD_BYTES)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("以下提示来自已核对的 SSH 主机。回答仅发送到本次连接，不会保存。")
                .foregroundStyle(.secondary)
            if !round.name.isEmpty { Text(verbatim: round.name).fontWeight(.semibold) }
            if !round.instructions.isEmpty { Text(verbatim: round.instructions) }
            ForEach(round.prompts.indices, id: \.self) { index in
                let prompt = round.prompts[index]
                let label = prompt.text.isEmpty ? WorkbenchLocalization.string("回答 \(index + 1)", locale: locale) : prompt.text
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: label)
                    WorkbenchField(
                        label: label,
                        text: $answers[index],
                        secure: !prompt.echo,
                        autofocus: autoFocus && index == 0,
                        onFocus: onFocus
                    )
                    .focused($focusedField, equals: index)
                    .accessibilityLabel(Text(verbatim: label))
                }
            }
            if exceedsLimit { Text("输入过长，请缩短回答。") }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { cancel() }
                WorkbenchAction(round.prompts.isEmpty ? "继续" : "提交回答", primary: true) {
                    submit(answers)
                    clear()
                }.disabled(exceedsLimit)
            }
        }
        .task(id: autoFocus) {
            if autoFocus && !round.prompts.isEmpty { focusedField = 0 }
        }
        .onChange(of: focusedField) { if focusedField != nil { onFocus() } }
        .onDisappear { clear() }
    }

    private func clear() { answers = Array(repeating: "", count: round.prompts.count) }
}

private struct SSHAgentEntry: View {
    @Environment(\.locale) private var locale
    let cancel: () -> Void
    let submit: (String?) -> Void
    @State private var path = ""

    private var customSocket: String? {
        let expanded = path.hasPrefix("~/") ? (path as NSString).expandingTildeInPath : path
        guard expanded.hasPrefix("/"), expanded.utf8.count <= Int(FS_SSH_MAX_AGENT_PATH_BYTES),
              !expanded.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return expanded
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("仅使用你信任的本机 Agent 为此主机签名；不会转发 Agent 或保存套接字路径。")
                .foregroundStyle(.secondary)
            if ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"]?.isEmpty == false {
                WorkbenchAction("使用 SSH_AUTH_SOCK") { submit(nil) }
            } else {
                Text("FastShell 未收到 SSH_AUTH_SOCK。你仍可指定套接字路径。")
                    .foregroundStyle(.secondary)
            }
            WorkbenchField(label: WorkbenchLocalization.string("本机 Agent 套接字路径", locale: locale), text: $path,
                           placeholder: WorkbenchLocalization.string("绝对路径或 ~/…/agent.sock", locale: locale))
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { cancel() }
                WorkbenchAction("使用此套接字", primary: true) {
                    if let customSocket { submit(customSocket) }
                }.disabled(customSocket == nil)
            }
        }
    }
}

private struct PasswordEntry: View {
    let canRemember: Bool
    let message: String?
    let autoFocus: Bool
    let onFocus: () -> Void
    let cancel: () -> Void
    let submit: (String, Bool) -> Void
    @State private var password = ""
    @State private var remember = false

    private let muted = PanelPalette.muted
    private let accent = PanelPalette.accent

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            WorkbenchField(label: WorkbenchLocalization.string("SSH 密码"), text: $password, placeholder: WorkbenchLocalization.string("输入 SSH 密码"), secure: true,
                           autofocus: autoFocus, icon: "lock", onSubmit: send, onFocus: onFocus)
                .accessibilityIdentifier("ssh-password")

            if canRemember {
                WorkbenchCheckbox("登录后在本机加密保存密码", isOn: $remember, compact: true)
            }
            if password.utf8.count > 4096 {
                Text("密码过长，不能发送。").foregroundStyle(PanelPalette.error)
            } else if let message {
                Text(message).foregroundStyle(PanelPalette.error)
            }
            WorkbenchFormActions {
                WorkbenchAction("取消连接") { password = ""; cancel() }
                WorkbenchAction("登录", primary: true, action: send).disabled(password.utf8.count > 4096)
            }
        }
        .onDisappear { password = "" }
    }

    private func send() {
        guard password.utf8.count <= 4096 else { return }
        defer { password = "" }
        submit(password, remember)
    }
}
