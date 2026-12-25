import Foundation

/// Pure-Swift indentation-aware YAML 1.2 subset parser designed for OpenAPI 3.0/3.1, Swagger 2.0,
/// and Kubernetes `kubeconfig` / resource manifests with zero external dependencies.
enum PureSwiftYAMLParser {
    struct ParseError: LocalizedError {
        let line: Int
        let reason: String
        var errorDescription: String? { "YAML line \(line): \(reason)" }
    }

    static func parse(_ yamlText: String) throws -> Any {
        guard yamlText.utf8.count <= 4 * 1024 * 1024 else {
            throw ParseError(line: 1, reason: "YAML exceeds 4 MiB limit")
        }
        let trimmed = yamlText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [String: Any]() }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            if let json = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: [.fragmentsAllowed]) {
                return json
            }
        }

        let rawLines = yamlText.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        var anchors: [String: Any] = [:]
        var idx = 0

        while idx < rawLines.count {
            let stripped = PureSwiftYAMLLexer.stripInlineComment(rawLines[idx]).trimmingCharacters(in: .whitespaces)
            if stripped.isEmpty || stripped.hasPrefix("%") || stripped == "---" {
                idx += 1
                continue
            }
            break
        }
        if idx >= rawLines.count { return [String: Any]() }

        let (value, _) = try parseNode(lines: rawLines, startIndex: idx, minIndent: 0, anchors: &anchors, depth: 0)
        return value
    }

    private static func parseNode(
        lines: [String],
        startIndex: Int,
        minIndent: Int,
        anchors: inout [String: Any],
        depth: Int
    ) throws -> (Any, Int) {
        guard depth <= 64 else {
            throw ParseError(line: startIndex + 1, reason: "Maximum nesting depth exceeded")
        }
        let i = PureSwiftYAMLLexer.nextMeaningfulLine(in: lines, from: startIndex)
        guard i < lines.count else { return (NSNull(), i) }

        let indent = PureSwiftYAMLLexer.leadingSpaces(of: lines[i])
        if indent < minIndent { return (NSNull(), i) }

        let cleaned = PureSwiftYAMLLexer.stripInlineComment(lines[i]).trimmingCharacters(in: .whitespaces)
        if cleaned == "..." || cleaned == "---" { return (NSNull(), i) }

        if cleaned.hasPrefix("{") || cleaned.hasPrefix("[") {
            let (flowText, nextLine) = PureSwiftYAMLLexer.collectBalancedFlow(lines: lines, from: i)
            return (try PureSwiftYAMLLexer.parseFlowValue(flowText, line: i + 1, anchors: anchors), nextLine)
        }

        if PureSwiftYAMLLexer.isSequenceItem(cleaned) {
            return try parseSequence(lines: lines, startIndex: i, baseIndent: indent, anchors: &anchors, depth: depth + 1)
        }
        if PureSwiftYAMLLexer.splitMappingKeyValue(cleaned) != nil {
            return try parseMapping(lines: lines, startIndex: i, baseIndent: indent, anchors: &anchors, depth: depth + 1)
        }
        return (PureSwiftYAMLLexer.parseScalar(cleaned, anchors: anchors), i + 1)
    }

    private static func parseSequence(
        lines: [String],
        startIndex: Int,
        baseIndent: Int,
        anchors: inout [String: Any],
        depth: Int
    ) throws -> ([Any], Int) {
        var items: [Any] = []
        var i = startIndex

        while true {
            i = PureSwiftYAMLLexer.nextMeaningfulLine(in: lines, from: i)
            guard i < lines.count else { break }
            let indent = PureSwiftYAMLLexer.leadingSpaces(of: lines[i])
            if indent < baseIndent { break }
            let cleaned = PureSwiftYAMLLexer.stripInlineComment(lines[i]).trimmingCharacters(in: .whitespaces)
            if cleaned == "..." || cleaned == "---" { break }
            guard indent == baseIndent, PureSwiftYAMLLexer.isSequenceItem(cleaned) else { break }

            let afterDashRaw = cleaned == "-" ? "" : String(cleaned.dropFirst(2))
            let (anchorName, afterDash) = PureSwiftYAMLLexer.extractLeadingAnchor(afterDashRaw.trimmingCharacters(in: .whitespaces))

            if afterDash.isEmpty {
                let nextIdx = PureSwiftYAMLLexer.nextMeaningfulLine(in: lines, from: i + 1)
                if nextIdx < lines.count && PureSwiftYAMLLexer.leadingSpaces(of: lines[nextIdx]) > baseIndent {
                    let (child, resumed) = try parseNode(
                        lines: lines,
                        startIndex: nextIdx,
                        minIndent: baseIndent + 1,
                        anchors: &anchors,
                        depth: depth + 1
                    )
                    if let anchorName { anchors[anchorName] = child }
                    items.append(child)
                    i = resumed
                } else {
                    items.append(NSNull())
                    i += 1
                }
                continue
            }

            if let blockStyle = PureSwiftYAMLLexer.parseBlockScalarHeader(afterDash) {
                let (text, resumed) = PureSwiftYAMLLexer.collectBlockScalar(lines: lines, from: i + 1, parentIndent: baseIndent, style: blockStyle)
                if let anchorName { anchors[anchorName] = text }
                items.append(text)
                i = resumed
                continue
            }

            if afterDash.hasPrefix("{") || afterDash.hasPrefix("[") {
                var syntheticLines = lines
                syntheticLines[i] = String(repeating: " ", count: baseIndent + 2) + afterDash
                let (flowText, resumed) = PureSwiftYAMLLexer.collectBalancedFlow(lines: syntheticLines, from: i)
                let val = try PureSwiftYAMLLexer.parseFlowValue(flowText, line: i + 1, anchors: anchors)
                if let anchorName { anchors[anchorName] = val }
                items.append(val)
                i = resumed
                continue
            }

            if PureSwiftYAMLLexer.splitMappingKeyValue(afterDash) != nil {
                let rawLine = lines[i]
                let afterDashSlice = rawLine.dropFirst(min(rawLine.count, baseIndent + 1))
                let extraSpaces = afterDashSlice.prefix(while: { $0 == " " }).count
                let mapIndent = baseIndent + 1 + max(1, extraSpaces)

                var syntheticLines = lines
                syntheticLines[i] = String(repeating: " ", count: mapIndent) + afterDash
                let (mapVal, resumed) = try parseMapping(
                    lines: syntheticLines,
                    startIndex: i,
                    baseIndent: mapIndent,
                    anchors: &anchors,
                    depth: depth + 1
                )
                if let anchorName { anchors[anchorName] = mapVal }
                items.append(mapVal)
                i = resumed
                continue
            }

            let val = PureSwiftYAMLLexer.parseScalar(afterDash, anchors: anchors)
            if let anchorName { anchors[anchorName] = val }
            items.append(val)
            i += 1
        }

        return (items, i)
    }

    private static func parseMapping(
        lines: [String],
        startIndex: Int,
        baseIndent: Int,
        anchors: inout [String: Any],
        depth: Int
    ) throws -> ([String: Any], Int) {
        var dict: [String: Any] = [:]
        var i = startIndex

        while true {
            i = PureSwiftYAMLLexer.nextMeaningfulLine(in: lines, from: i)
            guard i < lines.count else { break }
            let indent = PureSwiftYAMLLexer.leadingSpaces(of: lines[i])
            if indent < baseIndent { break }
            let cleaned = PureSwiftYAMLLexer.stripInlineComment(lines[i]).trimmingCharacters(in: .whitespaces)
            if cleaned == "..." || cleaned == "---" { break }
            guard indent == baseIndent, let (rawKey, rawRest) = PureSwiftYAMLLexer.splitMappingKeyValue(cleaned) else { break }

            let key = PureSwiftYAMLLexer.unquoteKey(rawKey)
            let (anchorName, valToken) = PureSwiftYAMLLexer.extractLeadingAnchor(rawRest)

            let resolvedValue: Any
            let nextLineIndex: Int

            if valToken.isEmpty {
                let peek = PureSwiftYAMLLexer.nextMeaningfulLine(in: lines, from: i + 1)
                if peek < lines.count {
                    let nextIndent = PureSwiftYAMLLexer.leadingSpaces(of: lines[peek])
                    let nextClean = PureSwiftYAMLLexer.stripInlineComment(lines[peek]).trimmingCharacters(in: .whitespaces)
                    if nextIndent > baseIndent || (nextIndent == baseIndent && PureSwiftYAMLLexer.isSequenceItem(nextClean)) {
                        let (child, resumed) = try parseNode(
                            lines: lines,
                            startIndex: peek,
                            minIndent: nextIndent,
                            anchors: &anchors,
                            depth: depth + 1
                        )
                        resolvedValue = child
                        nextLineIndex = resumed
                    } else {
                        resolvedValue = NSNull()
                        nextLineIndex = i + 1
                    }
                } else {
                    resolvedValue = NSNull()
                    nextLineIndex = i + 1
                }
            } else if let blockStyle = PureSwiftYAMLLexer.parseBlockScalarHeader(valToken) {
                let (text, resumed) = PureSwiftYAMLLexer.collectBlockScalar(lines: lines, from: i + 1, parentIndent: baseIndent, style: blockStyle)
                resolvedValue = text
                nextLineIndex = resumed
            } else if valToken.hasPrefix("{") || valToken.hasPrefix("[") {
                var syntheticLines = lines
                syntheticLines[i] = String(repeating: " ", count: baseIndent + 2) + valToken
                let (flowText, resumed) = PureSwiftYAMLLexer.collectBalancedFlow(lines: syntheticLines, from: i)
                resolvedValue = try PureSwiftYAMLLexer.parseFlowValue(flowText, line: i + 1, anchors: anchors)
                nextLineIndex = resumed
            } else {
                resolvedValue = PureSwiftYAMLLexer.parseScalar(valToken, anchors: anchors)
                nextLineIndex = i + 1
            }

            if let anchorName { anchors[anchorName] = resolvedValue }
            if key == "<<", let mergedDict = resolvedValue as? [String: Any] {
                for (mk, mv) in mergedDict where dict[mk] == nil { dict[mk] = mv }
            } else if key == "<<", let mergedList = resolvedValue as? [Any] {
                for item in mergedList {
                    if let md = item as? [String: Any] {
                        for (mk, mv) in md where dict[mk] == nil { dict[mk] = mv }
                    }
                }
            } else {
                dict[key] = resolvedValue
            }
            i = nextLineIndex
        }

        return (dict, i)
    }
}
