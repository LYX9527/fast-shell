import SwiftUI
import UniformTypeIdentifiers
import WorkbenchConnectors

extension JDBCEngine {
    var brandIconKey: String {
        switch self {
        case .postgres: "postgres"
        case .mysql: "mysql"
        case .mariadb: "mariadb"
        case .sqlite: "sqlite"
        case .sqlServer: "sqlserver"
        case .oracle: "oracle"
        case .clickHouse: "clickhouse"
        case .dm: "dameng"
        case .kingbase: "kingbase"
        }
    }
}

enum WorkbenchConnectionKind: CaseIterable, Hashable {
    case database, ssh
    var title: String { self == .database ? WorkbenchLocalization.string("数据库") : WorkbenchLocalization.string("SSH 服务器") }
    var symbol: String { self == .database ? "cylinder" : "terminal" }
    var caption: String { self == .database ? WorkbenchLocalization.string("浏览表、视图并执行 SQL") : WorkbenchLocalization.string("打开终端、SFTP 和端口转发") }
}

struct JDBCConnectionDialog: View {
    @Environment(\.dismiss) private var dismiss
    let initial: JDBCProfile?
    let group: UUID?
    let groups: [ConnectionGroup]
    let didSave: @MainActor (JDBCProfile) -> Void
    var chooseKind: (@MainActor () -> Void)? = nil
    @State private var busy = false
    @State private var managingDrivers = false
    @State private var driverCategory = DriverCategory.database

    var body: some View {
        JDBCConnectionEditor(initial: initial, group: group, groups: groups, busy: $busy,
                             showDrivers: { driverCategory = .database; managingDrivers = true }, cancel: { dismiss() },
                             didSave: { didSave($0); dismiss() }, chooseKind: chooseKind)
            .allowsHitTesting(!managingDrivers).disabled(managingDrivers).accessibilityHidden(managingDrivers)
            .opacity(managingDrivers ? 0 : 1)
            .overlay {
                if managingDrivers {
                    DriverCenter(category: $driverCategory, back: { managingDrivers = false })
                        .frame(width: 508, height: 420)
                }
            }
            .frame(width: managingDrivers ? 508 : 450, height: managingDrivers ? 420 : nil)
            .interactiveDismissDisabled(busy || managingDrivers)
    }
}

private struct JDBCConnectionEditor: View {
    @Environment(\.locale) private var locale
    private enum FilePurpose { case database, ca }

    @EnvironmentObject private var model: DatabaseWorkbenchModel
    let initial: JDBCProfile?
    let groups: [ConnectionGroup]
    @Binding var busy: Bool
    let showDrivers: @MainActor () -> Void
    let cancel: @MainActor () -> Void
    let didSave: @MainActor (JDBCProfile) -> Void
    let chooseKind: (@MainActor () -> Void)?
    @State private var id: UUID
    @State private var engine: JDBCEngine
    @State private var name: String
    @State private var group: UUID?
    @State private var icon: ServerIconPreset
    @State private var fieldsHeight: CGFloat = 290
    @State private var host: String
    @State private var port: String
    @State private var database: String
    @State private var user: String
    @State private var tls: JDBCProfile.TLS
    @State private var trustedCA: Data?
    @State private var sshProfileID: UUID?
    @State private var sqliteWritable: Bool
    @State private var environmentTier: EnvironmentTier?
    @State private var password = ""
    @State private var remember = true
    @State private var savedPassword = false
    @State private var removePassword = false
    @State private var picking = false
    @State private var filePurpose = FilePurpose.database
    @State private var advanced = false
    @State private var resettingToDefault = false
    @State private var message: String?
    @State private var success = false

    init(initial: JDBCProfile?, group: UUID?, groups: [ConnectionGroup], busy: Binding<Bool>,
         showDrivers: @escaping @MainActor () -> Void, cancel: @escaping @MainActor () -> Void,
         didSave: @escaping @MainActor (JDBCProfile) -> Void, chooseKind: (@MainActor () -> Void)?) {
        self.initial = initial
        self.groups = groups
        self.showDrivers = showDrivers
        self.cancel = cancel
        self.didSave = didSave
        self.chooseKind = chooseKind
        _busy = busy
        _id = State(initialValue: initial?.id ?? UUID())
        _engine = State(initialValue: initial?.engine ?? .postgres)
        _name = State(initialValue: initial?.name ?? "")
        let groupID = initial?.groupID ?? group
        _group = State(initialValue: groups.contains { $0.id == groupID } ? groupID : nil)
        _icon = State(initialValue: initial?.icon ?? .database)
        _host = State(initialValue: initial?.host ?? "")
        _port = State(initialValue: initial.flatMap { $0.engine.defaultPort(for: $0.tls) == $0.port ? nil : String($0.port) } ?? "")
        _database = State(initialValue: initial?.database ?? "")
        _user = State(initialValue: initial?.user ?? "")
        _tls = State(initialValue: initial?.tls ?? .automatic)
        _trustedCA = State(initialValue: initial?.trustedCA)
        _sshProfileID = State(initialValue: initial?.sshProfileID)
        _sqliteWritable = State(initialValue: initial?.sqliteWritable ?? false)
        _environmentTier = State(initialValue: initial.flatMap { EnvironmentContextStore.shared.directTier(forConnection: $0.id) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(initial == nil ? "新建数据库连接" : "编辑数据库连接").font(.system(size: 15, weight: .semibold))
                Spacer()
                if let chooseKind { WorkbenchAction("更换连接类型", compact: true, action: chooseKind).disabled(busy) }
            }
            Text("保存仅更新此 Mac 上的配置，不会立即连接数据库。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            ScrollView {
                fields.disabled(busy)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { fieldsHeight = $0 }
            }
            .frame(height: min(410, fieldsHeight))
            .scrollBounceBehavior(.basedOnSize)
            if let message {
                Label(message, systemImage: success ? "checkmark.circle" : "exclamationmark.circle")
                    .foregroundStyle(success ? PanelPalette.good : PanelPalette.error).font(.system(size: 11))
                    .fixedSize(horizontal: false, vertical: true)
            }
            WorkbenchFormActions {
                WorkbenchAction("测试连接", action: test).disabled(busy || !model.ready(engine))
                WorkbenchAction("取消", shortcut: .cancelAction, action: cancel).disabled(busy)
                WorkbenchAction("保存连接", primary: true, shortcut: .defaultAction, action: save).disabled(busy)
            }
            if busy || model.installing != nil { WorkbenchActivityLine() }
        }
        .padding(16).frame(width: 450)
        .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { outcome in
            guard case let .success(file) = outcome else { return }
            switch filePurpose {
            case .database: database = file.path
            case .ca: selectCA(file)
            }
        }
        .onChange(of: engine) { _, next in
            database = ""
            port = ""
            tls = next.defaultTLS
            trustedCA = nil
            if next == .sqlite { sshProfileID = nil }
            message = nil
        }
        .onChange(of: tls) { _, mode in resettingToDefault = initial != nil && initial?.tls != .automatic && mode == .automatic }
        .onChange(of: trustedCA) { _, _ in message = nil }
        .onChange(of: sshProfileID) { _, _ in message = nil }
        .onChange(of: groups.map(\.id)) { _, ids in if let group, !ids.contains(group) { self.group = nil } }
        .onChange(of: [name, host, port, database, user, tls.title, password]) { message = nil }
        .task {
            await model.refreshSSHHosts()
            guard let initial, initial.engine != .sqlite else { return }
            do {
                let exists = try await model.hasPassword(for: initial)
                if !Task.isCancelled { savedPassword = exists }
            } catch {
                guard !Task.isCancelled, !busy, message == nil else { return }
                success = false
                message = WorkbenchLocalization.string("无法检查此连接是否已保存密码。", locale: locale)
            }
        }
    }

    private var fields: some View {
        VStack(spacing: 9) {
            field("数据库类型") {
                WorkbenchDropdown(label: WorkbenchLocalization.string("数据库类型", locale: locale), selection: $engine, choices: JDBCEngine.allCases.map { ($0, $0.title(locale: locale)) }) {
                    VendorBrandIcon(engine.brandIconKey, size: 15)
                }.disabled(initial != nil)
            }
            field("名称") { WorkbenchField(label: WorkbenchLocalization.string("名称", locale: locale), text: $name, placeholder: WorkbenchLocalization.string("选填，默认使用地址或文件名", locale: locale), autofocus: true) }
            field("分组") { WorkbenchDropdown(WorkbenchLocalization.string("分组", locale: locale), selection: $group, choices: ConnectionGroupTree(groups).choices) }
            field("环境等级") {
                EnvironmentTierDropdown(
                    selection: $environmentTier,
                    inherited: EnvironmentContextStore.shared.inheritedTier(groupID: group, groups: groups)
                )
            }
            field("图标") { ServerIconPicker(selection: $icon) }
            if !model.ready(engine) {
                field("插件") {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(pluginStatusText, systemImage: "shippingbox")
                            .foregroundStyle(PanelPalette.muted).fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 6) {
                            WorkbenchAction("安装插件", primary: true, compact: true) {
                                Task {
                                    let ok = await model.installSQLPlugin()
                                    if !ok, let err = model.driverFailure {
                                        success = false
                                        message = err
                                    }
                                }
                            }.disabled(model.installing != nil)
                            WorkbenchAction("插件管理", compact: true, action: showDrivers)
                        }
                    }
                }
            }
            if engine == .sqlite { fileFields } else { networkFields }
            if engine != .sqlite {
                field(nil) {
                    WorkbenchAction(advanced ? "收起高级设置" : "高级设置…", compact: true) { advanced.toggle() }
                }
                if advanced { advancedFields }
            }
        }.font(.system(size: 12))
    }

    private var fileFields: some View {
        Group {
            field("数据库文件") {
                VStack(alignment: .leading, spacing: 5) {
                    WorkbenchAction("选择文件…", compact: true) { chooseFile(.database) }
                    Text(verbatim: database.isEmpty ? WorkbenchLocalization.string("未选择文件", locale: locale) : URL(fileURLWithPath: database).lastPathComponent)
                        .lineLimit(1).truncationMode(.middle).help(database)
                }.foregroundStyle(PanelPalette.muted)
            }
            field("写入权限") {
                VStack(alignment: .leading, spacing: 4) {
                    WorkbenchCheckbox("允许修改表格数据与执行写入 SQL", isOn: $sqliteWritable)
                    Text(sqliteWritable ? "已开启读写模式，连接后也可在工作台顶部随时切回只读保护。" : "默认以只读保护模式打开，连接后可在工作台顶部一键解锁读写。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var sshChoices: [(UUID?, String)] {
        [(nil, WorkbenchLocalization.string("不使用（直连）", locale: locale))]
            + model.sshHosts.map { ($0.id as UUID?, "\($0.name) (\($0.user)@\($0.host))") }
    }

    private var networkFields: some View {
        Group {
            field("SSH 隧道") {
                VStack(alignment: .leading, spacing: 4) {
                    WorkbenchDropdown(WorkbenchLocalization.string("SSH 隧道", locale: locale), selection: $sshProfileID, choices: sshChoices)
                    if sshProfileID != nil {
                        Text("连接数据库时将自动复用该 SSH 会话建立本地随机端口转发。")
                            .font(.system(size: 11)).foregroundStyle(PanelPalette.muted).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            field("主机") { WorkbenchField(label: WorkbenchLocalization.string("主机", locale: locale), text: $host, placeholder: WorkbenchLocalization.string("DNS 名称、IPv4 或 IPv6（隧道模式下填内网目标地址）", locale: locale)) }
            field("端口") { WorkbenchField(label: WorkbenchLocalization.string("端口", locale: locale), text: $port, placeholder: String(engine.defaultPort(for: tls) ?? 0)) }
            if engine.requiresCatalogOnConnect || engine == .dm || engine == .kingbase || engine == .sqlServer {
                field(targetLabel) {
                    WorkbenchField(label: WorkbenchLocalization.string(targetLabel, locale: locale), text: $database,
                                   placeholder: WorkbenchLocalization.string(targetPlaceholder, locale: locale))
                }
                if let hint = targetHint {
                    field(nil) {
                        Text(hint).font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            field("用户名") { WorkbenchField(label: WorkbenchLocalization.string("用户名", locale: locale), text: $user, placeholder: WorkbenchLocalization.string("数据库用户名", locale: locale)) }
            field("密码") {
                HStack(spacing: 6) {
                    WorkbenchField(label: WorkbenchLocalization.string("密码", locale: locale), text: $password, placeholder: usesSavedPassword ? WorkbenchLocalization.string("已保存，留空继续使用", locale: locale) : WorkbenchLocalization.string("输入数据库密码", locale: locale), secure: true)
                    if savedPassword {
                        WorkbenchAction("复制已保存密码", compact: true, action: copySavedPassword)
                            .fixedSize()
                            .help("复制此连接原先保存的密码，不会复制表单中尚未保存的内容。")
                    }
                }
            }
            if !password.isEmpty || !usesSavedPassword {
                field(nil) { WorkbenchCheckbox("加密保存密码", isOn: $remember) }
            }
            if let initial, initial.tls != .automatic, tls != .automatic, engine.connectionTLSModes.contains(.automatic), !advanced {
                field(nil) {
                    WorkbenchAction("使用默认连接方式", compact: true, action: useDefaultConnection)
                        .help("沿用当前账号；优先加密，服务器不提供时可能使用明文。")
                }
            }
        }
    }

    private var advancedFields: some View {
        Group {
            if !engine.requiresCatalogOnConnect && engine != .dm && engine != .kingbase && engine != .sqlServer {
                field("数据库") {
                    WorkbenchField(label: WorkbenchLocalization.string("数据库（选填）", locale: locale), text: $database, placeholder: WorkbenchLocalization.string("留空列出可访问的数据库", locale: locale))
                }
            }
            field("连接加密") {
                WorkbenchDropdown(WorkbenchLocalization.string("连接加密", locale: locale), selection: $tls,
                                  choices: engine.connectionTLSModes.map { ($0, $0.title) })
            }
            if tls == .verify && engine.acceptsCustomCA { field("自定义 CA") { caFields } }
            if tls == .automatic || tls == .encryptOnly {
                field(nil) {
                    Text(tls == .automatic ? "自动模式不强制校验服务器证书；服务器不提供加密时将回退到普通连接。公网直连建议启用证书验证或搭配 SSH 隧道。"
                         : "连接会加密，但不验证服务器身份，存在中间人风险。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.warning).fixedSize(horizontal: false, vertical: true)
                }
            }
            if usesSavedPassword && password.isEmpty {
                field(nil) { WorkbenchCheckbox("保存时移除已保存的密码", isOn: $removePassword) }
            }
        }
    }

    private var targetLabel: LocalizedStringResource {
        switch engine {
        case .oracle: "服务名"
        case .dm: "模式名"
        default: "数据库"
        }
    }

    private var targetHint: LocalizedStringResource? {
        switch engine {
        case .clickHouse: "请填写 ClickHouse 的 HTTP(S) 端口（默认 8443 或 8123）。"
        case .oracle: "请填写 Oracle 服务名（例如 FREEPDB1）。"
        default: nil
        }
    }

    private var targetPlaceholder: LocalizedStringResource {
        switch engine {
        case .oracle: "如 FREEPDB1（必填）"
        case .clickHouse: "如 default（必填）"
        case .dm: "选填，留空列出所有模式"
        default: "选填，留空列出可访问的数据库"
        }
    }

    private func useDefaultConnection() {
        tls = .automatic
        resettingToDefault = true
    }

    private var caFields: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                WorkbenchAction(trustedCA == nil ? "选择 CA…" : "更换 CA…", compact: true) { chooseFile(.ca) }
                if trustedCA != nil {
                    WorkbenchAction("移除", compact: true) { trustedCA = nil }
                }
            }
            if let trustedCA {
                Text(verbatim: "SHA-256  \(JDBCCertificate.fingerprint(trustedCA))")
                    .font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
            }
            Text(trustedCA == nil ? "可留空，使用 macOS 系统信任库。私有 CA 支持单张 PEM 或 DER 证书。"
                 : "仅信任此连接指定的 CA，仍校验证书与目标主机名或 IP 是否匹配。")
                .font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
        }.foregroundStyle(PanelPalette.muted)
    }

    private func chooseFile(_ purpose: FilePurpose) {
        filePurpose = purpose
        picking = true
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
                message = (error as? JDBCError)?.workbenchDescription(locale: locale) ?? WorkbenchLocalization.string("无法读取 CA 证书文件。", locale: locale)
            }
        }
    }

    private var usesSavedPassword: Bool {
        guard savedPassword, let initial, let current = try? form() else { return false }
        return current.canReusePassword(from: initial, resettingToDefault: resettingToDefault)
    }

    private func field<Content: View>(_ title: LocalizedStringResource?, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 11) {
            Text(title ?? "").fixedSize(horizontal: false, vertical: true).frame(width: 94, alignment: .leading).padding(.top, 6).accessibilityHidden(true)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var pluginStatusText: String {
        if let installing = model.installing { return WorkbenchLocalization.string("正在安装 \(installing)…", locale: locale) }
        return WorkbenchLocalization.string("未安装关系型数据库插件", locale: locale)
    }

    private func form() throws -> JDBCProfile {
        let defaultName = engine == .sqlite ? URL(fileURLWithPath: database).lastPathComponent
            : ProfileDraft.normalizedHost(host.trimmingCharacters(in: .whitespaces)) ?? engine.title
        let safeName = defaultName.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let fallback = String(decoding: String(String.UnicodeScalarView(safeName)).utf8.prefix(156), as: UTF8.self)
        let title = name.trimmingCharacters(in: .whitespaces).isEmpty ? fallback : name
        let port = port.trimmingCharacters(in: .whitespaces)
        return try JDBCProfile.validate(id: id, name: title.isEmpty ? engine.title : title, engine: engine, host: host,
                                        port: port.isEmpty ? engine.defaultPort(for: tls).map(String.init) ?? "" : port, database: database,
                                        user: user, tls: tls, groupID: group, trustedCA: tls == .verify ? trustedCA : nil,
                                        icon: icon, sshProfileID: engine == .sqlite ? nil : sshProfileID,
                                        sqliteWritable: engine == .sqlite ? sqliteWritable : false)
    }

    private func copySavedPassword() {
        guard !busy, savedPassword, let initial else { return }
        message = nil
        success = false
        busy = true
        Task {
            defer { busy = false }
            do {
                guard let saved = try await model.savedPassword(for: initial) else {
                    savedPassword = false
                    message = WorkbenchLocalization.string("此连接没有可复制的已保存密码。", locale: locale)
                    return
                }
                guard SavedPasswordClipboard.copy(saved) else {
                    message = WorkbenchLocalization.string("未能写入剪贴板。", locale: locale)
                    return
                }
                message = WorkbenchLocalization.string("已将保存的密码复制到剪贴板。", locale: locale)
                success = true
            } catch {
                message = (error as? JDBCError)?.workbenchDescription(locale: locale) ?? WorkbenchLocalization.string("无法读取此连接已保存的密码。", locale: locale)
            }
        }
    }

    private func test() {
        perform { profile in
            try await model.test(profile, enteredPassword: password, savedProfile: initial, resettingToDefault: resettingToDefault)
            message = WorkbenchLocalization.string("连接成功。", locale: locale)
            success = true
        }
    }

    private func save() {
        perform { profile in
            try await model.save(profile, password: remember && !password.isEmpty ? password : nil,
                                 removePassword: password.isEmpty && usesSavedPassword && removePassword,
                                 resettingToDefault: resettingToDefault)
            EnvironmentContextStore.shared.setConnectionTier(environmentTier, for: profile.id)
            password = ""
            didSave(profile)
        }
    }

    private func perform(_ work: @escaping @MainActor (JDBCProfile) async throws -> Void) {
        guard !busy else { return }
        message = nil
        success = false
        do {
            let profile = try form()
            busy = true
            Task {
                defer { busy = false }
                do { try await work(profile) }
                catch { message = (error as? JDBCError)?.workbenchDescription(locale: locale) ?? WorkbenchLocalization.string("数据库操作未完成。", locale: locale) }
            }
        } catch { message = (error as? JDBCError)?.workbenchDescription(locale: locale) ?? error.localizedDescription }
    }
}
