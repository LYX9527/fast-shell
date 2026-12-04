import Foundation
import Security

public struct APIProblem: LocalizedError, Sendable {
    private let verbatim: String?
    public let resource: LocalizedStringResource?

    public init(_ text: String) { (verbatim, resource) = (text, nil) }

    // The host can resolve these catalog resources with its own selected locale.
    public init(localized resource: LocalizedStringResource) { (verbatim, self.resource) = (nil, resource) }

    public var text: String { resource.map { String(localized: $0) } ?? verbatim ?? "" }
    public var errorDescription: String? { text }
}

public enum HTTPTransport {
    public static let maxDownloadBytes = 16 * 1024 * 1024
    public static let maxPreviewBytes = 256 * 1024

    /// Reuse explicitly to keep cookies between requests. Each instance has a separate in-memory jar.
    public final class CookieSession: Sendable {
        fileprivate let storage = URLSessionConfiguration.ephemeral.httpCookieStorage
        public init() {}

        public func clear() {
            storage?.removeCookies(since: .distantPast)
        }
    }

    public struct ClientIdentity: Sendable {
        fileprivate let credential: URLCredential

        public init(_ identity: SecIdentity, certificates: [SecCertificate]? = nil) {
            credential = URLCredential(identity: identity, certificates: certificates, persistence: .none)
        }
    }

    public struct Header: Sendable {
        public let name: String
        public let value: String
        public init(name: String, value: String) { (self.name, self.value) = (name, value) }
    }

    public struct Response: Sendable {
        public let id = UUID()
        public let statusCode: Int
        /// URLSession may combine repeated response fields. These are not raw wire headers.
        public let headers: [Header]
        public let elapsed: TimeInterval
        public let expectedContentLength: Int64?
        public let textEncodingName: String?
        public let body: Data
        /// Also true when the body is exactly the hard limit: the transport does not read past it.
        public let reachedDownloadLimit: Bool
        public let redirectWasBlocked: Bool

        /// Number of decoded bytes retained, not the size of the response on the wire.
        public var receivedBytes: Int { body.count }
        public var previewData: Data { Data(body.prefix(HTTPTransport.maxPreviewBytes)) }
        public var previewIsTruncated: Bool { reachedDownloadLimit || receivedBytes > HTTPTransport.maxPreviewBytes }
    }

    static func send(_ operation: HTTPOperation, cookieSession: CookieSession? = nil,
                     clientIdentity: ClientIdentity? = nil) async throws -> Response {
        try Task.checkCancellation()
        guard let url = operation.urlRequest.url, Origin(url) != nil else {
            throw APIProblem(localized: "请输入有效的 HTTP 或 HTTPS 地址，且地址不能包含用户名或密码。")
        }
        if clientIdentity != nil, url.scheme?.lowercased() != "https" {
            throw APIProblem(localized: "客户端证书只能用于 HTTPS 请求。")
        }
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        let storage = cookieSession?.storage
        config.httpShouldSetCookies = storage != nil
        config.httpCookieStorage = storage
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = operation.urlRequest.timeoutInterval
        config.timeoutIntervalForResource = operation.urlRequest.timeoutInterval
        var request = operation.urlRequest
        request.httpShouldHandleCookies = storage != nil

        let (results, completion) = AsyncThrowingStream<Response, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let receiver = Receiver(request: request, followsRedirects: operation.followsRedirects,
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

    public struct Origin: Equatable {
        let scheme: String
        let host: String
        let port: Int

        public init?(_ url: URL) {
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
            let available = HTTPTransport.maxDownloadBytes - body.count
            body.append(contentsOf: data.prefix(available))
            if data.count >= available {
                reachedLimit = true
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if rejectedResponse {
                completion.finish(throwing: APIProblem(localized: "服务器未返回 HTTP 响应。"))
                return
            }
            if let error, !reachedLimit {
                completion.finish(throwing: Self.sanitized(error))
                return
            }
            guard let response else {
                completion.finish(throwing: APIProblem(localized: "服务器未返回 HTTP 响应。"))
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
            case .timedOut: return APIProblem(localized: "HTTP 请求超时。请检查服务器是否响应，或在「选项」里延长超时。")
            case .cannotFindHost, .dnsLookupFailed: return APIProblem(localized: "无法解析服务器地址。请检查域名和 DNS。")
            case .cannotConnectToHost: return APIProblem(localized: "无法连接服务器。请检查端口、服务状态和网络。")
            case .notConnectedToInternet: return APIProblem(localized: "当前网络不可用。")
            case .networkConnectionLost: return APIProblem(localized: "请求期间连接中断。")
            case .appTransportSecurityRequiresSecureConnection: return APIProblem(localized: "macOS 阻止了明文 HTTP 连接。请检查应用版本，或使用 HTTPS。")
            case .badServerResponse, .cannotParseResponse: return APIProblem(localized: "服务器返回了无法识别的 HTTP 响应。")
            case .cannotDecodeContentData, .cannotDecodeRawData: return APIProblem(localized: "无法解码服务器响应。请检查服务端的 Content-Encoding。")
            case .userAuthenticationRequired, .userCancelledAuthentication: return APIProblem(localized: "服务器要求认证。请检查「认证」设置。")
            case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
                 .clientCertificateRequired:
                return APIProblem(localized: "TLS 连接或证书验证失败。")
            default: return APIProblem(localized: "HTTP 请求未能完成。")
            }
        }
    }
}
