import Darwin
import Foundation

struct DockerProblem: LocalizedError {
    private let resource: LocalizedStringResource
    var message: String { WorkbenchLocalization.string(resource) }
    var errorDescription: String? { message }
    init(_ resource: LocalizedStringResource) { self.resource = resource }
    static let invalid = Self("Docker 响应无效、过大，或当前账户无法读取容器。")
}

enum DockerSocket: Equatable, Sendable {
    case system
    case rootless
    case local(path: String, runtimeName: String)

    var sshWireValue: String {
        switch self {
        case .system: "system"
        case .rootless: "rootless"
        case let .local(path, _): path
        }
    }

    var isLocal: Bool {
        if case .local = self { return true }
        return false
    }

    var captionText: String {
        switch self {
        case .rootless:
            return WorkbenchLocalization.string("当前 SSH 用户的 rootless Docker")
        case .system:
            return WorkbenchLocalization.string("SSH 主机的系统 Docker")
        case let .local(path, runtimeName):
            let displayPath = (path as NSString).abbreviatingWithTildeInPath
            return WorkbenchLocalization.string("本机 Docker (\(runtimeName) · \(displayPath))")
        }
    }

    init(_ bytes: [UInt8]) throws {
        guard bytes.last == 10 else { throw DockerProblem.invalid }
        let raw = String(decoding: bytes.dropLast(), as: UTF8.self)
        switch raw {
        case "system": self = .system
        case "rootless": self = .rootless
        default: throw DockerProblem.invalid
        }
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

    init(id: String, name: String, stateRaw: String, createdAge: String, status: String) throws {
        let cleanID = id.lowercased()
        let cleanName = name.hasPrefix("/") ? String(name.dropFirst()) : name
        guard Self.validID(cleanID), !cleanName.isEmpty else {
            throw DockerProblem.invalid
        }
        self.id = cleanID
        self.name = String(cleanName.prefix(256))
        self.state = DockerState(stateRaw.lowercased())
        self.createdAge = String(createdAge.prefix(64))
        self.status = String(status.prefix(128))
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

// MARK: - Native Local macOS Unix Domain Socket Docker Engine Client

enum LocalDockerUnixClient {
    struct SocketCandidate: Sendable, Equatable {
        let path: String
        let runtimeName: String
    }

    struct HTTPResponse: Sendable {
        let statusCode: Int
        let headers: [String: String]
        let body: Data
    }

    static func candidateSockets() -> [SocketCandidate] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var list: [SocketCandidate] = []
        if let envHost = ProcessInfo.processInfo.environment["DOCKER_HOST"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           envHost.hasPrefix("unix://") {
            let envPath = String(envHost.dropFirst("unix://".count))
            if !envPath.isEmpty {
                list.append(SocketCandidate(path: envPath, runtimeName: inferRuntimeName(for: envPath)))
            }
        }
        let defaults: [SocketCandidate] = [
            SocketCandidate(path: "/var/run/docker.sock", runtimeName: "Docker"),
            SocketCandidate(path: "\(home)/.orbstack/run/docker.sock", runtimeName: "OrbStack"),
            SocketCandidate(path: "\(home)/.colima/default/docker.sock", runtimeName: "Colima"),
            SocketCandidate(path: "\(home)/.docker/run/docker.sock", runtimeName: "Docker Desktop")
        ]
        for item in defaults where !list.contains(where: { $0.path == item.path }) {
            list.append(item)
        }
        return list
    }

    private static func inferRuntimeName(for path: String) -> String {
        let lower = path.lowercased()
        if lower.contains("orbstack") { return "OrbStack" }
        if lower.contains("colima") { return "Colima" }
        if lower.contains(".docker") { return "Docker Desktop" }
        return "Local"
    }

    static func probeAvailableSockets() async -> [DockerSocket] {
        await Task.detached(priority: .userInitiated) {
            var discovered: [DockerSocket] = []
            var seenRealPaths = Set<String>()
            for cand in candidateSockets() {
                var st = stat()
                guard stat(cand.path, &st) == 0,
                      (st.st_mode & S_IFMT) == S_IFSOCK else {
                    continue
                }
                let canonical = URL(fileURLWithPath: cand.path).resolvingSymlinksInPath().path
                let runtime = inferRuntimeName(for: canonical) == "Local" ? cand.runtimeName : inferRuntimeName(for: canonical)
                guard seenRealPaths.insert(canonical).inserted else { continue }
                if let resp = try? performHTTPSync(socketPath: cand.path, method: "GET", path: "/containers/json?limit=1", body: nil, timeoutSecs: 2.5),
                   (200..<300).contains(resp.statusCode) {
                    discovered.append(.local(path: cand.path, runtimeName: runtime))
                }
            }
            return discovered
        }.value
    }

    static func listContainers(socketPath: String, offset: Int) async throws -> (items: [DockerContainer], hasMore: Bool) {
        let resp = try await performHTTP(
            socketPath: socketPath,
            method: "GET",
            path: "/containers/json?all=1",
            body: nil,
            timeoutSecs: 10
        )
        guard (200..<300).contains(resp.statusCode),
              let arr = (try? JSONSerialization.jsonObject(with: resp.body)) as? [[String: Any]] else {
            throw DockerProblem.invalid
        }
        let sorted = arr.sorted { a, b in
            let ca = (a["Created"] as? NSNumber)?.int64Value ?? 0
            let cb = (b["Created"] as? NSNumber)?.int64Value ?? 0
            return ca > cb
        }
        let capped = Array(sorted.prefix(DockerPage.limit))
        guard offset < capped.count else {
            return ([], false)
        }
        let sliceEnd = min(capped.count, offset + DockerPage.size)
        let now = Date()
        var out: [DockerContainer] = []
        for item in capped[offset..<sliceEnd] {
            guard let id = item["Id"] as? String else { continue }
            let names = (item["Names"] as? [String]) ?? []
            let rawName = names.first ?? String(id.prefix(12))
            let state = (item["State"] as? String) ?? "unknown"
            let status = (item["Status"] as? String) ?? ""
            let createdEpoch = (item["Created"] as? NSNumber)?.doubleValue ?? 0
            let age = createdEpoch > 0 ? formatRelativeAge(since: Date(timeIntervalSince1970: createdEpoch), now: now) : ""
            if let container = try? DockerContainer(id: id, name: rawName, stateRaw: state, createdAge: age, status: status) {
                out.append(container)
            }
        }
        return (out, sliceEnd < capped.count)
    }

    static func inspectContainer(socketPath: String, id: String) async throws -> (details: DockerDetails, isTTY: Bool) {
        guard DockerContainer.validID(id) else { throw DockerProblem.invalid }
        let resp = try await performHTTP(
            socketPath: socketPath,
            method: "GET",
            path: "/containers/\(id)/json",
            body: nil,
            timeoutSecs: 10
        )
        guard (200..<300).contains(resp.statusCode),
              let root = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any] else {
            throw DockerProblem.invalid
        }
        let stateObj = (root["State"] as? [String: Any]) ?? [:]
        let stateStr = (stateObj["Status"] as? String) ?? "unknown"
        let netObj = (root["NetworkSettings"] as? [String: Any]) ?? [:]
        let hostCfg = (root["HostConfig"] as? [String: Any]) ?? [:]
        let cfg = (root["Config"] as? [String: Any]) ?? [:]
        let labels = (cfg["Labels"] as? [String: Any]) ?? [:]
        let isTTY = (cfg["Tty"] as? Bool) == true

        var wireObj: [String: Any] = [
            "id": (root["Id"] as? String)?.lowercased() ?? id,
            "state": stateStr
        ]
        if let ports = netObj["Ports"] { wireObj["published"] = ports }
        if let bindings = hostCfg["PortBindings"] { wireObj["configured"] = bindings }
        if let wd = labels["com.docker.compose.project.working_dir"] as? String {
            wireObj["workingDirectory"] = wd
        }
        if let files = labels["com.docker.compose.project.config_files"] as? String {
            wireObj["files"] = files
        }
        let wireData = try JSONSerialization.data(withJSONObject: wireObj)
        let details = try DockerDetails(Array(wireData), id: id)
        return (details, isTTY)
    }

    static func readStats(socketPath: String, runningIDs: [String]) async -> [String: DockerContainerStats] {
        let targets = Array(runningIDs.filter(DockerContainer.validID).prefix(12))
        guard !targets.isEmpty else { return [:] }
        return await withTaskGroup(of: (String, DockerContainerStats)?.self) { group in
            for cid in targets {
                group.addTask {
                    guard let resp = try? await performHTTP(
                        socketPath: socketPath,
                        method: "GET",
                        path: "/containers/\(cid)/stats?stream=false",
                        body: nil,
                        timeoutSecs: 5
                    ), (200..<300).contains(resp.statusCode),
                    let obj = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any] else {
                        return nil
                    }
                    let cpuPct = computeCPUPercent(obj)
                    let memStats = (obj["memory_stats"] as? [String: Any]) ?? [:]
                    let rawUsage = (memStats["usage"] as? NSNumber)?.uint64Value ?? 0
                    let inactiveFile = ((memStats["stats"] as? [String: Any])?["inactive_file"] as? NSNumber)?.uint64Value ?? 0
                    let used = rawUsage > inactiveFile ? (rawUsage - inactiveFile) : rawUsage
                    let limit = (memStats["limit"] as? NSNumber)?.uint64Value ?? 0
                    return (cid, DockerContainerStats(cpuPercent: cpuPct, memUsedBytes: used, memLimitBytes: limit))
                }
            }
            var map: [String: DockerContainerStats] = [:]
            for await pair in group {
                if let (cid, st) = pair { map[cid] = st }
            }
            return map
        }
    }

    static func changeContainer(socketPath: String, change: DockerChange, id: String) async throws -> String {
        guard DockerContainer.validID(id) else { throw DockerProblem.invalid }
        let (inspected, _) = try await inspectContainer(socketPath: socketPath, id: id)
        switch change {
        case .start:
            guard inspected.state == .created || inspected.state == .exited else { return "stale" }
        case .stop:
            guard inspected.state == .running || inspected.state == .restarting else { return "stale" }
        case .restart:
            break
        }
        let action = switch change {
        case .start: "start"
        case .stop: "stop"
        case .restart: "restart"
        }
        let resp = try await performHTTP(
            socketPath: socketPath,
            method: "POST",
            path: "/containers/\(id)/\(action)",
            body: Data(),
            timeoutSecs: 25
        )
        if (200..<300).contains(resp.statusCode) { return "ok" }
        if resp.statusCode == 304 { return "stale" }
        return "invalid"
    }

    static func connectUnixSocket(path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DockerProblem.invalid }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard !pathBytes.isEmpty, pathBytes.count < maxPathLen else {
            Darwin.close(fd)
            throw DockerProblem.invalid
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
            for i in 0..<pathBytes.count {
                rawBuf[i] = pathBytes[i]
            }
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.offset(of: \.sun_path)! + pathBytes.count + 1)

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(fd)
            throw DockerProblem.invalid
        }
        return fd
    }

    static func performHTTP(
        socketPath: String,
        method: String,
        path: String,
        body: Data?,
        contentType: String? = nil,
        timeoutSecs: Double = 10
    ) async throws -> HTTPResponse {
        try await Task.detached(priority: .userInitiated) {
            try performHTTPSync(
                socketPath: socketPath,
                method: method,
                path: path,
                body: body,
                contentType: contentType,
                timeoutSecs: timeoutSecs
            )
        }.value
    }

    static func performHTTPSync(
        socketPath: String,
        method: String,
        path: String,
        body: Data?,
        contentType: String? = nil,
        timeoutSecs: Double = 10
    ) throws -> HTTPResponse {
        let fd = try connectUnixSocket(path: socketPath)
        defer { Darwin.close(fd) }

        var tv = timeval(
            tv_sec: Int(timeoutSecs),
            tv_usec: __darwin_suseconds_t((timeoutSecs - floor(timeoutSecs)) * 1_000_000)
        )
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var head = "\(method) \(path) HTTP/1.1\r\nHost: localhost\r\nAccept: application/json\r\nConnection: close\r\n"
        if let contentType {
            head += "Content-Type: \(contentType)\r\n"
        }
        if let body {
            head += "Content-Length: \(body.count)\r\n"
        }
        head += "\r\n"

        var reqBytes = Data(head.utf8)
        if let body { reqBytes.append(body) }
        try writeAllSync(fd: fd, data: reqBytes)

        var rawResp = Data()
        var buf = [UInt8](repeating: 0, count: 16_384)
        while rawResp.count < 8 * 1024 * 1024 {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                rawResp.append(buf, count: n)
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw DockerProblem.invalid
            }
        }

        let sep = Data([13, 10, 13, 10])
        guard let sepRange = rawResp.range(of: sep),
              let headStr = String(data: rawResp[..<sepRange.lowerBound], encoding: .isoLatin1) else {
            throw DockerProblem.invalid
        }
        let lines = headStr.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { throw DockerProblem.invalid }
        let parts = statusLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, let statusCode = Int(parts[1]) else { throw DockerProblem.invalid }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[k] = v
        }

        let rawBody = Data(rawResp[sepRange.upperBound...])
        let decodedBody: Data = if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            decodeChunkedHTTPBody(rawBody)
        } else {
            rawBody
        }
        return HTTPResponse(statusCode: statusCode, headers: headers, body: decodedBody)
    }

    static func writeAllSync(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) -> Void in
            guard let base = ptr.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw DockerProblem.invalid
                }
            }
        }
    }

    static func decodeChunkedHTTPBody(_ raw: Data) -> Data {
        var out = Data()
        var pos = raw.startIndex
        let crlf = Data([13, 10])
        while pos < raw.endIndex {
            guard let lineEnd = raw[pos...].range(of: crlf),
                  let sizeLine = String(data: raw[pos..<lineEnd.lowerBound], encoding: .ascii) else {
                break
            }
            let hexStr = sizeLine.split(separator: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let size = Int(hexStr, radix: 16), size >= 0 else { break }
            pos = lineEnd.upperBound
            if size == 0 { break }
            let chunkEnd = min(raw.endIndex, pos + size)
            out.append(raw[pos..<chunkEnd])
            pos = min(raw.endIndex, chunkEnd + 2)
        }
        return out
    }

    private static func computeCPUPercent(_ stats: [String: Any]) -> Double {
        guard let cpuStats = stats["cpu_stats"] as? [String: Any],
              let preStats = stats["precpu_stats"] as? [String: Any],
              let cpuUsage = cpuStats["cpu_usage"] as? [String: Any],
              let preUsage = preStats["cpu_usage"] as? [String: Any] else {
            return 0
        }
        let curTotal = (cpuUsage["total_usage"] as? NSNumber)?.doubleValue ?? 0
        let preTotal = (preUsage["total_usage"] as? NSNumber)?.doubleValue ?? 0
        let curSys = (cpuStats["system_cpu_usage"] as? NSNumber)?.doubleValue ?? 0
        let preSys = (preStats["system_cpu_usage"] as? NSNumber)?.doubleValue ?? 0
        let cpuDelta = curTotal - preTotal
        let sysDelta = curSys - preSys
        guard cpuDelta > 0, sysDelta > 0 else { return 0 }
        let onlineCPUs = (cpuStats["online_cpus"] as? NSNumber)?.doubleValue
            ?? Double(((cpuUsage["percpu_usage"] as? [Any])?.count) ?? 1)
        return (cpuDelta / sysDelta) * max(1.0, onlineCPUs) * 100.0
    }

    private static func formatRelativeAge(since date: Date, now: Date) -> String {
        let sec = max(0, Int(now.timeIntervalSince(date)))
        if sec < 60 { return "\(sec)s ago" }
        if sec < 3_600 { return "\(sec / 60)m ago" }
        if sec < 86_400 { return "\(sec / 3_600)h ago" }
        return "\(sec / 86_400)d ago"
    }
}
