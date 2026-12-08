import Foundation

/// A display-only lexer. Ranges are UTF-16 offsets, as required by AppKit's text system.
enum SFTPTextSyntax: Sendable {
    case plain, yaml, json, jsonc, toml, settings, shell, docker, markup, markdown, sql, script, code, graphQL

    init(filename: String, sample: String = "") {
        var name = filename.lowercased()
        let backups: Set<String> = ["bak", "backup", "old", "orig", "save", "dist", "disabled", "example", "sample"]
        while !name.isEmpty {
            if name.hasSuffix("~") { name.removeLast(); continue }
            if backups.contains((name as NSString).pathExtension) {
                name = (name as NSString).deletingPathExtension
                continue
            }
            break
        }
        switch name {
        case "dockerfile", "containerfile": self = .docker; return
        case ".bashrc", ".bash_profile", ".zshrc", ".profile": self = .shell; return
        case ".env", ".editorconfig", ".gitconfig", ".npmrc", "ssh_config", "sshd_config": self = .settings; return
        default: break
        }
        if name.hasPrefix("dockerfile.") || name.hasPrefix("containerfile.") { self = .docker; return }
        if name.hasPrefix(".env.") { self = .settings; return }
        switch (name as NSString).pathExtension {
        case "yaml", "yml": self = .yaml
        case "json": self = .json
        case "jsonc": self = .jsonc
        case "graphql", "gql": self = .graphQL
        case "toml": self = .toml
        case "ini", "conf", "config", "cfg", "cnf", "properties", "env", "service", "socket", "timer": self = .settings
        case "sh", "bash", "zsh", "fish", "ps1": self = .shell
        case "xml", "plist", "html", "htm": self = .markup
        case "md", "markdown": self = .markdown
        case "sql": self = .sql
        case "py", "rb", "pl": self = .script
        case "swift", "js", "ts", "go", "rs", "java", "c", "h", "cpp", "hpp", "cs", "php", "css": self = .code
        default:
            let start = sample.prefix(4096).drop(while: \.isWhitespace)
            let header = start.prefix(128).lowercased()
            if header.hasPrefix("#!"), let shell = header.split(separator: "\n").first,
               shell.range(of: #"(?:[/\s])(?:ba|da|z|k|fi)?sh(?:\s|$)"#, options: .regularExpression) != nil { self = .shell }
            else if header.hasPrefix("<?xml") || header.hasPrefix("<!doctype html") || header.hasPrefix("<html") { self = .markup }
            else if start.first == "{" && start.dropFirst().drop(while: \.isWhitespace).first == "\"" { self = .json }
            else if header.hasPrefix("%yaml") { self = .yaml }
            else { self = .plain }
        }
    }

    var label: LocalizedStringResource {
        switch self {
        case .plain: "纯文本"
        case .yaml: "YAML"
        case .json: "JSON"
        case .jsonc: "JSONC"
        case .toml: "TOML"
        case .settings: "配置"
        case .shell: "Shell"
        case .docker: "Dockerfile"
        case .markup: "XML / HTML"
        case .markdown: "Markdown"
        case .sql: "SQL"
        case .graphQL: "GraphQL"
        case .script, .code: "代码"
        }
    }

    enum ColorRole: Sendable, Equatable { case key, keyword, string, number, comment, section }
    struct Token: Sendable, Equatable {
        let role: ColorRole
        let range: NSRange
    }

    private struct Grammar: Sendable {
        let expression: NSRegularExpression
        let roles: [ColorRole]

        init(_ rules: [(ColorRole, String)]) {
            roles = rules.map(\.0)
            // Each alternative has exactly one capture around the painted text;
            // internal grouping uses (?:), and any prefix is outside that capture.
            let pattern = rules.map { "(?:\($0.1))" }.joined(separator: "|")
            expression = try! NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
            precondition(expression.numberOfCaptureGroups == rules.count)
        }
    }

    private static let doubleQuoted = #""(?:\\[^\r\n]|[^"\\\r\n])*""#
    private static let escapedSingle = #"'(?:\\[^\r\n]|[^'\\\r\n])*'"#
    private static let doubledSingle = #"'(?:''|[^'\r\n])*'"#
    private static let strings = "(\(doubleQuoted)|\(escapedSingle))"
    private static let hashComment = #"(?<!\S)(#[^\r\n]*)"#
    private static let slashComment = #"(//[^\r\n]*|/\*(?s:.*?)(?:\*/|\z))"#
    private static let number = #"(?<![\w.$/+-])([+-]?(?:0[xX][\da-fA-F]+|\d+(?:\.\d+)?(?:[eE][+-]?\d+)?))(?![\w.$/+-])"#
    private static let boolean = #"(?i:\b(true|false|null)\b)"#
    private static let section = #"^[ \t]*(\[{1,2}[^\r\n\]]+\]{1,2})(?=[ \t]*(?:[;#]|$))"#
    private static let assignment = #"^[ \t]*(?:export[ \t]+)?([\p{L}\p{N}_.-]+)(?=[ \t]*[=:])"#
    private static let configDirective = #"^[ \t]*([A-Za-z_]\w*)(?=[ \t]+[^=:\s])"#
    private static let variable = #"(\$\{[^}\r\n]+\}|\$[a-zA-Z_]\w*|\$[0-9?@#*!])"#
    private static let codeKeyword = #"\b(class|struct|enum|protocol|interface|extension|type|trait|impl|function|func|fn|def|let|var|const|static|mut|public|private|protected|final|async|await|import|export|from|package|use|include|if|else|elif|switch|case|match|for|while|do|in|return|break|continue|throw|throws|try|catch|except|with|yield|new|nil|None|True|False|true|false|null)\b"#

    private static let yamlGrammar = Grammar([
        (.comment, hashComment),
        (.key, #"(?:^[ \t]*(?:-[ \t]+)?|(?<=[{,])[ \t]*)("# + doubleQuoted + "|" + doubledSingle
            + #"|[\p{L}\p{N}_.$@/-][^:{}\[\],#\r\n]*?)(?=[ \t]*:(?:[ \t]|$|[{}\[\],]))"#),
        (.string, "(\(doubleQuoted)|\(doubledSingle))"),
        (.section, #"^[ \t]*(---|\.\.\.)(?=[ \t]*(?:#|$))"#),
        (.keyword, #"(?<![\w])([&*!][\w.-]+)"#), (.keyword, boolean), (.number, number),
    ])
    private static let jsonRules: [(ColorRole, String)] = [
        (.key, "(\(doubleQuoted))(?=[ \\t\\r\\n]*:)"), (.string, "(\(doubleQuoted))"),
        (.keyword, #"\b(true|false|null)\b"#), (.number, number),
    ]
    private static let jsonGrammar = Grammar(jsonRules)
    private static let jsoncGrammar = Grammar([(.comment, slashComment)] + jsonRules)
    private static let settingsRules: [(ColorRole, String)] = [(.section, section), (.key, assignment)]
    private static let values: [(ColorRole, String)] = [(.string, strings), (.keyword, boolean), (.number, number)]
    private static let settingsGrammar = Grammar([(.comment, #"(?<!\S)([;#][^\r\n]*)"#)] + settingsRules
        + [(.key, configDirective), (.keyword, variable)] + values)
    private static let tomlGrammar = Grammar([(.comment, hashComment)] + settingsRules + [
        (.key, "(\(doubleQuoted)|\(doubledSingle))(?=[ \\t]*=)"),
        (.string, #"("""(?s:.*?)(?:"""|\z)|'''(?s:.*?)(?:'''|\z))"#),
    ] + values)
    private static let shellGrammar = Grammar([
        (.comment, hashComment), (.string, strings), (.keyword, variable),
        (.keyword, #"\b(if|then|elif|else|fi|for|in|while|until|do|done|case|esac|function|return|exit|local|export|unset|set|source|trap|echo|printf|read|test)\b"#),
        (.key, assignment), (.number, number),
    ])
    private static let dockerGrammar = Grammar([
        (.comment, #"^[ \t]*(#[^\r\n]*)"#),
        (.keyword, #"^[ \t]*(?i:(FROM|RUN|CMD|LABEL|EXPOSE|ENV|ADD|COPY|ENTRYPOINT|VOLUME|USER|WORKDIR|ARG|ONBUILD|STOPSIGNAL|HEALTHCHECK|SHELL))\b"#),
        (.string, strings), (.keyword, variable), (.number, number),
    ])
    private static let markupGrammar = Grammar([
        (.comment, #"(<!--(?s:.*?)(?:-->|\z))"#),
        (.section, #"(!DOCTYPE\b[^>]*|<!\[CDATA\[(?s:.*?)(?:\]\]>|\z))"#),
        (.key, #"</?\??([A-Za-z_:][\w:.-]*)"#), (.key, #"\b([A-Za-z_:][\w:.-]*)(?=[ \t]*=)"#),
        (.string, strings), (.keyword, #"(&[\w#]+;)"#),
    ])
    private static let markdownGrammar = Grammar([
        (.section, #"^[ \t]*([#]{1,6}[ \t]+[^\r\n]*|(?:`{3,}|~{3,})[^\r\n]*)"#),
        (.string, #"(`[^`\r\n]+`|\[[^\]\r\n]*\]\([^)\r\n]*\))"#),
    ])
    private static let sqlGrammar = Grammar([
        (.comment, #"(--[^\r\n]*|/\*(?s:.*?)(?:\*/|\z))"#), (.string, "(\(doubledSingle)|\(doubleQuoted))"),
        (.keyword, #"\b(?i:(select|from|where|as|join|left|right|inner|outer|on|union|distinct|group|having|order|by|asc|desc|limit|offset|insert|into|values|update|set|delete|create|alter|drop|table|view|index|with|and|or|not|in|is|like|between|case|when|then|else|end|true|false|null))\b"#),
        (.number, number),
    ])
    private static let graphQLGrammar = Grammar([
        (.comment, #"(#[^\r\n]*)"#), (.string, #"("""(?s:.*?)(?:"""|\z))"#),
        (.string, "(\(doubleQuoted))"), (.keyword, #"\b(query|mutation|subscription|fragment|on|true|false|null)\b"#),
        (.key, #"([$@][A-Za-z_]\w*)"#), (.number, number),
    ])
    private static let codeGrammar = Grammar([(.comment, slashComment), (.string, strings), (.keyword, codeKeyword), (.number, number)])
    private static let scriptGrammar = Grammar([(.comment, hashComment), (.string, strings), (.keyword, codeKeyword), (.number, number)])

    func tokens(in source: String) -> [Token] {
        let grammar: Grammar
        switch self {
        case .plain: return []
        case .yaml: grammar = Self.yamlGrammar
        case .json: grammar = Self.jsonGrammar
        case .jsonc: grammar = Self.jsoncGrammar
        case .toml: grammar = Self.tomlGrammar
        case .settings: grammar = Self.settingsGrammar
        case .shell: grammar = Self.shellGrammar
        case .docker: grammar = Self.dockerGrammar
        case .markup: grammar = Self.markupGrammar
        case .markdown: grammar = Self.markdownGrammar
        case .sql: grammar = Self.sqlGrammar
        case .script: grammar = Self.scriptGrammar
        case .code: grammar = Self.codeGrammar
        case .graphQL: grammar = Self.graphQLGrammar
        }
        guard source.utf8.count <= 2 * 1024 * 1024 else { return [] }
        var tokens: [Token] = []
        grammar.expression.enumerateMatches(in: source, options: [.reportProgress], range: NSRange(location: 0, length: source.utf16.count)) { match, _, stop in
            if Task.isCancelled { stop.pointee = true; return }
            guard let match else { return }
            for (index, role) in grammar.roles.enumerated() {
                let range = match.range(at: index + 1)
                if range.location != NSNotFound {
                    tokens.append(Token(role: role, range: range))
                    break
                }
            }
        }
        return tokens
    }
}

struct SFTPTextLines: Sendable {
    let starts: [Int]
    let length: Int

    init(_ source: String) {
        let text = source as NSString
        length = text.length
        var offsets = [0]
        var offset = 0
        while offset < length {
            guard !Task.isCancelled else { break }
            var end = 0, contentEnd = 0
            text.getLineStart(nil, end: &end, contentsEnd: &contentEnd, for: NSRange(location: offset, length: 0))
            if end > contentEnd { offsets.append(end) } // A final newline owns a blank line.
            offset = end
        }
        starts = offsets
    }

    /// Formatted JSON uses LF as its structural line delimiter, even if strings contain U+2028 or U+2029.
    init(lfSeparated source: String) {
        var offsets = [0]
        var length = 0
        for unit in source.utf16 {
            if Task.isCancelled { break }
            length += 1
            if unit == 10 { offsets.append(length) }
        }
        starts = offsets
        self.length = length
    }

    func index(at utf16Offset: Int) -> Int {
        var lo = 0, hi = starts.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if starts[mid] <= utf16Offset { lo = mid + 1 } else { hi = mid }
        }
        return max(0, lo - 1)
    }
}
