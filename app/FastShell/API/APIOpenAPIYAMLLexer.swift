import Foundation

enum PureSwiftYAMLLexer {
    struct BlockScalarStyle {
        let folded: Bool
        let chomp: Character
    }

    static func parseBlockScalarHeader(_ token: String) -> BlockScalarStyle? {
        guard let first = token.first, (first == "|" || first == ">") else { return nil }
        let rest = token.dropFirst().trimmingCharacters(in: .whitespaces)
        var chomp: Character = " "
        for ch in rest {
            if ch == "-" || ch == "+" { chomp = ch }
            else if ch.isNumber { continue }
            else { return nil }
        }
        return BlockScalarStyle(folded: first == ">", chomp: chomp)
    }

    static func collectBlockScalar(
        lines: [String],
        from startIndex: Int,
        parentIndent: Int,
        style: BlockScalarStyle
    ) -> (String, Int) {
        var i = startIndex
        var blockIndent: Int?
        var captured: [String] = []

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                captured.append("")
                i += 1
                continue
            }
            let ind = leadingSpaces(of: line)
            if let bi = blockIndent {
                if ind < bi { break }
                captured.append(String(line.dropFirst(bi)))
            } else {
                if ind <= parentIndent { break }
                blockIndent = ind
                captured.append(String(line.dropFirst(ind)))
            }
            i += 1
        }

        var trailingNewlines = 0
        while captured.last == "" {
            captured.removeLast()
            trailingNewlines += 1
        }

        var joined: String
        if style.folded {
            var paragraphs: [String] = []
            var current: [String] = []
            for ln in captured {
                if ln.isEmpty {
                    if !current.isEmpty {
                        paragraphs.append(current.joined(separator: " "))
                        current.removeAll()
                    }
                    paragraphs.append("")
                } else {
                    current.append(ln)
                }
            }
            if !current.isEmpty { paragraphs.append(current.joined(separator: " ")) }
            joined = paragraphs.joined(separator: "\n")
        } else {
            joined = captured.joined(separator: "\n")
        }

        switch style.chomp {
        case "-": break
        case "+": joined += String(repeating: "\n", count: max(1, trailingNewlines + 1))
        default: if !joined.isEmpty { joined += "\n" }
        }
        return (joined, i)
    }

    static func collectBalancedFlow(lines: [String], from start: Int) -> (String, Int) {
        var depth = 0
        var inSingle = false
        var inDouble = false
        var escaped = false
        var chunks: [String] = []
        var i = start

        while i < lines.count {
            let piece = stripInlineComment(lines[i]).trimmingCharacters(in: .whitespaces)
            chunks.append(piece)
            for ch in piece {
                if inDouble {
                    if escaped { escaped = false }
                    else if ch == "\\" { escaped = true }
                    else if ch == "\"" { inDouble = false }
                    continue
                }
                if inSingle {
                    if ch == "'" { inSingle = false }
                    continue
                }
                if ch == "\"" { inDouble = true }
                else if ch == "'" { inSingle = true }
                else if ch == "{" || ch == "[" { depth += 1 }
                else if ch == "}" || ch == "]" { depth -= 1 }
            }
            i += 1
            if depth <= 0 { break }
        }
        return (chunks.joined(separator: " "), i)
    }

    static func parseFlowValue(_ raw: String, line: Int, anchors: [String: Any]) throws -> Any {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let json = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: [.fragmentsAllowed]) {
            return json
        }
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            let inner = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            if inner.isEmpty { return [Any]() }
            return try splitFlowItems(inner).map { try parseFlowValue($0, line: line, anchors: anchors) }
        }
        if trimmed.hasPrefix("{") && trimmed.hasSuffix("}") {
            let inner = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            if inner.isEmpty { return [String: Any]() }
            var out: [String: Any] = [:]
            for entry in splitFlowItems(inner) {
                let cleanEntry = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                if cleanEntry.isEmpty { continue }
                if let (k, v) = splitMappingKeyValue(cleanEntry) {
                    out[unquoteKey(k)] = v.isEmpty ? NSNull() : try parseFlowValue(v, line: line, anchors: anchors)
                }
            }
            return out
        }
        return parseScalar(trimmed, anchors: anchors)
    }

    private static func splitFlowItems(_ inner: String) -> [String] {
        var result: [String] = []
        var current = ""
        var depth = 0
        var inSingle = false
        var inDouble = false
        var escaped = false

        for ch in inner {
            if inDouble {
                current.append(ch)
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inDouble = false }
                continue
            }
            if inSingle {
                current.append(ch)
                if ch == "'" { inSingle = false }
                continue
            }
            if ch == "\"" { inDouble = true; current.append(ch) }
            else if ch == "'" { inSingle = true; current.append(ch) }
            else if ch == "{" || ch == "[" { depth += 1; current.append(ch) }
            else if ch == "}" || ch == "]" { depth -= 1; current.append(ch) }
            else if ch == "," && depth == 0 {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            result.append(current)
        }
        return result
    }

    static func parseScalar(_ token: String, anchors: [String: Any]) -> Any {
        let s = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty || s == "~" || s == "null" || s == "Null" || s == "NULL" { return NSNull() }
        if s.hasPrefix("*") {
            let alias = String(s.dropFirst())
            if let found = anchors[alias] { return found }
        }
        if s == "true" || s == "True" || s == "TRUE" { return true }
        if s == "false" || s == "False" || s == "FALSE" { return false }

        if s.count >= 2 && s.first == "\"" && s.last == "\"" {
            return (try? JSONDecoder().decode(String.self, from: Data(s.utf8))) ?? String(s.dropFirst().dropLast())
        }
        if s.count >= 2 && s.first == "'" && s.last == "'" {
            return String(s.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }

        let isLeadingZeroDigits = s.count > 1 && s.first == "0" && !s.hasPrefix("0.") && !s.hasPrefix("0x")
        if !isLeadingZeroDigits {
            if let i = Int64(s) { return NSNumber(value: i) }
            if s.contains(".") || s.contains("e") || s.contains("E"),
               s.range(of: #"^-?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil,
               let d = Double(s), d.isFinite {
                return NSNumber(value: d)
            }
        }
        return s
    }

    static func nextMeaningfulLine(in lines: [String], from start: Int) -> Int {
        var i = start
        while i < lines.count {
            let clean = stripInlineComment(lines[i]).trimmingCharacters(in: .whitespaces)
            if !clean.isEmpty { return i }
            i += 1
        }
        return i
    }

    static func leadingSpaces(of line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " { count += 1 }
            else if ch == "\t" { count += 2 }
            else { break }
        }
        return count
    }

    static func isSequenceItem(_ trimmed: String) -> Bool {
        trimmed == "-" || trimmed.hasPrefix("- ") || trimmed.hasPrefix("-\t")
    }

    static func extractLeadingAnchor(_ text: String) -> (String?, String) {
        guard text.hasPrefix("&") else { return (nil, text) }
        let rest = text.dropFirst()
        if let sp = rest.firstIndex(where: \.isWhitespace) {
            let name = String(rest[..<sp])
            return (name.isEmpty ? nil : name, rest[sp...].trimmingCharacters(in: .whitespaces))
        }
        return (String(rest), "")
    }

    static func unquoteKey(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if s.count >= 2 && s.first == "\"" && s.last == "\"" {
            return (try? JSONDecoder().decode(String.self, from: Data(s.utf8))) ?? String(s.dropFirst().dropLast())
        }
        if s.count >= 2 && s.first == "'" && s.last == "'" {
            return String(s.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        return s
    }

    static func splitMappingKeyValue(_ line: String) -> (String, String)? {
        var inSingle = false, inDouble = false, escaped = false, flowDepth = 0
        let chars = Array(line)
        for idx in chars.indices {
            let ch = chars[idx]
            if inDouble {
                if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { inDouble = false }
                continue
            }
            if inSingle { if ch == "'" { inSingle = false }; continue }
            if ch == "\"" { inDouble = true; continue }
            if ch == "'" { inSingle = true; continue }
            if ch == "[" || ch == "{" { flowDepth += 1; continue }
            if ch == "]" || ch == "}" { flowDepth = max(0, flowDepth - 1); continue }
            if ch == ":" && flowDepth == 0 {
                let isEnd = (idx + 1 == chars.count)
                let nextIsSpace = !isEnd && (chars[idx + 1] == " " || chars[idx + 1] == "\t")
                if isEnd || nextIsSpace {
                    let key = String(chars[..<idx]).trimmingCharacters(in: .whitespaces)
                    guard !key.isEmpty else { return nil }
                    let rest = isEnd ? "" : String(chars[(idx + 1)...]).trimmingCharacters(in: .whitespaces)
                    return (key, rest)
                }
            }
        }
        return nil
    }

    static func stripInlineComment(_ line: String) -> String {
        var inSingle = false, inDouble = false, escaped = false
        let chars = Array(line)
        for idx in chars.indices {
            let ch = chars[idx]
            if inDouble {
                if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { inDouble = false }
                continue
            }
            if inSingle { if ch == "'" { inSingle = false }; continue }
            if ch == "\"" { inDouble = true; continue }
            if ch == "'" { inSingle = true; continue }
            if ch == "#" && (idx == 0 || chars[idx - 1] == " " || chars[idx - 1] == "\t") {
                return String(chars[..<idx])
            }
        }
        return line
    }
}
