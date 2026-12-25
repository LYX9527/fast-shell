import Foundation
import Security
import WorkbenchConnectors

/// Shared HTTP session policy and bounded response reads for vector engines.
enum VectorDBHTTP {
    private static let tunnelPortKey = "com.fastshell.vectordb.tunnelPort"
    private static let tunnelInsecureKey = "com.fastshell.vectordb.tunnelInsecure"
    private static let tunnelCAKey = "com.fastshell.vectordb.tunnelCA"

    static func makeSession(profile: VectorDBProfile, configuration: URLSessionConfiguration?) -> URLSession {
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
        if let localPort = profile.runtimeTunnelLocalPort, localPort > 0 {
            HTTPTunnelSessionBuilder.configure(config)
            var headers = config.httpAdditionalHeaders ?? [:]
            headers[tunnelPortKey] = String(localPort)
            if profile.scheme == .httpsInsecure { headers[tunnelInsecureKey] = "1" }
            if let ca = profile.trustedCA { headers[tunnelCAKey] = ca.base64EncodedString() }
            config.httpAdditionalHeaders = headers
        }
        let delegate = VectorDBTLSDelegate(scheme: profile.scheme, trustedCA: profile.trustedCA)
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    static func receive(_ session: URLSession, request: URLRequest) async throws -> (Data, URLResponse) {
        var prepared = request
        if let additional = session.configuration.httpAdditionalHeaders,
           let rawPort = additional[tunnelPortKey] as? String,
           let localPort = UInt16(rawPort), localPort > 0 {
            let insecure = (additional[tunnelInsecureKey] as? String) == "1"
            let caData = (additional[tunnelCAKey] as? String).flatMap { Data(base64Encoded: $0) }
            prepared = HTTPTunnelSessionBuilder.decorate(
                prepared,
                tunnelLocalPort: localPort,
                insecureSkipTLSVerify: insecure,
                customCADER: caData
            )
            // Strip internal session markers so they are never sent as HTTP headers on the wire!
            prepared.setValue(nil, forHTTPHeaderField: tunnelPortKey)
            prepared.setValue(nil, forHTTPHeaderField: tunnelInsecureKey)
            prepared.setValue(nil, forHTTPHeaderField: tunnelCAKey)
        }
        let (stream, response) = try await session.bytes(for: prepared)
        let limit = 16 * 1024 * 1024
        func tooLarge() -> VectorDBError { .init(WorkbenchLocalization.string("响应数据超过 16 MiB 上限，请减少返回条数或关闭「向量列」。")) }
        if response.expectedContentLength > Int64(limit) {
            stream.task.cancel()
            throw tooLarge()
        }
        var data = Data()
        if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
        for try await byte in stream {
            if data.count == limit {
                stream.task.cancel()
                throw tooLarge()
            }
            data.append(byte)
        }
        return (data, response)
    }
}

/// Custom URLSession delegate enforcing per-profile HTTPS CA pinning or opt-in insecure TLS.
final class VectorDBTLSDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let scheme: VectorDBProfile.Scheme
    private let trustedCA: Data?

    init(scheme: VectorDBProfile.Scheme, trustedCA: Data?) {
        self.scheme = scheme
        self.trustedCA = trustedCA
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // Never replay auth headers or database writes to a different endpoint/path.
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        switch scheme {
        case .http:
            completionHandler(.performDefaultHandling, nil)
        case .httpsInsecure:
            completionHandler(.useCredential, URLCredential(trust: trust))
        case .https:
            guard let trustedCA else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            guard let cert = SecCertificateCreateWithData(nil, trustedCA as CFData) else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            let policy = SecPolicyCreateSSL(true, challenge.protectionSpace.host as CFString)
            SecTrustSetPolicies(trust, policy)
            SecTrustSetAnchorCertificates(trust, [cert] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            var error: CFError?
            if SecTrustEvaluateWithError(trust, &error) {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }
    }
}
