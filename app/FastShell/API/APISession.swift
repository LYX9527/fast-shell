import Foundation
import Observation
import WorkbenchConnectors

@MainActor @Observable
final class APITabs {
    private(set) var tabs: [UUID: APISession] = [:]
    var activeEnvironmentID: UUID?

    func open(_ request: APIRequest) -> Bool {
        if let existing = tabs[request.id] {
            if let env = existing.environmentID { activeEnvironmentID = env }
            return true
        }
        guard tabs.count < 8 else { return false }
        let session = APISession(request, fallbackEnvironmentID: activeEnvironmentID)
        if let env = session.environmentID { activeEnvironmentID = env }
        session.didSelectEnvironment = { [weak self] id in self?.activeEnvironmentID = id }
        tabs[request.id] = session
        return true
    }
    func close(_ id: UUID) { tabs.removeValue(forKey: id)?.cancel() }
    func closeAll() { for id in Array(tabs.keys) { close(id) } }
}

@MainActor @Observable
final class APISession {
    struct CompletedExchange: Sendable {
        let timestamp: Date
        let method: String
        let displayRoute: String
        let statusCode: Int
        let elapsedMs: Int
        let routedViaSSHTunnel: Bool
        let redactedRequestSummary: String
        let redactedResponsePreview: String
    }

    static var onHTTPExchangeCompleted: (@MainActor (CompletedExchange) -> Void)?
    static private(set) var latestFailedExchange: CompletedExchange?

    var request: APIRequest
    private var baselineRequest: APIRequest
    var isDirty: Bool { request != baselineRequest }
    var displayTitle: String { isDirty ? "* \(request.name)" : request.name }

    func markSaved() {
        baselineRequest = request
    }

    func replaceBaselineAndRequest(_ updated: APIRequest) {
        let synced = APIQueryURLSync.normalizeRequest(updated)
        request = synced
        baselineRequest = synced
    }

    var environmentID: UUID? {
        didSet {
            if environmentID != oldValue { didSelectEnvironment?(environmentID) }
        }
    }
    @ObservationIgnored var didSelectEnvironment: ((UUID?) -> Void)?
    private(set) var response: APITransport.Response?
    private(set) var responseHistory: [APIResponseHistorySnapshot] = []
    private(set) var verdicts: [APIVerdict] = []
    private(set) var extractedKeys: [String] = []
    private(set) var updatedEnvironmentName: String?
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
    init(_ request: APIRequest, fallbackEnvironmentID: UUID? = nil) {
        let synced = APIQueryURLSync.normalizeRequest(request)
        self.request = synced
        self.baselineRequest = synced
        environmentID = synced.environmentID ?? fallbackEnvironmentID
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
        response = nil; verdicts = []; extractedKeys = []; updatedEnvironmentName = nil; notice = nil
        let id = begin()
        task = Task { [weak self] in
            guard let self else { return }
            defer { finish(id) }
            do {
                var envVars = try environment?.resolved() ?? [:]
                let effectiveSSH = request.sshProfileID ?? environment?.sshProfileID
                if let preAuth = request.preRequestAuth, preAuth.mode != .none {
                    let preVars = try await APIPreRequestTokenCoordinator.shared.resolveVariables(
                        config: preAuth,
                        library: library,
                        baseVariables: envVars,
                        fallbackSSH: effectiveSSH
                    )
                    envVars.merge(preVars) { _, new in new }
                }
                let result = try await execute(request, inherit: inherited, variables: envVars, sshProfileID: effectiveSSH)
                try Task.checkCancellation()
                guard generation == id else { return }
                response = result
                let historySnapshotLimit = 8 * 1024 * 1024
                let snapshotBody = result.body
                let snapshotTruncated = result.reachedDownloadLimit || snapshotBody.count > historySnapshotLimit
                let snapshotData = snapshotBody.count > historySnapshotLimit ? Data(snapshotBody.prefix(historySnapshotLimit)) : snapshotBody
                let previewText = await Task.detached(priority: .utility) {
                    APIResponseBodyPreview(data: snapshotData, truncated: snapshotTruncated, formatsJSON: true).text
                }.value
                guard generation == id else { return }
                let snapshot = APIResponseHistorySnapshot(
                    timestamp: Date(),
                    statusCode: result.statusCode,
                    elapsedMs: Int((result.elapsed * 1000).rounded()),
                    formattedText: previewText
                )
                responseHistory.insert(snapshot, at: 0)
                if responseHistory.count > 12 { responseHistory.removeLast(responseHistory.count - 12) }
                var allVerdicts = Self.check(request, result)
                var mergedVars = envVars
                do {
                    let extracted = try Self.extract(request, result)
                    extractedKeys = extracted.keys.sorted()
                    mergedVars.merge(extracted) { _, new in new }
                    if !extracted.isEmpty, let envID = environment?.id {
                        updatedEnvironmentName = try library.applyExtractedVariables(extracted, to: envID)
                    }
                } catch { notice = Self.messageResource(error) }
                if !request.crossStackAssertions.isEmpty {
                    let crossVerdicts = await APICrossStackContextRegistry.evaluate(
                        request.crossStackAssertions,
                        variables: mergedVars
                    )
                    guard generation == id else { return }
                    allVerdicts.append(contentsOf: crossVerdicts)
                }
                verdicts = allVerdicts
                Self.notifyCompletedExchange(request: request, inheritedAuth: inherited, response: result)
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
                        let effectiveSSH = request.sshProfileID ?? environment?.sshProfileID
                        let result = try await execute(request, inherit: inherited, variables: variables, sshProfileID: effectiveSSH)
                        try Task.checkCancellation()
                        guard generation == id else { return }
                        var checks = Self.check(request, result)
                        let names = (try? Self.extract(request, result)) ?? [:]
                        var candidateVars = variables
                        candidateVars.merge(names) { _, new in new }
                        if !request.crossStackAssertions.isEmpty {
                            let crossChecks = await APICrossStackContextRegistry.evaluate(
                                request.crossStackAssertions,
                                variables: candidateVars
                            )
                            checks.append(contentsOf: crossChecks)
                        }
                        let passed = checks.isEmpty ? (200..<400).contains(result.statusCode) : checks.allSatisfy(\.passed)
                        if passed { variables = candidateVars }
                        Self.notifyCompletedExchange(request: request, inheritedAuth: inherited, response: result)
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
    private func execute(_ request: APIRequest, inherit: APIAuth, variables: [String: String],
                         sshProfileID: UUID? = nil) async throws -> APITransport.Response {
        var resolved = try request.asHTTP()
        if resolved.auth.kind == .inherit { resolved.auth = inherit.kind == .inherit ? APIAuth() : inherit }
        let secret = try resolved.auth.secretID.flatMap(APISecrets.read)
        var prepared = try APITransport.prepare(resolved, environment: variables, authSecret: secret)
        if clientIdentity != nil, Origin(prepared.urlRequest.url) != identityOrigin {
            throw APIProblem(localized: "请求来源已改变，请移除客户端证书或重新为此来源选择证书。")
        }
        var tunnelLease: SSHTunnelBroker.Lease?
        var k8sLease: K8sTunnelBroker.Lease?
        defer {
            tunnelLease?.release()
            k8sLease?.release()
        }
        if let sshID = sshProfileID, let url = prepared.urlRequest.url, let host = url.host, !host.isEmpty {
            let isHTTPS = url.scheme?.lowercased() == "https"
            let remotePort = UInt16(exactly: url.port ?? (isHTTPS ? 443 : 80)) ?? (isHTTPS ? 443 : 80)
            do {
                let lease = try await SSHTunnelBroker.shared.acquire(
                    sshProfileID: sshID,
                    remoteHost: host,
                    remotePort: remotePort,
                    label: "API · \(host):\(remotePort)"
                )
                tunnelLease = lease
                prepared.tunnelLocalPort = lease.localPort
            } catch {
                throw APIProblem(error.localizedDescription)
            }
        } else if let k8sTarget = request.k8sTunnel,
                  !k8sTarget.targetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let store = APICrossStackContextRegistry.workspace?.store {
            do {
                let lease = try await K8sTunnelBroker.shared.acquire(target: k8sTarget, using: store)
                k8sLease = lease
                prepared.tunnelLocalPort = lease.localPort
            } catch {
                throw APIProblem(error.localizedDescription)
            }
        }
        return try await APITransport.send(prepared, cookieSession: useCookies ? cookies : nil, clientIdentity: clientIdentity)
    }

    private static func notifyCompletedExchange(request: APIRequest, inheritedAuth: APIAuth, response: APITransport.Response) {
        let route: String
        if var comps = URLComponents(string: request.url), let host = comps.host {
            comps.user = nil; comps.password = nil; comps.query = nil; comps.fragment = nil
            route = comps.path.isEmpty ? host : "\(host)\(comps.path)"
        } else {
            route = String(request.url.prefix(120))
        }
        let redactedCurl = (try? APIInterchange.copyCurl(request, inheritedAuth: inheritedAuth, preservingHeaders: false))
            ?? "\(request.method) \(route)"
        let rawResp = String(decoding: response.previewData.prefix(2048), as: UTF8.self)
        let redactedResp = redactPotentialSecrets(in: rawResp)
        let exchange = CompletedExchange(
            timestamp: Date(),
            method: request.method,
            displayRoute: String(route.prefix(140)),
            statusCode: response.statusCode,
            elapsedMs: Int((response.elapsed * 1000).rounded()),
            routedViaSSHTunnel: response.routedViaSSHTunnel,
            redactedRequestSummary: String(redactedCurl.prefix(1800)),
            redactedResponsePreview: redactedResp
        )
        if response.statusCode >= 400 {
            latestFailedExchange = exchange
        }
        onHTTPExchangeCompleted?(exchange)
    }

    private static func redactPotentialSecrets(in text: String) -> String {
        let pattern = #"(?i)("?(?:token|access_token|refresh_token|password|secret|api_key|apikey|authorization)"?\s*:\s*")([^"]+)(")"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1[REDACTED]$3")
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
