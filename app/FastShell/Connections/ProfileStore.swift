import Foundation
import SQLite3

actor ProfileStore {
    enum StoreError: LocalizedError {
        case unsupportedSchema, database, invalidRecord

        var errorDescription: String? {
            switch self {
            case .unsupportedSchema: WorkbenchLocalization.string("本机连接配置的数据库版本不受支持。")
            case .database: WorkbenchLocalization.string("无法访问本机连接配置数据库。")
            case .invalidRecord: WorkbenchLocalization.string("本机连接配置数据库包含无效记录。")
            }
        }
    }
    enum Trust: Equatable, Sendable { case unknown, matches, changed(SSHHostKey) }
    static let maxJumpHosts = 3
    static let maxForwardPresets = 12
    private static let currentSchemaVersion: Int32 = 9
    private let location: URL?

    init(location: URL? = nil) { self.location = location }

    func profiles() throws -> [ConnectionProfile] {
        try withDatabase(readAll)
    }

    func catalog() throws -> ConnectionCatalog {
        try withDatabase { database in
            try transaction(on: database, immediate: false) {
                try ConnectionCatalog(profiles: readAll(database), groups: readGroups(database))
            }
        }
    }

    func createGroup(named input: String, parentID: UUID? = nil, icon: ConnectionGroup.Icon = .folder) throws -> ConnectionCatalog {
        try saveGroup(id: UUID(), named: input, parentID: parentID, icon: icon, editing: false)
    }

    func renameGroup(_ id: UUID, named input: String) throws -> ConnectionCatalog {
        try withDatabase { database in
            try transaction(on: database) {
                guard let existing = try readGroups(database).first(where: { $0.id == id }) else {
                    throw ProfileValidation(message: WorkbenchLocalization.string("此分组已不存在。"))
                }
                let group = try ConnectionGroup(id: id, name: ConnectionGroup.validatedName(input),
                                                parentID: existing.parentID, icon: existing.icon)
                try writeGroup(group, editing: true, on: database)
                return try ConnectionCatalog(profiles: readAll(database), groups: readGroups(database))
            }
        }
    }

    func updateGroup(_ id: UUID, named input: String, parentID: UUID?, icon: ConnectionGroup.Icon) throws -> ConnectionCatalog {
        try saveGroup(id: id, named: input, parentID: parentID, icon: icon, editing: true)
    }

    /// Reparent the current record, not the snapshot captured at drag start.
    func moveGroup(_ id: UUID, to parentID: UUID?) throws -> ConnectionCatalog {
        try withDatabase { database in
            try transaction(on: database) {
                let groups = try readGroups(database)
                let tree = ConnectionGroupTree(groups)
                try tree.validateMove(id, to: parentID)
                if let current = tree.byID[id], current.parentID != parentID {
                    let moved = ConnectionGroup(id: id, name: current.name, parentID: parentID, icon: current.icon)
                    try writeGroup(moved, editing: true, on: database)
                }
                return try ConnectionCatalog(profiles: readAll(database), groups: readGroups(database))
            }
        }
    }

    enum GroupedConnectionKind { case ssh, rdp, service, native }

    func moveConnection(_ id: UUID, kind: GroupedConnectionKind, to parentID: UUID?) throws {
        let table = switch kind { case .ssh: "profiles"; case .rdp: "rdp_profiles"; case .service: "service_profiles"; case .native: "native_profiles" }
        try withDatabase { database in
            try statement("""
                UPDATE \(table) SET group_id = ?2 WHERE id = ?1
                    AND (?2 IS NULL OR EXISTS (SELECT 1 FROM connection_groups WHERE id = ?2))
                """, on: database) { row in
                try bind(id.uuidString, at: 1, on: row)
                try bind(parentID?.uuidString, at: 2, on: row)
                guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                guard sqlite3_changes(database) == 1 else {
                    throw ProfileValidation(message: WorkbenchLocalization.string("连接或目标分组已不存在。"))
                }
            }
        }
    }

    private func saveGroup(id: UUID, named input: String, parentID: UUID?, icon: ConnectionGroup.Icon,
                           editing: Bool) throws -> ConnectionCatalog {
        let group = try ConnectionGroup(id: id, name: ConnectionGroup.validatedName(input), parentID: parentID, icon: icon)
        return try withDatabase { database in
            try transaction(on: database) {
                let others = try readGroups(database).filter { $0.id != id }
                let proposed = others + [group]
                let tree = ConnectionGroupTree(proposed)
                guard proposed.allSatisfy({ tree.lineage($0.id) != nil }) else {
                    throw ProfileValidation(message: WorkbenchLocalization.string("父分组不存在、形成循环，或分组超过 \(ConnectionGroup.maxDepth) 层。"))
                }
                try writeGroup(group, editing: editing, on: database)
                return try ConnectionCatalog(profiles: readAll(database), groups: readGroups(database))
            }
        }
    }

    func writeGroup(_ group: ConnectionGroup, editing: Bool, on database: OpaquePointer) throws {
        let sql = editing ? """
            UPDATE connection_groups SET name = ?2, parent_id = ?3, icon = ?4 WHERE id = ?1
            AND NOT EXISTS (SELECT 1 FROM connection_groups WHERE parent_id IS ?3 AND name = ?2 AND id <> ?1)
            """ : """
            INSERT INTO connection_groups (id, name, parent_id, icon, legacy_key)
            VALUES (?1, ?2, ?3, ?4, ?1) ON CONFLICT DO NOTHING
            """
        try statement(sql, on: database) { row in
            try bind(group.id.uuidString, at: 1, on: row)
            try bind(group.name, at: 2, on: row)
            try bind(group.parentID?.uuidString, at: 3, on: row)
            try bind(group.icon.rawValue, at: 4, on: row)
            guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
            guard sqlite3_changes(database) == 1 else {
                throw ProfileValidation(message: WorkbenchLocalization.string("分组已不存在，或同一个文件夹下已使用此名称。"))
            }
        }
    }

    func deleteGroup(_ id: UUID) throws -> ConnectionCatalog {
        try withDatabase { database in
            try transaction(on: database) {
                guard try !readGroups(database).contains(where: { $0.parentID == id }) else {
                    throw ProfileValidation(message: WorkbenchLocalization.string("请先移动或删除其中的子分组。"))
                }
                // Only the organization record is removed. Routes, credentials and presets stay intact.
                for sql in ["UPDATE profiles SET group_id = NULL WHERE group_id = ?1", "DELETE FROM connection_groups WHERE id = ?1"] {
                    try statement(sql, on: database) { row in
                        try bind(id.uuidString, at: 1, on: row)
                        guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                    }
                }
                return try ConnectionCatalog(profiles: readAll(database), groups: readGroups(database))
            }
        }
    }

    func connectionPlan(for profile: ConnectionProfile) throws -> [ConnectionProfile] {
        try withDatabase { try connectionPlan(for: profile, on: $0) }
    }

    /// Resolve a saved destination and all of its jumps from the same catalog snapshot.
    func savedConnectionPlan(id: UUID) throws -> [ConnectionProfile]? {
        try withDatabase { database in
            let stored = try profileIndex(on: database)
            guard let profile = stored[id] else { return nil }
            return try Self.connectionPlan(for: profile, stored: stored)
        }
    }

    func connectionPlan(for profile: ConnectionProfile, on database: OpaquePointer) throws -> [ConnectionProfile] {
        let stored = try profile.jumpID == nil ? [:] : profileIndex(on: database)
        return try Self.connectionPlan(for: profile, stored: stored)
    }

    static func connectionPlan(for profile: ConnectionProfile,
                                       stored: [UUID: ConnectionProfile]) throws -> [ConnectionProfile] {
        var reversed: [ConnectionProfile] = []
        var ids: Set<UUID> = []
        var endpoints: Set<SSHHostEndpoint> = []
        var current = profile
        while true {
            ids.insert(current.id)
            guard endpoints.insert(try SSHHostEndpoint(current)).inserted else {
                throw ProfileValidation(message: WorkbenchLocalization.string("连接的跳板路线不能重复使用同一主机和端口。"))
            }
            reversed.append(current)
            guard let jumpID = current.jumpID else { return Array(reversed.reversed()) }
            guard !ids.contains(jumpID) else { throw ProfileValidation(message: WorkbenchLocalization.string("连接的跳板路线存在循环。")) }
            guard reversed.count <= maxJumpHosts else { throw ProfileValidation(message: WorkbenchLocalization.string("连接最多支持 3 个跳板。")) }
            guard let jump = stored[jumpID] else { throw ProfileValidation(message: WorkbenchLocalization.string("连接引用的跳板配置不存在。")) }
            current = jump
        }
    }

    private func profileIndex(on database: OpaquePointer) throws -> [UUID: ConnectionProfile] {
        var byID: [UUID: ConnectionProfile] = [:]
        for profile in try readAll(database) {
            guard byID.updateValue(profile, forKey: profile.id) == nil else { throw StoreError.invalidRecord }
        }
        return byID
    }

    func save(_ profile: ConnectionProfile) throws -> [ConnectionProfile] {
        try saveProfile(profile) { _, _ in }
    }

    func saveProfile(_ profile: ConnectionProfile, credentialChange: (OpaquePointer, URL) throws -> Void) throws -> [ConnectionProfile] {
        try withDatabase { database, location in
            try transaction(on: database) {
                try writeProfile(profile, on: database)
                try credentialChange(database, location)
                return try readAll(database)
            }
        }
    }

    private func writeProfile(_ profile: ConnectionProfile, on database: OpaquePointer) throws {
        if let groupID = profile.groupID {
            try statement("SELECT 1 FROM connection_groups WHERE id = ?1", on: database) { row in
                try bind(groupID.uuidString, at: 1, on: row)
                switch sqlite3_step(row) {
                case SQLITE_ROW: break
                case SQLITE_DONE: throw ProfileValidation(message: WorkbenchLocalization.string("请选择现有的分组。"))
                default: throw StoreError.database
                }
            }
        }
        var proposed = try profileIndex(on: database)
        proposed[profile.id] = profile
        // A jump edit can also invalidate the route of any profile referring to it, directly or indirectly.
        for target in proposed.values { _ = try Self.connectionPlan(for: target, stored: proposed) }
        try insertProfile(profile, replacing: true, on: database)
    }

    func insertProfile(_ profile: ConnectionProfile, replacing: Bool, on database: OpaquePointer) throws {
        let insert = """
            INSERT INTO profiles (id, name, host, port, username, authentication, jump_profile_id, group_id, icon)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
            """
        let update = """
            ON CONFLICT(id) DO UPDATE SET name=excluded.name, host=excluded.host, port=excluded.port,
              username=excluded.username, authentication=excluded.authentication,
              jump_profile_id=excluded.jump_profile_id, group_id=excluded.group_id, icon=excluded.icon
            """
        try statement(replacing ? insert + "\n" + update : insert, on: database) { row in
            for (index, value) in [(1, profile.id.uuidString), (2, profile.name), (3, profile.host),
                                   (5, profile.user), (6, profile.authentication.rawValue), (9, profile.icon.rawValue)] {
                try bind(value, at: Int32(index), on: row)
            }
            try bind(profile.jumpID?.uuidString, at: 7, on: row)
            try bind(profile.groupID?.uuidString, at: 8, on: row)
            guard sqlite3_bind_int(row, 4, Int32(profile.port)) == SQLITE_OK,
                  sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
        }
    }

    func remove(_ id: UUID, matching expected: ConnectionProfile? = nil) throws -> [ConnectionProfile] {
        try mutate { database in
            if let expected, try readAll(database).first(where: { $0.id == id }) != expected {
                throw ProfileValidation(message: WorkbenchLocalization.string("连接已在另一个窗口修改或移除。请重新打开连接列表确认。"))
            }
            try statement("SELECT 1 FROM profiles WHERE jump_profile_id = ?1 LIMIT 1", on: database) { row in
                try bind(id.uuidString, at: 1, on: row)
                switch sqlite3_step(row) {
                case SQLITE_DONE: break
                case SQLITE_ROW: throw ProfileValidation(message: WorkbenchLocalization.string("此配置正在用作跳板，请先修改引用它的连接。"))
                default: throw StoreError.database
                }
            }
            try statement("DELETE FROM profiles WHERE id = ?1", on: database) { row in
                try bind(id.uuidString, at: 1, on: row)
                guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
            }
        }
    }

    func forwardPresets(for profile: UUID) throws -> [ForwardPreset] {
        try withDatabase { try readForwardPresets(for: profile, on: $0) }
    }

    private func ensureForwardPresetAutoStartColumn(on database: OpaquePointer) throws {
        let hasAutoStart = try statement("PRAGMA table_info(forward_presets)", on: database) { row in
            while true {
                switch sqlite3_step(row) {
                case SQLITE_DONE: return false
                case SQLITE_ROW:
                    if let name = sqlite3_column_text(row, 1), String(cString: name) == "auto_start" { return true }
                default: throw StoreError.database
                }
            }
        }
        if !hasAutoStart {
            try statement("ALTER TABLE forward_presets ADD COLUMN auto_start INTEGER NOT NULL DEFAULT 0", on: database) { row in
                guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
            }
        }
    }

    func readForwardPresets(for profile: UUID, on database: OpaquePointer) throws -> [ForwardPreset] {
        try ensureForwardPresetAutoStartColumn(on: database)
        return try statement("""
            SELECT id, name, ipv6, local_port, host, remote_port, auto_start FROM forward_presets
            WHERE profile_id = ?1 ORDER BY name COLLATE NOCASE, id
            """, on: database) { row in
                try bind(profile.uuidString, at: 1, on: row)
            var presets: [ForwardPreset] = []
            while true {
                switch sqlite3_step(row) {
                case SQLITE_DONE: return presets
                case SQLITE_ROW:
                    let ipv6 = sqlite3_column_int64(row, 2)
                    let autoStart = sqlite3_column_int64(row, 6)
                    guard let id = UUID(uuidString: try text(0, on: row)), (0...1).contains(ipv6),
                          let localPort = UInt16(exactly: sqlite3_column_int64(row, 3)),
                          let remotePort = UInt16(exactly: sqlite3_column_int64(row, 5)),
                          remotePort > 0 else { throw StoreError.invalidRecord }
                    presets.append(try ForwardPreset(id: id, name: text(1, on: row), ipv6: ipv6 == 1,
                                                     localPort: localPort, host: text(4, on: row),
                                                     remotePort: remotePort, autoStart: autoStart != 0))
                default: throw StoreError.database
                }
            }
        }
    }

    func saveForwardPreset(_ preset: ForwardPreset, for profile: UUID) throws {
        let preset = try preset.validated()
        try withDatabase { database in
            try transaction(on: database) {
                // Check the parent and count other presets under the write lock so edits work at the cap.
                try statement("""
                    SELECT (SELECT COUNT(*) FROM forward_presets WHERE profile_id = ?1 AND id <> ?2)
                    FROM profiles WHERE id = ?1
                    """, on: database) { row in
                    try bind(profile.uuidString, at: 1, on: row)
                    try bind(preset.id.uuidString, at: 2, on: row)
                    switch sqlite3_step(row) {
                    case SQLITE_DONE: throw ProfileValidation(message: WorkbenchLocalization.string("转发模板所属的连接配置不存在。"))
                    case SQLITE_ROW:
                        guard sqlite3_column_int64(row, 0) < Int64(Self.maxForwardPresets) else {
                            throw ProfileValidation(message: WorkbenchLocalization.string("每个连接最多可保存 \(Self.maxForwardPresets) 个转发模板。"))
                        }
                    default: throw StoreError.database
                    }
                }
                try writeForwardPreset(preset, for: profile, on: database)
            }
        }
    }

    func writeForwardPreset(_ preset: ForwardPreset, for profile: UUID, on database: OpaquePointer) throws {
        try ensureForwardPresetAutoStartColumn(on: database)
        try statement("""
            INSERT INTO forward_presets (profile_id, id, name, ipv6, local_port, host, remote_port, auto_start)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
            ON CONFLICT(profile_id, id) DO UPDATE SET name=excluded.name, ipv6=excluded.ipv6,
              local_port=excluded.local_port, host=excluded.host, remote_port=excluded.remote_port,
              auto_start=excluded.auto_start
            """, on: database) { row in
            try bind(profile.uuidString, at: 1, on: row)
            try bind(preset.id.uuidString, at: 2, on: row)
            try bind(preset.name, at: 3, on: row)
            try bind(preset.host, at: 6, on: row)
            guard sqlite3_bind_int(row, 4, preset.ipv6 ? 1 : 0) == SQLITE_OK,
                  sqlite3_bind_int(row, 5, Int32(preset.localPort)) == SQLITE_OK,
                  sqlite3_bind_int(row, 7, Int32(preset.remotePort)) == SQLITE_OK,
                  sqlite3_bind_int(row, 8, preset.autoStart ? 1 : 0) == SQLITE_OK,
                  sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
        }
    }

    func removeForwardPreset(_ id: UUID, for profile: UUID) throws {
        try withDatabase { database in
            try statement("DELETE FROM forward_presets WHERE profile_id = ?1 AND id = ?2", on: database) { row in
                try bind(profile.uuidString, at: 1, on: row)
                try bind(id.uuidString, at: 2, on: row)
                guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
            }
        }
    }

    private func mutate(_ change: (OpaquePointer) throws -> Void) throws -> [ConnectionProfile] {
        try withDatabase { database in
            try transaction(on: database) {
                try change(database)
                return try readAll(database)
            }
        }
    }

    func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try withDatabase { database, _ in try body(database) }
    }

    func withDatabase<T>(_ body: (OpaquePointer, URL) throws -> T) throws -> T {
        let url: URL
        if let location { url = location }
        else {
            url = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
                .appendingPathComponent("com.fastshell.workbench", isDirectory: true)
                .appendingPathComponent("FastShell.sqlite")
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var pointer: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil)
        defer { if let pointer { sqlite3_close(pointer) } }
        guard result == SQLITE_OK, let database = pointer else { throw StoreError.database }
        sqlite3_busy_timeout(database, 2_000)
        try execute("PRAGMA foreign_keys = ON", on: database)
        let version = try schemaVersion(database)
        guard (0...Self.currentSchemaVersion).contains(version) else { throw StoreError.unsupportedSchema }
        if version < Self.currentSchemaVersion {
            try transaction(on: database) {
                // Another window or instance may have initialized the file while we waited for the lock.
                let current = try schemaVersion(database)
                guard (0...Self.currentSchemaVersion).contains(current) else { throw StoreError.unsupportedSchema }
                if current == 0 {
                    try execute("""
                        CREATE TABLE profiles (id TEXT NOT NULL PRIMARY KEY, name TEXT NOT NULL,
                          group_name TEXT NOT NULL, host TEXT NOT NULL, port INTEGER NOT NULL CHECK(port BETWEEN 1 AND 65535),
                          username TEXT NOT NULL, authentication TEXT NOT NULL);
                        """, on: database)
                }
                if current < 2 {
                    try execute("""
                        CREATE TABLE host_trust (host TEXT NOT NULL, port INTEGER NOT NULL CHECK(port BETWEEN 1 AND 65535),
                          public_key TEXT NOT NULL, PRIMARY KEY (host, port));
                        """, on: database)
                }
                if current < 3 {
                    try execute("""
                        CREATE TABLE profile_passwords (
                          profile_id TEXT NOT NULL PRIMARY KEY REFERENCES profiles(id) ON DELETE CASCADE,
                          public_key TEXT NOT NULL,
                          sealed BLOB NOT NULL CHECK(typeof(sealed) = 'blob' AND length(sealed) BETWEEN 28 AND 4124));
                        CREATE TRIGGER discard_password_on_endpoint_change
                        AFTER UPDATE OF host, port, username, authentication ON profiles
                        WHEN NEW.host <> OLD.host OR NEW.port <> OLD.port OR NEW.username <> OLD.username
                          OR NEW.authentication <> OLD.authentication
                        BEGIN DELETE FROM profile_passwords WHERE profile_id = OLD.id; END;
                        """, on: database)
                }
                if current < 4 {
                    try execute("""
                        ALTER TABLE profiles ADD COLUMN jump_profile_id TEXT REFERENCES profiles(id) ON DELETE RESTRICT;
                        CREATE INDEX profiles_jump_profile_id ON profiles(jump_profile_id);
                        CREATE TABLE routed_host_trust (
                          route TEXT NOT NULL CHECK(length(route) > 0), host TEXT NOT NULL,
                          port INTEGER NOT NULL CHECK(port BETWEEN 1 AND 65535), public_key TEXT NOT NULL,
                          PRIMARY KEY (route, host, port));
                        ALTER TABLE profile_passwords ADD COLUMN route TEXT NOT NULL DEFAULT '';
                        CREATE TRIGGER discard_password_on_route_change
                        AFTER UPDATE OF jump_profile_id, host, port, username, authentication ON profiles
                        WHEN NEW.jump_profile_id IS NOT OLD.jump_profile_id OR NEW.host <> OLD.host
                          OR NEW.port <> OLD.port OR NEW.username <> OLD.username
                          OR NEW.authentication <> OLD.authentication
                        BEGIN
                          DELETE FROM profile_passwords WHERE profile_id IN (
                            WITH RECURSIVE affected(id) AS (
                              SELECT OLD.id
                              UNION
                              SELECT p.id FROM profiles p JOIN affected a ON p.jump_profile_id = a.id
                            )
                            SELECT id FROM affected);
                        END;
                        """, on: database)
                }
                if current < 5 {
                    try execute("""
                        CREATE TABLE forward_presets (
                          profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
                          id TEXT NOT NULL,
                          name TEXT NOT NULL,
                          ipv6 INTEGER NOT NULL CHECK(ipv6 IN (0, 1)),
                          local_port INTEGER NOT NULL CHECK(typeof(local_port) = 'integer' AND local_port BETWEEN 0 AND 65535),
                          host TEXT NOT NULL,
                          remote_port INTEGER NOT NULL CHECK(typeof(remote_port) = 'integer' AND remote_port BETWEEN 1 AND 65535),
                          PRIMARY KEY (profile_id, id));
                        """, on: database)
                }
                if current < 6 { try migrateConnectionGroups(on: database) }
                if current < 7 {
                    try execute("""
                        CREATE TABLE configured_credentials (
                          profile_id TEXT NOT NULL PRIMARY KEY REFERENCES profiles(id) ON DELETE CASCADE,
                          route TEXT NOT NULL, public_key TEXT,
                          sealed BLOB NOT NULL CHECK(typeof(sealed) = 'blob' AND length(sealed) BETWEEN 29 AND 69664));
                        CREATE TRIGGER discard_configured_credential_on_route_change
                        AFTER UPDATE OF jump_profile_id, host, port, username, authentication ON profiles
                        WHEN NEW.jump_profile_id IS NOT OLD.jump_profile_id OR NEW.host <> OLD.host
                          OR NEW.port <> OLD.port OR NEW.username <> OLD.username
                          OR NEW.authentication <> OLD.authentication
                        BEGIN
                          DELETE FROM configured_credentials WHERE profile_id IN (
                            WITH RECURSIVE affected(id) AS (
                              SELECT OLD.id
                              UNION
                              SELECT p.id FROM profiles p JOIN affected a ON p.jump_profile_id = a.id
                            )
                            SELECT id FROM affected);
                        END;
                        """, on: database)
                }
                if current < 8 {
                    try execute("""
                        CREATE TABLE IF NOT EXISTS named_workspaces (
                          id TEXT NOT NULL PRIMARY KEY, name TEXT NOT NULL UNIQUE,
                          payload TEXT NOT NULL CHECK(length(CAST(payload AS BLOB)) <= 524288));
                        """, on: database)
                }
                if current < 9 {
                    // Retain the table and primary keys referenced by SSH, RDP and their credentials.
                    // The old globally unique name becomes an unused storage key; names are now sibling-scoped.
                    try execute("""
                        ALTER TABLE connection_groups RENAME COLUMN name TO legacy_key;
                        ALTER TABLE connection_groups ADD COLUMN name TEXT NOT NULL DEFAULT '';
                        ALTER TABLE connection_groups ADD COLUMN parent_id TEXT REFERENCES connection_groups(id) ON DELETE RESTRICT;
                        ALTER TABLE connection_groups ADD COLUMN icon TEXT NOT NULL DEFAULT 'folder';
                        UPDATE connection_groups SET name = legacy_key;
                        CREATE UNIQUE INDEX connection_groups_sibling_name ON connection_groups(IFNULL(parent_id, ''), name);
                        CREATE INDEX connection_groups_parent ON connection_groups(parent_id);
                        """, on: database)
                }
                try execute("PRAGMA user_version = \(Self.currentSchemaVersion)", on: database)
            }
        }
        return try body(database, url)
    }

    private func migrateConnectionGroups(on database: OpaquePointer) throws {
        try execute("""
            CREATE TABLE connection_groups (id TEXT NOT NULL PRIMARY KEY, name TEXT NOT NULL UNIQUE);
            ALTER TABLE profiles ADD COLUMN group_id TEXT REFERENCES connection_groups(id) ON DELETE RESTRICT;
            ALTER TABLE profiles ADD COLUMN icon TEXT NOT NULL DEFAULT 'terminal';
            """, on: database)
        // The old editor represented an empty selection by writing this exact label. Preserve every
        // other name byte for byte; normalization would merge distinct existing groups.
        try statement("SELECT DISTINCT group_name FROM profiles WHERE group_name <> ?1", on: database) { names in
            try bind(ConnectionGroup.ungroupedTitle, at: 1, on: names)
            try statement("INSERT INTO connection_groups (id, name) VALUES (?1, ?2)", on: database) { insert in
                while true {
                    switch sqlite3_step(names) {
                    case SQLITE_DONE: return
                    case SQLITE_ROW:
                        try bind(UUID().uuidString, at: 1, on: insert)
                        try bind(text(0, on: names), at: 2, on: insert)
                        guard sqlite3_step(insert) == SQLITE_DONE, sqlite3_reset(insert) == SQLITE_OK else {
                            throw StoreError.database
                        }
                    default: throw StoreError.database
                    }
                }
            }
        }
        try execute("""
            UPDATE profiles SET group_id = (SELECT id FROM connection_groups WHERE name = profiles.group_name);
            ALTER TABLE profiles DROP COLUMN group_name;
            CREATE INDEX profiles_group_id ON profiles(group_id);
            """, on: database)
    }

    private func schemaVersion(_ database: OpaquePointer) throws -> Int32 {
        try statement("PRAGMA user_version", on: database) { row in
            guard sqlite3_step(row) == SQLITE_ROW else { throw StoreError.database }
            return sqlite3_column_int(row, 0)
        }
    }

    func readGroups(_ database: OpaquePointer) throws -> [ConnectionGroup] {
        try statement("SELECT id, name, parent_id, icon FROM connection_groups ORDER BY name COLLATE NOCASE, id", on: database) { row in
            var groups: [ConnectionGroup] = []
            while true {
                switch sqlite3_step(row) {
                case SQLITE_DONE: return groups
                case SQLITE_ROW:
                    guard let id = try uuid(0, on: row) else { throw StoreError.invalidRecord }
                    let icon = ConnectionGroup.Icon(rawValue: try text(3, on: row)) ?? .folder
                    groups.append(try ConnectionGroup(id: id, name: text(1, on: row), parentID: uuid(2, on: row), icon: icon))
                default: throw StoreError.database
                }
            }
        }
    }

    func readAll(_ database: OpaquePointer) throws -> [ConnectionProfile] {
        try statement("SELECT id, name, host, port, username, authentication, jump_profile_id, group_id, icon FROM profiles ORDER BY id",
                      on: database) { row in
            var profiles: [ConnectionProfile] = []
            while true {
                switch sqlite3_step(row) {
                case SQLITE_DONE: return profiles
                case SQLITE_ROW:
                    guard let id = try uuid(0, on: row),
                          let port = UInt16(exactly: sqlite3_column_int64(row, 3)), port > 0,
                          let auth = ConnectionProfile.Authentication(rawValue: try text(5, on: row)) else { throw StoreError.invalidRecord }
                    let icon = ServerIconPreset(rawValue: try text(8, on: row)) ?? .terminal
                    profiles.append(try ConnectionProfile(id: id, name: text(1, on: row), host: text(2, on: row),
                                                          port: port, user: text(4, on: row), authentication: auth,
                                                          jumpID: uuid(6, on: row), groupID: uuid(7, on: row), icon: icon))
                default: throw StoreError.database
                }
            }
        }
    }

    private func uuid(_ index: Int32, on row: OpaquePointer) throws -> UUID? {
        if sqlite3_column_type(row, index) == SQLITE_NULL { return nil }
        guard let id = UUID(uuidString: try text(index, on: row)) else { throw StoreError.invalidRecord }
        return id
    }

    func text(_ index: Int32, on row: OpaquePointer) throws -> String {
        guard let value = sqlite3_column_text(row, index),
              let text = String(bytes: UnsafeBufferPointer(start: value, count: Int(sqlite3_column_bytes(row, index))),
                                encoding: .utf8), !text.utf8.contains(0) else { throw StoreError.invalidRecord }
        return text
    }

    func bind(_ value: String?, at index: Int32, on row: OpaquePointer) throws {
        // SQLITE_TRANSIENT asks SQLite to copy the Swift string before the temporary pointer expires.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let result = if let value { sqlite3_bind_text(row, index, value, -1, transient) } else { sqlite3_bind_null(row, index) }
        guard result == SQLITE_OK else { throw StoreError.database }
    }

    func statement<T>(_ sql: String, on database: OpaquePointer, _ body: (OpaquePointer) throws -> T) throws -> T {
        var row: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &row, nil) == SQLITE_OK, let row else { throw StoreError.database }
        defer { sqlite3_finalize(row) }
        return try body(row)
    }

    private func execute(_ sql: String, on database: OpaquePointer) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw StoreError.database }
    }

    func transaction<T>(on database: OpaquePointer, immediate: Bool = true, _ body: () throws -> T) throws -> T {
        try execute(immediate ? "BEGIN IMMEDIATE" : "BEGIN", on: database)
        do {
            let result = try body()
            try execute("COMMIT", on: database)
            return result
        } catch {
            try? execute("ROLLBACK", on: database)
            throw error
        }
    }
}
