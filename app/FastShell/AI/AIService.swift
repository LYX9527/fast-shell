import Darwin
import Foundation

enum AIProvider: String, CaseIterable, Codable, Sendable {
    case anthropic, openAI, gemini, deepSeek, moonshot, glm, ollama, compatible

    static func recommended(for locale: Locale) -> [Self] {
        let language = locale.language.languageCode?.identifier
        let mainland = language == "zh" || (language != "en" && locale.region?.identifier == "CN")
        return mainland ? [.deepSeek, .moonshot, .glm] : [.openAI, .anthropic, .gemini]
    }

    var icon: String { "AIProvider-" + rawValue }

    var allowsKeyless: Bool { self == .compatible || self == .ollama }

    var defaultCustomBase: String {
        switch self {
        case .ollama: "http://127.0.0.1:11434/v1"
        default: ""
        }
    }

    static let anthropicAPIVersion = "2023-06-01"

    var standardName: String? {
        switch self {
        case .anthropic: "Anthropic"
        case .openAI: "OpenAI"
        case .gemini: "Google Gemini"
        case .deepSeek: "DeepSeek"
        case .moonshot: "Kimi"
        case .ollama: "Ollama"
        case .glm, .compatible: nil
        }
    }

    var fixedBase: String? {
        switch self {
        case .anthropic: "https://api.anthropic.com/v1"
        case .openAI: "https://api.openai.com/v1"
        case .gemini: "https://generativelanguage.googleapis.com/v1beta"
        case .deepSeek: "https://api.deepseek.com"
        case .moonshot: "https://api.moonshot.cn/v1"
        case .glm: "https://open.bigmodel.cn/api/paas/v4"
        case .ollama, .compatible: nil
        }
    }

    var adapter: any AIServiceAdapter {
        switch self {
        case .anthropic: AnthropicModelAdapter()
        case .gemini: GeminiModelAdapter()
        case .openAI, .glm, .ollama, .compatible: BearerModelsAdapter(balanceKind: .none)
        case .deepSeek: BearerModelsAdapter(balanceKind: .deepSeek)
        case .moonshot: BearerModelsAdapter(balanceKind: .moonshot)
        }
    }
}

struct AIServiceProfile: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var name = ""
    var provider: AIProvider = .anthropic
    var customBase = ""
    var model = ""
    var hasKey = false

    var endpoint: URL? { AIEndpoint.validated(provider.fixedBase ?? customBase) }
    var credentialScope: String? { endpoint.map { provider.rawValue + "\n" + $0.absoluteString } }

    func normalized() throws -> Self {
        var result = self
        result.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        result.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.name.isEmpty, AIEndpoint.isSafeLabel(result.name, max: 128),
              AIEndpoint.isSafeLabel(result.model, max: 512) else { throw AIServiceError.invalidProfile }
        guard let endpoint else { throw AIServiceError.invalidEndpoint }
        result.customBase = provider.fixedBase == nil ? endpoint.absoluteString : ""
        return result
    }
}

enum AIEndpoint {
    static func isSafeLabel(_ text: String, max: Int) -> Bool {
        text.utf8.count <= max && text.unicodeScalars.allSatisfy {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        }
    }

    static func acceptsKey(_ input: String) -> Bool {
        !input.isEmpty && input.utf8.count <= 8192 && input.utf8.allSatisfy { (33...126).contains($0) }
    }

    static func allowsPlainHTTP(host: String) -> Bool {
        var bare = host.lowercased()
        if bare.hasPrefix("[") && bare.hasSuffix("]") {
            bare = String(bare.dropFirst().dropLast())
        }
        if bare.hasSuffix(".") {
            bare.removeLast()
        }
        guard !bare.isEmpty else { return false }
        if bare == "::1" || bare == "localhost" { return true }
        if bare.hasSuffix(".local"), bare.count > 6 {
            let prefix = bare.dropLast(6)
            let labels = prefix.split(separator: ".", omittingEmptySubsequences: false)
            if !labels.isEmpty && labels.allSatisfy({ label in
                (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                    && label.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) || $0 == 45 }
            }) {
                return true
            }
        }
        var addr4 = in_addr()
        if bare.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }),
           bare.withCString({ inet_pton(AF_INET, $0, &addr4) }) == 1 {
            let ip = UInt32(bigEndian: addr4.s_addr)
            // Loopback 127.0.0.0/8 and RFC1918 private LAN ranges (10/8, 172.16/12, 192.168/16).
            if (ip & 0xFF00_0000) == 0x7F00_0000 { return true }
            if (ip & 0xFF00_0000) == 0x0A00_0000 { return true }
            if (ip & 0xFFF0_0000) == 0xAC10_0000 { return true }
            if (ip & 0xFFFF_0000) == 0xC0A8_0000 { return true }
        }
        return false
    }

    static func validated(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 2048, isSafeLabel(text, max: 2048),
              var parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              scheme == "https" || (scheme == "http" && allowsPlainHTTP(host: host)),
              parts.percentEncodedPath.utf8.allSatisfy({ byte in
                  switch byte { case 45...47, 48...57, 65...90, 95, 97...122, 126: true; default: false }
              }),
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        parts.scheme = scheme
        parts.host = host
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        return parts.url
    }
}

enum AIServiceError: Error, Equatable, Codable {
    case invalidProfile, invalidEndpoint, invalidKey, noKey, vault, tooManyProfiles, storage
    case unauthorized, forbidden, rateLimited, timedOut, network, redirect, unsupported, malformed, tooLarge
    case generationEmpty, generationTruncated
    case http(Int)
}

struct AIModelPage {
    let ids: [String]
    let next: String?
}

struct AIModelList: Sendable {
    let ids: [String]
    let partial: Bool
}

struct AIBalance: Sendable {
    struct Amount: Sendable {
        let currency: String
        let total: String
    }
    let available: Bool
    let amounts: [Amount]
}

protocol AIServiceAdapter: Sendable {
    var supportsBalance: Bool { get }
    func models(base: URL, key: String?, cursor: String?, probe: Bool) throws -> URLRequest
    func decodeModels(_ data: Data) throws -> AIModelPage
    func balance(base: URL, key: String?) throws -> URLRequest
    func decodeBalance(_ data: Data) throws -> AIBalance
}

extension AIServiceAdapter {
    var supportsBalance: Bool { false }
    func balance(base: URL, key: String?) throws -> URLRequest { throw AIServiceError.unsupported }
    func decodeBalance(_ data: Data) throws -> AIBalance { throw AIServiceError.unsupported }

    func get(_ base: URL, _ path: String, query: [URLQueryItem] = []) throws -> URLRequest {
        guard var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { throw AIServiceError.invalidEndpoint }
        parts.path += path
        if !query.isEmpty {
            parts.queryItems = query
            // A literal plus in an opaque cursor must survive form-style query decoding.
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = parts.url else { throw AIServiceError.invalidEndpoint }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }
}

private struct AnthropicModelAdapter: AIServiceAdapter {
    private struct Page: Decodable {
        struct Item: Decodable { let id: String }
        let data: [Item]
        let has_more: Bool
        let last_id: String?
    }

    func models(base: URL, key: String?, cursor: String?, probe: Bool) throws -> URLRequest {
        guard let key else { throw AIServiceError.noKey }
        var query = [URLQueryItem(name: "limit", value: probe ? "1" : "100")]
        if let cursor { query.append(.init(name: "after_id", value: cursor)) }
        var request = try get(base, "/models", query: query)
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue(AIProvider.anthropicAPIVersion, forHTTPHeaderField: "anthropic-version")
        return request
    }

    func decodeModels(_ data: Data) throws -> AIModelPage {
        let page = try JSONDecoder().decode(Page.self, from: data)
        if page.has_more && (page.last_id?.isEmpty != false) { throw AIServiceError.malformed }
        return AIModelPage(ids: page.data.map(\.id), next: page.has_more ? page.last_id : nil)
    }
}

private struct GeminiModelAdapter: AIServiceAdapter {
    private struct Page: Decodable {
        struct Item: Decodable { let name: String }
        let models: [Item]?
        let nextPageToken: String?
    }

    func models(base: URL, key: String?, cursor: String?, probe: Bool) throws -> URLRequest {
        guard let key else { throw AIServiceError.noKey }
        var query = [URLQueryItem(name: "pageSize", value: probe ? "1" : "100")]
        if let cursor { query.append(.init(name: "pageToken", value: cursor)) }
        var request = try get(base, "/models", query: query)
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        return request
    }

    func decodeModels(_ data: Data) throws -> AIModelPage {
        let page = try JSONDecoder().decode(Page.self, from: data)
        // Google may omit an empty repeated field. Don't accept a 200 error envelope as a model list.
        if page.models == nil {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object.isEmpty || Set(object.keys) == ["nextPageToken"] else { throw AIServiceError.malformed }
        }
        let ids = try (page.models ?? []).map { item -> String in
            guard item.name.hasPrefix("models/"), item.name.count > 7 else { throw AIServiceError.malformed }
            return String(item.name.dropFirst(7))
        }
        return AIModelPage(ids: ids, next: page.nextPageToken.flatMap { $0.isEmpty ? nil : $0 })
    }
}

private struct BearerModelsAdapter: AIServiceAdapter {
    private struct Page: Decodable {
        struct Item: Decodable { let id: String }
        let data: [Item]
    }
    private struct DeepSeekBalance: Decodable {
        struct Amount: Decodable { let currency: String; let total_balance: String }
        let is_available: Bool
        let balance_infos: [Amount]
    }
    private struct MoonshotBalance: Decodable {
        struct Amount: Decodable { let available_balance: Decimal }
        let code: Int
        let data: Amount
    }
    enum BalanceKind: Sendable { case none, deepSeek, moonshot }
    let balanceKind: BalanceKind
    var supportsBalance: Bool { balanceKind != .none }

    func models(base: URL, key: String?, cursor: String?, probe: Bool) throws -> URLRequest {
        try authenticated(get(base, "/models"), key: key)
    }

    func decodeModels(_ data: Data) throws -> AIModelPage {
        AIModelPage(ids: try JSONDecoder().decode(Page.self, from: data).data.map(\.id), next: nil)
    }

    func balance(base: URL, key: String?) throws -> URLRequest {
        guard supportsBalance else { throw AIServiceError.unsupported }
        guard key != nil else { throw AIServiceError.noKey }
        return try authenticated(get(base, balanceKind == .deepSeek ? "/user/balance" : "/users/me/balance"), key: key)
    }

    func decodeBalance(_ data: Data) throws -> AIBalance {
        switch balanceKind {
        case .none: throw AIServiceError.unsupported
        case .deepSeek:
            let result = try JSONDecoder().decode(DeepSeekBalance.self, from: data)
            guard result.balance_infos.count <= 32, result.balance_infos.allSatisfy({ amount in
                !amount.currency.isEmpty && amount.currency.utf8.count <= 12
                    && amount.currency.utf8.allSatisfy { (65...90).contains($0) }
                    && amount.total_balance.utf8.count <= 64
                    && amount.total_balance.range(of: #"\A-?[0-9]+(?:\.[0-9]+)?\z"#, options: .regularExpression) != nil
            }) else { throw AIServiceError.malformed }
            return AIBalance(available: result.is_available, amounts: result.balance_infos.map {
                .init(currency: $0.currency, total: $0.total_balance)
            })
        case .moonshot:
            let result = try JSONDecoder().decode(MoonshotBalance.self, from: data)
            let amount = result.data.available_balance
            guard result.code == 0, amount.isFinite else { throw AIServiceError.malformed }
            // The mainland Moonshot API documents available_balance as yuan (CNY), including vouchers.
            return AIBalance(available: amount > 0, amounts: [.init(currency: "CNY", total: NSDecimalNumber(decimal: amount).stringValue)])
        }
    }

    private func authenticated(_ request: URLRequest, key: String?) -> URLRequest {
        var request = request
        if let key { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        return request
    }
}

struct AIServiceClient: Sendable {
    let adapter: any AIServiceAdapter
    let base: URL
    let key: String?

    init(profile: AIServiceProfile, key: String?) throws {
        guard let base = profile.endpoint else { throw AIServiceError.invalidEndpoint }
        if key == nil && profile.provider != .compatible { throw AIServiceError.noKey }
        try self.init(adapter: profile.provider.adapter, base: base, key: key)
    }

    /// Also allows the adapter contract to be tested without production endpoints or keys.
    init(adapter: any AIServiceAdapter, base: URL, key: String?) throws {
        guard AIEndpoint.validated(base.absoluteString) == base else { throw AIServiceError.invalidEndpoint }
        if let key, !AIEndpoint.acceptsKey(key) { throw AIServiceError.invalidKey }
        self.adapter = adapter
        self.base = base
        self.key = key
    }

    func probe() async throws -> Int {
        let request = try adapter.models(base: base, key: key, cursor: nil, probe: true)
        let result = try await AIServiceHTTP.receive(request, timeout: 8)
        _ = try decoded { try adapter.decodeModels(result.data) }
        return result.latency
    }

    func listModels() async throws -> AIModelList {
        let deadline = ContinuousClock.now + .seconds(25)
        var ids: [String] = []
        var seen = Set<String>()
        var cursors = Set<String>()
        var cursor: String?
        for _ in 0..<12 {
            try Task.checkCancellation()
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let seconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
            guard seconds > 0 else { throw AIServiceError.timedOut }
            let request = try adapter.models(base: base, key: key, cursor: cursor, probe: false)
            let response = try await AIServiceHTTP.receive(request, timeout: min(10, seconds))
            let page = try decoded { try adapter.decodeModels(response.data) }
            for id in page.ids {
                guard !id.isEmpty, AIEndpoint.isSafeLabel(id, max: 512) else { throw AIServiceError.malformed }
                if seen.insert(id).inserted {
                    guard ids.count < 1000 else { return .init(ids: ids, partial: true) }
                    ids.append(id)
                }
            }
            guard let next = page.next else { return .init(ids: ids, partial: false) }
            guard AIEndpoint.isSafeLabel(next, max: 2048), !next.isEmpty,
                  cursors.insert(next).inserted else { throw AIServiceError.malformed }
            cursor = next
        }
        return .init(ids: ids, partial: true)
    }

    func checkBalance() async throws -> AIBalance {
        guard adapter.supportsBalance else { throw AIServiceError.unsupported }
        let request = try adapter.balance(base: base, key: key)
        let result = try await AIServiceHTTP.receive(request, timeout: 10)
        return try decoded { try adapter.decodeBalance(result.data) }
    }

    private func decoded<T>(_ read: () throws -> T) throws -> T {
        do { return try read() }
        catch let error as AIServiceError { throw error }
        catch { throw AIServiceError.malformed }
    }
}

enum AIServiceHTTP {
    private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func receive(_ request: URLRequest, timeout: TimeInterval) async throws -> (data: Data, latency: Int) {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let start = ContinuousClock.now
        do {
            let (stream, response) = try await session.bytes(for: request)
            let elapsed = start.duration(to: .now).components
            let milliseconds = Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
            guard let response = response as? HTTPURLResponse else { throw AIServiceError.malformed }
            switch response.statusCode {
            case 200: break
            case 300...399: throw AIServiceError.redirect
            case 401: throw AIServiceError.unauthorized
            case 403: throw AIServiceError.forbidden
            case 429: throw AIServiceError.rateLimited
            default: throw AIServiceError.http(response.statusCode)
            }
            let limit = 2 * 1024 * 1024
            guard response.expectedContentLength <= Int64(limit) else { throw AIServiceError.tooLarge }
            var data = Data()
            if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
            for try await byte in stream {
                guard data.count < limit else { throw AIServiceError.tooLarge }
                data.append(byte)
            }
            return (data, milliseconds)
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            if let typed = error as? AIServiceError { throw typed }
            if (error as? URLError)?.code == .timedOut { throw AIServiceError.timedOut }
            throw AIServiceError.network
        }
    }
}

enum AIReviewedText {
    static let maxBytes = 2048

    static func accepts(_ text: String) -> Bool {
        text.utf8.count <= maxBytes && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && text.unicodeScalars.allSatisfy { scalar in
                if scalar == "\n" || scalar == "\t" { return true }
                switch scalar.properties.generalCategory {
                case .control, .format, .lineSeparator, .paragraphSeparator: return false
                default: return true
                }
            }
    }
}

/// The generation transport only returns a bounded text reply. Each feature interprets its own schema.
struct AITextDraftClient: Sendable {
    static let maxStructuredInputBytes = 24_000
    // Room for one complete captured terminal result, including UTF-8 sanitization and JSON escaping.
    static let maxTerminalInputBytes = 40_000
    enum OutputBudget: Int, Sendable { case standard = 1024, terminalPlan = 2560, commandReview = 3072, sqlPlan = 4096 }

    let service: AIServiceClient
    let provider: AIProvider
    let model: String

    /// `structuredJSON` opts into DeepSeek's JSON object mode and treats chat reasoning-only
    /// replies as incomplete. Instructions must still ask for JSON, and callers validate their schema.
    /// Throws `AIServiceError.generationTruncated` for incomplete replies; never retries here.
    func generate(instructions: String, reviewedText: String, structuredJSON: Bool = false,
                  outputBudget: OutputBudget = .standard) async throws -> String {
        let inputLimit = !structuredJSON ? 16_384
            : (outputBudget == .terminalPlan || outputBudget == .commandReview) ? Self.maxTerminalInputBytes : Self.maxStructuredInputBytes
        guard !model.isEmpty, reviewedText.utf8.count <= inputLimit else { throw AIServiceError.invalidProfile }
        try Task.checkCancellation()
        let request = try makeRequest(reviewedText, instructions: instructions, structuredJSON: structuredJSON,
                                      tokens: outputBudget.rawValue)
        let reply = try await AIServiceHTTP.receive(request, timeout: 25)
        try Task.checkCancellation()
        return try decode(reply.data, structuredJSON: structuredJSON)
    }

    private func makeRequest(_ text: String, instructions: String, structuredJSON: Bool, tokens: Int) throws -> URLRequest {
        var request: URLRequest
        var body: [String: Any]
        switch provider {
        case .anthropic:
            guard let key = service.key else { throw AIServiceError.noKey }
            request = try service.adapter.get(service.base, "/messages")
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue(AIProvider.anthropicAPIVersion, forHTTPHeaderField: "anthropic-version")
            body = ["model": model, "max_tokens": tokens, "system": instructions,
                    "messages": [["role": "user", "content": text]]]
        case .gemini:
            guard let key = service.key else { throw AIServiceError.noKey }
            guard model != ".", model != "..", model.utf8.allSatisfy({
                switch $0 { case 45...46, 48...57, 65...90, 95, 97...122: true; default: false }
            }) else { throw AIServiceError.invalidProfile }
            request = try service.adapter.get(service.base, "/models/\(model):generateContent")
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            body = ["systemInstruction": ["parts": [["text": instructions]]],
                    "contents": [["role": "user", "parts": [["text": text]]]],
                    "generationConfig": ["maxOutputTokens": tokens, "responseMimeType": "application/json"]]
        default:
            request = try service.adapter.get(service.base, "/chat/completions")
            if let key = service.key { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
            else if !provider.allowsKeyless { throw AIServiceError.noKey }
            let tokenField = provider == .openAI ? "max_completion_tokens" : "max_tokens"
            body = ["model": model, tokenField: tokens, "messages": [["role": "system", "content": instructions],
                                                                    ["role": "user", "content": text]]]
            // Only the built-in DeepSeek endpoint is known to accept this option. An
            // OpenAI-compatible endpoint may expose the same model name without JSON mode.
            if structuredJSON && provider == .deepSeek {
                body["response_format"] = ["type": "json_object"]
            }
        }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private struct TextBlock: Decodable { let type: String?; let thought: Bool?; let text: String? }
    private struct AnthropicReply: Decodable { let content: [TextBlock]; let stop_reason: String? }
    private struct GeminiReply: Decodable {
        struct Candidate: Decodable {
            struct Content: Decodable { let parts: [TextBlock] }
            let content: Content?
            let finishReason: String?
        }
        let candidates: [Candidate]?
    }
    private struct ChatReply: Decodable {
        private enum ReplyKeys: String, CodingKey { case choices }
        private enum ChoiceKeys: String, CodingKey { case message, finishReason = "finish_reason" }
        private enum MessageKeys: String, CodingKey { case content, reasoningContent = "reasoning_content" }

        let content: String?
        let reasoningOnly: Bool

        init(from decoder: Decoder) throws {
            let reply = try decoder.container(keyedBy: ReplyKeys.self)
            var choices = try reply.nestedUnkeyedContainer(forKey: .choices)
            guard !choices.isAtEnd else {
                content = nil
                reasoningOnly = false
                return
            }
            let choice = try choices.nestedContainer(keyedBy: ChoiceKeys.self)
            // A length stop takes precedence even if the message is absent or malformed.
            guard try choice.decodeIfPresent(String.self, forKey: .finishReason) != "length" else {
                throw AIServiceError.generationTruncated
            }
            let message = try choice.nestedContainer(keyedBy: MessageKeys.self, forKey: .message)
            content = try message.decodeIfPresent(String.self, forKey: .content)
            // Retain only a flag, never include reasoning text in the reply or a thrown error.
            reasoningOnly = content?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
                && (try? message.decode(String.self, forKey: .reasoningContent))?
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
    }

    private func decode(_ data: Data, structuredJSON: Bool) throws -> String {
        let decoder = JSONDecoder()
        let content: String?
        do {
            switch provider {
            case .anthropic:
                let reply = try decoder.decode(AnthropicReply.self, from: data)
                guard reply.stop_reason != "max_tokens" else { throw AIServiceError.generationTruncated }
                content = reply.content.filter { $0.type == "text" }.compactMap(\.text).joined()
            case .gemini:
                let candidate = try decoder.decode(GeminiReply.self, from: data).candidates?.first
                guard candidate?.finishReason != "MAX_TOKENS" else { throw AIServiceError.generationTruncated }
                content = candidate?.content?.parts.filter { $0.thought != true }.compactMap(\.text).joined()
            default:
                let reply = try decoder.decode(ChatReply.self, from: data)
                if structuredJSON && reply.reasoningOnly { throw AIServiceError.generationTruncated }
                content = reply.content
            }
            guard let content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AIServiceError.generationEmpty }
            guard content.utf8.count <= 16_384 else { throw AIServiceError.tooLarge }
            return content
        } catch let issue as AIServiceError { throw issue }
        catch { throw AIServiceError.malformed }
    }
}
