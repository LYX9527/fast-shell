import Foundation
import Network
import Security

protocol PGWireTransport: Sendable {
    func send(_ data: Data) async throws
    func receive(exact count: Int) async throws -> Data
    func close() async
}

func connectPGWireTransport(host: String, port: UInt16, scheme: VectorDBProfile.Scheme,
                            trustedCA: Data?, tlsServerName: String? = nil) async throws -> any PGWireTransport {
    let transport = try NWPGWireTransport(host: host, port: port, scheme: scheme,
                                          trustedCA: trustedCA, tlsServerName: tlsServerName)
    try await transport.connect()
    return transport
}

/// Network.framework framer that performs PostgreSQL's 8-byte `SSLRequest` / 1-byte `'S'`
/// handshake directly below `NWProtocolTLS` before TLS ClientHello begins.
private final class PGSSLUpgradeFramer: NWProtocolFramerImplementation {
    static let label = "FastShellPGSSLUpgrade"
    static let definition = NWProtocolFramer.Definition(implementation: PGSSLUpgradeFramer.self)

    private var upgraded = false

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        // PostgreSQL SSLRequest: Int32(8), Int32(80877103 = 0x04d2162f)
        framer.writeOutput(data: Data([0x00, 0x00, 0x00, 0x08, 0x04, 0xd2, 0x16, 0x2f]))
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        if upgraded {
            framer.passThroughInput()
            return 0
        }
        var reply: UInt8 = 0
        let parsed = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 1) { buffer, _ in
            guard let buffer, !buffer.isEmpty else { return 0 }
            reply = buffer[0]
            return 1
        }
        guard parsed else { return 1 }
        if reply == 0x53 { // 'S' — server accepts SSL
            upgraded = true
            framer.passThroughInput()
            framer.passThroughOutput()
            framer.markReady()
            return 0
        }
        // 'N' (0x4e) or unexpected byte — server declined SSL
        framer.markFailed(error: .posix(.EPROTO))
        return 0
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message,
                      messageLength: Int, isComplete: Bool) {
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}

/// Native TCP / STARTTLS transport over Apple's `Network.framework`.
private actor NWPGWireTransport: PGWireTransport {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private var buffer = Data()
    private var closed = false

    init(host: String, port: UInt16, scheme: VectorDBProfile.Scheme, trustedCA: Data?,
         tlsServerName: String? = nil) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw VectorDBError(WorkbenchLocalization.string("无效的 PostgreSQL 端口：\(port)。"))
        }
        let queue = DispatchQueue(label: "com.fastshell.vectordb.pgwire", qos: .userInitiated)
        self.queue = queue

        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 20
        tcp.enableKeepalive = true

        let parameters = NWParameters(tls: nil, tcp: tcp)
        if scheme.isTLS {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
            let caData = trustedCA
            let insecure = scheme == .httpsInsecure
            let expectedHost = (tlsServerName?.isEmpty == false ? tlsServerName! : host)
            let cleanSNI = expectedHost.hasPrefix("[") && expectedHost.hasSuffix("]")
                ? String(expectedHost.dropFirst().dropLast()) : expectedHost
            if IPv4Address(cleanSNI) == nil && IPv6Address(cleanSNI) == nil {
                sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, cleanSNI)
            }
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, secTrust, complete in
                if insecure {
                    complete(true)
                    return
                }
                let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
                let policy = SecPolicyCreateSSL(true, cleanSNI as CFString)
                SecTrustSetPolicies(trust, policy)
                if let caData {
                    guard let cert = SecCertificateCreateWithData(nil, caData as CFData) else {
                        complete(false)
                        return
                    }
                    SecTrustSetAnchorCertificates(trust, [cert] as CFArray)
                    SecTrustSetAnchorCertificatesOnly(trust, true)
                }
                var error: CFError?
                complete(SecTrustEvaluateWithError(trust, &error))
            }, queue)

            // Stack order in applicationProtocols is top-to-bottom: TLS sits above the SSLRequest framer.
            let sslUpgrade = NWProtocolFramer.Options(definition: PGSSLUpgradeFramer.definition)
            parameters.defaultProtocolStack.applicationProtocols.insert(sslUpgrade, at: 0)
            parameters.defaultProtocolStack.applicationProtocols.insert(tls, at: 0)
        }

        self.connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
    }

    func connect() async throws {
        let conn = connection
        let q = queue
        let timeout = Task {
            try await Task.sleep(for: .seconds(20))
            conn.cancel()
        }
        defer { timeout.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            final class Once: @unchecked Sendable {
                private let lock = NSLock()
                private var fired = false
                func run(_ body: () -> Void) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !fired else { return }
                    fired = true
                    body()
                }
            }
            let once = Once()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.run { continuation.resume() }
                case let .failed(error), let .waiting(error):
                    once.run { continuation.resume(throwing: Self.describeNetworkError(error)) }
                    conn.cancel()
                case .cancelled:
                    once.run { continuation.resume(throwing: CancellationError()) }
                default:
                    break
                }
            }
            conn.start(queue: q)
            }
        } onCancel: {
            conn.cancel()
        }
    }

    func send(_ data: Data) async throws {
        guard !closed else { throw VectorDBError(WorkbenchLocalization.string("PostgreSQL 连接已关闭。")) }
        let conn = connection
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: Self.describeNetworkError(error))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    func receive(exact count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        while buffer.count < count {
            guard !closed else { throw VectorDBError(WorkbenchLocalization.string("PostgreSQL 连接已中断。")) }
            let needed = max(4096, count - buffer.count)
            let chunk = try await receiveChunk(maxLength: min(needed, 65_536))
            if chunk.isEmpty {
                throw VectorDBError(WorkbenchLocalization.string("PostgreSQL 服务器提前关闭了连接。"))
            }
            buffer.append(chunk)
        }
        let slice = Data(buffer.prefix(count))
        buffer.removeFirst(count)
        return slice
    }

    func close() async {
        guard !closed else { return }
        closed = true
        connection.cancel()
        buffer.removeAll(keepingCapacity: false)
    }

    private func receiveChunk(maxLength: Int) async throws -> Data {
        let conn = connection
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { content, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: Self.describeNetworkError(error))
                } else if let content, !content.isEmpty {
                    continuation.resume(returning: content)
                } else if isComplete {
                    continuation.resume(returning: Data())
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    private static func describeNetworkError(_ error: NWError) -> VectorDBError {
        switch error {
        case .posix(.EPROTO):
            return VectorDBError(WorkbenchLocalization.string("PostgreSQL 服务器未启用 SSL/TLS。请切换为「明文 TCP」或在服务端开启 SSL。"))
        case .posix(.ECONNREFUSED):
            return VectorDBError(WorkbenchLocalization.string("无法连接到 PostgreSQL 服务器（连接被拒绝）。请确认主机、端口（默认 5432）与服务状态。"))
        case .posix(.ETIMEDOUT):
            return VectorDBError(WorkbenchLocalization.string("连接 PostgreSQL 超时。"))
        case .tls:
            return VectorDBError(WorkbenchLocalization.string("PostgreSQL TLS 握手或证书校验失败。如使用自签名证书，请导入 CA 或切换为忽略证书校验。"))
        case .dns:
            return VectorDBError(WorkbenchLocalization.string("无法解析 PostgreSQL 主机名。"))
        default:
            return VectorDBError(WorkbenchLocalization.string("PostgreSQL 网络错误：\(error.localizedDescription)"))
        }
    }
}
