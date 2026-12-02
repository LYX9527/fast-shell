import Foundation

/// A partial, current-session snapshot reported by SSH tool operation 8.
struct ServerFacts: Equatable, Sendable {
    let os: String?
    let kernel: String?
    let openssl: String?
    let hostname: String?
    let architecture: String?
    let logicalCPUs: UInt32?

    init?(bytes: Data) {
        guard bytes.count <= 8 * 1024, bytes.last == 0x0a else { return nil }
        var fields: [String: String] = [:]
        var seen: Set<String> = []
        for row in bytes.split(separator: 0x0a) {
            guard let tab = row.firstIndex(of: 0x09),
                  let key = String(bytes: row[..<tab], encoding: .utf8),
                  ["os", "kernel", "openssl", "hostname", "architecture", "cpus"].contains(key) else { continue }
            guard seen.insert(key).inserted else {
                fields.removeValue(forKey: key)
                continue
            }
            let raw = row[row.index(after: tab)...]
            guard raw.count <= 256, let value = String(bytes: raw, encoding: .utf8),
                  !value.unicodeScalars.contains(where: Self.isUnsafe) else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { fields[key] = trimmed }
        }
        os = fields["os"]
        kernel = fields["kernel"]
        openssl = fields["openssl"]
        hostname = fields["hostname"]
        architecture = fields["architecture"]
        logicalCPUs = fields["cpus"].flatMap { value in
            guard value.utf8.count <= 10, value.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                  let count = UInt32(value), count > 0 else { return nil }
            return count
        }
        if os == nil, kernel == nil, openssl == nil, hostname == nil, architecture == nil, logicalCPUs == nil {
            return nil
        }
    }

    private static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.generalCategory == .control { return true }
        switch scalar.value {
        case 0x061c, 0x200e...0x200f, 0x2028...0x202e, 0x2066...0x2069: return true
        default: return false
        }
    }
}
