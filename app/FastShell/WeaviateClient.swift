import Foundation

/// Native Swift client for Weaviate REST + GraphQL API (`/v1/schema`, `/v1/objects`,
/// `/v1/batch/objects`, `/v1/graphql`), supporting self-hosted Weaviate 1.24+ and Weaviate Cloud.
actor WeaviateClient: VectorDBClient {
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
        _ = try await listCollections(in: profile.engine.defaultDatabase)
        return [profile.engine.defaultDatabase]
    }

    func listCollections(in database: String) async throws -> [String] {
        let (json, _) = try await restRequest(method: "GET", path: "/v1/schema")
        guard let classes = json.objectValue?["classes"]?.arrayValue else {
            throw VectorDBError("响应缺少 Weaviate Schema，请检查 REST 接口地址。")
        }
        let names = classes.compactMap { $0.objectValue?["class"]?.stringValue }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func describeCollection(_ name: String, in database: String) async throws -> VectorCollectionDetail {
        let encoded = try Self.encodePathSegment(name)
        let (json, _) = try await restRequest(method: "GET", path: "/v1/schema/\(encoded)")
        guard let obj = json.objectValue else {
            throw VectorDBError("无法解析 Weaviate Collection「\(name)」的 Schema。")
        }

        var fields: [VectorFieldSchema] = [
            VectorFieldSchema(
                name: "id",
                dataType: "UUID",
                isPrimary: true,
                autoID: true,
                isVector: false,
                dimension: nil,
                maxLength: nil,
                description: "Weaviate Object UUID"
            ),
        ]
        var indexes: [VectorIndexInfo] = []

        if let vectorConfig = obj["vectorConfig"]?.objectValue, !vectorConfig.isEmpty {
            // Weaviate 1.24+ named vectors
            for vecName in vectorConfig.keys.sorted() {
                let cfg = vectorConfig[vecName]?.objectValue
                let idxType = cfg?["vectorIndexType"]?.stringValue ?? "hnsw"
                let idxCfg = cfg?["vectorIndexConfig"]?.objectValue
                let distance = idxCfg?["distance"]?.stringValue ?? "cosine"
                let vectorizerDesc: String = {
                    if let v = cfg?["vectorizer"]?.objectValue?.keys.sorted().first { return "vectorizer: \(v)" }
                    return "命名向量"
                }()
                fields.append(VectorFieldSchema(
                    name: vecName,
                    dataType: "NamedVector",
                    isPrimary: false,
                    autoID: false,
                    isVector: true,
                    dimension: nil,
                    maxLength: nil,
                    description: vectorizerDesc
                ))
                indexes.append(VectorIndexInfo(
                    indexName: "\(idxType)_\(vecName)",
                    fieldName: vecName,
                    indexType: idxType.uppercased(),
                    metricType: distance,
                    params: Self.extractIndexParams(idxCfg)
                ))
            }
        } else {
            // Classic single unnamed vector
            let idxType = obj["vectorIndexType"]?.stringValue ?? "hnsw"
            let idxCfg = obj["vectorIndexConfig"]?.objectValue
            let distance = idxCfg?["distance"]?.stringValue ?? "cosine"
            let vectorizer = obj["vectorizer"]?.stringValue ?? "none"
            fields.append(VectorFieldSchema(
                name: Self.unnamedVectorField,
                dataType: "Vector",
                isPrimary: false,
                autoID: false,
                isVector: true,
                dimension: nil,
                maxLength: nil,
                description: "vectorizer: \(vectorizer)"
            ))
            indexes.append(VectorIndexInfo(
                indexName: idxType,
                fieldName: Self.unnamedVectorField,
                indexType: idxType.uppercased(),
                metricType: distance,
                params: Self.extractIndexParams(idxCfg)
            ))
        }

        if let properties = obj["properties"]?.arrayValue {
            for prop in properties {
                guard let p = prop.objectValue, let propName = p["name"]?.stringValue else { continue }
                let types = p["dataType"]?.arrayValue?.compactMap(\.stringValue) ?? []
                let dataType = types.isEmpty ? "text" : types.joined(separator: " | ")
                let desc = p["description"]?.stringValue ?? ""
                fields.append(VectorFieldSchema(
                    name: propName,
                    dataType: dataType,
                    isPrimary: false,
                    autoID: false,
                    isVector: false,
                    dimension: nil,
                    maxLength: nil,
                    description: desc
                ))
            }
        }

        let shardsNum = obj["shardingConfig"]?.objectValue?["desiredCount"]?.int64Value.map(Int.init)
        let description = obj["description"]?.stringValue ?? ""

        // Opportunistically fetch object count via GraphQL Aggregate
        let rowCount = await fetchObjectCount(className: name)

        // Opportunistically fetch tenants if multi-tenancy is enabled
        var tenants: [String] = []
        if obj["multiTenancyConfig"]?.objectValue?["enabled"]?.boolValue == true,
           let tenantJSON = try? await restRequest(method: "GET", path: "/v1/schema/\(encoded)/tenants").json.arrayValue {
            tenants = tenantJSON.compactMap { $0.objectValue?["name"]?.stringValue }.sorted()
        }

        return VectorCollectionDetail(
            database: database,
            name: obj["class"]?.stringValue ?? name,
            description: description,
            loadState: "READY",
            rowCount: rowCount,
            shardsNum: shardsNum,
            enableDynamicField: true,
            fields: fields,
            indexes: indexes,
            partitions: tenants,
            rawJSON: json.prettyJSON()
        )
    }

    func loadCollection(_ name: String, in database: String) async throws {}
    func releaseCollection(_ name: String, in database: String) async throws {}

    func createCollection(_ request: VectorCreateCollectionRequest) async throws {
        let name = request.collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw VectorDBError("请输入 Collection 名称。") }
        guard Self.isValidGraphQLIdentifier(name), name.first?.isUppercase == true else {
            throw VectorDBError("Weaviate Collection 名称必须以大写英文字母开头，且仅包含字母、数字和下划线（例如 Article）。")
        }

        let vecField = request.vectorFieldName.trimmingCharacters(in: .whitespacesAndNewlines)
        var body: [String: VectorJSONValue] = [
            "class": .string(name),
            "properties": .array([
                .object([
                    "name": .string("text"),
                    "dataType": .array([.string("text")]),
                ]),
            ]),
        ]

        if vecField.isEmpty || vecField == Self.unnamedVectorField || vecField == "vector" {
            body["vectorizer"] = .string("none")
            body["vectorIndexType"] = .string("hnsw")
            body["vectorIndexConfig"] = .object([
                "distance": .string(request.metricType),
            ])
        } else {
            guard Self.isValidGraphQLIdentifier(vecField) else {
                throw VectorDBError("命名向量字段名只能包含字母、数字和下划线。")
            }
            body["vectorConfig"] = .object([
                vecField: .object([
                    "vectorizer": .object(["none": .object([:])]),
                    "vectorIndexType": .string("hnsw"),
                    "vectorIndexConfig": .object([
                        "distance": .string(request.metricType),
                    ]),
                ]),
            ])
        }

        _ = try await restRequest(method: "POST", path: "/v1/schema", body: body)
    }

    func dropCollection(_ name: String, in database: String) async throws {
        let encoded = try Self.encodePathSegment(name)
        _ = try await restRequest(method: "DELETE", path: "/v1/schema/\(encoded)")
    }

    func queryEntities(collection: String, in database: String, request: VectorBrowseRequest,
                       detail: VectorCollectionDetail?) async throws -> VectorQueryResult {
        let limit = max(1, min(request.limit, 500))
        let offset = max(0, request.offset)
        let filter = request.filter.trimmingCharacters(in: .whitespacesAndNewlines)

        if filter.isEmpty {
            let encodedClass = try Self.encodeQueryValue(collection)
            var path = "/v1/objects?class=\(encodedClass)&limit=\(limit)&offset=\(offset)"
            if request.includeVectors { path += "&include=vector" }

            let start = ContinuousClock.now
            let (json, preview) = try await restRequest(method: "GET", path: path)
            let latencyMs = Self.elapsedMs(since: start)
            let objects = json.objectValue?["objects"]?.arrayValue ?? []
            return Self.buildRESTResult(objects: objects, detail: detail, includeVectors: request.includeVectors,
                                        requestedLimit: limit, latencyMs: latencyMs, preview: preview)
        } else {
            guard Self.isValidGraphQLIdentifier(collection) else {
                throw VectorDBError("Collection 名称不符合 GraphQL 标识符规范。")
            }
            let whereClause = try Self.buildGraphQLWhere(filter)
            let selection = Self.graphQLSelection(detail: detail, includeDistance: false, includeVectors: request.includeVectors)
            let query = """
            {
              Get {
                \(collection)(limit: \(limit), offset: \(offset), where: \(whereClause)) {
                  \(selection)
                }
              }
            }
            """
            let start = ContinuousClock.now
            let (data, preview) = try await graphQLRequest(query)
            let latencyMs = Self.elapsedMs(since: start)
            let items = data.objectValue?["Get"]?.objectValue?[collection]?.arrayValue ?? []
            return Self.buildGraphQLResult(items: items, detail: detail, includeDistance: false,
                                           includeVectors: request.includeVectors, requestedLimit: limit,
                                           latencyMs: latencyMs, preview: preview)
        }
    }

    func searchVectors(in database: String, request: VectorSearchRequest,
                       detail: VectorCollectionDetail?) async throws -> VectorQueryResult {
        let collection = request.collection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collection.isEmpty else { throw VectorDBError("请选择要检索的 Collection。") }
        guard Self.isValidGraphQLIdentifier(collection) else {
            throw VectorDBError("Collection 名称不符合 GraphQL 标识符规范。")
        }

        let targetField = request.vectorField.isEmpty
            ? (detail?.vectorFields.first?.name ?? Self.unnamedVectorField)
            : request.vectorField
        let expectedDim = detail?.fields.first(where: { $0.name == targetField })?.dimension
        let vector = try VectorInputParser.parse(request.vectorText, expectedDimension: expectedDim)
        let limit = max(1, min(request.limit, 500))
        let offset = max(0, request.offset)

        let vecLiteral = "[" + vector.map { String($0) }.joined(separator: ", ") + "]"
        var nearVectorParts = ["vector: \(vecLiteral)"]
        if !targetField.isEmpty && targetField != Self.unnamedVectorField {
            let escapedTarget = Self.escapeGraphQLString(targetField)
            nearVectorParts.append("targetVectors: [\"\(escapedTarget)\"]")
        }

        var args = [
            "nearVector: {\(nearVectorParts.joined(separator: ", "))}",
            "limit: \(limit)",
            "offset: \(offset)",
        ]
        let filter = request.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !filter.isEmpty {
            let whereClause = try Self.buildGraphQLWhere(filter)
            args.append("where: \(whereClause)")
        }

        let selection = Self.graphQLSelection(detail: detail, includeDistance: true, includeVectors: request.includeVectors)
        let query = """
        {
          Get {
            \(collection)(\(args.joined(separator: ", "))) {
              \(selection)
            }
          }
        }
        """

        let start = ContinuousClock.now
        let (data, preview) = try await graphQLRequest(query)
        let latencyMs = Self.elapsedMs(since: start)
        let items = data.objectValue?["Get"]?.objectValue?[collection]?.arrayValue ?? []
        return Self.buildGraphQLResult(items: items, detail: detail, includeDistance: true,
                                       includeVectors: request.includeVectors, requestedLimit: limit,
                                       latencyMs: latencyMs, preview: preview)
    }

    func insertEntities(collection: String, in database: String,
                        rows: [[String: VectorJSONValue]], detail: VectorCollectionDetail?) async throws -> Int {
        guard !rows.isEmpty else { throw VectorDBError("没有可插入的对象。") }

        let namedSingleVector: String? = {
            guard let detail, detail.vectorFields.count == 1,
                  let name = detail.vectorFields.first?.name,
                  name != Self.unnamedVectorField else { return nil }
            return name
        }()

        let batchObjects: [VectorJSONValue] = rows.map { row in
            var obj: [String: VectorJSONValue] = ["class": .string(collection)]
            if let idVal = row["id"]?.stringValue, !idVal.isEmpty {
                obj["id"] = .string(idVal)
            }
            if let explicitVectors = row["vectors"] {
                obj["vectors"] = explicitVectors
            } else if let rawVec = row["vector"] {
                if case .array = rawVec, let namedSingleVector {
                    obj["vectors"] = .object([namedSingleVector: rawVec])
                } else {
                    obj["vector"] = rawVec
                }
            }
            if let explicitProps = row["properties"] {
                obj["properties"] = explicitProps
            } else {
                var props: [String: VectorJSONValue] = [:]
                for (k, v) in row where k != "id" && k != "class" && k != "vector" && k != "vectors" && k != "properties" {
                    props[k] = v
                }
                obj["properties"] = .object(props)
            }
            return .object(obj)
        }

        let (response, _) = try await restRequest(method: "POST", path: "/v1/batch/objects", body: [
            "objects": .array(batchObjects),
        ])

        if let items = response.arrayValue {
            for item in items {
                if let errors = item.objectValue?["result"]?.objectValue?["errors"]?.objectValue?["error"]?.arrayValue,
                   let firstMsg = errors.first?.objectValue?["message"]?.stringValue, !firstMsg.isEmpty {
                    throw VectorDBError("Weaviate 写入失败：\(firstMsg)")
                }
            }
            return items.count
        }
        return batchObjects.count
    }

    func deleteEntities(collection: String, in database: String,
                        primaryKeys: [VectorPrimaryKey], detail: VectorCollectionDetail?) async throws -> Int {
        guard !primaryKeys.isEmpty else { throw VectorDBError("没有可删除的对象 UUID。") }
        let encodedClass = try Self.encodePathSegment(collection)
        var deleted = 0
        for key in primaryKeys {
            let encodedID = try Self.encodePathSegment(key.display)
            _ = try await restRequest(method: "DELETE", path: "/v1/objects/\(encodedClass)/\(encodedID)")
            deleted += 1
        }
        return deleted
    }

    // MARK: - HTTP & GraphQL Transport

    private func fetchObjectCount(className: String) async -> Int64? {
        guard Self.isValidGraphQLIdentifier(className) else { return nil }
        let query = "{ Aggregate { \(className) { meta { count } } } }"
        guard let (data, _) = try? await graphQLRequest(query) else { return nil }
        return data.objectValue?["Aggregate"]?.objectValue?[className]?.arrayValue?.first?
            .objectValue?["meta"]?.objectValue?["count"]?.int64Value
    }

    private func graphQLRequest(_ query: String) async throws -> (data: VectorJSONValue, preview: String) {
        let (json, _) = try await restRequest(method: "POST", path: "/v1/graphql", body: [
            "query": .string(query),
        ])
        if let errors = json.objectValue?["errors"]?.arrayValue, !errors.isEmpty {
            let messages = errors.compactMap { $0.objectValue?["message"]?.stringValue }.joined(separator: "; ")
            throw VectorDBError("Weaviate GraphQL 错误：\(messages.isEmpty ? "查询失败" : messages)")
        }
        return (json.objectValue?["data"] ?? .null, "POST /v1/graphql\n\(query)")
    }

    private func restRequest(method: String, path: String,
                             body: [String: VectorJSONValue]? = nil) async throws -> (json: VectorJSONValue, preview: String) {
        guard let url = URL(string: path, relativeTo: profile.baseURL)?.absoluteURL else {
            throw VectorDBError("无效的 Weaviate 请求地址。")
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let apiKey {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let preview: String
        if let body {
            let bodyValue = VectorJSONValue.object(body)
            do {
                req.httpBody = try JSONSerialization.data(withJSONObject: bodyValue.foundationObject, options: [.sortedKeys])
            } catch {
                throw VectorDBError("无法编码请求 JSON。")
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
            throw VectorDBError("请求 Weaviate 失败：\(error.localizedDescription)")
        }

        if let http = response as? HTTPURLResponse {
            if http.statusCode == 204 || responseData.isEmpty, (200...299).contains(http.statusCode) {
                return (.null, preview)
            }
            if !(200...299).contains(http.statusCode) {
                if let parsed = try? JSONSerialization.jsonObject(with: responseData),
                   let msg = Self.extractErrorMessage(VectorJSONValue(foundation: parsed)) {
                    throw VectorDBError("Weaviate HTTP \(http.statusCode)：\(msg)")
                }
                let snippet = String(data: responseData.prefix(240), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let suffix = snippet.isEmpty ? "" : "（\(snippet)）"
                throw VectorDBError("Weaviate 返回 HTTP \(http.statusCode)\(suffix)。请确认地址、端口（默认 8080）和 API Key。")
            }
        }

        if responseData.isEmpty { return (.null, preview) }

        let raw: Any
        do { raw = try JSONSerialization.jsonObject(with: responseData) }
        catch { throw VectorDBError("Weaviate 响应不是有效的 JSON（请确认连接的是 Weaviate HTTP/REST 端口）。") }
        return (VectorJSONValue(foundation: raw), preview)
    }

    // MARK: - GraphQL & Parsing Helpers

    private static func extractErrorMessage(_ value: VectorJSONValue) -> String? {
        if let list = value.objectValue?["error"]?.arrayValue,
           let msg = list.compactMap({ $0.objectValue?["message"]?.stringValue }).first, !msg.isEmpty {
            return msg
        }
        if let msg = value.objectValue?["message"]?.stringValue, !msg.isEmpty {
            return msg
        }
        return nil
    }

    private static func extractIndexParams(_ config: [String: VectorJSONValue]?) -> [String: String] {
        guard let config else { return [:] }
        var out: [String: String] = [:]
        for key in ["ef", "efConstruction", "maxConnections", "vectorCacheMaxObjects"] {
            if let v = config[key] { out[key] = v.displayText() }
        }
        return out
    }

    private static func isValidGraphQLIdentifier(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first else { return false }
        let isStart = (65...90).contains(first.value) || (97...122).contains(first.value) || first.value == 95
        guard isStart else { return false }
        return name.unicodeScalars.allSatisfy { s in
            (65...90).contains(s.value) || (97...122).contains(s.value) || (48...57).contains(s.value) || s.value == 95
        }
    }

    private static func escapeGraphQLString(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
    }

    /// Accepts either standard JSON (`{"path":["city"],"operator":"Equal","valueText":"London"}`)
    /// or native Weaviate GraphQL `where` input (`{path: ["city"], operator: Equal, valueText: "London"}`).
    static func buildGraphQLWhere(_ input: String) throws -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") && trimmed.hasSuffix("}") else {
            throw VectorDBError("Weaviate Where 过滤条件必须是 JSON 对象，例如 {\"path\":[\"city\"],\"operator\":\"Equal\",\"valueText\":\"London\"}。")
        }
        if let data = trimmed.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return try formatGraphQLInputObject(VectorJSONValue(foundation: parsed))
        }
        // Fallback: allow valid GraphQL-style object literal (e.g. unquoted keys / enums) if it has no newlines/control chars.
        guard !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t" }) else {
            throw VectorDBError("Weaviate Where 过滤条件包含无效控制字符。")
        }
        return trimmed
    }

    private static func formatGraphQLInputObject(_ value: VectorJSONValue, keyName: String? = nil) throws -> String {
        switch value {
        case .null:
            return "null"
        case let .bool(v):
            return v ? "true" : "false"
        case let .int(v):
            return String(v)
        case let .uint(v):
            return String(v)
        case let .double(v):
            return String(v)
        case let .string(s):
            if keyName == "operator", isValidGraphQLIdentifier(s) {
                return s
            }
            return "\"\(escapeGraphQLString(s))\""
        case let .array(items):
            let rendered = try items.map { try formatGraphQLInputObject($0) }
            return "[\(rendered.joined(separator: ", "))]"
        case let .object(dict):
            var entries: [String] = []
            for key in dict.keys.sorted() {
                guard isValidGraphQLIdentifier(key) else {
                    throw VectorDBError("Where 过滤条件包含无效字段名：「\(key)」。")
                }
                if let val = dict[key] {
                    let renderedVal = try formatGraphQLInputObject(val, keyName: key)
                    entries.append("\(key): \(renderedVal)")
                }
            }
            return "{\(entries.joined(separator: ", "))}"
        }
    }

    private static func graphQLSelection(detail: VectorCollectionDetail?, includeDistance: Bool,
                                         includeVectors: Bool) -> String {
        var parts: [String] = []
        if let detail {
            for field in detail.scalarFields where !field.isPrimary {
                // Skip cross-reference fields (uppercase type name) and nested object fields that need sub-selections.
                let lower = field.dataType.lowercased()
                let isNestedObject = lower.contains("object")
                let isCrossRef = field.dataType.first?.isUppercase == true && !lower.hasPrefix("uuid")
                if !isNestedObject && !isCrossRef && isValidGraphQLIdentifier(field.name) {
                    parts.append(field.name)
                }
            }
        }
        var additional = ["id"]
        if includeDistance {
            additional.append("distance")
        }
        if includeVectors {
            let namedVecs = detail?.vectorFields.map(\.name).filter { $0 != unnamedVectorField && isValidGraphQLIdentifier($0) } ?? []
            if !namedVecs.isEmpty {
                additional.append("vectors { \(namedVecs.joined(separator: " ")) }")
            } else {
                additional.append("vector")
            }
        }
        parts.append("_additional { \(additional.joined(separator: " ")) }")
        return parts.joined(separator: " ")
    }

    private static func buildRESTResult(objects: [VectorJSONValue], detail: VectorCollectionDetail?,
                                        includeVectors: Bool, requestedLimit: Int,
                                        latencyMs: Int, preview: String) -> VectorQueryResult {
        var orderedColumns: [String] = ["id"]
        var seen: Set<String> = ["id"]
        if let detail {
            for field in detail.scalarFields where !field.isPrimary {
                if seen.insert(field.name).inserted { orderedColumns.append(field.name) }
            }
        }

        var entityRows: [VectorEntityRow] = []
        entityRows.reserveCapacity(objects.count)
        var extraCols: [String] = []
        var hasVector = false

        for (idx, item) in objects.enumerated() {
            guard let obj = item.objectValue else { continue }
            var flat: [String: VectorJSONValue] = [:]
            let idStr = obj["id"]?.stringValue
            if let idStr { flat["id"] = .string(idStr) }

            if let props = obj["properties"]?.objectValue {
                for key in props.keys.sorted() {
                    if let v = props[key] {
                        let col = key == "id" ? "properties.id" : key
                        flat[col] = v
                        if seen.insert(col).inserted { extraCols.append(col) }
                    }
                }
            }
            if includeVectors {
                if let vectors = obj["vectors"], vectors != .null {
                    flat["vectors"] = vectors
                    hasVector = true
                } else if let vector = obj["vector"], vector != .null {
                    flat["vector"] = vector
                    hasVector = true
                }
            }

            let pk = idStr.map(VectorPrimaryKey.string)
            entityRows.append(VectorEntityRow(
                id: pk.map { "\($0.display)#\(idx)" } ?? "row-\(idx)",
                primaryKeyValue: pk,
                distance: nil,
                fields: flat,
                rawJSON: item.prettyJSON()
            ))
        }

        orderedColumns.append(contentsOf: extraCols)
        if hasVector {
            if entityRows.contains(where: { $0.fields["vectors"] != nil }) && seen.insert("vectors").inserted {
                orderedColumns.append("vectors")
            } else if entityRows.contains(where: { $0.fields["vector"] != nil }) && seen.insert("vector").inserted {
                orderedColumns.append("vector")
            }
        }
        if !entityRows.isEmpty {
            orderedColumns = orderedColumns.filter { col in
                entityRows.contains(where: { $0.fields[col] != nil })
            }
        }

        return makeQueryResult(columns: orderedColumns, rows: entityRows, requestedLimit: requestedLimit,
                               latencyMs: latencyMs, preview: preview)
    }

    private static func buildGraphQLResult(items: [VectorJSONValue], detail: VectorCollectionDetail?,
                                           includeDistance: Bool, includeVectors: Bool,
                                           requestedLimit: Int, latencyMs: Int, preview: String) -> VectorQueryResult {
        var orderedColumns: [String] = ["id"]
        var seen: Set<String> = ["id"]
        if includeDistance {
            orderedColumns.append("distance")
            seen.insert("distance")
        }
        if let detail {
            for field in detail.scalarFields where !field.isPrimary {
                if seen.insert(field.name).inserted { orderedColumns.append(field.name) }
            }
        }

        var entityRows: [VectorEntityRow] = []
        entityRows.reserveCapacity(items.count)
        var extraCols: [String] = []
        var hasVector = false

        for (idx, item) in items.enumerated() {
            guard let obj = item.objectValue else { continue }
            var flat: [String: VectorJSONValue] = [:]
            let additional = obj["_additional"]?.objectValue
            let idStr = additional?["id"]?.stringValue
            if let idStr { flat["id"] = .string(idStr) }

            let dist = additional?["distance"]?.doubleValue
            if includeDistance, let distVal = additional?["distance"] {
                flat["distance"] = distVal
            }
            if includeDistance, let certVal = additional?["certainty"], certVal != .null {
                flat["certainty"] = certVal
                if seen.insert("certainty").inserted { extraCols.append("certainty") }
            }

            for key in obj.keys.sorted() where key != "_additional" {
                if let v = obj[key] {
                    flat[key] = v
                    if seen.insert(key).inserted { extraCols.append(key) }
                }
            }
            if includeVectors {
                if let vectors = additional?["vectors"], vectors != .null {
                    flat["vectors"] = vectors
                    hasVector = true
                } else if let vector = additional?["vector"], vector != .null {
                    flat["vector"] = vector
                    hasVector = true
                }
            }

            let pk = idStr.map(VectorPrimaryKey.string)
            entityRows.append(VectorEntityRow(
                id: pk.map { "\($0.display)#\(idx)" } ?? "row-\(idx)",
                primaryKeyValue: pk,
                distance: dist,
                fields: flat,
                rawJSON: item.prettyJSON()
            ))
        }

        orderedColumns.append(contentsOf: extraCols)
        if hasVector {
            if entityRows.contains(where: { $0.fields["vectors"] != nil }) && seen.insert("vectors").inserted {
                orderedColumns.append("vectors")
            } else if entityRows.contains(where: { $0.fields["vector"] != nil }) && seen.insert("vector").inserted {
                orderedColumns.append("vector")
            }
        }
        if !entityRows.isEmpty {
            orderedColumns = orderedColumns.filter { col in
                entityRows.contains(where: { $0.fields[col] != nil })
            }
        }

        return makeQueryResult(columns: orderedColumns, rows: entityRows, requestedLimit: requestedLimit,
                               latencyMs: latencyMs, preview: preview)
    }

    private static func makeQueryResult(columns: [String], rows: [VectorEntityRow],
                                        requestedLimit: Int, latencyMs: Int, preview: String) -> VectorQueryResult {
        let gridRows: [[JDBCCell]] = rows.map { row in
            columns.map { col in
                guard let value = row.fields[col] else { return JDBCCell(kind: .null, value: "") }
                if (col == "distance" || col == "certainty"), let d = value.doubleValue {
                    return JDBCCell(kind: .number, value: String(format: "%.6f", d))
                }
                return value.toGridCell()
            }
        }
        let gridResult = JDBCResult(
            columns: columns,
            rows: gridRows,
            truncated: rows.count >= requestedLimit,
            updates: -1
        )
        return VectorQueryResult(
            columns: columns,
            rows: rows,
            gridResult: gridResult,
            hasMore: rows.count >= requestedLimit,
            nextCursor: nil,
            latencyMs: latencyMs,
            requestPreview: preview
        )
    }

    private static func encodePathSegment(_ raw: String) throws -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        guard let encoded = raw.addingPercentEncoding(withAllowedCharacters: allowed), !encoded.isEmpty else {
            throw VectorDBError("路径参数包含无效字符。")
        }
        return encoded
    }

    private static func encodeQueryValue(_ raw: String) throws -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#")
        guard let encoded = raw.addingPercentEncoding(withAllowedCharacters: allowed), !encoded.isEmpty else {
            throw VectorDBError("查询参数包含无效字符。")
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
            return "无法连接到 Weaviate 服务器，请检查主机地址、端口（默认 8080）和网络状态。"
        case .timedOut:
            return "连接或查询超时，请检查 Weaviate 服务响应或缩小返回条数。"
        case .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .secureConnectionFailed:
            return "TLS 证书校验失败。如使用自签名证书，请在高级设置中导入 CA 证书或切换为忽略证书校验。"
        case .cancelled:
            return "操作已取消。"
        default:
            return "网络错误：\(error.localizedDescription)"
        }
    }
}
