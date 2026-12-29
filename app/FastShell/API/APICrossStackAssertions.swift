import Foundation
import SwiftUI
import WorkbenchConnectors
import WorkbenchCore
import WorkbenchUI

/// Post-response cross-stack assertion against a SQL Database or Redis Cache (live tab OR auto-background ephemeral session!).
struct APICrossStackAssertion: Codable, Identifiable, Equatable, Sendable {
    enum TargetKind: String, CaseIterable, Codable, Sendable {
        case sql = "SQL"
        case redis = "REDIS"

        var title: LocalizedStringResource {
            switch self {
            case .sql: "SQL 落库断言"
            case .redis: "Redis 缓存断言"
            }
        }
    }

    enum CheckKind: String, CaseIterable, Codable, Sendable {
        case exists
        case equals
        case contains
        case notExists

        var title: LocalizedStringResource {
            switch self {
            case .exists: "记录 / 键存在"
            case .equals: "首列 / 键值等于"
            case .contains: "首列 / 键值包含"
            case .notExists: "记录 / 键不存在"
            }
        }

        var requiresExpected: Bool {
            self == .equals || self == .contains
        }
    }

    var id = UUID()
    var enabled = true
    var target: TargetKind = .sql
    /// Optional target `JDBCProfile.id` or `ServiceProfile.id` (`nil` = first connected or single saved profile).
    var connectionID: UUID? = nil
    /// For SQL: `SELECT ...` statement (supports `{{variable}}` including extracted response variables).
    /// For Redis: key name (supports `{{variable}}`), optionally `hashKey#field`.
    var queryOrKey = ""
    var check: CheckKind = .exists
    var expected = ""
    /// Optional eventual-consistency retry budget in milliseconds (`0` = no retry; default `1500` ms).
    var retryTimeoutMs: Int = 1_500
    /// Polling interval between retry attempts in milliseconds (default `250` ms).
    var pollIntervalMs: Int = 250

    init(
        id: UUID = UUID(),
        enabled: Bool = true,
        target: TargetKind = .sql,
        connectionID: UUID? = nil,
        queryOrKey: String = "",
        check: CheckKind = .exists,
        expected: String = "",
        retryTimeoutMs: Int = 1_500,
        pollIntervalMs: Int = 250
    ) {
        self.id = id
        self.enabled = enabled
        self.target = target
        self.connectionID = connectionID
        self.queryOrKey = queryOrKey
        self.check = check
        self.expected = expected
        self.retryTimeoutMs = retryTimeoutMs
        self.pollIntervalMs = pollIntervalMs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        target = try c.decodeIfPresent(TargetKind.self, forKey: .target) ?? .sql
        connectionID = try c.decodeIfPresent(UUID.self, forKey: .connectionID)
        queryOrKey = try c.decodeIfPresent(String.self, forKey: .queryOrKey) ?? ""
        check = try c.decodeIfPresent(CheckKind.self, forKey: .check) ?? .exists
        expected = try c.decodeIfPresent(String.self, forKey: .expected) ?? ""
        retryTimeoutMs = try c.decodeIfPresent(Int.self, forKey: .retryTimeoutMs) ?? 1_500
        pollIntervalMs = try c.decodeIfPresent(Int.self, forKey: .pollIntervalMs) ?? 250
    }
}

@MainActor
enum APICrossStackContextRegistry {
    struct TargetChoice: Identifiable {
        let id: UUID
        let name: String
        let connected: Bool
    }

    static weak var workspace: WorkspaceModel?
    static weak var databases: DatabaseWorkbenchModel?
    static var serviceTabsProvider: (@MainActor () -> [ServiceWorkbenchTab])?
    private static var cachedSavedRedisProfiles: [ServiceProfile] = []

    static func refreshSavedRedisProfiles() async {
        guard let store = workspace?.store else { return }
        if let all = try? await store.serviceProfiles() {
            cachedSavedRedisProfiles = all.filter { $0.kind == .redis }
        }
    }

    static func sqlTargets() -> [TargetChoice] {
        let connectedIDs: Set<UUID> = Set(activeDatabaseSessions().compactMap { $0.profile?.id })
        let all = databases?.profiles ?? []
        return all.map {
            TargetChoice(id: $0.id, name: "\($0.name) (\($0.engine.title))", connected: connectedIDs.contains($0.id))
        }
    }

    static func redisTargets() -> [TargetChoice] {
        let tabs = (serviceTabsProvider?() ?? []).filter { $0.profile.kind == .redis }
        let connectedIDs = Set(tabs.filter(\.connected).map { $0.profile.id })
        var byID: [UUID: TargetChoice] = [:]
        for tab in tabs {
            byID[tab.profile.id] = TargetChoice(id: tab.profile.id, name: tab.profile.name, connected: tab.connected)
        }
        for saved in cachedSavedRedisProfiles where byID[saved.id] == nil {
            byID[saved.id] = TargetChoice(id: saved.id, name: saved.name, connected: connectedIDs.contains(saved.id))
        }
        return byID.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func activeDatabaseSessions() -> [DatabaseSessionModel] {
        guard let workspace else { return [] }
        var result: [DatabaseSessionModel] = []
        for winID in workspace.windows.keys {
            let conns = workspace.connectionSessions(in: winID)
            for session in conns.databases.values where session.connected {
                result.append(session)
            }
        }
        return result
    }

    static func activeRedisSessions() -> [(id: UUID, session: RedisWorkbenchSession)] {
        let tabs = serviceTabsProvider?() ?? []
        var result: [(UUID, RedisWorkbenchSession)] = []
        for tab in tabs where tab.connected && tab.profile.kind == .redis {
            if case let .redis(session) = tab.client {
                result.append((tab.profile.id, session))
            }
        }
        return result
    }

    static func evaluate(_ rules: [APICrossStackAssertion], variables: [String: String]) async -> [APIVerdict] {
        let activeRules = rules.filter(\.enabled)
        guard !activeRules.isEmpty else { return [] }
        var verdicts: [APIVerdict] = []
        for (idx, rule) in activeRules.prefix(APIAssertions.maximumRules).enumerated() {
            let verdict = await evaluateSingle(rule, index: idx + 1, variables: variables)
            verdicts.append(verdict)
        }
        return verdicts
    }

    /// Expands `{{variable}}` placeholders inside a SQL assertion template while escaping single quotes (`'` -> `''`)
    /// and stripping NUL bytes in substituted values so extracted strings containing `'` never cause SQL syntax errors
    /// or break out of SQL string literals.
    nonisolated static func expandSQLTemplate(
        _ template: String,
        variables: [String: String],
        limit: Int = 16_384
    ) throws -> String {
        var sanitizedVars: [String: String] = [:]
        sanitizedVars.reserveCapacity(variables.count)
        for (k, v) in variables {
            let withoutNul = v.replacingOccurrences(of: "\0", with: "")
            sanitizedVars[k] = withoutNul.replacingOccurrences(of: "'", with: "''")
        }
        return try APITransport.expandTemplate(template, environment: sanitizedVars, limit: limit)
    }

    private static func evaluateSingle(
        _ rule: APICrossStackAssertion,
        index: Int,
        variables: [String: String]
    ) async -> APIVerdict {
        let expandedTarget: String
        let expandedExpected: String
        do {
            if rule.target == .sql {
                expandedTarget = try expandSQLTemplate(rule.queryOrKey, variables: variables, limit: 16_384)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                expandedTarget = try APITransport.expandTemplate(rule.queryOrKey, environment: variables, limit: 16_384)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            expandedExpected = try APITransport.expandTemplate(rule.expected, environment: variables, limit: 16_384)
        } catch {
            return APIVerdict(label: "跨栈 \(index). \(rule.target.title)（变量未解析）", passed: false)
        }
        guard !expandedTarget.isEmpty else {
            return APIVerdict(label: "跨栈 \(index). \(rule.target.title)（查询或键为空）", passed: false)
        }

        if rule.target == .sql && !DatabaseReadOnlyGuard.isReadOnlySQL(expandedTarget) {
            return APIVerdict(label: "跨栈 \(index). SQL 落库断言（只读护栏已拦截非只读或可写 CTE 语句）", passed: false)
        }

        let maxRetryMs = max(0, min(rule.retryTimeoutMs, 30_000))
        let basePollMs = max(50, min(rule.pollIntervalMs, 5_000))
        let start = ContinuousClock.now
        let deadline = start + .milliseconds(maxRetryMs)
        var attempt = 0

        while true {
            attempt += 1
            let verdict: APIVerdict
            switch rule.target {
            case .sql:
                verdict = await evaluateSQLAssertion(rule: rule, index: index, sql: expandedTarget, expected: expandedExpected)
            case .redis:
                verdict = await evaluateRedisAssertion(rule: rule, index: index, keySpec: expandedTarget, expected: expandedExpected)
            }
            if verdict.passed || maxRetryMs == 0 || Task.isCancelled {
                return verdict
            }
            let now = ContinuousClock.now
            guard now < deadline else {
                return verdict
            }
            let remaining = now.duration(to: deadline)
            let remMs = max(1, Int(remaining.components.seconds * 1_000 + remaining.components.attoseconds / 1_000_000_000_000_000))
            // Brief progressive backoff capped at 1000ms to absorb async DB/cache write propagation cleanly
            let backoffMs = min(1_000, basePollMs + (attempt - 1) * (basePollMs / 2))
            let sleepMs = min(remMs, backoffMs)
            do {
                try await Task.sleep(for: .milliseconds(sleepMs))
            } catch {
                return verdict
            }
        }
    }

    private static func evaluateSQLAssertion(
        rule: APICrossStackAssertion,
        index: Int,
        sql: String,
        expected: String
    ) async -> APIVerdict {
        let tabular: TabularResult?
        let openSessions = activeDatabaseSessions()
        let matchedOpen: DatabaseSessionModel? = {
            if let targetID = rule.connectionID {
                return openSessions.first { $0.profile?.id == targetID }
            }
            return openSessions.first
        }()

        if let dbSession = matchedOpen {
            tabular = try? await dbSession.evaluateReadOnlyAssertionSQL(sql)
        } else {
            // Auto-background ephemeral SQL session (with SSH tunnel support via openWorker!)
            tabular = await evaluateEphemeralSQL(connectionID: rule.connectionID, sql: sql)
        }

        guard let tabular else {
            return APIVerdict(label: "跨栈 \(index). SQL 落库断言（查询失败、只读校验未通过或未找到目标数据库）", passed: false)
        }
        let firstCell = tabular.rows.first?.first
        let firstVal = (firstCell?.kind == .null) ? "null" : (firstCell?.value ?? "")
        let passed: Bool = switch rule.check {
        case .exists: !tabular.rows.isEmpty && firstCell?.kind != .null
        case .notExists: tabular.rows.isEmpty || (tabular.rows.count == 1 && (firstVal == "0" || firstCell?.kind == .null))
        case .equals: !tabular.rows.isEmpty && firstVal == expected
        case .contains: !tabular.rows.isEmpty && firstVal.contains(expected)
        }
        return APIVerdict(label: "跨栈 \(index). SQL 落库断言 · \(rule.check.title)", passed: passed)
    }

    private static func evaluateEphemeralSQL(connectionID: UUID?, sql: String) async -> TabularResult? {
        guard DatabaseReadOnlyGuard.isReadOnlySQL(sql), let catalog = databases else { return nil }
        let targetProfile: JDBCProfile? = {
            if let connectionID {
                return catalog.profiles.first { $0.id == connectionID }
            }
            return catalog.profiles.first
        }()
        guard let targetProfile else { return nil }
        do {
            let password = try await catalog.resolvePassword(targetProfile, entered: "")
            let worker = try await catalog.openWorker(for: targetProfile, password: password)
            defer { Task { await worker.close() } }
            return try await worker.queryEx(sql, maxRows: 5, offset: 0)
        } catch {
            return nil
        }
    }

    private static func evaluateRedisAssertion(
        rule: APICrossStackAssertion,
        index: Int,
        keySpec: String,
        expected: String
    ) async -> APIVerdict {
        let outcome: (exists: Bool, value: String?)?
        let openSessions = activeRedisSessions()
        let matchedOpen: RedisWorkbenchSession? = {
            if let targetID = rule.connectionID {
                return openSessions.first { $0.id == targetID }?.session
            }
            return openSessions.first?.session
        }()

        if let liveSession = matchedOpen {
            outcome = await liveSession.evaluateAssertionKey(keySpec)
        } else {
            // Auto-background ephemeral Redis session (with SSH / K8s tunnel support!)
            outcome = await evaluateEphemeralRedis(connectionID: rule.connectionID, keySpec: keySpec)
        }

        guard let outcome else {
            return APIVerdict(label: "跨栈 \(index). Redis 缓存断言（连接失败或未找到目标 Redis 配置）", passed: false)
        }
        let passed: Bool = switch rule.check {
        case .exists: outcome.exists
        case .notExists: !outcome.exists
        case .equals: outcome.exists && (outcome.value ?? "") == expected
        case .contains: outcome.exists && (outcome.value ?? "").contains(expected)
        }
        return APIVerdict(label: "跨栈 \(index). Redis 缓存断言 · \(rule.check.title)", passed: passed)
    }

    private static func evaluateEphemeralRedis(
        connectionID: UUID?,
        keySpec: String
    ) async -> (exists: Bool, value: String?)? {
        guard let store = workspace?.store,
              let allProfiles = try? await store.serviceProfiles() else {
            return nil
        }
        let redisProfiles = allProfiles.filter { $0.kind == .redis }
        cachedSavedRedisProfiles = redisProfiles
        let targetProfile: ServiceProfile? = {
            if let connectionID {
                return redisProfiles.first { $0.id == connectionID }
            }
            return redisProfiles.first
        }()
        guard let targetProfile else { return nil }

        var releaseTunnel: (@Sendable () -> Void)?
        defer { releaseTunnel?() }

        do {
            let password = try await store.readServicePassword(for: targetProfile)
            var effectiveProfile = targetProfile
            if let sshID = targetProfile.sshProfileID {
                let lease = try await SSHTunnelBroker.shared.acquire(
                    sshProfileID: sshID,
                    remoteHost: targetProfile.host,
                    remotePort: targetProfile.port,
                    label: "API 断言 · \(targetProfile.name)"
                )
                releaseTunnel = { lease.release() }
                effectiveProfile.runtimeTunnel = .init(
                    connectHost: "127.0.0.1",
                    connectPort: lease.localPort,
                    tlsServerName: targetProfile.host
                )
            } else if let k8sTarget = targetProfile.k8sTunnel,
                      !k8sTarget.targetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let k8sLease = try await K8sTunnelBroker.shared.acquire(target: k8sTarget, using: store)
                releaseTunnel = { k8sLease.release() }
                effectiveProfile.runtimeTunnel = .init(
                    connectHost: "127.0.0.1",
                    connectPort: k8sLease.localPort,
                    tlsServerName: targetProfile.host
                )
            }

            let client = try await WorkbenchConnectorCatalog.require(RedisConnector.self).connect(
                effectiveProfile,
                credential: password
            )
            defer { client.close() }

            if let hashSep = keySpec.firstIndex(of: "#") {
                let keyPart = String(keySpec[..<hashSep])
                let fieldPart = String(keySpec[keySpec.index(after: hashSep)...])
                let cmdJson = String(decoding: try JSONEncoder().encode(["HGET", keyPart, fieldPart]), as: UTF8.self)
                let cmd = try RedisConsoleCommand(cmdJson)
                let reply = try await client.executeQuery(cmd)
                if let bytes = reply.bytes {
                    return (true, String(decoding: bytes, as: UTF8.self))
                }
                return (false, nil)
            } else {
                let detail = try await client.readDetail(.init(key: Data(keySpec.utf8), position: 0, afterStreamID: nil, expectedType: nil))
                if detail.type == "none" { return (false, nil) }
                if let first = detail.entries.first {
                    return (true, String(decoding: first.value, as: UTF8.self))
                }
                return (true, "")
            }
        } catch {
            return nil
        }
    }
}

struct APICrossStackRulesSection: View {
    @APIViewLocalization private var localized
    @Binding var rules: [APICrossStackAssertion]

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true)
            HStack(spacing: 6) {
                Text("跨栈落库 / 缓存断言 (SQL & Redis)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(PanelPalette.ink)
                Spacer(minLength: 4)
                WorkbenchAction("＋ SQL 断言", compact: true) {
                    rules.append(.init(target: .sql, queryOrKey: "SELECT count(*) FROM orders WHERE id = '{{id}}'", check: .equals, expected: "1"))
                }.disabled(rules.count >= APIAssertions.maximumRules)
                WorkbenchAction("＋ Redis 断言", compact: true) {
                    rules.append(.init(target: .redis, queryOrKey: "cache:user:{{id}}", check: .exists))
                }.disabled(rules.count >= APIAssertions.maximumRules)
            }
            if !rules.isEmpty {
                Text("支持复用已打开的工作台连接，或在目标连接未手动打开时自动在后台建立临时连接（含 SSH/K8s 隧道）执行断言后自动清理。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            }
            ForEach($rules) { $rule in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        WorkbenchCheckToggleButton(isOn: $rule.enabled, accessibilityLabel: "启用跨栈断言")
                        WorkbenchDropdown(
                            localized("目标类型"),
                            selection: $rule.target,
                            choices: APICrossStackAssertion.TargetKind.allCases.map { ($0, localized($0.title)) }
                        ).frame(width: 132)
                        targetPicker(for: $rule)
                        WorkbenchDropdown(
                            localized("校验条件"),
                            selection: $rule.check,
                            choices: APICrossStackAssertion.CheckKind.allCases.map { ($0, localized($0.title)) }
                        ).frame(width: 140)
                        WorkbenchDropdown(
                            localized("异步重试"),
                            selection: $rule.retryTimeoutMs,
                            choices: [
                                (0, localized("单次不重试")),
                                (1_500, localized("重试 1.5s")),
                                (3_000, localized("重试 3s")),
                                (5_000, localized("重试 5s")),
                                (10_000, localized("重试 10s"))
                            ]
                        )
                        .frame(width: 108)
                        .help("解决异步落库/写缓存延迟：断言未命中时按退避间隔自动轮询直至超时")
                        Spacer(minLength: 0)
                        WorkbenchAction("删除", compact: true) {
                            rules.removeAll { $0.id == rule.id }
                        }
                    }
                    HStack(spacing: 6) {
                        WorkbenchField(
                            label: localized(rule.target == .sql ? "只读 SELECT 查询" : "Redis Key（可选 key#hashField）"),
                            text: $rule.queryOrKey,
                            placeholder: rule.target == .sql
                                ? "SELECT status FROM orders WHERE id = '{{orderId}}'"
                                : "user:session:{{userId}}"
                        )
                        if rule.check.requiresExpected {
                            WorkbenchField(
                                label: localized("预期值"),
                                text: $rule.expected,
                                placeholder: localized("预期标量值")
                            ).frame(width: 150)
                        }
                    }
                }
                .padding(7)
                .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 5))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track) }
            }
        }
        .task {
            await APICrossStackContextRegistry.refreshSavedRedisProfiles()
        }
    }

    @ViewBuilder
    private func targetPicker(for rule: Binding<APICrossStackAssertion>) -> some View {
        let targets = rule.wrappedValue.target == .sql
            ? APICrossStackContextRegistry.sqlTargets()
            : APICrossStackContextRegistry.redisTargets()
        let choices: [(UUID?, String)] = [(nil, localized("自动选择（已连接或默认配置）"))]
            + targets.map { (Optional($0.id), $0.connected ? "● \($0.name)" : "○ \($0.name)") }
        WorkbenchDropdown(localized("目标连接"), selection: rule.connectionID, choices: choices)
            .frame(maxWidth: 200)
    }
}
