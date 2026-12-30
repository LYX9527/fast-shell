import CryptoKit
import Darwin
import Foundation
import Security
import SQLite3

struct RDPProfile: Identifiable, Equatable, Codable, Sendable {
    static let defaultPort: UInt16 = 3389

    enum TrustMode: Int32, Codable, Sendable {
        case strictCA = 0
        case fingerprint = 1
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, host, port, user, domain, groupID, caPEM, trustMode, fingerprint, icon, sshProfileID
    }

    let id: UUID
    let name: String
    let host: String
    let port: UInt16
    let user: String
    let domain: String
    let groupID: UUID?
    let caPEM: String?
    let trustMode: TrustMode
    let fingerprint: String?
    let icon: ServerIconPreset
    let sshProfileID: UUID?

    init(id: UUID = UUID(), name: String, host: String, port: UInt16 = Self.defaultPort, user: String,
         domain: String = "", groupID: UUID? = nil, caPEM: String? = nil,
         trustMode: TrustMode? = nil, fingerprint: String? = nil, icon: ServerIconPreset = .desktop,
         sshProfileID: UUID? = nil) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.user = user
        self.domain = domain
        self.groupID = groupID
        self.caPEM = caPEM
        self.trustMode = trustMode ?? (caPEM == nil ? .fingerprint : .strictCA)
        self.fingerprint = fingerprint
        self.icon = icon
        self.sshProfileID = sshProfileID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let name = try container.decode(String.self, forKey: .name)
        let host = try container.decode(String.self, forKey: .host)
        let port = try container.decodeIfPresent(UInt16.self, forKey: .port) ?? Self.defaultPort
        let user = try container.decode(String.self, forKey: .user)
        let domain = try container.decodeIfPresent(String.self, forKey: .domain) ?? ""
        let groupID = try container.decodeIfPresent(UUID.self, forKey: .groupID)
        let caPEM = try container.decodeIfPresent(String.self, forKey: .caPEM)
        let trustMode = try container.decodeIfPresent(TrustMode.self, forKey: .trustMode)
        let fingerprint = try container.decodeIfPresent(String.self, forKey: .fingerprint)
        let icon = try container.decodeIfPresent(ServerIconPreset.self, forKey: .icon) ?? .desktop
        let sshProfileID = try container.decodeIfPresent(UUID.self, forKey: .sshProfileID)
        self.init(id: id, name: name, host: host, port: port, user: user, domain: domain,
                  groupID: groupID, caPEM: caPEM, trustMode: trustMode, fingerprint: fingerprint,
                  icon: icon, sshProfileID: sshProfileID)
    }

    /// Strips pinned server fingerprint trust state for portable exports.
    func portableCopy() -> RDPProfile {
        RDPProfile(id: id, name: name, host: host, port: port, user: user, domain: domain,
                   groupID: groupID, caPEM: caPEM, trustMode: caPEM == nil ? .fingerprint : .strictCA,
                   fingerprint: nil, icon: icon, sshProfileID: sshProfileID)
    }

    var endpoint: String {
        "\(host.contains(":") ? "[\(host)]" : host):\(port)"
    }

    var address: String {
        let account = domain.isEmpty ? user : "\(domain)\\\(user)"
        return "\(account) @ \(endpoint)"
    }

    func sameAccount(as other: Self) -> Bool {
        id == other.id && host == other.host && port == other.port && user == other.user && domain == other.domain
    }

    fileprivate var passwordBinding: Data {
        Data(["FastShell RDP password v1", id.uuidString, host, String(port), user, domain].joined(separator: "\n").utf8)
    }

    static func validFingerprint(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func validated() throws -> RDPProfile {
        let name = try Self.field(name, limit: 160, message: WorkbenchLocalization.string("请输入连接名称（最多 160 字节）。"))
        let hostError = WorkbenchLocalization.string("请输入不带端口的 DNS 名称、IPv4 或 IPv6 地址。")
        let host = try Self.field(host, limit: 1024, message: hostError)
        guard let host = ProfileDraft.normalizedHost(host) else { throw ProfileValidation(message: hostError) }
        guard port > 0 else { throw ProfileValidation(message: WorkbenchLocalization.string("端口必须在 1 到 65535 之间。")) }

        let accountError = WorkbenchLocalization.string("请输入有效的 Windows 用户名（最多 255 字节）。")
        let domainError = WorkbenchLocalization.string("请输入不含空白、斜杠或 @ 的域名（最多 255 字节）。")
        var user = try Self.field(user, limit: 511, message: accountError)
        var domain = try Self.field(domain, limit: 255, allowEmpty: true, message: domainError)
        let qualified = user.split(separator: "\\", omittingEmptySubsequences: false)
        if qualified.count > 1 {
            guard qualified.count == 2, !qualified[0].isEmpty, !qualified[1].isEmpty else {
                throw ProfileValidation(message: WorkbenchLocalization.string("请使用“域\\用户名”格式，或分别填写用户名和域。"))
            }
            guard domain.isEmpty else { throw ProfileValidation(message: WorkbenchLocalization.string("用户名已包含域，请将域字段留空。")) }
            domain = try Self.field(String(qualified[0]), limit: 255, message: domainError)
            user = String(qualified[1])
        }
        user = try Self.field(user, limit: 255, message: accountError)
        guard !user.contains("/") else { throw ProfileValidation(message: accountError) }
        guard !domain.contains(where: { $0.isWhitespace || $0 == "\\" || $0 == "/" || $0 == "@" }) else {
            throw ProfileValidation(message: domainError)
        }
        if user.contains("@") {
            let parts = user.split(separator: "@", omittingEmptySubsequences: false)
            guard domain.isEmpty, parts.count == 2, parts.allSatisfy({ !$0.isEmpty }),
                  !user.contains(where: \.isWhitespace) else {
                throw ProfileValidation(message: WorkbenchLocalization.string("请使用“用户名@域”格式，并将域字段留空。"))
            }
        }

        guard fingerprint.map(Self.validFingerprint) != false,
              trustMode == .fingerprint ? caPEM == nil : fingerprint == nil else {
            throw ProfileValidation(message: WorkbenchLocalization.string("服务器证书信任配置无效。"))
        }
        return try RDPProfile(id: id, name: name, host: host, port: port, user: user, domain: domain,
                              groupID: groupID, caPEM: caPEM.map(RDPPrivateCA.validatePEM),
                              trustMode: trustMode, fingerprint: fingerprint, icon: icon,
                              sshProfileID: sshProfileID)
    }

    private static func field(_ input: String, limit: Int, allowEmpty: Bool = false, message: String) throws -> String {
        let value = input.trimmingCharacters(in: .whitespaces)
        guard (allowEmpty || !value.isEmpty), value.utf8.count <= limit,
              !input.unicodeScalars.contains(where: { scalar in
                  if CharacterSet.controlCharacters.contains(scalar) { return true }
                  switch scalar.value {
                  case 0x061c, 0x200e...0x200f, 0x2028...0x202e, 0x2066...0x2069: return true
                  default: return false
                  }
              }) else { throw ProfileValidation(message: message) }
        return value
    }
}

enum RDPPrivateCA {
    static let maxFileBytes = 32 * 1024
    private static let maxDERBytes = 16 * 1024
    private static let start = "-----BEGIN CERTIFICATE-----"
    private static let end = "-----END CERTIFICATE-----"
    private static var invalid: ProfileValidation { ProfileValidation(message: WorkbenchLocalization.string("请选择单张 PEM 或 DER 格式的 X.509 CA 证书（最多 32 KiB），不要选择私钥或服务器证书。")) }

    static func read(_ url: URL) throws -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ProfileValidation(message: WorkbenchLocalization.string("无法读取证书文件。请选择本地证书文件。")) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              (1...Int64(maxFileBytes)).contains(info.st_size) else { throw invalid }
        var bytes = Data()
        while bytes.count <= maxFileBytes,
              let chunk = try file.read(upToCount: maxFileBytes + 1 - bytes.count), !chunk.isEmpty {
            bytes.append(chunk)
        }
        guard (1...maxFileBytes).contains(bytes.count) else { throw invalid }
        if let text = String(data: bytes, encoding: .utf8), text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(start) {
            return try validatePEM(text)
        }
        return try canonicalPEM(bytes)
    }

    static func validatePEM(_ input: String) throws -> String {
        guard input.utf8.count <= maxFileBytes else { throw invalid }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(start), text.hasSuffix(end), text.utf8.count > start.utf8.count + end.utf8.count else { throw invalid }
        let base64 = text.dropFirst(start.count).dropLast(end.count).utf8.filter { ![9, 10, 13, 32].contains($0) }
        guard let der = Data(base64Encoded: Data(base64)) else { throw invalid }
        return try canonicalPEM(der)
    }

    private static func canonicalPEM(_ der: Data) throws -> String {
        guard (1...maxDERBytes).contains(der.count),
              let certificate = SecCertificateCreateWithData(nil, der as CFData),
              SecCertificateCopyData(certificate) as Data == der, isCA(der) else { throw invalid }
        return "\(start)\n\(der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed]))\n\(end)\n"
    }

    // Security.framework parses the certificate. Read only the Basic Constraints CA bit from DER
    // because the system API for certificate display properties returns human-readable strings.
    private static func isCA(_ der: Data) -> Bool {
        var bytes = Array(der)[...]
        guard var cert = take(&bytes, tag: 0x30), bytes.isEmpty, var tbs = take(&cert, tag: 0x30) else { return false }
        while let tag = tbs.first, let value = take(&tbs, tag: tag) {
            guard tag == 0xa3 else { continue } // TBSCertificate.extensions [3] EXPLICIT
            var wrapper = value
            guard var extensions = take(&wrapper, tag: 0x30), wrapper.isEmpty else { return false }
            while !extensions.isEmpty {
                guard var ext = take(&extensions, tag: 0x30), let oid = take(&ext, tag: 0x06) else { return false }
                guard oid.elementsEqual([0x55, 0x1d, 0x13]) else { continue } // 2.5.29.19: Basic Constraints
                if ext.first == 0x01, take(&ext, tag: 0x01) == nil { return false }
                guard var value = take(&ext, tag: 0x04), ext.isEmpty,
                      var constraints = take(&value, tag: 0x30), value.isEmpty,
                      let ca = take(&constraints, tag: 0x01) else { return false }
                return ca.elementsEqual([0xff])
            }
            return false
        }
        return false
    }

    private static func take(_ bytes: inout ArraySlice<UInt8>, tag: UInt8) -> ArraySlice<UInt8>? {
        guard bytes.count >= 2, bytes.removeFirst() == tag else { return nil }
        var length = Int(bytes.removeFirst())
        if length >= 0x80 {
            let width = length & 0x7f
            guard (1...2).contains(width), bytes.count >= width, bytes.first != 0 else { return nil }
            length = 0
            for _ in 0..<width { length = (length << 8) | Int(bytes.removeFirst()) }
            guard length >= 0x80 else { return nil }
        }
        guard bytes.count >= length else { return nil }
        let value = bytes.prefix(length)
        bytes = bytes.dropFirst(length)
        return value
    }
}

extension ProfileStore {
    func rdpProfiles() throws -> [RDPProfile] {
        try withDatabase { database, _ in
            try transaction(on: database) { try readRDPProfiles(on: database) }
        }
    }

    func readAllRDPProfiles(on database: OpaquePointer) throws -> [RDPProfile] {
        try readRDPProfiles(on: database)
    }

    func insertImportedRDPProfile(_ input: RDPProfile, on database: OpaquePointer) throws {
        let profile = try input.portableCopy().validated()
        try statement("""
            CREATE TABLE IF NOT EXISTS rdp_profiles (
                id TEXT NOT NULL PRIMARY KEY, name TEXT NOT NULL, host TEXT NOT NULL,
                port INTEGER NOT NULL CHECK(typeof(port) = 'integer' AND port BETWEEN 1 AND 65535),
                username TEXT NOT NULL, domain TEXT NOT NULL,
                group_id TEXT REFERENCES connection_groups(id) ON DELETE SET NULL,
                ca_pem TEXT CHECK(length(CAST(ca_pem AS BLOB)) <= \(RDPPrivateCA.maxFileBytes)),
                trust_mode INTEGER CHECK(trust_mode IN (0, 1)),
                fingerprint TEXT CHECK(length(fingerprint) = 64),
                icon TEXT NOT NULL DEFAULT 'desktop');
            """, on: database) { row in
            guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
        }
        try ensureRDPTrustColumns(on: database)
        try statement("""
            INSERT INTO rdp_profiles (id, name, host, port, username, domain, group_id, ca_pem, trust_mode, icon, ssh_profile_id)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, (SELECT id FROM connection_groups WHERE id = ?7), ?8, ?9, ?10, ?11)
            """, on: database) { row in
            try bind(profile.id.uuidString, at: 1, on: row)
            try bind(profile.name, at: 2, on: row)
            try bind(profile.host, at: 3, on: row)
            guard sqlite3_bind_int(row, 4, Int32(profile.port)) == SQLITE_OK else { throw StoreError.database }
            try bind(profile.user, at: 5, on: row)
            try bind(profile.domain, at: 6, on: row)
            try bind(profile.groupID?.uuidString, at: 7, on: row)
            try bind(profile.caPEM, at: 8, on: row)
            try bind(profile.icon.rawValue, at: 10, on: row)
            try bind(profile.sshProfileID?.uuidString, at: 11, on: row)
            guard sqlite3_bind_int(row, 9, profile.trustMode.rawValue) == SQLITE_OK,
                  sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
        }
    }

    func rdpProfile(_ id: UUID) throws -> RDPProfile? {
        try withDatabase { database, _ in
            try transaction(on: database) { try readRDPProfiles(on: database, id: id).first }
        }
    }

    func hasRDPPassword(for profile: RDPProfile) throws -> Bool {
        try withDatabase { database, _ in
            try transaction(on: database) { try rdpPasswordRecord(for: profile, on: database) != nil }
        }
    }

    func readRDPPassword(for profile: RDPProfile) throws -> String? {
        try withDatabase { database, location in
            try transaction(on: database) {
                guard let sealed = try rdpPasswordRecord(for: profile, on: database) else { return nil }
                guard let key = try LocalPasswordKey.read(beside: location.appendingPathExtension("rdp")) else {
                    throw PasswordError.keyUnavailable
                }
                var bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key,
                                             authenticating: profile.passwordBinding)
                defer { bytes.resetBytes(in: 0..<bytes.count) }
                guard (1...4096).contains(bytes.count), !bytes.contains(0),
                      let secret = String(data: bytes, encoding: .utf8) else { throw PasswordError.invalidRecord }
                return secret
            }
        }
    }

    func saveRDPPassword(_ password: String, for profile: RDPProfile) throws {
        var bytes = Data(password.utf8)
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        guard (1...4096).contains(bytes.count), !bytes.contains(0) else { throw PasswordError.invalidRecord }
        try withDatabase { database, location in
            try transaction(on: database) {
                guard try rdpAccountMatches(profile, on: database) else { throw PasswordError.profileChanged }
                try ensureRDPCredentials(on: database)
                let path = location.appendingPathExtension("rdp")
                let key: SymmetricKey
                if let existing = try LocalPasswordKey.read(beside: path) { key = existing }
                else {
                    try statement("SELECT 1 FROM rdp_credentials LIMIT 1", on: database) { row in
                        switch sqlite3_step(row) {
                        case SQLITE_ROW: throw PasswordError.keyUnavailable
                        case SQLITE_DONE: break
                        default: throw StoreError.database
                        }
                    }
                    key = try LocalPasswordKey.create(beside: path)
                }
                guard let sealed = try AES.GCM.seal(bytes, using: key, authenticating: profile.passwordBinding).combined else {
                    throw PasswordError.invalidRecord
                }
                try statement("""
                    INSERT INTO rdp_credentials (profile_id, sealed) VALUES (?1, ?2)
                    ON CONFLICT(profile_id) DO UPDATE SET sealed = excluded.sealed;
                    """, on: database) { row in
                        try bind(profile.id.uuidString, at: 1, on: row)
                        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                        let result = sealed.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in sqlite3_bind_blob(row, 2, raw.baseAddress, Int32(raw.count), transient) }
                        guard result == SQLITE_OK, sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                }
            }
        }
    }

    func removeRDPPassword(for profile: RDPProfile) throws {
        try withDatabase { database, _ in
            try transaction(on: database) {
                guard try rdpAccountMatches(profile, on: database) else { throw PasswordError.profileChanged }
                guard try hasRDPTable("rdp_credentials", on: database) else { return }
                try statement("DELETE FROM rdp_credentials WHERE profile_id = ?1", on: database) { row in
                    try bind(profile.id.uuidString, at: 1, on: row)
                    guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                }
            }
        }
    }

    private func rdpAccountMatches(_ profile: RDPProfile, on database: OpaquePointer) throws -> Bool {
        try readRDPProfiles(on: database, id: profile.id).first?.sameAccount(as: profile) == true
    }

    private func rdpPasswordRecord(for profile: RDPProfile, on database: OpaquePointer) throws -> Data? {
        guard try hasRDPTable("rdp_credentials", on: database), try rdpAccountMatches(profile, on: database) else { return nil }
        return try statement("SELECT sealed FROM rdp_credentials WHERE profile_id = ?1", on: database) { row in
            try bind(profile.id.uuidString, at: 1, on: row)
            switch sqlite3_step(row) {
            case SQLITE_ROW:
                let count = Int(sqlite3_column_bytes(row, 0))
                guard (29...4124).contains(count), sqlite3_column_type(row, 0) == SQLITE_BLOB,
                      let bytes = sqlite3_column_blob(row, 0) else { throw PasswordError.invalidRecord }
                return Data(bytes: bytes, count: count)
            case SQLITE_DONE: return nil
            default: throw StoreError.database
            }
        }
    }

    private func ensureRDPCredentials(on database: OpaquePointer) throws {
        let schema = ["""
            CREATE TABLE IF NOT EXISTS rdp_credentials (
                profile_id TEXT NOT NULL PRIMARY KEY REFERENCES rdp_profiles(id) ON DELETE CASCADE,
                sealed BLOB NOT NULL CHECK(typeof(sealed) = 'blob' AND length(sealed) BETWEEN 29 AND 4124));
            """, """
            CREATE TRIGGER IF NOT EXISTS rdp_discard_stale_password
            AFTER UPDATE OF host, port, username, domain ON rdp_profiles
            WHEN NEW.host <> OLD.host OR NEW.port <> OLD.port OR NEW.username <> OLD.username OR NEW.domain <> OLD.domain
            BEGIN DELETE FROM rdp_credentials WHERE profile_id = OLD.id; END;
            """]
        for sql in schema {
            try statement(sql, on: database) { row in
                guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
            }
        }
    }

    // An explicit confirmation applies only to the same saved endpoint, policy and
    // previous pin. A stale prompt cannot overwrite a newer choice from another window.
    func confirmRDPCertificate(_ fingerprint: String, for profile: RDPProfile) throws -> Bool {
        guard RDPProfile.validFingerprint(fingerprint), profile.trustMode == .fingerprint else { return false }
        return try withDatabase { database, _ in
            try transaction(on: database) {
                guard try hasRDPProfiles(on: database) else { return false }
                try ensureRDPTrustColumns(on: database)
                return try statement("""
                    UPDATE rdp_profiles SET fingerprint = ?1 WHERE id = ?2 AND host = ?3 AND port = ?4
                        AND COALESCE(trust_mode, CASE WHEN ca_pem IS NULL THEN 1 ELSE 0 END) = 1
                        AND fingerprint IS ?5;
                    """, on: database) { row in
                    try bind(fingerprint, at: 1, on: row)
                    try bind(profile.id.uuidString, at: 2, on: row)
                    try bind(profile.host, at: 3, on: row)
                    guard sqlite3_bind_int(row, 4, Int32(profile.port)) == SQLITE_OK else { throw StoreError.database }
                    try bind(profile.fingerprint, at: 5, on: row)
                    guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                    return sqlite3_changes(database) == 1
                }
            }
        }
    }

    func saveRDPProfile(_ input: RDPProfile) throws -> [RDPProfile] {
        let profile = try input.validated()
        return try withDatabase { database, _ in
            try transaction(on: database) {
                // Optional additive table: older versions can still open the SSH catalog. The shared
                // group foreign key atomically ungroups RDP connections when a group is deleted.
                try statement("""
                    CREATE TABLE IF NOT EXISTS rdp_profiles (
                        id TEXT NOT NULL PRIMARY KEY, name TEXT NOT NULL, host TEXT NOT NULL,
                        port INTEGER NOT NULL CHECK(typeof(port) = 'integer' AND port BETWEEN 1 AND 65535),
                        username TEXT NOT NULL, domain TEXT NOT NULL,
                        group_id TEXT REFERENCES connection_groups(id) ON DELETE SET NULL,
                        ca_pem TEXT CHECK(length(CAST(ca_pem AS BLOB)) <= \(RDPPrivateCA.maxFileBytes)),
                        trust_mode INTEGER CHECK(trust_mode IN (0, 1)),
                        fingerprint TEXT CHECK(length(fingerprint) = 64),
                        icon TEXT NOT NULL DEFAULT 'desktop');
                    """, on: database) { row in
                    guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                }
                try ensureRDPTrustColumns(on: database)
                try statement("""
                    INSERT INTO rdp_profiles (id, name, host, port, username, domain, group_id, ca_pem, trust_mode, icon, ssh_profile_id)
                    VALUES (?1, ?2, ?3, ?4, ?5, ?6, (SELECT id FROM connection_groups WHERE id = ?7), ?8, ?9, ?10, ?11)
                    ON CONFLICT(id) DO UPDATE SET name = excluded.name, host = excluded.host, port = excluded.port,
                        username = excluded.username, domain = excluded.domain, group_id = excluded.group_id,
                        ca_pem = excluded.ca_pem, trust_mode = excluded.trust_mode, icon = excluded.icon,
                        ssh_profile_id = excluded.ssh_profile_id,
                        fingerprint = CASE WHEN excluded.trust_mode = 1 AND rdp_profiles.host = excluded.host
                            AND rdp_profiles.port = excluded.port THEN rdp_profiles.fingerprint ELSE NULL END;
                    """, on: database) { row in
                    try bind(profile.id.uuidString, at: 1, on: row)
                    try bind(profile.name, at: 2, on: row)
                    try bind(profile.host, at: 3, on: row)
                    guard sqlite3_bind_int(row, 4, Int32(profile.port)) == SQLITE_OK else { throw StoreError.database }
                    try bind(profile.user, at: 5, on: row)
                    try bind(profile.domain, at: 6, on: row)
                    try bind(profile.groupID?.uuidString, at: 7, on: row)
                    try bind(profile.caPEM, at: 8, on: row)
                    try bind(profile.icon.rawValue, at: 10, on: row)
                    try bind(profile.sshProfileID?.uuidString, at: 11, on: row)
                    guard sqlite3_bind_int(row, 9, profile.trustMode.rawValue) == SQLITE_OK,
                          sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                }
                return try readRDPProfiles(on: database)
            }
        }
    }

    func deleteRDPProfile(_ id: UUID) throws -> [RDPProfile] {
        try withDatabase { database, _ in
            try transaction(on: database) {
                guard try hasRDPProfiles(on: database) else { return [] }
                try statement("DELETE FROM rdp_profiles WHERE id = ?1", on: database) { row in
                    try bind(id.uuidString, at: 1, on: row)
                    guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                }
                return try readRDPProfiles(on: database)
            }
        }
    }

    private func hasRDPProfiles(on database: OpaquePointer) throws -> Bool {
        try hasRDPTable("rdp_profiles", on: database)
    }

    private func hasRDPTable(_ name: String, on database: OpaquePointer) throws -> Bool {
        try statement("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1", on: database) { row in
            try bind(name, at: 1, on: row)
            return switch sqlite3_step(row) {
            case SQLITE_ROW: true
            case SQLITE_DONE: false
            default: throw StoreError.database
            }
        }
    }

    // Build 2 stored only ca_pem. Retain strict mode for those profiles that imported a
    // private CA; other old profiles and all new profiles default to fingerprint confirmation.
    private func ensureRDPTrustColumns(on database: OpaquePointer) throws {
        let columns = try statement("PRAGMA table_info(rdp_profiles)", on: database) { row in
            var columns: Set<String> = []
            while true {
                switch sqlite3_step(row) {
                case SQLITE_DONE: return columns
                case SQLITE_ROW:
                    guard let name = sqlite3_column_text(row, 1) else { throw StoreError.database }
                    columns.insert(String(cString: name))
                default: throw StoreError.database
                }
            }
        }
        if !columns.contains("trust_mode") {
            try statement("ALTER TABLE rdp_profiles ADD COLUMN trust_mode INTEGER CHECK(trust_mode IN (0, 1))", on: database) { row in
                guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
            }
        }
        if !columns.contains("fingerprint") {
            try statement("ALTER TABLE rdp_profiles ADD COLUMN fingerprint TEXT CHECK(length(fingerprint) = 64)", on: database) { row in
                guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
            }
        }
        if !columns.contains("icon") {
            try statement("ALTER TABLE rdp_profiles ADD COLUMN icon TEXT NOT NULL DEFAULT 'desktop'", on: database) { row in
                guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
            }
        }
        if !columns.contains("ssh_profile_id") {
            try statement("ALTER TABLE rdp_profiles ADD COLUMN ssh_profile_id TEXT", on: database) { row in
                guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
            }
        }
        // Keep legacy endpoint edits from retargeting an existing fingerprint.
        try statement("""
            CREATE TRIGGER IF NOT EXISTS rdp_discard_stale_fingerprint
            AFTER UPDATE OF host, port, ca_pem ON rdp_profiles
            WHEN (NEW.fingerprint IS NOT NULL AND (NEW.host <> OLD.host OR NEW.port <> OLD.port))
                 OR (NEW.trust_mode = 1 AND NEW.ca_pem IS NOT NULL)
            BEGIN
                UPDATE rdp_profiles SET fingerprint = NULL,
                    trust_mode = CASE WHEN NEW.ca_pem IS NOT NULL THEN 0 ELSE NEW.trust_mode END
                WHERE id = NEW.id;
            END;
            """, on: database) { row in
            guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
        }
    }

    private func readRDPProfiles(on database: OpaquePointer, id: UUID? = nil) throws -> [RDPProfile] {
        guard try hasRDPProfiles(on: database) else { return [] }
        try ensureRDPTrustColumns(on: database)
        let select = "SELECT id, name, host, port, username, domain, group_id, ca_pem, trust_mode, fingerprint, icon, ssh_profile_id FROM rdp_profiles"
        return try statement(select + (id == nil ? " ORDER BY id" : " WHERE id = ?1"), on: database) { row in
            if let id { try bind(id.uuidString, at: 1, on: row) }
            func string(_ index: Int32, limit: Int) throws -> String {
                guard sqlite3_column_type(row, index) == SQLITE_TEXT,
                      let bytes = sqlite3_column_text(row, index) else { throw StoreError.invalidRecord }
                let count = Int(sqlite3_column_bytes(row, index))
                guard count <= limit,
                      let value = String(bytes: UnsafeBufferPointer(start: bytes, count: count), encoding: .utf8),
                      !value.utf8.contains(0) else { throw StoreError.invalidRecord }
                return value
            }
            var profiles: [RDPProfile] = []
            while true {
                switch sqlite3_step(row) {
                case SQLITE_DONE: return profiles
                case SQLITE_ROW:
                    guard let id = try UUID(uuidString: string(0, limit: 36)),
                          sqlite3_column_type(row, 3) == SQLITE_INTEGER,
                          let port = UInt16(exactly: sqlite3_column_int64(row, 3)) else { throw StoreError.invalidRecord }
                    var groupID: UUID?
                    if sqlite3_column_type(row, 6) != SQLITE_NULL {
                        guard let group = try UUID(uuidString: string(6, limit: 36)) else { throw StoreError.invalidRecord }
                        groupID = group
                    }
                    let caPEM = if sqlite3_column_type(row, 7) == SQLITE_NULL { nil as String? }
                                else { try string(7, limit: RDPPrivateCA.maxFileBytes) }
                    let trustMode: RDPProfile.TrustMode?
                    switch sqlite3_column_type(row, 8) {
                    case SQLITE_NULL: trustMode = nil
                    case SQLITE_INTEGER:
                        guard let raw = Int32(exactly: sqlite3_column_int64(row, 8)),
                              let mode = RDPProfile.TrustMode(rawValue: raw) else { throw StoreError.invalidRecord }
                        trustMode = mode
                    default: throw StoreError.invalidRecord
                    }
                    let fingerprint = if sqlite3_column_type(row, 9) == SQLITE_NULL { nil as String? }
                                      else { try string(9, limit: 64) }
                    let sshProfileID: UUID? = if sqlite3_column_type(row, 11) == SQLITE_NULL { nil }
                                              else { UUID(uuidString: try string(11, limit: 36)) }
                    profiles.append(try RDPProfile(id: id, name: string(1, limit: 160), host: string(2, limit: 1024), port: port,
                                                  user: string(4, limit: 255), domain: string(5, limit: 255), groupID: groupID,
                                                  caPEM: caPEM, trustMode: trustMode, fingerprint: fingerprint,
                                                  icon: ServerIconPreset(rawValue: string(10, limit: 64)) ?? .desktop,
                                                  sshProfileID: sshProfileID).validated())
                default: throw StoreError.database
                }
            }
        }
    }
}
