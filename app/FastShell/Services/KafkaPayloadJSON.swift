import Foundation

enum KafkaPayloadJSON {
    static func format(_ data: Data) -> String? {
        guard data.count <= 128 * 1_024, let utf8 = String(data: data, encoding: .utf8),
              (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil else { return nil }
        // Only change whitespace outside strings: preserve exact number lexemes, member order and duplicate keys.
        let source = Array(utf8.utf8)
        let whitespace: Set<UInt8> = [9, 10, 13, 32]
        var output: [UInt8] = []
        var depth = 0, index = 0
        var quoted = false, escaped = false
        func line() { output.append(10); output.append(contentsOf: repeatElement(32, count: 2 * depth)) }
        while index < source.count {
            guard output.count <= 512 * 1_024, depth <= 128 else { return nil }
            let byte = source[index]
            index += 1
            if quoted {
                output.append(byte)
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false }
                continue
            }
            switch byte {
            case 34: quoted = true; output.append(byte)
            case 91, 123:
                output.append(byte)
                while index < source.count && whitespace.contains(source[index]) { index += 1 }
                if index < source.count, source[index] == (byte == 91 ? 93 : 125) {
                    output.append(source[index]); index += 1
                } else { depth += 1; line() }
            case 93, 125: depth = max(0, depth - 1); line(); output.append(byte)
            case 44: output.append(byte); line()
            case 58: output.append(contentsOf: [58, 32])
            default: if !whitespace.contains(byte) { output.append(byte) }
            }
        }
        return String(decoding: output, as: UTF8.self)
    }
}
