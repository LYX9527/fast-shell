import CommonCrypto
import Darwin
import Foundation
import WorkbenchConnectors

/// Previews one user-selected export. No connections, files, or credentials are opened during parsing.
enum NavicatConfigImport {
    static let maxBytes = 2 * 1024 * 1024
    private static let maxEntries = 400
    private static let maxDepth = 32
    private static let maxPasswordBytes = 4096

    struct SSHTunnel: Sendable, CustomReflectable {
        let host: String
        let port: UInt16
        let user: String
        let prefersAgent: Bool
        private let password: Password

        fileprivate init(host: String, port: UInt16, user: String, prefersAgent: Bool, password: Password) {
            self.host = host
            self.port = port
            self.user = user
            self.prefersAgent = prefersAgent
            self.password = password
        }

        var hasPassword: Bool {
            if case .none = password { return false }
            return true
        }

        var endpointSummary: String {
            "\(user)@\(host.contains(":") ? "[\(host)]" : host):\(port)"
        }

        var customMirror: Mirror {
            Mirror(self, children: ["host": host, "port": port, "user": user,
                                    "prefersAgent": prefersAgent, "hasPassword": hasPassword], displayStyle: .struct)
        }

        func importedPassword() throws -> String? {
            switch password {
            case .none: nil
            case .invalid: throw ImportError.invalidPassword
            case .ciphertext(let bytes): try decrypt(bytes)
            }
        }
    }

    struct Entry: Identifiable, Sendable, CustomReflectable {
        let id: Int
        let name: String
        let kind: String
        let profile: JDBCProfile?
        let sshTunnel: SSHTunnel?
        let warning: String?
        private let password: Password

        fileprivate init(id: Int, name: String, kind: String, profile: JDBCProfile? = nil,
                         sshTunnel: SSHTunnel? = nil, warning: String? = nil, password: Password = .none) {
            self.id = id
            self.name = name
            self.kind = kind
            self.profile = profile
            self.sshTunnel = sshTunnel
            self.warning = warning
            self.password = password
        }

        var hasPassword: Bool {
            hasDatabasePassword || sshTunnel?.hasPassword == true
        }

        var hasDatabasePassword: Bool {
            if case .none = password { return false }
            return true
        }

        // Keep ciphertext out of ordinary previews, dumps, and debug descriptions.
        var customMirror: Mirror {
            Mirror(self, children: ["id": id, "name": name, "kind": kind, "profile": profile as Any,
                                    "sshTunnel": sshTunnel as Any, "warning": warning as Any,
                                    "hasPassword": hasPassword], displayStyle: .struct)
        }

        /// Call only after the user confirms this row and opts into importing its password.
        func importedPassword() throws -> String? {
            switch password {
            case .none: nil
            case .invalid: throw ImportError.invalidPassword
            case .ciphertext(let bytes): try decrypt(bytes)
            }
        }
    }

    private enum ImportError: LocalizedError {
        case tooLarge, invalidEncoding, unsafeXML, invalidXML, tooManyEntries, tooDeep, invalidPassword

        var errorDescription: String? {
            switch self {
            case .tooLarge: WorkbenchLocalization.string("Navicat 配置不能超过 2 MiB。")
            case .invalidEncoding: WorkbenchLocalization.string("Navicat 配置必须是 UTF-8 或带 BOM 的 UTF-16 XML。")
            case .unsafeXML: WorkbenchLocalization.string("Navicat 配置不能包含 DTD 或实体声明。")
            case .invalidXML: WorkbenchLocalization.string("Navicat 配置不是有效的 XML。")
            case .tooManyEntries: WorkbenchLocalization.string("Navicat 配置不能包含超过 400 个连接。")
            case .tooDeep: WorkbenchLocalization.string("Navicat 配置的 XML 嵌套过深。")
            case .invalidPassword: WorkbenchLocalization.string("无法解密此 Navicat 密码；格式不受支持或数据已损坏。")
            }
        }
    }

    static func parse(_ data: Data) throws -> [Entry] {
        guard data.count <= maxBytes else { throw ImportError.tooLarge }
        let parser = XMLParser(data: try safeXML(data))
        let reader = Reader()
        parser.delegate = reader
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        let parsed = parser.parse()
        if let failure = reader.failure { throw failure }
        guard parsed, reader.sawRoot, reader.nodes.isEmpty else { throw ImportError.invalidXML }
        return reader.entries
    }

    static func prepareImport(_ entries: [Entry], selecting selected: Set<Int>, group: UUID?, savePasswords: Bool,
                              sshProfileIDs: [Int: UUID] = [:])
        -> (connections: [NewJDBCConnection], savedPasswords: Int, failedPasswords: Int) {
        var connections: [NewJDBCConnection] = []
        var saved = 0, failed = 0
        for entry in entries where selected.contains(entry.id) {
            guard let profile = entry.profile else { continue }
            var password: String?
            if savePasswords && entry.hasDatabasePassword {
                if let decoded = try? entry.importedPassword(), !decoded.isEmpty {
                    password = decoded
                    saved += 1
                } else { failed += 1 }
            }
            let linked = profile.grouped(in: group).withSSHProfile(sshProfileIDs[entry.id])
            connections.append(NewJDBCConnection(profile: linked, password: password))
        }
        return (connections, saved, failed)
    }

    private static let declaration = try? NSRegularExpression(pattern:
        #"\A<\?xml[ \t\r\n]+version[ \t\r\n]*=[ \t\r\n]*(?:"1\.0"|'1\.0')(?:[ \t\r\n]+encoding[ \t\r\n]*=[ \t\r\n]*(['"])([A-Za-z][A-Za-z0-9._-]*)\1)?(?:[ \t\r\n]+standalone[ \t\r\n]*=[ \t\r\n]*(?:"(?:yes|no)"|'(?:yes|no)'))?[ \t\r\n]*\?>\z"#)

    private static func safeXML(_ data: Data) throws -> Data {
        let encoding: String.Encoding
        let bomLength: Int
        let declarations: Set<String>
        if data.starts(with: [0xff, 0xfe]) {
            (encoding, bomLength, declarations) = (.utf16LittleEndian, 2, ["utf-16", "utf-16le"])
        } else if data.starts(with: [0xfe, 0xff]) {
            (encoding, bomLength, declarations) = (.utf16BigEndian, 2, ["utf-16", "utf-16be"])
        } else {
            (encoding, bomLength, declarations) = (.utf8, data.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0, ["utf-8"])
        }
        guard let text = String(data: data.dropFirst(bomLength), encoding: encoding), !text.utf8.contains(0) else {
            throw ImportError.invalidEncoding
        }
        let bytes = Data(text.utf8)
        guard bytes.range(of: Data("<!DOCTYPE".utf8)) == nil, bytes.range(of: Data("<!ENTITY".utf8)) == nil else {
            throw ImportError.unsafeXML
        }
        var start = 0
        if bytes.starts(with: Data("<?xml".utf8)), let next = bytes.dropFirst(5).first, [9, 10, 13, 32].contains(next) {
            guard let end = bytes.prefix(256).range(of: Data("?>".utf8))?.upperBound,
                  let header = String(data: bytes.prefix(end), encoding: .utf8),
                  let match = declaration?.firstMatch(in: header, range: NSRange(header.startIndex..., in: header)) else {
                throw ImportError.invalidXML
            }
            if let range = Range(match.range(at: 2), in: header), !declarations.contains(header[range].lowercased()) {
                throw ImportError.invalidEncoding
            }
            start = end
        }
        // Fix the parser's encoding to the same bytes the DTD guard examined.
        var xml = Data(#"<?xml version="1.0" encoding="UTF-8"?>"#.utf8)
        xml.append(bytes.dropFirst(start))
        return xml
    }

    fileprivate enum Password: Sendable {
        case none, invalid, ciphertext([UInt8])

        init(_ fields: [String: String], passwordKey: String = "password", encryptedKey: String = "encryptedpassword") {
            let first = fields[passwordKey] ?? ""
            let second = fields[encryptedKey] ?? ""
            guard first.isEmpty || second.isEmpty || first == second else { self = .invalid; return }
            let hex = (second.isEmpty ? first : second).utf8
            if hex.isEmpty { self = .none; return }
            let block = kCCBlockSizeAES128
            let maximum = (maxPasswordBytes / block + 1) * block
            guard hex.count <= 2 * maximum, hex.count.isMultiple(of: 2 * block) else { self = .invalid; return }

            var bytes = [UInt8]()
            bytes.reserveCapacity(hex.count / 2)
            var high: UInt8?
            for char in hex {
                let digit: UInt8
                switch char {
                case 48...57: digit = char - 48
                case 65...70: digit = char - 55
                case 97...102: digit = char - 87
                default: self = .invalid; return
                }
                if let nibble = high { bytes.append(nibble << 4 | digit); high = nil }
                else { high = digit }
            }
            self = .ciphertext(bytes)
        }
    }

    private static func decrypt(_ ciphertext: [UInt8]) throws -> String {
        // Navicat 12/15+ export compatibility only. CBC padding is not authentication.
        let key = Array("libcckeylibcckey".utf8)
        let iv = Array("libcciv libcciv ".utf8)
        var plaintext = [UInt8](repeating: 0, count: ciphertext.count)
        defer {
            plaintext.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                if let address = buffer.baseAddress { _ = memset_s(address, buffer.count, 0, buffer.count) }
            }
        }
        var written = 0
        let status = plaintext.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0,
                    key, kCCKeySizeAES128, iv, ciphertext, ciphertext.count,
                    buffer.baseAddress, buffer.count, &written)
        }
        // Enforce PKCS#7 explicitly: a native padding check can accept some unpadded blocks.
        guard status == kCCSuccess, written == ciphertext.count, let last = plaintext.last else { throw ImportError.invalidPassword }
        let padding = Int(last)
        guard (1...kCCBlockSizeAES128).contains(padding), plaintext.suffix(padding).allSatisfy({ $0 == last }),
              written - padding <= maxPasswordBytes else { throw ImportError.invalidPassword }
        let bytes = plaintext.dropLast(padding)
        guard !bytes.contains(0) else { throw ImportError.invalidPassword }
        // Compare bytes to reject UTF-8 repair without stripping a leading U+FEFF (macOS 14).
        let password = String(decoding: bytes, as: UTF8.self)
        guard password.utf8.elementsEqual(bytes) else { throw ImportError.invalidPassword }
        return password
    }

    private static let catalogKeys = ["database", "databasename", "initialdatabase", "defaultdatabase", "dbname",
                                      "initialcatalog", "servicename", "sid"]
    private static let pathKeys = ["databasefile", "databasefilename", "databasefilepath", "databasepath", "dbfile", "dbfilename",
                                   "filepath", "filename", "sqlitefile", "sqlitefilepath", "sqlitepath", "dbfilepath", "dbpath", "path"]
    private static let sshFieldKeys = ["ssh", "usessh", "sshenabled", "sshtunnel", "sshhost", "sshhostname", "sshport",
                                       "sshusername", "sshuser", "sshpassword", "sshencryptedpassword",
                                       "sshauthenmethod", "sshauthmethod", "sshauthtype", "sshauthentication",
                                       "sshprivatekey", "sshprivatekeyfile", "sshprivatekeypath"]
    private static let fieldKeys = Set(["connectionname", "conntype", "host", "port", "username", "password", "encryptedpassword", "ssl"]
                                       + catalogKeys + pathKeys + sshFieldKeys)

    private struct Row {
        var fields = [String: String]()
        var routes = Routes()
        var invalid = false

        mutating func set(_ value: String, for key: String) {
            if fields.updateValue(value, forKey: key) != nil { invalid = true }
        }

        func entry(id: Int) -> Entry {
            func label(_ value: String?, max: Int) -> String? {
                guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
                      text.utf8.count <= max, !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
                return text
            }
            let title = label(fields["connectionname"], max: 160)
            let name = title ?? WorkbenchLocalization.string("连接 \(id + 1)")
            let rawKind = label(fields["conntype"], max: 64)
            let kind = rawKind ?? WorkbenchLocalization.string("未知类型")
            func skip(_ warning: LocalizedStringResource) -> Entry {
                Entry(id: id, name: name, kind: kind, warning: WorkbenchLocalization.string(warning))
            }
            let engine: JDBCEngine
            switch rawKind?.lowercased() {
            case "postgresql", "postgres", "pgsql": engine = .postgres
            case "mysql": engine = .mysql
            case "mariadb": engine = .mariadb
            case "sqlite", "sqlite3": engine = .sqlite
            case "mssql", "sqlserver", "sql server": engine = .sqlServer
            case "ora", "oracle": engine = .oracle
            default: return skip("不支持此数据库类型。")
            }
            guard !invalid, title != nil else { return skip("连接名称或字段无效、重复。") }
            guard !routes.isUnsupported else { return skip("不支持迁移代理、HTTP 隧道、连接 URL 或自定义连接参数。") }

            let isSQLite = engine == .sqlite
            let database: String
            if engine == .oracle {
                let oracleService = ["servicename", "sid", "database", "databasename", "initialdatabase"]
                    .compactMap { fields[$0]?.trimmingCharacters(in: .whitespaces) }
                    .first { !$0.isEmpty }
                database = oracleService ?? "ORCL"
            } else {
                let keys = isSQLite ? pathKeys + catalogKeys : catalogKeys
                let databases = Set(keys.compactMap { fields[$0] }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
                guard databases.count <= 1 else { return skip("数据库字段存在冲突。") }
                database = databases.first ?? ""
            }

            var host = (fields["host"] ?? "").trimmingCharacters(in: .whitespaces)
            var rawPort = (fields["port"] ?? "").trimmingCharacters(in: .whitespaces)
            if engine == .sqlServer {
                if !host.contains(":"), let comma = host.firstIndex(of: ",") {
                    let parsedPort = String(host[host.index(after: comma)...]).trimmingCharacters(in: .whitespaces)
                    host = String(host[..<comma]).trimmingCharacters(in: .whitespaces)
                    if rawPort.isEmpty && !parsedPort.isEmpty { rawPort = parsedPort }
                }
                if let slash = host.firstIndex(of: "\\") {
                    host = String(host[..<slash]).trimmingCharacters(in: .whitespaces)
                }
            }

            if isSQLite {
                guard !routes.sshEnabled else { return skip("本地 SQLite 文件连接不使用 SSH 隧道。") }
                guard ["", "localhost"].contains(host.lowercased()),
                      ["", "0"].contains(rawPort), database.hasPrefix("/"), !database.hasPrefix("//"),
                      !database.hasSuffix("/"), !database.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    return skip("SQLite 仅支持本机绝对文件路径，并以只读方式打开。")
                }
            } else {
                guard !pathKeys.contains(where: { !(fields[$0] ?? "").trimmingCharacters(in: .whitespaces).isEmpty }),
                      !database.lowercased().hasPrefix("jdbc:"), !database.contains("://") else {
                    return skip("不支持此数据库路径或连接 URL。")
                }
                guard rawPort.utf8.allSatisfy({ (48...57).contains($0) }) else { return skip("端口无效。") }
            }
            let port = rawPort.isEmpty ? engine.port.map(String.init) ?? "" : rawPort
            let ssl = fields["ssl"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let useDefault = ["", "false", "0", "no", "off", "disabled"].contains(ssl)
            let tls: JDBCProfile.TLS = !isSQLite && useDefault ? .automatic : .verify
            var dbUser = (fields["username"] ?? "").trimmingCharacters(in: .whitespaces)
            if dbUser.isEmpty && engine == .sqlServer { dbUser = "sa" }
            guard let profile = try? JDBCProfile.validate(id: UUID(), name: name, engine: engine, host: host, port: port,
                                                         database: database, user: dbUser, tls: tls) else {
                return skip("连接的主机、端口、数据库或用户名无效。")
            }

            var sshTunnel: SSHTunnel?
            var warnings: [String] = []
            if routes.sshEnabled {
                let rawSSHHost = (fields["sshhost"] ?? fields["sshhostname"] ?? "").trimmingCharacters(in: .whitespaces)
                let rawSSHPort = (fields["sshport"] ?? "").trimmingCharacters(in: .whitespaces)
                let sshPortText = rawSSHPort.isEmpty ? "22" : rawSSHPort
                let rawSSHUser = (fields["sshusername"] ?? fields["sshuser"] ?? "").trimmingCharacters(in: .whitespaces)
                guard let normalizedSSHHost = ProfileDraft.normalizedHost(rawSSHHost),
                      sshPortText.utf8.allSatisfy({ (48...57).contains($0) }),
                      let sshPort = UInt16(sshPortText), sshPort > 0,
                      !rawSSHUser.isEmpty, rawSSHUser.utf8.count <= 255,
                      !rawSSHUser.contains("@"), !rawSSHUser.contains(where: \.isWhitespace),
                      !rawSSHUser.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    return skip("SSH 隧道的主机、端口或用户名无效。")
                }
                let sshPassword = Password(fields, passwordKey: "sshpassword", encryptedKey: "sshencryptedpassword")
                let sshAuthRaw = (fields["sshauthenmethod"] ?? fields["sshauthmethod"] ?? fields["sshauthtype"] ?? fields["sshauthentication"] ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let hasPrivateKeyRef = !(fields["sshprivatekey"] ?? fields["sshprivatekeyfile"] ?? fields["sshprivatekeypath"] ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let prefersKey = sshAuthRaw.contains("key") || sshAuthRaw == "1" || hasPrivateKeyRef
                let hasUsableSSHPassword: Bool = switch sshPassword {
                case .ciphertext: true
                case .none, .invalid: false
                }
                if case .invalid = sshPassword {
                    warnings.append(WorkbenchLocalization.string("SSH 隧道密码格式不受支持；连接仍会绑定该 SSH 主机。"))
                }
                sshTunnel = SSHTunnel(host: normalizedSSHHost, port: sshPort, user: rawSSHUser,
                                      prefersAgent: prefersKey && !hasUsableSSHPassword, password: sshPassword)
            }

            let password = isSQLite ? .none : Password(fields)
            if case .invalid = password {
                warnings.append(WorkbenchLocalization.string("密码格式不受支持；仍可导入连接而不导入密码。"))
            }
            let warning = warnings.isEmpty ? nil : warnings.joined(separator: " ")
            return Entry(id: id, name: name, kind: kind, profile: profile, sshTunnel: sshTunnel,
                         warning: warning, password: password)
        }
    }

    private struct Routes {
        enum Family: Hashable { case ssh, http, proxy, httpProxy, tunnel }
        enum Option { case toggle(Family), setting(Family), method, otherToggle, other }

        private var disabled = Set<Family>()
        private var configured = Set<Family>()
        private(set) var sshEnabled = false
        private var blocked = false
        private static let off: Set<String> = ["false", "0", "no", "off", "disabled"]
        private static let families: [(String, Family)] = [("httpproxy", .httpProxy), ("socksproxy", .proxy), ("proxy", .proxy),
                                                          ("socks", .proxy), ("sshtunnel", .ssh), ("ssh", .ssh),
                                                          ("httptunnel", .http), ("http", .http), ("tunnel", .tunnel)]
        private static let togglePrefixes = ["use", "enable", "is", "isenabled"]
        private static let toggleSuffixes = ["use", "enabled", "enable", "active"]
        private static let details: Set<String> = ["host", "hostname", "port", "username", "user", "password", "encryptedpassword",
                                                   "url", "uri", "authmethod", "authenmethod", "authtype", "authentication", "type",
                                                   "privatekey", "privatekeyfile", "privatekeypath", "passphrase", "savepassword",
                                                   "savepassphrase", "timeout", "keepalive"]
        private static let httpDetails: Set<String> = ["httpusebase64", "httpuseauth", "httpauthusername", "httpauthpassword"]
        private static let methods: Set<String> = ["connmethod", "connectionmethod", "connectmethod", "connectiontype", "connectionmode",
                                                   "connectionprotocol", "protocol", "networkprotocol", "networkmode", "transport",
                                                   "transporttype", "route", "routing", "routemode"]
        private static let otherMarkers = ["url", "jdbc", "dsn", "connectionstring", "connectstring", "custom", "params", "parameter",
                                           "options", "propert", "socket", "namedpipe", "portforward", "failover", "loadbalance", "srvrecord"]

        var isUnsupported: Bool { blocked || !configured.subtracting([.ssh]).isSubset(of: disabled) }

        static func option(_ key: String) -> Option? {
            if key == "httpuseproxy" { return .toggle(.httpProxy) }
            if httpDetails.contains(key) { return .setting(.http) }
            for (token, family) in families where key.contains(token) {
                if key == token || togglePrefixes.contains(where: { key == $0 + token }) ||
                    toggleSuffixes.contains(where: { key == token + $0 }) { return .toggle(family) }
                if key.hasPrefix(token), details.contains(String(key.dropFirst(token.count))) || family == .ssh {
                    return .setting(family)
                }
                // An unrecognized option may enable routing even if a known flag is off.
                return .other
            }
            if methods.contains(key) { return .method }
            // Navicat emits this exact flag even for ordinary TCP connections.
            if key == "namedpipe" { return .otherToggle }
            guard key.hasSuffix("uri") || otherMarkers.contains(where: { key.contains($0) }) else { return nil }
            return key.hasPrefix("use") || key.hasPrefix("enable") || key.hasSuffix("enabled") ? .otherToggle : .other
        }

        mutating func observe(_ option: Option, _ raw: String, structured: Bool = false) {
            if structured { blocked = true; return }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !value.isEmpty else { return }
            switch option {
            case .toggle(let family):
                if Self.off.contains(value) {
                    disabled.insert(family)
                    if family == .ssh { sshEnabled = false }
                } else if family == .ssh {
                    sshEnabled = true
                } else {
                    blocked = true
                }
            case .setting(let family): configured.insert(family)
            case .method:
                if !["direct", "tcp", "tcpip", "tcp/ip", "basic", "standard"].contains(value) { blocked = true }
            case .otherToggle: if !Self.off.contains(value) { blocked = true }
            case .other: blocked = true
            }
        }
    }

    private final class Reader: NSObject, XMLParserDelegate {
        struct Scalar {
            var field: String?
            var option: Routes.Option?
            var text = ""
        }

        var nodes = [Scalar?]()
        var sawRoot = false
        var entries = [Entry]()
        var failure: ImportError?
        private var row: Row?
        private var rowDepth = 0
        private var rowID = 0
        private var seen = 0

        private func key(_ raw: String) -> String {
            (raw.split(separator: ":").last.map(String.init) ?? raw).lowercased().filter { !"_-.".contains($0) }
        }

        private func abort(_ parser: XMLParser, _ error: ImportError) {
            if failure == nil { failure = error }
            parser.abortParsing()
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String]) {
            guard failure == nil else { return }
            let depth = nodes.count + 1
            guard depth <= maxDepth else { abort(parser, .tooDeep); return }
            if depth == 1 {
                guard !sawRoot else { abort(parser, .invalidXML); return }
                sawRoot = true
            }
            let element = key(elementName)
            if element == "connection" {
                guard seen < maxEntries else { abort(parser, .tooManyEntries); return }
                if row == nil { row = Row(); rowDepth = depth; rowID = seen }
                else { row?.invalid = true }
                seen += 1
            }
            if let parent = nodes.last ?? nil {
                if parent.field != nil { row?.invalid = true }
                if let option = parent.option { row?.routes.observe(option, "", structured: true) }
            }

            var scalar: Scalar?
            if row != nil {
                let option = Routes.option(element)
                let field = depth == rowDepth + 1 && fieldKeys.contains(element) ? element : nil
                if field != nil || option != nil {
                    scalar = Scalar(field: field, option: option)
                    if !attributeDict.isEmpty {
                        if field != nil { row?.invalid = true }
                        if let option { row?.routes.observe(option, "", structured: true) }
                    }
                }
                for (name, value) in attributeDict {
                    let attribute = key(name)
                    if depth == rowDepth, fieldKeys.contains(attribute) { row?.set(value, for: attribute) }
                    if let option = Routes.option(attribute) { row?.routes.observe(option, value) }
                }
            }
            nodes.append(scalar)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if !nodes.isEmpty { nodes[nodes.count - 1]?.text.append(string) }
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            if let text = String(data: CDATABlock, encoding: .utf8) { self.parser(parser, foundCharacters: text) }
            else { abort(parser, .invalidXML) }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            guard failure == nil, !nodes.isEmpty else { return }
            if nodes.count == rowDepth, let row {
                entries.append(row.entry(id: rowID))
                self.row = nil
                rowDepth = 0
            }
            if let scalar = nodes.removeLast() {
                if let field = scalar.field { row?.set(scalar.text, for: field) }
                if let option = scalar.option { row?.routes.observe(option, scalar.text) }
            }
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            if failure == nil { failure = .invalidXML }
        }

        func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? {
            abort(parser, .unsafeXML)
            return nil
        }
    }
}
