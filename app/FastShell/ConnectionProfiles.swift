import CryptoKit
import Darwin
import Foundation
import SQLite3

struct ConnectionGroup: Identifiable, Equatable, Sendable, Codable {
    static let ungroupedTitle = "未分组"
    static let maxDepth = 8

    enum Icon: String, CaseIterable, Sendable, Codable {
        case folder, filled, work, network, archive, favorite

        var title: String {
            switch self {
            case .folder: "文件夹"
            case .filled: "实心文件夹"
            case .work: "工作"
            case .network: "网络"
            case .archive: "归档"
            case .favorite: "收藏"
            }
        }

        var symbol: String {
            switch self {
            case .folder: "folder"
            case .filled: "folder.fill"
            case .work: "briefcase"
            case .network: "network"
            case .archive: "archivebox"
            case .favorite: "star"
            }
        }
    }

    let id: UUID
    let name: String
    let parentID: UUID?
    // Omitted for legacy/default folders, including in exported flat archives.
    private let customIcon: Icon?
    private enum CodingKeys: String, CodingKey { case id, name, parentID; case customIcon = "icon" }
    var icon: Icon { customIcon ?? .folder }

    init(id: UUID, name: String, parentID: UUID? = nil, icon: Icon = .folder) {
        self.id = id
        self.name = name
        self.parentID = parentID
        customIcon = icon == .folder ? nil : icon
    }

    static func validatedName(_ input: String) throws -> String {
        let name = try validatedProfileField(input, limit: 120, error: "请输入分组名称（最多 120 字节）。")
        guard name != ungroupedTitle else {
            throw ProfileValidation(message: "「\(name)」用于没有分组的连接，请使用其他名称。")
        }
        return name
    }
}

struct ConnectionGroupTree {
    let byID: [UUID: ConnectionGroup]
    let children: [UUID?: [ConnectionGroup]]

    init(_ groups: [ConnectionGroup]) {
        byID = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        children = Dictionary(grouping: groups, by: \.parentID).mapValues { siblings in
            siblings.sorted { lhs, rhs in
                let order = lhs.name.localizedStandardCompare(rhs.name)
                return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
            }
        }
    }

    // Includes the requested group, then its parents up to the root.
    func lineage(_ id: UUID) -> [ConnectionGroup]? {
        var result: [ConnectionGroup] = []
        var current: UUID? = id
        var seen: Set<UUID> = []
        while let next = current {
            guard result.count < ConnectionGroup.maxDepth, seen.insert(next).inserted, let group = byID[next] else { return nil }
            result.append(group)
            current = group.parentID
        }
        return result
    }

    func path(_ id: UUID) -> String? {
        lineage(id)?.reversed().map(\.name).joined(separator: " / ")
    }

    func depthFirst(expanded: (UUID) -> Bool = { _ in true }) -> [(group: ConnectionGroup, depth: Int)] {
        var entries: [(ConnectionGroup, Int)] = []
        func visit(_ parent: UUID?, at depth: Int) {
            guard depth < ConnectionGroup.maxDepth else { return }
            for group in children[parent] ?? [] {
                entries.append((group, depth))
                if expanded(group.id) { visit(group.id, at: depth + 1) }
            }
        }
        visit(nil, at: 0)
        return entries
    }

    var choices: [(UUID?, String)] {
        [(nil, ConnectionGroup.ungroupedTitle)] + depthFirst().compactMap { entry in
            path(entry.group.id).map { (Optional(entry.group.id), $0) }
        }
    }

    func height(of id: UUID) -> Int {
        1 + (children[id]?.map { height(of: $0.id) }.max() ?? 0)
    }

    func validateMove(_ id: UUID, to parentID: UUID?) throws {
        guard let group = byID[id], lineage(id) != nil else {
            throw ProfileValidation(message: "此分组已不存在或无法移动。")
        }
        if let parentID {
            guard let line = lineage(parentID), !line.contains(where: { $0.id == id }),
                  line.count + height(of: id) <= ConnectionGroup.maxDepth else {
                throw ProfileValidation(message: "不能移入自身、子分组或超过 \(ConnectionGroup.maxDepth) 层的位置。")
            }
        }
        guard children[parentID]?.contains(where: { $0.id != id && $0.name == group.name }) != true else {
            throw ProfileValidation(message: "目标位置已有同名分组。")
        }
    }

    func parentChoices(for groupID: UUID?) -> [(UUID?, String)] {
        let height = groupID.map { self.height(of: $0) } ?? 1
        return [(nil, "顶层")] + depthFirst().compactMap { entry in
            guard let line = lineage(entry.group.id), line.count + height <= ConnectionGroup.maxDepth,
                  !line.contains(where: { $0.id == groupID }) else { return nil }
            return (entry.group.id, line.reversed().map(\.name).joined(separator: " / "))
        }
    }
}

struct ConnectionCatalog: Sendable {
    let profiles: [ConnectionProfile]
    let groups: [ConnectionGroup]
}

enum ServerIconPreset: String, CaseIterable, Sendable, Codable {
    // These identifiers are stored in SQLite, independently of the source SVG filenames.
    case terminal, bastion, database, desktop, server, cloud
    case network, router, cable
    case radioTower = "radio-tower"
    case satelliteDish = "satellite-dish"
    case cpu
    case hardDrive = "hard-drive"
    case container, layers, workflow
    case shieldCheck = "shield-check"
    case keyRound = "key-round"
    case lockKeyhole = "lock-keyhole"
    case squareCode = "square-code"
    case activity

    // Lucide 0.468.0, pinned to f12b0de177fbc2a6795e99be065887e72b237123 at
    // https://github.com/lucide-icons/lucide. Upstream notice: Assets.xcassets/LucideLicense.dataset.
    var assetName: String { "ServerIcon-\(rawValue)" }

    var title: String {
        switch self {
        case .terminal: "终端"
        case .bastion: "跳板"
        case .database: "数据库"
        case .desktop: "远程桌面"
        case .server: "服务器"
        case .cloud: "云主机"
        case .network: "网络"
        case .router: "路由器"
        case .cable: "网线"
        case .radioTower: "基站"
        case .satelliteDish: "卫星"
        case .cpu: "处理器"
        case .hardDrive: "硬盘"
        case .container: "容器"
        case .layers: "堆栈"
        case .workflow: "工作流"
        case .shieldCheck: "防护"
        case .keyRound: "密钥"
        case .lockKeyhole: "锁"
        case .squareCode: "代码"
        case .activity: "监控"
        }
    }
}

struct ConnectionProfile: Identifiable, Equatable, Sendable, Codable {
    private enum CodingKeys: String, CodingKey { case id, name, host, port, user, authentication, jumpID, groupID, icon }

    enum Authentication: String, CaseIterable, Sendable, Codable {
        case key, password, interactive, agent
        var isSupported: Bool { self == .key || self == .password }
        var title: String {
            switch self {
            case .key: "私钥文件"
            case .password: "密码"
            case .interactive: "键盘交互"
            case .agent: "本机 SSH Agent"
            }
        }
    }

    let id: UUID
    let name: String
    let host: String
    let port: UInt16
    let user: String
    let authentication: Authentication
    let jumpID: UUID?
    let groupID: UUID?
    let icon: ServerIconPreset

    init(id: UUID, name: String, host: String, port: UInt16, user: String, authentication: Authentication,
         jumpID: UUID? = nil, groupID: UUID? = nil, icon: ServerIconPreset = .terminal) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.user = user
        self.authentication = authentication
        self.jumpID = jumpID
        self.groupID = groupID
        self.icon = icon
    }

    var address: String { "\(user)@\(host.contains(":") ? "[\(host)]" : host):\(port)" }

    func matches(_ query: String, groupName: String) -> Bool {
        ConnectionSearch(query).matches(self, groupName: groupName)
    }
}

/// Keep matching and the displayed highlights under the same locale-aware rules.
struct ConnectionSearch {
    private let terms: [String]
    var isEmpty: Bool { terms.isEmpty }

    init(_ query: String) {
        terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    func matches(_ profile: ConnectionProfile, groupName: String) -> Bool {
        matches([profile.name, profile.address, groupName])
    }

    func matches(_ fields: [String]) -> Bool {
        terms.allSatisfy { term in fields.contains { $0.localizedStandardRange(of: term) != nil } }
    }

    func ranges(in text: String) -> [Range<String.Index>] {
        guard !terms.isEmpty else { return [] }
        var ranges: [Range<String.Index>] = []
        let source = text as NSString
        for term in Set(terms) {
            var start = text.startIndex
            while start < text.endIndex, let hit = text[start...].localizedStandardRange(of: term), !hit.isEmpty {
                let composed = source.rangeOfComposedCharacterSequences(for: NSRange(hit, in: text))
                if let range = Range(composed, in: text) { ranges.append(range) }
                start = hit.upperBound
            }
        }
        var merged: [Range<String.Index>] = []
        for hit in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let previous = merged.last, hit.lowerBound <= previous.upperBound {
                merged[merged.count - 1] = previous.lowerBound..<max(previous.upperBound, hit.upperBound)
            } else { merged.append(hit) }
        }
        return merged
    }
}

struct ForwardPreset: Identifiable, Equatable, Sendable, Codable {
    static let sessionHost = "localhost"
    // Keep the old host field readable for existing databases and archives.
    private enum CodingKeys: String, CodingKey { case id, name, ipv6, localPort, host, remotePort }
    let id: UUID
    let name: String
    let ipv6: Bool
    let localPort: UInt16
    let host: String
    let remotePort: UInt16

    fileprivate func validated() throws -> ForwardPreset {
        let name = try validatedProfileField(name, limit: 160, error: "请输入转发模板名称（最多 160 字节）。")
        let hostError = "请输入有效的转发目标 DNS 名称、IPv4 或 IPv6 地址，不带端口。"
        let host = try validatedProfileField(host, limit: 1_024, error: hostError)
        guard let normalized = ProfileDraft.normalizedHost(host) else { throw ProfileValidation(message: hostError) }
        guard remotePort > 0 else { throw ProfileValidation(message: "转发目标端口必须在 1 到 65535 之间。") }
        return ForwardPreset(id: id, name: name, ipv6: ipv6, localPort: localPort,
                             host: normalized, remotePort: remotePort)
    }
}

/// Portable metadata only. Never serialize the SQLite database, keys, or trust records.
struct ConnectionArchive: Sendable, Codable {
    static let maxBytes = 2 * 1024 * 1024
    static let formatName = "FastShell.connections"
    struct Forward: Sendable, Codable {
        let profileID: UUID
        let preset: ForwardPreset
    }

    let format: String
    let version: Int
    let groups: [ConnectionGroup]
    let profiles: [ConnectionProfile]
    let forwards: [Forward]

    init(groups: [ConnectionGroup] = [], profiles: [ConnectionProfile], forwards: [Forward] = []) {
        format = Self.formatName
        version = groups.contains { $0.parentID != nil || $0.icon != .folder } || profiles.contains { $0.icon == .desktop } ? 2 : 1
        self.groups = groups
        self.profiles = profiles
        self.forwards = forwards
    }

    func checkEnvelope() throws {
        guard format == Self.formatName, (1...2).contains(version) else {
            throw ProfileValidation(message: "不支持此 FastShell 配置文件的格式或版本。")
        }
        guard groups.count <= 512, profiles.count <= 1_024, forwards.count <= 4_096 else {
            throw ProfileValidation(message: "配置文件的分组、连接或转发模板数超过导入上限。")
        }
    }

    static func decode(_ bytes: Data) throws -> Self {
        guard bytes.count <= maxBytes else { throw ProfileValidation(message: "配置文件超过 2 MiB。") }
        let archive: Self
        do { archive = try JSONDecoder().decode(Self.self, from: bytes) }
        catch { throw ProfileValidation(message: "无法读取 FastShell 配置文件。请检查文件格式。") }
        try archive.checkEnvelope()
        return archive
    }

    func encodeFile() throws -> Data {
        try checkEnvelope()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= Self.maxBytes else { throw ProfileValidation(message: "导出文件超过 2 MiB。") }
        return data
    }
}

struct SavedWorkspace: Identifiable, Codable, Sendable {
    struct Entry: Codable, Sendable {
        let title: String
        let profileID: UUID?
        let remoteDirectory: String?
        let routeStamp: String?
    }
    struct Window: Codable, Sendable {
        let left: [Entry]
        let right: [Entry]
        let selectedLeft: Int?
        let selectedRight: Int?
        let split: Bool
        let focusRight: Bool
    }
    let id: UUID
    let name: String
    let windows: [Window]

    static func routeStamp(_ route: [ConnectionProfile]) -> String? {
        guard !route.isEmpty else { return nil }
        let fields = route.map { "\($0.host)\t\($0.port)\t\($0.user)\t\($0.authentication.rawValue)" }.joined(separator: "\n")
        return Data(SHA256.hash(data: Data(fields.utf8))).base64EncodedString()
    }

    static func permitsDirectory(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.utf8.count <= 4096,
              !path.unicodeScalars.contains(where: { c in
                  if CharacterSet.controlCharacters.contains(c) { return true }
                  switch c.value {
                  case 0x061c, 0x200e...0x200f, 0x2028...0x202e, 0x2066...0x2069: return true
                  default: return false
                  }
              }) else { return false }
        return path == "/" || path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    fileprivate func validate() throws {
        let count = windows.reduce(0) { $0 + $1.left.count + $1.right.count }
        guard (1...12).contains(windows.count), (1...64).contains(count) else {
            throw ProfileValidation(message: "工作区必须包含 1 至 12 个窗口和 1 至 64 个标签。")
        }
        for window in windows {
            guard window.split || (window.right.isEmpty && !window.focusRight),
                  window.selectedLeft.map(window.left.indices.contains) ?? window.left.isEmpty,
                  window.selectedRight.map(window.right.indices.contains) ?? window.right.isEmpty else {
                throw ProfileValidation(message: "工作区布局无效。")
            }
            for entry in window.left + window.right {
                _ = try validatedProfileField(entry.title, limit: 160, error: "工作区含有无效的标签名称。")
                if let path = entry.remoteDirectory, entry.profileID == nil || !Self.permitsDirectory(path) {
                    throw ProfileValidation(message: "工作区含有无效的远端目录。")
                }
            }
        }
    }
}

private func validatedProfileField(_ input: String, limit: Int, error: String) throws -> String {
    let value = input.trimmingCharacters(in: .whitespaces)
    guard !value.isEmpty, value.utf8.count <= limit,
          !input.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
        throw ProfileValidation(message: error)
    }
    return value
}

struct ProfileDraft: Identifiable {
    let id: UUID
    let editing: Bool
    var name: String
    var groupID: UUID?
    var icon: ServerIconPreset
    var host: String
    var port: String
    var user: String
    var authentication: ConnectionProfile.Authentication
    var jumpID: UUID?

    init(_ profile: ConnectionProfile? = nil, copying: Bool = false) {
        id = copying ? UUID() : profile?.id ?? UUID()
        editing = profile != nil && !copying
        name = profile.map { copying ? "\($0.name) 副本" : $0.name } ?? ""
        groupID = profile?.groupID
        icon = profile?.icon ?? .terminal
        host = profile?.host ?? ""
        port = profile.map { String($0.port) } ?? "22"
        user = profile?.user ?? ""
        authentication = profile?.authentication ?? .password
        jumpID = profile?.jumpID
    }

    func validated() throws -> ConnectionProfile {
        let host = try validatedProfileField(host, limit: 1_024, error: "请输入有效的 DNS 名称、IPv4 或 IPv6 地址。")
        guard let normalized = Self.normalizedHost(host) else {
            throw ProfileValidation(message: "请输入有效的 DNS 名称、IPv4 或 IPv6 地址，不带端口。")
        }
        let port = port.trimmingCharacters(in: .whitespaces)
        guard !port.isEmpty, port.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = UInt16(port), number > 0 else {
            throw ProfileValidation(message: "端口必须是 1 到 65535 的整数。")
        }
        let user = try validatedProfileField(user, limit: 255, error: "请输入用户名（最多 255 字节）。")
        guard !user.contains("@"), !user.contains(where: \.isWhitespace) else {
            throw ProfileValidation(message: "用户名不能包含空白或 @。")
        }
        guard jumpID != id else { throw ProfileValidation(message: "连接不能使用自身作为跳板。") }
        return ConnectionProfile(
            id: id,
            name: try validatedProfileField(name, limit: 160, error: "请输入连接名称（最多 160 字节）。"),
            host: normalized, port: number, user: user, authentication: authentication, jumpID: jumpID,
            groupID: groupID, icon: icon
        )
    }

    static func normalizedHost(_ host: String) -> String? {
        // Zone IDs are local-interface names, not part of the canonical SSH host identity.
        guard !host.contains("%"),
              !host.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        if host.contains(":") {
            let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
            var address = in6_addr()
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_pton(AF_INET6, bare, &address) == 1,
                  inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
            return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        }
        let input = host.hasSuffix(".") ? String(host.dropLast()) : host
        var components = URLComponents()
        components.scheme = "ssh"
        components.host = input
        guard let ascii = components.url?.host(percentEncoded: true)?.lowercased(), !ascii.isEmpty,
              ascii.utf8.count <= 253 else { return nil }
        if ascii.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) {
            var address = in_addr()
            guard inet_pton(AF_INET, ascii, &address) == 1 else { return nil }
            return ascii
        }
        let labels = ascii.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) || $0 == 45 }
        }) else { return nil }
        return ascii
    }
}

struct ProfileValidation: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct SSHHostKey: Equatable, Sendable {
    let encoded: String
    let fingerprint: String

    init?(encoded: String) {
        // RFC 8709: string "ssh-ed25519" followed by a 32-byte key string.
        let prefix: [UInt8] = [0, 0, 0, 11] + Array("ssh-ed25519".utf8) + [0, 0, 0, 32]
        guard let wire = Data(base64Encoded: encoded), wire.count == prefix.count + 32,
              wire.starts(with: prefix), wire.base64EncodedString() == encoded else { return nil }
        self.encoded = encoded
        let digest = Data(SHA256.hash(data: wire)).base64EncodedString().prefix { $0 != "=" }
        fingerprint = "SHA256:\(digest)"
    }

    init?(challenge: [UInt8]) {
        guard let text = String(bytes: challenge, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count == 2 else { return nil }
        let key = lines[1].split(separator: " ")
        guard key.count == 2, key[0] == "ssh-ed25519",
              let valid = Self(encoded: String(key[1])), valid.fingerprint == lines[0] else { return nil }
        self = valid
    }
}

private struct SSHHostEndpoint: Hashable {
    let host: String
    let port: UInt16

    init(_ profile: ConnectionProfile) throws {
        guard let host = ProfileDraft.normalizedHost(profile.host), profile.port > 0 else {
            throw ProfileValidation(message: "连接路线包含无效的主机名或端口。")
        }
        self.host = host
        port = profile.port
    }
}

actor ProfileStore {
    enum StoreError: Error { case unsupportedSchema, database, invalidRecord }
    enum Trust: Equatable, Sendable { case unknown, matches, changed(SSHHostKey) }
    private static let maxJumpHosts = 3
    private static let maxForwardPresets = 12
    private static let currentSchemaVersion: Int32 = 9
    private let location: URL?

    init(location: URL? = nil) { self.location = location }

    func profiles() throws -> [ConnectionProfile] {
        try withDatabase(readAll)
    }

    func catalog() throws -> ConnectionCatalog {
        try withDatabase { database in
            try transaction(on: database, immediate: false) {
                try ConnectionCatalog(profiles: readAll(database), groups: readGroups(database))
            }
        }
    }

    func exportConnections() throws -> ConnectionArchive {
        try withDatabase { database in
            try transaction(on: database, immediate: false) {
                let profiles = try readAll(database), groups = try readGroups(database)
                try ConnectionArchive(groups: groups, profiles: profiles).checkEnvelope()
                let forwards = try profiles.flatMap { profile in
                    try readForwardPresets(for: profile.id, on: database).map { ConnectionArchive.Forward(profileID: profile.id, preset: $0) }
                }
                let archive = ConnectionArchive(groups: groups, profiles: profiles, forwards: forwards)
                try archive.checkEnvelope()
                return archive
            }
        }
    }

    /// Import is additive and atomic. Foreign IDs never address existing local profiles or credentials.
    func importConnections(_ archive: ConnectionArchive) throws -> ConnectionCatalog {
        try archive.checkEnvelope()
        return try withDatabase { database in
            try transaction(on: database) {
                let groups = try archive.groups.map {
                    try ConnectionGroup(id: $0.id, name: ConnectionGroup.validatedName($0.name), parentID: $0.parentID, icon: $0.icon)
                }
                let incoming = ConnectionGroupTree(groups)
                guard incoming.byID.count == groups.count, groups.allSatisfy({ incoming.lineage($0.id) != nil }) else {
                    throw ProfileValidation(message: "导入文件的分组标识重复，或分组层级无效。")
                }
                for siblings in incoming.children.values {
                    guard Set(siblings.map { Data($0.name.utf8) }).count == siblings.count else {
                        throw ProfileValidation(message: "导入文件在同一个文件夹下有重名分组。")
                    }
                }
                var groupIDs: [UUID: UUID] = [:]
                var local = ConnectionGroupTree(try readGroups(database)).children
                for (group, _) in incoming.depthFirst() {
                    let parentID = group.parentID.flatMap { groupIDs[$0] }
                    if let existing = local[parentID]?.first(where: { $0.name.utf8.elementsEqual(group.name.utf8) }) {
                        groupIDs[group.id] = existing.id
                    } else {
                        let copy = ConnectionGroup(id: UUID(), name: group.name, parentID: parentID, icon: group.icon)
                        try writeGroup(copy, editing: false, on: database)
                        groupIDs[group.id] = copy.id
                        local[parentID, default: []].append(copy)
                    }
                }

                var copies: [UUID: UUID] = [:]
                for profile in archive.profiles {
                    guard copies.updateValue(UUID(), forKey: profile.id) == nil else { throw ProfileValidation(message: "导入文件含有重复的连接标识。") }
                }
                var imported: [UUID: ConnectionProfile] = [:]
                for profile in archive.profiles {
                    var draft = ProfileDraft(profile, copying: true)
                    draft.name = profile.name
                    if let groupID = profile.groupID {
                        guard let local = groupIDs[groupID] else { throw ProfileValidation(message: "导入连接引用了不存在的分组。") }
                        draft.groupID = local
                    }
                    if let jumpID = profile.jumpID {
                        guard let local = copies[jumpID] else { throw ProfileValidation(message: "导入连接引用了不存在的跳板。") }
                        draft.jumpID = local
                    }
                    let valid = try draft.validated()
                    guard let id = copies[profile.id] else { throw StoreError.invalidRecord }
                    imported[id] = ConnectionProfile(id: id, name: valid.name, host: valid.host, port: valid.port,
                                                     user: valid.user, authentication: valid.authentication,
                                                     jumpID: valid.jumpID, groupID: valid.groupID, icon: valid.icon)
                }
                let ordered = try imported.values.map { ($0, try Self.connectionPlan(for: $0, stored: imported).count) }
                    .sorted { $0.1 < $1.1 }
                for (profile, _) in ordered { try insertProfile(profile, replacing: false, on: database) }
                var presetIDs: [UUID: Set<UUID>] = [:]
                for forward in archive.forwards {
                    guard let owner = copies[forward.profileID], presetIDs[owner, default: []].insert(forward.preset.id).inserted,
                          presetIDs[owner, default: []].count <= Self.maxForwardPresets else {
                        throw ProfileValidation(message: "转发模板缺少所属连接、重复或数量超限。")
                    }
                    try writeForwardPreset(forward.preset.validated(), for: owner, on: database)
                }
                return try ConnectionCatalog(profiles: readAll(database), groups: readGroups(database))
            }
        }
    }

    func savedWorkspaces() throws -> [SavedWorkspace] {
        try withDatabase { database in
            try statement("SELECT id, name, payload FROM named_workspaces ORDER BY name COLLATE NOCASE, id", on: database) { row in
                var result: [SavedWorkspace] = []
                while true {
                    switch sqlite3_step(row) {
                    case SQLITE_DONE: return result
                    case SQLITE_ROW:
                        guard let id = UUID(uuidString: try text(0, on: row)), result.count < 24 else { throw StoreError.invalidRecord }
                        let name = try text(1, on: row)
                        let bytes = Data(try text(2, on: row).utf8)
                        let windows = try JSONDecoder().decode([SavedWorkspace.Window].self, from: bytes)
                        let workspace = SavedWorkspace(id: id, name: name, windows: windows)
                        try workspace.validate()
                        result.append(workspace)
                    default: throw StoreError.database
                    }
                }
            }
        }
    }

    func saveWorkspace(named input: String, windows: [SavedWorkspace.Window]) throws {
        let name = try validatedProfileField(input, limit: 120, error: "请输入工作区名称（最多 120 字节）。")
        let workspace = SavedWorkspace(id: UUID(), name: name, windows: windows)
        try workspace.validate()
        let payload = try JSONEncoder().encode(windows)
        guard payload.count <= 524_288 else { throw ProfileValidation(message: "工作区保存内容超过上限。") }
        try withDatabase { database in
            try transaction(on: database) {
                try statement("""
                    INSERT INTO named_workspaces(id, name, payload)
                    SELECT ?1, ?2, ?3 WHERE (SELECT COUNT(*) FROM named_workspaces) < 24
                    ON CONFLICT(name) DO NOTHING
                    """, on: database) { row in
                    try bind(workspace.id.uuidString, at: 1, on: row)
                    try bind(name, at: 2, on: row)
                    try bind(String(decoding: payload, as: UTF8.self), at: 3, on: row)
                    guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                    guard sqlite3_changes(database) == 1 else { throw ProfileValidation(message: "工作区已达上限或此名称已存在。") }
                }
            }
        }
    }

    func deleteWorkspace(_ id: UUID) throws {
        try withDatabase { database in
            try statement("DELETE FROM named_workspaces WHERE id = ?1", on: database) { row in
                try bind(id.uuidString, at: 1, on: row)
                guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
            }
        }
    }

    func createGroup(named input: String, parentID: UUID? = nil, icon: ConnectionGroup.Icon = .folder) throws -> ConnectionCatalog {
        try saveGroup(id: UUID(), named: input, parentID: parentID, icon: icon, editing: false)
    }

    func renameGroup(_ id: UUID, named input: String) throws -> ConnectionCatalog {
        try withDatabase { database in
            try transaction(on: database) {
                guard let existing = try readGroups(database).first(where: { $0.id == id }) else {
                    throw ProfileValidation(message: "此分组已不存在。")
                }
                let group = try ConnectionGroup(id: id, name: ConnectionGroup.validatedName(input),
                                                parentID: existing.parentID, icon: existing.icon)
                try writeGroup(group, editing: true, on: database)
                return try ConnectionCatalog(profiles: readAll(database), groups: readGroups(database))
            }
        }
    }

    func updateGroup(_ id: UUID, named input: String, parentID: UUID?, icon: ConnectionGroup.Icon) throws -> ConnectionCatalog {
        try saveGroup(id: id, named: input, parentID: parentID, icon: icon, editing: true)
    }

    /// Reparent the current record, not the snapshot captured at drag start.
    func moveGroup(_ id: UUID, to parentID: UUID?) throws -> ConnectionCatalog {
        try withDatabase { database in
            try transaction(on: database) {
                let groups = try readGroups(database)
                let tree = ConnectionGroupTree(groups)
                try tree.validateMove(id, to: parentID)
                if let current = tree.byID[id], current.parentID != parentID {
                    let moved = ConnectionGroup(id: id, name: current.name, parentID: parentID, icon: current.icon)
                    try writeGroup(moved, editing: true, on: database)
                }
                return try ConnectionCatalog(profiles: readAll(database), groups: readGroups(database))
            }
        }
    }

    enum GroupedConnectionKind { case ssh, rdp, service }

    func moveConnection(_ id: UUID, kind: GroupedConnectionKind, to parentID: UUID?) throws {
        let table = switch kind { case .ssh: "profiles"; case .rdp: "rdp_profiles"; case .service: "service_profiles" }
        try withDatabase { database in
            try statement("""
                UPDATE \(table) SET group_id = ?2 WHERE id = ?1
                    AND (?2 IS NULL OR EXISTS (SELECT 1 FROM connection_groups WHERE id = ?2))
                """, on: database) { row in
                try bind(id.uuidString, at: 1, on: row)
                try bind(parentID?.uuidString, at: 2, on: row)
                guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                guard sqlite3_changes(database) == 1 else {
                    throw ProfileValidation(message: "连接或目标分组已不存在。")
                }
            }
        }
    }

    private func saveGroup(id: UUID, named input: String, parentID: UUID?, icon: ConnectionGroup.Icon,
                           editing: Bool) throws -> ConnectionCatalog {
        let group = try ConnectionGroup(id: id, name: ConnectionGroup.validatedName(input), parentID: parentID, icon: icon)
        return try withDatabase { database in
            try transaction(on: database) {
                let others = try readGroups(database).filter { $0.id != id }
                let proposed = others + [group]
                let tree = ConnectionGroupTree(proposed)
                guard proposed.allSatisfy({ tree.lineage($0.id) != nil }) else {
                    throw ProfileValidation(message: "父分组不存在、形成循环，或分组超过 \(ConnectionGroup.maxDepth) 层。")
                }
                try writeGroup(group, editing: editing, on: database)
                return try ConnectionCatalog(profiles: readAll(database), groups: readGroups(database))
            }
        }
    }

    private func writeGroup(_ group: ConnectionGroup, editing: Bool, on database: OpaquePointer) throws {
        let sql = editing ? """
            UPDATE connection_groups SET name = ?2, parent_id = ?3, icon = ?4 WHERE id = ?1
            AND NOT EXISTS (SELECT 1 FROM connection_groups WHERE parent_id IS ?3 AND name = ?2 AND id <> ?1)
            """ : """
            INSERT INTO connection_groups (id, name, parent_id, icon, legacy_key)
            VALUES (?1, ?2, ?3, ?4, ?1) ON CONFLICT DO NOTHING
            """
        try statement(sql, on: database) { row in
            try bind(group.id.uuidString, at: 1, on: row)
            try bind(group.name, at: 2, on: row)
            try bind(group.parentID?.uuidString, at: 3, on: row)
            try bind(group.icon.rawValue, at: 4, on: row)
            guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
            guard sqlite3_changes(database) == 1 else {
                throw ProfileValidation(message: "分组已不存在，或同一个文件夹下已使用此名称。")
            }
        }
    }

    func deleteGroup(_ id: UUID) throws -> ConnectionCatalog {
        try withDatabase { database in
            try transaction(on: database) {
                guard try !readGroups(database).contains(where: { $0.parentID == id }) else {
                    throw ProfileValidation(message: "请先移动或删除其中的子分组。")
                }
                // Only the organization record is removed. Routes, credentials and presets stay intact.
                for sql in ["UPDATE profiles SET group_id = NULL WHERE group_id = ?1", "DELETE FROM connection_groups WHERE id = ?1"] {
                    try statement(sql, on: database) { row in
                        try bind(id.uuidString, at: 1, on: row)
                        guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                    }
                }
                return try ConnectionCatalog(profiles: readAll(database), groups: readGroups(database))
            }
        }
    }

    func connectionPlan(for profile: ConnectionProfile) throws -> [ConnectionProfile] {
        try withDatabase { try connectionPlan(for: profile, on: $0) }
    }

    /// Resolve a saved destination and all of its jumps from the same catalog snapshot.
    func savedConnectionPlan(id: UUID) throws -> [ConnectionProfile]? {
        try withDatabase { database in
            let stored = try profileIndex(on: database)
            guard let profile = stored[id] else { return nil }
            return try Self.connectionPlan(for: profile, stored: stored)
        }
    }

    func connectionPlan(for profile: ConnectionProfile, on database: OpaquePointer) throws -> [ConnectionProfile] {
        let stored = try profile.jumpID == nil ? [:] : profileIndex(on: database)
        return try Self.connectionPlan(for: profile, stored: stored)
    }

    private static func connectionPlan(for profile: ConnectionProfile,
                                       stored: [UUID: ConnectionProfile]) throws -> [ConnectionProfile] {
        var reversed: [ConnectionProfile] = []
        var ids: Set<UUID> = []
        var endpoints: Set<SSHHostEndpoint> = []
        var current = profile
        while true {
            ids.insert(current.id)
            guard endpoints.insert(try SSHHostEndpoint(current)).inserted else {
                throw ProfileValidation(message: "连接的跳板路线不能重复使用同一主机和端口。")
            }
            reversed.append(current)
            guard let jumpID = current.jumpID else { return Array(reversed.reversed()) }
            guard !ids.contains(jumpID) else { throw ProfileValidation(message: "连接的跳板路线存在循环。") }
            guard reversed.count <= maxJumpHosts else { throw ProfileValidation(message: "连接最多支持 3 个跳板。") }
            guard let jump = stored[jumpID] else { throw ProfileValidation(message: "连接引用的跳板配置不存在。") }
            guard jump.authentication.isSupported else { throw ProfileValidation(message: "跳板须使用密码或私钥文件认证。") }
            current = jump
        }
    }

    private func profileIndex(on database: OpaquePointer) throws -> [UUID: ConnectionProfile] {
        var byID: [UUID: ConnectionProfile] = [:]
        for profile in try readAll(database) {
            guard byID.updateValue(profile, forKey: profile.id) == nil else { throw StoreError.invalidRecord }
        }
        return byID
    }

    func save(_ profile: ConnectionProfile) throws -> [ConnectionProfile] {
        try saveProfile(profile) { _, _ in }
    }

    func saveProfile(_ profile: ConnectionProfile, credentialChange: (OpaquePointer, URL) throws -> Void) throws -> [ConnectionProfile] {
        try withDatabase { database, location in
            try transaction(on: database) {
                try writeProfile(profile, on: database)
                try credentialChange(database, location)
                return try readAll(database)
            }
        }
    }

    private func writeProfile(_ profile: ConnectionProfile, on database: OpaquePointer) throws {
        if let groupID = profile.groupID {
            try statement("SELECT 1 FROM connection_groups WHERE id = ?1", on: database) { row in
                try bind(groupID.uuidString, at: 1, on: row)
                switch sqlite3_step(row) {
                case SQLITE_ROW: break
                case SQLITE_DONE: throw ProfileValidation(message: "请选择现有的分组。")
                default: throw StoreError.database
                }
            }
        }
        var proposed = try profileIndex(on: database)
        proposed[profile.id] = profile
        // A jump edit can also invalidate the route of any profile referring to it, directly or indirectly.
        for target in proposed.values { _ = try Self.connectionPlan(for: target, stored: proposed) }
        try insertProfile(profile, replacing: true, on: database)
    }

    private func insertProfile(_ profile: ConnectionProfile, replacing: Bool, on database: OpaquePointer) throws {
        let insert = """
            INSERT INTO profiles (id, name, host, port, username, authentication, jump_profile_id, group_id, icon)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
            """
        let update = """
            ON CONFLICT(id) DO UPDATE SET name=excluded.name, host=excluded.host, port=excluded.port,
              username=excluded.username, authentication=excluded.authentication,
              jump_profile_id=excluded.jump_profile_id, group_id=excluded.group_id, icon=excluded.icon
            """
        try statement(replacing ? insert + "\n" + update : insert, on: database) { row in
            for (index, value) in [(1, profile.id.uuidString), (2, profile.name), (3, profile.host),
                                   (5, profile.user), (6, profile.authentication.rawValue), (9, profile.icon.rawValue)] {
                try bind(value, at: Int32(index), on: row)
            }
            try bind(profile.jumpID?.uuidString, at: 7, on: row)
            try bind(profile.groupID?.uuidString, at: 8, on: row)
            guard sqlite3_bind_int(row, 4, Int32(profile.port)) == SQLITE_OK,
                  sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
        }
    }

    func remove(_ id: UUID) throws -> [ConnectionProfile] {
        try mutate { database in
            try statement("SELECT 1 FROM profiles WHERE jump_profile_id = ?1 LIMIT 1", on: database) { row in
                try bind(id.uuidString, at: 1, on: row)
                switch sqlite3_step(row) {
                case SQLITE_DONE: break
                case SQLITE_ROW: throw ProfileValidation(message: "此配置正在用作跳板，请先修改引用它的连接。")
                default: throw StoreError.database
                }
            }
            try statement("DELETE FROM profiles WHERE id = ?1", on: database) { row in
                try bind(id.uuidString, at: 1, on: row)
                guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
            }
        }
    }

    func forwardPresets(for profile: UUID) throws -> [ForwardPreset] {
        try withDatabase { try readForwardPresets(for: profile, on: $0) }
    }

    private func readForwardPresets(for profile: UUID, on database: OpaquePointer) throws -> [ForwardPreset] {
        try statement("""
            SELECT id, name, ipv6, local_port, host, remote_port FROM forward_presets
            WHERE profile_id = ?1 ORDER BY name COLLATE NOCASE, id
            """, on: database) { row in
                try bind(profile.uuidString, at: 1, on: row)
            var presets: [ForwardPreset] = []
            while true {
                switch sqlite3_step(row) {
                case SQLITE_DONE: return presets
                case SQLITE_ROW:
                    let ipv6 = sqlite3_column_int64(row, 2)
                    guard let id = UUID(uuidString: try text(0, on: row)), (0...1).contains(ipv6),
                          let localPort = UInt16(exactly: sqlite3_column_int64(row, 3)),
                          let remotePort = UInt16(exactly: sqlite3_column_int64(row, 5)),
                          remotePort > 0 else { throw StoreError.invalidRecord }
                    presets.append(try ForwardPreset(id: id, name: text(1, on: row), ipv6: ipv6 == 1,
                                                     localPort: localPort, host: text(4, on: row), remotePort: remotePort))
                default: throw StoreError.database
                }
            }
        }
    }

    func saveForwardPreset(_ preset: ForwardPreset, for profile: UUID) throws {
        let preset = try preset.validated()
        try withDatabase { database in
            try transaction(on: database) {
                // Check the parent and count other presets under the write lock so edits work at the cap.
                try statement("""
                    SELECT (SELECT COUNT(*) FROM forward_presets WHERE profile_id = ?1 AND id <> ?2)
                    FROM profiles WHERE id = ?1
                    """, on: database) { row in
                    try bind(profile.uuidString, at: 1, on: row)
                    try bind(preset.id.uuidString, at: 2, on: row)
                    switch sqlite3_step(row) {
                    case SQLITE_DONE: throw ProfileValidation(message: "转发模板所属的连接配置不存在。")
                    case SQLITE_ROW:
                        guard sqlite3_column_int64(row, 0) < Int64(Self.maxForwardPresets) else {
                            throw ProfileValidation(message: "每个连接最多可保存 \(Self.maxForwardPresets) 个转发模板。")
                        }
                    default: throw StoreError.database
                    }
                }
                try writeForwardPreset(preset, for: profile, on: database)
            }
        }
    }

    private func writeForwardPreset(_ preset: ForwardPreset, for profile: UUID, on database: OpaquePointer) throws {
        try statement("""
            INSERT INTO forward_presets (profile_id, id, name, ipv6, local_port, host, remote_port)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
            ON CONFLICT(profile_id, id) DO UPDATE SET name=excluded.name, ipv6=excluded.ipv6,
              local_port=excluded.local_port, host=excluded.host, remote_port=excluded.remote_port
            """, on: database) { row in
            try bind(profile.uuidString, at: 1, on: row)
            try bind(preset.id.uuidString, at: 2, on: row)
            try bind(preset.name, at: 3, on: row)
            try bind(preset.host, at: 6, on: row)
            guard sqlite3_bind_int(row, 4, preset.ipv6 ? 1 : 0) == SQLITE_OK,
                  sqlite3_bind_int(row, 5, Int32(preset.localPort)) == SQLITE_OK,
                  sqlite3_bind_int(row, 7, Int32(preset.remotePort)) == SQLITE_OK,
                  sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
        }
    }

    func removeForwardPreset(_ id: UUID, for profile: UUID) throws {
        try withDatabase { database in
            try statement("DELETE FROM forward_presets WHERE profile_id = ?1 AND id = ?2", on: database) { row in
                try bind(profile.uuidString, at: 1, on: row)
                try bind(id.uuidString, at: 2, on: row)
                guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
            }
        }
    }

    func checkTrust(for profile: ConnectionProfile, offered: SSHHostKey, remember: Bool = false,
                    via: [ConnectionProfile] = []) throws -> Trust {
        let endpoint = try SSHHostEndpoint(profile)
        guard via.count <= Self.maxJumpHosts else { throw ProfileValidation(message: "连接最多支持 3 个跳板。") }
        let prefix = try via.map { try SSHHostEndpoint($0) }
        guard Set(prefix + [endpoint]).count == prefix.count + 1 else {
            throw ProfileValidation(message: "连接的跳板路线不能重复使用同一主机和端口。")
        }
        // Each canonical host and numeric port occupies a separate, unambiguous field. Order matters.
        let route = prefix.isEmpty ? nil : prefix.flatMap { [$0.host, String($0.port)] }.joined(separator: "\n")
        return try withDatabase { database in
            guard remember else { return try compareTrust(on: database, endpoint: endpoint, route: route, offered: offered) }
            return try transaction(on: database) {
                let existing = try compareTrust(on: database, endpoint: endpoint, route: route, offered: offered)
                guard existing == .unknown else { return existing }
                let sql = route == nil
                    ? "INSERT INTO host_trust (host, port, public_key) VALUES (?1, ?2, ?3)"
                    : "INSERT INTO routed_host_trust (host, port, public_key, route) VALUES (?1, ?2, ?3, ?4)"
                try statement(sql, on: database) { row in
                    try bind(endpoint.host, at: 1, on: row)
                    try bind(offered.encoded, at: 3, on: row)
                    if let route { try bind(route, at: 4, on: row) }
                    guard sqlite3_bind_int(row, 2, Int32(endpoint.port)) == SQLITE_OK,
                          sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                }
                return .matches
            }
        }
    }

    private func compareTrust(on database: OpaquePointer, endpoint: SSHHostEndpoint, route: String?,
                              offered: SSHHostKey) throws -> Trust {
        let sql = route == nil
            ? "SELECT public_key FROM host_trust WHERE host = ?1 AND port = ?2"
            : "SELECT public_key FROM routed_host_trust WHERE host = ?1 AND port = ?2 AND route = ?3"
        return try statement(sql, on: database) { row in
            try bind(endpoint.host, at: 1, on: row)
            if let route { try bind(route, at: 3, on: row) }
            guard sqlite3_bind_int(row, 2, Int32(endpoint.port)) == SQLITE_OK else { throw StoreError.database }
            switch sqlite3_step(row) {
            case SQLITE_DONE: return .unknown
            case SQLITE_ROW:
                guard let bytes = sqlite3_column_text(row, 0),
                      let encoded = String(bytes: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(row, 0))), encoding: .utf8),
                      let known = SSHHostKey(encoded: encoded) else { throw StoreError.invalidRecord }
                // The fingerprint is for display only.
                return known.encoded == offered.encoded ? .matches : .changed(known)
            default: throw StoreError.database
            }
        }
    }

    private func mutate(_ change: (OpaquePointer) throws -> Void) throws -> [ConnectionProfile] {
        try withDatabase { database in
            try transaction(on: database) {
                try change(database)
                return try readAll(database)
            }
        }
    }

    private func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try withDatabase { database, _ in try body(database) }
    }

    func withDatabase<T>(_ body: (OpaquePointer, URL) throws -> T) throws -> T {
        let url: URL
        if let location { url = location }
        else {
            url = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
                .appendingPathComponent("com.fastshell.workbench", isDirectory: true)
                .appendingPathComponent("FastShell.sqlite")
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var pointer: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil)
        defer { if let pointer { sqlite3_close(pointer) } }
        guard result == SQLITE_OK, let database = pointer else { throw StoreError.database }
        sqlite3_busy_timeout(database, 2_000)
        try execute("PRAGMA foreign_keys = ON", on: database)
        let version = try schemaVersion(database)
        guard (0...Self.currentSchemaVersion).contains(version) else { throw StoreError.unsupportedSchema }
        if version < Self.currentSchemaVersion {
            try transaction(on: database) {
                // Another window or instance may have initialized the file while we waited for the lock.
                let current = try schemaVersion(database)
                guard (0...Self.currentSchemaVersion).contains(current) else { throw StoreError.unsupportedSchema }
                if current == 0 {
                    try execute("""
                        CREATE TABLE profiles (id TEXT NOT NULL PRIMARY KEY, name TEXT NOT NULL,
                          group_name TEXT NOT NULL, host TEXT NOT NULL, port INTEGER NOT NULL CHECK(port BETWEEN 1 AND 65535),
                          username TEXT NOT NULL, authentication TEXT NOT NULL);
                        """, on: database)
                }
                if current < 2 {
                    try execute("""
                        CREATE TABLE host_trust (host TEXT NOT NULL, port INTEGER NOT NULL CHECK(port BETWEEN 1 AND 65535),
                          public_key TEXT NOT NULL, PRIMARY KEY (host, port));
                        """, on: database)
                }
                if current < 3 {
                    try execute("""
                        CREATE TABLE profile_passwords (
                          profile_id TEXT NOT NULL PRIMARY KEY REFERENCES profiles(id) ON DELETE CASCADE,
                          public_key TEXT NOT NULL,
                          sealed BLOB NOT NULL CHECK(typeof(sealed) = 'blob' AND length(sealed) BETWEEN 28 AND 4124));
                        CREATE TRIGGER discard_password_on_endpoint_change
                        AFTER UPDATE OF host, port, username, authentication ON profiles
                        WHEN NEW.host <> OLD.host OR NEW.port <> OLD.port OR NEW.username <> OLD.username
                          OR NEW.authentication <> OLD.authentication
                        BEGIN DELETE FROM profile_passwords WHERE profile_id = OLD.id; END;
                        """, on: database)
                }
                if current < 4 {
                    try execute("""
                        ALTER TABLE profiles ADD COLUMN jump_profile_id TEXT REFERENCES profiles(id) ON DELETE RESTRICT;
                        CREATE INDEX profiles_jump_profile_id ON profiles(jump_profile_id);
                        CREATE TABLE routed_host_trust (
                          route TEXT NOT NULL CHECK(length(route) > 0), host TEXT NOT NULL,
                          port INTEGER NOT NULL CHECK(port BETWEEN 1 AND 65535), public_key TEXT NOT NULL,
                          PRIMARY KEY (route, host, port));
                        ALTER TABLE profile_passwords ADD COLUMN route TEXT NOT NULL DEFAULT '';
                        CREATE TRIGGER discard_password_on_route_change
                        AFTER UPDATE OF jump_profile_id, host, port, username, authentication ON profiles
                        WHEN NEW.jump_profile_id IS NOT OLD.jump_profile_id OR NEW.host <> OLD.host
                          OR NEW.port <> OLD.port OR NEW.username <> OLD.username
                          OR NEW.authentication <> OLD.authentication
                        BEGIN
                          DELETE FROM profile_passwords WHERE profile_id IN (
                            WITH RECURSIVE affected(id) AS (
                              SELECT OLD.id
                              UNION
                              SELECT p.id FROM profiles p JOIN affected a ON p.jump_profile_id = a.id
                            )
                            SELECT id FROM affected);
                        END;
                        """, on: database)
                }
                if current < 5 {
                    try execute("""
                        CREATE TABLE forward_presets (
                          profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
                          id TEXT NOT NULL,
                          name TEXT NOT NULL,
                          ipv6 INTEGER NOT NULL CHECK(ipv6 IN (0, 1)),
                          local_port INTEGER NOT NULL CHECK(typeof(local_port) = 'integer' AND local_port BETWEEN 0 AND 65535),
                          host TEXT NOT NULL,
                          remote_port INTEGER NOT NULL CHECK(typeof(remote_port) = 'integer' AND remote_port BETWEEN 1 AND 65535),
                          PRIMARY KEY (profile_id, id));
                        """, on: database)
                }
                if current < 6 { try migrateConnectionGroups(on: database) }
                if current < 7 {
                    try execute("""
                        CREATE TABLE configured_credentials (
                          profile_id TEXT NOT NULL PRIMARY KEY REFERENCES profiles(id) ON DELETE CASCADE,
                          route TEXT NOT NULL, public_key TEXT,
                          sealed BLOB NOT NULL CHECK(typeof(sealed) = 'blob' AND length(sealed) BETWEEN 29 AND 69664));
                        CREATE TRIGGER discard_configured_credential_on_route_change
                        AFTER UPDATE OF jump_profile_id, host, port, username, authentication ON profiles
                        WHEN NEW.jump_profile_id IS NOT OLD.jump_profile_id OR NEW.host <> OLD.host
                          OR NEW.port <> OLD.port OR NEW.username <> OLD.username
                          OR NEW.authentication <> OLD.authentication
                        BEGIN
                          DELETE FROM configured_credentials WHERE profile_id IN (
                            WITH RECURSIVE affected(id) AS (
                              SELECT OLD.id
                              UNION
                              SELECT p.id FROM profiles p JOIN affected a ON p.jump_profile_id = a.id
                            )
                            SELECT id FROM affected);
                        END;
                        """, on: database)
                }
                if current < 8 {
                    try execute("""
                        CREATE TABLE IF NOT EXISTS named_workspaces (
                          id TEXT NOT NULL PRIMARY KEY, name TEXT NOT NULL UNIQUE,
                          payload TEXT NOT NULL CHECK(length(CAST(payload AS BLOB)) <= 524288));
                        """, on: database)
                }
                if current < 9 {
                    // Retain the table and primary keys referenced by SSH, RDP and their credentials.
                    // The old globally unique name becomes an unused storage key; names are now sibling-scoped.
                    try execute("""
                        ALTER TABLE connection_groups RENAME COLUMN name TO legacy_key;
                        ALTER TABLE connection_groups ADD COLUMN name TEXT NOT NULL DEFAULT '';
                        ALTER TABLE connection_groups ADD COLUMN parent_id TEXT REFERENCES connection_groups(id) ON DELETE RESTRICT;
                        ALTER TABLE connection_groups ADD COLUMN icon TEXT NOT NULL DEFAULT 'folder';
                        UPDATE connection_groups SET name = legacy_key;
                        CREATE UNIQUE INDEX connection_groups_sibling_name ON connection_groups(IFNULL(parent_id, ''), name);
                        CREATE INDEX connection_groups_parent ON connection_groups(parent_id);
                        """, on: database)
                }
                try execute("PRAGMA user_version = \(Self.currentSchemaVersion)", on: database)
            }
        }
        return try body(database, url)
    }

    private func migrateConnectionGroups(on database: OpaquePointer) throws {
        try execute("""
            CREATE TABLE connection_groups (id TEXT NOT NULL PRIMARY KEY, name TEXT NOT NULL UNIQUE);
            ALTER TABLE profiles ADD COLUMN group_id TEXT REFERENCES connection_groups(id) ON DELETE RESTRICT;
            ALTER TABLE profiles ADD COLUMN icon TEXT NOT NULL DEFAULT 'terminal';
            """, on: database)
        // The old editor represented an empty selection by writing this exact label. Preserve every
        // other name byte for byte; normalization would merge distinct existing groups.
        try statement("SELECT DISTINCT group_name FROM profiles WHERE group_name <> ?1", on: database) { names in
            try bind(ConnectionGroup.ungroupedTitle, at: 1, on: names)
            try statement("INSERT INTO connection_groups (id, name) VALUES (?1, ?2)", on: database) { insert in
                while true {
                    switch sqlite3_step(names) {
                    case SQLITE_DONE: return
                    case SQLITE_ROW:
                        try bind(UUID().uuidString, at: 1, on: insert)
                        try bind(text(0, on: names), at: 2, on: insert)
                        guard sqlite3_step(insert) == SQLITE_DONE, sqlite3_reset(insert) == SQLITE_OK else {
                            throw StoreError.database
                        }
                    default: throw StoreError.database
                    }
                }
            }
        }
        try execute("""
            UPDATE profiles SET group_id = (SELECT id FROM connection_groups WHERE name = profiles.group_name);
            ALTER TABLE profiles DROP COLUMN group_name;
            CREATE INDEX profiles_group_id ON profiles(group_id);
            """, on: database)
    }

    private func schemaVersion(_ database: OpaquePointer) throws -> Int32 {
        try statement("PRAGMA user_version", on: database) { row in
            guard sqlite3_step(row) == SQLITE_ROW else { throw StoreError.database }
            return sqlite3_column_int(row, 0)
        }
    }

    private func readGroups(_ database: OpaquePointer) throws -> [ConnectionGroup] {
        try statement("SELECT id, name, parent_id, icon FROM connection_groups ORDER BY name COLLATE NOCASE, id", on: database) { row in
            var groups: [ConnectionGroup] = []
            while true {
                switch sqlite3_step(row) {
                case SQLITE_DONE: return groups
                case SQLITE_ROW:
                    guard let id = try uuid(0, on: row) else { throw StoreError.invalidRecord }
                    let icon = ConnectionGroup.Icon(rawValue: try text(3, on: row)) ?? .folder
                    groups.append(try ConnectionGroup(id: id, name: text(1, on: row), parentID: uuid(2, on: row), icon: icon))
                default: throw StoreError.database
                }
            }
        }
    }

    private func readAll(_ database: OpaquePointer) throws -> [ConnectionProfile] {
        try statement("SELECT id, name, host, port, username, authentication, jump_profile_id, group_id, icon FROM profiles ORDER BY id",
                      on: database) { row in
            var profiles: [ConnectionProfile] = []
            while true {
                switch sqlite3_step(row) {
                case SQLITE_DONE: return profiles
                case SQLITE_ROW:
                    guard let id = try uuid(0, on: row),
                          let port = UInt16(exactly: sqlite3_column_int64(row, 3)), port > 0,
                          let auth = ConnectionProfile.Authentication(rawValue: try text(5, on: row)) else { throw StoreError.invalidRecord }
                    let icon = ServerIconPreset(rawValue: try text(8, on: row)) ?? .terminal
                    profiles.append(try ConnectionProfile(id: id, name: text(1, on: row), host: text(2, on: row),
                                                          port: port, user: text(4, on: row), authentication: auth,
                                                          jumpID: uuid(6, on: row), groupID: uuid(7, on: row), icon: icon))
                default: throw StoreError.database
                }
            }
        }
    }

    private func uuid(_ index: Int32, on row: OpaquePointer) throws -> UUID? {
        if sqlite3_column_type(row, index) == SQLITE_NULL { return nil }
        guard let id = UUID(uuidString: try text(index, on: row)) else { throw StoreError.invalidRecord }
        return id
    }

    private func text(_ index: Int32, on row: OpaquePointer) throws -> String {
        guard let value = sqlite3_column_text(row, index),
              let text = String(bytes: UnsafeBufferPointer(start: value, count: Int(sqlite3_column_bytes(row, index))),
                                encoding: .utf8), !text.utf8.contains(0) else { throw StoreError.invalidRecord }
        return text
    }

    func bind(_ value: String?, at index: Int32, on row: OpaquePointer) throws {
        // SQLITE_TRANSIENT asks SQLite to copy the Swift string before the temporary pointer expires.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let result = if let value { sqlite3_bind_text(row, index, value, -1, transient) } else { sqlite3_bind_null(row, index) }
        guard result == SQLITE_OK else { throw StoreError.database }
    }

    func statement<T>(_ sql: String, on database: OpaquePointer, _ body: (OpaquePointer) throws -> T) throws -> T {
        var row: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &row, nil) == SQLITE_OK, let row else { throw StoreError.database }
        defer { sqlite3_finalize(row) }
        return try body(row)
    }

    private func execute(_ sql: String, on database: OpaquePointer) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw StoreError.database }
    }

    func transaction<T>(on database: OpaquePointer, immediate: Bool = true, _ body: () throws -> T) throws -> T {
        try execute(immediate ? "BEGIN IMMEDIATE" : "BEGIN", on: database)
        do {
            let result = try body()
            try execute("COMMIT", on: database)
            return result
        } catch {
            try? execute("ROLLBACK", on: database)
            throw error
        }
    }
}
