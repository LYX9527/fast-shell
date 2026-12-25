import Darwin
import Foundation

struct DockerProblem: LocalizedError {
    private let resource: LocalizedStringResource
    var message: String { WorkbenchLocalization.string(resource) }
    var errorDescription: String? { message }
    init(_ resource: LocalizedStringResource) { self.resource = resource }
    static let invalid = Self("Docker 响应无效、过大，或当前账户无法读取容器。")
}

enum DockerSocket: String, Sendable {
    case system, rootless

    init(_ bytes: [UInt8]) throws {
        guard bytes.last == 10, let value = Self(rawValue: String(decoding: bytes.dropLast(), as: UTF8.self)) else {
            throw DockerProblem.invalid
        }
        self = value
    }
}

struct DockerChannelTarget: Equatable, Sendable {
    let containerID: String
    let name: String
    let host: String
    let socket: DockerSocket

    var shortID: String { String(containerID.prefix(12)) }

    init(container: DockerContainer, host: String, socket: DockerSocket) {
        containerID = container.id
        name = container.name
        self.host = host
        self.socket = socket
    }
}

/// Decode raw SSH chunks independently of line boundaries and never interpret terminal controls.
struct DockerLogDecoder {
    private var pending: [UInt8] = []

    mutating func decode(_ bytes: [UInt8], final: Bool = false) -> String {
        let data = pending + bytes
        pending.removeAll(keepingCapacity: true)
        var end = data.count
        if !final, let last = data.indices.last {
            var lead = last
            while lead > 0, last - lead < 3, data[lead] & 0xc0 == 0x80 { lead -= 1 }
            let length = switch data[lead] {
            case 0xc2...0xdf: 2
            case 0xe0...0xef: 3
            case 0xf0...0xf4: 4
            default: 0
            }
            if length > last - lead + 1 {
                pending.append(contentsOf: data[lead...])
                end = lead
            }
        }
        let scalars = String(decoding: data[..<end], as: UTF8.self).unicodeScalars
        return String(scalars.filter { $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0) })
    }
}

enum DockerState: String, Sendable {
    case created, running, paused, restarting, removing, exited, dead, unknown

    init(_ raw: String) { self = Self(rawValue: raw) ?? .unknown }

    var caption: LocalizedStringResource {
        switch self {
        case .created: "未启动"
        case .running: "运行中"
        case .paused: "已暂停"
        case .restarting: "重启中"
        case .removing: "移除中"
        case .exited: "已停止"
        case .dead: "已失效"
        case .unknown: "未知状态"
        }
    }

    var change: DockerChange? {
        switch self {
        case .created, .exited: .start
        case .running, .restarting: .stop
        default: nil
        }
    }
}

enum DockerChange: Equatable, Sendable {
    case start, stop, restart
    var title: LocalizedStringResource {
        switch self {
        case .start: "启动"
        case .stop: "停止"
        case .restart: "重启"
        }
    }
}

struct DockerContainerStats: Equatable, Sendable {
    let cpuPercent: Double
    let memUsedBytes: UInt64
    let memLimitBytes: UInt64

    var memSummary: String {
        let used = ByteCountFormatter.string(fromByteCount: Int64(clamping: memUsedBytes), countStyle: .memory)
        if memLimitBytes > 0 {
            let pct = Double(memUsedBytes) / Double(memLimitBytes) * 100
            return String(format: "%@ (%.0f%%)", used, pct)
        }
        return used
    }

    static func parseNDJSON(_ bytes: [UInt8]) -> [String: DockerContainerStats] {
        struct Row: Decodable {
            let id: String?
            let ID: String?
            let cpuPercent: Double?
            let cpu_percent: Double?
            let memUsed: UInt64?
            let mem_used: UInt64?
            let memoryUsage: UInt64?
            let memLimit: UInt64?
            let mem_limit: UInt64?
            let memoryLimit: UInt64?
        }
        let decoder = JSONDecoder()
        var out: [String: DockerContainerStats] = [:]
        for line in bytes.split(separator: 10) where !line.isEmpty {
            guard let row = try? decoder.decode(Row.self, from: Data(line)),
                  let rawID = (row.id ?? row.ID)?.lowercased(), !rawID.isEmpty else { continue }
            let cpu = row.cpuPercent ?? row.cpu_percent ?? 0
            let used = row.memUsed ?? row.mem_used ?? row.memoryUsage ?? 0
            let lim = row.memLimit ?? row.mem_limit ?? row.memoryLimit ?? 0
            out[rawID] = DockerContainerStats(cpuPercent: cpu, memUsedBytes: used, memLimitBytes: lim)
        }
        return out
    }
}

struct DockerContainer: Identifiable, Sendable {
    let id: String
    let name: String
    private(set) var state: DockerState
    let createdAge: String
    private(set) var status: String

    fileprivate init(_ fields: [String]) throws {
        guard fields.count == 5, Self.validID(fields[0]), (1...512).contains(fields[1].utf8.count),
              fields[1].utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [32, 44, 45, 46, 47, 95].contains($0) }),
              fields[2].utf8.count <= 24, Self.isLabel(fields[3], limit: 64), Self.isLabel(fields[4], limit: 128) else {
            throw DockerProblem.invalid
        }
        id = fields[0]
        name = fields[1]
        state = DockerState(fields[2])
        createdAge = fields[3]
        status = fields[4]
    }

    mutating func updateState(_ newState: DockerState) {
        if state != newState { status = "" } // The list's duration no longer describes this state.
        state = newState
    }

    private static func isLabel(_ value: String, limit: Int) -> Bool {
        value.utf8.count <= limit && value.utf8.allSatisfy { (32...126).contains($0) }
    }

    static func validID(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct DockerPage {
    static let size = 20
    static let limit = 500
    static let outputLimit = 8_192
    let items: [DockerContainer]
    let hasMore: Bool

    init(_ bytes: [UInt8], after previous: String?) throws {
        guard bytes.count <= Self.outputLimit, bytes.last == 10 else { throw DockerProblem.invalid }
        var lines = bytes.dropLast().split(separator: 10, omittingEmptySubsequences: false)
        guard lines.popLast()?.elementsEqual("FASTSHELL_DOCKER_END".utf8) == true,
              lines.count <= Self.size + (previous == nil ? 1 : 2) else { throw DockerProblem.invalid }
        let decoder = JSONDecoder()
        var rows = try lines.map { try DockerContainer(decoder.decode([String].self, from: Data($0))) }
        guard Set(rows.map(\.id)).count == rows.count else { throw DockerProblem.invalid }
        if let previous {
            guard rows.first?.id == previous else { throw DockerProblem("容器列表已变化，请刷新后继续。") }
            rows.removeFirst()
        }
        items = Array(rows.prefix(Self.size))
        hasMore = rows.count > Self.size
    }
}

/// A source recorded by Docker Compose, used only as a path on the SFTP channel.
struct DockerComposePath: Identifiable, Equatable, Sendable {
    let path: String
    let directory: String
    let name: String
    var id: [UInt8] { Array(path.utf8) }

    init?(_ path: String) {
        guard Self.isAbsolutePath(path), let slash = path.utf8.lastIndex(of: 47) else { return nil }
        let basename = path.utf8.suffix(from: path.utf8.index(after: slash))
        guard (1...255).contains(basename.count), !basename.elementsEqual([46]), !basename.elementsEqual([46, 46]) else { return nil }
        self.path = path
        // Preserve internal '..' segments; SFTP resolves them on the server, where
        // a preceding directory can be a symlink. Do not normalize them on the Mac.
        directory = slash == path.utf8.startIndex ? "/" : String(decoding: path.utf8[..<slash], as: UTF8.self)
        name = String(decoding: basename, as: UTF8.self)
    }

    fileprivate static func isAbsolutePath(_ value: String) -> Bool {
        value.utf8.first == 47 && value.utf8.count <= 4096 && !value.utf8.contains(92) &&
            !value.unicodeScalars.contains { [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }
    }
}

enum DockerComposeFiles {
    case unavailable, missingWorkingDirectory, invalid, paths([DockerComposePath])

    init(_ label: String?, workingDirectory: String? = nil) {
        guard let label, !label.isEmpty else { self = .unavailable; return }
        let fields = label.utf8.split(separator: 44, maxSplits: 16, omittingEmptySubsequences: false)
        guard fields.count <= 16 else { self = .invalid; return }
        var paths: [DockerComposePath] = []
        var seen = Set<[UInt8]>()
        for field in fields {
            let source = String(decoding: field, as: UTF8.self)
            guard !source.isEmpty, source != "-", !source.contains("://") else { self = .invalid; return }
            let absolute: String
            if field.first == 47 {
                absolute = source
            } else {
                guard let workingDirectory, DockerComposePath.isAbsolutePath(workingDirectory) else {
                    self = .missingWorkingDirectory; return
                }
                absolute = workingDirectory + (workingDirectory.utf8.last == 47 ? "" : "/") + source
            }
            guard let path = DockerComposePath(absolute) else { self = .invalid; return }
            if seen.insert(path.id).inserted { paths.append(path) }
        }
        self = .paths(paths)
    }
}

/// Session-local snapshots indexed by full container ID, not by row position or name.
struct DockerDetailCache {
    private(set) var selectedID: String?
    private var entries: [String: DockerDetails] = [:]

    var selected: DockerDetails? { selectedID.flatMap { entries[$0] } }
    var needsRead: String? { selected == nil ? selectedID : nil }

    mutating func toggle(_ id: String) { selectedID = selectedID == id ? nil : id }
    mutating func store(_ details: DockerDetails, for id: String) { entries[id] = details }
    mutating func invalidate(_ id: String) { entries.removeValue(forKey: id) }

    mutating func refreshed(_ rows: [DockerContainer]) {
        let open = rows.first { $0.id == selectedID }
        let snapshot = selected
        entries.removeAll()
        selectedID = open?.id
        if let open, let snapshot, snapshot.state == open.state { entries[open.id] = snapshot }
    }
}

struct DockerDetails: Sendable {
    struct Port: Identifiable {
        let id: String
        let containerPort: UInt16
        let proto: String
        fileprivate let bindings: [Endpoint]
        var label: String { "\(containerPort)/\(proto)" }

        var displayLines: [String] { displayLines(locale: nil) }

        func displayLines(locale: Locale?) -> [String] {
            func localized(_ resource: LocalizedStringResource) -> String {
                if let locale { return WorkbenchLocalization.string(resource, locale: locale) }
                return WorkbenchLocalization.string(resource)
            }
            if bindings.isEmpty { return [localized("\(label) 未发布")] }
            let destination = proto == "tcp" ? String(containerPort) : label
            return bindings.map { endpoint in
                let port = endpoint.port ?? localized("自动分配")
                let address = endpoint.host.map { "\($0):\(port)" } ?? port
                return "\(address):\(destination)"
            }
        }
    }
    fileprivate struct Endpoint: Hashable {
        let host: String?
        let port: String?
    }

    private struct Wire: Decodable {
        struct Binding: Decodable {
            let hostIP: String
            let hostPort: String
            enum CodingKeys: String, CodingKey { case hostIP = "HostIp", hostPort = "HostPort" }
        }
        let id: String
        let state: String
        let published: [String: [Binding]?]?
        let configured: [String: [Binding]?]?
        let files: String?
        let workingDirectory: String?
    }
    let state: DockerState
    let ports: [Port]
    let configOnly: Bool
    let compose: DockerComposeFiles

    init(_ bytes: [UInt8], id: String) throws {
        guard bytes.count <= DockerPage.outputLimit else { throw DockerProblem.invalid }
        let response = try JSONDecoder().decode(Wire.self, from: Data(bytes))
        guard DockerContainer.validID(id), response.id == id, response.state.utf8.count <= 24 else { throw DockerProblem.invalid }
        state = DockerState(response.state)
        configOnly = state != .running && state != .paused && state != .restarting
        let actual = response.published ?? [:]
        let configured = response.configured ?? [:]
        // Preserve exposed-but-unpublished ports, and use configured host bindings for stopped containers.
        let values = configOnly ? actual.merging(configured) { _, configured in configured } : actual
        guard values.count <= 128 else { throw DockerProblem.invalid }
        ports = try values.map { key, bindings in
            let fields = key.split(separator: "/", omittingEmptySubsequences: false)
            guard fields.count == 2, let port = Self.portNumber(fields[0]), ["tcp", "udp", "sctp"].contains(fields[1]),
                  (bindings?.count ?? 0) <= 32 else { throw DockerProblem.invalid }
            var seen = Set<Endpoint>()
            let endpoints = try (bindings ?? []).map(Self.binding).filter { seen.insert($0).inserted }
            return Port(id: key, containerPort: port, proto: String(fields[1]), bindings: endpoints)
        }.sorted { $0.containerPort == $1.containerPort ? $0.proto < $1.proto : $0.containerPort < $1.containerPort }
        compose = DockerComposeFiles(response.files, workingDirectory: response.workingDirectory)
    }

    private static func portNumber(_ text: Substring) -> UInt16? {
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }), let port = UInt16(text), port > 0 else { return nil }
        return port
    }

    private static func binding(_ item: Wire.Binding) throws -> Endpoint {
        var ipv4 = in_addr(), ipv6 = in6_addr()
        let host = item.hostIP
        let v6 = host.utf8.count < 46 && !host.utf8.contains(0) && inet_pton(AF_INET6, host, &ipv6) == 1
        guard host.isEmpty || v6 || (host.utf8.count < 16 && !host.utf8.contains(0) && inet_pton(AF_INET, host, &ipv4) == 1) else {
            throw DockerProblem.invalid
        }
        let port: String?
        if item.hostPort.isEmpty || item.hostPort == "0" { port = nil }
        else {
            let values = item.hostPort.split(separator: "-", omittingEmptySubsequences: false)
            guard (1...2).contains(values.count), let first = portNumber(values[0]),
                  values.count == 1 || portNumber(values[1]).map({ $0 >= first }) == true else { throw DockerProblem.invalid }
            port = item.hostPort
        }
        let wildcardV6 = v6 && withUnsafeBytes(of: &ipv6) { $0.allSatisfy { $0 == 0 } }
        if host.isEmpty || host == "0.0.0.0" || wildcardV6 { return Endpoint(host: nil, port: port) }
        return Endpoint(host: v6 ? "[\(host)]" : host, port: port)
    }
}
