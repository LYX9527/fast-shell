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
