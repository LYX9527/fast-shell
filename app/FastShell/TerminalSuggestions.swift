import Foundation

/// Suggestions never send bytes. This state only uses this tab's explicitly submitted drafts.
struct TerminalSuggestionHistory {
    private struct Entry {
        let text: String
        var count = 1
    }

    static let capacity = 12
    private var newestFirst: [Entry] = []

    static func accepts(_ text: String) -> Bool {
        TerminalCommandText.accepts(text)
            && !text.unicodeScalars.contains { $0.properties.generalCategory == .format }
    }

    static func isAIRequest(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = text.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        return words.first == "/ai"
    }

    static func acceptsCommand(_ text: String) -> Bool {
        accepts(text) && !isAIRequest(text)
    }

    mutating func remember(_ text: String) {
        // Leading whitespace is an explicit one-command opt-out, like HIST_IGNORE_SPACE.
        guard Self.acceptsCommand(text), text.first?.isWhitespace != true else { return }
        var entry = Entry(text: text)
        if let index = newestFirst.firstIndex(where: { $0.text.utf8.elementsEqual(text.utf8) }) {
            entry = newestFirst.remove(at: index)
            entry.count = min(entry.count + 1, 999)
        }
        newestFirst.insert(entry, at: 0)
        if newestFirst.count > Self.capacity { newestFirst.removeLast() }
    }

    func bestCompletion(for prefix: String) -> String? {
        guard Self.acceptsCommand(prefix) else { return nil }
        return newestFirst.enumerated().filter {
            Self.extends($0.element.text, prefix: prefix)
        }.min { a, b in
            a.element.count == b.element.count ? a.offset < b.offset : a.element.count > b.element.count
        }?.element.text
    }

    static func extends(_ candidate: String, prefix: String) -> Bool {
        candidate.utf8.count > prefix.utf8.count && candidate.utf8.starts(with: prefix.utf8)
    }
}

/// The only terminal-derived data allowed in an explicit troubleshooting request.
/// This cannot be built from a transcript, raw exit code, or user-supplied string.
enum TerminalTroubleshootingCategory: Sendable, Equatable {
    case successfulExit
    case unknownFailure
    case verifiedError(TerminalErrorCategory)

    init(verifiedError: TerminalErrorCategory) { self = .verifiedError(verifiedError) }

    fileprivate var outboundCode: String {
        switch self {
        case .successfulExit: "terminal.successful_exit"
        case .unknownFailure: "terminal.unknown_failure"
        case .verifiedError(.commandNotFound): "bash.command_not_found"
        case .verifiedError(.directoryNotFound): "bash.cd_directory_not_found"
        case .verifiedError(.listingPathNotFound): "ls.path_not_found"
        }
    }
}

/// One category and a fixed response-language choice. No terminal text enters
/// either model message, including the instructions.
struct TerminalTroubleshootingRequest: Sendable {
    enum Language: Sendable { case english, simplifiedChinese }

    let category: TerminalTroubleshootingCategory
    let language: Language

    var payload: String { category.outboundCode }

    var instructions: String {
        let responseLanguage = switch language {
        case .english: "English"
        case .simplifiedChinese: "Simplified Chinese"
        }
        return """
            Give brief, plain-text terminal troubleshooting advice in \(responseLanguage). The input is one \
            predefined category for a single command. You have no command text, output, numeric exit code, \
            environment or history. Do not infer those details or claim a diagnosis. For terminal.successful_exit, \
            explain that success alone does not verify the intended outcome; do not invent a failure. For \
            terminal.unknown_failure, say that the cause cannot be determined. For a named error, explain its \
            general meaning. Suggest only non-mutating checks in prose. Do not provide executable commands \
            or scripts, instructions for exploitation or bypassing protections, or request terminal data or \
            credentials. Do not call tools or execute anything.
            """
    }

    /// Model text is untrusted. Keep the displayed reply bounded even when a
    /// single character contains many scalars, and discard invisible controls.
    static func boundedAdvice(_ reply: String) -> String? {
        var advice = ""
        var remaining = 6_000
        for scalar in reply.unicodeScalars {
            if scalar != "\n", scalar != "\t" {
                switch scalar.properties.generalCategory {
                case .control, .format, .privateUse: continue
                default: break
                }
            }
            let bytes = switch scalar.value {
            case 0...0x7f: 1
            case 0x80...0x7ff: 2
            case 0x800...0xffff: 3
            default: 4
            }
            guard bytes <= remaining else { break }
            advice.unicodeScalars.append(scalar)
            remaining -= bytes
        }
        let text = advice.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

/// A bounded, exact diagnostic from the current explicit command. Rendered text is
/// for correlation only; neither a draft nor an AI prompt is copied from scrollback.
struct TerminalErrorEvidence: Equatable {
    enum Kind: Equatable { case missingCommand, missingPath }
    let kind: Kind
    var renderedLines: [String]
    let replacement: String?
    let analysisCategory: TerminalErrorCategory?
}

/// The entire terminal-derived payload of AI error analysis. No original text.
enum TerminalErrorCategory: String, Sendable, Hashable {
    case commandNotFound = "bash.command_not_found"
    case directoryNotFound = "bash.cd_directory_not_found"
    case listingPathNotFound = "ls.path_not_found"
}

enum TerminalErrorAIRecipe: String, Sendable {
    case help, directory, listing

    var command: String {
        switch self {
        case .help: "builtin help"
        case .directory: "builtin pwd"
        case .listing: "command ls"
        }
    }

    func fits(_ category: TerminalErrorCategory?) -> Bool {
        switch (category, self) {
        case (.commandNotFound, .help), (.directoryNotFound, .directory), (.directoryNotFound, .listing),
             (.listingPathNotFound, .directory), (.listingPathNotFound, .listing): true
        default: false
        }
    }
}

struct TerminalErrorProbe {
    private static let typo = ["pww": "pwd", "pdw": "pwd", "dpw": "pwd", "pwdd": "pwd", "pwwd": "pwd",
                               "atp": "apt", "gti": "git", "grpe": "grep"]
    private enum UbuntuHelp { case suggestions, installation }
    private var ubuntu: (mode: UbuntuHelp, evidence: TerminalErrorEvidence, entries: Int)?
    var completedMultiline: TerminalErrorEvidence? {
        guard let ubuntu, ubuntu.entries > 0 else { return nil }
        return ubuntu.evidence
    }
    private static let bashPasteOff = Array("\u{1b}[?2004l\r".utf8)
    private let command: String
    private let knownDirectories: [String]
    private var line: [UInt8] = []
    private var remaining = 4096
    private var overflow = false

    var isExhausted: Bool { remaining == 0 }

    init(command: String, knownDirectories: [String]) {
        self.command = command
        self.knownDirectories = knownDirectories
    }

    static func simpleName(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 64 && text.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [43, 45, 46, 95].contains($0)
        }
    }

    static func literalPath(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 200 && !text.hasPrefix("-") && text.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 47, 95, 126].contains($0)
        }
    }

    static func knownDirectory(from command: String) -> String? {
        guard command.hasPrefix("cd /") else { return nil }
        let path = String(command.dropFirst(3))
        guard literalPath(path), path != "/", !path.hasSuffix("/"), !path.contains("//"), !path.contains("~"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        return path
    }

    mutating func observe(_ bytes: [UInt8]) -> TerminalErrorEvidence? {
        for byte in bytes.prefix(remaining) {
            remaining -= 1
            if byte == 10 {
                defer { line.removeAll(keepingCapacity: true); overflow = false }
                guard !overflow else { ubuntu = nil; continue }
                if line.last == 13 { line.removeLast() }
                // Bash 5 puts this exact bracketed-paste-off frame before its error.
                let body = line.starts(with: Self.bashPasteOff) ? line.dropFirst(Self.bashPasteOff.count) : line[...]
                guard body.allSatisfy({ (32...126).contains($0) }) else { ubuntu = nil; continue }
                let text = String(decoding: body, as: UTF8.self)
                if collectUbuntuLine(text) { continue }
                if let evidence = match(text) {
                    let mode: UbuntuHelp? = if text.hasSuffix(", did you mean:") { .suggestions }
                        else if text.hasSuffix(", but can be installed with:") { .installation }
                        else { nil }
                    if let mode { ubuntu = (mode, evidence, 0) }
                    else { return evidence }
                }
            } else if !overflow && line.count < 320 {
                line.append(byte)
            } else { overflow = true }
        }
        return nil
    }

    /// Ubuntu's helper may render suggestions between the header and the next Bash
    /// prompt. Keep the original bounded rows for display proof only.
    private mutating func collectUbuntuLine(_ text: String) -> Bool {
        guard var pending = ubuntu else { return false }
        let entry: Bool
        let footer: Bool
        switch pending.mode {
        case .suggestions:
            let parts = text.split(separator: "'", maxSplits: 2)
            entry = parts.count == 3 && parts[0] == "  command " && Self.simpleName(String(parts[1]))
                && (parts[2].hasPrefix(" from deb ") || parts[2].hasPrefix(" from snap "))
            footer = ["Try: apt install <deb name>", "Try: sudo apt install <deb name>",
                      "See 'snap info <snapname>' for additional versions."].contains(text)
        case .installation:
            let parts = text.split(separator: " ")
            entry = parts.count >= 3 && parts.last.map { Self.simpleName(String($0)) } == true
                && (parts.dropLast().elementsEqual(["sudo", "apt", "install"])
                    || parts.dropLast().elementsEqual(["apt", "install"])
                    || parts.dropLast().elementsEqual(["sudo", "snap", "install"])
                    || parts.dropLast().elementsEqual(["snap", "install"]))
            footer = text == "See 'snap info <snapname>' for additional versions."
        }
        guard pending.evidence.renderedLines.count < 10,
              entry || text.isEmpty || (pending.entries > 0 && footer) else { ubuntu = nil; return false }
        pending.evidence.renderedLines.append(text)
        if entry { pending.entries += 1 }
        ubuntu = pending
        return true
    }

    private static func isMissingCommand(_ text: String, head: String) -> Bool {
        if text == "bash: \(head): command not found" || text == "-bash: \(head): command not found" { return true }
        let prefix = "Command '\(head)' not found"
        guard text.hasPrefix(prefix) else { return false }
        let suffix = text.dropFirst(prefix.count)
        if ["", ".", ", did you mean:", ", but can be installed with:", ", but there is 1 similar one."].contains(suffix) { return true }
        let countPrefix = ", but there are ", countSuffix = " similar ones."
        guard suffix.hasPrefix(countPrefix), suffix.hasSuffix(countSuffix), suffix.count > countPrefix.count + countSuffix.count else { return false }
        let count = suffix.dropFirst(countPrefix.count).dropLast(countSuffix.count)
        return count.utf8.count <= 6 && count.utf8.allSatisfy { (48...57).contains($0) }
    }

    private func match(_ text: String) -> TerminalErrorEvidence? {
        let words = command.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        if let head = words.first, Self.simpleName(head), Self.isMissingCommand(text, head: head) {
            if words.count == 1 {
                let replacement = Self.typo[head]
                return .init(kind: .missingCommand, renderedLines: [text], replacement: replacement,
                             analysisCategory: replacement == nil ? .commandNotFound : nil)
            }
            // Only the specific apt installation typo gets its literal package names
            // preserved. No flags, shell syntax, paths, or arbitrary argument forms.
            if head == "atp", (3...6).contains(words.count), words[1] == "install",
               words.dropFirst(2).allSatisfy({ word in
                   word.utf8.first.map { (97...122).contains($0) || (48...57).contains($0) } == true && Self.simpleName(word)
               }) {
                return .init(kind: .missingCommand, renderedLines: [text],
                             replacement: "apt " + words.dropFirst().joined(separator: " "), analysisCategory: nil)
            }
            return nil
        }
        let path: String
        let prefixes: [String]
        let tool: String
        if command.hasPrefix("cd ") {
            path = String(command.dropFirst(3)); tool = "cd"
            prefixes = ["bash: cd: \(path): ", "-bash: cd: \(path): "]
        } else if command.hasPrefix("ls ") {
            path = String(command.dropFirst(3)); tool = "ls"
            prefixes = ["ls: \(path): ", "ls: cannot access '\(path)': ", "ls: cannot access \(path): "]
        } else if command.contains("/") {
            path = command; tool = "Bash"
            prefixes = ["bash: \(path): ", "-bash: \(path): "]
        } else { return nil }
        guard Self.literalPath(path), prefixes.contains(where: { text == $0 + "No such file or directory" }) else { return nil }
        let replacement: String?
        if tool == "cd", let missing = Self.knownDirectory(from: command) {
            let candidates = knownDirectories.filter { Self.directoryMatches($0, missing) }
            replacement = candidates.count == 1 ? candidates.first.map { "cd " + $0 } : nil
        } else { replacement = nil }
        let category: TerminalErrorCategory? = switch tool {
        case "cd": .directoryNotFound
        case "ls": .listingPathNotFound
        default: nil
        }
        return .init(kind: .missingPath, renderedLines: [text], replacement: replacement,
                     analysisCategory: replacement == nil ? category : nil)
    }

    private static func directoryMatches(_ known: String, _ missing: String) -> Bool {
        let a = known.split(separator: "/"), b = missing.split(separator: "/")
        guard a.dropLast().elementsEqual(b.dropLast()), let a = a.last, let b = b.last, a != b else { return false }
        var x = Array(a.utf8), y = Array(b.utf8)
        if x.count < y.count { swap(&x, &y) }
        guard x.count - y.count <= 1 else { return false }
        if x.count > y.count {
            let offset = y.indices.first { x[$0] != y[$0] } ?? y.count
            x.remove(at: offset)
            return x == y
        }
        let differences = x.indices.filter { x[$0] != y[$0] }
        if differences.count == 1 { return true }
        guard differences.count == 2, let i = differences.first, let j = differences.last, j == i + 1 else { return false }
        return x[i] == y[j] && x[j] == y[i]
    }
}
