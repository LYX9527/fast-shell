import CryptoKit
import Darwin
import Foundation

/// The original UTF-8 stream and its fixed-size index live on disk. The editor holds only
/// one short segment and small metadata for the segments the user has changed.
struct SFTPTextBacking: Sendable {
    static let probeSize = 64 * 1024
    static let segmentSize = 2 * 1024 * 1024
    private static let ioSize = 128 * 1024

    struct Segment: Sendable {
        let index: Int
        let offset: UInt64
        let length: Int
        let firstLine: Int
        let breaks: Int
        let continued: Bool
    }

    struct Page: Sendable {
        let segment: Segment
        let text: String
    }

    struct Patch: Sendable {
        let segment: Segment
        let url: URL
        let lineDelta: Int
        let endsAtBreak: Bool
        let isEmpty: Bool
    }

    struct Draft: Sendable {
        let url: URL
        let digest: String?
        let encodingError: SFTPTextCodecError?
    }

    struct Issue: LocalizedError {
        let message: LocalizedStringResource
        var errorDescription: String? { WorkbenchLocalization.string(message) }
    }

    let directory: URL
    let codec: SFTPTextCodec
    let baseline: String
    let pageCount: Int
    let lineCount: Int
    private let source: URL
    private let index: URL
    private let usesCRLF: Bool
    private let length: UInt64

    static func build(in directory: URL, original: URL, codec: SFTPTextCodec) throws -> Self {
        let source = directory.appendingPathComponent("decoded")
        let index = directory.appendingPathComponent("segments")
        let decoded = try privateOutput(source)
        let baseline: String
        do {
            baseline = try codec.decode(source: original, to: decoded)
            try decoded.close()
        } catch { try? decoded.close(); throw error }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let indexed = try privateOutput(index)
        defer { try? indexed.close() }
        var offset: UInt64 = 0
        var pageCount = 0, line = 1, crlf = 0
        var continued = false
        while true {
            try Task.checkCancellation()
            let hasMore = try autoreleasepool { () throws -> Bool in
                try input.seek(toOffset: offset)
                let sample = try input.read(upToCount: segmentSize + 4) ?? Data()
                if sample.isEmpty && pageCount != 0 { return false }
                let features = segmentFeatures(sample)
                let segment = Segment(index: pageCount, offset: offset, length: features.end,
                                      firstLine: line, breaks: features.breaks, continued: continued)
                try indexed.write(contentsOf: record(segment))
                line += features.breaks
                crlf += features.crlf
                continued = !features.endsAtBreak
                pageCount += 1
                offset += UInt64(features.end)
                return sample.count > segmentSize
            }
            if !hasMore { break }
        }
        // The downloaded raw file is no longer needed; the digest represents its exact bytes.
        try? FileManager.default.removeItem(at: original)
        return Self(directory: directory, codec: codec, baseline: baseline, pageCount: pageCount,
                    lineCount: line, source: source, index: index, usesCRLF: crlf > 0 && crlf == line - 1, length: offset)
    }

    func page(_ number: Int, patched: Patch? = nil) throws -> Page {
        try Task.checkCancellation()
        guard (0..<pageCount).contains(number) else { throw Issue(message: "找不到编辑段落。") }
        let segment: Segment
        let data: Data
        if let patched {
            segment = patched.segment
            data = try Data(contentsOf: patched.url)
        } else {
            let indexed = try FileHandle(forReadingFrom: index)
            defer { try? indexed.close() }
            try indexed.seek(toOffset: UInt64(number) * UInt64(Self.recordSize))
            let encoded = try indexed.read(upToCount: Self.recordSize) ?? Data()
            guard encoded.count == Self.recordSize else { throw Issue(message: "无法读取文件段落索引。") }
            segment = Self.segment(encoded, at: number)
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            try input.seek(toOffset: segment.offset)
            data = try input.read(upToCount: segment.length) ?? Data()
            guard data.count == segment.length else { throw Issue(message: "本机编辑副本不完整。") }
        }
        guard let text = String(data: data, encoding: .utf8) else { throw Issue(message: "本机编辑副本已损坏。") }
        return Page(segment: segment, text: usesCRLF ? text.replacingOccurrences(of: "\r\n", with: "\n") : text)
    }

    func patch(_ page: Page, text: String) throws -> Patch {
        let segment = page.segment
        let url = directory.appendingPathComponent("patch-\(segment.index)")
        let serialized: String
        if usesCRLF {
            serialized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
        } else { serialized = text }
        try Self.atomicWrite(to: url, flush: false) { file in
            try file.write(contentsOf: Data(serialized.utf8))
        }
        let lines = SFTPTextLines(serialized)
        let breaks = lines.starts.count - 1
        return Patch(segment: segment, url: url, lineDelta: breaks - segment.breaks,
                     endsAtBreak: breaks > 0 && lines.starts.last == lines.length, isEmpty: serialized.isEmpty)
    }

    /// Stream untouched ranges and changed segments into a staging file. Re-encode without
    /// buffering the document, then sync and atomically replace the private local recovery copy.
    func saveDraft(patches: [Patch], to target: URL) throws -> Draft {
        let assembled = directory.appendingPathComponent("assembling-\(UUID().uuidString)")
        let output = try Self.privateOutput(assembled)
        defer { try? output.close(); try? FileManager.default.removeItem(at: assembled) }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        var cursor: UInt64 = 0
        for patch in patches.sorted(by: { $0.segment.index < $1.segment.index }) {
            try autoreleasepool {
                try Task.checkCancellation()
                let segment = patch.segment
                guard segment.offset >= cursor, segment.offset + UInt64(segment.length) <= length else {
                    throw Issue(message: "编辑段落索引不一致，未上传文件。")
                }
                try Self.copy(input, to: output, count: segment.offset - cursor)
                let changed = try FileHandle(forReadingFrom: patch.url)
                defer { try? changed.close() }
                try Self.copy(changed, to: output, count: nil)
                cursor = segment.offset + UInt64(segment.length)
                try input.seek(toOffset: cursor)
            }
        }
        try Self.copy(input, to: output, count: length - cursor)
        try output.close()
        // Hash the actual staged bytes before publication. If encoding or hashing fails, an
        // existing recovery copy is still intact.
        do {
            let digest = try Self.atomicWrite(to: target, flush: true) { file, staged in
                try codec.encode(source: assembled, to: file)
                return try Self.digest(staged)
            }
            return Draft(url: target, digest: digest, encodingError: nil)
        } catch let error as SFTPTextCodecError {
            // Never upload a lossy conversion, but retain the exact edited Unicode as a draft.
            try Self.atomicWrite(to: target, flush: true) { file in
                let input = try FileHandle(forReadingFrom: assembled)
                defer { try? input.close() }
                try Self.copy(input, to: file, count: nil)
            }
            return Draft(url: target, digest: nil, encodingError: error)
        }
    }

    private static func digest(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while true {
            try Task.checkCancellation()
            let hasMore = try autoreleasepool { () throws -> Bool in
                guard let bytes = try file.read(upToCount: ioSize), !bytes.isEmpty else { return false }
                hash.update(data: bytes)
                return true
            }
            if !hasMore { break }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func copy(_ input: FileHandle, to output: FileHandle, count: UInt64?) throws {
        var remaining = count
        while remaining != 0 {
            try Task.checkCancellation()
            let hasMore = try autoreleasepool { () throws -> Bool in
                let request = remaining.map { Int(min(UInt64(ioSize), $0)) } ?? ioSize
                guard let bytes = try input.read(upToCount: request), !bytes.isEmpty else {
                    if remaining != nil { throw Issue(message: "无法完整读取本机编辑副本。") }
                    return false
                }
                try output.write(contentsOf: bytes)
                if let n = remaining { remaining = n - UInt64(bytes.count) }
                return true
            }
            if !hasMore { break }
        }
    }

    static func privateOutput(_ url: URL) throws -> FileHandle {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw Issue(message: "无法写入私有编辑目录，请检查磁盘空间和权限。") }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func atomicWrite(to url: URL, flush: Bool, _ write: (FileHandle) throws -> Void) throws {
        try atomicWrite(to: url, flush: flush) { file, _ in try write(file) }
    }

    private static func atomicWrite<T>(to url: URL, flush: Bool, _ write: (FileHandle, URL) throws -> T) throws -> T {
        let stage = url.deletingLastPathComponent().appendingPathComponent(".writing-\(UUID().uuidString)")
        let output = try privateOutput(stage)
        defer { try? output.close(); _ = Darwin.unlink(stage.path) }
        let result = try write(output, stage)
        if flush { try output.synchronize() }
        try output.close()
        guard Darwin.rename(stage.path, url.path) == 0 else { throw Issue(message: "无法发布本地草稿。") }
        return result
    }

    private static let recordSize = 40
    private static func record(_ segment: Segment) -> Data {
        var bytes = Data(capacity: recordSize)
        for field in [segment.offset, UInt64(segment.length), UInt64(segment.firstLine), UInt64(segment.breaks), segment.continued ? 1 : 0] {
            withUnsafeBytes(of: field.bigEndian) { bytes.append(contentsOf: $0) }
        }
        return bytes
    }

    private static func segment(_ record: Data, at index: Int) -> Segment {
        func field(_ i: Int) -> UInt64 {
            record[(i * 8)..<(i * 8 + 8)].reduce(0) { ($0 << 8) | UInt64($1) }
        }
        return Segment(index: index, offset: field(0), length: Int(field(1)), firstLine: Int(field(2)),
                       breaks: Int(field(3)), continued: field(4) != 0)
    }

    private static func segmentFeatures(_ data: Data) -> (end: Int, breaks: Int, crlf: Int, endsAtBreak: Bool) {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> (end: Int, breaks: Int, crlf: Int, endsAtBreak: Bool) in
            let n = bytes.count
            let limit = min(n, segmentSize)
            var safeEnd = limit
            if n > limit {
                // Stop at a Unicode scalar boundary, never between the two bytes of CRLF.
                while safeEnd > 0 && (bytes[safeEnd] & 0xc0) == 0x80 { safeEnd -= 1 }
                if safeEnd > 0, bytes[safeEnd - 1] == 13, bytes[safeEnd] == 10 { safeEnd -= 1 }
            }
            var offset = 0, lastBreak = 0, breaks = 0, pairs = 0
            while offset < safeEnd {
                switch bytes[offset] {
                case 13:
                    if offset + 1 < safeEnd && bytes[offset + 1] == 10 { offset += 1; pairs += 1 }
                case 10: break
                case 0xe2 where offset + 2 < safeEnd && bytes[offset + 1] == 0x80 && (bytes[offset + 2] == 0xa8 || bytes[offset + 2] == 0xa9):
                    offset += 2
                default:
                    offset += 1
                    continue
                }
                offset += 1
                breaks += 1
                lastBreak = offset
            }
            let end = n > limit && lastBreak >= segmentSize * 3 / 4 ? lastBreak : safeEnd
            return (end, breaks, pairs, lastBreak == end && breaks != 0)
        }
    }
}
