import Foundation

enum GRPCProtoParseError: LocalizedError, Sendable {
    case syntaxError(String)

    var errorDescription: String? {
        switch self {
        case let .syntaxError(detail):
            return WorkbenchLocalization.string(".proto 解析失败：\(detail)")
        }
    }
}

/// Pure-Swift `.proto` (`proto2` / `proto3`) schema parser for offline / local Protobuf gRPC invocation.
enum GRPCProtoParser {
    static func parse(source: String, fileName: String = "local.proto") throws -> GRPCFileDescriptor {
        let tokens = tokenize(stripComments(source))
        var cursor = TokenCursor(tokens: tokens)

        var packageName = ""
        var dependencies: [String] = []
        var messages: [GRPCMessageDescriptor] = []
        var enums: [GRPCEnumDescriptor] = []
        var services: [GRPCServiceDescriptor] = []

        while let tok = cursor.peek() {
            switch tok {
            case ";":
                cursor.advance()
            case "syntax", "edition":
                cursor.skipUntil(";")
            case "package":
                cursor.advance()
                packageName = try cursor.readQualifiedIdent()
                cursor.consumeIf(";")
            case "import":
                cursor.advance()
                if cursor.peek() == "public" || cursor.peek() == "weak" { cursor.advance() }
                if let dep = cursor.next() {
                    dependencies.append(unquote(dep))
                }
                cursor.consumeIf(";")
            case "option":
                cursor.skipOptionStatement()
            case "message":
                messages.append(try parseMessage(&cursor))
            case "enum":
                enums.append(try parseEnum(&cursor))
            case "service":
                services.append(try parseService(&cursor))
            default:
                cursor.skipBalancedOrStatement()
            }
        }

        return GRPCFileDescriptor(
            name: fileName,
            packageName: packageName,
            dependencies: dependencies,
            messages: messages,
            enums: enums,
            services: services
        )
    }

    private static func parseMessage(_ cursor: inout TokenCursor) throws -> GRPCMessageDescriptor {
        try cursor.expect("message")
        let name = try cursor.readIdent()
        try cursor.expect("{")

        var fields: [GRPCFieldDescriptor] = []
        var nestedMessages: [GRPCMessageDescriptor] = []
        var nestedEnums: [GRPCEnumDescriptor] = []
        var nextOneofIndex = 0

        while let tok = cursor.peek(), tok != "}" {
            switch tok {
            case ";":
                cursor.advance()
            case "option", "reserved", "extensions":
                cursor.skipOptionStatement()
            case "message":
                nestedMessages.append(try parseMessage(&cursor))
            case "enum":
                nestedEnums.append(try parseEnum(&cursor))
            case "oneof":
                cursor.advance()
                _ = try cursor.readIdent()
                let groupIdx = nextOneofIndex
                nextOneofIndex += 1
                try cursor.expect("{")
                while let inner = cursor.peek(), inner != "}" {
                    if inner == "option" || inner == ";" { cursor.skipOptionStatement() }
                    else {
                        var oneofField = try parseField(&cursor, defaultLabel: .optional, mapHost: &nestedMessages)
                        oneofField.oneofIndex = groupIdx
                        fields.append(oneofField)
                    }
                }
                try cursor.expect("}")
            default:
                fields.append(try parseField(&cursor, defaultLabel: .optional, mapHost: &nestedMessages))
            }
        }
        try cursor.expect("}")

        // Resolve local enum field types inside this message from .message to .enumType
        let localEnumNames = Set(nestedEnums.map(\.name))
        for idx in fields.indices where fields[idx].type == .message && localEnumNames.contains(fields[idx].typeName) {
            fields[idx].type = .enumType
        }

        return GRPCMessageDescriptor(
            name: name,
            fullName: name,
            fields: fields,
            nestedMessages: nestedMessages,
            nestedEnums: nestedEnums,
            isMapEntry: false
        )
    }

    private static func parseField(
        _ cursor: inout TokenCursor,
        defaultLabel: GRPCFieldLabel,
        mapHost: inout [GRPCMessageDescriptor]
    ) throws -> GRPCFieldDescriptor {
        var label = defaultLabel
        if let head = cursor.peek() {
            if head == "repeated" { label = .repeated; cursor.advance() }
            else if head == "optional" { label = .optional; cursor.advance() }
            else if head == "required" { label = .required; cursor.advance() }
        }

        if cursor.peek() == "map" {
            cursor.advance()
            try cursor.expect("<")
            let keyTypeRaw = try cursor.readQualifiedIdent()
            try cursor.expect(",")
            let valTypeRaw = try cursor.readQualifiedIdent()
            try cursor.expect(">")
            let fieldName = try cursor.readIdent()
            try cursor.expect("=")
            let number = try cursor.readInt()
            cursor.skipBracketOptionsAndSemicolon()

            let entryName = "__MapEntry_\(fieldName)_\(number)"
            let (kType, kRef) = classifyType(keyTypeRaw)
            let (vType, vRef) = classifyType(valTypeRaw)
            let entryMsg = GRPCMessageDescriptor(
                name: entryName,
                fullName: entryName,
                fields: [
                    GRPCFieldDescriptor(name: "key", jsonName: "key", number: 1, label: .optional, type: kType, typeName: kRef),
                    GRPCFieldDescriptor(name: "value", jsonName: "value", number: 2, label: .optional, type: vType, typeName: vRef)
                ],
                isMapEntry: true
            )
            mapHost.append(entryMsg)
            return GRPCFieldDescriptor(
                name: fieldName,
                jsonName: camelCase(fieldName),
                number: number,
                label: .repeated,
                type: .message,
                typeName: entryName
            )
        }

        let rawType = try cursor.readQualifiedIdent()
        let fieldName = try cursor.readIdent()
        try cursor.expect("=")
        let number = try cursor.readInt()
        cursor.skipBracketOptionsAndSemicolon()

        let (fType, fTypeName) = classifyType(rawType)
        return GRPCFieldDescriptor(
            name: fieldName,
            jsonName: camelCase(fieldName),
            number: number,
            label: label,
            type: fType,
            typeName: fTypeName
        )
    }

    private static func parseEnum(_ cursor: inout TokenCursor) throws -> GRPCEnumDescriptor {
        try cursor.expect("enum")
        let name = try cursor.readIdent()
        try cursor.expect("{")
        var byNum: [Int: String] = [:]
        var byName: [String: Int] = [:]

        while let tok = cursor.peek(), tok != "}" {
            if tok == ";" || tok == "option" || tok == "reserved" {
                cursor.skipOptionStatement()
                continue
            }
            let valName = try cursor.readIdent()
            try cursor.expect("=")
            let valNum = try cursor.readInt()
            cursor.skipBracketOptionsAndSemicolon()
            byNum[valNum] = valName
            byName[valName] = valNum
        }
        try cursor.expect("}")
        return GRPCEnumDescriptor(name: name, fullName: name, valuesByNumber: byNum, numbersByName: byName)
    }

    private static func parseService(_ cursor: inout TokenCursor) throws -> GRPCServiceDescriptor {
        try cursor.expect("service")
        let name = try cursor.readIdent()
        try cursor.expect("{")
        var methods: [GRPCMethodDescriptor] = []

        while let tok = cursor.peek(), tok != "}" {
            if tok == "rpc" {
                cursor.advance()
                let rpcName = try cursor.readIdent()
                try cursor.expect("(")
                var clientStream = false
                if cursor.peek() == "stream" { clientStream = true; cursor.advance() }
                let inType = try cursor.readQualifiedIdent()
                try cursor.expect(")")
                try cursor.expect("returns")
                try cursor.expect("(")
                var serverStream = false
                if cursor.peek() == "stream" { serverStream = true; cursor.advance() }
                let outType = try cursor.readQualifiedIdent()
                try cursor.expect(")")
                if cursor.peek() == "{" {
                    cursor.skipBalancedBraces()
                    cursor.consumeIf(";")
                } else {
                    cursor.consumeIf(";")
                }
                methods.append(GRPCMethodDescriptor(
                    name: rpcName,
                    inputType: inType,
                    outputType: outType,
                    clientStreaming: clientStream,
                    serverStreaming: serverStream
                ))
            } else {
                cursor.skipBalancedOrStatement()
            }
        }
        try cursor.expect("}")
        return GRPCServiceDescriptor(name: name, fullName: name, methods: methods)
    }

    private static func classifyType(_ raw: String) -> (GRPCFieldType, String) {
        switch raw {
        case "double": return (.double, "")
        case "float": return (.float, "")
        case "int64": return (.int64, "")
        case "uint64": return (.uint64, "")
        case "int32": return (.int32, "")
        case "fixed64": return (.fixed64, "")
        case "fixed32": return (.fixed32, "")
        case "bool": return (.bool, "")
        case "string": return (.string, "")
        case "bytes": return (.bytes, "")
        case "uint32": return (.uint32, "")
        case "sfixed32": return (.sfixed32, "")
        case "sfixed64": return (.sfixed64, "")
        case "sint32": return (.sint32, "")
        case "sint64": return (.sint64, "")
        default: return (.message, raw)
        }
    }

    private static func camelCase(_ snake: String) -> String {
        let parts = snake.split(separator: "_")
        guard parts.count > 1, let first = parts.first else { return snake }
        return String(first) + parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }

    private static func unquote(_ s: String) -> String {
        if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")), s.count >= 2 {
            return String(s.dropFirst().dropLast())
        }
        return s
    }

    private static func stripComments(_ input: String) -> String {
        var out = ""
        let chars = Array(input)
        var i = 0
        var inQuote: Character? = nil
        while i < chars.count {
            let c = chars[i]
            if let q = inQuote {
                out.append(c)
                if c == "\\" && i + 1 < chars.count { i += 1; out.append(chars[i]) }
                else if c == q { inQuote = nil }
                i += 1
                continue
            }
            if c == "\"" || c == "'" {
                inQuote = c; out.append(c); i += 1; continue
            }
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "/" {
                i += 2
                while i < chars.count && chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i += 2
                continue
            }
            out.append(c)
            i += 1
        }
        return out
    }

    private static func tokenize(_ source: String) -> [String] {
        var tokens: [String] = []
        let chars = Array(source)
        let singles: Set<Character> = ["{", "}", "(", ")", "[", "]", "<", ">", "=", ";", ","]
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace { i += 1; continue }
            if singles.contains(c) { tokens.append(String(c)); i += 1; continue }
            if c == "\"" || c == "'" {
                let q = c
                var s = String(q)
                i += 1
                while i < chars.count {
                    s.append(chars[i])
                    if chars[i] == "\\" && i + 1 < chars.count { i += 1; s.append(chars[i]) }
                    else if chars[i] == q { i += 1; break }
                    i += 1
                }
                tokens.append(s)
                continue
            }
            var word = ""
            while i < chars.count && !chars[i].isWhitespace && !singles.contains(chars[i]) && chars[i] != "\"" && chars[i] != "'" {
                word.append(chars[i])
                i += 1
            }
            if !word.isEmpty { tokens.append(word) }
        }
        return tokens
    }

    private struct TokenCursor {
        let tokens: [String]
        var index = 0

        func peek() -> String? { index < tokens.count ? tokens[index] : nil }
        mutating func next() -> String? {
            guard index < tokens.count else { return nil }
            defer { index += 1 }
            return tokens[index]
        }
        mutating func advance() { if index < tokens.count { index += 1 } }
        mutating func consumeIf(_ expected: String) { if peek() == expected { index += 1 } }

        mutating func expect(_ expected: String) throws {
            guard let got = next(), got == expected else {
                throw GRPCProtoParseError.syntaxError("期望符号 '\(expected)'")
            }
        }

        mutating func readIdent() throws -> String {
            guard let tok = next() else { throw GRPCProtoParseError.syntaxError("意外的文件结尾") }
            return tok
        }

        mutating func readQualifiedIdent() throws -> String {
            try readIdent()
        }

        mutating func readInt() throws -> Int {
            let raw = try readIdent()
            if raw.lowercased().hasPrefix("0x"), let hex = Int(raw.dropFirst(2), radix: 16) { return hex }
            guard let val = Int(raw) else { throw GRPCProtoParseError.syntaxError("无效字段编号 '\(raw)'") }
            return val
        }

        mutating func skipUntil(_ target: String) {
            while let tok = next(), tok != target {}
        }

        mutating func skipBalancedBraces() {
            guard peek() == "{" else { return }
            var depth = 0
            while let tok = next() {
                if tok == "{" { depth += 1 }
                else if tok == "}" { depth -= 1; if depth <= 0 { break } }
            }
        }

        mutating func skipOptionStatement() {
            while let tok = peek() {
                if tok == ";" { advance(); break }
                if tok == "{" { skipBalancedBraces() }
                else { advance() }
            }
        }

        mutating func skipBracketOptionsAndSemicolon() {
            if peek() == "[" {
                var depth = 0
                while let tok = next() {
                    if tok == "[" { depth += 1 }
                    else if tok == "]" { depth -= 1; if depth <= 0 { break } }
                }
            }
            consumeIf(";")
        }

        mutating func skipBalancedOrStatement() {
            if peek() == "{" { skipBalancedBraces() }
            else { skipOptionStatement() }
        }
    }
}
