import Foundation
import WorkbenchConnectors

enum APIPowerShellAdapter {
    private static let path = "PowerShell"

    static func importRequest(_ text: String) throws -> APIInterchange.Preview {
        try APIInterchangePolicy.checkSize(text.utf8.count)
        // Lex the entire input first, so syntax and resource limits still precede grammar errors.
        let statements = try powerShellStatements(text)
        var notes = APIInterchangePolicy.Notes()
        let draft = try parseStatements(statements, notes: &notes)
        let request = try APIInterchangePolicy.finish(draft, path: path, notes: &notes)
        return APIInterchange.Preview(collection: APICollection(name: path, requests: [request]), warnings: notes.values)
    }

    // MARK: - Statement grammar

    private static func parseStatements(_ statements: [[PSToken]], notes: inout APIInterchangePolicy.Notes) throws -> APIInterchangePolicy.Draft {
        var session = PSSession()
        var request: PSRequest?
        for statement in statements {
            var input = PSInput(tokens: statement)
            if input.takeWord("Invoke-WebRequest") {
                guard request == nil else { throw APIProblem(localized: "每次只能导入一条 Invoke-WebRequest。") }
                request = try PSRequest.parse(&input, session: session, notes: &notes)
            } else {
                guard request == nil else { throw psLiteralError() }
                try session.parsePrelude(&input, notes: &notes)
            }
        }
        guard var request, !request.draft.url.isEmpty else { throw APIProblem(localized: "未找到包含 -Uri 的 Invoke-WebRequest。") }
        request.completeDraft(session: session)
        return request.draft
    }

    private struct PSSession {
        var variable: String?
        var agent: String?

        mutating func parsePrelude(_ input: inout PSInput, notes: inout APIInterchangePolicy.Notes) throws {
            guard let member = input.word()?.lowercased(), member.hasPrefix("$") else { throw psLiteralError() }
            if !member.contains("."), input.take(.symbol(.equals)), input.takeWord("New-Object"),
               input.takeWord("Microsoft.PowerShell.Commands.WebRequestSession"), input.isAtEnd {
                variable = member
                agent = nil
                return
            }
            guard let variable else { throw psLiteralError() }
            switch member {
            case variable + ".useragent":
                guard input.take(.symbol(.equals)) else { throw psLiteralError() }
                agent = try input.literal()
                guard input.isAtEnd else { throw psLiteralError() }
            case variable + ".cookies.add":
                try Self.discardCookie(&input)
                notes.add(path, "已丢弃浏览器 WebSession Cookie。")
            default:
                throw psLiteralError()
            }
        }

        private static func discardCookie(_ input: inout PSInput) throws {
            guard input.take(.symbol(.openParen)), input.take(.symbol(.openParen)), input.takeWord("New-Object"),
                  input.takeWord("System.Net.Cookie"), input.take(.symbol(.openParen)) else { throw psLiteralError() }
            for part in 0..<4 {
                _ = try input.literal()
                if part < 3, !input.take(.symbol(.comma)) { throw psLiteralError() }
            }
            guard input.take(.symbol(.closeParen)), input.take(.symbol(.closeParen)), input.take(.symbol(.closeParen)),
                  input.isAtEnd else { throw psLiteralError() }
        }
    }

    private enum PSOption: String {
        case useBasicParsing = "-usebasicparsing"
        case uri = "-uri", method = "-method", contentType = "-contenttype", userAgent = "-useragent"
        case headers = "-headers", body = "-body", webSession = "-websession", timeout = "-timeoutsec"
        case skipCertificateCheck = "-skipcertificatecheck"
        case allowUnencryptedAuthentication = "-allowunencryptedauthentication"
        case preserveAuthorizationOnRedirect = "-preserveauthorizationonredirect"

        static func parse(_ input: inout PSInput) throws -> Self {
            guard let flag = input.word()?.lowercased(), flag.hasPrefix("-") else { throw psLiteralError() }
            guard let option = Self(rawValue: flag) else {
                throw APIProblem(localized: "遇到不支持的 Invoke-WebRequest 参数；只允许复制出来的字面请求。")
            }
            return option
        }
    }

    private struct PSRequest {
        var draft = APIInterchangePolicy.Draft()
        private var usesSession = false
        private var bodyProvided = false

        static func parse(_ input: inout PSInput, session: PSSession, notes: inout APIInterchangePolicy.Notes) throws -> Self {
            var request = Self()
            while !input.isAtEnd {
                let option = try PSOption.parse(&input)
                try request.apply(option, input: &input, session: session, notes: &notes)
            }
            return request
        }

        private mutating func apply(_ option: PSOption, input: inout PSInput, session: PSSession, notes: inout APIInterchangePolicy.Notes) throws {
            switch option {
            case .useBasicParsing: break
            case .uri: draft.url = try input.literal()
            case .method: draft.method = try input.literal()
            case .contentType: draft.headers.append(APIField(key: "Content-Type", value: try input.literal()))
            case .userAgent: draft.headers.append(APIField(key: "User-Agent", value: try input.literal()))
            case .headers: draft.headers += try Self.readHeaders(&input)
            case .body:
                bodyProvided = true
                draft.body = try Self.readBody(&input)
            case .webSession:
                usesSession = true
                guard let variable = input.word(), variable.hasPrefix("$") else { throw psLiteralError() }
                if variable.lowercased() != session.variable { notes.add(path, "已忽略不支持的 WebSession 引用。") }
            case .timeout:
                if let seconds = Self.readTimeout(&input) { draft.timeout = seconds }
                else { notes.add(path, "已忽略不支持的超时设置。") }
            case .skipCertificateCheck, .allowUnencryptedAuthentication, .preserveAuthorizationOnRedirect:
                notes.add(path, "已忽略不安全的传输选项。")
            }
        }

        private static func readHeaders(_ input: inout PSInput) throws -> [APIField] {
            guard input.take(.symbol(.openHeaders)) else { throw psLiteralError() }
            var headers: [APIField] = []
            while !input.take(.symbol(.closeHeaders)) {
                if input.take(.line) { continue }
                let key = try input.literal()
                guard input.take(.symbol(.equals)) else { throw psLiteralError() }
                headers.append(APIField(key: key, value: try input.literal()))
                guard input.peek == .symbol(.closeHeaders) || input.take(.line) else { throw psLiteralError() }
            }
            return headers
        }

        private static func readBody(_ input: inout PSInput) throws -> String {
            guard input.take(.symbol(.openParen)) else { return try input.literal() }
            guard input.takeWord("[System.Text.Encoding]::UTF8.GetBytes"), input.take(.symbol(.openParen)) else {
                throw psLiteralError()
            }
            let body = try input.literal()
            guard input.take(.symbol(.closeParen)), input.take(.symbol(.closeParen)) else { throw psLiteralError() }
            return body
        }

        private static func readTimeout(_ input: inout PSInput) -> Double? {
            // Unlike other option values, a timeout consumes any word, even if it looks like a flag.
            let value = input.word() ?? (try? input.literal())
            guard let value, let seconds = Double(value), seconds.isFinite, seconds > 0, seconds <= 3600 else { return nil }
            return seconds
        }

        mutating func completeDraft(session: PSSession) {
            // Any -WebSession flag enables the agent fallback, even if its reference was ignored.
            if usesSession, let agent = session.agent, !draft.headers.contains(where: { $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame }) {
                draft.headers.append(APIField(key: "User-Agent", value: agent))
            }
            guard bodyProvided else { return }
            let contentType = APIInterchangePolicy.contentType(draft.headers)
            if APIInterchangePolicy.isJSON(contentType) {
                draft.bodyKind = .json
            } else if contentType == "application/x-www-form-urlencoded" {
                draft.bodyKind = .form
                draft.form = APIInterchangePolicy.queryFields(draft.body, plusAsSpace: true)
                draft.body = ""
            } else {
                draft.bodyKind = .text
            }
        }
    }

    // MARK: - Token cursor

    private enum PSSymbol: Equatable {
        case openHeaders, closeHeaders, openParen, closeParen, comma, equals
    }

    private enum PSToken: Equatable {
        case word(String), literal(String), symbol(PSSymbol), line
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

    // MARK: - Lexing and statement boundaries

    private static func powerShellStatements(_ text: String) throws -> [[PSToken]] {
        var lexer = PSLexer(text)
        var statements: [[PSToken]] = []
        var statement: [PSToken] = []
        var closing: [PSSymbol] = []
        var total = 0
        while let token = try lexer.next() {
            switch token {
            case .line where closing.isEmpty:
                if !statement.isEmpty { statements.append(statement); statement = [] }
                continue
            case .symbol(.openHeaders): closing.append(.closeHeaders)
            case .symbol(.openParen): closing.append(.closeParen)
            case .symbol(let symbol) where symbol == .closeHeaders || symbol == .closeParen:
                guard closing.popLast() == symbol else { throw psLiteralError() }
            default: break
            }
            total += 1
            guard total <= APIInterchangePolicy.tokenLimit, closing.count <= APIInterchangePolicy.depthLimit else {
                throw APIInterchangePolicy.limitError()
            }
            statement.append(token)
        }
        guard closing.isEmpty else { throw psLiteralError() }
        if !statement.isEmpty { statements.append(statement) }
        return statements
    }

    /// Bytes that terminate unquoted words. A dollar sign is only special inside double quotes;
    /// otherwise it stays part of a word for the grammar to validate.
    private enum PSMarker: UInt8 {
        case nul = 0, tab = 9, lf = 10, cr = 13, space = 32, doubleQuote = 34, hash = 35, ampersand = 38
        case singleQuote = 39, openParen = 40, closeParen = 41, comma = 44, semicolon = 59, lessThan = 60
        case equals = 61, greaterThan = 62, at = 64, backtick = 96, openBrace = 123, pipe = 124, closeBrace = 125
    }

    private struct PSLexer {
        private let bytes: [UInt8]
        private var index = 0
        private static let escapes: [UInt8: UInt8] = [
            97: 7, 98: 8, 101: 27, 102: 12, 110: 10, 114: 13, 116: 9, 118: 11 // a, b, e, f, n, r, t, v
        ]

        init(_ text: String) { bytes = Array(text.utf8) }

        mutating func next() throws -> PSToken? {
            while let byte = advance() {
                guard let marker = PSMarker(rawValue: byte) else { return readWord(startingAt: index - 1) }
                switch marker {
                case .tab, .space: continue
                case .lf, .cr, .semicolon:
                    consumeLineFeed(after: marker)
                    return .line
                case .backtick: try readContinuation()
                case .singleQuote, .doubleQuote: return .literal(try readQuoted(marker))
                case .at:
                    guard take(.openBrace) else { throw psLiteralError() }
                    return .symbol(.openHeaders)
                case .closeBrace: return .symbol(.closeHeaders)
                case .openParen: return .symbol(.openParen)
                case .closeParen: return .symbol(.closeParen)
                case .comma: return .symbol(.comma)
                case .equals: return .symbol(.equals)
                case .nul, .hash, .ampersand, .lessThan, .greaterThan, .openBrace, .pipe: throw psLiteralError()
                }
            }
            return nil
        }

        private var peek: UInt8? { index < bytes.count ? bytes[index] : nil }

        private mutating func advance() -> UInt8? {
            guard let byte = peek else { return nil }
            index += 1
            return byte
        }

        private mutating func take(_ marker: PSMarker) -> Bool {
            guard peek == marker.rawValue else { return false }
            index += 1
            return true
        }

        private mutating func readWord(startingAt start: Int) -> PSToken {
            while let byte = peek, PSMarker(rawValue: byte) == nil { index += 1 }
            return .word(String(decoding: bytes[start..<index], as: UTF8.self))
        }

        private mutating func consumeLineFeed(after marker: PSMarker) {
            if marker == .cr { _ = take(.lf) }
        }

        private mutating func readContinuation() throws {
            if take(.cr) { consumeLineFeed(after: .cr) }
            else if !take(.lf) { throw psLiteralError() }
        }

        private mutating func readQuoted(_ quote: PSMarker) throws -> String {
            var buffer: [UInt8] = []
            while let byte = advance() {
                if byte == quote.rawValue {
                    if take(quote) { buffer.append(byte); continue }
                    guard !buffer.contains(0), let literal = String(bytes: buffer, encoding: .utf8) else { throw psLiteralError() }
                    return literal
                }
                if quote == .doubleQuote {
                    if byte == 36 { throw psLiteralError() } // unescaped $
                    if byte == PSMarker.backtick.rawValue {
                        if let escaped = try readEscape() { buffer.append(escaped) }
                        continue
                    }
                }
                buffer.append(byte)
            }
            throw psLiteralError()
        }

        private mutating func readEscape() throws -> UInt8? {
            guard let byte = advance() else { throw psLiteralError() }
            if byte == PSMarker.lf.rawValue { return nil }
            if byte == PSMarker.cr.rawValue { consumeLineFeed(after: .cr); return nil }
            return Self.escapes[byte] ?? byte
        }
    }
}
