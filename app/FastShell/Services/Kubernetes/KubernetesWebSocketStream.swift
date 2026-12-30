import CryptoKit
import Foundation
import Network
import Security
import WorkbenchConnectors

/// Pure-Swift RFC 6455 WebSocket transport speaking Kubernetes `v4.channel.k8s.io`
/// for `/exec` and `/portforward`, supporting mTLS (`SecIdentity`), Cluster CA, Bearer Token, and SSH tunnels.
final class KubeChannelWebSocket: @unchecked Sendable {
    private static let trustQueue = DispatchQueue(label: "FastShell.K8s.WS.TLS", qos: .userInitiated, attributes: .concurrent)
    private let queue = DispatchQueue(label: "FastShell.K8s.WS.Net", qos: .userInitiated)
    private let connection: NWConnection
    private var buffer = Data()
    private var tunnelLease: SSHTunnelBroker.Lease?

    private init(connection: NWConnection, initialBuffer: Data, tunnelLease: SSHTunnelBroker.Lease?) {
        self.connection = connection
        self.buffer = initialBuffer
        self.tunnelLease = tunnelLease
    }

    deinit {
        connection.cancel()
        tunnelLease?.release()
    }

    func close() {
        connection.cancel()
        tunnelLease?.release()
        tunnelLease = nil
    }

    static func connect(
        context: KubeResolvedContext,
        sshProfileID: UUID?,
        ownerID: UUID?,
        path: String,
        queryItems: [URLQueryItem]
    ) async throws -> KubeChannelWebSocket {
        guard let serverHost = context.serverURL.host, !serverHost.isEmpty else {
            throw KubeconfigError.invalidServerURL(context.serverURL.absoluteString)
        }
        let isTLS = context.serverURL.scheme?.lowercased() == "https"
        let serverPort = UInt16(exactly: context.serverURL.port ?? (isTLS ? 443 : 80)) ?? 6443

        var connectHost = serverHost
        var connectPort = serverPort
        var lease: SSHTunnelBroker.Lease?

        if let sshID = sshProfileID {
            let acquired = try await MainActor.run {
                Task { @MainActor in
                    try await SSHTunnelBroker.shared.acquire(
                        sshProfileID: sshID,
                        remoteHost: serverHost,
                        remotePort: serverPort,
                        label: "K8s WS · \(serverHost):\(serverPort)",
                        ownerID: ownerID
                    )
                }
            }.value
            lease = acquired
            connectHost = "127.0.0.1"
            connectPort = acquired.localPort
        }

        var resolvedBearerToken = context.bearerToken
        var secIdentity: SecIdentity? = if let cert = context.clientCertPEM, let key = context.clientKeyPEM {
            KubeClientIdentityLoader.loadSecIdentity(certPEM: cert, keyPEM: key)
        } else {
            nil
        }
        if (resolvedBearerToken == nil || resolvedBearerToken?.isEmpty == true) && secIdentity == nil,
           let dyn = try await KubeExecCredentialCache.shared.credential(for: context) {
            resolvedBearerToken = dyn.token
            if let cert = dyn.clientCertificatePEM, let key = dyn.clientKeyPEM {
                secIdentity = KubeClientIdentityLoader.loadSecIdentity(certPEM: cert, keyPEM: key)
            }
        }

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params: NWParameters
        if isTLS {
            let tls = NWProtocolTLS.Options()
            let secOpts = tls.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(secOpts, .TLSv12)
            let cleanSNI = serverHost.hasPrefix("[") && serverHost.hasSuffix("]")
                ? String(serverHost.dropFirst().dropLast()) : serverHost
            if IPv4Address(cleanSNI) == nil && IPv6Address(cleanSNI) == nil {
                sec_protocol_options_set_tls_server_name(secOpts, cleanSNI)
            }
            if let secIdentity, let wrapped = sec_identity_create(secIdentity) {
                sec_protocol_options_set_local_identity(secOpts, wrapped)
            }
            if context.insecureSkipTLSVerify {
                sec_protocol_options_set_verify_block(secOpts, { _, _, complete in
                    complete(true)
                }, Self.trustQueue)
            } else if let caPEM = context.caPEM,
                      let ders = try? HTTPTransport.decodeCAPEMToDERCertificates(caPEM),
                      !ders.isEmpty {
                sec_protocol_options_set_verify_block(secOpts, { _, trustRef, complete in
                    let certs = ders.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
                    guard certs.count == ders.count else { complete(false); return }
                    let trust = sec_trust_copy_ref(trustRef).takeRetainedValue()
                    let policy = SecPolicyCreateSSL(true, cleanSNI as CFString)
                    guard SecTrustSetPolicies(trust, policy) == errSecSuccess,
                          SecTrustSetAnchorCertificates(trust, certs as CFArray) == errSecSuccess,
                          SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { complete(false); return }
                    complete(SecTrustEvaluateWithError(trust, nil))
                }, Self.trustQueue)
            } else if lease != nil {
                sec_protocol_options_set_verify_block(secOpts, { _, trustRef, complete in
                    let trust = sec_trust_copy_ref(trustRef).takeRetainedValue()
                    let policy = SecPolicyCreateSSL(true, cleanSNI as CFString)
                    guard SecTrustSetPolicies(trust, policy) == errSecSuccess else { complete(false); return }
                    complete(SecTrustEvaluateWithError(trust, nil))
                }, Self.trustQueue)
            }
            params = NWParameters(tls: tls, tcp: tcp)
        } else {
            params = NWParameters(tls: nil, tcp: tcp)
        }

        guard let nwPort = NWEndpoint.Port(rawValue: connectPort) else {
            lease?.release()
            throw KubeconfigError.invalidServerURL("\(connectHost):\(connectPort)")
        }
        let conn = NWConnection(host: NWEndpoint.Host(connectHost), port: nwPort, using: params)
        let wsQueue = DispatchQueue(label: "FastShell.K8s.WS.Start", qos: .userInitiated)

        do {
            try await waitReady(conn, queue: wsQueue)
            var urlComps = URLComponents()
            let basePath = context.serverURL.path == "/" ? "" : context.serverURL.path
            urlComps.path = basePath + path
            urlComps.queryItems = queryItems
            let requestTarget = (urlComps.percentEncodedPath.isEmpty ? "/" : urlComps.percentEncodedPath)
                + (urlComps.percentEncodedQuery.map { "?\($0)" } ?? "")

            var nonce = [UInt8](repeating: 0, count: 16)
            _ = SecRandomCopyBytes(kSecRandomDefault, nonce.count, &nonce)
            let wsKey = Data(nonce).base64EncodedString()

            var lines = [
                "GET \(requestTarget) HTTP/1.1",
                "Host: \(serverHost):\(serverPort)",
                "Upgrade: websocket",
                "Connection: Upgrade",
                "Sec-WebSocket-Version: 13",
                "Sec-WebSocket-Key: \(wsKey)",
                "Sec-WebSocket-Protocol: v4.channel.k8s.io, channel.k8s.io"
            ]
            if let token = resolvedBearerToken, !token.isEmpty {
                lines.append("Authorization: Bearer \(token)")
            }
            let upgradeReq = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
            try await sendRaw(conn, data: upgradeReq)

            var headerBuf = Data()
            let crlfcrlf = Data([13, 10, 13, 10])
            while headerBuf.range(of: crlfcrlf) == nil {
                let chunk = try await recvRaw(conn)
                guard !chunk.isEmpty, headerBuf.count + chunk.count <= 65_536 else {
                    throw APIProblem(localized: "Kubernetes WebSocket 握手响应无效。")
                }
                headerBuf.append(chunk)
            }
            let endRange = headerBuf.range(of: crlfcrlf)!
            let headerText = String(decoding: headerBuf[..<endRange.lowerBound], as: UTF8.self)
            guard headerText.hasPrefix("HTTP/1.1 101") else {
                let firstLine = headerText.components(separatedBy: "\r\n").first ?? headerText
                throw APIProblem("K8s WebSocket Upgrade 失败: \(firstLine)")
            }
            let leftover = Data(headerBuf[endRange.upperBound...])
            return KubeChannelWebSocket(connection: conn, initialBuffer: leftover, tunnelLease: lease)
        } catch {
            conn.cancel()
            lease?.release()
            throw error
        }
    }

    /// Sends a masked client binary WebSocket frame on K8s multiplexed channel (`0` stdin/data, `4` resize).
    func sendChannelData(channel: UInt8, payload: Data) async throws {
        var body = Data([channel])
        body.append(payload)
        try await sendWebSocketFrame(opcode: 0x02, payload: body)
    }

    func sendCloseFrame() async {
        try? await sendWebSocketFrame(opcode: 0x08, payload: Data())
        close()
    }

    /// Receives next `(channel, payload)` K8s binary message, replying automatically to Ping frames
    /// and returning `nil` on clean WebSocket Close / EOF.
    func receiveChannelMessage() async throws -> (channel: UInt8, data: Data)? {
        while true {
            guard let frame = try await nextFrame() else { return nil }
            switch frame.opcode {
            case 0x01, 0x02: // Text or Binary
                guard let first = frame.payload.first else { continue }
                return (first, Data(frame.payload.dropFirst()))
            case 0x08: // Close
                return nil
            case 0x09: // Ping -> send Pong
                try? await sendWebSocketFrame(opcode: 0x0A, payload: frame.payload)
            default:
                continue
            }
        }
    }

    // MARK: - RFC 6455 Framing

    private func sendWebSocketFrame(opcode: UInt8, payload: Data) async throws {
        var frame = Data()
        frame.append(0x80 | (opcode & 0x0F))
        let len = payload.count
        if len < 126 {
            frame.append(0x80 | UInt8(len))
        } else if len <= 65_535 {
            frame.append(0x80 | 126)
            frame.append(UInt8((len >> 8) & 0xFF))
            frame.append(UInt8(len & 0xFF))
        } else {
            frame.append(0x80 | 127)
            let u = UInt64(len)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((u >> shift) & 0xFF))
            }
        }
        var mask = [UInt8](repeating: 0, count: 4)
        _ = SecRandomCopyBytes(kSecRandomDefault, 4, &mask)
        frame.append(contentsOf: mask)
        var masked = [UInt8](repeating: 0, count: len)
        payload.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for i in 0..<len {
                masked[i] = raw[i] ^ mask[i & 3]
            }
        }
        frame.append(contentsOf: masked)
        try await Self.sendRaw(connection, data: frame)
    }

    private func nextFrame() async throws -> (opcode: UInt8, payload: Data)? {
        while true {
            if let parsed = try tryParseBufferedFrame() {
                return parsed
            }
            let chunk: Data
            do {
                chunk = try await Self.recvRaw(connection)
            } catch {
                return nil
            }
            if chunk.isEmpty { return nil }
            buffer.append(chunk)
            if buffer.count > 16 * 1024 * 1024 {
                throw APIProblem(localized: "Kubernetes WebSocket 帧超出 16 MiB 限制。")
            }
        }
    }

    private func tryParseBufferedFrame() throws -> (opcode: UInt8, payload: Data)? {
        guard buffer.count >= 2 else { return nil }
        let b0 = buffer[buffer.startIndex]
        let b1 = buffer[buffer.startIndex + 1]
        let opcode = b0 & 0x0F
        let isMasked = (b1 & 0x80) != 0
        var payloadLen = Int(b1 & 0x7F)
        var offset = 2

        if payloadLen == 126 {
            guard buffer.count >= 4 else { return nil }
            payloadLen = (Int(buffer[buffer.startIndex + 2]) << 8) | Int(buffer[buffer.startIndex + 3])
            offset = 4
        } else if payloadLen == 127 {
            guard buffer.count >= 10 else { return nil }
            var u: UInt64 = 0
            for k in 0..<8 {
                u = (u << 8) | UInt64(buffer[buffer.startIndex + 2 + k])
            }
            guard u <= 16 * 1024 * 1024 else { throw APIProblem(localized: "WebSocket 帧过大。") }
            payloadLen = Int(u)
            offset = 10
        }

        let maskLen = isMasked ? 4 : 0
        let totalNeeded = offset + maskLen + payloadLen
        guard buffer.count >= totalNeeded else { return nil }

        var payload = Data(buffer[(buffer.startIndex + offset + maskLen)..<(buffer.startIndex + totalNeeded)])
        if isMasked {
            let maskBytes = Array(buffer[(buffer.startIndex + offset)..<(buffer.startIndex + offset + 4)])
            for i in 0..<payload.count {
                payload[i] ^= maskBytes[i & 3]
            }
        }
        buffer.removeFirst(totalNeeded)
        return (opcode, payload)
    }

    private static func waitReady(_ conn: NWConnection, queue: DispatchQueue) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let box = OneShotBox(cont)
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: box.resume(.success(()))
                case let .failed(err): box.resume(.failure(err))
                case .cancelled: box.resume(.failure(CancellationError()))
                default: break
                }
            }
            conn.start(queue: queue)
        }
    }

    private static func sendRaw(_ conn: NWConnection, data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) }
                else { cont.resume(returning: ()) }
            })
        }
    }

    private static func recvRaw(_ conn: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { content, _, isComplete, err in
                if let err { cont.resume(throwing: err) }
                else if let content, !content.isEmpty { cont.resume(returning: content) }
                else if isComplete { cont.resume(returning: Data()) }
                else { cont.resume(returning: Data()) }
            }
        }
    }
}

private final class OneShotBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<T, Error>?
    init(_ cont: CheckedContinuation<T, Error>) { self.cont = cont }
    func resume(_ result: Result<T, Error>) {
        let c = lock.withLock {
            let cur = cont
            cont = nil
            return cur
        }
        c?.resume(with: result)
    }
}

extension KubernetesClient {
    struct ExecOutput: Equatable, Sendable {
        let stdout: String
        let stderr: String
        let statusSummary: String
    }

    func execCommand(
        namespace: String,
        pod: String,
        container: String?,
        commandTokens: [String]
    ) async throws -> ExecOutput {
        guard !commandTokens.isEmpty else {
            throw APIProblem(localized: "请输入要在容器内执行的命令。")
        }
        var query: [URLQueryItem] = [
            URLQueryItem(name: "stdin", value: "false"),
            URLQueryItem(name: "stdout", value: "true"),
            URLQueryItem(name: "stderr", value: "true"),
            URLQueryItem(name: "tty", value: "false")
        ]
        if let container, !container.isEmpty {
            query.append(URLQueryItem(name: "container", value: container))
        }
        for tok in commandTokens {
            query.append(URLQueryItem(name: "command", value: tok))
        }

        let nsEnc = namespace.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? namespace
        let podEnc = pod.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? pod
        let ws = try await KubeChannelWebSocket.connect(
            context: context,
            sshProfileID: sshProfileID,
            ownerID: ownerID,
            path: "/api/v1/namespaces/\(nsEnc)/pods/\(podEnc)/exec",
            queryItems: query
        )
        defer { ws.close() }

        var stdoutData = Data()
        var stderrData = Data()
        var statusJSON = ""

        while let (ch, chunk) = try await ws.receiveChannelMessage() {
            switch ch {
            case 1:
                if stdoutData.count < 512 * 1024 { stdoutData.append(chunk) }
            case 2:
                if stderrData.count < 256 * 1024 { stderrData.append(chunk) }
            case 3:
                statusJSON = String(decoding: chunk, as: UTF8.self)
            default:
                break
            }
        }

        var statusSummary = "Exit 0"
        if !statusJSON.isEmpty,
           let obj = (try? JSONSerialization.jsonObject(with: Data(statusJSON.utf8))) as? [String: Any] {
            if let st = obj["status"] as? String, st != "Success" {
                let msg = (obj["message"] as? String) ?? st
                statusSummary = msg
            }
        }
        return ExecOutput(
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self),
            statusSummary: statusSummary
        )
    }
}
