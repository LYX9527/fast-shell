import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Connection Create / Edit Dialog

struct VectorDBConnectionDialog: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: VectorDBWorkbenchModel

    let initial: VectorDBProfile?
    let group: UUID?
    let groups: [ConnectionGroup]
    let didSave: @MainActor (VectorDBProfile) -> Void
    var chooseKind: (@MainActor () -> Void)? = nil

    @State private var id: UUID
    @State private var engine: VectorDBEngine
    @State private var name: String
    @State private var groupID: UUID?
    @State private var icon: ServerIconPreset
    @State private var scheme: VectorDBProfile.Scheme
    @State private var host: String
    @State private var port: String
    @State private var database: String
    @State private var username: String
    @State private var secret = ""
    @State private var remember = true
    @State private var savedSecret = false
    @State private var removeSecret = false
    @State private var trustedCA: Data?
    @State private var sshProfileID: UUID?
    @State private var environmentTier: EnvironmentTier?
    @ObservedObject private var tunnelBroker = SSHTunnelBroker.shared
    @State private var pickingCA = false
    @State private var advanced = false
    @State private var fieldsHeight: CGFloat = 310
    @State private var busy = false
    @State private var message: String?
    @State private var success = false

    init(initial: VectorDBProfile?, group: UUID?, groups: [ConnectionGroup],
         didSave: @escaping @MainActor (VectorDBProfile) -> Void,
         chooseKind: (@MainActor () -> Void)? = nil) {
        self.initial = initial
        self.group = group
        self.groups = groups
        self.didSave = didSave
        self.chooseKind = chooseKind
        _id = State(initialValue: initial?.id ?? UUID())
        _engine = State(initialValue: initial?.engine ?? .milvus)
        _name = State(initialValue: initial?.name ?? "")
        let resolvedGroup = initial?.groupID ?? group
        _groupID = State(initialValue: groups.contains { $0.id == resolvedGroup } ? resolvedGroup : nil)
        _icon = State(initialValue: initial?.icon ?? .layers)
        _scheme = State(initialValue: initial?.scheme ?? .http)
        _host = State(initialValue: initial?.host ?? "")
        _port = State(initialValue: initial.map { String($0.port) } ?? "")
        _database = State(initialValue: initial?.database ?? "")
        _username = State(initialValue: initial?.username ?? "")
        _trustedCA = State(initialValue: initial?.trustedCA)
        _sshProfileID = State(initialValue: initial?.sshProfileID)
        _environmentTier = State(initialValue: initial.flatMap { EnvironmentContextStore.shared.directTier(forConnection: $0.id) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(initial == nil ? "新建向量数据库连接" : "编辑向量数据库连接")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                if let chooseKind {
                    WorkbenchAction("更换连接类型", compact: true, action: chooseKind).disabled(busy)
                }
            }
            Text(engine.connectionHint)
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            ScrollView {
                fields.disabled(busy)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { fieldsHeight = $0 }
            }
            .frame(height: min(400, fieldsHeight))
            .scrollBounceBehavior(.basedOnSize)
            if let message {
                Label(message, systemImage: success ? "checkmark.circle" : "exclamationmark.circle")
                    .foregroundStyle(success ? PanelPalette.good : PanelPalette.error)
                    .font(.system(size: 11))
                    .fixedSize(horizontal: false, vertical: true)
            }
            WorkbenchFormActions {
                WorkbenchAction("测试连接", action: test).disabled(busy)
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                WorkbenchAction("保存连接", primary: true, shortcut: .defaultAction, action: save).disabled(busy)
            }
            if busy { WorkbenchActivityLine() }
        }
        .padding(16).frame(width: 452)
        .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .interactiveDismissDisabled(busy)
        .fileImporter(isPresented: $pickingCA, allowedContentTypes: [.data]) { outcome in
            guard case let .success(file) = outcome else { return }
            selectCA(file)
        }
        .onChange(of: engine) { _, next in
            if initial == nil {
                port = ""
                username = ""
                database = ""
                if next == .pinecone {
                    scheme = .https
                    port = "443"
                }
                message = nil
            }
        }
        .onChange(of: host) { _, newValue in
            guard let parsed = VectorDBProfile.parsePastedEndpoint(newValue) else { return }
            if let parsedScheme = parsed.scheme { scheme = parsedScheme }
            else if engine == .pgvector { scheme = .https }
            host = parsed.host
            if let parsedPort = parsed.port {
                port = parsedPort
            } else if parsed.scheme == .https {
                port = String(engine.defaultTLSPort)
            }
            if engine.supportsDatabases, let parsedDB = parsed.database, database.isEmpty {
                database = parsedDB
            }
            if engine.supportsUsername, let parsedUser = parsed.username, username.isEmpty {
                username = parsedUser
            }
        }
        .onChange(of: groups.map(\.id)) { _, ids in
            if let groupID, !ids.contains(groupID) { self.groupID = nil }
        }
        .onChange(of: [name, host, port, database, username, scheme.rawValue, secret]) { message = nil }
        .task {
            await tunnelBroker.refreshSSHProfiles()
            guard let initial else { return }
            do {
                let exists = try await model.hasSecret(for: initial)
                if !Task.isCancelled { savedSecret = exists }
            } catch {
                guard !Task.isCancelled, !busy, message == nil else { return }
                success = false
                message = WorkbenchLocalization.string("无法检查此连接是否已保存凭据。", locale: locale)
            }
        }
    }

    private var fields: some View {
        VStack(spacing: 9) {
            field("引擎类型") {
                WorkbenchDropdown(label: WorkbenchLocalization.string("引擎类型", locale: locale), selection: $engine, choices: VectorDBEngine.allCases.map { ($0, $0.title) }) {
                    Image(systemName: engine.symbol).foregroundStyle(PanelPalette.accent)
                }.disabled(initial != nil)
            }
            field("名称") {
                WorkbenchField(label: WorkbenchLocalization.string("名称", locale: locale), text: $name, placeholder: WorkbenchLocalization.string("选填，默认使用主机地址", locale: locale), autofocus: true)
            }
            field("分组") {
                WorkbenchDropdown(WorkbenchLocalization.string("分组", locale: locale), selection: $groupID, choices: ConnectionGroupTree(groups).choices)
            }
            field("环境等级") {
                EnvironmentTierDropdown(
                    selection: $environmentTier,
                    inherited: EnvironmentContextStore.shared.inheritedTier(groupID: groupID, groups: groups)
                )
            }
            field("图标") { ServerIconPicker(selection: $icon) }
            field("SSH 隧道") {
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
            field("协议") {
                WorkbenchDropdown(WorkbenchLocalization.string("协议", locale: locale), selection: $scheme, choices: VectorDBProfile.Scheme.allCases.map { ($0, $0.title(for: engine)) })
            }
            field("主机") {
                WorkbenchField(label: WorkbenchLocalization.string("主机", locale: locale), text: $host, placeholder: WorkbenchLocalization.string("主机名、IP，或直接粘贴完整 Endpoint URL", locale: locale))
            }
            field("端口") {
                WorkbenchField(label: WorkbenchLocalization.string("端口", locale: locale), text: $port,
                               placeholder: scheme.isTLS && engine.defaultTLSPort != engine.defaultPort
                                   ? WorkbenchLocalization.string("\(engine.defaultTLSPort) 或 \(engine.defaultPort)", locale: locale)
                                   : String(engine.defaultPort))
            }
            if engine.supportsUsername {
                field("用户名") {
                    WorkbenchField(label: WorkbenchLocalization.string("用户名", locale: locale), text: $username, placeholder: WorkbenchLocalization.string(engine.usernamePlaceholder, locale: locale))
                }
            }
            field(engine.secretLabel) {
                HStack(spacing: 6) {
                    WorkbenchField(label: WorkbenchLocalization.string(engine.secretLabel, locale: locale), text: $secret,
                                   placeholder: usesSavedSecret ? WorkbenchLocalization.string("已保存，留空继续使用", locale: locale) : WorkbenchLocalization.string(engine.secretPlaceholder, locale: locale),
                                   secure: true)
                    if savedSecret {
                        WorkbenchAction("复制已保存凭据", compact: true, action: copySavedSecret)
                            .fixedSize()
                            .help("复制此连接原先保存的 Token 或密码。")
                    }
                }
            }
            if !secret.isEmpty || !usesSavedSecret {
                field(nil) { WorkbenchCheckbox("加密保存凭据", isOn: $remember, compact: true) }
            }
            if scheme != .https {
                field(nil) {
                    Text(scheme == .httpsInsecure ? "不会验证服务器证书。建议导入自定义 CA 并开启校验。" : "当前连接不加密，请勿在不受信的网络发送凭据。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            field(nil) {
                WorkbenchAction(advanced ? "收起高级设置" : "高级设置…", compact: true) { advanced.toggle() }
            }
            if advanced { advancedFields }
        }.font(.system(size: 12))
    }

    private var advancedFields: some View {
        Group {
            if engine.supportsDatabases {
                field("数据库") {
                    WorkbenchField(label: WorkbenchLocalization.string("数据库（选填）", locale: locale), text: $database,
                                   placeholder: WorkbenchLocalization.string("留空列出全部数据库，或指定如 \(engine.defaultDatabase)", locale: locale))
                }
            }
            if scheme == .https {
                field("自定义 CA") { caFields }
            }
            if usesSavedSecret && secret.isEmpty {
                field(nil) { WorkbenchCheckbox("保存时移除已保存的凭据", isOn: $removeSecret, compact: true) }
            }
        }
    }

    private var caFields: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                WorkbenchAction(trustedCA == nil ? "选择 CA…" : "更换 CA…", compact: true) { pickingCA = true }
                if trustedCA != nil {
                    WorkbenchAction("移除", compact: true) { trustedCA = nil }
                }
            }
            if let trustedCA {
                Text(verbatim: "SHA-256  \(JDBCCertificate.fingerprint(trustedCA))")
                    .font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
            }
            Text(trustedCA == nil ? "可留空，使用系统信任库。支持单张 PEM 或 DER 格式 CA 证书。"
                 : "仅信任此连接指定的 CA，仍校验证书与主机名匹配。")
                .font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
        }.foregroundStyle(PanelPalette.muted)
    }

    private var usesSavedSecret: Bool {
        guard savedSecret, let initial, let current = try? form() else { return false }
        return current.sharesCredentialScope(with: initial)
    }

    private func field<Content: View>(_ title: LocalizedStringResource?, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 11) {
            Text(title ?? "").fixedSize(horizontal: false, vertical: true).frame(width: 94, alignment: .leading).padding(.top, 6).accessibilityHidden(true)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func selectCA(_ url: URL) {
        busy = true
        message = nil
        success = false
        Task {
            defer { busy = false }
            do {
                trustedCA = try await Task.detached(priority: .userInitiated) {
                    try JDBCCertificate.read(readSelectedConnectionFile(url, cap: JDBCCertificate.maxFileBytes))
                }.value
            } catch {
                message = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("无法读取 CA 证书文件。", locale: locale)
            }
        }
    }

    private func form() throws -> VectorDBProfile {
        let fallbackHost = ProfileDraft.normalizedHost(host.trimmingCharacters(in: .whitespaces)) ?? engine.title
        let title = name.trimmingCharacters(in: .whitespaces).isEmpty ? fallbackHost : name
        let trimmedPort = port.trimmingCharacters(in: .whitespaces)
        let resolvedPort = trimmedPort.isEmpty ? String(scheme.isTLS ? engine.defaultTLSPort : engine.defaultPort) : trimmedPort
        return try VectorDBProfile.validate(
            id: id, name: title, engine: engine, scheme: scheme, host: host, port: resolvedPort,
            database: database, username: username, groupID: groupID,
            trustedCA: scheme == .https ? trustedCA : nil, icon: icon,
            sshProfileID: sshProfileID
        )
    }

    private func copySavedSecret() {
        guard !busy, savedSecret, let initial else { return }
        message = nil
        success = false
        busy = true
        Task {
            defer { busy = false }
            do {
                guard let saved = try await model.savedSecret(for: initial) else {
                    savedSecret = false
                    message = WorkbenchLocalization.string("此连接没有可复制的已保存凭据。", locale: locale)
                    return
                }
                guard SavedPasswordClipboard.copy(saved) else {
                    message = WorkbenchLocalization.string("未能写入剪贴板。", locale: locale)
                    return
                }
                message = WorkbenchLocalization.string("已将保存的凭据复制到剪贴板。", locale: locale)
                success = true
            } catch {
                message = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("无法读取已保存的凭据。", locale: locale)
            }
        }
    }

    private func test() {
        perform { profile in
            try await model.test(profile, enteredSecret: secret, savedProfile: initial)
            message = WorkbenchLocalization.string("连接成功。", locale: locale)
            success = true
        }
    }

    private func save() {
        perform { profile in
            try await model.save(profile, secret: remember && !secret.isEmpty ? secret : nil,
                                 removeSecret: (!secret.isEmpty && !remember) || (secret.isEmpty && usesSavedSecret && removeSecret))
            EnvironmentContextStore.shared.setConnectionTier(environmentTier, for: profile.id)
            secret = ""
            didSave(profile)
            dismiss()
        }
    }

    private func perform(_ work: @escaping @MainActor (VectorDBProfile) async throws -> Void) {
        guard !busy else { return }
        message = nil
        success = false
        do {
            let profile = try form()
            busy = true
            Task {
                defer { busy = false }
                do { try await work(profile) }
                catch { message = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("向量库操作未完成。", locale: locale) }
            }
        } catch { message = error.localizedDescription }
    }
}
