import CryptoKit
import Darwin
import Foundation

/// Bounded, synchronous file I/O; call from a background task. The caller owns the destination
/// and should discard its partial contents on failure or cancellation.
enum SFTPTextCodec: Sendable {
    case utf8(bom: Bool)
    case utf16LE(bom: Bool), utf16BE(bom: Bool)
    case utf32LE(bom: Bool), utf32BE(bom: Bool)
    case gb18030, big5, shiftJIS, windows1252

    func label(locale: Locale? = nil) -> String {
        guard !bomBytes.isEmpty else { return name }
        let resource: LocalizedStringResource = "\(name) (BOM)"
        if let locale { return WorkbenchLocalization.string(resource, locale: locale) }
        return WorkbenchLocalization.string(resource)
    }

    /// Only the first 64 KiB are probed. A positive result is provisional until `decode`
    /// validates the entire file. ASCII and overlapping Unicode/legacy byte sequences cannot
    /// always be distinguished; prefer UTF-8 and rank reversible legacy interpretations.
    static func detect(_ prefix: Data, complete: Bool) throws -> Self {
        try Task.checkCancellation()
        let sample = prefix.prefix(chunkSize)
        let atEOF = complete && sample.count == prefix.count
        guard !hasBinaryMagic(sample) else { throw SFTPTextCodecError.binary }

        // UTF-32LE shares the first two bytes of its BOM with UTF-16LE.
        for codec: Self in [.utf32LE(bom: true), .utf32BE(bom: true), .utf8(bom: true),
                            .utf16LE(bom: true), .utf16BE(bom: true)] {
            if sample.starts(with: codec.bomBytes) {
                _ = try codec.probe(sample.dropFirst(codec.bomBytes.count), complete: atEOF)
                return codec
            }
        }

        // Require a repeated, aligned NUL pattern before guessing BOM-less UTF-16/32.
        // These guesses deliberately miss short files and many scripts without a zero lane.
        if sample.contains(0) {
            for group: [Self] in [[.utf32LE(bom: false), .utf32BE(bom: false)],
                                  [.utf16LE(bom: false), .utf16BE(bom: false)]] {
                let matches = try group.filter { codec in
                    try Task.checkCancellation()
                    guard codec.hasUnicodeLanePattern(sample) else { return false }
                    return (try? codec.probe(sample, complete: atEOF)) != nil
                }
                if matches.count == 1 { return matches[0] }
                if !matches.isEmpty { break }
            }
            throw SFTPTextCodecError.binary
        }
        guard !sample.contains(where: isASCIIControl) else { throw SFTPTextCodecError.binary }

        let utf8 = try Iconv(from: utf8Name, to: utf8Name)
        do {
            let result = try utf8.convert(sample, complete: atEOF)
            var atStart = true
            try validateText(result.output, atStart: &atStart)
            return .utf8(bom: false)
        } catch SFTPTextCodecError.invalid {
            // Only malformed UTF-8 warrants trying legacy. Do not reinterpret controls.
        }

        var best: (codec: Self, score: Int)?
        for codec: Self in [.shiftJIS, .gb18030, .big5, .windows1252] {
            try Task.checkCancellation()
            guard let decoded = try? codec.probe(sample, complete: atEOF) else { continue }
            let score = codec.legacyScore(decoded)
            if score > (best?.score ?? Int.min) { best = (codec, score) }
        }
        guard let best else { throw SFTPTextCodecError.unknown }
        return best.codec
    }

    /// Decode to BOM-free UTF-8 and hash the original bytes, including any BOM.
    func decode(source: URL, to destination: FileHandle) throws -> String {
        try Task.checkCancellation()
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let converter = try Iconv(from: name, to: Self.utf8Name)
        let inverse = try inverseIfLegacy(from: Self.utf8Name, to: name)
        var digest = SHA256()
        let bom = bomBytes
        if !bom.isEmpty {
            var beginning = Data()
            while beginning.count < bom.count {
                try Task.checkCancellation()
                guard let bytes = try input.read(upToCount: bom.count - beginning.count), !bytes.isEmpty else {
                    throw SFTPTextCodecError.bomMismatch
                }
                beginning.append(bytes)
            }
            guard beginning.elementsEqual(bom) else { throw SFTPTextCodecError.bomMismatch }
            digest.update(data: beginning)
        }

        var atStart = true
        try Self.stream(input, onRead: { digest.update(data: $0) }) { bytes, complete in
            let result = try converter.convert(bytes, complete: complete)
            try Self.validateText(result.output, atStart: &atStart)
            if let inverse {
                // Reject legacy aliases that would silently change bytes on an unedited save.
                try Self.requireRoundTrip(inverse, result.output, original: bytes.prefix(result.consumed),
                                          failure: .notExact(self))
            }
            try Task.checkCancellation()
            if !result.output.isEmpty { try destination.write(contentsOf: result.output) }
            return result.consumed
        }
        return digest.finalize().map { String(format: "%02x", Int($0)) }.joined()
    }

    /// Encode a BOM-free UTF-8 draft. Characters not exactly representable cause an error.
    func encode(source: URL, to destination: FileHandle) throws {
        try Task.checkCancellation()
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let validator = try Iconv(from: Self.utf8Name, to: Self.utf8Name)
        let encoder = name == Self.utf8Name ? nil : try Iconv(from: Self.utf8Name, to: name)
        let inverse = try inverseIfLegacy(from: name, to: Self.utf8Name)
        let bom = bomBytes
        if !bom.isEmpty { try destination.write(contentsOf: Data(bom)) }

        var atStart = true
        try Self.stream(input) { bytes, complete in
            let result = try validator.convert(bytes, complete: complete)
            try Self.validateText(result.output, atStart: &atStart)
            let output: Data
            if let encoder {
                output = try encoder.convert(result.output, complete: true, failure: .notExact(self)).output
            } else {
                output = result.output
            }
            if let inverse {
                try Self.requireRoundTrip(inverse, output, original: result.output, failure: .notExact(self))
            }
            try Task.checkCancellation()
            if !output.isEmpty { try destination.write(contentsOf: output) }
            return result.consumed
        }
    }

    private static let chunkSize = 64 * 1024
    private static let utf8Name = "UTF-8"
    private static let utf8BOM: [UInt8] = [0xEF, 0xBB, 0xBF]

    private var name: String {
        switch self {
        case .utf8: Self.utf8Name
        case .utf16LE: "UTF-16LE"
        case .utf16BE: "UTF-16BE"
        case .utf32LE: "UTF-32LE"
        case .utf32BE: "UTF-32BE"
        case .gb18030: "GB18030"
        case .big5: "Big5"
        case .shiftJIS: "Shift_JIS"
        case .windows1252: "Windows-1252"
        }
    }

    private var bomBytes: [UInt8] {
        switch self {
        case .utf8(true): Self.utf8BOM
        case .utf16LE(true): [0xFF, 0xFE]
        case .utf16BE(true): [0xFE, 0xFF]
        case .utf32LE(true): [0xFF, 0xFE, 0, 0]
        case .utf32BE(true): [0, 0, 0xFE, 0xFF]
        default: []
        }
    }

    private func inverseIfLegacy(from: String, to: String) throws -> Iconv? {
        switch self {
        case .gb18030, .big5, .shiftJIS, .windows1252: try Iconv(from: from, to: to)
        default: nil
        }
    }

    private func probe(_ sample: Data, complete: Bool) throws -> Data {
        let result = try Iconv(from: name, to: Self.utf8Name).convert(sample, complete: complete)
        var atStart = true
        try Self.validateText(result.output, atStart: &atStart)
        if let inverse = try inverseIfLegacy(from: Self.utf8Name, to: name) {
            try Self.requireRoundTrip(inverse, result.output, original: sample.prefix(result.consumed),
                                      failure: .notExact(self))
        }
        return result.output
    }

    private static func stream(_ input: FileHandle, onRead: (Data) -> Void = { _ in },
                               process: (Data, Bool) throws -> Int) throws {
        var carry = Data()
        while true {
            // A long-running task need not drain Foundation's autoreleased I/O buffers.
            let didRead = try autoreleasepool {
                try Task.checkCancellation()
                guard let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty else {
                    if !carry.isEmpty { _ = try process(carry, true) }
                    return false
                }
                onRead(chunk)
                if carry.isEmpty { carry = chunk } else { carry.append(chunk) }
                let consumed = try process(carry, false)
                // Copy at most three bytes; don't retain the entire previous chunk via a slice.
                carry = Data(carry.dropFirst(consumed))
                return true
            }
            if !didRead { break }
        }
        try Task.checkCancellation()
    }

    private static func requireRoundTrip(_ converter: Iconv, _ converted: Data, original: Data,
                                         failure: SFTPTextCodecError) throws {
        let reversed = try converter.convert(converted, complete: true, failure: failure).output
        guard reversed.elementsEqual(original) else { throw failure }
    }

    private static func isASCIIControl(_ byte: UInt8) -> Bool {
        (byte < 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D) || byte == 0x7F
    }

    private static func validateText(_ data: Data, atStart: inout Bool) throws {
        if atStart && !data.isEmpty {
            // A second leading U+FEFF cannot be distinguished from a BOM in the draft format.
            guard !data.starts(with: utf8BOM) else { throw SFTPTextCodecError.leadingBOM }
            atStart = false
        }
        // Darwin iconv can produce historical (non-RFC 3629) UTF-8 for out-of-range
        // code points. Validate complete scalars ourselves while checking controls.
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var i = 0
            while i < bytes.count {
                let first = bytes[i]
                if first < 0x80 {
                    guard !isASCIIControl(first) else { throw SFTPTextCodecError.binary }
                    i += 1
                    continue
                }
                let length = utf8Length(first)
                guard length > 0, length <= bytes.count - i else { throw SFTPTextCodecError.invalid(utf8Name) }
                for offset in 1..<length {
                    guard isUTF8Continuation(bytes[i + offset], first: first, offset: offset) else {
                        throw SFTPTextCodecError.invalid(utf8Name)
                    }
                }
                // U+0080–U+009F, not raw continuation bytes in other scalars.
                if first == 0xC2 && bytes[i + 1] <= 0x9F { throw SFTPTextCodecError.binary }
                i += length
            }
        }
    }

    private static func utf8Length(_ first: UInt8) -> Int {
        switch first {
        case 0xC2...0xDF: 2
        case 0xE0...0xEF: 3
        case 0xF0...0xF4: 4
        default: 0
        }
    }

    private static func isUTF8Continuation(_ byte: UInt8, first: UInt8, offset: Int) -> Bool {
        guard (0x80...0xBF).contains(byte) else { return false }
        guard offset == 1 else { return true }
        switch first {
        case 0xE0: return byte >= 0xA0 // No overlong sequence.
        case 0xED: return byte <= 0x9F // No surrogate.
        case 0xF0: return byte >= 0x90
        case 0xF4: return byte <= 0x8F // At most U+10FFFF.
        default: return true
        }
    }

    private static let binaryMagic: [[UInt8]] = [
        [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], // PNG
        [0xFF, 0xD8, 0xFF], [0x49, 0x49, 0x2A, 0], [0x4D, 0x4D, 0, 0x2A], // JPEG, TIFF
        Array("GIF87a".utf8), Array("GIF89a".utf8), Array("%PDF-".utf8),
        [0x50, 0x4B, 3, 4], [0x50, 0x4B, 5, 6], [0x50, 0x4B, 7, 8], // ZIP
        [0x1F, 0x8B], [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0], [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C],
        [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07], [0x28, 0xB5, 0x2F, 0xFD], // RAR, Zstandard
        [0x7F, 0x45, 0x4C, 0x46], [0xCA, 0xFE, 0xBA, 0xBE], // ELF, Java class / Mach-O fat
        [0xCF, 0xFA, 0xED, 0xFE], [0xFE, 0xED, 0xFA, 0xCF], // Mach-O 64
        Array("SQLite format 3\0".utf8),
    ]

    private static func hasBinaryMagic(_ data: Data) -> Bool {
        if binaryMagic.contains(where: { data.starts(with: $0) }) { return true }
        guard data.count >= 12, data.starts(with: "RIFF".utf8) else { return false }
        let form = data.dropFirst(8)
        return ["WAVE", "AVI ", "WEBP"].contains { form.starts(with: $0.utf8) }
    }

    private func hasUnicodeLanePattern(_ sample: Data) -> Bool {
        let width: Int
        let littleEndian: Bool
        switch self {
        case .utf16LE: (width, littleEndian) = (2, true)
        case .utf16BE: (width, littleEndian) = (2, false)
        case .utf32LE: (width, littleEndian) = (4, true)
        case .utf32BE: (width, littleEndian) = (4, false)
        default: return false
        }
        return sample.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let groups = bytes.count / width
            guard groups >= 4 else { return false }
            var highZeros = 0
            var lowZeros = 0
            for i in stride(from: 0, to: groups * width, by: width) {
                let low = i + (littleEndian ? 0 : width - 1)
                let high = i + (littleEndian ? width - 1 : 0)
                if bytes[low] == 0 { lowZeros += 1 }
                if bytes[high] == 0 && (width == 2 || bytes[high + (littleEndian ? -1 : 1)] <= 0x10) {
                    highZeros += 1
                }
            }
            if width == 4 {
                return highZeros == groups
            }
            return highZeros * 3 >= groups * 2 && lowZeros * 4 <= groups
        }
    }

    private func legacyScore(_ utf8: Data) -> Int {
        // Conversion has already validated UTF-8, so decoding the bounded probe is lossless.
        let scalars = String(decoding: utf8, as: UTF8.self).unicodeScalars
        var score = 0
        let isJapanese = if case .shiftJIS = self { true } else { false }
        for i in scalars.indices {
            let scalar = scalars[i].value
            switch self {
            case .windows1252:
                if scalar >= 0x80 {
                    // Isolated ASCII letters can also be trail bytes in Big5 or GB18030.
                    let before = scalars[..<i].suffix(2)
                    let after = scalars[scalars.index(after: i)...].prefix(2)
                    let followsWord = before.count == 2 && before.allSatisfy { Self.isASCIILetter($0.value) }
                    let precedesWord = after.count == 2 && after.allSatisfy { Self.isASCIILetter($0.value) }
                    score += CharacterSet.letters.contains(scalars[i]) && (followsWord || precedesWord) ? 8 : 1
                }
            default:
                switch scalar {
                case 0x3041...0x30FE: score += isJapanese ? 9 : -2
                case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF: score += 5
                case 0xFF66...0xFF9F: score += isJapanese ? 1 : -1
                case 0xE000...0xF8FF, 0xF0000...0xFFFFD, 0x100000...0x10FFFD: score -= 8
                case 0x10000...0x10FFFF: score += 9 // GB18030 four-byte code points
                default: break
                }
            }
        }
        return score
    }

    private static func isASCIILetter(_ value: UInt32) -> Bool {
        (0x41...0x5A).contains(value) || (0x61...0x7A).contains(value)
    }

    private final class Iconv {
        private let descriptor: iconv_t
        private let source: String

        init(from: String, to: String) throws {
            guard let descriptor = iconv_open(to, from), Int(bitPattern: descriptor) != -1 else {
                throw SFTPTextCodecError.unavailable(from + " → " + to)
            }
            self.descriptor = descriptor
            source = from
        }

        deinit { iconv_close(descriptor) }

        // The supported encodings have no shift state or flush bytes. Keep the descriptor
        // across chunks and re-submit only the unconsumed suffix when iconv reports EINVAL.
        func convert(_ input: Data, complete: Bool, failure: SFTPTextCodecError? = nil) throws
            -> (output: Data, consumed: Int) {
            guard !input.isEmpty else { return (Data(), 0) }
            let capacity = input.count * 4 // At most four output bytes per input byte in these encodings.
            var output = Data(count: capacity)
            var left = input.count
            var outLeft = capacity
            let (status, error) = input.withUnsafeBytes { (inputBytes: UnsafeRawBufferPointer) in
                output.withUnsafeMutableBytes { (outputBytes: UnsafeMutableRawBufferPointer) in
                    let inputPointer = inputBytes.baseAddress!.assumingMemoryBound(to: CChar.self)
                    var inp: UnsafeMutablePointer<CChar>? = UnsafeMutablePointer(mutating: inputPointer)
                    var out: UnsafeMutablePointer<CChar>? = outputBytes.baseAddress!.assumingMemoryBound(to: CChar.self)
                    let status = iconv(descriptor, &inp, &left, &out, &outLeft)
                    return (status, errno)
                }
            }
            if status != 0 {
                guard status == -1, error == EINVAL, !complete, (1...3).contains(left),
                      source != SFTPTextCodec.utf8Name || Self.isPartialUTF8(input.suffix(left)) else {
                    throw failure ?? SFTPTextCodecError.invalid(source)
                }
            }
            output.removeLast(outLeft)
            return (output, input.count - left)
        }

        // iconv may report EINVAL before checking all supplied bytes of a short UTF-8
        // sequence. Only defer a tail that can actually be completed into a scalar.
        private static func isPartialUTF8(_ suffix: Data) -> Bool {
            guard let first = suffix.first else { return false }
            guard suffix.count < SFTPTextCodec.utf8Length(first) else { return false }
            return suffix.dropFirst().enumerated().allSatisfy { offset, byte in
                SFTPTextCodec.isUTF8Continuation(byte, first: first, offset: offset + 1)
            }
        }
    }
}

enum SFTPTextCodecError: LocalizedError {
    case binary, unknown, bomMismatch, leadingBOM
    case invalid(String), notExact(SFTPTextCodec), unavailable(String)

    var errorDescription: String? { WorkbenchLocalization.string(localizedResource) }

    var localizedResource: LocalizedStringResource {
        switch self {
        case .binary: "文件包含二进制标记或不允许的控制字符，无法作为文本打开。"
        case .unknown: "无法识别文件的文本编码。"
        case .bomMismatch: "文件的字节顺序标记（BOM）与检测结果不符。"
        case .leadingBOM: "文本内容不能以 U+FEFF 开头，否则会被识别为字节顺序标记（BOM）。"
        case .invalid(let name): "文件包含无效或不完整的 \(name) 编码序列。"
        case .notExact(let codec): "文本无法在 \(codec.label()) 与 UTF-8 之间无损转换。"
        case .unavailable(let pair): "系统不支持此文本编码转换：\(pair)。"
        }
    }
}
