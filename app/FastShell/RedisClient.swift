import Foundation

// Redis standalone, RESP2 only. There is one request and one reply in flight, with no retry.
enum RedisLimits {
    static let frame = 1_048_576
    static let bulk = 262_144
    static let line = 4_096
    static let nodes = 4_096
    static let depth = 12
    static let request = 262_144
    static let argument = 65_536
    static let page = 32
    static let stringPreview = 8_192
}

enum RedisFailure: LocalizedError, Equatable {
    case malformed, limit, timeout, disconnected, busy, shape, auth, selection, database, topology, transport
    case invalidInput(String), server(String), changed, exists

    var errorDescription: String? {
        switch self {
        case .malformed: WorkbenchLocalization.string("Redis 返回了无效的 RESP2 响应，连接已关闭。")
        case .limit: WorkbenchLocalization.string("Redis 请求或响应超过大小限制。若响应过大，需重新连接。")
        case .timeout: WorkbenchLocalization.string("等待 Redis 响应超时。连接已关闭。")
        case .disconnected: WorkbenchLocalization.string("Redis 连接不可用。请检查连接设置后重连。")
        case .busy: WorkbenchLocalization.string("正在等待上一条 Redis 请求完成。")
        case .shape: WorkbenchLocalization.string("Redis 响应与所请求的操作不匹配。")
        case .auth: WorkbenchLocalization.string("Redis 认证失败。请检查 ACL 用户名和密码。")
        case .selection: WorkbenchLocalization.string("无法选择此 Redis 数据库。请检查编号与 SELECT 权限。")
        case .database: WorkbenchLocalization.string("Redis 数据库编号必须是 0 到 65535 之间的整数。")
        case .topology: WorkbenchLocalization.string("仅支持独立 Redis；不会跟随 Cluster 重定向或发现 Sentinel 主节点。")
        case .transport: WorkbenchLocalization.string("Redis 仅支持 TCP 和 TLS。")

        case .invalidInput(let reason): reason
        case .server(let code): WorkbenchLocalization.string("Redis 拒绝了操作（\(code)）。请检查权限、版本或键状态。")
        case .changed: WorkbenchLocalization.string("目标键的状态已变化。请重新读取后再操作；没有重试。")
        case .exists: WorkbenchLocalization.string("目标键已存在，不会覆盖。")
        }
    }
}

indirect enum RedisReply: Equatable, Sendable {
    case simple(Data), error(Data), integer(Int64), bulk(Data?), array([RedisReply]?)

    var integer: Int64? { if case .integer(let value) = self { return value }; return nil }
    var bytes: Data? { if case .bulk(let bytes) = self { return bytes }; return nil }
    var elements: [RedisReply]? { if case .array(let elements) = self { return elements }; return nil }
    func isSimple(_ value: String) -> Bool { self == .simple(Data(value.utf8)) }
}

/// Consumes each wire byte once, including when a read splits a header or CRLF. Never
/// preallocates based on an unchecked length or recurses down an unbounded array.
struct RedisRESPDecoder {
    private enum Phase { case prefix, line, lineLF, bulk, bulkCR, bulkLF }
    private struct Group { var remaining: Int; var items: [RedisReply] = [] }
    private var phase = Phase.prefix
    private var kind: UInt8 = 0
    private var line: [UInt8] = []
    private var bulk = Data()
    private var bulkRemaining = 0
    private var groups: [Group] = []
    private var bytes = 0
    private var nodes = 0
    private var root: RedisReply?

    mutating func feed(_ chunk: Data) throws -> RedisReply? {
        guard chunk.count <= RedisLimits.frame - bytes else { throw RedisFailure.limit }
        bytes += chunk.count
        var index = chunk.startIndex
        while index < chunk.endIndex {
            guard root == nil else { throw RedisFailure.malformed } // Never pipeline or accept push replies.
            if phase == .bulk {
                let take = min(bulkRemaining, chunk.endIndex - index)
                let end = index + take
                bulk.append(contentsOf: chunk[index..<end])
                index = end
                bulkRemaining -= take
                if bulkRemaining == 0 { phase = .bulkCR }
                continue
            }
            let byte = chunk[index]
            index += 1
            switch phase {
            case .prefix:
                guard [43, 45, 58, 36, 42].contains(byte) else { throw RedisFailure.malformed }
                guard nodes < RedisLimits.nodes else { throw RedisFailure.limit }
                nodes += 1
                kind = byte
                phase = .line
            case .line:
                if byte == 13 { phase = .lineLF }
                else {
                    guard byte != 10 else { throw RedisFailure.malformed }
                    guard line.count < RedisLimits.line else { throw RedisFailure.limit }
                    line.append(byte)
                }
            case .lineLF:
                guard byte == 10 else { throw RedisFailure.malformed }
                try finishLine()
                line.removeAll(keepingCapacity: true)
            case .bulkCR:
                guard byte == 13 else { throw RedisFailure.malformed }
                phase = .bulkLF
            case .bulkLF:
                guard byte == 10 else { throw RedisFailure.malformed }
                emit(.bulk(bulk))
                bulk = Data()
            case .bulk: break // Consumed by the slice above.
            }
        }
        return root
    }

    private mutating func finishLine() throws {
        switch kind {
        case 43: emit(.simple(Data(line)))
        case 45: emit(.error(Data(line)))
        case 58: emit(.integer(try parseNumber()))
        case 36:
            let count = try parseNumber()
            if count == -1 { emit(.bulk(nil)); return }
            guard count >= 0 else { throw RedisFailure.malformed }
            guard count <= RedisLimits.bulk else { throw RedisFailure.limit }
            bulkRemaining = Int(count)
            phase = count == 0 ? .bulkCR : .bulk
        case 42:
            let count = try parseNumber()
            if count == -1 { emit(.array(nil)); return }
            if count == 0 { emit(.array([])); return }
            guard count > 0 else { throw RedisFailure.malformed }
            guard groups.count < RedisLimits.depth, count <= RedisLimits.nodes - nodes else {
                throw RedisFailure.limit
            }
            groups.append(.init(remaining: Int(count)))
            phase = .prefix
        default: throw RedisFailure.malformed
        }
    }

    private func parseNumber() throws -> Int64 {
        let digits = line.first == 45 ? line.dropFirst() : line[...]
        guard !digits.isEmpty, digits.allSatisfy({ (48...57).contains($0) }),
              let value = Int64(String(decoding: line, as: UTF8.self)) else { throw RedisFailure.malformed }
        return value
    }

    private mutating func emit(_ reply: RedisReply) {
        var value = reply
        phase = .prefix
        while let last = groups.indices.last {
            groups[last].items.append(value)
            groups[last].remaining -= 1
            guard groups[last].remaining == 0 else { return }
            value = .array(groups.removeLast().items)
        }
        root = value
    }

    static func request(_ arguments: [Data]) throws -> Data {
        guard !arguments.isEmpty, arguments.count <= 16 else { throw RedisFailure.limit }
        var request = Data("*\(arguments.count)\r\n".utf8)
        for argument in arguments {
            guard argument.count <= RedisLimits.argument else { throw RedisFailure.limit }
            let header = Data("$\(argument.count)\r\n".utf8)
            guard header.count + argument.count + 2 <= RedisLimits.request - request.count else {
                throw RedisFailure.limit
            }
            request.append(header)
            request.append(argument)
            request.append(contentsOf: [13, 10])
        }
        return request
    }
}

enum RedisKeyType: String, CaseIterable, Identifiable, Sendable {
    case string, hash, list, set, zset, stream
    var id: Self { self }
}

struct RedisScanPage: Equatable, Sendable {
    let cursor: UInt64
    let keys: [Data]
}

struct RedisEntry: Equatable, Sendable {
    let field: Data?
    let value: Data
    let score: String?
    let index: UInt64?
    let streamID: String?
    let streamFields: [RedisEntry]

    init(_ value: Data = Data(), field: Data? = nil, score: String? = nil, index: UInt64? = nil,
         streamID: String? = nil, streamFields: [RedisEntry] = []) {
        self.value = value
        self.field = field
        self.score = score
        self.index = index
        self.streamID = streamID
        self.streamFields = streamFields
    }
}

struct RedisInspection: Equatable, Sendable {
    let type: String
    let ttl: Int64 // PTTL: -1 persistent, -2 missing, otherwise milliseconds.
    let size: Int64?
    let entries: [RedisEntry]
    let next: UInt64?
    let nextStreamID: String?

    init(type: String, ttl: Int64, size: Int64?, entries: [RedisEntry], next: UInt64?, nextStreamID: String? = nil) {
        self.type = type
        self.ttl = ttl
        self.size = size
        self.entries = entries
        self.next = next
        self.nextStreamID = nextStreamID
    }
}

enum RedisMutation: Equatable, Sendable {
    enum Entry: Equatable, Sendable {
        case string(Data), hash(field: Data, value: Data), list(Data), set(Data), zset(member: Data, score: String)
        case stream(field: Data, value: Data)

        var type: RedisKeyType {
            switch self {
            case .string: .string; case .hash: .hash; case .list: .list; case .set: .set; case .zset: .zset; case .stream: .stream
            }
        }

        func command(key: Data, create: Bool) throws -> [Data] {
            switch self {
            case .string(let value): redisArgs("SET") + [key, value] + (create ? redisArgs("NX") : redisArgs("XX", "KEEPTTL"))
            case .hash(let field, let value): redisArgs("HSET") + [key, field, value]
            case .list(let value): redisArgs("RPUSH") + [key, value]
            case .set(let member): redisArgs("SADD") + [key, member]
            case .zset(let member, let score): try redisArgs("ZADD") + [key] + redisArgs(redisScore(score)) + [member]
            case .stream(let field, let value): redisArgs("XADD") + [key] + redisArgs("*") + [field, value]
            }
        }
    }

    case create(Data, Entry), put(Data, Entry), listReplace(Data, UInt64, expected: Data, replacement: Data)
    case removeHashField(Data, Data), popListEnd(Data), removeSetMember(Data, Data), removeZSetMember(Data, Data)
    case removeStreamEntry(Data, String)
    // The expected type is captured from the displayed inspection for key-wide operations.
    case delete(Data, String), rename(Data, String, Data), expire(Data, String, Int64?)

    struct Plan {
        let key: Data
        let type: String
        let command: [Data]
    }

    func plan() throws -> Plan {
        switch self {
        case .create(let key, let entry): .init(key: key, type: "none", command: try entry.command(key: key, create: true))
        case .put(let key, let entry): .init(key: key, type: entry.type.rawValue, command: try entry.command(key: key, create: false))
        case .listReplace(let key, let index, _, let value): .init(key: key, type: "list", command: redisArgs("LSET") + [key] + redisArgs(String(index)) + [value])
        case .removeHashField(let key, let field): .init(key: key, type: "hash", command: redisArgs("HDEL") + [key, field])
        case .popListEnd(let key): .init(key: key, type: "list", command: redisArgs("LTRIM") + [key] + redisArgs("0", "-2"))
        case .removeSetMember(let key, let member): .init(key: key, type: "set", command: redisArgs("SREM") + [key, member])
        case .removeZSetMember(let key, let member): .init(key: key, type: "zset", command: redisArgs("ZREM") + [key, member])
        case .removeStreamEntry(let key, let id): try Self.streamRemoval(key: key, id: id)
        case .delete(let key, let type): .init(key: key, type: type, command: redisArgs("UNLINK") + [key])
        case .rename(let key, let type, let destination): .init(key: key, type: type, command: redisArgs("RENAMENX") + [key, destination])
        case .expire(let key, let type, let seconds):
            try Self.expiration(key: key, type: type, seconds: seconds)
        }
    }

    private static func streamRemoval(key: Data, id: String) throws -> Plan {
        guard redisStreamID(Data(id.utf8)) != nil else { throw RedisFailure.invalidInput(WorkbenchLocalization.string("无效的 Stream 条目 ID。")) }
        return .init(key: key, type: "stream", command: redisArgs("XDEL") + [key] + redisArgs(id))
    }

    private static func expiration(key: Data, type: String, seconds: Int64?) throws -> Plan {
        if let seconds {
            guard (1...31_536_000).contains(seconds) else { throw RedisFailure.invalidInput(WorkbenchLocalization.string("有效期须为 1 至 31,536,000 秒。")) }
            return .init(key: key, type: type, command: redisArgs("EXPIRE") + [key] + redisArgs(String(seconds)))
        }
        return .init(key: key, type: type, command: redisArgs("PERSIST") + [key])
    }
}

func redisArgs(_ strings: String...) -> [Data] { strings.map { Data($0.utf8) } }

private func redisScore(_ input: String) throws -> String {
    guard input.utf8.count <= 64, let score = Double(input), score.isFinite else {
        throw RedisFailure.invalidInput(WorkbenchLocalization.string("分数须为有限数字。"))
    }
    return String(score)
}

private func redisStreamID(_ bytes: Data) -> String? {
    guard bytes.count <= 41, bytes.allSatisfy({ $0 == 45 || (48...57).contains($0) }) else { return nil }
    let id = String(decoding: bytes, as: UTF8.self)
    let parts = id.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && UInt64($0) != nil }) else { return nil }
    return id
}

struct RedisOverview: Sendable {
    var server: [String: String] = [:]
    var memory: [String: String] = [:]
    var status: [String: String] = [:]
    var keyCounts: [Int: Int64]?
    var databaseCount: Int?
    var countedDatabase: Int?
    var activeKeyCount: Int64?
    var updated = Date()

    static func fields(_ reply: RedisReply?) -> [String: String]? {
        guard let bytes = reply?.bytes else { return nil }
        var fields: [String: String] = [:]
        for line in String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline) {
            guard !line.hasPrefix("#"), let colon = line.firstIndex(of: ":") else { continue }
            fields[String(line[..<colon])] = String(line[line.index(after: colon)...])
        }
        return fields
    }

    static func databases(_ fields: [String: String]) -> [Int: Int64] {
        var counts: [Int: Int64] = [:]
        for (key, stats) in fields where key.hasPrefix("db") {
            guard let id = Int(key.dropFirst(2)), (0...65_535).contains(id),
                  let count = stats.split(separator: ",").first(where: { $0.hasPrefix("keys=") }),
                  let value = Int64(count.dropFirst(5)), value >= 0 else { continue }
            counts[id] = value
        }
        return counts
    }
}

/// Single non-blocking data command, using the same DB and limits as key browsing.
/// Connection-mode, administrative, script and module commands are not sent.
struct RedisConsoleCommand: Sendable {
    private static let reads: Set<String> = [
        "PING", "ECHO", "INFO", "DBSIZE", "TIME", "SCAN", "TYPE", "EXISTS", "TTL", "PTTL",
        "GET", "GETRANGE", "STRLEN", "MGET", "GETBIT", "BITCOUNT", "BITPOS",
        "HGET", "HEXISTS", "HMGET", "HLEN", "HSCAN", "HKEYS", "HVALS", "HGETALL", "HSTRLEN",
        "LLEN", "LINDEX", "LRANGE", "LPOS", "SCARD", "SISMEMBER", "SMISMEMBER", "SSCAN",
        "SMEMBERS", "SRANDMEMBER", "ZCARD", "ZCOUNT", "ZLEXCOUNT", "ZSCORE", "ZMSCORE",
        "ZRANK", "ZREVRANK", "ZRANGE", "ZREVRANGE", "ZRANGEBYSCORE", "ZSCAN",
        "XLEN", "XRANGE", "XREVRANGE", "PFCOUNT"
    ]
    private static let writes: Set<String> = [
        "SET", "SETNX", "SETEX", "PSETEX", "GETSET", "GETDEL", "GETEX", "MSET", "MSETNX",
        "APPEND", "SETRANGE", "INCR", "INCRBY", "INCRBYFLOAT", "DECR", "DECRBY", "DEL", "UNLINK",
        "EXPIRE", "PEXPIRE", "EXPIREAT", "PEXPIREAT", "PERSIST", "RENAME", "RENAMENX",
        "HSET", "HSETNX", "HDEL", "HINCRBY", "HINCRBYFLOAT", "LPUSH", "RPUSH", "LPUSHX", "RPUSHX",
        "LPOP", "RPOP", "LSET", "LTRIM", "LREM", "LINSERT", "LMOVE", "SADD", "SREM", "SPOP", "SMOVE",
        "ZADD", "ZINCRBY", "ZREM", "ZREMRANGEBYRANK", "ZREMRANGEBYSCORE", "ZPOPMIN", "ZPOPMAX",
        "XADD", "XDEL", "XTRIM", "PFADD"
    ]

    let arguments: [Data]
    let writesData: Bool
    let source: String

    init(_ input: String) throws {
        guard input.utf8.count <= 8_192 else { throw RedisFailure.limit }
        guard !input.utf8.contains(where: { ($0 < 32 && $0 != 9) || $0 == 127 }) else {
            throw RedisFailure.invalidInput(WorkbenchLocalization.string("一次只能发送一行命令。参数里的换行请写成 \\n。"))
        }
        let line = input.trimmingCharacters(in: .whitespaces)
        let tokens: [String]
        if line.hasPrefix("[") {
            guard let parsed = try? JSONDecoder().decode([String].self, from: Data(line.utf8)) else {
                throw RedisFailure.invalidInput(WorkbenchLocalization.string("命令数组只能包含 JSON 字符串。"))
            }
            tokens = parsed
        } else {
            tokens = try Self.inlineArguments(line)
        }
        guard let first = tokens.first, !first.isEmpty else { throw RedisFailure.invalidInput(WorkbenchLocalization.string("请输入 Redis 命令。")) }
        guard tokens.count <= 128 else { throw RedisFailure.limit }
        guard first.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) }) else {
            throw RedisFailure.invalidInput(WorkbenchLocalization.string("请输入有效的 Redis 命令名称。"))
        }
        let name = first.uppercased()
        writesData = Self.writes.contains(name)
        guard writesData || Self.reads.contains(name) else {
            throw RedisFailure.invalidInput(WorkbenchLocalization.string("不支持此命令。控制台仅运行单条数据命令和只读诊断；请在工作台切换数据库。"))
        }
        arguments = [Data(name.utf8)] + tokens.dropFirst().map { Data($0.utf8) }
        source = line
    }

    private static func inlineArguments(_ line: String) throws -> [String] {
        let bytes = Array(line.utf8)
        var tokens: [String] = [], i = 0
        func separator(_ byte: UInt8) -> Bool { byte == 32 || byte == 9 }
        let badQuote = RedisFailure.invalidInput(WorkbenchLocalization.string("含空格或转义的参数请使用双引号（JSON 字符串格式）。"))
        while i < bytes.count {
            if separator(bytes[i]) { i += 1; continue }
            guard tokens.count < 128 else { throw RedisFailure.limit }
            let start = i
            if bytes[i] == 34 {
                i += 1
                while i < bytes.count && bytes[i] != 34 {
                    i += bytes[i] == 92 ? 2 : 1
                }
                guard i < bytes.count else { throw badQuote }
                i += 1
                guard i == bytes.count || separator(bytes[i]),
                      let token = try? JSONDecoder().decode(String.self, from: Data(bytes[start..<i])) else { throw badQuote }
                tokens.append(token)
            } else {
                while i < bytes.count && !separator(bytes[i]) {
                    guard bytes[i] != 34, bytes[i] != 39, bytes[i] != 92 else { throw badQuote }
                    i += 1
                }
                tokens.append(String(decoding: bytes[start..<i], as: UTF8.self))
            }
        }
        return tokens
    }
}

actor RedisClient {
    nonisolated private let channel: ServiceChannel
    private let transport: ServiceTransport
    private var connected = false
    private var inFlight = false
    private var closed = false
    private var database = 0

    init(_ profile: ServiceProfile) {
        transport = profile.transport
        channel = ServiceChannel(host: profile.host, port: profile.port, transport: profile.transport,
                                 webSocketPath: profile.webSocketPath, caPEM: profile.caPEM)
    }

    nonisolated func cancel() { channel.cancel() }
    deinit { channel.cancel() }
    var isConnected: Bool { connected && !closed }

    func open(user: String, password: String?) async throws {
        guard !inFlight, !closed, !connected else { throw RedisFailure.busy }
        guard transport == .tcp || transport == .tls else { throw RedisFailure.transport }
        inFlight = true
        defer { inFlight = false }
        do {
            try await withTaskCancellationHandler {
                do { try await channel.connect() }
                catch is CancellationError { throw CancellationError() }
                catch { throw RedisFailure.disconnected }
                if let password {
                    var args = redisArgs("AUTH")
                    if !user.isEmpty { args += redisArgs(user) }
                    args += redisArgs(password)
                    do { try await expect("OK", args) }
                    catch let failure as RedisFailure {
                        if case .server = failure { throw RedisFailure.auth }
                        throw failure
                    }
                } else if !user.isEmpty {
                    throw RedisFailure.auth
                }
                let topology: RedisReply
                do { topology = try await exchange(redisArgs("INFO", "cluster")) }
                catch RedisFailure.server("NOAUTH") { throw RedisFailure.auth }
                guard let info = topology.bytes,
                      String(decoding: info, as: UTF8.self).split(whereSeparator: \.isNewline).contains("cluster_enabled:0") else {
                    throw RedisFailure.topology
                }
                try await expect("PONG", redisArgs("PING"))
                try Task.checkCancellation()
                connected = true
            } onCancel: { channel.cancel() }
        } catch {
            close()
            throw error
        }
    }

    func selectDatabase(_ id: Int) async throws {
        guard (0...65_535).contains(id) else { throw RedisFailure.database }
        try await operation {
            do {
                try await expect("OK", redisArgs("SELECT", String(id)))
                database = id
            } catch RedisFailure.shape {
                // A malformed acknowledgement does not tell us which DB is actually active.
                close()
                throw RedisFailure.shape
            } catch RedisFailure.server {
                throw RedisFailure.selection
            }
        }
    }

    func overview() async throws -> RedisOverview {
        try await operation {
            var result = RedisOverview()
            result.server = RedisOverview.fields(try await optionalReply(redisArgs("INFO", "server"))) ?? [:]
            result.memory = RedisOverview.fields(try await optionalReply(redisArgs("INFO", "memory"))) ?? [:]
            let stats = RedisOverview.fields(try await optionalReply(redisArgs("INFO", "stats"))) ?? [:]
            let clients = RedisOverview.fields(try await optionalReply(redisArgs("INFO", "clients"))) ?? [:]
            result.status = stats.merging(clients) { _, new in new }
            result.keyCounts = RedisOverview.fields(try await optionalReply(redisArgs("INFO", "keyspace"))).map(RedisOverview.databases)
            if let config = try await optionalReply(redisArgs("CONFIG", "GET", "databases"))?.elements,
               config.count == 2, config[0].bytes == Data("databases".utf8), let raw = config[1].bytes,
               let count = Int(String(decoding: raw, as: UTF8.self)), (1...65_536).contains(count) {
                result.databaseCount = count
            }
            if result.keyCounts == nil, let count = try await optionalReply(redisArgs("DBSIZE"))?.integer, count >= 0 {
                result.countedDatabase = database
                result.activeKeyCount = count
            }
            result.updated = Date()
            return result
        }
    }

    func run(_ command: RedisConsoleCommand) async throws -> RedisReply {
        try await operation { try await exchange(command.arguments) }
    }

    func scan(cursor: UInt64, pattern: Data?) async throws -> RedisScanPage {
        try await operation {
            var args = redisArgs("SCAN", String(cursor), "COUNT", String(RedisLimits.page))
            if let pattern { args += redisArgs("MATCH") + [pattern] }
            let (next, values) = try cursorReply(await exchange(args))
            var seen = Set<Data>()
            let keys = try values.map { reply in
                guard let bytes = reply.bytes else { throw RedisFailure.shape }
                return bytes
            }.filter { seen.insert($0).inserted }
            return .init(cursor: next, keys: keys)
        }
    }

    func inspect(_ key: Data, position: UInt64 = 0, afterStreamID: String? = nil, expectedType: String? = nil) async throws -> RedisInspection {
        try await operation {
            let type = try await keyType(key)
            if let expectedType, type != expectedType { throw RedisFailure.changed }
            guard let ttl = try await exchange(redisArgs("PTTL") + [key]).integer, ttl >= -2 else { throw RedisFailure.shape }
            guard type != "none", ttl != -2 else { return .init(type: "none", ttl: -2, size: nil, entries: [], next: nil) }
            switch RedisKeyType(rawValue: type) {
            case .string:
                let size = try await length("STRLEN", key)
                guard position <= UInt64(size) else { throw RedisFailure.changed }
                let end = position + UInt64(RedisLimits.stringPreview - 1)
                let reply = try await exchange(redisArgs("GETRANGE") + [key] + redisArgs(String(position), String(end)))
                guard let value = reply.bytes, value.count <= RedisLimits.stringPreview else { throw RedisFailure.shape }
                return .init(type: type, ttl: ttl, size: size, entries: [.init(value, index: position)],
                             next: end + 1 < UInt64(size) ? end + 1 : nil)
            case .hash, .set:
                let hash = type == "hash"
                let size = try await length(hash ? "HLEN" : "SCARD", key)
                let (next, values) = try cursorReply(await exchange(redisArgs(hash ? "HSCAN" : "SSCAN") + [key] + redisArgs(String(position), "COUNT", String(RedisLimits.page))))
                let entries = try hash ? pairs(values, score: false) : values.map {
                    guard let value = $0.bytes else { throw RedisFailure.shape }
                    return RedisEntry(value)
                }
                return .init(type: type, ttl: ttl, size: size, entries: entries, next: next == 0 ? nil : next)
            case .list, .zset:
                let list = type == "list"
                let size = try await length(list ? "LLEN" : "ZCARD", key)
                guard position < UInt64(size) else { return .init(type: type, ttl: ttl, size: size, entries: [], next: nil) }
                let end = min(UInt64(size - 1), position + UInt64(RedisLimits.page - 1))
                var args = redisArgs(list ? "LRANGE" : "ZRANGE") + [key] + redisArgs(String(position), String(end))
                if !list { args += redisArgs("WITHSCORES") }
                guard let values = try await exchange(args).elements else { throw RedisFailure.shape }
                let entries = try list ? values.enumerated().map { offset, item in
                    guard let value = item.bytes else { throw RedisFailure.shape }
                    return RedisEntry(value, index: position + UInt64(offset))
                } : pairs(values, score: true)
                guard entries.count <= RedisLimits.page else { throw RedisFailure.shape }
                return .init(type: type, ttl: ttl, size: size, entries: entries, next: end + 1 < UInt64(size) ? end + 1 : nil)
            case .stream:
                let size = try await length("XLEN", key)
                let start: String
                if let afterStreamID {
                    guard redisStreamID(Data(afterStreamID.utf8)) != nil else { throw RedisFailure.shape }
                    start = "(\(afterStreamID)"
                } else { start = "-" }
                let response = try await exchange(redisArgs("XRANGE") + [key] + redisArgs(start, "+", "COUNT", String(RedisLimits.page)))
                guard let values = response.elements, values.count <= RedisLimits.page else { throw RedisFailure.shape }
                let entries = try values.map { row in
                    guard let row = row.elements, row.count == 2, let idBytes = row[0].bytes,
                          let id = redisStreamID(idBytes), let fields = row[1].elements, !fields.isEmpty else {
                        throw RedisFailure.shape
                    }
                    return RedisEntry(streamID: id, streamFields: try pairs(fields, score: false))
                }
                return .init(type: type, ttl: ttl, size: size, entries: entries, next: nil,
                             nextStreamID: entries.count == RedisLimits.page ? entries.last?.streamID : nil)
            case nil:
                return .init(type: type, ttl: ttl, size: nil, entries: [], next: nil)
            }
        }
    }

    /// Watch/type/mutate the single selected key. Redis aborts EXEC on concurrent
    /// modification after WATCH. No retry, no scripts, and no overwrite on rename.
    func mutate(_ mutation: RedisMutation) async throws -> RedisReply {
        let plan = try mutation.plan()
        let encoded = try RedisRESPDecoder.request(plan.command) // Validate before WATCH/MULTI.
        return try await operation {
            do { try await expect("OK", redisArgs("WATCH") + [plan.key]) }
            catch RedisFailure.shape { close(); throw RedisFailure.shape }
            let reply: RedisReply
            do {
                let type = try await keyType(plan.key)
                if type != plan.type {
                    try await expect("OK", redisArgs("UNWATCH"))
                    throw plan.type == "none" ? RedisFailure.exists : RedisFailure.changed
                }
                if case .listReplace(let key, let index, let expected, _) = mutation {
                    let current = try await exchange(redisArgs("LINDEX") + [key] + redisArgs(String(index)))
                    guard current.bytes == expected else {
                        try await expect("OK", redisArgs("UNWATCH"))
                        throw RedisFailure.changed
                    }
                }
                try await expect("OK", redisArgs("MULTI"))
                let queued = try await exchange(encoded: encoded)
                guard queued.isSimple("QUEUED") else { throw RedisFailure.shape }
                reply = try await exchange(redisArgs("EXEC"))
            } catch RedisFailure.changed { throw RedisFailure.changed }
              catch RedisFailure.exists { throw RedisFailure.exists }
              catch {
                // Do not send another command on a potentially watched/transactional socket.
                close()
                throw error
            }
            if reply == .array(nil) { throw RedisFailure.changed }
            guard let elements = reply.elements, elements.count == 1, let result = elements.first else {
                close()
                throw RedisFailure.shape
            }
            try checkServer(result)
            if case .rename = mutation, result.integer == 0 { throw RedisFailure.exists }
            return result
        }
    }

    private func operation<T>(_ perform: () async throws -> T) async throws -> T {
        guard isConnected else { throw RedisFailure.disconnected }
        guard !inFlight else { throw RedisFailure.busy }
        inFlight = true
        defer { inFlight = false }
        do {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                let result = try await perform()
                try Task.checkCancellation()
                return result
            } onCancel: { channel.cancel() }
        } catch is CancellationError {
            close()
            throw CancellationError()
        }
    }

    private func optionalReply(_ args: [Data]) async throws -> RedisReply? {
        do { return try await exchange(args) }
        catch RedisFailure.server { return nil }
    }

    private func exchange(_ args: [Data]) async throws -> RedisReply {
        try await exchange(encoded: RedisRESPDecoder.request(args))
    }

    private func exchange(encoded: Data) async throws -> RedisReply {
        let reply: RedisReply
        do {
            try Task.checkCancellation()
            try await channel.send(encoded)
            var decoder = RedisRESPDecoder()
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(8))
            while true {
                let remaining = clock.now.duration(to: deadline)
                guard remaining > .zero else { throw RedisFailure.timeout }
                let chunk: Data
                do { chunk = try await channel.receive(timeout: remaining) }
                catch {
                    if clock.now >= deadline { throw RedisFailure.timeout }
                    throw error
                }
                try Task.checkCancellation()
                guard clock.now < deadline else { throw RedisFailure.timeout }
                guard !chunk.isEmpty else { throw RedisFailure.disconnected }
                if let value = try decoder.feed(chunk) { reply = value; break }
            }
        } catch {
            close()
            if Task.isCancelled { throw CancellationError() }
            throw (error as? RedisFailure) ?? RedisFailure.disconnected
        }
        try checkServer(reply)
        return reply
    }

    private func close() {
        closed = true
        connected = false
        channel.cancel()
    }

    private func expect(_ value: String, _ args: [Data]) async throws {
        guard try await exchange(args).isSimple(value) else { throw RedisFailure.shape }
    }

    private func checkServer(_ reply: RedisReply) throws {
        guard case .error(let bytes) = reply else { return }
        // Never expose arbitrary server text (e.g. a proxy echoing an AUTH argument).
        let code = String(decoding: bytes.prefix(while: { $0 != 32 }).prefix(32), as: UTF8.self)
        if ["MOVED", "ASK", "CROSSSLOT", "CLUSTERDOWN"].contains(code) {
            close()
            throw RedisFailure.topology
        }
        let known = ["NOAUTH", "WRONGPASS", "NOPERM", "WRONGTYPE", "ERR", "READONLY", "OOM", "BUSY", "MISCONF", "LOADING", "EXECABORT"]
        throw RedisFailure.server(known.contains(code) ? code : "ERR")
    }

    private func keyType(_ key: Data) async throws -> String {
        guard case .simple(let value) = try await exchange(redisArgs("TYPE") + [key]),
              !value.isEmpty, value.count <= 64,
              value.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else {
            throw RedisFailure.shape
        }
        return String(decoding: value, as: UTF8.self)
    }

    private func cursorReply(_ reply: RedisReply) throws -> (UInt64, [RedisReply]) {
        guard let items = reply.elements, items.count == 2, let token = items[0].bytes,
              !token.isEmpty, token.count <= 20, token.allSatisfy({ (48...57).contains($0) }),
              let next = UInt64(String(decoding: token, as: UTF8.self)), let values = items[1].elements else {
            throw RedisFailure.shape
        }
        return (next, values)
    }

    private func length(_ command: String, _ key: Data) async throws -> Int64 {
        guard let count = try await exchange(redisArgs(command) + [key]).integer, count >= 0 else { throw RedisFailure.shape }
        return count
    }

    private func pairs(_ values: [RedisReply], score: Bool) throws -> [RedisEntry] {
        guard values.count.isMultiple(of: 2) else { throw RedisFailure.shape }
        return try stride(from: 0, to: values.count, by: 2).map { index in
            guard let first = values[index].bytes, let second = values[index + 1].bytes else { throw RedisFailure.shape }
            if score {
                let token = String(decoding: second.prefix(64), as: UTF8.self)
                guard second.count <= 64, let parsed = Double(token), !parsed.isNaN else { throw RedisFailure.shape }
                return RedisEntry(first, score: token)
            }
            return RedisEntry(second, field: first)
        }
    }
}
