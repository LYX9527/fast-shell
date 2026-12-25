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
        case publish(String, partition: String, key: Data?, value: Data?, headersJSON: String? = nil)
        case resetGroupOffsets(group: String, topic: String, partitionsCSV: String, mode: String, point: String)
        case alterTopicConfigs(topic: String, configsJSON: String)
        case createPartitions(topic: String, totalPartitions: Int32)

        var effect: ConnectorOperationEffect {
            switch self {
            case .deleteTopic, .deleteGroup, .resetGroupOffsets: .destructive
            case .createTopic, .publish, .alterTopicConfigs, .createPartitions: .modifies
            }
        }
    }

    struct DetailRequest: Sendable { let kind: DetailKind; let name: String }
    struct Query: Sendable {
        let topic: String
        let settings: KafkaReceiveSettings
        let cursors: [Int: Int64]
        var localSchema: KafkaLocalSchemaConfig = KafkaLocalSchemaConfig()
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
        var extra: [Data] = [cursor]
        if query.localSchema.isActive {
            extra += [
                Data(query.localSchema.kind.rawValue.utf8),
                Data(query.localSchema.schemaText.utf8),
                Data(query.localSchema.protobufMessageType.utf8)
            ]
        }
        let rows = try await request("receive", arguments + extra)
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

    func searchRecords(
        topic: String,
        partition: Int32?,
        startTimestampMs: Int64?,
        endTimestampMs: Int64?,
        query: String,
        regex: Bool,
        maxScan: Int,
        maxMatches: Int,
        localSchema: KafkaLocalSchemaConfig
    ) async throws -> KafkaSearchResult {
        guard let client else { throw ConnectorSessionError.closed }
        var params: [String: Any] = [
            "topic": topic,
            "query": query,
            "regex": regex,
            "maxScan": maxScan,
            "maxMatches": maxMatches,
            "decodeFormat": "auto"
        ]
        if let partition { params["partition"] = partition }
        if let startTimestampMs { params["startTimestampMs"] = startTimestampMs }
        if let endTimestampMs { params["endTimestampMs"] = endTimestampMs }
        if localSchema.isActive {
            params["localSchemaKind"] = localSchema.kind.rawValue
            params["localSchemaText"] = localSchema.schemaText
            params["protobufMessageType"] = localSchema.protobufMessageType
        }
        let reqData = try JSONSerialization.data(withJSONObject: params)
        let respData = try await client.requestDaemonJSON("searchRecords", paramsData: reqData)
        guard let obj = try JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
            throw KafkaClientError.transport
        }
        let rawMatches = (obj["matches"] as? [[String: Any]]) ?? []
        let matches = rawMatches.compactMap { KafkaRecord(KafkaDaemonPool.decodeRecordRow(from: $0)) }
        let scanned = (obj["scannedCount"] as? NSNumber)?.intValue ?? 0
        let duration = (obj["durationMs"] as? NSNumber)?.int64Value ?? 0
        let truncated = (obj["truncated"] as? Bool) ?? false
        return KafkaSearchResult(matches: matches, scannedCount: scanned, durationMs: duration, truncated: truncated)
    }

    func replayRecord(
        _ record: KafkaRecord,
        targetTopic: String,
        targetPartition: Int32?
    ) async throws -> (topic: String, partition: Int32, offset: Int64) {
        guard let client else { throw ConnectorSessionError.closed }
        var params: [String: Any] = [
            "targetTopic": targetTopic,
            "keyNull": record.key == nil,
            "valueNull": record.value == nil
        ]
        if let targetPartition { params["targetPartition"] = targetPartition }
        if let key = record.key { params["keyBase64"] = key.base64EncodedString() }
        if let val = record.value { params["valueBase64"] = val.base64EncodedString() }
        let headersArr: [[String: Any]] = record.headersList.map { h in
            var item: [String: Any] = ["key": h.key, "isNull": h.isNull == true]
            if h.isNull != true { item["valueBase64"] = h.valueBase64 }
            return item
        }
        if !headersArr.isEmpty { params["headers"] = headersArr }
        let reqData = try JSONSerialization.data(withJSONObject: params)
        let respData = try await client.requestDaemonJSON("replayRecord", paramsData: reqData)
        guard let obj = try JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
            throw KafkaClientError.transport
        }
        let t = (obj["topic"] as? String) ?? targetTopic
        let p = Int32((obj["partition"] as? NSNumber)?.intValue ?? 0)
        let o = (obj["offset"] as? NSNumber)?.int64Value ?? 0
        return (t, p, o)
    }

    func decodePayload(
        value: Data,
        localSchema: KafkaLocalSchemaConfig
    ) async throws -> (decodedJSON: String?, schemaFormat: String?, compression: String?, decompressedValue: String?) {
        guard let client else { throw ConnectorSessionError.closed }
        var params: [String: Any] = [
            "valueBase64": value.base64EncodedString(),
            "decodeFormat": "auto"
        ]
        if localSchema.isActive {
            params["localSchemaKind"] = localSchema.kind.rawValue
            params["localSchemaText"] = localSchema.schemaText
            params["protobufMessageType"] = localSchema.protobufMessageType
        }
        let reqData = try JSONSerialization.data(withJSONObject: params)
        let respData = try await client.requestDaemonJSON("decodePayload", paramsData: reqData)
        guard let obj = try JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
            throw KafkaClientError.transport
        }
        func nonEmpty(_ key: String) -> String? {
            guard let s = obj[key] as? String, !s.isEmpty else { return nil }
            return s
        }
        return (nonEmpty("decodedJson"), nonEmpty("schemaFormat"), nonEmpty("compression"), nonEmpty("decompressedValue"))
    }

    func performOperation(_ mutation: Mutation) async throws -> [KafkaRow] {
        switch mutation {
        case let .createTopic(name, partitions, replicas):
            return try await request("createTopic", [name, String(partitions), String(replicas)].map { Data($0.utf8) })
        case let .deleteTopic(name):
            return try await request("deleteTopic", [Data(name.utf8)])
        case let .deleteGroup(name):
            return try await request("deleteGroup", [Data(name.utf8)])
        case let .publish(topic, partition, key, value, headersJSON):
            var args = [topic, partition, String(key == nil), String(value == nil)].map { Data($0.utf8) }
                + [key ?? Data(), value ?? Data()]
            if let headersJSON, !headersJSON.isEmpty {
                args.append(Data(headersJSON.utf8))
            }
            return try await request("produce", args)
        case let .resetGroupOffsets(group, topic, partitionsCSV, mode, point):
            var args = [group, topic, partitionsCSV, mode].map { Data($0.utf8) }
            if !point.isEmpty {
                args.append(Data(point.utf8))
            }
            return try await request("resetGroupOffsets", args)
        case let .alterTopicConfigs(topic, configsJSON):
            return try await request("alterTopicConfigs", [Data(topic.utf8), Data(configsJSON.utf8)])
        case let .createPartitions(topic, totalPartitions):
            return try await request("createPartitions", [Data(topic.utf8), Data(String(totalPartitions).utf8)])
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

struct KafkaRecordHeader: Identifiable, Codable, Equatable, Sendable {
    var id: String { "\(key):\(valueBase64)" }
    let key: String
    let valueBase64: String
    let valueUtf8: String
    let isNull: Bool?
}

struct KafkaProducerHeader: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var key: String = ""
    var value: String = ""
    var encoding: String = "utf-8"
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
    let headersList: [KafkaRecordHeader]
    let decodedJSON: String?
    let decodedSchemaID: Int64?
    let schemaFormat: String?
    let compression: String?
    let decompressedValue: String?

    var retainedBytes: Int {
        (key?.count ?? 0) + (value?.count ?? 0) + headers.utf8.count
            + (decodedJSON?.utf8.count ?? 0) + (decompressedValue?.utf8.count ?? 0) + 128
    }

    init(
        id: ID,
        timestamp: Date?,
        key: Data?,
        value: Data?,
        headers: String,
        headersList: [KafkaRecordHeader],
        decodedJSON: String?,
        decodedSchemaID: Int64?,
        schemaFormat: String?,
        compression: String?,
        decompressedValue: String?
    ) {
        self.id = id
        self.timestamp = timestamp
        self.key = key
        self.value = value
        self.headers = headers
        self.headersList = headersList
        self.decodedJSON = decodedJSON
        self.decodedSchemaID = decodedSchemaID
        self.schemaFormat = schemaFormat
        self.compression = compression
        self.decompressedValue = decompressedValue
    }

    func withDecodedOverride(
        decodedJSON: String?,
        schemaFormat: String?,
        compression: String?,
        decompressedValue: String?
    ) -> KafkaRecord {
        KafkaRecord(
            id: id,
            timestamp: timestamp,
            key: key,
            value: value,
            headers: headers,
            headersList: headersList,
            decodedJSON: decodedJSON ?? self.decodedJSON,
            decodedSchemaID: decodedSchemaID,
            schemaFormat: schemaFormat ?? self.schemaFormat,
            compression: compression ?? self.compression,
            decompressedValue: decompressedValue ?? self.decompressedValue
        )
    }

    init?(_ row: KafkaRow) {
        guard row.kind == "record", row.fields.count >= 8,
              let partition = Int(row.text(0)), let offset = Int64(row.text(1)) else { return nil }
        id = .init(partition: partition, offset: offset)
        timestamp = Int64(row.text(2)).flatMap { $0 >= 0 ? Date(timeIntervalSince1970: Double($0) / 1000) : nil }
        key = row.text(5) == "true" ? nil : row.fields[3]
        value = row.text(6) == "true" ? nil : row.fields[4]
        headers = row.text(7)

        if row.fields.count >= 9, !row.fields[8].isEmpty,
           let parsed = try? JSONDecoder().decode([KafkaRecordHeader].self, from: row.fields[8]) {
            headersList = parsed
        } else {
            headersList = []
        }

        let decRaw = row.fields.count >= 10 ? row.text(9) : ""
        decodedJSON = decRaw.isEmpty ? nil : decRaw
        let sidRaw = row.fields.count >= 11 ? row.text(10) : ""
        decodedSchemaID = Int64(sidRaw)
        let fmtRaw = row.fields.count >= 12 ? row.text(11) : ""
        schemaFormat = fmtRaw.isEmpty ? nil : fmtRaw
        let compRaw = row.fields.count >= 13 ? row.text(12) : ""
        compression = compRaw.isEmpty ? nil : compRaw
        let decompRaw = row.fields.count >= 14 ? row.text(13) : ""
        decompressedValue = decompRaw.isEmpty ? nil : decompRaw
    }

    static func schemaID(in bytes: Data?) -> UInt32? {
        guard let bytes, bytes.count >= 5, bytes.first == 0 else { return nil }
        let id = bytes.dropFirst().prefix(4).reduce(UInt32.zero) { ($0 << 8) | UInt32($1) }
        return id <= UInt32(Int32.max) ? id : nil
    }
}

struct KafkaSearchResult: Sendable {
    let matches: [KafkaRecord]
    let scannedCount: Int
    let durationMs: Int64
    let truncated: Bool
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
