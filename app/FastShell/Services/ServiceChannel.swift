import Foundation
import Network
import Security

enum ServiceChannelError: LocalizedError {
    case invalidEndpoint, timeout, closed, invalidWebSocket, sizeLimit, network(NWError)

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint: WorkbenchLocalization.string("连接地址或 TLS 配置无效。")
        case .timeout: WorkbenchLocalization.string("网络操作超时，连接已关闭。")
        case .closed: WorkbenchLocalization.string("对端已关闭连接。")
        case .invalidWebSocket: WorkbenchLocalization.string("Broker 未协商 MQTT WebSocket 子协议，或返回了非二进制消息。")
        case .sizeLimit: WorkbenchLocalization.string("网络消息超过本地大小限制。")
        case let .network(error): WorkbenchLocalization.string("网络连接失败：\(error.localizedDescription)")
        }
    }
}

/// One physical connection, one reader. A deadline closes the connection rather than allowing a
/// timed-out reply to be mistaken for the next operation. Protocol clients own request ordering.
final class ServiceChannel: Sendable {
    private static let maxWebSocketBytes = 2 * 1024 * 1024
    private static let trustQueue = DispatchQueue(label: "FastShell.Service.TLS", qos: .userInitiated, attributes: .concurrent)
    private let queue = DispatchQueue(label: "FastShell.Service.Network", qos: .userInitiated)
    private let connection: NWConnection?
    private let webSocket: Bool

    init(host: String, port: UInt16, transport: ServiceTransport, webSocketPath: String, caPEM: String?,
         tlsServerName: String? = nil) {
        webSocket = transport.webSocket
        let verifyHost = (tlsServerName?.isEmpty == false ? tlsServerName! : host)
        guard let portValue = NWEndpoint.Port(rawValue: port), port != 0 else { connection = nil; return }
        let endpoint: NWEndpoint
        if webSocket {
            guard let url = ServiceProfile.webSocketURL(host: host, port: port, transport: transport, path: webSocketPath) else {
                connection = nil; return
            }
            endpoint = .url(url)
        } else { endpoint = .hostPort(host: NWEndpoint.Host(host), port: portValue) }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters: NWParameters
        if transport.encrypted {
            let tls = NWProtocolTLS.Options()
            let options = tls.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
            let sni = verifyHost.hasPrefix("[") && verifyHost.hasSuffix("]")
                ? String(verifyHost.dropFirst().dropLast()) : verifyHost
            if IPv4Address(sni) == nil && IPv6Address(sni) == nil {
                sec_protocol_options_set_tls_server_name(options, sni)
            }
            if let caPEM {
                let body = caPEM.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
                guard let der = Data(base64Encoded: body), SecCertificateCreateWithData(nil, der as CFData) != nil else {
                    connection = nil; return
                }
                sec_protocol_options_set_verify_block(options, { _, value, complete in
                    guard let cert = SecCertificateCreateWithData(nil, der as CFData) else { complete(false); return }
                    let trust = sec_trust_copy_ref(value).takeRetainedValue()
                    let policy = SecPolicyCreateSSL(true, sni as CFString)
                    guard SecTrustSetPolicies(trust, policy) == errSecSuccess,
                          SecTrustSetAnchorCertificates(trust, [cert] as CFArray) == errSecSuccess,
                          SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
                          SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else { complete(false); return }
                    complete(SecTrustEvaluateWithError(trust, nil))
                }, Self.trustQueue)
            } else if tlsServerName != nil {
                sec_protocol_options_set_verify_block(options, { _, value, complete in
                    let trust = sec_trust_copy_ref(value).takeRetainedValue()
                    let policy = SecPolicyCreateSSL(true, sni as CFString)
                    guard SecTrustSetPolicies(trust, policy) == errSecSuccess else { complete(false); return }
                    complete(SecTrustEvaluateWithError(trust, nil))
                }, Self.trustQueue)
            }
            parameters = NWParameters(tls: tls, tcp: tcp)
        } else { parameters = NWParameters(tls: nil, tcp: tcp) }
        if webSocket {
            let options = NWProtocolWebSocket.Options()
            options.setSubprotocols(["mqtt"])
            options.autoReplyPing = true
            options.maximumMessageSize = Self.maxWebSocketBytes
            parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        }
        connection = NWConnection(to: endpoint, using: parameters)
    }

    deinit { connection?.cancel() }

    func connect() async throws {
        guard let connection else { throw ServiceChannelError.invalidEndpoint }
        try await perform(timeout: .seconds(8)) { (complete: ServiceCompletion<Void>) in
            connection.stateUpdateHandler = { [weak connection, webSocket] state in
                switch state {
                case .ready:
                    if webSocket {
                        let metadata = connection?.metadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                        guard metadata?.selectedSubprotocol == "mqtt" else {
                            complete.finish(.failure(ServiceChannelError.invalidWebSocket))
                            connection?.cancel()
                            return
                        }
                    }
                    complete.finish(.success(()))
                case let .failed(error):
                    complete.finish(.failure(ServiceChannelError.network(error)))
                case let .waiting(.tls(status)):
                    complete.finish(.failure(ServiceChannelError.network(.tls(status))))
                    connection?.cancel()
                case .cancelled: complete.finish(.failure(CancellationError()))
                default: break // .waiting may recover before the deadline.
                }
            }
            connection.start(queue: queue)
        }
    }

    func send(_ bytes: Data) async throws {
        guard let connection else { throw ServiceChannelError.invalidEndpoint }
        let limit = webSocket ? Self.maxWebSocketBytes : 8 * 1024 * 1024
        guard !bytes.isEmpty, bytes.count <= limit else { throw ServiceChannelError.sizeLimit }
        try await perform(timeout: .seconds(8)) { (complete: ServiceCompletion<Void>) in
            let context = webSocket ? NWConnection.ContentContext(identifier: "mqtt", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)]) : .defaultMessage
            connection.send(content: bytes, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                if let error { complete.finish(.failure(ServiceChannelError.network(error))) }
                else { complete.finish(.success(())) }
            })
        }
    }

    func receive(timeout: Duration? = .seconds(8)) async throws -> Data {
        guard let connection else { throw ServiceChannelError.invalidEndpoint }
        let deadline = timeout.map { ContinuousClock.now + $0 }
        while true {
            let remaining = deadline.map { max(.zero, ContinuousClock.now.duration(to: $0)) }
            let bytes: Data? = try await perform(timeout: remaining) { complete in
                if webSocket {
                    connection.receiveMessage { content, context, _, error in
                        if let error { complete.finish(.failure(ServiceChannelError.network(error))); return }
                        let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                        switch metadata?.opcode {
                        case .binary?:
                            guard let content, content.count <= Self.maxWebSocketBytes else {
                                complete.finish(.failure(ServiceChannelError.sizeLimit)); return
                            }
                            complete.finish(.success(content.isEmpty ? nil : content))
                        case .ping?, .pong?: complete.finish(.success(nil))
                        case .close?, nil: complete.finish(.failure(ServiceChannelError.closed))
                        default: complete.finish(.failure(ServiceChannelError.invalidWebSocket))
                        }
                    }
                } else {
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { content, _, _, error in
                        if let error { complete.finish(.failure(ServiceChannelError.network(error))) }
                        else if let content, !content.isEmpty { complete.finish(.success(content)) }
                        else { complete.finish(.failure(ServiceChannelError.closed)) }
                    }
                }
            }
            if let bytes { return bytes }
            if let deadline, ContinuousClock.now >= deadline { cancel(); throw ServiceChannelError.timeout }
        }
    }

    func cancel() { connection?.cancel() }

    private func perform<Value: Sendable>(timeout: Duration?, _ body: (ServiceCompletion<Value>) -> Void) async throws -> Value {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let completion = ServiceCompletion(continuation)
                if let timeout {
                    let components = timeout.components
                    let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
                    let timer = DispatchWorkItem { [weak completion, weak self] in
                        if completion?.finish(.failure(ServiceChannelError.timeout)) == true { self?.cancel() }
                    }
                    completion.setTimer(timer)
                    queue.asyncAfter(deadline: .now() + max(0, seconds), execute: timer)
                }
                body(completion)
            }
        } onCancel: { cancel() }
    }
}

/// Only the timer, continuation and one-shot decision are shared between dispatch callbacks.
private final class ServiceCompletion<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?
    private var timer: DispatchWorkItem?

    init(_ continuation: CheckedContinuation<Value, any Error>) { self.continuation = continuation }

    func setTimer(_ timer: DispatchWorkItem) {
        lock.withLock { self.timer = timer }
    }

    @discardableResult func finish(_ result: Result<Value, any Error>) -> Bool {
        let pending = lock.withLock {
            let pending = continuation
            continuation = nil
            timer?.cancel()
            timer = nil
            return pending
        }
        pending?.resume(with: result)
        return pending != nil
    }
}
