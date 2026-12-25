import Foundation
import zlib

/// Pure-Swift Apache Parquet footer & PLAIN/GZIP data-page decoder for standalone zero-dependency Parquet inspection.
enum ParquetPlainDecoder {
    static func decode(_ data: Data) throws -> ([String], [[String?]]) {
        let footerLenOffset = data.count - 8
        let footerLen = Int(UInt32(littleEndian: data[footerLenOffset..<(footerLenOffset + 4)].withUnsafeBytes { $0.load(as: UInt32.self) }))
        let footerStart = footerLenOffset - footerLen
        guard footerLen > 0, footerStart >= 4 else {
            throw DatabaseFileSQLEngine.EngineError(message: WorkbenchLocalization.string("Parquet Footer 元数据长度无效。"))
        }
        let footer = data.subdata(in: footerStart..<footerLenOffset)
        let parsedMeta = parseFooterMetadata(footer)
        guard !parsedMeta.columns.isEmpty else {
            throw DatabaseFileSQLEngine.EngineError(message: WorkbenchLocalization.string("未能从 Parquet Thrift 元数据提取叶子列信息。若使用高阶嵌套/ZSTD 编码，请安装 duckdb 或 pyarrow。"))
        }

        let colNames = parsedMeta.columns.map(\.name)
        var columnValues: [[String?]] = []
        var maxRows = 0
        for col in parsedMeta.columns {
            let vals = decodePlainColumn(data: data, meta: col, totalRows: parsedMeta.numRows)
            maxRows = max(maxRows, vals.count)
            columnValues.append(vals)
        }
        var rows: [[String?]] = []
        let rowCap = min(maxRows, max(parsedMeta.numRows, maxRows), 50_000)
        for r in 0..<rowCap {
            rows.append((0..<colNames.count).map { c in
                r < columnValues[c].count ? columnValues[c][r] : nil
            })
        }
        return (colNames, rows)
    }

    private struct ColMeta {
        var name: String
        var physicalType: Int // 0=BOOL,1=INT32,2=INT64,4=FLOAT,5=DOUBLE,6=BYTE_ARRAY
        var dataOffset: Int = 0
        var compressedSize: Int = 0
        var codec: Int = 0 // 0=UNCOMPRESSED, 2=GZIP
        var numValues: Int = 0
    }

    private static func parseFooterMetadata(_ bytes: Data) -> (numRows: Int, columns: [ColMeta]) {
        var pos = 0
        func readByte() -> UInt8? {
            guard pos < bytes.count else { return nil }
            defer { pos += 1 }
            return bytes[pos]
        }
        func readVarint() -> UInt64 {
            var res: UInt64 = 0, shift: UInt64 = 0
            while let b = readByte() {
                res |= UInt64(b & 0x7F) << shift
                if (b & 0x80) == 0 { break }
                shift += 7
                if shift > 63 { break }
            }
            return res
        }
        func readZigZag() -> Int64 {
            let n = readVarint()
            return Int64(bitPattern: (n >> 1) ^ (0 &- (n & 1)))
        }
        func readBinary() -> Data {
            let len = Int(readVarint())
            guard len >= 0, pos + len <= bytes.count else { pos = bytes.count; return Data() }
            let d = bytes.subdata(in: pos..<(pos + len))
            pos += len
            return d
        }
        func skipValue(_ type: UInt8) {
            switch type {
            case 1, 2: break
            case 3: _ = readByte()
            case 4, 5, 6: _ = readVarint()
            case 7: pos = min(bytes.count, pos + 8)
            case 8: _ = readBinary()
            case 9, 10:
                guard let hdr = readByte() else { return }
                var count = Int(hdr >> 4)
                let elemType = hdr & 0x0F
                if count == 15 { count = Int(readVarint()) }
                for _ in 0..<max(0, count) { skipValue(elemType) }
            case 11:
                let count = Int(readVarint())
                if count > 0, let kv = readByte() {
                    for _ in 0..<count { skipValue(kv >> 4); skipValue(kv & 0x0F) }
                }
            case 12:
                while let b = readByte(), b != 0 {
                    skipValue(b & 0x0F)
                }
            default: pos = bytes.count
            }
        }

        var leafCols: [(name: String, ptype: Int)] = []
        var numRows = 0
        var chunkMetas: [(offset: Int, size: Int, codec: Int, count: Int)] = []
        var lastField: Int16 = 0

        while let b = readByte(), b != 0 {
            let delta = Int16(b >> 4)
            let ftype = b & 0x0F
            let fieldID = delta == 0 ? Int16(truncatingIfNeeded: readZigZag()) : (lastField + delta)
            lastField = fieldID

            if fieldID == 2 && ftype == 9 {
                guard let hdr = readByte() else { break }
                var count = Int(hdr >> 4)
                if count == 15 { count = Int(readVarint()) }
                for idx in 0..<count {
                    var ptype: Int?
                    var name = ""
                    var numChildren: Int?
                    var sf: Int16 = 0
                    while let sb = readByte(), sb != 0 {
                        let sd = Int16(sb >> 4), st = sb & 0x0F
                        let sid = sd == 0 ? Int16(truncatingIfNeeded: readZigZag()) : (sf + sd)
                        sf = sid
                        if sid == 1 && st == 5 { ptype = Int(readZigZag()) }
                        else if sid == 4 && st == 8 { name = String(data: readBinary(), encoding: .utf8) ?? "" }
                        else if sid == 5 && st == 5 { numChildren = Int(readZigZag()) }
                        else { skipValue(st) }
                    }
                    if idx > 0, let pt = ptype, (numChildren ?? 0) == 0, !name.isEmpty {
                        leafCols.append((name, pt))
                    }
                }
            } else if fieldID == 3 && ftype == 6 {
                numRows = Int(readZigZag())
            } else if fieldID == 4 && ftype == 9 {
                guard let rgHdr = readByte() else { break }
                var rgCount = Int(rgHdr >> 4)
                if rgCount == 15 { rgCount = Int(readVarint()) }
                for _ in 0..<min(rgCount, 1) {
                    var rf: Int16 = 0
                    while let rb = readByte(), rb != 0 {
                        let rd = Int16(rb >> 4), rt = rb & 0x0F
                        let rid = rd == 0 ? Int16(truncatingIfNeeded: readZigZag()) : (rf + rd)
                        rf = rid
                        if rid == 1 && rt == 9, let colHdr = readByte() {
                            var colCount = Int(colHdr >> 4)
                            if colCount == 15 { colCount = Int(readVarint()) }
                            for _ in 0..<colCount {
                                var cf: Int16 = 0
                                var offset = 0, compSize = 0, codec = 0, nvals = 0
                                while let cb = readByte(), cb != 0 {
                                    let cd = Int16(cb >> 4), ct = cb & 0x0F
                                    let cid = cd == 0 ? Int16(truncatingIfNeeded: readZigZag()) : (cf + cd)
                                    cf = cid
                                    if cid == 3 && ct == 12 {
                                        var mf: Int16 = 0
                                        while let mb = readByte(), mb != 0 {
                                            let md = Int16(mb >> 4), mt = mb & 0x0F
                                            let mid = md == 0 ? Int16(truncatingIfNeeded: readZigZag()) : (mf + md)
                                            mf = mid
                                            if mid == 4 && mt == 5 { codec = Int(readZigZag()) }
                                            else if mid == 5 && mt == 6 { nvals = Int(readZigZag()) }
                                            else if mid == 7 && mt == 6 { compSize = Int(readZigZag()) }
                                            else if mid == 9 && mt == 6 { offset = Int(readZigZag()) }
                                            else { skipValue(mt) }
                                        }
                                    } else { skipValue(ct) }
                                }
                                chunkMetas.append((offset, compSize, codec, nvals))
                            }
                        } else { skipValue(rt) }
                    }
                }
                for _ in 1..<max(1, rgCount) { skipValue(12) }
            } else {
                skipValue(ftype)
            }
        }

        let cols: [ColMeta] = leafCols.enumerated().map { idx, leaf in
            let cm: (offset: Int, size: Int, codec: Int, count: Int) = idx < chunkMetas.count
                ? (offset: chunkMetas[idx].0, size: chunkMetas[idx].1, codec: chunkMetas[idx].2, count: chunkMetas[idx].3)
                : (offset: 0, size: 0, codec: 0, count: numRows)
            return ColMeta(name: leaf.name, physicalType: leaf.ptype, dataOffset: cm.offset,
                           compressedSize: cm.size, codec: cm.codec, numValues: cm.count)
        }
        return (numRows, cols)
    }

    private static func decodePlainColumn(data: Data, meta: ColMeta, totalRows: Int) -> [String?] {
        guard meta.dataOffset >= 4, meta.compressedSize > 0,
              meta.dataOffset + meta.compressedSize <= data.count else {
            return Array(repeating: "[Parquet Column]", count: min(totalRows, 100))
        }
        var pos = meta.dataOffset
        let end = meta.dataOffset + meta.compressedSize
        func rb() -> UInt8? { guard pos < end else { return nil }; defer { pos += 1 }; return data[pos] }
        func rv() -> UInt64 {
            var r: UInt64 = 0, s: UInt64 = 0
            while let b = rb() { r |= UInt64(b & 0x7F) << s; if (b & 0x80) == 0 { break }; s += 7 }
            return r
        }
        func rz() -> Int64 { let n = rv(); return Int64(bitPattern: (n >> 1) ^ (0 &- (n & 1))) }
        func skip(_ t: UInt8) {
            switch t {
            case 1, 2: break
            case 3: _ = rb()
            case 4, 5, 6: _ = rv()
            case 7: pos = min(end, pos + 8)
            case 8: let l = Int(rv()); pos = min(end, pos + max(0, l))
            case 9, 10:
                guard let h = rb() else { return }
                var c = Int(h >> 4); if c == 15 { c = Int(rv()) }
                for _ in 0..<max(0, c) { skip(h & 0x0F) }
            case 12: while let b = rb(), b != 0 { skip(b & 0x0F) }
            default: pos = end
            }
        }
        var pageType = -1, uncompSize = 0, compSize = 0, pageVals = meta.numValues
        var lf: Int16 = 0
        while let b = rb(), b != 0 {
            let d = Int16(b >> 4), t = b & 0x0F
            let fid = d == 0 ? Int16(truncatingIfNeeded: rz()) : (lf + d)
            lf = fid
            if fid == 1 && t == 5 { pageType = Int(rz()) }
            else if fid == 2 && t == 5 { uncompSize = Int(rz()) }
            else if fid == 3 && t == 5 { compSize = Int(rz()) }
            else if fid == 5 && t == 12 {
                var df: Int16 = 0
                while let db = rb(), db != 0 {
                    let dd = Int16(db >> 4), dt = db & 0x0F
                    let did = dd == 0 ? Int16(truncatingIfNeeded: rz()) : (df + dd)
                    df = did
                    if did == 1 && dt == 5 { pageVals = Int(rz()) }
                    else { skip(dt) }
                }
            } else { skip(t) }
        }
        guard pageType == 0, compSize > 0, pos + compSize <= end else {
            return Array(repeating: nil, count: min(totalRows, 100))
        }
        var payload = data.subdata(in: pos..<(pos + compSize))
        if meta.codec == 2, let gunzipped = gunzip(payload, expected: max(uncompSize, compSize * 4)) {
            payload = gunzipped
        } else if meta.codec != 0 {
            return Array(repeating: "[Compressed Parquet Codec \(meta.codec)]", count: min(pageVals, 50))
        }

        var out: [String?] = []
        var pOff = 0
        let targetCount = min(pageVals, 50_000)
        for _ in 0..<targetCount {
            switch meta.physicalType {
            case 1:
                guard pOff + 4 <= payload.count else { return out }
                let v = payload[pOff..<(pOff + 4)].withUnsafeBytes { Int32(littleEndian: $0.load(as: Int32.self)) }
                pOff += 4; out.append(String(v))
            case 2:
                guard pOff + 8 <= payload.count else { return out }
                let v = payload[pOff..<(pOff + 8)].withUnsafeBytes { Int64(littleEndian: $0.load(as: Int64.self)) }
                pOff += 8; out.append(String(v))
            case 4:
                guard pOff + 4 <= payload.count else { return out }
                let bits = payload[pOff..<(pOff + 4)].withUnsafeBytes { UInt32(littleEndian: $0.load(as: UInt32.self)) }
                pOff += 4; out.append(String(Float(bitPattern: bits)))
            case 5:
                guard pOff + 8 <= payload.count else { return out }
                let bits = payload[pOff..<(pOff + 8)].withUnsafeBytes { UInt64(littleEndian: $0.load(as: UInt64.self)) }
                pOff += 8; out.append(String(Double(bitPattern: bits)))
            case 6:
                guard pOff + 4 <= payload.count else { return out }
                let len = Int(payload[pOff..<(pOff + 4)].withUnsafeBytes { UInt32(littleEndian: $0.load(as: UInt32.self)) })
                pOff += 4
                guard len >= 0, pOff + len <= payload.count else { return out }
                let s = String(data: payload.subdata(in: pOff..<(pOff + len)), encoding: .utf8) ?? ""
                pOff += len; out.append(s)
            default:
                return out
            }
        }
        return out
    }

    private static func gunzip(_ src: Data, expected: Int) -> Data? {
        var stream = z_stream()
        guard inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        var dst = Data(count: max(expected, 4096))
        let dstCap = dst.count
        let rc: Int32 = src.withUnsafeBytes { sPtr in
            dst.withUnsafeMutableBytes { dPtr in
                stream.next_in = UnsafeMutablePointer<Bytef>(mutating: sPtr.bindMemory(to: Bytef.self).baseAddress!)
                stream.avail_in = uInt(src.count)
                stream.next_out = dPtr.bindMemory(to: Bytef.self).baseAddress!
                stream.avail_out = uInt(dstCap)
                return inflate(&stream, Z_FINISH)
            }
        }
        guard rc == Z_STREAM_END || rc == Z_OK else { return nil }
        return dst.prefix(Int(stream.total_out))
    }
}
