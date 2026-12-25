import Foundation
import SwiftUI
import WorkbenchConnectors
import WorkbenchUI

// MARK: - Pre-Request Token Chain & OAuth2 Client Credentials Auto-Refresh

struct APIPreRequestAuthConfig: Codable, Equatable, Sendable {
    enum Mode: String, CaseIterable, Codable, Sendable {
        case none
        case oauth2ClientCredentials
        case requestChain

        var titleResource: LocalizedStringResource {
            switch self {
            case .none: "不启用前置令牌刷新"
            case .oauth2ClientCredentials: "OAuth 2.0 Client Credentials 自动续期"
            case .requestChain: "前置登录 / Token 请求链"
            }
        }
    }

    var mode: Mode = .none
    var tokenURL: String = ""
    var clientID: String = ""
    var clientSecretID: UUID? = nil
    var scope: String = ""
    var targetVariable: String = "access_token"
    var prerequisiteRequestID: UUID? = nil

    init(
        mode: Mode = .none,
        tokenURL: String = "",
        clientID: String = "",
        clientSecretID: UUID? = nil,
        scope: String = "",
        targetVariable: String = "access_token",
        prerequisiteRequestID: UUID? = nil
    ) {
        self.mode = mode
        self.tokenURL = tokenURL
        self.clientID = clientID
        self.clientSecretID = clientSecretID
        self.scope = scope
        self.targetVariable = targetVariable
        self.prerequisiteRequestID = prerequisiteRequestID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(Mode.self, forKey: .mode) ?? .none
        tokenURL = try c.decodeIfPresent(String.self, forKey: .tokenURL) ?? ""
        clientID = try c.decodeIfPresent(String.self, forKey: .clientID) ?? ""
        clientSecretID = try c.decodeIfPresent(UUID.self, forKey: .clientSecretID)
        scope = try c.decodeIfPresent(String.self, forKey: .scope) ?? ""
        targetVariable = try c.decodeIfPresent(String.self, forKey: .targetVariable) ?? "access_token"
        prerequisiteRequestID = try c.decodeIfPresent(UUID.self, forKey: .prerequisiteRequestID)
    }
}

actor APIPreRequestTokenCoordinator {
    static let shared = APIPreRequestTokenCoordinator()

    private struct CachedToken {
        let token: String
        let expiresAt: Date
    }

    private var tokenCache: [String: CachedToken] = [:]

    func invalidateCache() {
        tokenCache.removeAll()
    }

    func resolveVariables(
        config: APIPreRequestAuthConfig,
        library: APILibrary,
        baseVariables: [String: String],
        fallbackSSH: UUID?
    ) async throws -> [String: String] {
        switch config.mode {
        case .none:
            return [:]
        case .oauth2ClientCredentials:
            return try await fetchOAuth2ClientCredentials(config: config, variables: baseVariables, sshProfileID: fallbackSSH)
        case .requestChain:
            return try await runPrerequisiteRequest(config: config, library: library, variables: baseVariables, fallbackSSH: fallbackSSH)
        }
    }

    private func fetchOAuth2ClientCredentials(
        config: APIPreRequestAuthConfig,
        variables: [String: String],
        sshProfileID: UUID?
    ) async throws -> [String: String] {
        let expandedURL = try APITransport.expandTemplate(config.tokenURL, environment: variables, limit: 2048)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let expandedClientID = try APITransport.expandTemplate(config.clientID, environment: variables, limit: 512)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let varName = config.targetVariable.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "access_token"
            : config.targetVariable.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !expandedURL.isEmpty, !expandedClientID.isEmpty else {
            throw APIProblem(localized: "请完善前置 OAuth2 Token URL 与 Client ID。")
        }
        let cacheKey = "\(expandedURL)|\(expandedClientID)|\(config.scope)"
        if let cached = tokenCache[cacheKey], cached.expiresAt.timeIntervalSinceNow > 30 {
            return [varName: cached.token]
        }

        let clientSecret = try config.clientSecretID.flatMap(APISecrets.read) ?? ""
        var formFields: [APIField] = [
            APIField(enabled: true, key: "grant_type", value: "client_credentials"),
            APIField(enabled: true, key: "client_id", value: expandedClientID)
        ]
        if !clientSecret.isEmpty {
            formFields.append(APIField(enabled: true, key: "client_secret", value: clientSecret))
        }
        let trimmedScope = config.scope.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedScope.isEmpty {
            formFields.append(APIField(enabled: true, key: "scope", value: trimmedScope))
        }

        let tokenReq = APIRequest(
            name: "OAuth2 Token",
            method: "POST",
            url: expandedURL,
            headers: [APIField(enabled: true, key: "Accept", value: "application/json")],
            auth: .init(kind: .none),
            bodyKind: .form,
            form: formFields,
            timeout: 15
        )
        var prepared = try APITransport.prepare(tokenReq, environment: variables, authSecret: nil)
        var tunnelLease: SSHTunnelBroker.Lease?
        defer { tunnelLease?.release() }
        if let sshID = sshProfileID, let url = prepared.urlRequest.url, let host = url.host, !host.isEmpty {
            let isHTTPS = url.scheme?.lowercased() == "https"
            let port = UInt16(exactly: url.port ?? (isHTTPS ? 443 : 80)) ?? (isHTTPS ? 443 : 80)
            let lease = try await SSHTunnelBroker.shared.acquire(sshProfileID: sshID, remoteHost: host, remotePort: port, label: "OAuth2 · \(host)")
            tunnelLease = lease
            prepared.tunnelLocalPort = lease.localPort
        }

        let resp = try await APITransport.send(prepared, cookieSession: nil, clientIdentity: nil)
        guard (200..<300).contains(resp.statusCode),
              let json = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any],
              let accessToken = (json["access_token"] as? String) ?? (json["token"] as? String),
              !accessToken.isEmpty else {
            throw APIProblem(localized: "前置 OAuth2 Token 获取失败 (HTTP \(resp.statusCode))。")
        }

        let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue ?? 3600
        tokenCache[cacheKey] = CachedToken(token: accessToken, expiresAt: Date().addingTimeInterval(max(60, expiresIn)))
        return [varName: accessToken]
    }

    private func runPrerequisiteRequest(
        config: APIPreRequestAuthConfig,
        library: APILibrary,
        variables: [String: String],
        fallbackSSH: UUID?
    ) async throws -> [String: String] {
        guard let prereqID = config.prerequisiteRequestID else {
            throw APIProblem(localized: "请选择前置 Token 请求。")
        }
        let lookup = await MainActor.run { library.request(prereqID) }
        guard let (prereqReq, inheritedAuth) = lookup else {
            throw APIProblem(localized: "所绑定的前置 Token 请求在集合中已不存在。")
        }
        var resolved = try prereqReq.asHTTP()
        if resolved.auth.kind == .inherit { resolved.auth = inheritedAuth.kind == .inherit ? APIAuth() : inheritedAuth }
        let secret = try resolved.auth.secretID.flatMap(APISecrets.read)
        var prepared = try APITransport.prepare(resolved, environment: variables, authSecret: secret)

        var tunnelLease: SSHTunnelBroker.Lease?
        defer { tunnelLease?.release() }
        if let sshID = resolved.sshProfileID ?? fallbackSSH,
           let url = prepared.urlRequest.url, let host = url.host, !host.isEmpty {
            let isHTTPS = url.scheme?.lowercased() == "https"
            let port = UInt16(exactly: url.port ?? (isHTTPS ? 443 : 80)) ?? (isHTTPS ? 443 : 80)
            let lease = try await SSHTunnelBroker.shared.acquire(sshProfileID: sshID, remoteHost: host, remotePort: port, label: "Pre-Request · \(host)")
            tunnelLease = lease
            prepared.tunnelLocalPort = lease.localPort
        }

        let resp = try await APITransport.send(prepared, cookieSession: nil, clientIdentity: nil)
        guard (200..<400).contains(resp.statusCode) else {
            throw APIProblem(localized: "前置请求「\(prereqReq.name)」返回 HTTP \(resp.statusCode)。")
        }
        if !prereqReq.extractions.isEmpty {
            return try APIAssertions.extract(prereqReq.extractions, body: resp.body)
        }
        if let json = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any],
           let tok = (json["access_token"] as? String) ?? (json["token"] as? String) ?? ((json["data"] as? [String: Any])?["token"] as? String) {
            let varName = config.targetVariable.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "access_token" : config.targetVariable
            return [varName: tok]
        }
        return [:]
    }
}

struct APIPreRequestAuthEditor: View {
    @APIViewLocalization private var localized
    @Binding var config: APIPreRequestAuthConfig
    let library: APILibrary
    let currentRequestID: UUID
    @State private var editingClientSecret = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Divider().padding(.vertical, 3)
            Text("前置令牌链 / OAuth2 自动续期").font(.system(size: 12, weight: .semibold))
            WorkbenchDropdown(
                localized("前置认证模式"),
                selection: $config.mode,
                choices: APIPreRequestAuthConfig.Mode.allCases.map { ($0, localized($0.titleResource)) }
            )

            switch config.mode {
            case .none:
                EmptyView()
            case .oauth2ClientCredentials:
                WorkbenchField(label: localized("Token URL"), text: $config.tokenURL, placeholder: "https://auth.example.com/oauth/token")
                HStack(spacing: 6) {
                    WorkbenchField(label: localized("Client ID"), text: $config.clientID, placeholder: "client_id")
                    WorkbenchAction(config.clientSecretID == nil ? "设置 Client Secret…" : "更换 Secret…", compact: true) {
                        editingClientSecret = true
                    }
                }
                HStack(spacing: 6) {
                    WorkbenchField(label: localized("Scope (可选)"), text: $config.scope, placeholder: "api.read api.write")
                    WorkbenchField(label: localized("注入变量名"), text: $config.targetVariable, placeholder: "access_token")
                        .frame(width: 150)
                }
                Text("发送前自动拉取并按 expires_in 缓存令牌；在请求头或 Bearer 中引用 {{\(config.targetVariable.isEmpty ? "access_token" : config.targetVariable)}} 即可。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            case .requestChain:
                let allSaved = library.collections.flatMap { $0.flattened().map(\.0) }.filter { $0.id != currentRequestID }
                let choices: [(UUID?, String)] = [(nil, localized("选择集合中的登录 / Token 请求"))]
                    + allSaved.map { (Optional($0.id), "[\($0.method)] \($0.name)") }
                WorkbenchDropdown(localized("前置请求"), selection: $config.prerequisiteRequestID, choices: choices)
                WorkbenchField(label: localized("默认提取变量名"), text: $config.targetVariable, placeholder: "access_token")
                Text("发送前自动先执行所选请求并提取其 JSON 变量（优先按该请求的提取规则，否则自动识别 access_token / token）。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            }
        }
        .sheet(isPresented: $editingClientSecret) {
            APICredentialSheet(secretID: $config.clientSecretID)
        }
    }
}

// MARK: - Response History Snapshots & JSON Diff Viewer

struct APIResponseHistorySnapshot: Identifiable, Equatable, Sendable {
    let id = UUID()
    let timestamp: Date
    let statusCode: Int
    let elapsedMs: Int
    let formattedText: String
}

struct APIResponseDiffSheet: View {
    @APIViewLocalization private var localized
    @Environment(\.dismiss) private var dismiss
    let snapshots: [APIResponseHistorySnapshot]
    @State private var leftID: UUID?
    @State private var rightID: UUID?

    private struct DiffLine: Identifiable {
        enum Kind { case same, removed, added }
        let id = UUID()
        let kind: Kind
        let text: String
    }

    var body: some View {
        APISheetFrame(
            title: "响应历史 JSON Diff 对比",
            note: "对比当前请求历次响应正文的结构与数值差异（绿色为新增/新值，红色为移除/旧值）。",
            width: 720
        ) {
            if snapshots.count < 2 {
                Text("至少发送 2 次请求后，即可在此对比前后两次响应的 JSON 差异。")
                    .foregroundStyle(PanelPalette.muted)
                    .padding(.vertical, 24)
            } else {
                let choices: [(UUID?, String)] = snapshots.enumerated().map { idx, snap in
                    let timeStr = snap.timestamp.formatted(date: .omitted, time: .standard)
                    return (Optional(snap.id), "#\(snapshots.count - idx) · HTTP \(snap.statusCode) (\(snap.elapsedMs)ms) · \(timeStr)")
                }
                HStack(spacing: 10) {
                    Text("基准版本").foregroundStyle(PanelPalette.muted)
                    WorkbenchDropdown(localized("基准响应"), selection: $leftID, choices: choices)
                    Image(systemName: "arrow.right").foregroundStyle(PanelPalette.muted)
                    Text("对比版本").foregroundStyle(PanelPalette.muted)
                    WorkbenchDropdown(localized("最新响应"), selection: $rightID, choices: choices)
                }

                let diffLines = computeDiff()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(diffLines) { line in
                            HStack(spacing: 6) {
                                Text(verbatim: line.kind == .added ? "+" : (line.kind == .removed ? "-" : " "))
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .frame(width: 14)
                                Text(verbatim: line.text)
                                    .font(.system(size: 11, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .foregroundStyle(
                                line.kind == .added ? PanelPalette.good : (line.kind == .removed ? PanelPalette.error : PanelPalette.ink)
                            )
                            .background(
                                line.kind == .added
                                    ? PanelPalette.good.opacity(0.12)
                                    : (line.kind == .removed ? PanelPalette.error.opacity(0.12) : Color.clear)
                            )
                        }
                    }
                }
                .frame(height: 340)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
            }
        } actions: {
            WorkbenchAction("关闭", primary: true, shortcut: .cancelAction) { dismiss() }
        }
        .onAppear {
            if snapshots.count >= 2 {
                rightID = snapshots[0].id
                leftID = snapshots[1].id
            }
        }
    }

    private func computeDiff() -> [DiffLine] {
        guard let left = snapshots.first(where: { $0.id == leftID })?.formattedText,
              let right = snapshots.first(where: { $0.id == rightID })?.formattedText else {
            return []
        }
        let a = Array(left.split(separator: "\n", omittingEmptySubsequences: false).prefix(400)).map(String.init)
        let b = Array(right.split(separator: "\n", omittingEmptySubsequences: false).prefix(400)).map(String.init)
        let diff = b.difference(from: a)
        var removedIndices = Set<Int>()
        var addedByOffset: [Int: String] = [:]
        for change in diff {
            switch change {
            case let .remove(offset, _, _): removedIndices.insert(offset)
            case let .insert(offset, element, _): addedByOffset[offset] = element
            }
        }
        var out: [DiffLine] = []
        var bi = 0
        for ai in 0..<a.count {
            while let inserted = addedByOffset[bi] {
                out.append(DiffLine(kind: .added, text: inserted))
                bi += 1
            }
            if removedIndices.contains(ai) {
                out.append(DiffLine(kind: .removed, text: a[ai]))
            } else {
                out.append(DiffLine(kind: .same, text: a[ai]))
                bi += 1
            }
        }
        while bi < b.count {
            if let inserted = addedByOffset[bi] {
                out.append(DiffLine(kind: .added, text: inserted))
            }
            bi += 1
        }
        return out
    }
}
