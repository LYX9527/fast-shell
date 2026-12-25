import Foundation
import Observation
import WorkbenchCore

@Observable @MainActor final class RedisWorkbenchSession {
    private(set) var profile: ServiceProfile?
    private(set) var context = UUID()
    private(set) var ready = false
    private(set) var isClusterMode = false
    private(set) var busy = false
    private(set) var error: String?
    private(set) var message: String?
    private(set) var page: ConnectorPage<Data, RedisConnectorSession.Cursor>?
    private(set) var accumulatedKeys: [Data] = []
    private(set) var slowlogEntries: [RedisSlowlogEntry] = []
    private(set) var activeCredentialForSecondaryChannel: String?
    private(set) var scanPattern: Data?
    private(set) var selectedKey: Data?
    private(set) var inspection: RedisInspection?
    private(set) var streamGroups: [RedisStreamGroupInfo] = []
    private(set) var streamGroupsLoading = false
    private(set) var commandHistory: [String] = []
    private(set) var inspectionRevision = UUID()
    private(set) var externalPatternText: String?
    private(set) var externalPatternRevision = UUID()
    private(set) var consoleOutput: String?
    private(set) var database = 0
    private(set) var overview: RedisOverview?
    private var recentDatabases: [Int] = []
    @ObservationIgnored private var client: RedisConnectorSession?
    @ObservationIgnored private var connection: Task<RedisConnectorSession, Error>?

    var databaseIDs: [Int] {
        let common = 0..<min(32, overview?.databaseCount ?? 1)
        let reported = (overview?.keyCounts?.keys.sorted() ?? []).prefix(64)
        return Set(common).union(reported).union(recentDatabases).union([database]).sorted()
    }

    func keyCount(in id: Int) -> Int64? {
        if let count = overview?.keyCounts?[id] { return count }
        if overview?.countedDatabase == id { return overview?.activeKeyCount }
        if let overview, overview.keyCounts != nil,
           id == database || recentDatabases.contains(id) || overview.databaseCount.map({ id < $0 }) == true { return 0 }
        return nil
    }

    func connect(_ profile: ServiceProfile, password: String?) async {
        disconnect()
        self.profile = profile
        self.activeCredentialForSecondaryChannel = password
        busy = true
        let context = context
        let task = Task {
            try await WorkbenchConnectorCatalog.require(RedisConnector.self).connect(profile, credential: password)
        }
        connection = task
        do {
            let client = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard self.context == context, !Task.isCancelled else {
                client.close()
                if self.context == context { connection = nil; busy = false }
                return
            }
            self.client = client
            self.isClusterMode = await client.isClusterMode
            ready = true
        } catch {
            guard self.context == context else { return }
            self.error = error is CancellationError ? WorkbenchLocalization.string("Redis 操作已取消。") : error.localizedDescription
        }
        connection = nil
        busy = false
        if ready { await refresh() }
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        client?.close()
        client = nil
        profile = nil
        activeCredentialForSecondaryChannel = nil
        ready = false
        isClusterMode = false
        busy = false
        error = nil
        message = nil
        database = 0
        overview = nil
        slowlogEntries = []
        recentDatabases = []
        clearDatabaseContext()
    }

    func selectDatabase(_ id: Int) async {
        guard !isClusterMode, id != database else { return }
        await perform { client in
            try await client.selectDatabase(id)
            guard self.client === client else { return }
            self.database = id
            self.recentDatabases.removeAll { $0 == id }
            self.recentDatabases.insert(id, at: 0)
            if self.recentDatabases.count > 16 { self.recentDatabases.removeLast() }
            self.clearDatabaseContext()
        }
    }

    func refresh() async {
        await perform { client in
            let overview = try await client.overview()
            guard self.client === client else { return }
            self.overview = overview
        }
    }

    func scan(_ pattern: Data?, next: Bool, append: Bool = false) async {
        let cursor: RedisConnectorSession.Cursor?
        if next {
            guard let next = page?.next, pattern == scanPattern else { return }
            cursor = next
        } else { cursor = nil }
        await perform { client in
            let nextPage = try await client.listObjects(pattern, after: cursor)
            guard self.client === client else { return }
            self.page = nextPage
            self.scanPattern = pattern
            if next && append {
                var existingSet = Set(self.accumulatedKeys)
                for k in nextPage.items where existingSet.insert(k).inserted {
                    self.accumulatedKeys.append(k)
                }
            } else {
                self.accumulatedKeys = nextPage.items
            }
        }
    }

    func refreshSlowlog() async {
        await perform { client in
            let entries = try await client.slowlog(count: 128)
            guard self.client === client else { return }
            self.slowlogEntries = entries
        }
    }

    func resetSlowlog() async {
        await perform(writing: true) { client in
            try await client.resetSlowlog()
            guard self.client === client else { return }
            self.slowlogEntries = []
            self.message = WorkbenchLocalization.string("已清空 Redis 慢查询日志。")
        }
    }

    func publishMessage(channel: String, message: String) async {
        guard let cmd = try? RedisConsoleCommand(
            String(decoding: try JSONEncoder().encode(["PUBLISH", channel, message]), as: UTF8.self)
        ) else { return }
        await perform(writing: false) { client in
            let reply = try await client.executeQuery(cmd)
            guard self.client === client else { return }
            let receivers = reply.integer ?? 0
            self.message = WorkbenchLocalization.string("已发布到频道「\(channel)」，\(receivers) 个订阅者收到。")
        }
    }

    func evaluateAssertionKey(_ keySpec: String) async -> (exists: Bool, value: String?)? {
        guard ready, !busy, let client else { return nil }
        let trimmed = keySpec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        do {
            if let hashSep = trimmed.firstIndex(of: "#") {
                let keyPart = String(trimmed[..<hashSep])
                let fieldPart = String(trimmed[trimmed.index(after: hashSep)...])
                let cmdJson = String(decoding: try JSONEncoder().encode(["HGET", keyPart, fieldPart]), as: UTF8.self)
                let cmd = try RedisConsoleCommand(cmdJson)
                let reply = try await client.executeQuery(cmd)
                if let bytes = reply.bytes {
                    return (true, String(decoding: bytes, as: UTF8.self))
                }
                return (false, nil)
            } else {
                let detail = try await client.readDetail(.init(key: Data(trimmed.utf8), position: 0, afterStreamID: nil, expectedType: nil))
                if detail.type == "none" {
                    return (false, nil)
                }
                if let first = detail.entries.first {
                    return (true, String(decoding: first.value, as: UTF8.self))
                }
                return (true, "")
            }
        } catch {
            return nil
        }
    }

    func locateEntityKey(_ keyText: String) async {
        guard ready, !keyText.isEmpty, keyText.utf8.count <= RedisLimits.argument else { return }
        let keyBytes = Data(keyText.utf8)
        let hasGlob = keyText.contains("*") || keyText.contains("?") || keyText.contains("[")
        let patternString = hasGlob ? keyText : "*\(keyText)*"
        let patternBytes = Data(patternString.utf8)
        guard patternBytes.count <= RedisLimits.argument else { return }

        externalPatternText = patternString
        externalPatternRevision = UUID()

        var waitLoops = 0
        while busy && waitLoops < 20 {
            try? await Task.sleep(for: .milliseconds(50))
            waitLoops += 1
        }
        guard ready, !busy else { return }

        await perform { client in
            let scanned = try await client.listObjects(patternBytes, after: nil)
            guard self.client === client else { return }
            self.page = scanned
            self.accumulatedKeys = scanned.items
            self.scanPattern = patternBytes

            let candidate: Data? = if scanned.items.contains(keyBytes) {
                keyBytes
            } else if !hasGlob {
                keyBytes
            } else {
                scanned.items.first
            }
            guard let candidate else { return }
            self.selectedKey = candidate
            self.clearInspection()
            do {
                let detail = try await client.readDetail(.init(key: candidate, position: 0, afterStreamID: nil, expectedType: nil))
                guard self.client === client else { return }
                self.inspection = detail
                self.inspectionRevision = UUID()
            } catch {
                if self.client === client, let firstMatch = scanned.items.first, firstMatch != candidate {
                    self.selectedKey = firstMatch
                    if let fallbackDetail = try? await client.readDetail(.init(key: firstMatch, position: 0, afterStreamID: nil, expectedType: nil)),
                       self.client === client {
                        self.inspection = fallbackDetail
                        self.inspectionRevision = UUID()
                        return
                    }
                }
                if self.client === client {
                    self.selectedKey = scanned.items.first
                    self.clearInspection()
                }
            }
        }
    }

    func inspect(_ key: Data, next: Bool = false) async {
        let position: UInt64
        let streamID: String?
        let expectedType: String?
        if next {
            guard key == selectedKey, let inspection, inspection.next != nil || inspection.nextStreamID != nil else { return }
            position = inspection.next ?? 0
            streamID = inspection.nextStreamID
            expectedType = inspection.type
        } else {
            position = 0
            streamID = nil
            expectedType = nil
        }
        await perform { client in
            self.selectedKey = key
            if !next { self.clearInspection() }
            do {
                let inspection = try await client.readDetail(.init(key: key, position: position, afterStreamID: streamID, expectedType: expectedType))
                guard self.client === client else { return }
                self.inspection = inspection
                self.inspectionRevision = UUID()
                if inspection.type == "stream" && !next {
                    self.streamGroups = (try? await client.streamConsumerGroups(for: key)) ?? []
                }
            } catch {
                if self.client === client { self.clearInspection() }
                throw error
            }
        }
    }

    func refreshStreamConsumerGroups() async {
        guard let key = selectedKey, let client, ready, !busy else { return }
        streamGroupsLoading = true
        defer { streamGroupsLoading = false }
        if let loaded = try? await client.streamConsumerGroups(for: key) {
            streamGroups = loaded
        }
    }

    func recordCommandHistory(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if commandHistory.last != trimmed {
            commandHistory.append(trimmed)
            if commandHistory.count > 100 {
                commandHistory.removeFirst(commandHistory.count - 100)
            }
        }
    }

    func samplePrefixMemory(prefix: String, keys: [Data]) async throws -> RedisPrefixMemoryReport {
        guard let client, ready else { throw RedisFailure.disconnected }
        let samples = try await client.sampleMemoryUsage(keys: keys, maxSamples: 120)
        let sampledBytes = samples.reduce(Int64(0)) { $0 + $1.1 }
        let estTotal: Int64 = samples.isEmpty
            ? 0
            : Int64((Double(sampledBytes) / Double(samples.count) * Double(keys.count)).rounded())
        let top = samples
            .sorted { $0.1 > $1.1 }
            .prefix(8)
            .map { pair in
                RedisPrefixMemoryReport.TopKey(
                    key: String(data: pair.0, encoding: .utf8) ?? pair.0.base64EncodedString(),
                    bytes: pair.1
                )
            }
        return RedisPrefixMemoryReport(
            prefix: prefix,
            totalMatchedKeys: keys.count,
            sampledKeys: samples.count,
            sampledBytes: sampledBytes,
            estimatedTotalBytes: estTotal,
            topKeys: top
        )
    }

    func batchUpdatePrefixTTL(prefix: String, keys: [Data], ttlSeconds: Int64?) async throws {
        guard let client, ready else { throw RedisFailure.disconnected }
        let updated = try await client.batchUpdateTTL(keys: keys, ttlSeconds: ttlSeconds)
        if let sel = selectedKey, keys.contains(sel) {
            await inspect(sel)
        }
        message = ttlSeconds != nil
            ? WorkbenchLocalization.string("已为前缀「\(prefix):*」中的 \(updated) 个键更新 TTL 为 \(ttlSeconds!) 秒。")
            : WorkbenchLocalization.string("已移除前缀「\(prefix):*」中 \(updated) 个键的过期时间。")
    }

    func batchUnlinkPrefix(prefix: String, keys: [Data]) async throws {
        guard let client, ready else { throw RedisFailure.disconnected }
        let removed = try await client.batchUnlink(keys: keys)
        let removedSet = Set(keys)
        accumulatedKeys.removeAll { removedSet.contains($0) }
        if let sel = selectedKey, removedSet.contains(sel) {
            selectedKey = nil
            clearInspection()
        }
        message = WorkbenchLocalization.string("已通过 UNLINK 异步释放前缀「\(prefix):*」下 \(removed) 个键。")
    }

    func exportPrefixAsJSON(prefix: String, keys: [Data]) async throws -> Data {
        guard let client, ready else { throw RedisFailure.disconnected }
        let data = try await client.exportKeysSnapshot(keys: keys)
        message = WorkbenchLocalization.string("已导出前缀「\(prefix):*」快照（共 \(min(keys.count, 500)) 个键）。")
        return data
    }

    func run(_ command: RedisConsoleCommand, in context: UUID, confirmed: Bool = false) async {
        guard context == self.context, !command.writesData || confirmed else { return }
        recordCommandHistory(command.source)
        await perform(writing: command.writesData) { client in
            self.consoleOutput = nil
            if command.writesData { self.clearBrowser() }
            let reply = try await client.executeQuery(command)
            guard self.client === client else { return }
            let line = RedisDisplay.text(Data(command.source.utf8), limit: 8_192, multiline: true)
            self.consoleOutput = "> \(line)\n\(RedisDisplay.console(reply))"
        }
    }

    func apply(_ mutation: RedisMutation, in context: UUID, revision: UUID?) async {
        guard context == self.context, ready else { return }
        guard revision == nil || revision == inspectionRevision else { inputError(RedisFailure.changed); return }
        await perform(writing: true) { client in
            self.clearInspection()
            let reply = try await client.performOperation(mutation)
            guard self.client === client else { return }
            // SCAN is not a snapshot; restart after changing the keyspace or content.
            self.page = nil
            switch mutation {
            case .delete: self.selectedKey = nil
            case .rename(_, _, let key), .create(let key, _): self.selectedKey = key
            default: break
            }
            if let count = reply.integer { self.message = WorkbenchLocalization.string("Redis 已执行操作，返回整数 \(count)。请重新读取以确认当前状态。") }
            else if reply == .bulk(nil) { self.message = WorkbenchLocalization.string("Redis 没有返回可移除的值。请重新读取。") }
            else { self.message = WorkbenchLocalization.string("Redis 已执行操作。请重新读取以确认当前状态。") }
        }
    }

    func inputError(_ error: Error) { self.error = error.localizedDescription; message = nil }

    private func clearInspection() {
        inspection = nil
        streamGroups = []
        inspectionRevision = UUID()
    }

    private func clearBrowser() {
        page = nil
        accumulatedKeys = []
        scanPattern = nil
        selectedKey = nil
        clearInspection()
    }

    private func clearDatabaseContext() {
        context = UUID()
        clearBrowser()
        consoleOutput = nil
    }

    private func perform(writing: Bool = false, _ action: (RedisConnectorSession) async throws -> Void) async {
        guard !busy, ready, let client else { return }
        busy = true
        error = nil
        message = nil
        defer { if self.client === client { busy = false } }
        do { try await action(client) }
        catch {
            guard self.client === client else { return }
            let connected = await client.isConnected
            guard self.client === client else { return }
            ready = connected
            if !connected {
                overview = nil
                database = 0
                recentDatabases = []
                clearDatabaseContext()
            }
            let description = error is CancellationError ? WorkbenchLocalization.string("Redis 操作已取消。") : error.localizedDescription
            self.error = writing && !connected ? description + WorkbenchLocalization.string(" 写入结果可能未知；重连后先检查数据，不要直接重试。") : description
        }
    }

}

struct RedisConnector: Connector {
    static let id = ConnectorID(rawValue: "redis")

    @MainActor func connect(_ profile: ServiceProfile, credential: String?) async throws -> RedisConnectorSession {
        let client = RedisClient(profile)
        do {
            try await client.open(user: profile.user, password: credential)
            try Task.checkCancellation()
            return RedisConnectorSession(client)
        } catch {
            client.cancel()
            throw error
        }
    }
}

extension RedisMutation: ConnectorOperation {
    var effect: ConnectorOperationEffect {
        switch self {
        case .delete, .removeHashField, .popListEnd, .removeSetMember, .removeZSetMember, .removeStreamEntry: .destructive
        default: .modifies
        }
    }
}

@MainActor final class RedisConnectorSession: ObjectTreeSession, ObjectDetailSession, QuerySession, OperationSession {
    struct Cursor: Sendable {
        fileprivate let scope: UUID
        fileprivate let pattern: Data?
        let position: UInt64
    }
    struct DetailRequest: Sendable {
        let key: Data
        let position: UInt64
        let afterStreamID: String?
        let expectedType: String?
    }

    private var client: RedisClient?
    private var scanScope = UUID()

    init(_ client: RedisClient) { self.client = client }

    func close() {
        client?.cancel()
        client = nil
    }

    var isConnected: Bool { get async { await client?.isConnected == true } }
    var isClusterMode: Bool { get async { await client?.clusterModeEnabled == true } }

    func streamConsumerGroups(for key: Data) async throws -> [RedisStreamGroupInfo] {
        try await useClient { try await $0.streamConsumerGroups(for: key) }
    }

    func sampleMemoryUsage(keys: [Data], maxSamples: Int = 120) async throws -> [(Data, Int64)] {
        try await useClient { try await $0.sampleMemoryUsage(keys: keys, maxSamples: maxSamples) }
    }

    func batchUpdateTTL(keys: [Data], ttlSeconds: Int64?) async throws -> Int {
        try await useClient { try await $0.batchUpdateTTL(keys: keys, ttlSeconds: ttlSeconds) }
    }

    func batchUnlink(keys: [Data]) async throws -> Int64 {
        let count = try await useClient { try await $0.batchUnlink(keys: keys) }
        scanScope = UUID()
        return count
    }

    func exportKeysSnapshot(keys: [Data]) async throws -> Data {
        try await useClient { try await $0.exportKeysSnapshot(keys: keys) }
    }

    func selectDatabase(_ database: Int) async throws {
        try await useClient { try await $0.selectDatabase(database) }
        scanScope = UUID()
    }

    func overview() async throws -> RedisOverview { try await useClient { try await $0.overview() } }

    func slowlog(count: Int = 128) async throws -> [RedisSlowlogEntry] {
        try await useClient { try await $0.slowlog(count: count) }
    }

    func resetSlowlog() async throws {
        try await useClient { try await $0.resetSlowlog() }
    }

    func listObjects(_ pattern: Data?, after cursor: Cursor?) async throws -> ConnectorPage<Data, Cursor> {
        if let cursor, cursor.scope != scanScope || cursor.pattern != pattern { throw RedisFailure.changed }
        let scope = scanScope
        let page = try await useClient { try await $0.scan(cursor: cursor?.position ?? 0, pattern: pattern) }
        guard scope == scanScope else { throw RedisFailure.changed }
        return .init(items: page.keys, next: page.cursor == 0 ? nil : .init(scope: scope, pattern: pattern, position: page.cursor))
    }

    func readDetail(_ request: DetailRequest) async throws -> RedisInspection {
        try await useClient {
            try await $0.inspect(request.key, position: request.position, afterStreamID: request.afterStreamID,
                                 expectedType: request.expectedType)
        }
    }

    func executeQuery(_ command: RedisConsoleCommand) async throws -> RedisReply {
        let reply = try await useClient { try await $0.run(command) }
        if command.writesData { scanScope = UUID() }
        return reply
    }

    func performOperation(_ mutation: RedisMutation) async throws -> RedisReply {
        let reply = try await useClient { try await $0.mutate(mutation) }
        scanScope = UUID()
        return reply
    }

    private func useClient<T: Sendable>(_ request: @MainActor (RedisClient) async throws -> T) async throws -> T {
        guard let client else { throw ConnectorSessionError.closed }
        try Task.checkCancellation()
        let result = try await request(client)
        try Task.checkCancellation()
        guard self.client != nil else { throw ConnectorSessionError.closed }
        return result
    }
}
