import Foundation

enum TerminalCursorPreset: String, CaseIterable, Codable, Equatable, Sendable {
    case steadyBar = "steadyBar"
    case blinkBar = "blinkBar"
    case steadyBlock = "steadyBlock"
    case blinkBlock = "blinkBlock"
    case steadyUnderline = "steadyUnderline"
    case blinkUnderline = "blinkUnderline"

    var title: LocalizedStringResource {
        switch self {
        case .steadyBar: "竖线 · 常亮 (Steady Bar)"
        case .blinkBar: "竖线 · 闪烁 (Blinking Bar)"
        case .steadyBlock: "方块 · 常亮 (Steady Block)"
        case .blinkBlock: "方块 · 闪烁 (Blinking Block)"
        case .steadyUnderline: "下划线 · 常亮 (Steady Underline)"
        case .blinkUnderline: "下划线 · 闪烁 (Blinking Underline)"
        }
    }
}

/// Non-intrusive regex keyword highlighter for plain uncolored terminal output lines
/// (`ERROR`/`FATAL`/`PANIC`, `WARN`/`WARNING`, and IPv4 addresses).
/// Skips any chunk containing CSI/ESC sequences or when the terminal is in the alternate screen buffer.
enum TerminalKeywordHighlighter {
    private static let errorRegex = try? NSRegularExpression(
        pattern: #"\b(ERROR|FATAL|CRITICAL|PANIC|EXCEPTION)\b"#
    )
    private static let warnRegex = try? NSRegularExpression(
        pattern: #"\b(WARN|WARNING|DEPRECATED)\b"#
    )
    private static let ipv4Regex = try? NSRegularExpression(
        pattern: #"\b((?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3})\b"#
    )

    static func highlightIfPlain(_ bytes: [UInt8]) -> [UInt8] {
        guard !bytes.isEmpty,
              bytes.count <= 32_768,
              !bytes.contains(0x1b),
              !bytes.contains(0x9b),
              let text = String(bytes: bytes, encoding: .utf8) else {
            return bytes
        }
        // Only apply on complete newline-terminated log bursts so split words across PTY chunks aren't broken.
        guard text.hasSuffix("\n") else { return bytes }

        var working = text
        var modified = false

        if let ipv4Regex {
            let range = NSRange(working.startIndex..., in: working)
            if ipv4Regex.firstMatch(in: working, range: range) != nil {
                working = ipv4Regex.stringByReplacingMatches(
                    in: working,
                    range: range,
                    withTemplate: "\u{1b}[38;5;117m$1\u{1b}[0m"
                )
                modified = true
            }
        }
        if let warnRegex {
            let range = NSRange(working.startIndex..., in: working)
            if warnRegex.firstMatch(in: working, range: range) != nil {
                working = warnRegex.stringByReplacingMatches(
                    in: working,
                    range: range,
                    withTemplate: "\u{1b}[38;5;215m$1\u{1b}[0m"
                )
                modified = true
            }
        }
        if let errorRegex {
            let range = NSRange(working.startIndex..., in: working)
            if errorRegex.firstMatch(in: working, range: range) != nil {
                working = errorRegex.stringByReplacingMatches(
                    in: working,
                    range: range,
                    withTemplate: "\u{1b}[1;38;5;203m$1\u{1b}[0m"
                )
                modified = true
            }
        }
        return modified ? Array(working.utf8) : bytes
    }
}
