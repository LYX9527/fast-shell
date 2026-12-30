import Combine
import CryptoKit
import Darwin
import FastShellCore
import Foundation

/// Built-in encrypted SSH Key Vault supporting Ed25519 / RSA-4096 keypair generation,
/// OpenSSH / PEM / PuTTY (.ppk) private key import, fingerprint & public key inspection,
/// and one-click public key deployment (`FS_SSH_DEPLOY_KEY = 19`).
@MainActor
final class SSHKeyVault: ObservableObject {
    static let shared = SSHKeyVault()

    enum KeyAlgorithm: String, CaseIterable, Codable, Sendable {
        case ed25519 = "ed25519"
        case rsa4096 = "rsa-4096"

        var title: LocalizedStringResource {
            switch self {
            case .ed25519: "Ed25519（推荐 · 高速安全）"
            case .rsa4096: "RSA 4096-bit（兼容旧系统）"
            }
        }
    }

    struct Entry: Codable, Identifiable, Equatable, Sendable {
        let id: UUID
        var name: String
        let algorithm: String
        let fingerprint: String
        let publicKey: String
        let createdAt: Date
    }

    private struct StoredRecord: Codable {
        var entry: Entry
        let sealedPrivateKey: Data
    }

    private struct VaultPayload: Codable {
        var version: Int = 1
        var records: [StoredRecord] = []
    }

    struct VaultError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    @Published private(set) var entries: [Entry] = []
    private var records: [StoredRecord] = []
    private let vaultURL: URL?
    private let keyAnchorURL: URL?

    init(vaultURL: URL? = nil) {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.fastshell.workbench", isDirectory: true)
        self.vaultURL = vaultURL ?? folder?.appendingPathComponent("SSHKeyVault-v1.json")
        self.keyAnchorURL = folder?.appendingPathComponent("FastShell.sqlite.ssh-key-vault")
        reload()
    }

    func reload() {
        guard let vaultURL, FileManager.default.fileExists(atPath: vaultURL.path),
              let bytes = try? Data(contentsOf: vaultURL), bytes.count <= 8 * 1024 * 1024,
              let decoded = try? JSONDecoder().decode(VaultPayload.self, from: bytes),
              decoded.version == 1 else {
            records = []
            entries = []
            return
        }
        records = decoded.records
        entries = decoded.records.map(\.entry).sorted { $0.createdAt > $1.createdAt }
    }

    func generateKeyPair(name: String, algorithm: KeyAlgorithm, comment: String) async throws -> Entry {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, trimmedName.utf8.count <= 120 else {
            throw VaultError(message: WorkbenchLocalization.string("请输入有效的密钥名称（最多 120 字节）。"))
        }
        let cleanComment = comment.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")

        let generated = try await Task.detached(priority: .userInitiated) {
            try Self.runSSHKeygenGenerate(algorithm: algorithm, comment: cleanComment)
        }.value

        var privBytes = generated.privateKey
        defer { privBytes.resetBytes(in: 0..<privBytes.count) }
        try CoreBridge.validatePrivateKey(privBytes, passphrase: Data())

        return try sealAndStore(
            name: trimmedName,
            algorithm: generated.algorithmLabel,
            fingerprint: generated.fingerprint,
            publicKey: generated.publicKey,
            privateKey: privBytes
        )
    }

    func importPrivateKey(name: String, fileURL: URL, passphrase: String) async throws -> Entry {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmedName.isEmpty ? fileURL.deletingPathExtension().lastPathComponent : trimmedName
        guard !resolvedName.isEmpty, resolvedName.utf8.count <= 120 else {
            throw VaultError(message: WorkbenchLocalization.string("请输入有效的密钥名称。"))
        }
        let credential = try PrivateKeyCredential.readFile(fileURL, passphrase: passphrase)
        return try await importPrivateKeyBytes(
            name: resolvedName,
            rawKey: credential.key,
            passphrase: passphrase
        )
    }

    func importPrivateKeyBytes(name: String, rawKey: Data, passphrase: String) async throws -> Entry {
        let imported = try await Task.detached(priority: .userInitiated) {
            try Self.normalizeAndInspectPrivateKey(rawKey: rawKey, passphrase: passphrase)
        }.value
        var openSSHPrivate = imported.unencryptedOpenSSHPrivateKey
        defer { openSSHPrivate.resetBytes(in: 0..<openSSHPrivate.count) }
        try CoreBridge.validatePrivateKey(openSSHPrivate, passphrase: Data())

        return try sealAndStore(
            name: name,
            algorithm: imported.algorithmLabel,
            fingerprint: imported.fingerprint,
            publicKey: imported.publicKey,
            privateKey: openSSHPrivate
        )
    }

    func readCredential(id: UUID) throws -> PrivateKeyCredential {
        guard let record = records.first(where: { $0.entry.id == id }) else {
            throw VaultError(message: WorkbenchLocalization.string("密钥保险库中找不到所选私钥。"))
        }
        guard let keyAnchorURL, let masterKey = try LocalPasswordKey.read(beside: keyAnchorURL) else {
            throw VaultError(message: WorkbenchLocalization.string("无法访问本机密钥保险库主密钥。"))
        }
        let aad = Self.aad(id: record.entry.id, fingerprint: record.entry.fingerprint)
        let raw = try AES.GCM.open(AES.GCM.SealedBox(combined: record.sealedPrivateKey), using: masterKey, authenticating: aad)
        return PrivateKeyCredential(key: raw, passphrase: Data())
    }

    func remove(id: UUID) throws {
        records.removeAll { $0.entry.id == id }
        try persist()
        entries = records.map(\.entry).sorted { $0.createdAt > $1.createdAt }
    }

    func deployPublicKey(_ entry: Entry, to session: UInt64, in model: WorkspaceModel) async throws -> String {
        let singleLine = entry.publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty, !singleLine.contains("\n"), !singleLine.contains("\r") else {
            throw VaultError(message: WorkbenchLocalization.string("公钥格式无效，必须是单行 OpenSSH 公钥。"))
        }
        let bytes = try await model.sshTool(session, operation: Int32(FS_SSH_DEPLOY_KEY), path: "", other: singleLine)
        let status = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if status == "already_installed" {
            return WorkbenchLocalization.string("该公钥已存在于远端 ~/.ssh/authorized_keys，无需重复写入。")
        }
        return WorkbenchLocalization.string("公钥已成功部署到远端 ~/.ssh/authorized_keys（已自动校验 0700/0600 权限）。")
    }

    // MARK: - Encryption & Persistence

    private static func aad(id: UUID, fingerprint: String) -> Data {
        Data("FastShell SSHKeyVault v1\n\(id.uuidString)\n\(fingerprint)".utf8)
    }

    private func sealAndStore(name: String, algorithm: String, fingerprint: String,
                              publicKey: String, privateKey: Data) throws -> Entry {
        guard let keyAnchorURL else {
            throw VaultError(message: WorkbenchLocalization.string("应用支持目录不可用，无法保存密钥。"))
        }
        let masterKey: SymmetricKey
        if let existing = try LocalPasswordKey.read(beside: keyAnchorURL) {
            masterKey = existing
        } else {
            guard records.isEmpty else {
                throw VaultError(message: WorkbenchLocalization.string("密钥保险库主密钥不可用，拒绝覆盖现有密钥。"))
            }
            masterKey = try LocalPasswordKey.create(beside: keyAnchorURL)
        }
        let id = UUID()
        let entry = Entry(id: id, name: name, algorithm: algorithm, fingerprint: fingerprint,
                          publicKey: publicKey, createdAt: Date())
        guard let sealed = try AES.GCM.seal(privateKey, using: masterKey,
                                            authenticating: Self.aad(id: id, fingerprint: fingerprint)).combined else {
            throw VaultError(message: WorkbenchLocalization.string("加密私钥失败。"))
        }
        records.insert(StoredRecord(entry: entry, sealedPrivateKey: sealed), at: 0)
        try persist()
        entries = records.map(\.entry).sorted { $0.createdAt > $1.createdAt }
        return entry
    }

    private func persist() throws {
        guard let vaultURL else { return }
        let folder = vaultURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoded = try JSONEncoder().encode(VaultPayload(version: 1, records: records))
        try encoded.write(to: vaultURL, options: .atomic)
        _ = chmod(vaultURL.path, 0o600)
    }

    // MARK: - Ephemeral Secure Keygen & PPK Conversion

    private struct GeneratedKeyMaterial: Sendable {
        let privateKey: Data
        let publicKey: String
        let fingerprint: String
        let algorithmLabel: String
    }

    private struct ImportedKeyMaterial: Sendable {
        let unencryptedOpenSSHPrivateKey: Data
        let publicKey: String
        let fingerprint: String
        let algorithmLabel: String
    }

    nonisolated private static func withSecureTempDir<T>(_ body: (URL) throws -> T) throws -> T {
        var template = Array((NSTemporaryDirectory() + "fs-keyvault-XXXXXX").utf8CString)
        let created = template.withUnsafeMutableBufferPointer { buf -> String? in
            guard let ptr = buf.baseAddress, mkdtemp(ptr) != nil else { return nil }
            return String(cString: ptr)
        }
        guard let path = created else {
            throw VaultError(message: WorkbenchLocalization.string("无法创建受保护的临时密钥目录。"))
        }
        _ = chmod(path, 0o700)
        let dirURL = URL(fileURLWithPath: path, isDirectory: true)
        defer {
            if let files = try? FileManager.default.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil) {
                for file in files {
                    secureZeroAndUnlink(file)
                }
            }
            try? FileManager.default.removeItem(at: dirURL)
        }
        return try body(dirURL)
    }

    nonisolated private static func secureZeroAndUnlink(_ url: URL) {
        let fd = open(url.path, O_RDWR | O_NOFOLLOW)
        if fd >= 0 {
            var st = stat()
            if fstat(fd, &st) == 0, st.st_size > 0, st.st_size <= 262_144 {
                let zeros = [UInt8](repeating: 0, count: Int(st.st_size))
                _ = zeros.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in Darwin.write(fd, raw.baseAddress, raw.count) }
                _ = fsync(fd)
            }
            _ = Darwin.close(fd)
        }
        _ = unlink(url.path)
    }

    nonisolated private static func runProcess(_ executable: String, args: [String]) throws -> (code: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "C"
        proc.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return (
            proc.terminationStatus,
            String(decoding: outData, as: UTF8.self),
            String(decoding: errData, as: UTF8.self)
        )
    }

    nonisolated private static func runSSHKeygenGenerate(algorithm: KeyAlgorithm, comment: String) throws -> GeneratedKeyMaterial {
        try withSecureTempDir { dir in
            let keyPath = dir.appendingPathComponent("id_key")
            var args = ["-q", "-N", "", "-C", comment, "-f", keyPath.path]
            switch algorithm {
            case .ed25519:
                args = ["-t", "ed25519"] + args
            case .rsa4096:
                args = ["-t", "rsa", "-b", "4096"] + args
            }
            let gen = try runProcess("/usr/bin/ssh-keygen", args: args)
            guard gen.code == 0 else {
                throw VaultError(message: WorkbenchLocalization.string("生成 SSH 密钥对失败。"))
            }
            let privData = try Data(contentsOf: keyPath)
            let pubText = try String(contentsOf: keyPath.appendingPathExtension("pub"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let fp = try inspectPublicKeyLine(pubText, in: dir)
            return GeneratedKeyMaterial(
                privateKey: privData,
                publicKey: pubText,
                fingerprint: fp.fingerprint,
                algorithmLabel: fp.algorithm
            )
        }
    }

    nonisolated private static func normalizeAndInspectPrivateKey(rawKey: Data, passphrase: String) throws -> ImportedKeyMaterial {
        let converted: Data
        let effectivePassphrase: String
        if PuTTYPPKDecoder.isPPK(rawKey) {
            converted = try PuTTYPPKDecoder.convertToOpenSSHPEM(rawKey, passphrase: passphrase)
            effectivePassphrase = ""
        } else {
            converted = rawKey
            effectivePassphrase = passphrase
        }
        return try withSecureTempDir { dir in
            let keyFile = dir.appendingPathComponent("import_key")
            try converted.write(to: keyFile)
            _ = chmod(keyFile.path, 0o600)

            // Derive OpenSSH public key (validates passphrase too).
            let pubRes = try runProcess("/usr/bin/ssh-keygen", args: ["-y", "-P", effectivePassphrase, "-f", keyFile.path])
            guard pubRes.code == 0 else {
                throw VaultError(message: WorkbenchLocalization.string("无法读取或解密该私钥，请检查私钥格式（OpenSSH / PEM / PuTTY .ppk）及口令。"))
            }
            let pubLine = pubRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pubLine.isEmpty else {
                throw VaultError(message: WorkbenchLocalization.string("未能从私钥导出对应的 OpenSSH 公钥。"))
            }

            // If passphrase was non-empty, strip passphrase inside our 0700 RAM/temp dir before AES-GCM sealing into Vault.
            if !effectivePassphrase.isEmpty {
                let strip = try runProcess("/usr/bin/ssh-keygen", args: ["-p", "-P", effectivePassphrase, "-N", "", "-f", keyFile.path])
                guard strip.code == 0 else {
                    throw VaultError(message: WorkbenchLocalization.string("无法解锁加密私钥以存入密钥保险库。"))
                }
            }
            let cleanPriv = try Data(contentsOf: keyFile)
            let fp = try inspectPublicKeyLine(pubLine, in: dir)
            return ImportedKeyMaterial(
                unencryptedOpenSSHPrivateKey: cleanPriv,
                publicKey: pubLine,
                fingerprint: fp.fingerprint,
                algorithmLabel: fp.algorithm
            )
        }
    }

    nonisolated private static func inspectPublicKeyLine(_ pubLine: String, in dir: URL) throws -> (fingerprint: String, algorithm: String) {
        let pubFile = dir.appendingPathComponent("inspect.pub")
        try Data((pubLine + "\n").utf8).write(to: pubFile)
        let res = try runProcess("/usr/bin/ssh-keygen", args: ["-l", "-E", "sha256", "-f", pubFile.path])
        if res.code == 0 {
            // Format: `256 SHA256:xxxx comment (ED25519)`
            let line = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = line.split(separator: " ")
            let sha = parts.first(where: { $0.hasPrefix("SHA256:") }).map(String.init) ?? line
            let alg: String = if let open = line.lastIndex(of: "("), let close = line.lastIndex(of: ")"), open < close {
                String(line[line.index(after: open)..<close])
            } else {
                String(pubLine.split(separator: " ").first ?? "SSH")
            }
            return (sha, alg)
        }
        let rawParts = pubLine.split(separator: " ")
        guard rawParts.count >= 2, let blob = Data(base64Encoded: String(rawParts[1])) else {
            return ("SHA256:unknown", "SSH")
        }
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return ("SHA256:\(digest)", String(rawParts[0]))
    }

    /// Converts an unencrypted PuTTY `.ppk` (v2/v3) `ssh-ed25519` key into canonical `openssh-key-v1` PEM.
    nonisolated private static func convertUnencryptedEd25519PPKToOpenSSH(_ text: String) throws -> Data {
        let lines = text.components(separatedBy: .newlines)
        guard let first = lines.first,
              first.contains("ssh-ed25519") else {
            throw VaultError(message: WorkbenchLocalization.string("PuTTY .ppk 直接导入仅支持无口令的 ssh-ed25519 密钥；RSA/加密 .ppk 请先用 puttygen 转为 OpenSSH 格式。"))
        }
        var encryption = "none"
        var comment = ""
        var pubBase64 = ""
        var privBase64 = ""
        var idx = 1
        while idx < lines.count {
            let line = lines[idx]
            if line.hasPrefix("Encryption:") {
                encryption = line.dropFirst("Encryption:".count).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("Comment:") {
                comment = line.dropFirst("Comment:".count).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("Public-Lines:"),
                      let count = Int(line.dropFirst("Public-Lines:".count).trimmingCharacters(in: .whitespaces)),
                      count > 0, idx + count < lines.count {
                pubBase64 = lines[(idx + 1)...(idx + count)].joined()
                idx += count
            } else if line.hasPrefix("Private-Lines:"),
                      let count = Int(line.dropFirst("Private-Lines:".count).trimmingCharacters(in: .whitespaces)),
                      count > 0, idx + count < lines.count {
                privBase64 = lines[(idx + 1)...(idx + count)].joined()
                idx += count
            }
            idx += 1
        }
        guard encryption == "none" else {
            throw VaultError(message: WorkbenchLocalization.string("此 .ppk 私钥带有 PuTTY 口令加密，请先转换为 OpenSSH 格式后再导入。"))
        }
        guard let pubBlob = Data(base64Encoded: pubBase64),
              let privBlob = Data(base64Encoded: privBase64) else {
            throw VaultError(message: WorkbenchLocalization.string("无法解析 .ppk 公钥或私钥数据块。"))
        }
        // pubBlob = [string "ssh-ed25519"][string 32-byte pub]; privBlob = [string 32-byte seed]
        func readSSHBytes(_ data: Data, at offset: inout Int) -> Data? {
            guard offset + 4 <= data.count else { return nil }
            let len = Int(data[offset]) << 24 | Int(data[offset + 1]) << 16 | Int(data[offset + 2]) << 8 | Int(data[offset + 3])
            offset += 4
            guard len >= 0, offset + len <= data.count else { return nil }
            let sub = data.subdata(in: offset..<(offset + len))
            offset += len
            return sub
        }
        var pubOff = 0
        guard let algBytes = readSSHBytes(pubBlob, at: &pubOff),
              String(data: algBytes, encoding: .utf8) == "ssh-ed25519",
              let pub32 = readSSHBytes(pubBlob, at: &pubOff), pub32.count == 32 else {
            throw VaultError(message: WorkbenchLocalization.string("无效的 .ppk Ed25519 公钥结构。"))
        }
        var privOff = 0
        guard let seed32 = readSSHBytes(privBlob, at: &privOff), seed32.count == 32 else {
            throw VaultError(message: WorkbenchLocalization.string("无效的 .ppk Ed25519 私钥种子。"))
        }

        func appendU32(_ out: inout Data, _ v: UInt32) {
            var be = v.bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        }
        func appendSSHBytes(_ out: inout Data, _ b: Data) {
            appendU32(&out, UInt32(b.count))
            out.append(b)
        }

        var inner = Data()
        let check = UInt32.random(in: 1...UInt32.max)
        appendU32(&inner, check)
        appendU32(&inner, check)
        appendSSHBytes(&inner, Data("ssh-ed25519".utf8))
        appendSSHBytes(&inner, pub32)
        appendSSHBytes(&inner, seed32 + pub32) // OpenSSH Ed25519 private key is 64 bytes: seed || pub
        appendSSHBytes(&inner, Data(comment.utf8))
        var pad: UInt8 = 1
        while !inner.count.isMultiple(of: 8) {
            inner.append(pad)
            pad += 1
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
}
