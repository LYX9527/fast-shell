import Foundation

enum RedisDisplay {
    static func text(_ bytes: Data, limit: Int, multiline: Bool = false) -> String {
        let prefix = Data(bytes.prefix(limit))
        let source = String(data: prefix, encoding: .utf8)
        let result: String
        if let source {
            var escaped = ""
            for scalar in source.unicodeScalars {
                switch scalar.value {
                case 10: escaped += multiline ? "\n" : "\\n"
                case 13: if !multiline { escaped += "\\r" }
                case 9: escaped += multiline ? "\t" : "\\t"
                case 92: escaped += "\\\\"
                case 34: escaped += multiline ? "\"" : "\\\""
                default:
                    if [.control, .format, .lineSeparator, .paragraphSeparator].contains(scalar.properties.generalCategory) {
                        escaped += "\\u{\(String(scalar.value, radix: 16))}"
                    } else { escaped.unicodeScalars.append(scalar) }
                }
            }
            result = multiline ? escaped : "\"\(escaped)\""
        } else {
            result = WorkbenchLocalization.string("Base64: \(prefix.base64EncodedString())")
        }
        return result + (prefix.count < bytes.count ? WorkbenchLocalization.string(" …（\(bytes.count) 字节）") : "")
    }

    static func console(_ reply: RedisReply) -> String {
        var output = "", remaining = 12_288, abbreviated = false
        func append(_ text: String) {
            let prefix = text.prefix(remaining)
            remaining -= prefix.count
            abbreviated = abbreviated || prefix.endIndex != text.endIndex
            output += prefix
        }
        func format(_ value: RedisReply, indent: String) {
            guard remaining > 0 else { abbreviated = true; return }
            switch value {
            case let .integer(count): append(String(count))
            case let .simple(line): append(text(line, limit: 4_096, multiline: true))
            case let .bulk(.some(bytes)):
                append(text(bytes, limit: 12_288, multiline: indent.isEmpty))
            case .bulk(nil), .array(nil): append("(nil)")
            case .error: append(WorkbenchLocalization.string("（Redis 返回错误）"))
            case let .array(.some(items)):
                if items.isEmpty { append(WorkbenchLocalization.string("（空数组）")) }
                for (index, item) in items.enumerated() {
                    guard remaining > 0 else { abbreviated = true; break }
                    append("\(index == 0 ? "" : "\n" + indent)\(index + 1)) ")
                    format(item, indent: indent + "   ")
                }
            }
        }
        format(reply, indent: "")
        return output + (abbreviated ? WorkbenchLocalization.string("\n…（显示已截断）") : "")
    }
}
