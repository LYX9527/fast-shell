import Foundation

// MARK: - Redis Cluster CRC16 & Topology Discovery

enum RedisCRC16 {
    private static let table: [UInt16] = (0..<256).map { i in
        var crc = UInt16(i) << 8
        for _ in 0..<8 {
            if (crc & 0x8000) != 0 {
                crc = (crc << 1) ^ 0x1021
            } else {
                crc <<= 1
            }
        }
        return crc
    }

    static func slot(for key: Data) -> Int {
        let slice = hashTagSlice(in: key)
        var crc: UInt16 = 0
        for byte in slice {
            let idx = Int(((crc >> 8) ^ UInt16(byte)) & 0xFF)
            crc = (crc << 8) ^ table[idx]
        }
        return Int(crc & 0x3FFF) // 0..<16384
    }

    private static func hashTagSlice(in key: Data) -> Data.SubSequence {
        guard let open = key.firstIndex(of: 0x7B) else { // '{'
            return key[...]
        }
        let afterOpen = key.index(after: open)
        guard afterOpen < key.endIndex,
              let close = key[afterOpen...].firstIndex(of: 0x7D), // '}'
              close > afterOpen else {
            return key[...]
        }
        return key[afterOpen..<close]
    }

    /// Extracts the primary key argument from a Redis command array for 1-RTT Cluster slot routing.
    static func extractRoutingKey(from arguments: [Data]) -> Data? {
        guard let cmdBytes = arguments.first, arguments.count >= 2 else { return nil }
        let cmd = String(decoding: cmdBytes, as: UTF8.self).uppercased()
        switch cmd {
        case "PING", "ECHO", "INFO", "DBSIZE", "TIME", "SCAN", "SLOWLOG", "CLUSTER", "ROLE",
             "CLIENT", "CONFIG", "SELECT", "AUTH", "FLUSHDB", "FLUSHALL", "PUBLISH", "WAIT":
            return nil
        case "XINFO":
            // XINFO GROUPS <key> / XINFO STREAM <key> / XINFO CONSUMERS <key> <group>
            return arguments.count >= 3 ? arguments[2] : nil
        case "MEMORY":
            // MEMORY USAGE <key>
            if arguments.count >= 3,
               String(decoding: arguments[1], as: UTF8.self).uppercased() == "USAGE" {
                return arguments[2]
            }
            return nil
        case "OBJECT":
            return arguments.count >= 3 ? arguments[2] : nil
        default:
            return arguments[1]
        }
    }
}

struct RedisClusterMaster: Equatable, Hashable, Sendable {
    let host: String
    let port: UInt16
    var endpoint: String { "\(host):\(port)" }
}

struct RedisClusterSlotCache: Sendable {
    static let totalSlots = 16_384
    var masters: [RedisClusterMaster] = []
    /// Maps slot `0..<16384` -> index into `masters` (`-1` if unmapped).
    var slotToMasterIndex: [Int] = Array(repeating: -1, count: totalSlots)

    func master(forSlot slot: Int) -> RedisClusterMaster? {
        guard (0..<Self.totalSlots).contains(slot) else { return nil }
        let idx = slotToMasterIndex[slot]
        guard masters.indices.contains(idx) else { return nil }
        return masters[idx]
    }

    mutating func updateRedirect(slot: Int, host: String, port: UInt16) {
        guard (0..<Self.totalSlots).contains(slot), !host.isEmpty, port > 0 else { return }
        let target = RedisClusterMaster(host: host, port: port)
        let idx: Int
        if let existing = masters.firstIndex(of: target) {
            idx = existing
        } else {
            idx = masters.count
            masters.append(target)
        }
        slotToMasterIndex[slot] = idx
    }

    /// Parses `CLUSTER SLOTS` reply (`[[startSlot, endSlot, [host, port, nodeId], ...], ...]`).
    static func parseClusterSlots(_ reply: RedisReply, fallbackHost: String) -> RedisClusterSlotCache? {
        guard let ranges = reply.elements, !ranges.isEmpty else { return nil }
        var mastersSet: [RedisClusterMaster: Int] = [:]
        var mastersList: [RedisClusterMaster] = []
        var slotMap = Array(repeating: -1, count: totalSlots)

        for entry in ranges {
            guard let cols = entry.elements, cols.count >= 3,
                  let start = cols[0].integer, let end = cols[1].integer,
                  start >= 0, end >= start, end < Int64(totalSlots),
                  let masterNode = cols[2].elements, masterNode.count >= 2,
                  let rawPort = masterNode[1].integer,
                  let port = UInt16(exactly: rawPort), port > 0 else {
                continue
            }
            let rawHost = masterNode[0].bytes.map { String(decoding: $0, as: UTF8.self) }?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let host = (rawHost.isEmpty || rawHost == "?") ? fallbackHost : rawHost
            let master = RedisClusterMaster(host: host, port: port)
            let idx: Int
            if let existing = mastersSet[master] {
                idx = existing
            } else {
                idx = mastersList.count
                mastersList.append(master)
                mastersSet[master] = idx
            }
            for s in Int(start)...Int(end) {
                slotMap[s] = idx
            }
        }
        guard !mastersList.isEmpty else { return nil }
        return RedisClusterSlotCache(masters: mastersList, slotToMasterIndex: slotMap)
    }

    /// Fallback parser for `CLUSTER NODES` bulk text response.
    static func parseClusterNodes(_ reply: RedisReply, fallbackHost: String) -> RedisClusterSlotCache? {
        guard let bytes = reply.bytes else { return nil }
        let text = String(decoding: bytes, as: UTF8.self)
        var mastersSet: [RedisClusterMaster: Int] = [:]
        var mastersList: [RedisClusterMaster] = []
        var slotMap = Array(repeating: -1, count: totalSlots)

        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ")
            guard parts.count >= 8 else { continue }
            let flags = parts[2].split(separator: ",")
            guard flags.contains("master"), !flags.contains("fail"), !flags.contains("noaddr") else { continue }
            // Address format: `ip:port@cport` or `:port@cport`
            let addrToken = parts[1].split(separator: "@").first.map(String.init) ?? String(parts[1])
            guard let colon = addrToken.lastIndex(of: ":"),
                  let port = UInt16(addrToken[addrToken.index(after: colon)...]), port > 0 else { continue }
            let rawHost = String(addrToken[..<colon])
            let host = rawHost.isEmpty ? fallbackHost : rawHost
            let master = RedisClusterMaster(host: host, port: port)
            let idx: Int
            if let existing = mastersSet[master] {
                idx = existing
            } else {
                idx = mastersList.count
                mastersList.append(master)
                mastersSet[master] = idx
            }
            if parts.count > 8 {
                for token in parts[8...] {
                    if token.hasPrefix("[") { continue } // migrating/importing marker
                    let bounds = token.split(separator: "-")
                    if bounds.count == 2, let s = Int(bounds[0]), let e = Int(bounds[1]),
                       s >= 0, e >= s, e < totalSlots {
                        for slot in s...e { slotMap[slot] = idx }
                    } else if bounds.count == 1, let s = Int(bounds[0]), (0..<totalSlots).contains(s) {
                        slotMap[s] = idx
                    }
                }
            }
        }
        guard !mastersList.isEmpty else { return nil }
        return RedisClusterSlotCache(masters: mastersList, slotToMasterIndex: slotMap)
    }
}

// MARK: - Stream Consumer Groups (`XINFO GROUPS` & `XINFO CONSUMERS`)

struct RedisStreamConsumerInfo: Identifiable, Equatable, Sendable {
    var id: String { name }
    let name: String
    let pending: Int64
    let idleMs: Int64
}

struct RedisStreamGroupInfo: Identifiable, Equatable, Sendable {
    var id: String { name }
    let name: String
    let consumersCount: Int64
    let pendingCount: Int64
    let lastDeliveredID: String
    let lag: Int64?
    var consumers: [RedisStreamConsumerInfo] = []

    static func parseGroups(_ reply: RedisReply) -> [RedisStreamGroupInfo] {
        guard let rows = reply.elements else { return [] }
        return rows.compactMap { row -> RedisStreamGroupInfo? in
            let map = parseFlatPairs(row.elements ?? [])
            guard let name = map["name"].flatMap(replyString), !name.isEmpty else { return nil }
            return RedisStreamGroupInfo(
                name: name,
                consumersCount: map["consumers"]?.integer ?? 0,
                pendingCount: map["pending"]?.integer ?? 0,
                lastDeliveredID: map["last-delivered-id"].flatMap(replyString) ?? "0-0",
                lag: map["lag"]?.integer
            )
        }
    }

    static func parseConsumers(_ reply: RedisReply) -> [RedisStreamConsumerInfo] {
        guard let rows = reply.elements else { return [] }
        return rows.compactMap { row -> RedisStreamConsumerInfo? in
            let map = parseFlatPairs(row.elements ?? [])
            guard let name = map["name"].flatMap(replyString), !name.isEmpty else { return nil }
            return RedisStreamConsumerInfo(
                name: name,
                pending: map["pending"]?.integer ?? 0,
                idleMs: map["idle"]?.integer ?? 0
            )
        }
    }

    private static func parseFlatPairs(_ items: [RedisReply]) -> [String: RedisReply] {
        var out: [String: RedisReply] = [:]
        var i = 0
        while i + 1 < items.count {
            if let k = replyString(items[i]) {
                out[k] = items[i + 1]
            }
            i += 2
        }
        return out
    }

    private static func replyString(_ r: RedisReply) -> String? {
        switch r {
        case let .bulk(b?): return String(decoding: b, as: UTF8.self)
        case let .simple(b): return String(decoding: b, as: UTF8.self)
        default: return nil
        }
    }
}

// MARK: - Pure-Swift MessagePack Auto-Preview Decoder

enum RedisMsgPackPreview {
    /// Attempts to decode binary MessagePack payloads into pretty-printed JSON.
    /// Rejects plain UTF-8 ASCII/JSON strings so normal strings are never misidentified as fixint/fixstr.
    static func tryDecodeToPrettyJSON(_ data: Data) -> String? {
        guard data.count >= 2, data.count <= 256 * 1024 else { return nil }
        // If data is already valid printable UTF-8 text, do not treat it as binary MsgPack.
        if let text = String(data: data, encoding: .utf8),
           text.unicodeScalars.allSatisfy({ $0 == "\n" || $0 == "\r" || $0 == "\t" || $0.value >= 32 }) {
            return nil
        }
        let first = data[data.startIndex]
        // Require top-level MsgPack container (fixmap 0x81..0x8f, fixarray 0x91..0x9f, map16/32, array16/32)
        let isContainer = (0x81...0x8F).contains(first)
            || (0x91...0x9F).contains(first)
            || [0xDC, 0xDD, 0xDE, 0xDF].contains(first)
        guard isContainer else { return nil }

        var offset = data.startIndex
        guard let root = try? decodeValue(data, offset: &offset, depth: 0),
              offset == data.endIndex,
              JSONSerialization.isValidJSONObject(root),
              let jsonBytes = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let formatted = String(data: jsonBytes, encoding: .utf8) else {
            return nil
        }
        return formatted
    }

    private struct DecodeError: Error {}

    private static func decodeValue(_ data: Data, offset: inout Int, depth: Int) throws -> Any {
        guard depth <= 24, offset < data.endIndex else { throw DecodeError() }
        let b = data[offset]
        offset += 1

        switch b {
        case 0x00...0x7F:
            return Int(b)
        case 0xE0...0xFF:
            return Int(Int8(bitPattern: b))
        case 0x80...0x8F:
            return try decodeMap(data, count: Int(b & 0x0F), offset: &offset, depth: depth + 1)
        case 0x90...0x9F:
            return try decodeArray(data, count: Int(b & 0x0F), offset: &offset, depth: depth + 1)
        case 0xA0...0xBF:
            return try readString(data, length: Int(b & 0x1F), offset: &offset)
        case 0xC0:
            return NSNull()
        case 0xC2:
            return false
        case 0xC3:
            return true
        case 0xC4:
            let n = Int(try readUInt8(data, offset: &offset))
            return try readBinBase64(data, length: n, offset: &offset)
        case 0xC5:
            let n = Int(try readUInt16(data, offset: &offset))
            return try readBinBase64(data, length: n, offset: &offset)
        case 0xC6:
            let n = Int(try readUInt32(data, offset: &offset))
            return try readBinBase64(data, length: n, offset: &offset)
        case 0xCA:
            let bits = try readUInt32(data, offset: &offset)
            let f = Float(bitPattern: bits)
            guard f.isFinite else { return String(describing: f) }
            return Double(f)
        case 0xCB:
            let bits = try readUInt64(data, offset: &offset)
            let d = Double(bitPattern: bits)
            guard d.isFinite else { return String(describing: d) }
            return d
        case 0xCC:
            return UInt(try readUInt8(data, offset: &offset))
        case 0xCD:
            return UInt(try readUInt16(data, offset: &offset))
        case 0xCE:
            return UInt(try readUInt32(data, offset: &offset))
        case 0xCF:
            return NSNumber(value: try readUInt64(data, offset: &offset))
        case 0xD0:
            return Int(Int8(bitPattern: try readUInt8(data, offset: &offset)))
        case 0xD1:
            return Int(Int16(bitPattern: try readUInt16(data, offset: &offset)))
        case 0xD2:
            return Int(Int32(bitPattern: try readUInt32(data, offset: &offset)))
        case 0xD3:
            return NSNumber(value: Int64(bitPattern: try readUInt64(data, offset: &offset)))
        case 0xD9:
            return try readString(data, length: Int(try readUInt8(data, offset: &offset)), offset: &offset)
        case 0xDA:
            return try readString(data, length: Int(try readUInt16(data, offset: &offset)), offset: &offset)
        case 0xDB:
            return try readString(data, length: Int(try readUInt32(data, offset: &offset)), offset: &offset)
        case 0xDC:
            return try decodeArray(data, count: Int(try readUInt16(data, offset: &offset)), offset: &offset, depth: depth + 1)
        case 0xDD:
            return try decodeArray(data, count: Int(try readUInt32(data, offset: &offset)), offset: &offset, depth: depth + 1)
        case 0xDE:
            return try decodeMap(data, count: Int(try readUInt16(data, offset: &offset)), offset: &offset, depth: depth + 1)
        case 0xDF:
            return try decodeMap(data, count: Int(try readUInt32(data, offset: &offset)), offset: &offset, depth: depth + 1)
        default:
            throw DecodeError()
        }
    }

    private static func decodeArray(_ data: Data, count: Int, offset: inout Int, depth: Int) throws -> [Any] {
        guard count >= 0, count <= 4_096 else { throw DecodeError() }
        var arr: [Any] = []
        arr.reserveCapacity(min(count, 256))
        for _ in 0..<count {
            arr.append(try decodeValue(data, offset: &offset, depth: depth))
        }
        return arr
    }

    private static func decodeMap(_ data: Data, count: Int, offset: inout Int, depth: Int) throws -> [String: Any] {
        guard count >= 0, count <= 4_096 else { throw DecodeError() }
        var dict: [String: Any] = [:]
        dict.reserveCapacity(min(count, 256))
        for _ in 0..<count {
            let kObj = try decodeValue(data, offset: &offset, depth: depth)
            let kStr = (kObj as? String) ?? String(describing: kObj)
            dict[kStr] = try decodeValue(data, offset: &offset, depth: depth)
        }
        return dict
    }

    private static func readString(_ data: Data, length: Int, offset: inout Int) throws -> String {
        guard length >= 0, offset + length <= data.endIndex else { throw DecodeError() }
        let slice = data[offset..<(offset + length)]
        offset += length
        if let utf8 = String(data: slice, encoding: .utf8) { return utf8 }
        return "base64:" + Data(slice).base64EncodedString()
    }

    private static func readBinBase64(_ data: Data, length: Int, offset: inout Int) throws -> String {
        guard length >= 0, length <= 256 * 1024, offset + length <= data.endIndex else { throw DecodeError() }
        let slice = Data(data[offset..<(offset + length)])
        offset += length
        return "base64:" + slice.base64EncodedString()
    }

    private static func readUInt8(_ data: Data, offset: inout Int) throws -> UInt8 {
        guard offset + 1 <= data.endIndex else { throw DecodeError() }
        defer { offset += 1 }
        return data[offset]
    }

    private static func readUInt16(_ data: Data, offset: inout Int) throws -> UInt16 {
        guard offset + 2 <= data.endIndex else { throw DecodeError() }
        defer { offset += 2 }
        return (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    private static func readUInt32(_ data: Data, offset: inout Int) throws -> UInt32 {
        guard offset + 4 <= data.endIndex else { throw DecodeError() }
        defer { offset += 4 }
        return (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private static func readUInt64(_ data: Data, offset: inout Int) throws -> UInt64 {
        let hi = UInt64(try readUInt32(data, offset: &offset))
        let lo = UInt64(try readUInt32(data, offset: &offset))
        return (hi << 32) | lo
    }
}
