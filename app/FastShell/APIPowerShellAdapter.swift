import Foundation
import WorkbenchConnectors

enum APIPowerShellAdapter {
    static func importRequest(_ text: String) throws -> APIInterchange.Preview {
        try APIInterchangePolicy.checkSize(text.utf8.count)
        let statements = try powerShellStatements(text)
        let path = "PowerShell"
        var notes = APIInterchangePolicy.Notes()
        var draft = APIInterchangePolicy.Draft()
        var sawRequest = false
        var sessionVariable: String?
        var sessionAgent: String?
        var usesSession = false
        var bodyProvided = false
        for statement in statements {
            var input = PSInput(tokens: statement)
            if input.takeWord("Invoke-WebRequest") {
                guard !sawRequest else { throw APIProblem(localized: "每次只能导入一条 Invoke-WebRequest。") }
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
                    default: throw APIProblem(localized: "遇到不支持的 Invoke-WebRequest 参数；只允许复制出来的字面请求。")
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
        guard sawRequest, !draft.url.isEmpty else { throw APIProblem(localized: "未找到包含 -Uri 的 Invoke-WebRequest。") }
        if usesSession, let sessionAgent, !draft.headers.contains(where: { $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame }) {
            draft.headers.append(APIField(key: "User-Agent", value: sessionAgent))
        }
        if bodyProvided {
            if APIInterchangePolicy.isJSON(APIInterchangePolicy.contentType(draft.headers)) {
                draft.bodyKind = .json
            } else if APIInterchangePolicy.contentType(draft.headers) == "application/x-www-form-urlencoded" {
                draft.bodyKind = .form
                draft.form = APIInterchangePolicy.queryFields(draft.body, plusAsSpace: true)
                draft.body = ""
            } else {
                draft.bodyKind = .text
            }
        }
        let request = try APIInterchangePolicy.finish(draft, path: path, notes: &notes)
        return APIInterchange.Preview(collection: APICollection(name: "PowerShell", requests: [request]), warnings: notes.values)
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

    private static func psLiteralError() -> APIProblem { APIProblem(localized: "PowerShell 导入仅支持字面请求、请求头以及浏览器生成的 WebSession；不执行表达式或脚本。") }

    private static func powerShellStatements(_ text: String) throws -> [[PSToken]] {
        let bytes = Array(text.utf8)
        var statements: [[PSToken]] = []
        var statement: [PSToken] = []
        var stack: [UInt8] = []
        var index = 0
        var total = 0
        func append(_ token: PSToken) throws {
            total += 1
            guard total <= APIInterchangePolicy.tokenLimit else { throw APIInterchangePolicy.limitError() }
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
            guard stack.count <= APIInterchangePolicy.depthLimit else { throw APIInterchangePolicy.limitError() }
        }
        guard stack.isEmpty else { throw psLiteralError() }
        if !statement.isEmpty { statements.append(statement) }
        return statements
    }
}
