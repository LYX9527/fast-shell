import Foundation
import WorkbenchConnectors

enum APICurlAdapter {
    static func importRequest(_ text: String) throws -> APIInterchange.Preview {
        try APIInterchangePolicy.checkSize(text.utf8.count)
        let tokens = try curlTokens(text)
        guard let command = tokens.first?.lowercased(), ["curl", "curl.exe"].contains(command) else {
            throw APIProblem(localized: "请粘贴以 curl 开头的命令。")
        }
        var parser = ImportParser()
        try parser.parse(tokens.dropFirst())
        return try parser.finish()
    }

    private struct ImportParser {
        var draft = APIInterchangePolicy.Draft()
        var notes = APIInterchangePolicy.Notes()
        let path = "cURL"
        var data: [String] = []
        var hasData = false
        var sawDataOption = false
        var asQuery = false
        var head = false
        var multipart = false
        var json = false

        mutating func parse(_ arguments: ArraySlice<String>) throws {
            var args = arguments.makeIterator()
            var positionalOnly = false
            while let token = args.next() {
                if !positionalOnly, token == "--" { positionalOnly = true; continue }
                if positionalOnly || !token.hasPrefix("-") { try assignURL(token); continue }
                let (flag, inline) = curlOption(token)
                if inline != nil, ["-G", "--get", "-I", "--head", "-L", "--location", "--location-trusted",
                                   "-k", "--insecure", "--compressed", "-s", "--silent", "-S", "--show-error", "-sS", "-Ss"].contains(flag) {
                    throw APIProblem(localized: "cURL 开关不接受值。")
                }
                try apply(flag) {
                    guard let value = inline ?? args.next() else { throw APIProblem(localized: "cURL 参数缺少值。") }
                    return value
                }
                guard draft.headers.count <= APIInterchangePolicy.fieldLimit, draft.form.count <= APIInterchangePolicy.fieldLimit,
                      draft.extraQuery.count <= APIInterchangePolicy.fieldLimit else { throw APIInterchangePolicy.limitError() }
            }
        }

        private mutating func assignURL(_ value: String) throws {
            guard draft.url.isEmpty, !value.isEmpty else { throw APIProblem(localized: "每次只能导入一个 cURL 请求地址。") }
            draft.url = value
        }

        private mutating func apply(_ flag: String, argument: () throws -> String) throws {
            switch flag {
            case "--url": try assignURL(argument())
            case "-X", "--request": draft.method = try argument()
            case "-H", "--header": try addHeader(argument())
            case "-A", "--user-agent": try addHeaderField(.init(key: "User-Agent", value: argument()))
            case "-e", "--referer": try addHeaderField(.init(key: "Referer", value: argument()))
            case "-d", "--data", "--data-ascii", "--data-binary", "--data-raw", "--data-urlencode", "--json":
                try addData(flag, value: argument())
            case "--url-query":
                let value = try argument()
                if let encoded = value.hasPrefix("+") ? String(value.dropFirst()) : curlEncodedData(value) {
                    draft.extraQuery += APIInterchangePolicy.queryFields(encoded, plusAsSpace: false)
                } else { notes.add(path, "已忽略查询参数文件引用。") }
            case "-F", "--form", "--form-string": addForm(flag, value: try argument())
            case "-G", "--get": asQuery = true
            case "-I", "--head": head = true
            case "-m", "--max-time":
                if let seconds = Double(try argument()), seconds.isFinite, seconds > 0, seconds <= 3600 {
                    draft.timeout = seconds
                } else { notes.add(path, "已忽略不支持的超时设置。") }
            case "-L", "--location": draft.redirects = true
            case "--compressed", "-s", "--silent", "-S", "--show-error", "-sS", "-Ss", "-g", "--globoff", "-q", "--disable": break
            case "-b", "--cookie":
                let value = try argument()
                if value.contains("=") { try addHeaderField(.init(key: "Cookie", value: value)) }
                else { notes.add(path, "已忽略 Cookie 文件引用或 Cookie 容器选项。") }
            case "-u", "--user", "-c", "--cookie-jar", "--oauth2-bearer", "--proxy-user", "--netrc-file":
                _ = try argument()
                notes.add(path, "已丢弃认证、Cookie 或凭据文件参数。")
            case "--basic", "--digest", "--ntlm", "--negotiate", "--anyauth", "-n", "--netrc", "--netrc-optional":
                notes.add(path, "已忽略认证选项。")
            case "-k", "--insecure":
                draft.insecureSkipTLSVerify = true
            case "--location-trusted": notes.add(path, "已忽略不安全的传输选项。")
            case "-K", "--config", "-T", "--upload-file", "-o", "--output", "-x", "--proxy", "--resolve",
                 "--cert", "--key", "--cacert", "--connect-timeout", "--request-target", "--referer-file":
                _ = try argument()
                notes.add(path, "已忽略不支持的文件、目标或传输选项。")
            case "--next", "-:": throw APIProblem(localized: "不支持在同一条 cURL 命令中导入多个请求。")
            default: notes.add(path, "已忽略不支持的 cURL 选项；请核对预览。")
            }
        }

        private mutating func addHeader(_ line: String) throws {
            guard !line.hasPrefix("@") else { throw APIProblem(localized: "cURL 导入不会读取请求头文件；请粘贴每一条请求头。") }
            if let colon = line.firstIndex(of: ":") {
                let key = String(line[..<colon])
                let value = String(line[line.index(after: colon)...])
                let suppresses = value.utf8.allSatisfy { $0 == 32 || $0 == 9 }
                try addHeaderField(.init(key: key, value: value, suppressesHeader: suppresses ? true : nil))
            } else if line.hasSuffix(";") {
                try addHeaderField(.init(key: String(line.dropLast())))
            } else {
                throw APIProblem(localized: "cURL 请求头应使用「名称:值」、「名称:」或「名称;」。")
            }
        }

        private mutating func addHeaderField(_ header: APIField) throws {
            guard APITransport.isToken(header.key), APITransport.isHeaderValue(header.value) else {
                throw APIProblem(localized: "HTTP 请求头名称或值无效。")
            }
            if APITransport.isManagedHeader(header.key) || header.suppressesHeader == true {
                notes.add(path, "已保留传输层管理或明确禁用的请求头；发送前需禁用或删除该行。")
            }
            var literal = header
            literal.usesLiteralHeaderValue = true
            draft.headers.append(literal)
        }

        private mutating func addData(_ flag: String, value: String) throws {
            sawDataOption = true
            if flag == "--data-urlencode" {
                if let encoded = curlEncodedData(value) { data.append(encoded); hasData = true }
                else { notes.add(path, "已忽略正文文件引用。") }
            } else if flag != "--data-raw", value.hasPrefix("@") {
                notes.add(path, "已忽略正文文件引用。")
            } else {
                hasData = true
                if flag == "--json" {
                    if !json, !data.isEmpty { throw APIProblem(localized: "无法导入混合的 cURL JSON 和表单正文。") }
                    json = true
                } else if json { throw APIProblem(localized: "无法导入混合的 cURL JSON 和表单正文。") }
                data.append(value)
            }
        }

        private mutating func addForm(_ flag: String, value: String) {
            multipart = true
            guard let equals = value.firstIndex(of: "=") else {
                notes.add(path, "已忽略无法解析的 multipart 字段。")
                return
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
        }

        mutating func finish() throws -> APIInterchange.Preview {
            guard !draft.url.isEmpty else { throw APIProblem(localized: "cURL 命令缺少请求地址。") }
            if multipart, hasData { throw APIProblem(localized: "无法导入混合的 cURL multipart 和 data 正文。") }
            draft.method = draft.method ?? (head ? "HEAD" : (asQuery || (!sawDataOption && !multipart) ? "GET" : "POST"))
            if multipart {
                draft.bodyKind = .multipart
            } else if hasData {
                let combined = data.joined(separator: json ? "" : "&")
                if asQuery {
                    draft.extraQuery += APIInterchangePolicy.queryFields(combined, plusAsSpace: true)
                } else {
                    if json, !draft.headers.contains(where: { $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame }) {
                        draft.headers.append(APIField(key: "Content-Type", value: "application/json"))
                    }
                    if json, !draft.headers.contains(where: { $0.key.caseInsensitiveCompare("Accept") == .orderedSame }) {
                        draft.headers.append(APIField(key: "Accept", value: "application/json"))
                    }
                    let declared = APIInterchangePolicy.contentType(draft.headers)
                    let looksJSON = ["{", "["].contains { combined.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix($0) }
                    if json || APIInterchangePolicy.isJSON(declared) || looksJSON {
                        draft.bodyKind = .json
                        draft.body = combined
                    } else if (declared == nil || declared == "application/x-www-form-urlencoded"),
                              combined.split(separator: "&").allSatisfy({ $0.contains("=") }) {
                        draft.bodyKind = .form
                        draft.form = APIInterchangePolicy.queryFields(combined, plusAsSpace: true)
                    } else {
                        draft.bodyKind = .text
                        draft.body = combined
                    }
                }
            }
            let request = try APIInterchangePolicy.finish(draft, path: path, notes: &notes, preservingHeaders: true)
            return APIInterchange.Preview(collection: APICollection(name: "cURL", requests: [request]), warnings: notes.values)
        }
    }

    static func exportRequest(_ request: APIRequest, inheritedAuth: APIAuth? = nil, preservingHeaders: Bool = false) throws -> String {
        let keys = APIInterchangePolicy.credentialKeys(request.auth).union(inheritedAuth.map(APIInterchangePolicy.credentialKeys) ?? [])
        let request = try APIInterchangePolicy.shareable(request, credentialKeys: keys, preservingHeaders: preservingHeaders)
        let query = request.query.filter(\.enabled)
        let url = APIInterchangePolicy.joinedURL(request.url, query: query)
        var parts = ["curl", "-q", "--globoff", "--request", shellQuote(request.method), "--url", shellQuote(url)]
        if request.insecureSkipTLSVerify { parts.append("--insecure") }
        if request.followsRedirects { parts.append("--location") }
        if request.timeout.isFinite, request.timeout > 0 { parts += ["--max-time", String(request.timeout)] }
        for field in request.headers where field.enabled {
            let line = field.value.isEmpty && field.suppressesHeader != true ? "\(field.key);" : "\(field.key):\(field.value)"
            parts += ["--header", shellQuote(line)]
        }
        if request.method.uppercased() != "HEAD" {
            switch request.bodyKind {
            case .json:
                if !request.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if APIInterchangePolicy.contentType(request.headers) == nil { parts += ["--header", shellQuote("Content-Type: application/json")] }
                    parts += ["--data-raw", shellQuote(request.body)]
                }
            case .text:
                if !request.body.isEmpty {
                    if APIInterchangePolicy.contentType(request.headers) == nil { parts += ["--header", shellQuote("Content-Type: text/plain; charset=utf-8")] }
                    parts += ["--data-raw", shellQuote(request.body)]
                }
            case .form:
                let activeForm = request.form.filter { $0.enabled && !$0.isEmpty }
                if !activeForm.isEmpty {
                    parts += ["--data-raw", shellQuote(APIInterchangePolicy.renderQuery(activeForm))]
                }
            case .multipart:
                for field in request.form where field.enabled && validMultipartName(field.key) {
                    parts += ["--form-string", shellQuote("\(field.key)=\(field.value)")]
                }
            case .none, .graphQL: break
            }
        }
        let command = parts.joined(separator: " ")
        try APIInterchangePolicy.checkSize(command.utf8.count)
        return command
    }

    private static func validMultipartName(_ value: String) -> Bool {
        !value.isEmpty && !value.contains(where: { "=;\"\\".contains($0) })
    }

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
            let content = APIInterchangePolicy.urlEncode(String(value[value.index(after: equals)...]))
            return name.isEmpty ? content : "\(name)=\(content)"
        }
        return value.contains("@") ? nil : APIInterchangePolicy.urlEncode(value)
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
                guard tokens.count < APIInterchangePolicy.tokenLimit, let token = String(bytes: current, encoding: .utf8), !current.contains(0) else {
                    throw APIProblem(localized: "cURL 文本包含过多参数或无效字符。")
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
                guard index < bytes.count else { throw APIProblem(localized: "cURL 转义序列不完整。") }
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
                    guard count > 0, number <= 255 else { throw APIProblem(localized: "无效的 cURL 转义序列。") }
                    current.append(UInt8(number))
                case 117, 85:
                    var value: UInt32 = 0
                    var count = 0
                    while index < bytes.count, count < (escaped == 117 ? 4 : 8), let digit = hex(bytes[index]) {
                        value = value * 16 + UInt32(digit)
                        index += 1
                        count += 1
                    }
                    guard count > 0, let scalar = UnicodeScalar(value) else { throw APIProblem(localized: "无效的 cURL Unicode 转义。") }
                    current.append(contentsOf: String(scalar).utf8)
                default: throw APIProblem(localized: "遇到不支持的 cURL 转义序列。")
                }
                continue
            }
            if byte == 92 {
                guard index < bytes.count else { throw APIProblem(localized: "cURL 转义序列不完整。") }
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
                else if byte == 36 || byte == 96 { throw APIProblem(localized: "cURL 导入不支持 Shell 变量或命令替换。") }
                else { current.append(byte) }
                continue
            }
            switch byte {
            case 9, 32: try emit()
            case 10, 13:
                try emit()
                guard bytes[index...].allSatisfy({ [9, 10, 13, 32].contains($0) }) else {
                    throw APIProblem(localized: "只支持一条 cURL 命令；跨行参数必须使用反斜杠续行。")
                }
                index = bytes.count
            case 39: quote = .single; started = true
            case 34: quote = .double; started = true
            case 36 where index < bytes.count && bytes[index] == 39:
                quote = .ansi; started = true; index += 1
            case 36, 96, 59, 124, 38, 60, 62, 40, 41:
                throw APIProblem(localized: "cURL 导入不支持 Shell 展开、管道或其他命令。")
            default: current.append(byte); started = true
            }
        }
        guard quote == .bare else { throw APIProblem(localized: "cURL 命令包含未闭合的引号。") }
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

}
