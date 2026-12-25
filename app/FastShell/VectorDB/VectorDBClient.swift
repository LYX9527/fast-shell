import CoreFoundation
import Foundation
import WorkbenchConnectors
import WorkbenchCore

/// Strictly `Sendable` JSON value representation for Swift 6 concurrency safety.
enum VectorJSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([VectorJSONValue])
    case object([String: VectorJSONValue])

    init(foundation: Any) {
        switch foundation {
        case is NSNull:
            self = .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else if let signed = Int64(number.stringValue) {
                self = .int(signed)
            } else if let unsigned = UInt64(number.stringValue) {
                self = .uint(unsigned)
            } else {
                self = .double(number.doubleValue)
            }
        case let text as String:
            self = .string(text)
        case let list as [Any]:
            self = .array(list.map(Self.init(foundation:)))
        case let dict as [String: Any]:
            self = .object(dict.mapValues(Self.init(foundation:)))
        default:
            self = .string(String(describing: foundation))
        }
    }

    var foundationObject: Any {
        switch self {
        case .null: NSNull()
        case let .bool(v): v
        case let .int(v): v
        case let .uint(v): v
        case let .double(v): v
        case let .string(v): v
        case let .array(items): items.map(\.foundationObject)
        case let .object(dict): dict.mapValues(\.foundationObject)
        }
    }

    var stringValue: String? {
        if case let .string(v) = self { return v }
        return nil
    }

    var int64Value: Int64? {
        switch self {
        case let .int(v): return v
        case let .uint(v): return Int64(exactly: v)
        case let .double(v): return Int64(exactly: v)
        case let .string(s): return Int64(s)
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case let .double(v): return v
        case let .int(v): return Double(v)
        case let .uint(v): return Double(v)
        case let .string(s): return Double(s)
        default: return nil
        }
    }

    var boolValue: Bool? {
        switch self {
        case let .bool(v): return v
        case let .string(s):
            if s.lowercased() == "true" { return true }
            if s.lowercased() == "false" { return false }
            return nil
        default: return nil
        }
    }

    var arrayValue: [VectorJSONValue]? {
        if case let .array(v) = self { return v }
        return nil
    }

    var objectValue: [String: VectorJSONValue]? {
        if case let .object(v) = self { return v }
        return nil
    }

    func prettyJSON() -> String {
        guard JSONSerialization.isValidJSONObject(foundationObject),
              let data = try? JSONSerialization.data(withJSONObject: foundationObject, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return arrayValue != nil || objectValue != nil ? "null" : displayText()
        }
        return text
    }

    func compactJSON() -> String {
        guard JSONSerialization.isValidJSONObject(foundationObject),
              let data = try? JSONSerialization.data(withJSONObject: foundationObject, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return arrayValue != nil || objectValue != nil ? "null" : displayText()
        }
        return text
    }

    func displayText() -> String {
        switch self {
        case .null: return "NULL"
        case let .bool(v): return v ? "true" : "false"
        case let .int(v): return String(v)
        case let .uint(v): return String(v)
        case let .double(v): return String(v)
        case let .string(v): return v
        case let .array(items):
            if items.count > 16, items.allSatisfy({ $0.isNumeric }) {
                let head = items.prefix(4).map { $0.shortNumber }.joined(separator: ", ")
                return "[\(head), …] (\(items.count)D)"
            }
            return compactJSON()
        case .object:
            return compactJSON()
        }
    }

    private var isNumeric: Bool {
        switch self {
        case .int, .uint, .double: true
        default: false
        }
    }

    private var shortNumber: String {
        switch self {
        case let .int(v): String(v)
        case let .uint(v): String(v)
        case let .double(v): String(format: "%.4g", v)
        default: displayText()
        }
    }

    func toGridCell() -> TabularCell {
        switch self {
        case .null:
            return TabularCell(kind: .null, value: "")
        case let .int(v):
            return TabularCell(kind: .number, value: String(v))
        case let .uint(v):
            return TabularCell(kind: .number, value: String(v))
        case let .double(v):
            return TabularCell(kind: .number, value: String(v))
        case let .bool(v):
            return TabularCell(kind: .text, value: v ? "true" : "false")
        case let .string(v):
            return TabularCell(kind: .text, value: v)
        case .array, .object:
            let text = displayText()
            if text.utf8.count > JDBCGridLimits.cellBytes {
                return TabularCell(kind: .oversized, value: String(text.prefix(2048)))
            }
            return TabularCell(kind: .text, value: text)
        }
    }
}

enum VectorPrimaryKey: Equatable, Hashable, Sendable {
    case int64(Int64)
    case uint64(UInt64)
    case string(String)

    var display: String {
        switch self {
        case let .int64(v): String(v)
        case let .uint64(v): String(v)
        case let .string(v): v
        }
    }
}

struct VectorFieldSchema: Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let dataType: String
    let isPrimary: Bool
    let autoID: Bool
    let isVector: Bool
    let dimension: Int?
    let maxLength: Int?
    let description: String
}

struct VectorIndexInfo: Identifiable, Hashable, Sendable {
    var id: String { "\(fieldName):\(indexName)" }
    let indexName: String
    let fieldName: String
    let indexType: String
    let metricType: String
    let params: [String: String]
}

struct VectorCollectionDetail: Equatable, Sendable {
    let database: String
    let name: String
    let description: String
    let loadState: String
    let rowCount: Int64?
    let shardsNum: Int?
    let enableDynamicField: Bool
    let fields: [VectorFieldSchema]
    let indexes: [VectorIndexInfo]
    let partitions: [String]
    let rawJSON: String
    var maximumBrowseWindow: Int? = nil

    var primaryKeyField: VectorFieldSchema? {
        let keys = fields.filter(\.isPrimary)
        return keys.count == 1 ? keys.first : nil
    }
    var vectorFields: [VectorFieldSchema] { fields.filter(\.isVector) }
    var scalarFields: [VectorFieldSchema] { fields.filter { !$0.isVector } }
    var isLoaded: Bool {
        let lower = loadState.lowercased()
        return lower == "loaded" || lower == "loadstateloaded" || lower == "green" || lower == "yellow" || lower == "ready"
    }

    func loadStateLabel(locale: Locale) -> String {
        let lower = loadState.lowercased()
        if lower == "loaded" || lower == "loadstateloaded" { return WorkbenchLocalization.string("已加载", locale: locale) }
        if lower == "loading" || lower == "loadstateloading" { return WorkbenchLocalization.string("加载中", locale: locale) }
        if lower == "notload" || lower == "loadstatenotload" || lower == "unloaded" { return WorkbenchLocalization.string("未加载", locale: locale) }
        if lower == "green" { return WorkbenchLocalization.string("正常 (green)", locale: locale) }
        if lower == "yellow" { return WorkbenchLocalization.string("优化中 (yellow)", locale: locale) }
        if lower == "grey" { return WorkbenchLocalization.string("等待中 (grey)", locale: locale) }
        if lower == "red" { return WorkbenchLocalization.string("异常 (red)", locale: locale) }
        if lower == "ready" { return WorkbenchLocalization.string("就绪", locale: locale) }
        return loadState.isEmpty ? WorkbenchLocalization.string("未知", locale: locale) : loadState
    }

    func metricType(for vectorField: String) -> String? {
        indexes.first(where: { $0.fieldName == vectorField })?.metricType
    }
}

struct VectorEntityRow: Identifiable, Sendable {
    let id: String
    let primaryKeyValue: VectorPrimaryKey?
    let distance: Double?
    let fields: [String: VectorJSONValue]
    let rawJSON: String
}

struct VectorQueryResult: Sendable {
    let id = UUID()
    let columns: [String]
    let rows: [VectorEntityRow]
    let gridResult: TabularResult
    let hasMore: Bool
    let nextCursor: VectorPrimaryKey?
    let latencyMs: Int
    let requestPreview: String
    let reachedBrowseWindow: Int?

    init(columns: [String], rows: [VectorEntityRow], gridResult: TabularResult, hasMore: Bool,
         nextCursor: VectorPrimaryKey? = nil, latencyMs: Int, requestPreview: String, reachedBrowseWindow: Int? = nil) {
        self.columns = columns
        self.rows = rows
        self.gridResult = gridResult
        self.hasMore = hasMore
        self.nextCursor = nextCursor
        self.latencyMs = latencyMs
        self.requestPreview = requestPreview
        self.reachedBrowseWindow = reachedBrowseWindow
    }
}

struct VectorBrowseRequest: Equatable, Sendable {
    var filter: String = ""
    var limit: Int = 50
    var offset: Int = 0
    /// Cursor-based pagination token used by engines like Qdrant (`next_page_offset`).
    var cursor: VectorPrimaryKey? = nil
    var includeVectors: Bool = false
}

struct VectorSearchRequest: Equatable, Sendable {
    var collection: String = ""
    var vectorField: String = ""
    var vectorText: String = ""
    var filter: String = ""
    var limit: Int = 10
    var offset: Int = 0
    var includeVectors: Bool = false
}

struct VectorCreateCollectionRequest: Equatable, Sendable {
    var database: String
    var collectionName: String
    var dimension: Int
    var metricType: String
    var primaryFieldName: String
    var vectorFieldName: String
    var idType: String
    var autoID: Bool
    var enableDynamicField: Bool
}

enum VectorInputParser {
    /// Parses a vector from JSON array (`[0.1, -0.2, 0.3]`) or comma/whitespace-separated numbers.
    static func parse(_ input: String, expectedDimension: Int? = nil) throws -> [Double] {
        var trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw VectorDBError(WorkbenchLocalization.string("请输入查询向量，例如 [0.1, -0.2, 0.3]。"))
        }
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        let separators = CharacterSet(charactersIn: ",; \t\r\n")
        let tokens = trimmed.components(separatedBy: separators).filter { !$0.isEmpty }
        guard !tokens.isEmpty else {
            throw VectorDBError(WorkbenchLocalization.string("查询向量不能为空。"))
        }
        guard tokens.count <= 65_536 else {
            throw VectorDBError(WorkbenchLocalization.string("向量维度超过上限（65536）。"))
        }
        var values: [Double] = []
        values.reserveCapacity(tokens.count)
        for (index, token) in tokens.enumerated() {
            guard let number = Double(token), number.isFinite else {
                throw VectorDBError(WorkbenchLocalization.string("第 \(index + 1) 个向量分量无效：「\(token)」。请填写有限浮点数。"))
            }
            values.append(number)
        }
        if let expectedDimension, expectedDimension > 0, values.count != expectedDimension {
            throw VectorDBError(WorkbenchLocalization.string("向量维度不匹配：当前输入 \(values.count) 维，目标字段要求 \(expectedDimension) 维。"))
        }
        return values
    }

    static func countDimensions(_ input: String) -> Int? {
        try? parse(input, expectedDimension: nil).count
    }

    /// Generates a unit-normalized random float vector for quick ANN search testing.
    static func randomVector(dimension: Int) -> String {
        let dim = max(1, min(dimension, 32_768))
        var raw = (0..<dim).map { _ in Double.random(in: -1.0...1.0) }
        let norm = sqrt(raw.reduce(0) { $0 + $1 * $1 })
        if norm > 0 { raw = raw.map { $0 / norm } }
        let formatted = raw.map { String(format: "%.5f", $0) }.joined(separator: ", ")
        return "[\(formatted)]"
    }

    /// Parses user JSON input for inserting one object or an array of objects.
    static func parseInsertJSON(_ input: String) throws -> [[String: VectorJSONValue]] {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            throw VectorDBError(WorkbenchLocalization.string("请输入有效的 JSON 对象或 JSON 对象数组。"))
        }
        let parsed: Any
        do { parsed = try JSONSerialization.jsonObject(with: data) }
        catch { throw VectorDBError(WorkbenchLocalization.string("JSON 格式错误：\(error.localizedDescription)")) }
        if let single = parsed as? [String: Any] {
            return [single.mapValues(VectorJSONValue.init(foundation:))]
        }
        if let list = parsed as? [[String: Any]], !list.isEmpty {
            return list.map { $0.mapValues(VectorJSONValue.init(foundation:)) }
        }
        throw VectorDBError(WorkbenchLocalization.string("插入数据必须是非空的 JSON 对象 `{...}` 或对象数组 `[{...}]`。"))
    }
}

protocol VectorDBClient: Sendable {
    func testConnection() async throws
    func listDatabases() async throws -> [String]
    func listCollections(in database: String) async throws -> [String]
    func describeCollection(_ name: String, in database: String) async throws -> VectorCollectionDetail
    func loadCollection(_ name: String, in database: String) async throws
    func releaseCollection(_ name: String, in database: String) async throws
    func createCollection(_ request: VectorCreateCollectionRequest) async throws
    func dropCollection(_ name: String, in database: String) async throws
    func queryEntities(collection: String, in database: String, request: VectorBrowseRequest,
                       detail: VectorCollectionDetail?) async throws -> VectorQueryResult
    func searchVectors(in database: String, request: VectorSearchRequest,
                       detail: VectorCollectionDetail?) async throws -> VectorQueryResult
    func insertEntities(collection: String, in database: String,
                        rows: [[String: VectorJSONValue]], detail: VectorCollectionDetail?) async throws -> Int
    func deleteEntities(collection: String, in database: String,
                        primaryKeys: [VectorPrimaryKey], detail: VectorCollectionDetail?) async throws -> Int
    func close() async
}

struct VectorCollectionKey: Hashable, Sendable {
    let database: String
    let name: String
}

struct VectorConnector: Connector {
    static let id = ConnectorID(rawValue: "vector")

    enum Configuration: Sendable { case browse(VectorDBProfile), verify(VectorDBProfile) }

    @MainActor func connect(_ configuration: Configuration, credential: String) async throws -> VectorConnectorSession {
        var profile = switch configuration {
        case .browse(let value), .verify(let value): value
        }
        var tunnelLease: SSHTunnelBroker.Lease?
        if let sshID = profile.sshProfileID {
            let lease = try await SSHTunnelBroker.shared.acquire(
                sshProfileID: sshID,
                remoteHost: profile.host,
                remotePort: profile.port,
                label: "VectorDB · \(profile.name)"
            )
            tunnelLease = lease
            profile.runtimeTunnelLocalPort = lease.localPort
        }
        let client: any VectorDBClient = switch profile.engine {
        case .milvus: MilvusClient(profile: profile, secret: credential)
        case .qdrant: QdrantClient(profile: profile, secret: credential)
        case .weaviate: WeaviateClient(profile: profile, secret: credential)
        case .pgvector: PGVectorClient(profile: profile, secret: credential)
        case .elasticsearch: ElasticsearchClient(profile: profile, secret: credential)
        case .chroma: ChromaClient(profile: profile, secret: credential)
        case .pinecone: PineconeClient(profile: profile, secret: credential)
        }
        let session = VectorConnectorSession(profile, client: client, tunnelLease: tunnelLease)
        do {
            switch configuration {
            case .browse: try await session.loadInitialTree()
            case .verify: try await client.testConnection()
            }
            try Task.checkCancellation()
            return session
        } catch {
            await session.close()
            throw error
        }
    }
}

@MainActor final class VectorConnectorSession: ObjectTreeSession, ObjectDetailSession, QuerySession, OperationSession {
    enum TreeRequest: Sendable { case databases, collections(String) }
    enum Query: Sendable {
        case browse(collection: String, database: String, request: VectorBrowseRequest, detail: VectorCollectionDetail?)
        case search(database: String, request: VectorSearchRequest, detail: VectorCollectionDetail?)
    }
    enum Operation: ConnectorOperation {
        case load(VectorCollectionKey), release(VectorCollectionKey)
        case create(VectorCreateCollectionRequest), drop(VectorCollectionKey)
        case insert(VectorCollectionKey, rows: [[String: VectorJSONValue]], detail: VectorCollectionDetail?)
        case delete(VectorCollectionKey, primaryKeys: [VectorPrimaryKey], detail: VectorCollectionDetail?)

        var effect: ConnectorOperationEffect {
            switch self {
            case .drop, .delete: .destructive
            case .load, .release, .create, .insert: .modifies
            }
        }
    }

    private var client: (any VectorDBClient)?
    private var tunnelLease: SSHTunnelBroker.Lease?
    private let pinnedDatabase: String?
    private(set) var initial: (databases: [String], collections: [String]) = ([], [])

    init(_ profile: VectorDBProfile, client: any VectorDBClient, tunnelLease: SSHTunnelBroker.Lease? = nil) {
        pinnedDatabase = profile.isServer ? nil : (profile.database.isEmpty ? profile.engine.defaultDatabase : profile.database)
        self.client = client
        self.tunnelLease = tunnelLease
    }

    func loadInitialTree() async throws {
        let databases = try await listObjects(.databases, after: nil).items
        let collections = if let first = databases.first { try await listObjects(.collections(first), after: nil).items } else { [String]() }
        initial = (databases, collections)
    }

    func close() async {
        let lease = tunnelLease
        tunnelLease = nil
        defer { lease?.release() }
        guard let client else { return }
        self.client = nil
        await client.close()
    }

    func listObjects(_ request: TreeRequest, after cursor: Never?) async throws -> ConnectorPage<String, Never> {
        let items = try await useClient { client in
            switch request {
            case .databases:
                if let pinnedDatabase { [pinnedDatabase] } else { try await client.listDatabases() }
            case .collections(let db): try await client.listCollections(in: db)
            }
        }
        return ConnectorPage(items: items)
    }

    func readDetail(_ key: VectorCollectionKey) async throws -> VectorCollectionDetail {
        try await useClient { try await $0.describeCollection(key.name, in: key.database) }
    }

    func executeQuery(_ query: Query) async throws -> VectorQueryResult {
        try await useClient { client in
            switch query {
            case let .browse(collection, database, request, detail):
                try await client.queryEntities(collection: collection, in: database, request: request, detail: detail)
            case let .search(database, request, detail):
                try await client.searchVectors(in: database, request: request, detail: detail)
            }
        }
    }

    // Only record mutations return a count; collection actions return nil.
    func performOperation(_ operation: Operation) async throws -> Int? {
        try await useClient { client in
            switch operation {
            case .load(let key): try await client.loadCollection(key.name, in: key.database); return nil
            case .release(let key): try await client.releaseCollection(key.name, in: key.database); return nil
            case .create(let request): try await client.createCollection(request); return nil
            case .drop(let key): try await client.dropCollection(key.name, in: key.database); return nil
            case let .insert(key, rows, detail):
                return try await client.insertEntities(collection: key.name, in: key.database, rows: rows, detail: detail)
            case let .delete(key, keys, detail):
                return try await client.deleteEntities(collection: key.name, in: key.database, primaryKeys: keys, detail: detail)
            }
        }
    }

    private func useClient<T: Sendable>(_ request: @MainActor (any VectorDBClient) async throws -> T) async throws -> T {
        guard let client else { throw ConnectorSessionError.closed }
        try Task.checkCancellation()
        let response = try await request(client)
        try Task.checkCancellation()
        guard self.client != nil else { throw ConnectorSessionError.closed }
        return response
    }
}
