import CommonCrypto
import CryptoKit
import Darwin
import Foundation
import Security
import WorkbenchConnectors

/// Pure-Swift RFC 9106 Argon2id (`v=0x13, m=19456 KiB, t=2, p=1, tagLen=32`) + `FSBK1` AES-256-GCM envelope codec.
enum FSBK1Argon2id {
    private static let blake2bIV: [UInt64] = [
        0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
        0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179
    ]
    private static let sigma: [[Int]] = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
        [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
        [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
        [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
        [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
        [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
        [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
        [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
        [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0]
    ]

    @inline(__always)
    private static func rotr64(_ x: UInt64, _ n: UInt64) -> UInt64 {
        (x >> n) | (x << (64 - n))
    }

    static func blake2b(_ input: [UInt8], outLen: Int = 64) -> [UInt8] {
        var h = blake2bIV
        h[0] ^= 0x01010000 ^ UInt64(outLen)
        var offset = 0
        var totalLow: UInt64 = 0
        let count = input.count
        var block = [UInt8](repeating: 0, count: 128)
        var m = [UInt64](repeating: 0, count: 16)
        var v = [UInt64](repeating: 0, count: 16)

        while true {
            let take = min(128, count - offset)
            let isLast = (offset + take >= count)
            for i in 0..<128 { block[i] = i < take ? input[offset + i] : 0 }
            totalLow &+= UInt64(take)
            for i in 0..<16 {
                var w: UInt64 = 0
                for b in 0..<8 { w |= UInt64(block[i * 8 + b]) << (UInt64(b) * 8) }
                m[i] = w
            }
            for i in 0..<8 { v[i] = h[i]; v[i + 8] = blake2bIV[i] }
            v[12] ^= totalLow
            if isLast { v[14] = ~v[14] }

            @inline(__always)
            func mix(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt64, _ y: UInt64) {
                v[a] = v[a] &+ v[b] &+ x
                v[d] = rotr64(v[d] ^ v[a], 32)
                v[c] = v[c] &+ v[d]
                v[b] = rotr64(v[b] ^ v[c], 24)
                v[a] = v[a] &+ v[b] &+ y
                v[d] = rotr64(v[d] ^ v[a], 16)
                v[c] = v[c] &+ v[d]
                v[b] = rotr64(v[b] ^ v[c], 63)
            }
            for round in 0..<12 {
                let s = sigma[round % 10]
                mix(0, 4, 8, 12, m[s[0]], m[s[1]])
                mix(1, 5, 9, 13, m[s[2]], m[s[3]])
                mix(2, 6, 10, 14, m[s[4]], m[s[5]])
                mix(3, 7, 11, 15, m[s[6]], m[s[7]])
                mix(0, 5, 10, 15, m[s[8]], m[s[9]])
                mix(1, 6, 11, 12, m[s[10]], m[s[11]])
                mix(2, 7, 8, 13, m[s[12]], m[s[13]])
                mix(3, 4, 9, 14, m[s[14]], m[s[15]])
            }
            for i in 0..<8 { h[i] ^= v[i] ^ v[i + 8] }
            if isLast { break }
            offset += 128
        }

        var out = [UInt8](repeating: 0, count: outLen)
        for i in 0..<outLen {
            out[i] = UInt8(truncatingIfNeeded: h[i / 8] >> (UInt64(i % 8) * 8))
        }
        return out
    }

    private static func appendLE32(_ arr: inout [UInt8], _ val: UInt32) {
        arr.append(UInt8(truncatingIfNeeded: val))
        arr.append(UInt8(truncatingIfNeeded: val >> 8))
        arr.append(UInt8(truncatingIfNeeded: val >> 16))
        arr.append(UInt8(truncatingIfNeeded: val >> 24))
    }

    private static func hPrime1024(_ seed: [UInt8], into dest: UnsafeMutablePointer<UInt64>) {
        var inp = [UInt8]()
        inp.reserveCapacity(4 + seed.count)
        appendLE32(&inp, 1024)
        inp.append(contentsOf: seed)
        var raw = [UInt8]()
        raw.reserveCapacity(1024)
        var v = blake2b(inp, outLen: 64)
        raw.append(contentsOf: v[0..<32])
        for _ in 2...30 {
            v = blake2b(v, outLen: 64)
            raw.append(contentsOf: v[0..<32])
        }
        v = blake2b(v, outLen: 64)
        raw.append(contentsOf: v)
        for i in 0..<128 {
            var w: UInt64 = 0
            for b in 0..<8 { w |= UInt64(raw[i * 8 + b]) << (UInt64(b) * 8) }
            dest[i] = w
        }
    }

    @inline(__always)
    private static func fMka(_ x: UInt64, _ y: UInt64) -> UInt64 {
        let m = (x & 0xFFFF_FFFF) &* (y & 0xFFFF_FFFF)
        return x &+ y &+ (m &<< 1)
    }

    @inline(__always)
    private static func gb(_ z: UnsafeMutablePointer<UInt64>, _ a: Int, _ b: Int, _ c: Int, _ d: Int) {
        z[a] = fMka(z[a], z[b])
        z[d] = rotr64(z[d] ^ z[a], 32)
        z[c] = fMka(z[c], z[d])
        z[b] = rotr64(z[b] ^ z[c], 24)
        z[a] = fMka(z[a], z[b])
        z[d] = rotr64(z[d] ^ z[a], 16)
        z[c] = fMka(z[c], z[d])
        z[b] = rotr64(z[b] ^ z[c], 63)
    }

    @inline(__always)
    private static func permuteP(_ z: UnsafeMutablePointer<UInt64>,
                                 _ i0: Int, _ i1: Int, _ i2: Int, _ i3: Int,
                                 _ i4: Int, _ i5: Int, _ i6: Int, _ i7: Int,
                                 _ i8: Int, _ i9: Int, _ i10: Int, _ i11: Int,
                                 _ i12: Int, _ i13: Int, _ i14: Int, _ i15: Int) {
        gb(z, i0, i4, i8, i12)
        gb(z, i1, i5, i9, i13)
        gb(z, i2, i6, i10, i14)
        gb(z, i3, i7, i11, i15)
        gb(z, i0, i5, i10, i15)
        gb(z, i1, i6, i11, i12)
        gb(z, i2, i7, i8, i13)
        gb(z, i3, i4, i9, i14)
    }

    private static func compressG(
        _ x: UnsafePointer<UInt64>,
        _ y: UnsafePointer<UInt64>,
        out: UnsafeMutablePointer<UInt64>,
        xorIntoOut: Bool,
        scratchR: UnsafeMutablePointer<UInt64>,
        scratchZ: UnsafeMutablePointer<UInt64>
    ) {
        for i in 0..<128 {
            let v = x[i] ^ y[i]
            scratchR[i] = v
            scratchZ[i] = v
        }
        for row in 0..<8 {
            let base = row * 16
            permuteP(scratchZ, base, base + 1, base + 2, base + 3, base + 4, base + 5, base + 6, base + 7,
                     base + 8, base + 9, base + 10, base + 11, base + 12, base + 13, base + 14, base + 15)
        }
        for col in 0..<8 {
            let c = col * 2
            permuteP(scratchZ, c, c + 1, c + 16, c + 17, c + 32, c + 33, c + 48, c + 49,
                     c + 64, c + 65, c + 80, c + 81, c + 96, c + 97, c + 112, c + 113)
        }
        if xorIntoOut {
            for i in 0..<128 { out[i] ^= (scratchZ[i] ^ scratchR[i]) }
        } else {
            for i in 0..<128 { out[i] = scratchZ[i] ^ scratchR[i] }
        }
    }

    static func deriveKey(password: [UInt8], salt: [UInt8], mCost: Int = 19_456, tCost: Int = 2) -> [UInt8] {
        let laneLen = (mCost / 4) * 4
        let segLen = laneLen / 4

        var h0In = [UInt8]()
        h0In.reserveCapacity(64 + password.count + salt.count)
        appendLE32(&h0In, 1)
        appendLE32(&h0In, 32)
        appendLE32(&h0In, UInt32(mCost))
        appendLE32(&h0In, UInt32(tCost))
        appendLE32(&h0In, 0x13)
        appendLE32(&h0In, 2)
        appendLE32(&h0In, UInt32(password.count))
        h0In.append(contentsOf: password)
        appendLE32(&h0In, UInt32(salt.count))
        h0In.append(contentsOf: salt)
        appendLE32(&h0In, 0)
        appendLE32(&h0In, 0)
        let h0 = blake2b(h0In, outLen: 64)

        let totalWords = laneLen * 128
        let mem = UnsafeMutablePointer<UInt64>.allocate(capacity: totalWords)
        mem.initialize(repeating: 0, count: totalWords)
        defer {
            memset_s(mem, totalWords * 8, 0, totalWords * 8)
            mem.deallocate()
        }

        let scratch = UnsafeMutablePointer<UInt64>.allocate(capacity: 128 * 6)
        scratch.initialize(repeating: 0, count: 128 * 6)
        defer { scratch.deallocate() }
        let sR = scratch, sZ = scratch + 128, zeroBlk = scratch + 256
        let inBlk = scratch + 384, addrBlk = scratch + 512, midBlk = scratch + 640

        for bIdx in 0..<2 {
            var seed = h0
            appendLE32(&seed, UInt32(bIdx))
            appendLE32(&seed, 0)
            hPrime1024(seed, into: mem + bIdx * 128)
        }

        for r in 0..<tCost {
            for s in 0..<4 {
                let dataIndependent = (r == 0 && s < 2)
                if dataIndependent {
                    for i in 0..<128 { inBlk[i] = 0 }
                    inBlk[0] = UInt64(r); inBlk[1] = 0; inBlk[2] = UInt64(s)
                    inBlk[3] = UInt64(laneLen); inBlk[4] = UInt64(tCost); inBlk[5] = 2; inBlk[6] = 0
                }
                let startIdx = (r == 0 && s == 0) ? 2 : 0
                if dataIndependent && startIdx > 0 {
                    inBlk[6] &+= 1
                    compressG(zeroBlk, inBlk, out: midBlk, xorIntoOut: false, scratchR: sR, scratchZ: sZ)
                    compressG(zeroBlk, midBlk, out: addrBlk, xorIntoOut: false, scratchR: sR, scratchZ: sZ)
                }

                for idx in startIdx..<segLen {
                    if dataIndependent && (idx % 128 == 0) {
                        inBlk[6] &+= 1
                        compressG(zeroBlk, inBlk, out: midBlk, xorIntoOut: false, scratchR: sR, scratchZ: sZ)
                        compressG(zeroBlk, midBlk, out: addrBlk, xorIntoOut: false, scratchR: sR, scratchZ: sZ)
                    }
                    let currOff = s * segLen + idx
                    let prevOff = currOff == 0 ? (laneLen - 1) : (currOff - 1)
                    let pseudoRand = dataIndependent ? addrBlk[idx % 128] : mem[prevOff * 128]
                    let j1 = UInt64(UInt32(truncatingIfNeeded: pseudoRand))
                    let refAreaSize: Int = r == 0 ? ((s == 0) ? (idx - 1) : (s * segLen + idx - 1)) : (laneLen - segLen + idx - 1)
                    let x = (j1 &* j1) >> 32
                    let y = (UInt64(refAreaSize) &* x) >> 32
                    let relPos = refAreaSize - 1 - Int(y)
                    let startPos = (r == 0 || s == 3) ? 0 : ((s + 1) * segLen)
                    let refIdx = (startPos + relPos) % laneLen

                    compressG(mem + prevOff * 128, mem + refIdx * 128, out: mem + currOff * 128,
                              xorIntoOut: r > 0, scratchR: sR, scratchZ: sZ)
                }
            }
        }

        let lastBlk = mem + (laneLen - 1) * 128
        var finalIn = [UInt8]()
        finalIn.reserveCapacity(4 + 1024)
        appendLE32(&finalIn, 32)
        for i in 0..<128 {
            let w = lastBlk[i]
            for b in 0..<8 { finalIn.append(UInt8(truncatingIfNeeded: w >> (UInt64(b) * 8))) }
        }
        return blake2b(finalIn, outLen: 32)
    }
}

extension EncryptedBackupArchive {
    nonisolated static func encryptFSBK1(plaintext: Data, masterPassword: String) throws -> Data {
        var salt = [UInt8](repeating: 0, count: 16)
        var nonceBytes = [UInt8](repeating: 0, count: 12)
        guard SecRandomCopyBytes(kSecRandomDefault, salt.count, &salt) == errSecSuccess,
              SecRandomCopyBytes(kSecRandomDefault, nonceBytes.count, &nonceBytes) == errSecSuccess else {
            throw ProfileValidation(message: WorkbenchLocalization.string("系统安全随机数生成器不可用。"))
        }
        let keyBytes = FSBK1Argon2id.deriveKey(password: Array(masterPassword.utf8), salt: salt)
        let symKey = SymmetricKey(data: keyBytes)
        let nonce = try AES.GCM.Nonce(data: Data(nonceBytes))
        let sealed = try AES.GCM.seal(plaintext, using: symKey, nonce: nonce)
        var combinedCiphertext = Data(sealed.ciphertext)
        combinedCiphertext.append(sealed.tag)

        let envelope = Envelope(
            magic: magic,
            kdf: "argon2id",
            saltBase64: Data(salt).base64EncodedString(),
            nonceBase64: Data(nonceBytes).base64EncodedString(),
            ciphertextBase64: combinedCiphertext.base64EncodedString()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(envelope)
    }

    nonisolated static func decryptFSBK1(envelopeBytes: Data, masterPassword: String) throws -> Data {
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: envelopeBytes)
        } catch {
            throw ProfileValidation(message: WorkbenchLocalization.string("无效的 .fsbackup (FSBK1) 加密备份文件结构。"))
        }
        guard envelope.magic == magic else {
            throw ProfileValidation(message: WorkbenchLocalization.string("不支持的备份文件头标识（需要 FSBK1）。"))
        }
        guard let salt = Data(base64Encoded: envelope.saltBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              salt.count >= 8,
              let nonceData = Data(base64Encoded: envelope.nonceBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              nonceData.count == 12,
              let cipherAndTag = Data(base64Encoded: envelope.ciphertextBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              cipherAndTag.count >= 16 else {
            throw ProfileValidation(message: WorkbenchLocalization.string("FSBK1 备份文件的盐值、Nonce 或密文损坏。"))
        }

        let keyBytes: [UInt8]
        switch envelope.kdf.lowercased() {
        case "argon2id":
            keyBytes = FSBK1Argon2id.deriveKey(password: Array(masterPassword.utf8), salt: Array(salt))
        case "pbkdf2-sha256":
            keyBytes = derivePBKDF2SHA256(password: masterPassword, salt: salt, rounds: 210_000)
        default:
            throw ProfileValidation(message: WorkbenchLocalization.string("不支持的 FSBK1 密钥派生算法：\(envelope.kdf)"))
        }

        let symKey = SymmetricKey(data: keyBytes)
        do {
            let nonce = try AES.GCM.Nonce(data: nonceData)
            let box = try AES.GCM.SealedBox(
                nonce: nonce,
                ciphertext: cipherAndTag.dropLast(16),
                tag: cipherAndTag.suffix(16)
            )
            return try AES.GCM.open(box, using: symKey)
        } catch {
            throw ProfileValidation(message: WorkbenchLocalization.string("解密失败：主密码错误，或备份文件已被篡改。"))
        }
    }

    nonisolated private static func derivePBKDF2SHA256(password: String, salt: Data, rounds: UInt32) -> [UInt8] {
        var derived = [UInt8](repeating: 0, count: 32)
        let pwBytes = Array(password.utf8)
        salt.withUnsafeBytes { (saltBuf: UnsafeRawBufferPointer) in
            _ = CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2),
                pwBytes, pwBytes.count,
                saltBuf.bindMemory(to: UInt8.self).baseAddress, salt.count,
                CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                rounds,
                &derived, derived.count
            )
        }
        return derived
    }
}
