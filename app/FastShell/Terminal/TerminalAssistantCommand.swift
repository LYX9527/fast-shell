import CryptoKit
import Foundation

/// A single executable and literal arguments. The model cannot specify the host, user,
/// working directory, stdin, environment, redirections, pipelines, or a shell program.
struct TerminalAssistantCommand: Codable, Equatable, Sendable {
    let argv: [String]
    let purpose: String

    init?(argv: [String], purpose: String) {
        guard (1...32).contains(argv.count), let executable = argv.first,
              executable.utf8.count <= 512,
              executable.wholeMatch(of: #/(?:/[A-Za-z0-9_][A-Za-z0-9_.+-]*)+|[A-Za-z0-9_][A-Za-z0-9_.+-]*/#) != nil,
              argv.allSatisfy({ value in
                  value.utf8.count <= 1024 && !value.unicodeScalars.contains { scalar in
                      switch scalar.properties.generalCategory {
                      case .control, .format, .lineSeparator, .paragraphSeparator: true
                      default: false
                      }
                  }
              }), AIReviewedText.accepts(purpose), purpose.utf8.count <= 384,
              let encoded = try? JSONEncoder().encode(argv), encoded.count <= 4096 else { return nil }
        self.argv = argv
        self.purpose = purpose
    }

    /// Literal, copyable rendering. Not the source used by either executor.
    var display: String {
        argv.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
    }
}

/// Selected by the UI's execution path, never from model-generated arguments.
enum TerminalAssistantCommandWait: Sendable {
    case standard, userApproved

    var duration: Duration { .seconds(180) }
    var sshSelector: String { self == .userApproved ? "user-approved" : "" }
}

struct TerminalCommandReview: Codable, Equatable, Sendable {
    typealias Decision = TerminalCommandAuditEvent.Decision
    enum Risk: String, Codable { case none, low, medium, high }
    let decision: Decision
    let reason: String
    let risk: Risk

    static func parse(_ output: String) throws -> Self {
        guard output.utf8.count <= 4096,
              let object = (try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any],
              Set(object.keys) == ["decision", "reason", "risk"],
              let raw = object["decision"] as? String, let decision = Decision(rawValue: raw),
              let rawRisk = object["risk"] as? String, let risk = Risk(rawValue: rawRisk),
              let reason = object["reason"] as? String, AIReviewedText.accepts(reason), reason.utf8.count <= 640 else {
            throw AIServiceError.malformed
        }
        return .init(decision: decision, reason: reason, risk: risk)
    }
}

struct TerminalCommandReviewPrompt {
    let version: String
    let sha256: String
    let instructions: String

    static func load(from url: URL? = Bundle.main.url(forResource: "TerminalCommandReviewPrompt", withExtension: "txt")) throws -> Self {
        guard let url, let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8),
              let newline = text.firstIndex(of: "\n"), text.hasPrefix("version: ") else { throw AIServiceError.invalidProfile }
        let version = String(text[..<newline].dropFirst("version: ".count))
        let instructions = String(text[text.index(after: newline)...])
        guard !version.isEmpty, !instructions.isEmpty else { throw AIServiceError.invalidProfile }
        return .init(version: version,
                     sha256: SHA256.hash(data: Data(instructions.utf8)).map { String(format: "%02x", $0) }.joined(),
                     instructions: instructions)
    }
}

struct TerminalCommandReviewRequest: Encodable {
    struct Entry: Encodable {
        let kind: String
        var text: String
    }

    let context: TerminalCommandAuditContext
    let mode: String
    let language: String
    let command: TerminalAssistantCommand
    let completeCommand: String
    var task: String
    var recentContext: [Entry]

    func encoded(limit: Int) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        func encode(_ request: Self) throws -> String {
            String(decoding: try encoder.encode(request), as: UTF8.self)
        }
        func marker(_ text: String, location: String) -> String {
            "已省略 \(text.utf8.count) 字节，位置：\(location)"
        }
        var request = self
        var json = try encode(request)
        // Never slice a command or argument. Replace whole older fields once, with their original UTF-8 sizes.
        for (index, entry) in recentContext.enumerated() where json.utf8.count > limit {
            let omission = marker(entry.text, location: "recentContext[\(index)].text")
            guard omission.utf8.count < entry.text.utf8.count else { continue }
            request.recentContext[index].text = omission
            json = try encode(request)
        }
        if json.utf8.count > limit {
            request.task = marker(task, location: "task")
            json = try encode(request)
        }
        guard json.utf8.count <= limit else { throw AIServiceError.tooLarge }
        return json
    }
}

struct TerminalCommandResult: Codable, Equatable, Sendable {
    let exitStatus: UInt32
    let stdout: String
    let stderr: String
    let stdoutBytes: Data
    let stderrBytes: Data
    let stdoutLimited: Bool
    let stderrLimited: Bool

    init(exitStatus: UInt32, stdout: [UInt8], stderr: [UInt8], stdoutLimited: Bool, stderrLimited: Bool) {
        func plain(_ bytes: [UInt8]) -> String {
            // Show, never interpret, bytes returned by the auxiliary process.
            String(String(decoding: bytes, as: UTF8.self).unicodeScalars.map { scalar in
                if scalar == "\t" || scalar == "\n" { return Character(scalar) }
                switch scalar.properties.generalCategory {
                case .control, .format, .lineSeparator, .paragraphSeparator: return "�"
                default: return Character(scalar)
                }
            })
        }
        self.exitStatus = exitStatus
        self.stdout = plain(stdout)
        self.stderr = plain(stderr)
        self.stdoutBytes = Data(stdout)
        self.stderrBytes = Data(stderr)
        self.stdoutLimited = stdoutLimited
        self.stderrLimited = stderrLimited
    }

    init(sshFrame bytes: [UInt8]) throws {
        guard (7...8192).contains(bytes.count), bytes[4] & ~UInt8(3) == 0 else { throw AIServiceError.malformed }
        let split = 7 + (Int(bytes[5]) << 8 | Int(bytes[6]))
        guard split <= bytes.count else { throw AIServiceError.malformed }
        self.init(exitStatus: bytes.prefix(4).reduce(0) { ($0 << 8) | UInt32($1) },
                  stdout: Array(bytes[7..<split]), stderr: Array(bytes[split...]),
                  stdoutLimited: bytes[4] & 1 != 0, stderrLimited: bytes[4] & 2 != 0)
    }
}
