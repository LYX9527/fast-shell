import Foundation
import WorkbenchCore

/// Native Swift client for Elasticsearch 8+ REST & native `knn` vector search API,
/// supporting self-hosted clusters (Basic auth / custom CA / self-signed TLS) and Elastic Cloud (ApiKey).
actor ElasticsearchClient: VectorDBClient {
    private let profile: VectorDBProfile
    private let authorizationHeader: String?
    private let session: URLSession

    init(profile: VectorDBProfile, secret: String, configuration: URLSessionConfiguration? = nil) {
        self.profile = profile
        if !profile.username.isEmpty && !secret.isEmpty {
            let credentials = Data("\(profile.username):\(secret)".utf8).base64EncodedString()
            self.authorizationHeader = "Basic \(credentials)"
        } else if !secret.isEmpty {
            let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            if lower.hasPrefix("apikey ") || lower.hasPrefix("bearer ") || lower.hasPrefix("basic ") {
                self.authorizationHeader = trimmed
            } else {
                self.authorizationHeader = "ApiKey \(trimmed)"
            }
        } else {
            self.authorizationHeader = nil
        }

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
        _ = try await jsonRequest(method: "GET", path: "/")
    }

    func listDatabases() async throws -> [String] {
        try await testConnection()
        return [profile.engine.defaultDatabase]
    }

    func listCollections(in database: String) async throws -> [String] {
        do {
            let (json, _) = try await jsonRequest(method: "GET", path: "/_cat/indices?format=json&h=index")
            if let entries = json.arrayValue {
                let names = entries
                    .compactMap { $0.objectValue?["index"]?.stringValue }
                    .filter { !$0.hasPrefix(".") }
                return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            }
        } catch {
            // Fall back to mapping listing for environments (e.g. Elastic Cloud Serverless) where _cat is restricted.
            if let (mappingJSON, _) = try? await jsonRequest(method: "GET", path: "/*/_mapping"),
               let dict = mappingJSON.objectValue {
                let names = dict.keys.filter { !$0.hasPrefix(".") }
                return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            }
            throw error
        }
        return []
    }

    func describeCollection(_ name: String, in database: String) async throws -> VectorCollectionDetail {
        let encoded = try Self.encodePathSegment(name)
        let (json, _) = try await jsonRequest(method: "GET", path: "/\(encoded)")
        guard let root = json.objectValue,
              let indexObj = (root[name] ?? root.values.first)?.objectValue else {
            throw VectorDBError(WorkbenchLocalization.string("无法解析 Elasticsearch 索引「\(name)」的元数据。"))
        }

        var fields: [VectorFieldSchema] = [
            VectorFieldSchema(
                name: "_id",
                dataType: "keyword",
                isPrimary: true,
                autoID: true,
                isVector: false,
                dimension: nil,
                maxLength: nil,
                description: WorkbenchLocalization.string("Elasticsearch Document _id")
            ),
        ]
        var indexes: [VectorIndexInfo] = []

        if let props = indexObj["mappings"]?.objectValue?["properties"]?.objectValue {
            Self.collectProperties(props, prefix: "", depth: 0, fields: &fields, indexes: &indexes)
        }

        let settings = indexObj["settings"]?.objectValue?["index"]?.objectValue
        let shardsNum = settings?["number_of_shards"]?.int64Value.map(Int.init)
        let window = settings?["max_result_window"]?.int64Value.flatMap(Int.init(exactly:))
        let aliases = indexObj["aliases"]?.objectValue?.keys.sorted() ?? []

        // Opportunistically fetch document count and index health.
        let countJSON = try? await jsonRequest(method: "GET", path: "/\(encoded)/_count").json
        let docCount = countJSON?.objectValue?["count"]?.int64Value

        let healthJSON = try? await jsonRequest(method: "GET", path: "/_cluster/health/\(encoded)").json
        let healthStatus = healthJSON?.objectValue?["status"]?.stringValue ?? "READY"

        let descParts = [
            aliases.isEmpty ? nil : WorkbenchLocalization.string("别名：\(aliases.joined(separator: ", "))"),
        ].compactMap { $0 }

        return VectorCollectionDetail(
            database: database,
            name: name,
            description: descParts.joined(separator: " · "),
            loadState: healthStatus,
            rowCount: docCount,
            shardsNum: shardsNum,
            enableDynamicField: true,
            fields: fields,
            indexes: indexes,
            partitions: aliases,
            rawJSON: json.prettyJSON(),
            maximumBrowseWindow: window
        )
    }

    func loadCollection(_ name: String, in database: String) async throws {}
    func releaseCollection(_ name: String, in database: String) async throws {}

    func createCollection(_ request: VectorCreateCollectionRequest) async throws {
        let name = request.collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("请输入索引名称。")) }
        guard Self.isValidIndexName(name) else {
            throw VectorDBError(WorkbenchLocalization.string("Elasticsearch 索引名称必须为小写字母、数字、连字符或下划线，不能包含大写字母或空格（例如 documents）。"))
        }
        guard (1...4_096).contains(request.dimension) else {
            throw VectorDBError(WorkbenchLocalization.string("Elasticsearch dense_vector 维度必须在 1 到 4096 之间。"))
        }
        let vecField = request.vectorFieldName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !vecField.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("请填写向量字段名（例如 embedding）。")) }

        let encoded = try Self.encodePathSegment(name)
        let body: [String: VectorJSONValue] = [
            "mappings": .object([
                "properties": .object([
                    "text": .object(["type": .string("text")]),
                    "metadata": .object(["type": .string("object")]),
                    vecField: .object([
                        "type": .string("dense_vector"),
                        "dims": .int(Int64(request.dimension)),
                        "index": .bool(true),
                        "similarity": .string(request.metricType),
                    ]),
                ]),
            ]),
        ]
        _ = try await jsonRequest(method: "PUT", path: "/\(encoded)", body: body)
    }

    func dropCollection(_ name: String, in database: String) async throws {
        guard Self.isValidIndexName(name) else { throw VectorDBError(WorkbenchLocalization.string("只能删除单个有效的 Elasticsearch 索引。")) }
        let encoded = try Self.encodePathSegment(name)
        _ = try await jsonRequest(method: "DELETE", path: "/\(encoded)")
    }

    func queryEntities(collection: String, in database: String, request: VectorBrowseRequest,
                       detail: VectorCollectionDetail?) async throws -> VectorQueryResult {
        let encoded = try Self.encodePathSegment(collection)
        let window = max(1, detail?.maximumBrowseWindow ?? 10_000)
        let offset = max(0, request.offset)
        guard offset < window else {
            throw VectorDBError(WorkbenchLocalization.string("已到达 Elasticsearch 的 \(window) 条结果窗口。请缩小过滤范围以继续浏览。"))
        }
        let limit = min(max(1, min(request.limit, 500)), window - offset)
        let queryObj = try Self.parseQueryOrFilter(request.filter) ?? .object(["match_all": .object([:])])

        var body: [String: VectorJSONValue] = [
            "from": .int(Int64(offset)),
            "size": .int(Int64(limit)),
            "query": queryObj,
        ]
        if !request.includeVectors, let vectorFields = detail?.vectorFields.map(\.name), !vectorFields.isEmpty {
            body["_source"] = .object(["excludes": .array(vectorFields.map(VectorJSONValue.string))])
        }

        let start = ContinuousClock.now
        let (json, preview) = try await jsonRequest(method: "POST", path: "/\(encoded)/_search", body: body)
        let latencyMs = Self.elapsedMs(since: start)

        let search = json.objectValue?["hits"]?.objectValue
        let hits = search?["hits"]?.arrayValue ?? []
        let total = search?["total"]?.objectValue
        let exactTotal = total?["relation"]?.stringValue == "eq" ? total?["value"]?.int64Value : nil
        let end = offset + min(hits.count, limit)
        let hasRemaining = hits.count >= limit && (exactTotal.map { $0 > end } ?? true)
        return Self.buildResult(hits: hits, detail: detail, includeScore: false,
                                requestedLimit: limit, latencyMs: latencyMs, preview: preview,
                                hasMore: hasRemaining && end < window,
                                reachedBrowseWindow: hasRemaining && end >= window ? window : nil)
    }

    func searchVectors(in database: String, request: VectorSearchRequest,
                       detail: VectorCollectionDetail?) async throws -> VectorQueryResult {
        let collection = request.collection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collection.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("请选择要检索的索引。")) }
        let targetField = request.vectorField.isEmpty
            ? (detail?.vectorFields.first?.name ?? "")
            : request.vectorField
        guard !targetField.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("请选择目标 dense_vector 字段。")) }

        let expectedDim = detail?.fields.first(where: { $0.name == targetField })?.dimension
        let vector = try VectorInputParser.parse(request.vectorText, expectedDimension: expectedDim)
        let limit = max(1, min(request.limit, 500))
        let offset = max(0, request.offset)
        let k = min(10_000, max(limit, offset + limit))
        let numCandidates = min(10_000, max(100, k * 4))

        var knnObj: [String: VectorJSONValue] = [
            "field": .string(targetField),
            "query_vector": .array(vector.map(VectorJSONValue.double)),
            "k": .int(Int64(k)),
            "num_candidates": .int(Int64(numCandidates)),
        ]
        if let filterObj = try Self.parseQueryOrFilter(request.filter) {
            knnObj["filter"] = filterObj
        }

        var body: [String: VectorJSONValue] = [
            "from": .int(Int64(offset)),
            "size": .int(Int64(limit)),
            "knn": .object(knnObj),
        ]
        if !request.includeVectors, let vectorFields = detail?.vectorFields.map(\.name), !vectorFields.isEmpty {
            body["_source"] = .object(["excludes": .array(vectorFields.map(VectorJSONValue.string))])
        }

        let encoded = try Self.encodePathSegment(collection)
        let start = ContinuousClock.now
        let (json, preview) = try await jsonRequest(method: "POST", path: "/\(encoded)/_search", body: body)
        let latencyMs = Self.elapsedMs(since: start)

        let hits = json.objectValue?["hits"]?.objectValue?["hits"]?.arrayValue ?? []
        return Self.buildResult(hits: hits, detail: detail, includeScore: true,
                                requestedLimit: limit, latencyMs: latencyMs, preview: preview)
    }

    func insertEntities(collection: String, in database: String,
                        rows: [[String: VectorJSONValue]], detail: VectorCollectionDetail?) async throws -> Int {
        guard !rows.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("没有可写入的文档。")) }
        let encoded = try Self.encodePathSegment(collection)

        var lines: [String] = []
        lines.reserveCapacity(rows.count * 2)
        for row in rows {
            var doc = row
            let explicitID = doc.removeValue(forKey: "_id")?.displayText()
            var actionMeta: [String: VectorJSONValue] = [:]
            if let explicitID, !explicitID.isEmpty, explicitID != "NULL" {
                actionMeta["_id"] = .string(explicitID)
            }
            lines.append(VectorJSONValue.object(["create": .object(actionMeta)]).compactJSON())
            lines.append(VectorJSONValue.object(doc).compactJSON())
        }
        let ndjson = lines.joined(separator: "\n") + "\n"
        let (json, _) = try await ndjsonRequest(method: "POST", path: "/\(encoded)/_bulk?refresh=wait_for", ndjson: ndjson)
        try Self.checkBulkErrors(json)
        return json.objectValue?["items"]?.arrayValue?.count ?? rows.count
    }

    func deleteEntities(collection: String, in database: String,
                        primaryKeys: [VectorPrimaryKey], detail: VectorCollectionDetail?) async throws -> Int {
        guard !primaryKeys.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("没有可删除的文档 _id。")) }
        let encoded = try Self.encodePathSegment(collection)
        let lines = primaryKeys.map { key in
            VectorJSONValue.object(["delete": .object(["_id": .string(key.display)])]).compactJSON()
        }
        let ndjson = lines.joined(separator: "\n") + "\n"
        let (json, _) = try await ndjsonRequest(method: "POST", path: "/\(encoded)/_bulk?refresh=wait_for", ndjson: ndjson)
        try Self.checkBulkErrors(json)
        return primaryKeys.count
    }

    // MARK: - HTTP Transport

    private func jsonRequest(method: String, path: String,
                             body: [String: VectorJSONValue]? = nil) async throws -> (json: VectorJSONValue, preview: String) {
        let data: Data?
        let preview: String
        if let body {
            let bodyValue = VectorJSONValue.object(body)
            do {
                data = try JSONSerialization.data(withJSONObject: bodyValue.foundationObject, options: [.sortedKeys])
            } catch {
                throw VectorDBError(WorkbenchLocalization.string("无法编码请求 JSON。"))
            }
            preview = "\(method) \(path)\n\(bodyValue.prettyJSON())"
        } else {
            data = nil
            preview = "\(method) \(path)"
        }
        return try await sendRaw(method: method, path: path, bodyData: data,
                                 contentType: body != nil ? "application/json" : nil, preview: preview)
    }

    private func ndjsonRequest(method: String, path: String, ndjson: String) async throws -> (json: VectorJSONValue, preview: String) {
        try await sendRaw(method: method, path: path, bodyData: Data(ndjson.utf8),
                          contentType: "application/x-ndjson", preview: "\(method) \(path)\n\(ndjson)")
    }

    private func sendRaw(method: String, path: String, bodyData: Data?,
                         contentType: String?, preview: String) async throws -> (json: VectorJSONValue, preview: String) {
        guard let url = URL(string: path, relativeTo: profile.baseURL)?.absoluteURL else {
            throw VectorDBError(WorkbenchLocalization.string("无效的 Elasticsearch 请求地址。"))
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        if let authorizationHeader {
            req.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")
        }
        req.httpBody = bodyData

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
            throw VectorDBError(WorkbenchLocalization.string("请求 Elasticsearch 失败：\(error.localizedDescription)"))
        }

        let parsed: VectorJSONValue? = {
            guard !responseData.isEmpty, let obj = try? JSONSerialization.jsonObject(with: responseData) else { return nil }
            return VectorJSONValue(foundation: obj)
        }()

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            if let reason = Self.extractErrorReason(parsed) {
                throw VectorDBError(WorkbenchLocalization.string("Elasticsearch HTTP \(http.statusCode)：\(reason)"))
            }
            let snippet = String(data: responseData.prefix(240), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let suffix = snippet.isEmpty ? "" : WorkbenchLocalization.string("（\(snippet)）")
            throw VectorDBError(WorkbenchLocalization.string("Elasticsearch 返回 HTTP \(http.statusCode)\(suffix)。请确认地址、端口（默认 9200）和认证信息。"))
        }

        guard let parsed else {
            if responseData.isEmpty { return (.null, preview) }
            throw VectorDBError(WorkbenchLocalization.string("Elasticsearch 响应不是有效的 JSON。"))
        }
        return (parsed, preview)
    }

    // MARK: - Mapping, Query & Result Helpers

    private static func collectProperties(_ props: [String: VectorJSONValue], prefix: String, depth: Int,
                                          fields: inout [VectorFieldSchema], indexes: inout [VectorIndexInfo]) {
        guard depth <= 4 else { return }
        for key in props.keys.sorted() {
            guard let def = props[key]?.objectValue else { continue }
            let fullName = prefix.isEmpty ? key : "\(prefix).\(key)"
            let rawType = def["type"]?.stringValue ?? (def["properties"] != nil ? "object" : "unknown")
            let lower = rawType.lowercased()

            if lower == "dense_vector" || lower == "sparse_vector" || lower == "rank_features" {
                let dims = def["dims"]?.int64Value.map(Int.init)
                let similarity = def["similarity"]?.stringValue ?? "cosine"
                let idxOpts = def["index_options"]?.objectValue
                let idxType = idxOpts?["type"]?.stringValue ?? "hnsw"
                var params: [String: String] = [:]
                if let m = idxOpts?["m"] { params["m"] = m.displayText() }
                if let ef = idxOpts?["ef_construction"] { params["ef_construction"] = ef.displayText() }
                if let elemType = def["element_type"]?.stringValue { params["element_type"] = elemType }

                fields.append(VectorFieldSchema(
                    name: fullName,
                    dataType: dims.map { "\(rawType)(\($0))" } ?? rawType,
                    isPrimary: false,
                    autoID: false,
                    isVector: true,
                    dimension: dims,
                    maxLength: nil,
                    description: WorkbenchLocalization.string("similarity: \(similarity)")
                ))
                indexes.append(VectorIndexInfo(
                    indexName: "knn_\(fullName)",
                    fieldName: fullName,
                    indexType: idxType.uppercased(),
                    metricType: similarity,
                    params: params
                ))
            } else if let nestedProps = def["properties"]?.objectValue, !nestedProps.isEmpty {
                fields.append(VectorFieldSchema(
                    name: fullName,
                    dataType: rawType,
                    isPrimary: false,
                    autoID: false,
                    isVector: false,
                    dimension: nil,
                    maxLength: nil,
                    description: ""
                ))
                collectProperties(nestedProps, prefix: fullName, depth: depth + 1, fields: &fields, indexes: &indexes)
            } else {
                fields.append(VectorFieldSchema(
                    name: fullName,
                    dataType: rawType,
                    isPrimary: false,
                    autoID: false,
                    isVector: false,
                    dimension: nil,
                    maxLength: nil,
                    description: ""
                ))
            }
        }
    }

    static func parseQueryOrFilter(_ raw: String) throws -> VectorJSONValue? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("{") {
            guard let data = trimmed.data(using: .utf8) else {
                throw VectorDBError(WorkbenchLocalization.string("Elasticsearch Query DSL 必须是有效的 UTF-8 JSON。"))
            }
            let parsed: Any
            do { parsed = try JSONSerialization.jsonObject(with: data) }
            catch { throw VectorDBError(WorkbenchLocalization.string("Elasticsearch Query DSL JSON 格式错误：\(error.localizedDescription)")) }
            guard let dict = parsed as? [String: Any] else {
                throw VectorDBError(WorkbenchLocalization.string("Elasticsearch Query DSL 必须是 JSON 对象，例如 {\"term\":{\"city\":\"London\"}}。"))
            }
            return VectorJSONValue(foundation: dict)
        }
        // Treat non-JSON input as Lucene query_string shorthand (e.g. `city:London AND status:active`).
        return .object(["query_string": .object(["query": .string(trimmed)])])
    }

    private static func buildResult(hits: [VectorJSONValue], detail: VectorCollectionDetail?,
                                    includeScore: Bool, requestedLimit: Int,
                                    latencyMs: Int, preview: String, hasMore: Bool? = nil,
                                    reachedBrowseWindow: Int? = nil) -> VectorQueryResult {
        var orderedColumns: [String] = ["_id"]
        var seen: Set<String> = ["_id"]
        if includeScore {
            orderedColumns.append("score")
            seen.insert("score")
        }

        var entityRows: [VectorEntityRow] = []
        entityRows.reserveCapacity(hits.count)
        var sourceKeys: [String] = []
        let vectorFieldSet = Set(detail?.vectorFields.map(\.name) ?? [])

        for (idx, hit) in hits.enumerated() {
            guard let obj = hit.objectValue else { continue }
            var flat: [String: VectorJSONValue] = [:]
            let docID = obj["_id"]?.stringValue
            if let docID { flat["_id"] = .string(docID) }
            let score = obj["_score"]?.doubleValue
            if includeScore, let scoreVal = obj["_score"], scoreVal != .null {
                flat["score"] = scoreVal
            }
            if let source = obj["_source"]?.objectValue {
                for key in source.keys.sorted() {
                    guard let val = source[key] else { continue }
                    let col = (key == "_id" || (includeScore && key == "score")) ? "_source.\(key)" : key
                    flat[col] = val
                    if !vectorFieldSet.contains(col), seen.insert(col).inserted {
                        sourceKeys.append(col)
                    }
                }
            }

            let pk = docID.map(VectorPrimaryKey.string)
            entityRows.append(VectorEntityRow(
                id: pk.map { "\($0.display)#\(idx)" } ?? "row-\(idx)",
                primaryKeyValue: pk,
                distance: score,
                fields: flat,
                rawJSON: hit.prettyJSON()
            ))
        }

        orderedColumns.append(contentsOf: sourceKeys)
        for vecField in detail?.vectorFields.map(\.name) ?? [] {
            if entityRows.contains(where: { $0.fields[vecField] != nil }), seen.insert(vecField).inserted {
                orderedColumns.append(vecField)
            }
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
            truncated: entityRows.count >= requestedLimit,
            updates: -1
        )
        return VectorQueryResult(
            columns: orderedColumns,
            rows: entityRows,
            gridResult: gridResult,
            hasMore: hasMore ?? (entityRows.count >= requestedLimit),
            nextCursor: nil,
            latencyMs: latencyMs,
            requestPreview: preview,
            reachedBrowseWindow: reachedBrowseWindow
        )
    }

    private static func checkBulkErrors(_ json: VectorJSONValue) throws {
        guard json.objectValue?["errors"]?.boolValue == true,
              let items = json.objectValue?["items"]?.arrayValue else { return }
        for item in items {
            guard let actionDict = item.objectValue?.values.first?.objectValue,
                  let err = actionDict["error"] else { continue }
            let reason = err.objectValue?["reason"]?.stringValue ?? err.displayText()
            throw VectorDBError(WorkbenchLocalization.string("Elasticsearch 批量操作失败：\(reason)"))
        }
    }

    private static func extractErrorReason(_ value: VectorJSONValue?) -> String? {
        guard let obj = value?.objectValue else { return nil }
        if let errObj = obj["error"]?.objectValue {
            if let rootCause = errObj["root_cause"]?.arrayValue?.first?.objectValue?["reason"]?.stringValue, !rootCause.isEmpty {
                return rootCause
            }
            if let reason = errObj["reason"]?.stringValue, !reason.isEmpty { return reason }
        }
        if let errStr = obj["error"]?.stringValue, !errStr.isEmpty { return errStr }
        if let msg = obj["message"]?.stringValue, !msg.isEmpty { return msg }
        return nil
    }

    static func isValidIndexName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 255, name == name.lowercased(),
              !name.hasPrefix("-"), !name.hasPrefix("_"), !name.hasPrefix("+"),
              name != ".", name != ".." else { return false }
        let forbidden = CharacterSet(charactersIn: "\\/*?\"<>|, #").union(.whitespacesAndNewlines)
        return name.rangeOfCharacter(from: forbidden) == nil
    }

    private static func encodePathSegment(_ raw: String) throws -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        guard let encoded = raw.addingPercentEncoding(withAllowedCharacters: allowed), !encoded.isEmpty else {
            throw VectorDBError(WorkbenchLocalization.string("索引名称包含无效字符。"))
        }
        return encoded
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
            return WorkbenchLocalization.string("无法连接到 Elasticsearch 服务器，请检查主机地址、端口（默认 9200）和网络状态。")
        case .timedOut:
            return WorkbenchLocalization.string("连接或查询超时，请检查 Elasticsearch 响应或缩小返回条数。")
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
