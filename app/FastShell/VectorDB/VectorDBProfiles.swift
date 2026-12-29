import CryptoKit
import Darwin
import Foundation
import WorkbenchConnectors

struct VectorDBError: LocalizedError, Sendable {
    let errorDescription: String?
    init(_ message: String) {
        errorDescription = message
    }
}

/// Supported vector database engines. Add new engines here alongside a matching `VectorDBClient`.
enum VectorDBEngine: String, Identifiable, CaseIterable, Codable, Sendable {
    case milvus = "MILVUS"
    case qdrant = "QDRANT"
    case weaviate = "WEAVIATE"
    case pgvector = "PGVECTOR"
    case elasticsearch = "ELASTICSEARCH"
    case chroma = "CHROMA"
    case pinecone = "PINECONE"

    var id: Self { self }

    var title: String {
        switch self {
        case .milvus: "Milvus"
        case .qdrant: "Qdrant"
        case .weaviate: "Weaviate"
        case .pgvector: "pgvector (PostgreSQL)"
        case .elasticsearch: "Elasticsearch"
        case .chroma: "Chroma"
        case .pinecone: "Pinecone"
        }
    }

    var brandIconKey: String {
        switch self {
        case .milvus: "milvus"
        case .qdrant: "qdrant"
        case .weaviate: "weaviate"
        case .pgvector: "postgres"
        case .elasticsearch: "elasticsearch"
        case .chroma: "chroma"
        case .pinecone: "pinecone"
        }
    }

    var symbol: String {
        switch self {
        case .milvus: "cube.transparent"
        case .qdrant: "circle.hexagongrid"
        case .weaviate: "point.3.connected.trianglepath.dotted"
        case .pgvector: "cylinder.split.1x2"
        case .elasticsearch: "magnifyingglass.circle"
        case .chroma: "paintpalette"
        case .pinecone: "sparkles.rectangle.stack"
        }
    }

    var defaultPort: UInt16 {
        switch self {
        case .milvus: 19530
        case .qdrant: 6333
        case .weaviate: 8080
        case .pgvector: 5432
        case .elasticsearch: 9200
        case .chroma: 8000
        case .pinecone: 443
        }
    }

    var defaultTLSPort: UInt16 {
        switch self {
        case .milvus: 443
        case .qdrant: 6333
        case .weaviate: 443
        case .pgvector: 5432
        case .elasticsearch: 9200
        case .chroma: 443
        case .pinecone: 443
        }
    }

    var defaultDatabase: String {
        switch self {
        case .milvus, .qdrant, .weaviate, .elasticsearch, .pinecone: "default"
        case .chroma: "default_database"
        case .pgvector: "postgres"
        }
    }

    var supportsDatabases: Bool {
        switch self {
        case .milvus, .pgvector, .chroma: true
        case .qdrant, .weaviate, .elasticsearch, .pinecone: false
        }
    }

    var supportsUsername: Bool {
        switch self {
        case .milvus, .pgvector, .elasticsearch, .chroma: true
        case .qdrant, .weaviate, .pinecone: false
        }
    }

    var supportsLoadRelease: Bool {
        switch self {
        case .milvus: true
        case .qdrant, .weaviate, .pgvector, .elasticsearch, .chroma, .pinecone: false
        }
    }

    var isHTTP: Bool {
        switch self {
        case .milvus, .qdrant, .weaviate, .elasticsearch, .chroma, .pinecone: true
        case .pgvector: false
        }
    }

    var connectionHint: LocalizedStringResource {
        switch self {
        case .milvus: "通过 Milvus RESTful v2 接口直连，无需额外驱动；保存仅更新本机配置。"
        case .qdrant: "通过 Qdrant REST API 直连（支持自建与 Qdrant Cloud），无需额外驱动；保存仅更新本机配置。"
        case .weaviate: "通过 Weaviate REST / GraphQL API 直连（支持自建与 Weaviate Cloud），无需额外驱动；保存仅更新本机配置。"
        case .pgvector: "通过 PostgreSQL 协议直连 pgvector，支持 SCRAM-SHA-256 / MD5 认证与 SSL/TLS。"
        case .elasticsearch: "通过 Elasticsearch 8+ REST / kNN API 直连（支持 Basic 账号密码或 Elastic Cloud API Key），无需额外驱动。"
        case .chroma: "通过 Chroma REST v2 / v1 API 直连（支持本地 Chroma 与 Chroma Cloud），支持 SSH 隧道转发。"
        case .pinecone: "通过 Pinecone Data Plane HTTPS REST API 直连（主机填写 Index Host，如 xxx.svc.pinecone.io）。"
        }
    }

    var usernamePlaceholder: LocalizedStringResource {
        switch self {
        case .pgvector: "PostgreSQL 用户名（默认 postgres）"
        case .elasticsearch: "选填（Basic 认证填如 elastic；使用 API Key 或免密可留空）"
        case .chroma: "选填（Chroma Tenant，留空使用 default_tenant）"
        default: "选填（如 root；Zilliz API Key 或免密可留空）"
        }
    }

    var secretLabel: LocalizedStringResource {
        switch self {
        case .milvus: "密码 / Token"
        case .qdrant, .weaviate, .pinecone: "API Key"
        case .chroma: "Token / API Key"
        case .pgvector: "密码"
        case .elasticsearch: "密码 / API Key"
        }
    }

    var secretPlaceholder: LocalizedStringResource {
        switch self {
        case .milvus: "选填（密码、API Key 或 user:pass）"
        case .qdrant: "选填（Qdrant api-key，本地免密实例可留空）"
        case .weaviate: "选填（Weaviate Bearer API Key，本地匿名实例可留空）"
        case .pgvector: "输入 PostgreSQL 密码（本地 trust 认证可留空）"
        case .elasticsearch: "选填（Basic 密码，或用户名留空直接填 Base64 API Key）"
        case .chroma: "选填（Chroma Token，本地免密实例可留空）"
        case .pinecone: "必填（Pinecone Api-Key，如 pcsk_...）"
        }
    }

    var filterPlaceholder: LocalizedStringResource {
        switch self {
        case .milvus: "Milvus Filter 表达式，例如 id > 0 或 category == \"news\"（留空查询全部）"
        case .qdrant: "Qdrant Filter JSON，例如 {\"must\":[{\"key\":\"city\",\"match\":{\"value\":\"London\"}}]}（留空查询全部）"
        case .weaviate: "Weaviate Where JSON，例如 {\"path\":[\"city\"],\"operator\":\"Equal\",\"valueText\":\"London\"}（留空查询全部）"
        case .pgvector: "SQL WHERE 条件，例如 id > 0 AND metadata->>'category' = 'news'（留空查询全部）"
        case .elasticsearch: "ES Query DSL JSON（如 {\"term\":{\"city\":\"London\"}}）或查询语法（如 city:London）"
        case .chroma: "Chroma Metadata Where JSON，例如 {\"category\": \"news\"}（留空查询全部）"
        case .pinecone: "Pinecone Metadata Filter JSON，例如 {\"genre\": {\"$eq\": \"drama\"}}（留空查询全部）"
        }
    }

    var metricChoices: [(String, LocalizedStringResource)] {
        switch self {
        case .milvus:
            [("COSINE", "COSINE（余弦相似度）"), ("L2", "L2（欧氏距离）"), ("IP", "IP（内积）")]
        case .qdrant:
            [("Cosine", "Cosine（余弦相似度）"), ("Euclid", "Euclid（欧氏距离）"),
             ("Dot", "Dot（点积）"), ("Manhattan", "Manhattan（曼哈顿距离）")]
        case .weaviate:
            [("cosine", "cosine（余弦距离）"), ("dot", "dot（负点积）"),
             ("l2-squared", "l2-squared（欧氏平方距离）"), ("manhattan", "manhattan（曼哈顿距离）"),
             ("hamming", "hamming（汉明距离）")]
        case .pgvector:
            [("COSINE", "COSINE（余弦距离 <=>）"), ("L2", "L2（欧氏距离 <->）"),
             ("IP", "IP（负内积 <#>）"), ("L1", "L1（曼哈顿距离 <+>）")]
        case .elasticsearch:
            [("cosine", "cosine（余弦相似度）"), ("dot_product", "dot_product（点积）"),
             ("l2_norm", "l2_norm（欧氏距离）"), ("max_inner_product", "max_inner_product（最大内积）")]
        case .chroma:
            [("cosine", "cosine（余弦距离）"), ("l2", "l2（欧氏距离）"), ("ip", "ip（内积）")]
        case .pinecone:
            [("cosine", "cosine（余弦相似度）"), ("dotproduct", "dotproduct（点积）"), ("euclidean", "euclidean（欧氏距离）")]
        }
    }
}

struct VectorDBProfile: Codable, Identifiable, Equatable, Sendable {
    enum Scheme: String, Codable, CaseIterable, Sendable {
        case http = "http"
        case https = "https"
        case httpsInsecure = "https-insecure"

        var title: String {
            switch self {
            case .http: WorkbenchLocalization.string("HTTP（明文）")
            case .https: WorkbenchLocalization.string("HTTPS（验证证书）")
            case .httpsInsecure: WorkbenchLocalization.string("HTTPS（忽略证书校验）")
            }
        }

        func title(for engine: VectorDBEngine) -> String {
            guard !engine.isHTTP else { return title }
            return switch self {
            case .http: WorkbenchLocalization.string("明文 TCP（不加密）")
            case .https: WorkbenchLocalization.string("TLS / SSL（验证证书）")
            case .httpsInsecure: WorkbenchLocalization.string("TLS / SSL（忽略证书校验）")
            }
        }

        var urlScheme: String { self == .http ? "http" : "https" }
        var isTLS: Bool { self != .http }
    }

    let id: UUID
    let name: String
    let engine: VectorDBEngine
    let scheme: Scheme
    let host: String
    let port: UInt16
    /// Empty means browse all databases on the server; non-empty scopes the connection to a single database.
    let database: String
    /// Optional username (e.g. Milvus RBAC `username:password`). Leave empty for token-only or unauthenticated servers.
    let username: String
    let groupID: UUID?
    /// Optional DER-encoded X.509 CA certificate scoped to this connection when `scheme == .https`.
    let trustedCA: Data?
    let sshProfileID: UUID?
    private let customIcon: ServerIconPreset?
    var runtimeTunnelLocalPort: UInt16? = nil

    private enum CodingKeys: String, CodingKey {
        case id, name, engine, scheme, host, port, database, username, groupID, trustedCA, sshProfileID
        case customIcon = "icon"
    }

    var icon: ServerIconPreset { customIcon ?? .layers }

    init(id: UUID = UUID(), name: String, engine: VectorDBEngine = .milvus, scheme: Scheme = .http,
         host: String, port: UInt16, database: String = "", username: String = "",
         groupID: UUID? = nil, trustedCA: Data? = nil, icon: ServerIconPreset = .layers,
         sshProfileID: UUID? = nil, runtimeTunnelLocalPort: UInt16? = nil) {
        self.id = id
        self.name = name
        self.engine = engine
        self.scheme = scheme
        self.host = host
        self.port = port
        self.database = database
        self.username = username
        self.groupID = groupID
        self.trustedCA = trustedCA
        self.customIcon = icon == .layers ? nil : icon
        self.sshProfileID = sshProfileID
        self.runtimeTunnelLocalPort = runtimeTunnelLocalPort
    }

    var isServer: Bool { engine.supportsDatabases && database.isEmpty }
    var endpoint: String { "\(host.contains(":") ? "[\(host)]" : host):\(port)" }

    var baseURL: URL {
        URL(string: "\(scheme.urlScheme)://\(endpoint)")!
    }

    var address: String {
        if engine == .pgvector {
            let prefix = scheme.isTLS ? "postgresql+ssl" : "postgresql"
            let userPrefix = username.isEmpty ? "" : "\(username)@"
            let base = "\(prefix)://\(userPrefix)\(endpoint)"
            return database.isEmpty ? base : "\(base)/\(database)"
        }
        let base = "\(scheme.urlScheme)://\(endpoint)"
        return (!engine.supportsDatabases || database.isEmpty) ? base : "\(base)/\(database)"
    }

    func using(database: String) -> Self {
        .init(id: id, name: name, engine: engine, scheme: scheme, host: host, port: port,
              database: database, username: username, groupID: groupID, trustedCA: trustedCA,
              icon: icon, sshProfileID: sshProfileID, runtimeTunnelLocalPort: runtimeTunnelLocalPort)
    }

    func grouped(in groupID: UUID?) -> Self {
        .init(id: id, name: name, engine: engine, scheme: scheme, host: host, port: port,
              database: database, username: username, groupID: groupID, trustedCA: trustedCA,
              icon: icon, sshProfileID: sshProfileID)
    }

    func reimported(id: UUID, groupID: UUID?, sshProfileID: UUID? = nil) -> Self {
        .init(id: id, name: name, engine: engine, scheme: scheme, host: host, port: port,
              database: database, username: username, groupID: groupID, trustedCA: trustedCA,
              icon: icon, sshProfileID: sshProfileID ?? self.sshProfileID)
    }

    /// Parses a pasted endpoint URL (e.g. `https://in03-xxx.zillizcloud.com:443/default`
    /// or `postgresql://postgres@127.0.0.1:5432/mydb?sslmode=require`) into components.
    static func parsePastedEndpoint(_ raw: String) -> (scheme: Scheme?, host: String, port: String?, database: String?, username: String?)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("://"), let components = URLComponents(string: trimmed),
              let urlHost = components.host, !urlHost.isEmpty else { return nil }
        let rawScheme = components.scheme?.lowercased()
        let scheme: Scheme?
        let portString: String?
        switch rawScheme {
        case "http":
            scheme = .http
            portString = components.port.map(String.init)
        case "https":
            scheme = .https
            portString = components.port.map(String.init) ?? "443"
        case "postgres", "postgresql":
            let sslmode = components.queryItems?.first(where: { $0.name.lowercased() == "sslmode" })?.value?.lowercased()
            switch sslmode {
            case "verify-ca", "verify-full": scheme = .https
            case "require", "prefer": scheme = .https
            case "disable": scheme = .http
            default: scheme = nil
            }
            portString = components.port.map(String.init) ?? "5432"
        default:
            return nil
        }
        let pathDB = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let database = pathDB.isEmpty || pathDB.contains("/") ? nil : pathDB
        let user = components.user?.isEmpty == false ? components.user : nil
        return (scheme, urlHost, portString, database, user)
    }

    static func validate(id: UUID, name: String, engine: VectorDBEngine, scheme: Scheme,
                         host: String, port: String, database: String, username: String,
                         groupID: UUID? = nil, trustedCA: Data? = nil,
                         icon: ServerIconPreset = .layers,
                         sshProfileID: UUID? = nil) throws -> Self {
        func field(_ value: String, limit: Int, allowEmpty: Bool = false, message: LocalizedStringResource) throws -> String {
            let text = value.trimmingCharacters(in: .whitespaces)
            guard (allowEmpty || !text.isEmpty), text.utf8.count <= limit,
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw VectorDBError(WorkbenchLocalization.string(message))
            }
            return text
        }

        let title = try field(name, limit: 160, message: "请输入有效的连接名称（最多 160 字节）。")
        let trimmedHost = host.trimmingCharacters(in: .whitespaces)
        guard let normalized = ProfileDraft.normalizedHost(trimmedHost) else {
            throw VectorDBError(WorkbenchLocalization.string("请输入有效的 DNS 名称、IPv4 或 IPv6 地址（不带协议或端口）。"))
        }
        let trimmedPort = port.trimmingCharacters(in: .whitespaces)
        guard !trimmedPort.isEmpty, trimmedPort.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = UInt16(trimmedPort), number > 0 else {
            throw VectorDBError(WorkbenchLocalization.string("端口必须是 1 到 65535 的整数。"))
        }
        let dbName = engine.supportsDatabases
            ? try field(database, limit: 256, allowEmpty: true, message: "数据库名称无效（最多 256 字节）。")
            : ""
        let user: String
        if engine == .pgvector {
            let trimmedUser = try field(username, limit: 256, allowEmpty: true, message: "用户名无效（最多 256 字节）。")
            user = trimmedUser.isEmpty ? "postgres" : trimmedUser
        } else if engine.supportsUsername {
            user = try field(username, limit: 256, allowEmpty: true, message: "用户名无效（最多 256 字节）。")
        } else {
            user = ""
        }
        guard !user.contains(":") else {
            throw VectorDBError(WorkbenchLocalization.string("用户名不能包含冒号（如需直接输入 user:password Token，请将用户名留空并在凭据栏填写）。"))
        }
        guard scheme == .https || trustedCA == nil else {
            throw VectorDBError(WorkbenchLocalization.string("自定义 CA 仅在 HTTPS（验证证书）模式下可用。"))
        }
        let validatedCA: Data?
        if let trustedCA {
            do { validatedCA = try JDBCCertificate.validate(trustedCA) }
            catch let error as JDBCError { throw VectorDBError(error.workbenchDescription()) }
        } else {
            validatedCA = nil
        }

        return Self(id: id, name: title, engine: engine, scheme: scheme, host: normalized, port: number,
                    database: dbName, username: user, groupID: groupID, trustedCA: validatedCA,
                    icon: icon, sshProfileID: sshProfileID)
    }

    private var endpointScope: Data {
        Data(["FastShell VectorDB secret v1", id.uuidString, engine.rawValue, scheme.rawValue,
              host, String(port), database, username].joined(separator: "\0").utf8)
    }

    fileprivate var credentialScope: Data {
        guard let trustedCA else { return endpointScope }
        var scope = endpointScope
        scope.append(0)
        scope.append(contentsOf: SHA256.hash(data: trustedCA))
        return scope
    }

    func sharesCredentialScope(with other: Self) -> Bool {
        credentialScope == other.credentialScope
    }

    fileprivate func validated() throws -> Self {
        try Self.validate(id: id, name: name, engine: engine, scheme: scheme, host: host,
                          port: String(port), database: database, username: username,
                          groupID: groupID, trustedCA: trustedCA, icon: icon,
                          sshProfileID: sshProfileID)
    }
}

actor VectorDBProfiles {
    private struct Record: Codable {
        var profile: VectorDBProfile
        var sealed: Data?
    }

    private struct Catalog: Codable {
        let version: Int
        let records: [Record]
    }

    private let file: URL?
    private let maximum = 4_000_000
    private let maxConnections = 400

    init(file: URL? = nil) {
        self.file = file
    }

    private func path() throws -> URL {
        try file ?? JDBCDriverStore.supportDirectory().appendingPathComponent("VectorDBConnections-v1.json")
    }

    func load() throws -> [VectorDBProfile] {
        try records(at: path()).map(\.profile)
    }

    private func records(at location: URL) throws -> [Record] {
        guard let bytes = try read(location, cap: maximum) else { return [] }
        let catalog: Catalog
        do { catalog = try JSONDecoder().decode(Catalog.self, from: bytes) }
        catch { throw VectorDBError(WorkbenchLocalization.string("无法读取向量数据库连接目录。")) }
        guard catalog.version == 1 else { throw VectorDBError(WorkbenchLocalization.string("不支持此版本的向量数据库连接目录。")) }
        let records = catalog.records
        guard records.count <= maxConnections, Set(records.map { $0.profile.id }).count == records.count else {
            throw VectorDBError(WorkbenchLocalization.string("向量数据库连接目录无效。"))
        }
        return try records.map { record in
            if let sealed = record.sealed, !(29...4124).contains(sealed.count) {
                throw VectorDBError(WorkbenchLocalization.string("向量数据库凭据格式无效。"))
            }
            return Record(profile: try record.profile.validated(), sealed: record.sealed)
        }
    }

    private func read(_ url: URL, cap: Int) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw VectorDBError(WorkbenchLocalization.string("无法读取本机向量数据库连接目录。")) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              (0...Int64(cap)).contains(info.st_size) else {
            throw VectorDBError(WorkbenchLocalization.string("向量数据库连接目录无效或超过大小限制。"))
        }
        var bytes = Data()
        while bytes.count <= cap {
            guard let chunk = try handle.read(upToCount: min(65536, cap + 1 - bytes.count)), !chunk.isEmpty else {
                return bytes
            }
            bytes.append(chunk)
        }
        throw VectorDBError(WorkbenchLocalization.string("向量数据库连接目录超过大小限制。"))
    }

    func moveConnection(_ id: UUID, to groupID: UUID?) throws -> [VectorDBProfile] {
        try locked { location in
            var records = try records(at: location)
            guard let index = records.firstIndex(where: { $0.profile.id == id }) else {
                throw VectorDBError(WorkbenchLocalization.string("此向量数据库连接已不存在。"))
            }
            if records[index].profile.groupID == groupID { return records.map(\.profile) }
            records[index].profile = records[index].profile.grouped(in: groupID)
            return try persist(records, to: location)
        }
    }

    func ungroup(_ id: UUID) throws -> [VectorDBProfile] {
        try locked { location in
            var records = try records(at: location)
            guard records.contains(where: { $0.profile.groupID == id }) else { return records.map(\.profile) }
            for index in records.indices where records[index].profile.groupID == id {
                records[index].profile = records[index].profile.grouped(in: nil)
            }
            return try persist(records, to: location)
        }
    }

    func save(_ profile: VectorDBProfile, secret: String?, removeSecret: Bool = false) throws -> [VectorDBProfile] {
        try locked { location in
            let profile = try profile.validated()
            var records = try records(at: location)
            let previous = records.first { $0.profile.id == profile.id }
            var sealed = previous.flatMap { $0.profile.sharesCredentialScope(with: profile) ? $0.sealed : nil }
            if removeSecret {
                sealed = nil
            } else if let secret, !secret.isEmpty {
                let key = try keyForWrite(beside: location, records: records)
                sealed = try seal(secret, for: profile, with: key)
            }
            records.removeAll { $0.profile.id == profile.id }
            records.append(Record(profile: profile, sealed: sealed))
            return try persist(records, to: location)
        }
    }

    func append(_ additions: [VectorDBProfile]) throws -> [VectorDBProfile] {
        try locked { location in
            var records = try records(at: location)
            guard additions.count <= maxConnections - records.count else {
                throw VectorDBError(WorkbenchLocalization.string("向量数据库连接目录已满。"))
            }
            var seen = Set(records.map { $0.profile.id })
            for addition in additions {
                let profile = try addition.validated()
                guard seen.insert(profile.id).inserted else {
                    throw VectorDBError(WorkbenchLocalization.string("导入项与现有连接冲突，未修改任何连接。"))
                }
                records.append(Record(profile: profile, sealed: nil))
            }
            return try persist(records, to: location)
        }
    }

    func remove(_ profile: VectorDBProfile) throws -> [VectorDBProfile] {
        try locked { location in
            var records = try records(at: location)
            records.removeAll { $0.profile.id == profile.id }
            return try persist(records, to: location)
        }
    }

    func hasSecret(for profile: VectorDBProfile) throws -> Bool {
        try records(at: path()).contains { $0.sealed != nil && $0.profile.sharesCredentialScope(with: profile) }
    }

    func secret(for profile: VectorDBProfile) throws -> String? {
        let location = try path()
        guard let record = try records(at: location).first(where: { $0.profile.sharesCredentialScope(with: profile) }),
              let sealed = record.sealed else { return nil }
        guard let key = try readKey(beside: location) else { throw keyFailure }
        return try unseal(sealed, for: profile, with: key)
    }

    private func unseal(_ sealed: Data, for profile: VectorDBProfile, with key: SymmetricKey) throws -> String {
        do {
            var bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key,
                                         authenticating: profile.credentialScope)
            defer { bytes.resetBytes(in: 0..<bytes.count) }
            guard (1...4096).contains(bytes.count), !bytes.contains(0) else { throw keyFailure }
            let secret = String(decoding: bytes, as: UTF8.self)
            guard secret.utf8.elementsEqual(bytes) else { throw keyFailure }
            return secret
        } catch {
            throw VectorDBError(WorkbenchLocalization.string("无法校验本机保存的向量库凭据。请重新输入并保存。"))
        }
    }

    private var keyFailure: VectorDBError {
        VectorDBError(WorkbenchLocalization.string("向量库凭据的本机密钥不可用。请检查数据目录，或手动输入凭据连接。"))
    }

    private func readKey(beside location: URL) throws -> SymmetricKey? {
        do { return try LocalPasswordKey.read(beside: location) }
        catch { throw keyFailure }
    }

    private func keyForWrite(beside location: URL, records: [Record]) throws -> SymmetricKey {
        if let key = try readKey(beside: location) { return key }
        guard !records.contains(where: { $0.sealed != nil }) else { throw keyFailure }
        do { return try LocalPasswordKey.create(beside: location) }
        catch { throw keyFailure }
    }

    private func seal(_ secret: String, for profile: VectorDBProfile, with key: SymmetricKey) throws -> Data {
        var bytes = Data(secret.utf8)
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        guard (1...4096).contains(bytes.count), !bytes.contains(0),
              let encrypted = try AES.GCM.seal(bytes, using: key, authenticating: profile.credentialScope).combined else {
            throw VectorDBError(WorkbenchLocalization.string("凭据无效或超过 4096 字节。"))
        }
        return encrypted
    }

    private func persist(_ records: [Record], to location: URL) throws -> [VectorDBProfile] {
        let bytes = try JSONEncoder().encode(Catalog(version: 1, records: records))
        guard records.count <= maxConnections, bytes.count <= maximum else {
            throw VectorDBError(WorkbenchLocalization.string("向量数据库连接目录已满。"))
        }
        let scratch = try JDBCScratch(parent: location.deletingLastPathComponent(), prefix: ".vectordb-catalog")
        let staged = scratch.url.appendingPathComponent("catalog.json")
        try bytes.write(to: staged)
        guard chmod(staged.path, 0o600) == 0 else {
            throw VectorDBError(WorkbenchLocalization.string("无法限制向量数据库连接目录的权限。"))
        }
        let handle = try FileHandle(forWritingTo: staged)
        defer { try? handle.close() }
        try handle.synchronize()
        guard rename(staged.path, location.path) == 0 else {
            throw VectorDBError(WorkbenchLocalization.string("无法保存本机向量数据库连接目录。"))
        }
        return records.map(\.profile)
    }

    private func locked<T>(_ work: (URL) throws -> T) throws -> T {
        let location = try path()
        try FileManager.default.createDirectory(at: location.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(location.appendingPathExtension("lock").path,
                      O_RDWR | O_CREAT | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw VectorDBError(WorkbenchLocalization.string("无法锁定向量数据库连接目录。")) }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid(),
              flock(fd, LOCK_EX) == 0 else {
            throw VectorDBError(WorkbenchLocalization.string("无法锁定向量数据库连接目录。"))
        }
        return try work(location)
    }
}
