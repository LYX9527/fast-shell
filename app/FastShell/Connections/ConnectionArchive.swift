import CryptoKit
import Foundation
import SQLite3
import WorkbenchConnectors

/// Portable metadata only. Never serialize the SQLite database, keys, passwords, or pinned trust records.
struct ConnectionArchive: Sendable, Codable {
    static let maxBytes = 2 * 1024 * 1024
    static let formatName = "FastShell.connections"

    struct Forward: Sendable, Codable {
        let profileID: UUID
        let preset: ForwardPreset
    }

    struct PreviewLine: Identifiable, Sendable {
        let id = UUID()
        let category: String
        let name: String
        let address: String
    }

    private enum CodingKeys: String, CodingKey {
        case format, version, groups, profiles, forwards
        case databases, services, vectorDBs, rdpProfiles, externalProfiles
        case connectionEnvTiers, groupEnvTiers, projectRoles, projectGroups, pinnedIDs, connectionTags
    }

    let format: String
    let version: Int
    var groups: [ConnectionGroup]
    var profiles: [ConnectionProfile]
    var forwards: [Forward]
    var databases: [JDBCProfile]
    var services: [ServiceProfile]
    var vectorDBs: [VectorDBProfile]
    var rdpProfiles: [RDPProfile]
    var externalProfiles: [ExternalConnectionProfile]
    var connectionEnvTiers: [String: EnvironmentTier] = [:]
    var groupEnvTiers: [String: EnvironmentTier] = [:]
    var projectRoles: [String: String] = [:]
    var projectGroups: [String] = []
    var pinnedIDs: [String] = []
    var connectionTags: [String: [String]] = [:]
    var skippedCrossPlatformCount: Int = 0

    init(groups: [ConnectionGroup] = [], profiles: [ConnectionProfile], forwards: [Forward] = [],
         databases: [JDBCProfile] = [], services: [ServiceProfile] = [], vectorDBs: [VectorDBProfile] = [],
         rdpProfiles: [RDPProfile] = [], externalProfiles: [ExternalConnectionProfile] = [],
         connectionEnvTiers: [String: EnvironmentTier] = [:],
         groupEnvTiers: [String: EnvironmentTier] = [:],
         projectRoles: [String: String] = [:],
         projectGroups: [String] = [],
         pinnedIDs: [String] = [],
         connectionTags: [String: [String]] = [:],
         skippedCrossPlatformCount: Int = 0) {
        format = Self.formatName
        let hasExtendedModules = !databases.isEmpty || !services.isEmpty || !vectorDBs.isEmpty
            || !rdpProfiles.isEmpty || !externalProfiles.isEmpty
            || !connectionEnvTiers.isEmpty || !groupEnvTiers.isEmpty || !pinnedIDs.isEmpty || !connectionTags.isEmpty
        version = hasExtendedModules
            || groups.contains { $0.parentID != nil || $0.icon != .folder }
            || profiles.contains { $0.icon == .desktop } ? 2 : 1
        self.groups = groups
        self.profiles = profiles
        self.forwards = forwards
        self.databases = databases
        self.services = services
        self.vectorDBs = vectorDBs
        self.rdpProfiles = rdpProfiles.map { $0.portableCopy() }
        self.externalProfiles = externalProfiles
        self.connectionEnvTiers = connectionEnvTiers
        self.groupEnvTiers = groupEnvTiers
        self.projectRoles = projectRoles
        self.projectGroups = projectGroups
        self.pinnedIDs = pinnedIDs
        self.connectionTags = connectionTags
        self.skippedCrossPlatformCount = skippedCrossPlatformCount
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        format = try container.decode(String.self, forKey: .format)
        version = try container.decode(Int.self, forKey: .version)
        groups = try container.decodeIfPresent([ConnectionGroup].self, forKey: .groups) ?? []
        profiles = try container.decodeIfPresent([ConnectionProfile].self, forKey: .profiles) ?? []
        forwards = try container.decodeIfPresent([Forward].self, forKey: .forwards) ?? []
        databases = try container.decodeIfPresent([JDBCProfile].self, forKey: .databases) ?? []
        services = try container.decodeIfPresent([ServiceProfile].self, forKey: .services) ?? []
        vectorDBs = try container.decodeIfPresent([VectorDBProfile].self, forKey: .vectorDBs) ?? []
        rdpProfiles = (try container.decodeIfPresent([RDPProfile].self, forKey: .rdpProfiles) ?? []).map { $0.portableCopy() }
        externalProfiles = try container.decodeIfPresent([ExternalConnectionProfile].self, forKey: .externalProfiles) ?? []
        connectionEnvTiers = try container.decodeIfPresent([String: EnvironmentTier].self, forKey: .connectionEnvTiers) ?? [:]
        groupEnvTiers = try container.decodeIfPresent([String: EnvironmentTier].self, forKey: .groupEnvTiers) ?? [:]
        projectRoles = try container.decodeIfPresent([String: String].self, forKey: .projectRoles) ?? [:]
        projectGroups = try container.decodeIfPresent([String].self, forKey: .projectGroups) ?? []
        pinnedIDs = try container.decodeIfPresent([String].self, forKey: .pinnedIDs) ?? []
        connectionTags = try container.decodeIfPresent([String: [String]].self, forKey: .connectionTags) ?? [:]
        skippedCrossPlatformCount = 0
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(format, forKey: .format)
        try container.encode(version, forKey: .version)
        try container.encode(groups, forKey: .groups)
        try container.encode(profiles, forKey: .profiles)
        try container.encode(forwards, forKey: .forwards)
        if !databases.isEmpty { try container.encode(databases, forKey: .databases) }
        if !services.isEmpty { try container.encode(services, forKey: .services) }
        if !vectorDBs.isEmpty { try container.encode(vectorDBs, forKey: .vectorDBs) }
        if !rdpProfiles.isEmpty { try container.encode(rdpProfiles.map { $0.portableCopy() }, forKey: .rdpProfiles) }
        if !externalProfiles.isEmpty { try container.encode(externalProfiles, forKey: .externalProfiles) }
        if !connectionEnvTiers.isEmpty { try container.encode(connectionEnvTiers, forKey: .connectionEnvTiers) }
        if !groupEnvTiers.isEmpty { try container.encode(groupEnvTiers, forKey: .groupEnvTiers) }
        if !projectRoles.isEmpty { try container.encode(projectRoles, forKey: .projectRoles) }
        if !projectGroups.isEmpty { try container.encode(projectGroups, forKey: .projectGroups) }
        if !pinnedIDs.isEmpty { try container.encode(pinnedIDs, forKey: .pinnedIDs) }
        if !connectionTags.isEmpty { try container.encode(connectionTags, forKey: .connectionTags) }
    }

    var totalConnectionCount: Int {
        profiles.count + databases.count + services.count + vectorDBs.count + rdpProfiles.count + externalProfiles.count
    }

    var previewLines: [PreviewLine] {
        var lines: [PreviewLine] = []
        lines += profiles.map { PreviewLine(category: "SSH", name: $0.name, address: $0.address) }
        lines += databases.map { PreviewLine(category: $0.engine.title, name: $0.name, address: $0.address) }
        lines += services.map { PreviewLine(category: $0.kind.title, name: $0.name, address: $0.address) }
        lines += vectorDBs.map { PreviewLine(category: $0.engine.title, name: $0.name, address: $0.address) }
        lines += rdpProfiles.map { PreviewLine(category: "RDP", name: $0.name, address: $0.address) }
        lines += externalProfiles.map { PreviewLine(category: $0.kind.title, name: $0.name, address: $0.address) }
        return lines
    }

    @MainActor
    func withAdditionalModules(databases: [JDBCProfile], vectorDBs: [VectorDBProfile]) -> Self {
        let allIDs = Set(
            profiles.map(\.id) + databases.map(\.id) + services.map(\.id)
                + vectorDBs.map(\.id) + rdpProfiles.map(\.id) + externalProfiles.map(\.id)
        )
        let grpIDs = Set(groups.map(\.id))
        let env = EnvironmentContextStore.shared
        let meta = ConnectionMetadataStore.shared

        var cTiers: [String: EnvironmentTier] = [:]
        var pRoles: [String: String] = [:]
        var pins: [String] = []
        var cTags: [String: [String]] = [:]
        for id in allIDs {
            if let t = env.directTier(forConnection: id) { cTiers[id.uuidString] = t }
            if let r = env.projectRole(forConnection: id), !r.isEmpty { pRoles[id.uuidString] = r }
            if meta.isPinned(id) { pins.append(id.uuidString) }
            let tags = meta.tags(for: id)
            if !tags.isEmpty { cTags[id.uuidString] = tags }
        }

        var gTiers: [String: EnvironmentTier] = [:]
        var pGroups: [String] = []
        for gid in grpIDs {
            if let t = env.directTier(forGroup: gid) { gTiers[gid.uuidString] = t }
            if env.isProjectGroup(gid) { pGroups.append(gid.uuidString) }
        }

        return Self(
            groups: groups, profiles: profiles, forwards: forwards,
            databases: databases, services: services, vectorDBs: vectorDBs,
            rdpProfiles: rdpProfiles, externalProfiles: externalProfiles,
            connectionEnvTiers: cTiers,
            groupEnvTiers: gTiers,
            projectRoles: pRoles,
            projectGroups: pGroups.sorted(),
            pinnedIDs: pins.sorted(),
            connectionTags: cTags,
            skippedCrossPlatformCount: skippedCrossPlatformCount
        )
    }

    @MainActor
    func applyRestoredMetadata(groupIDMap: [UUID: UUID], profileIDMap: [UUID: UUID]) {
        let env = EnvironmentContextStore.shared
        let meta = ConnectionMetadataStore.shared

        for (rawGID, tier) in groupEnvTiers {
            guard let oldID = UUID(uuidString: rawGID) else { continue }
            let targetID = groupIDMap[oldID] ?? oldID
            env.setGroupTier(tier, for: targetID)
        }
        for rawGID in projectGroups {
            guard let oldID = UUID(uuidString: rawGID) else { continue }
            let targetID = groupIDMap[oldID] ?? oldID
            env.setProjectGroup(true, for: targetID)
        }
        for (rawPID, tier) in connectionEnvTiers {
            guard let oldID = UUID(uuidString: rawPID) else { continue }
            let targetID = profileIDMap[oldID] ?? oldID
            env.setConnectionTier(tier, for: targetID)
        }
        for (rawPID, role) in projectRoles where !role.isEmpty {
            guard let oldID = UUID(uuidString: rawPID) else { continue }
            let targetID = profileIDMap[oldID] ?? oldID
            env.setProjectRole(role, for: targetID)
        }
        for rawPID in pinnedIDs {
            guard let oldID = UUID(uuidString: rawPID) else { continue }
            let targetID = profileIDMap[oldID] ?? oldID
            meta.setPinned(true, for: targetID, notifySync: false)
        }
        for (rawPID, tags) in connectionTags where !tags.isEmpty {
            guard let oldID = UUID(uuidString: rawPID) else { continue }
            let targetID = profileIDMap[oldID] ?? oldID
            meta.setTags(tags, for: targetID, notifySync: false)
        }
    }

    func checkEnvelope() throws {
        guard format == Self.formatName, (1...2).contains(version) else {
            throw ProfileValidation(message: WorkbenchLocalization.string("不支持此 FastShell 配置文件的格式或版本。"))
        }
        guard groups.count <= 512,
              profiles.count <= 1_024,
              forwards.count <= 4_096,
              databases.count <= 400,
              services.count <= 1_024,
              vectorDBs.count <= 400,
              rdpProfiles.count <= 1_024,
              externalProfiles.count <= 1_024 else {
            throw ProfileValidation(message: WorkbenchLocalization.string("配置文件的分组、连接或转发模板数超过导入上限。"))
        }
    }

    static func decode(_ bytes: Data) throws -> Self {
        guard bytes.count <= maxBytes else { throw ProfileValidation(message: WorkbenchLocalization.string("配置文件超过 2 MiB。")) }
        if let json = try? JSONSerialization.jsonObject(with: bytes) {
            if let rawProfiles = json as? [[String: Any]] {
                let archive = try decodeCrossPlatformObject([
                    "format": formatName,
                    "version": 2,
                    "profiles": rawProfiles,
                ], rawBytes: nil)
                try archive.checkEnvelope()
                return archive
            }
            if let object = json as? [String: Any], isCrossPlatformEnvelope(object) {
                let archive = try decodeCrossPlatformObject(object, rawBytes: bytes)
                try archive.checkEnvelope()
                return archive
            }
        }
        let archive: Self
        do { archive = try JSONDecoder().decode(Self.self, from: bytes) }
        catch { throw ProfileValidation(message: WorkbenchLocalization.string("无法读取 FastShell 配置文件。请检查文件格式。")) }
        try archive.checkEnvelope()
        return archive
    }

    func encodeFile() throws -> Data {
        try checkEnvelope()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= Self.maxBytes else { throw ProfileValidation(message: WorkbenchLocalization.string("导出文件超过 2 MiB。")) }
        return data
    }

    // MARK: - Windows FastShell.connections v2 Cross-Platform Compatibility

    private static func isCrossPlatformEnvelope(_ object: [String: Any]) -> Bool {
        if let profiles = object["profiles"] as? [[String: Any]],
           profiles.contains(where: {
               $0["kind"] != nil || $0["authMode"] != nil || $0["tlsMode"] != nil
                   || $0["groupId"] != nil || $0["sshTunnelProfileId"] != nil || $0["options"] != nil
           }) {
            return true
        }
        if let groups = object["groups"] as? [[String: Any]],
           groups.contains(where: {
               $0["parentId"] != nil || (($0["id"] as? String).flatMap(UUID.init(uuidString:)) == nil && $0["id"] != nil)
           }) {
            return true
        }
        return false
    }

    private static func deterministicUUID(for raw: String) -> UUID {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let uuid = UUID(uuidString: trimmed) { return uuid }
        let digest = Array(SHA256.hash(data: Data("FastShell.connections.id:\(trimmed)".utf8)))
        let bytes: uuid_t = (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5],
            (digest[6] & 0x0f) | 0x40,
            digest[7],
            (digest[8] & 0x3f) | 0x80,
            digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]
        )
        return UUID(uuid: bytes)
    }

    private static func parseIcon(_ raw: String?, fallback: ServerIconPreset) -> ServerIconPreset {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return fallback }
        if let direct = ServerIconPreset(rawValue: text) { return direct }
        switch text {
        case "radioTower": return .radioTower
        case "satelliteDish": return .satelliteDish
        case "hardDrive": return .hardDrive
        case "shieldCheck": return .shieldCheck
        case "keyRound": return .keyRound
        case "lockKeyhole": return .lockKeyhole
        case "squareCode": return .squareCode
        case "monitor": return .desktop
        default: return ServerIconPreset(rawValue: text.lowercased()) ?? fallback
        }
    }

    private static func string(_ dict: [String: Any], _ key: String) -> String {
        (dict[key] as? String) ?? ""
    }

    private static func uint16Value(_ any: Any?) -> UInt16? {
        if let num = any as? NSNumber { return UInt16(exactly: num.int64Value) }
        if let str = any as? String { return UInt16(str.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private static func decodeCrossPlatformObject(_ root: [String: Any], rawBytes: Data?) throws -> Self {
        let format = (root["format"] as? String) ?? formatName
        let version = (root["version"] as? NSNumber)?.intValue ?? 2
        guard format == formatName, (1...2).contains(version) else {
            throw ProfileValidation(message: WorkbenchLocalization.string("不支持此 FastShell 配置文件的格式或版本。"))
        }

        // 1. Groups (supporting both Windows `parentId`/string IDs and macOS `parentID`/UUIDs + `envTier` & `isProjectGroup`)
        var rawGroupEntries: [(id: UUID, name: String, rawParent: UUID?, icon: ConnectionGroup.Icon)] = []
        var parsedGroupTiers: [String: EnvironmentTier] = [:]
        var parsedProjectGroups: [String] = []
        var seenGroupIDs: Set<UUID> = []
        if let groupList = root["groups"] as? [[String: Any]] {
            for item in groupList {
                let rawID = string(item, "id").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawID.isEmpty else { continue }
                guard let validName = try? ConnectionGroup.validatedName(string(item, "name")) else { continue }
                let id = deterministicUUID(for: rawID)
                guard seenGroupIDs.insert(id).inserted else { continue }
                let parentRaw = (item["parentId"] as? String) ?? (item["parentID"] as? String)
                let parentTrimmed = parentRaw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let parentUUID = parentTrimmed.isEmpty ? nil : deterministicUUID(for: parentTrimmed)
                let icon = ConnectionGroup.Icon(rawValue: string(item, "icon")) ?? .folder
                rawGroupEntries.append((id, validName, parentUUID == id ? nil : parentUUID, icon))
                let rawEnv = string(item, "envTier").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if let tier = EnvironmentTier(rawValue: rawEnv) {
                    parsedGroupTiers[id.uuidString] = tier
                }
                if (item["isProjectGroup"] as? Bool) == true {
                    parsedProjectGroups.append(id.uuidString)
                }
            }
        }
        // Break missing parents, cycles, or duplicate sibling names cleanly.
        let validGroupIDSet = Set(rawGroupEntries.map(\.id))
        var groups: [ConnectionGroup] = []
        var siblingNames: [UUID?: Set<String>] = [:]
        var topLevelGroupByName: [String: UUID] = [:]
        for item in rawGroupEntries {
            let candidateParent = item.rawParent.flatMap { validGroupIDSet.contains($0) ? $0 : nil }
            var uniqueName = item.name
            if siblingNames[candidateParent, default: []].contains(uniqueName) {
                var suffix = 2
                while siblingNames[candidateParent, default: []].contains("\(item.name) (\(suffix))") { suffix += 1 }
                uniqueName = (try? ConnectionGroup.validatedName("\(item.name) (\(suffix))")) ?? item.name
            }
            guard siblingNames[candidateParent, default: []].insert(uniqueName).inserted else { continue }
            let group = ConnectionGroup(id: item.id, name: uniqueName, parentID: candidateParent, icon: item.icon)
            groups.append(group)
            if candidateParent == nil { topLevelGroupByName[uniqueName] = group.id }
        }
        // Validate group tree lineage depth; flatten any node exceeding maxDepth or forming a cycle.
        let checkTree = ConnectionGroupTree(groups)
        groups = groups.map { group in
            guard checkTree.lineage(group.id) != nil else {
                var fallbackName = group.name
                var suffix = 2
                while siblingNames[nil, default: []].contains(fallbackName) {
                    fallbackName = "\(group.name) (\(suffix))"
                    suffix += 1
                }
                siblingNames[nil, default: []].insert(fallbackName)
                topLevelGroupByName[fallbackName] = group.id
                return ConnectionGroup(id: group.id, name: fallbackName, parentID: nil, icon: group.icon)
            }
            return group
        }
        var knownGroupIDs = Set(groups.map(\.id))

        func resolveGroupID(for item: [String: Any]) -> UUID? {
            let rawGroupID = ((item["groupId"] as? String) ?? (item["groupID"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawGroupID.isEmpty {
                let mapped = deterministicUUID(for: rawGroupID)
                if knownGroupIDs.contains(mapped) { return mapped }
            }
            let legacyGroupName = string(item, "group").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !legacyGroupName.isEmpty,
                  let validName = try? ConnectionGroup.validatedName(legacyGroupName) else { return nil }
            if let existing = topLevelGroupByName[validName] { return existing }
            let newID = deterministicUUID(for: "synthesized-group:\(validName)")
            var chosenID = newID
            while knownGroupIDs.contains(chosenID) { chosenID = UUID() }
            groups.append(ConnectionGroup(id: chosenID, name: validName, parentID: nil, icon: .folder))
            knownGroupIDs.insert(chosenID)
            siblingNames[nil, default: []].insert(validName)
            topLevelGroupByName[validName] = chosenID
            return chosenID
        }

        // 2. Decode any native macOS extra module arrays if present in a hybrid archive.
        var sshProfiles: [ConnectionProfile] = []
        var databases: [JDBCProfile] = []
        var services: [ServiceProfile] = []
        var vectorDBs: [VectorDBProfile] = []
        var rdpProfiles: [RDPProfile] = []
        var externalProfiles: [ExternalConnectionProfile] = []
        var forwards: [Forward] = []
        var skippedCrossPlatform = 0

        let decoder = JSONDecoder()
        func decodeExtra<T: Decodable>(_ key: String, as type: [T].Type) -> [T] {
            guard let array = root[key], JSONSerialization.isValidJSONObject(array),
                  let bytes = try? JSONSerialization.data(withJSONObject: array),
                  let decoded = try? decoder.decode(type, from: bytes) else { return [] }
            return decoded
        }
        databases += decodeExtra("databases", as: [JDBCProfile].self)
        services += decodeExtra("services", as: [ServiceProfile].self)
        vectorDBs += decodeExtra("vectorDBs", as: [VectorDBProfile].self)
        rdpProfiles += decodeExtra("rdpProfiles", as: [RDPProfile].self).map { $0.portableCopy() }
        externalProfiles += decodeExtra("externalProfiles", as: [ExternalConnectionProfile].self)

        // 3. Convert `profiles` array (Windows unified `ConnectionProfile` items + native macOS SSH items).
        var usedSSHIDs: Set<UUID> = []
        struct SynthesizedHopKey: Hashable {
            let host: String
            let port: UInt16
            let user: String
            let auth: ConnectionProfile.Authentication
            let jumpID: UUID?
        }
        var synthesizedHops: [SynthesizedHopKey: UUID] = [:]

        func mapSSHAuth(_ raw: String) -> ConnectionProfile.Authentication {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "privatekey", "key": return .key
            case "agent": return .agent
            case "keyboardinteractive", "interactive": return .interactive
            default: return .password
            }
        }

        var parsedConnTiers: [String: EnvironmentTier] = [:]
        var parsedProjectRoles: [String: String] = [:]
        var parsedPins: [String] = []
        var parsedTags: [String: [String]] = [:]

        func captureCrossPlatformMeta(_ item: [String: Any], resolvedID: UUID) {
            let key = resolvedID.uuidString
            let rawOpts = item["options"] as? [String: Any]
            let rawTier = ((rawOpts?["envTier"] as? String) ?? (item["envTier"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if let tier = EnvironmentTier(rawValue: rawTier) {
                parsedConnTiers[key] = tier
            }
            let rawRole = ((rawOpts?["projectRole"] as? String) ?? (item["projectRole"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawRole.isEmpty {
                parsedProjectRoles[key] = rawRole
            }
            if (item["pinned"] as? Bool) == true || (rawOpts?["pinned"] as? String) == "true" {
                parsedPins.append(key)
            }
            if let arr = item["tags"] as? [String], !arr.isEmpty {
                parsedTags[key] = ConnectionMetadataStore.normalizeTags(arr)
            } else if let csv = rawOpts?["tags"] as? String, !csv.isEmpty {
                let tags = ConnectionMetadataStore.parseTagsInput(csv)
                if !tags.isEmpty { parsedTags[key] = tags }
            }
        }

        if let rawProfiles = root["profiles"] as? [[String: Any]] {
            // Pass 1: SSH profiles first so `sshTunnelProfileId` references resolve reliably.
            for item in rawProfiles {
                let kind = string(item, "kind").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard kind.isEmpty || kind == "ssh" else { continue }
                if kind.isEmpty, JSONSerialization.isValidJSONObject(item),
                   let data = try? JSONSerialization.data(withJSONObject: item),
                   let nativeSSH = try? decoder.decode(ConnectionProfile.self, from: data) {
                    if usedSSHIDs.insert(nativeSSH.id).inserted {
                        sshProfiles.append(nativeSSH)
                        captureCrossPlatformMeta(item, resolvedID: nativeSSH.id)
                    }
                    continue
                }

                let rawID = string(item, "id").trimmingCharacters(in: .whitespacesAndNewlines)
                var id = rawID.isEmpty ? UUID() : deterministicUUID(for: rawID)
                while usedSSHIDs.contains(id) { id = UUID() }
                let groupID = resolveGroupID(for: item)
                let name = string(item, "name").trimmingCharacters(in: .whitespacesAndNewlines)
                let host = string(item, "host").trimmingCharacters(in: .whitespacesAndNewlines)
                let port = uint16Value(item["port"]).flatMap { $0 > 0 ? $0 : nil } ?? 22
                let rawUser = string(item, "user").trimmingCharacters(in: .whitespacesAndNewlines)
                let user = rawUser.isEmpty ? "root" : rawUser
                let auth = mapSSHAuth(string(item, "authMode").isEmpty ? string(item, "authentication") : string(item, "authMode"))
                let icon = parseIcon(item["icon"] as? String, fallback: .terminal)

                var jumpID: UUID? = (item["jumpID"] as? String).flatMap {
                    let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : deterministicUUID(for: trimmed)
                }
                if jumpID == nil, let hops = item["sshHops"] as? [[String: Any]], !hops.isEmpty {
                    var previousHop: UUID?
                    for (hopIndex, hop) in hops.prefix(ProfileStore.maxJumpHosts).enumerated() {
                        let hopHost = string(hop, "host").trimmingCharacters(in: .whitespacesAndNewlines)
                        let hopPort = uint16Value(hop["port"]).flatMap { $0 > 0 ? $0 : nil } ?? 22
                        let hopUserRaw = string(hop, "user").trimmingCharacters(in: .whitespacesAndNewlines)
                        let hopUser = hopUserRaw.isEmpty ? user : hopUserRaw
                        let hopAuth = mapSSHAuth(string(hop, "authType"))
                        let hopKey = SynthesizedHopKey(host: hopHost.lowercased(), port: hopPort,
                                                       user: hopUser, auth: hopAuth, jumpID: previousHop)
                        if let existingHopID = synthesizedHops[hopKey] {
                            previousHop = existingHopID
                            continue
                        }
                        var hopDraft = ProfileDraft()
                        hopDraft.name = hops.count == 1
                            ? WorkbenchLocalization.string("\(name.isEmpty ? hopHost : name)（跳板）")
                            : WorkbenchLocalization.string("\(name.isEmpty ? hopHost : name)（跳板 \(hopIndex + 1)）")
                        hopDraft.host = hopHost
                        hopDraft.port = String(hopPort)
                        hopDraft.user = hopUser
                        hopDraft.authentication = hopAuth
                        hopDraft.jumpID = previousHop
                        hopDraft.groupID = groupID
                        hopDraft.icon = .bastion
                        if let validHop = try? hopDraft.validated() {
                            usedSSHIDs.insert(validHop.id)
                            sshProfiles.append(validHop)
                            synthesizedHops[hopKey] = validHop.id
                            previousHop = validHop.id
                        }
                    }
                    jumpID = previousHop
                }

                var draft = ProfileDraft()
                draft.name = name.isEmpty ? host : name
                draft.host = host
                draft.port = String(port)
                draft.user = user
                draft.authentication = auth
                draft.jumpID = jumpID
                draft.groupID = groupID
                draft.icon = icon
                if let valid = try? draft.validated() {
                    let built = ConnectionProfile(id: id, name: valid.name, host: valid.host, port: valid.port,
                                                  user: valid.user, authentication: valid.authentication,
                                                  jumpID: valid.jumpID, groupID: valid.groupID, icon: valid.icon)
                    usedSSHIDs.insert(id)
                    sshProfiles.append(built)
                    captureCrossPlatformMeta(item, resolvedID: id)
                } else {
                    skippedCrossPlatform += 1
                }
            }

            let knownSSHIDs = Set(sshProfiles.map(\.id))
            var usedOtherIDs: Set<UUID> = []
            func nextUniqueID(_ raw: String) -> UUID {
                var candidate = raw.isEmpty ? UUID() : deterministicUUID(for: raw)
                while usedOtherIDs.contains(candidate) { candidate = UUID() }
                usedOtherIDs.insert(candidate)
                return candidate
            }

            // Pass 2: Non-SSH profiles (`database`, `redis`, `kafka`, `mqtt`, `vectordb`, `rdp`, `vnc`, `telnet`, `serial`, `mosh`).
            for item in rawProfiles {
                let kind = string(item, "kind").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !kind.isEmpty && kind != "ssh" else { continue }
                if kind == "localterminal" || kind == "api" { continue }

                let id = nextUniqueID(string(item, "id"))
                captureCrossPlatformMeta(item, resolvedID: id)
                let groupID = resolveGroupID(for: item)
                let rawName = string(item, "name").trimmingCharacters(in: .whitespacesAndNewlines)
                let host = string(item, "host").trimmingCharacters(in: .whitespacesAndNewlines)
                let rawPort = uint16Value(item["port"]) ?? 0
                let user = string(item, "user").trimmingCharacters(in: .whitespacesAndNewlines)
                let database = string(item, "database").trimmingCharacters(in: .whitespacesAndNewlines)
                let filePath = string(item, "filePath").trimmingCharacters(in: .whitespacesAndNewlines)
                let tlsMode = string(item, "tlsMode").trimmingCharacters(in: .whitespacesAndNewlines)
                let caPem = string(item, "caPem").trimmingCharacters(in: .whitespacesAndNewlines)
                let authMode = string(item, "authMode").trimmingCharacters(in: .whitespacesAndNewlines)
                let tunnelRaw = string(item, "sshTunnelProfileId").trimmingCharacters(in: .whitespacesAndNewlines)
                let tunnelID: UUID? = {
                    guard !tunnelRaw.isEmpty else { return nil }
                    let mapped = deterministicUUID(for: tunnelRaw)
                    return knownSSHIDs.contains(mapped) ? mapped : nil
                }()
                var options: [String: String] = [:]
                if let rawOpts = item["options"] as? [String: Any] {
                    for (k, v) in rawOpts {
                        if let s = v as? String { options[k] = s }
                        else if let n = v as? NSNumber { options[k] = n.stringValue }
                    }
                }

                switch kind {
                case "database":
                    let engineRaw = string(item, "engine").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let engine: JDBCEngine? = switch engineRaw {
                    case "postgres", "postgresql", "pgsql": .postgres
                    case "mysql": .mysql
                    case "mariadb": .mariadb
                    case "sqlite", "sqlite3": .sqlite
                    case "sqlserver", "mssql", "sql_server": .sqlServer
                    case "oracle", "ora": .oracle
                    case "clickhouse": .clickHouse
                    case "dm", "dameng": .dm
                    case "kingbase", "kingbasees": .kingbase
                    default: nil
                    }
                    guard let engine else { skippedCrossPlatform += 1; continue }
                    let icon = parseIcon(item["icon"] as? String, fallback: .database)
                    if engine == .sqlite {
                        let sqlitePath = !filePath.isEmpty ? filePath : database
                        guard sqlitePath.hasPrefix("/") else { skippedCrossPlatform += 1; continue }
                        let writable = options["readWrite"] == "true"
                        let title = rawName.isEmpty ? URL(fileURLWithPath: sqlitePath).lastPathComponent : rawName
                        if let valid = try? JDBCProfile.validate(
                            id: id, name: title, engine: .sqlite, host: "", port: "0", database: sqlitePath,
                            user: "", tls: .verify, groupID: groupID, trustedCA: nil, icon: icon,
                            sshProfileID: nil, sqliteWritable: writable
                        ) {
                            databases.append(valid)
                        } else {
                            skippedCrossPlatform += 1
                        }
                    } else {
                        let requestedTLS: JDBCTLS = switch tlsMode.lowercased() {
                        case "verify": .verify
                        case "encryptonly": .encryptOnly
                        case "plain", "local": .local
                        default: .automatic
                        }
                        let tls = engine.connectionTLSModes.contains(requestedTLS) ? requestedTLS : engine.defaultTLS
                        let portNum = rawPort > 0 ? rawPort : (engine.defaultPort(for: tls) ?? 3306)
                        var catalog = database
                        if engine.requiresCatalogOnConnect && catalog.isEmpty {
                            catalog = engine == .clickHouse ? "default" : "ORCL"
                        }
                        let dbUser = user.isEmpty ? (engine == .clickHouse ? "default" : "root") : user
                        let trustedCA: Data? = (tls == .verify && engine.acceptsCustomCA && !caPem.isEmpty)
                            ? (try? JDBCCertificate.read(Data(caPem.utf8))) : nil
                        let title = rawName.isEmpty ? "\(engine.title) (\(host))" : rawName
                        if let valid = try? JDBCProfile.validate(
                            id: id, name: title, engine: engine, host: host, port: String(portNum),
                            database: catalog, user: dbUser, tls: tls, groupID: groupID,
                            trustedCA: trustedCA, icon: icon, sshProfileID: tunnelID
                        ) {
                            databases.append(valid)
                        } else {
                            skippedCrossPlatform += 1
                        }
                    }

                case "redis", "kafka", "mqtt":
                    let serviceKind: ServiceKind = kind == "redis" ? .redis : (kind == "kafka" ? .kafka : .mqtt)
                    var service = ServiceProfile(kind: serviceKind, groupID: groupID)
                    service.id = id
                    service.name = rawName.isEmpty ? "\(serviceKind.title) (\(host))" : rawName
                    service.host = host
                    service.user = user
                    service.icon = parseIcon(item["icon"] as? String, fallback: serviceKind.icon)

                    let optTransport = options["transport"]?.lowercased() ?? ""
                    let fallbackTransport: ServiceTransport = (tlsMode == "verify" || tlsMode == "encryptOnly") ? .tls : .tcp
                    let parsedTransport = ServiceTransport(rawValue: optTransport) ?? fallbackTransport
                    service.transport = serviceKind.transports.contains(parsedTransport) ? parsedTransport : .tcp
                    service.port = rawPort > 0 ? rawPort : serviceKind.defaultPort(service.transport)
                    if let wsPath = options["wsPath"], !wsPath.isEmpty { service.webSocketPath = wsPath }

                    if serviceKind == .mqtt {
                        switch options["mqttVersion"]?.lowercased() {
                        case "3.1", "v31": service.mqttVersion = .v31
                        case "3.1.1", "v311": service.mqttVersion = .v311
                        default: service.mqttVersion = .v5
                        }
                        if let clientID = options["mqttClientId"]?.trimmingCharacters(in: .whitespacesAndNewlines), !clientID.isEmpty {
                            if service.mqttVersion == .v31 {
                                let filtered = String(clientID.unicodeScalars.filter {
                                    (48...57).contains($0.value) || (65...90).contains($0.value) || (97...122).contains($0.value)
                                }.prefix(23))
                                if !filtered.isEmpty { service.mqttClientID = filtered }
                            } else {
                                service.mqttClientID = clientID
                            }
                        }
                        service.mqttCleanStart = service.mqttVersion == .v31 ? true : (options["mqttCleanStart"] != "false")
                        if let keepAlive = options["mqttKeepAlive"].flatMap(UInt16.init), (5...600).contains(keepAlive) {
                            service.mqttKeepAlive = keepAlive
                        }
                        if service.mqttVersion == .v5, let expiry = options["mqttExpiry"].flatMap(UInt32.init) {
                            service.mqttSessionExpiry = expiry
                        }
                        if options["mqttUseWill"] == "true",
                           let topic = options["mqttWillTopic"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !topic.isEmpty, !topic.contains("#"), !topic.contains("+") {
                            let payload = Data((options["mqttWillPayload"] ?? "").utf8)
                            let qos = min(2, options["mqttWillQos"].flatMap(UInt8.init) ?? 0)
                            let retain = options["mqttWillRetain"] == "true"
                            if payload.count <= 32 * 1024 {
                                service.mqttWill = MQTTWill(topic: topic, payload: payload, qos: qos, retain: retain)
                            }
                        }
                    } else if serviceKind == .kafka {
                        var kafkaOpts = KafkaOptions()
                        switch (options["kafkaSecurity"] ?? "").lowercased() {
                        case "tls", "ssl": kafkaOpts.security = .tls
                        case "sasl_plaintext", "saslplaintext": kafkaOpts.security = .saslPlaintext
                        case "sasl_ssl", "sasltls": kafkaOpts.security = .saslTLS
                        default: kafkaOpts.security = .plaintext
                        }
                        switch (options["kafkaMechanism"] ?? "").uppercased() {
                        case "PLAIN": kafkaOpts.mechanism = .plain
                        case "SCRAM-SHA-512": kafkaOpts.mechanism = .scram512
                        default: kafkaOpts.mechanism = .scram256
                        }
                        if kafkaOpts.security.sasl && service.user.trimmingCharacters(in: .whitespaces).isEmpty {
                            service.user = "kafka"
                        }
                        if let rawExtra = options["kafkaAdditionalBootstrap"], !rawExtra.isEmpty {
                            kafkaOpts.additionalBootstrap = rawExtra
                                .split(separator: ",")
                                .compactMap { KafkaOptions.normalizedBootstrap(String($0)) }
                        }
                        if let registry = options["kafkaSchemaRegistry"], !registry.isEmpty,
                           let validRegistry = KafkaOptions.registryURL(registry) {
                            kafkaOpts.schemaRegistry = validRegistry
                        }
                        service.transport = kafkaOpts.security.encrypted ? .tls : .tcp
                        service.kafka = kafkaOpts
                    }
                    if service.transport.encrypted, !caPem.isEmpty {
                        service.caPEM = try? RDPPrivateCA.validatePEM(caPem)
                    }
                    if let valid = try? service.validated() {
                        services.append(valid)
                    } else {
                        skippedCrossPlatform += 1
                    }

                case "vectordb":
                    let engineRaw = string(item, "engine").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let engine: VectorDBEngine? = switch engineRaw {
                    case "milvus": .milvus
                    case "qdrant": .qdrant
                    case "weaviate": .weaviate
                    case "pgvector": .pgvector
                    case "elasticsearch", "es": .elasticsearch
                    case "chroma", "chromadb": .chroma
                    case "pinecone": .pinecone
                    default: nil
                    }
                    guard let engine else { skippedCrossPlatform += 1; continue }
                    let scheme: VectorDBProfile.Scheme
                    if let explicit = options["vdbScheme"].flatMap(VectorDBProfile.Scheme.init(rawValue:)) {
                        scheme = explicit
                    } else {
                        switch tlsMode.lowercased() {
                        case "verify": scheme = .https
                        case "encryptonly": scheme = .httpsInsecure
                        default: scheme = .http
                        }
                    }
                    let portNum = rawPort > 0 ? rawPort : (scheme.isTLS ? engine.defaultTLSPort : engine.defaultPort)
                    let trustedCA: Data? = (scheme == .https && !caPem.isEmpty)
                        ? (try? JDBCCertificate.read(Data(caPem.utf8))) : nil
                    let icon = parseIcon(item["icon"] as? String, fallback: .layers)
                    let title = rawName.isEmpty ? "\(engine.title) (\(host))" : rawName
                    if let valid = try? VectorDBProfile.validate(
                        id: id, name: title, engine: engine, scheme: scheme, host: host,
                        port: String(portNum), database: database, username: user,
                        groupID: groupID, trustedCA: trustedCA, icon: icon, sshProfileID: tunnelID
                    ) {
                        vectorDBs.append(valid)
                    } else {
                        skippedCrossPlatform += 1
                    }

                case "rdp":
                    let portNum = rawPort > 0 ? rawPort : RDPProfile.defaultPort
                    let rdpUser = user.isEmpty ? "Administrator" : user
                    let domain = options["domain"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let validCA = caPem.isEmpty ? nil : (try? RDPPrivateCA.validatePEM(caPem))
                    let icon = parseIcon(item["icon"] as? String, fallback: .desktop)
                    let title = rawName.isEmpty ? "RDP (\(host))" : rawName
                    let candidate = RDPProfile(
                        id: id, name: title, host: host, port: portNum, user: rdpUser,
                        domain: domain, groupID: groupID, caPEM: validCA,
                        trustMode: validCA == nil ? .fingerprint : .strictCA,
                        fingerprint: nil, icon: icon
                    )
                    if let valid = try? candidate.validated() {
                        rdpProfiles.append(valid)
                    } else {
                        skippedCrossPlatform += 1
                    }

                case "vnc", "telnet", "mosh", "serial":
                    let extKind: ExternalConnectionKind = switch kind {
                    case "vnc": .vnc
                    case "telnet": .telnet
                    case "mosh": .mosh
                    default: .serial
                    }
                    if extKind == .serial {
                        let devicePath = !filePath.isEmpty ? filePath : host
                        guard devicePath.hasPrefix("/dev/cu.") else { skippedCrossPlatform += 1; continue }
                        let parsedBaud = options["baud"].flatMap(UInt32.init) ?? 115200
                        let baud = ExternalConnectionProfile.baudRates.contains(parsedBaud) ? parsedBaud : 115200
                        var serialSettings = SerialSettings()
                        if let db = options["dataBits"].flatMap(Int.init).flatMap(SerialSettings.DataBits.init(rawValue:)) {
                            serialSettings.dataBits = db
                        }
                        if let parity = options["parity"].flatMap(SerialSettings.Parity.init(rawValue:)) {
                            serialSettings.parity = parity
                        }
                        if let sb = options["stopBits"].flatMap(Int.init).flatMap(SerialSettings.StopBits.init(rawValue:)) {
                            serialSettings.stopBits = sb
                        }
                        if let fc = options["flowControl"].flatMap(SerialSettings.FlowControl.init(rawValue:)) {
                            serialSettings.flowControl = fc
                        }
                        let candidate = ExternalConnectionProfile(
                            id: id, kind: .serial, name: rawName.isEmpty ? devicePath : rawName,
                            host: "", port: 0, user: "", device: devicePath, baud: baud,
                            groupID: groupID, serialSettings: serialSettings
                        )
                        if let valid = try? candidate.validated() {
                            externalProfiles.append(valid)
                        } else {
                            skippedCrossPlatform += 1
                        }
                    } else {
                        let portNum = rawPort > 0 ? rawPort : extKind.port
                        let extUser = extKind == .vnc ? "" : (extKind == .mosh && user.isEmpty ? "root" : user)
                        let moshAuth: MoshAuthentication? = if extKind == .mosh {
                            switch authMode.lowercased() {
                            case "agent": .agent
                            case "keyboardinteractive", "interactive": .interactive
                            default: nil
                            }
                        } else {
                            nil
                        }
                        let vncTLS: Bool? = extKind == .vnc && options["vncRequiresTLS"] != "false" ? true : nil
                        let candidate = ExternalConnectionProfile(
                            id: id, kind: extKind, name: rawName.isEmpty ? "\(extKind.title) (\(host))" : rawName,
                            host: host, port: portNum, user: extUser, device: "", baud: 0,
                            groupID: groupID, moshAuthentication: moshAuth,
                            moshJumpID: extKind == .mosh ? tunnelID : nil,
                            vncRequiresTLS: vncTLS
                        )
                        if let valid = try? candidate.validated() {
                            externalProfiles.append(valid)
                        } else {
                            skippedCrossPlatform += 1
                        }
                    }

                default:
                    skippedCrossPlatform += 1
                }
            }
        }

        // 4. Forwards (macOS nested `{ profileID, preset }` or Windows flat forward template objects).
        let knownSSHIDs = Set(sshProfiles.map(\.id))
        if let rawForwards = root["forwards"] as? [[String: Any]] {
            for item in rawForwards {
                if JSONSerialization.isValidJSONObject(item),
                   let data = try? JSONSerialization.data(withJSONObject: item),
                   let nativeForward = try? decoder.decode(Forward.self, from: data),
                   knownSSHIDs.contains(nativeForward.profileID) {
                    forwards.append(nativeForward)
                    continue
                }
                let ownerRaw = ((item["profileID"] as? String) ?? (item["profileId"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !ownerRaw.isEmpty else { continue }
                let ownerID = deterministicUUID(for: ownerRaw)
                guard knownSSHIDs.contains(ownerID) else { continue }
                let presetDict = (item["preset"] as? [String: Any]) ?? item
                let rawPresetID = string(presetDict, "id").trimmingCharacters(in: .whitespacesAndNewlines)
                let presetID = rawPresetID.isEmpty ? UUID() : deterministicUUID(for: rawPresetID)
                let name = string(presetDict, "name").trimmingCharacters(in: .whitespacesAndNewlines)
                let ipv6 = (presetDict["ipv6"] as? Bool) ?? false
                let localPort = uint16Value(presetDict["localPort"]) ?? 0
                let remoteHost = ((presetDict["host"] as? String) ?? (presetDict["remoteHost"] as? String)) ?? ForwardPreset.sessionHost
                guard let remotePort = uint16Value(presetDict["remotePort"]), remotePort > 0 else { continue }
                let candidate = ForwardPreset(id: presetID, name: name.isEmpty ? "\(localPort)→\(remotePort)" : name,
                                              ipv6: ipv6, localPort: localPort, host: remoteHost, remotePort: remotePort)
                if let valid = try? candidate.validated() {
                    forwards.append(Forward(profileID: ownerID, preset: valid))
                }
            }
        } else if let rawBytes,
                  let fallback = try? decoder.decode(Self.self, from: rawBytes) {
            forwards = fallback.forwards.filter { knownSSHIDs.contains($0.profileID) }
        }

        return Self(groups: groups, profiles: sshProfiles, forwards: forwards,
                    databases: databases, services: services, vectorDBs: vectorDBs,
                    rdpProfiles: rdpProfiles, externalProfiles: externalProfiles,
                    connectionEnvTiers: parsedConnTiers,
                    groupEnvTiers: parsedGroupTiers,
                    projectRoles: parsedProjectRoles,
                    projectGroups: parsedProjectGroups,
                    pinnedIDs: parsedPins,
                    connectionTags: parsedTags,
                    skippedCrossPlatformCount: skippedCrossPlatform)
    }
}

extension ProfileStore {
    struct ArchiveImportReport: Sendable {
        let catalog: ConnectionCatalog
        let groupIDMap: [UUID: UUID]
        let sshIDMap: [UUID: UUID]
        var profileIDMap: [UUID: UUID] = [:]
        var importedSSH = 0
        var importedForwards = 0
        var importedDatabases = 0
        var importedServices = 0
        var importedVectorDBs = 0
        var importedRDP = 0
        var importedExternal = 0
        var createdGroups = 0
        var reusedGroups = 0
        var skippedDuplicates = 0
        var skippedIncompatible = 0

        var totalImportedConnections: Int {
            importedSSH + importedDatabases + importedServices + importedVectorDBs + importedRDP + importedExternal
        }
    }

    func exportConnections() throws -> ConnectionArchive {
        try withDatabase { database in
            try transaction(on: database, immediate: false) {
                let profiles = try readAll(database)
                let groups = try readGroups(database)
                let forwards = try profiles.flatMap { profile in
                    try readForwardPresets(for: profile.id, on: database).map {
                        ConnectionArchive.Forward(profileID: profile.id, preset: $0)
                    }
                }
                let services = try readAllServiceProfiles(on: database)
                let rdpProfiles = try readAllRDPProfiles(on: database).map { $0.portableCopy() }
                let externalProfiles = try readAllExternalProfiles(on: database)
                let archive = ConnectionArchive(
                    groups: groups,
                    profiles: profiles,
                    forwards: forwards,
                    services: services,
                    rdpProfiles: rdpProfiles,
                    externalProfiles: externalProfiles
                )
                try archive.checkEnvelope()
                return archive
            }
        }
    }

    func importConnections(_ archive: ConnectionArchive) throws -> ConnectionCatalog {
        try importConnectionArchive(archive).catalog
    }

    /// Import is additive and atomic across SQLite-backed stores. Duplicate profiles are skipped cleanly while preserving ID mappings.
    func importConnectionArchive(_ archive: ConnectionArchive) throws -> ArchiveImportReport {
        try archive.checkEnvelope()
        return try withDatabase { database in
            try transaction(on: database) {
                let groups = try archive.groups.map {
                    try ConnectionGroup(id: $0.id, name: ConnectionGroup.validatedName($0.name), parentID: $0.parentID, icon: $0.icon)
                }
                let incoming = ConnectionGroupTree(groups)
                guard incoming.byID.count == groups.count, groups.allSatisfy({ incoming.lineage($0.id) != nil }) else {
                    throw ProfileValidation(message: WorkbenchLocalization.string("导入文件的分组标识重复，或分组层级无效。"))
                }
                for siblings in incoming.children.values {
                    guard Set(siblings.map { Data($0.name.utf8) }).count == siblings.count else {
                        throw ProfileValidation(message: WorkbenchLocalization.string("导入文件在同一个文件夹下有重名分组。"))
                    }
                }

                var groupIDs: [UUID: UUID] = [:]
                var createdGroups = 0
                var reusedGroups = 0
                var local = ConnectionGroupTree(try readGroups(database)).children
                for (group, _) in incoming.depthFirst() {
                    let parentID = group.parentID.flatMap { groupIDs[$0] }
                    if let existing = local[parentID]?.first(where: { $0.name.utf8.elementsEqual(group.name.utf8) }) {
                        groupIDs[group.id] = existing.id
                        reusedGroups += 1
                    } else {
                        let copy = ConnectionGroup(id: UUID(), name: group.name, parentID: parentID, icon: group.icon)
                        try writeGroup(copy, editing: false, on: database)
                        groupIDs[group.id] = copy.id
                        local[parentID, default: []].append(copy)
                        createdGroups += 1
                    }
                }

                // Validate incoming SSH ID uniqueness and jump DAG first.
                var incomingSSHByID: [UUID: ConnectionProfile] = [:]
                for profile in archive.profiles {
                    guard incomingSSHByID.updateValue(profile, forKey: profile.id) == nil else {
                        throw ProfileValidation(message: WorkbenchLocalization.string("导入文件含有重复的连接标识。"))
                    }
                    if let groupID = profile.groupID, groupIDs[groupID] == nil {
                        throw ProfileValidation(message: WorkbenchLocalization.string("导入连接引用了不存在的分组。"))
                    }
                    if let jumpID = profile.jumpID, !archive.profiles.contains(where: { $0.id == jumpID }) {
                        throw ProfileValidation(message: WorkbenchLocalization.string("导入连接引用了不存在的跳板。"))
                    }
                }
                let orderedIncomingSSH = try archive.profiles
                    .map { ($0, try Self.connectionPlan(for: $0, stored: incomingSSHByID).count) }
                    .sorted { $0.1 < $1.1 }
                    .map(\.0)

                var knownSSHProfiles = try readAll(database)
                var sshIDMap: [UUID: UUID] = [:]
                var importedSSH = 0
                var skippedDuplicates = 0
                var skippedIncompatible = archive.skippedCrossPlatformCount

                for profile in orderedIncomingSSH {
                    var draft = ProfileDraft(profile, copying: true)
                    draft.name = profile.name
                    draft.groupID = profile.groupID.flatMap { groupIDs[$0] }
                    draft.jumpID = profile.jumpID.flatMap { sshIDMap[$0] }
                    let valid = try draft.validated()
                    if let duplicate = knownSSHProfiles.first(where: {
                        $0.name == valid.name
                            && $0.host.caseInsensitiveCompare(valid.host) == .orderedSame
                            && $0.port == valid.port
                            && $0.user == valid.user
                            && $0.authentication == valid.authentication
                            && $0.jumpID == valid.jumpID
                            && $0.groupID == valid.groupID
                    }) {
                        sshIDMap[profile.id] = duplicate.id
                        skippedDuplicates += 1
                    } else {
                        let newProfile = ConnectionProfile(
                            id: UUID(), name: valid.name, host: valid.host, port: valid.port,
                            user: valid.user, authentication: valid.authentication,
                            jumpID: valid.jumpID, groupID: valid.groupID, icon: valid.icon
                        )
                        try insertProfile(newProfile, replacing: false, on: database)
                        knownSSHProfiles.append(newProfile)
                        sshIDMap[profile.id] = newProfile.id
                        importedSSH += 1
                    }
                }

                // Forward presets
                var importedForwards = 0
                var incomingForwardIDsByOwner: [UUID: Set<UUID>] = [:]
                var cachedPresetsByOwner: [UUID: [ForwardPreset]] = [:]
                for forward in archive.forwards {
                    guard let owner = sshIDMap[forward.profileID],
                          incomingForwardIDsByOwner[owner, default: []].insert(forward.preset.id).inserted else {
                        throw ProfileValidation(message: WorkbenchLocalization.string("转发模板缺少所属连接或标识重复。"))
                    }
                    let validatedPreset = try forward.preset.validated()
                    var currentPresets = try cachedPresetsByOwner[owner] ?? readForwardPresets(for: owner, on: database)
                    if currentPresets.contains(where: {
                        $0.name == validatedPreset.name
                            && $0.ipv6 == validatedPreset.ipv6
                            && $0.localPort == validatedPreset.localPort
                            && $0.host.caseInsensitiveCompare(validatedPreset.host) == .orderedSame
                            && $0.remotePort == validatedPreset.remotePort
                    }) {
                        skippedDuplicates += 1
                        cachedPresetsByOwner[owner] = currentPresets
                        continue
                    }
                    guard currentPresets.count < Self.maxForwardPresets else {
                        throw ProfileValidation(message: WorkbenchLocalization.string("转发模板缺少所属连接、重复或数量超限。"))
                    }
                    let freshPreset = ForwardPreset(
                        id: UUID(), name: validatedPreset.name, ipv6: validatedPreset.ipv6,
                        localPort: validatedPreset.localPort, host: validatedPreset.host,
                        remotePort: validatedPreset.remotePort, autoStart: validatedPreset.autoStart
                    )
                    try writeForwardPreset(freshPreset, for: owner, on: database)
                    currentPresets.append(freshPreset)
                    cachedPresetsByOwner[owner] = currentPresets
                    importedForwards += 1
                }

                // Services (Redis / Kafka / MQTT)
                var profileIDMap = sshIDMap
                var knownServices = try readAllServiceProfiles(on: database)
                var importedServices = 0
                for incomingService in archive.services {
                    var copy = incomingService
                    copy.id = UUID()
                    copy.groupID = incomingService.groupID.flatMap { groupIDs[$0] }
                    copy.sshProfileID = incomingService.sshProfileID.flatMap { sshIDMap[$0] }
                    let valid = try copy.validated()
                    if let dup = knownServices.first(where: {
                        $0.kind == valid.kind
                            && $0.name == valid.name
                            && $0.host.caseInsensitiveCompare(valid.host) == .orderedSame
                            && $0.port == valid.port
                            && $0.user == valid.user
                            && $0.transport == valid.transport
                            && $0.groupID == valid.groupID
                    }) {
                        profileIDMap[incomingService.id] = dup.id
                        skippedDuplicates += 1
                    } else {
                        try insertImportedServiceProfile(valid, on: database)
                        knownServices.append(valid)
                        profileIDMap[incomingService.id] = valid.id
                        importedServices += 1
                    }
                }

                // Remote Desktop (RDP)
                var knownRDP = try readAllRDPProfiles(on: database)
                var importedRDP = 0
                for incomingRDP in archive.rdpProfiles {
                    let mappedGroup = incomingRDP.groupID.flatMap { groupIDs[$0] }
                    let mappedSSH = incomingRDP.sshProfileID.flatMap { sshIDMap[$0] }
                    let copy = RDPProfile(
                        id: UUID(), name: incomingRDP.name, host: incomingRDP.host, port: incomingRDP.port,
                        user: incomingRDP.user, domain: incomingRDP.domain, groupID: mappedGroup,
                        caPEM: incomingRDP.caPEM, trustMode: incomingRDP.caPEM == nil ? .fingerprint : .strictCA,
                        fingerprint: nil, icon: incomingRDP.icon, sshProfileID: mappedSSH
                    )
                    let valid = try copy.validated()
                    if let dup = knownRDP.first(where: {
                        $0.name == valid.name
                            && $0.host.caseInsensitiveCompare(valid.host) == .orderedSame
                            && $0.port == valid.port
                            && $0.user == valid.user
                            && $0.domain == valid.domain
                            && $0.groupID == valid.groupID
                    }) {
                        profileIDMap[incomingRDP.id] = dup.id
                        skippedDuplicates += 1
                    } else {
                        try insertImportedRDPProfile(valid, on: database)
                        knownRDP.append(valid)
                        profileIDMap[incomingRDP.id] = valid.id
                        importedRDP += 1
                    }
                }

                // External (Mosh / Telnet / Serial / VNC)
                var knownExternal = try readAllExternalProfiles(on: database)
                var importedExternal = 0
                for incomingExt in archive.externalProfiles {
                    if incomingExt.kind == .serial && !incomingExt.device.hasPrefix("/dev/cu.") {
                        skippedIncompatible += 1
                        continue
                    }
                    let mappedGroup = incomingExt.groupID.flatMap { groupIDs[$0] }
                    let mappedJump = incomingExt.moshJumpID.flatMap { sshIDMap[$0] }
                    let copy = ExternalConnectionProfile(
                        id: UUID(), kind: incomingExt.kind, name: incomingExt.name,
                        host: incomingExt.host, port: incomingExt.port, user: incomingExt.user,
                        device: incomingExt.device, baud: incomingExt.baud, groupID: mappedGroup,
                        moshAuthentication: incomingExt.moshAuthentication, moshJumpID: mappedJump,
                        serialSettings: incomingExt.serialSettings, vncRequiresTLS: incomingExt.vncRequiresTLS
                    )
                    let valid = try copy.validated()
                    if let dup = knownExternal.first(where: {
                        $0.kind == valid.kind
                            && $0.name == valid.name
                            && $0.host.caseInsensitiveCompare(valid.host) == .orderedSame
                            && $0.port == valid.port
                            && $0.user == valid.user
                            && $0.device == valid.device
                            && $0.groupID == valid.groupID
                            && $0.moshJumpID == valid.moshJumpID
                    }) {
                        profileIDMap[incomingExt.id] = dup.id
                        skippedDuplicates += 1
                    } else {
                        try insertImportedExternalProfile(valid, on: database)
                        knownExternal.append(valid)
                        profileIDMap[incomingExt.id] = valid.id
                        importedExternal += 1
                    }
                }

                let catalog = try ConnectionCatalog(profiles: readAll(database), groups: readGroups(database))
                return ArchiveImportReport(
                    catalog: catalog,
                    groupIDMap: groupIDs,
                    sshIDMap: sshIDMap,
                    profileIDMap: profileIDMap,
                    importedSSH: importedSSH,
                    importedForwards: importedForwards,
                    importedServices: importedServices,
                    importedRDP: importedRDP,
                    importedExternal: importedExternal,
                    createdGroups: createdGroups,
                    reusedGroups: reusedGroups,
                    skippedDuplicates: skippedDuplicates,
                    skippedIncompatible: skippedIncompatible
                )
            }
        }
    }
}
