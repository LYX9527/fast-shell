import Foundation
import SQLite3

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
            throw ProfileValidation(message: WorkbenchLocalization.string("不支持此 FastShell 配置文件的格式或版本。"))
        }
        guard groups.count <= 512, profiles.count <= 1_024, forwards.count <= 4_096 else {
            throw ProfileValidation(message: WorkbenchLocalization.string("配置文件的分组、连接或转发模板数超过导入上限。"))
        }
    }

    static func decode(_ bytes: Data) throws -> Self {
        guard bytes.count <= maxBytes else { throw ProfileValidation(message: WorkbenchLocalization.string("配置文件超过 2 MiB。")) }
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
                    throw ProfileValidation(message: WorkbenchLocalization.string("导入文件的分组标识重复，或分组层级无效。"))
                }
                for siblings in incoming.children.values {
                    guard Set(siblings.map { Data($0.name.utf8) }).count == siblings.count else {
                        throw ProfileValidation(message: WorkbenchLocalization.string("导入文件在同一个文件夹下有重名分组。"))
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
                    guard copies.updateValue(UUID(), forKey: profile.id) == nil else { throw ProfileValidation(message: WorkbenchLocalization.string("导入文件含有重复的连接标识。")) }
                }
                var imported: [UUID: ConnectionProfile] = [:]
                for profile in archive.profiles {
                    var draft = ProfileDraft(profile, copying: true)
                    draft.name = profile.name
                    if let groupID = profile.groupID {
                        guard let local = groupIDs[groupID] else { throw ProfileValidation(message: WorkbenchLocalization.string("导入连接引用了不存在的分组。")) }
                        draft.groupID = local
                    }
                    if let jumpID = profile.jumpID {
                        guard let local = copies[jumpID] else { throw ProfileValidation(message: WorkbenchLocalization.string("导入连接引用了不存在的跳板。")) }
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
                        throw ProfileValidation(message: WorkbenchLocalization.string("转发模板缺少所属连接、重复或数量超限。"))
                    }
                    try writeForwardPreset(forward.preset.validated(), for: owner, on: database)
                }
                return try ConnectionCatalog(profiles: readAll(database), groups: readGroups(database))
            }
        }
    }
}
