import Foundation
import WorkbenchConnectors
import WorkbenchCore

/// Native Swift HTTP REST client for Chroma (v2 API with seamless v1 fallback),
/// supporting SSH tunneling (`VectorDBHTTP`), custom CA / TLS, and Bearer / X-Chroma-Token auth.
actor ChromaClient: VectorDBClient {
    static let defaultVectorField = "embedding"

    private let profile: VectorDBProfile
    private let secret: String
    private let session: URLSession
    private var tenant: String = "default_tenant"
    private var collectionIDCache: [String: String] = [:]
    private var prefersV1: Bool?

    init(profile: VectorDBProfile, secret: String, configuration: URLSessionConfiguration? = nil) {
        self.profile = profile
        self.secret = secret
        self.session = VectorDBHTTP.makeSession(profile: profile, configuration: configuration)
        if !profile.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.tenant = profile.username.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func close() async {
        session.invalidateAndCancel()
    }

    func testConnection() async throws {
        _ = try await listCollections(in: effectiveDB(profile.database))
    }

    func listDatabases() async throws -> [String] {
        let db = effectiveDB(profile.database)
        _ = try await listCollections(in: db)
        return [db]
    }

    func listCollections(in database: String) async throws -> [String] {
        let db = effectiveDB(database)
        let (val, usedV1) = try await getCollectionsArray(database: db)
        prefersV1 = usedV1
        guard let arr = val.arrayValue else {
            throw VectorDBError(WorkbenchLocalization.string("无法解析 Chroma Collection 列表响应。"))
        }
        var names: [String] = []
        for item in arr {
            guard let obj = item.objectValue, let name = obj["name"]?.stringValue else { continue }
            if let id = obj["id"]?.stringValue {
                collectionIDCache["\(db)::\(name)"] = id
            }
            names.append(name)
        }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func describeCollection(_ name: String, in database: String) async throws -> VectorCollectionDetail {
        let db = effectiveDB(database)
        let (colObj, colID) = try await fetchCollectionObject(name: name, database: db)
        let basePrefix = try collectionPathPrefix(database: db)

        let countVal = try? await sendJSON(method: "GET", path: "\(basePrefix)/\(colID)/count")
        let rowCount = countVal?.int64Value

        // Sample 1 record with embeddings & metadatas to infer dimension and scalar fields
        var dim: Int? = colObj["dimension"]?.int64Value.map(Int.init)
        var scalarNames: [String] = []
        if let sample = try? await sendJSON(
            method: "POST",
            path: "\(basePrefix)/\(colID)/get",
            body: ["limit": 1, "include": ["embeddings", "metadatas", "documents"]]
        ), let sampleObj = sample.objectValue {
            if dim == nil,
               let embOuter = sampleObj["embeddings"]?.arrayValue,
               let firstVec = embOuter.first?.arrayValue, !firstVec.isEmpty {
                dim = firstVec.count
            }
            if let metas = sampleObj["metadatas"]?.arrayValue,
               let firstMeta = metas.first?.objectValue {
                scalarNames = firstMeta.keys.sorted()
            }
        }

        let metric = colObj["metadata"]?.objectValue?["hnsw:space"]?.stringValue ?? "l2"
        var fields: [VectorFieldSchema] = [
            VectorFieldSchema(
                name: "id",
                dataType: "String",
                isPrimary: true,
                autoID: false,
                isVector: false,
                dimension: nil,
                maxLength: nil,
                description: "Chroma Document ID"
            ),
            VectorFieldSchema(
                name: "document",
                dataType: "Text",
                isPrimary: false,
                autoID: false,
                isVector: false,
                dimension: nil,
                maxLength: nil,
                description: "Document Text"
            ),
            VectorFieldSchema(
                name: Self.defaultVectorField,
                dataType: "FloatVector",
                isPrimary: false,
                autoID: false,
                isVector: true,
                dimension: dim,
                maxLength: nil,
                description: "Chroma Embedding Vector"
            )
        ]
        for key in scalarNames where key != "id" && key != "document" && key != Self.defaultVectorField {
            fields.append(VectorFieldSchema(
                name: key,
                dataType: "Metadata",
                isPrimary: false,
                autoID: false,
                isVector: false,
                dimension: nil,
                maxLength: nil,
                description: ""
            ))
        }

        let indexes = [
            VectorIndexInfo(
                indexName: "hnsw",
                fieldName: Self.defaultVectorField,
                indexType: "HNSW",
                metricType: metric.uppercased(),
                params: [:]
            )
        ]

        return VectorCollectionDetail(
            database: db,
            name: name,
            description: colID,
            loadState: "ready",
            rowCount: rowCount,
            shardsNum: nil,
            enableDynamicField: true,
            fields: fields,
            indexes: indexes,
            partitions: [],
            rawJSON: VectorJSONValue.object(colObj).prettyJSON()
        )
    }

    func loadCollection(_ name: String, in database: String) async throws {}
    func releaseCollection(_ name: String, in database: String) async throws {}

    func createCollection(_ request: VectorCreateCollectionRequest) async throws {
        let db = effectiveDB(request.database)
        let cleanName = request.collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            throw VectorDBError(WorkbenchLocalization.string("请输入有效的 Chroma Collection 名称。"))
        }
        let prefix = try collectionPathPrefix(database: db)
        let space = request.metricType.lowercased()
        let body: [String: Any] = [
            "name": cleanName,
            "metadata": ["hnsw:space": ["cosine", "ip", "l2"].contains(space) ? space : "cosine"]
        ]
        let created = try await sendJSON(method: "POST", path: prefix, body: body)
        if let id = created.objectValue?["id"]?.stringValue {
            collectionIDCache["\(db)::\(cleanName)"] = id
        }
    }

    func dropCollection(_ name: String, in database: String) async throws {
        let db = effectiveDB(database)
        let prefix = try collectionPathPrefix(database: db)
        let encoded = try encodeSegment(name)
        _ = try await sendJSON(method: "DELETE", path: "\(prefix)/\(encoded)")
        collectionIDCache.removeValue(forKey: "\(db)::\(name)")
    }

    func queryEntities(
        collection: String,
        in database: String,
        request: VectorBrowseRequest,
        detail: VectorCollectionDetail?
    ) async throws -> VectorQueryResult {
        let start = ContinuousClock.now
        let db = effectiveDB(database)
        let colID = try await resolveCollectionID(name: collection, database: db)
        let prefix = try collectionPathPrefix(database: db)

        var include = ["metadatas", "documents"]
        if request.includeVectors { include.append("embeddings") }
        var body: [String: Any] = [
            "limit": max(1, min(request.limit, 500)),
            "offset": max(0, request.offset),
            "include": include
        ]
        let trimmedFilter = request.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFilter.isEmpty {
            guard let filterData = trimmedFilter.data(using: .utf8),
                  let filterObj = try? JSONSerialization.jsonObject(with: filterData) as? [String: Any] else {
                throw VectorDBError(WorkbenchLocalization.string("Chroma 过滤条件需为合法 JSON 对象，例如 {\"category\": \"news\"}。"))
            }
            body["where"] = filterObj
        }
        let path = "\(prefix)/\(colID)/get"
        let res = try await sendJSON(method: "POST", path: path, body: body)
        let ms = Self.elapsedMs(since: start)
        return Self.parseGetResult(res, includeVectors: request.includeVectors, limit: request.limit, latencyMs: ms, preview: "POST \(path)")
    }

    func searchVectors(
        in database: String,
        request: VectorSearchRequest,
        detail: VectorCollectionDetail?
    ) async throws -> VectorQueryResult {
        let start = ContinuousClock.now
        let db = effectiveDB(database)
        let expectedDim = detail?.vectorFields.first?.dimension
        let vec = try VectorInputParser.parse(request.vectorText, expectedDimension: expectedDim)
        let colID = try await resolveCollectionID(name: request.collection, database: db)
        let prefix = try collectionPathPrefix(database: db)

        var include = ["distances", "metadatas", "documents"]
        if request.includeVectors { include.append("embeddings") }
        var body: [String: Any] = [
            "query_embeddings": [vec],
            "n_results": max(1, min(request.limit, 200)),
            "include": include
        ]
        let trimmedFilter = request.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFilter.isEmpty {
            guard let filterData = trimmedFilter.data(using: .utf8),
                  let filterObj = try? JSONSerialization.jsonObject(with: filterData) as? [String: Any] else {
                throw VectorDBError(WorkbenchLocalization.string("Chroma 过滤条件需为合法 JSON 对象。"))
            }
            body["where"] = filterObj
        }
        let path = "\(prefix)/\(colID)/query"
        let res = try await sendJSON(method: "POST", path: path, body: body)
        let ms = Self.elapsedMs(since: start)
        return Self.parseQueryResult(res, includeVectors: request.includeVectors, latencyMs: ms, preview: "POST \(path)")
    }

    func insertEntities(
        collection: String,
        in database: String,
        rows: [[String: VectorJSONValue]],
        detail: VectorCollectionDetail?
    ) async throws -> Int {
        let db = effectiveDB(database)
        let colID = try await resolveCollectionID(name: collection, database: db)
        let prefix = try collectionPathPrefix(database: db)

        var ids: [String] = []
        var embeddings: [[Double]] = []
        var documents: [Any] = []
        var metadatas: [Any] = []

        for (idx, row) in rows.enumerated() {
            let id = row["id"]?.displayText() ?? UUID().uuidString
            ids.append(id)
            let vecVal = row[Self.defaultVectorField] ?? row["vector"] ?? row["embeddings"]
            guard let arr = vecVal?.arrayValue, !arr.isEmpty else {
                throw VectorDBError(WorkbenchLocalization.string("第 \(idx + 1) 条记录缺少向量数组字段 `embedding` 或 `vector`。"))
            }
            embeddings.append(try arr.map { item in
                guard let d = item.doubleValue, d.isFinite else {
                    throw VectorDBError(WorkbenchLocalization.string("向量分量必须是有限浮点数。"))
                }
                return d
            })
            if let doc = row["document"]?.stringValue ?? row["text"]?.stringValue {
                documents.append(doc)
            } else {
                documents.append(NSNull())
            }
            if let metaObj = row["metadata"]?.objectValue {
                metadatas.append(metaObj.mapValues(\.foundationObject))
            } else {
                var extra: [String: Any] = [:]
                for (k, v) in row where !["id", "embedding", "vector", "embeddings", "document", "text", "metadata"].contains(k) {
                    extra[k] = v.foundationObject
                }
                metadatas.append(extra.isEmpty ? NSNull() : extra)
            }
        }

        let body: [String: Any] = [
            "ids": ids,
            "embeddings": embeddings,
            "documents": documents,
            "metadatas": metadatas
        ]
        _ = try await sendJSON(method: "POST", path: "\(prefix)/\(colID)/upsert", body: body)
        return ids.count
    }

    func deleteEntities(
        collection: String,
        in database: String,
        primaryKeys: [VectorPrimaryKey],
        detail: VectorCollectionDetail?
    ) async throws -> Int {
        guard !primaryKeys.isEmpty else { return 0 }
        let db = effectiveDB(database)
        let colID = try await resolveCollectionID(name: collection, database: db)
        let prefix = try collectionPathPrefix(database: db)
        let ids = primaryKeys.map(\.display)
        _ = try await sendJSON(method: "POST", path: "\(prefix)/\(colID)/delete", body: ["ids": ids])
        return ids.count
    }

    // MARK: - Helpers

    private func effectiveDB(_ db: String) -> String {
        let trimmed = db.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed.isEmpty || trimmed == "default") ? "default_database" : trimmed
    }

    private func collectionPathPrefix(database: String) throws -> String {
        if prefersV1 == true {
            return "/api/v1/collections"
        }
        let t = try encodeSegment(tenant)
        let d = try encodeSegment(effectiveDB(database))
        return "/api/v2/tenants/\(t)/databases/\(d)/collections"
    }

    private func getCollectionsArray(database: String) async throws -> (VectorJSONValue, Bool) {
        if prefersV1 != true {
            let t = try encodeSegment(tenant)
            let d = try encodeSegment(effectiveDB(database))
            if let v2 = try? await sendJSON(method: "GET", path: "/api/v2/tenants/\(t)/databases/\(d)/collections") {
                return (v2, false)
            }
        }
        let v1 = try await sendJSON(method: "GET", path: "/api/v1/collections")
        return (v1, true)
    }

    private func resolveCollectionID(name: String, database: String) async throws -> String {
        let key = "\(database)::\(name)"
        if let cached = collectionIDCache[key] { return cached }
        let (_, id) = try await fetchCollectionObject(name: name, database: database)
        return id
    }

    private func fetchCollectionObject(name: String, database: String) async throws -> ([String: VectorJSONValue], String) {
        if prefersV1 == nil {
            _ = try await listCollections(in: database)
        }
        let prefix = try collectionPathPrefix(database: database)
        let encoded = try encodeSegment(name)
        let val = try await sendJSON(method: "GET", path: "\(prefix)/\(encoded)")
        guard let obj = val.objectValue, let id = obj["id"]?.stringValue else {
            throw VectorDBError(WorkbenchLocalization.string("未找到 Chroma Collection「\(name)」。"))
        }
        collectionIDCache["\(database)::\(name)"] = id
        return (obj, id)
    }

    private func encodeSegment(_ raw: String) throws -> String {
        guard !raw.isEmpty, let enc = raw.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            throw VectorDBError(WorkbenchLocalization.string("无效的 Chroma 路径标识符。"))
        }
        return enc
    }

    private func sendJSON(method: String, path: String, body: [String: Any]? = nil) async throws -> VectorJSONValue {
        guard let url = URL(string: path, relativeTo: profile.baseURL)?.absoluteURL else {
            throw VectorDBError(WorkbenchLocalization.string("无效的 Chroma 请求地址。"))
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if !secret.isEmpty {
            req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
            req.setValue(secret, forHTTPHeaderField: "X-Chroma-Token")
        }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await VectorDBHTTP.receive(session, request: req)
        guard let http = response as? HTTPURLResponse else {
            throw VectorDBError(WorkbenchLocalization.string("Chroma 未返回有效的 HTTP 响应。"))
        }
        guard (200...299).contains(http.statusCode) else {
            let preview = String(decoding: data.prefix(400), as: UTF8.self)
            throw VectorDBError("Chroma HTTP \(http.statusCode): \(preview)")
        }
        if data.isEmpty { return .null }
        let parsed = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return VectorJSONValue(foundation: parsed)
    }

    private static func parseGetResult(
        _ value: VectorJSONValue,
        includeVectors: Bool,
        limit: Int,
        latencyMs: Int,
        preview: String
    ) -> VectorQueryResult {
        let obj = value.objectValue ?? [:]
        let ids = obj["ids"]?.arrayValue ?? []
        let docs = obj["documents"]?.arrayValue ?? []
        let metas = obj["metadatas"]?.arrayValue ?? []
        let embs = obj["embeddings"]?.arrayValue ?? []
        return buildTabular(ids: ids, distances: nil, docs: docs, metas: metas, embs: embs, includeVectors: includeVectors, hasMore: ids.count >= limit, latencyMs: latencyMs, preview: preview)
    }

    private static func parseQueryResult(
        _ value: VectorJSONValue,
        includeVectors: Bool,
        latencyMs: Int,
        preview: String
    ) -> VectorQueryResult {
        let obj = value.objectValue ?? [:]
        let ids = obj["ids"]?.arrayValue?.first?.arrayValue ?? []
        let dists = obj["distances"]?.arrayValue?.first?.arrayValue
        let docs = obj["documents"]?.arrayValue?.first?.arrayValue ?? []
        let metas = obj["metadatas"]?.arrayValue?.first?.arrayValue ?? []
        let embs = obj["embeddings"]?.arrayValue?.first?.arrayValue ?? []
        return buildTabular(ids: ids, distances: dists, docs: docs, metas: metas, embs: embs, includeVectors: includeVectors, hasMore: false, latencyMs: latencyMs, preview: preview)
    }

    private static func buildTabular(
        ids: [VectorJSONValue],
        distances: [VectorJSONValue]?,
        docs: [VectorJSONValue],
        metas: [VectorJSONValue],
        embs: [VectorJSONValue],
        includeVectors: Bool,
        hasMore: Bool,
        latencyMs: Int,
        preview: String
    ) -> VectorQueryResult {
        var columns = ["id"]
        var seen: Set<String> = ["id"]
        if distances != nil {
            columns.append("distance")
            seen.insert("distance")
        }
        var hasDoc = false
        var metaCols: [String] = []
        var rows: [VectorEntityRow] = []

        for idx in ids.indices {
            let idStr = ids[idx].stringValue ?? ids[idx].displayText()
            var flat: [String: VectorJSONValue] = ["id": .string(idStr)]
            var distVal: Double?
            if let distances, distances.indices.contains(idx), let d = distances[idx].doubleValue {
                distVal = d
                flat["distance"] = .double(d)
            }
            if docs.indices.contains(idx), docs[idx] != .null {
                flat["document"] = docs[idx]
                hasDoc = true
            }
            if metas.indices.contains(idx), let mObj = metas[idx].objectValue {
                for k in mObj.keys.sorted() {
                    let colName = (k == "id" || k == "distance" || k == "document") ? "meta.\(k)" : k
                    flat[colName] = mObj[k]
                    if seen.insert(colName).inserted { metaCols.append(colName) }
                }
            }
            if includeVectors, embs.indices.contains(idx), embs[idx] != .null {
                flat[defaultVectorField] = embs[idx]
            }
            rows.append(VectorEntityRow(
                id: "\(idStr)#\(idx)",
                primaryKeyValue: .string(idStr),
                distance: distVal,
                fields: flat,
                rawJSON: VectorJSONValue.object(flat).prettyJSON()
            ))
        }

        if hasDoc && seen.insert("document").inserted { columns.append("document") }
        columns.append(contentsOf: metaCols)
        if includeVectors && seen.insert(defaultVectorField).inserted { columns.append(defaultVectorField) }

        let gridRows = rows.map { r in
            columns.map { col -> TabularCell in
                guard let v = r.fields[col] else { return TabularCell(kind: .null, value: "") }
                if col == "distance", let d = v.doubleValue {
                    return TabularCell(kind: .number, value: String(format: "%.6f", d))
                }
                return v.toGridCell()
            }
        }

        return VectorQueryResult(
            columns: columns,
            rows: rows,
            gridResult: TabularResult(columns: columns, rows: gridRows, truncated: hasMore, updates: -1),
            hasMore: hasMore,
            latencyMs: latencyMs,
            requestPreview: preview
        )
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let dur = start.duration(to: .now)
        return max(0, Int((Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15).rounded()))
    }
}
