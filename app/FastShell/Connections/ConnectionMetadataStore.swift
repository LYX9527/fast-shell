import Combine
import Darwin
import Foundation
import SwiftUI

struct RecentConnectionRecord: Codable, Equatable, Identifiable, Sendable {
    enum ProtocolKind: String, Codable, Sendable {
        case ssh
        case database
        case service
        case vectorDB
        case rdp
        case vnc
        case external
    }

    var id: String { "\(kind.rawValue):\(profileID.uuidString)" }
    let kind: ProtocolKind
    let profileID: UUID
    var title: String
    var subtitle: String
    var lastOpenedAt: Int64
}

struct SSHPreHopOptions: Codable, Equatable, Sendable {
    var proxyURL: String = ""
    var agentForwarding: Bool = false
    var vaultKeyID: String? = nil
    var vaultKeyName: String? = nil

    var isEmpty: Bool {
        proxyURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !agentForwarding
            && (vaultKeyID?.isEmpty != false)
            && (vaultKeyName?.isEmpty != false)
    }
}

struct SyncTombstone: Codable, Equatable, Sendable {
    let id: String
    let kind: String
    let deletedAt: UInt64

    var key: String { "\(kind.lowercased()):\(id)" }

    init(id: String, kind: String, deletedAt: UInt64) {
        self.id = id
        self.kind = kind
        self.deletedAt = deletedAt > 10_000_000_000 ? (deletedAt / 1000) : deletedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, deletedAt
        case entityID, entityType
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = (try? c.decode(String.self, forKey: .id))
            ?? (try? c.decode(String.self, forKey: .entityID)) ?? ""
        let decodedKind = (try? c.decode(String.self, forKey: .kind))
            ?? (try? c.decode(String.self, forKey: .entityType)) ?? "profile"
        let rawTS = (try? c.decode(UInt64.self, forKey: .deletedAt)) ?? 0
        self.init(id: decodedID, kind: decodedKind, deletedAt: rawTS)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(deletedAt, forKey: .deletedAt)
    }
}

/// Persists protocol-agnostic connection metadata (`pinned`, `tags`, `recentConnections`,
/// SSH pre-hop proxy/agent options, and LWW `updatedAt` + 90-day `tombstones`) in JSON
/// alongside `EnvironmentAssignments` without altering existing SQLite tables.
@MainActor
final class ConnectionMetadataStore: ObservableObject {
    static let shared = ConnectionMetadataStore()
    static let tombstoneRetentionSecs: UInt64 = 90 * 24 * 60 * 60

    struct StoragePayload: Codable, Sendable {
        var version: Int = 2
        var pinnedIDs: [String] = []
        var tagsByConnection: [String: [String]] = [:]
        var recentConnections: [RecentConnectionRecord] = []
        var sshPreHopByConnection: [String: SSHPreHopOptions] = [:]
        var entityUpdatedAt: [String: UInt64] = [:]
        var tombstones: [SyncTombstone] = []
    }

    @Published private(set) var pinnedIDs: Set<UUID> = []
    @Published private(set) var tagsByConnection: [UUID: [String]] = [:]
    @Published private(set) var allTags: [String] = []
    @Published private(set) var recentConnections: [RecentConnectionRecord] = []
    @Published private(set) var sshPreHopByConnection: [UUID: SSHPreHopOptions] = [:]
    @Published private(set) var entityUpdatedAt: [String: UInt64] = [:]
    @Published private(set) var tombstones: [SyncTombstone] = []

    var onMutationForAutoSync: (@MainActor () -> Void)?
    private let fileURL: URL?
    private let diskWriter = MetadataDiskWriter()

    private actor MetadataDiskWriter {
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
    private var persistGeneration: UInt64 = 0

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.fastshell.workbench", isDirectory: true)
            .appendingPathComponent("ConnectionMetadata-v1.json")
        load()
    }

    static func nowEpochMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    static func nowEpochSecs() -> UInt64 {
        UInt64(Date().timeIntervalSince1970)
    }

    // MARK: - Pinning & Tags

    func isPinned(_ id: UUID) -> Bool {
        pinnedIDs.contains(id)
    }

    func setPinned(_ pinned: Bool, for id: UUID, notifySync: Bool = true) {
        if pinned {
            pinnedIDs.insert(id)
        } else {
            pinnedIDs.remove(id)
        }
        noteEntityUpdated(kind: "profile", id: id.uuidString, notifySync: notifySync)
        persist(notifySync: notifySync)
    }

    func togglePinned(_ id: UUID) {
        setPinned(!isPinned(id), for: id)
    }

    func tags(for id: UUID) -> [String] {
        tagsByConnection[id] ?? []
    }

    private func refreshAllTags() {
        let sorted = Array(Set(tagsByConnection.values.flatMap { $0 })).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        if sorted != allTags {
            allTags = sorted
        }
    }

    nonisolated static func normalizeTags(_ raw: [String]) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for item in raw {
            var trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            while trimmed.hasPrefix("#") { trimmed.removeFirst() }
            trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 32 else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                out.append(trimmed)
            }
            if out.count >= 12 { break }
        }
        return out
    }

    nonisolated static func parseTagsInput(_ text: String) -> [String] {
        let parts = text.components(separatedBy: CharacterSet(charactersIn: ",，;； \t\n"))
        return normalizeTags(parts)
    }

    func setTags(_ rawTags: [String], for id: UUID, notifySync: Bool = true) {
        let cleaned = Self.normalizeTags(rawTags)
        if cleaned.isEmpty {
            tagsByConnection.removeValue(forKey: id)
        } else {
            tagsByConnection[id] = cleaned
        }
        refreshAllTags()
        noteEntityUpdated(kind: "profile", id: id.uuidString, notifySync: false)
        persist(notifySync: notifySync)
    }

    func addTag(_ rawTag: String, to ids: Set<UUID>) {
        let parsed = Self.parseTagsInput(rawTag)
        guard !parsed.isEmpty, !ids.isEmpty else { return }
        for id in ids {
            let merged = Self.normalizeTags((tagsByConnection[id] ?? []) + parsed)
            tagsByConnection[id] = merged.isEmpty ? nil : merged
            noteEntityUpdated(kind: "profile", id: id.uuidString, notifySync: false)
        }
        refreshAllTags()
        persist(notifySync: true)
    }

    // MARK: - SSH Pre-Hop Proxy & Agent Forwarding Options

    func sshPreHopOptions(for id: UUID) -> SSHPreHopOptions {
        sshPreHopByConnection[id] ?? SSHPreHopOptions()
    }

    func setSSHPreHopOptions(_ options: SSHPreHopOptions, for id: UUID, notifySync: Bool = true) {
        if options.isEmpty {
            sshPreHopByConnection.removeValue(forKey: id)
        } else {
            sshPreHopByConnection[id] = options
        }
        noteEntityUpdated(kind: "profile", id: id.uuidString, notifySync: false)
        persist(notifySync: notifySync)
    }

    // MARK: - Recent Connections (Top 5 Across All Protocols)

    func recordRecent(kind: RecentConnectionRecord.ProtocolKind, profileID: UUID, title: String, subtitle: String) {
        let now = Self.nowEpochMs()
        recentConnections.removeAll { $0.kind == kind && $0.profileID == profileID }
        recentConnections.insert(
            RecentConnectionRecord(kind: kind, profileID: profileID, title: title, subtitle: subtitle, lastOpenedAt: now),
            at: 0
        )
        if recentConnections.count > 16 {
            recentConnections.removeLast(recentConnections.count - 16)
        }
        persist(notifySync: false)
    }

    // MARK: - LWW Timestamps (Unix Seconds matching Windows `FsBackupPayload`), Tombstones & UUID Remapping

    func updatedAt(kind: String, id: String) -> UInt64 {
        entityUpdatedAt["\(kind.lowercased()):\(id)"] ?? 0
    }

    func noteEntityUpdated(kind: String, id: String, at timestamp: UInt64? = nil, notifySync: Bool = true) {
        let raw = timestamp ?? Self.nowEpochSecs()
        let ts = raw > 10_000_000_000 ? (raw / 1000) : raw
        let key = "\(kind.lowercased()):\(id)"
        entityUpdatedAt[key] = max(entityUpdatedAt[key] ?? 0, ts)
        tombstones.removeAll { $0.kind.caseInsensitiveCompare(kind) == .orderedSame && $0.id == id && $0.deletedAt <= ts }
        persist(notifySync: notifySync)
    }

    func recordTombstone(kind: String, id: String, at timestamp: UInt64? = nil, notifySync: Bool = true) {
        let raw = timestamp ?? Self.nowEpochSecs()
        let ts = raw > 10_000_000_000 ? (raw / 1000) : raw
        tombstones.removeAll { $0.kind.caseInsensitiveCompare(kind) == .orderedSame && $0.id == id }
        tombstones.append(SyncTombstone(id: id, kind: kind, deletedAt: ts))
        if let uuid = UUID(uuidString: id) {
            pinnedIDs.remove(uuid)
            if tagsByConnection.removeValue(forKey: uuid) != nil {
                refreshAllTags()
            }
            sshPreHopByConnection.removeValue(forKey: uuid)
            recentConnections.removeAll { $0.profileID == uuid }
        }
        pruneExpiredTombstones()
        persist(notifySync: notifySync)
    }

    func isTombstoned(kinds: [String], id: String, entityUpdatedAt ts: UInt64 = 0) -> Bool {
        let deleted = tombstones
            .filter { t in t.id == id && kinds.contains(where: { $0.caseInsensitiveCompare(t.kind) == .orderedSame }) }
            .map(\.deletedAt)
            .max() ?? 0
        return deleted > 0 && deleted >= ts
    }

    func mergeTombstones(_ incoming: [SyncTombstone]) -> [SyncTombstone] {
        var byKey: [String: SyncTombstone] = [:]
        let now = Self.nowEpochSecs()
        let cutoff = now > Self.tombstoneRetentionSecs ? (now - Self.tombstoneRetentionSecs) : 0
        for item in (tombstones + incoming) where item.deletedAt >= cutoff && !item.id.isEmpty {
            if let existing = byKey[item.key], existing.deletedAt >= item.deletedAt { continue }
            byKey[item.key] = item
        }
        let merged = byKey.values.sorted { $0.deletedAt > $1.deletedAt }
        tombstones = merged
        persist(notifySync: false)
        return merged
    }

    func copyMetadata(from oldID: UUID, to newID: UUID, notifySync: Bool = false) {
        guard oldID != newID else { return }
        if pinnedIDs.contains(oldID) { pinnedIDs.insert(newID) }
        if let tags = tagsByConnection[oldID] {
            tagsByConnection[newID] = tags
            refreshAllTags()
        }
        if let preHop = sshPreHopByConnection[oldID] { sshPreHopByConnection[newID] = preHop }
        persist(notifySync: notifySync)
    }

    private func pruneExpiredTombstones() {
        let now = Self.nowEpochSecs()
        let cutoff = now > Self.tombstoneRetentionSecs ? (now - Self.tombstoneRetentionSecs) : 0
        tombstones.removeAll { $0.deletedAt < cutoff }
    }

    private func makePayload() -> StoragePayload {
        StoragePayload(
            version: 2,
            pinnedIDs: pinnedIDs.map(\.uuidString).sorted(),
            tagsByConnection: Dictionary(uniqueKeysWithValues: tagsByConnection.map { ($0.key.uuidString, $0.value) }),
            recentConnections: recentConnections,
            sshPreHopByConnection: Dictionary(uniqueKeysWithValues: sshPreHopByConnection.map { ($0.key.uuidString, $0.value) }),
            entityUpdatedAt: entityUpdatedAt,
            tombstones: tombstones
        )
    }

    private func load() {
        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL), data.count <= 4_194_304,
              let decoded = try? JSONDecoder().decode(StoragePayload.self, from: data) else { return }
        pinnedIDs = Set(decoded.pinnedIDs.compactMap(UUID.init(uuidString:)))
        tagsByConnection = Dictionary(uniqueKeysWithValues: decoded.tagsByConnection.compactMap { k, v in
            UUID(uuidString: k).map { ($0, Self.normalizeTags(v)) }
        })
        refreshAllTags()
        recentConnections = decoded.recentConnections
        sshPreHopByConnection = Dictionary(uniqueKeysWithValues: decoded.sshPreHopByConnection.compactMap { k, v in
            UUID(uuidString: k).map { ($0, v) }
        })
        entityUpdatedAt = decoded.entityUpdatedAt
        tombstones = decoded.tombstones
        pruneExpiredTombstones()
    }

    private func persist(notifySync: Bool) {
        if let fileURL {
            persistGeneration &+= 1
            let generation = persistGeneration
            let payload = makePayload()
            let writer = diskWriter
            Task(priority: .utility) {
                await writer.scheduleWrite(payload, to: fileURL, generation: generation)
            }
        }
        if notifySync {
            onMutationForAutoSync?()
        }
    }
}

/// Non-blocking on-demand TCP RTT latency prober for Sidebar 2.0 (`● 12ms`).
@MainActor
final class ConnectionLatencyProber: ObservableObject {
    static let shared = ConnectionLatencyProber()

    enum Reading: Equatable, Sendable {
        case probing
        case rttMs(Int)
        case unreachable
    }

    @Published private(set) var readings: [UUID: Reading] = [:]

    func probe(id: UUID, host: String, port: UInt16) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !trimmedHost.isEmpty, port > 0, readings[id] != .probing else { return }
        readings[id] = .probing
        Task {
            let result = await Self.measureTCPConnectMs(host: trimmedHost, port: port, timeoutMs: 3200)
            readings[id] = result.map { .rttMs(max(1, $0)) } ?? .unreachable
        }
    }

    func probeBatch(_ targets: [(id: UUID, host: String, port: UInt16)]) {
        for item in targets.prefix(24) {
            probe(id: item.id, host: item.host, port: item.port)
        }
    }

    nonisolated static func measureTCPConnectMs(host: String, port: UInt16, timeoutMs: Int32) async -> Int? {
        await Task.detached(priority: .utility) {
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            hints.ai_protocol = IPPROTO_TCP
            var res: UnsafeMutablePointer<addrinfo>?
            let portStr = String(port)
            guard getaddrinfo(host, portStr, &hints, &res) == 0, let first = res else { return nil }
            defer { freeaddrinfo(first) }

            var cursor: UnsafeMutablePointer<addrinfo>? = first
            while let info = cursor {
                defer { cursor = info.pointee.ai_next }
                let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
                guard fd >= 0 else { continue }
                defer { close(fd) }

                let flags = fcntl(fd, F_GETFL, 0)
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

                let start = DispatchTime.now().uptimeNanoseconds
                let rc = Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
                if rc == 0 {
                    let elapsed = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                    return elapsed
                }
                guard errno == EINPROGRESS else { continue }

                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ready = poll(&pfd, 1, timeoutMs)
                guard ready > 0 && (pfd.revents & Int16(POLLOUT)) != 0 else { continue }

                var soError: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0, soError == 0 else { continue }
                let elapsed = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                return elapsed
            }
            return nil
        }.value
    }
}

struct ConnectionLatencyBadgeHost: View {
    let connectionID: UUID
    @ObservedObject private var prober = ConnectionLatencyProber.shared

    var body: some View {
        if let reading = prober.readings[connectionID] {
            ConnectionLatencyBadge(reading: reading)
        }
    }
}

struct ConnectionLatencyBadge: View, Equatable {
    let reading: ConnectionLatencyProber.Reading

    var body: some View {
        switch reading {
        case .probing:
            Text("…")
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(PanelPalette.muted)
        case let .rttMs(ms):
            let color: Color = ms < 80 ? PanelPalette.good : (ms <= 240 ? PanelPalette.warning : PanelPalette.error)
            HStack(spacing: 3) {
                Circle().fill(color).frame(width: 5, height: 5)
                Text(verbatim: "\(ms)ms")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(color)
            }
            .fixedSize()
        case .unreachable:
            HStack(spacing: 3) {
                Circle().fill(PanelPalette.error).frame(width: 5, height: 5)
                Text("超时")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(PanelPalette.error)
            }
            .fixedSize()
        }
    }
}
