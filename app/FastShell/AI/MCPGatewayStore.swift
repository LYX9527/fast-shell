import AppKit
import FastShellCore
import Foundation
import Security
import WorkbenchConnectors
import WorkbenchCore
import WorkbenchUI

// MARK: - Models Shared with Rust `fastshell-mcp` C-FFI

struct MCPCapabilityDomains: Codable, Equatable, Sendable {
    var connections: Bool = true
    var sql: Bool = true
    var filesql: Bool = true
    var redis: Bool = true
    var k8s: Bool = true
    var s3: Bool = true
    var ssh: Bool = true
    var api: Bool = true
    var netdiag: Bool = true
}

struct MCPGatewayConfiguration: Codable, Equatable, Sendable {
    var enabled: Bool = true
    var prodReadOnlyLock: Bool = true
    var zeroTrustRedaction: Bool = true
    var allowedDomains: MCPCapabilityDomains = .init()
}

struct MCPBridgeRuntimeStatus: Codable, Equatable, Sendable {
    var running: Bool
    var port: UInt16?
    var pid: UInt32?
    var startedAt: UInt64?
    var hostKind: String?
    var appDataDir: String
    var bridgeFile: String
    var config: MCPGatewayConfiguration
}

struct MCPAuditRecord: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var timestampMs: UInt64
    var timestampIso: String
    var source: String
    var clientName: String
    var toolName: String
    var targetProfile: String
    var envTier: String
    var durationMs: UInt64
    var status: String
    var blockedReason: String?
    var redacted: Bool
    var redactionCount: Int
    var summary: String
}

enum MCPClientTarget: String, CaseIterable, Identifiable, Sendable {
    case claude = "claude"
    case cursor = "cursor"
    case antigravity = "antigravity"

    var id: String { rawValue }

    var displayTitle: String {
        switch self {
        case .claude: "Claude Code"
        case .cursor: "Cursor"
        case .antigravity: "Antigravity"
        }
    }
}

// Non-capturing C callback trampoline forwarding incoming authenticated loopback requests to `@MainActor`.
private let mcpHostDispatchTrampoline: FS_MCPDispatchCallback = { _, requestID, jsonPtr, jsonLen in
    let payload: Data
    if let jsonPtr, jsonLen > 0 {
        payload = Data(bytes: jsonPtr, count: jsonLen)
    } else {
        payload = Data()
    }
    Task { @MainActor in
        await MCPGatewayStore.shared.handleIncomingBridgeRequest(requestID: requestID, payload: payload)
    }
}

// MARK: - `@MainActor` MCP Gateway Host & Store (`MCPGatewayStore`)

@MainActor
final class MCPGatewayStore: ObservableObject {
    static let shared = MCPGatewayStore()

    @Published private(set) var config: MCPGatewayConfiguration = .init()
    @Published private(set) var bridgeRunning: Bool = false
    @Published private(set) var boundPort: UInt16?
    @Published private(set) var startedAtEpoch: UInt64?
    @Published private(set) var auditEntries: [MCPAuditRecord] = []
    @Published var statusNotice: String?
    @Published var errorNotice: String?

    weak var workspace: WorkspaceModel?
    weak var databases: DatabaseWorkbenchModel?
    weak var vectorDBs: VectorDBWorkbenchModel?
    private var bridgeHandle: OpaquePointer?
    private var hasBoundHost = false

    let appDataDirectory: URL

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        self.appDataDirectory = base.appendingPathComponent("com.fastshell.workbench", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: appDataDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        reloadConfigFromDisk()
        refreshStatus()
        refreshAudit()
    }

    func bind(workspace: WorkspaceModel, databases: DatabaseWorkbenchModel, vectorDBs: VectorDBWorkbenchModel) {
        self.workspace = workspace
        self.databases = databases
        self.vectorDBs = vectorDBs
        guard !hasBoundHost else { return }
        hasBoundHost = true
        if config.enabled {
            startBridgeIfNeeded()
        }
    }

    var bundledFSExecutablePath: String {
        let bundleURL = Bundle.main.bundleURL
        let candidates: [URL] = [
            bundleURL.appendingPathComponent("Contents/Helpers/fs"),
            bundleURL.appendingPathComponent("Contents/MacOS/fs"),
            URL(fileURLWithPath: "/Applications/FastShell.app/Contents/Helpers/fs"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/fs")
        ]
        for url in candidates where FileManager.default.isExecutableFile(atPath: url.path) {
            return url.path
        }
        return bundleURL.appendingPathComponent("Contents/Helpers/fs").path
    }

    func clientConfigJSON(for client: MCPClientTarget) -> String {
        let clientBytes = Array(client.rawValue.utf8)
        let binBytes = Array(bundledFSExecutablePath.utf8)
        var buf: OpaquePointer?
        let rc = clientBytes.withUnsafeBufferPointer { cPtr in
            binBytes.withUnsafeBufferPointer { bPtr in
                fs_mcp_client_snippet_json(cPtr.baseAddress, cPtr.count, bPtr.baseAddress, bPtr.count, &buf)
            }
        }
        defer { if let buf { fs_mcp_buffer_free(buf) } }
        guard rc == FS_OK, let text = Self.decodeBuffer(buf) else {
            return """
            {
              "mcpServers": {
                "fastshell": {
                  "command": "\(bundledFSExecutablePath)",
                  "args": ["mcp", "serve"]
                }
              }
            }
            """
        }
        return text
    }

    func installCLISymlinkToLocalBin() {
        errorNotice = nil
        statusNotice = nil
        let sourcePath = bundledFSExecutablePath
        guard FileManager.default.isExecutableFile(atPath: sourcePath) else {
            errorNotice = WorkbenchLocalization.string("当前构建尚未找到内置 fs 可执行文件：\(sourcePath)")
            return
        }
        let targetDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin", isDirectory: true)
        let targetLink = targetDir.appendingPathComponent("fs")
        do {
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: targetLink.path) || (try? FileManager.default.destinationOfSymbolicLink(atPath: targetLink.path)) != nil {
                try FileManager.default.removeItem(at: targetLink)
            }
            try FileManager.default.createSymbolicLink(atPath: targetLink.path, withDestinationPath: sourcePath)
            statusNotice = WorkbenchLocalization.string("已安装软链接：~/.local/bin/fs → \(sourcePath)")
        } catch {
            errorNotice = error.localizedDescription
        }
    }

    // MARK: - Bridge Lifecycle & Configuration Persistence

    func reloadConfigFromDisk() {
        let dirBytes = Array(appDataDirectory.path.utf8)
        var buf: OpaquePointer?
        let rc = dirBytes.withUnsafeBufferPointer { ptr in
            fs_mcp_config_load_json(ptr.baseAddress, ptr.count, &buf)
        }
        defer { if let buf { fs_mcp_buffer_free(buf) } }
        if rc == FS_OK, let data = Self.decodeBufferData(buf),
           let loaded = try? JSONDecoder().decode(MCPGatewayConfiguration.self, from: data) {
            self.config = loaded
        }
    }

    func applyConfiguration(_ updated: MCPGatewayConfiguration) {
        errorNotice = nil
        let wasEnabled = config.enabled
        config = updated

        guard let encoded = try? JSONEncoder().encode(updated) else { return }
        let dirBytes = Array(appDataDirectory.path.utf8)
        let cfgBytes = Array(encoded)

        if let handle = bridgeHandle {
            _ = cfgBytes.withUnsafeBufferPointer { cPtr in
                fs_mcp_bridge_update_config(handle, cPtr.baseAddress, cPtr.count)
            }
        } else {
            _ = dirBytes.withUnsafeBufferPointer { dPtr in
                cfgBytes.withUnsafeBufferPointer { cPtr in
                    fs_mcp_config_save_json(dPtr.baseAddress, dPtr.count, cPtr.baseAddress, cPtr.count)
                }
            }
        }

        if updated.enabled && bridgeHandle == nil {
            startBridgeIfNeeded()
        } else if !updated.enabled && (wasEnabled || bridgeHandle != nil) {
            stopBridge()
        } else {
            refreshStatus()
        }
    }

    func startBridgeIfNeeded() {
        guard bridgeHandle == nil else {
            refreshStatus()
            return
        }
        guard let cfgData = try? JSONEncoder().encode(config) else { return }
        let dirBytes = Array(appDataDirectory.path.utf8)
        let cfgBytes = Array(cfgData)
        var outBridge: OpaquePointer?
        let marker = UnsafeMutableRawPointer(bitPattern: 1)
        let rc = dirBytes.withUnsafeBufferPointer { dPtr in
            cfgBytes.withUnsafeBufferPointer { cPtr in
                fs_mcp_bridge_start(
                    dPtr.baseAddress,
                    dPtr.count,
                    cPtr.baseAddress,
                    cPtr.count,
                    mcpHostDispatchTrampoline,
                    marker,
                    &outBridge
                )
            }
        }
        if rc == FS_OK, let outBridge {
            bridgeHandle = outBridge
            errorNotice = nil
            refreshStatus()
        } else {
            bridgeRunning = false
            boundPort = nil
            errorNotice = WorkbenchLocalization.string("未能启动本机 MCP 回环鉴权网关（错误码 \(rc)）。")
        }
    }

    func stopBridge() {
        if let handle = bridgeHandle {
            bridgeHandle = nil
            fs_mcp_bridge_stop(handle)
        }
        bridgeRunning = false
        boundPort = nil
        startedAtEpoch = nil
        refreshStatus()
    }

    func refreshStatus() {
        let dirBytes = Array(appDataDirectory.path.utf8)
        var buf: OpaquePointer?
        let rc = dirBytes.withUnsafeBufferPointer { dPtr in
            fs_mcp_bridge_status_json(bridgeHandle, dPtr.baseAddress, dPtr.count, &buf)
        }
        defer { if let buf { fs_mcp_buffer_free(buf) } }
        guard rc == FS_OK, let data = Self.decodeBufferData(buf),
              let status = try? JSONDecoder().decode(MCPBridgeRuntimeStatus.self, from: data) else {
            return
        }
        bridgeRunning = status.running
        boundPort = status.port
        startedAtEpoch = status.startedAt
        config = status.config
    }

    func refreshAudit(limit: UInt32 = 80) {
        let dirBytes = Array(appDataDirectory.path.utf8)
        var buf: OpaquePointer?
        let rc = dirBytes.withUnsafeBufferPointer { dPtr in
            fs_mcp_audit_list_json(dPtr.baseAddress, dPtr.count, limit, &buf)
        }
        defer { if let buf { fs_mcp_buffer_free(buf) } }
        guard rc == FS_OK, let data = Self.decodeBufferData(buf),
              let list = try? JSONDecoder().decode([MCPAuditRecord].self, from: data) else {
            return
        }
        auditEntries = list
    }

    func clearAudit() {
        let dirBytes = Array(appDataDirectory.path.utf8)
        _ = dirBytes.withUnsafeBufferPointer { dPtr in
            fs_mcp_audit_clear(dPtr.baseAddress, dPtr.count)
        }
        auditEntries = []
    }

    // MARK: - Incoming Authenticated Loopback Request Router

    fileprivate func handleIncomingBridgeRequest(requestID: UInt64, payload: Data) async {
        defer { refreshAudit() }
        guard let envelope = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let tool = envelope["tool"] as? String else {
            completeBridgeRequest(requestID: requestID, ok: false, message: "Malformed MCP bridge request payload")
            return
        }
        let params = (envelope["params"] as? [String: Any]) ?? [:]

        do {
            let responseObj = try await dispatchTool(tool: tool, params: params)
            let data = try JSONSerialization.data(withJSONObject: responseObj)
            completeBridgeRequest(requestID: requestID, ok: true, data: data)
        } catch {
            completeBridgeRequest(requestID: requestID, ok: false, message: error.localizedDescription)
        }
    }

    private func completeBridgeRequest(requestID: UInt64, ok: Bool, data: Data) {
        guard let handle = bridgeHandle else { return }
        let bytes = Array(data)
        _ = bytes.withUnsafeBufferPointer { ptr in
            fs_mcp_bridge_complete(handle, requestID, ok ? 1 : 0, ptr.baseAddress, ptr.count)
        }
    }

    private func completeBridgeRequest(requestID: UInt64, ok: Bool, message: String) {
        completeBridgeRequest(requestID: requestID, ok: ok, data: Data(message.utf8))
    }

    struct GatewayRoutingError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private func dispatchTool(tool: String, params: [String: Any]) async throws -> Any {
        switch tool {
        case "connections.list":
            return await routeConnectionsList(params: params)
        case "sql.query":
            return try await routeSQLQuery(params: params)
        case "sql.schema":
            return try await routeSQLSchema(params: params)
        case "filesql.query":
            return try await routeFileSQLQuery(params: params)
        case "redis.inspect":
            return try await routeRedisInspect(params: params)
        case "k8s.inspect":
            return try await routeK8sInspect(params: params)
        case "s3.ls":
            return try await routeS3List(params: params)
        case "ssh.exec":
            return try await routeSSHExec(params: params)
        case "api.run":
            return try await routeAPIRun(params: params)
        case "netdiag":
            return try await routeNetDiag(params: params)
        default:
            throw GatewayRoutingError(message: "Unsupported MCP tool '\(tool)' on macOS host")
        }
    }

    // MARK: 1. Connections Catalog (Zero Secrets)

    private func routeConnectionsList(params: [String: Any]) async -> [String: Any] {
        let kindFilter = ((params["kind"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let envFilter = ((params["env"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()

        if let databases, !databases.isLoaded { await databases.load() }
        if let vectorDBs, !vectorDBs.isLoaded { await vectorDBs.load() }

        let envStore = EnvironmentContextStore.shared
        var groups: [ConnectionGroup] = []
        var sshProfiles: [ConnectionProfile] = []
        var serviceProfiles: [ServiceProfile] = []
        var rdpProfiles: [RDPProfile] = []

        if let store = workspace?.store {
            if let cat = try? await store.catalog() {
                groups = cat.groups
                sshProfiles = cat.profiles
            }
            serviceProfiles = (try? await store.serviceProfiles()) ?? []
            rdpProfiles = (try? await store.rdpProfiles()) ?? []
        }
        let groupNames = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0.name) })

        var items: [[String: Any]] = []

        func appendItem(id: UUID, name: String, kind: String, engine: String, address: String, groupID: UUID?, hasTunnel: Bool) {
            let tier = envStore.effectiveTier(connectionID: id, groupID: groupID, groups: groups)?.rawValue ?? ""
            if !kindFilter.isEmpty && kind.lowercased() != kindFilter && engine.lowercased() != kindFilter {
                return
            }
            if !envFilter.isEmpty && tier.uppercased() != envFilter {
                return
            }
            items.append([
                "id": id.uuidString,
                "name": name,
                "kind": kind,
                "engine": engine,
                "address": address,
                "group": groupID.flatMap { groupNames[$0] } ?? "",
                "envTier": tier,
                "hasTunnel": hasTunnel
            ])
        }

        for ssh in sshProfiles {
            appendItem(
                id: ssh.id,
                name: ssh.name,
                kind: "ssh",
                engine: "ssh",
                address: ssh.address,
                groupID: ssh.groupID,
                hasTunnel: ssh.jumpID != nil
            )
        }
        for db in databases?.profiles ?? [] {
            let addr = db.engine == .sqlite ? db.database : "\(db.host):\(db.port)/\(db.database)"
            appendItem(
                id: db.id,
                name: db.name,
                kind: "database",
                engine: db.engine.rawValue,
                address: addr,
                groupID: db.groupID,
                hasTunnel: db.sshProfileID != nil
            )
        }
        for svc in serviceProfiles {
            let normKind: String = switch svc.kind {
            case .kubernetes: "k8s"
            case .objectStorage: "s3"
            default: svc.kind.rawValue
            }
            appendItem(
                id: svc.id,
                name: svc.name,
                kind: normKind,
                engine: svc.kind.rawValue,
                address: svc.host.isEmpty ? svc.kind.title : "\(svc.host):\(svc.port)",
                groupID: svc.groupID,
                hasTunnel: svc.sshProfileID != nil || svc.k8sTunnel != nil
            )
        }
        for vdb in vectorDBs?.profiles ?? [] {
            appendItem(
                id: vdb.id,
                name: vdb.name,
                kind: "vectordb",
                engine: vdb.engine.rawValue,
                address: "\(vdb.host):\(vdb.port)",
                groupID: nil,
                hasTunnel: false
            )
        }
        for rdp in rdpProfiles {
            appendItem(
                id: rdp.id,
                name: rdp.name,
                kind: "rdp",
                engine: "rdp",
                address: rdp.address,
                groupID: rdp.groupID,
                hasTunnel: rdp.sshProfileID != nil
            )
        }
        for col in APILibrary.shared.collections {
            for (req, _) in col.flattened() {
                if !kindFilter.isEmpty && kindFilter != "api" { continue }
                if !envFilter.isEmpty { continue }
                items.append([
                    "id": req.id.uuidString,
                    "name": req.name,
                    "kind": "api",
                    "engine": req.method.uppercased(),
                    "address": req.url,
                    "group": col.name,
                    "envTier": "",
                    "hasTunnel": req.sshProfileID != nil || req.k8sTunnel != nil
                ])
            }
        }

        return [
            "mode": "macos-native-bridge",
            "count": items.count,
            "connections": items
        ]
    }

    // MARK: - FFI Buffer Helpers

    nonisolated static func decodeBufferData(_ buf: OpaquePointer?) -> Data? {
        guard let buf else { return nil }
        let len = fs_mcp_buffer_len(buf)
        if len == 0 { return Data() }
        guard let ptr = fs_mcp_buffer_bytes(buf) else { return nil }
        return Data(bytes: ptr, count: len)
    }

    nonisolated static func decodeBuffer(_ buf: OpaquePointer?) -> String? {
        guard let data = decodeBufferData(buf) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
