import CryptoKit
import Darwin
import Foundation
import Security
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
        if PuTTYPPKDecoder.isPPK(bytes) {
            do {
                let pem = try PuTTYPPKDecoder.convertToOpenSSHPEM(bytes, passphrase: passphrase)
                return Self(key: pem, passphrase: Data())
            } catch {
                throw ProfileValidation(message: error.localizedDescription)
            }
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

    /// Called only by the confirmed trust replacement transaction. Rewrap the existing
    /// signing credential for this exact profile and route; passwords are never migrated.
    func rebindPrivateKey(for profile: ConnectionProfile, via: [ConnectionProfile], from expected: SSHHostKey,
                          to offered: SSHHostKey, on database: OpaquePointer, beside location: URL) throws {
        guard profile.authentication == .key,
              let record = try configuredRecord(for: profile, via: via, on: database), record.key == expected,
              var secret = try unlockConfigured(record, for: profile, verifiedKey: expected, beside: location, on: database) else { return }
        defer { secret.resetBytes(in: 0..<secret.count) }
        guard let key = try LocalPasswordKey.read(beside: location) else { throw PasswordError.keyUnavailable }
        try writeConfigured(secret, profile: profile, route: record.route, verifiedKey: offered, secretKey: key, on: database)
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
                    let bound = sealed.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in sqlite3_bind_blob(row, 3, raw.baseAddress, Int32(raw.count), transient) }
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
                    let length = Int(sqlite3_column_bytes(row, 0))
                    guard (1...SSHHostKey.maxChallengeBytes).contains(length), let bytes = sqlite3_column_text(row, 0),
                          let encoded = String(bytes: UnsafeBufferPointer(start: bytes, count: length), encoding: .utf8),
                          let parsed = SSHHostKey(encoded: encoded) else {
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
            let status = sealed.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in sqlite3_bind_blob(row, 4, raw.baseAddress, Int32(raw.count), transient) }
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

// Each catalog keeps its original AES key, independent of the other catalogs.
enum LocalPasswordKey {
    protocol Store: Sendable {
        // Only genuine absence returns nil. Locked, unreadable, and corrupt items throw.
        func read(account: String, interactive: Bool) throws -> Data?
        // False means another writer already inserted this account. Never overwrite it.
        func insert(_ bytes: Data, account: String) throws -> Bool
    }

    @TaskLocal static var backingStore: any Store = LoginKeychainPasswordKeys()
    private static let unavailable = ProfileStore.PasswordError.keyUnavailable

    static func read(beside database: URL) throws -> SymmetricKey? {
        try resolve(beside: database, create: false, interactive: true)
    }

    // Callers must first establish that there is no ciphertext requiring a missing key.
    static func create(beside database: URL) throws -> SymmetricKey {
        guard let key = try resolve(beside: database, create: true, interactive: true) else { throw unavailable }
        return key
    }

    // Runs off the main actor. A missing/unavailable key must not prevent the app from starting.
    // No catalog is opened, and a missing legacy file doesn't even query the Keychain.
    static func migrateLegacyCatalogs() {
        guard let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                        appropriateFor: nil, create: false) else { return }
        let folder = support.appendingPathComponent("com.fastshell.workbench", isDirectory: true)
        for catalog in ["FastShell.sqlite", "FastShell.sqlite.rdp", "FastShell.sqlite.services",
                        "FastShell.sqlite.native-protocols", "DatabaseConnections-v2.json", "VectorDBConnections-v1.json"] {
            _ = try? resolve(beside: folder.appendingPathComponent(catalog), create: false, interactive: false)
        }
    }

    private static func resolve(beside database: URL, create: Bool, interactive: Bool) throws -> SymmetricKey? {
        // Resolve parent aliases (e.g. /var and /private/var), but don't follow the key file itself.
        let catalog = database.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent(database.lastPathComponent)
        let legacyPath = catalog.appendingPathExtension("password-key").path
        let account = SHA256.hash(data: Data(catalog.path.utf8)).map { String(format: "%02x", $0) }.joined()
        let store = backingStore
        if var legacy = try LegacyKey.read(at: legacyPath) {
            defer { legacy.bytes.resetBytes(in: 0..<legacy.bytes.count) }
            if var existing = try store.read(account: account, interactive: interactive) {
                defer { existing.resetBytes(in: 0..<existing.count) }
                guard matches(existing, legacy.bytes) else { throw unavailable }
            } else {
                _ = try store.insert(legacy.bytes, account: account)
            }
            // A committed insert (or another process's insert) isn't enough. Resolve and read the
            // actual item again without a one-time authorization before retiring the recovery copy.
            guard var persisted = try store.read(account: account, interactive: false) else { throw unavailable }
            defer { persisted.resetBytes(in: 0..<persisted.count) }
            guard matches(persisted, legacy.bytes) else { throw unavailable }
            try legacy.retire(at: legacyPath)
            return SymmetricKey(data: persisted)
        }
        guard interactive else { return nil }
        if var existing = try store.read(account: account, interactive: true) {
            defer { existing.resetBytes(in: 0..<existing.count) }
            guard existing.count == 32 else { throw unavailable }
            return SymmetricKey(data: existing)
        }
        guard create else { return nil }
        var fresh = SymmetricKey(size: .bits256).withUnsafeBytes { (raw: UnsafeRawBufferPointer) in Data(raw) }
        defer { fresh.resetBytes(in: 0..<fresh.count) }
        let inserted = try store.insert(fresh, account: account)
        guard var persisted = try store.read(account: account, interactive: false) else { throw unavailable }
        defer { persisted.resetBytes(in: 0..<persisted.count) }
        guard persisted.count == 32, !inserted || matches(persisted, fresh) else { throw unavailable }
        return SymmetricKey(data: persisted)
    }

    private static func matches(_ lhs: Data, _ rhs: Data) -> Bool {
        lhs.count == 32 && rhs.count == 32 && zip(lhs, rhs).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private struct LegacyKey {
        let file: FileHandle
        let info: stat
        var bytes: Data

        static func read(at path: String) throws -> Self? {
            let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if fd < 0, errno == ENOENT { return nil }
            guard fd >= 0 else { throw unavailable }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  (info.st_mode & 0o7777) == 0o600, info.st_uid == geteuid(), info.st_size == 32,
                  let bytes = try? file.read(upToCount: 33), bytes.count == 32 else { throw unavailable }
            return Self(file: file, info: info, bytes: bytes)
        }

        func retire(at path: String) throws {
            // Keep the checked inode open. Concurrent migrators may have removed the very same
            // file by now; don't unlink a different file or one changed since we read it.
            var current = stat()
            if lstat(path, &current) != 0 {
                if errno == ENOENT { return }
                throw unavailable
            }
            guard current.st_dev == info.st_dev, current.st_ino == info.st_ino,
                  current.st_mode == info.st_mode, current.st_uid == info.st_uid, current.st_size == info.st_size,
                  current.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
                  current.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec,
                  current.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
                  current.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else { throw unavailable }
            if unlink(path) != 0, errno != ENOENT { throw unavailable }
        }
    }
}

// The legacy Keychain UI policy is process-wide. Keep app-owned Keychain queries
// serialized while a background migration temporarily suppresses prompts.
enum KeychainInteraction {
    private static let lock = NSLock()

    static func serialized<T>(_ body: () throws -> T) rethrows -> T {
        try lock.withLock(body)
    }
}

// File-based login Keychain, not the entitlement-backed Data Protection Keychain.
// Local and non-synchronizing. Access is limited by *login Keychain* unlock state, not screen
// lock; the Keychain's own lock policy is user-controlled. No keys are cached in-process.
struct LoginKeychainPasswordKeys: LocalPasswordKey.Store {
    private static let service = "com.fastshell.workbench.credential-master-key.v1"
    private static let label = "FastShell Credential Master Key"
    private static let unavailable = ProfileStore.PasswordError.keyUnavailable
    private let location: URL?

    // A non-login location is only used by isolated Keychain probes.
    init(location: URL? = nil) { self.location = location }

    func read(account: String, interactive: Bool) throws -> Data? {
        try withKeychain(interactive: interactive) { keychain in
            var query = attributes(account)
            query[kSecMatchSearchList] = [keychain]
            query[kSecReturnRef] = true
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let result, CFGetTypeID(result) == SecKeychainItemGetTypeID() else {
                throw Self.unavailable
            }
            let item = result as! SecKeychainItem
            // Reject an existing item whose decrypt ACL allows every application, before reading it.
            var access: SecAccess?
            guard SecKeychainItemCopyAccess(item, &access) == errSecSuccess, let access,
                  let acl = SecAccessCopyMatchingACLList(access, kSecACLAuthorizationDecrypt) as? [SecACL],
                  acl.count == 1 else { throw Self.unavailable }
            var applications: CFArray?
            var descriptor: CFString?
            var selector: SecKeychainPromptSelector = []
            guard SecACLCopyContents(acl[0], &applications, &descriptor, &selector) == errSecSuccess,
                  let applications, CFArrayGetCount(applications) > 0 else { throw Self.unavailable }

            var length: UInt32 = 0
            var bytes: UnsafeMutableRawPointer?
            let read = SecKeychainItemCopyContent(item, nil, nil, &length, &bytes)
            defer {
                if let bytes {
                    _ = memset_s(bytes, Int(length), 0, Int(length))
                    SecKeychainItemFreeContent(nil, bytes)
                }
            }
            guard read == errSecSuccess, length == 32, let bytes else { throw Self.unavailable }
            try requireUnlocked(keychain)
            return Data(bytes: bytes, count: Int(length))
        }
    }

    func insert(_ bytes: Data, account: String) throws -> Bool {
        try withKeychain(interactive: false) { keychain in
            // Do not authorize an identifier, a signing partition, or an executable path alone.
            // An ad-hoc build has a cdhash-based identity. A replacement binary may need the
            // user's approval in macOS Keychain UI during later credential use.
            var app: SecTrustedApplication?
            var access: SecAccess?
            guard bytes.count == 32, SecTrustedApplicationCreateFromPath(nil, &app) == errSecSuccess, let app,
                  SecAccessCreate(Self.label as CFString, [app] as CFArray, &access) == errSecSuccess, let access
            else { throw Self.unavailable }
            var query = attributes(account)
            query[kSecAttrLabel] = Self.label
            query[kSecAttrAccess] = access
            query[kSecUseKeychain] = keychain
            query[kSecValueData] = bytes
            let status = SecItemAdd(query as CFDictionary, nil)
            if status == errSecDuplicateItem { return false }
            guard status == errSecSuccess else { throw Self.unavailable }
            return true
        }
    }

    private func attributes(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: Self.service, kSecAttrAccount: account,
         kSecUseDataProtectionKeychain: false]
    }

    private func requireUnlocked(_ keychain: SecKeychain) throws {
        var status: SecKeychainStatus = 0
        guard SecKeychainGetStatus(keychain, &status) == errSecSuccess,
              (status & SecKeychainStatus(kSecUnlockStateStatus)) != 0 else { throw Self.unavailable }
    }

    private func withKeychain<T>(interactive: Bool, _ body: (SecKeychain) throws -> T) throws -> T {
        // File-based APIs don't support LAContext's no-UI policy. Restore the process setting
        // immediately, and serialize our own Keychain calls while the policy is in force.
        try KeychainInteraction.serialized {
            var previous: DarwinBoolean = false
            if !interactive {
                guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess,
                      SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { throw Self.unavailable }
            }
            defer { if !interactive { SecKeychainSetUserInteractionAllowed(previous.boolValue) } }
            // Target the existing login Keychain, not whichever Keychain is currently default,
            // and never search another file or fall back to a freshly created Keychain.
            let url = location ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Keychains/login.keychain")
            var keychain: SecKeychain?
            guard SecKeychainOpen(url.path, &keychain) == errSecSuccess, let keychain else { throw Self.unavailable }
            try requireUnlocked(keychain)
            return try body(keychain)
        }
    }
}
