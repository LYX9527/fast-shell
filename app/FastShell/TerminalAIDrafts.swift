import Foundation

/// The only automatically collected terminal context allowed in a draft request.
struct TerminalAIPlatform: Equatable, Sendable {
    private enum OS: String, Sendable {
        case macOS, ubuntu = "Ubuntu", debian = "Debian", linux = "Linux"
    }

    private enum Architecture: String, Sendable {
        case arm64, x86_64, armv7l, i686, riscv64, ppc64le, s390x
    }

    private enum HomebrewBinary: String, Sendable {
        case appleSilicon = "/opt/homebrew/bin/brew"
        case intel = "/usr/local/bin/brew"
    }

    private let os: OS?
    private let version: String?
    private let architecture: Architecture?
    private let homebrew: HomebrewBinary?
    private let checkedHomebrew: Bool

    static let unknown = Self(os: nil, version: nil, architecture: nil, homebrew: nil, checkedHomebrew: false)

    static var localMac: Self {
        #if os(macOS)
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let release = "\(version.majorVersion).\(version.minorVersion)"
            + (version.patchVersion == 0 ? "" : ".\(version.patchVersion)")
        #if arch(arm64)
        let architecture: Architecture? = .arm64
        let paths: [HomebrewBinary] = [.appleSilicon, .intel]
        #elseif arch(x86_64)
        let architecture: Architecture? = .x86_64
        let paths: [HomebrewBinary] = [.intel, .appleSilicon]
        #else
        let architecture: Architecture? = nil
        let paths: [HomebrewBinary] = [.appleSilicon, .intel]
        #endif
        let files = FileManager.default
        let homebrew = paths.first { binary in
            var isDirectory: ObjCBool = false
            return files.fileExists(atPath: binary.rawValue, isDirectory: &isDirectory)
                && !isDirectory.boolValue && files.isExecutableFile(atPath: binary.rawValue)
        }
        return Self(os: .macOS, version: release, architecture: architecture, homebrew: homebrew, checkedHomebrew: true)
        #else
        return .unknown
        #endif
    }

    static func remote(_ facts: ServerFacts?) -> Self {
        let release = facts?.os.flatMap(remoteRelease)
        let architecture: Architecture? = switch facts?.architecture {
        case "aarch64", "arm64": .arm64
        case "amd64", "x86_64": .x86_64
        case "i386", "i686": .i686
        case let value?: Architecture(rawValue: value)
        case nil: nil
        }
        return Self(os: release?.0, version: release?.1, architecture: architecture, homebrew: nil, checkedHomebrew: false)
    }

    private static func remoteRelease(_ name: String) -> (OS, String?)? {
        // ServerFacts contains a human-readable OS label, not an authoritative distro ID.
        // Recognize narrowly shaped labels and retain only a fixed name and a numeric version.
        let prefixes: [(String, OS)] = [
            ("Debian GNU/Linux", .debian), ("Debian", .debian), ("Ubuntu", .ubuntu),
            ("macOS", .macOS), ("Mac OS X", .macOS), ("Linux", .linux),
        ]
        for (prefix, os) in prefixes {
            if name == prefix { return (os, nil) }
            guard os != .linux, name.hasPrefix(prefix + " ") else { continue }
            let parts = name.dropFirst(prefix.count + 1).split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            guard let version = parts.first, version.wholeMatch(of: /[0-9]{1,3}(?:\.[0-9]{1,3}){0,2}/) != nil else { continue }
            let suffix = parts.count == 2 ? parts[1] : ""
            let knownShape = switch os {
            case .debian: suffix.isEmpty || suffix.wholeMatch(of: /\([a-z]{1,24}\)/) != nil
            case .ubuntu: suffix.isEmpty || suffix.wholeMatch(of: /(?:LTS(?: \([A-Za-z]{1,16} [A-Za-z]{1,16}\))?|\([A-Za-z]{1,16} [A-Za-z]{1,16}\))/) != nil
            case .macOS, .linux: suffix.isEmpty
            }
            if knownShape { return (os, String(version)) }
        }
        return nil
    }

    var displaySummary: String {
        var parts = [os.map { $0.rawValue + (version.map { " \($0)" } ?? "") } ?? WorkbenchLocalization.string("未知系统")]
        if let architecture { parts.append(architecture.rawValue) }
        if checkedHomebrew {
            parts.append(WorkbenchLocalization.string(homebrew == nil ? "未检测到 Homebrew" : "检测到 Homebrew"))
        }
        return parts.joined(separator: " · ")
    }

    fileprivate var modelContext: String {
        var facts = ["os: \(os?.rawValue ?? "unknown")"]
        if let version { facts.append("version: \(version)") }
        if let architecture { facts.append("architecture: \(architecture.rawValue)") }
        if checkedHomebrew { facts.append(homebrew == nil ? "homebrew: not detected" : "homebrew: detected") }
        return facts.joined(separator: ", ")
    }

    fileprivate var caddyDrafts: [String] {
        switch os {
        case .ubuntu, .debian: ["caddy version", "apt-cache policy caddy", "sudo apt install caddy"]
        case .macOS:
            if let homebrew {
                ["caddy version", "\(homebrew.rawValue) info --formula caddy", "\(homebrew.rawValue) install caddy"]
            } else {
                ["caddy version"]
            }
        case .linux: ["caddy version"]
        case nil: []
        }
    }
}

/// Fixed, locally generated Caddy drafts. No model response or user-supplied argument can select these commands.
enum TerminalAICaddyInstall {
    static let documentationURL = URL(string: "https://caddyserver.com/docs/install")!

    /// `nil` means this is not an explicit Caddy install request; an empty array means show docs only.
    static func drafts(for text: String, platform: TerminalAIPlatform = .unknown) -> [String]? {
        guard AIReviewedText.accepts(text) else { return nil }
        let request = text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        // Match the whole request, not keyword co-occurrence: negations, quotations, additional
        // tasks, package names like caddy-security, and requests for other targets must not match.
        let english = /(?:(?:can|could|would) you (?:please )?(?:help me )?|please |help me |i (?:want|need) to |how (?:do|can) i |how to )?install (?:caddy|(?:the )?latest (?:version of )?caddy|caddy latest version)(?: for me)?(?:,? please)?[.!?]?/
        let chinese = /(?:(?:请|請|麻烦|麻煩) ?)?(?:(?:帮我|幫我|帮忙|幫忙|给我|給我) ?)?(?:安装|安裝)(?:一下)? ?(?:最新(?:版本|版)?的? ?)?caddy(?: ?最新(?:版本|版)?)?(?: ?(?:吗|嗎))?[。！？.!?]?/
        guard request.wholeMatch(of: english) != nil || request.wholeMatch(of: chinese) != nil else { return nil }
        return platform.caddyDrafts
    }
}

/// An immutable snapshot of the reviewed user-authored field, selected platform, and model destination.
struct TerminalAIDraftRequest: Sendable {
    let profile: AIServiceProfile
    let revision: UUID
    let text: String
    let platform: TerminalAIPlatform

    init(profile: AIServiceProfile, revision: UUID, text: String, platform: TerminalAIPlatform = .unknown) {
        self.profile = profile
        self.revision = revision
        self.text = text
        self.platform = platform
    }

    static func accepts(_ text: String) -> Bool { AIReviewedText.accepts(text) }
}

/// The model chooses a predefined recipe, never a shell program or raw arguments.
/// No recipe can write a file, invoke a network client, or combine shell commands.
private enum TerminalAIRecipe: String, CaseIterable, Decodable {
    case list, details, directory, disk, size, type, head, tail, gitStatus, gitSummary, gitRecent

    var pathUsage: String {
        switch self {
        case .list, .details, .size: "optional relative directory path"
        case .type, .head, .tail: "required relative file path"
        default: "no path"
        }
    }

    func command(path: String?) -> String? {
        let target = path.flatMap(Self.literalPath)
        if path != nil && target == nil { return nil }
        switch self {
        case .list: return withOptionalPath("ls", target)
        case .details: return withOptionalPath("ls -l", target)
        case .size: return "du -sh " + (target ?? ".")
        case .type: return target.map { "file " + $0 }
        case .head: return target.map { "head -n 20 " + $0 }
        case .tail: return target.map { "tail -n 20 " + $0 }
        case .directory: return path == nil ? "pwd" : nil
        case .disk: return path == nil ? "df -h ." : nil
        case .gitStatus: return path == nil ? "git --no-optional-locks --no-pager -c core.fsmonitor=false status --short" : nil
        case .gitSummary: return path == nil ? "git --no-optional-locks --no-pager -c core.fsmonitor=false diff --stat --no-ext-diff --no-textconv" : nil
        case .gitRecent: return path == nil ? "git --no-pager log --no-show-signature -5 --oneline" : nil
        }
    }

    private func withOptionalPath(_ command: String, _ path: String?) -> String {
        path.map { command + " " + $0 } ?? command
    }

    private static func literalPath(_ path: String) -> String? {
        if path == "." { return "." }
        let relative = path.hasPrefix("./") ? String(path.dropFirst(2)) : path
        guard !relative.isEmpty, relative.utf8.count <= 256,
              relative.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ component in
                  !component.isEmpty && !component.hasPrefix(".") && !component.trimmingCharacters(in: .whitespaces).isEmpty
              }), relative.unicodeScalars.allSatisfy({ scalar in
                  " ._-/".unicodeScalars.contains(scalar)
                      || CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar)
              }) else { return nil }
        // Single-quoted, with a ./ prefix so a permitted leading hyphen is not a flag.
        return "'./" + relative + "'"
    }
}

struct TerminalAIDraftClient: Sendable {
    let service: AIServiceClient
    let provider: AIProvider
    let model: String

    static let instructions = """
        Choose up to four predefined shell recipes ONLY for a benign, read-only terminal request. \
        Return one JSON object with a candidates array of {"operation":"recipeName","path":"relative path"}; omit path when unused. \
        Use only paths the user explicitly mentioned. Use no shell syntax, text, markup, tool calls, or code blocks. \
        If no recipe fits, the request is ambiguous or asks for secrets, installs, network actions, or writes, return {"candidates":[]}.
        Use the selected platform facts only as context. Never infer missing facts from the user message.
        Allowed recipes: \(TerminalAIRecipe.allCases.map { "\($0.rawValue) (\($0.pathUsage))" }.joined(separator: ", ")).
        """

    func generate(for text: String, platform: TerminalAIPlatform = .unknown) async throws -> [String] {
        guard TerminalAIDraftRequest.accepts(text) else { throw AIServiceError.invalidProfile }
        try Task.checkCancellation()
        if let drafts = TerminalAICaddyInstall.drafts(for: text, platform: platform) { return drafts }
        guard !model.isEmpty else { throw AIServiceError.invalidProfile }
        // These facts are normalized before entering the system message. The user message
        // contains only the reviewed text, which cannot contribute to platform detection.
        let instructions = Self.instructions + "\nSelected platform facts: " + platform.modelContext
        let reply = try await AITextDraftClient(service: service, provider: provider, model: model)
            .generate(instructions: instructions, reviewedText: text)
        return try decodeCommands(reply, reviewedText: text)
    }

    private static func mentions(_ path: String, in text: String) -> Bool {
        if path == "." { return true }
        guard !path.isEmpty else { return false }
        let pathBytes = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/-")
        func belongsToPath(_ character: Character) -> Bool {
            character.unicodeScalars.allSatisfy { pathBytes.contains($0) }
        }
        // Also recognize a ./ prefix, but not a suffix of an absolute or longer path.
        for literal in path.hasPrefix("./") ? [path, String(path.dropFirst(2))] : [path, "./" + path] where !literal.isEmpty {
            var cursor = text.startIndex
            while let match = text.range(of: literal, options: .literal, range: cursor..<text.endIndex) {
                let left = match.lowerBound == text.startIndex || !belongsToPath(text[text.index(before: match.lowerBound)])
                let right: Bool
                if match.upperBound == text.endIndex { right = true }
                else if text[match.upperBound] == "." {
                    let next = text.index(after: match.upperBound)
                    right = next == text.endIndex || text[next].isWhitespace
                } else { right = !belongsToPath(text[match.upperBound]) }
                if left && right { return true }
                cursor = match.upperBound
            }
        }
        return false
    }

    private struct RecipeReply: Decodable {
        struct Selection: Decodable { let operation: String; let path: String? }
        let candidates: [Selection]
    }

    private func decodeCommands(_ content: String, reviewedText: String) throws -> [String] {
        do {
            let reply = try JSONDecoder().decode(RecipeReply.self, from: Data(content.utf8))
            guard reply.candidates.count <= 6 else { throw AIServiceError.malformed }
            var commands: [String] = []
            for candidate in reply.candidates {
                if let recipe = TerminalAIRecipe(rawValue: candidate.operation),
                   candidate.path.map({ Self.mentions($0, in: reviewedText) }) ?? true,
                   let command = recipe.command(path: candidate.path), !commands.contains(command) {
                    commands.append(command)
                    if commands.count == 4 { break }
                }
            }
            return commands
        } catch { throw AIServiceError.malformed }
    }
}

struct TerminalErrorAIApproval: Sendable {
    let id = UUID()
    let target: AIGenerationTarget
}

extension TerminalErrorAIRecipe {
    static let instructions = """
        The input is one Bash troubleshooting category, never a command or its arguments. \
        Reply with exactly one word. For bash.command_not_found, choose help (list Bash builtins) or none. \
        For bash.cd_directory_not_found or ls.path_not_found, choose directory (show current directory), \
        listing (list current directory), or none. Do not return commands, arguments, explanations, or markup.
        """

    static func parse(_ reply: String, for category: TerminalErrorCategory) throws -> Self? {
        let token = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if token == "none" { return nil }
        guard let recipe = Self(rawValue: token), recipe.fits(category) else { throw AIServiceError.malformed }
        return recipe
    }
}

enum TerminalErrorAILimit: Error { case rateLimited }

extension AIServiceStore {
    func generateTerminalDrafts(_ request: TerminalAIDraftRequest) async throws -> [String] {
        guard permits(request) else { throw CancellationError() }
        try Task.checkCancellation()
        if let drafts = TerminalAICaddyInstall.drafts(for: request.text, platform: request.platform) { return drafts }
        let client = try await client(for: request.profile.id)
        try Task.checkCancellation()
        guard permits(request) else { throw CancellationError() }
        let drafts = try await TerminalAIDraftClient(service: client, provider: request.profile.provider,
                                                      model: request.profile.model).generate(for: request.text, platform: request.platform)
        guard permits(request) else { throw CancellationError() }
        return drafts
    }

    func permits(_ request: TerminalAIDraftRequest) -> Bool {
        enabled && !unreadable && configurationRevision == request.revision
            && preferredID == request.profile.id && profile(request.profile.id) == request.profile
    }
}
