import CryptoKit
import Darwin
import Foundation
import Security
import WorkbenchConnectors

extension JDBCError {
    /// Resolve connector messages with the workbench language rather than the system language.
    func workbenchDescription(locale: Locale? = nil) -> String {
        guard let localizationResource else { return localizedDescription }
        if let locale { return WorkbenchLocalization.string(localizationResource, locale: locale) }
        return WorkbenchLocalization.string(localizationResource)
    }
}

enum JDBCCertificate {
    static let maxDERBytes = JDBCConnection.maximumCABytes
    static let maxFileBytes = 32 * 1024
    private static let start = "-----BEGIN CERTIFICATE-----"
    private static let end = "-----END CERTIFICATE-----"
    private static let invalid = JDBCError(localizing: "请选择单张 PEM 或 DER 格式的 X.509 CA 证书，不要选择证书包或私钥。")

    static func read(_ file: Data) throws -> Data {
        guard (1...maxFileBytes).contains(file.count) else { throw invalid }
        if let text = String(data: file, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), text.hasPrefix(start) {
            guard text.hasSuffix(end), text.count > start.count + end.count else { throw invalid }
            let base64 = Data(text.dropFirst(start.count).dropLast(end.count).utf8.filter { ![9, 10, 13, 32].contains($0) })
            guard let bytes = Data(base64Encoded: base64) else { throw invalid }
            return try validate(bytes)
        }
        return try validate(file)
    }

    static func validate(_ der: Data) throws -> Data {
        guard (1...maxDERBytes).contains(der.count), let certificate = SecCertificateCreateWithData(nil, der as CFData),
              SecCertificateCopyData(certificate) as Data == der else { throw invalid }
        return der
    }

    static func fingerprint(_ der: Data) -> String {
        SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}

struct JDBCProfile: Codable, Identifiable, Equatable, Sendable {
    typealias TLS = JDBCTLS

    let id: UUID
    let name: String
    let engine: JDBCEngine
    let host: String
    let port: UInt16
    let database: String // Empty for a server, a catalog name for a direct connection, or an absolute SQLite file path.
    let user: String
    let tls: TLS
    let groupID: UUID?
    let trustedCA: Data? // One public DER X.509 certificate, scoped to this profile.
    let sshProfileID: UUID? // Optional saved FastShell SSH bastion profile ID for auto-tunneled connections.
    private let customIcon: ServerIconPreset?
    private let writableSQLiteFlag: Bool?

    private enum CodingKeys: String, CodingKey {
        case id, name, engine, host, port, database, user, tls, groupID, trustedCA, sshProfileID
        case customIcon = "icon"
        case writableSQLiteFlag = "sqliteWritable"
    }

    var icon: ServerIconPreset { customIcon ?? .database }
    var sqliteWritable: Bool { engine == .sqlite && (writableSQLiteFlag == true) }

    init(id: UUID, name: String, engine: JDBCEngine, host: String, port: UInt16, database: String,
         user: String, tls: TLS, groupID: UUID?, trustedCA: Data?, icon: ServerIconPreset = .database,
         sshProfileID: UUID? = nil, sqliteWritable: Bool = false) {
        (self.id, self.name, self.engine, self.host, self.port) = (id, name, engine, host, port)
        (self.database, self.user, self.tls, self.groupID, self.trustedCA) = (database, user, tls, groupID, trustedCA)
        self.sshProfileID = engine == .sqlite ? nil : sshProfileID
        self.customIcon = icon == .database ? nil : icon
        self.writableSQLiteFlag = (engine == .sqlite && sqliteWritable) ? true : nil
    }

    var isServer: Bool { engine != .sqlite && database.isEmpty }
    var endpoint: String { "\(host.contains(":") ? "[\(host)]" : host):\(port)" }

    var address: String {
        if engine == .sqlite { return database }
        return database.isEmpty ? endpoint : "\(endpoint)/\(database)"
    }

    func using(database: String) -> Self {
        .init(id: id, name: name, engine: engine, host: host, port: port, database: database, user: user, tls: tls,
              groupID: groupID, trustedCA: trustedCA, icon: icon, sshProfileID: sshProfileID, sqliteWritable: sqliteWritable)
    }

    func using(sqliteWritable: Bool) -> Self {
        .init(id: id, name: name, engine: engine, host: host, port: port, database: database, user: user, tls: tls,
              groupID: groupID, trustedCA: trustedCA, icon: icon, sshProfileID: sshProfileID, sqliteWritable: sqliteWritable)
    }

    func grouped(in groupID: UUID?) -> Self {
        .init(id: id, name: name, engine: engine, host: host, port: port, database: database, user: user, tls: tls,
              groupID: groupID, trustedCA: trustedCA, icon: icon, sshProfileID: sshProfileID, sqliteWritable: sqliteWritable)
    }

    func withSSHProfile(_ sshProfileID: UUID?) -> Self {
        .init(id: id, name: name, engine: engine, host: host, port: port, database: database, user: user, tls: tls,
              groupID: groupID, trustedCA: trustedCA, icon: icon, sshProfileID: sshProfileID, sqliteWritable: sqliteWritable)
    }

    func reimported(id: UUID, groupID: UUID?, sshProfileID: UUID?) -> Self {
        .init(id: id, name: name, engine: engine, host: host, port: port, database: database, user: user, tls: tls,
              groupID: groupID, trustedCA: trustedCA, icon: icon, sshProfileID: sshProfileID, sqliteWritable: sqliteWritable)
    }

    static func validate(id: UUID, name: String, engine: JDBCEngine, host: String, port: String, database: String,
                         user: String, tls: TLS, groupID: UUID? = nil, trustedCA: Data? = nil,
                         icon: ServerIconPreset = .database, sshProfileID: UUID? = nil,
                         sqliteWritable: Bool = false) throws -> Self {
        func field(_ value: String, limit: Int, message: LocalizedStringResource) throws -> String {
            let text = value.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty, text.utf8.count <= limit, !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw JDBCError(localizing: message)
            }
            return text
        }
        let title = try field(name, limit: 160, message: "请输入有效的连接名称（最多 160 字节）。")
        guard tls != .encryptOnly || engine == .mysql else { throw JDBCError(localizing: "仅加密模式目前只支持 MySQL。") }
        if engine == .sqlite {
            guard trustedCA == nil else { throw JDBCError(localizing: "SQLite 文件连接不使用自定义 CA。") }
            guard sshProfileID == nil else { throw JDBCError(localizing: "本地 SQLite 文件连接不使用 SSH 隧道。") }
            guard database.hasPrefix("/"), database.utf8.count < 4_096, !database.utf8.contains(0) else { throw JDBCError(localizing: "请选择 SQLite 文件。") }
            return Self(id: id, name: title, engine: engine, host: "", port: 0, database: database, user: "", tls: .verify,
                        groupID: groupID, trustedCA: nil, icon: icon, sshProfileID: nil, sqliteWritable: sqliteWritable)
        }
        let input = host.trimmingCharacters(in: .whitespaces)
        guard let normalized = ProfileDraft.normalizedHost(input), let number = UInt16(port), number > 0 else {
            throw JDBCError(localizing: "请检查主机名和端口（1–65535）。")
        }
        guard engine.connectionTLSModes.contains(tls) else { throw JDBCError(localizing: "此数据库不支持所选的连接加密模式。") }
        if trustedCA != nil && !engine.acceptsCustomCA { throw JDBCError(localizing: "此数据库不支持自定义 CA。") }
        let catalog = database.trimmingCharacters(in: .whitespaces)
        guard catalog.utf8.count <= 512, !database.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw JDBCError(localizing: "数据库名称无效（最多 512 字节）。")
        }
        if engine.requiresCatalogOnConnect && catalog.isEmpty {
            throw JDBCError(localizing: "请填写数据库名称或服务名。")
        }
        let username = try field(user, limit: 512, message: "请输入用户名（最多 512 字节）。")
        guard tls == .verify || trustedCA == nil else { throw JDBCError(localizing: "自定义 CA 仅与证书验证模式一起使用。") }
        return Self(id: id, name: title, engine: engine, host: normalized, port: number, database: catalog,
                    user: username, tls: tls, groupID: groupID, trustedCA: try trustedCA.map(JDBCCertificate.validate),
                    icon: icon, sshProfileID: sshProfileID, sqliteWritable: false)
    }

    func isSameLogin(as other: Self) -> Bool {
        id == other.id && engine == other.engine && host == other.host && port == other.port && database == other.database && user == other.user
    }

    // IMPORTANT: Keep exact v2 AAD byte layout so saved AES-GCM database passwords unlock seamlessly across upgrades.
    private var endpointScope: Data {
        Data(["FastShell JDBC password v2", id.uuidString, engine.rawValue, host, String(port), database,
              user, String(tls.rawValue)].joined(separator: "\0").utf8)
    }

    fileprivate var credentialScope: Data {
        guard let trustedCA else { return endpointScope }
        var scope = endpointScope
        scope.append(0)
        scope.append(contentsOf: SHA256.hash(data: trustedCA))
        return scope
    }

    func sharesEndpointScope(with other: Self) -> Bool { endpointScope == other.endpointScope }
    func sharesCredentialScope(with other: Self) -> Bool { credentialScope == other.credentialScope }

    func canReusePassword(from previous: Self, resettingToDefault: Bool) -> Bool {
        sharesEndpointScope(with: previous) || (resettingToDefault && tls == .automatic && isSameLogin(as: previous))
            || (isSameLogin(as: previous) && trustedCA == previous.trustedCA)
    }

    fileprivate func validated() throws -> Self {
        try Self.validate(id: id, name: name, engine: engine, host: host, port: String(port),
                          database: database, user: user, tls: tls, groupID: groupID, trustedCA: trustedCA,
                          icon: icon, sshProfileID: sshProfileID, sqliteWritable: sqliteWritable)
    }
}

struct NewJDBCConnection: Sendable {
    let profile: JDBCProfile
    let password: String?
}

actor JDBCProfiles {
    private struct Record: Codable {
        var profile: JDBCProfile
        var sealed: Data?
    }

    private struct Catalog: Codable {
        let version: Int
        let records: [Record]
    }

    private let file: URL?
    private let legacyFile: URL?
    private let maximum = 4_000_000
    private let maxConnections = 400

    init(file: URL? = nil, legacyFile: URL? = nil) {
        self.file = file
        self.legacyFile = legacyFile
    }

    private func path() throws -> URL {
        try file ?? JDBCDriverStore.supportDirectory().appendingPathComponent("DatabaseConnections-v2.json")
    }

    private func oldPath() throws -> URL? {
        if let legacyFile { return legacyFile }
        guard file == nil else { return nil }
        return try JDBCDriverStore.supportDirectory().appendingPathComponent("DatabaseConnections-v1.json")
    }

    func load() throws -> [JDBCProfile] { try records(at: path()).map(\.profile) }

    private func records(at location: URL) throws -> [Record] {
        let records: [Record]
        if let bytes = try read(location, cap: maximum) {
            let catalog = try JSONDecoder().decode(Catalog.self, from: bytes)
            guard catalog.version == 2 else { throw JDBCError(localizing: "不支持此版本的数据库连接目录。") }
            records = catalog.records
        } else if let legacy = try oldPath(), let bytes = try read(legacy, cap: 2_000_000) {
            records = try JSONDecoder().decode([JDBCProfile].self, from: bytes).map { Record(profile: $0, sealed: nil) }
        } else { return [] }
        guard records.count <= maxConnections, Set(records.map { $0.profile.id }).count == records.count else {
            throw JDBCError(localizing: "数据库连接目录无效。")
        }
        return try records.map { record in
            if let sealed = record.sealed, !(29...4124).contains(sealed.count) || record.profile.engine == .sqlite {
                throw JDBCError(localizing: "数据库凭据格式无效。")
            }
            return Record(profile: try record.profile.validated(), sealed: record.sealed)
        }
    }

    private func read(_ url: URL, cap: Int) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw JDBCError(localizing: "无法读取本机数据库连接目录。") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              (0...Int64(cap)).contains(info.st_size) else { throw JDBCError(localizing: "数据库连接目录无效或超过大小限制。") }
        var bytes = Data()
        while bytes.count <= cap {
            guard let chunk = try handle.read(upToCount: min(65536, cap + 1 - bytes.count)), !chunk.isEmpty else { return bytes }
            bytes.append(chunk)
        }
        throw JDBCError(localizing: "数据库连接目录超过大小限制。")
    }

    func moveConnection(_ id: UUID, to groupID: UUID?) throws -> [JDBCProfile] {
        try locked { location in
            var records = try records(at: location)
            guard let index = records.firstIndex(where: { $0.profile.id == id }) else {
                throw JDBCError(localizing: "此数据库连接已不存在。")
            }
            if records[index].profile.groupID == groupID { return records.map(\.profile) }
            records[index].profile = records[index].profile.grouped(in: groupID)
            return try persist(records, to: location)
        }
    }

    func ungroup(_ id: UUID) throws -> [JDBCProfile] {
        try locked { location in
            var records = try records(at: location)
            guard records.contains(where: { $0.profile.groupID == id }) else { return records.map(\.profile) }
            for index in records.indices where records[index].profile.groupID == id {
                records[index].profile = records[index].profile.grouped(in: nil)
            }
            return try persist(records, to: location)
        }
    }

    func save(_ profile: JDBCProfile, password: String?, removePassword: Bool = false,
              resettingToDefault: Bool = false) throws -> [JDBCProfile] {
        try locked { location in
            let profile = try profile.validated()
            var records = try records(at: location)
            let previous = records.first { $0.profile.id == profile.id }
            var sealed = previous.flatMap { $0.profile.sharesCredentialScope(with: profile) ? $0.sealed : nil }
            if removePassword || profile.engine == .sqlite { sealed = nil }
            else if let password {
                let key = try keyForWrite(beside: location, records: records)
                sealed = try seal(password, for: profile, with: key)
            } else if sealed == nil, let previous, let oldSealed = previous.sealed,
                      profile.canReusePassword(from: previous.profile, resettingToDefault: resettingToDefault) {
                guard let key = try readKey(beside: location) else { throw keyFailure }
                let oldPassword = try unseal(oldSealed, for: previous.profile, with: key)
                sealed = try seal(oldPassword, for: profile, with: key)
            }
            records.removeAll { $0.profile.id == profile.id }
            records.append(Record(profile: profile, sealed: sealed))
            return try persist(records, to: location)
        }
    }

    func append(_ additions: [NewJDBCConnection]) throws -> [JDBCProfile] {
        try locked { location in
            var records = try records(at: location)
            guard additions.count <= maxConnections - records.count else { throw JDBCError(localizing: "数据库连接目录已满。") }
            var seen = Set(records.map { $0.profile.id })
            let needsKey = additions.contains { $0.profile.engine != .sqlite && $0.password != nil }
            let key = try needsKey ? keyForWrite(beside: location, records: records) : nil
            for addition in additions {
                let profile = try addition.profile.validated()
                guard seen.insert(profile.id).inserted else { throw JDBCError(localizing: "导入项与现有连接冲突，未修改任何连接。") }
                let sealed: Data?
                if profile.engine != .sqlite, let password = addition.password, let key { sealed = try seal(password, for: profile, with: key) }
                else { sealed = nil }
                records.append(Record(profile: profile, sealed: sealed))
            }
            return try persist(records, to: location)
        }
    }

    func remove(_ profile: JDBCProfile) throws -> [JDBCProfile] {
        try locked { location in
            var records = try records(at: location)
            records.removeAll { $0.profile.id == profile.id }
            return try persist(records, to: location)
        }
    }

    func hasPassword(for profile: JDBCProfile) throws -> Bool {
        guard profile.engine != .sqlite else { return false }
        return try records(at: path()).contains { $0.sealed != nil && $0.profile.sharesCredentialScope(with: profile) }
    }

    func password(for profile: JDBCProfile) throws -> String? {
        guard profile.engine != .sqlite else { return nil }
        let location = try path()
        guard let record = try records(at: location).first(where: { $0.profile.sharesCredentialScope(with: profile) }),
              let sealed = record.sealed else { return nil }
        guard let key = try readKey(beside: location) else { throw keyFailure }
        return try unseal(sealed, for: profile, with: key)
    }

    private func unseal(_ sealed: Data, for profile: JDBCProfile, with key: SymmetricKey) throws -> String {
        do {
            var bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key, authenticating: profile.credentialScope)
            defer { bytes.resetBytes(in: 0..<bytes.count) }
            guard (1...4096).contains(bytes.count), !bytes.contains(0) else { throw keyFailure }
            let password = String(decoding: bytes, as: UTF8.self)
            guard password.utf8.elementsEqual(bytes) else { throw keyFailure }
            return password
        } catch {
            throw JDBCError(localizing: "无法校验本机保存的数据库密码。请重新输入并保存。")
        }
    }

    private var keyFailure: JDBCError {
        JDBCError(localizing: "数据库密码的本机密钥不可用。请检查数据目录；也可手动输入密码连接。")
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

    private func seal(_ password: String, for profile: JDBCProfile, with key: SymmetricKey) throws -> Data {
        var bytes = Data(password.utf8)
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        guard (1...4096).contains(bytes.count), !bytes.contains(0),
              let encrypted = try AES.GCM.seal(bytes, using: key, authenticating: profile.credentialScope).combined else {
            throw JDBCError(localizing: "密码无效或超过 4096 字节。")
        }
        return encrypted
    }

    private func persist(_ records: [Record], to location: URL) throws -> [JDBCProfile] {
        let bytes = try JSONEncoder().encode(Catalog(version: 2, records: records))
        guard records.count <= maxConnections, bytes.count <= maximum else { throw JDBCError(localizing: "数据库连接目录已满。") }
        let scratch = try JDBCScratch(parent: location.deletingLastPathComponent(), prefix: ".database-catalog")
        let staged = scratch.url.appendingPathComponent("catalog.json")
        try bytes.write(to: staged)
        guard chmod(staged.path, 0o600) == 0 else { throw JDBCError(localizing: "无法限制数据库连接目录的权限。") }
        let handle = try FileHandle(forWritingTo: staged)
        defer { try? handle.close() }
        try handle.synchronize()
        guard rename(staged.path, location.path) == 0 else {
            throw JDBCError(localizing: "无法保存本机数据库连接目录。")
        }
        return records.map(\.profile)
    }

    private func locked<T>(_ work: (URL) throws -> T) throws -> T {
        let location = try path()
        try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(location.appendingPathExtension("lock").path, O_RDWR | O_CREAT | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw JDBCError(localizing: "无法锁定数据库连接目录。") }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid(),
              flock(fd, LOCK_EX) == 0 else { throw JDBCError(localizing: "无法锁定数据库连接目录。") }
        return try work(location)
    }
}

extension JDBCTLS {
    var title: String {
        switch self {
        case .verify: WorkbenchLocalization.string("验证证书与主机名")
        case .local: WorkbenchLocalization.string("不使用数据库 TLS（明文 / HTTP）")
        case .encryptOnly: WorkbenchLocalization.string("仅加密，不验证服务器身份")
        case .automatic: WorkbenchLocalization.string("自动（默认）")
        }
    }
}

extension JDBCProfile {
    func connectorConfiguration(using launch: JDBCLaunch, hostOverride: String? = nil, portOverride: UInt16? = nil,
                                tlsOverride: JDBCTLS? = nil, tlsServerName: String? = nil,
                                readWriteOverride: Bool? = nil,
                                onClose: (@Sendable () -> Void)? = nil) -> JDBCConnection {
        JDBCConnection(launch: launch, engine: engine, host: hostOverride ?? host, port: portOverride ?? port,
                       database: database, user: user, tls: tlsOverride ?? tls, trustedCA: trustedCA,
                       tlsServerName: tlsServerName, readWrite: readWriteOverride ?? sqliteWritable,
                       onClose: onClose)
    }
}
