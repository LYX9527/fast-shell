import Combine
import Foundation
import SwiftUI
import WorkbenchUI

enum EnvironmentTier: String, CaseIterable, Codable, Sendable, Identifiable {
    case local = "LOCAL"
    case dev = "DEV"
    case staging = "STAGING"
    case prod = "PROD"

    var id: String { rawValue }

    var badgeText: String { rawValue }

    var titleResource: LocalizedStringResource {
        switch self {
        case .local: "LOCAL · 本地"
        case .dev: "DEV · 开发"
        case .staging: "STAGING · 预发"
        case .prod: "PROD · 生产"
        }
    }

    func title(locale: Locale = .current) -> String {
        WorkbenchLocalization.string(titleResource, locale: locale)
    }

    var color: Color {
        switch self {
        case .local: Color(red: 0.16, green: 0.72, blue: 0.44)
        case .dev: Color(red: 0.22, green: 0.56, blue: 0.96)
        case .staging: Color(red: 0.95, green: 0.58, blue: 0.16)
        case .prod: Color(red: 0.94, green: 0.30, blue: 0.30)
        }
    }

    var isProduction: Bool { self == .prod }
}

@MainActor
final class EnvironmentContextStore: ObservableObject {
    static let shared = EnvironmentContextStore()

    private struct StoragePayload: Codable, Sendable {
        var version: Int = 2
        var connectionTiers: [String: EnvironmentTier] = [:]
        var groupTiers: [String: EnvironmentTier] = [:]
        var groupAPIEnvironments: [String: UUID] = [:]
        var connectionAPIEnvironments: [String: UUID] = [:]
        var projectRoles: [String: String] = [:]
        var projectGroups: [String] = []
        var activeFilter: EnvironmentTier?
    }

    private actor EnvironmentDiskWriter {
        private var latestGeneration: UInt64 = 0

        func scheduleWrite(_ payload: StoragePayload, to url: URL, generation: UInt64) {
            guard generation >= latestGeneration else { return }
            latestGeneration = generation
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if let bytes = try? JSONEncoder().encode(payload) {
                try? bytes.write(to: url, options: .atomic)
            }
        }
    }

    struct EnvironmentSwitchSignal: Equatable, Sendable {
        let id = UUID()
        let previousTier: EnvironmentTier?
        let targetTier: EnvironmentTier
    }

    @Published private(set) var connectionTiers: [UUID: EnvironmentTier] = [:]
    @Published private(set) var groupTiers: [UUID: EnvironmentTier] = [:]
    @Published private(set) var groupAPIEnvironments: [UUID: UUID] = [:]
    @Published private(set) var connectionAPIEnvironments: [UUID: UUID] = [:]
    @Published private(set) var projectRoles: [UUID: String] = [:]
    @Published private(set) var projectGroups: Set<UUID> = []
    @Published private(set) var tabProfileAliases: [UUID: UUID] = [:]
    @Published var lastSwitchSignal: EnvironmentSwitchSignal?
    @Published var activeFilter: EnvironmentTier? {
        didSet {
            if activeFilter != oldValue {
                if let next = activeFilter, oldValue != next {
                    lastSwitchSignal = EnvironmentSwitchSignal(previousTier: oldValue, targetTier: next)
                }
                persist()
            }
        }
    }

    var onMutationForAutoSync: (@MainActor () -> Void)?

    private let fileURL: URL?
    private let diskWriter = EnvironmentDiskWriter()
    private var persistGeneration: UInt64 = 0
    private var cachedGroupTree: (groups: [ConnectionGroup], tree: ConnectionGroupTree)?

    private func resolvedGroupTree(for groups: [ConnectionGroup]) -> ConnectionGroupTree {
        if let cached = cachedGroupTree, cached.groups == groups {
            return cached.tree
        }
        let built = ConnectionGroupTree(groups)
        cachedGroupTree = (groups, built)
        return built
    }

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.fastshell.workbench", isDirectory: true)
            .appendingPathComponent("EnvironmentAssignments-v1.json")
        load()
    }

    // MARK: - Secondary Split Tab -> Real Profile Resolution Hook

    func registerTabProfileAlias(tabID: UUID, profileID: UUID) {
        guard tabID != profileID else { return }
        tabProfileAliases[tabID] = profileID
    }

    func unregisterTabProfileAlias(tabID: UUID) {
        tabProfileAliases.removeValue(forKey: tabID)
    }

    func resolvedConnectionID(_ id: UUID?) -> UUID? {
        guard let id else { return nil }
        return tabProfileAliases[id] ?? id
    }

    // MARK: - Project Environment Matrix (Project Groups & Roles)

    func projectRole(forConnection id: UUID) -> String? {
        guard let resolved = resolvedConnectionID(id) else { return nil }
        return projectRoles[resolved]
    }

    func setProjectRole(_ role: String?, for id: UUID) {
        let resolved = resolvedConnectionID(id) ?? id
        let trimmed = role?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            projectRoles.removeValue(forKey: resolved)
        } else {
            projectRoles[resolved] = String(trimmed.prefix(64))
        }
        persist()
    }

    func isProjectGroup(_ groupID: UUID) -> Bool {
        projectGroups.contains(groupID)
    }

    func setProjectGroup(_ enabled: Bool, for groupID: UUID) {
        if enabled {
            projectGroups.insert(groupID)
        } else {
            projectGroups.remove(groupID)
        }
        persist()
    }

    func enclosingProjectGroup(for groupID: UUID?, groups: [ConnectionGroup]) -> ConnectionGroup? {
        guard let groupID else { return nil }
        let tree = resolvedGroupTree(for: groups)
        guard let lineage = tree.lineage(groupID) else {
            return projectGroups.contains(groupID) ? groups.first(where: { $0.id == groupID }) : nil
        }
        for ancestor in lineage where projectGroups.contains(ancestor.id) {
            return ancestor
        }
        return nil
    }

    func copyAssignments(from oldID: UUID, to newID: UUID, isGroup: Bool = false) {
        guard oldID != newID else { return }
        if isGroup {
            if let tier = groupTiers[oldID] { groupTiers[newID] = tier }
            if let env = groupAPIEnvironments[oldID] { groupAPIEnvironments[newID] = env }
            if projectGroups.contains(oldID) { projectGroups.insert(newID) }
        } else {
            if let tier = connectionTiers[oldID] { connectionTiers[newID] = tier }
            if let env = connectionAPIEnvironments[oldID] { connectionAPIEnvironments[newID] = env }
            if let role = projectRoles[oldID] { projectRoles[newID] = role }
        }
        persist()
    }

    func directTier(forConnection id: UUID) -> EnvironmentTier? {
        guard let resolved = resolvedConnectionID(id) else { return nil }
        return connectionTiers[resolved]
    }

    func directTier(forGroup id: UUID) -> EnvironmentTier? {
        groupTiers[id]
    }

    func setConnectionTier(_ tier: EnvironmentTier?, for id: UUID) {
        if let tier {
            connectionTiers[id] = tier
        } else {
            connectionTiers.removeValue(forKey: id)
        }
        persist()
    }

    func setGroupTier(_ tier: EnvironmentTier?, for id: UUID) {
        if let tier {
            groupTiers[id] = tier
        } else {
            groupTiers.removeValue(forKey: id)
        }
        persist()
    }

    func linkedAPIEnvironment(forGroup id: UUID) -> UUID? {
        groupAPIEnvironments[id]
    }

    func setGroupAPIEnvironment(_ envID: UUID?, for groupID: UUID) {
        if let envID {
            groupAPIEnvironments[groupID] = envID
        } else {
            groupAPIEnvironments.removeValue(forKey: groupID)
        }
        persist()
    }

    func setConnectionAPIEnvironment(_ envID: UUID?, for connectionID: UUID) {
        if let envID {
            connectionAPIEnvironments[connectionID] = envID
        } else {
            connectionAPIEnvironments.removeValue(forKey: connectionID)
        }
        persist()
    }

    func inheritedTier(groupID: UUID?, groups: [ConnectionGroup]) -> EnvironmentTier? {
        guard let groupID else { return nil }
        let tree = resolvedGroupTree(for: groups)
        guard let lineage = tree.lineage(groupID) else { return groupTiers[groupID] }
        for group in lineage {
            if let tier = groupTiers[group.id] { return tier }
        }
        return nil
    }

    func effectiveTier(connectionID: UUID?, groupID: UUID?, groups: [ConnectionGroup] = []) -> EnvironmentTier? {
        if let resolved = resolvedConnectionID(connectionID), let explicit = connectionTiers[resolved] {
            return explicit
        }
        return inheritedTier(groupID: groupID, groups: groups)
    }

    func effectiveAPIEnvironmentID(connectionID: UUID?, groupID: UUID?, groups: [ConnectionGroup] = []) -> UUID? {
        if let resolved = resolvedConnectionID(connectionID), let explicit = connectionAPIEnvironments[resolved] {
            return explicit
        }
        guard let groupID else { return nil }
        let tree = resolvedGroupTree(for: groups)
        if let lineage = tree.lineage(groupID) {
            for group in lineage {
                if let env = groupAPIEnvironments[group.id] { return env }
            }
        }
        return groupAPIEnvironments[groupID]
    }

    func matchesActiveFilter(connectionID: UUID?, groupID: UUID?, groups: [ConnectionGroup]) -> Bool {
        guard let activeFilter else { return true }
        return effectiveTier(connectionID: connectionID, groupID: groupID, groups: groups) == activeFilter
    }

    func exportAssignmentsData() throws -> Data {
        try JSONEncoder().encode(makePayload())
    }

    func importAssignmentsData(_ data: Data, merge: Bool = true) throws {
        let decoded = try JSONDecoder().decode(StoragePayload.self, from: data)
        if !merge {
            connectionTiers.removeAll()
            groupTiers.removeAll()
            groupAPIEnvironments.removeAll()
            connectionAPIEnvironments.removeAll()
            projectRoles.removeAll()
            projectGroups.removeAll()
        }
        for (k, v) in decoded.connectionTiers {
            if let id = UUID(uuidString: k) { connectionTiers[id] = v }
        }
        for (k, v) in decoded.groupTiers {
            if let id = UUID(uuidString: k) { groupTiers[id] = v }
        }
        for (k, v) in decoded.groupAPIEnvironments {
            if let id = UUID(uuidString: k) { groupAPIEnvironments[id] = v }
        }
        for (k, v) in decoded.connectionAPIEnvironments {
            if let id = UUID(uuidString: k) { connectionAPIEnvironments[id] = v }
        }
        for (k, v) in decoded.projectRoles where !v.isEmpty {
            if let id = UUID(uuidString: k) { projectRoles[id] = v }
        }
        for raw in decoded.projectGroups {
            if let id = UUID(uuidString: raw) { projectGroups.insert(id) }
        }
        persist()
    }

    private func makePayload() -> StoragePayload {
        StoragePayload(
            version: 2,
            connectionTiers: Dictionary(uniqueKeysWithValues: connectionTiers.map { ($0.key.uuidString, $0.value) }),
            groupTiers: Dictionary(uniqueKeysWithValues: groupTiers.map { ($0.key.uuidString, $0.value) }),
            groupAPIEnvironments: Dictionary(uniqueKeysWithValues: groupAPIEnvironments.map { ($0.key.uuidString, $0.value) }),
            connectionAPIEnvironments: Dictionary(uniqueKeysWithValues: connectionAPIEnvironments.map { ($0.key.uuidString, $0.value) }),
            projectRoles: Dictionary(uniqueKeysWithValues: projectRoles.map { ($0.key.uuidString, $0.value) }),
            projectGroups: projectGroups.map(\.uuidString).sorted(),
            activeFilter: activeFilter
        )
    }

    private func load() {
        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL), data.count <= 2_097_152 else { return }
        struct FlexiblePayload: Decodable {
            var connectionTiers: [String: EnvironmentTier]?
            var groupTiers: [String: EnvironmentTier]?
            var groupAPIEnvironments: [String: UUID]?
            var connectionAPIEnvironments: [String: UUID]?
            var projectRoles: [String: String]?
            var projectGroups: [String]?
            var activeFilter: EnvironmentTier?
        }
        guard let decoded = try? JSONDecoder().decode(FlexiblePayload.self, from: data) else { return }
        connectionTiers = Dictionary(uniqueKeysWithValues: (decoded.connectionTiers ?? [:]).compactMap { k, v in
            UUID(uuidString: k).map { ($0, v) }
        })
        groupTiers = Dictionary(uniqueKeysWithValues: (decoded.groupTiers ?? [:]).compactMap { k, v in
            UUID(uuidString: k).map { ($0, v) }
        })
        groupAPIEnvironments = Dictionary(uniqueKeysWithValues: (decoded.groupAPIEnvironments ?? [:]).compactMap { k, v in
            UUID(uuidString: k).map { ($0, v) }
        })
        connectionAPIEnvironments = Dictionary(uniqueKeysWithValues: (decoded.connectionAPIEnvironments ?? [:]).compactMap { k, v in
            UUID(uuidString: k).map { ($0, v) }
        })
        projectRoles = Dictionary(uniqueKeysWithValues: (decoded.projectRoles ?? [:]).compactMap { k, v in
            guard !v.isEmpty, let id = UUID(uuidString: k) else { return nil }
            return (id, v)
        })
        projectGroups = Set((decoded.projectGroups ?? []).compactMap(UUID.init(uuidString:)))
        activeFilter = decoded.activeFilter
    }

    private func persist() {
        if let fileURL {
            persistGeneration &+= 1
            let generation = persistGeneration
            let payload = makePayload()
            let writer = diskWriter
            Task(priority: .utility) {
                await writer.scheduleWrite(payload, to: fileURL, generation: generation)
            }
        }
        onMutationForAutoSync?()
    }
}

struct EnvironmentBadge: View {
    let tier: EnvironmentTier
    var compact: Bool = true

    var body: some View {
        Text(verbatim: tier.badgeText)
            .font(.system(size: compact ? 9 : 10, weight: .bold, design: .rounded))
            .tracking(0.3)
            .padding(.horizontal, compact ? 4.5 : 6)
            .padding(.vertical, compact ? 1.5 : 2)
            .foregroundStyle(tier.isProduction ? Color.white : tier.color)
            .background(
                tier.isProduction ? tier.color : tier.color.opacity(0.16),
                in: RoundedRectangle(cornerRadius: 3.5)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 3.5)
                    .strokeBorder(tier.color.opacity(tier.isProduction ? 0.9 : 0.45), lineWidth: 0.75)
            }
            .fixedSize()
    }
}

struct EnvironmentTierDropdown: View {
    @Environment(\.locale) private var locale
    @Binding var selection: EnvironmentTier?
    var inherited: EnvironmentTier? = nil
    var allowInheritLabel: Bool = true

    private var choices: [(EnvironmentTier?, String)] {
        let noneTitle: String = if allowInheritLabel {
            if let inherited {
                WorkbenchLocalization.string("继承分组（\(inherited.badgeText)）", locale: locale)
            } else {
                WorkbenchLocalization.string("继承分组 / 未标记", locale: locale)
            }
        } else {
            WorkbenchLocalization.string("未标记环境", locale: locale)
        }
        return [(nil, noneTitle)] + EnvironmentTier.allCases.map { (Optional($0), $0.title(locale: locale)) }
    }

    var body: some View {
        WorkbenchDropdown(WorkbenchLocalization.string("环境等级", locale: locale), selection: $selection, choices: choices)
    }
}

struct ProdSafetyChromeModifier: ViewModifier {
    let tier: EnvironmentTier?

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if tier == .prod {
                ZStack(alignment: .topTrailing) {
                    Rectangle()
                        .fill(EnvironmentTier.prod.color)
                        .frame(height: 2)
                    EnvironmentBadge(tier: .prod, compact: true)
                        .padding(.top, 4)
                        .padding(.trailing, 10)
                }
                .allowsHitTesting(false)
            }
        }
    }
}

extension View {
    func environmentSafetyChrome(_ tier: EnvironmentTier?) -> some View {
        modifier(ProdSafetyChromeModifier(tier: tier))
    }
}

enum ProductionSafetyGuard {
    static func isMutatingHTTPMethod(_ method: String) -> Bool {
        ["POST", "PUT", "PATCH", "DELETE"].contains(method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
    }

    static func classifySQL(_ sql: String, locale: Locale = .current) -> String? {
        let stripped = stripSQLCommentsAndStrings(sql)
        let statements = stripped.split(separator: ";").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        for stmt in statements {
            let tokens = stmt.uppercased().split(whereSeparator: { !$0.isASCII || (!$0.isLetter && !$0.isNumber && $0 != "_") }).map(String.init)
            guard let first = tokens.first else { continue }
            if first == "DROP" || first == "TRUNCATE" || tokens.contains("TRUNCATE") {
                let kw = tokens.contains("TRUNCATE") ? "TRUNCATE" : first
                return WorkbenchLocalization.string("检测到生产环境高危 DDL 语句（\(kw)），执行后可能导致数据不可逆丢失。", locale: locale)
            }
            if first == "ALTER" && tokens.contains("DROP") {
                return WorkbenchLocalization.string("检测到生产环境 ALTER ... DROP 结构删除语句。", locale: locale)
            }
            // Catch both direct UPDATE/DELETE and writable CTEs (`WITH d AS (DELETE FROM ...)` / `UPDATE ...`)
            let hasWritableCTE = (first == "WITH" || first == "EXPLAIN")
                && (tokens.contains("DELETE") || tokens.contains("UPDATE") || tokens.contains("INSERT") || tokens.contains("MERGE"))
            if hasWritableCTE {
                if (tokens.contains("UPDATE") || tokens.contains("DELETE")) && !tokens.contains("WHERE") {
                    return WorkbenchLocalization.string("检测到生产环境无 WHERE 条件的可写 CTE (UPDATE/DELETE) 语句，可能修改或清空整张表！", locale: locale)
                }
                return WorkbenchLocalization.string("检测到生产环境可写 CTE 变更语句 (WITH ... INSERT/UPDATE/DELETE/MERGE)，请仔细核对影响范围。", locale: locale)
            }
            if (first == "UPDATE" || first == "DELETE") && !tokens.contains("WHERE") {
                return WorkbenchLocalization.string("检测到生产环境无 WHERE 条件的 \(first) 语句，可能修改或清空整张表！", locale: locale)
            }
        }
        return nil
    }

    static func classifyRedisCommand(_ tokens: [String], locale: Locale = .current) -> String? {
        guard let cmd = tokens.first?.uppercased() else { return nil }
        switch cmd {
        case "FLUSHALL", "FLUSHDB":
            return WorkbenchLocalization.string("生产环境 Redis 禁止直接执行 \(cmd) 清空数据库，请二次确认！", locale: locale)
        case "DEL", "UNLINK":
            return WorkbenchLocalization.string("即将在生产环境 Redis 删除 \(max(1, tokens.count - 1)) 个键（\(cmd)）。", locale: locale)
        case "SHUTDOWN", "DEBUG", "SCRIPT":
            return WorkbenchLocalization.string("检测到生产环境高危 Redis 运维指令（\(cmd)）。", locale: locale)
        default:
            return nil
        }
    }

    static func classifySSHCommand(_ text: String, locale: Locale = .current) -> String? {
        let lower = text.lowercased()
        let patterns: [(String, LocalizedStringResource)] = [
            ("rm -rf", "检测到高危递归删除命令（rm -rf）"),
            ("rm -fr", "检测到高危递归删除命令（rm -fr）"),
            ("mkfs", "检测到磁盘格式化命令（mkfs）"),
            ("dd if=", "检测到块设备覆盖命令（dd if=）"),
            ("shutdown", "检测到主机关机指令（shutdown）"),
            ("reboot", "检测到主机重启指令（reboot）"),
            ("poweroff", "检测到主机断电指令（poweroff）"),
            ("init 0", "检测到主机停机指令（init 0）"),
            ("chmod -r 777 /", "检测到根目录权限变更命令（chmod -R 777 /）")
        ]
        for (needle, reason) in patterns where lower.contains(needle) {
            return WorkbenchLocalization.string(reason, locale: locale)
        }
        return nil
    }

    private static func stripSQLCommentsAndStrings(_ sql: String) -> String {
        var out = ""
        let chars = Array(sql)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "-" && i + 1 < chars.count && chars[i + 1] == "-" {
                i += 2
                while i < chars.count && chars[i] != "\n" { i += 1 }
                out.append(" ")
            } else if c == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i += 2
                out.append(" ")
            } else if c == "'" || c == "\"" {
                let quote = c
                i += 1
                while i < chars.count {
                    if chars[i] == quote {
                        if i + 1 < chars.count && chars[i + 1] == quote { i += 2; continue }
                        i += 1
                        break
                    }
                    if chars[i] == "\\" { i += 2; continue }
                    i += 1
                }
                out.append(" '' ")
            } else {
                out.append(c)
                i += 1
            }
        }
        return out
    }
}
