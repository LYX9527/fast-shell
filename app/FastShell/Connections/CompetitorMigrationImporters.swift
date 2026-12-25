import Foundation
import WorkbenchConnectors

enum CompetitorImportSource: String, CaseIterable, Identifiable, Sendable {
    case xshell
    case finalShell
    case termius
    case secureCRT
    case dbeaver
    case anotherRDM

    var id: String { rawValue }

    var title: String {
        switch self {
        case .xshell: "Xshell (.xsh)"
        case .finalShell: "FinalShell (*_connect_config.json)"
        case .termius: "Termius (JSON / CSV)"
        case .secureCRT: "SecureCRT (.ini / .xml)"
        case .dbeaver: "DBeaver (data-sources.json)"
        case .anotherRDM: "AnotherRedisDesktopManager (JSON)"
        }
    }
}

struct CompetitorImportedEntry: Identifiable, Sendable {
    enum Payload: Sendable {
        case ssh(ConnectionProfile, password: String?)
        case telnet(ExternalConnectionProfile)
        case database(JDBCProfile, password: String?, sshTunnel: CompetitorSSHTunnel?)
        case redis(ServiceProfile, password: String?, sshTunnel: CompetitorSSHTunnel?)
    }

    let id = UUID()
    let name: String
    let categoryLabel: String
    let endpointSummary: String
    var groupPath: [String] = []
    let payload: Payload
}

struct CompetitorSSHTunnel: Sendable {
    let host: String
    let port: UInt16
    let user: String
    let password: String?
}

enum CompetitorMigrationImporters {
    static let maxInputBytes = 4 * 1024 * 1024

    static func parse(
        _ data: Data,
        fileName: String,
        fileURL: URL? = nil,
        as source: CompetitorImportSource,
        localUser: String
    ) throws -> [CompetitorImportedEntry] {
        guard data.count <= maxInputBytes else {
            throw ProfileValidation(message: WorkbenchLocalization.string("导入文件超过 4 MiB 上限。"))
        }
        switch source {
        case .xshell:
            return try parseXshell(data, fileName: fileName, localUser: localUser)
        case .finalShell:
            return try parseFinalShell(data, fileName: fileName, localUser: localUser)
        case .termius:
            return try parseTermius(data, localUser: localUser)
        case .secureCRT:
            return try parseSecureCRT(data, fileName: fileName, localUser: localUser)
        case .dbeaver:
            let creds = fileURL.map(CompetitorCryptoDecoders.loadSiblingDBeaverCredentials) ?? [:]
            return try parseDBeaver(data, credentialsMap: creds)
        case .anotherRDM:
            return try parseAnotherRDM(data)
        }
    }

    /// Collects and auto-detects dropped files or folders across `.fsbackup`, `.ncx`, OpenSSH, FastShell JSON, and all 6 competitors.
    enum AutoDetectedDrop {
        case fsbackup(Data)
        case navicat([NavicatConfigImport.Entry])
        case fastShellArchive(ConnectionArchive)
        case openSSH(Data, OpenSSHConfigImport.Preview)
        case competitors([CompetitorImportedEntry])
    }

    static func autoDetectAndParseDroppedURLs(_ urls: [URL], localUser: String) throws -> AutoDetectedDrop {
        var candidateFiles: [URL] = []
        let fm = FileManager.default
        for root in urls.prefix(64) {
            let scoped = root.startAccessingSecurityScopedResource()
            defer { if scoped { root.stopAccessingSecurityScopedResource() } }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let dbeaverDirect = root.appendingPathComponent("data-sources.json")
                let dbeaverNested = root.appendingPathComponent(".dbeaver/data-sources.json")
                if fm.fileExists(atPath: dbeaverDirect.path) {
                    candidateFiles.append(dbeaverDirect)
                    continue
                } else if fm.fileExists(atPath: dbeaverNested.path) {
                    candidateFiles.append(dbeaverNested)
                    continue
                }
                if let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
                    for case let fileURL as URL in enumerator {
                        let ext = fileURL.pathExtension.lowercased()
                        let name = fileURL.lastPathComponent.lowercased()
                        if ["xsh", "ini", "xml", "json", "ncx", "csv", "fsbackup"].contains(ext) || name == "config" {
                            if name == "credentials-config.json" || name.hasSuffix("_folder_config.json") { continue }
                            candidateFiles.append(fileURL)
                            if candidateFiles.count >= 256 { break }
                        }
                    }
                }
            } else {
                candidateFiles.append(root)
            }
        }
        guard let first = candidateFiles.first else {
            throw ProfileValidation(message: WorkbenchLocalization.string("未在拖入的路径中找到可识别的配置文件。"))
        }

        if candidateFiles.count == 1 {
            let ext = first.pathExtension.lowercased()
            let lowerName = first.lastPathComponent.lowercased()
            if ext == "fsbackup" {
                let bytes = try readSelectedConnectionFile(first, cap: EncryptedBackupArchive.maxEnvelopeBytes)
                return .fsbackup(bytes)
            }
            if ext == "ncx" {
                let bytes = try readSelectedConnectionFile(first, cap: NavicatConfigImport.maxBytes)
                return .navicat(try NavicatConfigImport.parse(bytes))
            }
            let bytes = try readSelectedConnectionFile(first, cap: maxInputBytes)
            if let env = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
               (env["magic"] as? String) == EncryptedBackupArchive.magic {
                return .fsbackup(bytes)
            }
            if lowerName == "data-sources.json" {
                let creds = CompetitorCryptoDecoders.loadSiblingDBeaverCredentials(beside: first)
                return .competitors(try parseDBeaver(bytes, credentialsMap: creds))
            }
            if let arch = try? ConnectionArchive.decode(bytes), arch.totalConnectionCount > 0 {
                return .fastShellArchive(arch)
            }
            if lowerName == "config" || lowerName.contains("ssh_config") {
                if let sshPreview = try? OpenSSHConfigImport.parse(bytes), !sshPreview.hosts.isEmpty {
                    return .openSSH(bytes, sshPreview)
                }
            }
        }

        var mergedCompetitors: [CompetitorImportedEntry] = []
        for fileURL in candidateFiles.prefix(256) {
            guard let bytes = try? readSelectedConnectionFile(fileURL, cap: maxInputBytes) else { continue }
            let ext = fileURL.pathExtension.lowercased()
            let fname = fileURL.lastPathComponent
            let lower = fname.lowercased()

            if lower == "data-sources.json",
               let items = try? parseDBeaver(bytes, credentialsMap: CompetitorCryptoDecoders.loadSiblingDBeaverCredentials(beside: fileURL)) {
                mergedCompetitors += items
            } else if ext == "xsh", let items = try? parseXshell(bytes, fileName: fname, localUser: localUser) {
                mergedCompetitors += items
            } else if ext == "ini" || ext == "xml", let items = try? parseSecureCRT(bytes, fileName: fname, localUser: localUser) {
                mergedCompetitors += items
            } else if lower.contains("connect_config") || lower.contains("finalshell"),
                      let items = try? parseFinalShell(bytes, fileName: fname, localUser: localUser), !items.isEmpty {
                mergedCompetitors += items
            } else if let items = try? parseFinalShell(bytes, fileName: fname, localUser: localUser), !items.isEmpty {
                mergedCompetitors += items
            } else if let items = try? parseTermius(bytes, localUser: localUser), !items.isEmpty {
                mergedCompetitors += items
            } else if let items = try? parseAnotherRDM(bytes), !items.isEmpty {
                mergedCompetitors += items
            } else if let sshPreview = try? OpenSSHConfigImport.parse(bytes), !sshPreview.hosts.isEmpty, candidateFiles.count == 1 {
                return .openSSH(bytes, sshPreview)
            }
        }

        guard !mergedCompetitors.isEmpty else {
            throw ProfileValidation(message: WorkbenchLocalization.string("未能从拖入的文件或目录中自动识别连接格式。"))
        }
        return .competitors(mergedCompetitors)
    }

    // MARK: - 1. Xshell (.xsh)

    private static func parseXshell(_ data: Data, fileName: String, localUser: String) throws -> [CompetitorImportedEntry] {
        let text = decodeFlexibleText(data)
        var sections: [String: [String: String]] = [:]
        var currentSection = ""
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix(";"), !line.hasPrefix("#") else { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                currentSection = String(line.dropFirst().dropLast()).uppercased()
                continue
            }
            if let eq = line.firstIndex(of: "=") {
                let k = line[..<eq].trimmingCharacters(in: .whitespaces).uppercased()
                let v = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                sections[currentSection, default: [:]][k] = v
            }
        }
        let conn = sections["CONNECTION"] ?? [:]
        let auth = sections["CONNECTION:AUTHENTICATION"] ?? [:]
        guard let rawHost = conn["HOST"], !rawHost.isEmpty else {
            throw ProfileValidation(message: WorkbenchLocalization.string("Xshell (.xsh) 文件缺少 [CONNECTION] Host 字段。"))
        }
        let baseName = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
        let port = UInt16(conn["PORT"] ?? "") ?? 22
        let proto = (conn["PROTOCOL"] ?? "SSH").uppercased()
        let user = (auth["USERNAME"] ?? "").isEmpty ? localUser : auth["USERNAME"]!
        let method = (auth["METHOD"] ?? "").uppercased()

        if proto == "TELNET" {
            let ext = try ExternalConnectionProfile(
                id: UUID(),
                kind: .telnet,
                name: baseName.isEmpty ? rawHost : baseName,
                host: rawHost,
                port: port == 22 ? 23 : port,
                user: "",
                device: "",
                baud: 0
            ).validated()
            return [CompetitorImportedEntry(name: ext.name, categoryLabel: "Telnet", endpointSummary: ext.address, payload: .telnet(ext))]
        }

        var draft = ProfileDraft()
        draft.name = baseName.isEmpty ? rawHost : baseName
        draft.host = rawHost
        draft.port = String(port)
        draft.user = user
        draft.authentication = method.contains("PUBLICKEY") ? .key : .password
        let profile = try draft.validated()
        return [CompetitorImportedEntry(name: profile.name, categoryLabel: "SSH", endpointSummary: profile.address, payload: .ssh(profile, password: nil))]
    }

    // MARK: - 2. FinalShell (*_connect_config.json)

    private static func parseFinalShell(_ data: Data, fileName: String, localUser: String) throws -> [CompetitorImportedEntry] {
        let obj = try JSONSerialization.jsonObject(with: data)
        let dicts: [[String: Any]]
        if let single = obj as? [String: Any] {
            if let list = single["connections"] as? [[String: Any]] { dicts = list }
            else { dicts = [single] }
        } else if let array = obj as? [[String: Any]] {
            dicts = array
        } else {
            throw ProfileValidation(message: WorkbenchLocalization.string("无法解析 FinalShell JSON 配置文件。"))
        }

        var entries: [CompetitorImportedEntry] = []
        let fallbackName = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "_connect_config", with: "")

        for dict in dicts {
            guard let host = (dict["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !host.isEmpty else { continue }
            let rawName = (dict["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = rawName.isEmpty ? (fallbackName.isEmpty ? host : fallbackName) : rawName
            let port = (dict["port"] as? NSNumber)?.uint16Value ?? UInt16((dict["port"] as? String) ?? "") ?? 22
            let user = ((dict["user_name"] as? String) ?? (dict["userName"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            let authType = (dict["authentication_type"] as? NSNumber)?.intValue ?? 1
            let rawPassword = ((dict["password"] as? String) ?? (dict["secret"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let decryptedPw = CompetitorCryptoDecoders.decryptFinalShellPassword(rawPassword) ?? (rawPassword.isEmpty ? nil : nil)

            var draft = ProfileDraft()
            draft.name = String(name.prefix(120))
            draft.host = host
            draft.port = String(port > 0 ? port : 22)
            draft.user = user.isEmpty ? localUser : user
            draft.authentication = (authType == 2 && decryptedPw == nil) ? .key : .password
            if let profile = try? draft.validated() {
                entries.append(CompetitorImportedEntry(name: profile.name, categoryLabel: decryptedPw != nil ? "SSH (已解密密码)" : "SSH", endpointSummary: profile.address, payload: .ssh(profile, password: decryptedPw)))
            }
        }
        return entries
    }

    // MARK: - 3. Termius (JSON / CSV)

    private static func parseTermius(_ data: Data, localUser: String) throws -> [CompetitorImportedEntry] {
        if let obj = try? JSONSerialization.jsonObject(with: data) {
            let list: [[String: Any]]
            if let dict = obj as? [String: Any] {
                list = (dict["hosts"] as? [[String: Any]]) ?? (dict["items"] as? [[String: Any]]) ?? []
            } else if let arr = obj as? [[String: Any]] {
                list = arr
            } else {
                list = []
            }
            var groupByID: [String: (name: String, parent: String?)] = [:]
            if let dict = obj as? [String: Any], let groups = dict["groups"] as? [[String: Any]] {
                for g in groups {
                    let gid = (g["id"] as? String) ?? (g["id"] as? NSNumber)?.stringValue ?? ""
                    let gname = ((g["label"] as? String) ?? (g["name"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
                    let pid = (g["parent_group_id"] as? String) ?? (g["parentId"] as? String)
                    if !gid.isEmpty && !gname.isEmpty { groupByID[gid] = (gname, pid) }
                }
            }
            func resolveGroupPath(_ rawID: String?) -> [String] {
                var path: [String] = []
                var cur = rawID
                var guardDepth = 0
                while let id = cur, let node = groupByID[id], guardDepth < 5 {
                    path.insert(node.name, at: 0)
                    cur = node.parent
                    guardDepth += 1
                }
                return path
            }

            var out: [CompetitorImportedEntry] = []
            for item in list {
                let host = ((item["address"] as? String) ?? (item["hostname"] as? String) ?? (item["host"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !host.isEmpty else { continue }
                let label = ((item["label"] as? String) ?? (item["name"] as? String) ?? host)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let sshConfig = item["ssh_config"] as? [String: Any]
                let port = (item["port"] as? NSNumber)?.uint16Value
                    ?? (sshConfig?["port"] as? NSNumber)?.uint16Value
                    ?? UInt16((item["port"] as? String) ?? "")
                    ?? 22
                let user = ((item["username"] as? String) ?? (sshConfig?["username"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
                let password = ((item["password"] as? String) ?? (sshConfig?["password"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let gid = (item["group_id"] as? String) ?? (item["group"] as? String)
                var grpPath = resolveGroupPath(gid)
                if grpPath.isEmpty, let directGroup = (item["group_name"] as? String) ?? (item["group"] as? String),
                   !directGroup.isEmpty, groupByID[directGroup] == nil {
                    grpPath = [directGroup]
                }
                var draft = ProfileDraft()
                draft.name = String((label.isEmpty ? host : label).prefix(120))
                draft.host = host
                draft.port = String(port > 0 ? port : 22)
                draft.user = user.isEmpty ? localUser : user
                if let profile = try? draft.validated() {
                    out.append(CompetitorImportedEntry(
                        name: profile.name,
                        categoryLabel: password.isEmpty ? "SSH" : "SSH (含密码)",
                        endpointSummary: profile.address,
                        groupPath: grpPath,
                        payload: .ssh(profile, password: password.isEmpty ? nil : password)
                    ))
                }
            }
            return out
        }

        // Fallback: Termius CSV (Label,Address,Port,Username / Hostname,...)
        let text = decodeFlexibleText(data)
        let rows = DatabaseClipboardGrid.parseTSV(text.replacingOccurrences(of: ",", with: "\t"))
        guard rows.count >= 2 else {
            throw ProfileValidation(message: WorkbenchLocalization.string("无法识别 Termius JSON 或 CSV 格式。"))
        }
        let header = rows[0].map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let hostIdx = header.firstIndex(where: { ["address", "host", "hostname", "ip"].contains($0) }) ?? 1
        let labelIdx = header.firstIndex(where: { ["label", "name", "title"].contains($0) }) ?? 0
        let portIdx = header.firstIndex(where: { $0 == "port" })
        let userIdx = header.firstIndex(where: { ["username", "user", "login"].contains($0) })
        let passIdx = header.firstIndex(where: { ["password", "pass", "secret"].contains($0) })
        let groupIdx = header.firstIndex(where: { ["group", "groups", "folder"].contains($0) })

        var out: [CompetitorImportedEntry] = []
        for r in rows.dropFirst() where r.indices.contains(hostIdx) {
            let host = r[hostIdx].trimmingCharacters(in: .whitespaces)
            guard !host.isEmpty else { continue }
            let label = r.indices.contains(labelIdx) ? r[labelIdx].trimmingCharacters(in: .whitespaces) : host
            let port = portIdx.flatMap { r.indices.contains($0) ? UInt16(r[$0].trimmingCharacters(in: .whitespaces)) : nil } ?? 22
            let user = userIdx.flatMap { r.indices.contains($0) ? r[$0].trimmingCharacters(in: .whitespaces) : nil } ?? ""
            let pass = passIdx.flatMap { r.indices.contains($0) ? r[$0].trimmingCharacters(in: .whitespaces) : nil } ?? ""
            let grp = groupIdx.flatMap { r.indices.contains($0) ? r[$0].trimmingCharacters(in: .whitespaces) : nil } ?? ""
            var draft = ProfileDraft()
            draft.name = label.isEmpty ? host : label
            draft.host = host
            draft.port = String(port)
            draft.user = user.isEmpty ? localUser : user
            if let profile = try? draft.validated() {
                out.append(CompetitorImportedEntry(
                    name: profile.name,
                    categoryLabel: pass.isEmpty ? "SSH" : "SSH (含密码)",
                    endpointSummary: profile.address,
                    groupPath: grp.isEmpty ? [] : grp.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) },
                    payload: .ssh(profile, password: pass.isEmpty ? nil : pass)
                ))
            }
        }
        return out
    }

    // MARK: - 4. SecureCRT (.ini / .xml)

    private static func parseSecureCRT(_ data: Data, fileName: String, localUser: String) throws -> [CompetitorImportedEntry] {
        let text = decodeFlexibleText(data)
        if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") {
            return parseSecureCRTXML(data, localUser: localUser)
        }
        // VanDyke .ini format: S:"Hostname"=10.0.0.1, D:"[SSH2] Port"=00000016 (hex!)
        var values: [String: String] = [:]
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let quoteStart = line.firstIndex(of: "\""),
                  let eqIdx = line.firstIndex(of: "="), quoteStart < eqIdx else { continue }
            let keySlice = line[line.index(after: quoteStart)..<eqIdx].replacingOccurrences(of: "\"", with: "")
            let val = line[line.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
            values[keySlice.uppercased()] = val
        }
        guard let host = values["HOSTNAME"], !host.isEmpty else {
            throw ProfileValidation(message: WorkbenchLocalization.string("SecureCRT 配置文件中未找到 Hostname 字段。"))
        }
        let baseName = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
        let proto = (values["PROTOCOL NAME"] ?? "SSH2").uppercased()
        let hexPort = values["[SSH2] PORT"] ?? values["PORT"] ?? "00000016"
        let port = UInt16(hexPort, radix: 16) ?? UInt16(hexPort) ?? (proto.contains("TELNET") ? 23 : 22)
        let user = (values["USERNAME"] ?? "").isEmpty ? localUser : values["USERNAME"]!

        if proto.contains("TELNET") {
            let ext = try ExternalConnectionProfile(
                id: UUID(), kind: .telnet, name: baseName.isEmpty ? host : baseName,
                host: host, port: port, user: "", device: "", baud: 0
            ).validated()
            return [CompetitorImportedEntry(name: ext.name, categoryLabel: "Telnet", endpointSummary: ext.address, payload: .telnet(ext))]
        }
        var draft = ProfileDraft()
        draft.name = baseName.isEmpty ? host : baseName
        draft.host = host
        draft.port = String(port)
        draft.user = user
        let profile = try draft.validated()
        return [CompetitorImportedEntry(name: profile.name, categoryLabel: "SSH", endpointSummary: profile.address, payload: .ssh(profile, password: nil))]
    }

    private static func parseSecureCRTXML(_ data: Data, localUser: String) -> [CompetitorImportedEntry] {
        let rawText = decodeFlexibleText(data)
        let lowerProbe = rawText.lowercased()
        guard !lowerProbe.contains("<!doctype"), !lowerProbe.contains("<!entity"),
              let xmlDoc = try? XMLDocument(data: data, options: []),
              let root = xmlDoc.rootElement() else { return [] }

        var entries: [CompetitorImportedEntry] = []
        func walk(_ el: XMLElement, path: [String]) {
            let keyName = (el.attribute(forName: "name")?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
            if keyName.caseInsensitiveCompare("Default") == .orderedSame { return }
            var strMap: [String: String] = [:]
            var dwordMap: [String: Int] = [:]
            for child in el.elements(forName: "string") {
                if let k = child.attribute(forName: "name")?.stringValue {
                    strMap[k.uppercased()] = (child.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            for child in el.elements(forName: "dword") {
                if let k = child.attribute(forName: "name")?.stringValue,
                   let rawVal = child.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    if let v = Int(rawVal) ?? Int(rawVal, radix: 16) {
                        dwordMap[k.uppercased()] = v
                    }
                }
            }
            if let host = strMap["HOSTNAME"], !host.isEmpty, !keyName.isEmpty {
                let proto = (strMap["PROTOCOL NAME"] ?? "SSH2").uppercased()
                let port = UInt16(clamping: dwordMap["[SSH2] PORT"] ?? dwordMap["PORT"] ?? (proto.contains("TELNET") ? 23 : 22))
                let user = (strMap["USERNAME"] ?? "").isEmpty ? localUser : strMap["USERNAME"]!
                let hasIdentity = !(strMap["IDENTITY FILENAME V2"] ?? strMap["IDENTITY FILENAME"] ?? "").isEmpty
                if proto.contains("TELNET"),
                   let ext = try? ExternalConnectionProfile(id: UUID(), kind: .telnet, name: keyName, host: host, port: port > 0 ? port : 23, user: "", device: "", baud: 0).validated() {
                    entries.append(CompetitorImportedEntry(name: ext.name, categoryLabel: "Telnet", endpointSummary: ext.address, groupPath: path, payload: .telnet(ext)))
                } else {
                    var draft = ProfileDraft()
                    draft.name = keyName
                    draft.host = host
                    draft.port = String(port > 0 ? port : 22)
                    draft.user = user
                    draft.authentication = hasIdentity ? .key : .password
                    if let profile = try? draft.validated() {
                        entries.append(CompetitorImportedEntry(name: profile.name, categoryLabel: "SSH", endpointSummary: profile.address, groupPath: path, payload: .ssh(profile, password: nil)))
                    }
                }
            }
            let nextPath = (!keyName.isEmpty && keyName.caseInsensitiveCompare("Sessions") != .orderedSame && keyName.caseInsensitiveCompare("VanDyke") != .orderedSame)
                ? (path + [keyName])
                : path
            for childKey in el.elements(forName: "key") {
                walk(childKey, path: nextPath)
            }
        }
        for topKey in root.elements(forName: "key") {
            walk(topKey, path: [])
        }
        return entries
    }

    // MARK: - 5. DBeaver (data-sources.json + sibling credentials-config.json AES-128-CBC)

    private static func parseDBeaver(_ data: Data, credentialsMap: [String: Any] = [:]) throws -> [CompetitorImportedEntry] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let connections = root["connections"] as? [String: Any] else {
            throw ProfileValidation(message: WorkbenchLocalization.string("请选择 DBeaver 的 data-sources.json 文件（需包含 connections 节点）。"))
        }
        var out: [CompetitorImportedEntry] = []
        for (connKey, rawVal) in connections.sorted(by: { $0.key < $1.key }) {
            guard let item = rawVal as? [String: Any],
                  let cfg = item["configuration"] as? [String: Any] else { continue }
            let provider = ((item["provider"] as? String) ?? "").lowercased()
            let driver = ((item["driver"] as? String) ?? "").lowercased()
            let jdbcURL = ((cfg["url"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let tag = "\(provider) \(driver) \(jdbcURL.lowercased())"
            guard let engine = mapDBeaverEngine(tag) else { continue }

            let parsedURL = CompetitorCryptoDecoders.parseJDBCURL(engine: engine, rawURL: jdbcURL)
            let credEntry = credentialsMap[connKey] as? [String: Any]
            let credConn = credEntry?["#connection"] as? [String: Any]

            let name = ((item["name"] as? String) ?? connKey).trimmingCharacters(in: .whitespacesAndNewlines)
            let cfgHost = ((cfg["host"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let host = !cfgHost.isEmpty ? cfgHost : (parsedURL.host.isEmpty ? "127.0.0.1" : parsedURL.host)
            let portStr = (cfg["port"] as? String) ?? (cfg["port"] as? NSNumber)?.stringValue ?? ""
            let port = UInt16(portStr) ?? (parsedURL.port > 0 ? parsedURL.port : (engine.defaultPort(for: engine.defaultTLS) ?? 3306))
            let cfgDB = ((cfg["database"] as? String) ?? (cfg["server"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let dbName = engine == .sqlite
                ? (!parsedURL.filePath.isEmpty ? parsedURL.filePath : cfgDB)
                : (!cfgDB.isEmpty ? cfgDB : parsedURL.database)
            let cfgUser = ((cfg["user"] as? String) ?? (cfg["username"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let credUser = ((credConn?["user"] as? String) ?? (credConn?["userName"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let user = !cfgUser.isEmpty ? cfgUser : credUser
            let dbPassword = (((cfg["password"] as? String) ?? (credConn?["password"] as? String)) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let folderPath = ((item["folder"] as? String) ?? "")
                .split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }

            if engine == .sqlite && !dbName.hasPrefix("/") { continue }

            var tunnel: CompetitorSSHTunnel?
            if let handlers = cfg["handlers"] as? [String: Any],
               let sshCfg = (handlers["ssh_tunnel"] as? [String: Any]) ?? (handlers["ssh-tunnel"] as? [String: Any]),
               (sshCfg["enabled"] as? Bool) == true {
                let props = (sshCfg["properties"] as? [String: Any]) ?? sshCfg
                if let sshHost = (props["host"] as? String) ?? (sshCfg["host"] as? String), !sshHost.isEmpty {
                    let sshPort = (props["port"] as? NSNumber)?.uint16Value ?? UInt16((props["port"] as? String) ?? "") ?? 22
                    let sshCred = (credEntry?["ssh_tunnel"] as? [String: Any])
                        ?? (credEntry?["ssh-tunnel"] as? [String: Any])
                        ?? (credEntry?["network-handler"] as? [String: Any])
                    let sshUser = ((sshCfg["user"] as? String) ?? (props["user"] as? String) ?? (sshCred?["user"] as? String) ?? user)
                    let sshPw = ((sshCfg["password"] as? String) ?? (sshCred?["password"] as? String))
                    tunnel = CompetitorSSHTunnel(host: sshHost, port: sshPort, user: sshUser, password: sshPw)
                }
            }

            let profile = JDBCProfile(
                id: UUID(),
                name: String((name.isEmpty ? host : name).prefix(120)),
                engine: engine,
                host: engine == .sqlite ? "" : host,
                port: engine == .sqlite ? 0 : port,
                database: dbName,
                user: engine == .sqlite ? "" : user,
                tls: engine.defaultTLS,
                groupID: nil,
                trustedCA: nil
            )
            out.append(CompetitorImportedEntry(
                name: profile.name,
                categoryLabel: dbPassword.isEmpty ? engine.title : "\(engine.title) (已解密密码)",
                endpointSummary: profile.address,
                groupPath: folderPath,
                payload: .database(profile, password: dbPassword.isEmpty ? nil : dbPassword, sshTunnel: tunnel)
            ))
        }
        return out
    }

    private static func mapDBeaverEngine(_ tag: String) -> JDBCEngine? {
        if tag.contains("kingbase") { return .kingbase }
        if tag.contains("dameng") || tag.contains(" dm") || tag.hasPrefix("dm ") { return .dm }
        if tag.contains("mariadb") { return .mariadb }
        if tag.contains("mysql") { return .mysql }
        if tag.contains("postgres") || tag.contains("pgsql") { return .postgres }
        if tag.contains("sqlite") { return .sqlite }
        if tag.contains("mssql") || tag.contains("sqlserver") { return .sqlServer }
        if tag.contains("oracle") { return .oracle }
        if tag.contains("clickhouse") { return .clickHouse }
        return nil
    }

    // MARK: - 6. AnotherRedisDesktopManager (JSON)

    private static func parseAnotherRDM(_ data: Data) throws -> [CompetitorImportedEntry] {
        let rawText = decodeFlexibleText(data)
        guard let list = CompetitorCryptoDecoders.decodeAnotherRDMItems(rawText) else {
            throw ProfileValidation(message: WorkbenchLocalization.string("无法解析 AnotherRedisDesktopManager 导出的 JSON 或 Base64 文件。"))
        }

        var out: [CompetitorImportedEntry] = []
        for item in list {
            let host = ((item["host"] as? String) ?? "127.0.0.1").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty else { continue }
            let port = (item["port"] as? NSNumber)?.uint16Value ?? UInt16((item["port"] as? String) ?? "") ?? 6379
            let rawName = ((item["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let password = (item["auth"] as? String) ?? (item["password"] as? String)
            let user = (item["username"] as? String) ?? ""
            let useTLS = (item["ssl"] as? Bool == true) || (item["sslOptions"] != nil)
            let isCluster = (item["cluster"] as? Bool == true)

            var svc = ServiceProfile(kind: .redis)
            svc.name = rawName.isEmpty ? "\(host):\(port)" : rawName
            svc.host = host
            svc.port = port
            svc.user = user
            svc.transport = useTLS ? .tls : .tcp
            if isCluster {
                svc.redis = RedisOptions(topology: .cluster)
            } else if let sentinel = item["sentinelOptions"] as? [String: Any],
                      let master = sentinel["masterName"] as? String {
                svc.redis = RedisOptions(topology: .sentinel, sentinelMasterName: master)
            }

            var tunnel: CompetitorSSHTunnel?
            if let ssh = item["sshOptions"] as? [String: Any],
               let sshHost = ssh["host"] as? String, !sshHost.isEmpty {
                let sshPort = (ssh["port"] as? NSNumber)?.uint16Value ?? UInt16((ssh["port"] as? String) ?? "") ?? 22
                let sshUser = (ssh["username"] as? String) ?? "root"
                let sshPass = ssh["password"] as? String
                tunnel = CompetitorSSHTunnel(host: sshHost, port: sshPort, user: sshUser, password: sshPass)
            }

            if let validated = try? svc.validated() {
                out.append(CompetitorImportedEntry(
                    name: validated.name,
                    categoryLabel: isCluster ? "Redis Cluster" : "Redis",
                    endpointSummary: validated.address,
                    payload: .redis(validated, password: (password?.isEmpty == false ? password : nil), sshTunnel: tunnel)
                ))
            }
        }
        return out
    }

    private static func decodeFlexibleText(_ data: Data) -> String {
        if data.starts(with: [0xFF, 0xFE]), let utf16LE = String(data: data.dropFirst(2), encoding: .utf16LittleEndian) {
            return utf16LE
        }
        if data.starts(with: [0xFE, 0xFF]), let utf16BE = String(data: data.dropFirst(2), encoding: .utf16BigEndian) {
            return utf16BE
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        let gb18030 = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let gb = String(data: data, encoding: String.Encoding(rawValue: gb18030)) {
            return gb
        }
        return String(decoding: data, as: UTF8.self)
    }
}
