import Combine
import Foundation

/// Shared SSH local port-forwarding broker across Database, Redis, Kafka, MQTT,
/// VectorDB, RDP, VNC, Telnet, and API Workbench.
/// Reuses `WorkspaceModel.ensureSSHTunnelSession` + `startDatabaseTunnelForward`
/// with reference-counted local loopback listeners so concurrent requests share
/// active forwards cleanly and tear down when the last lease ends.
@MainActor
final class SSHTunnelBroker: ObservableObject {
    static let shared = SSHTunnelBroker()

    struct Lease: Sendable {
        let sshSessionID: UInt64
        let localPort: UInt16
        let remoteHost: String
        let remotePort: UInt16
        private let releaseBlock: @Sendable () -> Void

        init(sshSessionID: UInt64, localPort: UInt16, remoteHost: String, remotePort: UInt16,
             releaseBlock: @escaping @Sendable () -> Void) {
            self.sshSessionID = sshSessionID
            self.localPort = localPort
            self.remoteHost = remoteHost
            self.remotePort = remotePort
            self.releaseBlock = releaseBlock
        }

        func release() {
            releaseBlock()
        }
    }

    struct DynamicSOCKS5Lease: Sendable {
        let sshSessionID: UInt64
        let localPort: UInt16
        var proxyAddress: String { "127.0.0.1:\(localPort)" }
        var proxyURL: String { "socks5://127.0.0.1:\(localPort)" }
        private let releaseBlock: @Sendable () -> Void

        init(sshSessionID: UInt64, localPort: UInt16, releaseBlock: @escaping @Sendable () -> Void) {
            self.sshSessionID = sshSessionID
            self.localPort = localPort
            self.releaseBlock = releaseBlock
        }

        func release() {
            releaseBlock()
        }
    }

    struct TunnelFailure: LocalizedError, Sendable {
        let message: String
        var errorDescription: String? { message }
    }

    private struct TunnelKey: Hashable {
        let sshSession: UInt64
        let remoteHost: String
        let remotePort: UInt16
    }

    private struct ActiveTunnel {
        let sshSession: UInt64
        let ruleID: Int32
        let localPort: UInt16
        var leases: Int
    }

    private weak var workspace: WorkspaceModel?
    @Published private(set) var sshProfiles: [ConnectionProfile] = []
    private var activeTunnels: [TunnelKey: ActiveTunnel] = [:]
    private var activeDynamicSOCKS: [UInt64: ActiveTunnel] = [:]
    private var catalogSubscription: AnyCancellable?

    private init() {}

    func bind(_ workspace: WorkspaceModel) {
        guard self.workspace !== workspace else { return }
        self.workspace = workspace
        catalogSubscription = workspace.$catalogChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshSSHProfiles()
            }
        }
        Task { await refreshSSHProfiles() }
    }

    func refreshSSHProfiles() async {
        guard let workspace else { return }
        if let loaded = try? await workspace.store.profiles() {
            sshProfiles = loaded.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
    }

    func sshProfileName(for id: UUID) -> String? {
        sshProfiles.first(where: { $0.id == id })?.name
    }

    func findCreatedGroupID(named name: String, parentID: UUID?) async throws -> UUID? {
        guard let workspace else { return nil }
        let catalog = try await workspace.store.catalog()
        return catalog.groups.first(where: { $0.name == name && $0.parentID == parentID })?.id
    }

    func sshChoices(noneLabel: String, currentID: UUID? = nil, missingLabel: String? = nil) -> [(UUID?, String)] {
        var result: [(UUID?, String)] = [(nil, noneLabel)]
        if let currentID, !sshProfiles.contains(where: { $0.id == currentID }) {
            result.append((currentID, missingLabel ?? currentID.uuidString))
        }
        result += sshProfiles.map { (Optional($0.id), "\($0.name) (\($0.user)@\($0.host))") }
        return result
    }

    func acquire(sshProfileID: UUID, remoteHost: String, remotePort: UInt16,
                 label: String, ownerID: UUID? = nil) async throws -> Lease {
        guard let workspace else {
            throw TunnelFailure(message: WorkbenchLocalization.string("SSH 工作区不可用，无法建立隧道。"))
        }
        let cleanHost = remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetHost = cleanHost.hasPrefix("[") && cleanHost.hasSuffix("]")
            ? String(cleanHost.dropFirst().dropLast())
            : (cleanHost.isEmpty ? "127.0.0.1" : cleanHost)
        guard remotePort > 0 else {
            throw TunnelFailure(message: WorkbenchLocalization.string("隧道目标端口无效。"))
        }

        if let activeTab = workspace.tabs.first(where: {
            $0.phase == .active && $0.profile?.id == sshProfileID && workspace.hasRemoteSession($0.id)
        }) {
            let key = TunnelKey(sshSession: activeTab.id, remoteHost: targetHost, remotePort: remotePort)
            if var existing = activeTunnels[key] {
                existing.leases += 1
                activeTunnels[key] = existing
                return Lease(sshSessionID: activeTab.id, localPort: existing.localPort,
                             remoteHost: targetHost, remotePort: remotePort,
                             releaseBlock: makeRelease(for: key))
            }
        }

        let hostTitle = sshProfileName(for: sshProfileID)
        let sessionID = try await workspace.ensureSSHTunnelSession(
            sshProfileID: sshProfileID,
            sshName: hostTitle,
            forDatabaseID: ownerID
        )
        let key = TunnelKey(sshSession: sessionID, remoteHost: targetHost, remotePort: remotePort)
        if var existing = activeTunnels[key] {
            existing.leases += 1
            activeTunnels[key] = existing
            return Lease(sshSessionID: sessionID, localPort: existing.localPort,
                         remoteHost: targetHost, remotePort: remotePort,
                         releaseBlock: makeRelease(for: key))
        }
        let opened = try workspace.startDatabaseTunnelForward(
            sshSessionID: sessionID,
            remoteHost: targetHost,
            remotePort: remotePort,
            label: label
        )
        activeTunnels[key] = ActiveTunnel(sshSession: opened.session, ruleID: opened.ruleID,
                                          localPort: opened.localPort, leases: 1)
        return Lease(sshSessionID: opened.session, localPort: opened.localPort,
                     remoteHost: targetHost, remotePort: remotePort,
                     releaseBlock: makeRelease(for: key))
    }

    /// Acquires a reference-counted local dynamic SOCKS5 proxy (`127.0.0.1:<port>`) over an SSH jump/bastion session.
    /// Shared across Kafka, MongoDB, Kubernetes, gRPC, and cross-environment SQL Schema Diff.
    func acquireDynamicSOCKS5(sshProfileID: UUID, label: String, ownerID: UUID? = nil) async throws -> DynamicSOCKS5Lease {
        guard let workspace else {
            throw TunnelFailure(message: WorkbenchLocalization.string("SSH 工作区不可用，无法建立 SOCKS5 隧道。"))
        }
        if let activeTab = workspace.tabs.first(where: {
            $0.phase == .active && $0.profile?.id == sshProfileID && workspace.hasRemoteSession($0.id)
        }), var existing = activeDynamicSOCKS[activeTab.id] {
            existing.leases += 1
            activeDynamicSOCKS[activeTab.id] = existing
            return DynamicSOCKS5Lease(
                sshSessionID: activeTab.id,
                localPort: existing.localPort,
                releaseBlock: makeDynamicRelease(for: activeTab.id)
            )
        }

        let hostTitle = sshProfileName(for: sshProfileID)
        let sessionID = try await workspace.ensureSSHTunnelSession(
            sshProfileID: sshProfileID,
            sshName: hostTitle,
            forDatabaseID: ownerID
        )
        if var existing = activeDynamicSOCKS[sessionID] {
            existing.leases += 1
            activeDynamicSOCKS[sessionID] = existing
            return DynamicSOCKS5Lease(
                sshSessionID: sessionID,
                localPort: existing.localPort,
                releaseBlock: makeDynamicRelease(for: sessionID)
            )
        }
        let opened = try workspace.startForward(
            sessionID,
            ipv6: false,
            localPort: 0,
            remotePort: 0,
            label: "SOCKS5 · \(label)",
            mode: .dynamic
        )
        activeDynamicSOCKS[sessionID] = ActiveTunnel(
            sshSession: sessionID,
            ruleID: opened.id,
            localPort: opened.localPort,
            leases: 1
        )
        return DynamicSOCKS5Lease(
            sshSessionID: sessionID,
            localPort: opened.localPort,
            releaseBlock: makeDynamicRelease(for: sessionID)
        )
    }

    /// Acquires local forwards for a list of `host:port` endpoints (e.g. Kafka bootstrap servers).
    func acquireEndpoints(sshProfileID: UUID, endpoints: [String], label: String) async throws -> (mapped: [String], release: @Sendable () -> Void) {
        var leases: [Lease] = []
        var mapped: [String] = []
        do {
            for item in endpoints {
                guard let parsed = Self.splitHostPort(item) else { continue }
                let lease = try await acquire(sshProfileID: sshProfileID, remoteHost: parsed.host,
                                              remotePort: parsed.port, label: label)
                leases.append(lease)
                mapped.append("127.0.0.1:\(lease.localPort)")
            }
            guard !mapped.isEmpty else {
                throw TunnelFailure(message: WorkbenchLocalization.string("未找到可建立 SSH 隧道的有效目标地址。"))
            }
            let captured = leases
            return (mapped, {
                for lease in captured { lease.release() }
            })
        } catch {
            for lease in leases { lease.release() }
            throw error
        }
    }

    nonisolated static func splitHostPort(_ endpoint: String, defaultPort: UInt16? = nil) -> (host: String, port: UInt16)? {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("[") {
            guard let close = trimmed.firstIndex(of: "]") else { return nil }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let rest = trimmed[trimmed.index(after: close)...]
            if rest.isEmpty, let defaultPort { return (host, defaultPort) }
            guard rest.first == ":", let port = UInt16(rest.dropFirst()), port > 0 else { return nil }
            return (host, port)
        }
        if let colon = trimmed.lastIndex(of: ":"), !trimmed[..<colon].contains(":") {
            let host = String(trimmed[..<colon])
            if let port = UInt16(trimmed[trimmed.index(after: colon)...]), port > 0 {
                return (host, port)
            }
        }
        if let defaultPort {
            return (trimmed, defaultPort)
        }
        return nil
    }

    private func makeRelease(for key: TunnelKey) -> @Sendable () -> Void {
        let token = Unmanaged.passUnretained(self)
        _ = token
        return { [weak self] in
            Task { @MainActor [weak self] in
                self?.releaseKey(key)
            }
        }
    }

    private func releaseKey(_ key: TunnelKey) {
        guard var entry = activeTunnels[key] else { return }
        entry.leases -= 1
        if entry.leases <= 0 {
            activeTunnels.removeValue(forKey: key)
            if let workspace, workspace.hasRemoteSession(entry.sshSession) {
                try? workspace.stopForward(entry.sshSession, entry.ruleID)
            }
        } else {
            activeTunnels[key] = entry
        }
    }

    private func makeDynamicRelease(for sessionID: UInt64) -> @Sendable () -> Void {
        let token = Unmanaged.passUnretained(self)
        _ = token
        return { [weak self] in
            Task { @MainActor [weak self] in
                self?.releaseDynamicSession(sessionID)
            }
        }
    }

    private func releaseDynamicSession(_ sessionID: UInt64) {
        guard var entry = activeDynamicSOCKS[sessionID] else { return }
        entry.leases -= 1
        if entry.leases <= 0 {
            activeDynamicSOCKS.removeValue(forKey: sessionID)
            if let workspace, workspace.hasRemoteSession(entry.sshSession) {
                try? workspace.stopForward(entry.sshSession, entry.ruleID)
            }
        } else {
            activeDynamicSOCKS[sessionID] = entry
        }
    }
}
