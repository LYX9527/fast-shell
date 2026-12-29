import Foundation
import WorkbenchConnectors

/// Validation, resource limits, and credential stripping shared by the data-only format adapters.
enum APIInterchangePolicy {
    static let byteLimit = 512 * 1024
    static let fieldLimit = 256
    static let tokenLimit = 4096
    static let depthLimit = 12

    struct Notes {
        var values: [APIInterchange.Warning] = []
        mutating func add(_ path: String, _ message: LocalizedStringResource) {
            if values.last?.path == path, values.last?.message == message { return }
            if values.count < 100 { values.append(APIInterchange.Warning(path: path, message: message)) }
            else if values.count == 100 { values.append(APIInterchange.Warning(path: WorkbenchLocalization.string("导入"), message: "其余提示已省略。")) }
        }
    }

    struct Draft {
        var name = WorkbenchLocalization.string("未命名请求")
        var method: String?
        var url = ""
        var query: [APIField]?
        var extraQuery: [APIField] = []
        var headers: [APIField] = []
        var body = ""
        var bodyKind: APIBodyKind = .none
        var form: [APIField] = []
        var credentialKeys: Set<String> = []
        var timeout: Double = 30
        var redirects = false
        var insecureSkipTLSVerify = false
    }

    static func credentialKeys(_ auth: APIAuth) -> Set<String> {
        auth.kind == .apiKey && !auth.key.isEmpty ? [auth.key.lowercased()] : []
    }

    private static func validatedRequest(_ draft: Draft, path: String, notes: inout Notes) throws -> APIRequest {
        let method = draft.method?.uppercased() ?? "GET"
        guard validToken(method) else { throw APIProblem(localized: "无效的 HTTP 方法。") }
        let (url, inlineQuery) = try unpackURL(draft.url, path: path, notes: &notes)
        let query = (draft.query ?? inlineQuery) + draft.extraQuery
        guard query.count <= fieldLimit, draft.headers.count <= fieldLimit, draft.form.count <= fieldLimit else { throw limitError() }
        return APIRequest(name: draft.name, method: method, url: url, query: query, headers: draft.headers,
                          auth: APIAuth(), bodyKind: draft.bodyKind, body: draft.body, form: draft.form,
                          timeout: draft.timeout, followsRedirects: draft.redirects,
                          insecureSkipTLSVerify: draft.insecureSkipTLSVerify)
    }

    static func finish(_ draft: Draft, path: String, notes: inout Notes, preservingHeaders: Bool = false) throws -> APIRequest {
        var request = try validatedRequest(draft, path: path, notes: &notes)
        request.query = try cleanFields(request.query, kind: .query, keys: draft.credentialKeys, path: path, notes: &notes)
        if !preservingHeaders {
            request.headers = try cleanFields(request.headers, kind: .header, keys: draft.credentialKeys, path: path, notes: &notes)
        }
        request.form = try cleanFields(request.form, kind: .form, keys: draft.credentialKeys, path: path, notes: &notes)
        try scrubBody(&request, exporting: false, keys: draft.credentialKeys, path: path, notes: &notes)
        return request
    }

    /// Postman previews become local saved requests, not redacted copies. The adapter validates headers;
    /// keep raw bodies unchanged and retain credential names only as hints for redaction elsewhere.
    static func finishPostman(_ draft: Draft, path: String, notes: inout Notes) throws -> APIRequest {
        var request = try validatedRequest(draft, path: path, notes: &notes)
        request.query = request.query.filter { validField($0, path: path, notes: &notes) }
        request.form = request.form.filter { validField($0, path: path, notes: &notes) }
        request.postmanCredentialKeys = draft.credentialKeys
        return request
    }

    static func shareable(_ value: APIRequest, credentialKeys: Set<String>, preservingHeaders: Bool = false) throws -> APIRequest {
        let keys = credentialKeys.union(value.postmanCredentialKeys ?? [])
        let path = WorkbenchLocalization.string("导出")
        var notes = Notes()
        var request = value
        guard validToken(request.method) else { throw APIProblem(localized: "无效的 HTTP 方法。") }
        guard value.query.count <= fieldLimit, value.headers.count <= fieldLimit, value.form.count <= fieldLimit else { throw limitError() }
        try checkSize(requestSize(value))
        let (url, inlineQuery) = try unpackURL(value.url, path: path, notes: &notes)
        request.url = url
        request.auth = APIAuth()
        let sourceQuery = value.query.isEmpty ? inlineQuery : value.query
        request.query = try cleanFields(sourceQuery, kind: .query, keys: keys, path: path, notes: &notes)
        if preservingHeaders {
            guard value.headers.filter(\.enabled).allSatisfy({
                !$0.secret && $0.filePath == nil && APITransport.isToken($0.key) && APITransport.isHeaderValue($0.value)
            }) else { throw APIProblem(localized: "请求头无效或依赖环境凭据；请修正后再复制原始请求头。") }
            request.headers = value.headers
        } else {
            request.headers = try cleanFields(value.headers, kind: .header, keys: keys, path: path, notes: &notes)
        }
        request.form = try cleanFields(value.form, kind: .form, keys: keys, path: path, notes: &notes)
        try scrubBody(&request, exporting: true, keys: keys, path: path, notes: &notes)
        return request
    }

    private enum FieldKind { case query, header, form }

    private static func cleanFields(_ fields: [APIField], kind: FieldKind, keys: Set<String>, path: String, notes: inout Notes) throws -> [APIField] {
        guard fields.count <= fieldLimit else { throw limitError() }
        return fields.compactMap { field in
            if field.filePath != nil { notes.add(path, "已忽略文件字段。"); return nil }
            if (kind == .header && field.isCredentialHeader == true) || sensitiveField(field, keys: keys) {
                notes.add(path, "已丢弃可识别的敏感字段。")
                return nil
            }
            guard validField(field, path: path, notes: &notes) else { return nil }
            if kind == .header {
                guard validToken(field.key), !hasControl(field.value, allowingTab: true) else {
                    notes.add(path, "已忽略无效的请求头。")
                    return nil
                }
                let key = field.key.lowercased()
                if APITransport.isManagedHeader(key) {
                    notes.add(path, "已忽略由传输层生成的请求头。")
                    return nil
                }
                if ["referer", "origin", "location", "content-location"].contains(key),
                   field.value.contains("?") || field.value.contains("@") || field.value.contains("#") {
                    // These headers can contain embedded credentials or personal URL state.
                    notes.add(path, "已丢弃带有查询、片段或用户信息的 URL 请求头。")
                    return nil
                }
            }
            return field
        }
    }

    private static func validField(_ field: APIField, path: String, notes: inout Notes) -> Bool {
        if field.key.isEmpty || hasControl(field.key) || field.value.utf8.contains(0) {
            notes.add(path, "已忽略无效字段。")
            return false
        }
        return true
    }

    static func sensitiveField(_ field: APIField, keys: Set<String>) -> Bool {
        field.secret || sensitiveKey(field.key) || keys.contains(field.key.lowercased()) || sensitiveValue(field.value, keys: keys)
    }

    private static func scrubBody(_ request: inout APIRequest, exporting: Bool, keys: Set<String>, path: String, notes: inout Notes) throws {
        if request.bodyKind != .json, request.bodyKind != .text {
            request.body = ""
            return
        }
        let trimmed = request.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let bodyType = contentType(request.headers)
        let jsonCandidate = request.bodyKind == .json || isJSON(bodyType) || trimmed.hasPrefix("{") || trimmed.hasPrefix("[")
        if jsonCandidate,
           let json = try? JSONSerialization.jsonObject(with: Data(request.body.utf8), options: .fragmentsAllowed) {
            var changed = false
            let cleaned = try cleanJSON(json, keys: keys, depth: 0, changed: &changed)
            if changed { notes.add(path, "已丢弃 JSON 正文中可识别的敏感值。") }
            // Serialize the parsed shape even when unchanged: raw JSON can have duplicate keys
            // containing values the parser did not select for validation.
            let data = try JSONSerialization.data(withJSONObject: cleaned, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])
            request.body = String(decoding: data, as: UTF8.self)
            request.bodyKind = .json
        } else if bodyType == "application/x-www-form-urlencoded" {
            request.form = try cleanFields(queryFields(request.body, plusAsSpace: true), kind: .form, keys: keys, path: path, notes: &notes)
            request.body = ""
            request.bodyKind = .form
        } else if exporting || jsonCandidate || sensitiveValue(trimmed, keys: keys) {
            if !trimmed.isEmpty { notes.add(path, "已省略无法安全辨认或包含敏感值的正文。") }
            request.body = ""
            request.bodyKind = .none
        } else if !trimmed.isEmpty {
            notes.add(path, "纯文本正文无法自动识别所有凭据，请在使用前检查；导出将省略它。")
        }
    }

    private static func cleanJSON(_ value: Any, keys: Set<String>, depth: Int, changed: inout Bool) throws -> Any {
        guard depth <= depthLimit else { throw limitError() }
        if let object = value as? [String: Any] {
            var result: [String: Any] = [:]
            for (key, child) in object {
                if sensitiveKey(key) || keys.contains(key.lowercased()) || (child as? String).map({ sensitiveValue($0, keys: keys) }) == true {
                    changed = true
                    continue
                }
                result[key] = try cleanJSON(child, keys: keys, depth: depth + 1, changed: &changed)
            }
            return result
        }
        if let array = value as? [Any] {
            return try array.map { try cleanJSON($0, keys: keys, depth: depth + 1, changed: &changed) }
        }
        if let string = value as? String, sensitiveValue(string, keys: keys) { changed = true; return NSNull() }
        return value
    }

    static func sensitiveHeader(_ field: APIField, keys: Set<String>) -> Bool {
        let name = field.key.trimmingCharacters(in: .whitespaces).lowercased()
        return field.isCredentialHeader == true || sensitiveKey(name) || keys.contains(name) || sensitiveValue(field.value, keys: keys)
            || (["referer", "origin", "location", "content-location"].contains(name)
                && field.value.contains(where: { "?@#".contains($0) }))
    }

    private static func sensitiveKey(_ key: String) -> Bool {
        let normalized = (key.removingPercentEncoding ?? key).lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        if ["key", "auth", "xauth", "pwd", "pass", "pin", "jwt", "otp", "sig", "code", "credential", "credentials",
            "session", "sid", "securitycode", "clientassertion", "assertion", "state", "sas", "keypairid",
            "subscriptionkey", "codeverifier", "samlresponse"].contains(normalized) { return true }
        return ["authorization", "authenticate", "authentication", "password", "passwd", "passphrase", "secret", "token", "signature",
                "cookie", "apikey", "accesskey", "privatekey", "credential", "sessionid", "csrf", "xsrf"].contains { normalized.contains($0) }
    }

    private static func sensitiveValue(_ value: String, keys: Set<String>) -> Bool {
        let decoded = (value.removingPercentEncoding ?? value).trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = decoded.lowercased()
        if ["bearer ", "basic ", "digest ", "negotiate ", "-----begin private key-----", "-----begin rsa private key-----",
            "-----begin openssh private key-----", "ghp_", "github_pat_", "xoxb-", "sk_live_", "eyj"].contains(where: { lower.hasPrefix($0) }) {
            return true
        }
        // Values can themselves contain credential-bearing URLs or form assignments.
        if (lower.contains("http://") || lower.contains("https://")), lower.contains("@") || lower.contains("#") { return true }
        return lower.split(whereSeparator: { "?&;\r\n".contains($0) }).contains { part in
            guard let separator = part.firstIndex(of: "=") else { return false }
            let key = part[..<separator].trimmingCharacters(in: .whitespaces)
            return keys.contains(key) || sensitiveKey(key)
        }
    }

    private static func unpackURL(_ value: String, path: String, notes: inout Notes) throws -> (String, [APIField]) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !hasControl(trimmed), !trimmed.contains("\\") else { throw APIProblem(localized: "无效的请求地址。") }
        let fragment = trimmed.firstIndex(of: "#")
        if fragment != nil { notes.add(path, "已忽略 URL 片段。") }
        let resource = trimmed[..<(fragment ?? trimmed.endIndex)]
        let question = resource.firstIndex(of: "?")
        var base = String(resource[..<(question ?? resource.endIndex)])
        let query = question.map { queryFields(String(resource[resource.index(after: $0)...]), plusAsSpace: false) } ?? []
        if let scheme = base.range(of: "://"), ["http", "https"].contains(base[..<scheme.lowerBound].lowercased()) {
            let authority = base[scheme.upperBound...].prefix(while: { $0 != "/" })
            if let at = authority.lastIndex(of: "@") {
                let start = scheme.upperBound
                let end = base.index(after: at)
                base.removeSubrange(start..<end)
                notes.add(path, "已丢弃 URL 内嵌凭据。")
            }
            let validationBase = base.replacingOccurrences(of: #"\{\{[^{}]+\}\}"#, with: "placeholder", options: .regularExpression)
            guard let parts = URLComponents(string: validationBase), let host = parts.host,
                  !host.isEmpty, !host.contains("@"), !host.contains(where: { $0.isWhitespace || $0.isNewline }),
                  parts.user == nil, parts.password == nil else { throw APIProblem(localized: "无效的 HTTP 请求地址。") }
        } else if base.hasPrefix("{{"), let end = base.range(of: "}}"), end.lowerBound > base.index(base.startIndex, offsetBy: 2),
                  base[end.upperBound...].isEmpty || base[end.upperBound...].hasPrefix("/") {
            notes.add(path, "地址包含未解析的 Postman 变量。")
        } else {
            throw APIProblem(localized: "只支持 http、https 或带 Postman 基础地址变量的请求。")
        }
        return (base, query)
    }

    static func queryFields(_ text: String, plusAsSpace: Bool) -> [APIField] {
        func decode(_ value: Substring) -> String {
            let raw = plusAsSpace ? value.replacingOccurrences(of: "+", with: " ") : String(value)
            return raw.removingPercentEncoding ?? raw
        }
        return text.split(separator: "&", maxSplits: fieldLimit).map { segment in
            if let equals = segment.firstIndex(of: "=") {
                return APIField(key: decode(segment[..<equals]), value: decode(segment[segment.index(after: equals)...]))
            }
            return APIField(key: decode(segment))
        }
    }

    static func joinedURL(_ base: String, query: [APIField]) -> String {
        query.isEmpty ? base : base + "?" + renderQuery(query)
    }

    static func renderQuery(_ fields: [APIField]) -> String {
        fields.map { "\(urlEncode($0.key))=\(urlEncode($0.value))" }.joined(separator: "&")
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    static func urlEncode(_ value: String) -> String { value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "" }

    static func contentType(_ fields: [APIField]) -> String? {
        fields.first { $0.enabled && $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame }?
            .value.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
    }

    static func isJSON(_ type: String?) -> Bool { type == "application/json" || type?.hasSuffix("+json") == true }
    private static func validToken(_ value: String) -> Bool {
        let punctuation = "!#$%&'*+-.^_`|~".utf8
        return !value.isEmpty && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || punctuation.contains($0)
        }
    }
    private static func hasControl(_ value: String, allowingTab: Bool = false) -> Bool {
        value.utf8.contains { ($0 < 32 && (!allowingTab || $0 != 9)) || $0 == 127 }
    }

    static func requestSize(_ request: APIRequest) -> Int {
        let base = request.name.utf8.count + request.method.utf8.count + request.url.utf8.count + request.body.utf8.count
        return [request.query, request.headers, request.form].reduce(base) { total, fields in
            fields.reduce(total) { $0 + $1.key.utf8.count + $1.value.utf8.count }
        }
    }

    static func checkSize(_ size: Int) throws {
        guard size > 0 else { throw APIProblem(localized: "没有可导入或导出的请求内容。") }
        guard size <= byteLimit else { throw limitError() }
    }
    static func limitError() -> APIProblem { APIProblem(localized: "请求内容超过可处理的大小、数量或嵌套限制。") }
}
