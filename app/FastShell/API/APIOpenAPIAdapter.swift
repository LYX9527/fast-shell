import Foundation
import WorkbenchConnectors

/// Local data-only OpenAPI v3.0/v3.1 & Swagger v2.0 JSON + YAML importer.
enum APIOpenAPIAdapter {
    struct ImportBundle: Sendable {
        let preview: APIInterchange.Preview
        let serverBaseURL: String?
    }

    private static let maxFileBytes = 4 * 1024 * 1024
    private static let httpMethods = ["get", "post", "put", "patch", "delete", "head", "options"]

    static func previewFile(_ url: URL) throws -> APIInterchange.Preview {
        try previewBundleFile(url).preview
    }

    static func previewBundleFile(_ url: URL) throws -> ImportBundle {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxFileBytes + 1) ?? Data()
        guard !data.isEmpty, data.count <= maxFileBytes else {
            throw APIProblem(localized: "OpenAPI / Swagger 文件为空或超过 4 MiB 上限。")
        }
        return try importBundle(data)
    }

    static func isOpenAPIDocument(_ root: [String: Any]) -> Bool {
        root["openapi"] != nil || root["swagger"] != nil
    }

    static func parseRootDictionary(_ data: Data) throws -> [String: Any] {
        guard !data.isEmpty, data.count <= maxFileBytes else {
            throw APIProblem(localized: "OpenAPI / Swagger 内容为空或超过 4 MiB 上限。")
        }
        if let jsonRoot = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           isOpenAPIDocument(jsonRoot) {
            return jsonRoot
        }
        if let yamlText = String(data: data, encoding: .utf8),
           let yamlRoot = (try? PureSwiftYAMLParser.parse(yamlText)) as? [String: Any],
           isOpenAPIDocument(yamlRoot) {
            return yamlRoot
        }
        throw APIProblem(localized: "不是有效的 OpenAPI v3 或 Swagger v2 (JSON / YAML) 文档。")
    }

    static func importDocument(_ data: Data) throws -> APIInterchange.Preview {
        try importBundle(data).preview
    }

    static func importBundle(_ data: Data) throws -> ImportBundle {
        let root = try parseRootDictionary(data)

        var notes = APIInterchangePolicy.Notes()
        let info = root["info"] as? [String: Any]
        let title = ((info?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : String($0.prefix(100))
        } ?? "OpenAPI"

        let rawServerURL = extractConcreteServerURL(from: root)
        let baseURL = rawServerURL != nil ? "{{baseUrl}}" : extractBaseURL(from: root)
        let defaultAuth = extractDefaultAuth(from: root)
        guard let paths = root["paths"] as? [String: Any], !paths.isEmpty else {
            throw APIProblem(localized: "OpenAPI 文档中未包含任何 paths 接口定义。")
        }

        var rootRequests: [APIRequest] = []
        var tagFolders: [String: [APIRequest]] = [:]
        var tagOrder: [String] = []
        var count = 0

        for pathKey in paths.keys.sorted() {
            guard let pathItem = resolveRef(paths[pathKey], in: root, depth: 0) as? [String: Any] else { continue }
            let pathParams = (pathItem["parameters"] as? [Any]) ?? []
            for method in httpMethods {
                guard let op = pathItem[method] as? [String: Any] else { continue }
                count += 1
                if count > 500 {
                    notes.add(title, "接口数量超过 500 条上限，已截断剩余接口。")
                    break
                }
                let request = buildRequest(
                    method: method.uppercased(),
                    rawPath: pathKey,
                    baseURL: baseURL,
                    operation: op,
                    sharedParameters: pathParams,
                    defaultAuth: defaultAuth,
                    root: root
                )
                let tags = (op["tags"] as? [String])?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty } ?? []
                if let firstTag = tags.first {
                    if tagFolders[firstTag] == nil { tagOrder.append(firstTag) }
                    tagFolders[firstTag, default: []].append(request)
                } else {
                    rootRequests.append(request)
                }
            }
            if count > 500 { break }
        }

        let folders = tagOrder.map { tag in
            APICollection(name: String(tag.prefix(100)), requests: tagFolders[tag] ?? [], auth: .init(kind: .inherit))
        }
        let collection = APICollection(name: title, requests: rootRequests, folders: folders, auth: defaultAuth)
        let preview = APIInterchange.Preview(collection: collection, warnings: notes.values)
        return ImportBundle(preview: preview, serverBaseURL: rawServerURL)
    }

    private static func extractConcreteServerURL(from root: [String: Any]) -> String? {
        let extracted = extractBaseURL(from: root)
        guard !extracted.isEmpty, extracted != "{{baseUrl}}", !extracted.hasPrefix("{{baseUrl}}") else {
            return nil
        }
        return extracted
    }

    private static func extractBaseURL(from root: [String: Any]) -> String {
        if let servers = root["servers"] as? [[String: Any]],
           let firstURL = servers.first?["url"] as? String {
            var resolved = firstURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if let vars = servers.first?["variables"] as? [String: [String: Any]] {
                for (k, spec) in vars {
                    let def = (spec["default"] as? String) ?? "{{\(k)}}"
                    resolved = resolved.replacingOccurrences(of: "{\(k)}", with: def)
                }
            }
            if resolved.hasPrefix("http://") || resolved.hasPrefix("https://") || resolved.hasPrefix("{{") {
                return resolved.hasSuffix("/") ? String(resolved.dropLast()) : resolved
            }
            if resolved.hasPrefix("/") {
                return "{{baseUrl}}" + (resolved == "/" ? "" : resolved)
            }
        }
        if let host = (root["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty {
            let schemes = (root["schemes"] as? [String]) ?? ["https"]
            let scheme = schemes.contains("https") ? "https" : (schemes.first ?? "http")
            let basePath = ((root["basePath"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = basePath == "/" ? "" : (basePath.hasSuffix("/") ? String(basePath.dropLast()) : basePath)
            return "\(scheme)://\(host)\(suffix)"
        }
        return "{{baseUrl}}"
    }

    private static func extractDefaultAuth(from root: [String: Any]) -> APIAuth {
        let schemes: [String: Any]? = ((root["components"] as? [String: Any])?["securitySchemes"] as? [String: Any])
            ?? (root["securityDefinitions"] as? [String: Any])
        guard let schemes, let first = schemes.values.compactMap({ $0 as? [String: Any] }).first,
              let type = (first["type"] as? String)?.lowercased() else {
            return APIAuth()
        }
        switch type {
        case "http":
            let scheme = (first["scheme"] as? String)?.lowercased() ?? ""
            if scheme == "bearer" { return APIAuth(kind: .bearer) }
            if scheme == "basic" { return APIAuth(kind: .basic) }
        case "basic":
            return APIAuth(kind: .basic)
        case "apikey":
            let name = (first["name"] as? String) ?? "X-API-Key"
            let inQuery = ((first["in"] as? String)?.lowercased() == "query")
            return APIAuth(kind: .apiKey, key: name, inQuery: inQuery)
        case "oauth2", "openidconnect":
            return APIAuth(kind: .bearer)
        default:
            break
        }
        return APIAuth()
    }

    private static func buildRequest(method: String, rawPath: String, baseURL: String,
                                     operation: [String: Any], sharedParameters: [Any],
                                     defaultAuth: APIAuth, root: [String: Any]) -> APIRequest {
        let summary = (operation["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let opID = (operation["operationId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = [summary, opID].compactMap { $0?.isEmpty == false ? $0 : nil }.first ?? "\(method) \(rawPath)"

        let normalizedPath = rawPath.replacingOccurrences(
            of: #"\{([A-Za-z0-9_.-]+)\}"#,
            with: "{{$1}}",
            options: .regularExpression
        )
        let url = baseURL + (normalizedPath.hasPrefix("/") ? normalizedPath : "/\(normalizedPath)")

        var queryFields: [APIField] = []
        var headerFields: [APIField] = []
        var formFields: [APIField] = []
        var bodyKind: APIBodyKind = .none
        var bodyText = ""

        let allParams = sharedParameters + ((operation["parameters"] as? [Any]) ?? [])
        for rawParam in allParams {
            guard let param = resolveRef(rawParam, in: root, depth: 0) as? [String: Any],
                  let pName = param["name"] as? String, !pName.isEmpty,
                  let location = (param["in"] as? String)?.lowercased() else { continue }
            let required = (param["required"] as? Bool) ?? false
            let desc = param["description"] as? String
            let schema = resolveRef(param["schema"], in: root, depth: 0) as? [String: Any]
            let sample = scalarExample(param: param, schema: schema)
            switch location {
            case "query":
                queryFields.append(APIField(enabled: required || !sample.isEmpty, key: pName, value: sample, note: desc))
            case "header":
                if !APITransport.isManagedHeader(pName) {
                    headerFields.append(APIField(enabled: required || !sample.isEmpty, key: pName, value: sample, note: desc))
                }
            case "formdata":
                let isFile = ((param["type"] as? String)?.lowercased() == "file")
                bodyKind = isFile ? .multipart : (bodyKind == .multipart ? .multipart : .form)
                formFields.append(APIField(enabled: true, key: pName, value: sample, note: desc))
            case "body":
                if let bodySchema = schema {
                    bodyKind = .json
                    bodyText = prettySampleJSON(from: bodySchema, root: root, depth: 0)
                }
            default:
                break
            }
        }

        if let reqBody = resolveRef(operation["requestBody"], in: root, depth: 0) as? [String: Any],
           let content = reqBody["content"] as? [String: Any] {
            if let jsonMedia = (content["application/json"] ?? content.first(where: { $0.key.lowercased().contains("json") })?.value) as? [String: Any] {
                bodyKind = .json
                if let example = jsonMedia["example"] {
                    bodyText = serializeJSON(example)
                } else if let schema = resolveRef(jsonMedia["schema"], in: root, depth: 0) as? [String: Any] {
                    bodyText = prettySampleJSON(from: schema, root: root, depth: 0)
                }
            } else if let formMedia = content["application/x-www-form-urlencoded"] as? [String: Any],
                      let schema = resolveRef(formMedia["schema"], in: root, depth: 0) as? [String: Any],
                      let props = schema["properties"] as? [String: Any] {
                bodyKind = .form
                for key in props.keys.sorted() {
                    let prop = resolveRef(props[key], in: root, depth: 0) as? [String: Any]
                    formFields.append(APIField(enabled: true, key: key, value: scalarExample(param: nil, schema: prop)))
                }
            } else if let mpMedia = content["multipart/form-data"] as? [String: Any],
                      let schema = resolveRef(mpMedia["schema"], in: root, depth: 0) as? [String: Any],
                      let props = schema["properties"] as? [String: Any] {
                bodyKind = .multipart
                for key in props.keys.sorted() {
                    let prop = resolveRef(props[key], in: root, depth: 0) as? [String: Any]
                    formFields.append(APIField(enabled: true, key: key, value: scalarExample(param: nil, schema: prop)))
                }
            }
        }

        return APIRequest(
            name: String(name.prefix(128)),
            method: method,
            url: url,
            query: Array(queryFields.prefix(APIInterchangePolicy.fieldLimit)),
            headers: Array(headerFields.prefix(APIInterchangePolicy.fieldLimit)),
            auth: defaultAuth.kind == .none ? .init(kind: .inherit) : .init(kind: .inherit),
            bodyKind: bodyKind,
            body: bodyText,
            form: Array(formFields.prefix(APIInterchangePolicy.fieldLimit))
        )
    }

    private static func resolveRef(_ node: Any?, in root: [String: Any], depth: Int) -> Any? {
        guard depth <= 8, let node else { return node }
        guard let dict = node as? [String: Any], let ref = dict["$ref"] as? String, ref.hasPrefix("#/") else {
            return node
        }
        let parts = ref.dropFirst(2).split(separator: "/").map {
            $0.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
        }
        var current: Any = root
        for part in parts {
            guard let map = current as? [String: Any], let next = map[part] else { return nil }
            current = next
        }
        return resolveRef(current, in: root, depth: depth + 1)
    }

    private static func scalarExample(param: [String: Any]?, schema: [String: Any]?) -> String {
        for candidate in [param?["example"], param?["default"], schema?["example"], schema?["default"],
                          (schema?["enum"] as? [Any])?.first] {
            if let str = candidate as? String { return str }
            if let num = candidate as? NSNumber { return num.stringValue }
        }
        return ""
    }

    private static func prettySampleJSON(from schema: [String: Any], root: [String: Any], depth: Int) -> String {
        let obj = sampleObject(from: schema, root: root, depth: depth)
        return serializeJSON(obj)
    }

    private static func sampleObject(from rawSchema: [String: Any], root: [String: Any], depth: Int) -> Any {
        guard depth <= 5 else { return [String: Any]() }
        let schema = (resolveRef(rawSchema, in: root, depth: depth) as? [String: Any]) ?? rawSchema
        if let example = schema["example"] { return example }
        if let def = schema["default"] { return def }
        if let allOf = schema["allOf"] as? [Any] {
            var merged: [String: Any] = [:]
            for item in allOf {
                if let sub = sampleObject(from: (item as? [String: Any]) ?? [:], root: root, depth: depth + 1) as? [String: Any] {
                    merged.merge(sub) { _, new in new }
                }
            }
            if !merged.isEmpty { return merged }
        }
        let type = (schema["type"] as? String)?.lowercased()
        if type == "array" {
            if let items = schema["items"] as? [String: Any] {
                return [sampleObject(from: items, root: root, depth: depth + 1)]
            }
            return [Any]()
        }
        if let props = schema["properties"] as? [String: Any] {
            var dict: [String: Any] = [:]
            for key in props.keys.sorted().prefix(40) {
                if let propSchema = props[key] as? [String: Any] {
                    dict[key] = sampleObject(from: propSchema, root: root, depth: depth + 1)
                }
            }
            return dict
        }
        switch type {
        case "integer", "number": return 0
        case "boolean": return false
        case "string":
            if let firstEnum = (schema["enum"] as? [String])?.first { return firstEnum }
            let format = (schema["format"] as? String)?.lowercased()
            if format == "uuid" { return "{{$uuid}}" }
            if format == "date-time" { return "{{$isoTimestamp}}" }
            return ""
        default:
            return [String: Any]()
        }
    }

    private static func serializeJSON(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            if let s = value as? String { return "\"\(s)\"" }
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }
}
