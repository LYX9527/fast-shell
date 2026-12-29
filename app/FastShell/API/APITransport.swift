import Darwin
import Foundation
import WorkbenchConnectors

/// Native, single-request HTTP transport. The caller resolves inherited auth and performs file selection.
enum APITransport {
    static let maxRequestBodyBytes = 16 * 1024 * 1024
    static let maxUploadFileBytes = 8 * 1024 * 1024
    static let maxDownloadBytes = HTTPTransport.maxDownloadBytes
    static let maxPreviewBytes = HTTPTransport.maxPreviewBytes

    private static let maxURLBytes = 64 * 1024
    private static let maxHeaderBytes = 64 * 1024

    struct PreparedRequest: Sendable {
        /// Contains resolved credentials. Do not persist or log this request.
        let urlRequest: URLRequest
        let followsRedirects: Bool
        var tunnelLocalPort: UInt16?
        let insecureSkipTLSVerify: Bool
        let customCAPEM: String?

        fileprivate init(urlRequest: URLRequest, followsRedirects: Bool,
                         tunnelLocalPort: UInt16? = nil,
                         insecureSkipTLSVerify: Bool = false,
                         customCAPEM: String? = nil) {
            self.urlRequest = urlRequest
            self.followsRedirects = followsRedirects
            self.tunnelLocalPort = tunnelLocalPort
            self.insecureSkipTLSVerify = insecureSkipTLSVerify
            self.customCAPEM = customCAPEM
        }
    }

    typealias CookieSession = HTTPTransport.CookieSession
    typealias ClientIdentity = HTTPTransport.ClientIdentity
    typealias Header = HTTPTransport.Header
    typealias Response = HTTPTransport.Response
    private typealias Origin = HTTPTransport.Origin

    static let defaultHeaders: [Header] = [
        .init(name: "User-Agent", value: "FastShell/\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "API")"),
        .init(name: "Accept", value: "*/*"),
        .init(name: "Cache-Control", value: "no-cache")
    ]

    static func isManagedHeader(_ name: String) -> Bool { managedHeaders.contains(name.lowercased()) }

    static func supportsImportedHeader(_ field: APIField, bodyKind: APIBodyKind) -> Bool {
        let name = field.key.trimmingCharacters(in: .whitespaces)
        guard !isManagedHeader(name), isHeaderValue(field.value) else { return false }
        // Multipart needs the boundary generated with the body. A disabled row does not override it.
        if field.enabled, bodyKind == .multipart, name.caseInsensitiveCompare("Content-Type") == .orderedSame { return false }
        // Allow template names that can become valid tokens; validate the real expansion at send time.
        guard let sample = try? expand(name, limit: maxHeaderBytes, lookup: { _ in "x" }) else { return false }
        return isToken(sample)
    }

    static func bodyMediaType(for kind: APIBodyKind) -> String? {
        switch kind {
        case .none: nil
        case .json, .graphQL: "application/json"
        case .text: "text/plain; charset=utf-8"
        case .form: "application/x-www-form-urlencoded"
        case .multipart: "multipart/form-data"
        }
    }

    /// URL and JSON templates substitute literally; use query rows for percent-encoded query values.
    static func prepare(_ model: APIRequest, environment: [String: String] = [:],
                        authSecret: String? = nil) throws -> PreparedRequest {
        try Task.checkCancellation()
        guard model.timeout.isFinite, model.timeout > 0 else {
            throw APIProblem(localized: "请求超时必须是大于零的有限秒数。")
        }
        let method = try expand(model.method, environment, limit: maxHeaderBytes)
        guard isToken(method) else { throw APIProblem(localized: "HTTP 方法无效。") }

        let rawTrimmedURL = model.url.trimmingCharacters(in: .whitespacesAndNewlines)
        let splitRawURL = APIQueryURLSync.splitURL(rawTrimmedURL)
        // When `model.query` is populated, it is synced with `model.url` and serves as the single source of truth
        // (including secret query fields excluded from plaintext `model.url`), preventing duplicate `?a=1&a=1`.
        let baseTemplate = model.query.isEmpty ? rawTrimmedURL : splitRawURL.base
        let address = try expand(baseTemplate, environment, limit: maxURLBytes)
        let splitExpanded = APIQueryURLSync.splitURL(address)
        let expandedBaseOnly = model.query.isEmpty ? splitExpanded.base : address
        guard !expandedBaseOnly.contains("\\"),
              address.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              var components = URLComponents(string: expandedBaseOnly),
              let baseURL = components.url,
              Origin(baseURL) != nil else {
            throw APIProblem(localized: "请输入有效的 HTTP 或 HTTPS 地址，且地址不能包含用户名或密码。")
        }
        components.fragment = nil
        components.percentEncodedQuery = nil
        var query: String? = nil
        func addQuery(_ name: String, _ value: String) throws {
            let pair = "\(encode(name))=\(encode(value))"
            let count = query?.utf8.count ?? 0
            guard count + pair.utf8.count + 1 <= maxURLBytes else { throw APIProblem(localized: "请求地址超过大小限制。") }
            query = count == 0 ? pair : (query ?? "") + "&" + pair
        }
        if model.query.isEmpty {
            if let inlineQ = splitExpanded.query, !inlineQ.isEmpty {
                for seg in inlineQ.split(separator: "&", omittingEmptySubsequences: true) {
                    if let eq = seg.firstIndex(of: "=") {
                        let k = APIQueryURLSync.decodeQueryPartForgiving(seg[..<eq])
                        let v = APIQueryURLSync.decodeQueryPartForgiving(seg[seg.index(after: eq)...])
                        try addQuery(k, v)
                    } else {
                        try addQuery(APIQueryURLSync.decodeQueryPartForgiving(seg), "")
                    }
                }
            }
        } else {
            for field in model.query where field.enabled && !field.isEmpty {
                try addQuery(expand(field.key, environment, limit: maxURLBytes),
                             fieldValue(field, environment, limit: maxURLBytes))
            }
        }

        var headers: [Header] = []
        var headerBytes = 0
        func addHeader(_ name: String, _ value: String) throws {
            guard isToken(name), isHeaderValue(value) else { throw APIProblem(localized: "HTTP 请求头名称或值无效。") }
            guard !managedHeaders.contains(name.lowercased()) else { throw APIProblem(localized: "不能设置由 HTTP 传输层管理的请求头。") }
            let newBytes = name.utf8.count + value.utf8.count + 4
            guard newBytes <= maxHeaderBytes - headerBytes else { throw APIProblem(localized: "请求头超过大小限制。") }
            headerBytes += newBytes
            headers.append(Header(name: name, value: value))
        }
        for field in model.headers where field.enabled && !field.isEmpty {
            guard field.suppressesHeader != true else {
                throw APIProblem(localized: "URLSession 不支持 cURL 的请求头抑制规则。请禁用或删除该行，再确认自动请求头后发送。")
            }
            let value = field.usesLiteralHeaderValue == true && !field.secret
                ? field.value : try fieldValue(field, environment, limit: maxHeaderBytes)
            try addHeader(expand(field.key.trimmingCharacters(in: .whitespaces), environment, limit: maxHeaderBytes), value)
        }

        let auth = model.auth
        func addAuthHeader(_ name: String, _ value: String) throws {
            guard !headers.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw APIProblem(localized: "身份验证与手动设置的请求头冲突。")
            }
            try addHeader(name, value)
        }
        switch auth.kind {
        case .none:
            break
        case .inherit:
            throw APIProblem(localized: "请先解析继承的身份验证设置。")
        case .basic, .bearer, .apiKey:
            guard let secret = authSecret, secret.utf8.count <= maxHeaderBytes else {
                throw APIProblem(localized: "身份验证凭据缺失或超过大小限制。")
            }
            switch auth.kind {
            case .basic:
                let username = try expand(auth.username, environment, limit: maxHeaderBytes)
                guard !username.contains(":"), !username.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                      !secret.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    throw APIProblem(localized: "Basic 身份验证凭据格式无效。")
                }
                try addAuthHeader("Authorization", "Basic " + Data("\(username):\(secret)".utf8).base64EncodedString())
            case .bearer:
                guard Self.isValidBearerToken(secret) else {
                    throw APIProblem(localized: "Bearer 身份验证凭据格式无效。")
                }
                try addAuthHeader("Authorization", "Bearer " + secret)
            case .apiKey:
                let name = try expand(auth.key, environment, limit: maxHeaderBytes)
                guard !name.isEmpty, !secret.isEmpty else { throw APIProblem(localized: "API Key 名称或凭据为空。") }
                if auth.inQuery { try addQuery(name, secret) } else { try addAuthHeader(name, secret) }
            default:
                break
            }
        }

        components.percentEncodedQuery = query
        guard let url = components.url, url.absoluteString.utf8.count <= maxURLBytes else {
            throw APIProblem(localized: "请求地址无效或超过大小限制。")
        }
        let hasContentType = headers.contains { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }
        let payload = try makeBody(model, environment, method: method, hasContentType: hasContentType)
        if let type = payload.contentType, !hasContentType { try addHeader("Content-Type", type) }
        for header in defaultHeaders where !headers.contains(where: { $0.name.caseInsensitiveCompare(header.name) == .orderedSame }) {
            try addHeader(header.name, header.value)
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: model.timeout)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        if let data = payload.data, !data.isEmpty {
            request.httpBody = data
        }
        // URLRequest combines repeated fields with commas. Cookie is the exception: use semicolons.
        for header in headers {
            if header.name.caseInsensitiveCompare("Cookie") == .orderedSame,
               let old = request.value(forHTTPHeaderField: "Cookie") {
                request.setValue(old + "; " + header.value, forHTTPHeaderField: "Cookie")
            } else {
                request.addValue(header.value, forHTTPHeaderField: header.name)
            }
        }
        return PreparedRequest(
            urlRequest: request,
            followsRedirects: model.followsRedirects,
            insecureSkipTLSVerify: model.insecureSkipTLSVerify,
            customCAPEM: model.customCAPEM
        )
    }

    static func send(_ model: APIRequest, environment: [String: String] = [:], authSecret: String? = nil,
                     cookieSession: CookieSession? = nil, clientIdentity: ClientIdentity? = nil) async throws -> Response {
        try await send(prepare(model, environment: environment, authSecret: authSecret),
                       cookieSession: cookieSession, clientIdentity: clientIdentity)
    }

    static func send(_ prepared: PreparedRequest, cookieSession: CookieSession? = nil,
                     clientIdentity: ClientIdentity? = nil) async throws -> Response {
        let connector = try WorkbenchConnectorCatalog.require(HTTPConnector.self)
        let session = try await connector.connect(cookieSession, credential: clientIdentity)
        do {
            let response = try await session.performOperation(
                .init(
                    urlRequest: prepared.urlRequest,
                    followsRedirects: prepared.followsRedirects,
                    tunnelLocalPort: prepared.tunnelLocalPort,
                    insecureSkipTLSVerify: prepared.insecureSkipTLSVerify,
                    customCAPEM: prepared.customCAPEM
                )
            )
            await session.close()
            return response
        } catch {
            await session.close()
            throw error
        }
    }

    private static let managedHeaders: Set<String> = [
        "host", "content-length", "transfer-encoding", "connection", "proxy-connection",
        "proxy-authorization", "trailer", "upgrade"
    ]

    static func isToken(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { isUnreserved($0) || "!#$%&'*+^`|".utf8.contains($0) }
    }

    /// Permits visible RFC 9110 VCHAR tokens (0x21...0x7E), including `|` (e.g. Laravel Sanctum `1|xxxx`),
    /// `:`, `;`, `=`, `.`, `-`, `_`, `+`, `/`, `~`, while blocking spaces, empty tokens, and CTL/CRLF injection.
    static func isValidBearerToken(_ secret: String) -> Bool {
        !secret.isEmpty && secret.utf8.allSatisfy { (0x21...0x7E).contains($0) }
    }

    static func isHeaderValue(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy {
            $0.value == 9 || (!CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0))
        }
    }

    private static func isUnreserved(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) ||
            byte == 45 || byte == 46 || byte == 95 || byte == 126
    }

    private static func encode(_ string: String, form: Bool = false) -> String {
        let hex = Array("0123456789ABCDEF".utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(string.utf8.count)
        for byte in string.utf8 {
            if form && byte == 32 { bytes.append(43) }
            else if (isUnreserved(byte) && (!form || byte != 126)) || (form && byte == 42) { bytes.append(byte) }
            else { bytes.append(37); bytes.append(hex[Int(byte >> 4)]); bytes.append(hex[Int(byte & 15)]) }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func expandTemplate(_ template: String, environment: [String: String], limit: Int = 65_536) throws -> String {
        try expand(template, environment, limit: limit)
    }

    static func resolveDynamicVariable(_ name: String) -> String? {
        switch name {
        case "$timestamp":
            return String(Int(Date().timeIntervalSince1970))
        case "$isoTimestamp":
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return fmt.string(from: Date())
        case "$uuid", "$guid":
            return UUID().uuidString.lowercased()
        case "$randomInt":
            return String(Int.random(in: 0...1000))
        default:
            return nil
        }
    }

    private static func expand(_ template: String, _ environment: [String: String], limit: Int) throws -> String {
        try expand(template, limit: limit, lookup: { key in
            if let value = environment[key] { return value }
            return resolveDynamicVariable(key)
        })
    }

    private static func expand(_ template: String, limit: Int, lookup: (String) -> String?) throws -> String {
        var remaining = template[...]
        var output = ""
        var available = limit
        func append(_ value: some StringProtocol) throws {
            let count = value.utf8.count
            guard count <= available else { throw APIProblem(localized: "请求内容超过大小限制。") }
            output.append(contentsOf: value)
            available -= count
        }
        while let open = remaining.range(of: "{{", options: .literal) {
            try append(remaining[..<open.lowerBound])
            remaining = remaining[open.upperBound...]
            guard let close = remaining.range(of: "}}", options: .literal) else {
                throw APIProblem(localized: "环境变量引用未闭合。")
            }
            let name = remaining[..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, let value = lookup(name) else { throw APIProblem(localized: "缺少请求引用的环境变量。") }
            try append(value)
            remaining = remaining[close.upperBound...]
        }
        try append(remaining)
        return output
    }

    private static func fieldValue(_ field: APIField, _ environment: [String: String], limit: Int) throws -> String {
        guard field.secret, !field.value.contains("{{") else { return try expand(field.value, environment, limit: limit) }
        let name = field.value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let value = environment[name] else { throw APIProblem(localized: "缺少请求引用的环境变量。") }
        guard value.utf8.count <= limit else { throw APIProblem(localized: "请求内容超过大小限制。") }
        return value
    }

    private static func makeBody(_ model: APIRequest, _ environment: [String: String],
                                 method: String,
                                 hasContentType: Bool) throws -> (data: Data?, contentType: String?) {
        // RFC 9110: HEAD requests never carry a request body; ignore residual body configuration cleanly.
        if method.uppercased() == "HEAD" {
            return (nil, nil)
        }
        switch model.bodyKind {
        case .none:
            return (nil, nil)
        case .graphQL:
            throw APIProblem(localized: "请先把 GraphQL 请求转换为 HTTP 请求。")
        case .json, .text:
            let expanded = try expand(model.body, environment, limit: maxRequestBodyBytes)
            if case .json = model.bodyKind {
                if expanded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return (nil, nil)
                }
                let body = Data(expanded.utf8)
                guard (try? JSONSerialization.jsonObject(with: body, options: .fragmentsAllowed)) != nil else {
                    throw APIProblem(localized: "请求体不是有效的 JSON。")
                }
                return (body, "application/json")
            }
            if expanded.isEmpty {
                return (nil, nil)
            }
            return (Data(expanded.utf8), "text/plain; charset=utf-8")
        case .form, .multipart:
            let activeForm = model.form.filter { $0.enabled && !$0.isEmpty }
            if activeForm.isEmpty {
                return (nil, nil)
            }
            let multipart: Bool
            if case .multipart = model.bodyKind { multipart = true } else { multipart = false }
            guard !multipart || !hasContentType else {
                throw APIProblem(localized: "multipart 请求的 Content-Type 由传输层根据边界生成，请移除手动设置。")
            }
            let boundary = "FastShell-" + UUID().uuidString
            var body = Data()
            func append(_ text: String) throws {
                guard text.utf8.count <= maxRequestBodyBytes - body.count else { throw APIProblem(localized: "请求体超过大小限制。") }
                body.append(contentsOf: text.utf8)
            }
            for field in activeForm {
                try Task.checkCancellation()
                let name = try expand(field.key, environment, limit: maxRequestBodyBytes)
                let path = field.filePath.flatMap { $0.isEmpty ? nil : $0 }
                if multipart {
                    try append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(quoted(name))\"")
                    if let path {
                        let filename = URL(fileURLWithPath: path).lastPathComponent
                        try append("; filename=\"\(quoted(filename))\"\r\nContent-Type: application/octet-stream\r\n\r\n")
                        try appendFile(path, to: &body)
                    } else {
                        try append("\r\n\r\n")
                        try append(fieldValue(field, environment, limit: maxRequestBodyBytes - body.count))
                    }
                    try append("\r\n")
                } else {
                    guard path == nil else { throw APIProblem(localized: "只有 multipart 请求体可以上传文件。") }
                    if !body.isEmpty { try append("&") }
                    try append(encode(name, form: true))
                    try append("=")
                    try append(encode(fieldValue(field, environment, limit: maxRequestBodyBytes - body.count), form: true))
                }
            }
            if multipart {
                try append("--\(boundary)--\r\n")
                return (body, "multipart/form-data; boundary=\(boundary)")
            }
            return (body, "application/x-www-form-urlencoded")
        }
    }

    private static func quoted(_ value: String) throws -> String {
        guard !value.isEmpty, !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !value.unicodeScalars.contains(where: CharacterSet.newlines.contains) else {
            throw APIProblem(localized: "multipart 字段名或文件名无效。")
        }
        return value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func appendFile(_ path: String, to body: inout Data) throws {
        // filePath is an explicit local selection; never derive it from the field value or environment.
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw APIProblem(localized: "请选择有效的本地文件。") }
        let descriptor = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw APIProblem(localized: "无法打开选定的本地文件。") }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw APIProblem(localized: "只能上传常规文件。")
        }
        let limit = min(maxUploadFileBytes, maxRequestBodyBytes - body.count)
        guard info.st_size <= limit else { throw APIProblem(localized: "选定的文件或请求体超过大小限制。") }
        var remaining = limit
        while true {
            try Task.checkCancellation()
            let chunk: Data?
            do { chunk = try file.read(upToCount: min(64 * 1024, remaining + 1)) }
            catch { throw APIProblem(localized: "无法读取选定的本地文件。") }
            guard let chunk, !chunk.isEmpty else { return }
            guard chunk.count <= remaining else { throw APIProblem(localized: "选定的文件或请求体超过大小限制。") }
            body.append(chunk)
            remaining -= chunk.count
        }
    }

}
