import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkbenchUI

extension WorkbenchView {
    var palette: some View {
        let search = ConnectionSearch(query)
        let results = savedConnections.compactMap { item -> (profile: SavedConnection, group: String)? in
            let group = groupName(for: item)
            let fields = [item.name, item.address, group, item.filter.title]
            return search.matches(fields) ? (item, group) : nil
        }
        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("快速连接").font(.system(size: 16, weight: .semibold))
                Spacer()
                iconButton("xmark", localized("关闭搜索"), size: 24) { paletteOpen = false }
            }
            WorkbenchField(label: localized("搜索已保存的连接"), text: $query, placeholder: localized("搜索主机、名称或分组…"),
                           autofocus: true, icon: "magnifyingglass", onSubmit: {
                if let first = results.first { chooseFromPalette(first.profile) }
            })
            HStack {
                Text(search.isEmpty ? localized("已保存的连接") : localized("\(results.count) 个匹配连接"))
                Spacer()
                if !results.isEmpty {
                    Text(results.first?.profile.filter == .ssh && !model.sshAvailable ? localized("↵ 编辑第一项") : localized("↵ 打开第一项"))
                }
            }.font(.system(size: 11)).foregroundStyle(muted)
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(results, id: \.profile.id) { result in
                        Button { chooseFromPalette(result.profile) } label: {
                            HStack(spacing: 9) {
                                ServerIconBadge(preset: result.profile.icon)
                                VStack(alignment: .leading, spacing: 4) {
                                    searchLabel(result.profile.name, search: search)
                                        .font(.system(size: 13, weight: .medium)).foregroundStyle(ink)
                                    searchLabel(result.profile.address, search: search)
                                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(muted)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                searchLabel(result.group, search: search)
                                    .font(.system(size: 11)).foregroundStyle(muted)
                                    .multilineTextAlignment(.trailing).frame(maxWidth: 112, alignment: .trailing)
                            }.padding(.horizontal, 9).padding(.vertical, 7).contentShape(Rectangle())
                        }.buttonStyle(WorkbenchButton(ink: ink))
                    }
                    if results.isEmpty {
                        Text(storageFailure ?? (search.isEmpty ? localized("还没有保存的连接。") : localized("没有匹配的连接。")))
                            .font(.system(size: 12)).foregroundStyle(muted)
                            .frame(maxWidth: .infinity, minHeight: 78)
                    }
                }.padding(4)
            }.background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
            HStack(spacing: 7) {
                actionButton(localized("新建连接"), primary: true) { editFromPalette(nil) }.disabled(!profileReady || busy)
                actionButton(localized("本地终端")) { paletteOpen = false; openLocal() }.disabled(!model.controlsEnabled)
            }
        }
        .padding(14).frame(width: 480, height: 338).background(Color(rgb: 0x2c2b30)).foregroundStyle(ink)
    }

    private func searchLabel(_ value: String, search: ConnectionSearch) -> Text {
        var label = AttributedString()
        var start = value.startIndex
        for hit in search.ranges(in: value) {
            label += AttributedString(value[start..<hit.lowerBound])
            var match = AttributedString(value[hit])
            match.backgroundColor = Color(nsColor: WorkbenchSearchAppearance.hit)
            match.foregroundColor = Color(nsColor: WorkbenchSearchAppearance.hitInk)
            label += match
            start = hit.upperBound
        }
        label += AttributedString(value[start...])
        return Text(label)
    }

    func openPalette() {
        guard draft == nil, groupEdit == nil, rdpEdit == nil, databaseEdit == nil, vectorDBEdit == nil, serviceEdit == nil, externalEdit == nil else { return }
        query = ""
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
