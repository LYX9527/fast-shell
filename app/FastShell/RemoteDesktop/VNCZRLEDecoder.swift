import Foundation
import zlib

/// Stateful RFC 6143 §7.7.6 ZRLE (Encoding 16) decoder for 32-bpp depth-24 little-endian BGRX framebuffers.
/// Maintains a continuous `zlib` inflate stream across all ZRLE rectangles within a VNC session.
final class VNCZRLEDecoder {
    private var stream = z_stream()
    private var initialized = false
    private static let maxUncompressedBytes = 32 * 1024 * 1024

    init() {
        let rc = inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        initialized = (rc == Z_OK)
    }

    deinit {
        if initialized {
            inflateEnd(&stream)
        }
    }

    /// Decodes a single ZRLE rectangle payload into row-major 32-bit `[B, G, R, 0xFF]` pixels (`width * height * 4` bytes).
    func decodeRectangle(compressed: Data, width: Int, height: Int) throws -> Data {
        guard initialized, width > 0, height > 0 else {
            throw RFBFailure.protocolViolation
        }
        let raw = try inflateContinuous(compressed)
        var reader = ByteReader(bytes: raw)
        var out = [UInt8](repeating: 255, count: width * height * 4)

        var ty = 0
        while ty < height {
            let th = min(64, height - ty)
            var tx = 0
            while tx < width {
                let tw = min(64, width - tx)
                try decodeTile(
                    reader: &reader,
                    output: &out,
                    rectWidth: width,
                    tx: tx,
                    ty: ty,
                    tw: tw,
                    th: th
                )
                tx += 64
            }
            ty += 64
        }
        return Data(out)
    }

    private func inflateContinuous(_ input: Data) throws -> [UInt8] {
        guard !input.isEmpty else { return [] }
        var output: [UInt8] = []
        output.reserveCapacity(min(Self.maxUncompressedBytes, input.count * 4))
        let chunkSize = 65_536
        var chunk = [UInt8](repeating: 0, count: chunkSize)

        try input.withUnsafeBytes { (inRaw: UnsafeRawBufferPointer) -> Void in
            guard let inBase = inRaw.bindMemory(to: Bytef.self).baseAddress else {
                throw RFBFailure.protocolViolation
            }
            stream.next_in = UnsafeMutablePointer(mutating: inBase)
            stream.avail_in = uInt(input.count)

            while stream.avail_in > 0 {
                let status: Int32 = chunk.withUnsafeMutableBufferPointer { outBuf in
                    stream.next_out = outBuf.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    return inflate(&stream, Z_SYNC_FLUSH)
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    guard output.count + produced <= Self.maxUncompressedBytes else {
                        throw RFBFailure.limit
                    }
                    output.append(contentsOf: chunk.prefix(produced))
                }
                if status == Z_STREAM_END {
                    break
                }
                if status != Z_OK && status != Z_BUF_ERROR {
                    throw RFBFailure.protocolViolation
                }
                if status == Z_BUF_ERROR && produced == 0 && stream.avail_in > 0 {
                    throw RFBFailure.protocolViolation
                }
            }
        }
        return output
    }

    private func decodeTile(
        reader: inout ByteReader,
        output: inout [UInt8],
        rectWidth: Int,
        tx: Int,
        ty: Int,
        tw: Int,
        th: Int
    ) throws {
        let subencoding = Int(try reader.readU8())
        let tilePixels = tw * th

        @inline(__always)
        func writePixel(_ idxInTile: Int, _ px: (UInt8, UInt8, UInt8)) {
            let lx = idxInTile % tw
            let ly = idxInTile / tw
            let dst = ((ty + ly) * rectWidth + (tx + lx)) * 4
            output[dst] = px.0
            output[dst + 1] = px.1
            output[dst + 2] = px.2
            output[dst + 3] = 255
        }

        if subencoding == 0 {
            // Raw CPIXEL (3 bytes B, G, R per pixel)
            for i in 0..<tilePixels {
                let px = try reader.readCPixel()
                writePixel(i, px)
            }
        } else if subencoding == 1 {
            // Solid single color tile
            let px = try reader.readCPixel()
            for i in 0..<tilePixels {
                writePixel(i, px)
            }
        } else if (2...16).contains(subencoding) {
            // Packed palette tile
            let paletteSize = subencoding
            var palette = [(UInt8, UInt8, UInt8)]()
            palette.reserveCapacity(paletteSize)
            for _ in 0..<paletteSize {
                palette.append(try reader.readCPixel())
            }
            let bitsPerPixel: Int = if paletteSize == 2 { 1 }
            else if paletteSize <= 4 { 2 }
            else { 4 }
            let mask = (1 << bitsPerPixel) - 1

            for ly in 0..<th {
                var shift = 0
                var currentByte = 0
                for lx in 0..<tw {
                    if shift == 0 {
                        currentByte = Int(try reader.readU8())
                        shift = 8
                    }
                    shift -= bitsPerPixel
                    let index = (currentByte >> shift) & mask
                    guard index < palette.count else { throw RFBFailure.protocolViolation }
                    let px = palette[index]
                    let dst = ((ty + ly) * rectWidth + (tx + lx)) * 4
                    output[dst] = px.0
                    output[dst + 1] = px.1
                    output[dst + 2] = px.2
                    output[dst + 3] = 255
                }
            }
        } else if subencoding == 128 {
            // Plain RLE
            var i = 0
            while i < tilePixels {
                let px = try reader.readCPixel()
                let runLen = try reader.readRunLength()
                guard i + runLen <= tilePixels else { throw RFBFailure.protocolViolation }
                for _ in 0..<runLen {
                    writePixel(i, px)
                    i += 1
                }
            }
        } else if (130...255).contains(subencoding) {
            // Palette RLE
            let paletteSize = subencoding - 128
            var palette = [(UInt8, UInt8, UInt8)]()
            palette.reserveCapacity(paletteSize)
            for _ in 0..<paletteSize {
                palette.append(try reader.readCPixel())
            }
            var i = 0
            while i < tilePixels {
                let code = Int(try reader.readU8())
                let paletteIdx = code & 0x7f
                guard paletteIdx < palette.count else { throw RFBFailure.protocolViolation }
                let px = palette[paletteIdx]
                let runLen = (code & 0x80) != 0 ? try reader.readRunLength() : 1
                guard i + runLen <= tilePixels else { throw RFBFailure.protocolViolation }
                for _ in 0..<runLen {
                    writePixel(i, px)
                    i += 1
                }
            }
        } else {
            throw RFBFailure.protocolViolation
        }
    }

    private struct ByteReader {
        let bytes: [UInt8]
        var offset: Int = 0

        mutating func readU8() throws -> UInt8 {
            guard offset < bytes.count else { throw RFBFailure.protocolViolation }
            let b = bytes[offset]
            offset += 1
            return b
        }

        mutating func readCPixel() throws -> (UInt8, UInt8, UInt8) {
            guard offset + 3 <= bytes.count else { throw RFBFailure.protocolViolation }
            let b = bytes[offset]
            let g = bytes[offset + 1]
            let r = bytes[offset + 2]
            offset += 3
            return (b, g, r)
        }

        mutating func readRunLength() throws -> Int {
            var length = 1
            while true {
                let b = Int(try readU8())
                length += b
                if length > 64 * 64 { throw RFBFailure.protocolViolation }
                if b < 255 { break }
            }
            return length
        }
    }
}
