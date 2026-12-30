import CryptoKit
import Darwin
import Foundation
import Security
import WorkbenchConnectors

enum NativePluginID: String, CaseIterable, Codable, Sendable {
    case sql
    case kafka
    case mongo
    case duckdb

    var titleResource: LocalizedStringResource {
        switch self {
        case .sql: "关系型数据库插件"
        case .kafka: "Kafka 消息插件"
        case .mongo: "MongoDB 文档数据库插件"
        case .duckdb: "DuckDB 跨源联邦 SQL 插件"
        }
    }

    var title: String { WorkbenchLocalization.string(titleResource) }
    func title(locale: Locale) -> String { WorkbenchLocalization.string(titleResource, locale: locale) }

    var expectedProtocol: Int {
        switch self {
        case .sql: 4
        case .kafka: 1
        case .mongo: 1
        case .duckdb: 1
        }
    }

    var binaryName: String {
        switch self {
        case .sql: "fastshell-plugin-sql"
        case .kafka: "fastshell-plugin-kafka"
        case .mongo: "fastshell-plugin-mongo"
        case .duckdb: "fastshell-plugin-duckdb"
        }
    }

    var bundleFolderName: String { "\(rawValue).fsplugin" }

    var summaryDetail: LocalizedStringResource {
        switch self {
        case .sql:
            "支持 PostgreSQL、MySQL、MariaDB、SQL Server、Oracle、达梦 DM8 与人大金仓 KingbaseES。"
        case .kafka:
            "支持 Broker 节点、主题分区、消费组积压查看、消息预览发布与 Schema Registry。"
        case .mongo:
            "支持 MongoDB 副本集、分片集群、SRV 连接、BSON 文档查询编辑、聚合管道与索引管理。"
        case .duckdb:
            "按需加载的 DuckDB 引擎：Parquet/CSV/JSON/Excel、S3/OSS 对象、API 响应与数据库结果跨源 JOIN，零截断精确聚合。"
        }
    }
}

struct NativePluginManifest: Codable, Equatable, Sendable {
    let version: Int
    let id: String
    let pluginVersion: String
    let protocolVersion: Int
    let executable: String
    let size: Int
    let sha256: String

    private enum CodingKeys: String, CodingKey {
        case version, id, pluginVersion
        case protocolVersion = "protocol"
        case executable, size, sha256
    }
}

enum NativePluginVerifier {
    static let maxManifestBytes = 8192
    static let maxBinaryBytes = 160 * 1024 * 1024
    static let maxArchiveBytes = 128 * 1024 * 1024

    struct VerifiedPluginBundle: Equatable, Sendable {
        let bundleDirectory: URL
        let executableURL: URL
        let manifest: NativePluginManifest
    }

    private struct FileStatFingerprint: Equatable, Sendable {
        let dev: dev_t
        let ino: UInt64
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int
        let mode: mode_t

        init?(regularFileAt path: String) {
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            self.dev = info.st_dev
            self.ino = UInt64(info.st_ino)
            self.size = info.st_size
            self.mtimeSec = info.st_mtimespec.tv_sec
            self.mtimeNsec = info.st_mtimespec.tv_nsec
            self.ctimeSec = info.st_ctimespec.tv_sec
            self.ctimeNsec = info.st_ctimespec.tv_nsec
            self.mode = info.st_mode
        }
    }

    private struct CacheKey: Hashable, Sendable {
        let plugin: NativePluginID
        let bundlePath: String
    }

    private struct CachedVerdict: Sendable {
        let manifestStat: FileStatFingerprint
        let binaryStat: FileStatFingerprint
        let verifiedBundle: VerifiedPluginBundle?
    }

    private final class VerificationCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [CacheKey: CachedVerdict] = [:]

        func lookup(key: CacheKey, manifestStat: FileStatFingerprint, binaryStat: FileStatFingerprint) -> VerifiedPluginBundle?? {
            lock.lock()
            defer { lock.unlock() }
            guard let cached = entries[key],
                  cached.manifestStat == manifestStat,
                  cached.binaryStat == binaryStat else {
                return nil
            }
            return .some(cached.verifiedBundle)
        }

        func store(key: CacheKey, manifestStat: FileStatFingerprint, binaryStat: FileStatFingerprint, verifiedBundle: VerifiedPluginBundle?) {
            lock.lock()
            entries[key] = CachedVerdict(manifestStat: manifestStat, binaryStat: binaryStat, verifiedBundle: verifiedBundle)
            lock.unlock()
        }

        func invalidate(bundlePath: String?) {
            lock.lock()
            if let bundlePath {
                entries = entries.filter { $0.key.bundlePath != bundlePath }
            } else {
                entries.removeAll()
            }
            lock.unlock()
        }
    }

    private static let cache = VerificationCache()

    static func invalidateCache(for bundleDirectory: URL? = nil) {
        cache.invalidate(bundlePath: bundleDirectory?.standardizedFileURL.path)
    }

    static func verifiedExecutable(in bundleDirectory: URL, plugin: NativePluginID) -> URL? {
        verifiedBundle(in: bundleDirectory, plugin: plugin)?.executableURL
    }

    static func verifiedBundle(in bundleDirectory: URL, plugin: NativePluginID) -> VerifiedPluginBundle? {
        guard isRealDirectory(bundleDirectory) else { return nil }
        let manifestURL = bundleDirectory.appendingPathComponent("manifest.json", isDirectory: false)
        let binDir = bundleDirectory.appendingPathComponent("bin", isDirectory: true)
        guard isRealDirectory(binDir) else { return nil }
        let binaryURL = binDir.appendingPathComponent(plugin.binaryName, isDirectory: false)

        guard let manifestStat = FileStatFingerprint(regularFileAt: manifestURL.path),
              let binaryStat = FileStatFingerprint(regularFileAt: binaryURL.path) else {
            return nil
        }

        let key = CacheKey(plugin: plugin, bundlePath: bundleDirectory.standardizedFileURL.path)
        if let hit = cache.lookup(key: key, manifestStat: manifestStat, binaryStat: binaryStat) {
            return hit
        }

        let verified: VerifiedPluginBundle?
        if let manifestBytes = readRegularFile(manifestURL, maxBytes: maxManifestBytes),
           let manifest = try? JSONDecoder().decode(NativePluginManifest.self, from: manifestBytes),
           manifest.version == 1,
           manifest.id == plugin.rawValue,
           !manifest.pluginVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           manifest.protocolVersion == plugin.expectedProtocol,
           manifest.executable == "bin/\(plugin.binaryName)",
           (1...maxBinaryBytes).contains(manifest.size),
           manifest.sha256.utf8.count == 64,
           manifest.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
           matchesRegularExecutable(binaryURL, size: manifest.size, digest: manifest.sha256),
           hasValidCodeSignature(binaryURL) {
            verified = VerifiedPluginBundle(bundleDirectory: bundleDirectory, executableURL: binaryURL, manifest: manifest)
        } else {
            verified = nil
        }

        if let postManifest = FileStatFingerprint(regularFileAt: manifestURL.path),
           let postBinary = FileStatFingerprint(regularFileAt: binaryURL.path),
           postManifest == manifestStat, postBinary == binaryStat {
            cache.store(key: key, manifestStat: manifestStat, binaryStat: binaryStat, verifiedBundle: verified)
        }
        return verified
    }

    static func stripQuarantineRecursively(at root: URL) {
        _ = removexattr(root.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: nil,
            options: []
        ) else { return }
        for case let item as URL in enumerator {
            _ = removexattr(item.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        }
    }

    static func isRealDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink == false
    }

    static func readRegularFile(_ url: URL, maxBytes: Int) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              (1...Int64(maxBytes)).contains(info.st_size),
              let data = try? handle.read(upToCount: maxBytes + 1),
              data.count == Int(info.st_size) else {
            return nil
        }
        return data
    }

    static func matchesRegularExecutable(_ path: URL, size: Int, digest: String) -> Bool {
        let fd = open(path.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size == size, (info.st_mode & 0o111) != 0 else { return false }
        var hash = SHA256()
        do {
            var read = 0
            while let chunk = try handle.read(upToCount: 131_072), !chunk.isEmpty {
                read += chunk.count
                guard read <= size else { return false }
                hash.update(data: chunk)
            }
            return read == size && hash.finalize().map { String(format: "%02x", $0) }.joined() == digest
        } catch {
            return false
        }
    }

    static func hasValidCodeSignature(_ binaryURL: URL) -> Bool {
        var staticCode: SecStaticCode?
        let flags = SecCSFlags(rawValue: 0)
        guard SecStaticCodeCreateWithPath(binaryURL as CFURL, flags, &staticCode) == errSecSuccess,
              let staticCode else { return false }
        let checkFlags = SecCSFlags(rawValue: UInt32(kSecCSCheckAllArchitectures))
        return SecStaticCodeCheckValidity(staticCode, checkFlags, nil) == errSecSuccess
    }
}

extension JDBCEngine {
    var title: String {
        switch self {
        case .postgres: "PostgreSQL"
        case .mysql: "MySQL"
        case .mariadb: "MariaDB"
        case .sqlite: "SQLite"
        case .sqlServer: "SQL Server"
        case .oracle: "Oracle"
        case .clickHouse: "ClickHouse"
        case .dm: WorkbenchLocalization.string("达梦 DM8")
        case .kingbase: WorkbenchLocalization.string("人大金仓 KingbaseES")
        }
    }

    func title(locale: Locale) -> String {
        switch self {
        case .dm: WorkbenchLocalization.string("达梦 DM8", locale: locale)
        case .kingbase: WorkbenchLocalization.string("人大金仓 KingbaseES", locale: locale)
        default: title
        }
    }

    var symbol: String {
        switch self {
        case .postgres: "cylinder.split.1x2"
        case .mariadb: "externaldrive"
        case .sqlite: "cylinder.fill"
        default: "cylinder"
        }
    }

    var port: UInt16? {
        switch self {
        case .postgres: 5432
        case .mysql, .mariadb: 3306
        case .sqlite: nil
        case .sqlServer: 1433
        case .oracle: 1521
        case .clickHouse: 8443
        case .dm: 5236
        case .kingbase: 54321
        }
    }

    func defaultPort(for tls: JDBCTLS) -> UInt16? {
        if self == .clickHouse && tls == .local { return 8123 }
        if self == .oracle && tls == .verify { return 2484 }
        return port
    }
}

actor JDBCDriverStore {
    enum Status: Equatable, Sendable {
        case builtIn, bundled, missing, ready, invalid

        var isAvailable: Bool {
            switch self {
            case .builtIn, .bundled, .ready: true
            case .missing, .invalid: false
            }
        }

        var titleResource: LocalizedStringResource {
            switch self {
            case .builtIn: "内置"
            case .bundled: "插件已加载"
            case .missing: "未安装"
            case .ready: "插件已加载"
            case .invalid: "校验未通过"
            }
        }

        var title: String { WorkbenchLocalization.string(titleResource) }
        func title(locale: Locale) -> String { WorkbenchLocalization.string(titleResource, locale: locale) }
    }

    static let sqlPluginName = NativePluginID.sql.title

    private let root: URL?
    private let bundledRoot: URL?
    private var installing = false

    static var defaultBundledRoot: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("Plugins", isDirectory: true)
    }

    init(root: URL? = nil, bundledRoot: URL? = JDBCDriverStore.defaultBundledRoot) {
        self.root = root
        self.bundledRoot = bundledRoot
    }

    static func supportDirectory() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            .appendingPathComponent("com.fastshell.workbench", isDirectory: true)
    }

    static var currentMacAssetTag: String {
        #if arch(x86_64)
        "macos-x86_64"
        #else
        "macos-arm64"
        #endif
    }

    static func appVersion() -> String {
        if let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !ver.trimmingCharacters(in: .whitespaces).isEmpty {
            return ver
        }
        return "1.1.0"
    }

    static func pluginReleaseURLs(for plugin: NativePluginID, version: String = appVersion()) -> [URL] {
        let filename = "FastShell-Plugin-\(plugin.rawValue)-\(version)-\(currentMacAssetTag).tar.gz"
        var urls: [URL] = []
        if let customBase = ProcessInfo.processInfo.environment["FASTSHELL_PLUGIN_BASE_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !customBase.isEmpty,
           let base = URL(string: customBase.hasSuffix("/") ? customBase : customBase + "/"),
           let customURL = URL(string: filename, relativeTo: base)?.absoluteURL {
            urls.append(customURL)
        }
        if let gh = URL(string: "https://github.com/LYX9527/fast-shell/releases/download/v\(version)/\(filename)") {
            urls.append(gh)
        }
        return urls
    }

    private nonisolated func pluginsDirectory() throws -> URL {
        try root ?? Self.supportDirectory().appendingPathComponent("Plugins", isDirectory: true)
    }

    private nonisolated func installedBundleURL(_ plugin: NativePluginID) throws -> URL {
        try pluginsDirectory().appendingPathComponent(plugin.bundleFolderName, isDirectory: true)
    }

    private nonisolated func bundledPluginURL(_ plugin: NativePluginID) -> URL? {
        bundledRoot?.appendingPathComponent(plugin.bundleFolderName, isDirectory: true)
    }

    private nonisolated func bestVerifiedBundledPlugin(_ plugin: NativePluginID) -> NativePluginVerifier.VerifiedPluginBundle? {
        var candidates: [NativePluginVerifier.VerifiedPluginBundle] = []
        if let bundled = bundledPluginURL(plugin),
           let verified = NativePluginVerifier.verifiedBundle(in: bundled, plugin: plugin) {
            candidates.append(verified)
        }
        if bundledRoot == Self.defaultBundledRoot,
           let builtIn = Bundle.main.builtInPlugInsURL?.appendingPathComponent(plugin.bundleFolderName, isDirectory: true),
           builtIn.path != bundledPluginURL(plugin)?.path,
           let verified = NativePluginVerifier.verifiedBundle(in: builtIn, plugin: plugin) {
            candidates.append(verified)
        }
        guard var chosen = candidates.first else { return nil }
        for item in candidates.dropFirst() {
            if let itemVer = UpdateVersion.comparable(item.manifest.pluginVersion),
               let chosenVer = UpdateVersion.comparable(chosen.manifest.pluginVersion),
               itemVer > chosenVer {
                chosen = item
            }
        }
        return chosen
    }

    /// Selects the highest-version verified plugin bundle across user-installed and bundled locations,
    /// preferring user-installed on tie so online updates override older or matching bundled plugins.
    nonisolated func activePluginBundle(_ plugin: NativePluginID) throws -> (bundle: NativePluginVerifier.VerifiedPluginBundle, isUserInstalled: Bool)? {
        let installedURL = try installedBundleURL(plugin)
        let userVerified = NativePluginVerifier.verifiedBundle(in: installedURL, plugin: plugin)
        let bundledVerified = bestVerifiedBundledPlugin(plugin)

        switch (userVerified, bundledVerified) {
        case let (.some(user), .some(bundled)):
            if let userVer = UpdateVersion.comparable(user.manifest.pluginVersion),
               let bundledVer = UpdateVersion.comparable(bundled.manifest.pluginVersion),
               bundledVer > userVer {
                return (bundled, false)
            }
            return (user, true)
        case let (.some(user), .none):
            return (user, true)
        case let (.none, .some(bundled)):
            return (bundled, false)
        case (.none, .none):
            return nil
        }
    }

    nonisolated func installedPluginVersion(_ plugin: NativePluginID) -> String? {
        (try? activePluginBundle(plugin))?.bundle.manifest.pluginVersion
    }

    nonisolated func allInstalledPluginVersions() -> [NativePluginID: String] {
        var versions: [NativePluginID: String] = [:]
        for plugin in NativePluginID.allCases {
            if let ver = installedPluginVersion(plugin) {
                versions[plugin] = ver
            }
        }
        return versions
    }

    func sqlPluginStatus() throws -> Status {
        try pluginStatus(.sql)
    }

    func pluginStatus(_ plugin: NativePluginID) throws -> Status {
        if let active = try activePluginBundle(plugin) {
            return active.isUserInstalled ? .ready : .bundled
        }
        let installed = try installedBundleURL(plugin)
        do {
            let values = try installed.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink == false else { return .invalid }
            return .invalid
        } catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) {
            if let bundled = bundledPluginURL(plugin), FileManager.default.fileExists(atPath: bundled.path) {
                return .invalid
            }
            return .missing
        } catch {
            return .invalid
        }
    }

    func statuses() throws -> (Status, [JDBCEngine: Status]) {
        let sql = try pluginStatus(.sql)
        var map: [JDBCEngine: Status] = [:]
        for engine in JDBCEngine.allCases {
            map[engine] = engine.isBuiltInNative ? .builtIn : sql
        }
        return (sql, map)
    }

    func status(_ engine: JDBCEngine?) throws -> Status {
        guard let engine else { return try pluginStatus(.sql) }
        return engine.isBuiltInNative ? .builtIn : try pluginStatus(.sql)
    }

    nonisolated func verifiedPluginExecutable(_ plugin: NativePluginID) throws -> URL? {
        try activePluginBundle(plugin)?.bundle.executableURL
    }

    func installSQLPlugin(allowOverwrite: Bool = false,
                          onProgress: NativePluginDownload.ProgressHandler? = nil) async throws {
        try await installPlugin(.sql, allowOverwrite: allowOverwrite, onProgress: onProgress)
    }

    func installPlugin(_ plugin: NativePluginID,
                       allowOverwrite: Bool = false,
                       onProgress: NativePluginDownload.ProgressHandler? = nil) async throws {
        guard !installing else { throw JDBCError(localizing: "已有插件正在下载安装。") }
        installing = true
        defer { installing = false }
        if !allowOverwrite {
            let current = try pluginStatus(plugin)
            if current == .bundled || current == .ready { return }
        }

        let target = try installedBundleURL(plugin)
        let (stage, archive) = try prepareInstallStage(for: plugin, target: target)
        let asset = await NativePluginDownload.resolveAsset(for: plugin)
        try await NativePluginDownload.fetch(asset: asset, into: archive, onProgress: onProgress)
        try await extractAndCommit(archive: archive, stage: stage, target: target, plugin: plugin)
    }

    func importPluginArchive(_ plugin: NativePluginID, from sourceURL: URL) async throws {
        guard !installing else { throw JDBCError(localizing: "已有插件正在下载安装。") }
        installing = true
        defer { installing = false }

        let target = try installedBundleURL(plugin)
        let (stage, archive) = try prepareInstallStage(for: plugin, target: target)
        if NativePluginVerifier.isRealDirectory(sourceURL) {
            let sourceBundle: URL
            if sourceURL.lastPathComponent == plugin.bundleFolderName {
                sourceBundle = sourceURL
            } else {
                sourceBundle = sourceURL.appendingPathComponent(plugin.bundleFolderName, isDirectory: true)
            }
            let stagedBundle = try copyVerifiedDirectoryBundle(from: sourceBundle, into: stage, plugin: plugin)
            try commitVerifiedBundle(stagedBundle, to: target, plugin: plugin)
            return
        }
        try copyRegularFile(from: sourceURL, to: archive, maxBytes: NativePluginVerifier.maxArchiveBytes, mode: 0o600)
        try await extractAndCommit(archive: archive, stage: stage, target: target, plugin: plugin)
    }

    private func prepareInstallStage(for plugin: NativePluginID, target: URL) throws -> (JDBCScratch, URL) {
        let parent = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard NativePluginVerifier.isRealDirectory(parent) else {
            throw JDBCError(localizing: "本机插件目录无效。")
        }
        let stage = try JDBCScratch(parent: parent, prefix: ".install-\(plugin.rawValue)")
        let archive = stage.url.appendingPathComponent("\(plugin.rawValue).tar.gz")
        return (stage, archive)
    }

    private nonisolated func copyVerifiedDirectoryBundle(from sourceBundle: URL, into stage: JDBCScratch, plugin: NativePluginID) throws -> URL {
        let scoped = sourceBundle.startAccessingSecurityScopedResource()
        defer { if scoped { sourceBundle.stopAccessingSecurityScopedResource() } }
        guard NativePluginVerifier.isRealDirectory(sourceBundle) else {
            throw JDBCError(localizing: "未找到对应的插件内容，请确认选择了匹配的插件包。")
        }
        let stagedBundle = stage.url.appendingPathComponent(plugin.bundleFolderName, isDirectory: true)
        let stagedBinDir = stagedBundle.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: stagedBinDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try copyRegularFile(
            from: sourceBundle.appendingPathComponent("manifest.json", isDirectory: false),
            to: stagedBundle.appendingPathComponent("manifest.json", isDirectory: false),
            maxBytes: NativePluginVerifier.maxManifestBytes,
            mode: 0o644
        )
        try copyRegularFile(
            from: sourceBundle.appendingPathComponent("bin/\(plugin.binaryName)", isDirectory: false),
            to: stagedBinDir.appendingPathComponent(plugin.binaryName, isDirectory: false),
            maxBytes: NativePluginVerifier.maxBinaryBytes,
            mode: 0o755
        )
        return stagedBundle
    }

    private nonisolated func copyRegularFile(from sourceURL: URL, to destination: URL, maxBytes: Int, mode: mode_t) throws {
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
        let srcFD = open(sourceURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard srcFD >= 0 else {
            throw JDBCError(localizing: "无法读取所选插件文件，请选择有效的本地插件安装包。")
        }
        let srcHandle = FileHandle(fileDescriptor: srcFD, closeOnDealloc: true)
        var info = stat()
        guard fstat(srcFD, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              (1...Int64(maxBytes)).contains(info.st_size) else {
            throw JDBCError(localizing: "插件文件大小无效或超过上限。")
        }
        let dstFD = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard dstFD >= 0 else {
            throw JDBCError(localizing: "无法创建插件安装暂存文件。")
        }
        let dstHandle = FileHandle(fileDescriptor: dstFD, closeOnDealloc: true)
        var copied: Int64 = 0
        while let chunk = try srcHandle.read(upToCount: 131_072), !chunk.isEmpty {
            copied += Int64(chunk.count)
            guard copied <= Int64(maxBytes) else {
                throw JDBCError(localizing: "插件包超过大小上限。")
            }
            try dstHandle.write(contentsOf: chunk)
        }
        guard copied == info.st_size else {
            throw JDBCError(localizing: "插件包读取不完整，请重试。")
        }
        _ = fchmod(dstFD, mode)
    }

    private func extractAndCommit(archive: URL, stage: JDBCScratch, target: URL, plugin: NativePluginID) async throws {
        let extractDir = stage.url.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            process.arguments = ["-xzf", archive.path, "--no-same-owner", "--no-same-permissions", "-C", extractDir.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.environment = ["PATH": "/usr/bin:/bin", "COPYFILE_DISABLE": "1"]
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw JDBCError(localizing: "无法解压插件安装包，请确认所选文件完整有效。")
            }
        }.value

        let extractedBundle = extractDir.appendingPathComponent(plugin.bundleFolderName, isDirectory: true)
        try commitVerifiedBundle(extractedBundle, to: target, plugin: plugin)
    }

    private func commitVerifiedBundle(_ stagedBundle: URL, to target: URL, plugin: NativePluginID) throws {
        NativePluginVerifier.stripQuarantineRecursively(at: stagedBundle)
        guard NativePluginVerifier.verifiedBundle(in: stagedBundle, plugin: plugin) != nil else {
            throw JDBCError(localizing: "插件校验未通过或与当前类型不匹配，未安装任何内容。")
        }

        try Task.checkCancellation()
        if renameatx_np(AT_FDCWD, stagedBundle.path, AT_FDCWD, target.path, UInt32(RENAME_EXCL)) == 0 {
            NativePluginVerifier.invalidateCache(for: target)
            return
        }
        if errno == EEXIST {
            if renameatx_np(AT_FDCWD, stagedBundle.path, AT_FDCWD, target.path, UInt32(RENAME_SWAP)) == 0 {
                NativePluginVerifier.invalidateCache(for: target)
                return
            }
        }
        throw JDBCError(localizing: "无法完成插件安装，请检查磁盘空间和目录权限。")
    }

    func removeSQLPlugin() throws {
        try removePlugin(.sql)
    }

    func removePlugin(_ plugin: NativePluginID) throws {
        guard !installing else { throw JDBCError(localizing: "请等待插件安装完成。") }
        let target = try installedBundleURL(plugin)
        let parentDir = target.deletingLastPathComponent()
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let parentFD = open(parentDir.path, flags)
        if parentFD == -1 {
            if errno == ENOENT { return }
            throw JDBCError(localizing: "无法访问本机插件目录。")
        }
        defer { close(parentFD) }

        var targetStat = stat()
        if fstatat(parentFD, plugin.bundleFolderName, &targetStat, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return }
            throw JDBCError(localizing: "无法检查要卸载的插件目录。")
        }
        guard (targetStat.st_mode & S_IFMT) == S_IFDIR else {
            throw JDBCError(localizing: "本地插件目录状态异常，已取消卸载。")
        }

        let topItems = try FileManager.default.contentsOfDirectory(atPath: target.path)
        let allowedTop: Set<String> = ["manifest.json", "manifest.sig", "bin"]
        guard topItems.allSatisfy(allowedTop.contains) else {
            throw JDBCError(localizing: "插件目录含有非托管文件，未卸载。")
        }
        let binURL = target.appendingPathComponent("bin", isDirectory: true)
        if FileManager.default.fileExists(atPath: binURL.path) {
            guard NativePluginVerifier.isRealDirectory(binURL) else {
                throw JDBCError(localizing: "插件 bin 路径异常，未卸载。")
            }
            let binItems = try FileManager.default.contentsOfDirectory(atPath: binURL.path)
            guard binItems.allSatisfy({ $0 == plugin.binaryName }) else {
                throw JDBCError(localizing: "插件 bin 目录含有非托管文件，未卸载。")
            }
        }
        try FileManager.default.removeItem(at: target)
        NativePluginVerifier.invalidateCache(for: target)
    }

    func executable(for engine: JDBCEngine) throws -> JDBCLaunch {
        if engine.isBuiltInNative {
            return .builtIn(engine)
        }
        guard let binary = try verifiedPluginExecutable(.sql) else {
            throw JDBCError(localizing: "关系型数据库插件未安装或校验未通过，请先安装插件。")
        }
        return .plugin(executable: binary, engine: engine)
    }
}
