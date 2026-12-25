import CommonCrypto
import CryptoKit
import Darwin
import Foundation
import Security
import WorkbenchConnectors

/// Cross-platform `FSBK1` v2 (`.fsbackup`) master-password E2EE backup & cloud sync archive.
/// 100% wire-compatible with Windows `Fsbk1Envelope` & `FsBackupPayload` v2 (`Argon2id` + `AES-256-GCM`,
/// LWW `id + updatedAt` merge, 90-day `tombstones`, `apiCollections`, `apiEnvironments`, `workspaces`, `envTier`, `tags`).
enum EncryptedBackupArchive {
    static let magic = "FSBK1"
    static let defaultSyncFileName = "fastshell-sync.fsbackup"
    static let maxEnvelopeBytes = 32 * 1024 * 1024

    struct Envelope: Codable, Sendable {
        let magic: String
        let kdf: String
        let saltBase64: String
        let nonceBase64: String
        let ciphertextBase64: String
    }

    struct PortableSnippet: Codable, Sendable {
        var id: String
        var name: String
        var command: String
        var category: String = ""
        var updatedAt: UInt64 = 0
    }

    struct PortableSSHKeyRecord: Codable, Sendable {
        var id: String
        var name: String
        var pem: String
    }

    struct CrossPlatformSSHVaultKey: Codable, Sendable {
        var id: String
        var name: String
        var algorithm: String
        var fingerprint: String
        var publicKey: String
        var privateKeyPem: String
        var createdAt: UInt64
    }

    struct ExtraMacState: Codable, Sendable {
        var macArchiveBase64: String?
        var environmentAssignmentsBase64: String?
        var savedQueriesBase64: String?
        var savedWorkspacesBase64: String?
        var sshVaultKeys: [PortableSSHKeyRecord] = []
    }

    struct CrossPlatformGroup: Codable, Sendable {
        var id: String
        var name: String
        var parentId: String?
        var icon: String
        var envTier: String = ""
        var linkedApiEnvId: String?
        var isProjectGroup: Bool = false
        var updatedAt: UInt64 = 0
    }

    struct CrossPlatformHop: Codable, Sendable {
        var host: String
        var port: UInt16
        var user: String
        var authType: String
        var secretId: String = ""
    }

    struct CrossPlatformProfile: Codable, Sendable {
        var id: String
        var name: String
        var groupId: String?
        var icon: String
        var kind: String
        var engine: String = ""
        var host: String
        var port: UInt16
        var user: String
        var database: String = ""
        var filePath: String = ""
        var tlsMode: String = "automatic"
        var caPem: String = ""
        var sshTunnelProfileId: String = ""
        var sshHops: [CrossPlatformHop] = []
        var authMode: String = ""
        var options: [String: String] = [:]
        var pinned: Bool = false
        var tags: [String] = []
        var updatedAt: UInt64 = 0
    }

    private struct BackupPayload: Codable {
        var version: UInt32 = 2
        var exportedAt: UInt64
        var createdAt: UInt64
        var profiles: [CrossPlatformProfile] = []
        var groups: [CrossPlatformGroup] = []
        var snippets: [PortableSnippet] = []
        var secrets: [String: String] = [:]
        var sshVaultKeys: [CrossPlatformSSHVaultKey] = []
        var apiCollections: [APICollection] = []
        var apiEnvironments: [APIEnvironment] = []
        var savedSqlQueries: [DatabaseSavedQuery] = []
        var workspaces: [SavedWorkspace] = []
        var tombstones: [SyncTombstone] = []
        var managedSshKeys: [String: String] = [:]
        var extraStateJson: String?
    }

    struct RestoreSummary: Sendable {
        var connectionsImported: Int = 0
        var groupsCreated: Int = 0
        var groupsReused: Int = 0
        var secretsRestored: Int = 0
        var snippetsRestored: Int = 0
        var savedQueriesRestored: Int = 0
        var sshKeysRestored: Int = 0
        var apiCollectionsRestored: Int = 0
        var workspacesRestored: Int = 0
        var tombstonesMerged: Int = 0
        var skippedDuplicates: Int = 0
    }

    // MARK: - Export (`FSBK1` v2 Unified Schema)

    @MainActor
    static func exportBackupBytes(
        masterPassword: String,
        store: ProfileStore,
        databases: DatabaseWorkbenchModel,
        vectorDBs: VectorDBWorkbenchModel
    ) async throws -> Data {
        let trimmedPw = masterPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPw.isEmpty else {
            throw ProfileValidation(message: WorkbenchLocalization.string("请输入主密码以加密备份文件。"))
        }

        await databases.load()
        await vectorDBs.load()
        let baseArchive = try await store.exportConnections()
        let fullArchive = baseArchive.withAdditionalModules(databases: databases.profiles, vectorDBs: vectorDBs.profiles)
        let macArchiveData = try fullArchive.encodeFile()

        var secrets: [String: String] = [:]
        for ssh in fullArchive.profiles where ssh.authentication == .password {
            if let pw = try? await store.readPassword(for: ssh), !pw.isEmpty {
                secrets["profile:\(ssh.id.uuidString):password"] = pw
            }
        }
        for db in fullArchive.databases where db.engine != .sqlite {
            if let pw = try? await databases.savedPassword(for: db), !pw.isEmpty {
                secrets["profile:\(db.id.uuidString):password"] = pw
            }
        }
        for svc in fullArchive.services {
            if let pw = try? await store.readServicePassword(for: svc), !pw.isEmpty {
                secrets["profile:\(svc.id.uuidString):password"] = pw
            }
        }
        for vdb in fullArchive.vectorDBs {
            if let sec = try? await vectorDBs.savedSecret(for: vdb), !sec.isEmpty {
                secrets["profile:\(vdb.id.uuidString):password"] = sec
            }
        }
        for rdp in fullArchive.rdpProfiles {
            if let pw = try? await store.readRDPPassword(for: rdp), !pw.isEmpty {
                secrets["profile:\(rdp.id.uuidString):password"] = pw
            }
        }
        for ext in fullArchive.externalProfiles where ext.supportsPassword {
            if let pw = try? await store.externalPassword(ext), !pw.isEmpty {
                secrets["profile:\(ext.id.uuidString):password"] = pw
            }
        }

        let nowSecs = ConnectionMetadataStore.nowEpochSecs()
        var managedSSHKeys: [String: String] = [:]
        var portableVaultKeys: [PortableSSHKeyRecord] = []
        var cpVaultKeys: [CrossPlatformSSHVaultKey] = []
        for entry in SSHKeyVault.shared.entries {
            if let cred = try? SSHKeyVault.shared.readCredential(id: entry.id),
               let pem = String(data: cred.key, encoding: .utf8), !pem.isEmpty {
                managedSSHKeys[entry.id.uuidString] = pem
                portableVaultKeys.append(PortableSSHKeyRecord(id: entry.id.uuidString, name: entry.name, pem: pem))
                cpVaultKeys.append(CrossPlatformSSHVaultKey(
                    id: entry.id.uuidString,
                    name: entry.name,
                    algorithm: entry.algorithm,
                    fingerprint: entry.fingerprint,
                    publicKey: entry.publicKey,
                    privateKeyPem: pem,
                    createdAt: UInt64(entry.createdAt.timeIntervalSince1970)
                ))
            }
        }

        let meta = ConnectionMetadataStore.shared
        let envStore = EnvironmentContextStore.shared
        let snippets = TerminalSnippetStore.shared.items.map { item in
            let ts = meta.updatedAt(kind: "snippet", id: item.id.uuidString)
            return PortableSnippet(id: item.id.uuidString, name: item.title, command: item.command, updatedAt: ts > 0 ? ts : nowSecs)
        }
        let savedWorkspaces = ((try? await store.savedWorkspaces()) ?? []).map { ws -> SavedWorkspace in
            var copy = ws
            let ts = meta.updatedAt(kind: "workspace", id: ws.id.uuidString)
            copy.updatedAt = Int64(ts > 0 ? ts : nowSecs)
            return copy
        }
        let workspacesData = try? JSONEncoder().encode(savedWorkspaces)
        let envData = try? envStore.exportAssignmentsData()
        let sqlData = try? DatabaseSavedQueriesStore.shared.exportSavedQueriesData()

        let extra = ExtraMacState(
            macArchiveBase64: macArchiveData.base64EncodedString(),
            environmentAssignmentsBase64: envData?.base64EncodedString(),
            savedQueriesBase64: sqlData?.base64EncodedString(),
            savedWorkspacesBase64: workspacesData?.base64EncodedString(),
            sshVaultKeys: portableVaultKeys
        )
        let extraJSON = (try? JSONEncoder().encode(extra)).flatMap { String(data: $0, encoding: .utf8) }

        let cpGroups = fullArchive.groups.map { grp -> CrossPlatformGroup in
            let ts = meta.updatedAt(kind: "group", id: grp.id.uuidString)
            return CrossPlatformGroup(
                id: grp.id.uuidString,
                name: grp.name,
                parentId: grp.parentID?.uuidString,
                icon: grp.icon.rawValue,
                envTier: envStore.directTier(forGroup: grp.id)?.rawValue ?? "",
                linkedApiEnvId: envStore.linkedAPIEnvironment(forGroup: grp.id)?.uuidString,
                isProjectGroup: envStore.isProjectGroup(grp.id),
                updatedAt: ts > 0 ? ts : nowSecs
            )
        }
        let cpProfiles = buildCrossPlatformProfiles(from: fullArchive, nowSecs: nowSecs)

        let payload = BackupPayload(
            version: 2,
            exportedAt: nowSecs,
            createdAt: nowSecs,
            profiles: cpProfiles,
            groups: cpGroups,
            snippets: snippets,
            secrets: secrets,
            sshVaultKeys: cpVaultKeys,
            apiCollections: APILibrary.shared.collections,
            apiEnvironments: APILibrary.shared.environments,
            savedSqlQueries: DatabaseSavedQueriesStore.shared.savedQueries,
            workspaces: savedWorkspaces,
            tombstones: meta.tombstones,
            managedSshKeys: managedSSHKeys,
            extraStateJson: extraJSON
        )
        let plaintext = try JSONEncoder().encode(payload)

        return try await Task.detached(priority: .userInitiated) {
            try encryptFSBK1(plaintext: plaintext, masterPassword: masterPassword)
        }.value
    }

    // MARK: - Decrypt & LWW + Tombstone Merge Restore

    @MainActor
    static func restoreBackupBytes(
        _ envelopeBytes: Data,
        masterPassword: String,
        store: ProfileStore,
        databases: DatabaseWorkbenchModel,
        vectorDBs: VectorDBWorkbenchModel
    ) async throws -> RestoreSummary {
        guard envelopeBytes.count <= maxEnvelopeBytes else {
            throw ProfileValidation(message: WorkbenchLocalization.string("加密备份文件超过 32 MiB 安全上限。"))
        }
        let trimmedPw = masterPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPw.isEmpty else {
            throw ProfileValidation(message: WorkbenchLocalization.string("请输入备份主密码进行解密。"))
        }

        let plaintext = try await Task.detached(priority: .userInitiated) {
            try decryptFSBK1(envelopeBytes: envelopeBytes, masterPassword: masterPassword)
        }.value

        guard let rawObj = try JSONSerialization.jsonObject(with: plaintext) as? [String: Any] else {
            throw ProfileValidation(message: WorkbenchLocalization.string("解密后的备份载荷格式无效。"))
        }

        let meta = ConnectionMetadataStore.shared
        // 1. Merge 90-day tombstones FIRST so every entity merge respects deletions!
        var incomingTombstones: [SyncTombstone] = []
        if let tombsRaw = rawObj["tombstones"],
           JSONSerialization.isValidJSONObject(tombsRaw),
           let tombsData = try? JSONSerialization.data(withJSONObject: tombsRaw),
           let decoded = try? JSONDecoder().decode([SyncTombstone].self, from: tombsData) {
            incomingTombstones = decoded
        }
        let mergedTombstones = meta.mergeTombstones(incomingTombstones)

        // Build incoming updatedAt map from top-level `profiles` & `groups`
        var incomingProfileUpdated: [UUID: UInt64] = [:]
        if let rawProfiles = rawObj["profiles"] as? [[String: Any]] {
            for item in rawProfiles {
                let rawID = (item["id"] as? String) ?? ""
                let ts = (item["updatedAt"] as? NSNumber)?.uint64Value ?? 0
                if !rawID.isEmpty {
                    let uid = UUID(uuidString: rawID) ?? deterministicCrossUUID(rawID)
                    incomingProfileUpdated[uid] = ts
                }
            }
        }

        let extraState: ExtraMacState? = {
            guard let extraStr = rawObj["extraStateJson"] as? String,
                  let extraBytes = extraStr.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(ExtraMacState.self, from: extraBytes)
        }()

        var incomingArchive: ConnectionArchive = try {
            if let b64 = extraState?.macArchiveBase64,
               let archiveBytes = Data(base64Encoded: b64),
               let macArch = try? ConnectionArchive.decode(archiveBytes) {
                return macArch
            }
            var crossRoot: [String: Any] = [
                "format": ConnectionArchive.formatName,
                "version": 2,
                "profiles": (rawObj["profiles"] as? [[String: Any]]) ?? [],
                "groups": (rawObj["groups"] as? [[String: Any]]) ?? [],
            ]
            if let fwds = rawObj["forwards"] { crossRoot["forwards"] = fwds }
            let crossData = try JSONSerialization.data(withJSONObject: crossRoot)
            return try ConnectionArchive.decode(crossData)
        }()

        // Filter out tombstoned incoming profiles & groups before importing
        incomingArchive.groups.removeAll { g in
            meta.isTombstoned(kinds: ["group"], id: g.id.uuidString)
        }
        incomingArchive.profiles.removeAll { p in
            meta.isTombstoned(kinds: ["profile", "connection"], id: p.id.uuidString, entityUpdatedAt: incomingProfileUpdated[p.id] ?? 0)
        }
        incomingArchive.databases.removeAll { p in
            meta.isTombstoned(kinds: ["profile", "connection"], id: p.id.uuidString, entityUpdatedAt: incomingProfileUpdated[p.id] ?? 0)
        }
        incomingArchive.services.removeAll { p in
            meta.isTombstoned(kinds: ["profile", "connection"], id: p.id.uuidString, entityUpdatedAt: incomingProfileUpdated[p.id] ?? 0)
        }
        incomingArchive.vectorDBs.removeAll { p in
            meta.isTombstoned(kinds: ["profile", "connection"], id: p.id.uuidString, entityUpdatedAt: incomingProfileUpdated[p.id] ?? 0)
        }
        incomingArchive.rdpProfiles.removeAll { p in
            meta.isTombstoned(kinds: ["profile", "connection"], id: p.id.uuidString, entityUpdatedAt: incomingProfileUpdated[p.id] ?? 0)
        }
        incomingArchive.externalProfiles.removeAll { p in
            meta.isTombstoned(kinds: ["profile", "connection"], id: p.id.uuidString, entityUpdatedAt: incomingProfileUpdated[p.id] ?? 0)
        }

        await databases.load()
        await vectorDBs.load()

        // Apply local deletions for newly received tombstones
        for db in databases.profiles where meta.isTombstoned(kinds: ["profile", "connection"], id: db.id.uuidString, entityUpdatedAt: meta.updatedAt(kind: "profile", id: db.id.uuidString)) {
            await databases.remove(db)
        }
        for vdb in vectorDBs.profiles where meta.isTombstoned(kinds: ["profile", "connection"], id: vdb.id.uuidString, entityUpdatedAt: meta.updatedAt(kind: "profile", id: vdb.id.uuidString)) {
            await vectorDBs.remove(vdb)
        }

        var report = try await store.importConnectionArchive(incomingArchive)
        var fullProfileIDMap = report.profileIDMap

        var secretByProfileID: [UUID: String] = [:]
        if let rawSecrets = rawObj["secrets"] as? [String: String] {
            for (acc, val) in rawSecrets where !val.isEmpty && acc.hasPrefix("profile:") && acc.hasSuffix(":password") {
                let inner = String(acc.dropFirst("profile:".count).dropLast(":password".count))
                if let u = UUID(uuidString: inner) {
                    secretByProfileID[u] = val
                } else {
                    secretByProfileID[deterministicCrossUUID(inner)] = val
                }
            }
        }

        var secretsRestored = 0
        let currentSSH = (try? await store.profiles()) ?? []
        for incomingSSH in incomingArchive.profiles {
            if let mappedID = report.sshIDMap[incomingSSH.id],
               let pw = secretByProfileID[incomingSSH.id],
               let targetProfile = currentSSH.first(where: { $0.id == mappedID && $0.authentication == .password }) {
                if (try? await store.save(targetProfile, credential: .password(pw))) != nil {
                    secretsRestored += 1
                }
            }
        }

        // Restore Database profiles + passwords + UUID map
        if !incomingArchive.databases.isEmpty {
            var knownDBs = databases.profiles
            var dbAdditions: [NewJDBCConnection] = []
            for incomingDB in incomingArchive.databases {
                if incomingDB.engine == .sqlite && !incomingDB.database.hasPrefix("/") { continue }
                let mappedGroup = incomingDB.groupID.flatMap { report.groupIDMap[$0] }
                let mappedSSH = incomingDB.sshProfileID.flatMap { report.sshIDMap[$0] }
                let candidate = incomingDB.reimported(id: UUID(), groupID: mappedGroup, sshProfileID: mappedSSH)
                if let dup = knownDBs.first(where: {
                    $0.engine == candidate.engine && $0.name == candidate.name
                        && $0.host.caseInsensitiveCompare(candidate.host) == .orderedSame
                        && $0.port == candidate.port && $0.database == candidate.database
                        && $0.user == candidate.user
                }) {
                    fullProfileIDMap[incomingDB.id] = dup.id
                    report.skippedDuplicates += 1
                } else {
                    let pw = secretByProfileID[incomingDB.id]
                    if pw != nil { secretsRestored += 1 }
                    knownDBs.append(candidate)
                    fullProfileIDMap[incomingDB.id] = candidate.id
                    dbAdditions.append(NewJDBCConnection(profile: candidate, password: pw))
                }
            }
            if !dbAdditions.isEmpty {
                try await databases.importConnections(dbAdditions)
                report.importedDatabases = dbAdditions.count
            }
        }

        // Restore VectorDB profiles + secrets + UUID map
        if !incomingArchive.vectorDBs.isEmpty {
            var knownVDBs = vectorDBs.profiles
            for incomingVDB in incomingArchive.vectorDBs {
                let mappedGroup = incomingVDB.groupID.flatMap { report.groupIDMap[$0] }
                let mappedSSH = incomingVDB.sshProfileID.flatMap { report.sshIDMap[$0] }
                let candidate = incomingVDB.reimported(id: UUID(), groupID: mappedGroup, sshProfileID: mappedSSH)
                if let dup = knownVDBs.first(where: {
                    $0.engine == candidate.engine && $0.name == candidate.name
                        && $0.host.caseInsensitiveCompare(candidate.host) == .orderedSame
                        && $0.port == candidate.port
                }) {
                    fullProfileIDMap[incomingVDB.id] = dup.id
                    report.skippedDuplicates += 1
                } else {
                    let sec = secretByProfileID[incomingVDB.id]
                    try await vectorDBs.save(candidate, secret: sec, removeSecret: false)
                    if sec != nil { secretsRestored += 1 }
                    knownVDBs.append(candidate)
                    fullProfileIDMap[incomingVDB.id] = candidate.id
                    report.importedVectorDBs += 1
                }
            }
        }

        let currentServices = (try? await store.serviceProfiles()) ?? []
        for incomingSvc in incomingArchive.services {
            if let pw = secretByProfileID[incomingSvc.id],
               let mappedID = fullProfileIDMap[incomingSvc.id],
               let targetSvc = currentServices.first(where: { $0.id == mappedID }) {
                if (try? await store.saveServiceProfile(targetSvc, editing: targetSvc, password: .replace(pw))) != nil {
                    secretsRestored += 1
                }
            }
        }
        let currentRDP = (try? await store.rdpProfiles()) ?? []
        for incomingRDP in incomingArchive.rdpProfiles {
            if let pw = secretByProfileID[incomingRDP.id],
               let mappedID = fullProfileIDMap[incomingRDP.id],
               let targetRDP = currentRDP.first(where: { $0.id == mappedID }) {
                if (try? await store.saveRDPPassword(pw, for: targetRDP)) != nil {
                    secretsRestored += 1
                }
            }
        }

        // Apply EnvironmentAssignments FIRST, then remap every old UUID -> new UUID so PROD labels, pins & tags NEVER vanish!
        if let envB64 = extraState?.environmentAssignmentsBase64, let envBytes = Data(base64Encoded: envB64) {
            try? EnvironmentContextStore.shared.importAssignmentsData(envBytes, merge: true)
        }
        for (oldGID, newGID) in report.groupIDMap where oldGID != newGID {
            EnvironmentContextStore.shared.copyAssignments(from: oldGID, to: newGID, isGroup: true)
        }
        for (oldPID, newPID) in fullProfileIDMap where oldPID != newPID {
            EnvironmentContextStore.shared.copyAssignments(from: oldPID, to: newPID, isGroup: false)
            meta.copyMetadata(from: oldPID, to: newPID, notifySync: false)
        }
        incomingArchive.applyRestoredMetadata(groupIDMap: report.groupIDMap, profileIDMap: fullProfileIDMap)

        // LWW + Tombstone merge for Command Snippets
        var snippetsRestored = 0
        if let rawSnippets = rawObj["snippets"] as? [[String: Any]] {
            for item in rawSnippets {
                let rawID = (item["id"] as? String) ?? ""
                let id = UUID(uuidString: rawID) ?? UUID()
                let incTS = (item["updatedAt"] as? NSNumber)?.uint64Value ?? 0
                if meta.isTombstoned(kinds: ["snippet"], id: id.uuidString, entityUpdatedAt: incTS) { continue }
                let name = ((item["name"] as? String) ?? (item["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let cmd = ((item["command"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cmd.isEmpty else { continue }
                if let existing = TerminalSnippetStore.shared.items.first(where: { $0.id == id }) {
                    let locTS = meta.updatedAt(kind: "snippet", id: existing.id.uuidString)
                    guard incTS >= locTS else { continue }
                } else if TerminalSnippetStore.shared.items.contains(where: { $0.command == cmd }) {
                    continue
                }
                TerminalSnippetStore.shared.save(TerminalSnippetItem(id: id, title: name.isEmpty ? String(cmd.prefix(32)) : name, command: cmd))
                if incTS > 0 { meta.noteEntityUpdated(kind: "snippet", id: id.uuidString, at: incTS, notifySync: false) }
                snippetsRestored += 1
            }
        }

        // Saved SQL Queries (top-level `savedSqlQueries` or `extraState.savedQueriesBase64`)
        var queriesRestored = 0
        let beforeQueries = DatabaseSavedQueriesStore.shared.savedQueries.count
        if let sqlB64 = extraState?.savedQueriesBase64, let sqlBytes = Data(base64Encoded: sqlB64) {
            try? DatabaseSavedQueriesStore.shared.importSavedQueriesData(sqlBytes, merge: true)
        } else if let topSQL = rawObj["savedSqlQueries"],
                  JSONSerialization.isValidJSONObject(topSQL),
                  let sqlBytes = try? JSONSerialization.data(withJSONObject: topSQL) {
            try? DatabaseSavedQueriesStore.shared.importSavedQueriesData(sqlBytes, merge: true)
        }
        queriesRestored = max(0, DatabaseSavedQueriesStore.shared.savedQueries.count - beforeQueries)

        // LWW + Tombstone merge for APILibrary (`apiCollections` & `apiEnvironments`)
        var apiCollectionsRestored = 0
        if let rawEnvs = rawObj["apiEnvironments"],
           JSONSerialization.isValidJSONObject(rawEnvs),
           let envData = try? JSONSerialization.data(withJSONObject: rawEnvs),
           let decodedEnvs = try? JSONDecoder().decode([APIEnvironment].self, from: envData) {
            for envItem in decodedEnvs where !meta.isTombstoned(kinds: ["api_environment", "apienvironment"], id: envItem.id.uuidString) {
                if APILibrary.shared.environment(envItem.id) == nil {
                    try? APILibrary.shared.saveEnvironment(envItem)
                }
            }
        }
        if let rawColls = rawObj["apiCollections"],
           JSONSerialization.isValidJSONObject(rawColls),
           let collData = try? JSONSerialization.data(withJSONObject: rawColls),
           let decodedColls = try? JSONDecoder().decode([APICollection].self, from: collData) {
            for coll in decodedColls where !meta.isTombstoned(kinds: ["api_collection", "apicollection"], id: coll.id.uuidString) {
                if APILibrary.shared.collection(coll.id) == nil {
                    try? APILibrary.shared.importCollection(coll)
                    apiCollectionsRestored += 1
                }
            }
        }

        // LWW + Tombstone merge for SavedWorkspaces (`extraState.savedWorkspacesBase64` or top-level `workspaces`)
        var workspacesRestored = 0
        var incomingWorkspaces: [SavedWorkspace] = []
        if let wsB64 = extraState?.savedWorkspacesBase64,
           let wsBytes = Data(base64Encoded: wsB64),
           let decoded = try? JSONDecoder().decode([SavedWorkspace].self, from: wsBytes) {
            incomingWorkspaces = decoded
        } else if let rawWS = rawObj["workspaces"],
                  JSONSerialization.isValidJSONObject(rawWS),
                  let wsBytes = try? JSONSerialization.data(withJSONObject: rawWS),
                  let decoded = try? JSONDecoder().decode([SavedWorkspace].self, from: wsBytes) {
            incomingWorkspaces = decoded
        }
        if !incomingWorkspaces.isEmpty {
            let localWS = (try? await store.savedWorkspaces()) ?? []
            let localByID = Dictionary(uniqueKeysWithValues: localWS.map { ($0.id, $0) })
            for ws in incomingWorkspaces {
                let incTS = UInt64(max(0, ws.updatedAt ?? 0))
                if meta.isTombstoned(kinds: ["workspace"], id: ws.id.uuidString, entityUpdatedAt: incTS) { continue }
                if let existing = localByID[ws.id] {
                    let locTS = meta.updatedAt(kind: "workspace", id: existing.id.uuidString)
                    guard incTS > locTS else { continue }
                }
                if (try? await store.upsertImportedWorkspace(ws)) != nil {
                    if incTS > 0 { meta.noteEntityUpdated(kind: "workspace", id: ws.id.uuidString, at: incTS, notifySync: false) }
                    workspacesRestored += 1
                }
            }
        }

        // Merge Managed SSH Vault Keys (`sshVaultKeys`, `extraState.sshVaultKeys`, or `managedSshKeys`)
        var sshKeysRestored = 0
        let existingFingerprints = Set(SSHKeyVault.shared.entries.map(\.fingerprint))
        var candidateKeys: [(name: String, pem: String)] = []
        if let rawVault = rawObj["sshVaultKeys"],
           JSONSerialization.isValidJSONObject(rawVault),
           let vaultBytes = try? JSONSerialization.data(withJSONObject: rawVault),
           let cpKeys = try? JSONDecoder().decode([CrossPlatformSSHVaultKey].self, from: vaultBytes),
           !cpKeys.isEmpty {
            candidateKeys = cpKeys.map { ($0.name, $0.privateKeyPem) }
        } else if let macKeys = extraState?.sshVaultKeys, !macKeys.isEmpty {
            candidateKeys = macKeys.map { ($0.name, $0.pem) }
        } else if let winKeys = rawObj["managedSshKeys"] as? [String: String] {
            candidateKeys = winKeys.map { ("Synced Key \($0.key.prefix(8))", $0.value) }
        }
        for candidate in candidateKeys where !candidate.pem.isEmpty {
            var pemData = Data(candidate.pem.utf8)
            defer { pemData.resetBytes(in: 0..<pemData.count) }
            if let entry = try? await SSHKeyVault.shared.importPrivateKeyBytes(name: candidate.name, rawKey: pemData, passphrase: "") {
                if existingFingerprints.contains(entry.fingerprint) {
                    try? SSHKeyVault.shared.remove(id: entry.id)
                } else {
                    sshKeysRestored += 1
                }
            }
        }

        await databases.refreshSSHHosts()

        return RestoreSummary(
            connectionsImported: report.totalImportedConnections,
            groupsCreated: report.createdGroups,
            groupsReused: report.reusedGroups,
            secretsRestored: secretsRestored,
            snippetsRestored: snippetsRestored,
            savedQueriesRestored: queriesRestored,
            sshKeysRestored: sshKeysRestored,
            apiCollectionsRestored: apiCollectionsRestored,
            workspacesRestored: workspacesRestored,
            tombstonesMerged: mergedTombstones.count,
            skippedDuplicates: report.skippedDuplicates
        )
    }

    // MARK: - Cross-Platform Profile Builder (`envTier`, `projectRole`, `pinned`, `tags`, `updatedAt`)

    private static func deterministicCrossUUID(_ raw: String) -> UUID {
        let digest = Array(SHA256.hash(data: Data("FastShell.connections.id:\(raw.trimmingCharacters(in: .whitespacesAndNewlines))".utf8)))
        let bytes: uuid_t = (
            digest[0], digest[1], digest[2], digest[3], digest[4], digest[5],
            (digest[6] & 0x0f) | 0x40, digest[7],
            (digest[8] & 0x3f) | 0x80, digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]
        )
        return UUID(uuid: bytes)
    }

    @MainActor
    private static func decorateCrossPlatform(_ prof: inout CrossPlatformProfile, uuid: UUID, nowSecs: UInt64) {
        let env = EnvironmentContextStore.shared
        let meta = ConnectionMetadataStore.shared
        if let tier = env.directTier(forConnection: uuid) {
            prof.options["envTier"] = tier.rawValue
        }
        if let role = env.projectRole(forConnection: uuid), !role.isEmpty {
            prof.options["projectRole"] = role
        }
        prof.pinned = meta.isPinned(uuid)
        prof.tags = meta.tags(for: uuid)
        let ts = meta.updatedAt(kind: "profile", id: uuid.uuidString)
        prof.updatedAt = ts > 0 ? ts : nowSecs
    }

    @MainActor
    private static func buildCrossPlatformProfiles(from archive: ConnectionArchive, nowSecs: UInt64) -> [CrossPlatformProfile] {
        var out: [CrossPlatformProfile] = []
        for p in archive.profiles {
            let auth: String = switch p.authentication {
            case .password: "password"
            case .key: "privateKey"
            case .agent: "agent"
            case .interactive: "keyboardInteractive"
            }
            var cp = CrossPlatformProfile(
                id: p.id.uuidString, name: p.name, groupId: p.groupID?.uuidString, icon: p.icon.rawValue,
                kind: "ssh", host: p.host, port: p.port, user: p.user, authMode: auth
            )
            decorateCrossPlatform(&cp, uuid: p.id, nowSecs: nowSecs)
            out.append(cp)
        }
        for db in archive.databases {
            var cp = CrossPlatformProfile(
                id: db.id.uuidString, name: db.name, groupId: db.groupID?.uuidString, icon: db.icon.rawValue,
                kind: "database", engine: db.engine.rawValue.lowercased(), host: db.host, port: db.port,
                user: db.user, database: db.database, filePath: db.engine == .sqlite ? db.database : "",
                sshTunnelProfileId: db.sshProfileID?.uuidString ?? ""
            )
            decorateCrossPlatform(&cp, uuid: db.id, nowSecs: nowSecs)
            out.append(cp)
        }
        for svc in archive.services {
            var cp = CrossPlatformProfile(
                id: svc.id.uuidString, name: svc.name, groupId: svc.groupID?.uuidString, icon: svc.icon.rawValue,
                kind: svc.kind.rawValue, host: svc.host, port: svc.port, user: svc.user,
                tlsMode: svc.transport.encrypted ? "verify" : "plain",
                sshTunnelProfileId: svc.sshProfileID?.uuidString ?? ""
            )
            decorateCrossPlatform(&cp, uuid: svc.id, nowSecs: nowSecs)
            out.append(cp)
        }
        for vdb in archive.vectorDBs {
            var cp = CrossPlatformProfile(
                id: vdb.id.uuidString, name: vdb.name, groupId: vdb.groupID?.uuidString, icon: vdb.icon.rawValue,
                kind: "vectordb", engine: vdb.engine.rawValue.lowercased(), host: vdb.host, port: vdb.port,
                user: vdb.username, database: vdb.database,
                sshTunnelProfileId: vdb.sshProfileID?.uuidString ?? ""
            )
            decorateCrossPlatform(&cp, uuid: vdb.id, nowSecs: nowSecs)
            out.append(cp)
        }
        for rdp in archive.rdpProfiles {
            var cp = CrossPlatformProfile(
                id: rdp.id.uuidString, name: rdp.name, groupId: rdp.groupID?.uuidString, icon: rdp.icon.rawValue,
                kind: "rdp", host: rdp.host, port: rdp.port, user: rdp.user,
                sshTunnelProfileId: rdp.sshProfileID?.uuidString ?? "",
                options: rdp.domain.isEmpty ? [:] : ["domain": rdp.domain]
            )
            decorateCrossPlatform(&cp, uuid: rdp.id, nowSecs: nowSecs)
            out.append(cp)
        }
        return out
    }
}
