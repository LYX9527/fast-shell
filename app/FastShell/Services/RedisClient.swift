import Foundation

actor RedisClient {
    private let profile: ServiceProfile
    private var primaryChannel: ServiceChannel
    private var peerChannels: [String: ServiceChannel] = [:]
    private var extraLeases: [SSHTunnelBroker.Lease] = []
    private let transport: ServiceTransport
    private var authUser: String = ""
    private var authPassword: String?
    private var isClusterMode = false
    private var clusterSlotCache = RedisClusterSlotCache()
    private var clusterScanStates: [UInt64: [UInt64]] = [:]
    private var nextClusterCursorToken: UInt64 = 1
    private var connected = false
    private var inFlight = false
    private var closed = false
    private var database = 0

    var clusterModeEnabled: Bool { isClusterMode }

    init(_ profile: ServiceProfile) {
        self.profile = profile
        transport = profile.transport
        primaryChannel = ServiceChannel(
            host: profile.effectiveConnectHost,
            port: profile.effectiveConnectPort,
            transport: profile.transport,
            webSocketPath: profile.webSocketPath,
            caPEM: profile.caPEM,
            tlsServerName: profile.effectiveTLSServerName
        )
    }

    nonisolated func cancel() {
        Task { await self.close() }
    }
    var isConnected: Bool { connected && !closed }

    func open(user: String, password: String?) async throws {
        guard !inFlight, !closed, !connected else { throw RedisFailure.busy }
        guard transport == .tcp || transport == .tls else { throw RedisFailure.transport }
        inFlight = true
        defer { inFlight = false }
        authUser = user
        authPassword = password
        let configuredTopology = profile.redis?.topology ?? .standalone
        do {
            do { try await primaryChannel.connect() }
            catch is CancellationError { throw CancellationError() }
            catch { throw RedisFailure.disconnected }

            if configuredTopology == .sentinel {
                // Sentinel discovery: query master address from Sentinel, then switch primaryChannel to master.
                if let password, !password.isEmpty {
                    var sAuth = redisArgs("AUTH")
                    if !user.isEmpty { sAuth += redisArgs(user) }
                    sAuth += redisArgs(password)
                    _ = try? await rawExchange(on: primaryChannel, args: sAuth)
                }
                let masterName = (profile.redis?.sentinelMasterName ?? "mymaster").trimmingCharacters(in: .whitespacesAndNewlines)
                let reply = try await rawExchange(
                    on: primaryChannel,
                    args: redisArgs("SENTINEL", "get-master-addr-by-name", masterName.isEmpty ? "mymaster" : masterName)
                )
                guard let els = reply.elements, els.count >= 2,
                      let hostBytes = els[0].bytes, let portBytes = els[1].bytes,
                      let masterPort = UInt16(String(decoding: portBytes, as: UTF8.self)) else {
                    throw RedisFailure.topology
                }
                let masterHost = String(decoding: hostBytes, as: UTF8.self)
                primaryChannel.cancel()
                let masterChan = try await openRoutedChannel(remoteHost: masterHost, remotePort: masterPort)
                primaryChannel = masterChan
            }

            try await authenticateChannel(primaryChannel)

            let topologyReply: RedisReply
            do { topologyReply = try await rawExchange(on: primaryChannel, args: redisArgs("INFO", "cluster")) }
            catch RedisFailure.server("NOAUTH") { throw RedisFailure.auth }
            if let info = topologyReply.bytes,
               String(decoding: info, as: UTF8.self).contains("cluster_enabled:1") {
                isClusterMode = true
            } else if configuredTopology == .cluster {
                isClusterMode = true
            }

            if isClusterMode {
                peerChannels["\(profile.host):\(profile.port)"] = primaryChannel
                await refreshClusterTopologyCache()
            }

            try await expect("PONG", redisArgs("PING"))
            try Task.checkCancellation()
            connected = true
        } catch {
            close()
            throw error
        }
    }

    private func openRoutedChannel(remoteHost: String, remotePort: UInt16) async throws -> ServiceChannel {
        var connectHost = remoteHost
        var connectPort = remotePort
        var sni: String? = nil
        if let sshID = profile.sshProfileID {
            let pid = profile.id
            let pName = profile.name
            let lease = try await MainActor.run {
                Task { @MainActor in
                    try await SSHTunnelBroker.shared.acquire(
                        sshProfileID: sshID,
                        remoteHost: remoteHost,
                        remotePort: remotePort,
                        label: "Redis Peer \(pName) (\(remoteHost):\(remotePort))",
                        ownerID: pid
                    )
                }
            }.value
            extraLeases.append(lease)
            connectHost = "127.0.0.1"
            connectPort = lease.localPort
            sni = remoteHost
        }
        let chan = ServiceChannel(
            host: connectHost,
            port: connectPort,
            transport: transport,
            webSocketPath: profile.webSocketPath,
            caPEM: profile.caPEM,
            tlsServerName: sni
        )
        try await chan.connect()
        return chan
    }

    private func authenticateChannel(_ chan: ServiceChannel) async throws {
        if let password = authPassword {
            var args = redisArgs("AUTH")
            if !authUser.isEmpty { args += redisArgs(authUser) }
            args += redisArgs(password)
            let reply = try await rawExchange(on: chan, args: args)
            if case .error = reply { throw RedisFailure.auth }
            guard reply.isSimple("OK") else { throw RedisFailure.auth }
        } else if !authUser.isEmpty {
            throw RedisFailure.auth
        }
    }

    private func peerChannel(host: String, port: UInt16) async throws -> ServiceChannel {
        let key = "\(host):\(port)"
        if let existing = peerChannels[key] {
            return existing
        }
        let chan = try await openRoutedChannel(remoteHost: host, remotePort: port)
        try await authenticateChannel(chan)
        peerChannels[key] = chan
        return chan
    }

    private func refreshClusterTopologyCache() async {
        let fallbackHost = profile.host
        if let slotsReply = try? await rawExchange(on: primaryChannel, args: redisArgs("CLUSTER", "SLOTS")),
           let parsed = RedisClusterSlotCache.parseClusterSlots(slotsReply, fallbackHost: fallbackHost) {
            clusterSlotCache = parsed
            return
        }
        if let nodesReply = try? await rawExchange(on: primaryChannel, args: redisArgs("CLUSTER", "NODES")),
           let parsed = RedisClusterSlotCache.parseClusterNodes(nodesReply, fallbackHost: fallbackHost) {
            clusterSlotCache = parsed
        }
    }

    func selectDatabase(_ id: Int) async throws {
        if isClusterMode {
            guard id == 0 else { throw RedisFailure.selection }
            database = 0
            return
        }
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
            if isClusterMode {
                return try await scanClusterShards(cursor: cursor, pattern: pattern)
            }
            return try await scanSingleChannel(primaryChannel, cursor: cursor, count: RedisLimits.page, pattern: pattern)
        }
    }

    private func scanSingleChannel(_ chan: ServiceChannel, cursor: UInt64, count: Int, pattern: Data?) async throws -> RedisScanPage {
        var args = redisArgs("SCAN", String(cursor), "COUNT", String(max(8, count)))
        if let pattern { args += redisArgs("MATCH") + [pattern] }
        let reply = try await rawExchange(on: chan, args: args)
        try checkServer(reply)
        let (next, values) = try cursorReply(reply)
        var seen = Set<Data>()
        let keys = try values.map { item in
            guard let bytes = item.bytes else { throw RedisFailure.shape }
            return bytes
        }.filter { seen.insert($0).inserted }
        return .init(cursor: next, keys: keys)
    }

    private func scanClusterShards(cursor: UInt64, pattern: Data?) async throws -> RedisScanPage {
        if clusterSlotCache.masters.isEmpty {
            await refreshClusterTopologyCache()
        }
        let masters = clusterSlotCache.masters
        guard masters.count > 1 else {
            if let only = masters.first, let chan = try? await peerChannel(host: only.host, port: only.port) {
                return try await scanSingleChannel(chan, cursor: cursor, count: RedisLimits.page, pattern: pattern)
            }
            return try await scanSingleChannel(primaryChannel, cursor: cursor, count: RedisLimits.page, pattern: pattern)
        }

        let shardCursors: [UInt64]
        if cursor == 0 {
            clusterScanStates.removeAll()
            shardCursors = Array(repeating: 0, count: masters.count)
        } else if let saved = clusterScanStates.removeValue(forKey: cursor), saved.count == masters.count {
            shardCursors = saved
        } else {
            shardCursors = Array(repeating: 0, count: masters.count)
        }

        let perShardCount = max(12, (RedisLimits.page + masters.count - 1) / masters.count)
        var nextCursors = shardCursors
        var seen = Set<Data>()
        var aggregated: [Data] = []

        for (idx, master) in masters.enumerated() {
            let shardCur = shardCursors[idx]
            if cursor != 0 && shardCur == 0 {
                continue // Already finished draining this shard
            }
            guard let chan = try? await peerChannel(host: master.host, port: master.port) else {
                nextCursors[idx] = 0
                continue
            }
            if let page = try? await scanSingleChannel(chan, cursor: shardCur, count: perShardCount, pattern: pattern) {
                nextCursors[idx] = page.cursor
                for k in page.keys where seen.insert(k).inserted {
                    aggregated.append(k)
                }
            } else {
                nextCursors[idx] = 0
            }
        }

        if nextCursors.allSatisfy({ $0 == 0 }) {
            return .init(cursor: 0, keys: aggregated)
        }
        let token = nextClusterCursorToken
        nextClusterCursorToken = token >= 1_000_000 ? 1 : token + 1
        if clusterScanStates.count >= 32, let oldest = clusterScanStates.keys.min() {
            clusterScanStates.removeValue(forKey: oldest)
        }
        clusterScanStates[token] = nextCursors
        return .init(cursor: token, keys: aggregated)
    }

    func streamConsumerGroups(for key: Data) async throws -> [RedisStreamGroupInfo] {
        try await operation {
            guard let reply = try await optionalReply(redisArgs("XINFO", "GROUPS") + [key]) else {
                return []
            }
            var groups = RedisStreamGroupInfo.parseGroups(reply)
            for idx in groups.indices {
                if let cReply = try await optionalReply(redisArgs("XINFO", "CONSUMERS") + [key] + redisArgs(groups[idx].name)) {
                    groups[idx].consumers = RedisStreamGroupInfo.parseConsumers(cReply)
                }
            }
            return groups
        }
    }

    func sampleMemoryUsage(keys: [Data], maxSamples: Int = 120) async throws -> [(Data, Int64)] {
        try await operation {
            let sampleSlice = Array(keys.prefix(max(1, min(maxSamples, 300))))
            var measured: [(Data, Int64)] = []
            measured.reserveCapacity(sampleSlice.count)
            for k in sampleSlice {
                try Task.checkCancellation()
                if let bytes = try await optionalReply(redisArgs("MEMORY", "USAGE") + [k])?.integer, bytes >= 0 {
                    measured.append((k, bytes))
                } else if let strLen = try await optionalReply(redisArgs("STRLEN") + [k])?.integer, strLen >= 0 {
                    measured.append((k, strLen + 64))
                }
            }
            return measured
        }
    }

    func batchUpdateTTL(keys: [Data], ttlSeconds: Int64?) async throws -> Int {
        try await operation {
            var updated = 0
            for k in keys {
                try Task.checkCancellation()
                let cmd: [Data] = if let ttlSeconds {
                    redisArgs("EXPIRE") + [k] + redisArgs(String(ttlSeconds))
                } else {
                    redisArgs("PERSIST") + [k]
                }
                if let n = try await optionalReply(cmd)?.integer, n > 0 {
                    updated += 1
                }
            }
            return updated
        }
    }

    func batchUnlink(keys: [Data]) async throws -> Int64 {
        try await operation {
            var removed: Int64 = 0
            if isClusterMode {
                // In Redis Cluster, multi-key UNLINK requires identical hash slot per command
                let bySlot = Dictionary(grouping: keys, by: { RedisCRC16.slot(for: $0) })
                for (_, slotKeys) in bySlot {
                    for start in stride(from: 0, to: slotKeys.count, by: 64) {
                        try Task.checkCancellation()
                        let chunk = Array(slotKeys[start..<min(start + 64, slotKeys.count)])
                        if let n = try await optionalReply(redisArgs("UNLINK") + chunk)?.integer {
                            removed += n
                        }
                    }
                }
            } else {
                for start in stride(from: 0, to: keys.count, by: 64) {
                    try Task.checkCancellation()
                    let chunk = Array(keys[start..<min(start + 64, keys.count)])
                    if let n = try await optionalReply(redisArgs("UNLINK") + chunk)?.integer {
                        removed += n
                    }
                }
            }
            return removed
        }
    }

    func exportKeysSnapshot(keys: [Data], maxKeys: Int = 500) async throws -> Data {
        try await operation {
            var items: [[String: Any]] = []
            for k in keys.prefix(maxKeys) {
                try Task.checkCancellation()
                let kStr = String(data: k, encoding: .utf8) ?? ("base64:" + k.base64EncodedString())
                let kType = (try? await keyType(k)) ?? "none"
                if kType == "none" { continue }
                let pttl = (try await optionalReply(redisArgs("PTTL") + [k]))?.integer ?? -1
                var entry: [String: Any] = [
                    "key": kStr,
                    "type": kType,
                    "pttlMs": pttl
                ]
                switch kType {
                case "string":
                    if let val = try await optionalReply(redisArgs("GET") + [k])?.bytes {
                        if let utf8 = String(data: val, encoding: .utf8) {
                            entry["value"] = utf8
                        } else {
                            entry["valueBase64"] = val.base64EncodedString()
                        }
                    }
                case "hash":
                    if let els = try await optionalReply(redisArgs("HGETALL") + [k])?.elements {
                        var map: [String: String] = [:]
                        var i = 0
                        while i + 1 < els.count {
                            if let f = els[i].bytes, let v = els[i + 1].bytes {
                                map[String(decoding: f, as: UTF8.self)] = String(decoding: v, as: UTF8.self)
                            }
                            i += 2
                        }
                        entry["value"] = map
                    }
                case "list":
                    if let els = try await optionalReply(redisArgs("LRANGE") + [k] + redisArgs("0", "999"))?.elements {
                        entry["value"] = els.compactMap { $0.bytes.map { String(decoding: $0, as: UTF8.self) } }
                    }
                case "set":
                    if let els = try await optionalReply(redisArgs("SMEMBERS") + [k])?.elements {
                        entry["value"] = els.compactMap { $0.bytes.map { String(decoding: $0, as: UTF8.self) } }
                    }
                case "zset":
                    if let els = try await optionalReply(redisArgs("ZRANGE") + [k] + redisArgs("0", "999", "WITHSCORES"))?.elements {
                        var zItems: [[String: String]] = []
                        var i = 0
                        while i + 1 < els.count {
                            if let m = els[i].bytes, let s = els[i + 1].bytes {
                                zItems.append([
                                    "member": String(decoding: m, as: UTF8.self),
                                    "score": String(decoding: s, as: UTF8.self)
                                ])
                            }
                            i += 2
                        }
                        entry["value"] = zItems
                    }
                case "ReJSON-RL":
                    if let rawJSON = try await optionalReply(redisArgs("JSON.GET") + [k])?.bytes,
                       let parsed = try? JSONSerialization.jsonObject(with: rawJSON) {
                        entry["value"] = parsed
                    }
                default:
                    break
                }
                items.append(entry)
            }
            return try JSONSerialization.data(withJSONObject: items, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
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
                if type == "ReJSON-RL",
                   let jsonBytes = try await optionalReply(redisArgs("JSON.GET") + [key])?.bytes {
                    return .init(type: type, ttl: ttl, size: Int64(jsonBytes.count), entries: [.init(jsonBytes, index: 0)], next: nil)
                }
                return .init(type: type, ttl: ttl, size: nil, entries: [], next: nil)
            }
        }
    }

    func slowlog(count: Int = 128) async throws -> [RedisSlowlogEntry] {
        try await operation {
            let reply = try await exchange(redisArgs("SLOWLOG", "GET", String(min(max(count, 1), 512))))
            guard let rows = reply.elements else { return [] }
            return rows.compactMap { row -> RedisSlowlogEntry? in
                guard let els = row.elements, els.count >= 4,
                      let id = els[0].integer,
                      let ts = els[1].integer,
                      let micros = els[2].integer,
                      let cmdParts = els[3].elements else { return nil }
                let cmdText = cmdParts.compactMap { $0.bytes.map { String(decoding: $0, as: UTF8.self) } }.joined(separator: " ")
                let addr = els.count > 4 ? (els[4].bytes.map { String(decoding: $0, as: UTF8.self) } ?? "") : ""
                let cname = els.count > 5 ? (els[5].bytes.map { String(decoding: $0, as: UTF8.self) } ?? "") : ""
                return RedisSlowlogEntry(
                    id: id,
                    timestamp: Date(timeIntervalSince1970: TimeInterval(ts)),
                    durationMicros: micros,
                    commandText: cmdText,
                    clientAddr: addr,
                    clientName: cname
                )
            }
        }
    }

    func resetSlowlog() async throws {
        try await operation {
            try await expect("OK", redisArgs("SLOWLOG", "RESET"))
        }
    }

    /// Watch/type/mutate the single selected key. In Cluster mode, executes directly without WATCH/MULTI across redirects.
    func mutate(_ mutation: RedisMutation) async throws -> RedisReply {
        let plan = try mutation.plan()
        let encoded = try RedisRESPDecoder.request(plan.command)
        if isClusterMode {
            return try await operation {
                let type = try await keyType(plan.key)
                if type != plan.type {
                    throw plan.type == "none" ? RedisFailure.exists : RedisFailure.changed
                }
                let result = try await exchange(plan.command)
                if case .rename = mutation, result.integer == 0 { throw RedisFailure.exists }
                return result
            }
        }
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
            } onCancel: { Task { await self.close() } }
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
        let routingSlot = isClusterMode ? RedisCRC16.extractRoutingKey(from: args).map(RedisCRC16.slot(for:)) : nil
        return try await exchange(encoded: RedisRESPDecoder.request(args), routingSlot: routingSlot)
    }

    private func exchange(encoded: Data, routingSlot: Int? = nil) async throws -> RedisReply {
        var targetChannel = primaryChannel
        if isClusterMode, let slot = routingSlot,
           let master = clusterSlotCache.master(forSlot: slot),
           let cachedChan = try? await peerChannel(host: master.host, port: master.port) {
            targetChannel = cachedChan
        }
        var askPending = false
        for _ in 0..<4 {
            let reply = try await rawExchange(on: targetChannel, encoded: encoded, sendAskingFirst: askPending)
            askPending = false
            if case .error(let errBytes) = reply,
               let redirect = Self.parseClusterRedirect(errBytes) {
                let defaultHost = profile.host
                let peerHost = redirect.host.isEmpty ? defaultHost : redirect.host
                if !redirect.isAsk, let slot = redirect.slot {
                    clusterSlotCache.updateRedirect(slot: slot, host: peerHost, port: redirect.port)
                }
                targetChannel = try await peerChannel(host: peerHost, port: redirect.port)
                askPending = redirect.isAsk
                continue
            }
            try checkServer(reply)
            return reply
        }
        throw RedisFailure.topology
    }

    private func rawExchange(on chan: ServiceChannel, args: [Data], sendAskingFirst: Bool = false) async throws -> RedisReply {
        try await rawExchange(on: chan, encoded: RedisRESPDecoder.request(args), sendAskingFirst: sendAskingFirst)
    }

    private func rawExchange(on chan: ServiceChannel, encoded: Data, sendAskingFirst: Bool = false) async throws -> RedisReply {
        do {
            try Task.checkCancellation()
            if sendAskingFirst {
                let askFrame = try RedisRESPDecoder.request(redisArgs("ASKING"))
                try await chan.send(askFrame)
                _ = try await readSingleReply(from: chan)
            }
            try await chan.send(encoded)
            return try await readSingleReply(from: chan)
        } catch {
            if chan === primaryChannel {
                close()
            } else {
                chan.cancel()
                peerChannels = peerChannels.filter { $0.value !== chan }
            }
            if Task.isCancelled { throw CancellationError() }
            throw (error as? RedisFailure) ?? RedisFailure.disconnected
        }
    }

    private func readSingleReply(from chan: ServiceChannel) async throws -> RedisReply {
        var decoder = RedisRESPDecoder()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(8))
        while true {
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { throw RedisFailure.timeout }
            let chunk: Data
            do { chunk = try await chan.receive(timeout: remaining) }
            catch {
                if clock.now >= deadline { throw RedisFailure.timeout }
                throw error
            }
            try Task.checkCancellation()
            guard clock.now < deadline else { throw RedisFailure.timeout }
            guard !chunk.isEmpty else { throw RedisFailure.disconnected }
            if let value = try decoder.feed(chunk) { return value }
        }
    }

    private static func parseClusterRedirect(_ errBytes: Data) -> (isAsk: Bool, slot: Int?, host: String, port: UInt16)? {
        let text = String(decoding: errBytes.prefix(256), as: UTF8.self)
        let parts = text.split(separator: " ")
        guard parts.count >= 3, (parts[0] == "MOVED" || parts[0] == "ASK") else { return nil }
        guard let parsed = SSHTunnelBroker.splitHostPort(String(parts[2])) else { return nil }
        return (parts[0] == "ASK", Int(parts[1]), parsed.host, parsed.port)
    }

    private func close() {
        closed = true
        connected = false
        clusterScanStates.removeAll()
        primaryChannel.cancel()
        for peer in peerChannels.values where peer !== primaryChannel {
            peer.cancel()
        }
        peerChannels.removeAll()
        for lease in extraLeases {
            lease.release()
        }
        extraLeases.removeAll()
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
