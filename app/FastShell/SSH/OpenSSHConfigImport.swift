import Foundation

/// A bounded static preview. It never opens a file, expands a path, or executes a command.
enum OpenSSHConfigImport {
    static let maxInputBytes = 256 * 1024
    private static let maxLineBytes = 8 * 1024
    private static let maxLines = 4_096
    private static let maxAliases = 256
    private static let maxJumpHosts = 3
    static let maxIncludeFiles = 16
    private static let maxIncludeDepth = 4

    struct Preview {
        let hosts: [Host]
        let warnings: [String]
    }

    struct Host: Identifiable {
        var id: String { alias }
        let alias: String
        let hostname: String
        let user: String?
        let port: UInt16
        let identityFiles: [String]
        let jumpAliases: [String]
        let warnings: [String]
        let canImport: Bool
    }

    enum ParseError: LocalizedError {
        case tooLarge, invalidText, tooManyLines, longLine(Int), tooManyAliases

        var errorDescription: String? {
            switch self {
            case .tooLarge: WorkbenchLocalization.string("SSH 配置不能超过 256 KiB。")
            case .invalidText: WorkbenchLocalization.string("SSH 配置必须是无 BOM、无特殊控制字符的 UTF-8 文本。")
            case .tooManyLines: WorkbenchLocalization.string("SSH 配置不能超过 4096 行。")
            case .longLine(let line): WorkbenchLocalization.string("SSH 配置第 \(line) 行超过 8 KiB。")
            case .tooManyAliases: WorkbenchLocalization.string("SSH 配置不能超过 256 个具体 Host 别名。")
            }
        }
    }

    static func parse(_ data: Data, selectedIncludes: [String: Data] = [:]) throws -> Preview {
        var remainingBytes = maxInputBytes
        var number = 0
        var global = Diagnostics()
        global.add(WorkbenchLocalization.string("预览只分析选中的文件，不读取系统 SSH 配置、密钥文件或 SSH Agent。"))
        if !selectedIncludes.isEmpty {
            global.add(WorkbenchLocalization.string("行号按展开已选 Include 文件后的顺序计数。"))
        }
        var globalBlockers = Diagnostics()
        var discovered = [String]()
        var seen = Set<String>()
        var sections = [Section(scope: .all, line: 0)]

        func read(_ input: Data, stack: Set<String>) throws {
            guard input.count <= remainingBytes else { throw ParseError.tooLarge }
            remainingBytes -= input.count
            guard !input.starts(with: [0xef, 0xbb, 0xbf]), let text = String(data: input, encoding: .utf8),
                  !text.unicodeScalars.contains(where: unsupportedScalar) else { throw ParseError.invalidText }
            let lines = text.utf8.split(separator: 0x0a, omittingEmptySubsequences: false)
            // A final newline terminates the last line, rather than introducing another one.
            let count = lines.count - (lines.last?.isEmpty == true ? 1 : 0)
            guard count <= maxLines - number else { throw ParseError.tooManyLines }
            for line in lines.prefix(count) {
                number += 1
                guard number <= maxLines else { throw ParseError.tooManyLines }
                guard line.count <= maxLineBytes else { throw ParseError.longLine(number) }
                let bytes = Array(line.last == 0x0d ? line.dropLast() : line[...])
                guard !bytes.contains(0x0d) else { throw ParseError.invalidText }
                guard let head = directive(in: bytes) else { continue }
                switch head.keyword {
                case "include":
                    let at = number
                    guard case .all = sections[sections.count - 1].scope,
                          let paths = arguments(in: bytes, from: head.start), !paths.isEmpty,
                          stack.count < maxIncludeDepth,
                          paths.allSatisfy({ isLiteralInclude($0) && selectedIncludes[$0] != nil && !stack.contains($0) }) else {
                        globalBlockers.add(WorkbenchLocalization.string("第 \(at) 行：Include 仅支持无条件引用已选文件的字面绝对路径，不支持循环。"))
                        continue
                    }
                    // OpenSSH restores the caller's active scope after each file.
                    for path in paths {
                        sections.append(Section(scope: .all, line: at))
                        if let included = selectedIncludes[path] { try read(included, stack: stack.union([path])) }
                    }
                    sections.append(Section(scope: .all, line: at))
                case "match":
                    if let scope = staticMatch(arguments(in: bytes, from: head.start)) {
                        sections.append(Section(scope: scope, line: number))
                    } else {
                        globalBlockers.add(WorkbenchLocalization.string("第 \(number) 行：Match 仅支持 all 或静态 originalhost 模式。不会运行命令。"))
                        sections.append(Section(scope: .skipped, line: number))
                    }
                case "":
                    // An unrecognized keyword spelling (e.g. quoted "Host") may be a section boundary.
                    globalBlockers.add(WorkbenchLocalization.string("第 \(number) 行：不支持此指令的写法，无法确认其适用范围。"))
                    sections.append(Section(scope: .skipped, line: number))
                case "host":
                    guard let patterns = arguments(in: bytes, from: head.start), !patterns.isEmpty,
                          patterns.allSatisfy(isHostPattern) else {
                        globalBlockers.add(WorkbenchLocalization.string("第 \(number) 行：不支持此 Host 声明，无法确认其适用范围。"))
                        sections.append(Section(scope: .skipped, line: number))
                        continue
                    }
                    for alias in patterns where isAlias(alias) && seen.insert(alias).inserted {
                        guard discovered.count < maxAliases else { throw ParseError.tooManyAliases }
                        discovered.append(alias)
                    }
                    let scope: Scope
                    if patterns == ["*"] {
                        scope = .all
                    } else if patterns.allSatisfy(isAlias) {
                        scope = .aliases(Set(patterns))
                    } else {
                        scope = .unsupportedPatterns(patterns.map(Pattern.init))
                        global.add(WorkbenchLocalization.string("第 \(number) 行：除单独的 Host * 外，不迁移通配或否定 Host 模式中的设置。"))
                    }
                    sections.append(Section(scope: scope, line: number))
                default:
                    guard !sections[sections.count - 1].scope.ignoresRules else { continue }
                    let values: [String]?
                    switch head.keyword {
                    case "hostname", "user", "port", "identityfile", "proxyjump":
                        values = arguments(in: bytes, from: head.start)
                    case "proxycommand":
                        // Recognize only the exact disabling sentinel. Never tokenize or retain a command.
                        let body = bytes[head.start...]
                        if body.elementsEqual("none".utf8) { values = ["none"] }
                        else { values = !body.isEmpty && body.first != 0x23 ? [] : nil }
                    default:
                        values = nil
                    }
                    sections[sections.count - 1].rules.append(Rule(keyword: head.keyword, values: values, line: number))
                }
            }
        }
        try read(data, stack: [])

        if discovered.isEmpty { global.add(WorkbenchLocalization.string("未找到支持的具体 Host 别名。")) }
        // Bound wildcard matching independently of input size and fail closed if the budget runs out.
        var patternBudget = 2_000_000
        let candidates = discovered.map { alias -> Candidate in
            var candidate = Candidate(alias: alias)
            for section in sections {
                switch section.scope {
                case .all:
                    for rule in section.rules { candidate.apply(rule) }
                case .aliases(let aliases) where aliases.contains(alias):
                    for rule in section.rules { candidate.apply(rule) }
                case .originalHost(let patterns) where patternBudget >= 0:
                    switch matches(patterns, alias: alias, budget: &patternBudget) {
                    case true?: for rule in section.rules { candidate.apply(rule) }
                    case false?: break
                    case nil: globalBlockers.add(WorkbenchLocalization.string("Host 模式过多或过于复杂，无法确认其适用范围。"))
                    }
                case .unsupportedPatterns(let patterns) where patternBudget >= 0:
                    switch matches(patterns, alias: alias, budget: &patternBudget) {
                    case true?: candidate.block(WorkbenchLocalization.string("第 \(section.line) 行：此别名匹配未迁移的 Host 模式。"))
                    case false?: break
                    case nil: globalBlockers.add(WorkbenchLocalization.string("Host 模式过多或过于复杂，无法确认其适用范围。"))
                    }
                default:
                    break
                }
            }
            candidate.finish()
            return candidate
        }
        let blockers = globalBlockers.messages
        let byAlias = Dictionary(uniqueKeysWithValues: candidates.map { ($0.alias, $0) })
        let hosts = candidates.map { original -> Host in
            var candidate = original
            if !blockers.isEmpty {
                candidate.block(WorkbenchLocalization.string("文件包含无法安全解析的全局设置；请查看文件提示。"))
            } else if candidate.canImport, let problem = routeProblem(for: candidate, byAlias: byAlias) {
                candidate.block(problem)
            }
            return Host(alias: candidate.alias, hostname: candidate.hostname, user: candidate.user,
                        port: candidate.port, identityFiles: candidate.identityFiles, jumpAliases: candidate.jumpAliases,
                        warnings: candidate.diagnostics.messages, canImport: candidate.canImport)
        }
        return Preview(hosts: hosts, warnings: blockers + global.messages)
    }

    private struct Diagnostics {
        private var entries = [String]()
        private var omitted = false
        var messages: [String] { omitted ? entries + [WorkbenchLocalization.string("其余提示已省略。")] : entries }

        mutating func add(_ message: @autoclosure () -> String) {
            if entries.count < 12 { entries.append(message()) }
            else { omitted = true }
        }
    }

    private struct Section {
        let scope: Scope
        let line: Int
        var rules = [Rule]()
    }

    private enum Scope {
        case all, aliases(Set<String>), originalHost([Pattern]), unsupportedPatterns([Pattern]), skipped

        var ignoresRules: Bool {
            switch self {
            case .unsupportedPatterns, .skipped: true
            case .all, .aliases, .originalHost: false
            }
        }
    }

    private struct Rule {
        let keyword: String
        let values: [String]?
        let line: Int
        var argument: String? { values?.count == 1 && values?.first?.isEmpty == false ? values?.first : nil }
    }

    private struct Candidate {
        let alias: String
        var hostname: String
        var user: String?
        var port: UInt16 = 22
        var identityFiles = [String]()
        var jumpAliases = [String]()
        var diagnostics = Diagnostics()
        var canImport = true
        private var seenOptions = Set<String>()
        private var seenIdentities = Set<Data>()

        init(alias: String) {
            self.alias = alias
            self.hostname = alias
        }

        mutating func block(_ message: @autoclosure () -> String) {
            canImport = false
            diagnostics.add(message())
        }

        mutating func apply(_ rule: Rule) {
            switch rule.keyword {
            case "hostname":
                let first = seenOptions.insert("hostname").inserted
                guard let value = rule.argument else { block(WorkbenchLocalization.string("第 \(rule.line) 行：无法解析 HostName。")); return }
                if first {
                    hostname = value
                }
            case "user":
                let first = seenOptions.insert("user").inserted
                guard let value = rule.argument else { block(WorkbenchLocalization.string("第 \(rule.line) 行：无法解析 User。")); return }
                if first {
                    user = value
                    if !isStaticUser(value) { block(WorkbenchLocalization.string("第 \(rule.line) 行：User 不是支持的静态用户名。")) }
                }
            case "port":
                let first = seenOptions.insert("port").inserted
                guard let value = rule.argument, value.utf8.allSatisfy(isDigit),
                      let number = UInt16(value), number > 0 else {
                    block(first ? WorkbenchLocalization.string("第 \(rule.line) 行：无法解析 Port；预览所示的 22 不是该设置的值。")
                                : WorkbenchLocalization.string("第 \(rule.line) 行：无法解析 Port。"))
                    return
                }
                if first { port = number }
            case "identityfile":
                guard let value = rule.argument else { block(WorkbenchLocalization.string("第 \(rule.line) 行：无法解析 IdentityFile。")); return }
                // OpenSSH deduplicates by byte spelling, not Unicode canonical equivalence.
                guard seenIdentities.insert(Data(value.utf8)).inserted else { return }
                identityFiles.append(value)
                if value.lowercased() == "none" {
                    block(WorkbenchLocalization.string("第 \(rule.line) 行：IdentityFile none 的禁用语义不迁移。"))
                } else if value.utf8.first == 0x7e || value.utf8.contains(0x25) || value.utf8.contains(0x24) {
                    block(WorkbenchLocalization.string("第 \(rule.line) 行：IdentityFile 包含路径展开；只显示原始路径，不进行展开。"))
                }
            case "proxyjump":
                let first = seenOptions.insert("route").inserted
                guard let value = rule.argument else { block(WorkbenchLocalization.string("第 \(rule.line) 行：无法解析 ProxyJump。")); return }
                if value.lowercased() == "none" { return }
                let aliases = value.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                guard aliases.allSatisfy(isAlias), !aliases.contains(where: { $0.lowercased() == "none" }) else {
                    block(WorkbenchLocalization.string("第 \(rule.line) 行：ProxyJump 仅支持具体 Host 别名，不支持用户、端口、URI 或动态值。"))
                    return
                }
                if first { jumpAliases = aliases }
            case "proxycommand":
                // OpenSSH leaves ProxyCommand available after ProxyJump none, unlike a real jump.
                // A first effective ProxyCommand none disables subsequent proxy settings.
                if rule.values != nil && (rule.argument == "none" || seenOptions.contains("proxycommand-none")) {
                    seenOptions.insert("route")
                    seenOptions.insert("proxycommand-none")
                } else if rule.values == nil || jumpAliases.isEmpty {
                    seenOptions.insert("route")
                    block(WorkbenchLocalization.string("第 \(rule.line) 行：ProxyCommand 不迁移，也不会执行。"))
                } else {
                    diagnostics.add(WorkbenchLocalization.string("第 \(rule.line) 行：ProxyCommand 已被较早的 ProxyJump 覆盖，不会执行。"))
                }
            default:
                block(WorkbenchLocalization.string("第 \(rule.line) 行：不迁移此 SSH 配置项：\(rule.keyword)。"))
            }
        }

        mutating func finish() {
            if !isStaticHostname(hostname) {
                block(WorkbenchLocalization.string("HostName（或默认使用的别名）不是支持的静态 DNS 名称或 IP 地址。"))
            }
            if identityFiles.count > 1 {
                block(WorkbenchLocalization.string("多个 IdentityFile 会依次尝试，无法安全迁移为单个私钥。"))
            } else if identityFiles.count == 1, canImport {
                diagnostics.add(WorkbenchLocalization.string("IdentityFile 路径仅供预览；导入后须手动选择私钥，应用不会读取此路径。"))
            }
        }
    }

    private static func routeProblem(for candidate: Candidate, byAlias: [String: Candidate],
                                     visited: Set<String> = [], remaining: Int = maxJumpHosts) -> String? {
        let jumps = candidate.jumpAliases
        guard !jumps.isEmpty else { return nil }
        guard jumps.count <= remaining else { return WorkbenchLocalization.string("ProxyJump 路线最多支持 3 个跳板。") }
        var seen = visited
        seen.insert(candidate.alias)
        for alias in jumps {
            guard seen.insert(alias).inserted else { return WorkbenchLocalization.string("ProxyJump 路线包含循环或重复别名：\(alias)。") }
            guard let jump = byAlias[alias] else { return WorkbenchLocalization.string("ProxyJump 别名没有可预览的 Host 定义：\(alias)。") }
            guard jump.canImport else { return WorkbenchLocalization.string("ProxyJump 引用不可迁移的 Host：\(alias)。") }
            if jumps.count == 1 {
                return routeProblem(for: jump, byAlias: byAlias, visited: visited.union([candidate.alias]), remaining: remaining - 1)
            }
            // OpenSSH overrides later jumps' configured routes with the preceding explicit chain.
            // Do not guess how a mix of explicit and separately configured routes should be saved.
            guard jump.jumpAliases.isEmpty else { return WorkbenchLocalization.string("显式 ProxyJump 链与 \(alias) 自身的跳板设置冲突。") }
        }
        return nil
    }

    private static func isLiteralInclude(_ path: String) -> Bool {
        guard path.utf8.first == 0x2f else { return false }
        return path.utf8.dropFirst().split(separator: 0x2f, omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8) && $0.allSatisfy(isAliasByte)
        }
    }

    private static func staticMatch(_ values: [String]?) -> Scope? {
        guard let values else { return nil }
        if values.count == 1 && values[0].lowercased() == "all" { return .all }
        guard values.count == 2, values[0].lowercased() == "originalhost" else { return nil }
        let patterns = values[1].split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard !patterns.isEmpty, patterns.allSatisfy(isHostPattern) else { return nil }
        return .originalHost(patterns.map(Pattern.init))
    }

    private static func unsupportedScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control: scalar != "\t" && scalar != "\r" && scalar != "\n"
        case .format, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }

    private static func directive(in bytes: [UInt8]) -> (keyword: String, start: Int)? {
        var index = 0
        while index < bytes.count, isSpace(bytes[index]) { index += 1 }
        guard index < bytes.count, bytes[index] != 0x23 else { return nil }
        let start = index
        while index < bytes.count, !isSpace(bytes[index]), bytes[index] != 0x3d { index += 1 }
        let key = bytes[start..<index]
        let keyword = (1...64).contains(key.count) && key.first.map(isLetter) == true
            && key.allSatisfy({ isLetter($0) || isDigit($0) }) ? String(decoding: key, as: UTF8.self).lowercased() : ""
        while index < bytes.count, isSpace(bytes[index]) { index += 1 }
        if index < bytes.count, bytes[index] == 0x3d { index += 1 }
        while index < bytes.count, isSpace(bytes[index]) { index += 1 }
        return (keyword, index)
    }

    /// A deliberately restricted lexer: no escaping, continuation or substitution.
    /// A # begins a comment only between tokens; within a token it's literal.
    private static func arguments(in bytes: [UInt8], from start: Int) -> [String]? {
        var values = [String]()
        var index = start
        while index < bytes.count, bytes[index] != 0x23 {
            var token = [UInt8]()
            var quote: UInt8?
            while index < bytes.count {
                let byte = bytes[index]
                if byte == 0x5c { return nil } // Backslash behavior varies with quoting; never guess.
                if let delimiter = quote {
                    if byte == delimiter { quote = nil }
                    else { token.append(byte) }
                } else if isSpace(byte) {
                    break
                } else if byte == 0x22 || byte == 0x27 {
                    quote = byte
                } else {
                    token.append(byte)
                }
                index += 1
            }
            guard quote == nil else { return nil }
            values.append(String(decoding: token, as: UTF8.self))
            while index < bytes.count, isSpace(bytes[index]) { index += 1 }
        }
        return values
    }

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 }
    private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
    private static func isLetter(_ byte: UInt8) -> Bool { (0x41...0x5a).contains(byte) || (0x61...0x7a).contains(byte) }
    private static func isAlphaNumeric(_ byte: UInt8) -> Bool { isLetter(byte) || isDigit(byte) }
    private static func isAliasByte(_ byte: UInt8) -> Bool { isAlphaNumeric(byte) || byte == 0x2d || byte == 0x2e || byte == 0x5f }

    private static func isAlias(_ value: String) -> Bool {
        let bytes = value.utf8
        guard let first = bytes.first, isAlphaNumeric(first) || first == 0x5f else { return false }
        return bytes.count <= 160 && bytes.allSatisfy(isAliasByte)
    }

    private static func isStaticUser(_ value: String) -> Bool {
        value.utf8.count <= 255 && value.utf8.allSatisfy { isAliasByte($0) || $0 == 0x2b }
    }

    private static func isStaticHostname(_ value: String) -> Bool {
        let bytes = value.utf8
        if bytes.contains(0x3a) {
            // Only bare IPv6 literals: no zone expansion, bracket stripping or name resolution.
            var address = in6_addr()
            return bytes.count <= 45 && inet_pton(AF_INET6, value, &address) == 1
        }
        guard bytes.count <= 253 else { return false }
        let labels = bytes.split(separator: 0x2e, omittingEmptySubsequences: false)
        if bytes.allSatisfy({ isDigit($0) || $0 == 0x2e }) {
            return labels.count == 4 && labels.allSatisfy {
                !$0.isEmpty && $0.count <= 3 && ($0.count == 1 || $0.first != 0x30)
                    && UInt8(String(decoding: $0, as: UTF8.self)) != nil
            }
        }
        // Empty labels (including the final dot) are not accepted: profile normalization would remove it.
        return labels.allSatisfy { label in
            (1...63).contains(label.count) && label.first.map(isAlphaNumeric) == true && label.last.map(isAlphaNumeric) == true
                && label.allSatisfy { isAlphaNumeric($0) || $0 == 0x2d }
        }
    }

    private static func isHostPattern(_ value: String) -> Bool {
        let body = value.utf8.first == 0x21 ? value.utf8.dropFirst() : value.utf8[...]
        return (1...160).contains(body.count) && body.allSatisfy { isAliasByte($0) || $0 == 0x2a || $0 == 0x3f }
    }

    private struct Pattern {
        let negated: Bool
        let bytes: [UInt8]

        init(_ value: String) {
            negated = value.utf8.first == 0x21
            bytes = Array(negated ? value.utf8.dropFirst() : value.utf8[...])
        }

        /// OpenSSH's * and ? are used only to locate rows that must be blocked, not to import settings.
        func matches(_ name: [UInt8]) -> Bool {
            var i = 0
            var j = 0
            var star: Int?
            var retry = 0
            while i < name.count {
                if j < bytes.count, bytes[j] == 0x3f || bytes[j] == name[i] {
                    i += 1
                    j += 1
                } else if j < bytes.count, bytes[j] == 0x2a {
                    star = j
                    j += 1
                    retry = i
                } else if let star {
                    retry += 1
                    i = retry
                    j = star + 1
                } else {
                    return false
                }
            }
            while j < bytes.count, bytes[j] == 0x2a { j += 1 }
            return j == bytes.count
        }
    }

    private static func matches(_ patterns: [Pattern], alias: String, budget: inout Int) -> Bool? {
        let name = Array(alias.utf8)
        var matched = false
        for pattern in patterns {
            let cost = (name.count + 1) * (pattern.bytes.count + 1)
            guard cost <= budget else { budget = -1; return nil }
            budget -= cost
            if pattern.matches(name) {
                if pattern.negated { return false }
                matched = true
            }
        }
        return matched
    }
}
