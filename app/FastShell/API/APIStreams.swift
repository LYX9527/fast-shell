import AppKit
import Foundation
import Network
import Security
import SwiftUI
import WorkbenchConnectors

enum APIStreamKind: CaseIterable, Sendable {
    case webSocket, sse

    var title: LocalizedStringResource { self == .webSocket ? "WebSocket" : "SSE" }
    var placeholder: String { self == .webSocket ? "wss://host/path" : "https://host/events" }

    func allows(_ scheme: String) -> Bool {
        self == .webSocket ? scheme == "ws" || scheme == "wss" : scheme == "http" || scheme == "https"
    }
}

enum APIStreamLimit {
    static let urlBytes = 8 * 1024
    static let messageBytes = 64 * 1024
    static let sseEventBytes = 256 * 1024
    static let sseRequestBodyBytes = 512 * 1024
    static let metadataBytes = 4 * 1024
    static let historyBytes = 512 * 1024
    static let historyCount = 200
}

enum APIStreamFailure: Error {
    case invalidURL, wrongScheme(APIStreamKind), userInfo, redirect, httpStatus(Int)
    case unexpectedResponse, wrongContentType, messageLimit, eventLimit, unsupportedMessage

    var message: LocalizedStringResource {
        switch self {
        case .invalidURL: "请输入含主机名的完整地址，不要包含片段（#）。"
        case let .wrongScheme(kind): kind == .webSocket ? "WebSocket 地址须以 ws:// 或 wss:// 开头。"
                                                        : "SSE 地址须以 http:// 或 https:// 开头。"
        case .userInfo: "地址不能包含用户名或密码。"
        case .redirect: "不跟随重定向。请输入最终地址。"
        case let .httpStatus(code): "服务器返回 HTTP \(code)。请检查流地址。"
        case .unexpectedResponse: "服务器未返回有效的 HTTP 响应。"
        case .wrongContentType: "服务器未返回 text/event-stream。请检查 SSE 地址。"
        case .messageLimit: "WebSocket 消息超过 64 KiB，连接已结束。"
        case .eventLimit: "SSE 行、事件数据或元数据超过大小限制，连接已结束。"
        case .unsupportedMessage: "收到不支持的 WebSocket 消息类型。"
        }
    }

    static func safeMessage(for error: any Error) -> LocalizedStringResource {
        if let failure = error as? Self { return failure.message }
        // Foundation descriptions and userInfo may include the full URL, headers or peer-supplied text.
        switch (error as? URLError)?.code {
        case .timedOut: return "连接超时。请检查服务器是否仍在发送数据。"
        case .cannotFindHost, .dnsLookupFailed: return "找不到主机。请检查地址和 DNS。"
        case .cannotConnectToHost: return "无法连接到主机。请检查地址、端口和服务状态。"
        case .notConnectedToInternet, .networkConnectionLost: return "网络连接不可用或已中断。"
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
             .clientCertificateRequired:
            return "TLS 验证或握手失败。请检查服务器证书和 TLS 配置。"
        case .appTransportSecurityRequiresSecureConnection:
            return "系统安全策略阻止了明文连接。请使用 WSS 或 HTTPS。"
        case .httpTooManyRedirects: return Self.redirect.message
        default: return "流连接失败。请检查地址、协议和服务状态。"
        }
    }
}

private enum APIStreamEndpoint {
    static func parse(_ raw: String, as kind: APIStreamKind) throws -> URL {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let unsafeCharacters = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard raw.utf8.count <= APIStreamLimit.urlBytes,
              input.rangeOfCharacter(from: unsafeCharacters) == nil,
              var parts = URLComponents(string: input, encodingInvalidCharacters: false),
              let scheme = parts.scheme?.lowercased() else { throw APIStreamFailure.invalidURL }
        guard kind.allows(scheme) else { throw APIStreamFailure.wrongScheme(kind) }
        guard parts.percentEncodedUser == nil, parts.percentEncodedPassword == nil else {
            throw APIStreamFailure.userInfo
        }
        guard let host = parts.host, !host.isEmpty,
              host.rangeOfCharacter(from: unsafeCharacters.union(CharacterSet(charactersIn: "@/?#\\"))) == nil,
              parts.fragment == nil else { throw APIStreamFailure.invalidURL }
        if parts.rangeOfPort != nil, !(1...65_535).contains(parts.port ?? 0) { throw APIStreamFailure.invalidURL }
        parts.scheme = scheme
        guard let url = parts.url else { throw APIStreamFailure.invalidURL }
        return url
    }
}

struct APIStreamEntry: Identifiable {
    enum Kind { case received, sent, event }

    let id = UUID()
    let time = Date()
    let kind: Kind
    let text: String
    var eventName = ""
    var eventID = ""
    var binaryByteCount: Int?

    var byteCount: Int { text.utf8.count + eventName.utf8.count + eventID.utf8.count + (binaryByteCount == nil ? 0 : MemoryLayout<Int>.size) }
    func title(locale: Locale) -> String {
        switch kind {
        case .received: WorkbenchLocalization.string("接收", locale: locale)
        case .sent: WorkbenchLocalization.string("已发送", locale: locale)
        case .event: eventName
        }
    }
}

@MainActor @Observable
final class APIStreamsModel {
    enum Phase: Equatable {
        case idle, connecting, connected, ended, failed(LocalizedStringResource)

        var active: Bool { self == .connecting || self == .connected }
        var title: LocalizedStringResource {
            switch self {
            case .idle: "未连接"
            case .connecting: "连接中"
            case .connected: "已连接"
            case .ended: "流已结束"
            case .failed: "连接失败"
            }
        }
    }

    private(set) var kind: APIStreamKind = .webSocket
    private(set) var address = ""
    var sseMethod = "GET"
    var sseBody = ""
    private(set) var draft = ""
    private(set) var phase = Phase.idle
    private(set) var inputError: LocalizedStringResource?
    private(set) var rawErrorText: String?
    private(set) var entries: [APIStreamEntry] = []
    private(set) var sending = false

    // SSE LLM Aggregation & Telemetry
    private(set) var aggregatedContent = ""
    private(set) var aggregatedReasoning = ""
    private(set) var aggregatedToolCalls = ""
    private(set) var detectedLLMFormat: String?
    private(set) var ttftMs: Double?
    private(set) var firstEventMs: Double?
    private(set) var totalEventsReceived = 0
    private(set) var tokenChunkCount = 0
    private(set) var latestElapsedSec: Double = 0
    @ObservationIgnored private var connectStartUptime: TimeInterval?

    @ObservationIgnored private var inactiveAddress = ""
    @ObservationIgnored private var historyBytes = 0
    @ObservationIgnored private var attemptID: UUID?
    @ObservationIgnored private var session: URLSession?
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var nwWebSocket: NWConnection?
    @ObservationIgnored private var tunnelLease: SSHTunnelBroker.Lease?
    @ObservationIgnored private var k8sTunnelLease: K8sTunnelBroker.Lease?
    @ObservationIgnored private var reader: Task<Void, Never>?
    @ObservationIgnored private var writer: Task<Void, Never>?
    var inheritContext = true

    deinit {
        reader?.cancel()
        writer?.cancel()
        nwWebSocket?.cancel()
        session?.invalidateAndCancel()
        tunnelLease?.release()
        k8sTunnelLease?.release()
    }

    var canSend: Bool { kind == .webSocket && phase == .connected && !sending && !draft.isEmpty }
    var hasAggregatedLLMOutput: Bool {
        !aggregatedContent.isEmpty || !aggregatedReasoning.isEmpty || !aggregatedToolCalls.isEmpty
    }
    var eventsPerSecond: Double {
        guard totalEventsReceived > 0, latestElapsedSec > 0.02 else { return 0 }
        return Double(totalEventsReceived) / latestElapsedSec
    }
    var tokenChunksPerSecond: Double {
        guard tokenChunkCount > 0, latestElapsedSec > 0.02 else { return 0 }
        return Double(tokenChunkCount) / latestElapsedSec
    }

    func importFromHTTPRequest(_ req: APIRequest) {
        guard !phase.active else { return }
        if !req.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            setAddress(req.url.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let upper = req.method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if ["GET", "POST", "PUT", "PATCH", "DELETE"].contains(upper) {
            sseMethod = upper
        }
        if !req.body.isEmpty && req.body.utf8.count <= APIStreamLimit.sseRequestBodyBytes {
            sseBody = req.body
            if sseMethod == "GET" { sseMethod = "POST" }
        }
    }

    func applyLLMPreset(_ preset: String) {
        guard !phase.active else { return }
        sseMethod = "POST"
        switch preset {
        case "openai":
            if address.isEmpty { address = "https://api.openai.com/v1/chat/completions" }
            sseBody = """
            {
              "model": "gpt-4o-mini",
              "stream": true,
              "messages": [
                { "role": "user", "content": "你好，请简要介绍 HTTP SSE 流式协议。" }
              ]
            }
            """
        case "deepseek":
            if address.isEmpty { address = "https://api.deepseek.com/chat/completions" }
            sseBody = """
            {
              "model": "deepseek-reasoner",
              "stream": true,
              "messages": [
                { "role": "user", "content": "推导 TCP 拥塞控制慢启动阈值变化过程。" }
              ]
            }
            """
        case "anthropic":
            if address.isEmpty { address = "https://api.anthropic.com/v1/messages" }
            sseBody = """
            {
              "model": "claude-sonnet-4-20250514",
              "max_tokens": 1024,
              "stream": true,
              "messages": [
                { "role": "user", "content": "Explain Kubernetes ExecCredential caching." }
              ]
            }
            """
        default:
            break
        }
    }

    func select(_ kind: APIStreamKind) {
        guard !phase.active, self.kind != kind else { return }
        self.kind = kind
        (address, inactiveAddress) = (inactiveAddress, address)
        phase = .idle
        inputError = nil
        draft = ""
        clearHistory()
    }

    func setAddress(_ value: String) {
        guard !phase.active else { return }
        guard value.utf8.count <= APIStreamLimit.urlBytes else {
            inputError = "地址不能超过 8 KiB；未接受这次输入。"
            return
        }
        address = value
        phase = .idle
        inputError = nil
    }

    func setDraft(_ value: String) {
        guard !sending else { return }
        guard value.utf8.count <= APIStreamLimit.messageBytes else {
            inputError = "文本消息不能超过 64 KiB；未接受这次输入。"
            return
        }
        draft = value
        inputError = nil
    }

    func connect(apiSession: APISession? = nil, library: APILibrary? = nil) {
        guard !phase.active else { return }
        inputError = nil
        rawErrorText = nil
        clearHistory()
        connectStartUptime = ProcessInfo.processInfo.systemUptime
        phase = .connecting
        let id = UUID()
        attemptID = id

        let reqSnapshot = inheritContext ? apiSession?.request : nil
        let envSnapshot = inheritContext ? (apiSession?.environmentID.flatMap { library?.environment($0) }) : nil
        let inheritedAuth = inheritContext ? (reqSnapshot.flatMap { library?.request($0.id)?.1 } ?? APIAuth()) : APIAuth()
        let rawAddress = address
        let chosenSSEMethod = sseMethod.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let rawSSEBody = sseBody

        reader = Task { @MainActor [weak self] in
            guard let self, self.attemptID == id else { return }
            do {
                let envVars = try envSnapshot?.resolved() ?? [:]
                let expandedAddress = try APITransport.expandTemplate(rawAddress, environment: envVars, limit: APIStreamLimit.urlBytes)
                var url = try APIStreamEndpoint.parse(expandedAddress, as: self.kind)

                var extraHeaders: [(String, String)] = []
                if let req = reqSnapshot {
                    for h in req.headers where h.enabled && !h.isEmpty && h.suppressesHeader != true {
                        let k = try APITransport.expandTemplate(h.key.trimmingCharacters(in: .whitespaces), environment: envVars, limit: 4096)
                        let v = try APITransport.expandTemplate(h.value, environment: envVars, limit: 8192)
                        if APITransport.isToken(k), APITransport.isHeaderValue(v), !APITransport.isManagedHeader(k) {
                            extraHeaders.append((k, v))
                        }
                    }
                    var auth = req.auth
                    if auth.kind == .inherit { auth = inheritedAuth.kind == .inherit ? APIAuth() : inheritedAuth }
                    if [.basic, .bearer, .apiKey].contains(auth.kind),
                       let secret = try auth.secretID.flatMap(APISecrets.read), !secret.isEmpty {
                        switch auth.kind {
                        case .basic:
                            let u = try APITransport.expandTemplate(auth.username, environment: envVars, limit: 1024)
                            let token = Data("\(u):\(secret)".utf8).base64EncodedString()
                            if !extraHeaders.contains(where: { $0.0.caseInsensitiveCompare("Authorization") == .orderedSame }) {
                                extraHeaders.append(("Authorization", "Basic \(token)"))
                            }
                        case .bearer:
                            if !extraHeaders.contains(where: { $0.0.caseInsensitiveCompare("Authorization") == .orderedSame }) {
                                extraHeaders.append(("Authorization", "Bearer \(secret)"))
                            }
                        case .apiKey:
                            let keyName = try APITransport.expandTemplate(auth.key, environment: envVars, limit: 1024)
                            if !keyName.isEmpty {
                                if auth.inQuery, var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                                    var items = comps.queryItems ?? []
                                    items.append(URLQueryItem(name: keyName, value: secret))
                                    comps.queryItems = items
                                    if let updated = comps.url { url = updated }
                                } else if !extraHeaders.contains(where: { $0.0.caseInsensitiveCompare(keyName) == .orderedSame }) {
                                    extraHeaders.append((keyName, secret))
                                }
                            }
                        default: break
                        }
                    }
                }

                let insecure = reqSnapshot?.insecureSkipTLSVerify ?? false
                var customCADERs: [Data]?
                if let pem = reqSnapshot?.customCAPEM?.trimmingCharacters(in: .whitespacesAndNewlines), !pem.isEmpty {
                    customCADERs = try HTTPTransport.decodeCAPEMToDERCertificates(pem)
                }

                let sshID = reqSnapshot?.sshProfileID ?? envSnapshot?.sshProfileID
                var localTunnelPort: UInt16?
                if let sshID, let targetHost = url.host, !targetHost.isEmpty {
                    let isSecure = url.scheme == "wss" || url.scheme == "https"
                    let remotePort = UInt16(exactly: url.port ?? (isSecure ? 443 : 80)) ?? (isSecure ? 443 : 80)
                    let lease = try await SSHTunnelBroker.shared.acquire(
                        sshProfileID: sshID,
                        remoteHost: targetHost,
                        remotePort: remotePort,
                        label: "Stream · \(targetHost):\(remotePort)"
                    )
                    guard self.attemptID == id, !Task.isCancelled else { lease.release(); return }
                    self.tunnelLease = lease
                    localTunnelPort = lease.localPort
                } else if let k8sTarget = reqSnapshot?.k8sTunnel,
                          !k8sTarget.targetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          let store = APICrossStackContextRegistry.workspace?.store {
                    let k8sLease = try await K8sTunnelBroker.shared.acquire(target: k8sTarget, using: store)
                    guard self.attemptID == id, !Task.isCancelled else { k8sLease.release(); return }
                    self.k8sTunnelLease = k8sLease
                    localTunnelPort = k8sLease.localPort
                }

                switch self.kind {
                case .webSocket:
                    if let localTunnelPort {
                        self.startTunneledWebSocket(id: id, originalURL: url, localPort: localTunnelPort,
                                                    headers: extraHeaders, insecure: insecure, customCADERs: customCADERs)
                    } else {
                        self.startURLSessionWebSocket(id: id, url: url, headers: extraHeaders,
                                                      insecure: insecure, customCADERs: customCADERs)
                    }
                case .sse:
                    var preparedBody: Data?
                    if !["GET", "HEAD"].contains(chosenSSEMethod) {
                        let sourceBody: String
                        if !rawSSEBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            sourceBody = rawSSEBody
                        } else if let inheritedBody = reqSnapshot?.body,
                                  reqSnapshot?.bodyKind == .json || reqSnapshot?.bodyKind == .text,
                                  !inheritedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            sourceBody = inheritedBody
                        } else {
                            sourceBody = ""
                        }
                        if !sourceBody.isEmpty {
                            let expandedBody = self.inheritContext
                                ? try APITransport.expandTemplate(sourceBody, environment: envVars, limit: APIStreamLimit.sseRequestBodyBytes)
                                : sourceBody
                            guard expandedBody.utf8.count <= APIStreamLimit.sseRequestBodyBytes else {
                                throw APIProblem(localized: "SSE 请求体超过 512 KiB 限制。")
                            }
                            preparedBody = Data(expandedBody.utf8)
                        }
                    }
                    self.startSSE(id: id, method: chosenSSEMethod.isEmpty ? "GET" : chosenSSEMethod,
                                  url: url, headers: extraHeaders, body: preparedBody,
                                  localTunnelPort: localTunnelPort,
                                  insecure: insecure, customCADERs: customCADERs)
                }
            } catch {
                self.finish(id, as: .failed((error as? APIProblem)?.resource ?? APIStreamFailure.safeMessage(for: error)))
            }
        }
    }

    private func startURLSessionWebSocket(id: UUID, url: URL, headers: [(String, String)],
                                          insecure: Bool, customCADERs: [Data]?) {
        let delegate = APIStreamDelegate(insecureSkipTLSVerify: insecure, customCADERs: customCADERs) { [weak self] in
            Task { @MainActor [weak self] in self?.opened(id) }
        }
        let session = URLSession(configuration: APIStreamDelegate.configuration(), delegate: delegate, delegateQueue: nil)
        self.session = session
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpShouldHandleCookies = false
        for (k, v) in headers { request.addValue(v, forHTTPHeaderField: k) }
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = APIStreamLimit.messageBytes
        self.socket = socket
        socket.resume()
        reader = Task.detached { [weak self] in
            do {
                while !Task.isCancelled {
                    let entry: APIStreamEntry
                    switch try await socket.receive() {
                    case let .string(text):
                        guard text.utf8.count <= APIStreamLimit.messageBytes else { throw APIStreamFailure.messageLimit }
                        entry = APIStreamEntry(kind: .received, text: text)
                    case let .data(bytes):
                        guard bytes.count <= APIStreamLimit.messageBytes else { throw APIStreamFailure.messageLimit }
                        entry = APIStreamEntry(kind: .received, text: "", binaryByteCount: bytes.count)
                    @unknown default:
                        throw APIStreamFailure.unsupportedMessage
                    }
                    await self?.received(entry, id: id)
                }
            } catch {
                let result: Phase
                if let response = socket.response as? HTTPURLResponse, (300...399).contains(response.statusCode) {
                    result = .failed(APIStreamFailure.redirect.message)
                } else if socket.closeCode == .normalClosure || socket.closeCode == .goingAway {
                    result = .ended
                } else if socket.closeCode == .messageTooBig || (error as? URLError)?.code == .dataLengthExceedsMaximum {
                    result = .failed(APIStreamFailure.messageLimit.message)
                } else {
                    result = .failed(APIStreamFailure.safeMessage(for: error))
                }
                await self?.finish(id, as: result)
            }
        }
    }

    private func startTunneledWebSocket(id: UUID, originalURL: URL, localPort: UInt16,
                                        headers: [(String, String)], insecure: Bool, customCADERs: [Data]?) {
        let isSecure = originalURL.scheme?.lowercased() == "wss"
        let host = originalURL.host ?? "127.0.0.1"
        let defaultPort = isSecure ? 443 : 80
        let hostHeader = if let p = originalURL.port, p != defaultPort { "\(host):\(p)" } else { host }
        var pathAndQuery = originalURL.path.isEmpty ? "/" : originalURL.path
        if let q = originalURL.query, !q.isEmpty { pathAndQuery += "?" + q }
        let wsScheme = isSecure ? "wss" : "ws"
        guard let localWSURL = URL(string: "\(wsScheme)://127.0.0.1:\(localPort)\(pathAndQuery)") else {
            finish(id, as: .failed(APIStreamFailure.invalidURL.message))
            return
        }

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let queue = DispatchQueue(label: "com.fastshell.api.ws-tunnel", qos: .userInitiated)
        let params: NWParameters
        if isSecure {
            let tls = NWProtocolTLS.Options()
            let sec = tls.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
            let sni = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
            if IPv4Address(sni) == nil && IPv6Address(sni) == nil {
                sec_protocol_options_set_tls_server_name(sec, sni)
            }
            sec_protocol_options_set_verify_block(sec, { _, peer, complete in
                if insecure { complete(true); return }
                let trust = sec_trust_copy_ref(peer).takeRetainedValue()
                let policy = SecPolicyCreateSSL(true, sni as CFString)
                guard SecTrustSetPolicies(trust, policy) == errSecSuccess else { complete(false); return }
                if let customCADERs, !customCADERs.isEmpty {
                    let certs = customCADERs.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
                    guard certs.count == customCADERs.count,
                          SecTrustSetAnchorCertificates(trust, certs as CFArray) == errSecSuccess,
                          SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { complete(false); return }
                }
                complete(SecTrustEvaluateWithError(trust, nil))
            }, queue)
            params = NWParameters(tls: tls, tcp: tcp)
        } else {
            params = NWParameters(tls: nil, tcp: tcp)
        }

        let wsOpts = NWProtocolWebSocket.Options(.version13)
        wsOpts.autoReplyPing = true
        wsOpts.maximumMessageSize = APIStreamLimit.messageBytes
        var allHeaders = headers
        if !allHeaders.contains(where: { $0.0.caseInsensitiveCompare("Host") == .orderedSame }) {
            allHeaders.insert(("Host", hostHeader), at: 0)
        }
        wsOpts.setAdditionalHeaders(allHeaders)
        params.defaultProtocolStack.applicationProtocols.insert(wsOpts, at: 0)

        let conn = NWConnection(to: .url(localWSURL), using: params)
        self.nwWebSocket = conn
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                Task { @MainActor [weak self] in
                    self?.opened(id)
                    self?.pumpNWWebSocket(conn, id: id)
                }
            case .failed:
                Task { @MainActor [weak self] in
                    self?.finish(id, as: .failed(APIStreamFailure.safeMessage(for: URLError(.cannotConnectToHost))))
                }
            case .waiting(.tls):
                conn.cancel()
                Task { @MainActor [weak self] in
                    self?.finish(id, as: .failed(APIStreamFailure.safeMessage(for: URLError(.serverCertificateUntrusted))))
                }
            default: break
            }
        }
        conn.start(queue: queue)
    }

    private func pumpNWWebSocket(_ conn: NWConnection, id: UUID) {
        conn.receiveMessage { [weak self] data, context, _, error in
            if error != nil {
                Task { @MainActor [weak self] in self?.finish(id, as: .ended) }
                return
            }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            switch meta?.opcode {
            case .text?:
                let str = String(decoding: data ?? Data(), as: UTF8.self)
                Task { @MainActor [weak self] in
                    guard let self, self.attemptID == id else { return }
                    self.received(APIStreamEntry(kind: .received, text: str), id: id)
                    self.pumpNWWebSocket(conn, id: id)
                }
            case .binary?:
                let count = data?.count ?? 0
                Task { @MainActor [weak self] in
                    guard let self, self.attemptID == id else { return }
                    self.received(APIStreamEntry(kind: .received, text: "", binaryByteCount: count), id: id)
                    self.pumpNWWebSocket(conn, id: id)
                }
            case .close?:
                Task { @MainActor [weak self] in self?.finish(id, as: .ended) }
            default:
                Task { @MainActor [weak self] in
                    guard let self, self.attemptID == id else { return }
                    self.pumpNWWebSocket(conn, id: id)
                }
            }
        }
    }

    private func startSSE(id: UUID, method: String, url: URL, headers: [(String, String)], body: Data?,
                          localTunnelPort: UInt16?, insecure: Bool, customCADERs: [Data]?) {
        let delegate = APIStreamDelegate(insecureSkipTLSVerify: insecure, customCADERs: customCADERs) { [weak self] in
            Task { @MainActor [weak self] in self?.opened(id) }
        }
        let session = URLSession(configuration: APIStreamDelegate.configuration(tunnelLocalPort: localTunnelPort),
                                 delegate: delegate, delegateQueue: nil)
        self.session = session
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 180)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        var hasContentType = false
        var hasAccept = false
        for (k, v) in headers {
            if k.caseInsensitiveCompare("Content-Type") == .orderedSame { hasContentType = true }
            if k.caseInsensitiveCompare("Accept") == .orderedSame { hasAccept = true }
            request.addValue(v, forHTTPHeaderField: k)
        }
        if let body {
            request.httpBody = body
            if !hasContentType {
                let trimmed = String(decoding: body.prefix(64), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let inferred = (trimmed.hasPrefix("{") || trimmed.hasPrefix("[")) ? "application/json" : "text/plain; charset=utf-8"
                request.setValue(inferred, forHTTPHeaderField: "Content-Type")
            }
        }
        if !hasAccept {
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if let localTunnelPort {
            request = HTTPTunnelSessionBuilder.decorate(
                request,
                tunnelLocalPort: localTunnelPort,
                insecureSkipTLSVerify: insecure,
                customCADERs: customCADERs
            )
        }
        reader = Task.detached { [weak self, request] in
            do {
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse else { throw APIStreamFailure.unexpectedResponse }
                guard !(300...399).contains(http.statusCode) else { throw APIStreamFailure.redirect }
                guard (200...299).contains(http.statusCode) else {
                    var errBuf = Data()
                    for try await b in bytes {
                        errBuf.append(b)
                        if errBuf.count >= 1024 { break }
                    }
                    let errDetail = String(decoding: errBuf, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !errDetail.isEmpty {
                        await MainActor.run { [weak self] in
                            if self?.attemptID == id {
                                self?.rawErrorText = "HTTP \(http.statusCode): \(String(errDetail.prefix(400)))"
                            }
                        }
                    }
                    throw APIStreamFailure.httpStatus(http.statusCode)
                }
                let mime = http.mimeType?.lowercased() ?? ""
                guard mime == "text/event-stream" || mime == "application/x-ndjson" || mime == "application/jsonl" else {
                    throw APIStreamFailure.wrongContentType
                }
                await self?.opened(id)
                var parser = APIStreamEventParser()
                var untilCancellationCheck = 4096
                for try await byte in bytes {
                    untilCancellationCheck -= 1
                    if untilCancellationCheck == 0 {
                        try Task.checkCancellation()
                        untilCancellationCheck = 4096
                    }
                    guard let event = try parser.consume(byte) else { continue }
                    await self?.received(APIStreamEntry(kind: .event, text: event.data,
                                                       eventName: event.name, eventID: event.id), id: id)
                }
                if let trailing = try parser.finishEOF() {
                    await self?.received(APIStreamEntry(kind: .event, text: trailing.data,
                                                       eventName: trailing.name, eventID: trailing.id), id: id)
                }
                await self?.finish(id, as: .ended)
            } catch {
                await self?.finish(id, as: .failed(APIStreamFailure.safeMessage(for: error)))
            }
        }
    }

    func send() {
        guard canSend, let id = attemptID else { return }
        let text = draft
        if let nwConn = nwWebSocket {
            sending = true
            inputError = nil
            let meta = NWProtocolWebSocket.Metadata(opcode: .text)
            let ctx = NWConnection.ContentContext(identifier: "ws-text", metadata: [meta])
            nwConn.send(content: Data(text.utf8), contentContext: ctx, isComplete: true, completion: .contentProcessed { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self, self.attemptID == id else { return }
                    if let error {
                        self.finish(id, as: .failed(APIStreamFailure.safeMessage(for: error)))
                    } else {
                        self.append(APIStreamEntry(kind: .sent, text: text))
                        self.draft = ""
                        self.sending = false
                    }
                }
            })
            return
        }
        guard let socket else { return }
        sending = true
        inputError = nil
        writer = Task { [weak self] in
            do {
                try await socket.send(.string(text))
                guard let self, self.attemptID == id else { return }
                self.append(APIStreamEntry(kind: .sent, text: text))
                self.draft = ""
                self.sending = false
                self.writer = nil
            } catch {
                self?.finish(id, as: .failed(APIStreamFailure.safeMessage(for: error)))
            }
        }
    }

    func disconnect() {
        guard let id = attemptID else { return }
        socket?.cancel(with: .goingAway, reason: nil)
        nwWebSocket?.cancel()
        finish(id, as: .idle)
    }

    func clearHistory() {
        entries.removeAll()
        historyBytes = 0
        aggregatedContent = ""
        aggregatedReasoning = ""
        aggregatedToolCalls = ""
        detectedLLMFormat = nil
        ttftMs = nil
        firstEventMs = nil
        totalEventsReceived = 0
        tokenChunkCount = 0
        latestElapsedSec = 0
    }

    private func opened(_ id: UUID) {
        guard attemptID == id, phase == .connecting else { return }
        phase = .connected
    }

    private func received(_ entry: APIStreamEntry, id: UUID) {
        guard attemptID == id else { return }
        opened(id) // A received message can arrive before the delegate's main-actor hop.
        if entry.kind == .event {
            let nowUptime = ProcessInfo.processInfo.systemUptime
            let elapsed = connectStartUptime.map { max(0.001, nowUptime - $0) } ?? 0.001
            latestElapsedSec = elapsed
            totalEventsReceived += 1
            if firstEventMs == nil {
                firstEventMs = elapsed * 1000.0
            }
            let delta = SSELLMStreamExtractor.extract(eventName: entry.eventName, rawData: entry.text)
            if let provider = delta.providerLabel, detectedLLMFormat == nil {
                detectedLLMFormat = provider
            }
            if delta.hasTokenText {
                if ttftMs == nil {
                    ttftMs = elapsed * 1000.0
                }
                tokenChunkCount += 1
                if !delta.content.isEmpty && aggregatedContent.utf8.count < 1024 * 1024 {
                    aggregatedContent += delta.content
                }
                if !delta.reasoning.isEmpty && aggregatedReasoning.utf8.count < 512 * 1024 {
                    aggregatedReasoning += delta.reasoning
                }
                if !delta.toolCall.isEmpty && aggregatedToolCalls.utf8.count < 256 * 1024 {
                    aggregatedToolCalls += delta.toolCall
                }
            }
        }
        append(entry)
    }

    private func append(_ entry: APIStreamEntry) {
        entries.append(entry)
        historyBytes += entry.byteCount
        while entries.count > APIStreamLimit.historyCount || historyBytes > APIStreamLimit.historyBytes {
            historyBytes -= entries.removeFirst().byteCount
        }
    }

    private func finish(_ id: UUID, as phase: Phase) {
        guard attemptID == id else { return }
        if let started = connectStartUptime, totalEventsReceived > 0 {
            latestElapsedSec = max(latestElapsedSec, ProcessInfo.processInfo.systemUptime - started)
        }
        attemptID = nil
        reader?.cancel()
        writer?.cancel()
        nwWebSocket?.cancel()
        session?.invalidateAndCancel()
        let lease = tunnelLease
        tunnelLease = nil
        lease?.release()
        let kLease = k8sTunnelLease
        k8sTunnelLease = nil
        kLease?.release()
        reader = nil
        writer = nil
        socket = nil
        nwWebSocket = nil
        session = nil
        sending = false
        inputError = nil
        self.phase = phase
    }
}

