import Foundation

/// Wire codec, protocol state, and ordered transport for FastShell's interactive MQTT client.
enum MQTTClientError: LocalizedError {
    case malformed(String), input(String), unsupported(String), timeout(String)
    case reason(String, UInt8)

    var errorDescription: String? {
        switch self {
        case .malformed(let detail): WorkbenchLocalization.string("MQTT 协议错误：\(detail)")
        case .input(let detail), .unsupported(let detail), .timeout(let detail): detail
        case .reason(let packet, let reason):
            WorkbenchLocalization.string("\(packet)：\(Self.reasonName(packet, reason)) (0x\(String(format: "%02X", reason)))")
        }
    }

    private static func reasonName(_ packet: String, _ code: UInt8) -> String {
        if packet == "CONNACK", (1...5).contains(code) {
            return [WorkbenchLocalization.string("协议版本不受支持"), WorkbenchLocalization.string("客户端 ID 被拒绝"), WorkbenchLocalization.string("服务器不可用"), WorkbenchLocalization.string("用户名或密码不正确"), WorkbenchLocalization.string("未授权")][Int(code) - 1]
        }
        switch code {
        case 0: return WorkbenchLocalization.string("连接已关闭")
        case 0x80: return WorkbenchLocalization.string("操作被拒绝")
        case 0x81: return WorkbenchLocalization.string("报文格式错误")
        case 0x82: return WorkbenchLocalization.string("协议错误")
        case 0x84: return WorkbenchLocalization.string("协议版本不受支持")
        case 0x85: return WorkbenchLocalization.string("客户端 ID 无效")
        case 0x86: return WorkbenchLocalization.string("用户名或密码不正确")
        case 0x87: return WorkbenchLocalization.string("未授权")
        case 0x88: return WorkbenchLocalization.string("服务器不可用")
        case 0x89: return WorkbenchLocalization.string("服务器繁忙")
        case 0x8D: return WorkbenchLocalization.string("保活超时")
        case 0x8E: return WorkbenchLocalization.string("客户端 ID 被另一个连接使用")
        case 0x8F: return WorkbenchLocalization.string("主题筛选器无效")
        case 0x90: return WorkbenchLocalization.string("主题无效")
        case 0x91: return WorkbenchLocalization.string("报文标识符已被使用")
        case 0x92: return WorkbenchLocalization.string("找不到报文标识符")
        case 0x95: return WorkbenchLocalization.string("报文过大")
        case 0x97: return WorkbenchLocalization.string("超出配额")
        case 0x99: return WorkbenchLocalization.string("负载格式无效")
        case 0x9A: return WorkbenchLocalization.string("不支持保留消息")
        case 0x9B: return WorkbenchLocalization.string("不支持所选 QoS")
        case 0x9E: return WorkbenchLocalization.string("不支持共享订阅")
        case 0xA2: return WorkbenchLocalization.string("不支持通配符订阅")
        default: return WorkbenchLocalization.string("服务器返回原因码")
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
                throw MQTTClientError.malformed(WorkbenchLocalization.string("超过本地报文大小限制"))
            }
            if byte & 0x80 == 0 {
                guard digits == 1 || digit != 0 else { throw MQTTClientError.malformed(WorkbenchLocalization.string("剩余长度未使用最短编码")) }
                expected = length
            } else if digits == 4 {
                throw MQTTClientError.malformed(WorkbenchLocalization.string("剩余长度超过四个字节"))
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

func mqttUTF8(_ bytes: Data) -> String? {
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
        guard remaining > 0 else { throw MQTTClientError.malformed(WorkbenchLocalization.string("报文内容不完整")) }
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
                guard shift == 0 || digit != 0 else { throw MQTTClientError.malformed(WorkbenchLocalization.string("变长整数未使用最短编码")) }
                return result
            }
        }
        throw MQTTClientError.malformed(WorkbenchLocalization.string("变长整数超过四个字节"))
    }

    mutating func take(_ length: Int) throws -> Data {
        guard length >= 0, length <= remaining else { throw MQTTClientError.malformed(WorkbenchLocalization.string("字段长度超出报文")) }
        defer { index += length }
        return bytes[index..<(index + length)]
    }

    mutating func binary() throws -> Data { try take(Int(u16())) }
    mutating func text() throws -> String {
        let value = try binary()
        guard !value.contains(0), let text = mqttUTF8(value) else {
            throw MQTTClientError.malformed(WorkbenchLocalization.string("无效的 MQTT UTF-8 字符串"))
        }
        return text
    }

    mutating func packetID() throws -> UInt16 {
        let id = try u16()
        guard id != 0 else { throw MQTTClientError.malformed(WorkbenchLocalization.string("报文标识符不能为零")) }
        return id
    }

    func end() throws {
        guard remaining == 0 else { throw MQTTClientError.malformed(WorkbenchLocalization.string("报文包含多余的字节")) }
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

struct MQTTUserProperty: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var key: String = ""
    var value: String = ""

    init(id: UUID = UUID(), key: String = "", value: String = "") {
        self.id = id
        self.key = key
        self.value = value
    }
}

struct MQTTMessage: Equatable, Sendable {
    let topic: String
    let payload: Data
    let qos: UInt8
    let retain: Bool
    var userProperties: [MQTTUserProperty] = []

    init(topic: String, payload: Data, qos: UInt8, retain: Bool, userProperties: [MQTTUserProperty] = []) {
        self.topic = topic
        self.payload = payload
        self.qos = qos
        self.retain = retain
        self.userProperties = userProperties
    }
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
        throw MQTTClientError.malformed(WorkbenchLocalization.string("固定报头标志无效"))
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
        guard body.count <= packetLimit else { throw MQTTClientError.input(WorkbenchLocalization.string("报文超过本地大小限制（1 MiB）")) }
        let length = variable(body.count)
        guard 1 + length.count + body.count <= min(limit, packetLimit) else {
            throw MQTTClientError.input(WorkbenchLocalization.string("报文超过连接允许的大小（\(min(limit, packetLimit)) 字节）"))
        }
        var result = Data([header])
        result.append(length)
        result.append(body)
        return result
    }

    static func u16(_ n: UInt16) -> Data { Data([UInt8(n >> 8), UInt8(truncatingIfNeeded: n)]) }
    private static func u32(_ n: UInt32) -> Data { u16(UInt16(n >> 16)) + u16(UInt16(truncatingIfNeeded: n)) }

    private static func binary(_ data: Data) throws -> Data {
        guard data.count <= Int(UInt16.max) else { throw MQTTClientError.input(WorkbenchLocalization.string("MQTT 字段不能超过 65535 字节")) }
        return u16(UInt16(data.count)) + data
    }

    private static func text(_ value: String) throws -> Data {
        guard value.utf8.count <= Int(UInt16.max) else { throw MQTTClientError.input(WorkbenchLocalization.string("MQTT 字符串不能超过 65535 字节")) }
        guard !value.utf8.contains(0) else { throw MQTTClientError.input(WorkbenchLocalization.string("MQTT 字符串不能包含空字符")) }
        return try binary(Data(value.utf8))
    }

    private static func validTopic(_ topic: String) -> Bool {
        !topic.isEmpty && !topic.utf8.contains { $0 == 0 || $0 == 0x23 || $0 == 0x2B }
    }

    static func filterFeatures(_ filter: String, version: MQTTVersion) throws -> (wildcard: Bool, shared: Bool) {
        guard !filter.isEmpty, !filter.utf8.contains(0), filter.utf8.count <= Int(UInt16.max) else {
            throw MQTTClientError.input(WorkbenchLocalization.string("请输入有效的主题筛选器（最多 65535 字节）"))
        }
        let sharePrefix = Array("$share/".utf8)
        let isShared = version == .v5 && filter.utf8.starts(with: sharePrefix)
        var levels = filter.utf8.split(separator: 0x2F, omittingEmptySubsequences: false)
        if isShared {
            guard levels.count >= 3, !levels[1].isEmpty,
                  !levels[1].contains(0x23), !levels[1].contains(0x2B),
                  levels.count > 3 || !levels[2].isEmpty else {
                throw MQTTClientError.input(WorkbenchLocalization.string("共享订阅格式为 $share/组名/筛选器"))
            }
            levels.removeFirst(2)
        }
        var wildcard = false
        for (i, level) in levels.enumerated() {
            if level.contains(0x23) {
                guard level.count == 1, i == levels.count - 1 else {
                    throw MQTTClientError.input(WorkbenchLocalization.string("# 必须单独占据最后一级"))
                }
                wildcard = true
            } else if level.contains(0x2B) {
                guard level.count == 1 else { throw MQTTClientError.input(WorkbenchLocalization.string("+ 必须单独占据一级")) }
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
                throw MQTTClientError.unsupported(WorkbenchLocalization.string("MQTT 3.1 无法确认是否恢复旧会话；请启用清理会话"))
            }
            guard (1...23).contains(id.utf8.count), id.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
            }) else { throw MQTTClientError.input(WorkbenchLocalization.string("MQTT 3.1 客户端 ID 须为 1–23 个英文字母或数字")) }
        }
        guard profile.mqttCleanStart || !id.isEmpty else {
            throw MQTTClientError.input(WorkbenchLocalization.string("关闭清理会话时，必须填写客户端 ID"))
        }
        let hasUser = !profile.user.isEmpty || (password != nil && version != .v5)
        var flags: UInt8 = profile.mqttCleanStart ? 2 : 0
        if hasUser { flags |= 0x80 }
        if password != nil { flags |= 0x40 }
        var payload = try text(id)
        if let will = profile.mqttWill {
            guard will.qos <= 2, validTopic(will.topic) else { throw MQTTClientError.input(WorkbenchLocalization.string("遗嘱的主题或 QoS 无效")) }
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
        guard validTopic(message.topic) else { throw MQTTClientError.input(WorkbenchLocalization.string("发布主题不能为空，也不能包含 + 或 #")) }
        guard message.qos <= 2, (message.qos == 0 ? id == nil : id != nil && id != 0) else {
            throw MQTTClientError.input(WorkbenchLocalization.string("无效的 PUBLISH QoS 或报文标识符"))
        }
        var body = try text(message.topic)
        if let id { body.append(u16(id)) }
        if version == .v5 {
            var props = Data()
            for prop in message.userProperties where !prop.key.isEmpty || !prop.value.isEmpty {
                props.append(0x26)
                props.append(try text(prop.key))
                props.append(try text(prop.value))
            }
            body.append(variable(props.count))
            body.append(props)
        }
        guard message.payload.count <= packetLimit - body.count else { throw MQTTClientError.input(WorkbenchLocalization.string("负载超过本地报文大小限制")) }
        body.append(message.payload)
        return try frame(0x30 | (message.qos << 1) | (message.retain ? 1 : 0), body, limit: limit)
    }

    static func subscription(_ filter: String, qos: UInt8?, id: UInt16, version: MQTTVersion, limit: Int) throws -> Data {
        _ = try filterFeatures(filter, version: version)
        guard id != 0, qos.map({ $0 <= 2 }) ?? true else { throw MQTTClientError.input(WorkbenchLocalization.string("无效的订阅 QoS 或报文标识符")) }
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
            let connackFlags = try cursor.byte(), reason = try cursor.byte()
            let validFlags: Bool = version == .v31 ? (connackFlags == 0) : ((connackFlags & 0xFE) == 0)
            guard validFlags, reason == 0 || (connackFlags & 0x01) == 0 else {
                throw MQTTClientError.malformed(WorkbenchLocalization.string("CONNACK 会话标志无效"))
            }
            var info = MQTTCapabilities()
            info.sessionPresent = (connackFlags & 0x01) != 0
            var ignoredProps: [MQTTUserProperty] = []
            if v5 { info = try properties(&cursor, .connack, info: info, userProperties: &ignoredProps) }
            try cursor.end()
            let valid: [UInt8] = v5 ? [0, 0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8A, 0x8C, 0x90, 0x95, 0x97, 0x99, 0x9A, 0x9B, 0x9C, 0x9D, 0x9F] : [0, 1, 2, 3, 4, 5]
            guard valid.contains(reason) else { throw MQTTClientError.malformed(WorkbenchLocalization.string("CONNACK 原因码无效")) }
            guard reason == 0 else { throw MQTTClientError.reason("CONNACK", reason) }
            return .connack(info)
        case 3:
            let topic = try cursor.text()
            guard validTopic(topic) else { throw MQTTClientError.malformed(WorkbenchLocalization.string("PUBLISH 主题无效")) }
            let qos = (frame.header >> 1) & 3
            let id: UInt16? = qos == 0 ? nil : try cursor.packetID()
            var userProps: [MQTTUserProperty] = []
            if v5 { _ = try properties(&cursor, .publish, userProperties: &userProps) }
            let payload = try cursor.take(cursor.remaining)
            return .publish(
                MQTTMessage(topic: topic, payload: payload, qos: qos, retain: frame.header & 1 != 0, userProperties: userProps),
                id: id,
                duplicate: frame.header & 8 != 0
            )
        case 4...7:
            let id = try cursor.packetID()
            var reason: UInt8 = 0
            var ignoredProps: [MQTTUserProperty] = []
            if v5 && cursor.remaining > 0 {
                reason = try cursor.byte()
                if cursor.remaining > 0 { _ = try properties(&cursor, .ack, userProperties: &ignoredProps) }
            }
            try cursor.end()
            let valid: [UInt8] = frame.type <= 5 ? [0, 0x10, 0x80, 0x83, 0x87, 0x90, 0x91, 0x97, 0x99] : [0, 0x92]
            guard valid.contains(reason) else { throw MQTTClientError.malformed(WorkbenchLocalization.string("发布确认原因码无效")) }
            return .ack(type: frame.type, id: id, reason: reason)
        case 9, 11:
            let id = try cursor.packetID()
            var ignoredProps: [MQTTUserProperty] = []
            if v5 { _ = try properties(&cursor, .ack, userProperties: &ignoredProps) }
            let reason: UInt8 = frame.type == 11 && !v5 ? 0 : try cursor.byte()
            try cursor.end() // Exactly one filter per request.
            let valid: [UInt8] = frame.type == 9
                ? (v5 ? [0, 1, 2, 0x80, 0x83, 0x87, 0x8F, 0x91, 0x97, 0x9E, 0xA1, 0xA2] : [0, 1, 2, 0x80])
                : [0, 0x11, 0x80, 0x83, 0x87, 0x8F, 0x91]
            guard valid.contains(reason) else { throw MQTTClientError.malformed(WorkbenchLocalization.string("订阅确认原因码无效")) }
            return .ack(type: frame.type, id: id, reason: reason)
        case 13:
            try cursor.end()
            return .pingresp
        case 14 where v5:
            let reason: UInt8 = cursor.remaining == 0 ? 0 : try cursor.byte()
            var ignoredProps: [MQTTUserProperty] = []
            if cursor.remaining > 0 { _ = try properties(&cursor, .disconnect, userProperties: &ignoredProps) }
            try cursor.end()
            let valid: [UInt8] = [0, 0x80, 0x81, 0x82, 0x83, 0x87, 0x89, 0x8B, 0x8D, 0x8E, 0x8F, 0x90, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9A, 0x9B, 0x9C, 0x9D, 0x9E, 0x9F, 0xA0, 0xA1, 0xA2]
            guard valid.contains(reason) else { throw MQTTClientError.malformed(WorkbenchLocalization.string("DISCONNECT 原因码无效")) }
            return .disconnect(reason)
        case 15 where v5:
            throw MQTTClientError.unsupported(WorkbenchLocalization.string("不支持 MQTT 5 增强认证（AUTH）"))
        default:
            throw MQTTClientError.malformed(WorkbenchLocalization.string("当前连接不接受报文类型 \(frame.type)"))
        }
    }

    private enum PropertyContext { case connack, publish, ack, disconnect }

    /// Parse known properties by both type and packet context; unknown properties
    /// cannot safely be skipped (the identifier does not encode the value type).
    private static func properties(_ input: inout MQTTCursor, _ context: PropertyContext,
                                   info initial: MQTTCapabilities = MQTTCapabilities(),
                                   userProperties: inout [MQTTUserProperty]) throws -> MQTTCapabilities {
        let length = try input.variable()
        var cursor = MQTTCursor(try input.take(length))
        var info = initial
        var seen = Set<Int>()
        func invalid() -> MQTTClientError { .malformed(WorkbenchLocalization.string("MQTT 5 属性值或出现次数无效")) }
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
                throw MQTTClientError.unsupported(WorkbenchLocalization.string("不支持 MQTT 5 增强认证（AUTH）"))
            case (.connack, 0x21): guard try cursor.u16() > 0 else { throw invalid() }
            case (.connack, 0x22): _ = try cursor.u16() // We never send aliases.
            case (.publish, 0x23): throw MQTTClientError.malformed(WorkbenchLocalization.string("未协商主题别名"))
            case (.connack, 0x24):
                info.maxQoS = try cursor.byte()
                guard info.maxQoS < 2 else { throw invalid() }
            case (.connack, 0x25), (.connack, 0x28), (.connack, 0x29), (.connack, 0x2A):
                let value = try cursor.byte()
                guard value <= 1 else { throw invalid() }
                if id == 0x25 { info.retain = value == 1 }
                if id == 0x28 { info.wildcard = value == 1 }
                if id == 0x2A { info.shared = value == 1 }
            case (_, 0x26):
                let propKey = try cursor.text()
                let propVal = try cursor.text()
                if userProperties.count < 128 {
                    userProperties.append(MQTTUserProperty(key: propKey, value: propVal))
                }
            case (.connack, 0x27):
                let size = try cursor.u32()
                guard size > 0 else { throw invalid() }
                info.maxPacketSize = min(packetLimit, Int(size))
            default: throw MQTTClientError.malformed(WorkbenchLocalization.string("属性 0x\(String(id, radix: 16)) 不适用于此报文"))
            }
        }
        return info
    }
}

enum MQTTPayloadEncoding: String, CaseIterable, Identifiable {
    case utf8 = "UTF-8", hex = "Hex", base64 = "Base64"

    var title: LocalizedStringResource {
        switch self {
        case .utf8: "UTF-8"
        case .hex: "Hex"
        case .base64: "Base64"
        }
    }
    var id: Self { self }

    func decode(_ text: String) throws -> Data {
        guard text.utf8.count <= 4 * MQTTWire.packetLimit else { throw MQTTClientError.input(WorkbenchLocalization.string("负载输入过大")) }
        let result: Data
        switch self {
        case .utf8: result = Data(text.utf8)
        case .base64:
            guard let decoded = Data(base64Encoded: text), decoded.base64EncodedString() == text else {
                throw MQTTClientError.input(WorkbenchLocalization.string("请输入带标准填充且不含空白的 Base64"))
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
                default: throw MQTTClientError.input(WorkbenchLocalization.string("Hex 只能包含十六进制字符和空白"))
                }
                if let hi = high {
                    data.append((hi << 4) | nibble)
                    high = nil
                    guard data.count <= MQTTWire.packetLimit else { throw MQTTClientError.input(WorkbenchLocalization.string("负载超过 1 MiB")) }
                } else { high = nibble }
            }
            guard high == nil else { throw MQTTClientError.input(WorkbenchLocalization.string("Hex 需要成对的十六进制字符")) }
            result = data
        }
        guard result.count <= MQTTWire.packetLimit else { throw MQTTClientError.input(WorkbenchLocalization.string("负载超过 1 MiB")) }
        return result
    }
}

struct MQTTQoS2Inbox {
    private var messages: [UInt16: MQTTMessage] = [:]
    private var bytes = 0

    @discardableResult
    mutating func store(_ message: MQTTMessage, id: UInt16, duplicate: Bool) throws -> Bool {
        if messages[id] != nil {
            guard duplicate else { throw MQTTClientError.malformed(WorkbenchLocalization.string("QoS 2 报文标识符仍在使用")) }
            return false
        }
        let size = message.topic.utf8.count + message.payload.count
        guard messages.count < Int(MQTTWire.receiveMaximum), bytes + size <= 4 * MQTTWire.packetLimit else {
            throw MQTTClientError.unsupported(WorkbenchLocalization.string("待确认的 QoS 2 消息超过本地接收限制"))
        }
        // Keep only the payload, not the packet storage (which may contain a
        // large property section not counted against the inbox's byte budget).
        let ownedPayload = message.payload.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in Data(raw) }
        messages[id] = MQTTMessage(topic: message.topic, payload: ownedPayload, qos: message.qos, retain: message.retain, userProperties: message.userProperties)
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
        guard type == awaiting else { throw MQTTClientError.malformed(WorkbenchLocalization.string("确认报文与当前操作不符")) }
        if type == 5, reason < 0x80 {
            pubrecReason = reason
            awaiting = 7
            return .release
        }
        if type == 9, case .subscribe(_, let requested) = kind, reason < 0x80, reason > requested {
            throw MQTTClientError.malformed(WorkbenchLocalization.string("SUBACK 授予的 QoS 高于请求值"))
        }
        return .finish(type == 7 && reason == 0 ? pubrecReason : reason)
    }
}

/// Ordered writes and graceful disconnect for a single MQTT transport.
@MainActor
final class MQTTTransport {
    let channel: ServiceChannel
    private var tail: Task<Void, Error>?
    private(set) var closed = false

    init(_ profile: ServiceProfile) {
        channel = ServiceChannel(host: profile.effectiveConnectHost, port: profile.effectiveConnectPort,
                                 transport: profile.transport, webSocketPath: profile.webSocketPath,
                                 caPEM: profile.caPEM, tlsServerName: profile.effectiveTLSServerName)
    }

    deinit { channel.cancel() }

    // Actors are reentrant across awaits. Serialize control replies, user operations, and DISCONNECT.
    func enqueueWrite(_ write: @escaping @MainActor () async throws -> Void) -> Task<Void, Error> {
        let preceding = tail
        let task = Task {
            if let preceding { try await preceding.value }
            try await write()
        }
        tail = task
        return task
    }

    func close() {
        closed = true
        channel.cancel()
    }

    func disconnect() -> Task<Void, Never> {
        // Cancelling the reader would close the socket before DISCONNECT.
        // Resolve completion on flush or after two seconds, whichever comes first.
        let preceding = tail
        let (completion, signal) = AsyncStream<Void>.makeStream()
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            close()
            signal.finish()
        }
        Task {
            defer { close(); timeout.cancel(); signal.finish() }
            if let preceding { try? await preceding.value }
            guard !closed else { return }
            try? await channel.send(MQTTWire.disconnect)
        }
        return Task { for await _ in completion {} }
    }
}
