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
        case .topology: WorkbenchLocalization.string("Redis Cluster 或 Sentinel 拓扑节点无法访问，请检查节点网络或 SSH 隧道。")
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
        guard !arguments.isEmpty, arguments.count <= 256 else { throw RedisFailure.limit }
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

func redisStreamID(_ bytes: Data) -> String? {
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
        "XLEN", "XRANGE", "XREVRANGE", "XINFO", "XPENDING", "PFCOUNT",
        "SLOWLOG", "MEMORY", "OBJECT", "CLUSTER", "ROLE", "CLIENT",
        "JSON.GET", "JSON.MGET", "JSON.TYPE", "JSON.RESP", "JSON.DEBUG",
        "JSON.STRLEN", "JSON.ARRLEN", "JSON.ARRINDEX", "JSON.OBJKEYS", "JSON.OBJLEN"
    ]
    private static let writes: Set<String> = [
        "SET", "SETNX", "SETEX", "PSETEX", "GETSET", "GETDEL", "GETEX", "MSET", "MSETNX",
        "APPEND", "SETRANGE", "INCR", "INCRBY", "INCRBYFLOAT", "DECR", "DECRBY", "DEL", "UNLINK",
        "EXPIRE", "PEXPIRE", "EXPIREAT", "PEXPIREAT", "PERSIST", "RENAME", "RENAMENX",
        "HSET", "HSETNX", "HDEL", "HINCRBY", "HINCRBYFLOAT", "LPUSH", "RPUSH", "LPUSHX", "RPUSHX",
        "LPOP", "RPOP", "LSET", "LTRIM", "LREM", "LINSERT", "LMOVE", "SADD", "SREM", "SPOP", "SMOVE",
        "ZADD", "ZINCRBY", "ZREM", "ZREMRANGEBYRANK", "ZREMRANGEBYSCORE", "ZPOPMIN", "ZPOPMAX",
        "XADD", "XDEL", "XTRIM", "XGROUP", "XACK", "PFADD",
        "JSON.SET", "JSON.DEL", "JSON.FORGET", "JSON.NUMINCRBY", "JSON.ARRAPPEND",
        "JSON.TOGGLE", "JSON.CLEAR", "JSON.MERGE", "JSON.ARRINSERT", "JSON.ARRPOP", "JSON.ARRTRIM",
        "PUBLISH", "FLUSHDB", "FLUSHALL"
    ]

    let arguments: [Data]
    let tokens: [String]
    let writesData: Bool
    let source: String

    init(_ input: String) throws {
        guard input.utf8.count <= 8_192 else { throw RedisFailure.limit }
        guard !input.utf8.contains(where: { ($0 < 32 && $0 != 9) || $0 == 127 }) else {
            throw RedisFailure.invalidInput(WorkbenchLocalization.string("一次只能发送一行命令。参数里的换行请写成 \\n。"))
        }
        let line = input.trimmingCharacters(in: .whitespaces)
        let parsedTokens: [String]
        if line.hasPrefix("[") {
            guard let parsed = try? JSONDecoder().decode([String].self, from: Data(line.utf8)) else {
                throw RedisFailure.invalidInput(WorkbenchLocalization.string("命令数组只能包含 JSON 字符串。"))
            }
            parsedTokens = parsed
        } else {
            parsedTokens = try Self.inlineArguments(line)
        }
        guard let first = parsedTokens.first, !first.isEmpty else { throw RedisFailure.invalidInput(WorkbenchLocalization.string("请输入 Redis 命令。")) }
        guard parsedTokens.count <= 128 else { throw RedisFailure.limit }
        guard first.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 46 }) else {
            throw RedisFailure.invalidInput(WorkbenchLocalization.string("请输入有效的 Redis 命令名称。"))
        }
        let name = first.uppercased()
        let subArg = parsedTokens.count > 1 ? parsedTokens[1].uppercased() : ""
        let slowlogReset = (name == "SLOWLOG" && subArg == "RESET")
        writesData = Self.writes.contains(name) || slowlogReset
        guard writesData || Self.reads.contains(name) else {
            throw RedisFailure.invalidInput(WorkbenchLocalization.string("不支持此命令。控制台仅运行单条数据命令和诊断命令；请在工作台切换数据库。"))
        }
        tokens = parsedTokens
        arguments = [Data(name.utf8)] + parsedTokens.dropFirst().map { Data($0.utf8) }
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

