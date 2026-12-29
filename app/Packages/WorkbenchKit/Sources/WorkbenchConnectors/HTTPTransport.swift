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
        let credential: URLCredential
        let secIdentity: SecIdentityBox

        public init(_ identity: SecIdentity, certificates: [SecCertificate]? = nil) {
            credential = URLCredential(identity: identity, certificates: certificates, persistence: .none)
            secIdentity = SecIdentityBox(identity)
        }
    }

    public struct TimingBreakdown: Equatable, Sendable {
        public let dnsMs: Double?
        public let tcpMs: Double?
        public let tlsMs: Double?
        public let ttfbMs: Double?
        public let downloadMs: Double?
        public let totalMs: Double

        public init(dnsMs: Double? = nil, tcpMs: Double? = nil, tlsMs: Double? = nil,
                    ttfbMs: Double? = nil, downloadMs: Double? = nil, totalMs: Double) {
            self.dnsMs = dnsMs
            self.tcpMs = tcpMs
            self.tlsMs = tlsMs
            self.ttfbMs = ttfbMs
            self.downloadMs = downloadMs
            self.totalMs = totalMs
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
        public let timing: TimingBreakdown
        public let expectedContentLength: Int64?
        public let textEncodingName: String?
        public let body: Data
        /// Also true when the body is exactly the hard limit: the transport does not read past it.
        public let reachedDownloadLimit: Bool
        public let redirectWasBlocked: Bool
        public let routedViaSSHTunnel: Bool

        /// Number of decoded bytes retained, not the size of the response on the wire.
        public var receivedBytes: Int { body.count }
        public var previewData: Data { Data(body.prefix(HTTPTransport.maxPreviewBytes)) }
        public var previewIsTruncated: Bool { reachedDownloadLimit || receivedBytes > HTTPTransport.maxPreviewBytes }
    }

    public static func decodeCAPEMToDERCertificates(_ pem: String) throws -> [Data] {
        let trimmed = pem.trimmingCharacters(in: .whitespacesAndNewlines)
        let beginMarker = "-----BEGIN CERTIFICATE-----"
        let endMarker = "-----END CERTIFICATE-----"
        var ders: [Data] = []
        var remainder = trimmed[...]
        var sawBegin = false
        while let start = remainder.range(of: beginMarker) {
            sawBegin = true
            let afterBegin = remainder[start.upperBound...]
            guard let end = afterBegin.range(of: endMarker) else {
                throw APIProblem(localized: "自定义 CA PEM 格式无效，请粘贴有效的 X.509 CA 证书。")
            }
            let b64 = afterBegin[..<end.lowerBound].filter { !$0.isWhitespace }
            guard !b64.isEmpty,
                  let der = Data(base64Encoded: String(b64)),
                  SecCertificateCreateWithData(nil, der as CFData) != nil else {
                throw APIProblem(localized: "自定义 CA PEM 格式无效，请粘贴有效的 X.509 CA 证书。")
            }
            ders.append(der)
            remainder = afterBegin[end.upperBound...]
        }
        if !sawBegin {
            let lines = trimmed.split(whereSeparator: \.isNewline)
                .filter { !$0.hasPrefix("-----") }
                .joined()
                .filter { !$0.isWhitespace }
            if !lines.isEmpty,
               let der = Data(base64Encoded: String(lines)),
               SecCertificateCreateWithData(nil, der as CFData) != nil {
                ders.append(der)
            }
        }
        guard !ders.isEmpty else {
            throw APIProblem(localized: "自定义 CA PEM 格式无效，请粘贴有效的 X.509 CA 证书。")
        }
        return ders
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
        let customCADERs: [Data]? = if let pem = operation.customCAPEM?.trimmingCharacters(in: .whitespacesAndNewlines), !pem.isEmpty {
            try decodeCAPEMToDERCertificates(pem)
        } else {
            nil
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

        if let localPort = operation.tunnelLocalPort, localPort > 0 {
            config.protocolClasses = [HTTPTunnelURLProtocol.self]
            let mutable = (request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
            URLProtocol.setProperty(NSNumber(value: localPort), forKey: HTTPTunnelURLProtocol.tunnelPortProperty, in: mutable)
            if operation.insecureSkipTLSVerify {
                URLProtocol.setProperty(true, forKey: HTTPTunnelURLProtocol.insecureTLSProperty, in: mutable)
            }
            if let customCADERs, !customCADERs.isEmpty {
                URLProtocol.setProperty(customCADERs, forKey: HTTPTunnelURLProtocol.customCADERsProperty, in: mutable)
            }
            if let clientIdentity {
                URLProtocol.setProperty(clientIdentity.secIdentity, forKey: HTTPTunnelURLProtocol.identityProperty, in: mutable)
            }
            request = mutable as URLRequest
        }

        let (results, completion) = AsyncThrowingStream<Response, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let receiver = Receiver(
            request: request,
            followsRedirects: operation.followsRedirects,
            clientIdentity: clientIdentity,
            insecureSkipTLSVerify: operation.insecureSkipTLSVerify,
            customCADERs: customCADERs,
            routedViaSSHTunnel: operation.tunnelLocalPort != nil,
            completion: completion
        )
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
        let insecureSkipTLSVerify: Bool
        let customCADERs: [Data]?
        let routedViaSSHTunnel: Bool
        let completion: AsyncThrowingStream<Response, Error>.Continuation
        let started = ProcessInfo.processInfo.systemUptime
        let origin: Origin?
        var response: HTTPURLResponse?
        var firstByteTime: TimeInterval?
        var collectedMetrics: URLSessionTaskTransactionMetrics?
        var body = Data()
        var reachedLimit = false
        var rejectedResponse = false
        var redirectWasBlocked = false
        var redirects = 0

        init(request: URLRequest, followsRedirects: Bool, clientIdentity: ClientIdentity?,
             insecureSkipTLSVerify: Bool, customCADERs: [Data]?, routedViaSSHTunnel: Bool,
             completion: AsyncThrowingStream<Response, Error>.Continuation) {
            self.original = request
            self.followsRedirects = followsRedirects
            self.clientIdentity = clientIdentity
            self.insecureSkipTLSVerify = insecureSkipTLSVerify
            self.customCADERs = customCADERs
            self.routedViaSSHTunnel = routedViaSSHTunnel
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
            let space = challenge.protectionSpace
            switch space.authenticationMethod {
            case NSURLAuthenticationMethodServerTrust:
                if let trust = space.serverTrust {
                    if insecureSkipTLSVerify {
                        completionHandler(.useCredential, URLCredential(trust: trust))
                        return
                    }
                    if let customCADERs, !customCADERs.isEmpty {
                        let caCerts = customCADERs.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
                        guard caCerts.count == customCADERs.count else {
                            completionHandler(.cancelAuthenticationChallenge, nil)
                            return
                        }
                        let policy = SecPolicyCreateSSL(true, space.host as CFString)
                        SecTrustSetPolicies(trust, policy)
                        SecTrustSetAnchorCertificates(trust, caCerts as CFArray)
                        SecTrustSetAnchorCertificatesOnly(trust, true)
                        if SecTrustEvaluateWithError(trust, nil) {
                            completionHandler(.useCredential, URLCredential(trust: trust))
                        } else {
                            completionHandler(.cancelAuthenticationChallenge, nil)
                        }
                        return
                    }
                }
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
            if firstByteTime == nil { firstByteTime = ProcessInfo.processInfo.systemUptime }
            self.response = response as? HTTPURLResponse
            rejectedResponse = self.response == nil
            completionHandler(rejectedResponse ? .cancel : .allow)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            if let last = metrics.transactionMetrics.last {
                collectedMetrics = last
            }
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
            let finishedAt = ProcessInfo.processInfo.systemUptime
            let totalSec = max(0, finishedAt - started)
            let timing = Self.makeTiming(metrics: collectedMetrics, started: started,
                                         firstByte: firstByteTime, finished: finishedAt, totalSec: totalSec)
            completion.yield(Response(statusCode: response.statusCode, headers: headers,
                                      elapsed: totalSec, timing: timing,
                                      expectedContentLength: response.expectedContentLength >= 0 ? response.expectedContentLength : nil,
                                      textEncodingName: response.textEncodingName, body: body,
                                      reachedDownloadLimit: reachedLimit, redirectWasBlocked: redirectWasBlocked,
                                      routedViaSSHTunnel: routedViaSSHTunnel))
            completion.finish()
        }

        private static func makeTiming(metrics: URLSessionTaskTransactionMetrics?, started: TimeInterval,
                                       firstByte: TimeInterval?, finished: TimeInterval,
                                       totalSec: TimeInterval) -> TimingBreakdown {
            func ms(_ a: Date?, _ b: Date?) -> Double? {
                guard let a, let b else { return nil }
                let diff = b.timeIntervalSince(a) * 1000
                return diff >= 0 ? diff : nil
            }
            let totalMs = totalSec * 1000
            if let m = metrics {
                let dns = ms(m.domainLookupStartDate, m.domainLookupEndDate)
                let tcpFull = ms(m.connectStartDate, m.connectEndDate)
                let tls = ms(m.secureConnectionStartDate, m.secureConnectionEndDate)
                let tcp = if let tcpFull, let tls { max(0, tcpFull - tls) } else { tcpFull }
                let ttfb = ms(m.requestEndDate ?? m.requestStartDate, m.responseStartDate)
                    ?? firstByte.map { max(0, ($0 - started) * 1000) }
                let dl = ms(m.responseStartDate, m.responseEndDate)
                    ?? firstByte.map { max(0, (finished - $0) * 1000) }
                return TimingBreakdown(dnsMs: dns, tcpMs: tcp, tlsMs: tls, ttfbMs: ttfb, downloadMs: dl, totalMs: totalMs)
            }
            let ttfb = firstByte.map { max(0, ($0 - started) * 1000) }
            let dl = firstByte.map { max(0, (finished - $0) * 1000) }
            return TimingBreakdown(dnsMs: nil, tcpMs: nil, tlsMs: nil, ttfbMs: ttfb, downloadMs: dl, totalMs: totalMs)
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
