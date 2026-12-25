import Darwin
import Foundation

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

    var title: String { WorkbenchLocalization.string(titleResource) }

    var titleResource: LocalizedStringResource {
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
    enum CodingKeys: String, CodingKey { case id, name, host, port, user, authentication, jumpID, groupID, icon }

    enum Authentication: String, CaseIterable, Sendable, Codable {
        case key, password, interactive, agent
        var title: LocalizedStringResource {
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
    static let sessionHost = "127.0.0.1"
    // Keep the old host field readable for existing databases and archives.
    enum CodingKeys: String, CodingKey { case id, name, ipv6, localPort, host, remotePort, autoStart }
    let id: UUID
    let name: String
    let ipv6: Bool
    let localPort: UInt16
    let host: String
    let remotePort: UInt16
    let autoStart: Bool

    init(id: UUID, name: String, ipv6: Bool, localPort: UInt16, host: String = Self.sessionHost,
         remotePort: UInt16, autoStart: Bool = false) {
        self.id = id
        self.name = name
        self.ipv6 = ipv6
        self.localPort = localPort
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        self.host = trimmed.isEmpty ? Self.sessionHost : trimmed
        self.remotePort = remotePort
        self.autoStart = autoStart
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        ipv6 = try container.decodeIfPresent(Bool.self, forKey: .ipv6) ?? false
        localPort = try container.decode(UInt16.self, forKey: .localPort)
        let decodedHost = try container.decodeIfPresent(String.self, forKey: .host)?.trimmingCharacters(in: .whitespaces) ?? ""
        host = decodedHost.isEmpty ? Self.sessionHost : decodedHost
        remotePort = try container.decode(UInt16.self, forKey: .remotePort)
        autoStart = try container.decodeIfPresent(Bool.self, forKey: .autoStart) ?? false
    }

    func validated() throws -> ForwardPreset {
        let name = try validatedProfileField(name, limit: 160, error: WorkbenchLocalization.string("请输入转发模板名称（最多 160 字节）。"))
        let hostError = WorkbenchLocalization.string("请输入有效的转发目标 DNS 名称、IPv4 或 IPv6 地址，不带端口。")
        let host = try validatedProfileField(host, limit: 1_024, error: hostError)
        guard let normalized = ProfileDraft.normalizedHost(host) else { throw ProfileValidation(message: hostError) }
        guard remotePort > 0 else { throw ProfileValidation(message: WorkbenchLocalization.string("转发目标端口必须在 1 到 65535 之间。")) }
        return ForwardPreset(id: id, name: name, ipv6: ipv6, localPort: localPort,
                             host: normalized, remotePort: remotePort, autoStart: autoStart)
    }
}

func validatedProfileField(_ input: String, limit: Int, error: String) throws -> String {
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
        name = profile.map { copying ? WorkbenchLocalization.string("\($0.name) 副本") : $0.name } ?? ""
        groupID = profile?.groupID
        icon = profile?.icon ?? .terminal
        host = profile?.host ?? ""
        port = profile.map { String($0.port) } ?? "22"
        user = profile?.user ?? ""
        authentication = profile?.authentication ?? .password
        jumpID = profile?.jumpID
    }

    func validated() throws -> ConnectionProfile {
        let host = try validatedProfileField(host, limit: 1_024, error: WorkbenchLocalization.string("请输入有效的 DNS 名称、IPv4 或 IPv6 地址。"))
        guard let normalized = Self.normalizedHost(host) else {
            throw ProfileValidation(message: WorkbenchLocalization.string("请输入有效的 DNS 名称、IPv4 或 IPv6 地址，不带端口。"))
        }
        let port = port.trimmingCharacters(in: .whitespaces)
        guard !port.isEmpty, port.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = UInt16(port), number > 0 else {
            throw ProfileValidation(message: WorkbenchLocalization.string("端口必须是 1 到 65535 的整数。"))
        }
        let user = try validatedProfileField(user, limit: 255, error: WorkbenchLocalization.string("请输入用户名（最多 255 字节）。"))
        guard !user.contains("@"), !user.contains(where: \.isWhitespace) else {
            throw ProfileValidation(message: WorkbenchLocalization.string("用户名不能包含空白或 @。"))
        }
        guard jumpID != id else { throw ProfileValidation(message: WorkbenchLocalization.string("连接不能使用自身作为跳板。")) }
        return ConnectionProfile(
            id: id,
            name: try validatedProfileField(name, limit: 160, error: WorkbenchLocalization.string("请输入连接名称（最多 160 字节）。")),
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
