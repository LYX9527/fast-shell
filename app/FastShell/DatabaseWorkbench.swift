import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor final class DatabaseWorkbenchModel: ObservableObject {
    let drivers = JDBCDriverStore()
    private let store = JDBCProfiles()
    @Published private(set) var profiles: [JDBCProfile] = []
    @Published private(set) var runtime: JDBCDriverStore.Status?
    @Published private(set) var statuses: [JDBCEngine: JDBCDriverStore.Status] = [:]
    @Published private(set) var kafkaDriver: JDBCDriverStore.Status?
    @Published private(set) var loadingFailure: String?
    @Published private(set) var installing: String?
    @Published private(set) var driverFailure: String?
    @Published private var inUse: Set<UUID> = []
    @Published private var kafkaInUse: Set<UUID> = []
    @Published private var testing = 0
    private var loaded = false

    var kafkaReady: Bool { kafkaDriver == .ready && runtime == .ready }
    var kafkaBusy: Bool { installing == KafkaDriverStore.title || installing == JDBCDriverStore.runtimeName }

    func canRemoveDriver(_ engine: JDBCEngine?) -> Bool {
        inUse.isEmpty && testing == 0 && installing == nil && (engine != nil || kafkaInUse.isEmpty)
    }

    func beginKafkaUse(_ id: UUID) -> Bool {
        guard !kafkaBusy else { return false }
        kafkaInUse.insert(id)
        return true
    }

    func endKafkaUse(_ id: UUID) { kafkaInUse.remove(id) }

    var kafkaInUseNow: Bool { !kafkaInUse.isEmpty }
    var canUninstallKafka: Bool { (kafkaDriver == .ready || kafkaDriver == .invalid) && installing == nil && !kafkaInUseNow }

    func uninstallKafkaDriver() async {
        guard installing == nil else { driverFailure = "请等待正在处理的驱动操作完成。"; return }
        guard !kafkaInUseNow else { driverFailure = "请断开 Kafka 连接并等待连接测试完成，再卸载驱动。"; return }
        installing = KafkaDriverStore.title
        driverFailure = nil
        defer { installing = nil }
        do { try await KafkaDriverStore.shared.uninstall() }
        catch {
            driverFailure = (error as? LocalizedError)?.errorDescription ?? "未能卸载 Kafka 驱动。请检查本机驱动目录和权限后重试。"
        }
        await refreshKafkaDriver()
    }

    func ready(_ engine: JDBCEngine) -> Bool { runtime == .ready && statuses[engine] == .ready && installing == nil }
    func setInUse(_ id: UUID, _ active: Bool) {
        if active { inUse.insert(id) } else { inUse.remove(id) }
    }

    func load() async {
        guard !loaded else { return }
        loaded = true
        do { profiles = try await store.load() }
        catch { loadingFailure = "无法读取已保存的数据库连接，未覆盖本地目录。" }
        await refreshDrivers()
    }

    func refreshDrivers() async {
        do { (runtime, statuses) = try await drivers.statuses() }
        catch { driverFailure = "无法检查本地驱动目录。" }
    }

    private func refreshKafkaDriver() async {
        kafkaDriver = (try? await KafkaDriverStore.shared.status()) ?? .invalid
    }

    func refreshKafkaComponents() async {
        runtime = (try? await drivers.status(nil)) ?? .invalid
        await refreshKafkaDriver()
    }

    func refreshManagedDrivers() async {
        await refreshDrivers()
        await refreshKafkaDriver()
    }

    func installKafkaDriver() async {
        guard installing == nil else { return }
        installing = KafkaDriverStore.title
        driverFailure = nil
        defer { installing = nil }
        do { try await KafkaDriverStore.shared.install() }
        catch { driverFailure = (error as? LocalizedError)?.errorDescription ?? "未能安装 Kafka 驱动。请检查网络、本机权限或空间。" }
        await refreshManagedDrivers()
    }

    func changeDriver(_ engine: JDBCEngine?, remove: Bool = false) async {
        guard installing == nil, !remove || canRemoveDriver(engine) else { return }
        installing = engine?.title ?? JDBCDriverStore.runtimeName
        driverFailure = nil
        defer { installing = nil }
        do {
            if remove { try await drivers.remove(engine) }
            else { try await drivers.install(engine) }
        } catch let error as JDBCError { driverFailure = error.localizedDescription }
        catch { driverFailure = "未能完成操作。请检查网络、本机权限或空间。" }
        await refreshDrivers()
    }

    func test(_ profile: JDBCProfile, enteredPassword: String, savedProfile: JDBCProfile? = nil,
              resettingToDefault: Bool = false) async throws {
        testing += 1
        defer { testing -= 1 }
        let worker = try await makeWorker(for: profile)
        let source = savedProfile.flatMap { profile.canReusePassword(from: $0, resettingToDefault: resettingToDefault) ? $0 : nil } ?? profile
        let password = try await resolvePassword(source, entered: enteredPassword)
        do {
            try await worker.connect(profile, password: password)
            if profile.isServer { _ = try await worker.databases() }
            await worker.close()
        } catch {
            await worker.close()
            throw error
        }
    }

    func save(_ profile: JDBCProfile, password: String?, removePassword: Bool = false, resettingToDefault: Bool = false) async throws {
        do {
            profiles = try await store.save(profile, password: password, removePassword: removePassword, resettingToDefault: resettingToDefault)
            loadingFailure = nil
        }
        catch let error as JDBCError { throw error }
        catch { throw JDBCError("无法保存连接。请检查本地连接目录是否可写。") }
    }

    func importConnections(_ additions: [NewJDBCConnection]) async throws {
        do { profiles = try await store.append(additions); loadingFailure = nil }
        catch let error as JDBCError { throw error }
        catch { throw JDBCError("未能写入本机数据库连接。没有导入任何条目。") }
    }

    func hasPassword(for profile: JDBCProfile) async throws -> Bool {
        try await store.hasPassword(for: profile)
    }

    func savedPassword(for profile: JDBCProfile) async throws -> String? {
        try await store.password(for: profile)
    }

    func remove(_ profile: JDBCProfile) async {
        do { profiles = try await store.remove(profile); loadingFailure = nil }
        catch { loadingFailure = "未能删除数据库连接或其加密凭据。" }
    }

    func moveConnection(_ id: UUID, to groupID: UUID?) async throws {
        do { profiles = try await store.moveConnection(id, to: groupID); loadingFailure = nil }
        catch let error as JDBCError { throw error }
        catch { throw JDBCError("未能移动数据库连接。请检查本地连接目录是否可写。") }
    }

    func ungroup(_ id: UUID) async {
        do { profiles = try await store.ungroup(id) }
        catch { loadingFailure = "未能更新数据库连接的分组。连接仍显示在「未分组」。" }
    }

    func resolvePassword(_ profile: JDBCProfile, entered: String) async throws -> String {
        if profile.engine == .sqlite { return "" }
        if !entered.isEmpty { return entered }
        return try await savedPassword(for: profile) ?? ""
    }

    func makeWorker(for profile: JDBCProfile) async throws -> JDBCSession {
        JDBCSession(try await drivers.executable(for: profile.engine))
    }
}

enum WorkbenchConnectionKind: CaseIterable, Hashable {
    case database, ssh
    var title: String { self == .database ? "数据库" : "SSH 服务器" }
    var symbol: String { self == .database ? "cylinder" : "terminal" }
    var caption: String { self == .database ? "浏览表、视图并执行 SQL" : "打开终端、SFTP 和端口转发" }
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
            .frame(width: managingDrivers ? 508 : 440, height: managingDrivers ? 420 : nil)
            .interactiveDismissDisabled(busy || managingDrivers)
    }
}

private struct JDBCConnectionEditor: View {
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
    @State private var fieldsHeight: CGFloat = 282
    @State private var host: String
    @State private var port: String
    @State private var database: String
    @State private var user: String
    @State private var tls: JDBCProfile.TLS
    @State private var trustedCA: Data?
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
        _port = State(initialValue: initial.flatMap { $0.engine.port == $0.port ? nil : String($0.port) } ?? "")
        _database = State(initialValue: initial?.database ?? "")
        _user = State(initialValue: initial?.user ?? "")
        _tls = State(initialValue: initial?.tls ?? .automatic)
        _trustedCA = State(initialValue: initial?.trustedCA)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(initial == nil ? "新建数据库连接" : "编辑数据库连接").font(.system(size: 15, weight: .semibold))
                Spacer()
                if let chooseKind { WorkbenchAction("更换连接类型", compact: true, action: chooseKind).disabled(busy) }
            }
            Text("保存仅更新此 Mac 上的配置，不会连接数据库。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            ScrollView {
                fields.disabled(busy)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { fieldsHeight = $0 }
            }
            .frame(height: min(390, fieldsHeight))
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
            if busy { WorkbenchActivityLine() }
        }
        .padding(16).frame(width: 440)
        .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { outcome in
            guard case let .success(file) = outcome else { return }
            switch filePurpose {
            case .database: database = file.path
            case .ca: selectCA(file)
            }
        }
        .onChange(of: engine) { _, _ in
            database = ""
            port = ""
            tls = .automatic
            trustedCA = nil
            message = nil
        }
        .onChange(of: tls) { _, mode in resettingToDefault = initial != nil && initial?.tls != .automatic && mode == .automatic }
        .onChange(of: trustedCA) { _, _ in message = nil }
        .onChange(of: groups.map(\.id)) { _, ids in if let group, !ids.contains(group) { self.group = nil } }
        .onChange(of: [name, host, port, database, user, tls.title, password]) { message = nil }
        .task {
            guard let initial, initial.engine != .sqlite else { return }
            do {
                let exists = try await model.hasPassword(for: initial)
                if !Task.isCancelled { savedPassword = exists }
            } catch {
                guard !Task.isCancelled, !busy, message == nil else { return }
                success = false
                message = "无法检查此连接是否已保存密码。"
            }
        }
    }

    private var fields: some View {
        VStack(spacing: 9) {
            field("数据库类型") {
                WorkbenchDropdown(label: "数据库类型", selection: $engine, choices: JDBCEngine.allCases.map { ($0, $0.title) }) {
                    Image(systemName: engine.symbol).foregroundStyle(PanelPalette.accent)
                }.disabled(initial != nil)
            }
            field("名称") { WorkbenchField(label: "名称", text: $name, placeholder: "选填，默认使用地址或文件名", autofocus: true) }
            field("分组") { WorkbenchDropdown("分组", selection: $group, choices: ConnectionGroupTree(groups).choices) }
            field("图标") { ServerIconPicker(selection: $icon) }
            if !model.ready(engine) {
                field("驱动") {
                    VStack(alignment: .leading, spacing: 5) {
                        Label(driverStatus, systemImage: "info.circle")
                            .foregroundStyle(PanelPalette.muted).fixedSize(horizontal: false, vertical: true)
                        WorkbenchAction("驱动管理", compact: true, action: showDrivers)
                    }
                }
            }
            if engine == .sqlite { fileFields } else { networkFields }
            field(nil) {
                WorkbenchAction(advanced ? "收起高级设置" : "高级设置…", compact: true) { advanced.toggle() }
            }
            if advanced { advancedFields }
        }.font(.system(size: 12))
    }

    private var fileFields: some View {
        field("数据库文件") {
            VStack(alignment: .leading, spacing: 5) {
                WorkbenchAction("选择文件…", compact: true) { chooseFile(.database) }
                Text(verbatim: database.isEmpty ? "未选择文件" : URL(fileURLWithPath: database).lastPathComponent)
                    .lineLimit(1).truncationMode(.middle).help(database)
                Text("以只读模式打开已有 SQLite 数据库。")
            }.foregroundStyle(PanelPalette.muted)
        }
    }

    private var networkFields: some View {
        Group {
            field("主机") { WorkbenchField(label: "主机", text: $host, placeholder: "DNS 名称、IPv4 或 IPv6") }
            field("端口") { WorkbenchField(label: "端口", text: $port, placeholder: String(engine.port ?? 0)) }
            field("用户名") { WorkbenchField(label: "用户名", text: $user, placeholder: "数据库用户名") }
            field("密码") {
                HStack(spacing: 6) {
                    WorkbenchField(label: "密码", text: $password, placeholder: usesSavedPassword ? "已保存，留空继续使用" : "输入数据库密码", secure: true)
                    if savedPassword {
                        WorkbenchAction("复制已保存密码", compact: true, action: copySavedPassword)
                            .fixedSize()
                            .help("复制此连接原先保存的密码，不会复制表单中尚未保存的内容。")
                    }
                }
            }
            if !password.isEmpty || !usesSavedPassword {
                field(nil) { Toggle("加密保存密码", isOn: $remember).toggleStyle(.checkbox) }
            }
            if let initial, initial.tls != .automatic, tls != .automatic, !advanced {
                field(nil) {
                    WorkbenchAction("使用默认连接方式", compact: true, action: useDefaultConnection)
                        .help("沿用当前账号；优先加密，服务器不提供时可能使用明文。")
                }
            }
        }
    }

    private var advancedFields: some View {
        Group {
            if engine != .sqlite {
                field("数据库") {
                    WorkbenchField(label: "数据库（选填）", text: $database, placeholder: "留空列出可访问的数据库")
                }
                field("连接加密") { WorkbenchDropdown("连接加密", selection: $tls, choices: tlsChoices.map { ($0, $0.title) }) }
                if tls == .verify { field("自定义 CA") { caFields } }
                if tls == .automatic || tls == .encryptOnly {
                    field(nil) {
                        Text(tls == .automatic ? "自动模式不校验服务器身份；服务器不提供加密时可能明文连接。公网连接建议验证服务器身份。"
                             : "连接会加密，但不验证服务器身份，存在中间人风险。")
                            .font(.system(size: 11)).foregroundStyle(PanelPalette.warning).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if usesSavedPassword && password.isEmpty {
                    field(nil) { Toggle("保存时移除已保存的密码", isOn: $removePassword).toggleStyle(.checkbox) }
                }
            }
        }
    }

    private var tlsChoices: [JDBCProfile.TLS] {
        engine == .mysql ? [.automatic, .verify, .encryptOnly, .local] : [.automatic, .verify, .local]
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
            Text(trustedCA == nil ? "可留空，使用默认信任库。私有 CA 支持单张 PEM 或 DER 证书。"
                 : "仅信任此连接指定的 CA，仍校验证书与主机名或 IP 是否匹配。")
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
                message = (error as? LocalizedError)?.errorDescription ?? "无法读取 CA 证书文件。"
            }
        }
    }

    private var usesSavedPassword: Bool {
        guard savedPassword, let initial, let current = try? form() else { return false }
        return current.canReusePassword(from: initial, resettingToDefault: resettingToDefault)
    }

    private func field<Content: View>(_ title: String?, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 11) {
            Text(title ?? "").frame(width: 74, alignment: .leading).padding(.top, 6).accessibilityHidden(true)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var driverStatus: String {
        if let installing = model.installing { return "正在处理 \(installing)" }
        let runtime = model.runtime.map { "Java 运行时\($0.title)" } ?? "正在检查 Java 运行时"
        let driver = model.statuses[engine].map { "\(engine.title) 驱动\($0.title)" } ?? "正在检查 \(engine.title) 驱动"
        return "\(runtime) · \(driver)"
    }

    private func form() throws -> JDBCProfile {
        let defaultName = engine == .sqlite ? URL(fileURLWithPath: database).lastPathComponent
            : ProfileDraft.normalizedHost(host.trimmingCharacters(in: .whitespaces)) ?? engine.title
        let safeName = defaultName.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let fallback = String(decoding: String(String.UnicodeScalarView(safeName)).utf8.prefix(156), as: UTF8.self)
        let title = name.trimmingCharacters(in: .whitespaces).isEmpty ? fallback : name
        let port = port.trimmingCharacters(in: .whitespaces)
        return try JDBCProfile.validate(id: id, name: title.isEmpty ? engine.title : title, engine: engine, host: host,
                                        port: port.isEmpty ? engine.port.map(String.init) ?? "" : port, database: database,
                                        user: user, tls: tls, groupID: group, trustedCA: tls == .verify ? trustedCA : nil, icon: icon)
    }

    private func copySavedPassword() {
        guard !busy, savedPassword, let initial else { return }
        message = nil
        success = false
        busy = true
        Task {
            defer { busy = false }
            do {
                // Use the saved profile and its exact credential scope, not this unsaved draft.
                guard let saved = try await model.savedPassword(for: initial) else {
                    savedPassword = false
                    message = "此连接没有可复制的已保存密码。"
                    return
                }
                guard SavedPasswordClipboard.copy(saved) else {
                    message = "未能写入剪贴板。"
                    return
                }
                message = "已将保存的密码复制到剪贴板。"
                success = true
            } catch {
                message = (error as? JDBCError)?.localizedDescription ?? "无法读取此连接已保存的密码。"
            }
        }
    }

    private func test() {
        perform { profile in
            try await model.test(profile, enteredPassword: password, savedProfile: initial, resettingToDefault: resettingToDefault)
            message = "连接成功。"
            success = true
        }
    }

    private func save() {
        perform { profile in
            try await model.save(profile, password: remember && !password.isEmpty ? password : nil,
                                 removePassword: password.isEmpty && usesSavedPassword && removePassword,
                                 resettingToDefault: resettingToDefault)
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
                catch { message = (error as? JDBCError)?.localizedDescription ?? "数据库操作未完成。" }
            }
        } catch { message = error.localizedDescription }
    }
}

enum DriverCategory: String, CaseIterable, Identifiable {
    case database = "数据库"
    case messaging = "消息服务"
    case runtime = "共享运行时"

    var id: Self { self }
}

struct DriverCenter: View {
    @EnvironmentObject private var model: DatabaseWorkbenchModel
    @Binding var category: DriverCategory
    let back: @MainActor () -> Void
    private enum Removal { case jdbc(JDBCEngine?), kafka }
    @State private var removal: Removal?

    var body: some View {
        ScrollView {
            content.frame(maxWidth: 680, alignment: .leading).padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .task { await model.refreshManagedDrivers() }
        .alert("卸载已安装组件？", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
               presenting: removal) { component in
            Button("卸载", role: .destructive) {
                Task {
                    switch component {
                    case .kafka: await model.uninstallKafkaDriver()
                    case let .jdbc(engine): await model.changeDriver(engine, remove: true)
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { component in
            switch component {
            case .kafka: Text("只卸载 FastShell 下载的 Kafka 驱动。共享 Java、数据库驱动和已保存的连接均会保留。之后可按需重新安装。")
            case let .jdbc(engine?): Text("移除 \(engine.title) 不会删除连接配置或数据库文件。")
            case .jdbc(nil): Text("数据库和 Kafka 共用 Java 运行时。移除后需重新安装才能连接，不会删除连接配置或数据。")
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("驱动管理").font(.system(size: 16, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                WorkbenchAction("返回", compact: true, action: back)
            }
            Text("打开此页只检查本机。仅在点击安装时下载，安装前会校验完整性。")
                .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
            categorySelector
            if category == .database {
                Text("JDBC 驱动需要「共享运行时」中的 Java；Redis 无需安装。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            }
            categoryContents
            if let installing = model.installing {
                Text("正在处理 \(installing)…").font(.system(size: 12)).foregroundStyle(PanelPalette.accent)
                WorkbenchActivityLine()
            }
            if let failure = model.driverFailure { Text(failure).font(.system(size: 12)).foregroundStyle(PanelPalette.error) }
            WorkbenchAction("重新检查", compact: true) { Task { await model.refreshManagedDrivers() } }
                .disabled(model.installing != nil)
        }
    }

    private var categorySelector: some View {
        HStack(spacing: 2) {
            ForEach(DriverCategory.allCases) { item in
                let selected = category == item
                Button { category = item } label: {
                    Text(item.rawValue).font(.system(size: 11, weight: selected ? .semibold : .regular))
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .padding(.horizontal, 5).frame(maxWidth: .infinity, minHeight: 23)
                }
                .buttonStyle(WorkbenchButton(ink: selected ? PanelPalette.ink : PanelPalette.muted,
                                            fill: selected ? PanelPalette.selected : .clear))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.padding(3).frame(maxWidth: 360)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("驱动分类")
    }

    private var categoryContents: some View {
        VStack(spacing: 0) {
            switch category {
            case .database:
                ForEach(JDBCEngine.allCases) { engine in
                    jdbcRow(engine, title: engine.title, detail: "\(engine.version) · Maven Central · \(engine.license)", status: model.statuses[engine])
                    DatabaseRule()
                }
                builtInRow(.redis, detail: "使用 macOS 网络框架，无需额外安装。")
            case .messaging:
                kafkaRow
                DatabaseRule()
                builtInRow(.mqtt, detail: "使用 macOS 网络框架，无需额外安装。")
            case .runtime:
                jdbcRow(nil, title: JDBCDriverStore.runtimeName, detail: "数据库 JDBC 与 Kafka 共用 · Eclipse Foundation · Apple Silicon", status: model.runtime)
            }
        }.background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 7))
    }

    private var kafkaRow: some View {
        driverRow(title: KafkaDriverStore.title, detail: "\(KafkaDriverStore.version) · Maven Central · Apache 2.0\n缺少共享 Java 运行时时，会随 Kafka 一起按需安装。", symbol: ServiceKind.kafka.symbol) {
            VStack(alignment: .trailing, spacing: 7) {
                if model.kafkaDriver == .ready, let runtime = model.runtime, runtime != .ready {
                    statusLabel("缺少可用的 Java 运行时", color: PanelPalette.warning)
                } else { driverStatus(model.kafkaDriver) }
                if !model.kafkaReady {
                    WorkbenchAction(model.kafkaDriver == .invalid ? "重新下载" : model.kafkaDriver == .ready ? "安装运行时" : "下载并安装",
                                    primary: true, compact: true) { Task { await model.installKafkaDriver() } }
                        .disabled(model.installing != nil || model.kafkaDriver == nil || model.runtime == nil || model.kafkaInUseNow)
                }
                if model.kafkaDriver == .ready || model.kafkaDriver == .invalid {
                    WorkbenchAction("卸载…", compact: true) { removal = .kafka }.disabled(!model.canUninstallKafka)
                    if model.kafkaInUseNow { statusLabel("Kafka 正在使用", color: PanelPalette.muted) }
                }
            }
        }
    }

    private func builtInRow(_ kind: ServiceKind, detail: String) -> some View {
        driverRow(title: kind.title, detail: detail, symbol: kind.symbol) {
            statusLabel("内置 · 无需下载", color: PanelPalette.good)
        }
    }

    private func jdbcRow(_ engine: JDBCEngine?, title: String, detail: String, status: JDBCDriverStore.Status?) -> some View {
        driverRow(title: title, detail: detail, symbol: engine?.symbol ?? "cpu") {
            VStack(alignment: .trailing, spacing: 7) {
                driverStatus(status)
                if status == .ready {
                    WorkbenchAction("移除…", compact: true) { removal = .jdbc(engine) }.disabled(!model.canRemoveDriver(engine))
                } else {
                    WorkbenchAction(status == .invalid ? "重新下载" : "下载并安装", primary: status == .missing, compact: true) {
                        Task { await model.changeDriver(engine) }
                    }.disabled(model.installing != nil || status == nil)
                }
            }
        }
    }

    private func driverStatus(_ status: JDBCDriverStore.Status?) -> some View {
        statusLabel(status?.title ?? "检查中", color: status == .ready ? PanelPalette.good : status == .invalid ? PanelPalette.error : PanelPalette.muted)
    }

    private func statusLabel(_ title: String, color: Color) -> some View {
        Text(title).font(.system(size: 11)).foregroundStyle(color).fixedSize()
    }

    private func driverRow<Controls: View>(title: String, detail: String, symbol: String, @ViewBuilder controls: () -> Controls) -> some View {
        let identity = HStack(alignment: .top, spacing: 9) {
            Image(systemName: symbol).foregroundStyle(PanelPalette.accent).frame(width: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title).font(.system(size: 13, weight: .semibold))
                Text(verbatim: detail).font(.system(size: 11)).foregroundStyle(PanelPalette.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
        let actions = controls()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { identity; Spacer(minLength: 12); actions }
            VStack(alignment: .leading, spacing: 8) { identity; actions.frame(maxWidth: .infinity, alignment: .trailing) }
        }.padding(.horizontal, 11).padding(.vertical, 9).frame(minHeight: 50)
    }
}

struct JDBCObjectInspector: View {
    @ObservedObject var session: DatabaseSessionModel
    @Environment(\.workbenchToast) private var toasts
    @State private var showingDDL = false
    @State private var pendingSchemaAction: DatabaseSchema.Action?
    @State private var schemaSheet: SchemaSheet?
    @State private var schemaFailure: String?

    private struct SchemaSheet: Identifiable {
        let id = UUID()
        let schema: DatabaseSchema
    }

    private var schemaDialect: DatabaseSchema.Dialect? {
        guard let object = session.object, ["TABLE", "BASE TABLE"].contains(object.type) else { return nil }
        return switch session.profile?.engine {
        case .mysql, .mariadb: .mysql
        case .postgres: .postgres
        default: nil
        }
    }

    private var canEditSchema: Bool { session.operation == nil && !session.hasWriteDraft }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: session.object == nil ? "cylinder" : "sidebar.right").foregroundStyle(PanelPalette.accent)
                Text(session.object == nil ? "连接信息" : "对象详情").font(.system(size: 12, weight: .semibold))
            }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
            DatabaseRule()
            if let object = session.object {
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: object.name).font(.system(size: 13, weight: .semibold)).lineLimit(2).help(object.name)
                    if !object.schema.isEmpty {
                        Text(verbatim: object.schema).font(.system(size: 11)).foregroundStyle(PanelPalette.muted).lineLimit(1)
                    }
                    HStack(spacing: 5) {
                        modeButton("列结构", symbol: "list.bullet", active: !showingDDL) { showingDDL = false }
                        modeButton("DDL", symbol: "doc.text", active: showingDDL) {
                            showingDDL = true
                            session.loadDefinition()
                        }.disabled(session.operation != nil && session.definition == nil)
                        Spacer(minLength: 0)
                        if showingDDL {
                            WorkbenchAction("复制 DDL", compact: true, action: copyDefinition)
                                .disabled(session.definition == nil)
                        } else if schemaDialect != nil {
                            DatabaseIconButton("plus", "新增字段") { beginSchemaEdit(.add) }
                                .disabled(!canEditSchema)
                        }
                    }
                }.padding(9)
                DatabaseRule()
                if showingDDL { ddlBody }
                else { columnBody }
                if let failure = schemaFailure ?? session.detailFailure {
                    Label(failure, systemImage: "exclamationmark.circle").font(.system(size: 11)).foregroundStyle(PanelPalette.error).padding(9)
                }
            } else { connectionDetails }
        }.background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .onChange(of: session.object) { resetInspector() }
        .onChange(of: session.inspectedDatabase) { resetInspector() }
        .onChange(of: session.definition) { _, definition in
            if let definition, let action = pendingSchemaAction { presentSchema(action, definition: definition) }
        }
        .onChange(of: session.detailFailure) { _, failure in if failure != nil { pendingSchemaAction = nil } }
        .sheet(item: $schemaSheet) { draft in
            DatabaseSchemaEditor(schema: draft.schema) { column in session.applySchema(draft.schema, column: column) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func copyDefinition() {
        guard let ddl = session.definition else { return }
        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        if clipboard.setString(ddl.text, forType: .string) {
            toasts?.show(.copied(ddl.truncated ? "已复制当前显示的 DDL（已截断）" : "已复制 DDL"))
        }
    }

    private func beginSchemaEdit(_ action: DatabaseSchema.Action) {
        guard schemaDialect != nil, canEditSchema else { return }
        schemaFailure = nil
        if let definition = session.definition { presentSchema(action, definition: definition) }
        else { pendingSchemaAction = action; session.loadDefinition() }
    }

    private func presentSchema(_ action: DatabaseSchema.Action, definition: JDBCDDL) {
        pendingSchemaAction = nil
        guard let dialect = schemaDialect, let object = session.object, let database = session.inspectedDatabase else { return }
        let namespace = dialect == .postgres ? object.schema : (object.catalog.isEmpty ? database : object.catalog)
        guard !definition.truncated,
              let schema = DatabaseSchema(dialect: dialect, namespace: namespace, table: object.name, database: database,
                                          ddl: definition.text, action: action) else {
            schemaFailure = "无法安全生成此字段变更。请查看 DDL，并在 SQL 查询中手动处理。"
            return
        }
        schemaSheet = SchemaSheet(schema: schema)
    }

    private func resetInspector() {
        showingDDL = false
        pendingSchemaAction = nil
        schemaSheet = nil
        schemaFailure = nil
    }

    @ViewBuilder private var ddlBody: some View {
        if let ddl = session.definition {
            if ddl.approximate || ddl.truncated {
                Label(ddl.approximate ? (ddl.truncated ? "按元数据重建，已截断" : "按元数据重建，不是完整备份") : "定义过长，已截断",
                      systemImage: "info.circle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.warning).padding(8)
            }
            ScrollView {
                Text(verbatim: ddl.text).font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.background(PanelPalette.listing)
        } else {
            inspectorHint(session.operation != nil ? "正在读取定义…" : "没有可显示的定义。")
        }
    }

    @ViewBuilder private var columnBody: some View {
        if let columns = session.columns, !columns.rows.isEmpty {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(columns.rows.indices, id: \.self) { index in
                        columnRow(columns.rows[index], index: index)
                    }
                }
                if columns.truncated { Text("只显示部分列").font(.system(size: 11)).foregroundStyle(PanelPalette.warning).padding(7) }
            }.background(PanelPalette.listing)
        } else { inspectorHint(session.operation != nil ? "正在读取列结构…" : "没有可显示的列。") }
    }

    private func columnRow(_ row: [JDBCCell], index: Int) -> some View {
        let name = row.first?.value ?? ""
        let comment = row.count > 4 ? row[4] : nil
        return HStack(alignment: .top, spacing: 8) {
            Text(verbatim: row.count > 3 ? row[3].value : String(index + 1))
                .font(.system(size: 10, design: .monospaced)).foregroundStyle(PanelPalette.muted).frame(width: 21, alignment: .trailing)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: name).font(.system(size: 11, weight: .medium, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(name)
                Text(verbatim: row.count > 1 ? row[1].value : "").font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(PanelPalette.accent).lineLimit(1)
                if let comment, comment.kind == .text, !comment.value.isEmpty {
                    Text(verbatim: comment.value).font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                        .lineLimit(4).textSelection(.enabled).help(comment.value)
                } else if comment?.kind == .oversized {
                    Text("备注过长").font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                }
            }
            Spacer(minLength: 1)
            if row.count > 2, row[2].value == "NO" {
                Text("NOT NULL").font(.system(size: 8, weight: .medium, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                    .fixedSize().padding(.horizontal, 4).padding(.vertical, 2)
                    .background(PanelPalette.track, in: RoundedRectangle(cornerRadius: 3))
            }
            if schemaDialect != nil, !name.isEmpty {
                WorkbenchMenuButton(label: "字段操作：\(name)", items: {
                    [WorkbenchPopupItem("编辑字段…", icon: "pencil", enabled: comment?.kind != .oversized) {
                        beginSchemaEdit(.edit(name, comment: comment?.value ?? ""))
                    }, WorkbenchPopupItem("删除字段…", icon: "trash", destructive: true) { beginSchemaEdit(.drop(name)) }]
                }) {
                    Image(systemName: "ellipsis").font(.system(size: 10, weight: .semibold)).frame(width: 19, height: 18)
                }.buttonStyle(WorkbenchButton(ink: PanelPalette.muted)).disabled(!canEditSchema)
            }
        }.padding(.horizontal, 8).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
            .background(index.isMultiple(of: 2) ? PanelPalette.listing : PanelPalette.surface)
    }

    private var connectionDetails: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                if let profile = session.profile {
                    info("类型", profile.isServer ? "\(profile.engine.title) 服务器" : profile.engine.title)
                    info("连接", profile.name)
                    if profile.engine != .sqlite {
                        info("地址", profile.address)
                        info("用户名", profile.user)
                        info("TLS", profile.tls.title)
                    }
                    if let database = session.databaseTitle { info("数据库", database) }
                    if session.connected, session.activeDatabase != nil { inspectorHint("选择表或视图，查看列结构和 DDL。") }
                }
            }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func info(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            Text(verbatim: value).font(.system(size: 12)).textSelection(.enabled)
        }
    }

    private func inspectorHint(_ message: String) -> some View {
        Text(message).font(.system(size: 12)).foregroundStyle(PanelPalette.muted).padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct DatabaseSchemaEditor: View {
    @Environment(\.dismiss) private var dismiss
    let schema: DatabaseSchema
    let apply: (DatabaseSchema.Column) -> Void
    @State private var column: DatabaseSchema.Column
    @State private var reviewing: Bool

    init(schema: DatabaseSchema, apply: @escaping (DatabaseSchema.Column) -> Void) {
        self.schema = schema
        self.apply = apply
        _column = State(initialValue: schema.initialColumn)
        _reviewing = State(initialValue: schema.action.isDrop)
    }

    var body: some View {
        let sql = schema.statements(for: column)?.joined(separator: "\n")
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(schema.action.title).font(.system(size: 15, weight: .semibold))
                Text(verbatim: "\(schema.namespace).\(schema.table)")
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                    .textSelection(.enabled).lineLimit(2)
            }
            if reviewing, let sql {
                Label(schema.action.isDrop ? "删除字段会永久移除该字段的数据。" : "确认 SQL 和目标表后执行。修改类型或约束可能影响现有数据。",
                      systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    Text(verbatim: sql).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }.frame(minHeight: 85, idealHeight: 135, maxHeight: 210).background(PanelPalette.listing)
            } else {
                field("字段名", $column.name, "例如 status", autofocus: true)
                field("数据类型", $column.type, "例如 varchar(64)")
                Toggle("允许 NULL", isOn: $column.nullable).toggleStyle(.checkbox).font(.system(size: 12))
                field("默认值（SQL）", $column.defaultSQL, "留空 = 无默认值；例如 0、'待处理'、CURRENT_TIMESTAMP")
                field("字段备注", $column.comment, "留空 = 无备注")
                if sql == nil {
                    Text("请填写有效字段名和类型，避免重名。复杂表达式或特殊字段可在 SQL 查询中处理。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
            }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }
                if reviewing {
                    if !schema.action.isDrop { WorkbenchAction("返回编辑") { reviewing = false } }
                    WorkbenchAction(schema.action.isDrop ? "确认删除字段" : "执行 SQL", primary: true) {
                        guard sql != nil else { return }
                        apply(column)
                        dismiss()
                    }.disabled(sql == nil)
                } else {
                    WorkbenchAction("预览 SQL", primary: true) { reviewing = true }.disabled(sql == nil)
                }
            }
        }.padding(16).frame(width: 520).background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
    }

    private func field(_ label: String, _ value: Binding<String>, _ hint: String, autofocus: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            WorkbenchField(label: label, text: value, placeholder: hint, autofocus: autofocus)
        }
    }
}

@MainActor private func modeButton(_ title: String, symbol: String, active: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Label(title, systemImage: symbol).font(.system(size: 11, weight: .medium)).lineLimit(1)
            .padding(.horizontal, 8).frame(height: 25).contentShape(Rectangle())
    }.buttonStyle(WorkbenchButton(ink: active ? PanelPalette.ink : PanelPalette.muted,
                                  fill: active ? PanelPalette.selected : .clear))
        .accessibilityAddTraits(active ? .isSelected : [])
}

struct DatabaseRule: View {
    var body: some View { Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true) }
}
