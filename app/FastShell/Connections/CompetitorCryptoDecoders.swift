import CommonCrypto
import CryptoKit
import Foundation
import WorkbenchConnectors

/// Pure-Swift cryptographic & format decoders for Competitor 1-Click Migration:
/// - FinalShell (`java.util.Random` 48-bit LCG + `MD5` + `DES-ECB` PKCS#5)
/// - DBeaver sibling `credentials-config.json` (`AES-128-CBC` key `babb4a9f774ab853c96c2d653dfe544a`)
/// - AnotherRedisDesktopManager Base64-encoded JSON / line-delimited Base64
/// - JDBC URL endpoint extraction & Drag-and-Drop file/folder format auto-sniffer
enum CompetitorCryptoDecoders {
    private struct JavaLcgRandom {
        private static let mult: UInt64 = 0x5DEECE66D
        private static let add: UInt64 = 0xB
        private static let mask: UInt64 = (1 << 48) - 1
        private var seed: UInt64

        init(initial: Int64) {
            seed = (UInt64(bitPattern: initial) ^ Self.mult) & Self.mask
        }

        mutating func nextBits(_ bits: Int) -> Int32 {
            seed = (seed &* Self.mult &+ Self.add) & Self.mask
            return Int32(truncatingIfNeeded: seed >> UInt64(48 - bits))
        }

        mutating func nextIntBound(_ bound: Int32) -> Int32 {
            guard bound > 0 else { return 0 }
            if (bound & -bound) == bound {
                return Int32((Int64(bound) * Int64(nextBits(31))) >> 31)
            }
            while true {
                let bits = nextBits(31)
                let val = bits % bound
                if bits &- val &+ (bound - 1) >= 0 {
                    return val
                }
            }
        }

        mutating func nextLong() -> Int64 {
            (Int64(nextBits(32)) << 32) &+ Int64(nextBits(32))
        }
    }

    // MARK: - FinalShell Password Decryption (`MD5 + DES-ECB`)

    static func decryptFinalShellPassword(_ encoded: String) -> String? {
        let trimmed = encoded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let raw = Data(base64Encoded: trimmed),
              raw.count > 8,
              (raw.count - 8) % 8 == 0 else { return nil }
        let bytes = [UInt8](raw)
        let head = Array(bytes[0..<8])
        let cipherBytes = Array(bytes[8...])

        var r1 = JavaLcgRandom(initial: Int64(Int8(bitPattern: head[5])))
        let divisor = Int64(r1.nextIntBound(127))
        guard divisor != 0 else { return nil }
        let ks: Int64 = 3_680_984_568_597_093_857 / divisor
        var r2 = JavaLcgRandom(initial: ks)
        let t = Int(Int8(bitPattern: head[0]))
        if t > 0 {
            for _ in 0..<t { _ = r2.nextLong() }
        }
        let n = r2.nextLong()
        var r3 = JavaLcgRandom(initial: n)
        let ld: [Int64] = [
            Int64(Int8(bitPattern: head[4])),
            r3.nextLong(),
            Int64(Int8(bitPattern: head[7])),
            Int64(Int8(bitPattern: head[3])),
            r3.nextLong(),
            Int64(Int8(bitPattern: head[1])),
            r2.nextLong(),
            Int64(Int8(bitPattern: head[2]))
        ]
        var keyMaterial = Data(capacity: 64)
        for v in ld {
            var be = v.bigEndian
            withUnsafeBytes(of: &be) { keyMaterial.append(contentsOf: $0) }
        }
        let digest = Array(Insecure.MD5.hash(data: keyMaterial))
        let key8 = Array(digest.prefix(8))

        var decrypted = [UInt8](repeating: 0, count: cipherBytes.count + kCCBlockSizeDES)
        var moved: Int = 0
        let status = CCCrypt(
            CCOperation(kCCDecrypt),
            CCAlgorithm(kCCAlgorithmDES),
            CCOptions(kCCOptionECBMode),
            key8,
            kCCKeySizeDES,
            nil,
            cipherBytes,
            cipherBytes.count,
            &decrypted,
            decrypted.count,
            &moved
        )
        guard status == kCCSuccess, moved == cipherBytes.count, moved >= 8 else { return nil }
        let pad = Int(decrypted[moved - 1])
        guard (1...8).contains(pad), pad <= moved else { return nil }
        for idx in (moved - pad)..<moved where Int(decrypted[idx]) != pad {
            return nil
        }
        let plainBytes = Data(decrypted[0..<(moved - pad)])
        guard let str = String(data: plainBytes, encoding: .utf8),
              !str.isEmpty,
              !str.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\t" }) else {
            return nil
        }
        return str
    }

    // MARK: - DBeaver `credentials-config.json` Decryption (`AES-128-CBC`)

    static func decryptDBeaverCredentials(_ data: Data) -> [String: Any]? {
        let key: [UInt8] = [
            0xba, 0xbb, 0x4a, 0x9f, 0x77, 0x4a, 0xb8, 0x53,
            0xc9, 0x6c, 0x2d, 0x65, 0x3d, 0xfe, 0x54, 0x4a
        ]
        guard data.count > 16, (data.count - 16) % 16 == 0 else { return nil }
        let bytes = [UInt8](data)
        let iv = Array(bytes[0..<16])
        let cipher = Array(bytes[16...])

        var out = [UInt8](repeating: 0, count: cipher.count + kCCBlockSizeAES128)
        var moved: Int = 0
        let status = CCCrypt(
            CCOperation(kCCDecrypt),
            CCAlgorithm(kCCAlgorithmAES128),
            CCOptions(kCCOptionPKCS7Padding),
            key,
            kCCKeySizeAES128,
            iv,
            cipher,
            cipher.count,
            &out,
            out.count,
            &moved
        )
        guard status == kCCSuccess, moved > 0 else { return nil }
        let plainSlice = out[0..<moved]
        guard let braceIdx = plainSlice.firstIndex(of: UInt8(ascii: "{")) else { return nil }
        let jsonBytes = Data(plainSlice[braceIdx..<moved])
        return (try? JSONSerialization.jsonObject(with: jsonBytes)) as? [String: Any]
    }

    static func loadSiblingDBeaverCredentials(beside dataSourcesURL: URL) -> [String: Any] {
        let credURL = dataSourcesURL.deletingLastPathComponent().appendingPathComponent("credentials-config.json")
        guard let bytes = try? readSelectedConnectionFile(credURL, cap: 2 * 1024 * 1024),
              let decrypted = decryptDBeaverCredentials(bytes) else { return [:] }
        return decrypted
    }

    // MARK: - JDBC URL Parser

    struct ParsedJDBCEndpoint {
        var host: String = ""
        var port: UInt16 = 0
        var database: String = ""
        var filePath: String = ""
    }

    static func parseJDBCURL(engine: JDBCEngine, rawURL: String) -> ParsedJDBCEndpoint {
        var out = ParsedJDBCEndpoint(port: engine.defaultPort(for: engine.defaultTLS) ?? 0)
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("jdbc:") else { return out }
        let rest = String(trimmed.dropFirst(5))

        if engine == .sqlite {
            if rest.lowercased().hasPrefix("sqlite:") {
                out.filePath = String(rest.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            }
            return out
        }

        if engine == .oracle {
            if let atIdx = rest.firstIndex(of: "@") {
                var clean = String(rest[rest.index(after: atIdx)...])
                if clean.hasPrefix("//") { clean.removeFirst(2) }
                if let slashIdx = clean.firstIndex(of: "/") {
                    let hp = String(clean[..<slashIdx])
                    let svc = String(clean[clean.index(after: slashIdx)...])
                    if let parsed = SSHTunnelBroker.splitHostPort(hp, defaultPort: 1521) {
                        out.host = parsed.host
                        out.port = parsed.port
                    }
                    out.database = String(svc.split(whereSeparator: { $0 == "?" || $0 == ";" }).first ?? "")
                } else {
                    let parts = clean.split(separator: ":").map(String.init)
                    if parts.count >= 3 {
                        out.host = parts[0]
                        out.port = UInt16(parts[1]) ?? 1521
                        out.database = String(parts[2].split(separator: "?").first ?? "")
                    }
                }
            }
            return out
        }

        guard let protoRange = rest.range(of: "://") else { return out }
        let afterSlashes = String(rest[protoRange.upperBound...])
        let semiParts = afterSlashes.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let authAndPath = semiParts[0]
        let semiParams = semiParts.count > 1 ? semiParts[1] : ""

        let slashParts = authAndPath.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let authority = slashParts[0]
        let pathPart = slashParts.count > 1 ? slashParts[1] : ""
        let hostPort = authority.split(separator: "@").last.map(String.init) ?? authority
        if let parsed = SSHTunnelBroker.splitHostPort(hostPort, defaultPort: out.port) {
            out.host = parsed.host
            out.port = parsed.port
        }
        let dbFromPath = String(pathPart.split(separator: "?").first ?? "").trimmingCharacters(in: .whitespaces)
        if !dbFromPath.isEmpty {
            out.database = dbFromPath
        } else {
            for kv in semiParams.split(separator: ";") {
                let pair = kv.split(separator: "=", maxSplits: 1).map(String.init)
                if pair.count == 2, ["databasename", "database"].contains(pair[0].trimmingCharacters(in: .whitespaces).lowercased()) {
                    out.database = pair[1].trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }
        return out
    }

    // MARK: - AnotherRDM Base64 & JSON Export Decoder

    static func decodeAnotherRDMItems(_ rawText: String) -> [[String: Any]]? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) {
            if let arr = obj as? [[String: Any]] { return arr }
            if let dict = obj as? [String: Any] {
                if let conns = (dict["connections"] as? [[String: Any]]) ?? (dict["list"] as? [[String: Any]]) {
                    return conns
                }
                if dict["host"] != nil || dict["address"] != nil { return [dict] }
            }
        }

        // Whole-file Base64 JSON
        let compact = String(trimmed.filter { !$0.isWhitespace })
        if let decoded = Data(base64Encoded: compact),
           let str = String(data: decoded, encoding: .utf8),
           str != trimmed,
           let nested = decodeAnotherRDMItems(str) {
            return nested
        }

        // Line-by-line JSONL or Base64-per-line
        var out: [[String: Any]] = []
        for line in trimmed.components(separatedBy: .newlines) {
            let lt = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !lt.isEmpty else { continue }
            if lt.hasPrefix("{"), let d = lt.data(using: .utf8),
               let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                out.append(obj)
            } else if let d = Data(base64Encoded: lt),
                      let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                out.append(obj)
            }
        }
        return out.isEmpty ? nil : out
    }
}
