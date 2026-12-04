import CryptoKit
import Darwin
import Foundation
import SQLite3

struct PasswordScope: Sendable {
    let profile: ConnectionProfile
    let key: SSHHostKey
    let via: [ConnectionProfile]

    init(profile: ConnectionProfile, key: SSHHostKey, via: [ConnectionProfile] = []) {
        self.profile = profile
        self.key = key
        self.via = via
    }

    fileprivate static func routeBinding(_ via: [ConnectionProfile]) -> String {
        guard !via.isEmpty else { return "" }
        // Bind credentials to the exact predecessor profiles/accounts, not just the pin's endpoint identities.
        let fields = via.flatMap {
            [$0.id.uuidString, Data($0.host.utf8).base64EncodedString(), String($0.port),
             Data($0.user.utf8).base64EncodedString(), $0.authentication.rawValue]
        }
        return Data(SHA256.hash(data: Data(fields.joined(separator: "\n").utf8))).base64EncodedString()
    }

    var authenticatedData: Data {
        // Preserve v3 direct ciphertext. Routed credentials use a separate version and authenticate the route.
        var fields = [via.isEmpty ? "FastShell SSH password v1" : "FastShell SSH password v2",
                      profile.id.uuidString, profile.host, String(profile.port), profile.user, key.encoded]
        if !via.isEmpty { fields.append(Self.routeBinding(via)) }
        return Data(fields.joined(separator: "\n").utf8)
    }
}

struct PrivateKeyCredential: Sendable {
    static let maximumBytes = 65_536
    static let maximumPassphraseBytes = 4_096
    let key: Data
    let passphrase: Data

    static func readFile(_ url: URL, passphrase: String) throws -> Self {
        let secret = Data(passphrase.utf8)
        guard secret.count <= maximumPassphraseBytes else {
            throw ProfileValidation(message: WorkbenchLocalization.string("私钥口令不能超过 4096 字节。"))
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ProfileValidation(message: WorkbenchLocalization.string("无法读取私钥。请选择本机的普通文件。")) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              (1...Int64(maximumBytes)).contains(info.st_size),
              let bytes = try? file.read(upToCount: maximumBytes + 1), bytes.count == Int(info.st_size) else {
            throw ProfileValidation(message: WorkbenchLocalization.string("请选择可读取的私钥文件（不超过 64 KiB，不支持符号链接）。"))
        }
        return Self(key: bytes, passphrase: secret)
    }
}

enum ConnectionCredential: Sendable {
    case password(String)
    case privateKey(PrivateKeyCredential)
}

extension ProfileStore {
    enum PasswordError: Error { case invalidRecord, keyUnavailable, profileChanged }

    func save(_ profile: ConnectionProfile, credential: ConnectionCredential?) throws -> [ConnectionProfile] {
        try saveProfile(profile) { database, location in
            guard let credential else {
                if profile.authentication == .key {
                    let via = try Array(connectionPlan(for: profile, on: database).dropLast())
                    guard try configuredRecord(for: profile, via: via, on: database) != nil else {
                        throw ProfileValidation(message: WorkbenchLocalization.string("请为此连接选择私钥文件。"))
                    }
                }
                return
            }
            var secret: Data
            switch credential {
            case let .password(password):
                guard profile.authentication == .password else { throw PasswordError.profileChanged }
                secret = Data(password.utf8)
                guard (1...4096).contains(secret.count) else { throw PasswordError.invalidRecord }
            case let .privateKey(credential):
                guard profile.authentication == .key else { throw PasswordError.profileChanged }
                let count = credential.key.count
                guard (1...PrivateKeyCredential.maximumBytes).contains(count),
                      credential.passphrase.count <= PrivateKeyCredential.maximumPassphraseBytes else {
                    throw PasswordError.invalidRecord
                }
                var size = UInt32(count).bigEndian
                secret = withUnsafeBytes(of: &size) { Data($0) }
                secret.append(credential.key)
                secret.append(credential.passphrase)
            }
            defer { secret.resetBytes(in: 0..<secret.count) }
            let route = try storedPasswordRoute(for: profile, on: database)
            let secretKey = try credentialKeyForWrite(beside: location, on: database)
            try writeConfigured(secret, profile: profile, route: route, verifiedKey: nil, secretKey: secretKey, on: database)
            try deleteLegacyPassword(profile.id, on: database)
        }
    }

    func readPrivateKey(for scope: PasswordScope) throws -> PrivateKeyCredential? {
        guard scope.profile.authentication == .key else { return nil }
        return try withDatabase { database, location in
            try transaction(on: database) {
                guard let record = try configuredRecord(for: scope.profile, via: scope.via, on: database),
                      var secret = try unlockConfigured(record, for: scope.profile, verifiedKey: scope.key,
                                                        beside: location, on: database) else { return nil }
                defer { secret.resetBytes(in: 0..<secret.count) }
                guard secret.count > 4 else { throw PasswordError.invalidRecord }
                let size = secret.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
                guard (1...PrivateKeyCredential.maximumBytes).contains(size), size <= secret.count - 4,
                      secret.count - 4 - size <= PrivateKeyCredential.maximumPassphraseBytes else { throw PasswordError.invalidRecord }
                return PrivateKeyCredential(key: secret.subdata(in: 4..<(4 + size)), passphrase: secret.subdata(in: (4 + size)..<secret.count))
            }
        }
    }

    func containsPassword(for profile: ConnectionProfile, verifiedKey: SSHHostKey? = nil,
                          via: [ConnectionProfile] = []) throws -> Bool {
        guard profile.authentication == .password else { return false }
        return try withDatabase { database, _ in
            try transaction(on: database, immediate: false) {
                if let record = try configuredRecord(for: profile, via: via, on: database) {
                    return record.key == nil || verifiedKey == nil || record.key == verifiedKey
                }
                guard let record = try passwordRecord(for: profile, via: via, on: database) else { return false }
                return verifiedKey.map { $0 == record.key } ?? true
            }
        }
    }

    func readPassword(for profile: ConnectionProfile, verifiedKey: SSHHostKey? = nil,
                      via: [ConnectionProfile] = []) throws -> String? {
        guard profile.authentication == .password else { return nil }
        return try withDatabase { database, location in
            try transaction(on: database, immediate: verifiedKey != nil) {
                var secret: Data
                if let record = try configuredRecord(for: profile, via: via, on: database) {
                    guard let opened = try unlockConfigured(record, for: profile, verifiedKey: verifiedKey,
                                                           beside: location, on: database) else { return nil }
                    secret = opened
                } else {
                    guard let record = try passwordRecord(for: profile, via: via, on: database),
                          verifiedKey.map({ $0 == record.key }) ?? true else { return nil }
                    guard let key = try LocalPasswordKey.read(beside: location) else { throw PasswordError.keyUnavailable }
                    let box = try AES.GCM.SealedBox(combined: record.sealed)
                    let scope = PasswordScope(profile: profile, key: record.key, via: via)
                    secret = try AES.GCM.open(box, using: key, authenticating: scope.authenticatedData)
                }
                defer { secret.resetBytes(in: 0..<secret.count) }
                guard secret.count <= 4096, let password = String(data: secret, encoding: .utf8) else { throw PasswordError.invalidRecord }
                return password
            }
        }
    }

    func savePassword(_ password: String, for scope: PasswordScope) throws {
        guard password.utf8.count <= 4096 else { throw PasswordError.invalidRecord }
        guard scope.profile.authentication == .password else { throw PasswordError.profileChanged }
        try withDatabase { database, location in
            try transaction(on: database) {
                let current = try statement("SELECT 1 FROM profiles p WHERE \(Self.passwordEndpoint)", on: database) { row in
                    try bindPasswordEndpoint(scope.profile, on: row)
                    switch sqlite3_step(row) {
                    case SQLITE_ROW: return true
                    case SQLITE_DONE: return false
                    default: throw StoreError.database
                    }
                }
                let binding = PasswordScope.routeBinding(scope.via)
                guard current, try storedPasswordRoute(for: scope.profile, on: database) == binding else {
                    throw PasswordError.profileChanged
                }
                let key = try credentialKeyForWrite(beside: location, on: database)
                var secret = Data(password.utf8)
                defer { secret.resetBytes(in: 0..<secret.count) }
                guard let sealed = try AES.GCM.seal(secret, using: key, authenticating: scope.authenticatedData).combined
                else { throw PasswordError.invalidRecord }
                try statement("""
                    INSERT INTO profile_passwords (profile_id, public_key, sealed, route) VALUES (?1, ?2, ?3, ?4)
                    ON CONFLICT(profile_id) DO UPDATE SET public_key=excluded.public_key, sealed=excluded.sealed, route=excluded.route
                    """, on: database) { row in
                    try bind(scope.profile.id.uuidString, at: 1, on: row)
                    try bind(scope.key.encoded, at: 2, on: row)
                    try bind(binding, at: 4, on: row)
                    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                    let bound = sealed.withUnsafeBytes { sqlite3_bind_blob(row, 3, $0.baseAddress, Int32($0.count), transient) }
                    guard bound == SQLITE_OK, sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                }
                try deleteConfiguredPassword(scope.profile.id, on: database)
            }
        }
    }

    func removePassword(for profile: UUID) throws {
        try withDatabase { database, _ in
            try transaction(on: database) {
                try deleteLegacyPassword(profile, on: database)
                try deleteConfiguredPassword(profile, on: database)
            }
        }
    }

    private func deleteLegacyPassword(_ profile: UUID, on database: OpaquePointer) throws {
        try statement("DELETE FROM profile_passwords WHERE profile_id = ?1", on: database) { row in
            try bind(profile.uuidString, at: 1, on: row)
            guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
        }
    }

    private func deleteConfiguredPassword(_ profile: UUID, on database: OpaquePointer) throws {
        try statement("""
            DELETE FROM configured_credentials WHERE profile_id = ?1
              AND EXISTS (SELECT 1 FROM profiles WHERE id = ?1 AND authentication = 'password')
            """, on: database) { row in
            try bind(profile.uuidString, at: 1, on: row)
            guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
        }
    }

    private func credentialKeyForWrite(beside location: URL, on database: OpaquePointer) throws -> SymmetricKey {
        if let existing = try LocalPasswordKey.read(beside: location) { return existing }
        // Missing keys must not silently invalidate any existing ciphertext.
        try statement("SELECT 1 FROM profile_passwords UNION ALL SELECT 1 FROM configured_credentials LIMIT 1", on: database) { row in
            switch sqlite3_step(row) {
            case SQLITE_ROW: throw PasswordError.keyUnavailable
            case SQLITE_DONE: break
            default: throw StoreError.database
            }
        }
        return try LocalPasswordKey.create(beside: location)
    }

    private struct ConfiguredRecord {
        let key: SSHHostKey?
        let route: String
        let sealed: Data
    }

    private func configuredRecord(for profile: ConnectionProfile, via: [ConnectionProfile],
                                  on database: OpaquePointer) throws -> ConfiguredRecord? {
        let binding = PasswordScope.routeBinding(via)
        let record: ConfiguredRecord? = try statement("""
            SELECT c.public_key, c.sealed FROM configured_credentials c JOIN profiles p ON p.id = c.profile_id
            WHERE p.id = ?1 AND p.host = ?2 AND p.port = ?3 AND p.username = ?4
              AND p.jump_profile_id IS ?5 AND c.route = ?6 AND p.authentication = ?7
            """, on: database) { row in
            try bindPasswordEndpoint(profile, on: row)
            try bind(binding, at: 6, on: row)
            try bind(profile.authentication.rawValue, at: 7, on: row)
            switch sqlite3_step(row) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                let key: SSHHostKey?
                if sqlite3_column_type(row, 0) == SQLITE_NULL { key = nil }
                else {
                    guard let bytes = sqlite3_column_text(row, 0), sqlite3_column_bytes(row, 0) == 68,
                          let parsed = SSHHostKey(encoded: String(decoding: UnsafeBufferPointer(start: bytes, count: 68), as: UTF8.self)) else {
                        throw PasswordError.invalidRecord
                    }
                    key = parsed
                }
                let size = Int(sqlite3_column_bytes(row, 1))
                let cap = profile.authentication == .password ? 4124 : 69664
                guard sqlite3_column_type(row, 1) == SQLITE_BLOB, (29...cap).contains(size),
                      let sealed = sqlite3_column_blob(row, 1) else { throw PasswordError.invalidRecord }
                return ConfiguredRecord(key: key, route: binding, sealed: Data(bytes: sealed, count: size))
            default: throw StoreError.database
            }
        }
        guard let record, try storedPasswordRoute(for: profile, on: database) == binding else { return nil }
        return record
    }

    private func configuredAAD(_ profile: ConnectionProfile, route: String, key: SSHHostKey?) -> Data {
        Data(["FastShell configured SSH credential v1", profile.id.uuidString, profile.host, String(profile.port),
              profile.user, profile.authentication.rawValue, route, key?.encoded ?? ""].joined(separator: "\n").utf8)
    }

    private func unlockConfigured(_ record: ConfiguredRecord, for profile: ConnectionProfile, verifiedKey: SSHHostKey?,
                                  beside location: URL, on database: OpaquePointer) throws -> Data? {
        if let verifiedKey, let pinned = record.key, pinned != verifiedKey { return nil }
        guard let key = try LocalPasswordKey.read(beside: location) else { throw PasswordError.keyUnavailable }
        var secret = try AES.GCM.open(AES.GCM.SealedBox(combined: record.sealed), using: key,
                                     authenticating: configuredAAD(profile, route: record.route, key: record.key))
        if let verifiedKey, record.key == nil {
            // Only the verified SSH challenge path passes a key. Pin on first use, never on preview.
            do { try writeConfigured(secret, profile: profile, route: record.route, verifiedKey: verifiedKey, secretKey: key, on: database) }
            catch { secret.resetBytes(in: 0..<secret.count); throw error }
        }
        return secret
    }

    private func writeConfigured(_ secret: Data, profile: ConnectionProfile, route: String, verifiedKey: SSHHostKey?,
                                 secretKey: SymmetricKey, on database: OpaquePointer) throws {
        let aad = configuredAAD(profile, route: route, key: verifiedKey)
        guard let sealed = try AES.GCM.seal(secret, using: secretKey, authenticating: aad).combined else {
            throw PasswordError.invalidRecord
        }
        try statement("""
            INSERT INTO configured_credentials (profile_id, route, public_key, sealed) VALUES (?1, ?2, ?3, ?4)
            ON CONFLICT(profile_id) DO UPDATE SET route=excluded.route, public_key=excluded.public_key, sealed=excluded.sealed
            """, on: database) { row in
            try bind(profile.id.uuidString, at: 1, on: row)
            try bind(route, at: 2, on: row)
            try bind(verifiedKey?.encoded, at: 3, on: row)
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            let status = sealed.withUnsafeBytes { sqlite3_bind_blob(row, 4, $0.baseAddress, Int32($0.count), transient) }
            guard status == SQLITE_OK, sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
        }
    }

    private static let passwordEndpoint = """
        p.id = ?1 AND p.host = ?2 AND p.port = ?3 AND p.username = ?4 AND p.authentication = 'password'
        AND p.jump_profile_id IS ?5
        """

    private func bindPasswordEndpoint(_ profile: ConnectionProfile, on row: OpaquePointer) throws {
        try bind(profile.id.uuidString, at: 1, on: row)
        try bind(profile.host, at: 2, on: row)
        guard sqlite3_bind_int(row, 3, Int32(profile.port)) == SQLITE_OK else { throw StoreError.database }
        try bind(profile.user, at: 4, on: row)
        try bind(profile.jumpID?.uuidString, at: 5, on: row)
    }

    private func storedPasswordRoute(for profile: ConnectionProfile, on database: OpaquePointer) throws -> String {
        guard profile.jumpID != nil else { return "" }
        let plan = try connectionPlan(for: profile, on: database)
        return PasswordScope.routeBinding(Array(plan.dropLast()))
    }

    private func passwordRecord(for profile: ConnectionProfile, via: [ConnectionProfile],
                                on database: OpaquePointer) throws -> (key: SSHHostKey, sealed: Data)? {
        guard profile.authentication == .password else { return nil }
        let binding = PasswordScope.routeBinding(via)
        let record: (key: SSHHostKey, sealed: Data)? = try statement("""
            SELECT c.public_key, c.sealed FROM profile_passwords c JOIN profiles p ON p.id = c.profile_id
            WHERE \(Self.passwordEndpoint) AND c.route = ?6
            """, on: database) { row in
            try bindPasswordEndpoint(profile, on: row)
            try bind(binding, at: 6, on: row)
            switch sqlite3_step(row) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                let size = Int(sqlite3_column_bytes(row, 1))
                guard let encoded = sqlite3_column_text(row, 0), sqlite3_column_bytes(row, 0) == 68,
                      let key = SSHHostKey(encoded: String(decoding: UnsafeBufferPointer(start: encoded, count: 68), as: UTF8.self)),
                      sqlite3_column_type(row, 1) == SQLITE_BLOB, (28...4124).contains(size),
                      let sealed = sqlite3_column_blob(row, 1) else { throw PasswordError.invalidRecord }
                return (key, Data(bytes: sealed, count: size))
            default: throw StoreError.database
            }
        }
        guard let record, try storedPasswordRoute(for: profile, on: database) == binding else { return nil }
        return record
    }
}

// SSH and JDBC use the same key-file rules, with separate keys beside their catalogs.
enum LocalPasswordKey {
    private static func path(beside database: URL) -> URL { database.appendingPathExtension("password-key") }

    static func read(beside database: URL) throws -> SymmetricKey? {
        let descriptor = open(path(beside: database).path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if descriptor == -1, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw ProfileStore.PasswordError.keyUnavailable }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              (info.st_mode & 0o777) == 0o600, info.st_uid == geteuid(), info.st_size == 32,
              var bytes = try file.read(upToCount: 33), bytes.count == 32 else {
            throw ProfileStore.PasswordError.keyUnavailable
        }
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        return SymmetricKey(data: bytes)
    }

    static func create(beside database: URL) throws -> SymmetricKey {
        let target = path(beside: database)
        var template = Array(target.appendingPathExtension("XXXXXX").path.utf8CString)
        let descriptor = mkstemp(&template)
        guard descriptor >= 0 else { throw ProfileStore.PasswordError.keyUnavailable }
        let temporary = String(decoding: template.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self)
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { _ = unlink(temporary) }
        let key = SymmetricKey(size: .bits256)
        var bytes = key.withUnsafeBytes { Data($0) }
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        guard fchmod(descriptor, 0o600) == 0 else { throw ProfileStore.PasswordError.keyUnavailable }
        try file.write(contentsOf: bytes)
        try file.synchronize()
        // Publish only a complete key and never replace an existing one.
        if link(temporary, target.path) == 0 { return key }
        if errno == EEXIST, let existing = try read(beside: database) { return existing }
        throw ProfileStore.PasswordError.keyUnavailable
    }
}
