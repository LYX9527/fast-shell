import CommonCrypto
import CryptoKit
import Foundation

/// Pure-Swift PuTTY `.ppk` (v2 & v3) decoder converting `ssh-ed25519`, `ssh-rsa`,
/// and `ecdsa-sha2-nistp256/384/521` keys (unencrypted or PPK v2 `aes256-cbc` encrypted)
/// into canonical unencrypted `openssh-key-v1` PEM bytes.
enum PuTTYPPKDecoder {
    struct DecodeError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func isPPK(_ data: Data) -> Bool {
        guard let prefix = String(data: data.prefix(40), encoding: .utf8) else { return false }
        return prefix.hasPrefix("PuTTY-User-Key-File-2:") || prefix.hasPrefix("PuTTY-User-Key-File-3:")
    }

    static func convertToOpenSSHPEM(_ rawData: Data, passphrase: String) throws -> Data {
        guard let text = String(data: rawData, encoding: .utf8) else {
            throw DecodeError(message: WorkbenchLocalization.string("无法按 UTF-8 解析 .ppk 私钥文件。"))
        }
        let rawLines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        guard let header = rawLines.first else {
            throw DecodeError(message: WorkbenchLocalization.string("无效的 PuTTY .ppk 文件头。"))
        }
        let isV2: Bool
        let keyType: String
        if header.hasPrefix("PuTTY-User-Key-File-2:") {
            isV2 = true
            keyType = header.dropFirst("PuTTY-User-Key-File-2:".count).trimmingCharacters(in: .whitespaces)
        } else if header.hasPrefix("PuTTY-User-Key-File-3:") {
            isV2 = false
            keyType = header.dropFirst("PuTTY-User-Key-File-3:".count).trimmingCharacters(in: .whitespaces)
        } else {
            throw DecodeError(message: WorkbenchLocalization.string("不支持的 PuTTY .ppk 版本。"))
        }

        var encryption = "none"
        var comment = ""
        var pubBase64 = ""
        var privBase64 = ""
        var privMAC = ""
        var idx = 1
        while idx < rawLines.count {
            let line = rawLines[idx]
            if line.hasPrefix("Encryption:") {
                encryption = line.dropFirst("Encryption:".count).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("Comment:") {
                comment = line.dropFirst("Comment:".count).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("Public-Lines:"),
                      let count = Int(line.dropFirst("Public-Lines:".count).trimmingCharacters(in: .whitespaces)),
                      count > 0, idx + count < rawLines.count {
                pubBase64 = rawLines[(idx + 1)...(idx + count)].joined()
                idx += count
            } else if line.hasPrefix("Private-Lines:"),
                      let count = Int(line.dropFirst("Private-Lines:".count).trimmingCharacters(in: .whitespaces)),
                      count > 0, idx + count < rawLines.count {
                privBase64 = rawLines[(idx + 1)...(idx + count)].joined()
                idx += count
            } else if line.hasPrefix("Private-MAC:") {
                privMAC = line.dropFirst("Private-MAC:".count).trimmingCharacters(in: .whitespaces).lowercased()
            }
            idx += 1
        }

        guard let pubBlob = Data(base64Encoded: pubBase64),
              let rawPrivBlob = Data(base64Encoded: privBase64) else {
            throw DecodeError(message: WorkbenchLocalization.string("无法解码 .ppk 公钥或私钥 Base64 数据块。"))
        }

        let privBlob: Data
        if encryption == "none" {
            privBlob = rawPrivBlob
        } else if encryption == "aes256-cbc" && isV2 {
            guard !passphrase.isEmpty else {
                throw DecodeError(message: WorkbenchLocalization.string("此 .ppk 私钥已加密，请输入私钥口令。"))
            }
            privBlob = try decryptPPKv2AES256CBC(ciphertext: rawPrivBlob, passphrase: passphrase)
            if !privMAC.isEmpty {
                let expected = computePPKv2MAC(
                    keyType: keyType,
                    encryption: encryption,
                    comment: comment,
                    publicBlob: pubBlob,
                    privateBlob: privBlob,
                    passphrase: passphrase
                )
                guard expected == privMAC else {
                    throw DecodeError(message: WorkbenchLocalization.string(".ppk 私钥口令错误或完整性校验失败。"))
                }
            }
        } else {
            throw DecodeError(message: WorkbenchLocalization.string("此 .ppk v3 私钥使用 Argon2 口令加密，请先用 puttygen 导出为 OpenSSH 格式或移除口令后导入。"))
        }

        var inner = Data()
        let check = UInt32.random(in: 1...UInt32.max)
        appendU32(&inner, check)
        appendU32(&inner, check)

        var pubOff = 0
        guard let algData = readSSHBytes(pubBlob, at: &pubOff),
              let alg = String(data: algData, encoding: .utf8),
              alg == keyType else {
            throw DecodeError(message: WorkbenchLocalization.string(".ppk 公钥算法标识与文件头不匹配。"))
        }

        var privOff = 0
        switch keyType {
        case "ssh-ed25519":
            guard let pub32 = readSSHBytes(pubBlob, at: &pubOff), pub32.count == 32,
                  let seed32 = readSSHBytes(privBlob, at: &privOff), seed32.count == 32 else {
                throw DecodeError(message: WorkbenchLocalization.string("无效的 .ppk Ed25519 密钥结构。"))
            }
            appendSSHBytes(&inner, Data("ssh-ed25519".utf8))
            appendSSHBytes(&inner, pub32)
            appendSSHBytes(&inner, seed32 + pub32)

        case "ssh-rsa":
            // PPK Public: [string "ssh-rsa"][mpint e][mpint n]
            // PPK Private: [mpint d][mpint p][mpint q][mpint iqmp]
            // OpenSSH v1 Private: [string "ssh-rsa"][mpint n][mpint e][mpint d][mpint iqmp][mpint p][mpint q]
            guard let e = readSSHBytes(pubBlob, at: &pubOff),
                  let n = readSSHBytes(pubBlob, at: &pubOff),
                  let d = readSSHBytes(privBlob, at: &privOff),
                  let p = readSSHBytes(privBlob, at: &privOff),
                  let q = readSSHBytes(privBlob, at: &privOff),
                  let iqmp = readSSHBytes(privBlob, at: &privOff) else {
                throw DecodeError(message: WorkbenchLocalization.string("无效的 .ppk RSA 密钥大整数参数。"))
            }
            appendSSHBytes(&inner, Data("ssh-rsa".utf8))
            appendSSHBytes(&inner, n)
            appendSSHBytes(&inner, e)
            appendSSHBytes(&inner, d)
            appendSSHBytes(&inner, iqmp)
            appendSSHBytes(&inner, p)
            appendSSHBytes(&inner, q)

        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            // PPK Public: [string alg][string curve][string Q]
            // PPK Private: [mpint d]
            // OpenSSH v1 Private: [string alg][string curve][string Q][mpint d]
            guard let curve = readSSHBytes(pubBlob, at: &pubOff),
                  let pubPoint = readSSHBytes(pubBlob, at: &pubOff),
                  let privScalar = readSSHBytes(privBlob, at: &privOff) else {
                throw DecodeError(message: WorkbenchLocalization.string("无效的 .ppk ECDSA 密钥结构。"))
            }
            appendSSHBytes(&inner, Data(keyType.utf8))
            appendSSHBytes(&inner, curve)
            appendSSHBytes(&inner, pubPoint)
            appendSSHBytes(&inner, privScalar)

        default:
            throw DecodeError(message: WorkbenchLocalization.string("暂不支持 .ppk 密钥算法：\(keyType)。"))
        }

        appendSSHBytes(&inner, Data(comment.utf8))
        var pad: UInt8 = 1
        while !inner.count.isMultiple(of: 8) {
            inner.append(pad)
            pad &+= 1
        }

        var outer = Data("openssh-key-v1\0".utf8)
        appendSSHBytes(&outer, Data("none".utf8))
        appendSSHBytes(&outer, Data("none".utf8))
        appendSSHBytes(&outer, Data())
        appendU32(&outer, 1)
        appendSSHBytes(&outer, pubBlob)
        appendSSHBytes(&outer, inner)

        let b64 = outer.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        let pem = "-----BEGIN OPENSSH PRIVATE KEY-----\n\(b64)\n-----END OPENSSH PRIVATE KEY-----\n"
        return Data(pem.utf8)
    }

    private static func decryptPPKv2AES256CBC(ciphertext: Data, passphrase: String) throws -> Data {
        guard !ciphertext.isEmpty, ciphertext.count.isMultiple(of: 16) else {
            throw DecodeError(message: WorkbenchLocalization.string(".ppk 加密数据长度不是 AES 分组长度整数倍。"))
        }
        let passData = Data(passphrase.utf8)
        var block0 = Data([0, 0, 0, 0])
        block0.append(passData)
        var block1 = Data([0, 0, 0, 1])
        block1.append(passData)
        let h0 = Data(Insecure.SHA1.hash(data: block0))
        let h1 = Data(Insecure.SHA1.hash(data: block1))
        let key32 = (h0 + h1).prefix(32)
        let iv16 = Data(repeating: 0, count: 16)

        var out = Data(count: ciphertext.count)
        var moved: Int = 0
        let outCap = out.count
        let status = out.withUnsafeMutableBytes { outPtr in
            ciphertext.withUnsafeBytes { inPtr in
                key32.withUnsafeBytes { keyPtr in
                    iv16.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(0),
                            keyPtr.baseAddress, 32,
                            ivPtr.baseAddress,
                            inPtr.baseAddress, ciphertext.count,
                            outPtr.baseAddress, outCap,
                            &moved
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess, moved == ciphertext.count else {
            throw DecodeError(message: WorkbenchLocalization.string("解密 .ppk AES-256-CBC 数据块失败。"))
        }
        return out
    }

    private static func computePPKv2MAC(
        keyType: String,
        encryption: String,
        comment: String,
        publicBlob: Data,
        privateBlob: Data,
        passphrase: String
    ) -> String {
        var macKeySeed = Data("putty-private-key-file-mac-key".utf8)
        macKeySeed.append(Data(passphrase.utf8))
        let macKey = SymmetricKey(data: Data(Insecure.SHA1.hash(data: macKeySeed)))

        var macPayload = Data()
        appendSSHBytes(&macPayload, Data(keyType.utf8))
        appendSSHBytes(&macPayload, Data(encryption.utf8))
        appendSSHBytes(&macPayload, Data(comment.utf8))
        appendSSHBytes(&macPayload, publicBlob)
        appendSSHBytes(&macPayload, privateBlob)
        let tag = HMAC<Insecure.SHA1>.authenticationCode(for: macPayload, using: macKey)
        return tag.map { String(format: "%02x", $0) }.joined()
    }

    private static func readSSHBytes(_ data: Data, at offset: inout Int) -> Data? {
        guard offset + 4 <= data.count else { return nil }
        let len = Int(data[offset]) << 24
            | Int(data[offset + 1]) << 16
            | Int(data[offset + 2]) << 8
            | Int(data[offset + 3])
        offset += 4
        guard len >= 0, offset + len <= data.count else { return nil }
        let sub = data.subdata(in: offset..<(offset + len))
        offset += len
        return sub
    }

    private static func appendU32(_ out: inout Data, _ v: UInt32) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
    }

    private static func appendSSHBytes(_ out: inout Data, _ b: Data) {
        appendU32(&out, UInt32(b.count))
        out.append(b)
    }
}
