import Foundation
import Observation
import WorkbenchCore

@Observable @MainActor final class RedisWorkbenchSession {
    private(set) var profile: ServiceProfile?
    private(set) var context = UUID()
    private(set) var ready = false
    private(set) var busy = false
    private(set) var error: String?
    private(set) var message: String?
    private(set) var page: ConnectorPage<Data, RedisConnectorSession.Cursor>?
    private(set) var scanPattern: Data?
    private(set) var selectedKey: Data?
    private(set) var inspection: RedisInspection?
    private(set) var inspectionRevision = UUID()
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
        ready = false
        busy = false
        error = nil
        message = nil
        database = 0
        overview = nil
        recentDatabases = []
        clearDatabaseContext()
    }

    func selectDatabase(_ id: Int) async {
        guard id != database else { return }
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

    func scan(_ pattern: Data?, next: Bool) async {
        let cursor: RedisConnectorSession.Cursor?
        if next {
            guard let next = page?.next, pattern == scanPattern else { return }
            cursor = next
        } else { cursor = nil }
        await perform { client in
            let page = try await client.listObjects(pattern, after: cursor)
            guard self.client === client else { return }
            self.page = page
            self.scanPattern = pattern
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
            } catch {
                if self.client === client { self.clearInspection() }
                throw error
            }
        }
    }

    func run(_ command: RedisConsoleCommand, in context: UUID, confirmed: Bool = false) async {
        guard context == self.context, !command.writesData || confirmed else { return }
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
        inspectionRevision = UUID()
    }

    private func clearBrowser() {
        page = nil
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

    func selectDatabase(_ database: Int) async throws {
        try await useClient { try await $0.selectDatabase(database) }
        scanScope = UUID()
    }

    func overview() async throws -> RedisOverview { try await useClient { try await $0.overview() } }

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
