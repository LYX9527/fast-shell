import CryptoKit
import Foundation
import WorkbenchConnectors

extension ConnectionArchive {
    // MARK: - Windows FastShell.connections v2 Cross-Platform Compatibility

    static func isCrossPlatformEnvelope(_ object: [String: Any]) -> Bool {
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

    static func decodeCrossPlatformObject(_ root: [String: Any], rawBytes: Data?) throws -> Self {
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
