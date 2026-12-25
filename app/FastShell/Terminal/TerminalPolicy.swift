import Foundation

enum TerminalReconnectInput {
    static func isCommandEntry(_ text: String) -> Bool {
        if text == "\r" || text == "\n" { return true }
        // AppKit encodes navigation/function keys as private-use characters, not command text.
        return !text.isEmpty && text.unicodeScalars.allSatisfy { scalar in
            switch scalar.properties.generalCategory {
            case .control, .privateUse, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        }
    }
}

struct TerminalOutputFilter {
    private enum State { case text, escape, utf8C2, string(osc: Bool, escaped: Bool) }
    private var state: State = .text
    private var continuation = 0
    private var discardedC2 = false
    private var directoryPayload: [UInt8] = []
    private var directoryOverflow = false
    var allowOsc52Write = false
    private(set) var remoteDirectory: String?
    private var pendingOsc52Text: String?

    mutating func takePendingOsc52Clipboard() -> String? {
        defer { pendingOsc52Text = nil }
        return pendingOsc52Text
    }

    mutating func process(_ input: [UInt8]) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(input.count)
        for byte in input {
            switch state {
            case .text:
                normal(byte, into: &output)
            case .escape:
                if byte == 0x1b { continue }
                if let osc = Self.stringKind(byte, sevenBit: true) {
                    state = .string(osc: osc, escaped: false)
                } else {
                    output.append(0x1b)
                    state = .text
                    normal(byte, into: &output)
                }
            case .utf8C2:
                if let osc = Self.stringKind(byte, sevenBit: false) {
                    continuation = 0
                    state = .string(osc: osc, escaped: false)
                } else {
                    output.append(0xc2)
                    continuation = 1
                    state = .text
                    normal(byte, into: &output)
                }
            case let .string(osc, escaped):
                let c1Terminator = byte == 0x9c && (continuation == 0 || discardedC2)
                let cancelled = byte == 0x18 || byte == 0x1a
                if cancelled || c1Terminator || (osc && byte == 7) || (escaped && byte == 0x5c) {
                    if osc, !cancelled {
                        if escaped && byte == 0x5c { dropPayloadSuffix(0x1b) }
                        if c1Terminator && discardedC2 { dropPayloadSuffix(0xc2) }
                        if directoryPayload.starts(with: [0x37, 0x3b]) {
                            remoteDirectory = directoryOverflow ? nil : Self.decodeDirectory(directoryPayload.dropFirst(2))
                        } else if allowOsc52Write, !directoryOverflow, directoryPayload.starts(with: [0x35, 0x32, 0x3b]) {
                            if let decoded = Self.decodeSafeOsc52Write(directoryPayload.dropFirst(3)) {
                                pendingOsc52Text = decoded
                            }
                        } else if !directoryOverflow, Self.isSemanticMarker(directoryPayload) {
                            // Only bounded, option-free prompt markers reach the renderer. In
                            // particular, do not permit remote prompt mouse/cursor directives.
                            output += [0x1b, 0x5d]
                            output += directoryPayload
                            output.append(7)
                        }
                    }
                    directoryPayload.removeAll(keepingCapacity: true)
                    directoryOverflow = false
                    continuation = 0
                    discardedC2 = false
                    state = .text
                } else {
                    if osc { captureDirectoryByte(byte) }
                    continuation = nextContinuation(byte)
                    discardedC2 = byte == 0xc2
                    state = .string(osc: osc, escaped: byte == 0x1b)
                }
            }
        }
        return output
    }

    private mutating func captureDirectoryByte(_ byte: UInt8) {
        // OSC 7 can carry a bounded path; OSC 52 write (when opted in) is capped at 64 KiB; OSC 133 is <= 12 bytes.
        guard !directoryOverflow else { return }
        let count = directoryPayload.count
        if count == 0 {
            let allow5 = allowOsc52Write && byte == 0x35
            directoryOverflow = byte != 0x37 && byte != 0x31 && !allow5
        } else if directoryPayload.first == 0x37 {
            directoryOverflow = count == 1 ? byte != 0x3b : count >= 4098
        } else if directoryPayload.first == 0x35 {
            if count == 1 { directoryOverflow = byte != 0x32 }
            else if count == 2 { directoryOverflow = byte != 0x3b }
            else { directoryOverflow = count >= 88_000 }
        } else {
            let prefix: [UInt8] = [0x31, 0x33, 0x33, 0x3b]
            directoryOverflow = count >= 12 || (count < prefix.count && byte != prefix[count])
        }
        if !directoryOverflow { directoryPayload.append(byte) }
    }

    private static func decodeSafeOsc52Write(_ payload: ArraySlice<UInt8>) -> String? {
        guard let semi = payload.firstIndex(of: 0x3b) else { return nil }
        let b64Slice = payload[payload.index(after: semi)...]
        // Never respond to OSC 52 `?` clipboard read queries — write-only!
        guard !b64Slice.isEmpty, !(b64Slice.count == 1 && b64Slice.first == 0x3f) else { return nil }
        let cleaned = String(decoding: b64Slice, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != "?",
              let decodedData = Data(base64Encoded: cleaned, options: [.ignoreUnknownCharacters]),
              decodedData.count <= 64 * 1024,
              let text = String(data: decodedData, encoding: .utf8),
              !text.isEmpty else {
            return nil
        }
        return text
    }

    private static func isSemanticMarker(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= 5, bytes.starts(with: [0x31, 0x33, 0x33, 0x3b]) else { return false }
        switch bytes[4] {
        case 0x41, 0x42, 0x43: return bytes.count == 5 // A, B, C
        case 0x44: // D, optionally followed by a decimal exit status.
            return bytes.count == 5 || ((7...9).contains(bytes.count) && bytes[5] == 0x3b
                && bytes[6...].allSatisfy { (0x30...0x39).contains($0) })
        default: return false
        }
    }

    private mutating func dropPayloadSuffix(_ byte: UInt8) {
        if directoryPayload.last == byte { directoryPayload.removeLast() }
    }

    private static func decodeDirectory(_ bytes: ArraySlice<UInt8>) -> String? {
        guard let uri = String(bytes: bytes, encoding: .utf8), uri.hasPrefix("file://"),
              let components = URLComponents(string: uri), components.scheme == "file",
              components.query == nil, components.fragment == nil, components.user == nil,
              components.password == nil, components.port == nil,
              let path = components.percentEncodedPath.removingPercentEncoding, path.hasPrefix("/"),
              path.utf8.count <= 4096, !path.contains("\\"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              !path.unicodeScalars.contains(where: { scalar in
                  scalar.properties.generalCategory == .control ||
                      [0x061c, 0x200e, 0x200f].contains(scalar.value) || (0x2028...0x202e).contains(scalar.value) ||
                      (0x2066...0x2069).contains(scalar.value)
              }) else { return nil }
        return path
    }

    private mutating func normal(_ byte: UInt8, into output: inout [UInt8]) {
        // C1 control values can also be UTF-8 continuation bytes; only interpret them at a boundary.
        if continuation > 0 && (0x80...0xbf).contains(byte) {
            continuation -= 1
            output.append(byte)
            return
        }
        continuation = 0
        if byte == 0x1b { state = .escape }
        else if byte == 0xc2 { state = .utf8C2 }
        else if let osc = Self.stringKind(byte, sevenBit: false) { state = .string(osc: osc, escaped: false) }
        else {
            continuation = nextContinuation(byte)
            output.append(byte)
        }
    }

    private func nextContinuation(_ byte: UInt8) -> Int {
        switch byte {
        case 0x80...0xbf: max(0, continuation - 1)
        case 0xc2...0xdf: 1
        case 0xe0...0xef: 2
        case 0xf0...0xf4: 3
        default: 0
        }
    }

    private static func stringKind(_ byte: UInt8, sevenBit: Bool) -> Bool? {
        // M0 never passes OSC, DCS, APC, PM or SOS to the host renderer.
        switch (sevenBit, byte) {
        case (true, 0x5d), (false, 0x9d): true
        case (true, 0x50), (true, 0x5f), (true, 0x5e), (true, 0x58),
             (false, 0x90), (false, 0x9f), (false, 0x9e), (false, 0x98): false
        default: nil
        }
    }
}

enum TerminalPromptDirectory {
    /// Recognizes only a complete default Bash-style prompt ending at the cursor.
    /// The display is not authoritative: avoid interpreting, decoding or expanding its text.
    static func absolutePath(beforeCursor prefix: String, user: String) -> String? {
        let login = user.utf8
        let bytes = prefix.utf8
        guard !login.isEmpty, login.count <= 255, login.allSatisfy(isNameByte),
              bytes.count <= 4096 + 255 + 253 + 4,
              bytes.starts(with: login), bytes.dropFirst(login.count).first == 0x40,
              bytes.suffix(2).elementsEqual(user == "root" ? [0x23, 0x20] : [0x24, 0x20]) else { return nil }

        let hostAndPath = bytes.dropFirst(login.count + 1).dropLast(2)
        guard let colon = hostAndPath.firstIndex(of: 0x3a) else { return nil }
        let host = hostAndPath[..<colon]
        guard !host.isEmpty, host.count <= 253,
              host.split(separator: 0x2e, omittingEmptySubsequences: false).allSatisfy({ label in
                  guard let first = label.first, let last = label.last, label.count <= 63 else { return false }
                  return isAlphanumeric(first) && isAlphanumeric(last) && label.allSatisfy {
                      isAlphanumeric($0) || $0 == 0x2d
                  }
              }) else { return nil }

        let path = hostAndPath[hostAndPath.index(after: colon)...]
        guard path.first == 0x2f, path.count <= 4096 else { return nil }
        if path.count == 1 { return "/" }
        let components = path.dropFirst().split(separator: 0x2f, omittingEmptySubsequences: false)
        guard components.allSatisfy({ component in
            !component.isEmpty && !component.elementsEqual([0x2e]) && !component.elementsEqual([0x2e, 0x2e]) &&
                component.allSatisfy(isNameByte)
        }) else { return nil }
        return String(decoding: path, as: UTF8.self)
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        isAlphanumeric(byte) || byte == 0x2e || byte == 0x2d || byte == 0x5f // ., -, _
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5a, 0x61...0x7a: true
        default: false
        }
    }
}

enum TerminalCommandText {
    static func accepts(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespaces).isEmpty && text.utf8.count <= 4096
            && text.unicodeScalars.allSatisfy {
                switch $0.properties.generalCategory {
                case .control, .privateUse, .lineSeparator, .paragraphSeparator: false
                default: true
                }
            }
    }

    static func acceptsMultiline(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= 16_384
            && text.unicodeScalars.allSatisfy { scalar in
                if scalar.value == 10 || scalar.value == 13 || scalar.value == 9 { return true }
                switch scalar.properties.generalCategory {
                case .control, .privateUse, .lineSeparator, .paragraphSeparator: return false
                default: return true
                }
            }
    }
}

enum TerminalPastePolicy: Equatable {
    case rejected, confirm, direct

    static func decision(for text: String) -> Self {
        guard text.utf8.count <= 64 * 1024 else { return .rejected }
        var multiline = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 10, 13: multiline = true
            case 9: continue
            case 0..<32, 127...159: return .rejected
            default: continue
            }
        }
        return multiline ? .confirm : .direct
    }
}
