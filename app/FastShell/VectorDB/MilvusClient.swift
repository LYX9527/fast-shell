import Foundation
import WorkbenchCore

/// Native Swift client for Milvus RESTful API v2 (`/v2/vectordb/...`), compatible with
/// self-hosted Milvus 2.4+ and Zilliz Cloud.
actor MilvusClient: VectorDBClient {
    private let profile: VectorDBProfile
    private let authToken: String?
    private let session: URLSession

    init(profile: VectorDBProfile, secret: String, configuration: URLSessionConfiguration? = nil) {
        self.profile = profile
        if !profile.username.isEmpty && !secret.isEmpty {
            self.authToken = "\(profile.username):\(secret)"
        } else if !secret.isEmpty {
            self.authToken = secret
        } else {
            self.authToken = nil
        }

        self.session = VectorDBHTTP.makeSession(profile: profile, configuration: configuration)
    }

    func close() async {
        session.invalidateAndCancel()
    }

    func testConnection() async throws {
        if profile.isServer {
            _ = try await listDatabases()
        } else {
            _ = try await listCollections(in: profile.database)
        }
    }

    func listDatabases() async throws -> [String] {
        do {
            let (data, _) = try await post("/v2/vectordb/databases/list", body: [:])
            if let names = data.arrayValue?.compactMap(\.stringValue), !names.isEmpty {
                return names.sorted { lhs, rhs in
                    if lhs == "default" { return true }
                    if rhs == "default" { return false }
                    return lhs.localizedStandardCompare(rhs) == .orderedAscending
                }
            }
            return [profile.database.isEmpty ? profile.engine.defaultDatabase : profile.database]
        } catch let originalError as VectorDBError {
            // Zilliz Cloud serverless or restricted RBAC users may not have `databases/list` permission.
            // Verify connectivity against the target/default database via `collections/list`.
            let fallback = profile.database.isEmpty ? profile.engine.defaultDatabase : profile.database
            do {
                _ = try await listCollections(in: fallback)
                return [fallback]
            } catch {
                throw originalError
            }
        }
    }

    func listCollections(in database: String) async throws -> [String] {
        let (data, _) = try await post("/v2/vectordb/collections/list", body: dbBody(database))
        let names = data.arrayValue?.compactMap(\.stringValue) ?? []
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func describeCollection(_ name: String, in database: String) async throws -> VectorCollectionDetail {
        let base = dbBody(database, extra: ["collectionName": .string(name)])
        let (described, _) = try await post("/v2/vectordb/collections/describe", body: base)
        guard let object = described.objectValue else {
            throw VectorDBError(WorkbenchLocalization.string("无法解析 Collection「\(name)」的元数据。"))
        }

        // Fetch stats, load state, and partitions opportunistically; failures shouldn't block schema inspection.
        let statsData = try? await post("/v2/vectordb/collections/get_stats", body: base).data
        let loadData = try? await post("/v2/vectordb/collections/get_load_state", body: base).data
        let partitionData = try? await post("/v2/vectordb/partitions/list", body: base).data

        let fields = Self.parseFields(object["fields"]?.arrayValue ?? [])
        var indexes = Self.parseIndexes(object["indexes"]?.arrayValue ?? [])
        if indexes.isEmpty,
           let indexNames = try? await post("/v2/vectordb/indexes/list", body: base).data.arrayValue?.compactMap(\.stringValue),
           !indexNames.isEmpty {
            for indexName in indexNames.prefix(16) {
                let idxBody = dbBody(database, extra: ["collectionName": .string(name), "indexName": .string(indexName)])
                if let idxItems = try? await post("/v2/vectordb/indexes/describe", body: idxBody).data.arrayValue {
                    indexes.append(contentsOf: Self.parseIndexes(idxItems))
                }
            }
        }

        let loadState = loadData?.objectValue?["loadState"]?.stringValue
            ?? object["load"]?.stringValue
            ?? ""
        let rowCount = statsData?.objectValue?["rowCount"]?.int64Value
        let shardsNum = object["shardsNum"]?.int64Value.map(Int.init)
        let enableDynamicField = object["enableDynamicField"]?.boolValue ?? false
        let description = object["description"]?.stringValue ?? ""
        let partitions = partitionData?.arrayValue?.compactMap(\.stringValue) ?? []

        return VectorCollectionDetail(
            database: database,
            name: object["collectionName"]?.stringValue ?? name,
            description: description,
            loadState: loadState,
            rowCount: rowCount,
            shardsNum: shardsNum,
            enableDynamicField: enableDynamicField,
            fields: fields,
            indexes: indexes,
            partitions: partitions,
            rawJSON: described.prettyJSON()
        )
    }

    func loadCollection(_ name: String, in database: String) async throws {
        _ = try await post("/v2/vectordb/collections/load", body: dbBody(database, extra: ["collectionName": .string(name)]))
    }

    func releaseCollection(_ name: String, in database: String) async throws {
        _ = try await post("/v2/vectordb/collections/release", body: dbBody(database, extra: ["collectionName": .string(name)]))
    }

    func createCollection(_ request: VectorCreateCollectionRequest) async throws {
        let name = request.collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("请输入 Collection 名称。")) }
        guard (1...32_768).contains(request.dimension) else {
            throw VectorDBError(WorkbenchLocalization.string("向量维度必须在 1 到 32768 之间。"))
        }
        let primary = request.primaryFieldName.trimmingCharacters(in: .whitespacesAndNewlines)
        let vector = request.vectorFieldName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !primary.isEmpty, !vector.isEmpty else {
            throw VectorDBError(WorkbenchLocalization.string("请填写主键字段名和向量字段名。"))
        }

        var params: [String: VectorJSONValue] = [
            "collectionName": .string(name),
            "dimension": .int(Int64(request.dimension)),
            "metricType": .string(request.metricType),
            "primaryFieldName": .string(primary),
            "vectorFieldName": .string(vector),
            "idType": .string(request.idType),
            "autoID": .bool(request.autoID),
            "params": .object([
                "enableDynamicField": .bool(request.enableDynamicField),
            ]),
        ]
        if request.idType == "VarChar" {
            params["params"] = .object([
                "enableDynamicField": .bool(request.enableDynamicField),
                "max_length": .string("256"),
            ])
        }
        _ = try await post("/v2/vectordb/collections/create", body: dbBody(request.database, extra: params))
    }

    func dropCollection(_ name: String, in database: String) async throws {
        _ = try await post("/v2/vectordb/collections/drop", body: dbBody(database, extra: ["collectionName": .string(name)]))
    }

    func queryEntities(collection: String, in database: String, request: VectorBrowseRequest,
                       detail: VectorCollectionDetail?) async throws -> VectorQueryResult {
        let limit = max(1, min(request.limit, 500))
        let offset = max(0, request.offset)
        let filter = request.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let outputFields = Self.outputFields(detail: detail, includeVectors: request.includeVectors)

        func makeBody(filter expr: String) -> [String: VectorJSONValue] {
            var body = dbBody(database, extra: [
                "collectionName": .string(collection),
                "filter": .string(expr),
                "limit": .int(Int64(limit)),
                "offset": .int(Int64(offset)),
                "outputFields": .array(outputFields.map(VectorJSONValue.string)),
            ])
            if expr.isEmpty { body["filter"] = .string("") }
            return body
        }

        let start = ContinuousClock.now
        let data: VectorJSONValue
        let preview: String
        do {
            (data, preview) = try await post("/v2/vectordb/entities/query", body: makeBody(filter: filter))
        } catch let error as VectorDBError {
            // Older Milvus deployments reject empty filter strings; fall back cleanly using the primary key.
            if filter.isEmpty, let fallbackExpr = Self.defaultFilter(for: detail) {
                (data, preview) = try await post("/v2/vectordb/entities/query", body: makeBody(filter: fallbackExpr))
            } else {
                throw error
            }
        }
        let latencyMs = Self.elapsedMs(since: start)
        let items = data.arrayValue ?? []
        return Self.buildResult(items: items, detail: detail, includeDistance: false,
                                requestedLimit: limit, latencyMs: latencyMs, preview: preview)
    }

    func searchVectors(in database: String, request: VectorSearchRequest,
                       detail: VectorCollectionDetail?) async throws -> VectorQueryResult {
        let collection = request.collection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collection.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("请选择要检索的 Collection。")) }
        let targetField = request.vectorField.isEmpty
            ? (detail?.vectorFields.first?.name ?? "")
            : request.vectorField
        guard !targetField.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("请选择目标向量字段。")) }

        let expectedDim = detail?.fields.first(where: { $0.name == targetField })?.dimension
        let vector = try VectorInputParser.parse(request.vectorText, expectedDimension: expectedDim)
        let limit = max(1, min(request.limit, 500))
        let offset = max(0, request.offset)
        let outputFields = Self.outputFields(detail: detail, includeVectors: request.includeVectors)

        var extra: [String: VectorJSONValue] = [
            "collectionName": .string(collection),
            "annsField": .string(targetField),
            "data": .array([.array(vector.map(VectorJSONValue.double))]),
            "limit": .int(Int64(limit)),
            "offset": .int(Int64(offset)),
            "outputFields": .array(outputFields.map(VectorJSONValue.string)),
        ]
        let filter = request.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !filter.isEmpty {
            extra["filter"] = .string(filter)
        }
        if let metric = detail?.metricType(for: targetField), !metric.isEmpty {
            extra["searchParams"] = .object(["metricType": .string(metric)])
        }

        let start = ContinuousClock.now
        let (data, preview) = try await post("/v2/vectordb/entities/search", body: dbBody(database, extra: extra))
        let latencyMs = Self.elapsedMs(since: start)

        // Milvus REST v2 returns a flat array of hit objects for a single vector, or nested [[hit, ...]] in some versions.
        let rawList = data.arrayValue ?? []
        let items: [VectorJSONValue]
        if let firstNested = rawList.first?.arrayValue {
            items = firstNested
        } else {
            items = rawList
        }
        return Self.buildResult(items: items, detail: detail, includeDistance: true,
                                requestedLimit: limit, latencyMs: latencyMs, preview: preview)
    }

    func insertEntities(collection: String, in database: String,
                        rows: [[String: VectorJSONValue]], detail: VectorCollectionDetail? = nil) async throws -> Int {
        guard !rows.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("没有可插入的记录。")) }
        let body = dbBody(database, extra: [
            "collectionName": .string(collection),
            "data": .array(rows.map(VectorJSONValue.object)),
        ])
        let (data, _) = try await post("/v2/vectordb/entities/insert", body: body)
        if let count = data.objectValue?["insertCount"]?.int64Value {
            return Int(count)
        }
        return rows.count
    }

    func deleteEntities(collection: String, in database: String,
                        primaryKeys: [VectorPrimaryKey], detail: VectorCollectionDetail?) async throws -> Int {
        guard let pkName = detail?.primaryKeyField?.name else {
            throw VectorDBError(WorkbenchLocalization.string("无法识别主键字段，未能执行删除。"))
        }
        guard !primaryKeys.isEmpty else {
            throw VectorDBError(WorkbenchLocalization.string("没有可删除的主键值。"))
        }
        let literals = primaryKeys.map(\.milvusLiteral).joined(separator: ", ")
        return try await deleteEntities(collection: collection, in: database, filter: "\(pkName) in [\(literals)]")
    }

    func deleteEntities(collection: String, in database: String, filter: String) async throws -> Int {
        let expr = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expr.isEmpty else { throw VectorDBError(WorkbenchLocalization.string("删除操作必须指定过滤条件。")) }
        let body = dbBody(database, extra: [
            "collectionName": .string(collection),
            "filter": .string(expr),
        ])
        let (data, _) = try await post("/v2/vectordb/entities/delete", body: body)
        return Int(data.objectValue?["deleteCount"]?.int64Value ?? 0)
    }

    // MARK: - HTTP & Envelope

    private func dbBody(_ database: String, extra: [String: VectorJSONValue] = [:]) -> [String: VectorJSONValue] {
        var body = extra
        let db = database.trimmingCharacters(in: .whitespacesAndNewlines)
        if !db.isEmpty {
            body["dbName"] = .string(db)
        }
        return body
    }

    private func post(_ path: String, body: [String: VectorJSONValue]) async throws -> (data: VectorJSONValue, preview: String) {
        guard let url = URL(string: path, relativeTo: profile.baseURL)?.absoluteURL else {
            throw VectorDBError(WorkbenchLocalization.string("无效的 Milvus 请求地址。"))
        }
        let bodyValue = VectorJSONValue.object(body)
        let payloadData: Data
        do {
            payloadData = try JSONSerialization.data(withJSONObject: bodyValue.foundationObject, options: [.sortedKeys])
        } catch {
            throw VectorDBError(WorkbenchLocalization.string("无法编码请求 JSON。"))
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = payloadData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let authToken {
            request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        }

        let preview = "POST \(path)\n\(bodyValue.prettyJSON())"

        let responseData: Data
        let response: URLResponse
        do {
            (responseData, response) = try await VectorDBHTTP.receive(session, request: request)
        } catch let error as VectorDBError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw VectorDBError(Self.describeURLError(error))
        } catch {
            throw VectorDBError(WorkbenchLocalization.string("请求 Milvus 失败：\(error.localizedDescription)"))
        }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            if let parsed = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any],
               let msg = parsed["message"] as? String, !msg.isEmpty {
                throw VectorDBError(WorkbenchLocalization.string("Milvus HTTP \(http.statusCode)：\(msg)"))
            }
            let snippet = String(data: responseData.prefix(240), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let suffix = snippet.isEmpty ? "" : WorkbenchLocalization.string("（\(snippet)）")
            throw VectorDBError(WorkbenchLocalization.string("Milvus 返回 HTTP \(http.statusCode)\(suffix)。请确认地址与 Milvus RESTful v2 端口（默认 19530）。"))
        }

        let rawJSON: Any
        do {
            rawJSON = try JSONSerialization.jsonObject(with: responseData)
        } catch {
            throw VectorDBError(WorkbenchLocalization.string("Milvus 响应不是有效的 JSON（请确认连接的是 Milvus 2.4+ REST v2 接口）。"))
        }

        let envelope = VectorJSONValue(foundation: rawJSON)
        guard let obj = envelope.objectValue else {
            throw VectorDBError(WorkbenchLocalization.string("Milvus 响应格式异常。"))
        }

        guard let code = obj["code"]?.int64Value else {
            throw VectorDBError(WorkbenchLocalization.string("响应缺少 Milvus 状态码，请检查 REST v2 接口地址。"))
        }
        if code != 0 && code != 200 {
            let msg = obj["message"]?.stringValue ?? WorkbenchLocalization.string("错误码 \(code)")
            throw VectorDBError(WorkbenchLocalization.string("Milvus 错误（code \(code)）：\(msg)"))
        }

        return (obj["data"] ?? .null, preview)
    }

    // MARK: - Parsing & Formatting Helpers

    private static func parseFields(_ raw: [VectorJSONValue]) -> [VectorFieldSchema] {
        raw.compactMap { item in
            guard let obj = item.objectValue, let name = obj["name"]?.stringValue else { return nil }
            let type = obj["type"]?.stringValue ?? obj["dataType"]?.stringValue ?? "Unknown"
            let isPrimary = obj["primaryKey"]?.boolValue ?? obj["isPrimaryKey"]?.boolValue ?? false
            let autoID = obj["autoId"]?.boolValue ?? obj["autoID"]?.boolValue ?? false
            let description = obj["description"]?.stringValue ?? ""

            var dim: Int?
            var maxLength: Int?
            if let params = obj["params"]?.arrayValue {
                for entry in params {
                    guard let p = entry.objectValue, let key = p["key"]?.stringValue else { continue }
                    if key == "dim", let v = p["value"]?.int64Value { dim = Int(v) }
                    if key == "max_length", let v = p["value"]?.int64Value { maxLength = Int(v) }
                }
            } else if let params = obj["params"]?.objectValue {
                if let v = params["dim"]?.int64Value { dim = Int(v) }
                if let v = params["max_length"]?.int64Value { maxLength = Int(v) }
            }
            if dim == nil, let v = obj["dim"]?.int64Value { dim = Int(v) }

            let lower = type.lowercased()
            let isVector = lower.contains("vector") || dim != nil

            return VectorFieldSchema(
                name: name,
                dataType: type,
                isPrimary: isPrimary,
                autoID: autoID,
                isVector: isVector,
                dimension: dim,
                maxLength: maxLength,
                description: description
            )
        }
    }

    private static func parseIndexes(_ raw: [VectorJSONValue]) -> [VectorIndexInfo] {
        raw.compactMap { item in
            guard let obj = item.objectValue else { return nil }
            let indexName = obj["indexName"]?.stringValue ?? ""
            let fieldName = obj["fieldName"]?.stringValue ?? ""
            guard !indexName.isEmpty || !fieldName.isEmpty else { return nil }
            let indexType = obj["indexType"]?.stringValue ?? ""
            let metricType = obj["metricType"]?.stringValue ?? ""
            var params: [String: String] = [:]
            if let paramObj = obj["params"]?.objectValue {
                for (k, v) in paramObj { params[k] = v.displayText() }
            } else if let paramArr = obj["params"]?.arrayValue {
                for entry in paramArr {
                    if let p = entry.objectValue, let k = p["key"]?.stringValue, let v = p["value"] {
                        params[k] = v.displayText()
                    }
                }
            }
            return VectorIndexInfo(indexName: indexName, fieldName: fieldName, indexType: indexType,
                                   metricType: metricType, params: params)
        }
    }

    private static func outputFields(detail: VectorCollectionDetail?, includeVectors: Bool) -> [String] {
        guard let detail, !detail.fields.isEmpty else { return ["*"] }
        if includeVectors { return ["*"] }
        let scalars = detail.scalarFields.map(\.name)
        if detail.enableDynamicField {
            // When dynamic fields are enabled and vectors are excluded, request scalar fields;
            // Milvus v2 doesn't have a "-vector" wildcard, so if there are no scalar fields fall back to ["*"].
            return scalars.isEmpty ? ["*"] : scalars
        }
        return scalars.isEmpty ? ["*"] : scalars
    }

    private static func defaultFilter(for detail: VectorCollectionDetail?) -> String? {
        guard let pk = detail?.primaryKeyField else { return nil }
        let lower = pk.dataType.lowercased()
        if lower.contains("varchar") || lower.contains("string") {
            return "\(pk.name) != \"\""
        }
        return "\(pk.name) >= 0"
    }

    private static func buildResult(items: [VectorJSONValue], detail: VectorCollectionDetail?,
                                    includeDistance: Bool, requestedLimit: Int,
                                    latencyMs: Int, preview: String) -> VectorQueryResult {
        let pkName = detail?.primaryKeyField?.name
        var orderedColumns: [String] = []
        var seen: Set<String> = []

        func addColumn(_ col: String) {
            if seen.insert(col).inserted { orderedColumns.append(col) }
        }

        if let pkName { addColumn(pkName) }
        if includeDistance { addColumn("distance") }
        if let detail {
            for field in detail.fields where !field.isVector { addColumn(field.name) }
        }

        var entityRows: [VectorEntityRow] = []
        entityRows.reserveCapacity(items.count)

        var dynamicColumns: [String] = []
        for (idx, item) in items.enumerated() {
            guard let dict = item.objectValue else { continue }
            for key in dict.keys.sorted() where !seen.contains(key) {
                if detail?.vectorFields.contains(where: { $0.name == key }) == true { continue }
                dynamicColumns.append(key)
                seen.insert(key)
            }
            let pkVal: VectorPrimaryKey? = {
                let candidate = pkName.flatMap { dict[$0] } ?? dict["id"]
                guard let candidate else { return nil }
                if case let .int(intVal) = candidate { return .int64(intVal) }
                if let strVal = candidate.stringValue {
                    return .string(strVal)
                }
                return nil
            }()
            let distance = dict["distance"]?.doubleValue ?? dict["score"]?.doubleValue
            let rowID = pkVal.map { "\($0.display)#\(idx)" } ?? "row-\(idx)"
            entityRows.append(VectorEntityRow(
                id: rowID,
                primaryKeyValue: pkVal,
                distance: distance,
                fields: dict,
                rawJSON: item.prettyJSON()
            ))
        }
        orderedColumns.append(contentsOf: dynamicColumns)

        // Append vector columns at the end if actually present in the returned rows.
        if let detail {
            for field in detail.vectorFields {
                if entityRows.contains(where: { $0.fields[field.name] != nil }) {
                    addColumn(field.name)
                }
            }
        }

        // Remove unused schema columns when results are non-empty and none of the rows carry them
        // (except keep distance if includeDistance and present).
        if !entityRows.isEmpty {
            orderedColumns = orderedColumns.filter { col in
                entityRows.contains(where: { $0.fields[col] != nil })
            }
        }

        let gridRows: [[TabularCell]] = entityRows.map { row in
            orderedColumns.map { col in
                if let value = row.fields[col] {
                    if col == "distance", let d = value.doubleValue {
                        return TabularCell(kind: .number, value: String(format: "%.6f", d))
                    }
                    return value.toGridCell()
                }
                return TabularCell(kind: .null, value: "")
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
            hasMore: entityRows.count >= requestedLimit,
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
            return WorkbenchLocalization.string("无法连接到 Milvus 服务器，请检查主机地址、端口和网络状态。")
        case .timedOut:
            return WorkbenchLocalization.string("连接或查询超时，请检查服务器响应或缩小返回条数。")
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

extension VectorPrimaryKey {
    /// Formats a Milvus filter literal for safe primary-key equality / `in` expressions.
    var milvusLiteral: String {
        switch self {
        case let .int64(v):
            return String(v)
        case let .uint64(v):
            return String(v)
        case let .string(v):
            let escaped = v
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        }
    }
}
