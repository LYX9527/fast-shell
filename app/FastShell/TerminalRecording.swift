import Foundation

/// Renderer output only. Nothing is written to disk until the user exports it.
struct TerminalRecording: Sendable {
    struct Frame: Sendable {
        let time: UInt32
        var bytes: Data
    }

    enum FormatError: Error { case invalid }
    static let byteLimit = 8 * 1024 * 1024
    static let frameLimit = 32_768
    static let frameSize = 64 * 1024
    static let durationLimit: UInt32 = 7_200_000
    static let fileLimit = byteLimit + frameLimit * 8 + 17
    private static let magic = Data("FSREPLAY1".utf8)
    private(set) var frames: [Frame] = []
    private(set) var truncated = false
    private(set) var byteCount = 0
    let rows: UInt16
    let columns: UInt16

    init(rows: UInt16 = 24, columns: UInt16 = 80) {
        self.rows = min(512, max(1, rows))
        self.columns = min(512, max(1, columns))
    }

    mutating func append(_ bytes: [UInt8], at time: UInt32) {
        guard !truncated, !bytes.isEmpty else { return }
        guard time <= Self.durationLimit else { truncated = true; return }
        let allowed = min(bytes.count, Self.byteLimit - byteCount)
        var offset = 0
        while offset < allowed {
            let last = frames.count - 1
            if last >= 0, time >= frames[last].time, time - frames[last].time < 32, frames[last].bytes.count < Self.frameSize {
                let count = min(allowed - offset, Self.frameSize - frames[last].bytes.count)
                frames[last].bytes.append(contentsOf: bytes[offset..<offset + count])
                offset += count
            } else {
                guard frames.count < Self.frameLimit else { break }
                let count = min(allowed - offset, Self.frameSize)
                frames.append(Frame(time: max(frames.last?.time ?? 0, time), bytes: Data(bytes[offset..<offset + count])))
                offset += count
            }
        }
        byteCount += offset
        if offset != bytes.count { truncated = true }
    }

    func encoded() -> Data {
        var data = Self.magic
        func push(_ value: UInt32) {
            var stored = value.bigEndian
            withUnsafeBytes(of: &stored) { data.append(contentsOf: $0) }
        }
        push(UInt32(columns) << 16 | UInt32(rows))
        push(UInt32(frames.count) | (truncated ? 0x8000_0000 : 0))
        for frame in frames {
            push(frame.time)
            push(UInt32(frame.bytes.count))
            data.append(frame.bytes)
        }
        return data
    }

    static func read(from url: URL) throws -> TerminalRecording {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= fileLimit else { throw FormatError.invalid }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: fileLimit + 1) ?? Data()
        return try decode(data)
    }

    static func decode(_ data: Data) throws -> TerminalRecording {
        guard data.count <= fileLimit, data.starts(with: magic) else { throw FormatError.invalid }
        var cursor = data.startIndex + magic.count
        func pull() throws -> UInt32 {
            guard cursor <= data.endIndex - 4 else { throw FormatError.invalid }
            let value = data[cursor..<cursor + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            cursor += 4
            return value
        }
        let dimensions = try pull()
        let columns = UInt16(dimensions >> 16), rows = UInt16(truncatingIfNeeded: dimensions)
        let flags = try pull()
        let count = Int(flags & 0x7fff_ffff)
        guard (1...512).contains(columns), (1...512).contains(rows), (1...frameLimit).contains(count) else { throw FormatError.invalid }
        var recording = TerminalRecording(rows: rows, columns: columns)
        recording.truncated = flags & 0x8000_0000 != 0
        var previous: UInt32 = 0
        for _ in 0..<count {
            let timestamp = try pull(), size = Int(try pull())
            guard (previous...durationLimit).contains(timestamp), (1...frameSize).contains(size), size <= data.endIndex - cursor,
                  size <= byteLimit - recording.byteCount else { throw FormatError.invalid }
            recording.frames.append(Frame(time: timestamp, bytes: data.subdata(in: cursor..<cursor + size)))
            cursor += size
            recording.byteCount += size
            previous = timestamp
        }
        guard cursor == data.endIndex else { throw FormatError.invalid }
        return recording
    }
}
