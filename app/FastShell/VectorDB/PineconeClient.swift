import Foundation
import WorkbenchConnectors
import WorkbenchCore

/// Native Swift HTTP REST client for Pinecone Data Plane API (`/describe_index_stats`,
/// `/query`, `/vectors/upsert`, `/vectors/delete`, `/vectors/list`, `/vectors/fetch`),
/// mapping Pinecone Namespaces as Collections and supporting SSH tunneling with SNI preservation.
actor PineconeClient: VectorDBClient {
    static let defaultNamespaceLabel = "(default)"
    static let vectorFieldName = "values"

    private let profile: VectorDBProfile
    private let apiKey: String
    private let session: URLSession
    private var cachedDimension: Int?

    init(profile: VectorDBProfile, secret: String, configuration: URLSessionConfiguration? = nil) {
        self.profile = profile
        self.apiKey = secret
        self.session = VectorDBHTTP.makeSession(profile: profile, configuration: configuration)
    }

    func close() async {
        session.invalidateAndCancel()
    }

    func testConnection() async throws {
        _ = try await fetchStats()
    }

    func listDatabases() async throws -> [String] {
        _ = try await fetchStats()
        return ["default"]
    }

    func listCollections(in database: String) async throws -> [String] {
        let stats = try await fetchStats()
        let namespacesObj = stats["namespaces"]?.objectValue ?? [:]
        var names = namespacesObj.keys.map { $0.isEmpty ? Self.defaultNamespaceLabel : $0 }
        if !names.contains(Self.defaultNamespaceLabel) {
            names.insert(Self.defaultNamespaceLabel, at: 0)
        }
        return Array(Set(names)).sorted { lhs, rhs in
            if lhs == Self.defaultNamespaceLabel { return true }
            if rhs == Self.defaultNamespaceLabel { return false }
            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
    }

    func describeCollection(_ name: String, in database: String) async throws -> VectorCollectionDetail {
        let stats = try await fetchStats()
        let dim = stats["dimension"]?.int64Value.map(Int.init) ?? cachedDimension
        if let dim { cachedDimension = dim }
        let rawNS = wireNamespace(name)
        let nsStats = stats["namespaces"]?.objectValue?[rawNS]?.objectValue
        let vectorCount = nsStats?["vectorCount"]?.int64Value ?? (rawNS.isEmpty ? stats["totalVectorCount"]?.int64Value : 0)

        let fields: [VectorFieldSchema] = [
            VectorFieldSchema(
                name: "id",
                dataType: "String",
                isPrimary: true,
                autoID: false,
                isVector: false,
                dimension: nil,
                maxLength: 512,
                description: "Pinecone Vector ID"
            ),
            VectorFieldSchema(
                name: Self.vectorFieldName,
                dataType: "DenseVector",
                isPrimary: false,
                autoID: false,
                isVector: true,
                dimension: dim,
                maxLength: nil,
                description: "Pinecone Dense Vector"
            )
        ]

        let indexes: [VectorIndexInfo] = [
            VectorIndexInfo(
                indexName: "pinecone",
                fieldName: Self.vectorFieldName,
                indexType: "Serverless / Pod",
                metricType: "SCORE",
                params: [:]
            )
        ]

        return VectorCollectionDetail(
            database: database,
            name: name,
            description: "Namespace: \(rawNS.isEmpty ? "(empty)" : rawNS)",
            loadState: "ready",
            rowCount: vectorCount,
            shardsNum: nil,
            enableDynamicField: true,
            fields: fields,
            indexes: indexes,
            partitions: [],
            rawJSON: VectorJSONValue.object(stats).prettyJSON()
        )
    }

    func loadCollection(_ name: String, in database: String) async throws {}
    func releaseCollection(_ name: String, in database: String) async throws {}

    func createCollection(_ request: VectorCreateCollectionRequest) async throws {
        // Pinecone namespaces are created lazily upon first vector upsert.
        let clean = request.collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            throw VectorDBError(WorkbenchLocalization.string("请输入有效的 Pinecone Namespace 名称。"))
        }
    }

    func dropCollection(_ name: String, in database: String) async throws {
        let ns = wireNamespace(name)
        _ = try await sendJSON(method: "POST", path: "/vectors/delete", body: [
            "deleteAll": true,
            "namespace": ns
        ])
    }

    func queryEntities(
        collection: String,
        in database: String,
        request: VectorBrowseRequest,
        detail: VectorCollectionDetail?
    ) async throws -> VectorQueryResult {
        let start = ContinuousClock.now
        let ns = wireNamespace(collection)
        let limit = max(1, min(request.limit, 100))

        // Try Serverless /vectors/list + /vectors/fetch first; fallback to zero-vector /query
        var listItems = [URLQueryItem(name: "limit", value: String(limit))]
        if !ns.isEmpty { listItems.append(URLQueryItem(name: "namespace", value: ns)) }
        if let token = request.cursor?.display, !token.isEmpty {
            listItems.append(URLQueryItem(name: "paginationToken", value: token))
        }

        if request.filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let listed = try? await sendJSON(method: "GET", path: "/vectors/list", queryItems: listItems),
           let vecArr = listed.objectValue?["vectors"]?.arrayValue {
            let ids = vecArr.compactMap { $0.objectValue?["id"]?.stringValue }
            let nextToken = listed.objectValue?["pagination"]?.objectValue?["next"]?.stringValue
            if ids.isEmpty {
                let ms = Self.elapsedMs(since: start)
                return VectorQueryResult(
                    columns: ["id"],
                    rows: [],
                    gridResult: TabularResult(columns: ["id"], rows: [], truncated: false, updates: -1),
                    hasMore: false,
                    latencyMs: ms,
                    requestPreview: "GET /vectors/list"
                )
            }
            var fetchItems = ids.map { URLQueryItem(name: "ids", value: $0) }
            if !ns.isEmpty { fetchItems.append(URLQueryItem(name: "namespace", value: ns)) }
            let fetched = try await sendJSON(method: "GET", path: "/vectors/fetch", queryItems: fetchItems)
            let vectorsMap = fetched.objectValue?["vectors"]?.objectValue ?? [:]
            let orderedRecords: [VectorJSONValue] = ids.compactMap { vectorsMap[$0] }
            let ms = Self.elapsedMs(since: start)
            let nextCursor: VectorPrimaryKey? = (nextToken?.isEmpty == false) ? .string(nextToken!) : nil
            return Self.buildMatchesResult(
                matches: orderedRecords,
                includeScore: false,
                includeVectors: request.includeVectors,
                nextCursor: nextCursor,
                latencyMs: ms,
                preview: "GET /vectors/list + /vectors/fetch"
            )
        }

        // Fallback: query using unit probe vector with optional metadata filter
        let dim = detail?.vectorFields.first?.dimension ?? cachedDimension ?? 1536
        var probe = [Double](repeating: 0.0, count: max(1, dim))
        probe[0] = 1.0
        var body: [String: Any] = [
            "namespace": ns,
            "vector": probe,
            "topK": limit,
            "includeMetadata": true,
            "includeValues": request.includeVectors
        ]
        let trimmedFilter = request.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFilter.isEmpty {
            guard let fData = trimmedFilter.data(using: .utf8),
                  let fObj = try? JSONSerialization.jsonObject(with: fData) as? [String: Any] else {
                throw VectorDBError(WorkbenchLocalization.string("Pinecone 过滤条件需为合法 JSON 对象，例如 {\"genre\": {\"$eq\": \"drama\"}}。"))
            }
            body["filter"] = fObj
        }
        let res = try await sendJSON(method: "POST", path: "/query", body: body)
        let matches = res.objectValue?["matches"]?.arrayValue ?? []
        let ms = Self.elapsedMs(since: start)
        return Self.buildMatchesResult(
            matches: matches,
            includeScore: true,
            includeVectors: request.includeVectors,
            nextCursor: nil,
            latencyMs: ms,
            preview: "POST /query"
        )
    }

    func searchVectors(
        in database: String,
        request: VectorSearchRequest,
        detail: VectorCollectionDetail?
    ) async throws -> VectorQueryResult {
        let start = ContinuousClock.now
        let expectedDim = detail?.vectorFields.first?.dimension ?? cachedDimension
        let vec = try VectorInputParser.parse(request.vectorText, expectedDimension: expectedDim)
        let ns = wireNamespace(request.collection)
        var body: [String: Any] = [
            "namespace": ns,
            "vector": vec,
            "topK": max(1, min(request.limit, 1000)),
            "includeMetadata": true,
            "includeValues": request.includeVectors
        ]
        let trimmedFilter = request.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFilter.isEmpty {
            guard let fData = trimmedFilter.data(using: .utf8),
                  let fObj = try? JSONSerialization.jsonObject(with: fData) as? [String: Any] else {
                throw VectorDBError(WorkbenchLocalization.string("Pinecone 过滤条件需为合法 JSON 对象。"))
            }
            body["filter"] = fObj
        }
        let res = try await sendJSON(method: "POST", path: "/query", body: body)
        let matches = res.objectValue?["matches"]?.arrayValue ?? []
        let ms = Self.elapsedMs(since: start)
        return Self.buildMatchesResult(
            matches: matches,
            includeScore: true,
            includeVectors: request.includeVectors,
            nextCursor: nil,
            latencyMs: ms,
            preview: "POST /query (namespace: \(ns.isEmpty ? "(default)" : ns))"
        )
    }

    func insertEntities(
        collection: String,
        in database: String,
        rows: [[String: VectorJSONValue]],
        detail: VectorCollectionDetail?
    ) async throws -> Int {
        let ns = wireNamespace(collection)
        var vectors: [[String: Any]] = []
        for (idx, row) in rows.enumerated() {
            let id = row["id"]?.displayText() ?? UUID().uuidString
            let vecVal = row[Self.vectorFieldName] ?? row["vector"] ?? row["embedding"]
            guard let arr = vecVal?.arrayValue, !arr.isEmpty else {
                throw VectorDBError(WorkbenchLocalization.string("第 \(idx + 1) 条记录缺少向量数组字段 `values` 或 `vector`。"))
            }
            let floats: [Double] = try arr.map { item in
                guard let d = item.doubleValue, d.isFinite else {
                    throw VectorDBError(WorkbenchLocalization.string("向量分量必须是有限浮点数。"))
                }
                return d
            }
            var metadata: [String: Any] = [:]
            if let metaObj = row["metadata"]?.objectValue {
                metadata = metaObj.mapValues(\.foundationObject)
            } else {
                for (k, v) in row where !["id", "values", "vector", "embedding", "metadata"].contains(k) {
                    metadata[k] = v.foundationObject
                }
            }
            var item: [String: Any] = ["id": id, "values": floats]
            if !metadata.isEmpty { item["metadata"] = metadata }
            vectors.append(item)
        }

        let res = try await sendJSON(method: "POST", path: "/vectors/upsert", body: [
            "namespace": ns,
            "vectors": vectors
        ])
        return Int(res.objectValue?["upsertedCount"]?.int64Value ?? Int64(vectors.count))
    }

    func deleteEntities(
        collection: String,
        in database: String,
        primaryKeys: [VectorPrimaryKey],
        detail: VectorCollectionDetail?
    ) async throws -> Int {
        guard !primaryKeys.isEmpty else { return 0 }
        let ns = wireNamespace(collection)
        let ids = primaryKeys.map(\.display)
        _ = try await sendJSON(method: "POST", path: "/vectors/delete", body: [
            "namespace": ns,
            "ids": ids
        ])
        return ids.count
    }

    // MARK: - Private Helpers

    private func wireNamespace(_ label: String) -> String {
        (label == Self.defaultNamespaceLabel || label == "default") ? "" : label
    }

    private func fetchStats() async throws -> [String: VectorJSONValue] {
        let res = try await sendJSON(method: "POST", path: "/describe_index_stats", body: [:])
        guard let obj = res.objectValue else {
            throw VectorDBError(WorkbenchLocalization.string("无法解析 Pinecone Index Stats 响应，请检查 Index Host 地址与 Api-Key。"))
        }
        if let dim = obj["dimension"]?.int64Value {
            cachedDimension = Int(dim)
        }
        return obj
    }

    private func sendJSON(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: [String: Any]? = nil
    ) async throws -> VectorJSONValue {
        guard var comps = URLComponents(url: profile.baseURL, resolvingAgainstBaseURL: false) else {
            throw VectorDBError(WorkbenchLocalization.string("无效的 Pinecone Index Host 地址。"))
        }
        comps.path = path
        if !queryItems.isEmpty { comps.queryItems = queryItems }
        guard let url = comps.url else {
            throw VectorDBError(WorkbenchLocalization.string("无效的 Pinecone 请求 URL。"))
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if !apiKey.isEmpty {
            req.setValue(apiKey, forHTTPHeaderField: "Api-Key")
        }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await VectorDBHTTP.receive(session, request: req)
        guard let http = response as? HTTPURLResponse else {
            throw VectorDBError(WorkbenchLocalization.string("Pinecone 未返回有效的 HTTP 响应。"))
        }
        guard (200...299).contains(http.statusCode) else {
            let preview = String(decoding: data.prefix(400), as: UTF8.self)
            throw VectorDBError("Pinecone HTTP \(http.statusCode): \(preview)")
        }
        if data.isEmpty { return .object([:]) }
        let parsed = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return VectorJSONValue(foundation: parsed)
    }

    private static func buildMatchesResult(
        matches: [VectorJSONValue],
        includeScore: Bool,
        includeVectors: Bool,
        nextCursor: VectorPrimaryKey?,
        latencyMs: Int,
        preview: String
    ) -> VectorQueryResult {
        var columns = ["id"]
        var seen: Set<String> = ["id"]
        if includeScore {
            columns.append("score")
            seen.insert("score")
        }
        var metaCols: [String] = []
        var hasVec = false
        var rows: [VectorEntityRow] = []

        for (idx, item) in matches.enumerated() {
            guard let obj = item.objectValue else { continue }
            let idStr = obj["id"]?.stringValue ?? obj["id"]?.displayText() ?? "row-\(idx)"
            var flat: [String: VectorJSONValue] = ["id": .string(idStr)]
            let score = obj["score"]?.doubleValue
            if includeScore, let score {
                flat["score"] = .double(score)
            }
            if let metaObj = obj["metadata"]?.objectValue {
                for k in metaObj.keys.sorted() {
                    let colName = (k == "id" || k == "score") ? "metadata.\(k)" : k
                    flat[colName] = metaObj[k]
                    if seen.insert(colName).inserted { metaCols.append(colName) }
                }
            }
            if includeVectors, let vals = obj["values"], vals != .null {
                flat[vectorFieldName] = vals
                hasVec = true
            }
            rows.append(VectorEntityRow(
                id: "\(idStr)#\(idx)",
                primaryKeyValue: .string(idStr),
                distance: score,
                fields: flat,
                rawJSON: item.prettyJSON()
            ))
        }

        columns.append(contentsOf: metaCols)
        if hasVec && seen.insert(vectorFieldName).inserted {
            columns.append(vectorFieldName)
        }

        let gridRows = rows.map { r in
            columns.map { col -> TabularCell in
                guard let v = r.fields[col] else { return TabularCell(kind: .null, value: "") }
                if col == "score", let s = v.doubleValue {
                    return TabularCell(kind: .number, value: String(format: "%.6f", s))
                }
                return v.toGridCell()
            }
        }

        return VectorQueryResult(
            columns: columns,
            rows: rows,
            gridResult: TabularResult(columns: columns, rows: gridRows, truncated: nextCursor != nil, updates: -1),
            hasMore: nextCursor != nil,
            nextCursor: nextCursor,
            latencyMs: latencyMs,
            requestPreview: preview
        )
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let dur = start.duration(to: .now)
        return max(0, Int((Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15).rounded()))
    }
}
