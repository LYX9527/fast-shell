import Combine
import CryptoKit
import Foundation
import Security
import WorkbenchConnectors

// MARK: - E2EE Cloud Sync Config, AWS SigV4, WebDAV, & Folder Coordinator

enum CloudSyncProviderKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case folder
    case webdav
    case s3

    var id: String { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .folder: "本地 / iCloud Drive / Git 同步目录"
        case .webdav: "WebDAV 私有云 / 坚果云 / Nextcloud"
        case .s3: "S3 兼容对象存储 (AWS / R2 / MinIO / OSS)"
        }
    }
}

struct CloudSyncConfig: Codable, Equatable, Sendable {
    var provider: CloudSyncProviderKind = .folder
    var fileName: String = EncryptedBackupArchive.defaultSyncFileName
    var folderPath: String = ""
    var webdavURL: String = ""
    var webdavUsername: String = ""
    var s3Endpoint: String = ""
    var s3Region: String = "us-east-1"
    var s3Bucket: String = ""
    var s3ObjectKey: String = EncryptedBackupArchive.defaultSyncFileName
    var s3AccessKeyID: String = ""
    var s3ForcePathStyle: Bool = false
    var insecureSkipVerify: Bool = false
    var rememberSecretsInKeychain: Bool = true
    var autoPullOnStartup: Bool = false
    var autoPushOnChange: Bool = false
}

enum CloudSyncRuntimePhase: Equatable, Sendable {
    case idle
    case syncing
    case succeeded(Date)
    case failed(String)
}

@MainActor
final class CloudSyncCoordinator: ObservableObject {
    static let shared = CloudSyncCoordinator()
    private static let defaultsKey = "workbench.e2ee.cloudsync.config.v1"
    private static let lastSyncKey = "workbench.e2ee.cloudsync.last_status.v1"
    private static let keychainService = "com.fastshell.workbench.e2ee-sync"

    weak var workspace: WorkspaceModel?
    weak var databases: DatabaseWorkbenchModel?
    weak var vectorDBs: VectorDBWorkbenchModel?

    @Published var config: CloudSyncConfig
    @Published var lastSyncSummary: String
    @Published private(set) var phase: CloudSyncRuntimePhase = .idle

    private var startupAutoPullDone = false
    private var debounceTask: Task<Void, Never>?
    private var catalogCancellable: AnyCancellable?
    private var dbCancellable: AnyCancellable?
    private var vdbCancellable: AnyCancellable?
    private var suppressAutoPush = false

    private init() {
        if let raw = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode(CloudSyncConfig.self, from: raw) {
            config = decoded
        } else {
            config = CloudSyncConfig()
        }
        lastSyncSummary = UserDefaults.standard.string(forKey: Self.lastSyncKey) ?? ""
    }

    func bind(workspace: WorkspaceModel, databases: DatabaseWorkbenchModel, vectorDBs: VectorDBWorkbenchModel) {
        let firstBind = (self.workspace == nil)
        self.workspace = workspace
        self.databases = databases
        self.vectorDBs = vectorDBs

        if firstBind {
            ConnectionMetadataStore.shared.onMutationForAutoSync = { [weak self] in self?.scheduleDebouncedAutoPush() }
            EnvironmentContextStore.shared.onMutationForAutoSync = { [weak self] in self?.scheduleDebouncedAutoPush() }
            catalogCancellable = workspace.$catalogChange.dropFirst().sink { [weak self] _ in
                self?.scheduleDebouncedAutoPush()
            }
            dbCancellable = databases.$profiles.dropFirst().sink { [weak self] _ in
                self?.scheduleDebouncedAutoPush()
            }
            vdbCancellable = vectorDBs.$profiles.dropFirst().sink { [weak self] _ in
                self?.scheduleDebouncedAutoPush()
            }
        }

        if !startupAutoPullDone && config.autoPullOnStartup && isConfiguredForBackgroundSync {
            startupAutoPullDone = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                await performBackgroundPull()
            }
        }
    }

    var isConfiguredForBackgroundSync: Bool {
        let pw = loadSavedMasterPassword().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pw.isEmpty else { return false }
        switch config.provider {
        case .folder:
            return !config.folderPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .webdav:
            return !config.webdavURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .s3:
            return !config.s3Bucket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !config.s3AccessKeyID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    func scheduleDebouncedAutoPush() {
        guard config.autoPushOnChange, !suppressAutoPush, isConfiguredForBackgroundSync else { return }
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(15))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.performBackgroundPush()
        }
    }

    private func performBackgroundPull() async {
        let pw = loadSavedMasterPassword()
        let secret = loadSavedRemoteSecret()
        guard !pw.isEmpty else { return }
        _ = try? await pullAndMergeSnapshot(masterPassword: pw, remoteSecret: secret)
    }

    private func performBackgroundPush() async {
        let pw = loadSavedMasterPassword()
        let secret = loadSavedRemoteSecret()
        guard !pw.isEmpty else { return }
        _ = try? await pushSnapshot(masterPassword: pw, remoteSecret: secret)
    }

    func saveConfig(_ next: CloudSyncConfig, masterPassword: String, remoteSecret: String) {
        config = next
        if let data = try? JSONEncoder().encode(next) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
        if next.rememberSecretsInKeychain {
            if !masterPassword.isEmpty { Self.writeKeychain(account: "master_password", value: masterPassword) }
            if !remoteSecret.isEmpty { Self.writeKeychain(account: "remote_secret", value: remoteSecret) }
        } else {
            Self.deleteKeychain(account: "master_password")
            Self.deleteKeychain(account: "remote_secret")
        }
    }

    func loadSavedMasterPassword() -> String { Self.readKeychain(account: "master_password") ?? "" }
    func loadSavedRemoteSecret() -> String { Self.readKeychain(account: "remote_secret") ?? "" }

    func exportEncryptedBackup(masterPassword: String) async throws -> Data {
        guard let workspace, let databases, let vectorDBs else {
            throw ProfileValidation(message: WorkbenchLocalization.string("工作台数据存储尚未就绪。"))
        }
        return try await EncryptedBackupArchive.exportBackupBytes(
            masterPassword: masterPassword, store: workspace.store, databases: databases, vectorDBs: vectorDBs
        )
    }

    func restoreEncryptedBackup(_ data: Data, masterPassword: String) async throws -> EncryptedBackupArchive.RestoreSummary {
        guard let workspace, let databases, let vectorDBs else {
            throw ProfileValidation(message: WorkbenchLocalization.string("工作台数据存储尚未就绪。"))
        }
        let summary = try await EncryptedBackupArchive.restoreBackupBytes(
            data, masterPassword: masterPassword, store: workspace.store, databases: databases, vectorDBs: vectorDBs
        )
        workspace.catalogDidChange()
        return summary
    }

    func pushSnapshot(masterPassword: String, remoteSecret: String) async throws -> String {
        phase = .syncing
        do {
            let encryptedBytes = try await exportEncryptedBackup(masterPassword: masterPassword)
            let cfg = config
            let targetDesc = try await Task.detached(priority: .userInitiated) {
                try await Self.uploadRemoteBytes(encryptedBytes, config: cfg, remoteSecret: remoteSecret)
            }.value
            let now = Date()
            let stamp = now.formatted(date: .abbreviated, time: .standard)
            let msg = WorkbenchLocalization.string("[\(stamp)] 已加密推送 \(encryptedBytes.count / 1024) KiB → \(targetDesc)")
            phase = .succeeded(now)
            recordStatus(msg)
            return msg
        } catch {
            phase = .failed(error.localizedDescription)
            throw error
        }
    }

    func pullAndMergeSnapshot(masterPassword: String, remoteSecret: String) async throws -> String {
        phase = .syncing
        suppressAutoPush = true
        defer { suppressAutoPush = false }
        do {
            let cfg = config
            let encryptedBytes = try await Task.detached(priority: .userInitiated) {
                try await Self.downloadRemoteBytes(config: cfg, remoteSecret: remoteSecret)
            }.value
            let summary = try await restoreEncryptedBackup(encryptedBytes, masterPassword: masterPassword)
            let now = Date()
            let stamp = now.formatted(date: .abbreviated, time: .standard)
            let msg = WorkbenchLocalization.string(
                "[\(stamp)] FSBK1 v2 LWW 合并完成：新增 \(summary.connectionsImported) 个连接、\(summary.secretsRestored) 项凭据、\(summary.apiCollectionsRestored) 个 API 集合、\(summary.workspacesRestored) 个工作区、\(summary.snippetsRestored) 条片段、\(summary.savedQueriesRestored) 条 SQL、\(summary.sshKeysRestored) 把密钥（合并 \(summary.tombstonesMerged) 条墓碑）。"
            )
            phase = .succeeded(now)
            recordStatus(msg)
            return msg
        } catch {
            phase = .failed(error.localizedDescription)
            throw error
        }
    }

    private func recordStatus(_ status: String) {
        lastSyncSummary = status
        UserDefaults.standard.set(status, forKey: Self.lastSyncKey)
    }

    // MARK: - Transport Implementations (`folder` / `webdav` / `s3`)

    nonisolated private static func resolveFolderFileURL(_ cfg: CloudSyncConfig) throws -> URL {
        let raw = NSString(string: cfg.folderPath.trimmingCharacters(in: .whitespacesAndNewlines)).expandingTildeInPath
        guard !raw.isEmpty else {
            throw ProfileValidation(message: WorkbenchLocalization.string("请选择或输入本地 / iCloud Drive / Git 同步目录路径。"))
        }
        let url = URL(fileURLWithPath: raw)
        if url.pathExtension.caseInsensitiveCompare("fsbackup") == .orderedSame { return url }
        let safeName = cfg.fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        return url.appendingPathComponent(safeName.isEmpty ? EncryptedBackupArchive.defaultSyncFileName : safeName)
    }

    nonisolated private static func resolveWebDAVURL(_ cfg: CloudSyncConfig) throws -> URL {
        var raw = cfg.webdavURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            throw ProfileValidation(message: WorkbenchLocalization.string("请输入 WebDAV 服务器地址。"))
        }
        let safeName = cfg.fileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? EncryptedBackupArchive.defaultSyncFileName
            : cfg.fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.lowercased().hasSuffix(".fsbackup") {
            if !raw.hasSuffix("/") { raw += "/" }
            raw += safeName
        }
        guard let url = URL(string: raw) else {
            throw ProfileValidation(message: WorkbenchLocalization.string("WebDAV URL 格式无效。"))
        }
        return url
    }

    nonisolated private static func uploadRemoteBytes(_ bytes: Data, config: CloudSyncConfig, remoteSecret: String) async throws -> String {
        switch config.provider {
        case .folder:
            let dest = try resolveFolderFileURL(config)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: dest, options: .atomic)
            return dest.path
        case .webdav:
            let url = try resolveWebDAVURL(config)
            var req = URLRequest(url: url, timeoutInterval: 60)
            req.httpMethod = "PUT"
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            applyWebDAVAuth(&req, username: config.webdavUsername, secret: remoteSecret)
            let (_, resp) = try await makeSession(insecure: config.insecureSkipVerify).upload(for: req, from: bytes)
            try ensureHTTPSuccess(resp, label: "WebDAV PUT")
            return url.absoluteString
        case .s3:
            let signed = try buildSignedS3Request(method: "PUT", config: config, secretKey: remoteSecret, body: bytes)
            let (_, resp) = try await makeSession(insecure: config.insecureSkipVerify).upload(for: signed.request, from: bytes)
            try ensureHTTPSuccess(resp, label: "S3 PUT")
            return signed.displayTarget
        }
    }

    nonisolated private static func downloadRemoteBytes(config: CloudSyncConfig, remoteSecret: String) async throws -> Data {
        switch config.provider {
        case .folder:
            let src = try resolveFolderFileURL(config)
            guard FileManager.default.fileExists(atPath: src.path) else {
                throw ProfileValidation(message: WorkbenchLocalization.string("同步目录中尚未找到备份文件：\(src.path)"))
            }
            return try Data(contentsOf: src)
        case .webdav:
            let url = try resolveWebDAVURL(config)
            var req = URLRequest(url: url, timeoutInterval: 60)
            req.httpMethod = "GET"
            applyWebDAVAuth(&req, username: config.webdavUsername, secret: remoteSecret)
            let (data, resp) = try await makeSession(insecure: config.insecureSkipVerify).data(for: req)
            try ensureHTTPSuccess(resp, label: "WebDAV GET")
            return data
        case .s3:
            let signed = try buildSignedS3Request(method: "GET", config: config, secretKey: remoteSecret, body: Data())
            let (data, resp) = try await makeSession(insecure: config.insecureSkipVerify).data(for: signed.request)
            try ensureHTTPSuccess(resp, label: "S3 GET")
            return data
        }
    }

    nonisolated private static func applyWebDAVAuth(_ req: inout URLRequest, username: String, secret: String) {
        let u = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !u.isEmpty {
            let token = Data("\(u):\(secret)".utf8).base64EncodedString()
            req.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        } else if !secret.isEmpty {
            req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        }
    }

    nonisolated private static func ensureHTTPSuccess(_ response: URLResponse, label: String) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            throw ProfileValidation(message: WorkbenchLocalization.string("\(label) 请求失败（HTTP \(http.statusCode)）。"))
        }
    }

    // MARK: - Pure-Swift AWS Signature Version 4 (`s3`)

    nonisolated private static func buildSignedS3Request(
        method: String, config: CloudSyncConfig, secretKey: String, body: Data
    ) throws -> (request: URLRequest, displayTarget: String) {
        let bucket = config.s3Bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        let accessKey = config.s3AccessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSecret = secretKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bucket.isEmpty, !accessKey.isEmpty, !cleanSecret.isEmpty else {
            throw ProfileValidation(message: WorkbenchLocalization.string("请填写完整的 S3 Bucket、Access Key ID 与 Secret Access Key。"))
        }
        let objectKey = config.s3ObjectKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? EncryptedBackupArchive.defaultSyncFileName
            : config.s3ObjectKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawEndpoint = config.s3Endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let region = config.s3Region.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (rawEndpoint.contains("r2.cloudflarestorage.com") ? "auto" : "us-east-1")
            : config.s3Region.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpointURLStr = rawEndpoint.isEmpty
            ? "https://s3.\(region).amazonaws.com"
            : (rawEndpoint.hasPrefix("http://") || rawEndpoint.hasPrefix("https://") ? rawEndpoint : "https://\(rawEndpoint)")
        guard let parsed = URL(string: endpointURLStr), let rawHost = parsed.host else {
            throw ProfileValidation(message: WorkbenchLocalization.string("无效的 S3 Endpoint URL。"))
        }
        let scheme = parsed.scheme ?? "https"
        let hostHasBucket = rawHost.lowercased().hasPrefix("\(bucket.lowercased()).")
        let usePathStyle = !hostHasBucket && (config.s3ForcePathStyle || rawHost == "localhost"
            || rawHost.contains("r2.cloudflarestorage.com") || rawHost.contains("minio") || parsed.port != nil)
        let finalHost = (hostHasBucket || usePathStyle) ? rawHost : "\(bucket).\(rawHost)"
        let hostHeader: String = if let p = parsed.port, !((scheme == "https" && p == 443) || (scheme == "http" && p == 80)) {
            "\(finalHost):\(p)"
        } else {
            finalHost
        }

        var segments = parsed.path.split(separator: "/").map(String.init)
        if usePathStyle && segments.first != bucket { segments.append(bucket) }
        segments += objectKey.split(separator: "/").map(String.init)
        let canonicalURI = "/" + segments.map(s3EncodeSegment).joined(separator: "/")
        guard let fullURL = URL(string: "\(scheme)://\(hostHeader)\(canonicalURI)") else {
            throw ProfileValidation(message: WorkbenchLocalization.string("无法构造 S3 请求 URL。"))
        }

        let payloadHash = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        let now = Date()
        fmt.dateFormat = "yyyyMMdd"
        let dateStamp = fmt.string(from: now)
        fmt.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = fmt.string(from: now)

        let canonicalHeaders = "host:\(hostHeader)\nx-amz-content-sha256:\(payloadHash)\nx-amz-date:\(amzDate)\n"
        let signedHeaders = "host;x-amz-content-sha256;x-amz-date"
        let canonicalReq = "\(method)\n\(canonicalURI)\n\n\(canonicalHeaders)\n\(signedHeaders)\n\(payloadHash)"
        let canonicalHash = SHA256.hash(data: Data(canonicalReq.utf8)).map { String(format: "%02x", $0) }.joined()
        let scope = "\(dateStamp)/\(region)/s3/aws4_request"
        let stringToSign = "AWS4-HMAC-SHA256\n\(amzDate)\n\(scope)\n\(canonicalHash)"

        func hmac(_ key: Data, _ msg: String) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: SymmetricKey(data: key)))
        }
        let kDate = hmac(Data("AWS4\(cleanSecret)".utf8), dateStamp)
        let kRegion = hmac(kDate, region)
        let kService = hmac(kRegion, "s3")
        let kSigning = hmac(kService, "aws4_request")
        let signature = hmac(kSigning, stringToSign).map { String(format: "%02x", $0) }.joined()

        var req = URLRequest(url: fullURL, timeoutInterval: 60)
        req.httpMethod = method
        req.setValue(hostHeader, forHTTPHeaderField: "Host")
        req.setValue(payloadHash, forHTTPHeaderField: "x-amz-content-sha256")
        req.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
        req.setValue("AWS4-HMAC-SHA256 Credential=\(accessKey)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)",
                     forHTTPHeaderField: "Authorization")
        if method == "PUT" { req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type") }
        return (req, "s3://\(bucket)/\(objectKey)")
    }

    nonisolated private static func s3EncodeSegment(_ seg: String) -> String {
        var out = ""
        for b in seg.utf8 {
            if b < 128 && ((48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b)
                || b == 45 || b == 95 || b == 46 || b == 126) {
                out.append(Character(UnicodeScalar(b)))
            } else {
                out.append(String(format: "%%%02X", b))
            }
        }
        return out
    }

    nonisolated private static func makeSession(insecure: Bool) -> URLSession {
        guard insecure else { return URLSession.shared }
        return URLSession(configuration: .ephemeral, delegate: InsecureSyncTLSDelegate(), delegateQueue: nil)
    }

    // MARK: - Keychain Storage

    private static func writeKeychain(account: String, value: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        SecItemAdd(add as CFDictionary, nil)
    }

    private static func readKeychain(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var ref: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &ref) == errSecSuccess,
              let data = ref as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func deleteKeychain(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

private final class InsecureSyncTLSDelegate: NSObject, URLSessionDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
