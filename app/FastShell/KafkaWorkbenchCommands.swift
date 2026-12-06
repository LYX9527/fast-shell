import Foundation
import WorkbenchCore

struct KafkaConnector: Connector {
    static let id = ConnectorID(rawValue: "kafka")

    @MainActor func connect(_ connection: KafkaConnection, credential: String?) async throws -> KafkaWorkbenchCommands {
        let commands = KafkaWorkbenchCommands(connection: connection, password: credential)
        do {
            try await commands.loadInitialHealth()
            return commands
        } catch {
            commands.close()
            throw error
        }
    }
}

/// Maps SDK operations to the Kafka worker's operation names and field order.
@MainActor final class KafkaWorkbenchCommands: ObjectTreeSession, ObjectDetailSession, QuerySession, OperationSession {
    enum Listing: String, Sendable {
        case health, topics, groups

        static func page(from rows: [KafkaRow]) -> ConnectorPage<KafkaRow, Never> {
            // Older workers send only data rows; the optional marker is validated by KafkaWire.
            let limited = rows.last?.kind == "limited"
            return .init(items: limited ? Array(rows.dropLast()) : rows, limited: limited)
        }
    }

    enum DetailKind: Sendable {
        case group, configs, partitions
    }

    enum Mutation: ConnectorOperation {
        case createTopic(String, partitions: Int32, replicas: Int16)
        case deleteTopic(String)
        case deleteGroup(String)
        case publish(String, partition: String, key: Data?, value: Data?)

        var effect: ConnectorOperationEffect {
            switch self {
            case .deleteTopic, .deleteGroup: .destructive
            case .createTopic, .publish: .modifies
            }
        }
    }

    struct DetailRequest: Sendable { let kind: DetailKind; let name: String }
    struct Query: Sendable {
        let topic: String
        let settings: KafkaReceiveSettings
        let cursors: [Int: Int64]
    }

    struct ReceiveBatch: Sendable {
        let cursors: [Int: Int64]
        let records: [KafkaRecord]
    }

    private var client: KafkaClient?
    private var workers: [UUID: Task<[KafkaRow], Error>] = [:]
    private(set) var initialHealth: [KafkaRow] = []

    init(connection: KafkaConnection, password: String?) {
        client = KafkaClient(connection: connection, password: password)
    }

    fileprivate func loadInitialHealth() async throws { initialHealth = try await listObjects(.health, after: nil).items }

    func close() {
        client = nil
        for worker in workers.values { worker.cancel() }
        workers.removeAll()
    }

    private func request(_ operation: String, _ arguments: [Data] = []) async throws -> [KafkaRow] {
        guard let client else { throw ConnectorSessionError.closed }
        try Task.checkCancellation()
        let id = UUID()
        let worker = Task { try await client.request(operation, arguments) }
        workers[id] = worker
        defer { workers[id] = nil }
        let rows = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        try Task.checkCancellation()
        guard self.client != nil else { throw ConnectorSessionError.closed }
        return rows
    }

    func listObjects(_ listing: Listing, after cursor: Never?) async throws -> ConnectorPage<KafkaRow, Never> {
        Listing.page(from: try await request(listing.rawValue))
    }

    func readDetail(_ detail: DetailRequest) async throws -> [KafkaRow] {
        let operation = switch detail.kind {
        case .group: "group"
        case .configs: "configs"
        case .partitions: "topic"
        }
        return try await request(operation, [Data(detail.name.utf8)])
    }

    func executeQuery(_ query: Query) async throws -> ReceiveBatch {
        let settings = query.settings, cursors = query.cursors
        let arguments = [query.topic, settings.partition, settings.start.rawValue, settings.position, String(settings.max)].map { Data($0.utf8) }
        let cursor = Data(cursors.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",").utf8)
        let rows = try await request("receive", arguments + [cursor])
        var next: [Int: Int64] = [:]
        var fresh: [KafkaRecord] = []
        for row in rows {
            if row.kind == "cursor", row.fields.count == 2, let partition = Int(row.text(0)), partition >= 0,
               let offset = Int64(row.text(1)), offset >= 0, next.updateValue(offset, forKey: partition) == nil {
                continue
            }
            if let record = KafkaRecord(row) { fresh.append(record); continue }
            throw KafkaReceiveProtocolError()
        }
        guard !next.isEmpty, fresh.allSatisfy({ record in
            next[record.id.partition].map { $0 > record.id.offset } ?? false
        }) else { throw KafkaReceiveProtocolError() }
        return ReceiveBatch(cursors: next, records: fresh)
    }

    func schema(_ id: UInt32) async throws -> String? {
        let rows = try await request("schema", [Data(String(id).utf8)])
        return rows.first { $0.kind == "schema" }?.text(0)
    }

    func performOperation(_ mutation: Mutation) async throws -> [KafkaRow] {
        switch mutation {
        case let .createTopic(name, partitions, replicas):
            try await request("createTopic", [name, String(partitions), String(replicas)].map { Data($0.utf8) })
        case let .deleteTopic(name):
            try await request("deleteTopic", [Data(name.utf8)])
        case let .deleteGroup(name):
            try await request("deleteGroup", [Data(name.utf8)])
        case let .publish(topic, partition, key, value):
            try await request("produce", [topic, partition, String(key == nil), String(value == nil)].map { Data($0.utf8) }
                                     + [key ?? Data(), value ?? Data()])
        }
    }
}

enum KafkaStart: String, CaseIterable, Sendable {
    case earliest, latest, time, offset

    var title: LocalizedStringResource {
        switch self {
        case .earliest: "最早"
        case .latest: "最新"
        case .time: "日期时间"
        case .offset: "偏移量"
        }
    }
}

struct KafkaRecord: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        let partition: Int
        let offset: Int64
    }

    let id: ID
    let timestamp: Date?
    let key: Data?
    let value: Data?
    let headers: String
    var retainedBytes: Int { (key?.count ?? 0) + (value?.count ?? 0) + headers.utf8.count + 128 }

    init?(_ row: KafkaRow) {
        guard row.kind == "record", row.fields.count >= 8,
              let partition = Int(row.text(0)), let offset = Int64(row.text(1)) else { return nil }
        id = .init(partition: partition, offset: offset)
        timestamp = Int64(row.text(2)).flatMap { $0 >= 0 ? Date(timeIntervalSince1970: Double($0) / 1000) : nil }
        key = row.text(5) == "true" ? nil : row.fields[3]
        value = row.text(6) == "true" ? nil : row.fields[4]
        headers = row.text(7)
    }

    static func schemaID(in bytes: Data?) -> UInt32? {
        guard let bytes, bytes.count >= 5, bytes.first == 0 else { return nil }
        let id = bytes.dropFirst().prefix(4).reduce(UInt32.zero) { ($0 << 8) | UInt32($1) }
        return id <= UInt32(Int32.max) ? id : nil
    }
}

struct KafkaReceiveSettings: Equatable, Sendable {
    let partition: String
    let start: KafkaStart
    let position: String
    let max: Int
}

private struct KafkaReceiveProtocolError: LocalizedError {
    var errorDescription: String? { WorkbenchLocalization.string("没有收到有效的 Kafka 分区游标；已保留上次收到的消息。") }
}
