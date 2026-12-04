import Foundation

/// Local, data-only interchange. Nothing here launches a process, reads a referenced file, or makes a request.
enum APIInterchange {
    struct Warning: Identifiable, Equatable, Sendable {
        let id = UUID()
        let path: String
        let message: String
    }

    struct Preview: Sendable {
        let collection: APICollection
        let warnings: [Warning]
    }

    private static let byteLimit = 512 * 1024
    private static let itemLimit = 500
    private static let fieldLimit = 256
    private static let tokenLimit = 4096
    private static let depthLimit = 12
    private static let schema = "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"

    private struct Notes {
        var values: [Warning] = []
        mutating func add(_ path: String, _ message: String) {
            if values.last?.path == path, values.last?.message == message { return }
            if values.count < 100 { values.append(Warning(path: path, message: message)) }
            else if values.count == 100 { values.append(Warning(path: "导入", message: "其余提示已省略。")) }
        }
    }

    private struct Draft {
        var name = "未命名请求"
        var method: String?
        var url = ""
        var query: [APIField]?
        var extraQuery: [APIField] = []
        var headers: [APIField] = []
        var body = ""
        var bodyKind: APIBodyKind = .none
        var form: [APIField] = []
        var credentialKeys: Set<String> = []
        var timeout: Double = 30
        var redirects = false
    }

    static func importPostman(_ data: Data) throws -> Preview {
        try checkSize(data.count)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let info = root["info"] as? [String: Any],
              let sourceSchema = info["schema"] as? String,
              sourceSchema == schema || sourceSchema == "http://" + schema.dropFirst(8),
              let items = root["item"] as? [Any] else {
            throw APIProblem("请选择有效的 Postman Collection v2.1 JSON。")
        }
        var notes = Notes()
        let path = "集合"
        reportPostman(root, allowed: ["info", "item"], path: path, notes: &notes)
        reportPostman(info, allowed: ["name", "schema", "_postman_id"], path: path, notes: &notes)
        var count = 0
        let collection = try readFolder(name: displayName(info["name"], fallback: "Postman"), items: items,
                                        credentialKeys: postmanCredentialKeys(root), path: path, depth: 0,
                                        count: &count, notes: &notes)
        return Preview(collection: collection, warnings: notes.values)
    }

    static func importCurl(_ text: String) throws -> Preview {
        try checkSize(text.utf8.count)
        var args = try curlTokens(text)
        guard let command = args.first?.lowercased(), ["curl", "curl.exe"].contains(command) else {
            throw APIProblem("请粘贴以 curl 开头的命令。")
        }
        args.removeFirst()
        var draft = Draft()
        var notes = Notes()
        let path = "cURL"
        var data: [String] = []
        var hasData = false
        var sawDataOption = false
        var asQuery = false
        var head = false
        var multipart = false
        var json = false
        var positionalOnly = false
        var index = 0
        func argument(_ inline: String?) throws -> String {
            if let inline { return inline }
            guard index < args.count else { throw APIProblem("cURL 参数缺少值。") }
            defer { index += 1 }
            return args[index]
        }
        func assignURL(_ value: String) throws {
            guard draft.url.isEmpty, !value.isEmpty else { throw APIProblem("每次只能导入一个 cURL 请求地址。") }
            draft.url = value
        }
        while index < args.count {
            let token = args[index]
            index += 1
            if !positionalOnly, token == "--" { positionalOnly = true; continue }
            if positionalOnly || !token.hasPrefix("-") {
                try assignURL(token)
                continue
            }
            let (flag, inline) = curlOption(token)
            if inline != nil, ["-G", "--get", "-I", "--head", "-L", "--location", "--location-trusted",
                               "--compressed", "-s", "--silent", "-S", "--show-error", "-sS", "-Ss"].contains(flag) {
                throw APIProblem("cURL 开关不接受值。")
            }
            switch flag {
            case "--url": try assignURL(argument(inline))
            case "-X", "--request": draft.method = try argument(inline)
            case "-H", "--header":
                let value = try argument(inline)
                if value.hasPrefix("@") { notes.add(path, "已忽略请求头文件引用。") }
                else if let header = headerLine(value) { draft.headers.append(header) }
                else { notes.add(path, "已忽略无法解析的请求头。") }
            case "-A", "--user-agent": draft.headers.append(APIField(key: "User-Agent", value: try argument(inline)))
            case "-e", "--referer": draft.headers.append(APIField(key: "Referer", value: try argument(inline)))
            case "-d", "--data", "--data-ascii", "--data-binary", "--data-raw", "--data-urlencode", "--json":
                sawDataOption = true
                let value = try argument(inline)
                if flag == "--data-urlencode" {
                    if let encoded = curlEncodedData(value) { data.append(encoded); hasData = true }
                    else { notes.add(path, "已忽略正文文件引用。") }
                } else if flag != "--data-raw", value.hasPrefix("@") {
                    notes.add(path, "已忽略正文文件引用。")
                } else {
                    hasData = true
                    if flag == "--json" {
                        if !json, !data.isEmpty { throw APIProblem("无法导入混合的 cURL JSON 和表单正文。") }
                        json = true
                    } else if json { throw APIProblem("无法导入混合的 cURL JSON 和表单正文。") }
                    data.append(value)
                }
            case "--url-query":
                let value = try argument(inline)
                if let encoded = value.hasPrefix("+") ? String(value.dropFirst()) : curlEncodedData(value) {
                    draft.extraQuery += queryFields(encoded, plusAsSpace: false)
                } else { notes.add(path, "已忽略查询参数文件引用。") }
            case "-F", "--form", "--form-string":
                multipart = true
                let value = try argument(inline)
                guard let equals = value.firstIndex(of: "=") else {
                    notes.add(path, "已忽略无法解析的 multipart 字段。")
                    continue
                }
                let key = String(value[..<equals])
                let fieldValue = String(value[value.index(after: equals)...])
                if flag != "--form-string", fieldValue.hasPrefix("@") || fieldValue.hasPrefix("<") || fieldValue.hasPrefix("\"") {
                    notes.add(path, "已忽略 multipart 文件引用或不支持的语法。")
                } else if flag != "--form-string", fieldValue.contains(";") {
                    notes.add(path, "已忽略带有附加属性的 multipart 字段。")
                } else {
                    draft.form.append(APIField(key: key, value: fieldValue))
                }
            case "-G", "--get": asQuery = true
            case "-I", "--head": head = true
            case "-m", "--max-time":
                if let seconds = Double(try argument(inline)), seconds.isFinite, seconds > 0, seconds <= 3600 {
                    draft.timeout = seconds
                } else { notes.add(path, "已忽略不支持的超时设置。") }
            case "-L", "--location": draft.redirects = true
            case "--compressed", "-s", "--silent", "-S", "--show-error", "-sS", "-Ss", "-g", "--globoff", "-q", "--disable": break
            case "-u", "--user", "-b", "--cookie", "-c", "--cookie-jar", "--oauth2-bearer", "--proxy-user",
                 "--netrc-file":
                _ = try argument(inline)
                notes.add(path, "已丢弃认证、Cookie 或凭据文件参数。")
            case "--basic", "--digest", "--ntlm", "--negotiate", "--anyauth", "-n", "--netrc", "--netrc-optional":
                notes.add(path, "已忽略认证选项。")
            case "-k", "--insecure", "--location-trusted": notes.add(path, "已忽略不安全的传输选项。")
            case "-K", "--config", "-T", "--upload-file", "-o", "--output", "-x", "--proxy", "--resolve",
                 "--cert", "--key", "--cacert", "--connect-timeout", "--request-target", "--referer-file":
                _ = try argument(inline)
                notes.add(path, "已忽略不支持的文件、目标或传输选项。")
            case "--next", "-:": throw APIProblem("不支持在同一条 cURL 命令中导入多个请求。")
            default: notes.add(path, "已忽略不支持的 cURL 选项；请核对预览。")
            }
            guard draft.headers.count <= fieldLimit, draft.form.count <= fieldLimit,
                  draft.extraQuery.count <= fieldLimit else { throw limitError() }
        }
        guard !draft.url.isEmpty else { throw APIProblem("cURL 命令缺少请求地址。") }
        if multipart, hasData { throw APIProblem("无法导入混合的 cURL multipart 和 data 正文。") }
        draft.method = draft.method ?? (head ? "HEAD" : (asQuery || (!sawDataOption && !multipart) ? "GET" : "POST"))
        if multipart {
            draft.bodyKind = .multipart
        } else if hasData {
            let combined = data.joined(separator: json ? "" : "&")
            if asQuery {
                draft.extraQuery += queryFields(combined, plusAsSpace: true)
            } else {
                if json, !draft.headers.contains(where: { $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame }) {
                    draft.headers.append(APIField(key: "Content-Type", value: "application/json"))
                }
                if json, !draft.headers.contains(where: { $0.key.caseInsensitiveCompare("Accept") == .orderedSame }) {
                    draft.headers.append(APIField(key: "Accept", value: "application/json"))
                }
                let declared = contentType(draft.headers)
                let looksJSON = ["{", "["].contains { combined.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix($0) }
                if json || isJSON(declared) || looksJSON {
                    draft.bodyKind = .json
                    draft.body = combined
                } else if (declared == nil || declared == "application/x-www-form-urlencoded"),
                          combined.split(separator: "&").allSatisfy({ $0.contains("=") }) {
                    draft.bodyKind = .form
                    draft.form = queryFields(combined, plusAsSpace: true)
                } else {
                    draft.bodyKind = .text
                    draft.body = combined
                }
            }
        }
        let request = try finish(draft, path: path, notes: &notes)
        return Preview(collection: APICollection(name: "cURL", requests: [request]), warnings: notes.values)
    }

    static func importPowerShell(_ text: String) throws -> Preview {
        try checkSize(text.utf8.count)
        let statements = try powerShellStatements(text)
        let path = "PowerShell"
        var notes = Notes()
        var draft = Draft()
        var sawRequest = false
        var sessionVariable: String?
        var sessionAgent: String?
        var usesSession = false
        var bodyProvided = false
        for statement in statements {
            var input = PSInput(tokens: statement)
            if input.takeWord("Invoke-WebRequest") {
                guard !sawRequest else { throw APIProblem("每次只能导入一条 Invoke-WebRequest。") }
                sawRequest = true
                while !input.isAtEnd {
                    guard let flag = input.word()?.lowercased(), flag.hasPrefix("-") else { throw psLiteralError() }
                    switch flag {
                    case "-usebasicparsing": break
                    case "-uri": draft.url = try input.literal()
                    case "-method": draft.method = try input.literal()
                    case "-contenttype": draft.headers.append(APIField(key: "Content-Type", value: try input.literal()))
                    case "-useragent": draft.headers.append(APIField(key: "User-Agent", value: try input.literal()))
                    case "-headers":
                        guard input.take(.symbol("@{")) else { throw psLiteralError() }
                        while !input.take(.symbol("}")) {
                            if input.take(.line) { continue }
                            let key = try input.literal()
                            guard input.take(.symbol("=")) else { throw psLiteralError() }
                            draft.headers.append(APIField(key: key, value: try input.literal()))
                            guard input.peek == .symbol("}") || input.take(.line) else { throw psLiteralError() }
                        }
                    case "-body":
                        bodyProvided = true
                        if input.take(.symbol("(")) {
                            guard input.takeWord("[System.Text.Encoding]::UTF8.GetBytes"), input.take(.symbol("(")) else {
                                throw psLiteralError()
                            }
                            draft.body = try input.literal()
                            guard input.take(.symbol(")")), input.take(.symbol(")")) else { throw psLiteralError() }
                        } else { draft.body = try input.literal() }
                    case "-websession":
                        usesSession = true
                        guard let variable = input.word(), variable.hasPrefix("$") else { throw psLiteralError() }
                        if variable.lowercased() != sessionVariable { notes.add(path, "已忽略不支持的 WebSession 引用。") }
                    case "-timeoutsec":
                        let value = input.word() ?? (try? input.literal())
                        if let value, let seconds = Double(value), seconds.isFinite, seconds > 0, seconds <= 3600 {
                            draft.timeout = seconds
                        } else { notes.add(path, "已忽略不支持的超时设置。") }
                    case "-skipcertificatecheck", "-allowunencryptedauthentication", "-preserveauthorizationonredirect":
                        notes.add(path, "已忽略不安全的传输选项。")
                    default: throw APIProblem("遇到不支持的 Invoke-WebRequest 参数；只允许复制出来的字面请求。")
                    }
                }
            } else if !sawRequest, let member = input.word()?.lowercased(), member.hasPrefix("$") {
                if !member.contains("."), input.take(.symbol("=")), input.takeWord("New-Object"),
                   input.takeWord("Microsoft.PowerShell.Commands.WebRequestSession"), input.isAtEnd {
                    sessionVariable = member
                    sessionAgent = nil
                } else if let sessionVariable, member == sessionVariable + ".useragent", input.take(.symbol("=")) {
                    sessionAgent = try input.literal()
                    guard input.isAtEnd else { throw psLiteralError() }
                } else if let sessionVariable, member == sessionVariable + ".cookies.add" {
                    guard input.take(.symbol("(")), input.take(.symbol("(")), input.takeWord("New-Object"),
                          input.takeWord("System.Net.Cookie"), input.take(.symbol("(")) else { throw psLiteralError() }
                    for part in 0..<4 {
                        _ = try input.literal()
                        if part < 3, !input.take(.symbol(",")) { throw psLiteralError() }
                    }
                    guard input.take(.symbol(")")), input.take(.symbol(")")), input.take(.symbol(")")), input.isAtEnd else {
                        throw psLiteralError()
                    }
                    notes.add(path, "已丢弃浏览器 WebSession Cookie。")
                } else { throw psLiteralError() }
            } else { throw psLiteralError() }
        }
        guard sawRequest, !draft.url.isEmpty else { throw APIProblem("未找到包含 -Uri 的 Invoke-WebRequest。") }
        if usesSession, let sessionAgent, !draft.headers.contains(where: { $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame }) {
            draft.headers.append(APIField(key: "User-Agent", value: sessionAgent))
        }
        if bodyProvided {
            if isJSON(contentType(draft.headers)) {
                draft.bodyKind = .json
            } else if contentType(draft.headers) == "application/x-www-form-urlencoded" {
                draft.bodyKind = .form
                draft.form = queryFields(draft.body, plusAsSpace: true)
                draft.body = ""
            } else {
                draft.bodyKind = .text
            }
        }
        let request = try finish(draft, path: path, notes: &notes)
        return Preview(collection: APICollection(name: "PowerShell", requests: [request]), warnings: notes.values)
    }

    static func exportPostman(_ collection: APICollection) throws -> Data {
        var count = 0
        var remaining = byteLimit
        let root: [String: Any] = [
            "info": ["name": collection.name, "schema": schema],
            "item": try writeFolder(collection, depth: 0, count: &count, remaining: &remaining)
        ]
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try checkSize(data.count)
        return data
    }

    static func copyCurl(_ request: APIRequest, inheritedAuth: APIAuth? = nil) throws -> String {
        let keys = credentialKeys(request.auth).union(inheritedAuth.map(credentialKeys) ?? [])
        let request = try shareable(request, credentialKeys: keys)
        let query = request.query.filter(\.enabled)
        let url = joinedURL(request.url, query: query)
        var parts = ["curl", "-q", "--globoff", "--request", shellQuote(request.method), "--url", shellQuote(url)]
        if request.followsRedirects { parts.append("--location") }
        if request.timeout.isFinite, request.timeout > 0 { parts += ["--max-time", String(request.timeout)] }
        for field in request.headers where field.enabled {
            parts += ["--header", shellQuote(field.value.isEmpty ? "\(field.key);" : "\(field.key): \(field.value)")]
        }
        switch request.bodyKind {
        case .json:
            if contentType(request.headers) == nil { parts += ["--header", shellQuote("Content-Type: application/json")] }
            parts += ["--data-raw", shellQuote(request.body)]
        case .form:
            parts += ["--data-raw", shellQuote(renderQuery(request.form.filter(\.enabled)))]
        case .multipart:
            for field in request.form where field.enabled && validMultipartName(field.key) {
                parts += ["--form-string", shellQuote("\(field.key)=\(field.value)")]
            }
        case .none, .text, .graphQL: break
        }
        let command = parts.joined(separator: " ")
        try checkSize(command.utf8.count)
        return command
    }

    // MARK: - Postman collection mapping

    private static func readFolder(name: String, items: [Any], credentialKeys: Set<String>, path: String, depth: Int,
                                   count: inout Int, notes: inout Notes) throws -> APICollection {
        guard depth <= depthLimit, items.count <= itemLimit else { throw limitError() }
        var collection = APICollection(name: name)
        for (index, raw) in items.enumerated() {
            count += 1
            guard count <= itemLimit else { throw limitError() }
            let location = "\(path)/\(index + 1)"
            guard let item = raw as? [String: Any] else { notes.add(location, "已跳过无效的项目。"); continue }
            if let children = item["item"] as? [Any] {
                reportPostman(item, allowed: ["id", "name", "item"], path: location, notes: &notes)
                collection.folders.append(try readFolder(name: displayName(item["name"], fallback: "未命名文件夹"),
                                                        items: children, credentialKeys: credentialKeys.union(postmanCredentialKeys(item)),
                                                        path: location, depth: depth + 1, count: &count, notes: &notes))
            } else if let rawRequest = item["request"] {
                reportPostman(item, allowed: ["id", "name", "request"], path: location, notes: &notes)
                var draft = Draft()
                draft.credentialKeys = credentialKeys.union(postmanCredentialKeys(item))
                draft.name = displayName(item["name"], fallback: draft.name)
                if let url = rawRequest as? String {
                    draft.url = url
                } else if let request = rawRequest as? [String: Any] {
                    draft.credentialKeys.formUnion(postmanCredentialKeys(request))
                    reportPostman(request, allowed: ["url", "method", "header", "body"], path: location, notes: &notes)
                    draft.method = request["method"] as? String
                    if let url = request["url"] as? [String: Any] {
                        reportPostman(url, allowed: ["raw", "protocol", "host", "port", "path", "query"], path: location, notes: &notes)
                        draft.url = (url["raw"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? postmanURL(url)
                        if let query = url["query"] as? [Any], !query.isEmpty {
                            draft.query = try postmanFields(query, multipart: false, path: location, notes: &notes)
                        }
                    } else { draft.url = request["url"] as? String ?? "" }
                    if let fields = request["header"] as? [Any] {
                        draft.headers = try postmanFields(fields, multipart: false, path: location, notes: &notes)
                    } else if let lines = request["header"] as? String {
                        draft.headers = lines.split(whereSeparator: \.isNewline).compactMap { headerLine(String($0)) }
                        if !lines.isEmpty, draft.headers.isEmpty { notes.add(location, "已忽略无法解析的请求头。") }
                    }
                    if let body = request["body"] as? [String: Any], body["disabled"] as? Bool != true {
                        reportPostman(body, allowed: ["mode", "raw", "options", "urlencoded", "formdata", "disabled"], path: location, notes: &notes)
                        switch body["mode"] as? String {
                        case "raw":
                            draft.body = body["raw"] as? String ?? ""
                            let options = body["options"] as? [String: Any]
                            let raw = options?["raw"] as? [String: Any]
                            draft.bodyKind = raw?["language"] as? String == "json" || isJSON(contentType(draft.headers)) ? .json : .text
                        case "urlencoded", "formdata":
                            let multipart = body["mode"] as? String == "formdata"
                            draft.bodyKind = multipart ? .multipart : .form
                            draft.form = try postmanFields(body[multipart ? "formdata" : "urlencoded"] as? [Any] ?? [],
                                                           multipart: multipart, path: location, notes: &notes)
                        default: notes.add(location, "已忽略不支持的正文模式。")
                        }
                    }
                } else { notes.add(location, "已跳过无效的请求。"); continue }
                do { collection.requests.append(try finish(draft, path: location, notes: &notes)) }
                catch { notes.add(location, "已跳过地址、方法或字段无效的请求。") }
            } else { notes.add(location, "已跳过没有请求或子项目的项目。") }
        }
        return collection
    }

    private static func reportPostman(_ object: [String: Any], allowed: Set<String>, path: String, notes: inout Notes) {
        let noteworthy: [String: String] = [
            "auth": "已忽略 Postman 认证设置和凭据。", "event": "已忽略 Postman 事件、测试或预请求脚本，不会执行。",
            "variable": "已忽略 Postman 变量值，未解析占位符。", "response": "已忽略保存的响应示例。",
            "protocolProfileBehavior": "已忽略 Postman 协议行为设置。", "hash": "已忽略 URL 片段。",
            "description": "已忽略 Postman 项目说明。"
        ]
        let excluded = Set(object.keys).subtracting(allowed)
        for key in excluded.sorted() {
            if key == "auth", let auth = object[key] as? [String: Any], auth.count == 1, auth["type"] as? String == "noauth" { continue }
            if let message = noteworthy[key] { notes.add(path, message) }
        }
        if excluded.contains(where: { noteworthy[$0] == nil }) { notes.add(path, "已忽略不支持的 Postman 字段。") }
    }

    private static func postmanCredentialKeys(_ object: [String: Any]) -> Set<String> {
        guard let auth = object["auth"] as? [String: Any], (auth["type"] as? String)?.lowercased() == "apikey",
              let parameters = auth["apikey"] as? [[String: Any]] else { return [] }
        return Set(parameters.compactMap { parameter in
            guard parameter["key"] as? String == "key", let field = parameter["value"] as? String, !field.isEmpty else { return nil }
            return field.lowercased()
        })
    }

    private static func credentialKeys(_ auth: APIAuth) -> Set<String> {
        auth.kind == .apiKey && !auth.key.isEmpty ? [auth.key.lowercased()] : []
    }

    private static func postmanFields(_ entries: [Any], multipart: Bool, path: String, notes: inout Notes) throws -> [APIField] {
        guard entries.count <= fieldLimit else { throw limitError() }
        var fields: [APIField] = []
        for value in entries {
            guard let object = value as? [String: Any], let key = object["key"] as? String else {
                notes.add(path, "已忽略无效字段。")
                continue
            }
            if object["src"] != nil || object["type"] as? String == "file" {
                notes.add(path, "已忽略文件字段，不会读取或保存文件路径。")
                continue
            }
            let supported: Set<String> = ["key", "value", "disabled", "type", "description"]
            if !Set(object.keys).isSubset(of: supported) || (multipart && object["type"] as? String ?? "text" != "text") {
                notes.add(path, "已忽略 Postman 字段的附加属性。")
            }
            fields.append(APIField(enabled: object["disabled"] as? Bool != true, key: key, value: object["value"] as? String ?? "",
                                   note: (object["description"] as? String).map { String($0.prefix(1024)) }))
        }
        return fields
    }

    private static func postmanURL(_ object: [String: Any]) -> String {
        let host = (object["host"] as? [String])?.joined(separator: ".") ?? object["host"] as? String ?? ""
        let path = (object["path"] as? [String])?.joined(separator: "/") ?? object["path"] as? String ?? ""
        let proto = object["protocol"] as? String ?? (host.hasPrefix("{{") ? "" : "https")
        let port = (object["port"] as? String).flatMap { $0.isEmpty ? nil : ":" + $0 } ?? ""
        return (proto.isEmpty ? "" : proto + "://") + host + port + (path.isEmpty ? "" : "/" + path)
    }

    private static func writeFolder(_ collection: APICollection, depth: Int, count: inout Int,
                                    remaining: inout Int, inheritedKeys: Set<String> = []) throws -> [[String: Any]] {
        guard depth <= depthLimit, collection.requests.count <= itemLimit, collection.folders.count <= itemLimit else { throw limitError() }
        count += collection.requests.count + collection.folders.count
        remaining -= collection.name.utf8.count
        guard count <= itemLimit, remaining >= 0 else { throw limitError() }
        var items: [[String: Any]] = []
        let keys = inheritedKeys.union(credentialKeys(collection.auth))
        for value in collection.requests {
            let request = try shareable(value, credentialKeys: keys.union(credentialKeys(value.auth)))
            remaining -= requestSize(request)
            guard remaining >= 0 else { throw limitError() }
            var object: [String: Any] = [
                "method": request.method,
                "url": exportURL(request),
                "header": request.headers.map { postmanField($0) },
                "auth": ["type": "noauth"]
            ]
            switch request.bodyKind {
            case .json: object["body"] = ["mode": "raw", "raw": request.body, "options": ["raw": ["language": "json"]]]
            case .form: object["body"] = ["mode": "urlencoded", "urlencoded": request.form.map { postmanField($0) }]
            case .multipart: object["body"] = ["mode": "formdata", "formdata": request.form.map { postmanField($0, text: true) }]
            case .none, .text, .graphQL: break
            }
            items.append(["name": request.name, "request": object])
        }
        for folder in collection.folders {
            let children = try writeFolder(folder, depth: depth + 1, count: &count, remaining: &remaining, inheritedKeys: keys)
            items.append(["name": folder.name, "item": children])
        }
        return items
    }

    private static func exportURL(_ request: APIRequest) -> [String: Any] {
        var url: [String: Any] = [
            "raw": joinedURL(request.url, query: request.query.filter(\.enabled)),
            "query": request.query.map { postmanField($0) }
        ]
        let path: String
        if request.url.hasPrefix("{{"), let end = request.url.range(of: "}}") {
            url["host"] = [String(request.url[..<end.upperBound])]
            path = String(request.url[end.upperBound...])
        } else if let components = URLComponents(string: request.url) {
            url["protocol"] = components.scheme
            if let host = components.host { url["host"] = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init) }
            if let port = components.port { url["port"] = String(port) }
            path = components.percentEncodedPath
        } else { return url }
        if path.hasPrefix("/") {
            url["path"] = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        }
        return url
    }

    private static func postmanField(_ field: APIField, text: Bool = false) -> [String: Any] {
        var record: [String: Any] = ["key": field.key, "value": field.value]
        if !field.enabled { record["disabled"] = true }
        if text { record["type"] = "text" }
        return record
    }

    // MARK: - Shared structural validation and redaction

    private static func finish(_ draft: Draft, path: String, notes: inout Notes) throws -> APIRequest {
        let method = draft.method?.uppercased() ?? "GET"
        guard validToken(method) else { throw APIProblem("无效的 HTTP 方法。") }
        let (url, inlineQuery) = try unpackURL(draft.url, path: path, notes: &notes)
        var request = APIRequest(name: draft.name, method: method, url: url, auth: APIAuth(), bodyKind: draft.bodyKind,
                                 body: draft.body, timeout: draft.timeout, followsRedirects: draft.redirects)
        request.query = try cleanFields((draft.query ?? inlineQuery) + draft.extraQuery, kind: .query, keys: draft.credentialKeys, path: path, notes: &notes)
        request.headers = try cleanFields(draft.headers, kind: .header, keys: draft.credentialKeys, path: path, notes: &notes)
        request.form = try cleanFields(draft.form, kind: .form, keys: draft.credentialKeys, path: path, notes: &notes)
        try scrubBody(&request, exporting: false, keys: draft.credentialKeys, path: path, notes: &notes)
        return request
    }

    private static func shareable(_ value: APIRequest, credentialKeys keys: Set<String>) throws -> APIRequest {
        let path = "导出"
        var notes = Notes()
        var request = value
        guard validToken(request.method) else { throw APIProblem("无效的 HTTP 方法。") }
        guard value.query.count <= fieldLimit, value.headers.count <= fieldLimit, value.form.count <= fieldLimit else { throw limitError() }
        try checkSize(requestSize(value))
        let (url, inlineQuery) = try unpackURL(value.url, path: path, notes: &notes)
        request.url = url
        request.auth = APIAuth()
        request.query = try cleanFields(inlineQuery + value.query, kind: .query, keys: keys, path: path, notes: &notes)
        request.headers = try cleanFields(value.headers, kind: .header, keys: keys, path: path, notes: &notes)
        request.form = try cleanFields(value.form, kind: .form, keys: keys, path: path, notes: &notes)
        try scrubBody(&request, exporting: true, keys: keys, path: path, notes: &notes)
        return request
    }

    private enum FieldKind { case query, header, form }

    private static func cleanFields(_ fields: [APIField], kind: FieldKind, keys: Set<String>, path: String, notes: inout Notes) throws -> [APIField] {
        guard fields.count <= fieldLimit else { throw limitError() }
        return fields.compactMap { field in
            if field.filePath != nil { notes.add(path, "已忽略文件字段。"); return nil }
            if field.secret || sensitiveKey(field.key) || keys.contains(field.key.lowercased()) || sensitiveValue(field.value, keys: keys) {
                notes.add(path, "已丢弃可识别的敏感字段。")
                return nil
            }
            if field.key.isEmpty || hasControl(field.key) || field.value.utf8.contains(0) {
                notes.add(path, "已忽略无效字段。")
                return nil
            }
            if kind == .header {
                guard validToken(field.key), !hasControl(field.value, allowingTab: true) else {
                    notes.add(path, "已忽略无效的请求头。")
                    return nil
                }
                let key = field.key.lowercased()
                if APITransport.isManagedHeader(key) {
                    notes.add(path, "已忽略由传输层生成的请求头。")
                    return nil
                }
                if ["referer", "origin", "location", "content-location"].contains(key),
                   field.value.contains("?") || field.value.contains("@") || field.value.contains("#") {
                    // These headers can contain embedded credentials or personal URL state.
                    notes.add(path, "已丢弃带有查询、片段或用户信息的 URL 请求头。")
                    return nil
                }
            }
            return field
        }
    }

    private static func scrubBody(_ request: inout APIRequest, exporting: Bool, keys: Set<String>, path: String, notes: inout Notes) throws {
        if request.bodyKind != .json, request.bodyKind != .text {
            request.body = ""
            return
        }
        let trimmed = request.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let bodyType = contentType(request.headers)
        let jsonCandidate = request.bodyKind == .json || isJSON(bodyType) || trimmed.hasPrefix("{") || trimmed.hasPrefix("[")
        if jsonCandidate,
           let json = try? JSONSerialization.jsonObject(with: Data(request.body.utf8), options: .fragmentsAllowed) {
            var changed = false
            let cleaned = try cleanJSON(json, keys: keys, depth: 0, changed: &changed)
            if changed { notes.add(path, "已丢弃 JSON 正文中可识别的敏感值。") }
            // Serialize the parsed shape even when unchanged: raw JSON can have duplicate keys
            // containing values the parser did not select for validation.
            let data = try JSONSerialization.data(withJSONObject: cleaned, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])
            request.body = String(decoding: data, as: UTF8.self)
            request.bodyKind = .json
        } else if bodyType == "application/x-www-form-urlencoded" {
            request.form = try cleanFields(queryFields(request.body, plusAsSpace: true), kind: .form, keys: keys, path: path, notes: &notes)
            request.body = ""
            request.bodyKind = .form
        } else if exporting || jsonCandidate || sensitiveValue(trimmed, keys: keys) {
            if !trimmed.isEmpty { notes.add(path, "已省略无法安全辨认或包含敏感值的正文。") }
            request.body = ""
            request.bodyKind = .none
        } else if !trimmed.isEmpty {
            notes.add(path, "纯文本正文无法自动识别所有凭据，请在使用前检查；导出将省略它。")
        }
    }

    private static func cleanJSON(_ value: Any, keys: Set<String>, depth: Int, changed: inout Bool) throws -> Any {
        guard depth <= depthLimit else { throw limitError() }
        if let object = value as? [String: Any] {
            var result: [String: Any] = [:]
            for (key, child) in object {
                if sensitiveKey(key) || keys.contains(key.lowercased()) || (child as? String).map({ sensitiveValue($0, keys: keys) }) == true {
                    changed = true
                    continue
                }
                result[key] = try cleanJSON(child, keys: keys, depth: depth + 1, changed: &changed)
            }
            return result
        }
        if let array = value as? [Any] {
            return try array.map { try cleanJSON($0, keys: keys, depth: depth + 1, changed: &changed) }
        }
        if let string = value as? String, sensitiveValue(string, keys: keys) { changed = true; return NSNull() }
        return value
    }

    private static func sensitiveKey(_ key: String) -> Bool {
        let normalized = (key.removingPercentEncoding ?? key).lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        if ["key", "auth", "xauth", "pwd", "pass", "pin", "jwt", "otp", "sig", "code", "credential", "credentials",
            "session", "sid", "securitycode", "clientassertion", "assertion", "state", "sas", "keypairid",
            "subscriptionkey", "codeverifier", "samlresponse"].contains(normalized) { return true }
        return ["authorization", "authenticate", "authentication", "password", "passwd", "passphrase", "secret", "token", "signature",
                "cookie", "apikey", "accesskey", "privatekey", "credential", "sessionid", "csrf", "xsrf"].contains { normalized.contains($0) }
    }

    private static func sensitiveValue(_ value: String, keys: Set<String>) -> Bool {
        let decoded = (value.removingPercentEncoding ?? value).trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = decoded.lowercased()
        if ["bearer ", "basic ", "digest ", "negotiate ", "-----begin private key-----", "-----begin rsa private key-----",
            "-----begin openssh private key-----", "ghp_", "github_pat_", "xoxb-", "sk_live_", "eyj"].contains(where: { lower.hasPrefix($0) }) {
            return true
        }
        // Values can themselves contain credential-bearing URLs or form assignments.
        if (lower.contains("http://") || lower.contains("https://")), lower.contains("@") || lower.contains("#") { return true }
        return lower.split(whereSeparator: { "?&;\r\n".contains($0) }).contains { part in
            guard let separator = part.firstIndex(of: "=") else { return false }
            let key = part[..<separator].trimmingCharacters(in: .whitespaces)
            return keys.contains(key) || sensitiveKey(key)
        }
    }

    private static func unpackURL(_ value: String, path: String, notes: inout Notes) throws -> (String, [APIField]) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !hasControl(trimmed), !trimmed.contains("\\") else { throw APIProblem("无效的请求地址。") }
        let fragment = trimmed.firstIndex(of: "#")
        if fragment != nil { notes.add(path, "已忽略 URL 片段。") }
        let resource = trimmed[..<(fragment ?? trimmed.endIndex)]
        let question = resource.firstIndex(of: "?")
        var base = String(resource[..<(question ?? resource.endIndex)])
        let query = question.map { queryFields(String(resource[resource.index(after: $0)...]), plusAsSpace: false) } ?? []
        if let scheme = base.range(of: "://"), ["http", "https"].contains(base[..<scheme.lowerBound].lowercased()) {
            let authority = base[scheme.upperBound...].prefix(while: { $0 != "/" })
            if let at = authority.lastIndex(of: "@") {
                let start = scheme.upperBound
                let end = base.index(after: at)
                base.removeSubrange(start..<end)
                notes.add(path, "已丢弃 URL 内嵌凭据。")
            }
            guard let parts = URLComponents(string: base), let host = parts.host,
                  !host.isEmpty, !host.contains("@"), !host.contains(where: { $0.isWhitespace || $0.isNewline }),
                  parts.user == nil, parts.password == nil else { throw APIProblem("无效的 HTTP 请求地址。") }
        } else if base.hasPrefix("{{"), let end = base.range(of: "}}"), end.lowerBound > base.index(base.startIndex, offsetBy: 2),
                  base[end.upperBound...].isEmpty || base[end.upperBound...].hasPrefix("/") {
            notes.add(path, "地址包含未解析的 Postman 变量。")
        } else {
            throw APIProblem("只支持 http、https 或带 Postman 基础地址变量的请求。")
        }
        return (base, query)
    }

    private static func queryFields(_ text: String, plusAsSpace: Bool) -> [APIField] {
        func decode(_ value: Substring) -> String {
            let raw = plusAsSpace ? value.replacingOccurrences(of: "+", with: " ") : String(value)
            return raw.removingPercentEncoding ?? raw
        }
        return text.split(separator: "&", maxSplits: fieldLimit).map { segment in
            if let equals = segment.firstIndex(of: "=") {
                return APIField(key: decode(segment[..<equals]), value: decode(segment[segment.index(after: equals)...]))
            }
            return APIField(key: decode(segment))
        }
    }

    private static func joinedURL(_ base: String, query: [APIField]) -> String {
        query.isEmpty ? base : base + "?" + renderQuery(query)
    }

    private static func renderQuery(_ fields: [APIField]) -> String {
        fields.map { "\(urlEncode($0.key))=\(urlEncode($0.value))" }.joined(separator: "&")
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    private static func urlEncode(_ value: String) -> String { value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "" }

    private static func contentType(_ fields: [APIField]) -> String? {
        fields.first { $0.enabled && $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame }?
            .value.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
    }

    private static func isJSON(_ type: String?) -> Bool { type == "application/json" || type?.hasSuffix("+json") == true }
    private static func validToken(_ value: String) -> Bool {
        let punctuation = "!#$%&'*+-.^_`|~".utf8
        return !value.isEmpty && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || punctuation.contains($0)
        }
    }
    private static func validMultipartName(_ value: String) -> Bool {
        !value.isEmpty && !value.contains(where: { "=;\"\\".contains($0) })
    }
    private static func hasControl(_ value: String, allowingTab: Bool = false) -> Bool {
        value.utf8.contains { ($0 < 32 && (!allowingTab || $0 != 9)) || $0 == 127 }
    }
    private static func displayName(_ value: Any?, fallback: String) -> String {
        guard let name = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return fallback }
        return String(name.prefix(256))
    }
    private static func headerLine(_ line: String) -> APIField? {
        if let colon = line.firstIndex(of: ":") {
            return APIField(key: line[..<colon].trimmingCharacters(in: .whitespaces),
                            value: line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        if line.hasSuffix(";") { return APIField(key: String(line.dropLast())) }
        return nil
    }
    private static func requestSize(_ request: APIRequest) -> Int {
        let base = request.name.utf8.count + request.method.utf8.count + request.url.utf8.count + request.body.utf8.count
        return [request.query, request.headers, request.form].reduce(base) { total, fields in
            fields.reduce(total) { $0 + $1.key.utf8.count + $1.value.utf8.count }
        }
    }

    private static func checkSize(_ size: Int) throws {
        guard size > 0 else { throw APIProblem("没有可导入或导出的请求内容。") }
        guard size <= byteLimit else { throw limitError() }
    }
    private static func limitError() -> APIProblem { APIProblem("请求内容超过可处理的大小、数量或嵌套限制。") }

    // MARK: - cURL token parsing (POSIX single/double quotes and Bash ANSI-C literals)

    private static func curlOption(_ value: String) -> (String, String?) {
        if value.hasPrefix("--"), let separator = value.firstIndex(of: "=") {
            return (String(value[..<separator]), String(value[value.index(after: separator)...]))
        }
        if !value.hasPrefix("--"), value.count > 2, let flag = value.dropFirst().first,
           "XHdFAeubcmnKTxo".contains(flag), flag != "n" {
            return (String(value.prefix(2)), String(value.dropFirst(2)))
        }
        return (value, nil)
    }

    private static func curlEncodedData(_ value: String) -> String? {
        if value.hasPrefix("@") { return nil }
        if let equals = value.firstIndex(of: "=") {
            let name = value[..<equals]
            let content = urlEncode(String(value[value.index(after: equals)...]))
            return name.isEmpty ? content : "\(name)=\(content)"
        }
        return value.contains("@") ? nil : urlEncode(value)
    }

    private static func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private static func curlTokens(_ text: String) throws -> [String] {
        enum Quote { case bare, single, double, ansi }
        let bytes = Array(text.utf8)
        var tokens: [String] = []
        var current: [UInt8] = []
        var started = false
        var quote = Quote.bare
        var index = 0
        func emit() throws {
            if started {
                guard tokens.count < tokenLimit, let token = String(bytes: current, encoding: .utf8), !current.contains(0) else {
                    throw APIProblem("cURL 文本包含过多参数或无效字符。")
                }
                tokens.append(token)
                current.removeAll(keepingCapacity: true)
                started = false
            }
        }
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if quote == .single {
                if byte == 39 { quote = .bare } else { current.append(byte) }
                continue
            }
            if quote == .ansi {
                if byte == 39 { quote = .bare; continue }
                if byte != 92 { current.append(byte); continue }
                guard index < bytes.count else { throw APIProblem("cURL 转义序列不完整。") }
                let escaped = bytes[index]
                index += 1
                switch escaped {
                case 97: current.append(7)
                case 98: current.append(8)
                case 101, 69: current.append(27)
                case 102: current.append(12)
                case 110: current.append(10)
                case 114: current.append(13)
                case 116: current.append(9)
                case 118: current.append(11)
                case 39, 34, 92, 63: current.append(escaped)
                case 120, 48...55:
                    let radix = escaped == 120 ? 16 : 8
                    var number = radix == 16 ? 0 : Int(escaped - 48)
                    var count = radix == 16 ? 0 : 1
                    while index < bytes.count, count < (radix == 16 ? 2 : 3), let digit = hex(bytes[index]), digit < radix {
                        number = number * radix + digit
                        index += 1
                        count += 1
                    }
                    guard count > 0, number <= 255 else { throw APIProblem("无效的 cURL 转义序列。") }
                    current.append(UInt8(number))
                case 117, 85:
                    var value: UInt32 = 0
                    var count = 0
                    while index < bytes.count, count < (escaped == 117 ? 4 : 8), let digit = hex(bytes[index]) {
                        value = value * 16 + UInt32(digit)
                        index += 1
                        count += 1
                    }
                    guard count > 0, let scalar = UnicodeScalar(value) else { throw APIProblem("无效的 cURL Unicode 转义。") }
                    current.append(contentsOf: String(scalar).utf8)
                default: throw APIProblem("遇到不支持的 cURL 转义序列。")
                }
                continue
            }
            if byte == 92 {
                guard index < bytes.count else { throw APIProblem("cURL 转义序列不完整。") }
                let next = bytes[index]
                if next == 10 || next == 13 && index + 1 < bytes.count && bytes[index + 1] == 10 {
                    index += next == 13 ? 2 : 1
                    continue
                }
                if quote == .double, ![34, 36, 92, 96].contains(next) { current.append(92); continue }
                current.append(next)
                index += 1
                started = true
                continue
            }
            if quote == .double {
                if byte == 34 { quote = .bare }
                else if byte == 36 || byte == 96 { throw APIProblem("cURL 导入不支持 Shell 变量或命令替换。") }
                else { current.append(byte) }
                continue
            }
            switch byte {
            case 9, 32: try emit()
            case 10, 13:
                try emit()
                guard bytes[index...].allSatisfy({ [9, 10, 13, 32].contains($0) }) else {
                    throw APIProblem("只支持一条 cURL 命令；跨行参数必须使用反斜杠续行。")
                }
                index = bytes.count
            case 39: quote = .single; started = true
            case 34: quote = .double; started = true
            case 36 where index < bytes.count && bytes[index] == 39:
                quote = .ansi; started = true; index += 1
            case 36, 96, 59, 124, 38, 60, 62, 40, 41:
                throw APIProblem("cURL 导入不支持 Shell 展开、管道或其他命令。")
            default: current.append(byte); started = true
            }
        }
        guard quote == .bare else { throw APIProblem("cURL 命令包含未闭合的引号。") }
        try emit()
        return tokens
    }

    private static func hex(_ byte: UInt8) -> Int? {
        switch byte {
        case 48...57: return Int(byte - 48)
        case 65...70: return Int(byte - 55)
        case 97...102: return Int(byte - 87)
        default: return nil
        }
    }

    // MARK: - PowerShell literal grammar

    private enum PSToken: Equatable {
        case word(String), literal(String), symbol(String), line
    }

    private struct PSInput {
        let tokens: [PSToken]
        private var index = 0
        init(tokens: [PSToken]) { self.tokens = tokens }
        var peek: PSToken? { index < tokens.count ? tokens[index] : nil }
        var isAtEnd: Bool { peek == nil }
        mutating func take(_ token: PSToken) -> Bool {
            guard peek == token else { return false }
            index += 1
            return true
        }
        mutating func word() -> String? {
            guard case let .word(value) = peek else { return nil }
            index += 1
            return value
        }
        mutating func takeWord(_ expected: String) -> Bool {
            guard case let .word(value) = peek, value.caseInsensitiveCompare(expected) == .orderedSame else { return false }
            index += 1
            return true
        }
        mutating func literal() throws -> String {
            if case let .literal(value) = peek { index += 1; return value }
            // Bare values are allowed only for inert atoms (e.g. GET or 10).
            if case let .word(value) = peek, !value.isEmpty, value.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
            }), !value.hasPrefix("-") { index += 1; return value }
            throw psLiteralError()
        }
    }

    private static func psLiteralError() -> APIProblem { APIProblem("PowerShell 导入仅支持字面请求、请求头以及浏览器生成的 WebSession；不执行表达式或脚本。") }

    private static func powerShellStatements(_ text: String) throws -> [[PSToken]] {
        let bytes = Array(text.utf8)
        var statements: [[PSToken]] = []
        var statement: [PSToken] = []
        var stack: [UInt8] = []
        var index = 0
        var total = 0
        func append(_ token: PSToken) throws {
            total += 1
            guard total <= tokenLimit else { throw limitError() }
            statement.append(token)
        }
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case 9, 32: continue
            case 10, 13, 59:
                if byte == 13, index < bytes.count, bytes[index] == 10 { index += 1 }
                if stack.isEmpty {
                    if !statement.isEmpty { statements.append(statement); statement = [] }
                } else { try append(.line) }
            case 96:
                guard index < bytes.count, bytes[index] == 10 || bytes[index] == 13 else { throw psLiteralError() }
                if bytes[index] == 13, index + 1 < bytes.count, bytes[index + 1] == 10 { index += 1 }
                index += 1
            case 39, 34:
                var buffer: [UInt8] = []
                var closed = false
                while index < bytes.count {
                    let next = bytes[index]
                    index += 1
                    if next == byte {
                        if index < bytes.count, bytes[index] == byte { buffer.append(byte); index += 1 }
                        else { closed = true; break }
                    } else if byte == 34, next == 36 {
                        throw psLiteralError()
                    } else if byte == 34, next == 96 {
                        guard index < bytes.count else { throw psLiteralError() }
                        let escape = bytes[index]
                        index += 1
                        switch escape {
                        case 97: buffer.append(7)
                        case 98: buffer.append(8)
                        case 101: buffer.append(27)
                        case 102: buffer.append(12)
                        case 110: buffer.append(10)
                        case 114: buffer.append(13)
                        case 116: buffer.append(9)
                        case 118: buffer.append(11)
                        case 10: break
                        case 13:
                            if index < bytes.count, bytes[index] == 10 { index += 1 }
                        default: buffer.append(escape)
                        }
                    } else { buffer.append(next) }
                }
                guard closed, !buffer.contains(0), let literal = String(bytes: buffer, encoding: .utf8) else { throw psLiteralError() }
                try append(.literal(literal))
            case 64:
                guard index < bytes.count, bytes[index] == 123 else { throw psLiteralError() }
                index += 1
                stack.append(125)
                try append(.symbol("@{"))
            case 40:
                stack.append(41)
                try append(.symbol("("))
            case 41, 125:
                guard stack.popLast() == byte else { throw psLiteralError() }
                try append(.symbol(byte == 41 ? ")" : "}"))
            case 44, 61:
                try append(.symbol(byte == 44 ? "," : "="))
            case 0, 35, 38, 60, 62, 123, 124: throw psLiteralError()
            default:
                let start = index - 1
                while index < bytes.count, ![0, 9, 10, 13, 32, 34, 35, 38, 39, 40, 41, 44, 59, 60, 61, 62, 64, 96, 123, 124, 125].contains(bytes[index]) {
                    index += 1
                }
                try append(.word(String(decoding: bytes[start..<index], as: UTF8.self)))
            }
            guard stack.count <= depthLimit else { throw limitError() }
        }
        guard stack.isEmpty else { throw psLiteralError() }
        if !statement.isEmpty { statements.append(statement) }
        return statements
    }
}
