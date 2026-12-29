import AppKit
import Combine
import FastShellCore
import Foundation

extension WorkspaceModel {
    func decideHost(_ prompt: SSHChallenge, remember: Bool) {
        guard let index = current(prompt), tabs[index].phase == .awaitingHost else { return }
        tabs[index].phase = .checkingHost
        checkHost(prompt, decision: remember ? .remember : .trustOnce)
    }

    func confirmHostReplacement(_ prompt: SSHChallenge, replacing expected: SSHHostKey) {
        guard let index = current(prompt), tabs[index].phase == .awaitingHostReplacement,
              tabs[index].expectedKey == expected else { return }
        tabs[index].phase = .checkingHost
        checkHost(prompt, decision: .replace(expected))
    }

    func declineHostReplacement(_ prompt: SSHChallenge, askToRemove: Bool) {
        guard let index = current(prompt), tabs[index].phase == .awaitingHostReplacement else { return }
        if askToRemove {
            // Reject the handshake before presenting the separate, purely local deletion decision.
            bridge?.close(prompt.session)
            end(index, phase: .awaitingHostRemoval)
        } else {
            close(prompt.session)
        }
    }

    func providePassword(_ password: String, for prompt: SSHChallenge, remember: Bool = false) {
        submitPassword(password, for: prompt, remember: remember, saved: false)
    }

    private func submitPassword(_ password: String, for prompt: SSHChallenge, remember: Bool, saved: Bool) {
        guard let index = current(prompt), tabs[index].phase == (saved ? .checkingPassword : .awaitingPassword),
              let scope = passwordScope(for: index), let bridge else { return }
        if bridge.submitPassword(password, session: prompt.session, challenge: prompt.sequence) == FS_OK {
            if remember, !tabs[index].isMosh, scope.profile.authentication == .password, canSavePassword(for: scope.profile.id) {
                pendingPasswords[prompt.session, default: []].append((scope, password, passwordRevisions[scope.profile.id]))
            }
            tabs[index].usedSavedPassword = saved
            tabs[index].submittedHop = prompt.hop
            tabs[index].challenge = nil
            tabs[index].phase = .authenticating
        } else {
            block(index, WorkbenchLocalization.string("密码挑战已失效，请重新连接。"))
        }
    }

    func provideKeyboardResponses(_ responses: [String], for prompt: SSHChallenge) {
        guard let index = current(prompt), tabs[index].phase == .awaitingKeyboard,
              case let .keyboard(round) = prompt.request, responses.count == round.prompts.count,
              let bridge else { return }
        let status = bridge.submitKeyboardResponses(responses, session: prompt.session, challenge: prompt.sequence)
        finishInteractiveReply(status, for: prompt, index: index)
    }

    func chooseAgentSocket(_ path: String?, for prompt: SSHChallenge) {
        guard let index = current(prompt), tabs[index].phase == .awaitingAgent,
              prompt.request == .agent, let bridge else { return }
        let status = bridge.submitAgentSocket(path, session: prompt.session, challenge: prompt.sequence)
        finishInteractiveReply(status, for: prompt, index: index)
    }

    private func finishInteractiveReply(_ status: Int32, for prompt: SSHChallenge, index: Int) {
        guard status == FS_OK else {
            block(index, WorkbenchLocalization.string("SSH 认证回答未被接受，请重新连接。"))
            return
        }
        tabs[index].submittedHop = prompt.hop
        tabs[index].challenge = nil
        tabs[index].phase = .authenticating
    }

    func canSavePassword(for profile: UUID) -> Bool {
        !removedProfiles.contains(profile) && !clearingPasswords.contains(profile)
    }

    func saveConnection(_ profile: ConnectionProfile, credential: ConnectionCredential?) async throws -> [ConnectionProfile] {
        guard canSavePassword(for: profile.id) else { throw ProfileStore.PasswordError.profileChanged }
        guard let credential else { return try await store.save(profile, credential: nil) }
        await invalidatePassword(for: profile.id)
        defer { finishPasswordRemoval(for: profile.id) }
        return try await store.save(profile, credential: credential)
    }

    func removeProfile(_ profile: UUID, matching expected: ConnectionProfile? = nil) async throws -> [ConnectionProfile] {
        guard !clearingPasswords.contains(profile) else { throw ProfileStore.PasswordError.profileChanged }
        await invalidatePassword(for: profile)
        defer { finishPasswordRemoval(for: profile) }
        let profiles = try await store.remove(profile, matching: expected)
        removedProfiles.insert(profile)
        return profiles
    }

    func forgetPassword(for profile: UUID) async throws {
        guard canSavePassword(for: profile) else { throw ProfileStore.PasswordError.profileChanged }
        await invalidatePassword(for: profile)
        defer { finishPasswordRemoval(for: profile) }
        try await store.removePassword(for: profile)
    }

    private func invalidatePassword(for profile: UUID) async {
        clearingPasswords.insert(profile)
        passwordRevisions[profile] = UUID()
        passwordChange = UUID()
        pendingPasswords = pendingPasswords.mapValues { $0.filter { $0.scope.profile.id != profile } }.filter { !$0.value.isEmpty }
        for index in tabs.indices where passwordScope(for: index)?.profile.id == profile {
            if tabs[index].phase == .checkingPassword { tabs[index].phase = .awaitingPassword }
            else if tabs[index].phase == .checkingKey { failPrivateKey(index, WorkbenchLocalization.string("本机私钥配置已更改，请重新连接。")) }
        }
        // An already-dispatched write must finish before the deletion, not recreate the item afterward.
        await passwordWrites[profile]?.task.value
    }

    private func finishPasswordRemoval(for profile: UUID) {
        clearingPasswords.remove(profile)
        passwordChange = UUID()
    }

    private func passwordScope(for index: Int) -> PasswordScope? {
        let tab = tabs[index]
        guard tab.route.indices.contains(tab.hop), let key = tab.hopKeys[tab.hop] else { return nil }
        return PasswordScope(profile: tab.route[tab.hop], key: key, via: Array(tab.route.prefix(tab.hop)))
    }

    private func answerPasswordChallenge(_ prompt: SSHChallenge, index: Int) {
        guard tabs[index].skipSavedPasswordHop != prompt.hop, let scope = passwordScope(for: index),
              canSavePassword(for: scope.profile.id) else {
            tabs[index].phase = .awaitingPassword
            return
        }
        tabs[index].phase = .checkingPassword
        // Only the final hop uses the Mosh profile's credential; jumps use their SSH profiles.
        let mosh = tabs[index].isMosh && prompt.hop == tabs[index].route.count - 1 ? tabs[index].externalProfile : nil
        let revision = passwordRevisions[scope.profile.id]
        Task { [weak self, store] in
            let result: Result<String?, Error>
            do {
                if let mosh { result = .success(try await store.moshPassword(for: mosh, verifiedKey: scope.key, via: scope.via)) }
                else { result = .success(try await store.readPassword(for: scope.profile, verifiedKey: scope.key, via: scope.via)) }
            } catch { result = .failure(error) }
            guard let self, let index = self.current(prompt), self.tabs[index].phase == .checkingPassword,
                  self.passwordRevisions[scope.profile.id] == revision else { return }
            switch result {
            case let .success(password?): self.submitPassword(password, for: prompt, remember: false, saved: true)
            case .success(nil): self.tabs[index].phase = .awaitingPassword
            case .failure:
                self.tabs[index].passwordMessage = WorkbenchLocalization.string("无法读取已保存的密码，请手动输入。")
                self.tabs[index].phase = .awaitingPassword
            }
        }
    }

    private func answerPrivateKeyChallenge(_ prompt: SSHChallenge, index: Int) {
        guard let scope = passwordScope(for: index), canSavePassword(for: scope.profile.id) else {
            failPrivateKey(index, WorkbenchLocalization.string("本机私钥不可用，请在连接设置中重新选择文件。"))
            return
        }
        tabs[index].phase = .checkingKey
        let revision = passwordRevisions[scope.profile.id]
        Task { [weak self, store] in
            let result: Result<PrivateKeyCredential?, Error>
            do { result = .success(try await store.readPrivateKey(for: scope)) }
            catch { result = .failure(error) }
            guard let self, let index = self.current(prompt), self.tabs[index].phase == .checkingKey,
                  self.passwordRevisions[scope.profile.id] == revision, let bridge = self.bridge else { return }
            switch result {
            case let .success(credential?):
                guard bridge.submitPrivateKey(credential.key, passphrase: credential.passphrase, session: prompt.session,
                                              challenge: prompt.sequence) == FS_OK else {
                    self.failPrivateKey(index, WorkbenchLocalization.string("私钥挑战已失效，请重新连接。"))
                    return
                }
                self.tabs[index].submittedHop = prompt.hop
                self.tabs[index].challenge = nil
                self.tabs[index].phase = .authenticating
            case .success(nil):
                self.failPrivateKey(index, WorkbenchLocalization.string("未找到与此连接匹配的私钥，请在连接设置中重新选择文件。"))
            case .failure:
                self.failPrivateKey(index, WorkbenchLocalization.string("无法读取本机加密私钥，请检查连接设置。"))
            }
        }
    }

    private func failPrivateKey(_ index: Int, _ message: String) {
        bridge?.close(tabs[index].id)
        end(index, phase: .privateKeyFailed(message))
    }

    func persistSuccessfulPassword(for session: UInt64) {
        for entry in pendingPasswords.removeValue(forKey: session) ?? [] { persist(entry, for: session) }
    }

    private func persist(_ entry: PendingPassword, for session: UInt64) {
        let profile = entry.scope.profile.id
        let id = UUID()
        let previous = passwordWrites[profile]?.task
        let task = Task { [weak self, store] in
            await previous?.value
            guard let self else { return }
            defer { if self.passwordWrites[profile]?.id == id { self.passwordWrites.removeValue(forKey: profile) } }
            guard self.passwordRevisions[profile] == entry.revision else { return }
            do {
                try await store.savePassword(entry.password, for: entry.scope)
                self.passwordChange = UUID()
            } catch {
                self.noticeFor(session, WorkbenchLocalization.string("登录成功，但未能在本机加密保存密码。"))
            }
        }
        passwordWrites[profile] = (id, task)
    }

    private func current(_ prompt: SSHChallenge) -> Int? {
        guard controlsEnabled else { return nil }
        return tabs.firstIndex { $0.id == prompt.session && $0.challenge == prompt }
    }

    private enum HostDecision: Equatable {
        case inspect, trustOnce, remember, replace(SSHHostKey)
    }

    private func checkHost(_ prompt: SSHChallenge, decision: HostDecision) {
        guard let index = current(prompt), tabs[index].phase == .checkingHost,
              case let .host(offered) = prompt.request, tabs[index].route.indices.contains(prompt.hop) else { return }
        let profile = tabs[index].route[prompt.hop]
        let via = Array(tabs[index].route.prefix(prompt.hop))
        Task { [weak self, store] in
            guard self?.current(prompt) != nil else { return }
            do {
                let result: ProfileStore.Trust
                if case let .replace(expected) = decision {
                    result = try await store.replaceTrust(for: profile, expected: expected, offered: offered, via: via)
                } else {
                    result = try await store.checkTrust(for: profile, offered: offered, remember: decision == .remember, via: via)
                }
                guard let self, let index = self.current(prompt), self.tabs[index].phase == .checkingHost,
                      let bridge = self.bridge else { return }
                if case let .changed(known) = result {
                    self.tabs[index].expectedKey = known
                    self.tabs[index].rejectedKey = offered
                    self.tabs[index].phase = .awaitingHostReplacement
                    return
                }
                self.tabs[index].expectedKey = nil
                self.tabs[index].rejectedKey = nil
                if result == .unknown && decision != .trustOnce {
                    self.tabs[index].phase = .awaitingHost
                    return
                }
                guard bridge.approveHost(prompt.session, prompt.sequence) == FS_OK else {
                    self.block(index, WorkbenchLocalization.string("主机密钥挑战已失效，请重新连接。"))
                    return
                }
                if case .replace = decision { self.tabs[index].skipSavedPasswordHop = prompt.hop }
                self.tabs[index].hopKeys[prompt.hop] = offered
                // A server may complete keyboard-interactive without prompting, or ask multiple rounds.
                if profile.authentication == .interactive { self.tabs[index].submittedHop = prompt.hop }
                self.tabs[index].challenge = nil
                self.tabs[index].phase = .authenticating
            } catch {
                guard let self, let index = self.current(prompt) else { return }
                self.block(index, WorkbenchLocalization.string("无法读取或保存主机信任记录，连接已阻止。"))
            }
        }
    }

    func block(_ index: Int, _ reason: String) {
        bridge?.close(tabs[index].id)
        end(index, phase: .blocked(reason))
    }

    func receiveChallenge(_ event: CoreEvent, index: Int) {
        let tab = tabs[index]
        let nextHost = tab.phase == .connecting ? 0 : (tab.phase == .authenticating ? tab.submittedHop.map { $0 + 1 } : nil)
        if event.signal == FS_SSH_HOST_KEY, tab.challenge == nil, event.hop == nextHost,
           tab.route.indices.contains(event.hop), let key = SSHHostKey(challenge: event.bytes) {
            let prompt = SSHChallenge(session: event.session, sequence: event.value, hop: event.hop, request: .host(key))
            tabs[index].hop = event.hop
            tabs[index].usedSavedPassword = false
            tabs[index].passwordMessage = nil
            tabs[index].challenge = prompt
            tabs[index].phase = .checkingHost
            checkHost(prompt, decision: .inspect)
        } else if tab.phase == .authenticating, tab.challenge == nil,
                  event.hop == tab.hop, tab.hopKeys[event.hop] != nil, tab.route.indices.contains(event.hop) {
            let method = tab.route[event.hop].authentication
            let awaitingInitialReply = tab.submittedHop != event.hop
            let request: SSHChallenge.Request
            switch (event.signal, method) {
            case (FS_SSH_PASSWORD, .password) where awaitingInitialReply: request = .password
            case (FS_SSH_PRIVATE_KEY, .key) where awaitingInitialReply: request = .privateKey
            case (FS_SSH_AGENT, .agent) where awaitingInitialReply: request = .agent
            case (FS_SSH_PASSWORD, _) where method != .password && !awaitingInitialReply:
                // Allow second-factor password challenge after partial_success of publickey/agent/keyboard-interactive.
                request = .password
            case (FS_SSH_KEYBOARD_INTERACTIVE, _) where !awaitingInitialReply:
                guard let round = SSHKeyboardRound(payload: event.bytes) else {
                    block(index, WorkbenchLocalization.string("服务器发送了无效的 SSH 键盘交互提示。"))
                    return
                }
                request = .keyboard(round)
            default:
                block(index, WorkbenchLocalization.string("收到与连接设置不符的 SSH 认证方式，连接已阻止。"))
                return
            }
            let prompt = SSHChallenge(session: event.session, sequence: event.value, hop: event.hop, request: request)
            tabs[index].challenge = prompt
            switch request {
            case .password: answerPasswordChallenge(prompt, index: index)
            case .privateKey: answerPrivateKeyChallenge(prompt, index: index)
            case .agent: tabs[index].phase = .awaitingAgent
            case .keyboard: tabs[index].phase = .awaitingKeyboard
            case .host: break
            }
        } else {
            block(index, WorkbenchLocalization.string("收到无效的 SSH 登录顺序，连接已阻止。"))
        }
    }
}
