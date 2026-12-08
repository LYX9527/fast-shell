import Foundation
import WorkbenchCore

/// Native Swift client for Qdrant REST API, supporting both self-hosted Qdrant
/// and Qdrant Cloud (HTTP / HTTPS with optional custom CA and `api-key` authentication).
actor QdrantClient: VectorDBClient {
    static let unnamedVectorField = "(default)"

    private let profile: VectorDBProfile
    private let apiKey: String?
    private let session: URLSession

    init(profile: VectorDBProfile, secret: String, configuration: URLSessionConfiguration? = nil) {
        self.profile = profile
        self.apiKey = secret.isEmpty ? nil : secret

        let config = configuration ?? {
            let ephemeral = URLSessionConfiguration.ephemeral
            ephemeral.httpShouldSetCookies = false
            ephemeral.httpCookieStorage = nil
            ephemeral.urlCredentialStorage = nil
            ephemeral.requestCachePolicy = .reloadIgnoringLocalCacheData
            ephemeral.timeoutIntervalForRequest = 30
            ephemeral.timeoutIntervalForResource = 90
            ephemeral.tlsMinimumSupportedProtocolVersion = .TLSv12
            return ephemeral
        }()
        let delegate = VectorDBTLSDelegate(scheme: profile.scheme, trustedCA: profile.trustedCA)
        self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    func close() async {
        session.invalidateAndCancel()
    }

    func testConnection() async throws {
        _ = try await listCollections(in: profile.engine.defaultDatabase)
    }

    func listDatabases() async throws -> [String] {
        // Qdrant uses a single global collection namespace. Verify connectivity before returning.
        _ = try await listCollections(in: profile.engine.defaultDatabase)
        return [profile.engine.defaultDatabase]
    }

    func listCollections(in database: String) async throws -> [String] {
        let (result, _) = try await request(method: "GET", path: "/collections")
        guard let items = result.objectValue?["collections"]?.arrayValue else {
            throw VectorDBError(WorkbenchLocalization.string("响应缺少 Qdrant Collection 列表，请检查 REST 接口地址。"))
        }
        let names = items.compactMap { $0.objectValue?["name"]?.stringValue }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func describeCollection(_ name: String, in database: String) async throws -> VectorCollectionDetail {
        let encoded = try Self.encodePathSegment(name)
        let (result, _) = try await request(method: "GET", path: "/collections/\(encoded)")
        guard let obj = result.objectValue else {
            throw VectorDBError(WorkbenchLocalization.string("无法解析 Qdrant Collection「\(name)」的元数据。"))
        }

        let status = obj["status"]?.stringValue ?? "green"
        let pointsCount = obj["points_count"]?.int64Value
        let configObj = obj["config"]?.objectValue
        let paramsObj = configObj?["params"]?.objectValue
        let hnswObj = configObj?["hnsw_config"]?.objectValue
        let shardsNum = paramsObj?["shard_number"]?.int64Value.map(Int.init)

        var fields: [VectorFieldSchema] = [
            VectorFieldSchema(
                name: "id",
                dataType: "UInt64 / UUID",
                isPrimary: true,
                autoID: false,
                isVector: false,
                dimension: nil,
                maxLength: nil,
                description: WorkbenchLocalization.string("Qdrant Point ID")
            ),
        ]
        var indexes: [VectorIndexInfo] = []

        var hnswParams: [String: String] = [:]
        if let m = hnswObj?["m"]?.int64Value { hnswParams["m"] = String(m) }
        if let ef = hnswObj?["ef_construct"]?.int64Value { hnswParams["ef_construct"] = String(ef) }

        if let vectorsObj = paramsObj?["vectors"]?.objectValue {
            if let size = vectorsObj["size"]?.int64Value {
                // Single unnamed vector configuration: { "size": 1536, "distance": "Cosine" }
                let distance = vectorsObj["distance"]?.stringValue ?? ""
                fields.append(VectorFieldSchema(
                    name: Self.unnamedVectorField,
                    dataType: "DenseVector",
                    isPrimary: false,
                    autoID: false,
                    isVector: true,
                    dimension: Int(size),
                    maxLength: nil,
                    description: WorkbenchLocalization.string("默认未命名向量")
                ))
                indexes.append(VectorIndexInfo(
                    indexName: "hnsw",
                    fieldName: Self.unnamedVectorField,
                    indexType: "HNSW",
                    metricType: distance,
                    params: hnswParams
                ))
            } else {
                // Named vectors map: { "text": { "size": 1536, "distance": "Cosine" }, ... }
                for vecName in vectorsObj.keys.sorted() {
                    guard let cfg = vectorsObj[vecName]?.objectValue else { continue }
                    let size = cfg["size"]?.int64Value.map(Int.init)
                    let distance = cfg["distance"]?.stringValue ?? ""
                    fields.append(VectorFieldSchema(
                        name: vecName,
                        dataType: "DenseVector",
                        isPrimary: false,
                        autoID: false,
                        isVector: true,
                        dimension: size,
                        maxLength: nil,
                        description: WorkbenchLocalization.string("命名向量")
                    ))
                    indexes.append(VectorIndexInfo(
                        indexName: "hnsw_\(vecName)",
                        fieldName: vecName,
                        indexType: "HNSW",
                        metricType: distance,
                        params: hnswParams
                    ))
                }
            }
        }

        if let sparseObj = paramsObj?["sparse_vectors"]?.objectValue {
            for sparseName in sparseObj.keys.sorted() {
                fields.append(VectorFieldSchema(
                    name: sparseName,
                    dataType: "SparseVector",
                    isPrimary: false,
                    autoID: false,
                    isVector: true,
                    dimension: nil,
                    maxLength: nil,
                    description: WorkbenchLocalization.string("稀疏向量")
                ))
            }
        }

        if let payloadSchema = obj["payload_schema"]?.objectValue {
            for key in payloadSchema.keys.sorted() {
                let info = payloadSchema[key]?.objectValue
                let dataType = info?["data_type"]?.stringValue ?? "payload"
                let indexedPoints = info?["points"]?.int64Value
                fields.append(VectorFieldSchema(
                    name: key,
                    dataType: dataType,
                    isPrimary: false,
                    autoID: false,
                    isVector: false,
                    dimension: nil,
                    maxLength: nil,
                    description: indexedPoints.map { WorkbenchLocalization.string("Payload 索引 · \($0) 点") } ?? WorkbenchLocalization.string("Payload 索引字段")
                ))
                var idxParams: [String: String] = [:]
                if let pts = indexedPoints { idxParams["points"] = String(pts) }
                indexes.append(VectorIndexInfo(
                    indexName: "payload_\(key)",
                    fieldName: key,
                    indexType: "Payload (\(dataType))",
                    metricType: "",
                    params: idxParams
                ))
            }
        }

        let optimizerNote = obj["optimizer_status"]?.stringValue
            ?? obj["optimizer_status"]?.objectValue?["error"]?.stringValue
            ?? ""
        let segmentsCount = obj["segments_count"]?.int64Value
        let descriptionParts = [
            segmentsCount.map { WorkbenchLocalization.string("分段数：\($0)") },
            optimizerNote.isEmpty ? nil : WorkbenchLocalization.string("优化器：\(optimizerNote)"),
        ].compactMap { $0 }

        return VectorCollectionDetail(
            database: database,
            name: name,
            description: descriptionParts.joined(separator: " · "),
            loadState: status,
            rowCount: pointsCount,
            shardsNum: shardsNum,
            enableDynamicField: true,
            fields: fields,
            indexes: indexes,
            partitions: [],
            rawJSON: result.prettyJSON()
        )
    }

    func loadCollection(_ name: String, in database: String) async throws {
        // Qdrant collections are continuously available without explicit load.
    }

    func releaseCollection(_ name: String, in database: String) async throws {
        // Qdrant collections do not require manual release.
    }

    func createCollection(_ request: VectorCreateCollectionRequest) async throws {
        let name = request.collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("请输入 Collection 名称。")) }
        guard (1...32_768).contains(request.dimension) else {
            throw VectorDBError(WorkbenchLocalization.string("向量维度必须在 1 到 32768 之间。"))
        }
        let encoded = try Self.encodePathSegment(name)
        let vecField = request.vectorFieldName.trimmingCharacters(in: .whitespacesAndNewlines)
        let vectorConfig: VectorJSONValue = .object([
            "size": .int(Int64(request.dimension)),
            "distance": .string(request.metricType),
        ])
        let vectorsValue: VectorJSONValue
        if vecField.isEmpty || vecField == Self.unnamedVectorField || vecField == "vector" {
            vectorsValue = vectorConfig
        } else {
            vectorsValue = .object([vecField: vectorConfig])
        }
        _ = try await self.request(method: "PUT", path: "/collections/\(encoded)", body: [
            "vectors": vectorsValue,
        ])
    }

    func dropCollection(_ name: String, in database: String) async throws {
        let encoded = try Self.encodePathSegment(name)
        _ = try await request(method: "DELETE", path: "/collections/\(encoded)")
    }

    func queryEntities(collection: String, in database: String, request: VectorBrowseRequest,
                       detail: VectorCollectionDetail?) async throws -> VectorQueryResult {
        let encoded = try Self.encodePathSegment(collection)
        let limit = max(1, min(request.limit, 500))
        var body: [String: VectorJSONValue] = [
            "limit": .int(Int64(limit)),
            "with_payload": .bool(true),
            "with_vector": .bool(request.includeVectors),
        ]
        if let cursor = request.cursor {
            switch cursor {
            case let .int64(id): body["offset"] = .int(id)
            case let .uint64(id): body["offset"] = .uint(id)
            case let .string(id): body["offset"] = .string(id)
            }
        }
        if let filterValue = try Self.parseFilterJSON(request.filter) {
            body["filter"] = filterValue
        }

        let start = ContinuousClock.now
        let (result, preview) = try await self.request(method: "POST", path: "/collections/\(encoded)/points/scroll", body: body)
        let latencyMs = Self.elapsedMs(since: start)

        let points = result.objectValue?["points"]?.arrayValue ?? []
        let nextCursor = Self.parsePrimaryKey(result.objectValue?["next_page_offset"])
        return Self.buildResult(points: points, includeScore: false, nextCursor: nextCursor,
                                includeVectors: request.includeVectors, latencyMs: latencyMs, preview: preview)
    }

    func searchVectors(in database: String, request: VectorSearchRequest,
                       detail: VectorCollectionDetail?) async throws -> VectorQueryResult {
        let collection = request.collection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collection.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("请选择要检索的 Collection。")) }
        let encoded = try Self.encodePathSegment(collection)

        let targetField = request.vectorField.isEmpty
            ? (detail?.vectorFields.first?.name ?? Self.unnamedVectorField)
            : request.vectorField
        let expectedDim = detail?.fields.first(where: { $0.name == targetField })?.dimension
        let vector = try VectorInputParser.parse(request.vectorText, expectedDimension: expectedDim)
        let limit = max(1, min(request.limit, 500))
        let offset = max(0, request.offset)

        let vectorArray = VectorJSONValue.array(vector.map(VectorJSONValue.double))
        var body: [String: VectorJSONValue] = [
            "query": vectorArray,
            "limit": .int(Int64(limit)),
            "offset": .int(Int64(offset)),
            "with_payload": .bool(true),
            "with_vector": .bool(request.includeVectors),
        ]
        if let filterValue = try Self.parseFilterJSON(request.filter) {
            body["filter"] = filterValue
        }

        if !targetField.isEmpty && targetField != Self.unnamedVectorField {
            body["using"] = .string(targetField)
        }
        let start = ContinuousClock.now
        let (result, preview) = try await self.request(method: "POST", path: "/collections/\(encoded)/points/query", body: body)
        let latencyMs = Self.elapsedMs(since: start)

        guard let points = result.objectValue?["points"]?.arrayValue else {
            throw VectorDBError(WorkbenchLocalization.string("无法解析 Qdrant 向量查询结果（需要 Qdrant 1.10+）。"))
        }
        return Self.buildResult(points: points, includeScore: true, nextCursor: nil,
                                includeVectors: request.includeVectors, latencyMs: latencyMs, preview: preview)
    }

    func insertEntities(collection: String, in database: String,
                        rows: [[String: VectorJSONValue]], detail: VectorCollectionDetail?) async throws -> Int {
        guard !rows.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("没有可插入的记录。")) }
        let encoded = try Self.encodePathSegment(collection)

        let namedSingleVector: String? = {
            guard let detail, detail.vectorFields.count == 1,
                  let name = detail.vectorFields.first?.name,
                  name != Self.unnamedVectorField else { return nil }
            return name
        }()

        let points: [VectorJSONValue] = try rows.map { row in
            let idVal = row["id"] ?? .string(UUID().uuidString.lowercased())
            guard let rawVec = row["vector"] ?? namedSingleVector.flatMap({ row[$0] }) else {
                throw VectorDBError(WorkbenchLocalization.string("每条 Qdrant Point 记录都需要包含 `vector` 字段。"))
            }
            let normalizedVec: VectorJSONValue
            if case .array = rawVec, let namedSingleVector {
                normalizedVec = .object([namedSingleVector: rawVec])
            } else {
                normalizedVec = rawVec
            }

            let payload: VectorJSONValue?
            if let explicitPayload = row["payload"] {
                payload = explicitPayload
            } else {
                var extra: [String: VectorJSONValue] = [:]
                for (k, v) in row where k != "id" && k != "vector" && k != namedSingleVector {
                    extra[k] = v
                }
                payload = extra.isEmpty ? nil : .object(extra)
            }

            var point: [String: VectorJSONValue] = [
                "id": idVal,
                "vector": normalizedVec,
            ]
            if let payload { point["payload"] = payload }
            return .object(point)
        }

        _ = try await request(method: "PUT", path: "/collections/\(encoded)/points?wait=true", body: [
            "points": .array(points),
        ])
        return points.count
    }

    func deleteEntities(collection: String, in database: String,
                        primaryKeys: [VectorPrimaryKey], detail: VectorCollectionDetail?) async throws -> Int {
        guard !primaryKeys.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("没有可删除的 Point ID。")) }
        let encoded = try Self.encodePathSegment(collection)
        let ids: [VectorJSONValue] = primaryKeys.map { key in
            switch key {
            case let .int64(v): .int(v)
            case let .uint64(v): .uint(v)
            case let .string(v): .string(v)
            }
        }
        _ = try await request(method: "POST", path: "/collections/\(encoded)/points/delete?wait=true", body: [
            "points": .array(ids),
        ])
        return primaryKeys.count
    }

    // MARK: - HTTP Transport

    private func request(method: String, path: String,
                         body: [String: VectorJSONValue]? = nil) async throws -> (result: VectorJSONValue, preview: String) {
        guard let url = URL(string: path, relativeTo: profile.baseURL)?.absoluteURL else {
            throw VectorDBError(WorkbenchLocalization.string("无效的 Qdrant 请求地址。"))
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let apiKey {
            req.setValue(apiKey, forHTTPHeaderField: "api-key")
        }

        let preview: String
        if let body {
            let bodyValue = VectorJSONValue.object(body)
            do {
                req.httpBody = try JSONSerialization.data(withJSONObject: bodyValue.foundationObject, options: [.sortedKeys])
            } catch {
                throw VectorDBError(WorkbenchLocalization.string("无法编码请求 JSON。"))
            }
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            preview = "\(method) \(path)\n\(bodyValue.prettyJSON())"
        } else {
            preview = "\(method) \(path)"
        }

        let responseData: Data
        let response: URLResponse
        do {
            (responseData, response) = try await VectorDBHTTP.receive(session, request: req)
        } catch let error as VectorDBError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw VectorDBError(Self.describeURLError(error))
        } catch {
            throw VectorDBError(WorkbenchLocalization.string("请求 Qdrant 失败：\(error.localizedDescription)"))
        }

        let parsedEnvelope: [String: VectorJSONValue]? = {
            guard let raw = try? JSONSerialization.jsonObject(with: responseData) else { return nil }
            return VectorJSONValue(foundation: raw).objectValue
        }()

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            if let errorMsg = Self.extractStatusError(parsedEnvelope) {
                throw VectorDBError(WorkbenchLocalization.string("Qdrant HTTP \(http.statusCode)：\(errorMsg)"))
            }
            let snippet = String(data: responseData.prefix(240), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let suffix = snippet.isEmpty ? "" : WorkbenchLocalization.string("（\(snippet)）")
            throw VectorDBError(WorkbenchLocalization.string("Qdrant 返回 HTTP \(http.statusCode)\(suffix)。请确认地址、端口（默认 6333）和 API Key。"))
        }

        guard let obj = parsedEnvelope else {
            throw VectorDBError(WorkbenchLocalization.string("Qdrant 响应不是有效的 JSON（请确认连接的是 Qdrant REST 端口，默认 6333）。"))
        }

        if let errorMsg = Self.extractStatusError(obj) {
            throw VectorDBError(WorkbenchLocalization.string("Qdrant 错误：\(errorMsg)"))
        }

        return (obj["result"] ?? .null, preview)
    }

    // MARK: - Helpers

    private static func extractStatusError(_ envelope: [String: VectorJSONValue]?) -> String? {
        guard let status = envelope?["status"] else { return nil }
        if let err = status.objectValue?["error"]?.stringValue, !err.isEmpty { return err }
        if let str = status.stringValue, str.lowercased() != "ok" { return str }
        return nil
    }

    private static func encodePathSegment(_ raw: String) throws -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        guard let encoded = raw.addingPercentEncoding(withAllowedCharacters: allowed), !encoded.isEmpty else {
            throw VectorDBError(WorkbenchLocalization.string("Collection 名称包含无效字符。"))
        }
        return encoded
    }

    private static func parseFilterJSON(_ raw: String) throws -> VectorJSONValue? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let data = trimmed.data(using: .utf8) else {
            throw VectorDBError(WorkbenchLocalization.string("Qdrant Filter 必须是有效的 JSON 对象。"))
        }
        let parsed: Any
        do { parsed = try JSONSerialization.jsonObject(with: data) }
        catch { throw VectorDBError(WorkbenchLocalization.string("Qdrant Filter JSON 格式错误：\(error.localizedDescription)")) }
        guard let dict = parsed as? [String: Any] else {
            throw VectorDBError(WorkbenchLocalization.string("Qdrant Filter 必须是 JSON 对象，例如 {\"must\":[...]}。"))
        }
        return VectorJSONValue(foundation: dict)
    }

    private static func parsePrimaryKey(_ value: VectorJSONValue?) -> VectorPrimaryKey? {
        guard let value else { return nil }
        switch value {
        case let .int(v) where v >= 0: return .int64(v)
        case let .uint(v): return .uint64(v)
        case let .string(v) where !v.isEmpty: return .string(v)
        default: return nil
        }
    }

    private static func buildResult(points: [VectorJSONValue], includeScore: Bool,
                                    nextCursor: VectorPrimaryKey?, includeVectors: Bool,
                                    latencyMs: Int, preview: String) -> VectorQueryResult {
        var orderedColumns: [String] = ["id"]
        var seen: Set<String> = ["id"]
        if includeScore {
            orderedColumns.append("score")
            seen.insert("score")
        }

        var entityRows: [VectorEntityRow] = []
        entityRows.reserveCapacity(points.count)

        var payloadKeys: [String] = []
        var hasVector = false

        for (idx, point) in points.enumerated() {
            guard let obj = point.objectValue else { continue }
            var flat: [String: VectorJSONValue] = [:]
            if let idVal = obj["id"] { flat["id"] = idVal }
            if includeScore, let scoreVal = obj["score"] { flat["score"] = scoreVal }
            if let payloadObj = obj["payload"]?.objectValue {
                for key in payloadObj.keys.sorted() {
                    if let v = payloadObj[key] {
                        let col = (key == "id" || (includeScore && key == "score")) ? "payload.\(key)" : key
                        flat[col] = v
                        if seen.insert(col).inserted { payloadKeys.append(col) }
                    }
                }
            }
            if includeVectors, let vecVal = obj["vector"], vecVal != .null {
                flat["vector"] = vecVal
                hasVector = true
            }

            let pk = parsePrimaryKey(obj["id"])
            let score = obj["score"]?.doubleValue
            let rowID = pk.map { "\($0.display)#\(idx)" } ?? "row-\(idx)"
            entityRows.append(VectorEntityRow(
                id: rowID,
                primaryKeyValue: pk,
                distance: score,
                fields: flat,
                rawJSON: point.prettyJSON()
            ))
        }

        orderedColumns.append(contentsOf: payloadKeys)
        if hasVector && seen.insert("vector").inserted {
            orderedColumns.append("vector")
        }

        let gridRows: [[TabularCell]] = entityRows.map { row in
            orderedColumns.map { col in
                guard let value = row.fields[col] else { return TabularCell(kind: .null, value: "") }
                if col == "score", let s = value.doubleValue {
                    return TabularCell(kind: .number, value: String(format: "%.6f", s))
                }
                return value.toGridCell()
            }
        }

        let gridResult = TabularResult(
            columns: orderedColumns,
            rows: gridRows,
            truncated: nextCursor != nil,
            updates: -1
        )

        return VectorQueryResult(
            columns: orderedColumns,
            rows: entityRows,
            gridResult: gridResult,
            hasMore: nextCursor != nil,
            nextCursor: nextCursor,
            latencyMs: latencyMs,
            requestPreview: preview
        )
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: .now)
        let ms = Double(duration.components.seconds) * 1000.0
            + Double(duration.components.attoseconds) / 1e15
        return max(0, Int(ms.rounded()))
    }

    private static func describeURLError(_ error: URLError) -> String {
        switch error.code {
        case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
            return WorkbenchLocalization.string("无法连接到 Qdrant 服务器，请检查主机地址、端口（默认 6333）和网络状态。")
        case .timedOut:
            return WorkbenchLocalization.string("连接或查询超时，请检查 Qdrant 服务响应或缩小返回条数。")
        case .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .secureConnectionFailed:
            return WorkbenchLocalization.string("TLS 证书校验失败。如使用自签名证书，请在高级设置中导入 CA 证书或切换为忽略证书校验。")
        case .cancelled:
            return WorkbenchLocalization.string("操作已取消。")
        default:
            return WorkbenchLocalization.string("网络错误：\(error.localizedDescription)")
        }
    }
}
