import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkbenchUI

enum GroupEdit: Identifiable {
    case create(parent: UUID?), edit(ConnectionGroup)

    var group: ConnectionGroup? { if case let .edit(group) = self { return group }; return nil }
    var parent: UUID? {
        switch self { case let .create(parent): parent; case let .edit(group): group.parentID }
    }
    var id: String {
        switch self { case let .create(parent): "new-\(parent?.uuidString ?? "root")"; case let .edit(group): group.id.uuidString }
    }
    var title: LocalizedStringResource { group != nil ? "编辑分组" : parent == nil ? "新建分组" : "新建子分组" }
}

struct ConnectionGroupEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    let edit: GroupEdit
    let tree: ConnectionGroupTree
    let save: (String, UUID?, ConnectionGroup.Icon) async throws -> Void
    @State private var name: String
    @State private var parentID: UUID?
    @State private var icon: ConnectionGroup.Icon
    @State private var environmentTier: EnvironmentTier?
    @State private var linkedAPIEnvID: UUID?
    @State private var saving = false
    @State private var failure: String?
    private var validName: Bool { (try? ConnectionGroup.validatedName(name)) != nil }

    init(edit: GroupEdit, tree: ConnectionGroupTree, save: @escaping (String, UUID?, ConnectionGroup.Icon) async throws -> Void) {
        self.edit = edit
        self.tree = tree
        self.save = save
        _name = State(initialValue: edit.group?.name ?? "")
        _parentID = State(initialValue: edit.parent)
        _icon = State(initialValue: edit.group?.icon ?? .folder)
        _environmentTier = State(initialValue: edit.group.flatMap { EnvironmentContextStore.shared.directTier(forGroup: $0.id) })
        _linkedAPIEnvID = State(initialValue: edit.group.flatMap { EnvironmentContextStore.shared.linkedAPIEnvironment(forGroup: $0.id) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(edit.title).font(.system(size: 15, weight: .semibold))
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                GridRow {
                    Text("名称")
                    WorkbenchField(label: WorkbenchLocalization.string("分组名称", locale: locale), text: $name, placeholder: WorkbenchLocalization.string("例如：生产环境", locale: locale), autofocus: true, onSubmit: submit)
                }
                GridRow {
                    Text("父分组")
                    WorkbenchDropdown(WorkbenchLocalization.string("父分组", locale: locale), selection: $parentID, choices: tree.parentChoices(for: edit.group?.id))
                }
                GridRow {
                    Text("图标")
                    WorkbenchDropdown(label: WorkbenchLocalization.string("分组图标", locale: locale), selection: $icon, choices: ConnectionGroup.Icon.allCases.map { ($0, $0.title) }) {
                        Image(systemName: icon.symbol).foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
                    }
                }
                GridRow {
                    Text("环境等级")
                    EnvironmentTierDropdown(
                        selection: $environmentTier,
                        inherited: parentID.flatMap { tree.lineage($0)?.compactMap { EnvironmentContextStore.shared.directTier(forGroup: $0.id) }.first },
                        allowInheritLabel: parentID != nil
                    )
                }
                GridRow {
                    Text("API 环境")
                    WorkbenchDropdown(
                        WorkbenchLocalization.string("关联 API 环境", locale: locale),
                        selection: $linkedAPIEnvID,
                        choices: [(nil as UUID?, WorkbenchLocalization.string("不关联", locale: locale))]
                            + APILibrary.shared.environments.map { (Optional($0.id), $0.name) }
                    )
                }
            }.font(.system(size: 12)).disabled(saving)
            if let failure { Text(failure).font(.system(size: 11)).foregroundStyle(PanelPalette.error) }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(saving)
                WorkbenchAction(edit.group == nil ? "新建分组" : "保存分组", primary: true,
                                shortcut: .defaultAction, action: submit)
                    .disabled(saving || !validName)
            }
        }
        .padding(16).frame(width: 372).background(PanelPalette.popup)
        .interactiveDismissDisabled(saving)
    }

    private func submit() {
        guard !saving, validName else { return }
        saving = true
        failure = nil
        let input = name, parent = parentID, chosenIcon = icon
        let tier = environmentTier, apiEnv = linkedAPIEnvID
        let existingGroupID = edit.group?.id
        Task {
            defer { saving = false }
            do {
                try await save(input, parent, chosenIcon)
                if let existingGroupID {
                    EnvironmentContextStore.shared.setGroupTier(tier, for: existingGroupID)
                    EnvironmentContextStore.shared.setGroupAPIEnvironment(apiEnv, for: existingGroupID)
                } else if (tier != nil || apiEnv != nil),
                          let catalog = try? await SSHTunnelBroker.shared.findCreatedGroupID(named: input, parentID: parent) {
                    EnvironmentContextStore.shared.setGroupTier(tier, for: catalog)
                    EnvironmentContextStore.shared.setGroupAPIEnvironment(apiEnv, for: catalog)
                }
                dismiss()
            }
            catch { failure = error.localizedDescription }
        }
    }
}

struct NewWorkbenchConnection: View {
    private enum Kind: Hashable {
        case standard(WorkbenchConnectionKind), vectorDB, rdp, service(ServiceKind), native(ExternalConnectionKind)
        func title(locale: Locale) -> String {
            switch self {
            case let .standard(type): type.title
            case .vectorDB: WorkbenchLocalization.string("向量数据库", locale: locale)
            case .rdp: WorkbenchLocalization.string("远程桌面 (RDP)", locale: locale)
            case let .service(kind): kind.title
            case let .native(kind): kind.title
            }
        }
        var symbol: String {
            switch self {
            case let .standard(type): type.symbol
            case .vectorDB: "cube.transparent"
            case .rdp: ConnectionFilter.rdp.symbol
            case let .service(kind): kind.symbol
            case let .native(kind): kind.symbol
            }
        }
        func caption(locale: Locale) -> String {
            switch self {
            case let .standard(type): type.caption
            case .vectorDB: WorkbenchLocalization.string("连接 Milvus / Qdrant / Weaviate / pgvector / Elasticsearch，浏览并检索向量", locale: locale)
            case .rdp: WorkbenchLocalization.string("查看和操控远程 Windows 桌面", locale: locale)
            case let .service(kind): kind.caption
            case let .native(kind): WorkbenchLocalization.string(kind.caption, locale: locale)
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var kind: Kind?
    let ssh: ProfileDraft
    let profiles: [ConnectionProfile]
    let groups: [ConnectionGroup]
    let save: (ConnectionProfile, ConnectionCredential?) async throws -> Void
    let saveRDP: (RDPProfile) async throws -> Void
    let store: ProfileStore
    let saveService: (ServiceProfile, ServiceProfile?, ProfileStore.ServicePasswordChange) async throws -> Void
    let saveExternal: (ExternalConnectionProfile, ExternalConnectionProfile?, ProfileStore.ServicePasswordChange) async throws -> Void
    let didSaveDatabase: @MainActor (JDBCProfile) -> Void
    let didSaveVectorDB: @MainActor (VectorDBProfile) -> Void

    var body: some View {
        switch kind {
        case .standard(.ssh)?:
            ProfileEditor(draft: ssh, profiles: profiles, groups: groups, save: save, chooseKind: { kind = nil })
        case .rdp?:
            RDPProfileEditor(group: ssh.groupID, groups: groups, save: saveRDP, chooseKind: { kind = nil })
        case let .service(service)?:
            ServiceProfileEditor(kind: service, group: ssh.groupID, groups: groups, store: store,
                                 save: saveService, chooseKind: { kind = nil })
        case .standard(.database)?:
            JDBCConnectionDialog(initial: nil, group: ssh.groupID, groups: groups, didSave: didSaveDatabase, chooseKind: { kind = nil })
        case .vectorDB?:
            VectorDBConnectionDialog(initial: nil, group: ssh.groupID, groups: groups, didSave: didSaveVectorDB, chooseKind: { kind = nil })
        case let .native(protocolKind)?:
            ExternalConnectionEditor(kind: protocolKind, group: ssh.groupID, sshProfiles: profiles, groups: groups, store: store,
                                     chooseKind: { kind = nil }, save: saveExternal)
        case nil:
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("新建连接").font(.system(size: 17, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    Text("选择要连接的类型。").font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 13) {
                        section("终端与远程桌面", [.standard(.ssh), .native(.mosh), .native(.telnet), .native(.serial), .rdp, .native(.vnc)])
                        section("数据库与消息", [.standard(.database), .vectorDB] + ServiceKind.allCases.map(Kind.service))
                    }.padding(1)
                }.frame(maxHeight: 422)
                WorkbenchFormActions { WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() } }
            }.padding(16).frame(width: 540).background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        }
    }

    private func section(_ title: LocalizedStringResource, _ types: [Kind]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(PanelPalette.muted)
                .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                ForEach(types, id: \.self) { type in
                    Button { kind = type } label: {
                        HStack(spacing: 8) {
                            Image(systemName: type.symbol).font(.system(size: 15)).frame(width: 21)
                                .foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: type.title(locale: locale)).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                                Text(verbatim: type.caption(locale: locale)).font(.system(size: 10)).foregroundStyle(PanelPalette.muted).lineLimit(2)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
                        }.padding(.horizontal, 8).frame(height: 47).contentShape(Rectangle())
                    }.buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: PanelPalette.listing))
                        .help(type.caption(locale: locale))
                }
            }
        }
    }
}

struct RDPProfileEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.workbenchToast) private var toasts
    let groups: [ConnectionGroup]
    let store: ProfileStore?
    let passwordDidChange: (@MainActor () async -> Void)?
    let save: (RDPProfile) async throws -> Void
    let chooseKind: (@MainActor @Sendable () -> Void)?
    private let initial: RDPProfile?
    @State private var name: String
    @State private var host: String
    @State private var port: String
    @State private var user: String
    @State private var domain: String
    @State private var groupID: UUID?
    @State private var icon: ServerIconPreset
    @State private var sshProfileID: UUID?
    @State private var environmentTier: EnvironmentTier?
    @ObservedObject private var tunnelBroker = SSHTunnelBroker.shared
    @State private var caPEM: String?
    @State private var strictCA: Bool
    @State private var advanced: Bool
    @State private var choosingCA = false
    @State private var readingCA = false
    @State private var saving = false
    @State private var hasSavedPassword = false
    @State private var confirmPasswordRemoval = false
    @State private var passwordWorking = false
    @State private var failure: String?
    private var working: Bool { saving || readingCA || passwordWorking }

    init(initial: RDPProfile? = nil, group: UUID? = nil, groups: [ConnectionGroup],
         store: ProfileStore? = nil, passwordDidChange: (@MainActor () async -> Void)? = nil,
         save: @escaping (RDPProfile) async throws -> Void, chooseKind: (@MainActor @Sendable () -> Void)? = nil) {
        self.initial = initial
        self.groups = groups
        self.store = store
        self.passwordDidChange = passwordDidChange
        self.save = save
        self.chooseKind = chooseKind
        let groupID = initial?.groupID ?? group
        _name = State(initialValue: initial?.name ?? "")
        _host = State(initialValue: initial?.host ?? "")
        _port = State(initialValue: String(initial?.port ?? RDPProfile.defaultPort))
        _user = State(initialValue: initial?.user ?? "")
        _domain = State(initialValue: initial?.domain ?? "")
        _groupID = State(initialValue: groupID.flatMap { id in groups.contains { $0.id == id } ? id : nil })
        _icon = State(initialValue: initial?.icon ?? .desktop)
        _sshProfileID = State(initialValue: initial?.sshProfileID)
        _environmentTier = State(initialValue: initial.flatMap { EnvironmentContextStore.shared.directTier(forConnection: $0.id) })
        _caPEM = State(initialValue: initial?.caPEM)
        let strictCA = initial?.trustMode == .strictCA
        _strictCA = State(initialValue: strictCA)
        _advanced = State(initialValue: strictCA)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: ConnectionFilter.rdp.symbol).foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
                Text(initial == nil ? "新建远程桌面连接" : "编辑远程桌面连接").font(.system(size: 15, weight: .semibold))
                Spacer()
                if let chooseKind { WorkbenchAction("更换连接类型", compact: true, action: chooseKind).disabled(working) }
            }
            Text(initial == nil ? "可在首次成功登录后加密保存密码。" : "更改将在下次连接时生效。修改主机、端口、用户名或域会移除已保存的密码。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted).fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                GridRow {
                    Text("名称")
                    WorkbenchField(label: WorkbenchLocalization.string("名称", locale: locale), text: $name, placeholder: WorkbenchLocalization.string("例如：办公室电脑", locale: locale), autofocus: true)
                }
                GridRow {
                    Text("分组")
                    WorkbenchDropdown(WorkbenchLocalization.string("分组", locale: locale), selection: $groupID, choices: ConnectionGroupTree(groups).choices)
                }
                GridRow {
                    Text("环境等级")
                    EnvironmentTierDropdown(
                        selection: $environmentTier,
                        inherited: EnvironmentContextStore.shared.inheritedTier(groupID: groupID, groups: groups)
                    )
                }
                GridRow {
                    Text("图标")
                    ServerIconPicker(selection: $icon)
                }
                GridRow {
                    Text("SSH 隧道")
                    WorkbenchDropdown(
                        WorkbenchLocalization.string("SSH 隧道", locale: locale),
                        selection: $sshProfileID,
                        choices: tunnelBroker.sshChoices(
                            noneLabel: WorkbenchLocalization.string("不使用（直连）", locale: locale),
                            currentID: sshProfileID,
                            missingLabel: WorkbenchLocalization.string("绑定的 SSH 主机不存在", locale: locale)
                        )
                    )
                }
                GridRow {
                    Text("主机")
                    WorkbenchField(label: WorkbenchLocalization.string("主机", locale: locale), text: $host, placeholder: WorkbenchLocalization.string("DNS 名称、IPv4 或 IPv6", locale: locale))
                }
                GridRow {
                    Text("端口")
                    WorkbenchField(label: WorkbenchLocalization.string("端口", locale: locale), text: $port, placeholder: String(RDPProfile.defaultPort))
                }
                GridRow {
                    Text("用户名")
                    WorkbenchField(label: WorkbenchLocalization.string("用户名", locale: locale), text: $user, placeholder: WorkbenchLocalization.string("用户名、域\\用户名或用户名@域", locale: locale))
                }
                GridRow {
                    Text("域")
                    WorkbenchField(label: WorkbenchLocalization.string("域", locale: locale), text: $domain, placeholder: WorkbenchLocalization.string("可选；用户名已包含域时留空", locale: locale))
                }
            }.font(.system(size: 12)).disabled(working)
            if initial != nil, hasSavedPassword {
                HStack(spacing: 8) {
                    WorkbenchAction("复制已保存密码", compact: true, action: copyPassword)
                    WorkbenchAction("移除密码…", compact: true) { confirmPasswordRemoval = true }
                }.disabled(working)
            }
            WorkbenchExpandableSection(isExpanded: $advanced) {
                Label("服务器证书设置", systemImage: "checkmark.shield")
                    .font(.system(size: 12, weight: .medium))
            } content: {
                VStack(alignment: .leading, spacing: 8) {
                    WorkbenchCheckbox("严格 CA 验证", isOn: $strictCA)
                    Text(strictCA
                         ? "验证证书链、有效期和主机名/IP。仅在使用私有 CA 时需要导入 CA 证书。"
                         : "首次连接或证书变化时，手动核对 SHA-256 指纹。已确认的证书无需安装 CA。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    if strictCA {
                        HStack(spacing: 8) {
                            WorkbenchAction(caPEM == nil ? "选择 CA 证书…" : "更换 CA 证书…", compact: true) { choosingCA = true }
                            if caPEM != nil {
                                WorkbenchAction("移除", compact: true) { caPEM = nil; failure = nil }
                            }
                            Spacer(minLength: 0)
                            Text(readingCA ? "正在读取证书…" : caPEM == nil ? "未添加私有 CA" : "已添加 1 张私有 CA 证书")
                                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                        }
                    }
                }.padding(.top, 7).disabled(working)
            }
            if let failure {
                Text(failure).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(working)
                WorkbenchAction("保存连接", primary: true, shortcut: .defaultAction, action: submit).disabled(working)
            }
        }
        .padding(16).frame(width: 440).background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .interactiveDismissDisabled(working)
        .fileImporter(isPresented: $choosingCA, allowedContentTypes: [.item], onCompletion: loadCA)
        .task {
            await tunnelBroker.refreshSSHProfiles()
            if let initial, let store { hasSavedPassword = (try? await store.hasRDPPassword(for: initial)) == true }
        }
        .workbenchConfirm(
            title: WorkbenchLocalization.string("移除已保存的远程桌面密码？", locale: locale),
            isPresented: $confirmPasswordRemoval,
            message: WorkbenchLocalization.string("下次连接时需要重新输入密码。", locale: locale),
            confirmTitle: WorkbenchLocalization.string("移除密码", locale: locale),
            cancelTitle: WorkbenchLocalization.string("取消", locale: locale),
            destructive: true,
            onConfirm: removePassword
        )
        .onChange(of: groups.map(\.id)) { _, ids in
            if let groupID, !ids.contains(groupID) { self.groupID = nil }
        }
    }

    private func copyPassword() {
        guard let initial, let store, !working else { return }
        passwordWorking = true
        failure = nil
        Task {
            defer { passwordWorking = false }
            do {
                guard let password = try await store.readRDPPassword(for: initial) else {
                    hasSavedPassword = false
                    failure = WorkbenchLocalization.string("这条连接没有可复制的已保存密码。", locale: locale)
                    return
                }
                guard SavedPasswordClipboard.copy(password) else { failure = WorkbenchLocalization.string("未能写入剪贴板。", locale: locale); return }
                toasts?.show(.copied(WorkbenchLocalization.string("已复制密码", locale: locale)))
            } catch { failure = WorkbenchLocalization.string("无法读取已保存的远程桌面密码。", locale: locale) }
        }
    }

    private func removePassword() {
        guard let initial, let store, !working else { return }
        passwordWorking = true
        failure = nil
        Task {
            defer { passwordWorking = false }
            do {
                try await store.removeRDPPassword(for: initial)
                hasSavedPassword = false
                await passwordDidChange?()
            } catch { failure = WorkbenchLocalization.string("无法移除已保存的远程桌面密码。", locale: locale) }
        }
    }

    private func loadCA(_ result: Result<URL, Error>) {
        guard case let .success(url) = result else { failure = WorkbenchLocalization.string("无法打开所选证书。", locale: locale); return }
        readingCA = true
        failure = nil
        Task {
            defer { readingCA = false }
            do { caPEM = try await Task.detached(priority: .userInitiated) { try RDPPrivateCA.read(url) }.value }
            catch let validation as ProfileValidation { failure = validation.message }
            catch { failure = WorkbenchLocalization.string("无法读取所选证书。请确认文件可读。", locale: locale) }
        }
    }

    private func submit() {
        guard !working, !choosingCA else { return }
        let portText = port.trimmingCharacters(in: .whitespaces)
        guard !portText.isEmpty, portText.utf8.allSatisfy({ (48...57).contains($0) }), let number = UInt16(portText), number > 0 else {
            failure = WorkbenchLocalization.string("端口必须是 1 到 65535 的整数。", locale: locale)
            return
        }
        let profile = RDPProfile(id: initial?.id ?? UUID(), name: name, host: host, port: number, user: user,
                                 domain: domain, groupID: groupID, caPEM: strictCA ? caPEM : nil,
                                 trustMode: strictCA ? .strictCA : .fingerprint, icon: icon,
                                 sshProfileID: sshProfileID)
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do {
                try await save(profile)
                EnvironmentContextStore.shared.setConnectionTier(environmentTier, for: profile.id)
                dismiss()
            }
            catch { failure = error.localizedDescription }
        }
    }
}

struct ProfileEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State var draft: ProfileDraft
    let profiles: [ConnectionProfile]
    let groups: [ConnectionGroup]
    let save: (ConnectionProfile, ConnectionCredential?) async throws -> Void
    var chooseKind: (() -> Void)? = nil
    @State private var saving = false
    @State private var failure: String?
    @State private var password = ""
    @State private var passphrase = ""
    @State private var keyFile: URL?
    @State private var vaultKeyID: UUID?
    @State private var savedVaultKeyLabel: String?
    @State private var showingKeyVault = false
    @ObservedObject private var keyVault = SSHKeyVault.shared
    @State private var choosingKey = false
    @State private var environmentTier: EnvironmentTier?
    @State private var preHopProxyURL: String
    @State private var agentForwarding: Bool
    @State private var showingAdvancedNetwork: Bool

    init(draft: ProfileDraft, profiles: [ConnectionProfile], groups: [ConnectionGroup],
         save: @escaping (ConnectionProfile, ConnectionCredential?) async throws -> Void,
         chooseKind: (() -> Void)? = nil) {
        _draft = State(initialValue: draft)
        self.profiles = profiles
        self.groups = groups
        self.save = save
        self.chooseKind = chooseKind
        _environmentTier = State(initialValue: draft.editing ? EnvironmentContextStore.shared.directTier(forConnection: draft.id) : nil)
        let preHop = draft.editing ? ConnectionMetadataStore.shared.sshPreHopOptions(for: draft.id) : SSHPreHopOptions()
        _preHopProxyURL = State(initialValue: preHop.proxyURL)
        _agentForwarding = State(initialValue: preHop.agentForwarding)
        _showingAdvancedNetwork = State(initialValue: !preHop.proxyURL.isEmpty || preHop.agentForwarding)
        let boundVaultUUID = preHop.vaultKeyID.flatMap(UUID.init(uuidString:))
        let liveEntry = boundVaultUUID.flatMap { id in SSHKeyVault.shared.entries.first(where: { $0.id == id }) }
        _vaultKeyID = State(initialValue: liveEntry?.id)
        _savedVaultKeyLabel = State(initialValue: liveEntry.map { "\($0.name) · \($0.algorithm)" } ?? preHop.vaultKeyName)
    }

    private var jumpChoices: [(UUID?, String)] {
        [(nil, WorkbenchLocalization.string("无 · 直连", locale: locale))] + profiles.filter { $0.id != draft.id }
            .sorted { $0.name < $1.name }.map { (Optional($0.id), "\($0.name) · \($0.address)") }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(draft.editing ? "编辑连接" : "新建 SSH 连接").font(.system(size: 15, weight: .semibold))
                Spacer()
                if let chooseKind { WorkbenchAction("更换连接类型", compact: true, action: chooseKind).disabled(saving) }
            }
            Text("连接配置和加密凭据仅保存在此 Mac。保存时不会连接服务器。")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                GridRow {
                    Text("名称")
                    WorkbenchField(label: WorkbenchLocalization.string("名称", locale: locale), text: $draft.name, placeholder: WorkbenchLocalization.string("例如：开发服务器", locale: locale), autofocus: true)
                }
                GridRow {
                    Text("分组")
                    WorkbenchDropdown(WorkbenchLocalization.string("分组", locale: locale), selection: $draft.groupID, choices: ConnectionGroupTree(groups).choices)
                }
                GridRow {
                    Text("环境等级")
                    EnvironmentTierDropdown(
                        selection: $environmentTier,
                        inherited: EnvironmentContextStore.shared.inheritedTier(groupID: draft.groupID, groups: groups)
                    )
                }
                GridRow {
                    Text("图标")
                    ServerIconPicker(selection: $draft.icon)
                }
                GridRow {
                    Text("主机")
                    WorkbenchField(label: WorkbenchLocalization.string("主机", locale: locale), text: $draft.host, placeholder: WorkbenchLocalization.string("DNS 名称、IPv4 或 IPv6", locale: locale))
                }
                GridRow {
                    Text("端口")
                    WorkbenchField(label: WorkbenchLocalization.string("端口", locale: locale), text: $draft.port, placeholder: "22")
                }
                GridRow {
                    Text("用户名")
                    WorkbenchField(label: WorkbenchLocalization.string("用户名", locale: locale), text: $draft.user, placeholder: WorkbenchLocalization.string("SSH 用户名", locale: locale))
                }
                GridRow {
                    Text("SSH 跳板")
                    WorkbenchDropdown(WorkbenchLocalization.string("SSH 跳板", locale: locale), selection: $draft.jumpID, choices: jumpChoices)
                }
                GridRow {
                    Text("认证方式")
                    WorkbenchDropdown(WorkbenchLocalization.string("认证方式", locale: locale), selection: $draft.authentication,
                                      choices: ConnectionProfile.Authentication.allCases.map {
                        ($0, WorkbenchLocalization.string($0.title, locale: locale))
                    })
                }
                if draft.authentication == .password {
                    GridRow {
                        Text("密码")
                        WorkbenchField(label: WorkbenchLocalization.string("密码", locale: locale), text: $password,
                                       placeholder: WorkbenchLocalization.string(draft.editing ? "留空则不更改密码" : "可留空，连接时再输入", locale: locale), secure: true)
                    }
                } else if draft.authentication == .key {
                    if !keyVault.entries.isEmpty {
                        GridRow {
                            Text("保险库密钥")
                            HStack(spacing: 6) {
                                WorkbenchDropdown(
                                    WorkbenchLocalization.string("保险库密钥", locale: locale),
                                    selection: $vaultKeyID,
                                    choices: [(nil as UUID?, WorkbenchLocalization.string("不使用保险库（从文件选择）", locale: locale))]
                                        + keyVault.entries.map { (Optional($0.id), "\($0.name) · \($0.algorithm)") }
                                )
                                WorkbenchAction("密钥库…", compact: true) { showingKeyVault = true }
                            }
                        }
                    }
                    if vaultKeyID == nil {
                        GridRow {
                            Text("私钥文件")
                            HStack(spacing: 8) {
                                WorkbenchAction(keyFile == nil ? "选择文件…" : "更换文件…", compact: true) { choosingKey = true }
                                if keyVault.entries.isEmpty {
                                    WorkbenchAction("密钥保险库…", compact: true) { showingKeyVault = true }
                                }
                                HStack(spacing: 5) {
                                    if keyFile == nil, savedVaultKeyLabel != nil {
                                        WorkbenchSVGIcon("key-round", size: 12)
                                            .foregroundStyle(PanelPalette.accent)
                                    }
                                    Text(verbatim: keyFile?.lastPathComponent
                                         ?? savedVaultKeyLabel
                                         ?? WorkbenchLocalization.string(draft.editing ? "已配置加密私钥（未选择替换文件）" : "未选择", locale: locale))
                                        .foregroundStyle((keyFile == nil && savedVaultKeyLabel == nil) ? PanelPalette.muted : PanelPalette.ink)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                                .help(keyFile?.lastPathComponent ?? savedVaultKeyLabel ?? WorkbenchLocalization.string("OpenSSH / PEM / PuTTY .ppk 私钥文件", locale: locale))
                                Spacer(minLength: 0)
                            }.frame(minHeight: 28)
                        }
                        if keyFile != nil {
                            GridRow {
                                Text("私钥口令")
                                WorkbenchField(label: WorkbenchLocalization.string("私钥口令", locale: locale), text: $passphrase,
                                               placeholder: WorkbenchLocalization.string("仅在私钥有口令时填写", locale: locale), secure: true)
                            }
                        }
                    }
                    Text("支持 OpenSSH、PEM 与 PuTTY (.ppk) 格式的 Ed25519、ECDSA 和 RSA 私钥，也可在密钥保险库中直接生成密钥对。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                } else if draft.authentication == .interactive {
                    Text("核对主机后按提示输入密码或一次性验证码。不会读取已保存的密码，也不会保存本次回答。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                } else if draft.authentication == .agent {
                    Text("连接时可选择 SSH_AUTH_SOCK 或指定受信任的本机套接字（如 1Password、Secretive）。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
            }.font(.system(size: 12)).disabled(saving)
            WorkbenchExpandableSection(isExpanded: $showingAdvancedNetwork) {
                Label("前置网络代理与 Agent 转发", systemImage: "network.badge.shield.half.filled")
                    .font(.system(size: 12, weight: .medium))
            } content: {
                VStack(alignment: .leading, spacing: 8) {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                        GridRow {
                            Text("前置代理")
                            WorkbenchField(
                                label: WorkbenchLocalization.string("前置代理 URL", locale: locale),
                                text: $preHopProxyURL,
                                placeholder: "socks5://127.0.0.1:1080 或 http://proxy:8080"
                            )
                        }
                    }.font(.system(size: 12))
                    WorkbenchSwitch("启用 SSH Agent 转发 (Agent Forwarding)", isOn: $agentForwarding, compact: true)
                    Text("前置代理用于连接首跳 SSH 主机（支持 socks5:// 与 http:// CONNECT）；仅在受信任的目标主机上开启 Agent 转发。")
                        .font(.system(size: 10.5)).foregroundStyle(PanelPalette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 6)
                .disabled(saving)
            }
            if let failure { Text(failure).font(.system(size: 11)).foregroundStyle(PanelPalette.error) }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(saving)
                WorkbenchAction("保存连接", primary: true, shortcut: .defaultAction, action: submit).disabled(saving)
            }
        }
        .padding(16).frame(width: 440).background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink).interactiveDismissDisabled(saving)
        .fileImporter(isPresented: $choosingKey, allowedContentTypes: [.item]) { result in
            switch result {
            case let .success(url):
                keyFile = url
                passphrase = ""
                failure = nil
            case .failure:
                failure = WorkbenchLocalization.string("无法打开所选私钥文件。", locale: locale)
            }
        }
        .sheet(isPresented: $showingKeyVault) {
            SSHKeyVaultPanel(onSelectEntry: { entry in
                vaultKeyID = entry.id
                keyFile = nil
                passphrase = ""
                failure = nil
            })
        }
        .onChange(of: draft.authentication) {
            password = ""
            keyFile = nil
            vaultKeyID = nil
            passphrase = ""
            failure = nil
        }
    }

    private func submit() {
        guard !saving, !choosingKey else { return }
        do {
            let profile = try draft.validated()
            let password = password
            let passphrase = passphrase
            let keyFile = keyFile
            let chosenVaultKeyID = vaultKeyID
            guard profile.authentication != .password || password.utf8.count <= 4096 else {
                throw ProfileValidation(message: WorkbenchLocalization.string("密码不能超过 4096 字节。", locale: locale))
            }
            saving = true
            failure = nil
            Task {
                defer { saving = false }
                do {
                    let credential: ConnectionCredential?
                    if profile.authentication == .password {
                        credential = password.isEmpty ? nil : .password(password)
                    } else if profile.authentication == .key, let chosenVaultKeyID {
                        let vaultCred = try SSHKeyVault.shared.readCredential(id: chosenVaultKeyID)
                        try CoreBridge.validatePrivateKey(vaultCred.key, passphrase: vaultCred.passphrase)
                        credential = .privateKey(vaultCred)
                    } else if profile.authentication == .key, let keyFile {
                        credential = try await Task.detached(priority: .userInitiated) {
                            let key = try PrivateKeyCredential.readFile(keyFile, passphrase: passphrase)
                            try CoreBridge.validatePrivateKey(key.key, passphrase: key.passphrase)
                            return ConnectionCredential.privateKey(key)
                        }.value
                    } else {
                        credential = nil // The model accepts this only if the same endpoint already has a key.
                    }
                    try await save(profile, credential)
                    EnvironmentContextStore.shared.setConnectionTier(environmentTier, for: profile.id)
                    let selectedVaultEntry = chosenVaultKeyID.flatMap { id in SSHKeyVault.shared.entries.first(where: { $0.id == id }) }
                    let resolvedVaultID: String? = if profile.authentication == .key {
                        if let selectedVaultEntry { selectedVaultEntry.id.uuidString }
                        else if keyFile != nil { nil }
                        else { ConnectionMetadataStore.shared.sshPreHopOptions(for: profile.id).vaultKeyID }
                    } else { nil }
                    let resolvedVaultName: String? = if profile.authentication == .key {
                        if let selectedVaultEntry { "\(selectedVaultEntry.name) · \(selectedVaultEntry.algorithm)" }
                        else if let keyFile { keyFile.lastPathComponent }
                        else { ConnectionMetadataStore.shared.sshPreHopOptions(for: profile.id).vaultKeyName }
                    } else { nil }
                    ConnectionMetadataStore.shared.setSSHPreHopOptions(
                        SSHPreHopOptions(
                            proxyURL: preHopProxyURL.trimmingCharacters(in: .whitespacesAndNewlines),
                            agentForwarding: agentForwarding,
                            vaultKeyID: resolvedVaultID,
                            vaultKeyName: resolvedVaultName
                        ),
                        for: profile.id
                    )
                    self.password = ""
                    self.passphrase = ""
                    dismiss()
                } catch { failure = error.localizedDescription }
            }
        } catch { failure = error.localizedDescription }
    }
}
