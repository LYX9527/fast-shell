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

    private weak var workspace: WorkspaceModel?
    private weak var databases: DatabaseWorkbenchModel?
    private weak var vectorDBs: VectorDBWorkbenchModel?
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

    private struct GatewayRoutingError: LocalizedError {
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

    // MARK: 2. SQL Read-Only Query & Schema Inspection

    private func resolveJDBCProfile(_ token: String) async throws -> (JDBCProfile, String) {
        guard let databases else {
            throw GatewayRoutingError(message: "DatabaseWorkbenchModel is not initialized")
        }
        if !databases.isLoaded { await databases.load() }
        let key = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw GatewayRoutingError(message: "Database profile ID or name is required")
        }
        let matched = databases.profiles.first {
            $0.id.uuidString.caseInsensitiveCompare(key) == .orderedSame
                || $0.name.caseInsensitiveCompare(key) == .orderedSame
        }
        guard let profile = matched else {
            throw GatewayRoutingError(message: "Database profile '\(key)' not found")
        }
        var groups: [ConnectionGroup] = []
        if let store = workspace?.store, let cat = try? await store.catalog() {
            groups = cat.groups
        }
        let tier = EnvironmentContextStore.shared.effectiveTier(
            connectionID: profile.id,
            groupID: profile.groupID,
            groups: groups
        )?.rawValue ?? ""
        return (profile, tier)
    }

    private func routeSQLQuery(params: [String: Any]) async throws -> [String: Any] {
        let profileArg = (params["profile"] as? String) ?? ""
        let sql = (params["sql"] as? String) ?? ""
        let limit = max(1, min(5_000, (params["limit"] as? Int) ?? 500))
        guard DatabaseReadOnlyGuard.isReadOnlySQL(sql) else {
            throw GatewayRoutingError(message: "Policy denied: SQL query failed read-only guardrail verification")
        }
        let (profile, envTier) = try await resolveJDBCProfile(profileArg)
        guard let databases else {
            throw GatewayRoutingError(message: "Database catalog unavailable")
        }

        let started = ContinuousClock.now
        let tabular: TabularResult
        if let liveSession = APICrossStackContextRegistry.activeDatabaseSessions().first(where: { $0.profile?.id == profile.id }),
           let liveResult = try? await liveSession.evaluateReadOnlyAssertionSQL(sql) {
            tabular = liveResult
        } else {
            let password = try await databases.resolvePassword(profile, entered: "")
            let worker = try await databases.openWorker(for: profile, password: password, sqliteWritableOverride: false)
            defer { Task { await worker.close() } }
            tabular = try await worker.queryEx(sql, maxRows: UInt32(limit), offset: 0)
        }

        let elapsedMs = Int(started.duration(to: .now).components.attoseconds / 1_000_000_000_000_000)
        let encodedRows: [[Any]] = tabular.rows.prefix(limit).map { row in
            row.map { cell -> Any in
                switch cell.kind {
                case .null: return NSNull()
                default: return cell.value
                }
            }
        }
        return [
            "profile": profile.name,
            "engine": profile.engine.rawValue,
            "envTier": envTier,
            "columns": tabular.columns,
            "rowCount": encodedRows.count,
            "rows": encodedRows,
            "truncated": tabular.truncated || tabular.rows.count > limit,
            "elapsedMs": max(0, elapsedMs)
        ]
    }

    private func routeSQLSchema(params: [String: Any]) async throws -> [String: Any] {
        let profileArg = (params["profile"] as? String) ?? ""
        let tableFilter = ((params["table"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let (profile, envTier) = try await resolveJDBCProfile(profileArg)
        guard let databases else {
            throw GatewayRoutingError(message: "Database catalog unavailable")
        }
        let password = try await databases.resolvePassword(profile, entered: "")
        let worker = try await databases.openWorker(for: profile, password: password, sqliteWritableOverride: false)
        defer { Task { await worker.close() } }

        let page = try await worker.listObjects(.relations, after: nil)
        var relations: [JDBCObject] = page.items.compactMap {
            if case let .relation(obj) = $0 { return obj }
            return nil
        }
        if !tableFilter.isEmpty {
            relations = relations.filter { $0.name.caseInsensitiveCompare(tableFilter) == .orderedSame }
        }

        var tablesOut: [[String: Any]] = []
        for rel in relations.prefix(tableFilter.isEmpty ? 200 : 10) {
            var entry: [String: Any] = [
                "name": rel.name,
                "schema": rel.schema,
                "catalog": rel.catalog,
                "kind": rel.type,
                "comment": rel.comment
            ]
            if !tableFilter.isEmpty,
               let structure = try? await worker.tableStructure(handle: rel.id, schema: rel.schema, table: rel.name),
               let structData = try? JSONEncoder().encode(structure),
               let structObj = try? JSONSerialization.jsonObject(with: structData) as? [String: Any] {
                entry["structure"] = structObj
            }
            tablesOut.append(entry)
        }

        return [
            "profile": profile.name,
            "engine": profile.engine.rawValue,
            "envTier": envTier,
            "tableCount": tablesOut.count,
            "tables": tablesOut
        ]
    }

    // MARK: 3. FileSQL Ad-Hoc Query

    private func routeFileSQLQuery(params: [String: Any]) async throws -> Any {
        var files: [String] = ((params["files"] as? [String]) ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let single = params["file"] as? String {
            let trimmed = single.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !files.contains(trimmed) {
                files.append(trimmed)
            }
        }
        let sql = (params["sql"] as? String) ?? ""
        let limit = UInt32(max(1, min(50_000, (params["limit"] as? Int) ?? 1_000)))
        guard DatabaseReadOnlyGuard.isReadOnlySQL(sql) else {
            throw GatewayRoutingError(message: "Policy blocked SQL: only read-only SELECT/WITH/EXPLAIN queries are allowed via MCP")
        }

        if files.isEmpty, let liveEngine = FederatedFileSQLCoordinator.shared.activeEngineIfMounted {
            let maxRows = Int(limit)
            let rawData = try await Task.detached(priority: .userInitiated) {
                try liveEngine.queryRawJSONData(sql, maxRows: maxRows)
            }.value
            return try JSONSerialization.jsonObject(with: rawData)
        }

        let filesData = try JSONSerialization.data(withJSONObject: files)
        let filesBytes = Array(filesData)
        let sqlBytes = Array(sql.utf8)

        let rawData: Data = try await Task.detached(priority: .userInitiated) {
            var buf: OpaquePointer?
            let rc = filesBytes.withUnsafeBufferPointer { fPtr in
                sqlBytes.withUnsafeBufferPointer { sPtr in
                    fs_mcp_offline_filesql_json(fPtr.baseAddress, fPtr.count, sPtr.baseAddress, sPtr.count, limit, &buf)
                }
            }
            defer { if let buf { fs_mcp_buffer_free(buf) } }
            guard rc == FS_OK, let data = Self.decodeBufferData(buf) else {
                throw GatewayRoutingError(message: "FileSQL DuckDB execution failed")
            }
            return data
        }.value

        guard let wrapper = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] else {
            throw GatewayRoutingError(message: "FileSQL DuckDB execution failed")
        }
        if (wrapper["ok"] as? Bool) == true, let inner = wrapper["data"] {
            return inner
        }
        throw GatewayRoutingError(message: (wrapper["error"] as? String) ?? "FileSQL error")
    }

    // MARK: 4. Redis Read-Only Inspection

    private func resolveServiceProfile(_ token: String, expectedKind: ServiceKind) async throws -> (ServiceProfile, String) {
        guard let store = workspace?.store else {
            throw GatewayRoutingError(message: "ProfileStore is unavailable")
        }
        let key = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = try await store.serviceProfiles()
        guard let profile = all.first(where: {
            $0.kind == expectedKind && (
                $0.id.uuidString.caseInsensitiveCompare(key) == .orderedSame
                    || $0.name.caseInsensitiveCompare(key) == .orderedSame
            )
        }) else {
            throw GatewayRoutingError(message: "\(expectedKind.title) profile '\(key)' not found")
        }
        let groups = (try? await store.catalog().groups) ?? []
        let tier = EnvironmentContextStore.shared.effectiveTier(
            connectionID: profile.id,
            groupID: profile.groupID,
            groups: groups
        )?.rawValue ?? ""
        return (profile, tier)
    }

    private func routeRedisInspect(params: [String: Any]) async throws -> [String: Any] {
        guard let store = workspace?.store else {
            throw GatewayRoutingError(message: "Workspace store unavailable")
        }
        let profileArg = (params["profile"] as? String) ?? ""
        let (profile, envTier) = try await resolveServiceProfile(profileArg, expectedKind: .redis)
        let password = try await store.readServicePassword(for: profile)

        var releaseTunnel: (@Sendable () -> Void)?
        defer { releaseTunnel?() }
        var effectiveProfile = profile

        if let sshID = profile.sshProfileID {
            let lease = try await SSHTunnelBroker.shared.acquire(
                sshProfileID: sshID,
                remoteHost: profile.host,
                remotePort: profile.port,
                label: "MCP Redis · \(profile.name)"
            )
            releaseTunnel = { lease.release() }
            effectiveProfile.runtimeTunnel = .init(
                connectHost: "127.0.0.1",
                connectPort: lease.localPort,
                tlsServerName: profile.host
            )
        } else if let k8sTarget = profile.k8sTunnel,
                  !k8sTarget.targetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let lease = try await K8sTunnelBroker.shared.acquire(target: k8sTarget, using: store)
            releaseTunnel = { lease.release() }
            effectiveProfile.runtimeTunnel = .init(
                connectHost: "127.0.0.1",
                connectPort: lease.localPort,
                tlsServerName: profile.host
            )
        }

        let client = try await WorkbenchConnectorCatalog.require(RedisConnector.self).connect(
            effectiveProfile,
            credential: password
        )
        defer { client.close() }

        if let key = (params["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            let detail = try await client.readDetail(.init(
                key: Data(key.utf8),
                position: 0,
                afterStreamID: nil,
                expectedType: nil
            ))
            let entries: [[String: Any]] = detail.entries.prefix(200).map { entry in
                var item: [String: Any] = ["value": String(decoding: entry.value, as: UTF8.self)]
                if let f = entry.field { item["field"] = String(decoding: f, as: UTF8.self) }
                if let sc = entry.score { item["score"] = sc }
                if let sid = entry.streamID { item["streamId"] = sid }
                return item
            }
            return [
                "profile": profile.name,
                "envTier": envTier,
                "key": key,
                "type": detail.type,
                "pttlMs": detail.ttl,
                "size": detail.size as Any,
                "entries": entries
            ]
        }

        if let cmdRaw = params["command"] {
            let argv: [String]
            if let arr = cmdRaw as? [String] {
                argv = arr
            } else if let str = cmdRaw as? String {
                argv = str.split(whereSeparator: \.isWhitespace).map(String.init)
            } else {
                argv = []
            }
            if !argv.isEmpty {
                let cmdJSON = String(decoding: try JSONEncoder().encode(argv), as: UTF8.self)
                let cmd = try RedisConsoleCommand(cmdJSON)
                guard !cmd.writesData else {
                    throw GatewayRoutingError(message: "Policy denied: mutating Redis command blocked")
                }
                let reply = try await client.executeQuery(cmd)
                return [
                    "profile": profile.name,
                    "envTier": envTier,
                    "command": argv,
                    "reply": Self.serializeRedisReply(reply)
                ]
            }
        }

        let patternStr = ((params["pattern"] as? String) ?? "*").trimmingCharacters(in: .whitespacesAndNewlines)
        let patternData = (patternStr.isEmpty || patternStr == "*") ? nil : Data(patternStr.utf8)
        let page = try await client.listObjects(patternData, after: nil)
        let keys = page.items.map { String(decoding: $0, as: UTF8.self) }
        return [
            "profile": profile.name,
            "envTier": envTier,
            "pattern": patternStr.isEmpty ? "*" : patternStr,
            "keys": keys,
            "hasMore": page.next != nil
        ]
    }

    private static func serializeRedisReply(_ reply: RedisReply) -> Any {
        switch reply {
        case let .simple(d): return String(decoding: d, as: UTF8.self)
        case let .error(d): return ["error": String(decoding: d, as: UTF8.self)]
        case let .integer(n): return n
        case let .bulk(d): return d.map { String(decoding: $0, as: UTF8.self) } ?? NSNull()
        case let .array(arr): return arr?.map(serializeRedisReply) ?? NSNull()
        }
    }

    // MARK: 5. Kubernetes Read-Only Inspection

    private func routeK8sInspect(params: [String: Any]) async throws -> [String: Any] {
        guard let store = workspace?.store else {
            throw GatewayRoutingError(message: "Workspace store unavailable")
        }
        let profileArg = (params["profile"] as? String) ?? ""
        let resource = ((params["resource"] as? String) ?? "pods").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let (profile, envTier) = try await resolveServiceProfile(profileArg, expectedKind: .kubernetes)
        let secret = try await store.readServicePassword(for: profile)
        let doc = try KubeconfigParser.resolve(for: profile, secret: secret)
        guard let ctx = doc.contexts.first(where: { $0.name == doc.currentContext }) ?? doc.contexts.first else {
            throw GatewayRoutingError(message: "No Kubernetes context found in profile '\(profile.name)'")
        }
        let nsRaw = ((params["namespace"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let namespace = nsRaw.isEmpty ? ctx.defaultNamespace : nsRaw
        let client = KubernetesClient(context: ctx, sshProfileID: profile.sshProfileID, ownerID: profile.id)

        switch resource {
        case "pods", "pod":
            let pods = try await client.listPods(namespace: namespace)
            let items: [[String: Any]] = pods.map {
                [
                    "name": $0.name,
                    "namespace": $0.namespace,
                    "phase": $0.phase,
                    "ready": $0.readySummary,
                    "restarts": $0.restarts,
                    "podIP": $0.podIP,
                    "nodeName": $0.nodeName,
                    "containers": $0.containers
                ]
            }
            return ["profile": profile.name, "envTier": envTier, "namespace": namespace, "resource": "pods", "items": items]

        case "deployments", "deployment", "deploy":
            let deps = try await client.listDeployments(namespace: namespace)
            let items: [[String: Any]] = deps.map {
                [
                    "name": $0.name,
                    "namespace": $0.namespace,
                    "ready": "\($0.readyReplicas)/\($0.desiredReplicas)",
                    "available": $0.availableReplicas,
                    "images": $0.images
                ]
            }
            return ["profile": profile.name, "envTier": envTier, "namespace": namespace, "resource": "deployments", "items": items]

        case "services", "service", "svc":
            let svcs = try await client.listServices(namespace: namespace)
            let items: [[String: Any]] = svcs.map {
                [
                    "name": $0.name,
                    "namespace": $0.namespace,
                    "type": $0.serviceType,
                    "clusterIP": $0.clusterIP,
                    "ports": $0.portsSummary
                ]
            }
            return ["profile": profile.name, "envTier": envTier, "namespace": namespace, "resource": "services", "items": items]

        case "logs", "log":
            let podName = ((params["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !podName.isEmpty else {
                throw GatewayRoutingError(message: "Parameter 'name' (Pod name) is required when resource='logs'")
            }
            let container = (params["container"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let tail = (params["tailLines"] as? Int) ?? 200
            let logs = try await client.fetchPodLogs(
                namespace: namespace,
                pod: podName,
                container: (container?.isEmpty == false) ? container : nil,
                tailLines: tail
            )
            return [
                "profile": profile.name,
                "envTier": envTier,
                "namespace": namespace,
                "pod": podName,
                "logs": logs
            ]

        case "events", "event":
            let events = try await fetchK8sEventsReadOnly(context: ctx, sshProfileID: profile.sshProfileID, ownerID: profile.id, namespace: namespace)
            return [
                "profile": profile.name,
                "envTier": envTier,
                "namespace": namespace,
                "resource": "events",
                "items": events
            ]

        default:
            throw GatewayRoutingError(message: "Unsupported Kubernetes read-only resource '\(resource)'")
        }
    }

    private func fetchK8sEventsReadOnly(
        context: KubeResolvedContext,
        sshProfileID: UUID?,
        ownerID: UUID?,
        namespace: String
    ) async throws -> [[String: Any]] {
        guard var comps = URLComponents(url: context.serverURL, resolvingAgainstBaseURL: false) else {
            throw GatewayRoutingError(message: "Invalid Kubernetes API server URL")
        }
        let encNS = namespace.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? namespace
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = basePath + "/api/v1/namespaces/\(encNS)/events"
        guard let url = comps.url else {
            throw GatewayRoutingError(message: "Invalid Kubernetes events URL")
        }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = context.bearerToken, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        var lease: SSHTunnelBroker.Lease?
        defer { lease?.release() }
        if let sshID = sshProfileID, let host = url.host {
            let remotePort = UInt16(exactly: url.port ?? (url.scheme == "https" ? 443 : 80)) ?? 6443
            lease = try await SSHTunnelBroker.shared.acquire(
                sshProfileID: sshID,
                remoteHost: host,
                remotePort: remotePort,
                label: "MCP K8s Events · \(host):\(remotePort)",
                ownerID: ownerID
            )
        }

        let clientIdentity: HTTPTransport.ClientIdentity? = {
            if let cert = context.clientCertPEM, let key = context.clientKeyPEM,
               let secId = KubeClientIdentityLoader.loadSecIdentity(certPEM: cert, keyPEM: key) {
                return HTTPTransport.ClientIdentity(secId)
            }
            return nil
        }()
        let connector = try WorkbenchConnectorCatalog.require(HTTPConnector.self)
        let session = try await connector.connect(nil, credential: clientIdentity)
        defer { Task { await session.close() } }
        let resp = try await session.performOperation(HTTPOperation(
            urlRequest: req,
            followsRedirects: false,
            tunnelLocalPort: lease?.localPort,
            insecureSkipTLSVerify: context.insecureSkipTLSVerify,
            customCAPEM: context.insecureSkipTLSVerify ? nil : context.caPEM
        ))
        guard (200..<300).contains(resp.statusCode),
              let root = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any],
              let rawItems = root["items"] as? [[String: Any]] else {
            throw GatewayRoutingError(message: "Kubernetes events query returned HTTP \(resp.statusCode)")
        }
        return rawItems.suffix(100).map { ev in
            let involved = (ev["involvedObject"] as? [String: Any]) ?? [:]
            return [
                "type": (ev["type"] as? String) ?? "Normal",
                "reason": (ev["reason"] as? String) ?? "",
                "object": "\((involved["kind"] as? String) ?? "")/\((involved["name"] as? String) ?? "")",
                "message": (ev["message"] as? String) ?? "",
                "count": (ev["count"] as? Int) ?? 1,
                "lastTimestamp": (ev["lastTimestamp"] as? String) ?? (ev["eventTime"] as? String) ?? ""
            ]
        }
    }

    // MARK: 6. S3 / OSS Object Storage Listing

    private func routeS3List(params: [String: Any]) async throws -> [String: Any] {
        guard let store = workspace?.store else {
            throw GatewayRoutingError(message: "Workspace store unavailable")
        }
        let profileArg = (params["profile"] as? String) ?? ""
        let (profile, envTier) = try await resolveServiceProfile(profileArg, expectedKind: .objectStorage)
        let secretKey = try await store.readServicePassword(for: profile)

        var releaseTunnel: (@Sendable () -> Void)?
        defer { releaseTunnel?() }
        var effectiveProfile = profile
        if let sshID = profile.sshProfileID {
            let lease = try await SSHTunnelBroker.shared.acquire(
                sshProfileID: sshID,
                remoteHost: profile.host,
                remotePort: profile.port,
                label: "MCP S3 · \(profile.name)"
            )
            releaseTunnel = { lease.release() }
            effectiveProfile.runtimeTunnel = .init(
                connectHost: "127.0.0.1",
                connectPort: lease.localPort,
                tlsServerName: profile.host
            )
        }

        let s3Client = try ObjectStorageClient(profile: effectiveProfile, secretAccessKey: secretKey)
        let requestedBucket = ((params["bucket"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultBucket = (profile.objectStorage?.defaultBucket ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let bucket = !requestedBucket.isEmpty ? requestedBucket : defaultBucket
        let prefix = ((params["prefix"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        if bucket.isEmpty && prefix.isEmpty {
            let buckets = try await s3Client.listBuckets()
            return [
                "profile": profile.name,
                "envTier": envTier,
                "buckets": buckets.map { ["name": $0.name, "creationDate": $0.creationDate] }
            ]
        }

        let targetBucket: String
        if !bucket.isEmpty {
            targetBucket = bucket
        } else if let first = try await s3Client.listBuckets().first?.name {
            targetBucket = first
        } else {
            throw GatewayRoutingError(message: "No S3 bucket specified and account returned zero buckets")
        }

        let listed = try await s3Client.listObjectsV2(bucket: targetBucket, prefix: prefix, maxKeys: 250)
        return [
            "profile": profile.name,
            "envTier": envTier,
            "bucket": targetBucket,
            "prefix": prefix,
            "truncated": listed.isTruncated,
            "entries": listed.entries.map {
                [
                    "key": $0.key,
                    "isFolder": $0.isFolder,
                    "size": $0.size,
                    "lastModified": $0.lastModified,
                    "storageClass": $0.storageClass
                ]
            }
        ]
    }

    // MARK: 7. SSH Read-Only `FS_SSH_AGENT_EXEC`

    private func routeSSHExec(params: [String: Any]) async throws -> [String: Any] {
        guard let workspace else {
            throw GatewayRoutingError(message: "SSH Workspace unavailable")
        }
        let profileArg = ((params["profile"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let argv = (params["argv"] as? [String]) ?? []
        guard !profileArg.isEmpty, !argv.isEmpty else {
            throw GatewayRoutingError(message: "SSH profile and literal argv are required")
        }

        let cat = try await workspace.store.catalog()
        guard let profile = cat.profiles.first(where: {
            $0.id.uuidString.caseInsensitiveCompare(profileArg) == .orderedSame
                || $0.name.caseInsensitiveCompare(profileArg) == .orderedSame
        }) else {
            throw GatewayRoutingError(message: "SSH profile '\(profileArg)' not found")
        }
        let envTier = EnvironmentContextStore.shared.effectiveTier(
            connectionID: profile.id,
            groupID: profile.groupID,
            groups: cat.groups
        )?.rawValue ?? ""

        guard let activeTab = workspace.tabs.first(where: {
            $0.phase == .active && $0.profile?.id == profile.id && workspace.hasRemoteSession($0.id)
        }) else {
            throw GatewayRoutingError(
                message: "SSH profile '\(profile.name)' has no active authenticated terminal session in FastShell. Open the SSH tab once to unlock key/2FA, then retry."
            )
        }

        let encodedArgv = String(decoding: try JSONEncoder().encode(argv), as: UTF8.self)
        let rawBytes = try await workspace.sshTool(
            activeTab.id,
            operation: Int32(FS_SSH_AGENT_EXEC),
            path: encodedArgv,
            other: "user-approved"
        )
        guard rawBytes.count >= 7 else {
            throw GatewayRoutingError(message: "Malformed SSH agent_exec response frame")
        }
        let exitCode = Int32(bitPattern:
            (UInt32(rawBytes[0]) << 24)
            | (UInt32(rawBytes[1]) << 16)
            | (UInt32(rawBytes[2]) << 8)
            | UInt32(rawBytes[3])
        )
        let flags = rawBytes[4]
        let stdoutLen = Int((UInt16(rawBytes[5]) << 8) | UInt16(rawBytes[6]))
        let payload = Array(rawBytes.dropFirst(7))
        let splitAt = min(stdoutLen, payload.count)
        let stdout = String(decoding: payload[..<splitAt], as: UTF8.self)
        let stderr = String(decoding: payload[splitAt...], as: UTF8.self)

        return [
            "profile": profile.name,
            "envTier": envTier,
            "exitCode": Int(exitCode),
            "stdout": stdout,
            "stderr": stderr,
            "truncated": flags != 0
        ]
    }

    // MARK: 8. API Workbench Saved Request Execution

    private func routeAPIRun(params: [String: Any]) async throws -> [String: Any] {
        let reqToken = ((params["request"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reqToken.isEmpty else {
            throw GatewayRoutingError(message: "Saved API request ID or name is required")
        }
        let library = APILibrary.shared
        var found: (APIRequest, APIAuth, String)?
        for col in library.collections {
            for (req, inheritedAuth) in col.flattened() {
                if req.id.uuidString.caseInsensitiveCompare(reqToken) == .orderedSame
                    || req.name.caseInsensitiveCompare(reqToken) == .orderedSame {
                    found = (req, inheritedAuth, col.name)
                    break
                }
            }
            if found != nil { break }
        }
        guard let (savedReq, inheritedAuth, collectionName) = found else {
            throw GatewayRoutingError(message: "Saved API request '\(reqToken)' not found in API Library")
        }

        let env = library.environment(savedReq.environmentID) ?? library.environments.first
        let envName = env?.name ?? ""
        let isProdEnv = envName.uppercased().contains("PROD")
            || EnvironmentContextStore.shared.activeFilter == .prod
        if config.prodReadOnlyLock && isProdEnv {
            let methodUpper = savedReq.method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if !["GET", "HEAD", "OPTIONS"].contains(methodUpper) {
                throw GatewayRoutingError(
                    message: "PROD Read-Only Lock: HTTP method '\(methodUpper)' is blocked on PROD API environment '\(envName)'"
                )
            }
        }

        var resolved = try savedReq.asHTTP()
        if resolved.auth.kind == .inherit {
            resolved.auth = inheritedAuth.kind == .inherit ? APIAuth() : inheritedAuth
        }
        let vars = (try? env?.resolved()) ?? [:]
        let secret = try resolved.auth.secretID.flatMap(APISecrets.read)
        var prepared = try APITransport.prepare(resolved, environment: vars, authSecret: secret)

        var tunnelLease: SSHTunnelBroker.Lease?
        var k8sLease: K8sTunnelBroker.Lease?
        defer {
            tunnelLease?.release()
            k8sLease?.release()
        }

        if let sshID = savedReq.sshProfileID ?? env?.sshProfileID,
           let url = prepared.urlRequest.url, let host = url.host, !host.isEmpty {
            let isHTTPS = url.scheme?.lowercased() == "https"
            let remotePort = UInt16(exactly: url.port ?? (isHTTPS ? 443 : 80)) ?? (isHTTPS ? 443 : 80)
            let lease = try await SSHTunnelBroker.shared.acquire(
                sshProfileID: sshID,
                remoteHost: host,
                remotePort: remotePort,
                label: "MCP API · \(host):\(remotePort)"
            )
            tunnelLease = lease
            prepared.tunnelLocalPort = lease.localPort
        } else if let k8sTarget = savedReq.k8sTunnel,
                  !k8sTarget.targetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let store = workspace?.store {
            let lease = try await K8sTunnelBroker.shared.acquire(target: k8sTarget, using: store)
            k8sLease = lease
            prepared.tunnelLocalPort = lease.localPort
        }

        let response = try await APITransport.send(prepared)
        let bodyPreview = APIResponseBodyPreview(
            data: response.previewData,
            truncated: response.previewIsTruncated,
            formatsJSON: true
        ).text
        return [
            "request": savedReq.name,
            "collection": collectionName,
            "method": savedReq.method.uppercased(),
            "statusCode": response.statusCode,
            "elapsedMs": Int((response.elapsed * 1_000).rounded()),
            "routedViaSSHTunnel": response.routedViaSSHTunnel,
            "headers": Dictionary(uniqueKeysWithValues: response.headers.map { ($0.name, $0.value) }),
            "body": bodyPreview,
            "envTier": isProdEnv ? "PROD" : ""
        ]
    }

    // MARK: 9. Pure-Rust Concurrent NetDiag & TLS X.509 Chain Inspection

    private func routeNetDiag(params: [String: Any]) async throws -> Any {
        let host = ((params["host"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let port = UInt16(clamping: (params["port"] as? Int) ?? 0)
        let inspectTLS: Int32 = ((params["tls"] as? Bool) == true) ? 1 : 0
        guard !host.isEmpty else {
            throw GatewayRoutingError(message: "Target host is required for netdiag")
        }

        let rawData: Data = try await Task.detached(priority: .userInitiated) {
            let hostBytes = Array(host.utf8)
            var buf: OpaquePointer?
            let rc = hostBytes.withUnsafeBufferPointer { hPtr in
                fs_mcp_offline_netdiag_json(hPtr.baseAddress, hPtr.count, port, inspectTLS, &buf)
            }
            defer { if let buf { fs_mcp_buffer_free(buf) } }
            guard rc == FS_OK, let data = Self.decodeBufferData(buf) else {
                throw GatewayRoutingError(message: "NetDiag probe failed")
            }
            return data
        }.value

        guard let wrapper = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] else {
            throw GatewayRoutingError(message: "NetDiag returned malformed JSON")
        }
        if (wrapper["ok"] as? Bool) == true, let inner = wrapper["data"] {
            return inner
        }
        throw GatewayRoutingError(message: (wrapper["error"] as? String) ?? "NetDiag failed")
    }

    // MARK: - FFI Buffer Helpers

    nonisolated private static func decodeBufferData(_ buf: OpaquePointer?) -> Data? {
        guard let buf else { return nil }
        let len = fs_mcp_buffer_len(buf)
        if len == 0 { return Data() }
        guard let ptr = fs_mcp_buffer_bytes(buf) else { return nil }
        return Data(bytes: ptr, count: len)
    }

    nonisolated private static func decodeBuffer(_ buf: OpaquePointer?) -> String? {
        guard let data = decodeBufferData(buf) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
