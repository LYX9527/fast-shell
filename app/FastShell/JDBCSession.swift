import CryptoKit
import Darwin
import Foundation
import Security

enum JDBCCertificate {
    static let maxDERBytes = 16 * 1024
    static let maxFileBytes = 32 * 1024
    private static let start = "-----BEGIN CERTIFICATE-----"
    private static let end = "-----END CERTIFICATE-----"
    private static let invalid = JDBCError("请选择单张 PEM 或 DER 格式的 X.509 CA 证书，不要选择证书包或私钥。")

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
    enum TLS: Int, Codable, CaseIterable, Sendable {
        case verify = 1, local = 2, encryptOnly = 3, automatic = 4
        var title: String {
            switch self {
            case .verify: "验证证书与主机名"
            case .local: "不使用 TLS（仅回环地址）"
            case .encryptOnly: "仅加密，不验证服务器身份"
            case .automatic: "自动（默认）"
            }
        }
    }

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
    // Optional storage preserves compatibility with v1/v2 files written before icon selection.
    private let customIcon: ServerIconPreset?
    private enum CodingKeys: String, CodingKey {
        case id, name, engine, host, port, database, user, tls, groupID, trustedCA
        case customIcon = "icon"
    }
    var icon: ServerIconPreset { customIcon ?? .database }

    init(id: UUID, name: String, engine: JDBCEngine, host: String, port: UInt16, database: String,
         user: String, tls: TLS, groupID: UUID?, trustedCA: Data?, icon: ServerIconPreset = .database) {
        (self.id, self.name, self.engine, self.host, self.port) = (id, name, engine, host, port)
        (self.database, self.user, self.tls, self.groupID, self.trustedCA) = (database, user, tls, groupID, trustedCA)
        self.customIcon = icon == .database ? nil : icon
    }

    var isServer: Bool { engine != .sqlite && database.isEmpty }
    var endpoint: String { "\(host.contains(":") ? "[\(host)]" : host):\(port)" }

    var address: String {
        if engine == .sqlite { return database }
        return database.isEmpty ? endpoint : "\(endpoint)/\(database)"
    }

    func using(database: String) -> Self {
        .init(id: id, name: name, engine: engine, host: host, port: port, database: database, user: user, tls: tls,
              groupID: groupID, trustedCA: trustedCA, icon: icon)
    }

    func grouped(in groupID: UUID?) -> Self {
        .init(id: id, name: name, engine: engine, host: host, port: port, database: database, user: user, tls: tls,
              groupID: groupID, trustedCA: trustedCA, icon: icon)
    }

    static func validate(id: UUID, name: String, engine: JDBCEngine, host: String, port: String, database: String,
                         user: String, tls: TLS, groupID: UUID? = nil, trustedCA: Data? = nil,
                         icon: ServerIconPreset = .database) throws -> Self {
        func field(_ value: String, limit: Int, message: String) throws -> String {
            let text = value.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty, text.utf8.count <= limit, !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw JDBCError(message)
            }
            return text
        }
        let title = try field(name, limit: 160, message: "请输入有效的连接名称（最多 160 字节）。")
        guard tls != .encryptOnly || engine == .mysql else { throw JDBCError("仅加密模式目前只支持 MySQL。") }
        if engine == .sqlite {
            guard trustedCA == nil else { throw JDBCError("SQLite 文件连接不使用自定义 CA。") }
            guard database.hasPrefix("/"), database.utf8.count < 4_096, !database.utf8.contains(0) else { throw JDBCError("请选择 SQLite 文件。") }
            return Self(id: id, name: title, engine: engine, host: "", port: 0, database: database, user: "", tls: .verify,
                        groupID: groupID, trustedCA: nil, icon: icon)
        }
        let input = host.trimmingCharacters(in: .whitespaces)
        guard let normalized = ProfileDraft.normalizedHost(input), let number = UInt16(port), number > 0 else {
            throw JDBCError("请检查主机名和端口（1–65535）。")
        }
        guard tls != .local || ["127.0.0.1", "::1"].contains(normalized) else { throw JDBCError("只有回环地址可以不使用 TLS。") }
        let catalog = database.trimmingCharacters(in: .whitespaces)
        guard catalog.utf8.count <= 512, !database.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw JDBCError("数据库名称无效（最多 512 字节）。")
        }
        let username = try field(user, limit: 512, message: "请输入用户名（最多 512 字节）。")
        guard tls == .verify || trustedCA == nil else { throw JDBCError("自定义 CA 仅与证书验证模式一起使用。") }
        return Self(id: id, name: title, engine: engine, host: normalized, port: number, database: catalog,
                    user: username, tls: tls, groupID: groupID, trustedCA: try trustedCA.map(JDBCCertificate.validate), icon: icon)
    }

    func isSameLogin(as other: Self) -> Bool {
        id == other.id && engine == other.engine && host == other.host && port == other.port && database == other.database && user == other.user
    }

    private var endpointScope: Data {
        Data(["FastShell JDBC password v2", id.uuidString, engine.rawValue, host, String(port), database,
              user, String(tls.rawValue)].joined(separator: "\0").utf8)
    }

    fileprivate var credentialScope: Data {
        // Preserve pre-CA ciphertext when there is no custom CA. A replacement of the stored CA must not unlock it.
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
    }

    fileprivate func validated() throws -> Self {
        try Self.validate(id: id, name: name, engine: engine, host: host, port: String(port),
                          database: database, user: user, tls: tls, groupID: groupID, trustedCA: trustedCA, icon: icon)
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
            guard catalog.version == 2 else { throw JDBCError("不支持此版本的数据库连接目录。") }
            records = catalog.records
        } else if let legacy = try oldPath(), let bytes = try read(legacy, cap: 2_000_000) {
            // v1 stores metadata only. This upgrade never reads or removes old Keychain items.
            records = try JSONDecoder().decode([JDBCProfile].self, from: bytes).map { Record(profile: $0, sealed: nil) }
        } else { return [] }
        guard records.count <= maxConnections, Set(records.map { $0.profile.id }).count == records.count else {
            throw JDBCError("数据库连接目录无效。")
        }
        return try records.map { record in
            if let sealed = record.sealed, !(29...4124).contains(sealed.count) || record.profile.engine == .sqlite {
                throw JDBCError("数据库凭据格式无效。")
            }
            return Record(profile: try record.profile.validated(), sealed: record.sealed)
        }
    }

    private func read(_ url: URL, cap: Int) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw JDBCError("无法读取本机数据库连接目录。") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              (0...Int64(cap)).contains(info.st_size) else { throw JDBCError("数据库连接目录无效或超过大小限制。") }
        var bytes = Data()
        while bytes.count <= cap {
            guard let chunk = try handle.read(upToCount: min(65536, cap + 1 - bytes.count)), !chunk.isEmpty else { return bytes }
            bytes.append(chunk)
        }
        throw JDBCError("数据库连接目录超过大小限制。")
    }

    func moveConnection(_ id: UUID, to groupID: UUID?) throws -> [JDBCProfile] {
        try locked { location in
            var records = try records(at: location)
            guard let index = records.firstIndex(where: { $0.profile.id == id }) else {
                throw JDBCError("此数据库连接已不存在。")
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
                // Rebind only after the editor explicitly changes trust for the same login.
                guard let key = try readKey(beside: location) else { throw keyFailure }
                let oldPassword = try unseal(oldSealed, for: previous.profile, with: key)
                sealed = try seal(oldPassword, for: profile, with: key)
            }
            records.removeAll { $0.profile.id == profile.id }
            records.append(Record(profile: profile, sealed: sealed))
            return try persist(records, to: location)
        }
    }

    /// The entire selected import, including ciphertext, is published in one atomic write.
    func append(_ additions: [NewJDBCConnection]) throws -> [JDBCProfile] {
        try locked { location in
            var records = try records(at: location)
            guard additions.count <= maxConnections - records.count else { throw JDBCError("数据库连接目录已满。") }
            var seen = Set(records.map { $0.profile.id })
            let needsKey = additions.contains { $0.profile.engine != .sqlite && $0.password != nil }
            let key = try needsKey ? keyForWrite(beside: location, records: records) : nil
            for addition in additions {
                let profile = try addition.profile.validated()
                guard seen.insert(profile.id).inserted else { throw JDBCError("导入项与现有连接冲突，未修改任何连接。") }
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
            throw JDBCError("无法校验本机保存的数据库密码。请重新输入并保存。")
        }
    }

    private var keyFailure: JDBCError {
        JDBCError("数据库密码的本机密钥不可用。请检查数据目录；也可手动输入密码连接。")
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
            throw JDBCError("密码无效或超过 4096 字节。")
        }
        return encrypted
    }

    private func persist(_ records: [Record], to location: URL) throws -> [JDBCProfile] {
        let bytes = try JSONEncoder().encode(Catalog(version: 2, records: records))
        guard records.count <= maxConnections, bytes.count <= maximum else { throw JDBCError("数据库连接目录已满。") }
        let scratch = try JDBCScratch(parent: location.deletingLastPathComponent(), prefix: ".database-catalog")
        let staged = scratch.url.appendingPathComponent("catalog.json")
        try bytes.write(to: staged)
        guard chmod(staged.path, 0o600) == 0 else { throw JDBCError("无法限制数据库连接目录的权限。") }
        let handle = try FileHandle(forWritingTo: staged)
        defer { try? handle.close() }
        try handle.synchronize()
        guard rename(staged.path, location.path) == 0 else {
            throw JDBCError("无法保存本机数据库连接目录。")
        }
        return records.map(\.profile)
    }

    private func locked<T>(_ work: (URL) throws -> T) throws -> T {
        let location = try path()
        try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(location.appendingPathExtension("lock").path, O_RDWR | O_CREAT | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw JDBCError("无法锁定数据库连接目录。") }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid(),
              flock(fd, LOCK_EX) == 0 else { throw JDBCError("无法锁定数据库连接目录。") }
        return try work(location)
    }
}

struct JDBCObject: Identifiable, Hashable, Sendable {
    let id: UInt32
    let catalog: String
    let schema: String
    let name: String
    let type: String
    let comment: String
    var isView: Bool { type.contains("VIEW") }

    init(id: UInt32, catalog: String, schema: String, name: String, type: String, comment: String = "") {
        (self.id, self.catalog, self.schema, self.name, self.type, self.comment) = (id, catalog, schema, name, type, comment)
    }
}

enum JDBCGridLimits {
    static let cellBytes = 4 * 1024 * 1024
    static let replyBytes = 8 * 1024 * 1024
}

struct JDBCCell: Sendable {
    enum Kind: UInt8, Sendable { case text, number, null, blob, oversized }
    let kind: Kind
    let value: String
}

struct JDBCDDL: Equatable, Sendable {
    let approximate: Bool
    let truncated: Bool
    let text: String
}

struct JDBCResult: Sendable {
    let id = UUID()
    let columns: [String]
    let rows: [[JDBCCell]]
    let truncated: Bool
    let updates: Int64
}

enum JDBCFilterOperator: UInt8, CaseIterable, Identifiable, Sendable {
    case equal, notEqual, less, lessOrEqual, greater, greaterOrEqual
    case contains, startsWith, endsWith, isNull, isNotNull, between, doesNotContain

    var id: UInt8 { rawValue }
    var title: String {
        switch self {
        case .equal: "等于"
        case .notEqual: "不等于"
        case .less: "小于"
        case .lessOrEqual: "小于等于"
        case .greater: "大于"
        case .greaterOrEqual: "大于等于"
        case .contains: "包含"
        case .startsWith: "开头是"
        case .endsWith: "结尾是"
        case .isNull: "为 NULL"
        case .isNotNull: "不为 NULL"
        case .between: "介于"
        case .doesNotContain: "不包含"
        }
    }
    var takesValue: Bool { self != .isNull && self != .isNotNull }
}

struct JDBCFilter: Identifiable, Equatable, Sendable {
    var id = UUID()
    var column = 0
    var operation: JDBCFilterOperator = .equal
    var value = ""
    var upperValue = ""
}

struct JDBCSort: Identifiable, Equatable, Sendable {
    var id = UUID()
    var column: Int
    var ascending = true
}

struct JDBCTableRequest: Equatable, Sendable {
    var offset = 0
    var size = 100
    var matchAny = false
    var filters: [JDBCFilter] = []
    var sorts: [JDBCSort] = []
}

struct JDBCInsertColumn: OptionSet, Sendable {
    let rawValue: UInt8
    static let writable = Self(rawValue: 1)
    static let nullable = Self(rawValue: 2)
    static let omittable = Self(rawValue: 4)
}

struct JDBCInsertValue: Equatable, Sendable {
    let column: Int
    let value: String?
}

struct JDBCTablePage: Sendable {
    let snapshot: UInt32
    let editable: [Bool]
    let editableCells: [Bool]
    let insertColumns: [JDBCInsertColumn]
    let deletableRows: [Bool]
    let sql: String
    let result: JDBCResult

    func canDelete(rows: [Int]) -> Bool {
        snapshot != 0 && !rows.isEmpty && rows.allSatisfy { deletableRows.indices.contains($0) && deletableRows[$0] }
    }

    func canEdit(row: Int, column: Int) -> Bool {
        guard snapshot != 0, result.rows.indices.contains(row), editable.indices.contains(column), editable[column] else { return false }
        let index = row * editable.count + column
        return editableCells.indices.contains(index) && editableCells[index]
    }
}

/// A JDBC connection owns one child and one ordered wire. Cancellation closes the child before returning.
actor JDBCSession {
    private let queue = DispatchSerialQueue(label: "com.fastshell.workbench.jdbc-session", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private let launch: JDBCLaunch
    private var child: JDBCChild?
    private var sequence: UInt32 = 0

    init(_ launch: JDBCLaunch) { self.launch = launch }

    func connect(_ profile: JDBCProfile, password: String) throws {
        guard child == nil, launch.engine == profile.engine, password.utf8.count <= 4096, !password.utf8.contains(0) else {
            throw JDBCError("连接参数无效。")
        }
        try Task.checkCancellation()
        var payload = Wire()
        payload.text(profile.host)
        payload.integer(profile.port)
        payload.text(profile.engine == .sqlite ? URL(fileURLWithPath: profile.database).resolvingSymlinksInPath().path : profile.database)
        payload.text(profile.user)
        payload.text(password)
        payload.integer(UInt8(profile.tls.rawValue))
        if let trustedCA = profile.trustedCA {
            guard profile.engine != .sqlite, profile.tls == .verify, (1...JDBCCertificate.maxDERBytes).contains(trustedCA.count) else {
                throw JDBCError("自定义 CA 仅与证书验证模式一起使用。")
            }
            payload.integer(UInt32(trustedCA.count))
            payload.data.append(trustedCA)
        }
        child = try JDBCChild(launch)
        do { _ = try exchange(1, payload, seconds: 16) }
        catch { close(); throw error }
    }

    func objects() throws -> ([JDBCObject], Bool) {
        var input = Wire()
        input.integer(UInt8(1)) // Table comments for SQL completion.
        var wire = try exchange(2, input)
        let more = try wire.boolean()
        let count = try wire.count(atMost: 1000)
        var records: [JDBCObject] = []
        for _ in 0..<count {
            let object = try JDBCObject(id: wire.integer(), catalog: wire.text(), schema: wire.text(), name: wire.text(), type: wire.text(), comment: wire.text())
            records.append(object)
        }
        try wire.end()
        return (records, more)
    }

    func databases() throws -> ([String], Bool) {
        var wire = try exchange(7)
        let more = try wire.boolean()
        var names: [String] = []
        for _ in 0..<(try wire.count(atMost: 1000)) {
            let name = try wire.text()
            guard !name.isEmpty, !name.utf8.contains(0) else { throw Wire.invalid }
            names.append(name)
        }
        try wire.end()
        return (names, more)
    }

    func definition(of object: UInt32) throws -> JDBCDDL {
        var body = Wire()
        body.integer(object)
        body.integer(UInt8(1)) // Preserve snapshots when inspecting read-only metadata.
        var wire = try exchange(8, body)
        let result = try JDBCDDL(approximate: wire.boolean(), truncated: wire.boolean(), text: wire.text())
        try wire.end()
        return result
    }

    func columns(of object: UInt32) throws -> JDBCResult {
        var input = Wire()
        input.integer(object)
        input.integer(UInt8(1)) // Metadata only: keep existing grid edit snapshots.
        return try decode(exchange(3, input))
    }

    func completionColumns(of object: UInt32) throws -> [String] {
        try columns(of: object).rows.compactMap { $0.first }.filter { $0.kind == .text && !$0.value.isEmpty }.map(\.value)
    }

    func preview(_ object: UInt32) throws -> JDBCResult { try result(4, object: object) }
    func query(_ sql: String) throws -> JDBCResult {
        guard !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, sql.utf8.count <= 65536, !sql.utf8.contains(0) else {
            throw JDBCError("请输入 SQL（最多 64 KiB）。")
        }
        var input = Wire()
        input.text(sql)
        return try decode(exchange(5, input))
    }

    func browse(_ object: UInt32, _ options: JDBCTableRequest) throws -> JDBCTablePage {
        guard (0...1_000_000).contains(options.offset), (1...200).contains(options.size),
              options.filters.count <= 16, options.sorts.count <= 8,
              options.filters.allSatisfy({ (0..<128).contains($0.column) && validTableValue($0.value) && validTableValue($0.upperValue) }),
              options.sorts.allSatisfy({ (0..<128).contains($0.column) }) else { throw JDBCError("筛选、排序或分页参数无效。") }
        var request = Wire()
        request.integer(object)
        request.integer(UInt32(options.offset))
        request.integer(UInt32(options.size))
        request.integer(options.matchAny ? UInt8(1) : UInt8(0))
        request.integer(UInt32(options.filters.count))
        for item in options.filters {
            request.integer(UInt32(item.column))
            request.integer(item.operation.rawValue)
            request.text(item.value)
            request.text(item.upperValue)
        }
        request.integer(UInt32(options.sorts.count))
        for item in options.sorts {
            request.integer(UInt32(item.column))
            request.integer(item.ascending ? UInt8(1) : UInt8(0))
        }
        request.integer(UInt8(1)) // Exact prepared statement used for this page.
        request.integer(UInt8(1)) // Per-cell edit flags, not guesses based on display text.
        request.integer(UInt8(1)) // Row insertion and snapshot deletion capabilities.
        var reply = try exchange(9, request)
        let snapshot: UInt32 = try reply.integer()
        let count = try reply.count(atMost: 128)
        var editable: [Bool] = []
        for _ in 0..<count { editable.append(try reply.boolean()) }
        let sql = try reply.text()
        let maskRows = try reply.count(atMost: options.size)
        guard snapshot == 0 ? count == 0 && maskRows == 0 : count > 0 && maskRows > 0 else { throw Wire.invalid }
        var editableCells: [Bool] = []
        editableCells.reserveCapacity(maskRows * count)
        for _ in 0..<(maskRows * count) { editableCells.append(try reply.boolean()) }
        let insertCapable = try reply.boolean()
        let insertCount = try reply.count(atMost: 128)
        guard insertCapable == (insertCount > 0) else { throw Wire.invalid }
        var insertColumns: [JDBCInsertColumn] = []
        for _ in 0..<insertCount {
            let raw: UInt8 = try reply.integer()
            guard (1...7).contains(raw) else { throw Wire.invalid }
            insertColumns.append(.init(rawValue: raw))
        }
        let deleteCount = try reply.count(atMost: options.size)
        var deletableRows: [Bool] = []
        for _ in 0..<deleteCount { deletableRows.append(try reply.boolean()) }
        let result = try decode(reply)
        guard snapshot == 0 || (count == result.columns.count && maskRows == result.rows.count),
              insertCount == 0 || insertCount == result.columns.count,
              deleteCount == 0 || (snapshot != 0 && deleteCount == result.rows.count) else { throw Wire.invalid }
        return JDBCTablePage(snapshot: snapshot, editable: editable, editableCells: editableCells,
                             insertColumns: insertColumns, deletableRows: deletableRows, sql: sql, result: result)
    }

    func planInsert(object: UInt32, values: [JDBCInsertValue]) throws -> String {
        try mutationPlan(12, payload: insertPayload(object: object, values: values))
    }

    func applyInsert(object: UInt32, values: [JDBCInsertValue]) throws {
        try applyMutation(13, payload: insertPayload(object: object, values: values), expected: 1)
    }

    func planDelete(snapshot: UInt32, rows: [Int]) throws -> String {
        try mutationPlan(14, payload: deletePayload(snapshot: snapshot, rows: rows), seconds: 25 + 0.3 * Double(rows.count))
    }

    func applyDelete(snapshot: UInt32, rows: [Int]) throws {
        // Revalidating every row can require several round trips per row over a remote connection.
        try applyMutation(15, payload: deletePayload(snapshot: snapshot, rows: rows), expected: rows.count,
                          seconds: 25 + 0.7 * Double(rows.count))
    }

    private func mutationPlan(_ op: UInt8, payload: Wire, seconds: Double = 25) throws -> String {
        var reply = try exchange(op, payload, seconds: seconds)
        let sql = try reply.text()
        try reply.end()
        return sql
    }

    private func applyMutation(_ op: UInt8, payload: Wire, expected: Int, seconds: Double = 25) throws {
        var reply = try exchange(op, payload, seconds: seconds)
        let count: Int64 = try reply.integer()
        try reply.end()
        guard count == Int64(expected) else { throw JDBCError("无法确认写入结果。请刷新数据后核对，不要重复提交。") }
    }

    private func insertPayload(object: UInt32, values: [JDBCInsertValue]) throws -> Wire {
        guard values.count <= 128, Set(values.map(\.column)).count == values.count,
              values.allSatisfy({ (0..<128).contains($0.column) && validTableValue($0.value ?? "") }),
              values.reduce(0, { $0 + ($1.value?.utf8.count ?? 0) }) <= 240 * 1024 else {
            throw JDBCError("新增数据超出大小上限。每个字段最多 4096 字节。")
        }
        var input = Wire()
        input.integer(object)
        input.integer(UInt32(values.count))
        for item in values {
            input.integer(UInt32(item.column))
            input.integer(item.value == nil ? UInt8(1) : UInt8(0))
            if let value = item.value { input.text(value) }
        }
        return input
    }

    private func deletePayload(snapshot: UInt32, rows: [Int]) throws -> Wire {
        guard snapshot > 0, (1...200).contains(rows.count), Set(rows).count == rows.count,
              rows.allSatisfy({ (0..<200).contains($0) }) else { throw JDBCError("请选择当前页内要删除的行。") }
        var input = Wire()
        input.integer(snapshot)
        input.integer(UInt32(rows.count))
        for row in rows { input.integer(UInt32(row)) }
        return input
    }

    func planEdit(snapshot: UInt32, row: Int, column: Int, value: String?) throws -> String {
        var result = try exchange(10, tableEdit(snapshot: snapshot, row: row, column: column, value: value))
        let sql = try result.text()
        try result.end()
        return sql
    }

    func applyEdit(snapshot: UInt32, row: Int, column: Int, value: String?) throws {
        var result = try exchange(11, tableEdit(snapshot: snapshot, row: row, column: column, value: value))
        let updated: Int64 = try result.integer()
        try result.end()
        guard updated == 1 else { throw JDBCError("未能确认恰好一行已更新。请刷新数据后核对。") }
    }

    private func validTableValue(_ value: String) -> Bool {
        value.utf8.count <= 4096 && !value.utf8.contains(0)
    }

    private func tableEdit(snapshot: UInt32, row: Int, column: Int, value: String?) throws -> Wire {
        guard snapshot > 0, (0..<200).contains(row), (0..<128).contains(column) else {
            throw JDBCError("单元格更新参数无效。")
        }
        guard (value?.utf8.count ?? 0) <= JDBCGridLimits.cellBytes else {
            throw JDBCError("新值超过 4 MiB，未更新。")
        }
        var request = Wire()
        request.integer(snapshot)
        request.integer(UInt32(row))
        request.integer(UInt32(column))
        request.integer(value == nil ? UInt8(1) : UInt8(0))
        request.text(value ?? "")
        return request
    }

    var closed: Bool { child == nil }
    func close() { child = nil }

    private func result(_ action: UInt8, object: UInt32) throws -> JDBCResult {
        var payload = Wire()
        payload.integer(object)
        return try decode(exchange(action, payload))
    }

    private func decode(_ wire: Wire) throws -> JDBCResult {
        var body = wire
        let truncated = try body.boolean()
        let updated: Int64 = try body.integer()
        var columns: [String] = []
        for _ in 0..<(try body.count(atMost: 128)) { columns.append(try body.text()) }
        var rows: [[JDBCCell]] = []
        for _ in 0..<(try body.count(atMost: 500)) {
            var row: [JDBCCell] = []
            for _ in columns {
                guard let kind = JDBCCell.Kind(rawValue: try body.integer()) else { throw Wire.invalid }
                let value = try body.text(atMost: JDBCGridLimits.cellBytes)
                guard (kind != .oversized && kind != .null) || value.isEmpty else { throw Wire.invalid }
                row.append(.init(kind: kind, value: value))
            }
            rows.append(row)
        }
        try body.end()
        return .init(columns: columns, rows: rows, truncated: truncated, updates: updated)
    }

    private func exchange(_ op: UInt8, _ body: Wire = Wire(), seconds: Double = 25) throws -> Wire {
        guard let child else { throw JDBCError("数据库连接已关闭。请重新打开。") }
        guard sequence != .max else { close(); throw JDBCError("数据库连接已达到请求上限。") }
        sequence += 1
        var header = Wire()
        header.integer(UInt32(body.data.count + 6))
        let version: UInt8 = 2
        header.integer(version)
        header.integer(sequence)
        header.integer(op)
        header.data.append(body.data)
        var reply: Wire
        let status: UInt8
        do {
            let limit = [4, 5, 9].contains(op) ? JDBCGridLimits.replyBytes : 1024 * 1024
            reply = Wire(data: try child.exchange(header.data, seconds: seconds, replyLimit: limit))
            guard try reply.integer() as UInt8 == version, try reply.integer() as UInt32 == sequence else { throw Wire.invalid }
            status = try reply.integer()
        } catch {
            close()
            if error is CancellationError { throw JDBCError("已取消。为避免重放请求，数据库连接已关闭。") }
            throw error
        }
        guard status != 0 else { return reply }
        let state = (try? reply.text()) ?? ""
        let vendorCode: Int32? = try? reply.integer()
        let sqlState = state.isEmpty ? "" : "（SQLSTATE \(state)）"
        let message = switch status {
        case 1: "数据库请求无效。"
        case 2: "JDBC 驱动无法加载。请检查驱动安装。"
        case 3 where launch.engine == .mysql && vendorCode == 3159:
            "服务器要求加密连接。请检查服务器是否提供 TLS。"
        case 3 where launch.engine == .mysql && vendorCode == 1130:
            "MySQL 拒绝了当前客户端地址。请核对账户允许连接的来源。"
        case 3 where state.hasPrefix("28"):
            "服务器拒绝账号认证\(sqlState)。请核对用户名、密码，以及该账号是否允许从此客户端连接。"
        case 3: "无法连接数据库\(sqlState)。请核对地址和端口，以及服务器是否可达。"
        case 4: "数据库未执行该操作\(sqlState)。请检查 SQL 和账户权限。"
        case 5: "结果超过大小上限。请缩小查询范围。"
        case 6: "数据库操作超时。"
        case 7: "SQLite 连接仅支持 SELECT 或只读 WITH 查询。"
        case 8: "此数据库对象不能显示建表或建视图语句。"
        case 9: "自定义 CA 无效或不可用。请选择未过期的签发 CA 证书，而非服务器证书或私钥。"
        case 10: "TLS 证书验证失败。请检查签发 CA、证书有效期，以及证书是否与连接的主机名或 IP 匹配。"
        case 11: "TLS 握手失败。请检查服务器是否支持兼容的 TLS 协议和加密套件。"
        case 12: "此 MySQL 账号在未加密连接上需要服务器公钥，FastShell 不会自动信任远程公钥。请让服务器提供 TLS，或使用配置了兼容认证的账号。"
        case 13: "未写入数据库：无法确认可更新的原始行。"
        case 14 where op == 12 || op == 13: "新增未提交：值无法原样写入，或表结构已改变。请核对字段后重试。"
        case 14 where op == 14 || op == 15: "所选行或表结构已改变，删除未提交。请刷新后重新选择。"
        case 14: "数据在读取后已改变，更新未提交。请刷新后再试。"
        case 15: "筛选或编辑值与字段类型不匹配。请核对输入和运算符。"
        case 16 where (12...15).contains(op): "这次行操作的预览或数据已过期，未写入。请刷新后重试。"
        case 16: "这次编辑的数据已过期，未写入。可先复制新值，再刷新数据重试。"
        case 17: "无法安全执行此行操作。请刷新数据；视图、只读表或无法核对原值的行不支持此操作。"
        case 18: "请填写所有必填字段，并确认不允许为空的字段没有设为 NULL。"
        case 19 where op == 10 || op == 11: "数据库转换后的值超过 4 MiB，未更新。"
        case 19: "单行数据超过读取上限。请查询较少的列再试。"
        case 20: "原值匹配到多行，未保存。"
        case 21: "新值与另一行冲突，未保存。"
        default: "数据库工作进程返回未知状态。"
        }
        let rejectedEdit = op == 11 && (status == 4 || status == 6)
        throw JDBCError(message, requiresEditRefresh: status == 14 || status == 16 || rejectedEdit)
    }
}

private struct Wire {
    static let invalid = JDBCError("数据库工作进程返回了无效数据。")
    var data = Data()
    private var start = 0

    init(data: Data = Data()) { self.data = data }
    mutating func integer<T: FixedWidthInteger>(_ x: T) {
        var value = x.bigEndian
        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }
    mutating func integer<T: FixedWidthInteger>() throws -> T {
        let size = MemoryLayout<T>.size
        guard data.count - start >= size else { throw Self.invalid }
        defer { start += size }
        return data.withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: start, as: T.self)) }
    }
    mutating func text(_ value: String) {
        integer(UInt32(value.utf8.count))
        data.append(contentsOf: value.utf8)
    }
    mutating func text(atMost max: Int = .max) throws -> String {
        let bytes = try count(atMost: min(max, data.count - start))
        guard bytes <= data.count - start, let text = String(data: data[start..<(start + bytes)], encoding: .utf8) else { throw Self.invalid }
        start += bytes
        return text
    }
    mutating func count(atMost max: Int) throws -> Int {
        let size: UInt32 = try integer()
        guard size <= max else { throw Self.invalid }
        return Int(size)
    }
    mutating func boolean() throws -> Bool {
        let value: UInt8 = try integer()
        guard value <= 1 else { throw Self.invalid }
        return value != 0
    }
    func end() throws { guard start == data.count else { throw Self.invalid } }
}

private final class JDBCChild {
    private let process = Process()
    private let pipes = (input: Pipe(), output: Pipe())
    private let scratch: JDBCScratch

    init(_ launch: JDBCLaunch) throws {
        scratch = try JDBCScratch()
        guard fcntl(pipes.input.fileHandleForWriting.fileDescriptor, F_SETFL, O_NONBLOCK) == 0,
              fcntl(pipes.input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
              fcntl(pipes.output.fileHandleForReading.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else {
            throw JDBCError("无法建立数据库工作进程通道。")
        }
        process.executableURL = launch.java
        process.arguments = ["-Xmx160m", "-XX:-HeapDumpOnOutOfMemoryError", "-XX:+ExitOnOutOfMemoryError",
                             "-Djava.io.tmpdir=\(scratch.url.path)", "-Duser.home=\(scratch.url.path)",
                             "-cp", launch.classpath, "fastshell.jdbc.Worker", launch.engine.rawValue]
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": scratch.url.path]
        process.currentDirectoryURL = scratch.url
        process.standardInput = pipes.input
        process.standardOutput = pipes.output
        process.standardError = FileHandle.nullDevice
        // Keep the temp directory alive until Foundation reaps the worker without blocking the JDBC actor.
        process.terminationHandler = { [scratch] _ in withExtendedLifetime(scratch) {} }
        do { try process.run() }
        catch { throw JDBCError("无法启动已安装的 Java 运行时。") }
    }

    deinit {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        try? pipes.input.fileHandleForWriting.close()
    }

    func exchange(_ input: Data, seconds: Double, replyLimit: Int) throws -> Data {
        let readFD = pipes.output.fileHandleForReading.fileDescriptor, writeFD = pipes.input.fileHandleForWriting.fileDescriptor
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        var offset = 0, size: Int?, result = Data()
        var buffer = [UInt8](repeating: 0, count: 32_768)
        while true {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw JDBCError("数据库工作进程超时，连接已关闭。") }
            var fds = [pollfd(fd: readFD, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: offset < input.count ? writeFD : -1, events: Int16(POLLOUT), revents: 0)]
            let events = poll(&fds, nfds_t(fds.count), 35)
            if events < 0 {
                if errno == EINTR { continue }
                throw JDBCError("数据库工作进程通道已关闭。")
            }
            if fds[0].revents != 0 {
                let count = read(readFD, &buffer, buffer.count)
                if count == 0 { throw JDBCError("数据库工作进程已退出。") }
                if count > 0 {
                    result.append(contentsOf: buffer.prefix(count))
                    if size == nil, result.count >= 4 {
                        let length = result.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) }
                        guard (6...replyLimit).contains(Int(length)) else { throw Wire.invalid }
                        size = Int(length) + 4
                    }
                    if let size, result.count >= size {
                        guard size == result.count, offset == input.count else { throw Wire.invalid }
                        return Data(result.dropFirst(4))
                    }
                } else if errno != EAGAIN && errno != EINTR { throw JDBCError("无法读取数据库结果。") }
            }
            if fds[1].revents != 0 {
                let count = input.withUnsafeBytes { write(writeFD, $0.baseAddress!.advanced(by: offset), input.count - offset) }
                if count > 0 { offset += count }
                else if count < 0 && errno != EAGAIN && errno != EINTR { throw JDBCError("无法将请求交给数据库工作进程。") }
            }
        }
    }
}
