import Compression
import Foundation
import Network
import os
import Security
import zlib

/// `URLProtocol` registered on ephemeral `URLSession` configurations when an HTTP/HTTPS/SSE request
/// routes through an SSH local port forward (`127.0.0.1:<localPort>`).
/// Connects via `NWConnection` to `127.0.0.1:<localPort>` while binding TLS `SNI = originalURL.host`
/// and preserving the original `Host` header, cookies, redirects, custom CA, and insecure dev TLS!
final class HTTPTunnelURLProtocol: URLProtocol, @unchecked Sendable {
    static let tunnelPortProperty = "com.fastshell.http.tunnelLocalPort"
    static let directWireExecutionProperty = "com.fastshell.http.directWireExecution"
    static let explicitBodyDataProperty = "com.fastshell.http.explicitBodyData"
    static let insecureTLSProperty = "com.fastshell.http.insecureSkipTLS"
    static let customCADERProperty = "com.fastshell.http.customCADER"
    static let customCADERsProperty = "com.fastshell.http.customCADERs"
    static let identityProperty = "com.fastshell.http.secIdentity"

    private let queue = DispatchQueue(label: "com.fastshell.http.tunnel-proto", qos: .userInitiated)
    private let stateLock = OSAllocatedUnfairLock(initialState: false)
    private var connection: NWConnection?

    override class func canInit(with request: URLRequest) -> Bool {
        guard let scheme = request.url?.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return URLProtocol.property(forKey: tunnelPortProperty, in: request) != nil
            || (URLProtocol.property(forKey: directWireExecutionProperty, in: request) as? Bool) == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let host = url.host(percentEncoded: true), !host.isEmpty else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        let isHTTPS = url.scheme?.lowercased() == "https"
        let connectHost: NWEndpoint.Host
        let connectPort: NWEndpoint.Port
        if let portNum = URLProtocol.property(forKey: Self.tunnelPortProperty, in: request) as? NSNumber,
           portNum.uint16Value > 0,
           let localPort = NWEndpoint.Port(rawValue: portNum.uint16Value) {
            connectHost = .ipv4(.loopback)
            connectPort = localPort
        } else if (URLProtocol.property(forKey: Self.directWireExecutionProperty, in: request) as? Bool) == true {
            let rawPort = url.port ?? (isHTTPS ? 443 : 80)
            guard (1...65535).contains(rawPort),
                  let targetPort = NWEndpoint.Port(rawValue: UInt16(rawPort)) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let unbracketed = host.hasPrefix("[") && host.hasSuffix("]")
                ? String(host.dropFirst().dropLast())
                : (url.host(percentEncoded: false) ?? host)
            connectHost = NWEndpoint.Host(unbracketed)
            connectPort = targetPort
        } else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let insecure = (URLProtocol.property(forKey: Self.insecureTLSProperty, in: request) as? Bool) == true
        let customCADERs: [Data]? = if let multi = URLProtocol.property(forKey: Self.customCADERsProperty, in: request) as? [Data], !multi.isEmpty {
            multi
        } else if let single = URLProtocol.property(forKey: Self.customCADERProperty, in: request) as? Data {
            [single]
        } else {
            nil
        }
        let secIdentityBox = URLProtocol.property(forKey: Self.identityProperty, in: request) as? SecIdentityBox

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params: NWParameters
        if isHTTPS {
            let tls = NWProtocolTLS.Options()
            let sec = tls.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
            let sniHost = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
            if IPv4Address(sniHost) == nil && IPv6Address(sniHost) == nil {
                sec_protocol_options_set_tls_server_name(sec, sniHost)
            }
            if let identity = secIdentityBox?.identity, let secId = sec_identity_create(identity) {
                sec_protocol_options_set_local_identity(sec, secId)
            }
            sec_protocol_options_set_verify_block(sec, { _, peer, complete in
                if insecure {
                    complete(true)
                    return
                }
                let trust = sec_trust_copy_ref(peer).takeRetainedValue()
                let policy = SecPolicyCreateSSL(true, sniHost as CFString)
                guard SecTrustSetPolicies(trust, policy) == errSecSuccess else { complete(false); return }
                if let customCADERs, !customCADERs.isEmpty {
                    let caCerts = customCADERs.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
                    guard caCerts.count == customCADERs.count,
                          SecTrustSetAnchorCertificates(trust, caCerts as CFArray) == errSecSuccess,
                          SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else {
                        complete(false)
                        return
                    }
                }
                complete(SecTrustEvaluateWithError(trust, nil))
            }, queue)
            params = NWParameters(tls: tls, tcp: tcp)
        } else {
            params = NWParameters(tls: nil, tcp: tcp)
        }

        let conn = NWConnection(host: connectHost, port: connectPort, using: params)
        self.connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.sendHTTPRequest(over: conn, url: url, originalHost: host, isHTTPS: isHTTPS)
            case let .failed(err):
                self.fail(Self.mapNWError(err))
            case let .waiting(.tls(status)):
                _ = status
                conn.cancel()
                self.fail(URLError(.serverCertificateUntrusted))
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    override func stopLoading() {
        _ = stateLock.withLock { finished -> Bool in
            finished = true
            return true
        }
        connection?.cancel()
        connection = nil
    }

    private func isStopped() -> Bool {
        stateLock.withLock { $0 }
    }

    private func fail(_ error: Error) {
        let shouldReport = stateLock.withLock { finished -> Bool in
            if finished { return false }
            finished = true
            return true
        }
        guard shouldReport else { return }
        connection?.cancel()
        client?.urlProtocol(self, didFailWithError: error)
    }

    private func finishSuccess() {
        let shouldReport = stateLock.withLock { finished -> Bool in
            if finished { return false }
            finished = true
            return true
        }
        guard shouldReport else { return }
        connection?.cancel()
        client?.urlProtocolDidFinishLoading(self)
    }

    private func sendHTTPRequest(over conn: NWConnection, url: URL, originalHost: String, isHTTPS: Bool) {
        guard !isStopped() else { return }
        let method = request.httpMethod ?? "GET"
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let encodedPath = comps?.percentEncodedPath ?? ""
        var pathAndQuery = encodedPath.isEmpty ? "/" : encodedPath
        if let query = comps?.percentEncodedQuery, !query.isEmpty {
            pathAndQuery += "?" + query
        }
        let defaultPort = isHTTPS ? 443 : 80
        let hostHeaderValue: String = if let port = url.port, port != defaultPort {
            "\(originalHost):\(port)"
        } else {
            originalHost
        }

        let bodyData = Self.readBody(from: request)
        var head = "\(method) \(pathAndQuery) HTTP/1.1\r\n"
        var headers = request.allHTTPHeaderFields ?? [:]
        if !headers.keys.contains(where: { $0.caseInsensitiveCompare("Host") == .orderedSame }) {
            head += "Host: \(hostHeaderValue)\r\n"
        }
        if !headers.keys.contains(where: { $0.caseInsensitiveCompare("Accept-Encoding") == .orderedSame }) {
            head += "Accept-Encoding: gzip, deflate\r\n"
        }
        headers.removeValue(forKey: "Connection")
        headers.removeValue(forKey: "connection")
        if let bodyData, !headers.keys.contains(where: { $0.caseInsensitiveCompare("Content-Length") == .orderedSame }) {
            head += "Content-Length: \(bodyData.count)\r\n"
        }
        for (k, v) in headers {
            head += "\(k): \(v)\r\n"
        }
        head += "Connection: close\r\n\r\n"

        var wire = Data(head.utf8)
        if let bodyData { wire.append(bodyData) }

        conn.send(content: wire, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if let error {
                self.fail(Self.mapNWError(error))
                return
            }
            self.readResponseLoop(over: conn, url: url)
        })
    }

    private func readResponseLoop(over conn: NWConnection, url: URL) {
        let reader = TunnelResponseReader(owner: self, conn: conn, url: url)
        reader.pump()
    }

    private final class TunnelResponseReader: @unchecked Sendable {
        private weak var owner: HTTPTunnelURLProtocol?
        private let conn: NWConnection
        private let url: URL
        private var headerBuf = Data()
        private var headersParsed = false
        private var chunked = false
        private var contentEncoding = ""
        private var expectedRemaining: Int?
        private var chunkState = ChunkDecoder()
        private var decompressor: StreamingGzipZlibDecoder?

        init(owner: HTTPTunnelURLProtocol, conn: NWConnection, url: URL) {
            self.owner = owner
            self.conn = conn
            self.url = url
        }

        private func emitBodyChunk(_ chunk: Data) {
            guard let owner, !chunk.isEmpty, !owner.isStopped() else { return }
            if let dec = decompressor {
                if let decoded = try? dec.feed(chunk), !decoded.isEmpty {
                    owner.client?.urlProtocol(owner, didLoad: decoded)
                }
            } else {
                owner.client?.urlProtocol(owner, didLoad: chunk)
            }
        }

        func pump() {
            guard let owner, !owner.isStopped() else { return }
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
                guard let owner = self.owner, !owner.isStopped() else { return }
                if let error {
                    if self.headersParsed && isComplete {
                        owner.finishSuccess()
                    } else {
                        owner.fail(HTTPTunnelURLProtocol.mapNWError(error))
                    }
                    return
                }
                let incoming = data ?? Data()
                if !self.headersParsed {
                    self.headerBuf.append(incoming)
                    if let crlfRange = self.headerBuf.range(of: Data([13, 10, 13, 10])) {
                        let rawHeaderBytes = self.headerBuf[..<crlfRange.lowerBound]
                        let remainder = Data(self.headerBuf[crlfRange.upperBound...])
                        self.headerBuf.removeAll(keepingCapacity: false)
                        guard let parsed = HTTPTunnelURLProtocol.parseHTTPResponseHead(rawHeaderBytes, url: self.url) else {
                            owner.fail(URLError(.badServerResponse))
                            return
                        }
                        self.headersParsed = true
                        self.chunked = parsed.isChunked
                        self.expectedRemaining = parsed.contentLength
                        self.contentEncoding = parsed.contentEncoding
                        if self.contentEncoding == "gzip" || self.contentEncoding == "deflate" {
                            self.decompressor = StreamingGzipZlibDecoder()
                        }
                        owner.client?.urlProtocol(owner, didReceive: parsed.response, cacheStoragePolicy: .notAllowed)
                        if owner.request.httpMethod?.uppercased() == "HEAD" || parsed.response.statusCode == 204 || parsed.response.statusCode == 304 {
                            owner.finishSuccess()
                            return
                        }
                        if !remainder.isEmpty {
                            if !self.processBodyBytes(remainder) { return }
                        }
                    } else if self.headerBuf.count > 128 * 1024 {
                        owner.fail(URLError(.badServerResponse))
                        return
                    }
                } else if !incoming.isEmpty {
                    if !self.processBodyBytes(incoming) { return }
                }

                if isComplete {
                    if self.headersParsed {
                        owner.finishSuccess()
                    } else {
                        owner.fail(URLError(.badServerResponse))
                    }
                } else {
                    self.pump()
                }
            }
        }

        private func processBodyBytes(_ bytes: Data) -> Bool {
            guard let owner else { return false }
            if chunked {
                switch chunkState.feed(bytes) {
                case let .chunk(out, finished):
                    emitBodyChunk(out)
                    if finished {
                        owner.finishSuccess()
                        return false
                    }
                case .invalid:
                    owner.fail(URLError(.cannotDecodeRawData))
                    return false
                }
            } else if let rem = expectedRemaining {
                let take = min(rem, bytes.count)
                emitBodyChunk(bytes.prefix(take))
                expectedRemaining = rem - take
                if expectedRemaining == 0 {
                    owner.finishSuccess()
                    return false
                }
            } else {
                emitBodyChunk(bytes)
            }
            return true
        }
    }

    private struct ParsedHead {
        let response: HTTPURLResponse
        let isChunked: Bool
        let contentLength: Int?
        let contentEncoding: String
    }

    private static func parseHTTPResponseHead(_ bytes: Data, url: URL) -> ParsedHead? {
        guard let text = String(data: bytes, encoding: .isoLatin1) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { return nil }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2)
        guard statusParts.count >= 2, statusParts[0].hasPrefix("HTTP/"),
              let code = Int(statusParts[1]), (100...599).contains(code) else { return nil }

        var headerDict: [String: String] = [:]
        var isChunked = false
        var contentLength: Int?
        var contentEncoding = ""
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            let lower = name.lowercased()
            if lower == "transfer-encoding" && val.lowercased().contains("chunked") {
                isChunked = true
                continue
            }
            if lower == "content-length", let len = Int(val), len >= 0 {
                contentLength = len
            }
            if lower == "content-encoding" {
                let enc = val.lowercased()
                if enc == "gzip" || enc == "deflate" {
                    contentEncoding = enc
                    continue
                }
            }
            if let existing = headerDict[name] {
                headerDict[name] = name.caseInsensitiveCompare("Set-Cookie") == .orderedSame
                    ? existing + "\n" + val
                    : existing + ", " + val
            } else {
                headerDict[name] = val
            }
        }
        guard let http = HTTPURLResponse(url: url, statusCode: code, httpVersion: String(statusParts[0]), headerFields: headerDict) else {
            return nil
        }
        return ParsedHead(response: http, isChunked: isChunked, contentLength: contentLength, contentEncoding: contentEncoding)
    }

    private static func readBody(from request: URLRequest) -> Data? {
        if let explicit = URLProtocol.property(forKey: explicitBodyDataProperty, in: request) as? Data {
            return explicit
        }
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 16_384)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n > 0 { out.append(buf, count: n) } else { break }
        }
        return out
    }

    private static func mapNWError(_ error: NWError) -> URLError {
        switch error {
        case .tls: return URLError(.secureConnectionFailed)
        case .dns: return URLError(.cannotFindHost)
        case let .posix(code):
            switch code {
            case .ETIMEDOUT: return URLError(.timedOut)
            case .ECONNREFUSED, .EHOSTUNREACH, .ENETUNREACH: return URLError(.cannotConnectToHost)
            case .ECONNRESET, .EPIPE: return URLError(.networkConnectionLost)
            default: return URLError(.cannotConnectToHost)
            }
        default:
            return URLError(.cannotConnectToHost)
        }
    }
}

public enum HTTPTunnelSessionBuilder {
    public static func configure(_ config: URLSessionConfiguration) {
        var classes = config.protocolClasses ?? []
        if !classes.contains(where: { $0 == HTTPTunnelURLProtocol.self }) {
            classes.insert(HTTPTunnelURLProtocol.self, at: 0)
        }
        config.protocolClasses = classes
    }

    public static func decorate(_ request: URLRequest, tunnelLocalPort: UInt16?,
                                insecureSkipTLSVerify: Bool = false,
                                customCADER: Data? = nil,
                                customCADERs: [Data]? = nil,
                                clientIdentity: HTTPTransport.ClientIdentity? = nil) -> URLRequest {
        guard let localPort = tunnelLocalPort, localPort > 0 else { return request }
        let mutable = (request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        URLProtocol.setProperty(NSNumber(value: localPort), forKey: HTTPTunnelURLProtocol.tunnelPortProperty, in: mutable)
        if insecureSkipTLSVerify {
            URLProtocol.setProperty(true, forKey: HTTPTunnelURLProtocol.insecureTLSProperty, in: mutable)
        }
        if let customCADERs, !customCADERs.isEmpty {
            URLProtocol.setProperty(customCADERs, forKey: HTTPTunnelURLProtocol.customCADERsProperty, in: mutable)
        } else if let customCADER {
            URLProtocol.setProperty([customCADER], forKey: HTTPTunnelURLProtocol.customCADERsProperty, in: mutable)
        }
        if let clientIdentity {
            URLProtocol.setProperty(clientIdentity.secIdentity, forKey: HTTPTunnelURLProtocol.identityProperty, in: mutable)
        }
        return mutable as URLRequest
    }
}

final class SecIdentityBox: NSObject, @unchecked Sendable {
    let identity: SecIdentity
    init(_ identity: SecIdentity) { self.identity = identity }
}

private struct ChunkDecoder {
    enum Result {
        case chunk(Data, Bool)
        case invalid
    }

    private var buffer = Data()
    private var remainingInChunk: Int?

    mutating func feed(_ bytes: Data) -> Result {
        buffer.append(bytes)
        var out = Data()
        while true {
            if let rem = remainingInChunk {
                if rem == 0 {
                    guard buffer.count >= 2 else { return .chunk(out, false) }
                    guard buffer[buffer.startIndex] == 13 && buffer[buffer.startIndex + 1] == 10 else { return .invalid }
                    buffer.removeFirst(2)
                    remainingInChunk = nil
                    continue
                }
                guard !buffer.isEmpty else { return .chunk(out, false) }
                let take = min(rem, buffer.count)
                out.append(buffer.prefix(take))
                buffer.removeFirst(take)
                remainingInChunk = rem - take
            } else {
                guard let crlf = buffer.range(of: Data([13, 10])) else {
                    if buffer.count > 4096 { return .invalid }
                    return .chunk(out, false)
                }
                let lineSlice = buffer[..<crlf.lowerBound]
                guard let lineStr = String(data: lineSlice, encoding: .ascii) else { return .invalid }
                let hexPart = lineStr.split(separator: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
                guard let size = Int(hexPart, radix: 16), size >= 0 else { return .invalid }
                buffer.removeSubrange(..<crlf.upperBound)
                if size == 0 {
                    return .chunk(out, true)
                }
                remainingInChunk = size
            }
        }
    }
}

private final class StreamingGzipZlibDecoder {
    private var stream = z_stream()
    private var initialized = false

    init() {
        // 15 + 32 enables automatic gzip and zlib header detection in zlib!
        if inflateInit2_(&stream, MAX_WBITS + 32, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK {
            initialized = true
        }
    }

    deinit {
        if initialized { inflateEnd(&stream) }
    }

    func feed(_ compressed: Data) throws -> Data {
        guard initialized, !compressed.isEmpty else { return compressed }
        var out = Data()
        var chunk = [UInt8](repeating: 0, count: 32_768)
        try compressed.withUnsafeBytes { (srcRaw: UnsafeRawBufferPointer) -> Void in
            guard let srcBase = srcRaw.bindMemory(to: Bytef.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: srcBase)
            stream.avail_in = uInt(compressed.count)
            while stream.avail_in > 0 {
                let rc = chunk.withUnsafeMutableBytes { (dstRaw: UnsafeMutableRawBufferPointer) -> Int32 in
                    let dstBase = dstRaw.bindMemory(to: Bytef.self).baseAddress!
                    stream.next_out = dstBase
                    stream.avail_out = uInt(dstRaw.count)
                    return inflate(&stream, Z_SYNC_FLUSH)
                }
                let produced = chunk.count - Int(stream.avail_out)
                if produced > 0 { out.append(chunk, count: produced) }
                if rc == Z_STREAM_END { break }
                if rc != Z_OK && rc != Z_BUF_ERROR { throw URLError(.cannotDecodeContentData) }
                if produced == 0 && stream.avail_in > 0 && rc == Z_BUF_ERROR { break }
            }
        }
        return out
    }
}
