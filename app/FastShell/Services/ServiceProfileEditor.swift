import SwiftUI
import UniformTypeIdentifiers
import WorkbenchUI

struct ServiceProfileEditor: View {
    @Environment(\.locale) private var locale

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.workbenchToast) private var toasts
    @EnvironmentObject private var drivers: DatabaseWorkbenchModel
    let groups: [ConnectionGroup]
    let store: ProfileStore
    let initial: ServiceProfile?
    let save: (ServiceProfile, ServiceProfile?, ProfileStore.ServicePasswordChange) async throws -> Void
    let chooseKind: (@MainActor @Sendable () -> Void)?
    @State private var profile: ServiceProfile
    @State private var port: String
    @State private var keepAlive: String
    @State private var expiry: String
    @State private var useWill: Bool
    @State private var willTopic: String
    @State private var willPayload: String
    @State private var willQoS: UInt8
    @State private var willRetain: Bool
    @State private var kafkaOptions: KafkaOptions
    @State private var kafkaBootstrap: String
    @State private var kafkaRegistry: String
    @State private var redisOptions: RedisOptions
    @State private var mongoOptions: MongoConnectionOptions
    @State private var kubernetesOptions: KubernetesOptions
    @State private var objectStorageOptions: ObjectStorageOptions
    @State private var k8sTunnelTarget: K8sTunnelTarget?
    @State private var savedKubeProfiles: [ServiceProfile] = []
    @State private var environmentTier: EnvironmentTier?
    @ObservedObject private var tunnelBroker = SSHTunnelBroker.shared
    @State private var importingKafkaIdentity = false
    @State private var password = ""
    @State private var hasPassword = false
    @State private var removePassword = false
    @State private var working = false
    @State private var pickingCA = false
    @State private var advanced = false
    @State private var failure: String?
    @State private var testingKafka = false
    @State private var kafkaTestPassed = false

    init(kind: ServiceKind, initial: ServiceProfile? = nil, group: UUID? = nil, groups: [ConnectionGroup],
         store: ProfileStore, save: @escaping (ServiceProfile, ServiceProfile?, ProfileStore.ServicePasswordChange) async throws -> Void,
         chooseKind: (@MainActor @Sendable () -> Void)? = nil) {
        self.initial = initial
        self.groups = groups
        self.store = store
        self.save = save
        self.chooseKind = chooseKind
        let value = initial ?? ServiceProfile(kind: kind, groupID: group)
        _profile = State(initialValue: value)
        _port = State(initialValue: String(value.port))
        _keepAlive = State(initialValue: String(value.mqttKeepAlive))
        _expiry = State(initialValue: String(value.mqttSessionExpiry))
        _useWill = State(initialValue: value.mqttWill != nil)
        _willTopic = State(initialValue: value.mqttWill?.topic ?? "")
        _willPayload = State(initialValue: value.mqttWill.map { String(decoding: $0.payload, as: UTF8.self) } ?? "")
        _willQoS = State(initialValue: value.mqttWill?.qos ?? 0)
        _willRetain = State(initialValue: value.mqttWill?.retain ?? false)
        let kafka = value.kafka ?? KafkaOptions()
        _kafkaOptions = State(initialValue: kafka)
        _kafkaBootstrap = State(initialValue: kafka.additionalBootstrap.joined(separator: ", "))
        _kafkaRegistry = State(initialValue: kafka.schemaRegistry ?? "")
        _redisOptions = State(initialValue: value.redis ?? RedisOptions())
        _mongoOptions = State(initialValue: value.mongo ?? MongoConnectionOptions())
        _kubernetesOptions = State(initialValue: value.kubernetes ?? KubernetesOptions())
        _objectStorageOptions = State(initialValue: value.objectStorage ?? ObjectStorageOptions())
        _k8sTunnelTarget = State(initialValue: value.k8sTunnel)
        _environmentTier = State(initialValue: initial.flatMap { EnvironmentContextStore.shared.directTier(forConnection: $0.id) })
    }

    private var encrypted: Bool {
        switch profile.kind {
        case .kafka: return kafkaOptions.security.encrypted
        case .kubernetes: return true
        case .objectStorage: return objectStorageOptions.endpointURL.lowercased().hasPrefix("https://")
        case .mongodb: return profile.transport.encrypted || (mongoOptions.uri ?? "").hasPrefix("mongodb+srv://")
        default: return profile.transport.encrypted
        }
    }
    private var kafkaUsesPassword: Bool { kafkaOptions.security.sasl || (kafkaOptions.security == .tls && kafkaOptions.clientPKCS12 != nil) }

    var body: some View {
        editorChrome
            .onChange(of: kafkaOptions.security) { _, security in
                password = ""
                if security != .tls { kafkaOptions.clientPKCS12 = nil }
            }
            .onChange(of: kafkaOptions.mechanism) { _, _ in password = "" }
            .onChange(of: profile) { _, _ in kafkaTestPassed = false }
            .onChange(of: port) { _, _ in kafkaTestPassed = false }
            .onChange(of: kafkaOptions) { _, _ in kafkaTestPassed = false }
            .onChange(of: kafkaBootstrap) { _, _ in kafkaTestPassed = false }
            .onChange(of: kafkaRegistry) { _, _ in kafkaTestPassed = false }
            .onChange(of: password) { _, _ in kafkaTestPassed = false }
            .onChange(of: removePassword) { _, _ in kafkaTestPassed = false }
            .onChange(of: profile.transport) { old, new in
                if port == String(profile.kind.defaultPort(old)) { port = String(profile.kind.defaultPort(new)) }
            }
            .onChange(of: profile.mqttVersion) { _, version in
                if version == .v31 { profile.mqttCleanStart = true }
            }
    }

    private var editorChrome: some View {
        VStack(alignment: .leading, spacing: 12) {
            editorHeader
            editorScrollContent
            editorStatusAndActions
        }
        .padding(16)
        .frame(width: 484, height: 520)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .interactiveDismissDisabled(working)
        .fileImporter(
            isPresented: $pickingCA,
            allowedContentTypes: importingKafkaIdentity ? [.pkcs12] : [.item],
            onCompletion: receiveFile
        )
        .task {
            await tunnelBroker.refreshSSHProfiles()
            if let allServices = try? await store.serviceProfiles() {
                savedKubeProfiles = allServices.filter { $0.kind == .kubernetes }
            }
            guard let initial else { return }
            do { hasPassword = try await store.hasServicePassword(for: initial) }
            catch { failure = localized("无法检查已保存的密码。") }
        }
    }

    private var editorHeader: some View {
        HStack {
            Image(systemName: profile.kind.symbol).foregroundStyle(PanelPalette.accent)
            Text(initial == nil ? "新建 \(profile.kind.title) 连接" : "编辑 \(profile.kind.title) 连接")
                .font(.system(size: 15, weight: .semibold))
            Spacer()
            if let chooseKind {
                WorkbenchAction("更换连接类型", compact: true, action: chooseKind).disabled(working)
            }
        }
    }

    private var editorScrollContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                fields
                savedPasswordSection
                transportSecurityHintSection
                if profile.kind != .kubernetes && profile.sshProfileID == nil {
                    K8sTunnelProfileSection(kubeProfiles: savedKubeProfiles, target: $k8sTunnelTarget)
                }
                if profile.kind == .mqtt { mqttOptions }
            }
            .padding(.trailing, 8)
            .padding(.vertical, 1)
        }
        .disabled(working)
        .defaultScrollAnchor(.top)
    }

    @ViewBuilder
    private var savedPasswordSection: some View {
        if hasPassword {
            HStack {
                WorkbenchAction("复制已保存密码", compact: true, action: copyPassword)
                WorkbenchTogglePill(title: "保存时移除旧密码", isOn: $removePassword)
                    .disabled(!password.isEmpty)
            }
            .font(.system(size: 11))
            Text(profile.kind == .kafka ? "修改 Broker、认证方式、账号、证书或 CA 会清除旧密码。在线会话不会改变。" : "修改主机、端口、用户名、传输、WebSocket 路径或 CA 会清除旧密码。编辑不会改变正在运行的会话。")
                .font(.system(size: 11))
                .foregroundStyle(PanelPalette.muted)
        }
    }

    @ViewBuilder
    private var transportSecurityHintSection: some View {
        if encrypted {
            certificateOptions
        } else {
            Text("此传输未加密；密码和数据会以明文传输。请仅在可信网络中使用。")
                .font(.system(size: 11))
                .foregroundStyle(PanelPalette.muted)
        }
    }

    @ViewBuilder
    private var editorStatusAndActions: some View {
        if let failure {
            Text(failure).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
        } else if kafkaTestPassed {
            Label("已通过 Broker 健康检查，未保存草稿。", systemImage: "checkmark.circle")
                .font(.system(size: 11))
                .foregroundStyle(PanelPalette.good)
        }
        WorkbenchFormActions {
            if profile.kind == .kafka {
                WorkbenchAction(testingKafka ? "正在检查…" : "测试连接", action: testKafka)
                    .disabled(working || pickingCA)
            }
            WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(working)
            WorkbenchAction("保存连接", primary: true, shortcut: .defaultAction, action: submit).disabled(working)
        }
    }

    private var fields: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
            commonMetadataRows
            kindSpecificRows
        }
        .font(.system(size: 12))
    }

    @ViewBuilder
    private var commonMetadataRows: some View {
        GridRow { Text("名称"); WorkbenchField(label: localized("名称"), text: $profile.name, autofocus: true) }
        GridRow { Text("分组"); WorkbenchDropdown(localized("分组"), selection: $profile.groupID, choices: ConnectionGroupTree(groups).choices) }
        GridRow {
            Text("环境等级")
            EnvironmentTierDropdown(
                selection: $environmentTier,
                inherited: EnvironmentContextStore.shared.inheritedTier(groupID: profile.groupID, groups: groups)
            )
        }
        GridRow { Text("图标"); ServerIconPicker(selection: $profile.icon) }
        GridRow {
            Text("SSH 隧道")
            WorkbenchDropdown(
                localized("SSH 隧道"),
                selection: $profile.sshProfileID,
                choices: tunnelBroker.sshChoices(
                    noneLabel: localized("不使用（直连）"),
                    currentID: profile.sshProfileID,
                    missingLabel: localized("绑定的 SSH 主机不存在")
                )
            )
        }
    }

    @ViewBuilder
    private var kindSpecificRows: some View {
        switch profile.kind {
        case .mongodb:
            MongoProfileFieldsSection(
                options: $mongoOptions,
                host: $profile.host,
                port: $port,
                transport: $profile.transport,
                user: $profile.user,
                password: $password,
                hasPassword: hasPassword
            )
        case .kubernetes:
            KubernetesProfileFieldsSection(
                options: $kubernetesOptions,
                host: $profile.host,
                port: $port,
                password: $password,
                hasPassword: hasPassword
            )
        case .objectStorage:
            ObjectStorageProfileFieldsSection(
                options: $objectStorageOptions,
                user: $profile.user,
                password: $password,
                hasPassword: hasPassword
            )
        default:
            standardServiceRows
        }
    }

    @ViewBuilder
    private var standardServiceRows: some View {
        GridRow {
            Text(profile.kind == .kafka ? "Bootstrap 主机" : "主机")
            WorkbenchField(label: localized("主机"), text: $profile.host, placeholder: localized("DNS 名称或 IPv4 / IPv6"))
        }
        GridRow { Text("端口"); WorkbenchField(label: localized("端口"), text: $port) }
        if profile.kind == .redis {
            GridRow {
                Text("拓扑模式")
                WorkbenchDropdown(
                    localized("Redis 拓扑模式"),
                    selection: $redisOptions.topology,
                    choices: RedisTopologyMode.allCases.map { ($0, localized($0.title)) }
                )
            }
            if redisOptions.topology == .sentinel {
                GridRow {
                    Text("Master 名称")
                    WorkbenchField(label: localized("Sentinel Master 名称"), text: $redisOptions.sentinelMasterName, placeholder: "mymaster")
                }
            }
        }
        if profile.kind == .kafka {
            kafkaFields
        } else {
            GridRow {
                Text("传输")
                WorkbenchDropdown(localized("传输"), selection: $profile.transport, choices: profile.kind.transports.map { ($0, $0.title) })
            }
            if profile.transport.webSocket {
                GridRow { Text("路径"); WorkbenchField(label: localized("WebSocket 路径"), text: $profile.webSocketPath, placeholder: "/mqtt") }
            }
            GridRow { Text("用户名"); WorkbenchField(label: localized("用户名"), text: $profile.user, placeholder: localized("可选")) }
            GridRow { Text("密码"); WorkbenchField(label: localized("密码"), text: $password, placeholder: hasPassword ? localized("留空保留旧密码") : localized("可选 · 加密保存"), secure: true) }
        }
        if profile.kind == .mqtt {
            GridRow {
                Text("协议版本")
                WorkbenchDropdown(localized("MQTT 版本"), selection: $profile.mqttVersion, choices: MQTTVersion.allCases.map { ($0, $0.title) })
            }
            GridRow { Text("客户端 ID"); WorkbenchField(label: localized("客户端 ID"), text: $profile.mqttClientID) }
        }
    }

    @ViewBuilder private var kafkaFields: some View {
        GridRow {
            Text("备用 Bootstrap")
            WorkbenchField(label: localized("备用 Bootstrap"), text: $kafkaBootstrap, placeholder: localized("可选，多个 host:port 用逗号分隔"))
        }
        GridRow {
            Text("安全协议")
            WorkbenchDropdown(localized("Kafka 安全协议"), selection: $kafkaOptions.security,
                              choices: KafkaSecurity.allCases.map { ($0, localized($0.title)) })
        }
        if kafkaOptions.security.sasl {
            GridRow {
                Text("SASL 机制")
                WorkbenchDropdown(localized("Kafka SASL 机制"), selection: $kafkaOptions.mechanism,
                                  choices: KafkaMechanism.allCases.map { ($0, $0.rawValue) })
            }
            GridRow { Text("用户名"); WorkbenchField(label: localized("Kafka 用户名"), text: $profile.user) }
        }
        if kafkaOptions.security == .tls {
            GridRow {
                Text("客户端证书")
                HStack {
                    WorkbenchAction(kafkaOptions.clientPKCS12 == nil ? "选择 PKCS#12…" : "更换…", compact: true) {
                        importingKafkaIdentity = true
                        pickingCA = true
                    }
                    if let path = kafkaOptions.clientPKCS12 {
                        Text(URL(fileURLWithPath: path).lastPathComponent).lineLimit(1).help(path)
                        WorkbenchAction("移除", compact: true) { kafkaOptions.clientPKCS12 = nil; password = "" }
                    }
                }
            }
        }
        if kafkaUsesPassword {
            let label = localized(kafkaOptions.security.sasl ? "密码" : "证书密码")
            GridRow {
                Text(label)
                WorkbenchField(label: label, text: $password, placeholder: hasPassword ? localized("留空保留可继续使用的旧密码") : localized("加密保存"), secure: true)
            }
        }
        GridRow {
            Text("Schema Registry")
            WorkbenchField(label: localized("Schema Registry 地址"), text: $kafkaRegistry, placeholder: localized("可选 HTTP/HTTPS 地址（自动反序列化 Avro / Protobuf）"))
        }
        if !kafkaRegistry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            GridRow {
                Text("Registry 认证")
                WorkbenchDropdown(
                    localized("Schema Registry 认证"),
                    selection: Binding(
                        get: { kafkaOptions.schemaRegistryAuth ?? .none },
                        set: { kafkaOptions.schemaRegistryAuth = $0 == .none ? nil : $0 }
                    ),
                    choices: KafkaSchemaRegistryAuthKind.allCases.map { ($0, localized($0.title)) }
                )
            }
            if kafkaOptions.schemaRegistryAuth == .basic {
                GridRow {
                    Text("Registry 用户名")
                    WorkbenchField(
                        label: localized("Registry 用户名"),
                        text: Binding(get: { kafkaOptions.schemaRegistryUsername ?? "" }, set: { kafkaOptions.schemaRegistryUsername = $0 })
                    )
                }
                GridRow {
                    Text("Registry 密码")
                    WorkbenchField(
                        label: localized("Registry 密码"),
                        text: Binding(get: { kafkaOptions.schemaRegistryPassword ?? "" }, set: { kafkaOptions.schemaRegistryPassword = $0 }),
                        secure: true
                    )
                }
            } else if kafkaOptions.schemaRegistryAuth == .bearer {
                GridRow {
                    Text("Registry Token")
                    WorkbenchField(
                        label: localized("Registry Bearer Token"),
                        text: Binding(get: { kafkaOptions.schemaRegistryBearerToken ?? "" }, set: { kafkaOptions.schemaRegistryBearerToken = $0 }),
                        secure: true
                    )
                }
            }
        }
    }

    private var certificateOptions: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                WorkbenchAction(profile.caPEM == nil ? "选择私有 CA…" : "更换私有 CA…", compact: true) {
                    importingKafkaIdentity = false
                    pickingCA = true
                }
                if profile.caPEM != nil { WorkbenchAction("用系统信任", compact: true) { profile.caPEM = nil } }
            }
            Text(profile.caPEM == nil ? "验证系统信任链和主机名，不允许跳过验证。" : "仅信任所选 CA，仍验证证书有效期和主机名。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
        }
    }

    private var mqttOptions: some View {
        DisclosureGroup("MQTT 会话和遗嘱", isExpanded: $advanced) {
            VStack(alignment: .leading, spacing: 8) {
                WorkbenchTogglePill(
                    title: profile.mqttVersion == .v5 ? "清理开始 (Clean Start)" : "清理会话 (Clean Session)",
                    isOn: $profile.mqttCleanStart
                )
                .disabled(profile.mqttVersion == .v31)
                Text("此预览不恢复 Broker 已有会话的订阅或 QoS 状态。检测到旧会话时请启用清理后重试。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                WorkbenchField(label: localized("保活（秒）"), text: $keepAlive, placeholder: localized("5–600 秒"))
                if profile.mqttVersion == .v5 { WorkbenchField(label: localized("会话过期（秒）"), text: $expiry, placeholder: localized("0 · 断开时到期")) }
                WorkbenchTogglePill(title: "配置遗嘱", isOn: $useWill)
                if useWill {
                    WorkbenchField(label: localized("遗嘱主题"), text: $willTopic, placeholder: localized("遗嘱主题（不含通配符）"))
                    WorkbenchField(label: localized("遗嘱负载"), text: $willPayload, placeholder: localized("UTF-8 负载（可为空）"))
                    HStack {
                        WorkbenchDropdown(localized("遗嘱 QoS"), selection: $willQoS, choices: [0, 1, 2].map { ($0, localized("QoS \($0)")) })
                        WorkbenchTogglePill(title: "保留", isOn: $willRetain)
                    }
                    Text("意外断线时可由 Broker 发布遗嘱；主题和负载作为本地配置保存，请不要填写密钥。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
            }.padding(.top, 6)
        }.font(.system(size: 12))
    }

    private func copyPassword() {
        guard let initial, !working else { return }
        failure = nil
        working = true
        Task {
            defer { working = false }
            do {
                guard let secret = try await store.readServicePassword(for: initial), SavedPasswordClipboard.copy(secret) else {
                    failure = localized("没有可复制的密码，或未能写入剪贴板。"); return
                }
                toasts?.show(.copied(localized("已复制密码")))
            } catch { failure = localized("无法读取已保存的密码。") }
        }
    }

    private func receiveFile(_ result: Result<URL, any Error>) {
        guard importingKafkaIdentity else { importCA(result); return }
        importingKafkaIdentity = false
        guard case let .success(url) = result else { return }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, (1...1_048_576).contains(size) else {
            failure = localized("请选择 1 MiB 以内的普通 PKCS#12 文件。")
            return
        }
        kafkaOptions.clientPKCS12 = url.path
        password = ""
        failure = nil
    }

    private func importCA(_ result: Result<URL, any Error>) {
        guard case let .success(url) = result else { return }
        working = true
        failure = nil
        Task {
            defer { working = false }
            do { profile.caPEM = try await Task.detached(priority: .userInitiated) { try RDPPrivateCA.read(url) }.value }
            catch { failure = localized("无法读取 CA 证书，请选择单张 PEM 或 DER 格式的 CA 证书。") }
        }
    }

    private func draftProfile(forConnectionTest: Bool = false) throws -> ServiceProfile {
        func number<T: FixedWidthInteger>(_ text: String, as: T.Type) -> T? {
            let raw = text.trimmingCharacters(in: .whitespaces)
            return !raw.isEmpty && raw.utf8.allSatisfy { (48...57).contains($0) } ? T(raw) : nil
        }
        let parsedPort: UInt16 = {
            if profile.kind == .objectStorage || profile.kind == .kubernetes || (profile.kind == .mongodb && !(mongoOptions.uri ?? "").trimmingCharacters(in: .whitespaces).isEmpty) {
                return number(port, as: UInt16.self) ?? profile.kind.defaultPort(profile.transport)
            }
            return number(port, as: UInt16.self) ?? 0
        }()
        guard parsedPort > 0 else {
            throw ProfileValidation(message: localized("端口必须在 1 到 65535 之间。"))
        }
        var value = profile
        value.port = parsedPort
        value.k8sTunnel = (value.sshProfileID == nil && value.kind != .kubernetes) ? k8sTunnelTarget : nil
        if forConnectionTest && value.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            value.name = "Kafka"
        }
        if value.kind == .redis {
            value.redis = redisOptions
        } else if value.kind == .mongodb {
            value.mongo = mongoOptions
        } else if value.kind == .kubernetes {
            value.kubernetes = kubernetesOptions
        } else if value.kind == .objectStorage {
            value.objectStorage = objectStorageOptions
        }
        if value.kind == .kafka {
            var options = kafkaOptions
            options.additionalBootstrap = kafkaBootstrap.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            let registry = kafkaRegistry.trimmingCharacters(in: .whitespacesAndNewlines)
            options.schemaRegistry = registry.isEmpty ? nil : registry
            value.kafka = options
            value.transport = options.security.encrypted ? .tls : .tcp
        }
        if value.kind == .mqtt {
            let expirySeconds: UInt32? = value.mqttVersion == .v5 ? number(expiry, as: UInt32.self) : 0
            guard let keepAlive = number(keepAlive, as: UInt16.self), let expirySeconds else {
                throw ProfileValidation(message: localized("请输入有效的 MQTT 保活与会话过期时间。"))
            }
            value.mqttKeepAlive = keepAlive
            value.mqttSessionExpiry = expirySeconds
            let initialBytes = initial?.mqttWill?.payload
            let bytes = initialBytes.flatMap { String(decoding: $0, as: UTF8.self) == willPayload ? $0 : nil } ?? Data(willPayload.utf8)
            value.mqttWill = useWill ? MQTTWill(topic: willTopic, payload: bytes, qos: willQoS, retain: willRetain) : nil
        }
        return try value.validated()
    }

    private func testKafka() {
        guard profile.kind == .kafka, !working, !pickingCA else { return }
        kafkaTestPassed = false
        failure = nil
        let value: ServiceProfile
        do { value = try draftProfile(forConnectionTest: true) }
        catch { failure = (error as? ProfileValidation)?.message ?? localized("Kafka 配置无效。"); return }
        let connection = value.kafkaConnection
        let usePassword = kafkaUsesPassword
        let typedPassword = password
        let useSavedPassword = initial != nil && !removePassword
        let driverLease = UUID()
        guard drivers.beginKafkaUse(driverLease) else { failure = localized("请等待 Kafka 所需组件处理完成后再测试。"); return }
        working = true
        testingKafka = true
        Task {
            defer {
                drivers.endKafkaUse(driverLease)
                testingKafka = false
                working = false
            }
            do {
                var secret: String?
                if usePassword && !typedPassword.isEmpty {
                    guard typedPassword.utf8.count <= 4096, !typedPassword.utf8.contains(0),
                          value.kafka?.security.sasl != true || !typedPassword.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                        throw ProfileValidation(message: localized("Kafka 密码无效，不能包含空字符或超过 4096 字节；SASL 也不允许控制字符。"))
                    }
                    secret = typedPassword
                } else if usePassword && useSavedPassword {
                    do { secret = try await store.readServicePassword(for: value) }
                    catch ProfileStore.PasswordError.profileChanged {
                        throw ProfileValidation(message: localized("当前认证设置不能使用已保存的密码，请输入新密码。"))
                    } catch { throw ProfileValidation(message: localized("无法读取已保存的密码。")) }
                }
                var tunnelRelease: (@Sendable () -> Void)?
                defer { tunnelRelease?() }
                var testConn = connection
                if let sshID = value.sshProfileID {
                    let socksLease = try await SSHTunnelBroker.shared.acquireDynamicSOCKS5(
                        sshProfileID: sshID,
                        label: "Kafka · \(value.name)",
                        ownerID: value.id
                    )
                    tunnelRelease = { socksLease.release() }
                    testConn = KafkaConnection(
                        bootstrap: connection.bootstrap,
                        protocolName: connection.protocolName,
                        mechanismName: connection.mechanismName,
                        username: connection.username,
                        caPEM: connection.caPEM,
                        clientPKCS12: connection.clientPKCS12,
                        schemaRegistry: connection.schemaRegistry,
                        socks5Proxy: "127.0.0.1:\(socksLease.localPort)"
                    )
                }
                let rows = try await KafkaClient(connection: testConn, password: secret).request("health")
                kafkaTestPassed = rows.contains { $0.kind == "health" }
                if !kafkaTestPassed { failure = localized("没有收到有效的 Kafka 集群信息。") }
            } catch let error as ProfileValidation { failure = error.message }
            catch { failure = error.localizedDescription }
        }
    }

    private func submit() {
        guard !working, !pickingCA else { return }
        let value: ServiceProfile
        do { value = try draftProfile() }
        catch { failure = (error as? ProfileValidation)?.message ?? localized("连接配置无效。"); return }
        let change: ProfileStore.ServicePasswordChange = !password.isEmpty ? .replace(password) : (removePassword ? .remove : .keep)
        working = true
        failure = nil
        Task {
            defer { working = false }
            do {
                try await save(value, initial, change)
                EnvironmentContextStore.shared.setConnectionTier(environmentTier, for: value.id)
                password = ""
                dismiss()
            }
            catch let error as ProfileValidation { failure = error.message }
            catch { failure = localized("未保存连接。请检查本地连接目录和加密密钥是否可用。") }
        }
    }
}
