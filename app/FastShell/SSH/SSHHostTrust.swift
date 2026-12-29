import CryptoKit
import Foundation
import SQLite3

struct SSHHostKey: Equatable, Sendable {
    // The engine bounds the entire fingerprint and public-key challenge to this size.
    static let maxChallengeBytes = 1024

    let encoded: String
    let fingerprint: String
    private let algorithm: String

    var algorithmLabel: String {
        switch algorithm {
        case "ssh-ed25519": "Ed25519"
        case "ssh-rsa": "RSA"
        default: "ECDSA \(algorithm.dropFirst("ecdsa-sha2-nist".count).uppercased())"
        }
    }

    init?(encoded: String) {
        guard encoded.utf8.count <= Self.maxChallengeBytes, let wire = Data(base64Encoded: encoded),
              wire.base64EncodedString() == encoded,
              let algorithm = Self.parseAlgorithm(in: wire) else { return nil }
        self.encoded = encoded
        self.algorithm = algorithm
        let digest = Data(SHA256.hash(data: wire)).base64EncodedString().prefix { $0 != "=" }
        fingerprint = "SHA256:\(digest)"
    }

    init?(challenge: [UInt8]) {
        guard challenge.count <= Self.maxChallengeBytes,
              let text = String(bytes: challenge, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count == 2 else { return nil }
        let key = lines[1].split(separator: " ", omittingEmptySubsequences: false)
        guard key.count == 2, let valid = Self(encoded: String(key[1])),
              key[0] == valid.algorithm, valid.fingerprint == lines[0] else { return nil }
        self = valid
    }

    private static func parseAlgorithm(in wire: Data) -> String? {
        var remaining = Array(wire)[...]
        func field() -> ArraySlice<UInt8>? {
            guard remaining.count >= 4 else { return nil }
            let size = remaining.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            remaining = remaining.dropFirst(4)
            guard size <= remaining.count else { return nil }
            let value = remaining.prefix(size)
            remaining = remaining.dropFirst(size)
            return value
        }
        guard let name = field(), let algorithm = String(bytes: name, encoding: .utf8) else { return nil }
        switch algorithm {
        case "ssh-ed25519":
            guard field()?.count == 32 else { return nil }
        case "ssh-rsa":
            // RFC 8332 uses the same RFC 4253 key blob for both RSA SHA-2 algorithms.
            guard let exponent = field(), isPositiveMPInt(exponent),
                  let modulus = field(), isPositiveMPInt(modulus) else { return nil }
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            let curve = algorithm.dropFirst("ecdsa-sha2-".count)
            let size = curve == "nistp256" ? 32 : (curve == "nistp384" ? 48 : 66)
            guard let identifier = field(), identifier.elementsEqual(curve.utf8),
                  let point = field(), let tag = point.first else { return nil }
            switch tag {
            case 2, 3: guard point.count == size + 1 else { return nil }
            case 4: guard point.count == 2 * size + 1 else { return nil }
            default: return nil
            }
        default: return nil
        }
        return remaining.isEmpty ? algorithm : nil
    }

    private static func isPositiveMPInt(_ value: ArraySlice<UInt8>) -> Bool {
        guard let first = value.first, first < 0x80 else { return false }
        // A leading zero is only permitted when needed to keep a positive sign.
        return first != 0 || (value.dropFirst().first ?? 0) >= 0x80
    }
}

struct SSHHostEndpoint: Hashable {
    let host: String
    let port: UInt16

    init(_ profile: ConnectionProfile) throws {
        guard let host = ProfileDraft.normalizedHost(profile.host), profile.port > 0 else {
            throw ProfileValidation(message: WorkbenchLocalization.string("连接路线包含无效的主机名或端口。"))
        }
        self.host = host
        port = profile.port
    }
}

extension ProfileStore {
    func checkTrust(for profile: ConnectionProfile, offered: SSHHostKey, remember: Bool = false,
                    via: [ConnectionProfile] = []) throws -> Trust {
        let (endpoint, route) = try trustScope(for: profile, via: via)
        return try withDatabase { database in
            guard remember else { return try compareTrust(on: database, endpoint: endpoint, route: route, offered: offered) }
            return try transaction(on: database) {
                let existing = try compareTrust(on: database, endpoint: endpoint, route: route, offered: offered)
                guard existing == .unknown else { return existing }
                let sql = route == nil
                    ? "INSERT INTO host_trust (host, port, public_key) VALUES (?1, ?2, ?3)"
                    : "INSERT INTO routed_host_trust (host, port, public_key, route) VALUES (?1, ?2, ?3, ?4)"
                try statement(sql, on: database) { row in
                    try bind(endpoint.host, at: 1, on: row)
                    try bind(offered.encoded, at: 3, on: row)
                    if let route { try bind(route, at: 4, on: row) }
                    guard sqlite3_bind_int(row, 2, Int32(endpoint.port)) == SQLITE_OK,
                          sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                }
                return .matches
            }
        }
    }

    /// Replace only the saved key that was shown to the user, under the same route and write lock.
    func replaceTrust(for profile: ConnectionProfile, expected: SSHHostKey, offered: SSHHostKey,
                      via: [ConnectionProfile] = []) throws -> Trust {
        let (endpoint, route) = try trustScope(for: profile, via: via)
        return try withDatabase { database, location in
            try transaction(on: database) {
                let existing = try compareTrust(on: database, endpoint: endpoint, route: route, offered: offered)
                guard existing == .changed(expected) else { return existing }
                try rebindPrivateKey(for: profile, via: via, from: expected, to: offered, on: database, beside: location)
                let sql = route == nil
                    ? "UPDATE host_trust SET public_key = ?3 WHERE host = ?1 AND port = ?2"
                    : "UPDATE routed_host_trust SET public_key = ?3 WHERE host = ?1 AND port = ?2 AND route = ?4"
                try statement(sql, on: database) { row in
                    try bind(endpoint.host, at: 1, on: row)
                    try bind(offered.encoded, at: 3, on: row)
                    if let route { try bind(route, at: 4, on: row) }
                    guard sqlite3_bind_int(row, 2, Int32(endpoint.port)) == SQLITE_OK,
                          sqlite3_step(row) == SQLITE_DONE, sqlite3_changes(database) == 1 else { throw StoreError.database }
                }
                return .matches
            }
        }
    }

    private func trustScope(for profile: ConnectionProfile, via: [ConnectionProfile]) throws -> (SSHHostEndpoint, String?) {
        let endpoint = try SSHHostEndpoint(profile)
        guard via.count <= Self.maxJumpHosts else { throw ProfileValidation(message: WorkbenchLocalization.string("连接最多支持 3 个跳板。")) }
        let prefix = try via.map { try SSHHostEndpoint($0) }
        guard Set(prefix + [endpoint]).count == prefix.count + 1 else {
            throw ProfileValidation(message: WorkbenchLocalization.string("连接的跳板路线不能重复使用同一主机和端口。"))
        }
        // Each canonical host and numeric port occupies a separate, unambiguous field. Order matters.
        let route = prefix.isEmpty ? nil : prefix.flatMap { [$0.host, String($0.port)] }.joined(separator: "\n")
        return (endpoint, route)
    }

    private func compareTrust(on database: OpaquePointer, endpoint: SSHHostEndpoint, route: String?,
                              offered: SSHHostKey) throws -> Trust {
        let sql = route == nil
            ? "SELECT public_key FROM host_trust WHERE host = ?1 AND port = ?2"
            : "SELECT public_key FROM routed_host_trust WHERE host = ?1 AND port = ?2 AND route = ?3"
        return try statement(sql, on: database) { row in
            try bind(endpoint.host, at: 1, on: row)
            if let route { try bind(route, at: 3, on: row) }
            guard sqlite3_bind_int(row, 2, Int32(endpoint.port)) == SQLITE_OK else { throw StoreError.database }
            switch sqlite3_step(row) {
            case SQLITE_DONE:
                if route == nil, Self.matchesOpenSSHCertAuthority(endpoint: endpoint, offered: offered) {
                    return .matches
                }
                return .unknown
            case SQLITE_ROW:
                guard let bytes = sqlite3_column_text(row, 0),
                      let encoded = String(bytes: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(row, 0))), encoding: .utf8),
                      let known = SSHHostKey(encoded: encoded) else { throw StoreError.invalidRecord }
                // The fingerprint is for display only.
                return known.encoded == offered.encoded ? .matches : .changed(known)
            default: throw StoreError.database
            }
        }
    }

    /// Checks `~/.ssh/known_hosts` and `/etc/ssh/ssh_known_hosts` for `@cert-authority`
    /// entries matching `endpoint` and `offered` (where the Rust engine validated the host
    /// certificate and supplied the signing CA's public key).
    private static func matchesOpenSSHCertAuthority(endpoint: SSHHostEndpoint, offered: SSHHostKey) -> Bool {
        let candidates = [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/known_hosts"),
            URL(fileURLWithPath: "/etc/ssh/ssh_known_hosts"),
        ]
        var trustedCA = false
        for url in candidates {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? NSNumber, size.intValue <= 2 * 1024 * 1024,
                  let contents = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for rawLine in contents.split(whereSeparator: \.isNewline) {
                let uncommented = rawLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
                let trimmed = uncommented.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("@") else { continue }
                let fields = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard fields.count >= 4 else { continue }
                let marker = fields[0]
                let hostList = fields[1]
                let encodedKey = String(fields[3])
                guard encodedKey == offered.encoded, let entryKey = SSHHostKey(encoded: encodedKey),
                      entryKey == offered else { continue }
                if marker == "@revoked", (hostList == "*" || knownHostsPatternsMatch(String(hostList), endpoint: endpoint)) {
                    return false
                }
                if marker == "@cert-authority", knownHostsPatternsMatch(String(hostList), endpoint: endpoint) {
                    trustedCA = true
                }
            }
        }
        return trustedCA
    }

    private static func knownHostsPatternsMatch(_ list: String, endpoint: SSHHostEndpoint) -> Bool {
        let host = endpoint.host.lowercased()
        var matched = false
        for raw in list.split(separator: ",") {
            let negated = raw.hasPrefix("!")
            let token = negated ? String(raw.dropFirst()) : String(raw)
            let itemMatches: Bool
            if token.hasPrefix("["), let closeIdx = token.range(of: "]:", options: .backwards) {
                let patHost = String(token[token.index(after: token.startIndex)..<closeIdx.lowerBound]).lowercased()
                let patPort = UInt16(token[closeIdx.upperBound...])
                itemMatches = patPort == endpoint.port && wildcardMatch(pattern: Array(patHost.utf8), text: Array(host.utf8))
            } else {
                itemMatches = endpoint.port == 22 && wildcardMatch(pattern: Array(token.lowercased().utf8), text: Array(host.utf8))
            }
            if itemMatches {
                if negated { return false }
                matched = true
            }
        }
        return matched
    }

    private static func wildcardMatch(pattern: [UInt8], text: [UInt8]) -> Bool {
        var p = 0, t = 0
        var star: Int? = nil
        var match = 0
        while t < text.count {
            if p < pattern.count && (pattern[p] == 0x3f || pattern[p] == text[t]) {
                p += 1; t += 1
            } else if p < pattern.count && pattern[p] == 0x2a {
                star = p; match = t; p += 1
            } else if let s = star {
                p = s + 1; match += 1; t = match
            } else {
                return false
            }
        }
        while p < pattern.count && pattern[p] == 0x2a { p += 1 }
        return p == pattern.count
    }
}
