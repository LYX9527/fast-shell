import Darwin
import Foundation
import Security

/// Native, single-request HTTP transport. The caller resolves inherited auth and performs file selection.
enum APITransport {
    static let maxRequestBodyBytes = 16 * 1024 * 1024
    static let maxUploadFileBytes = 8 * 1024 * 1024
    static let maxDownloadBytes = 16 * 1024 * 1024
    static let maxPreviewBytes = 256 * 1024

    private static let maxURLBytes = 64 * 1024
    private static let maxHeaderBytes = 64 * 1024

    struct PreparedRequest: Sendable {
        /// Contains resolved credentials. Do not persist or log this request.
        let urlRequest: URLRequest
        let followsRedirects: Bool

        fileprivate init(urlRequest: URLRequest, followsRedirects: Bool) {
            self.urlRequest = urlRequest
            self.followsRedirects = followsRedirects
        }
    }

    /// Reuse explicitly to keep cookies between requests. Each instance has a separate in-memory jar.
    final class CookieSession: Sendable {
        fileprivate let storage = URLSessionConfiguration.ephemeral.httpCookieStorage

        func clear() {
            storage?.removeCookies(since: .distantPast)
        }
    }

    struct ClientIdentity: Sendable {
        fileprivate let credential: URLCredential

        init(_ identity: SecIdentity, certificates: [SecCertificate]? = nil) {
            credential = URLCredential(identity: identity, certificates: certificates, persistence: .none)
        }
    }

    struct Header: Sendable {
        let name: String
        let value: String
    }

    static let defaultHeaders: [Header] = [
        .init(name: "User-Agent", value: "FastShell/\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "API")"),
        .init(name: "Accept", value: "*/*"),
        .init(name: "Cache-Control", value: "no-cache")
    ]

    static func isManagedHeader(_ name: String) -> Bool { managedHeaders.contains(name.lowercased()) }

    static func bodyMediaType(for kind: APIBodyKind) -> String? {
        switch kind {
        case .none: nil
        case .json, .graphQL: "application/json"
        case .text: "text/plain; charset=utf-8"
        case .form: "application/x-www-form-urlencoded"
        case .multipart: "multipart/form-data"
        }
    }

    struct Response: Sendable {
        let id = UUID()
        let statusCode: Int
        /// URLSession may combine repeated response fields. These are not raw wire headers.
        let headers: [Header]
        let elapsed: TimeInterval
        let expectedContentLength: Int64?
        let textEncodingName: String?
        let body: Data
        /// Also true when the body is exactly the hard limit: the transport does not read past it.
        let reachedDownloadLimit: Bool
        let redirectWasBlocked: Bool

        /// Number of decoded bytes retained, not the size of the response on the wire.
        var receivedBytes: Int { body.count }
        var previewData: Data { Data(body.prefix(APITransport.maxPreviewBytes)) }
        var previewIsTruncated: Bool { reachedDownloadLimit || receivedBytes > APITransport.maxPreviewBytes }
    }

    /// URL and JSON templates substitute literally; use query rows for percent-encoded query values.
    static func prepare(_ model: APIRequest, environment: [String: String] = [:],
                        authSecret: String? = nil) throws -> PreparedRequest {
        try Task.checkCancellation()
        guard model.timeout.isFinite, model.timeout > 0 else {
            throw APIProblem("请求超时必须是大于零的有限秒数。")
        }
        let method = try expand(model.method, environment, limit: maxHeaderBytes)
        guard isToken(method) else { throw APIProblem("HTTP 方法无效。") }

        let address = try expand(model.url.trimmingCharacters(in: .whitespacesAndNewlines),
                                 environment, limit: maxURLBytes)
        guard !address.contains("\\"), address.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              var components = URLComponents(string: address), let baseURL = components.url,
              Origin(baseURL) != nil else {
            throw APIProblem("请输入有效的 HTTP 或 HTTPS 地址，且地址不能包含用户名或密码。")
        }
        components.fragment = nil
        var query = components.percentEncodedQuery
        func addQuery(_ name: String, _ value: String) throws {
            let pair = "\(encode(name))=\(encode(value))"
            let count = query?.utf8.count ?? 0
            guard count + pair.utf8.count + 1 <= maxURLBytes else { throw APIProblem("请求地址超过大小限制。") }
            query = count == 0 ? pair : (query ?? "") + "&" + pair
        }
        for field in model.query where field.enabled && !field.isEmpty {
            try addQuery(expand(field.key, environment, limit: maxURLBytes),
                         fieldValue(field, environment, limit: maxURLBytes))
        }

        var headers: [Header] = []
        var headerBytes = 0
        func addHeader(_ name: String, _ value: String) throws {
            guard isToken(name), isHeaderValue(value) else { throw APIProblem("HTTP 请求头名称或值无效。") }
            guard !managedHeaders.contains(name.lowercased()) else { throw APIProblem("不能设置由 HTTP 传输层管理的请求头。") }
            let newBytes = name.utf8.count + value.utf8.count + 4
            guard newBytes <= maxHeaderBytes - headerBytes else { throw APIProblem("请求头超过大小限制。") }
            headerBytes += newBytes
            headers.append(Header(name: name, value: value))
        }
        for field in model.headers where field.enabled && !field.isEmpty {
            try addHeader(expand(field.key.trimmingCharacters(in: .whitespaces), environment, limit: maxHeaderBytes),
                          fieldValue(field, environment, limit: maxHeaderBytes))
        }

        let auth = model.auth
        func addAuthHeader(_ name: String, _ value: String) throws {
            guard !headers.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw APIProblem("身份验证与手动设置的请求头冲突。")
            }
            try addHeader(name, value)
        }
        switch auth.kind {
        case .none:
            break
        case .inherit:
            throw APIProblem("请先解析继承的身份验证设置。")
        case .basic, .bearer, .apiKey:
            guard let secret = authSecret, secret.utf8.count <= maxHeaderBytes else {
                throw APIProblem("身份验证凭据缺失或超过大小限制。")
            }
            switch auth.kind {
            case .basic:
                let username = try expand(auth.username, environment, limit: maxHeaderBytes)
                guard !username.contains(":"), !username.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                      !secret.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    throw APIProblem("Basic 身份验证凭据格式无效。")
                }
                try addAuthHeader("Authorization", "Basic " + Data("\(username):\(secret)".utf8).base64EncodedString())
            case .bearer:
                let token = secret.utf8.prefix(while: { $0 != 61 })
                guard !token.isEmpty, token.allSatisfy({ isUnreserved($0) || $0 == 43 || $0 == 47 }),
                      secret.utf8.dropFirst(token.count).allSatisfy({ $0 == 61 }) else {
                    throw APIProblem("Bearer 身份验证凭据格式无效。")
                }
                try addAuthHeader("Authorization", "Bearer " + secret)
            case .apiKey:
                let name = try expand(auth.key, environment, limit: maxHeaderBytes)
                guard !name.isEmpty, !secret.isEmpty else { throw APIProblem("API Key 名称或凭据为空。") }
                if auth.inQuery { try addQuery(name, secret) } else { try addAuthHeader(name, secret) }
            default:
                break
            }
        }

        components.percentEncodedQuery = query
        guard let url = components.url, url.absoluteString.utf8.count <= maxURLBytes else {
            throw APIProblem("请求地址无效或超过大小限制。")
        }
        let hasContentType = headers.contains { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }
        let payload = try makeBody(model, environment, hasContentType: hasContentType)
        if let type = payload.contentType, !hasContentType { try addHeader("Content-Type", type) }
        for header in defaultHeaders where !headers.contains(where: { $0.name.caseInsensitiveCompare(header.name) == .orderedSame }) {
            try addHeader(header.name, header.value)
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: model.timeout)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        if let data = payload.data {
            guard !["GET", "HEAD"].contains(method.uppercased()) else {
                throw APIProblem("URLSession 不支持为 GET 或 HEAD 请求发送请求体。")
            }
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
        return PreparedRequest(urlRequest: request, followsRedirects: model.followsRedirects)
    }

    static func send(_ model: APIRequest, environment: [String: String] = [:], authSecret: String? = nil,
                     cookieSession: CookieSession? = nil, clientIdentity: ClientIdentity? = nil) async throws -> Response {
        try await send(prepare(model, environment: environment, authSecret: authSecret),
                       cookieSession: cookieSession, clientIdentity: clientIdentity)
    }

    static func send(_ prepared: PreparedRequest, cookieSession: CookieSession? = nil,
                     clientIdentity: ClientIdentity? = nil) async throws -> Response {
        try Task.checkCancellation()
        if clientIdentity != nil, prepared.urlRequest.url?.scheme?.lowercased() != "https" {
            throw APIProblem("客户端证书只能用于 HTTPS 请求。")
        }
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        let storage = cookieSession?.storage
        config.httpShouldSetCookies = storage != nil
        config.httpCookieStorage = storage
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = prepared.urlRequest.timeoutInterval
        config.timeoutIntervalForResource = prepared.urlRequest.timeoutInterval
        var request = prepared.urlRequest
        request.httpShouldHandleCookies = storage != nil

        let (results, completion) = AsyncThrowingStream<Response, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let receiver = Receiver(request: request, followsRedirects: prepared.followsRedirects,
                                clientIdentity: clientIdentity, completion: completion)
        // nil creates a serial delegate queue. Each session owns exactly one request.
        let session = URLSession(configuration: config, delegate: receiver, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            task.resume()
            do {
                for try await response in results {
                    try Task.checkCancellation()
                    return response
                }
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            task.cancel()
        }
    }

    private static let managedHeaders: Set<String> = [
        "host", "content-length", "transfer-encoding", "connection", "proxy-connection",
        "proxy-authorization", "trailer", "upgrade"
    ]

    private static func isToken(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { isUnreserved($0) || "!#$%&'*+^`|".utf8.contains($0) }
    }

    private static func isHeaderValue(_ text: String) -> Bool {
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

    private static func expand(_ template: String, _ environment: [String: String], limit: Int) throws -> String {
        var remaining = template[...]
        var output = ""
        var available = limit
        func append(_ value: some StringProtocol) throws {
            let count = value.utf8.count
            guard count <= available else { throw APIProblem("请求内容超过大小限制。") }
            output.append(contentsOf: value)
            available -= count
        }
        while let open = remaining.range(of: "{{", options: .literal) {
            try append(remaining[..<open.lowerBound])
            remaining = remaining[open.upperBound...]
            guard let close = remaining.range(of: "}}", options: .literal) else {
                throw APIProblem("环境变量引用未闭合。")
            }
            let name = remaining[..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, let value = environment[name] else { throw APIProblem("缺少请求引用的环境变量。") }
            try append(value)
            remaining = remaining[close.upperBound...]
        }
        try append(remaining)
        return output
    }

    private static func fieldValue(_ field: APIField, _ environment: [String: String], limit: Int) throws -> String {
        guard field.secret, !field.value.contains("{{") else { return try expand(field.value, environment, limit: limit) }
        let name = field.value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let value = environment[name] else { throw APIProblem("缺少请求引用的环境变量。") }
        guard value.utf8.count <= limit else { throw APIProblem("请求内容超过大小限制。") }
        return value
    }

    private static func makeBody(_ model: APIRequest, _ environment: [String: String],
                                 hasContentType: Bool) throws -> (data: Data?, contentType: String?) {
        switch model.bodyKind {
        case .none:
            return (nil, nil)
        case .graphQL:
            throw APIProblem("请先把 GraphQL 请求转换为 HTTP 请求。")
        case .json, .text:
            let body = Data(try expand(model.body, environment, limit: maxRequestBodyBytes).utf8)
            if case .json = model.bodyKind {
                guard (try? JSONSerialization.jsonObject(with: body, options: .fragmentsAllowed)) != nil else {
                    throw APIProblem("请求体不是有效的 JSON。")
                }
                return (body, "application/json")
            }
            return (body, "text/plain; charset=utf-8")
        case .form, .multipart:
            let multipart: Bool
            if case .multipart = model.bodyKind { multipart = true } else { multipart = false }
            guard !multipart || !hasContentType else {
                throw APIProblem("multipart 请求的 Content-Type 由传输层根据边界生成，请移除手动设置。")
            }
            let boundary = "FastShell-" + UUID().uuidString
            var body = Data()
            func append(_ text: String) throws {
                guard text.utf8.count <= maxRequestBodyBytes - body.count else { throw APIProblem("请求体超过大小限制。") }
                body.append(contentsOf: text.utf8)
            }
            for field in model.form where field.enabled && !field.isEmpty {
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
                    guard path == nil else { throw APIProblem("只有 multipart 请求体可以上传文件。") }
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
            throw APIProblem("multipart 字段名或文件名无效。")
        }
        return value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func appendFile(_ path: String, to body: inout Data) throws {
        // filePath is an explicit local selection; never derive it from the field value or environment.
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw APIProblem("请选择有效的本地文件。") }
        let descriptor = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw APIProblem("无法打开选定的本地文件。") }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw APIProblem("只能上传常规文件。")
        }
        let limit = min(maxUploadFileBytes, maxRequestBodyBytes - body.count)
        guard info.st_size <= limit else { throw APIProblem("选定的文件或请求体超过大小限制。") }
        var remaining = limit
        while true {
            try Task.checkCancellation()
            let chunk: Data?
            do { chunk = try file.read(upToCount: min(64 * 1024, remaining + 1)) }
            catch { throw APIProblem("无法读取选定的本地文件。") }
            guard let chunk, !chunk.isEmpty else { return }
            guard chunk.count <= remaining else { throw APIProblem("选定的文件或请求体超过大小限制。") }
            body.append(chunk)
            remaining -= chunk.count
        }
    }

    private struct Origin: Equatable {
        let scheme: String
        let host: String
        let port: Int

        init?(_ url: URL) {
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let host = url.host(percentEncoded: true)?.lowercased(), !host.isEmpty,
                  url.user == nil, url.password == nil else { return nil }
            let port = url.port ?? (scheme == "https" ? 443 : 80)
            guard (1...65535).contains(port) else { return nil }
            self.scheme = scheme
            self.host = host
            self.port = port
        }
    }

    // Mutable state is accessed only on the session's serial delegate queue.
    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let original: URLRequest
        let followsRedirects: Bool
        let clientIdentity: ClientIdentity?
        let completion: AsyncThrowingStream<Response, Error>.Continuation
        let started = ProcessInfo.processInfo.systemUptime
        let origin: Origin?
        var response: HTTPURLResponse?
        var body = Data()
        var reachedLimit = false
        var rejectedResponse = false
        var redirectWasBlocked = false
        var redirects = 0

        init(request: URLRequest, followsRedirects: Bool, clientIdentity: ClientIdentity?,
             completion: AsyncThrowingStream<Response, Error>.Continuation) {
            self.original = request
            self.followsRedirects = followsRedirects
            self.clientIdentity = clientIdentity
            self.completion = completion
            self.origin = request.url.flatMap(Origin.init)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            let canReplay: Bool
            switch response.statusCode {
            case 307, 308:
                canReplay = true
            case 301, 302, 303:
                canReplay = original.httpBody == nil && (original.httpMethod == "GET" || original.httpMethod == "HEAD")
            default:
                canReplay = false
            }
            guard followsRedirects, redirects < 10, canReplay, request.httpMethod == original.httpMethod,
                  let origin, let source = response.url, Origin(source) == origin,
                  let destination = request.url, Origin(destination) == origin else {
                redirectWasBlocked = true
                completionHandler(nil)
                return
            }
            redirects += 1
            // Preserve explicit headers and, for 307/308, the exact body only on the original origin.
            var redirected = original
            redirected.url = destination
            completionHandler(redirected)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            // TLS trust always uses the system policy. Never fall back to stored HTTP credentials.
            let space = challenge.protectionSpace
            switch space.authenticationMethod {
            case NSURLAuthenticationMethodServerTrust:
                completionHandler(.performDefaultHandling, nil)
            case NSURLAuthenticationMethodClientCertificate:
                if let clientIdentity, challenge.previousFailureCount == 0, !space.isProxy(),
                   let origin, origin.scheme == "https", space.host.lowercased() == origin.host, space.port == origin.port {
                    completionHandler(.useCredential, clientIdentity.credential)
                } else {
                    completionHandler(.rejectProtectionSpace, nil)
                }
            default:
                completionHandler(.rejectProtectionSpace, nil)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            self.response = response as? HTTPURLResponse
            rejectedResponse = self.response == nil
            completionHandler(rejectedResponse ? .cancel : .allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !reachedLimit else { return }
            let available = APITransport.maxDownloadBytes - body.count
            body.append(contentsOf: data.prefix(available))
            if data.count >= available {
                reachedLimit = true
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if rejectedResponse {
                completion.finish(throwing: APIProblem("服务器未返回 HTTP 响应。"))
                return
            }
            if let error, !reachedLimit {
                completion.finish(throwing: Self.sanitized(error))
                return
            }
            guard let response else {
                completion.finish(throwing: APIProblem("服务器未返回 HTTP 响应。"))
                return
            }
            let headers = response.allHeaderFields.map { Header(name: String(describing: $0.key), value: String(describing: $0.value)) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            completion.yield(Response(statusCode: response.statusCode, headers: headers,
                                      elapsed: ProcessInfo.processInfo.systemUptime - started,
                                      expectedContentLength: response.expectedContentLength >= 0 ? response.expectedContentLength : nil,
                                      textEncodingName: response.textEncodingName, body: body,
                                      reachedDownloadLimit: reachedLimit, redirectWasBlocked: redirectWasBlocked))
            completion.finish()
        }

        private static func sanitized(_ error: Error) -> Error {
            switch (error as? URLError)?.code {
            case .cancelled: return CancellationError()
            case .timedOut: return APIProblem("HTTP 请求超时。请检查服务器是否响应，或在「选项」里延长超时。")
            case .cannotFindHost, .dnsLookupFailed: return APIProblem("无法解析服务器地址。请检查域名和 DNS。")
            case .cannotConnectToHost: return APIProblem("无法连接服务器。请检查端口、服务状态和网络。")
            case .notConnectedToInternet: return APIProblem("当前网络不可用。")
            case .networkConnectionLost: return APIProblem("请求期间连接中断。")
            case .appTransportSecurityRequiresSecureConnection: return APIProblem("macOS 阻止了明文 HTTP 连接。请检查应用版本，或使用 HTTPS。")
            case .badServerResponse, .cannotParseResponse: return APIProblem("服务器返回了无法识别的 HTTP 响应。")
            case .cannotDecodeContentData, .cannotDecodeRawData: return APIProblem("无法解码服务器响应。请检查服务端的 Content-Encoding。")
            case .userAuthenticationRequired, .userCancelledAuthentication: return APIProblem("服务器要求认证。请检查「认证」设置。")
            case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
                 .clientCertificateRequired:
                return APIProblem("TLS 连接或证书验证失败。")
            default: return APIProblem("HTTP 请求未能完成。")
            }
        }
    }
}
