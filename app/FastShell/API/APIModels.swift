import Foundation
import Observation
import Security
import WorkbenchConnectors

enum APIJSONFormatting {
    /// Validate first, then change only whitespace outside strings. Key order, escaping and number precision are preserved.
    static func pretty(_ source: String, maxInputBytes: Int = 64 * 1024 * 1024,
                       maxOutputBytes: Int = 256 * 1024 * 1024) throws -> String {
        guard source.utf8.count <= maxInputBytes else {
            throw APIProblem(localized: "格式化仅支持 64 MiB 内的正文。")
        }
        guard (try? JSONSerialization.jsonObject(with: Data(source.utf8), options: .fragmentsAllowed)) != nil else {
            throw APIProblem(localized: "当前正文不是有效的 JSON，未修改原文。")
        }
        var output: [UInt8] = []
        output.reserveCapacity(min(maxOutputBytes, source.utf8.count + source.utf8.count / 3 + 64))
        var depth = 0
        var quoted = false
        var escaped = false
        var previous: UInt8 = 0
        var scanned = 0
        func newline(_ depth: Int) {
            output.append(10)
            output.append(contentsOf: repeatElement(32, count: depth * 2))
        }
        for byte in source.utf8 {
            scanned &+= 1
            if (scanned & 0xFFFF) == 0, Task.isCancelled {
                throw CancellationError()
            }
            guard output.count <= maxOutputBytes, depth <= 256 else {
                throw APIProblem(localized: "格式化后的内容超出大小或层级限制。")
            }
            if quoted {
                output.append(byte)
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false; previous = byte }
                continue
            }
            if byte == 9 || byte == 10 || byte == 13 || byte == 32 { continue }
            switch byte {
            case 125, 93:
                depth -= 1
                if previous != 123 && previous != 91 { newline(depth) }
                output.append(byte)
            default:
                if previous == 123 || previous == 91 || previous == 44 { newline(depth) }
                output.append(byte)
                if byte == 123 || byte == 91 { depth += 1 }
                else if byte == 58 { output.append(32) }
                else if byte == 34 { quoted = true }
            }
            previous = byte
        }
        return String(decoding: output, as: UTF8.self)
    }
}

struct APIResponseBodyPreview: Sendable {
    var text = ""
    var isFormattedJSON = false

    init() {}

    init(data: Data, truncated: Bool, formatsJSON: Bool) {
        let utf8 = String(data: data, encoding: .utf8)
        if formatsJSON, !truncated, let utf8, let pretty = try? APIJSONFormatting.pretty(utf8) {
            text = pretty
            isFormattedJSON = true
        } else if !data.contains(0) {
            // A truncated UTF-8 response may end partway through one scalar.
            text = utf8 ?? String(decoding: data, as: UTF8.self)
        }
    }
}

/// Indexes the lines of an already formatted JSON document without reserializing its values.
struct APIJSONFoldDocument: Sendable {
    struct Block: Sendable {
        let endLine: Int
        let count: Int
        let isArray: Bool
        func summary(locale: Locale) -> String {
            WorkbenchLocalization.string(isArray ? "\(count) 个元素" : "\(count) 个字段", locale: locale)
        }
    }

    struct Projection: Sendable {
        let text: String
        /// Zero-based source line for each displayed line; nil represents the identity mapping.
        let sourceLines: [Int]?
    }

    private struct Frame {
        let line: Int
        let isArray: Bool
        var commas = 0
    }

    let source: String
    private let lines: [Substring]
    let blocks: [Int: Block]
    var lineCount: Int { lines.count }

    init(_ source: String) {
        self.source = source
        lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        var blocks: [Int: Block] = [:]
        var stack: [Frame] = []
        var line = 0
        var inString = false
        var escaped = false
        var previous: UInt8 = 0
        var scanned = 0
        for byte in source.utf8 {
            scanned &+= 1
            if (scanned & 0xFFFF) == 0, Task.isCancelled {
                break
            }
            if inString {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { inString = false }
                continue
            }
            switch byte {
            case 10: line += 1
            case 34: inString = true
            case 91, 123: stack.append(Frame(line: line, isArray: byte == 91))
            case 44:
                if !stack.isEmpty { stack[stack.count - 1].commas += 1 }
            case 93, 125:
                // Empty containers stay on one line. Only multiline groups need a disclosure control.
                if let frame = stack.popLast(), frame.line < line, frame.isArray == (byte == 93) {
                    blocks[frame.line] = Block(endLine: line, count: frame.commas + (previous == 44 ? 0 : 1), isArray: frame.isArray)
                }
            default: break
            }
            if byte != 9 && byte != 10 && byte != 13 && byte != 32 { previous = byte }
        }
        self.blocks = Task.isCancelled ? [:] : blocks
    }

    func project(_ folded: Set<Int>, locale: Locale = .current) -> Projection {
        guard !folded.isEmpty else { return Projection(text: source, sourceLines: nil) }
        var text = ""
        var sourceLines: [Int] = []
        var line = 0
        while line < lines.count {
            if !sourceLines.isEmpty { text.append("\n") }
            sourceLines.append(line)
            text.append(contentsOf: lines[line])
            if folded.contains(line), let block = blocks[line] {
                let ending = lines[block.endLine].drop(while: \.isWhitespace)
                text.append("…")
                text.append(contentsOf: ending)
                text.append("   \(block.summary(locale: locale))")
                line = block.endLine + 1
            } else { line += 1 }
        }
        return Projection(text: text, sourceLines: sourceLines)
    }
}

/// Real-time bidirectional sync between the URL address bar (`APIRequest.url`) and Query Parameters table (`APIRequest.query`).
enum APIQueryURLSync {
    static func splitURL(_ rawURL: String) -> HTTPQueryURLSync.SplitURL {
        HTTPQueryURLSync.splitURL(rawURL)
    }

    static func baseURLIsBlank(_ rawURL: String) -> Bool {
        HTTPQueryURLSync.baseURLIsBlank(rawURL)
    }

    private static func toSyncRow(_ field: APIField) -> HTTPQueryURLSync.QueryRow {
        HTTPQueryURLSync.QueryRow(
            id: field.id,
            enabled: field.enabled,
            key: field.key,
            value: field.value,
            secret: field.secret,
            hasFile: field.filePath != nil,
            note: field.note
        )
    }

    static func applyQueryToURL(currentURL: String, query: [APIField]) -> String {
        HTTPQueryURLSync.applyQueryToURL(currentURL: currentURL, query: query.map(toSyncRow))
    }

    static func mergeURLIntoQuery(url: String, existingQuery: [APIField]) -> [APIField] {
        let byID = Dictionary(uniqueKeysWithValues: existingQuery.map { ($0.id, $0) })
        let merged = HTTPQueryURLSync.mergeURLIntoQuery(url: url, existingQuery: existingQuery.map(toSyncRow))
        return merged.map { row in
            if var existing = byID[row.id] {
                existing.enabled = row.enabled
                existing.key = row.key
                existing.value = row.value
                return existing
            }
            return APIField(id: row.id, enabled: row.enabled, key: row.key, value: row.value,
                            secret: row.secret, note: row.note)
        }
    }

    static func normalizeRequest(_ request: APIRequest) -> APIRequest {
        var next = request
        if !next.query.isEmpty {
            let syncedURL = applyQueryToURL(currentURL: next.url, query: next.query)
            if next.url != syncedURL {
                next.url = syncedURL
            }
        } else if let q = splitURL(next.url).query, !q.isEmpty {
            next.query = mergeURLIntoQuery(url: next.url, existingQuery: [])
        }
        return next
    }

    static func encodeDisplayQueryPart(_ raw: String, isKey: Bool) -> String {
        HTTPQueryURLSync.encodeDisplayQueryPart(raw, isKey: isKey)
    }

    static func decodeQueryPartForgiving(_ slice: Substring) -> String {
        HTTPQueryURLSync.decodeQueryPartForgiving(slice)
    }
}

struct APIField: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var enabled = true
    var key = ""
    var value = ""
    var secret = false
    var filePath: String? = nil
    var note: String? = nil
    /// cURL `-H 'Name:'` suppresses a header, while `-H 'Name;'` sends an empty value.
    var suppressesHeader: Bool? = nil
    var usesLiteralHeaderValue: Bool? = nil
    /// Postman declares custom credential header names separately from the literal header rows.
    /// Keep that hint for redaction without changing how the row is edited or sent.
    var isCredentialHeader: Bool? = nil

    var isEmpty: Bool { key.isEmpty && value.isEmpty && filePath == nil }

    init(id: UUID = UUID(), enabled: Bool = true, key: String = "", value: String = "",
         secret: Bool = false, filePath: String? = nil, note: String? = nil,
         suppressesHeader: Bool? = nil, usesLiteralHeaderValue: Bool? = nil,
         isCredentialHeader: Bool? = nil) {
        self.id = id
        self.enabled = enabled
        self.key = key
        self.value = value
        self.secret = secret
        self.filePath = filePath
        self.note = note
        self.suppressesHeader = suppressesHeader
        self.usesLiteralHeaderValue = usesLiteralHeaderValue
        self.isCredentialHeader = isCredentialHeader
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        key = try c.decodeIfPresent(String.self, forKey: .key) ?? ""
        value = try c.decodeIfPresent(String.self, forKey: .value) ?? ""
        secret = try c.decodeIfPresent(Bool.self, forKey: .secret) ?? false
        filePath = try c.decodeIfPresent(String.self, forKey: .filePath)
        note = try c.decodeIfPresent(String.self, forKey: .note)
        suppressesHeader = try c.decodeIfPresent(Bool.self, forKey: .suppressesHeader)
        usesLiteralHeaderValue = try c.decodeIfPresent(Bool.self, forKey: .usesLiteralHeaderValue)
        isCredentialHeader = try c.decodeIfPresent(Bool.self, forKey: .isCredentialHeader)
    }
}

enum APIAuthKind: String, CaseIterable, Codable, Sendable {
    case none, basic, bearer, apiKey, inherit
    var title: LocalizedStringResource {
        switch self { case .none: "无认证"; case .basic: "Basic"; case .bearer: "Bearer"; case .apiKey: "API Key"; case .inherit: "继承集合" }
    }
}
struct APIAuth: Codable, Equatable, Sendable {
    var kind: APIAuthKind = .none
    var username = ""
    var key = ""
    var inQuery = false
    var secretID: UUID? = nil

    init(kind: APIAuthKind = .none, username: String = "", key: String = "",
         inQuery: Bool = false, secretID: UUID? = nil) {
        self.kind = kind
        self.username = username
        self.key = key
        self.inQuery = inQuery
        self.secretID = secretID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decodeIfPresent(APIAuthKind.self, forKey: .kind) ?? .none
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        key = try c.decodeIfPresent(String.self, forKey: .key) ?? ""
        inQuery = try c.decodeIfPresent(Bool.self, forKey: .inQuery) ?? false
        secretID = try c.decodeIfPresent(UUID.self, forKey: .secretID)
    }
}

enum APIBodyKind: String, CaseIterable, Codable, Sendable {
    case none, json, text, form, multipart, graphQL
    var title: LocalizedStringResource {
        switch self { case .none: "无正文"; case .json: "JSON"; case .text: "文本"; case .form: "表单"; case .multipart: "Multipart"; case .graphQL: "GraphQL" }
    }
}

struct APIRequest: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name = WorkbenchLocalization.string("未命名请求")
    var method = "GET"
    var url = ""
    var query: [APIField] = []
    var headers: [APIField] = []
    var auth: APIAuth = .init(kind: .inherit)
    var bodyKind: APIBodyKind = .none
    var body = ""
    var form: [APIField] = []
    var timeout: Double = 30
    var followsRedirects = false
    var graphQLVariables = "{}"
    var assertions: [APIAssertion] = []
    var extractions: [APIExtraction] = []
    var crossStackAssertions: [APICrossStackAssertion] = []
    var environmentID: UUID? = nil
    var sshProfileID: UUID? = nil
    var k8sTunnel: K8sTunnelTarget? = nil
    var preRequestAuth: APIPreRequestAuthConfig? = nil
    var grpcConfig: GRPCRequestConfig? = nil
    var protocolModeRaw: String? = nil
    var insecureSkipTLSVerify: Bool = false
    var customCAPEM: String? = nil
    /// Non-nil for Postman imports. Declared API key names are redaction hints, not active authentication.
    var postmanCredentialKeys: Set<String>? = nil

    init(id: UUID = UUID(),
         name: String = WorkbenchLocalization.string("未命名请求"),
         method: String = "GET",
         url: String = "",
         query: [APIField] = [],
         headers: [APIField] = [],
         auth: APIAuth = .init(kind: .inherit),
         bodyKind: APIBodyKind = .none,
         body: String = "",
         form: [APIField] = [],
         timeout: Double = 30,
         followsRedirects: Bool = false,
         graphQLVariables: String = "{}",
         assertions: [APIAssertion] = [],
         extractions: [APIExtraction] = [],
         crossStackAssertions: [APICrossStackAssertion] = [],
         environmentID: UUID? = nil,
         sshProfileID: UUID? = nil,
         k8sTunnel: K8sTunnelTarget? = nil,
         preRequestAuth: APIPreRequestAuthConfig? = nil,
         grpcConfig: GRPCRequestConfig? = nil,
         protocolModeRaw: String? = nil,
         insecureSkipTLSVerify: Bool = false,
         customCAPEM: String? = nil,
         postmanCredentialKeys: Set<String>? = nil) {
        self.id = id
        self.name = name
        self.method = method
        self.url = url
        self.query = query
        self.headers = headers
        self.auth = auth
        self.bodyKind = bodyKind
        self.body = body
        self.form = form
        self.timeout = timeout
        self.followsRedirects = followsRedirects
        self.graphQLVariables = graphQLVariables
        self.assertions = assertions
        self.extractions = extractions
        self.crossStackAssertions = crossStackAssertions
        self.environmentID = environmentID
        self.sshProfileID = sshProfileID
        self.k8sTunnel = k8sTunnel
        self.preRequestAuth = preRequestAuth
        self.grpcConfig = grpcConfig
        self.protocolModeRaw = protocolModeRaw
        self.insecureSkipTLSVerify = insecureSkipTLSVerify
        self.customCAPEM = customCAPEM
        self.postmanCredentialKeys = postmanCredentialKeys
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? WorkbenchLocalization.string("未命名请求")
        method = try c.decodeIfPresent(String.self, forKey: .method) ?? "GET"
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        query = try c.decodeIfPresent([APIField].self, forKey: .query) ?? []
        headers = try c.decodeIfPresent([APIField].self, forKey: .headers) ?? []
        auth = try c.decodeIfPresent(APIAuth.self, forKey: .auth) ?? .init(kind: .inherit)
        bodyKind = try c.decodeIfPresent(APIBodyKind.self, forKey: .bodyKind) ?? .none
        body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
        form = try c.decodeIfPresent([APIField].self, forKey: .form) ?? []
        timeout = try c.decodeIfPresent(Double.self, forKey: .timeout) ?? 30
        followsRedirects = try c.decodeIfPresent(Bool.self, forKey: .followsRedirects) ?? false
        graphQLVariables = try c.decodeIfPresent(String.self, forKey: .graphQLVariables) ?? "{}"
        assertions = try c.decodeIfPresent([APIAssertion].self, forKey: .assertions) ?? []
        extractions = try c.decodeIfPresent([APIExtraction].self, forKey: .extractions) ?? []
        crossStackAssertions = try c.decodeIfPresent([APICrossStackAssertion].self, forKey: .crossStackAssertions) ?? []
        environmentID = try c.decodeIfPresent(UUID.self, forKey: .environmentID)
        sshProfileID = try c.decodeIfPresent(UUID.self, forKey: .sshProfileID)
        k8sTunnel = try c.decodeIfPresent(K8sTunnelTarget.self, forKey: .k8sTunnel)
        preRequestAuth = try c.decodeIfPresent(APIPreRequestAuthConfig.self, forKey: .preRequestAuth)
        grpcConfig = try c.decodeIfPresent(GRPCRequestConfig.self, forKey: .grpcConfig)
        protocolModeRaw = try c.decodeIfPresent(String.self, forKey: .protocolModeRaw)
        insecureSkipTLSVerify = try c.decodeIfPresent(Bool.self, forKey: .insecureSkipTLSVerify) ?? false
        customCAPEM = try c.decodeIfPresent(String.self, forKey: .customCAPEM)
        postmanCredentialKeys = try c.decodeIfPresent(Set<String>.self, forKey: .postmanCredentialKeys)
    }

    func asHTTP() throws -> Self {
        guard bodyKind == .graphQL else { return self }
        var result = self
        let variables = try? JSONSerialization.jsonObject(with: Data(graphQLVariables.utf8))
        guard let variables = variables as? [String: Any], !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw APIProblem(localized: "请输入 GraphQL 查询和有效的 JSON 变量对象。")
        }
        result.method = "POST"
        result.bodyKind = .json
        result.body = String(decoding: try JSONSerialization.data(withJSONObject: ["query": body, "variables": variables]), as: UTF8.self)
        return result
    }
}

struct APICollection: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var requests: [APIRequest] = []
    var folders: [APICollection] = []
    var auth: APIAuth = .init()

    init(id: UUID = UUID(), name: String, requests: [APIRequest] = [],
         folders: [APICollection] = [], auth: APIAuth = .init()) {
        self.id = id
        self.name = name
        self.requests = requests
        self.folders = folders
        self.auth = auth
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        requests = try c.decodeIfPresent([APIRequest].self, forKey: .requests) ?? []
        folders = try c.decodeIfPresent([APICollection].self, forKey: .folders) ?? []
        auth = try c.decodeIfPresent(APIAuth.self, forKey: .auth) ?? .init()
    }

    func flattened(inherited: APIAuth = .init()) -> [(APIRequest, APIAuth)] {
        let effective = auth.kind == .inherit ? inherited : auth
        return requests.map { ($0, effective) } + folders.flatMap { $0.flattened(inherited: effective) }
    }

    mutating func store(_ request: APIRequest, moveTo target: UUID?) -> Bool {
        if id == target {
            guard let index = requests.firstIndex(where: { $0.id == request.id }) else { requests.append(request); return true }
            requests[index] = request
            return true
        }
        if target == nil, let index = requests.firstIndex(where: { $0.id == request.id }) {
            requests[index] = request
            return true
        }
        for index in folders.indices where folders[index].store(request, moveTo: target) { return true }
        return false
    }

    func collection(_ id: UUID) -> Self? {
        if self.id == id { return self }
        for folder in folders { if let match = folder.collection(id) { return match } }
        return nil
    }

    mutating func replaceDetails(_ changed: Self, depth: Int = 0) throws -> Bool {
        if id == changed.id {
            name = changed.name
            auth = changed.auth
            for folder in changed.folders where !folders.contains(where: { $0.id == folder.id }) {
                guard depth < 12 else { throw APIProblem(localized: "文件夹最多支持 12 层。") }
                folders.append(folder)
            }
            return true
        }
        for index in folders.indices {
            if try folders[index].replaceDetails(changed, depth: depth + 1) { return true }
        }
        return false
    }

    mutating func remove(_ id: UUID) {
        requests.removeAll { $0.id == id }
        for index in folders.indices { folders[index].remove(id) }
    }

    static func removeGroup(_ id: UUID, from groups: inout [Self]) -> Bool {
        if let index = groups.firstIndex(where: { $0.id == id }) {
            groups.remove(at: index)
            return true
        }
        for index in groups.indices {
            if removeGroup(id, from: &groups[index].folders) { return true }
        }
        return false
    }
}

struct APIEnvironment: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var variables: [APIField] = []
    var sshProfileID: UUID? = nil
    var environmentTier: EnvironmentTier? = nil

    init(id: UUID = UUID(), name: String, variables: [APIField] = [],
         sshProfileID: UUID? = nil, environmentTier: EnvironmentTier? = nil) {
        self.id = id
        self.name = name
        self.variables = variables
        self.sshProfileID = sshProfileID
        self.environmentTier = environmentTier
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        variables = try c.decodeIfPresent([APIField].self, forKey: .variables) ?? []
        sshProfileID = try c.decodeIfPresent(UUID.self, forKey: .sshProfileID)
        environmentTier = try c.decodeIfPresent(EnvironmentTier.self, forKey: .environmentTier)
    }

    func resolved() throws -> [String: String] {
        var result: [String: String] = [:]
        for variable in variables where variable.enabled && !variable.key.isEmpty {
            guard result[variable.key] == nil else { throw APIProblem(localized: "当前环境有重名变量，请删除重复项。") }
            if variable.secret {
                result[variable.key] = try APISecrets.read(variable.id)
            } else { result[variable.key] = variable.value }
        }
        return result
    }
}

struct APIHistoryEntry: Codable, Identifiable, Sendable {
    var id = UUID()
    var date = Date()
    let requestID: UUID
    let method: String
    let label: String
    let status: Int

    // Translate only the generated placeholders at display time. The archived route stays unchanged.
    func displayLabel(locale: Locale) -> String {
        switch label {
        case "变量地址请求": WorkbenchLocalization.string("变量地址请求", locale: locale)
        case "HTTP 请求": WorkbenchLocalization.string("HTTP 请求", locale: locale)
        default: label
        }
    }

    init(request: APIRequest, status: Int) {
        requestID = request.id
        method = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"].contains(request.method) ? request.method : "HTTP"
        // The history only retains a local request ID and a redacted route. Query, URL credentials,
        // resolved variables, headers, request bodies and response bodies never enter history.
        if request.url.contains("{{") { label = "变量地址请求" }
        else if var components = URLComponents(string: request.url), components.host != nil {
            components.user = nil; components.password = nil; components.path = ""; components.query = nil; components.fragment = nil
            label = String((components.string ?? "HTTP 请求").prefix(300))
        } else { label = "HTTP 请求" }
        self.status = status
    }
}

private struct APIArchive: Codable {
    var version = 1
    var collections: [APICollection] = [.init(name: WorkbenchLocalization.string("我的请求"))]
    var environments: [APIEnvironment] = [
        .init(name: WorkbenchLocalization.string("开发")),
        .init(name: WorkbenchLocalization.string("测试")),
        .init(name: WorkbenchLocalization.string("生产")),
    ]
    var history: [APIHistoryEntry] = []

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        collections = try c.decodeIfPresent([APICollection].self, forKey: .collections) ?? [.init(name: WorkbenchLocalization.string("我的请求"))]
        environments = try c.decodeIfPresent([APIEnvironment].self, forKey: .environments) ?? [
            .init(name: WorkbenchLocalization.string("开发")),
            .init(name: WorkbenchLocalization.string("测试")),
            .init(name: WorkbenchLocalization.string("生产")),
        ]
        history = try c.decodeIfPresent([APIHistoryEntry].self, forKey: .history) ?? []
    }
}

@MainActor @Observable
final class APILibrary {
    static let shared = APILibrary()
    private var archive = APIArchive()
    private let location: URL?
    private(set) var failure: LocalizedStringResource?
    var collections: [APICollection] { archive.collections }
    var environments: [APIEnvironment] { archive.environments }
    var history: [APIHistoryEntry] { archive.history }
    // Never encode replay drafts in APIArchive. Keep only a small, recent window in memory.
    private var replayDrafts: [UUID: APIRequest] = [:]
    private static let replayLimit = 32
    private static let maxBytes = 12 * 1024 * 1024

    init(location: URL? = nil) {
        self.location = location ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("FastShell/API", isDirectory: true).appendingPathComponent("library.json")
        guard let file = self.location, FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let data = try FileHandle(forReadingFrom: file).read(upToCount: Self.maxBytes + 1) ?? Data()
            guard data.count <= Self.maxBytes else { throw APIProblem(localized: "请求集合超过大小限制。") }
            let archive = try JSONDecoder().decode(APIArchive.self, from: data)
            guard archive.version == 1 else { throw APIProblem(localized: "此请求目录版本不受支持。") }
            self.archive = archive
        } catch { failure = "无法读取本地 API 目录，已禁止覆盖原文件。" }
    }

    func environment(_ id: UUID?) -> APIEnvironment? { environments.first { $0.id == id } }
    func request(_ id: UUID) -> (APIRequest, APIAuth)? {
        collections.lazy.flatMap { $0.flattened() }.first { $0.0.id == id }
    }
    func save(_ request: APIRequest, collection id: UUID? = nil) throws {
        var next = archive
        let existing = next.collections.contains { $0.flattened().contains(where: { $0.0.id == request.id }) }
        if id != nil { for index in next.collections.indices { next.collections[index].remove(request.id) } }
        let stored = Self.storageCopy(request)
        if id != nil || existing {
            for index in next.collections.indices {
                if next.collections[index].store(stored, moveTo: id) { try persist(next); return }
            }
            if id != nil { throw APIProblem(localized: "所选集合或文件夹已不存在。") }
        }
        if next.collections.isEmpty { next.collections = [.init(name: WorkbenchLocalization.string("我的请求"))] }
        next.collections[0].requests.append(stored)
        try persist(next)
    }

    func importCollection(_ collection: APICollection) throws {
        var next = archive
        next.collections.append(Self.storageCopy(collection))
        try persist(next)
    }

    func mergeCollectionIncrementally(existingID: UUID, incoming: APICollection) throws -> (added: Int, updated: Int) {
        var next = archive
        guard let idx = next.collections.firstIndex(where: { $0.id == existingID }) else {
            next.collections.append(Self.storageCopy(incoming))
            try persist(next)
            return (incoming.flattened().count, 0)
        }
        var target = next.collections[idx]
        var added = 0
        var updated = 0

        func mergeKey(for req: APIRequest) -> String {
            var route = req.url.trimmingCharacters(in: .whitespacesAndNewlines)
            if let q = route.firstIndex(of: "?") { route = String(route[..<q]) }
            if route.hasPrefix("{{") {
                if let close = route.range(of: "}}") {
                    route = String(route[close.upperBound...])
                }
            } else if let comps = URLComponents(string: route), comps.host != nil {
                route = comps.path
            }
            if !route.hasPrefix("/") { route = "/" + route }
            let normPath = route
                .replacingOccurrences(of: #"\{\{[A-Za-z0-9_.-]+\}\}"#, with: "{*}", options: .regularExpression)
                .replacingOccurrences(of: #"\{[A-Za-z0-9_.-]+\}"#, with: "{*}", options: .regularExpression)
            return "\(req.method.uppercased()) \(normPath)"
        }

        func mergeRequestList(_ incomingReqs: [APIRequest], into list: inout [APIRequest]) {
            for inc in incomingReqs {
                let key = mergeKey(for: inc)
                if let hitIdx = list.firstIndex(where: { mergeKey(for: $0) == key }) {
                    var merged = inc
                    let old = list[hitIdx]
                    merged.id = old.id
                    merged.assertions = old.assertions
                    merged.extractions = old.extractions
                    merged.crossStackAssertions = old.crossStackAssertions
                    merged.preRequestAuth = old.preRequestAuth ?? inc.preRequestAuth
                    merged.sshProfileID = old.sshProfileID ?? inc.sshProfileID
                    merged.k8sTunnel = old.k8sTunnel ?? inc.k8sTunnel
                    if old.auth.kind != .inherit && old.auth.kind != .none {
                        merged.auth = old.auth
                    }
                    list[hitIdx] = Self.storageCopy(merged)
                    updated += 1
                } else {
                    list.append(Self.storageCopy(inc))
                    added += 1
                }
            }
        }

        mergeRequestList(incoming.requests, into: &target.requests)
        for incFolder in incoming.folders {
            if let fIdx = target.folders.firstIndex(where: { $0.name == incFolder.name }) {
                mergeRequestList(incFolder.requests, into: &target.folders[fIdx].requests)
            } else {
                target.folders.append(Self.storageCopy(incFolder))
                added += incFolder.flattened().count
            }
        }

        next.collections[idx] = target
        try persist(next)
        return (added, updated)
    }
    func remove(_ request: UUID) throws {
        var next = archive
        for index in next.collections.indices { next.collections[index].remove(request) }
        try persist(next)
    }
    func removeCollection(_ id: UUID) throws {
        var next = archive
        guard APICollection.removeGroup(id, from: &next.collections) else { return }
        try persist(next)
    }

    func saveEnvironment(_ environment: APIEnvironment) throws {
        var next = archive
        var safe = environment
        for index in safe.variables.indices where safe.variables[index].secret { safe.variables[index].value = "" }
        if let index = next.environments.firstIndex(where: { $0.id == safe.id }) { next.environments[index] = safe }
        else { next.environments.append(safe) }
        try persist(next)
    }

    @discardableResult
    func applyExtractedVariables(_ extracted: [String: String], to environmentID: UUID) throws -> String? {
        guard !extracted.isEmpty, var target = environment(environmentID) else { return nil }
        for key in extracted.keys.sorted() {
            guard let value = extracted[key] else { continue }
            if let index = target.variables.firstIndex(where: { $0.enabled && $0.key == key })
                ?? target.variables.firstIndex(where: { $0.key == key }) {
                target.variables[index].enabled = true
                if target.variables[index].secret {
                    if value.isEmpty { try APISecrets.remove(target.variables[index].id) }
                    else { try APISecrets.put(value, at: target.variables[index].id) }
                    target.variables[index].value = ""
                } else {
                    target.variables[index].value = value
                }
            } else {
                target.variables.append(APIField(enabled: true, key: key, value: value))
            }
        }
        try saveEnvironment(target)
        return target.name
    }
    func collection(_ id: UUID) -> APICollection? { collections.lazy.compactMap { $0.collection(id) }.first }
    func saveCollectionDetails(_ changed: APICollection) throws {
        var next = archive
        let stored = Self.storageCopy(changed)
        for index in next.collections.indices {
            if try next.collections[index].replaceDetails(stored) { try persist(next); return }
        }
        throw APIProblem(localized: "集合已不存在。")
    }
    enum HistorySource { case draft, saved, unavailable }

    func historySource(_ entry: APIHistoryEntry) -> HistorySource {
        if replayDrafts[entry.id] != nil { return .draft }
        return request(entry.requestID) == nil ? .unavailable : .saved
    }

    func restore(_ entry: APIHistoryEntry) -> APIRequest? {
        var draft: APIRequest
        if let snapshot = replayDrafts[entry.id] { draft = snapshot }
        else if let (saved, inheritedAuth) = request(entry.requestID) {
            draft = saved
            if draft.auth.kind == .inherit { draft.auth = inheritedAuth }
        } else { return nil }
        // History never selects or replaces an existing tab or saved request.
        draft.id = UUID()
        return draft
    }

    func record(_ request: APIRequest, environmentID: UUID?, inheritedAuth: APIAuth, status: Int) throws {
        var next = archive
        let entry = APIHistoryEntry(request: request, status: status)
        next.history.insert(entry, at: 0)
        if next.history.count > 200 { next.history.removeLast(next.history.count - 200) }
        try persist(next)
        let retained = Set(next.history.prefix(Self.replayLimit).map(\.id))
        replayDrafts = replayDrafts.filter { retained.contains($0.key) }
        // Explicit collection saves are not the policy for automatic history snapshots.
        // Do not retain recognizable credentials or upload paths, even in the in-memory replay cache.
        guard APIInterchangePolicy.requestSize(request) <= APIInterchangePolicy.byteLimit,
              !Self.containsRecognizablePrivateData(request, inheritedAuth: inheritedAuth),
              !request.form.contains(where: { $0.filePath != nil }),
              Self.canCachePostmanDraft(request) else { return }
        var snapshot = request
        snapshot.environmentID = environmentID
        if snapshot.auth.kind == .inherit { snapshot.auth = inheritedAuth }
        replayDrafts[entry.id] = snapshot
    }

    func clearHistory() throws {
        var next = archive; next.history = []; try persist(next)
        replayDrafts.removeAll()
    }

    private static func storageCopy(_ collection: APICollection) -> APICollection {
        var result = collection
        result.requests = collection.requests.map { storageCopy($0) }
        result.folders = collection.folders.map { storageCopy($0) }
        return result
    }
    private static func storageCopy(_ request: APIRequest) -> APIRequest {
        var result = request
        for index in result.form.indices where result.form[index].filePath != nil {
            result.form[index].filePath = nil
            result.form[index].enabled = false
        }
        return result
    }

    private static func canCachePostmanDraft(_ request: APIRequest) -> Bool {
        guard let keys = request.postmanCredentialKeys else { return true }
        // Raw imports can contain credentials in opaque text or in duplicate JSON members discarded by a parser.
        // History can reopen the explicitly saved request without retaining this body in a replay snapshot.
        if (request.bodyKind == .json || request.bodyKind == .text), !request.body.isEmpty { return false }
        return !(request.query + request.form).contains { APIInterchangePolicy.sensitiveField($0, keys: keys) }
    }

    static func containsRecognizablePrivateData(_ request: APIRequest, inheritedAuth: APIAuth = .init()) -> Bool {
        let components = URLComponents(string: request.url)
        if components?.user != nil || components?.password != nil { return true }
        let authKeys = APIInterchangePolicy.credentialKeys(request.auth.kind == .inherit ? inheritedAuth : request.auth)
            .union(request.postmanCredentialKeys ?? [])
        if request.headers.contains(where: {
            APIInterchangePolicy.sensitiveHeader($0, keys: authKeys) && !isSecretReference($0.value)
        }) { return true }
        if (request.query + request.form).contains(where: {
            (sensitive($0.key) || authKeys.contains($0.key.lowercased())) && !isSecretReference($0.value)
        }) { return true }
        if components?.queryItems?.contains(where: {
            (sensitive($0.name) || authKeys.contains($0.name.lowercased())) && !isSecretReference($0.value ?? "")
        }) == true { return true }
        let raw: String
        switch request.bodyKind {
        case .json, .text: raw = request.body
        case .graphQL: raw = request.graphQLVariables
        default: return false
        }
        guard let json = try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: .fragmentsAllowed) else { return false }
        return containsLiteralSecret(json)
    }
    private static func isSecretReference(_ value: String) -> Bool {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || text.range(of: #"^(?:(?:Basic|Bearer) )?\{\{[A-Za-z0-9_.-]{1,128}\}\}$"#,
                                          options: [.regularExpression, .caseInsensitive]) != nil
    }
    private static func containsLiteralSecret(_ value: Any, depth: Int = 0) -> Bool {
        guard depth <= 32 else { return true }
        if let map = value as? [String: Any] {
            return map.contains { key, item in
                if sensitive(key), !(item is NSNull) { return (item as? String).map { !isSecretReference($0) } ?? true }
                return containsLiteralSecret(item, depth: depth + 1)
            }
        }
        if let array = value as? [Any] { return array.contains { containsLiteralSecret($0, depth: depth + 1) } }
        return false
    }
    static func sensitive(_ key: String) -> Bool {
        let key = key.lowercased().filter { $0.isLetter || $0.isNumber }
        return ["authorization", "proxyauthorization", "cookie", "setcookie", "key", "apikey", "token", "accesstoken", "refreshtoken", "idtoken", "password", "passwd", "secret", "clientsecret", "signature"].contains(key)
            || key.hasSuffix("token") || key.hasSuffix("apikey") || key.hasSuffix("secret")
    }
    private func persist(_ next: APIArchive) throws {
        guard failure == nil, let location else { throw APIProblem(localized: "无法写入本地 API 目录。") }
        guard next.collections.count <= 100, next.environments.count <= 50 else { throw APIProblem(localized: "已达到本地集合或环境数量上限。") }
        let bytes = try JSONEncoder().encode(next)
        guard bytes.count <= Self.maxBytes else { throw APIProblem(localized: "本地 API 目录已达到 12 MiB 上限，请清理不用的请求。") }
        let folder = location.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try bytes.write(to: location, options: .atomic)
        archive = next
    }
}

enum APISecrets {
    private static let service = "com.fastshell.workbench.api"
    private static func attributes(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: id.uuidString, kSecAttrSynchronizable as String: false]
    }
    static func read(_ id: UUID) throws -> String? {
        var query = attributes(id)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = KeychainInteraction.serialized { SecItemCopyMatching(query as CFDictionary, &value) }
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = value as? Data, let text = String(data: bytes, encoding: .utf8) else {
            throw APIProblem(localized: "无法读取钥匙串中的 API 凭据。")
        }
        return text
    }
    static func put(_ value: String, at id: UUID) throws {
        let data = Data(value.utf8)
        guard !data.isEmpty, data.count <= 32_768 else { throw APIProblem(localized: "凭据为空或超出长度限制。") }
        let query = attributes(id)
        let change = [kSecValueData as String: data]
        let status = KeychainInteraction.serialized {
            let update = SecItemUpdate(query as CFDictionary, change as CFDictionary)
            if update == errSecItemNotFound {
                return SecItemAdd(query.merging(change) { old, _ in old } as CFDictionary, nil)
            }
            return update
        }
        guard status == errSecSuccess else { throw APIProblem(localized: "无法保存 API 凭据到钥匙串。") }
    }
    static func remove(_ id: UUID) throws {
        let status = KeychainInteraction.serialized { SecItemDelete(attributes(id) as CFDictionary) }
        guard status == errSecSuccess || status == errSecItemNotFound else { throw APIProblem(localized: "无法删除钥匙串中的 API 凭据。") }
    }
}
