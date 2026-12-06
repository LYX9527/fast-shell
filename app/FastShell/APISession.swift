import Foundation
import Observation
import WorkbenchConnectors

@MainActor @Observable
final class APITabs {
    private(set) var tabs: [UUID: APISession] = [:]
    func open(_ request: APIRequest) -> Bool {
        if tabs[request.id] != nil { return true }
        guard tabs.count < 8 else { return false }
        tabs[request.id] = APISession(request)
        return true
    }
    func close(_ id: UUID) { tabs.removeValue(forKey: id)?.cancel() }
    func closeAll() { for id in Array(tabs.keys) { close(id) } }
}

@MainActor @Observable
final class APISession {
    var request: APIRequest
    var environmentID: UUID?
    private(set) var response: APITransport.Response?
    private(set) var verdicts: [APIVerdict] = []
    private(set) var extractedKeys: [String] = []
    var notice: LocalizedStringResource?
    var useCookies = false { didSet { if !useCookies { clearCookies() } } }
    private(set) var clientIdentity: APITransport.ClientIdentity?
    private var identityOrigin: Origin?
    private var cookies = APITransport.CookieSession()
    private(set) var running = false

    private struct Origin: Equatable {
        let host: String
        let port: Int
        init?(_ url: URL?) {
            guard let url, url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return nil }
            self.host = host
            self.port = url.port ?? 443
        }
    }
    func clearCookies() { cookies.clear(); cookies = APITransport.CookieSession() }
    func clearIdentity() { clientIdentity = nil; identityOrigin = nil }
    func setIdentity(_ identity: APITransport.ClientIdentity, in library: APILibrary) throws {
        var draft = APIRequest(url: request.url)
        draft.auth = .init()
        let prepared = try APITransport.prepare(draft, environment: library.environment(environmentID)?.resolved() ?? [:])
        guard let origin = Origin(prepared.urlRequest.url) else { throw APIProblem(localized: "先填写一个 HTTPS 请求地址，再选择证书。") }
        clientIdentity = identity
        identityOrigin = origin
    }
    private(set) var runRows: [APIRunRow] = []
    @ObservationIgnored private var task: Task<Void, Never>?
    private var generation = UUID()
    init(_ request: APIRequest) {
        self.request = request
        environmentID = request.environmentID
    }

    func cancel() {
        generation = UUID()
        task?.cancel(); task = nil
        if running { notice = "已取消。已发出的请求可能已在服务器执行。" }
        running = false
    }

    func send(in library: APILibrary) {
        guard !running else { return }
        let request = request
        let inherited = library.request(request.id)?.1 ?? APIAuth()
        let environment = library.environment(environmentID)
        response = nil; verdicts = []; extractedKeys = []; notice = nil
        let id = begin()
        task = Task { [weak self] in
            guard let self else { return }
            defer { finish(id) }
            do {
                let result = try await execute(request, inherit: inherited, variables: environment?.resolved() ?? [:])
                try Task.checkCancellation()
                guard generation == id else { return }
                response = result
                verdicts = Self.check(request, result)
                do { extractedKeys = try Self.extract(request, result).keys.sorted() }
                catch { notice = Self.messageResource(error) }
                do { try library.record(request, environmentID: environment?.id, inheritedAuth: inherited, status: result.statusCode) }
                catch { if notice == nil { notice = "已收到响应，但未能写入本地历史。" } }
            } catch { if generation == id && !Task.isCancelled { notice = Self.messageResource(error) } }
        }
    }

    func run(_ collection: APICollection, in library: APILibrary) {
        guard !running else { return }
        let requests = collection.flattened()
        guard (1...50).contains(requests.count) else { notice = "手动运行每次需要 1–50 个请求。"; return }
        let environment = library.environment(environmentID)
        runRows = []; notice = nil
        let id = begin()
        task = Task { [weak self] in
            guard let self else { return }
            defer { finish(id) }
            do {
                var variables = try environment?.resolved() ?? [:]
                for (request, inherited) in requests {
                    try Task.checkCancellation()
                    guard generation == id else { return }
                    do {
                        let result = try await execute(request, inherit: inherited, variables: variables)
                        try Task.checkCancellation()
                        guard generation == id else { return }
                        let checks = Self.check(request, result)
                        let passed = checks.isEmpty ? (200..<400).contains(result.statusCode) : checks.allSatisfy(\.passed)
                        let names = try passed ? Self.extract(request, result) : [:]
                        variables.merge(names) { _, new in new }
                        runRows.append(.init(name: request.name, caption: "HTTP \(result.statusCode)", passed: passed, verdicts: checks))
                        if !passed { notice = "断言未通过，已停止后续请求。"; break }
                    } catch {
                        guard generation == id && !Task.isCancelled else { return }
                        runRows.append(.init(name: request.name, caption: Self.message(error), passed: false, verdicts: []))
                        notice = "本次运行已停止，未发送剩余请求。"
                        break
                    }
                }
            } catch { if generation == id && !Task.isCancelled { notice = Self.messageResource(error) } }
        }
    }

    private func begin() -> UUID {
        generation = UUID(); running = true; return generation
    }
    private func finish(_ id: UUID) { if generation == id { running = false; task = nil } }
    private func execute(_ request: APIRequest, inherit: APIAuth, variables: [String: String]) async throws -> APITransport.Response {
        var resolved = try request.asHTTP()
        if resolved.auth.kind == .inherit { resolved.auth = inherit.kind == .inherit ? APIAuth() : inherit }
        let secret = try resolved.auth.secretID.flatMap(APISecrets.read)
        let prepared = try APITransport.prepare(resolved, environment: variables, authSecret: secret)
        if clientIdentity != nil, Origin(prepared.urlRequest.url) != identityOrigin {
            throw APIProblem(localized: "请求来源已改变，请移除客户端证书或重新为此来源选择证书。")
        }
        return try await APITransport.send(prepared, cookieSession: useCookies ? cookies : nil, clientIdentity: clientIdentity)
    }
    private static func check(_ request: APIRequest, _ response: APITransport.Response) -> [APIVerdict] {
        APIAssertions.evaluate(request.assertions, status: response.statusCode,
                               headers: response.headers.map { ($0.name, $0.value) }, body: response.body, elapsed: response.elapsed)
    }
    private static func extract(_ request: APIRequest, _ response: APITransport.Response) throws -> [String: String] {
        try APIAssertions.extract(request.extractions, body: response.body)
    }
    private static let genericError: LocalizedStringResource = "操作未完成，请检查设置、文件或连接。"

    private static func messageResource(_ error: Error) -> LocalizedStringResource {
        (error as? APIProblem)?.resource ?? genericError
    }

    static func message(_ error: Error, locale: Locale? = nil) -> String {
        if let problem = error as? APIProblem, problem.resource == nil { return problem.text }
        let resource = messageResource(error)
        return locale.map { WorkbenchLocalization.string(resource, locale: $0) } ?? WorkbenchLocalization.string(resource)
    }
}

struct APIRunRow: Identifiable {
    let id = UUID()
    let name: String
    let caption: String
    let passed: Bool
    let verdicts: [APIVerdict]
}
