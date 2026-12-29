import AppKit
import Foundation
import Network
import Security
import SwiftUI
import WorkbenchConnectors

private enum APIStreamKind: CaseIterable, Sendable {
    case webSocket, sse

    var title: LocalizedStringResource { self == .webSocket ? "WebSocket" : "SSE" }
    var placeholder: String { self == .webSocket ? "wss://host/path" : "https://host/events" }

    func allows(_ scheme: String) -> Bool {
        self == .webSocket ? scheme == "ws" || scheme == "wss" : scheme == "http" || scheme == "https"
    }
}

private enum APIStreamLimit {
    static let urlBytes = 8 * 1024
    static let messageBytes = 64 * 1024
    static let sseEventBytes = 256 * 1024
    static let sseRequestBodyBytes = 512 * 1024
    static let metadataBytes = 4 * 1024
    static let historyBytes = 512 * 1024
    static let historyCount = 200
}

private enum APIStreamFailure: Error {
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

private final class APIStreamDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let webSocketOpened: @Sendable () -> Void
    private let insecureSkipTLSVerify: Bool
    private let customCADERs: [Data]?

    init(insecureSkipTLSVerify: Bool = false, customCADERs: [Data]? = nil,
         webSocketOpened: @escaping @Sendable () -> Void) {
        self.insecureSkipTLSVerify = insecureSkipTLSVerify
        self.customCADERs = customCADERs
        self.webSocketOpened = webSocketOpened
    }

    static func configuration(tunnelLocalPort: UInt16? = nil) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let tunnelLocalPort, tunnelLocalPort > 0 {
            HTTPTunnelSessionBuilder.configure(config)
        }
        return config
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if insecureSkipTLSVerify {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        if let customCADERs, !customCADERs.isEmpty {
            let certs = customCADERs.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            guard certs.count == customCADERs.count else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            let policy = SecPolicyCreateSSL(true, challenge.protectionSpace.host as CFString)
            SecTrustSetPolicies(trust, policy)
            SecTrustSetAnchorCertificates(trust, certs as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            if SecTrustEvaluateWithError(trust, nil) {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocolName: String?) {
        webSocketOpened()
    }
}

private struct APIStreamEvent {
    let name: String
    let id: String
    let data: String
}

/// Splits lines before UTF-8 decoding so chunk boundaries cannot split a field or scalar.
private struct APIStreamEventParser {
    private var line: [UInt8] = []
    private var data: [UInt8] = []
    private var eventName = ""
    private var lastEventID = ""
    private var firstLine = true
    private var skipLF = false

    mutating func consume(_ byte: UInt8) throws -> APIStreamEvent? {
        if skipLF {
            skipLF = false
            if byte == 0x0a { return nil }
        }
        if byte == 0x0a || byte == 0x0d {
            skipLF = byte == 0x0d
            return try finishLine()
        }
        guard line.count < APIStreamLimit.sseEventBytes else { throw APIStreamFailure.eventLimit }
        line.append(byte)
        return nil
    }

    mutating func finishEOF() throws -> APIStreamEvent? {
        if !line.isEmpty {
            if let ev = try finishLine() { return ev }
        }
        guard !data.isEmpty else { return nil }
        defer { eventName = ""; data.removeAll(keepingCapacity: false) }
        return APIStreamEvent(
            name: eventName.isEmpty ? "message" : eventName,
            id: lastEventID,
            data: String(decoding: data.dropLast(), as: UTF8.self)
        )
    }

    private mutating func finishLine() throws -> APIStreamEvent? {
        var fieldLine = line[...]
        line = []
        if firstLine {
            firstLine = false
            if fieldLine.starts(with: [0xef, 0xbb, 0xbf]) { fieldLine = fieldLine.dropFirst(3) }
        }
        if fieldLine.isEmpty {
            defer { eventName = ""; data.removeAll(keepingCapacity: true) }
            guard !data.isEmpty else { return nil }
            return APIStreamEvent(name: eventName.isEmpty ? "message" : eventName, id: lastEventID,
                                  data: String(decoding: data.dropLast(), as: UTF8.self))
        }
        let colon = fieldLine.firstIndex(of: 0x3a) ?? fieldLine.endIndex
        if colon == fieldLine.startIndex { return nil } // SSE comment / heartbeat.
        let field = fieldLine[..<colon]
        var value = fieldLine[colon...].dropFirst()
        if value.first == 0x20 { value = value.dropFirst() }
        if field.elementsEqual("data".utf8) {
            guard data.count + value.count + 1 <= APIStreamLimit.sseEventBytes else { throw APIStreamFailure.eventLimit }
            data.append(contentsOf: value)
            data.append(0x0a)
        } else if field.elementsEqual("event".utf8) {
            guard value.count <= APIStreamLimit.metadataBytes else { throw APIStreamFailure.eventLimit }
            eventName = String(decoding: value, as: UTF8.self)
        } else if field.elementsEqual("id".utf8), !value.contains(0) {
            guard value.count <= APIStreamLimit.metadataBytes else { throw APIStreamFailure.eventLimit }
            lastEventID = String(decoding: value, as: UTF8.self)
        }
        // No retry/reconnection, and no dispatch at EOF without a blank line.
        return nil
    }
}

private struct APIStreamEntry: Identifiable {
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

/// Extracts streaming LLM token deltas (`delta.content`, `delta.reasoning_content`, Anthropic `text_delta`/`thinking_delta`,
/// Gemini `parts[].text`, Ollama, and MCP JSON-RPC notifications) and tracks TTFT & event/token rates.
struct SSELLMStreamExtractor: Sendable {
    struct DeltaChunk: Equatable, Sendable {
        var content: String = ""
        var reasoning: String = ""
        var toolCall: String = ""
        var providerLabel: String?
        var isDoneMarker: Bool = false

        var hasTokenText: Bool {
            !content.isEmpty || !reasoning.isEmpty || !toolCall.isEmpty
        }
    }

    static func extract(eventName: String, rawData: String) -> DeltaChunk {
        let trimmed = rawData.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return DeltaChunk() }
        if trimmed == "[DONE]" {
            return DeltaChunk(isDoneMarker: true)
        }
        if eventName == "endpoint" && !trimmed.hasPrefix("{") {
            return DeltaChunk(content: "[MCP Endpoint] \(trimmed)\n", providerLabel: "MCP SSE")
        }
        guard let jsonBytes = trimmed.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: jsonBytes)) as? [String: Any] else {
            return DeltaChunk()
        }

        var chunk = DeltaChunk()

        // 1. OpenAI / DeepSeek / Moonshot / GLM / Compatible Chat & Legacy Completions
        if let choices = obj["choices"] as? [[String: Any]], !choices.isEmpty {
            chunk.providerLabel = "OpenAI / DeepSeek"
            for choice in choices {
                if let delta = choice["delta"] as? [String: Any] {
                    if let c = delta["content"] as? String, !c.isEmpty {
                        chunk.content += c
                    }
                    if let r = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String), !r.isEmpty {
                        chunk.reasoning += r
                    }
                    if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                        for tc in toolCalls {
                            if let fn = tc["function"] as? [String: Any] {
                                if let name = fn["name"] as? String, !name.isEmpty {
                                    chunk.toolCall += "\n[tool: \(name)] "
                                }
                                if let args = fn["arguments"] as? String, !args.isEmpty {
                                    chunk.toolCall += args
                                }
                            }
                        }
                    }
                } else if let text = choice["text"] as? String, !text.isEmpty {
                    chunk.content += text
                }
            }
            return chunk
        }

        // 2. Anthropic Messages API (`content_block_delta` / `content_block_start`)
        if let type = obj["type"] as? String {
            if type == "content_block_delta", let delta = obj["delta"] as? [String: Any] {
                chunk.providerLabel = "Anthropic"
                let deltaType = (delta["type"] as? String) ?? ""
                if deltaType == "text_delta", let text = delta["text"] as? String {
                    chunk.content += text
                } else if deltaType == "thinking_delta", let thinking = delta["thinking"] as? String {
                    chunk.reasoning += thinking
                } else if deltaType == "input_json_delta", let partial = delta["partial_json"] as? String {
                    chunk.toolCall += partial
                } else if let text = delta["text"] as? String {
                    chunk.content += text
                }
                return chunk
            }
            if type == "content_block_start",
               let block = obj["content_block"] as? [String: Any],
               (block["type"] as? String) == "tool_use",
               let name = block["name"] as? String {
                chunk.providerLabel = "Anthropic"
                chunk.toolCall += "\n[tool_use: \(name)] "
                return chunk
            }
            // OpenAI Responses API (`response.output_text.delta` / `response.reasoning_summary_text.delta`)
            if let deltaStr = obj["delta"] as? String, !deltaStr.isEmpty {
                chunk.providerLabel = "OpenAI Responses"
                if type.contains("reasoning") {
                    chunk.reasoning += deltaStr
                } else {
                    chunk.content += deltaStr
                }
                return chunk
            }
        }

        // 3. Google Gemini (`candidates[].content.parts[].text`)
        if let candidates = obj["candidates"] as? [[String: Any]], !candidates.isEmpty {
            chunk.providerLabel = "Gemini"
            for cand in candidates {
                if let contentObj = cand["content"] as? [String: Any],
                   let parts = contentObj["parts"] as? [[String: Any]] {
                    for part in parts {
                        if let text = part["text"] as? String, !text.isEmpty {
                            if (part["thought"] as? Bool) == true {
                                chunk.reasoning += text
                            } else {
                                chunk.content += text
                            }
                        }
                    }
                }
            }
            return chunk
        }

        // 4. Ollama native stream
        if let msg = obj["message"] as? [String: Any], let c = msg["content"] as? String, !c.isEmpty {
            chunk.providerLabel = "Ollama"
            chunk.content += c
            return chunk
        }
        if let resp = obj["response"] as? String, !resp.isEmpty {
            chunk.providerLabel = "Ollama"
            chunk.content += resp
            return chunk
        }

        // 5. MCP JSON-RPC 2.0 over SSE
        if (obj["jsonrpc"] as? String) == "2.0" {
            chunk.providerLabel = "MCP JSON-RPC"
            if let method = obj["method"] as? String {
                chunk.content += "[notification] \(method)\n"
            } else if obj["result"] != nil,
                      let pretty = try? JSONSerialization.data(withJSONObject: obj["result"]!, options: [.sortedKeys]) {
                chunk.content += String(decoding: pretty, as: UTF8.self) + "\n"
            }
            return chunk
        }

        return chunk
    }
}

@MainActor @Observable
private final class APIStreamsModel {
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

/// Mount inside the API workbench. Only an explicit connection action opens a network request.
struct APIStreamsPage: View {
    private enum SSEOutputTab: String, CaseIterable {
        case llmPreview
        case rawEvents

        var title: LocalizedStringResource {
            switch self {
            case .llmPreview: "LLM 流式聚合预览"
            case .rawEvents: "原始事件流"
            }
        }
    }

    @APIViewLocalization private var localized
    var apiSession: APISession? = nil
    var library: APILibrary? = nil
    @State private var model = APIStreamsModel()
    @State private var showSSEBodyEditor = true
    @State private var sseOutputTab: SSEOutputTab = .rawEvents

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                // Explicit setters avoid a Swift 6.3 IR generation crash for actor-isolated method references.
                WorkbenchDropdown(localized("流协议"), selection: Binding(get: { model.kind }, set: { model.select($0) }),
                                  choices: APIStreamKind.allCases.map { ($0, localized($0.title)) })
                    .frame(width: 106).disabled(model.phase.active)
                if model.kind == .sse {
                    WorkbenchDropdown(
                        localized("SSE HTTP 方法"),
                        selection: $model.sseMethod,
                        choices: ["GET", "POST", "PUT", "PATCH", "DELETE"].map { ($0, $0) }
                    )
                    .frame(width: 82)
                    .disabled(model.phase.active)
                }
                WorkbenchField(label: localized("流地址"), text: Binding(get: { model.address }, set: { model.setAddress($0) }),
                               placeholder: model.kind.placeholder, icon: "link",
                               onSubmit: { model.connect(apiSession: apiSession, library: library) })
                    .disabled(model.phase.active)
                if model.kind == .sse, let req = apiSession?.request {
                    WorkbenchAction("带入 HTTP 请求", compact: true) {
                        model.importFromHTTPRequest(req)
                    }
                    .disabled(model.phase.active)
                    .help("一键将当前 HTTP 标签的方法、地址与 JSON 请求体带入 SSE 调试器")
                }
                WorkbenchAction("连接", primary: true) { model.connect(apiSession: apiSession, library: library) }
                    .disabled(model.phase.active || model.address.isEmpty)
                WorkbenchAction("断开", action: model.disconnect).disabled(!model.phase.active)
            }
            HStack(spacing: 6) {
                Circle().fill(statusColor).frame(width: 6, height: 6).accessibilityHidden(true)
                Text(model.phase.title).fontWeight(.semibold).foregroundStyle(statusColor)
                    .accessibilityLabel("连接状态：\(localized(model.phase.title))")
                WorkbenchTogglePill(title: "继承当前环境变量、请求头、认证与 SSH/K8s 隧道", isOn: $model.inheritContext)
                    .disabled(model.phase.active)
                    .padding(.leading, 8)
                if model.kind == .sse && model.sseMethod != "GET" {
                    WorkbenchTogglePill(title: showSSEBodyEditor ? "收起请求体" : "编辑请求体", isOn: $showSSEBodyEditor)
                }
                Spacer(minLength: 4)
                if model.kind == .sse {
                    sseTelemetryStrip
                } else {
                    Text("记录仅保留在内存，不自动重连").foregroundStyle(PanelPalette.muted)
                }
            }.font(.system(size: 11))

            if let rawErr = model.rawErrorText {
                Text(verbatim: rawErr)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(PanelPalette.error)
                    .textSelection(.enabled)
            } else if let error = model.inputError {
                errorLabel(error)
            } else if case let .failed(error) = model.phase {
                errorLabel(error)
            }

            if model.kind == .sse && model.sseMethod != "GET" && showSSEBodyEditor {
                sseRequestBodySection
            }

            if model.kind == .webSocket {
                HStack(spacing: 7) {
                    WorkbenchField(label: localized("WebSocket 文本消息"), text: Binding(get: { model.draft }, set: { model.setDraft($0) }),
                                   placeholder: localized("输入文本消息"), onSubmit: model.send)
                        .disabled(model.phase != .connected || model.sending)
                    WorkbenchAction(model.sending ? "发送中…" : "发送", action: model.send).disabled(!model.canSend)
                }
            }
            transcript
        }
        .padding(12).background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .onChange(of: model.hasAggregatedLLMOutput) { _, hasLLM in
            if hasLLM { sseOutputTab = .llmPreview }
        }
        .onDisappear { model.disconnect() }
    }

    @ViewBuilder
    private var sseTelemetryStrip: some View {
        HStack(spacing: 10) {
            if let format = model.detectedLLMFormat {
                Text(verbatim: format)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(PanelPalette.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(PanelPalette.selected, in: Capsule())
            }
            if let ttft = model.ttftMs ?? model.firstEventMs {
                let label = model.ttftMs != nil ? "TTFT" : "首事件"
                Text(verbatim: String(format: "%@ %.0f ms", label, ttft))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(PanelPalette.good)
            }
            if model.totalEventsReceived > 0 {
                Text(verbatim: String(format: "%.1f ev/s · %d 条 · %.2fs",
                                      model.eventsPerSecond,
                                      model.totalEventsReceived,
                                      model.latestElapsedSec))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted)
            }
        }
    }

    private var sseRequestBodySection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("SSE 请求体 (JSON / Raw，支持 {{变量}})")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PanelPalette.muted)
                Spacer()
                WorkbenchMenuButton(label: localized("填入大模型流式模板"), items: {
                    [
                        WorkbenchPopupItem("OpenAI / 兼容 Chat Stream (POST)") { model.applyLLMPreset("openai") },
                        WorkbenchPopupItem("DeepSeek Reasoner (含 reasoning_content)") { model.applyLLMPreset("deepseek") },
                        WorkbenchPopupItem("Anthropic Messages Stream") { model.applyLLMPreset("anthropic") }
                    ]
                }) {
                    HStack(spacing: 4) {
                        Text("LLM 模板")
                        WorkbenchSVGIcon("chevron-down", size: 10)
                    }
                    .font(.system(size: 10.5, weight: .medium))
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .disabled(model.phase.active)

                WorkbenchAction("格式化 JSON", compact: true) {
                    if let pretty = try? APIJSONFormatting.pretty(model.sseBody) {
                        model.sseBody = pretty
                    }
                }
                .disabled(model.phase.active || model.sseBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            APICodeEditor(text: $model.sseBody, syntax: .json, label: "SSE JSON 请求体", readOnly: model.phase.active)
                .frame(minHeight: 86, idealHeight: 116, maxHeight: 165)
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track).allowsHitTesting(false) }
        }
    }

    private var statusColor: Color {
        switch model.phase {
        case .idle, .ended: PanelPalette.muted
        case .connecting: PanelPalette.warning
        case .connected: PanelPalette.good
        case .failed: PanelPalette.error
        }
    }

    private func errorLabel(_ error: LocalizedStringResource) -> some View {
        Text(error).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var transcript: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                if model.kind == .sse {
                    WorkbenchSegmentedTabs(
                        selection: $sseOutputTab,
                        items: SSEOutputTab.allCases.map { ($0, localized($0.title)) },
                        expand: false
                    )
                } else {
                    Text("消息记录")
                        .font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
                }
                Text("\(model.entries.count) 条").foregroundStyle(PanelPalette.muted).font(.system(size: 11))
                Spacer(minLength: 4)
                if model.kind == .sse && sseOutputTab == .llmPreview && model.hasAggregatedLLMOutput {
                    WorkbenchAction("复制拼接全文", compact: true) {
                        var combined = ""
                        if !model.aggregatedReasoning.isEmpty {
                            combined += "<think>\n\(model.aggregatedReasoning)\n</think>\n\n"
                        }
                        combined += model.aggregatedContent
                        if !model.aggregatedToolCalls.isEmpty {
                            combined += "\n" + model.aggregatedToolCalls
                        }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(combined, forType: .string)
                    }
                }
                WorkbenchAction("清空记录", compact: true, action: model.clearHistory).disabled(model.entries.isEmpty && !model.hasAggregatedLLMOutput)
            }.padding(8)
            Divider().overlay(PanelPalette.track).accessibilityHidden(true)
            if model.kind == .sse && sseOutputTab == .llmPreview {
                llmAggregatedPreviewPane
            } else if model.entries.isEmpty {
                Text(model.phase == .connected ? "等待消息或事件…" : "连接后，消息或事件将显示在这里。")
                    .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                    .padding(12).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.entries.reversed()) { entry in APIStreamEntryRow(entry: entry) }
                    }
                }.accessibilityLabel("流记录，最新在前")
            }
        }
        .frame(minHeight: 100, maxHeight: .infinity)
        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track).allowsHitTesting(false) }
    }

    @ViewBuilder
    private var llmAggregatedPreviewPane: some View {
        if !model.hasAggregatedLLMOutput {
            Text(model.phase == .connected
                 ? "正在等待大模型 delta.content / reasoning_content 流式输出…"
                 : "发送 OpenAI / Anthropic / DeepSeek / Gemini / MCP 流式请求后，这里将实时拼接展示思考过程与完整回复，并统计 TTFT 与速率。")
                .font(.system(size: 12))
                .foregroundStyle(PanelPalette.muted)
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !model.aggregatedReasoning.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("思考推理链 (reasoning_content / thinking)", systemImage: "brain")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(PanelPalette.accent)
                            Text(verbatim: model.aggregatedReasoning)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(PanelPalette.muted)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(9)
                        .background(PanelPalette.surface.opacity(0.75), in: RoundedRectangle(cornerRadius: 6))
                        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
                    }
                    if !model.aggregatedContent.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("流式输出正文 (delta.content)", systemImage: "text.bubble")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(PanelPalette.good)
                            Text(verbatim: model.aggregatedContent)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(PanelPalette.ink)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(9)
                        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 6))
                        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
                    }
                    if !model.aggregatedToolCalls.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("工具调用参数流 (tool_calls)", systemImage: "wrench.and.screwdriver")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(PanelPalette.warning)
                            Text(verbatim: model.aggregatedToolCalls)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(PanelPalette.ink)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(9)
                        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 6))
                        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
                    }
                }
                .padding(10)
            }
        }
    }
}

private struct APIStreamEntryRow: View {
    @APIViewLocalization private var localized
    let entry: APIStreamEntry
    @State private var expanded = false

    private var expandable: Bool {
        entry.text.utf8.count > 240 || entry.text.utf8.lazy.filter { $0 == 0x0a || $0 == 0x0d }.prefix(3).count == 3
    }

    private var text: String {
        if let count = entry.binaryByteCount { return localized("二进制消息（\(count) 字节）") }
        if entry.text.isEmpty { return localized("（空文本）") }
        if !expanded, entry.text.utf8.count > 240 {
            return String(decoding: entry.text.utf8.prefix(240), as: UTF8.self) + "…"
        }
        return entry.text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                Text(entry.time, format: .dateTime.hour().minute().second()).foregroundStyle(PanelPalette.muted)
                Text(verbatim: entry.title(locale: localized.locale)).fontWeight(.semibold)
                    .foregroundStyle(entry.kind == .sent ? PanelPalette.accent : PanelPalette.good).lineLimit(1)
                if !entry.eventID.isEmpty {
                    Text("ID: \(entry.eventID)").foregroundStyle(PanelPalette.muted).lineLimit(1)
                }
                Spacer(minLength: 4)
                if expandable {
                    WorkbenchAction(expanded ? "收起" : "展开", compact: true) { expanded.toggle() }
                        .accessibilityLabel(expanded ? "收起正文" : "展开正文")
                }
            }.font(.system(size: 11))
            Text(verbatim: text).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                .lineLimit(expandable && !expanded ? 3 : nil).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 9).padding(.vertical, 7)
        .overlay(alignment: .bottom) { Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true) }
    }
}
