import Foundation
import WorkbenchConnectors

enum APIPostmanAdapter {
    private static let itemLimit = 500
    private static let schema = "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"

    static func previewFile(_ url: URL) throws -> APIInterchange.Preview {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = APIInterchangePolicy.byteLimit
        var data = Data()
        while data.count <= limit,
              let chunk = try file.read(upToCount: min(64 * 1024, limit + 1 - data.count)), !chunk.isEmpty {
            data.append(chunk)
        }
        guard data.count <= limit, String(data: data, encoding: .utf8) != nil else {
            throw APIProblem(localized: "仅支持 512 KiB 内的 UTF-8 集合文件。")
        }
        return try importCollection(data)
    }

    static func importCollection(_ data: Data) throws -> APIInterchange.Preview {
        try APIInterchangePolicy.checkSize(data.count)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let info = root["info"] as? [String: Any],
              let sourceSchema = info["schema"] as? String,
              sourceSchema == schema || sourceSchema == "http://" + schema.dropFirst(8),
              let items = root["item"] as? [Any] else {
            throw APIProblem(localized: "请选择有效的 Postman Collection v2.1 JSON。")
        }
        var notes = APIInterchangePolicy.Notes()
        let path = WorkbenchLocalization.string("集合")
        reportPostman(root, allowed: ["info", "item"], path: path, notes: &notes)
        reportPostman(info, allowed: ["name", "schema", "_postman_id"], path: path, notes: &notes)
        var count = 0
        let collection = try readFolder(name: displayName(info["name"], fallback: "Postman"), items: items,
                                        credentialKeys: postmanCredentialKeys(root), path: path, depth: 0,
                                        count: &count, notes: &notes)
        return APIInterchange.Preview(collection: collection, warnings: notes.values)
    }

    static func exportCollection(_ collection: APICollection) throws -> Data {
        var count = 0
        var remaining = APIInterchangePolicy.byteLimit
        let root: [String: Any] = [
            "info": ["name": collection.name, "schema": schema],
            "item": try writeFolder(collection, depth: 0, count: &count, remaining: &remaining)
        ]
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try APIInterchangePolicy.checkSize(data.count)
        return data
    }

    private static func readFolder(name: String, items: [Any], credentialKeys: Set<String>, path: String, depth: Int,
                                   count: inout Int, notes: inout APIInterchangePolicy.Notes) throws -> APICollection {
        guard depth <= APIInterchangePolicy.depthLimit, items.count <= itemLimit else { throw APIInterchangePolicy.limitError() }
        var collection = APICollection(name: name)
        for (index, raw) in items.enumerated() {
            count += 1
            guard count <= itemLimit else { throw APIInterchangePolicy.limitError() }
            let location = "\(path)/\(index + 1)"
            guard let item = raw as? [String: Any] else { notes.add(location, "已跳过无效的项目。"); continue }
            if let children = item["item"] as? [Any] {
                reportPostman(item, allowed: ["id", "name", "item"], path: location, notes: &notes)
                collection.folders.append(try readFolder(name: displayName(item["name"], fallback: WorkbenchLocalization.string("未命名文件夹")),
                                                        items: children, credentialKeys: credentialKeys.union(postmanCredentialKeys(item)),
                                                        path: location, depth: depth + 1, count: &count, notes: &notes))
            } else if let rawRequest = item["request"] {
                reportPostman(item, allowed: ["id", "name", "request"], path: location, notes: &notes)
                var draft = APIInterchangePolicy.Draft()
                draft.credentialKeys = credentialKeys.union(postmanCredentialKeys(item))
                draft.name = displayName(item["name"], fallback: draft.name)
                if let url = rawRequest as? String {
                    draft.url = url
                } else if let request = rawRequest as? [String: Any] {
                    draft.credentialKeys.formUnion(postmanCredentialKeys(request))
                    reportPostman(request, allowed: ["url", "method", "header", "body"], path: location, notes: &notes)
                    draft.method = request["method"] as? String
                    if let url = request["url"] as? [String: Any] {
                        reportPostman(url, allowed: ["raw", "protocol", "host", "port", "path", "query"], path: location, notes: &notes)
                        draft.url = (url["raw"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? postmanURL(url)
                        if let query = url["query"] as? [Any], !query.isEmpty {
                            draft.query = try postmanFields(query, multipart: false, path: location, notes: &notes)
                        }
                    } else { draft.url = request["url"] as? String ?? "" }
                    draft.headers = try postmanHeaders(request["header"], credentialKeys: draft.credentialKeys, path: location, notes: &notes)
                    if let body = request["body"] as? [String: Any], body["disabled"] as? Bool != true {
                        reportPostman(body, allowed: ["mode", "raw", "options", "urlencoded", "formdata", "disabled"], path: location, notes: &notes)
                        switch body["mode"] as? String {
                        case "raw":
                            draft.body = body["raw"] as? String ?? ""
                            let options = body["options"] as? [String: Any]
                            let raw = options?["raw"] as? [String: Any]
                            draft.bodyKind = raw?["language"] as? String == "json" || APIInterchangePolicy.isJSON(APIInterchangePolicy.contentType(draft.headers)) ? .json : .text
                        case "urlencoded", "formdata":
                            let multipart = body["mode"] as? String == "formdata"
                            draft.bodyKind = multipart ? .multipart : .form
                            draft.form = try postmanFields(body[multipart ? "formdata" : "urlencoded"] as? [Any] ?? [],
                                                           multipart: multipart, path: location, notes: &notes)
                        default: notes.add(location, "已忽略不支持的正文模式。")
                        }
                    }
                } else { notes.add(location, "已跳过无效的请求。"); continue }
                let bodyKind = draft.bodyKind
                draft.headers = draft.headers.filter { field in
                    guard APITransport.supportsImportedHeader(field, bodyKind: bodyKind) else {
                        notes.add(location, "已忽略传输层不支持的请求头。")
                        return false
                    }
                    return true
                }
                do { collection.requests.append(try APIInterchangePolicy.finishPostman(draft, path: location, notes: &notes)) }
                catch { notes.add(location, "已跳过地址、方法或字段无效的请求。") }
            } else { notes.add(location, "已跳过没有请求或子项目的项目。") }
        }
        return collection
    }

    private static func reportPostman(_ object: [String: Any], allowed: Set<String>, path: String, notes: inout APIInterchangePolicy.Notes) {
        let noteworthy: [String: LocalizedStringResource] = [
            "auth": "已忽略 Postman 认证设置和凭据。", "event": "已忽略 Postman 事件、测试或预请求脚本，不会执行。",
            "variable": "已忽略 Postman 变量值，未解析占位符。", "response": "已忽略保存的响应示例。",
            "protocolProfileBehavior": "已忽略 Postman 协议行为设置。", "hash": "已忽略 URL 片段。",
            "description": "已忽略 Postman 项目说明。"
        ]
        let excluded = Set(object.keys).subtracting(allowed)
        for key in excluded.sorted() {
            if key == "auth", let auth = object[key] as? [String: Any], auth.count == 1, auth["type"] as? String == "noauth" { continue }
            if let message = noteworthy[key] { notes.add(path, message) }
        }
        if excluded.contains(where: { noteworthy[$0] == nil }) { notes.add(path, "已忽略不支持的 Postman 字段。") }
    }

    private static func postmanCredentialKeys(_ object: [String: Any]) -> Set<String> {
        guard let auth = object["auth"] as? [String: Any], (auth["type"] as? String)?.lowercased() == "apikey",
              let parameters = auth["apikey"] as? [[String: Any]] else { return [] }
        return Set(parameters.compactMap { parameter in
            guard parameter["key"] as? String == "key", let field = parameter["value"] as? String, !field.isEmpty else { return nil }
            return field.lowercased()
        })
    }

    private static func postmanHeaders(_ raw: Any?, credentialKeys: Set<String>, path: String,
                                       notes: inout APIInterchangePolicy.Notes) throws -> [APIField] {
        var headers: [APIField] = []
        if let entries = raw as? [Any] {
            guard entries.count <= APIInterchangePolicy.fieldLimit else { throw APIInterchangePolicy.limitError() }
            for entry in entries {
                guard let object = entry as? [String: Any], let key = object["key"] as? String,
                      object["value"] == nil || object["value"] is String else {
                    notes.add(path, "已忽略无法解析的请求头。")
                    continue
                }
                headers.append(APIField(enabled: object["disabled"] as? Bool != true, key: key, value: object["value"] as? String ?? "",
                                        note: (object["description"] as? String).map { String($0.prefix(1024)) }))
            }
        } else if let text = raw as? String {
            // Split only HTTP line delimiters. Other newline characters are invalid within a value.
            let lines = text.split(maxSplits: APIInterchangePolicy.fieldLimit) { $0 == "\r\n" || $0 == "\n" || $0 == "\r" }
            guard lines.count <= APIInterchangePolicy.fieldLimit else { throw APIInterchangePolicy.limitError() }
            for line in lines {
                if let colon = line.firstIndex(of: ":") {
                    headers.append(APIField(key: String(line[..<colon]), value: String(line[line.index(after: colon)...])))
                } else if line.hasSuffix(";") {
                    headers.append(APIField(key: String(line.dropLast())))
                } else { notes.add(path, "已忽略无法解析的请求头。") }
            }
        } else if raw != nil { notes.add(path, "已忽略无法解析的请求头。") }
        for index in headers.indices {
            let name = headers[index].key.trimmingCharacters(in: .whitespaces).lowercased()
            if credentialKeys.contains(name) { headers[index].isCredentialHeader = true }
        }
        return headers
    }

    private static func postmanFields(_ entries: [Any], multipart: Bool, path: String, notes: inout APIInterchangePolicy.Notes) throws -> [APIField] {
        guard entries.count <= APIInterchangePolicy.fieldLimit else { throw APIInterchangePolicy.limitError() }
        var fields: [APIField] = []
        for value in entries {
            guard let object = value as? [String: Any], let key = object["key"] as? String else {
                notes.add(path, "已忽略无效字段。")
                continue
            }
            if object["src"] != nil || object["type"] as? String == "file" {
                notes.add(path, "已忽略文件字段，不会读取或保存文件路径。")
                continue
            }
            let supported: Set<String> = ["key", "value", "disabled", "type", "description"]
            if !Set(object.keys).isSubset(of: supported) || (multipart && object["type"] as? String ?? "text" != "text") {
                notes.add(path, "已忽略 Postman 字段的附加属性。")
            }
            fields.append(APIField(enabled: object["disabled"] as? Bool != true, key: key, value: object["value"] as? String ?? "",
                                   note: (object["description"] as? String).map { String($0.prefix(1024)) }))
        }
        return fields
    }

    private static func postmanURL(_ object: [String: Any]) -> String {
        let host = (object["host"] as? [String])?.joined(separator: ".") ?? object["host"] as? String ?? ""
        let path = (object["path"] as? [String])?.joined(separator: "/") ?? object["path"] as? String ?? ""
        let proto = object["protocol"] as? String ?? (host.hasPrefix("{{") ? "" : "https")
        let port = (object["port"] as? String).flatMap { $0.isEmpty ? nil : ":" + $0 } ?? ""
        return (proto.isEmpty ? "" : proto + "://") + host + port + (path.isEmpty ? "" : "/" + path)
    }

    private static func writeFolder(_ collection: APICollection, depth: Int, count: inout Int,
                                    remaining: inout Int, inheritedKeys: Set<String> = []) throws -> [[String: Any]] {
        guard depth <= APIInterchangePolicy.depthLimit, collection.requests.count <= itemLimit, collection.folders.count <= itemLimit else { throw APIInterchangePolicy.limitError() }
        count += collection.requests.count + collection.folders.count
        remaining -= collection.name.utf8.count
        guard count <= itemLimit, remaining >= 0 else { throw APIInterchangePolicy.limitError() }
        var items: [[String: Any]] = []
        let keys = inheritedKeys.union(APIInterchangePolicy.credentialKeys(collection.auth))
        for value in collection.requests {
            let request = try APIInterchangePolicy.shareable(value, credentialKeys: keys.union(APIInterchangePolicy.credentialKeys(value.auth)))
            remaining -= APIInterchangePolicy.requestSize(request)
            guard remaining >= 0 else { throw APIInterchangePolicy.limitError() }
            var object: [String: Any] = [
                "method": request.method,
                "url": exportURL(request),
                "header": request.headers.map { postmanField($0) },
                "auth": ["type": "noauth"]
            ]
            switch request.bodyKind {
            case .json: object["body"] = ["mode": "raw", "raw": request.body, "options": ["raw": ["language": "json"]]]
            case .form: object["body"] = ["mode": "urlencoded", "urlencoded": request.form.map { postmanField($0) }]
            case .multipart: object["body"] = ["mode": "formdata", "formdata": request.form.map { postmanField($0, text: true) }]
            case .none, .text, .graphQL: break
            }
            items.append(["name": request.name, "request": object])
        }
        for folder in collection.folders {
            let children = try writeFolder(folder, depth: depth + 1, count: &count, remaining: &remaining, inheritedKeys: keys)
            items.append(["name": folder.name, "item": children])
        }
        return items
    }

    private static func exportURL(_ request: APIRequest) -> [String: Any] {
        var url: [String: Any] = [
            "raw": APIInterchangePolicy.joinedURL(request.url, query: request.query.filter(\.enabled)),
            "query": request.query.map { postmanField($0) }
        ]
        let path: String
        if request.url.hasPrefix("{{"), let end = request.url.range(of: "}}") {
            url["host"] = [String(request.url[..<end.upperBound])]
            path = String(request.url[end.upperBound...])
        } else if let components = URLComponents(string: request.url) {
            url["protocol"] = components.scheme
            if let host = components.host { url["host"] = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init) }
            if let port = components.port { url["port"] = String(port) }
            path = components.percentEncodedPath
        } else { return url }
        if path.hasPrefix("/") {
            url["path"] = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        }
        return url
    }

    private static func postmanField(_ field: APIField, text: Bool = false) -> [String: Any] {
        var record: [String: Any] = ["key": field.key, "value": field.value]
        if !field.enabled { record["disabled"] = true }
        if text { record["type"] = "text" }
        return record
    }

    private static func displayName(_ value: Any?, fallback: String) -> String {
        guard let name = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return fallback }
        return String(name.prefix(256))
    }
}
