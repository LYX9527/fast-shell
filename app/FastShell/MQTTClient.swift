import Foundation
import Observation

/// Wire codec and connection-scoped state for FastShell's interactive MQTT client.
enum MQTTClientError: LocalizedError {
    case malformed(String), input(String), unsupported(String), timeout(String)
    case reason(String, UInt8)

    var errorDescription: String? {
        switch self {
        case .malformed(let detail): "MQTT 协议错误：\(detail)"
        case .input(let detail), .unsupported(let detail), .timeout(let detail): detail
        case .reason(let packet, let reason): "\(packet)：\(Self.reasonName(packet, reason)) (0x\(String(format: "%02X", reason)))"
        }
    }

    private static func reasonName(_ packet: String, _ code: UInt8) -> String {
        if packet == "CONNACK", (1...5).contains(code) {
            return ["协议版本不受支持", "客户端 ID 被拒绝", "服务器不可用", "用户名或密码不正确", "未授权"][Int(code) - 1]
        }
        switch code {
        case 0: return "连接已关闭"
        case 0x80: return "操作被拒绝"
        case 0x81: return "报文格式错误"
        case 0x82: return "协议错误"
        case 0x84: return "协议版本不受支持"
        case 0x85: return "客户端 ID 无效"
        case 0x86: return "用户名或密码不正确"
        case 0x87: return "未授权"
        case 0x88: return "服务器不可用"
        case 0x89: return "服务器繁忙"
        case 0x8D: return "保活超时"
        case 0x8E: return "客户端 ID 被另一个连接使用"
        case 0x8F: return "主题筛选器无效"
        case 0x90: return "主题无效"
        case 0x91: return "报文标识符已被使用"
        case 0x92: return "找不到报文标识符"
        case 0x95: return "报文过大"
        case 0x97: return "超出配额"
        case 0x99: return "负载格式无效"
        case 0x9A: return "不支持保留消息"
        case 0x9B: return "不支持所选 QoS"
        case 0x9E: return "不支持共享订阅"
        case 0xA2: return "不支持通配符订阅"
        default: return "服务器返回原因码"
        }
    }
}

struct MQTTFrame: Equatable {
    let header: UInt8
    let body: Data
    var type: UInt8 { header >> 4 }
}

/// Stores at most one partial packet. A chunk can start at a nonzero Data index,
/// include multiple packets, or end in any byte of the header or body.
struct MQTTFramer {
    private var header: UInt8?
    private var length = 0
    private var digits = 0
    private var expected: Int?
    private var body = Data()

    mutating func next(from chunk: inout Data) throws -> MQTTFrame? {
        if header == nil {
            guard let first = chunk.first else { return nil }
            try MQTTWire.checkHeader(first)
            header = first
            chunk = chunk.dropFirst()
        }
        while expected == nil, let byte = chunk.first {
            chunk = chunk.dropFirst()
            let digit = Int(byte & 0x7F)
            length += digit << (7 * digits)
            digits += 1
            guard length + digits + 1 <= MQTTWire.packetLimit else {
                throw MQTTClientError.malformed("超过本地报文大小限制")
            }
            if byte & 0x80 == 0 {
                guard digits == 1 || digit != 0 else { throw MQTTClientError.malformed("剩余长度未使用最短编码") }
                expected = length
            } else if digits == 4 {
                throw MQTTClientError.malformed("剩余长度超过四个字节")
            }
        }
        guard let expected, let header else { return nil }
        let take = min(expected - body.count, chunk.count)
        if take > 0 {
            body.append(contentsOf: chunk.prefix(take))
            chunk = chunk.dropFirst(take)
        }
        guard expected == body.count else { return nil }
        let frame = MQTTFrame(header: header, body: body)
        self = MQTTFramer()
        return frame
    }
}

private func mqttUTF8(_ bytes: Data) -> String? {
    // NSString-based UTF-8 initializers can drop a leading BOM. MQTT treats it
    // as a character; round-tripping also rejects ill-formed sequences.
    let text = String(decoding: bytes, as: UTF8.self)
    return text.utf8.elementsEqual(bytes) ? text : nil
}

private struct MQTTCursor {
    let bytes: Data
    var index: Data.Index
    var remaining: Int { bytes.endIndex - index }
    init(_ bytes: Data) { self.bytes = bytes; index = bytes.startIndex }

    mutating func byte() throws -> UInt8 {
        guard remaining > 0 else { throw MQTTClientError.malformed("报文内容不完整") }
        defer { index += 1 }
        return bytes[index]
    }

    mutating func u16() throws -> UInt16 { (UInt16(try byte()) << 8) | UInt16(try byte()) }
    mutating func u32() throws -> UInt32 { (UInt32(try u16()) << 16) | UInt32(try u16()) }

    mutating func variable() throws -> Int {
        var result = 0
        for shift in [0, 7, 14, 21] {
            let b = try byte(), digit = Int(b & 0x7F)
            result |= digit << shift
            if b & 0x80 == 0 {
                guard shift == 0 || digit != 0 else { throw MQTTClientError.malformed("变长整数未使用最短编码") }
                return result
            }
        }
        throw MQTTClientError.malformed("变长整数超过四个字节")
    }

    mutating func take(_ length: Int) throws -> Data {
        guard length >= 0, length <= remaining else { throw MQTTClientError.malformed("字段长度超出报文") }
        defer { index += length }
        return bytes[index..<(index + length)]
    }

    mutating func binary() throws -> Data { try take(Int(u16())) }
    mutating func text() throws -> String {
        let value = try binary()
        guard !value.contains(0), let text = mqttUTF8(value) else {
            throw MQTTClientError.malformed("无效的 MQTT UTF-8 字符串")
        }
        return text
    }

    mutating func packetID() throws -> UInt16 {
        let id = try u16()
        guard id != 0 else { throw MQTTClientError.malformed("报文标识符不能为零") }
        return id
    }

    func end() throws {
        guard remaining == 0 else { throw MQTTClientError.malformed("报文包含多余的字节") }
    }
}

struct MQTTCapabilities {
    var sessionPresent = false
    var assignedClientID: String?
    var keepAlive: UInt16?
    var maxQoS: UInt8 = 2
    var maxPacketSize = MQTTWire.packetLimit
    var retain = true
    var wildcard = true
    var shared = true
}

struct MQTTMessage: Equatable {
    let topic: String
    let payload: Data
    let qos: UInt8
    let retain: Bool
}

enum MQTTServerPacket {
    case connack(MQTTCapabilities)
    case publish(MQTTMessage, id: UInt16?, duplicate: Bool)
    case ack(type: UInt8, id: UInt16, reason: UInt8)
    case pingresp
    case disconnect(UInt8)
}

enum MQTTWire {
    static let packetLimit = 1_048_576
    static let receiveMaximum: UInt16 = 16
    static let disconnect = Data([0xE0, 0x00])
    static let ping = Data([0xC0, 0x00])

    static func checkHeader(_ header: UInt8) throws {
        let type = header >> 4, flags = header & 15
        if type == 3 {
            let qos = (flags >> 1) & 3
            if qos < 3 && (qos != 0 || flags & 8 == 0) { return }
        } else if (1...15).contains(type), flags == ([6, 8, 10].contains(type) ? 2 : 0) {
            return
        }
        throw MQTTClientError.malformed("固定报头标志无效")
    }

    static func variable(_ number: Int) -> Data {
        precondition((0...268_435_455).contains(number))
        var number = number
        var result = Data()
        repeat {
            let next = UInt8(number & 127)
            number >>= 7
            result.append(next | (number == 0 ? 0 : 128))
        } while number != 0
        return result
    }

    static func frame(_ header: UInt8, _ body: Data, limit: Int = packetLimit) throws -> Data {
        guard body.count <= packetLimit else { throw MQTTClientError.input("报文超过本地大小限制（1 MiB）") }
        let length = variable(body.count)
        guard 1 + length.count + body.count <= min(limit, packetLimit) else {
            throw MQTTClientError.input("报文超过连接允许的大小（\(min(limit, packetLimit)) 字节）")
        }
        var result = Data([header])
        result.append(length)
        result.append(body)
        return result
    }

    static func u16(_ n: UInt16) -> Data { Data([UInt8(n >> 8), UInt8(truncatingIfNeeded: n)]) }
    private static func u32(_ n: UInt32) -> Data { u16(UInt16(n >> 16)) + u16(UInt16(truncatingIfNeeded: n)) }

    private static func binary(_ data: Data) throws -> Data {
        guard data.count <= Int(UInt16.max) else { throw MQTTClientError.input("MQTT 字段不能超过 65535 字节") }
        return u16(UInt16(data.count)) + data
    }

    private static func text(_ value: String) throws -> Data {
        guard value.utf8.count <= Int(UInt16.max) else { throw MQTTClientError.input("MQTT 字符串不能超过 65535 字节") }
        guard !value.utf8.contains(0) else { throw MQTTClientError.input("MQTT 字符串不能包含空字符") }
        return try binary(Data(value.utf8))
    }

    private static func validTopic(_ topic: String) -> Bool {
        !topic.isEmpty && !topic.utf8.contains { $0 == 0 || $0 == 0x23 || $0 == 0x2B }
    }

    static func filterFeatures(_ filter: String, version: MQTTVersion) throws -> (wildcard: Bool, shared: Bool) {
        guard !filter.isEmpty, !filter.utf8.contains(0), filter.utf8.count <= Int(UInt16.max) else {
            throw MQTTClientError.input("请输入有效的主题筛选器（最多 65535 字节）")
        }
        let sharePrefix = Array("$share/".utf8)
        let isShared = version == .v5 && filter.utf8.starts(with: sharePrefix)
        var levels = filter.utf8.split(separator: 0x2F, omittingEmptySubsequences: false)
        if isShared {
            guard levels.count >= 3, !levels[1].isEmpty,
                  !levels[1].contains(0x23), !levels[1].contains(0x2B),
                  levels.count > 3 || !levels[2].isEmpty else {
                throw MQTTClientError.input("共享订阅格式为 $share/组名/筛选器")
            }
            levels.removeFirst(2)
        }
        var wildcard = false
        for (i, level) in levels.enumerated() {
            if level.contains(0x23) {
                guard level.count == 1, i == levels.count - 1 else {
                    throw MQTTClientError.input("# 必须单独占据最后一级")
                }
                wildcard = true
            } else if level.contains(0x2B) {
                guard level.count == 1 else { throw MQTTClientError.input("+ 必须单独占据一级") }
                wildcard = true
            }
        }
        return (wildcard, isShared)
    }

    static func connect(_ profile: ServiceProfile, password: String?) throws -> Data {
        let version = profile.mqttVersion
        let id = profile.mqttClientID
        if version == .v31 {
            guard profile.mqttCleanStart else {
                throw MQTTClientError.unsupported("MQTT 3.1 无法确认是否恢复旧会话；请启用清理会话")
            }
            guard (1...23).contains(id.utf8.count), id.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
            }) else { throw MQTTClientError.input("MQTT 3.1 客户端 ID 须为 1–23 个英文字母或数字") }
        }
        guard profile.mqttCleanStart || !id.isEmpty else {
            throw MQTTClientError.input("关闭清理会话时，必须填写客户端 ID")
        }
        let hasUser = !profile.user.isEmpty || (password != nil && version != .v5)
        var flags: UInt8 = profile.mqttCleanStart ? 2 : 0
        if hasUser { flags |= 0x80 }
        if password != nil { flags |= 0x40 }
        var payload = try text(id)
        if let will = profile.mqttWill {
            guard will.qos <= 2, validTopic(will.topic) else { throw MQTTClientError.input("遗嘱的主题或 QoS 无效") }
            flags |= 4 | (will.qos << 3) | (will.retain ? 0x20 : 0)
            if version == .v5 { payload.append(0) } // Will Properties length
            payload.append(try text(will.topic))
            payload.append(try binary(will.payload))
        }
        if hasUser { payload.append(try text(profile.user)) }
        if let password { payload.append(try binary(Data(password.utf8))) }
        var body = try text(version == .v31 ? "MQIsdp" : "MQTT")
        body.append(contentsOf: [version.level, flags])
        body.append(u16(profile.mqttKeepAlive))
        if version == .v5 {
            var properties = Data([0x21]) + u16(receiveMaximum)
            properties.append(Data([0x27]) + u32(UInt32(packetLimit)))
            if profile.mqttSessionExpiry != 0 {
                properties.append(Data([0x11]) + u32(profile.mqttSessionExpiry))
            }
            body.append(variable(properties.count))
            body.append(properties)
        }
        body.append(payload)
        return try frame(0x10, body)
    }

    static func publish(_ message: MQTTMessage, id: UInt16?, version: MQTTVersion, limit: Int) throws -> Data {
        guard validTopic(message.topic) else { throw MQTTClientError.input("发布主题不能为空，也不能包含 + 或 #") }
        guard message.qos <= 2, (message.qos == 0 ? id == nil : id != nil && id != 0) else {
            throw MQTTClientError.input("无效的 PUBLISH QoS 或报文标识符")
        }
        var body = try text(message.topic)
        if let id { body.append(u16(id)) }
        if version == .v5 { body.append(0) }
        guard message.payload.count <= packetLimit - body.count else { throw MQTTClientError.input("负载超过本地报文大小限制") }
        body.append(message.payload)
        return try frame(0x30 | (message.qos << 1) | (message.retain ? 1 : 0), body, limit: limit)
    }

    static func subscription(_ filter: String, qos: UInt8?, id: UInt16, version: MQTTVersion, limit: Int) throws -> Data {
        _ = try filterFeatures(filter, version: version)
        guard id != 0, qos.map({ $0 <= 2 }) ?? true else { throw MQTTClientError.input("无效的订阅 QoS 或报文标识符") }
        var body = u16(id)
        if version == .v5 { body.append(0) }
        body.append(try text(filter))
        if let qos { body.append(qos) }
        return try frame(qos == nil ? 0xA2 : 0x82, body, limit: limit)
    }

    static func acknowledgement(type: UInt8, id: UInt16, version: MQTTVersion, reason: UInt8 = 0, limit: Int) throws -> Data {
        var body = u16(id)
        // MQTT 5 allows omitting the property length when there are no properties.
        if version == .v5, reason != 0 { body.append(reason) }
        return try frame((type << 4) | (type == 6 ? 2 : 0), body, limit: limit)
    }

    static func decode(_ frame: MQTTFrame, version: MQTTVersion) throws -> MQTTServerPacket {
        try checkHeader(frame.header)
        var cursor = MQTTCursor(frame.body)
        let v5 = version == .v5
        switch frame.type {
        case 2:
            let flags = try cursor.byte(), reason = try cursor.byte()
            guard flags <= (version == .v31 ? 0 : 1), reason == 0 || flags == 0 else {
                throw MQTTClientError.malformed("CONNACK 会话标志无效")
            }
            var info = MQTTCapabilities()
            info.sessionPresent = flags == 1
            if v5 { info = try properties(&cursor, .connack, info: info) }
            try cursor.end()
            let valid: [UInt8] = v5 ? [0, 0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8A, 0x8C, 0x90, 0x95, 0x97, 0x99, 0x9A, 0x9B, 0x9C, 0x9D, 0x9F] : [0, 1, 2, 3, 4, 5]
            guard valid.contains(reason) else { throw MQTTClientError.malformed("CONNACK 原因码无效") }
            guard reason == 0 else { throw MQTTClientError.reason("CONNACK", reason) }
            return .connack(info)
        case 3:
            let topic = try cursor.text()
            guard validTopic(topic) else { throw MQTTClientError.malformed("PUBLISH 主题无效") }
            let qos = (frame.header >> 1) & 3
            let id: UInt16? = qos == 0 ? nil : try cursor.packetID()
            if v5 { _ = try properties(&cursor, .publish) }
            let payload = try cursor.take(cursor.remaining)
            return .publish(MQTTMessage(topic: topic, payload: payload, qos: qos, retain: frame.header & 1 != 0), id: id, duplicate: frame.header & 8 != 0)
        case 4...7:
            let id = try cursor.packetID()
            var reason: UInt8 = 0
            if v5 && cursor.remaining > 0 {
                reason = try cursor.byte()
                if cursor.remaining > 0 { _ = try properties(&cursor, .ack) }
            }
            try cursor.end()
            let valid: [UInt8] = frame.type <= 5 ? [0, 0x10, 0x80, 0x83, 0x87, 0x90, 0x91, 0x97, 0x99] : [0, 0x92]
            guard valid.contains(reason) else { throw MQTTClientError.malformed("发布确认原因码无效") }
            return .ack(type: frame.type, id: id, reason: reason)
        case 9, 11:
            let id = try cursor.packetID()
            if v5 { _ = try properties(&cursor, .ack) }
            let reason: UInt8 = frame.type == 11 && !v5 ? 0 : try cursor.byte()
            try cursor.end() // Exactly one filter per request.
            let valid: [UInt8] = frame.type == 9
                ? (v5 ? [0, 1, 2, 0x80, 0x83, 0x87, 0x8F, 0x91, 0x97, 0x9E, 0xA1, 0xA2] : [0, 1, 2, 0x80])
                : [0, 0x11, 0x80, 0x83, 0x87, 0x8F, 0x91]
            guard valid.contains(reason) else { throw MQTTClientError.malformed("订阅确认原因码无效") }
            return .ack(type: frame.type, id: id, reason: reason)
        case 13:
            try cursor.end()
            return .pingresp
        case 14 where v5:
            let reason: UInt8 = cursor.remaining == 0 ? 0 : try cursor.byte()
            if cursor.remaining > 0 { _ = try properties(&cursor, .disconnect) }
            try cursor.end()
            let valid: [UInt8] = [0, 0x80, 0x81, 0x82, 0x83, 0x87, 0x89, 0x8B, 0x8D, 0x8E, 0x8F, 0x90, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9A, 0x9B, 0x9C, 0x9D, 0x9E, 0x9F, 0xA0, 0xA1, 0xA2]
            guard valid.contains(reason) else { throw MQTTClientError.malformed("DISCONNECT 原因码无效") }
            return .disconnect(reason)
        case 15 where v5:
            throw MQTTClientError.unsupported("不支持 MQTT 5 增强认证（AUTH）")
        default:
            throw MQTTClientError.malformed("当前连接不接受报文类型 \(frame.type)")
        }
    }

    private enum PropertyContext { case connack, publish, ack, disconnect }

    /// Parse known properties by both type and packet context; unknown properties
    /// cannot safely be skipped (the identifier does not encode the value type).
    private static func properties(_ input: inout MQTTCursor, _ context: PropertyContext,
                                   info initial: MQTTCapabilities = MQTTCapabilities()) throws -> MQTTCapabilities {
        let length = try input.variable()
        var cursor = MQTTCursor(try input.take(length))
        var info = initial
        var seen = Set<Int>()
        func invalid() -> MQTTClientError { .malformed("MQTT 5 属性值或出现次数无效") }
        while cursor.remaining > 0 {
            let id = try cursor.variable()
            if id != 0x26 && !(id == 0x0B && context == .publish) && !seen.insert(id).inserted { throw invalid() }
            switch (context, id) {
            case (.publish, 0x01): guard try cursor.byte() <= 1 else { throw invalid() }
            case (.publish, 0x02), (.connack, 0x11): _ = try cursor.u32()
            case (.publish, 0x03), (.connack, 0x1A), (.connack, 0x1C), (.disconnect, 0x1C),
                 (.connack, 0x1F), (.ack, 0x1F), (.disconnect, 0x1F):
                _ = try cursor.text()
            case (.publish, 0x08): guard validTopic(try cursor.text()) else { throw invalid() }
            case (.publish, 0x09): _ = try cursor.binary()
            case (.publish, 0x0B): guard try cursor.variable() != 0 else { throw invalid() }
            case (.connack, 0x12):
                let assigned = try cursor.text()
                guard !assigned.isEmpty else { throw invalid() }
                info.assignedClientID = assigned
            case (.connack, 0x13): info.keepAlive = try cursor.u16()
            case (.connack, 0x15), (.connack, 0x16):
                throw MQTTClientError.unsupported("不支持 MQTT 5 增强认证（AUTH）")
            case (.connack, 0x21): guard try cursor.u16() > 0 else { throw invalid() }
            case (.connack, 0x22): _ = try cursor.u16() // We never send aliases.
            case (.publish, 0x23): throw MQTTClientError.malformed("未协商主题别名")
            case (.connack, 0x24):
                info.maxQoS = try cursor.byte()
                guard info.maxQoS < 2 else { throw invalid() }
            case (.connack, 0x25), (.connack, 0x28), (.connack, 0x29), (.connack, 0x2A):
                let value = try cursor.byte()
                guard value <= 1 else { throw invalid() }
                if id == 0x25 { info.retain = value == 1 }
                if id == 0x28 { info.wildcard = value == 1 }
                if id == 0x2A { info.shared = value == 1 }
            case (_, 0x26): _ = try cursor.text(); _ = try cursor.text()
            case (.connack, 0x27):
                let size = try cursor.u32()
                guard size > 0 else { throw invalid() }
                info.maxPacketSize = min(packetLimit, Int(size))
            default: throw MQTTClientError.malformed("属性 0x\(String(id, radix: 16)) 不适用于此报文")
            }
        }
        return info
    }
}

enum MQTTPayloadEncoding: String, CaseIterable, Identifiable {
    case utf8 = "UTF-8", hex = "Hex", base64 = "Base64"
    var id: Self { self }

    func decode(_ text: String) throws -> Data {
        guard text.utf8.count <= 4 * MQTTWire.packetLimit else { throw MQTTClientError.input("负载输入过大") }
        let result: Data
        switch self {
        case .utf8: result = Data(text.utf8)
        case .base64:
            guard let decoded = Data(base64Encoded: text), decoded.base64EncodedString() == text else {
                throw MQTTClientError.input("请输入带标准填充且不含空白的 Base64")
            }
            result = decoded
        case .hex:
            var data = Data(), high: UInt8?
            for byte in text.utf8 {
                let nibble: UInt8
                switch byte {
                case 0x30...0x39: nibble = byte - 0x30
                case 0x41...0x46: nibble = byte - 0x41 + 10
                case 0x61...0x66: nibble = byte - 0x61 + 10
                case 0x09, 0x0A, 0x0D, 0x20: continue
                default: throw MQTTClientError.input("Hex 只能包含十六进制字符和空白")
                }
                if let hi = high {
                    data.append((hi << 4) | nibble)
                    high = nil
                    guard data.count <= MQTTWire.packetLimit else { throw MQTTClientError.input("负载超过 1 MiB") }
                } else { high = nibble }
            }
            guard high == nil else { throw MQTTClientError.input("Hex 需要成对的十六进制字符") }
            result = data
        }
        guard result.count <= MQTTWire.packetLimit else { throw MQTTClientError.input("负载超过 1 MiB") }
        return result
    }
}

struct MQTTQoS2Inbox {
    private var messages: [UInt16: MQTTMessage] = [:]
    private var bytes = 0

    @discardableResult
    mutating func store(_ message: MQTTMessage, id: UInt16, duplicate: Bool) throws -> Bool {
        if messages[id] != nil {
            guard duplicate else { throw MQTTClientError.malformed("QoS 2 报文标识符仍在使用") }
            return false
        }
        let size = message.topic.utf8.count + message.payload.count
        guard messages.count < Int(MQTTWire.receiveMaximum), bytes + size <= 4 * MQTTWire.packetLimit else {
            throw MQTTClientError.unsupported("待确认的 QoS 2 消息超过本地接收限制")
        }
        // Keep only the payload, not the packet storage (which may contain a
        // large property section not counted against the inbox's byte budget).
        let ownedPayload = message.payload.withUnsafeBytes { Data($0) }
        messages[id] = MQTTMessage(topic: message.topic, payload: ownedPayload, qos: message.qos, retain: message.retain)
        bytes += size
        return true
    }

    func contains(_ id: UInt16) -> Bool { messages[id] != nil }

    mutating func release(_ id: UInt16) -> MQTTMessage? {
        guard let message = messages.removeValue(forKey: id) else { return nil }
        bytes -= message.topic.utf8.count + message.payload.count
        return message
    }
}

struct MQTTPendingAction {
    enum Kind {
        case publish(MQTTMessage), subscribe(String, UInt8), unsubscribe(String)
    }
    enum Result: Equatable { case release, finish(UInt8) }
    let kind: Kind
    let id: UInt16?
    var awaiting = UInt8(0)
    var deadline: ContinuousClock.Instant
    var pubrecReason: UInt8 = 0

    mutating func acknowledge(type: UInt8, reason: UInt8) throws -> Result {
        if awaiting == 7, type == 5, reason < 0x80 { return .release }
        guard type == awaiting else { throw MQTTClientError.malformed("确认报文与当前操作不符") }
        if type == 5, reason < 0x80 {
            pubrecReason = reason
            awaiting = 7
            return .release
        }
        if type == 9, case .subscribe(_, let requested) = kind, reason < 0x80, reason > requested {
            throw MQTTClientError.malformed("SUBACK 授予的 QoS 高于请求值")
        }
        return .finish(type == 7 && reason == 0 ? pubrecReason : reason)
    }
}

struct MQTTHistoryItem: Identifiable {
    let id = UUID()
    let time = Date()
    let incoming: Bool
    let topic: String
    let payload: Data
    let byteCount: Int
    let qos: UInt8
    let retain: Bool

    init(_ message: MQTTMessage, incoming: Bool) {
        self.incoming = incoming
        let topic = message.topic.utf8.prefix(1024)
        self.topic = String(decoding: topic, as: UTF8.self) + (topic.count < message.topic.utf8.count ? "…" : "")
        payload = Data(Array(message.payload.prefix(1024))) // Do not retain an entire packet for its preview.
        byteCount = message.payload.count
        qos = message.qos
        retain = message.retain
    }

    var preview: String {
        if payload.isEmpty { return "空负载" }
        if !payload.contains(where: { ($0 < 0x20 && ![9, 10, 13].contains($0)) || $0 == 0x7F }),
           let text = mqttUTF8(payload) { return text }
        return payload.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}

struct MQTTSubscriptionRow: Identifiable {
    enum Operation: String { case subscribing = "正在订阅", restoring = "正在恢复", unsubscribing = "正在取消" }
    let filter: String
    var savedQoS: UInt8?
    var activeQoS: UInt8?
    var pending: Operation?
    var id: Data { Data(filter.utf8) }
}

@MainActor
private final class MQTTLiveConnection {
    let channel: ServiceChannel
    let version: MQTTVersion
    let clock = ContinuousClock()
    var info = MQTTCapabilities()
    var authenticated = false
    var online = false
    var closed = false
    var keepAlive: UInt16 = 0
    var lastWrite: ContinuousClock.Instant
    var writeDeadline: ContinuousClock.Instant?
    var pingQueued = false
    var pingDeadline: ContinuousClock.Instant?
    var nextID: UInt16 = 1
    var pending: MQTTPendingAction?
    var restoreQueue: [MQTTSubscription] = []
    var restoring = false
    var restored = 0
    var restoreFailures = 0
    var firstRestoreError: String?
    var inbox = MQTTQoS2Inbox()
    var tail: Task<Void, Error>?

    init(_ profile: ServiceProfile) {
        channel = ServiceChannel(host: profile.host, port: profile.port, transport: profile.transport,
                                 webSocketPath: profile.webSocketPath, caPEM: profile.caPEM)
        version = profile.mqttVersion
        lastWrite = clock.now
    }

    deinit { channel.cancel() }

    func allocateID() -> UInt16 {
        defer { nextID = nextID == UInt16.max ? 1 : nextID + 1 }
        return nextID
    }

    func close() {
        closed = true
        channel.cancel()
    }
}

@Observable @MainActor
final class MQTTWorkbenchSession {
    enum Phase: Hashable { case disconnected, connecting, connected }
    private(set) var phase = Phase.disconnected
    private(set) var profileID: UUID?
    private(set) var brokerName = ""
    private(set) var connectionDetails = ""
    private(set) var notice = ""
    private(set) var hasError = false
    private(set) var busy = false
    private(set) var maxPublishQoS: UInt8 = 2
    private(set) var canRetain = true
    private(set) var subscriptions: [MQTTSubscription] = [] // Granted on this socket only.
    private(set) var savedSubscriptions: [MQTTSubscription] = []
    private var pendingSubscription: (filter: String, operation: MQTTSubscriptionRow.Operation)?
    private var savingSubscription = false
    private(set) var history: [MQTTHistoryItem] = []
    var publishTopic = ""
    var publishPayload = ""
    var publishQoS: UInt8 = 0
    var retain = false
    var encoding = MQTTPayloadEncoding.utf8
    var subscribeFilter = ""
    var subscribeQoS: UInt8 = 0

    @ObservationIgnored private var live: MQTTLiveConnection?
    @ObservationIgnored private var reader: Task<Void, Never>?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var closing: Task<Void, Never>?
    @ObservationIgnored private var connectRequest = UUID()
    @ObservationIgnored private var savedRequest = UUID()
    @ObservationIgnored private var subscriptionWrite: Task<[MQTTSubscription], Error>?
    @ObservationIgnored private var subscriptionProfile: ServiceProfile?
    @ObservationIgnored private var lastConnectScope: Data?
    private let store: ProfileStore
    private static let timeout: Duration = .seconds(8)
    private static let historyLimit = 120

    init(store: ProfileStore) { self.store = store }

    var canChangeSubscriptions: Bool { phase != .connecting && !busy && !savingSubscription }

    var subscriptionRows: [MQTTSubscriptionRow] {
        var rows: [Data: MQTTSubscriptionRow] = [:]
        for item in savedSubscriptions { rows[item.id] = MQTTSubscriptionRow(filter: item.filter, savedQoS: item.qos) }
        for item in subscriptions {
            rows[item.id, default: MQTTSubscriptionRow(filter: item.filter)].activeQoS = item.qos
        }
        if let pendingSubscription {
            let filter = pendingSubscription.filter
            rows[Data(filter.utf8), default: MQTTSubscriptionRow(filter: filter)].pending = pendingSubscription.operation
        }
        return rows.values.sorted { $0.filter.utf8.lexicographicallyPrecedes($1.filter.utf8) }
    }

    /// Offline view loading deliberately reads only filter/QoS metadata, never credentials or the broker.
    func loadSavedSubscriptions(for profile: ServiceProfile?) async {
        guard phase == .disconnected else { return }
        if savingSubscription, subscriptionProfile?.mqttSubscriptionBinding == profile?.mqttSubscriptionBinding { return }
        selectSubscriptionProfile(profile)
        guard let profile else { return }
        let request = savedRequest
        do {
            let saved = try await store.mqttSubscriptions(for: profile)
            guard request == savedRequest, !Task.isCancelled else { return }
            savedSubscriptions = saved
        } catch {
            guard request == savedRequest, !Task.isCancelled else { return }
            savedSubscriptions.removeAll()
            if !hasError { report(error) }
        }
    }

    private func selectSubscriptionProfile(_ profile: ServiceProfile?) {
        if subscriptionProfile?.mqttSubscriptionBinding != profile?.mqttSubscriptionBinding { savedSubscriptions.removeAll() }
        subscriptionProfile = profile
        savedRequest = UUID()
    }

    private func changeSavedSubscription(_ filter: String, qos: UInt8?, for profile: ServiceProfile) async throws {
        let request = UUID()
        savedRequest = request
        savingSubscription = true
        let write = Task { [store] in try await store.setMQTTSubscription(filter, qos: qos, for: profile) }
        subscriptionWrite = write
        defer { savingSubscription = false; subscriptionWrite = nil }
        let saved = try await write.value
        if savedRequest == request { savedSubscriptions = saved }
    }

    func connect(_ profile: ServiceProfile, password: String?) async {
        let request = UUID()
        connectRequest = request
        let close = stop(gracefully: true)
        phase = .connecting
        notice = ""; hasError = false
        let scope = profile.mqttSubscriptionBinding
        if lastConnectScope != scope {
            history.removeAll()
            publishTopic = ""; publishPayload = ""; publishQoS = 0
            retain = false; encoding = .utf8
            subscribeFilter = ""; subscribeQoS = 0
        }
        lastConnectScope = scope
        selectSubscriptionProfile(profile)
        profileID = profile.id
        brokerName = profile.name.isEmpty ? profile.host : profile.name
        if let close { await close.value }
        guard connectRequest == request else { return }
        closing = nil
        guard !Task.isCancelled else { phase = .disconnected; return }
        do {
            let desired = try await store.mqttSubscriptions(for: profile)
            guard connectRequest == request else { return }
            guard !Task.isCancelled else { phase = .disconnected; return }
            savedSubscriptions = desired
            let packet = try MQTTWire.connect(profile, password: password)
            let c = MQTTLiveConnection(profile)
            live = c
            phase = .connecting
            let deadline = c.clock.now.advanced(by: .seconds(12))
            watchdog = Task { [weak self, weak c] in
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                guard let self, let c, self.live === c else { return }
                self.fail(MQTTClientError.timeout("等待 MQTT 连接超时"), on: c)
            }
            do {
                try await withTaskCancellationHandler {
                    try await c.channel.connect()
                    try checkCurrent(c)
                    try await c.channel.send(packet)
                    try checkCurrent(c)
                    c.lastWrite = c.clock.now
                    var framer = MQTTFramer(), chunk = Data()
                    while true {
                        if let frame = try framer.next(from: &chunk) {
                            guard case .connack(let info) = try MQTTWire.decode(frame, version: c.version) else {
                                throw MQTTClientError.malformed("连接后的首个报文不是 CONNACK")
                            }
                            c.info = info
                            if info.sessionPresent && profile.mqttCleanStart {
                                throw MQTTClientError.malformed("请求清理会话后收到 Session Present")
                            }
                            c.authenticated = true
                            if info.sessionPresent {
                                throw MQTTClientError.unsupported("检测到已有会话。本工作台不恢复旧会话的 QoS 状态；请启用清理会话后重连")
                            }
                            if profile.mqttClientID.isEmpty, c.version == .v5, info.assignedClientID == nil {
                                throw MQTTClientError.malformed("服务器未返回分配的客户端 ID")
                            }
                            c.keepAlive = info.keepAlive ?? profile.mqttKeepAlive
                            c.online = true
                            maxPublishQoS = info.maxQoS
                            publishQoS = min(publishQoS, info.maxQoS)
                            canRetain = info.retain
                            if !canRetain { retain = false }
                            let versionName = c.version == .v31 ? "3.1" : c.version == .v311 ? "3.1.1" : "5"
                            let clientID = info.assignedClientID ?? profile.mqttClientID
                            connectionDetails = "MQTT \(versionName) / \(profile.transport.rawValue.uppercased()) / \(c.keepAlive == 0 ? "保活关闭" : "保活 \(c.keepAlive) 秒")"
                            if !clientID.isEmpty { connectionDetails += " / \(clientID)" }
                            c.restoreQueue = Array(desired.reversed())
                            c.restoring = !c.restoreQueue.isEmpty
                            busy = c.restoring
                            if c.restoring { notice = "正在恢复已保存的订阅…" }
                            phase = .connected
                            armWatchdog(c)
                            startReader(c, framer: framer, chunk: chunk)
                            if c.restoring { await restoreNext(on: c) }
                            return
                        }
                        let remaining = c.clock.now.duration(to: deadline)
                        guard remaining > .zero else { throw MQTTClientError.timeout("等待 CONNACK 超时") }
                        chunk = try await c.channel.receive(timeout: remaining)
                        try checkCurrent(c)
                    }
                } onCancel: { [channel = c.channel] in channel.cancel() }
            } catch {
                guard live === c else { return }
                fail(error, on: c, gracefully: c.authenticated)
            }
        } catch {
            guard connectRequest == request else { return }
            phase = .disconnected
            if !Task.isCancelled { report(error) }
        }
    }

    @discardableResult
    func disconnect() -> Task<Void, Never>? {
        connectRequest = UUID()
        let close = stop(gracefully: true)
        notice = ""
        hasError = false
        return close
    }

    func clearHistory() { history.removeAll() }

    func publish() async {
        guard let c = ready() else { return }
        do {
            guard publishQoS <= c.info.maxQoS else { throw MQTTClientError.input("服务器不支持所选发布 QoS") }
            guard !retain || c.info.retain else { throw MQTTClientError.input("服务器不支持保留消息") }
            let message = try MQTTMessage(topic: publishTopic, payload: encoding.decode(publishPayload), qos: publishQoS, retain: retain)
            let id = message.qos == 0 ? nil : c.allocateID()
            let packet = try MQTTWire.publish(message, id: id, version: c.version, limit: c.info.maxPacketSize)
            begin(.publish(message), id: id, awaiting: message.qos == 0 ? 0 : message.qos == 1 ? 4 : 5, on: c)
            try await transmit(packet, on: c)
            if message.qos == 0, live === c { await finish(0, on: c) }
        } catch { actionError(error, on: c) }
    }

    func subscribe() async {
        guard let c = ready(), let profile = subscriptionProfile else { return }
        let filter = subscribeFilter, qos = subscribeQoS
        do {
            _ = try MQTTWire.filterFeatures(filter, version: c.version)
            guard qos <= 2 else { throw MQTTClientError.input("无效的订阅 QoS") }
            busy = true
            pendingSubscription = (filter, .subscribing)
            notice = "正在保存订阅…"
            hasError = false
            // User intent is committed first, even if the broker later refuses it.
            try await changeSavedSubscription(filter, qos: qos, for: profile)
            guard live === c else { return }
            try await sendSubscription(filter, qos: qos, on: c)
        } catch {
            guard live === c else { return }
            if c.pending != nil { fail(error, on: c) }
            else { busy = false; pendingSubscription = nil; report(error) }
        }
    }

    func unsubscribe(_ filter: String) async {
        guard canChangeSubscriptions, let profile = subscriptionProfile else { return }
        let key = Data(filter.utf8)
        if let c = ready(), subscriptions.contains(where: { $0.id == key }) {
            do {
                let id = c.allocateID()
                let packet = try MQTTWire.subscription(filter, qos: nil, id: id, version: c.version, limit: c.info.maxPacketSize)
                pendingSubscription = (filter, .unsubscribing)
                begin(.unsubscribe(filter), id: id, awaiting: 11, on: c)
                try await transmit(packet, on: c)
            } catch { actionError(error, on: c) }
        } else if savedSubscriptions.contains(where: { $0.id == key }) {
            // Offline or not active on this socket: there is nothing to cancel at the broker.
            await removeSavedSubscription(filter, for: profile, success: "已移除保存的订阅")
        }
    }

    private func removeSavedSubscription(_ filter: String, for profile: ServiceProfile, success: String) async {
        let connection = connectRequest
        do {
            try await changeSavedSubscription(filter, qos: nil, for: profile)
            guard connectRequest == connection, subscriptionProfile?.mqttSubscriptionBinding == profile.mqttSubscriptionBinding else { return }
            notice = success
            hasError = false
        } catch {
            guard connectRequest == connection, subscriptionProfile?.mqttSubscriptionBinding == profile.mqttSubscriptionBinding else { return }
            report(error)
        }
    }

    private func sendSubscription(_ filter: String, qos: UInt8, on c: MQTTLiveConnection) async throws {
        let features = try MQTTWire.filterFeatures(filter, version: c.version)
        guard c.info.wildcard || !features.wildcard else { throw MQTTClientError.input("服务器不支持通配符订阅") }
        guard c.info.shared || !features.shared else { throw MQTTClientError.input("服务器不支持共享订阅") }
        guard subscriptions.count < MQTTSubscription.limit || subscriptions.contains(where: { $0.id == Data(filter.utf8) }) else {
            throw MQTTClientError.input("已生效的订阅达到本地上限（\(MQTTSubscription.limit) 条）")
        }
        let id = c.allocateID()
        let packet = try MQTTWire.subscription(filter, qos: qos, id: id, version: c.version, limit: c.info.maxPacketSize)
        pendingSubscription = (filter, c.restoring ? .restoring : .subscribing)
        begin(.subscribe(filter, qos), id: id, awaiting: 9, on: c)
        try await transmit(packet, on: c)
    }

    private func restoreNext(on c: MQTTLiveConnection) async {
        guard live === c, let profile = subscriptionProfile else { return }
        while let entry = c.restoreQueue.popLast() {
            let desired: MQTTSubscription?
            do {
                // Another window may have canceled or changed this filter since Connect.
                desired = try await store.mqttSubscriptions(for: profile, filter: entry.id).first
            } catch {
                guard live === c else { return }
                c.restoring = false
                busy = false
                report(error)
                return
            }
            guard live === c else { return }
            if desired?.qos != entry.qos {
                savedSubscriptions.removeAll { $0.id == entry.id }
                if let desired { savedSubscriptions.append(desired) }
            }
            guard let desired else { continue }
            do {
                try await sendSubscription(desired.filter, qos: desired.qos, on: c)
                return // Only this filter's SUBACK can advance the queue.
            } catch {
                guard live === c else { return }
                if c.pending != nil { fail(error, on: c); return }
                recordRestoreFailure(error, on: c)
            }
        }
        c.restoring = false
        busy = false
        notice = "已恢复 \(c.restored) 个订阅"
        if c.restoreFailures > 0 {
            notice += "；\(c.restoreFailures) 个仅保存在本地：\(c.firstRestoreError ?? "")"
            hasError = true
        }
    }

    private func recordRestoreFailure(_ error: Error, on c: MQTTLiveConnection) {
        c.restoreFailures += 1
        if c.firstRestoreError == nil { c.firstRestoreError = error.localizedDescription }
    }

    private func ready() -> MQTTLiveConnection? {
        guard let live, live.online, live.pending == nil, !busy, !savingSubscription else { return nil }
        return live
    }

    private func begin(_ kind: MQTTPendingAction.Kind, id: UInt16?, awaiting: UInt8, on c: MQTTLiveConnection) {
        c.pending = MQTTPendingAction(kind: kind, id: id, awaiting: awaiting, deadline: c.clock.now.advanced(by: Self.timeout))
        busy = true
        notice = awaiting == 0 ? "正在发送…" : "正在等待服务器确认…"
        hasError = false
        armWatchdog(c)
    }

    private func finish(_ reason: UInt8, on c: MQTTLiveConnection) async {
        guard let action = c.pending else { return }
        c.pending = nil
        armWatchdog(c)
        switch action.kind {
        case .publish(let message):
            if reason >= 0x80 {
                report(MQTTClientError.reason(action.awaiting == 7 ? "PUBCOMP" : action.awaiting == 5 ? "PUBREC" : "PUBACK", reason))
            } else {
                record(message, incoming: false)
                notice = reason == 0x10 ? "服务器已确认：没有匹配的订阅者" : message.qos == 0 ? "已发送（QoS 0 无服务器确认）" : "发布已确认"
            }
        case .subscribe(let filter, _):
            if reason >= 0x80 {
                let error = MQTTClientError.reason("SUBACK", reason)
                if c.restoring { recordRestoreFailure(error, on: c) }
                else { report(error) }
            } else {
                subscriptions.removeAll { $0.filter.utf8.elementsEqual(filter.utf8) }
                subscriptions.append(MQTTSubscription(filter: filter, qos: reason))
                if c.restoring { c.restored += 1 }
                else { notice = "已订阅（QoS \(reason)）" }
            }
            if c.restoring {
                pendingSubscription = nil
                await restoreNext(on: c)
                return
            }
        case .unsubscribe(let filter):
            if reason >= 0x80 { report(MQTTClientError.reason("UNSUBACK", reason)) }
            else if let profile = subscriptionProfile {
                subscriptions.removeAll { $0.filter.utf8.elementsEqual(filter.utf8) }
                // Once confirmed, commit the removal even if the tab closes during this await.
                await removeSavedSubscription(filter, for: profile,
                                              success: reason == 0x11 ? "服务器没有此订阅；已从本地移除" : "已取消订阅")
            }
        }
        guard live === c else { return }
        pendingSubscription = nil
        busy = false
    }

    private func checkCurrent(_ c: MQTTLiveConnection) throws {
        guard live === c, !c.closed, !Task.isCancelled else { throw CancellationError() }
    }

    private func startReader(_ c: MQTTLiveConnection, framer initial: MQTTFramer, chunk first: Data) {
        reader = Task { [weak self, weak c, channel = c.channel] in
            var framer = initial, chunk = first
            var packets = 0
            do {
                while !Task.isCancelled {
                    if let frame = try framer.next(from: &chunk) {
                        guard let self, let c, self.live === c else { return }
                        try await self.handle(MQTTWire.decode(frame, version: c.version), on: c)
                        packets += 1
                        if packets.isMultiple(of: 32) { await Task.yield() }
                    } else {
                        guard self != nil, c != nil else { return }
                        chunk = try await channel.receive(timeout: nil)
                    }
                }
            } catch {
                if let self, let c, self.live === c { self.fail(error, on: c) }
            }
        }
    }

    private func handle(_ packet: MQTTServerPacket, on c: MQTTLiveConnection) async throws {
        switch packet {
        case .connack:
            throw MQTTClientError.malformed("收到重复的 CONNACK")
        case .disconnect(let reason):
            throw MQTTClientError.reason("DISCONNECT", reason)
        case .pingresp:
            guard c.pingDeadline != nil else { throw MQTTClientError.malformed("收到未请求的 PINGRESP") }
            c.pingDeadline = nil
            c.pingQueued = false
            armWatchdog(c)
        case .publish(let message, let id, let duplicate):
            if let id, message.qos == 2 {
                try c.inbox.store(message, id: id, duplicate: duplicate)
                try await reply(5, id: id, on: c)
            } else {
                if let id, c.inbox.contains(id) { throw MQTTClientError.malformed("PUBLISH 重用了正在处理的 QoS 2 标识符") }
                record(message, incoming: true)
                if let id { try await reply(4, id: id, on: c) }
            }
        case .ack(let type, let id, let reason):
            if type == 6 {
                let message = c.inbox.release(id)
                if reason == 0, let message { record(message, incoming: true) }
                try await reply(7, id: id, reason: message == nil ? 0x92 : 0, on: c)
                return
            }
            guard var pending = c.pending, pending.id == id else {
                if type == 5, reason < 0x80, c.version == .v5 {
                    try await reply(6, id: id, reason: 0x92, on: c)
                    return
                }
                throw MQTTClientError.malformed("确认报文的标识符与当前操作不符")
            }
            let previousStage = pending.awaiting
            switch try pending.acknowledge(type: type, reason: reason) {
            case .release:
                if pending.awaiting != previousStage { pending.deadline = c.clock.now.advanced(by: Self.timeout) }
                c.pending = pending
                armWatchdog(c)
                try await reply(6, id: id, on: c)
            case .finish(let code): await finish(code, on: c)
            }
        }
    }

    private func reply(_ type: UInt8, id: UInt16, reason: UInt8 = 0, on c: MQTTLiveConnection) async throws {
        let bytes = try MQTTWire.acknowledgement(type: type, id: id, version: c.version, reason: reason, limit: c.info.maxPacketSize)
        try await transmit(bytes, on: c)
    }

    // Swift actors are reentrant across awaits. Chaining the write tasks keeps
    // control replies, user operations, and DISCONNECT ordered on every transport.
    private func transmit(_ bytes: Data, on c: MQTTLiveConnection, ping: Bool = false) async throws {
        let preceding = c.tail
        let task = Task<Void, Error> { [weak self, weak c] in
            if let preceding { try await preceding.value }
            guard let c, self?.live === c, !c.closed else { throw CancellationError() }
            c.writeDeadline = c.clock.now.advanced(by: Self.timeout)
            if ping { c.pingDeadline = c.clock.now.advanced(by: .seconds(min(Int(c.keepAlive), 8))) }
            self?.armWatchdog(c)
            defer {
                c.lastWrite = c.clock.now
                c.writeDeadline = nil
                self?.armWatchdog(c)
            }
            try await c.channel.send(bytes)
        }
        c.tail = task
        try await task.value
    }

    private func armWatchdog(_ c: MQTTLiveConnection) {
        guard live === c, c.online else { return }
        watchdog?.cancel()
        watchdog = nil
        let interval = Duration.milliseconds(Int(c.keepAlive) * 750)
        let nextPing = c.keepAlive > 0 && !c.pingQueued && c.writeDeadline == nil ? c.lastWrite.advanced(by: interval) : nil
        guard let deadline = [nextPing, c.pingDeadline, c.pending?.deadline, c.writeDeadline].compactMap({ $0 }).min() else { return }
        watchdog = Task { [weak self, weak c] in
            do { try await ContinuousClock().sleep(until: deadline); try Task.checkCancellation() } catch { return }
            guard let self, let c, self.live === c else { return }
            self.watchdog = nil
            let now = c.clock.now
            if let ping = c.pingDeadline, ping <= now {
                self.fail(MQTTClientError.timeout("服务器未返回 PINGRESP，连接已关闭"), on: c)
            } else if let pending = c.pending, pending.deadline <= now {
                self.fail(MQTTClientError.timeout("MQTT 操作超时，结果未知；连接已关闭"), on: c)
            } else if let write = c.writeDeadline, write <= now {
                self.fail(MQTTClientError.timeout("MQTT 发送超时，连接已关闭"), on: c)
            } else if let nextPing, nextPing <= now {
                c.pingQueued = true
                self.armWatchdog(c)
                do {
                    guard c.info.maxPacketSize >= MQTTWire.ping.count else { throw MQTTClientError.unsupported("服务器报文大小上限无法容纳 PINGREQ") }
                    try await self.transmit(MQTTWire.ping, on: c, ping: true)
                } catch { self.fail(error, on: c) }
            } else { self.armWatchdog(c) }
        }
    }

    private func record(_ message: MQTTMessage, incoming: Bool) {
        history.insert(MQTTHistoryItem(message, incoming: incoming), at: 0)
        if history.count > Self.historyLimit { history.removeLast(history.count - Self.historyLimit) }
    }

    private func report(_ error: Error) {
        notice = error.localizedDescription
        hasError = true
    }

    private func actionError(_ error: Error, on c: MQTTLiveConnection) {
        guard live === c else { return }
        if c.pending != nil { fail(error, on: c) }
        else if let clientError = error as? MQTTClientError, case .input = clientError { report(error) }
        else { fail(error, on: c) }
    }

    private func fail(_ error: Error, on c: MQTTLiveConnection, gracefully: Bool = false) {
        guard live === c else { return }
        stop(gracefully: gracefully)
        report(error)
    }

    @discardableResult
    private func stop(gracefully: Bool) -> Task<Void, Never>? {
        let old = live
        live = nil
        phase = .disconnected
        busy = false
        connectionDetails = ""
        subscriptions.removeAll()
        pendingSubscription = nil
        watchdog?.cancel()
        watchdog = nil
        if let old, gracefully, old.authenticated, old.info.maxPacketSize >= MQTTWire.disconnect.count {
            // Cancelling the reader would close the socket before DISCONNECT.
            // Resolve completion on flush or after two seconds, whichever comes first.
            let preceding = old.tail
            let (completion, signal) = AsyncStream<Void>.makeStream()
            let timeout = Task { [old] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                old.close()
                signal.finish()
            }
            Task { [old] in
                defer { old.close(); timeout.cancel(); signal.finish() }
                if let preceding { try? await preceding.value }
                guard !old.closed else { return }
                try? await old.channel.send(MQTTWire.disconnect)
            }
            closing = Task { for await _ in completion {} }
        } else {
            old?.close()
            reader?.cancel()
        }
        reader = nil
        if let write = subscriptionWrite {
            // Tab/window retirement and app shutdown already await this barrier.
            let transportClose = closing
            closing = Task { await transportClose?.value; _ = try? await write.value }
        }
        return closing
    }
}
