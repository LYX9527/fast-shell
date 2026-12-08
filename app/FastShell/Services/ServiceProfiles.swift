import CryptoKit
import Foundation
import SQLite3

enum ServiceKind: String, CaseIterable, Codable, Sendable {
    case redis, mqtt, kafka

    var title: String { switch self { case .redis: WorkbenchLocalization.string("Redis"); case .mqtt: WorkbenchLocalization.string("MQTT"); case .kafka: WorkbenchLocalization.string("Kafka") } }
    var symbol: String {
        switch self { case .redis: "memorychip"; case .mqtt: "antenna.radiowaves.left.and.right"; case .kafka: "point.3.connected.trianglepath.dotted" }
    }
    var icon: ServerIconPreset { switch self { case .redis: .layers; case .mqtt: .satelliteDish; case .kafka: .workflow } }
    var caption: String {
        switch self {
        case .redis: WorkbenchLocalization.string("浏览键、编辑数据和查看服务器信息")
        case .mqtt: WorkbenchLocalization.string("连接 Broker，发布、订阅和检查消息")
        case .kafka: WorkbenchLocalization.string("查看 Broker、主题、分区消息和消费组")
        }
    }
    var transports: [ServiceTransport] { self == .mqtt ? ServiceTransport.allCases : [.tcp, .tls] }

    func defaultPort(_ transport: ServiceTransport) -> UInt16 {
        if self == .redis { return transport == .tls ? 6380 : 6379 }
        if self == .kafka { return 9092 }
        switch transport {
        case .tcp: return 1883
        case .tls: return 8883
        case .ws: return 8083
        case .wss: return 8084
        }
    }
}

enum ServiceTransport: String, CaseIterable, Codable, Sendable {
    case tcp, tls, ws, wss

    var title: String {
        switch self {
        case .tcp: WorkbenchLocalization.string("TCP")
        case .tls: WorkbenchLocalization.string("TLS")
        case .ws: WorkbenchLocalization.string("WebSocket (WS)")
        case .wss: WorkbenchLocalization.string("WebSocket (WSS)")
        }
    }

    var encrypted: Bool { self == .tls || self == .wss }
    var webSocket: Bool { self == .ws || self == .wss }
}

enum MQTTVersion: String, CaseIterable, Codable, Sendable {
    case v31, v311, v5

    var title: String { switch self { case .v31: "3.1"; case .v311: "3.1.1"; case .v5: "5.0" } }
    var level: UInt8 { switch self { case .v31: 3; case .v311: 4; case .v5: 5 } }
}

struct MQTTSubscription: Identifiable, Sendable {
    static let limit = 128
    let filter: String
    let qos: UInt8

    // MQTT compares topic bytes, not canonically equivalent Swift Strings.
    var id: Data { Data(filter.utf8) }
}

struct MQTTWill: Equatable, Codable, Sendable {
    let topic: String
    let payload: Data
    let qos: UInt8
    let retain: Bool
}

enum KafkaSecurity: String, CaseIterable, Codable, Sendable {
    case plaintext = "PLAINTEXT", tls = "SSL", saslPlaintext = "SASL_PLAINTEXT", saslTLS = "SASL_SSL"

    var encrypted: Bool { self == .tls || self == .saslTLS }
    var sasl: Bool { self == .saslPlaintext || self == .saslTLS }
    var title: LocalizedStringResource {
        switch self {
        case .plaintext: "PLAINTEXT（无加密）"
        case .tls: "SSL / TLS"
        case .saslPlaintext: "SASL_PLAINTEXT（无加密）"
        case .saslTLS: "SASL_SSL / SASL + TLS"
        }
    }
}

enum KafkaMechanism: String, CaseIterable, Codable, Sendable {
    case plain = "PLAIN", scram256 = "SCRAM-SHA-256", scram512 = "SCRAM-SHA-512"
}

struct KafkaOptions: Codable, Equatable, Sendable {
    var security = KafkaSecurity.plaintext
    var mechanism = KafkaMechanism.scram256
    var additionalBootstrap: [String] = []
    var clientPKCS12: String?
    var schemaRegistry: String?

    static func normalizedBootstrap(_ endpoint: String) -> String? {
        let source = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let separator = source.lastIndex(of: ":") else { return nil }
        let hostname = String(source[..<separator])
        let number = source[source.index(after: separator)...]
        guard (hostname.hasPrefix("[") && hostname.hasSuffix("]")) || !hostname.contains(":"),
              !number.isEmpty, number.utf8.allSatisfy({ (48...57).contains($0) }),
              let port = UInt16(number), port > 0, let host = ProfileDraft.normalizedHost(hostname) else { return nil }
        return "\(host.contains(":") ? "[\(host)]" : host):\(port)"
    }

    static func registryURL(_ source: String) -> String? {
        guard source.utf8.count <= 2048, !source.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let parts = URLComponents(string: source), let host = parts.host?.lowercased(),
              let scheme = parts.scheme?.lowercased(), parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, parts.port.map({ (1...65_535).contains($0) }) != false,
              scheme == "https" || (scheme == "http" && ["127.0.0.1", "[::1]", "::1"].contains(host)),
              let url = parts.url else { return nil }
        return url.absoluteString
    }
}

struct KafkaConnection: Sendable {
    let bootstrap: String
    let protocolName: String
    let mechanismName: String
    let username: String
    let caPEM: String?
    let clientPKCS12: String?
    let schemaRegistry: String?
}

struct ServiceProfile: Identifiable, Equatable, Codable, Sendable {
    var id = UUID()
    let kind: ServiceKind
    var name = ""
    var host = ""
    var port: UInt16
    var user = ""
    var transport: ServiceTransport = .tcp
    var webSocketPath = "/mqtt"
    var caPEM: String?
    var groupID: UUID?
    var icon: ServerIconPreset
    var mqttVersion: MQTTVersion = .v5
    var mqttClientID = "fs" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(16)
    var mqttCleanStart = true
    var mqttKeepAlive: UInt16 = 30
    var mqttSessionExpiry: UInt32 = 0
    var mqttWill: MQTTWill?
    var kafka: KafkaOptions?

    init(kind: ServiceKind, groupID: UUID? = nil) {
        self.kind = kind
        self.port = kind.defaultPort(.tcp)
        self.icon = kind.icon
        self.groupID = groupID
    }

    var endpoint: String { "\(host.contains(":") ? "[\(host)]" : host):\(port)" }
    var address: String { "\(transport.rawValue)://\(endpoint)\(transport.webSocket ? webSocketPath : "")" }

    var kafkaConnection: KafkaConnection {
        let options = kafka ?? KafkaOptions()
        return KafkaConnection(bootstrap: ([endpoint] + options.additionalBootstrap).joined(separator: ","),
                               protocolName: options.security.rawValue,
                               mechanismName: options.security.sasl ? options.mechanism.rawValue : "",
                               username: options.security.sasl ? user : "", caPEM: options.security.encrypted ? caPEM : nil,
                               clientPKCS12: options.security == .tls ? options.clientPKCS12 : nil,
                               schemaRegistry: options.schemaRegistry)
    }

    func validated() throws -> Self {
        var result = self
        result.name = name.trimmingCharacters(in: .whitespaces)
        guard !result.name.isEmpty, Self.text(result.name, max: 160) else {
            throw ProfileValidation(message: WorkbenchLocalization.string("请输入有效的连接名称（最多 160 字节）。"))
        }
        guard let hostname = ProfileDraft.normalizedHost(host.trimmingCharacters(in: .whitespaces)), port > 0 else {
            throw ProfileValidation(message: WorkbenchLocalization.string("请输入 DNS 名称或 IP 地址，端口为 1 到 65535。"))
        }
        result.host = hostname
        guard Self.text(user, max: 1024), kind.transports.contains(transport) else {
            throw ProfileValidation(message: WorkbenchLocalization.string("用户名或传输配置无效。"))
        }
        if transport.webSocket {
            let path = webSocketPath
            guard path.hasPrefix("/"), !path.hasPrefix("//"), path.utf8.count <= 2048,
                  path.utf8.allSatisfy({ (33...126).contains($0) && $0 != 35 && $0 != 63 && $0 != 92 }),
                  Self.webSocketURL(host: hostname, port: port, transport: transport, path: path) != nil else {
                throw ProfileValidation(message: WorkbenchLocalization.string("请输入以 / 开头的 WebSocket 路径，不包含查询参数、片段、反斜杠或空格。"))
            }
        } else { result.webSocketPath = "/mqtt" }
        if kind == .kafka {
            var options = kafka ?? KafkaOptions()
            // Avoid accidentally downgrading a TLS profile if its stored mode changes.
            result.transport = options.security.encrypted ? .tls : .tcp
            if options.security.sasl {
                guard !user.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw ProfileValidation(message: WorkbenchLocalization.string("请输入 Kafka SASL 用户名。"))
                }
            } else {
                result.user = ""
                options.mechanism = .scram256
            }
            guard options.additionalBootstrap.count <= 15,
                  options.additionalBootstrap.allSatisfy({ $0.utf8.count <= 300 }) else {
                throw ProfileValidation(message: WorkbenchLocalization.string("最多可配置 16 个 Kafka Bootstrap 地址。"))
            }
            var endpoints = Set([result.endpoint])
            options.additionalBootstrap = try options.additionalBootstrap.compactMap { item in
                guard let endpoint = KafkaOptions.normalizedBootstrap(item) else {
                    throw ProfileValidation(message: WorkbenchLocalization.string("备用 Bootstrap 请使用 host:port 或 [IPv6]:port。"))
                }
                return endpoints.insert(endpoint).inserted ? endpoint : nil
            }
            if options.security != .tls { options.clientPKCS12 = nil }
            if let path = options.clientPKCS12,
               !path.hasPrefix("/") || path.utf8.count > 4096 || !Self.text(path, max: 4096) {
                throw ProfileValidation(message: WorkbenchLocalization.string("请选择本机的 PKCS#12 客户端证书文件。"))
            }
            if let registry = options.schemaRegistry {
                guard let safe = KafkaOptions.registryURL(registry) else {
                    throw ProfileValidation(message: WorkbenchLocalization.string("Schema Registry 必须使用 HTTPS（本机回环可用 HTTP），不含账号、密码、查询或片段。"))
                }
                options.schemaRegistry = safe
            }
            result.kafka = options
        } else { result.kafka = nil }
        if result.transport.encrypted { result.caPEM = try caPEM.map(RDPPrivateCA.validatePEM) }
        else { result.caPEM = nil }
        if kind == .mqtt {
            guard !mqttClientID.isEmpty, Self.text(mqttClientID, max: mqttVersion == .v31 ? 23 : 1024),
                  mqttVersion != .v31 || mqttClientID.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }),
                  (5...600).contains(mqttKeepAlive) else {
                throw ProfileValidation(message: WorkbenchLocalization.string("MQTT 客户端 ID 无效，或保活时间不在 5 到 600 秒之间。"))
            }
            if mqttVersion == .v31 && !mqttCleanStart {
                throw ProfileValidation(message: WorkbenchLocalization.string("MQTT 3.1 必须启用清理会话。"))
            }
            if mqttVersion != .v5 { result.mqttSessionExpiry = 0 }
            if let will = mqttWill {
                guard !will.topic.isEmpty, Self.text(will.topic, max: 4096), !will.topic.contains("#"), !will.topic.contains("+"),
                      will.payload.count <= 32 * 1024, will.qos <= 2 else {
                    throw ProfileValidation(message: WorkbenchLocalization.string("遗嘱需使用不含通配符的主题，有效 QoS，且负载不超过 32 KiB。"))
                }
            }
        }
        return result
    }

    private static func text(_ input: String, max: Int) -> Bool {
        input.utf8.count <= max && !input.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func webSocketURL(host: String, port: UInt16, transport: ServiceTransport, path: String) -> URL? {
        let address = host.contains(":") ? "[\(host)]" : host
        return URL(string: "\(transport.rawValue)://\(address):\(port)\(path)", encodingInvalidCharacters: false)
    }

    /// Use a stable, byte-exact scope. Repointing a profile never sends filters
    /// saved for its old endpoint or broker identity to the new one.
    var mqttSubscriptionBinding: Data {
        var scope = Data("FastShell MQTT subscriptions v1:".utf8)
        scope.append(passwordBinding)
        scope.append(Data(":\(mqttVersion.rawValue):\(mqttClientID)".utf8))
        return Data(SHA256.hash(data: scope))
    }

    /// Changing protocol, destination, identity or trust invalidates the stored secret.
    fileprivate var passwordBinding: Data {
        var fields = ["FastShell service password v1", kind.rawValue, id.uuidString, transport.rawValue,
                      host, String(port), user, webSocketPath, caPEM ?? ""]
        if kind == .kafka {
            let connection = kafkaConnection
            fields += [connection.bootstrap, connection.protocolName, connection.mechanismName, connection.clientPKCS12 ?? ""]
        }
        return fields.reduce(into: Data()) { bytes, field in
            bytes.append(Data("\(field.utf8.count):".utf8))
            bytes.append(Data(field.utf8))
        }
    }
}

extension ProfileStore {
    enum ServicePasswordChange { case keep, replace(String), remove }

    func serviceProfiles() throws -> [ServiceProfile] {
        try withDatabase { database, _ in
            guard try hasServiceTable(on: database) else { return [] }
            return try readServices(on: database)
        }
    }

    func saveServiceProfile(_ input: ServiceProfile, editing original: ServiceProfile?,
                            password change: ServicePasswordChange) throws -> [ServiceProfile] {
        let profile = try input.validated()
        return try withDatabase { database, url in
            try transaction(on: database) {
                try ensureServiceTable(on: database)
                let stored = try readServices(on: database, id: profile.id).first
                guard stored == original, stored == nil || stored?.kind == profile.kind else {
                    throw ProfileValidation(message: WorkbenchLocalization.string("连接已在另一个窗口修改或移除。请重新打开编辑对话框。"))
                }
                let sealed: Data?
                switch change {
                case .keep:
                    sealed = try stored?.passwordBinding == profile.passwordBinding ? serviceCiphertext(for: profile.id, on: database) : nil
                case .remove: sealed = nil
                case let .replace(secret):
                    var bytes = Data(secret.utf8)
                    defer { bytes.resetBytes(in: 0..<bytes.count) }
                    guard (1...4096).contains(bytes.count), !bytes.contains(0) else {
                        throw ProfileValidation(message: WorkbenchLocalization.string("密码必须为 1 到 4096 字节，不含空字符。"))
                    }
                    if profile.kind == .mqtt && profile.user.isEmpty {
                        throw ProfileValidation(message: WorkbenchLocalization.string("请同时为 MQTT 密码填写用户名。"))
                    }
                    if profile.kind == .kafka {
                        let options = profile.kafka ?? KafkaOptions()
                        guard options.security.sasl || options.clientPKCS12 != nil else {
                            throw ProfileValidation(message: WorkbenchLocalization.string("当前 Kafka 认证方式不使用密码。"))
                        }
                        if options.security.sasl && secret.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
                            throw ProfileValidation(message: WorkbenchLocalization.string("Kafka SASL 密码不能包含控制字符。"))
                        }
                    }
                    let path = url.appendingPathExtension("services")
                    let key = try serviceKeyForWrite(beside: path, on: database)
                    guard let box = try AES.GCM.seal(bytes, using: key, authenticating: profile.passwordBinding).combined else {
                        throw PasswordError.invalidRecord
                    }
                    sealed = box
                }
                var metadata = profile
                metadata.groupID = nil // Group membership is exclusively the foreign key.
                let encoded = try JSONEncoder().encode(metadata)
                let data = String(decoding: encoded, as: UTF8.self)
                guard encoded.count <= 131_072 else { throw StoreError.invalidRecord }
                try statement("""
                    INSERT INTO service_profiles(id, group_id, metadata, sealed)
                    VALUES (?1, (SELECT id FROM connection_groups WHERE id = ?2), ?3, ?4)
                    ON CONFLICT(id) DO UPDATE SET group_id = excluded.group_id, metadata = excluded.metadata, sealed = excluded.sealed
                    """, on: database) { row in
                    try bind(profile.id.uuidString, at: 1, on: row)
                    try bind(profile.groupID?.uuidString, at: 2, on: row)
                    try bind(data, at: 3, on: row)
                    if let sealed {
                        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                        guard sealed.withUnsafeBytes({ sqlite3_bind_blob(row, 4, $0.baseAddress, Int32($0.count), transient) }) == SQLITE_OK else {
                            throw StoreError.database
                        }
                    }
                    guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                }
                return try readServices(on: database)
            }
        }
    }

    func hasServicePassword(for profile: ServiceProfile) throws -> Bool {
        try withDatabase { database, _ in
            try transaction(on: database, immediate: false) {
                try currentServiceCiphertext(for: profile, on: database) != nil
            }
        }
    }

    func readServicePassword(for profile: ServiceProfile) throws -> String? {
        try withDatabase { database, url in
            try transaction(on: database, immediate: false) {
                guard let ciphertext = try currentServiceCiphertext(for: profile, on: database) else { return nil }
                guard let key = try LocalPasswordKey.read(beside: url.appendingPathExtension("services")) else {
                    throw PasswordError.keyUnavailable
                }
                var bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: ciphertext), using: key,
                                             authenticating: profile.passwordBinding)
                defer { bytes.resetBytes(in: 0..<bytes.count) }
                guard (1...4096).contains(bytes.count), let secret = String(data: bytes, encoding: .utf8) else {
                    throw PasswordError.invalidRecord
                }
                return secret
            }
        }
    }

    func deleteServiceProfile(_ profile: ServiceProfile) throws -> [ServiceProfile] {
        try withDatabase { database, _ in
            try transaction(on: database) {
                guard try hasServiceTable(on: database) else { return [] }
                guard try readServices(on: database, id: profile.id).first == profile else {
                    throw ProfileValidation(message: WorkbenchLocalization.string("连接已改变。请刷新后重试。"))
                }
                try statement("DELETE FROM service_profiles WHERE id = ?1", on: database) { row in
                    try bind(profile.id.uuidString, at: 1, on: row)
                    guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                }
                return try readServices(on: database)
            }
        }
    }

    func mqttSubscriptions(for profile: ServiceProfile, filter: Data? = nil) throws -> [MQTTSubscription] {
        try withDatabase { database, _ in
            try transaction(on: database, immediate: false) {
                try checkMQTTSubscriptionScope(profile, on: database)
                guard try hasServiceTable("mqtt_subscriptions", on: database) else { return [] }
                return try readMQTTSubscriptions(for: profile, filter: filter, on: database)
            }
        }
    }

    /// Commit one filter at a time so windows cannot overwrite each other's lists.
    /// A nil QoS removes the filter; no connection state or received data is stored.
    func setMQTTSubscription(_ filter: String, qos: UInt8?, for profile: ServiceProfile) throws -> [MQTTSubscription] {
        let bytes = Data(filter.utf8)
        guard (1...Int(UInt16.max)).contains(bytes.count), !bytes.contains(0), qos.map({ $0 <= 2 }) ?? true else {
            throw ProfileValidation(message: WorkbenchLocalization.string("无效的 MQTT 订阅筛选器或 QoS。"))
        }
        return try withDatabase { database, _ in
            try transaction(on: database) {
                try checkMQTTSubscriptionScope(profile, on: database)
                if let qos {
                    try ensureMQTTSubscriptionTable(on: database)
                    try statement("""
                        INSERT INTO mqtt_subscriptions (profile_id, scope, filter, qos)
                        SELECT ?1, ?2, ?3, ?4
                        WHERE EXISTS (SELECT 1 FROM mqtt_subscriptions WHERE profile_id = ?1 AND scope = ?2 AND filter = ?3)
                           OR (SELECT COUNT(*) FROM mqtt_subscriptions WHERE profile_id = ?1 AND scope = ?2) < \(MQTTSubscription.limit)
                        ON CONFLICT(profile_id, scope, filter) DO UPDATE SET qos = excluded.qos
                        """, on: database) { row in
                        try bind(profile.id.uuidString, at: 1, on: row)
                        try bindMQTTBlob(profile.mqttSubscriptionBinding, at: 2, on: row)
                        try bindMQTTBlob(bytes, at: 3, on: row)
                        guard sqlite3_bind_int(row, 4, Int32(qos)) == SQLITE_OK, sqlite3_step(row) == SQLITE_DONE else {
                            throw StoreError.database
                        }
                        guard sqlite3_changes(database) == 1 else {
                            throw ProfileValidation(message: WorkbenchLocalization.string("已保存的订阅达到本地上限（\(MQTTSubscription.limit) 条）。"))
                        }
                    }
                } else {
                    guard try hasServiceTable("mqtt_subscriptions", on: database) else { return [] }
                    try statement("DELETE FROM mqtt_subscriptions WHERE profile_id = ?1 AND scope = ?2 AND filter = ?3", on: database) { row in
                        try bind(profile.id.uuidString, at: 1, on: row)
                        try bindMQTTBlob(profile.mqttSubscriptionBinding, at: 2, on: row)
                        try bindMQTTBlob(bytes, at: 3, on: row)
                        guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                    }
                }
                return try readMQTTSubscriptions(for: profile, on: database)
            }
        }
    }

    private func checkMQTTSubscriptionScope(_ profile: ServiceProfile, on database: OpaquePointer) throws {
        guard profile.kind == .mqtt, try hasServiceTable(on: database),
              let saved = try readServices(on: database, id: profile.id).first, saved.kind == .mqtt,
              saved.mqttSubscriptionBinding == profile.mqttSubscriptionBinding else {
            throw ProfileValidation(message: WorkbenchLocalization.string("已保存的 MQTT 连接已修改或移除。请刷新连接后重试。"))
        }
    }

    private func readMQTTSubscriptions(for profile: ServiceProfile, filter: Data? = nil,
                                       on database: OpaquePointer) throws -> [MQTTSubscription] {
        try statement("""
            SELECT filter, qos FROM mqtt_subscriptions
            WHERE profile_id = ?1 AND scope = ?2 AND (?3 IS NULL OR filter = ?3) ORDER BY filter
            LIMIT \(MQTTSubscription.limit + 1)
            """, on: database) { row in
            try bind(profile.id.uuidString, at: 1, on: row)
            try bindMQTTBlob(profile.mqttSubscriptionBinding, at: 2, on: row)
            if let filter { try bindMQTTBlob(filter, at: 3, on: row) }
            var result: [MQTTSubscription] = []
            while true {
                switch sqlite3_step(row) {
                case SQLITE_DONE: return result
                case SQLITE_ROW:
                    let count = Int(sqlite3_column_bytes(row, 0))
                    let qos = sqlite3_column_int64(row, 1)
                    guard result.count < MQTTSubscription.limit, (1...Int(UInt16.max)).contains(count),
                          let raw = sqlite3_column_blob(row, 0), (0...2).contains(qos) else { throw StoreError.invalidRecord }
                    let bytes = Data(bytes: raw, count: count)
                    let filter = String(decoding: bytes, as: UTF8.self)
                    guard filter.utf8.elementsEqual(bytes), !bytes.contains(0) else { throw StoreError.invalidRecord }
                    result.append(MQTTSubscription(filter: filter, qos: UInt8(qos)))
                default: throw StoreError.database
                }
            }
        }
    }

    private func bindMQTTBlob(_ bytes: Data, at index: Int32, on row: OpaquePointer) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard bytes.withUnsafeBytes({ sqlite3_bind_blob(row, index, $0.baseAddress, Int32($0.count), transient) }) == SQLITE_OK else {
            throw StoreError.database
        }
    }

    private func ensureMQTTSubscriptionTable(on database: OpaquePointer) throws {
        try statement("""
            CREATE TABLE IF NOT EXISTS mqtt_subscriptions (
                profile_id TEXT NOT NULL REFERENCES service_profiles(id) ON DELETE CASCADE,
                scope BLOB NOT NULL CHECK(typeof(scope) = 'blob' AND length(scope) = 32),
                filter BLOB NOT NULL CHECK(typeof(filter) = 'blob' AND length(filter) BETWEEN 1 AND 65535),
                qos INTEGER NOT NULL CHECK(typeof(qos) = 'integer' AND qos BETWEEN 0 AND 2),
                PRIMARY KEY (profile_id, scope, filter)
            )
            """, on: database) { row in
            guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
        }
    }

    private func hasServiceTable(_ table: String = "service_profiles", on database: OpaquePointer) throws -> Bool {
        try statement("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = ?1", on: database) { row in
            try bind(table, at: 1, on: row)
            switch sqlite3_step(row) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw StoreError.database
            }
        }
    }

    private func ensureServiceTable(on database: OpaquePointer) throws {
        try statement("""
            CREATE TABLE IF NOT EXISTS service_profiles (
                id TEXT NOT NULL PRIMARY KEY,
                group_id TEXT REFERENCES connection_groups(id) ON DELETE SET NULL,
                metadata TEXT NOT NULL CHECK(length(CAST(metadata AS BLOB)) <= 131072),
                sealed BLOB CHECK(sealed IS NULL OR (typeof(sealed) = 'blob' AND length(sealed) BETWEEN 29 AND 4124))
            )
            """, on: database) { row in
            guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
        }
    }

    private func readServices(on database: OpaquePointer, id: UUID? = nil) throws -> [ServiceProfile] {
        try statement("SELECT id, group_id, metadata FROM service_profiles WHERE (?1 IS NULL OR id = ?1) ORDER BY id", on: database) { row in
            try bind(id?.uuidString, at: 1, on: row)
            var result: [ServiceProfile] = []
            while true {
                switch sqlite3_step(row) {
                case SQLITE_DONE: return result
                case SQLITE_ROW:
                    let count = Int(sqlite3_column_bytes(row, 2))
                    guard (1...131_072).contains(count), let raw = sqlite3_column_text(row, 2),
                          let expected = sqlite3_column_text(row, 0) else { throw StoreError.invalidRecord }
                    var value = try JSONDecoder().decode(ServiceProfile.self, from: Data(bytes: raw, count: count))
                    guard value.id.uuidString == String(cString: expected) else { throw StoreError.invalidRecord }
                    value.groupID = sqlite3_column_text(row, 1).flatMap { UUID(uuidString: String(cString: $0)) }
                    result.append(try value.validated())
                default: throw StoreError.database
                }
            }
        }
    }

    private func currentServiceCiphertext(for profile: ServiceProfile, on database: OpaquePointer) throws -> Data? {
        guard try hasServiceTable(on: database), let current = try readServices(on: database, id: profile.id).first,
              current.passwordBinding == profile.passwordBinding else { throw PasswordError.profileChanged }
        return try serviceCiphertext(for: profile.id, on: database)
    }

    private func serviceCiphertext(for id: UUID, on database: OpaquePointer) throws -> Data? {
        try statement("SELECT sealed FROM service_profiles WHERE id = ?1", on: database) { row in
            try bind(id.uuidString, at: 1, on: row)
            switch sqlite3_step(row) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                if sqlite3_column_type(row, 0) == SQLITE_NULL { return nil }
                let count = Int(sqlite3_column_bytes(row, 0))
                guard (29...4124).contains(count), let blob = sqlite3_column_blob(row, 0) else { throw PasswordError.invalidRecord }
                return Data(bytes: blob, count: count)
            default: throw StoreError.database
            }
        }
    }

    private func serviceKeyForWrite(beside url: URL, on database: OpaquePointer) throws -> SymmetricKey {
        if let key = try LocalPasswordKey.read(beside: url) { return key }
        try statement("SELECT 1 FROM service_profiles WHERE sealed IS NOT NULL LIMIT 1", on: database) { row in
            switch sqlite3_step(row) {
            case SQLITE_ROW: throw PasswordError.keyUnavailable
            case SQLITE_DONE: break
            default: throw StoreError.database
            }
        }
        return try LocalPasswordKey.create(beside: url)
    }
}
