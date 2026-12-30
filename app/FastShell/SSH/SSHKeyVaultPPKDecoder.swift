import FastShellCore
import Foundation

/// PuTTY `.ppk` (v2 & v3, including Argon2id/Argon2i/Argon2d and AES-256-CBC encrypted keys)
/// decoder backed directly by the unified Rust `fastshell-core` (`fs_ssh_convert_ppk_to_openssh`) kernel.
enum PuTTYPPKDecoder {
    struct DecodeError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func isPPK(_ data: Data) -> Bool {
        let stripped: Data
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            stripped = data.dropFirst(3)
        } else {
            stripped = data
        }
        guard let prefix = String(data: stripped.prefix(64), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return prefix.hasPrefix("PuTTY-User-Key-File-2:") || prefix.hasPrefix("PuTTY-User-Key-File-3:")
    }

    static func convertToOpenSSHPEM(_ rawData: Data, passphrase: String) throws -> Data {
        guard !rawData.isEmpty, rawData.count <= Int(FS_SSH_MAX_PRIVATE_KEY_BYTES) else {
            throw DecodeError(message: WorkbenchLocalization.string("无效的 PuTTY .ppk 私钥文件大小。"))
        }
        var passBytes = Array(passphrase.utf8)
        defer {
            if !passBytes.isEmpty {
                _ = passBytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in raw.initializeMemory(as: UInt8.self, repeating: 0) }
            }
        }
        guard passBytes.count <= Int(FS_SSH_MAX_KEY_PASSPHRASE_BYTES) else {
            throw DecodeError(message: WorkbenchLocalization.string("私钥口令不能超过 4096 字节。"))
        }

        var capacity = max(4096, min(Int(FS_SSH_MAX_PRIVATE_KEY_BYTES), rawData.count * 2 + 1024))
        var outBuffer = [UInt8](repeating: 0, count: capacity)
        defer {
            _ = outBuffer.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in raw.initializeMemory(as: UInt8.self, repeating: 0) }
        }
        var outLen: Int = 0

        let callConvert = { (buf: inout [UInt8], cap: Int, written: inout Int) -> Int32 in
            rawData.withUnsafeBytes { (ppkPtr: UnsafeRawBufferPointer) in
                passBytes.withUnsafeBufferPointer { passPtr in
                    buf.withUnsafeMutableBufferPointer { outPtr in
                        fs_ssh_convert_ppk_to_openssh(
                            ppkPtr.bindMemory(to: UInt8.self).baseAddress,
                            rawData.count,
                            passPtr.isEmpty ? nil : passPtr.baseAddress,
                            passPtr.count,
                            outPtr.baseAddress,
                            cap,
                            &written
                        )
                    }
                }
            }
        }

        var status = callConvert(&outBuffer, capacity, &outLen)
        if status == FS_LIMIT, outLen > capacity, outLen <= Int(FS_SSH_MAX_PRIVATE_KEY_BYTES) * 2 {
            _ = outBuffer.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in raw.initializeMemory(as: UInt8.self, repeating: 0) }
            capacity = outLen
            outBuffer = [UInt8](repeating: 0, count: capacity)
            status = callConvert(&outBuffer, capacity, &outLen)
        }

        switch status {
        case FS_OK where outLen > 0 && outLen <= outBuffer.count:
            return Data(outBuffer.prefix(outLen))
        case FS_KEY_PASSPHRASE_REQUIRED:
            throw DecodeError(message: WorkbenchLocalization.string("此 .ppk 私钥已加密，请输入私钥口令。"))
        case FS_KEY_DECRYPT_FAILED:
            throw DecodeError(message: WorkbenchLocalization.string(".ppk 私钥口令错误或完整性校验失败。"))
        case FS_KEY_UNSUPPORTED:
            throw DecodeError(message: WorkbenchLocalization.string("暂不支持该 .ppk 密钥算法或加密参数。"))
        case FS_UNAVAILABLE:
            throw DecodeError(message: WorkbenchLocalization.string("当前构建未启用 SSH 密钥转换核心。"))
        default:
            throw DecodeError(message: WorkbenchLocalization.string("无法解析 PuTTY .ppk 私钥文件，请检查文件是否完整。"))
        }
    }
}
