import CryptoKit
import Darwin
import Foundation
import Security
import WorkbenchConnectors

struct JDBCArtifact: Sendable {
    let url: URL
    let filename: String
    let size: Int
    let digest: String

    static func maven(_ path: String, size: Int, digest: String) -> Self {
        .init(url: URL(string: "https://repo.maven.apache.org/maven2/\(path)")!,
              filename: String(path.split(separator: "/").last!), size: size, digest: digest)
    }

    func valid(at path: URL) -> Bool { Self.matches(path, size: size, digest: digest) }

    static func matches(_ path: URL, size: Int, digest: String) -> Bool {
        let fd = open(path.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size == size else { return false }
        var hash = SHA256()
        do {
            var read = 0
            while let chunk = try handle.read(upToCount: 131_072), !chunk.isEmpty {
                read += chunk.count
                guard read <= size else { return false }
                hash.update(data: chunk)
            }
            return read == size && hash.finalize().map { String(format: "%02x", $0) }.joined() == digest
        } catch { return false }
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
        case .dm: "DM"
        case .kingbase: "KingbaseES"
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

    var version: String {
        switch self {
        case .postgres: "42.7.15"
        case .mysql: "9.7.0"
        case .mariadb: "3.5.8"
        case .sqlite: "3.54.1.0"
        default: "local" // Separate location, not a vendor version.
        }
    }

    var localDriverDetail: LocalizedStringResource {
        switch self {
        case .sqlServer: "导入支持 Java 21 的 Microsoft JDBC 驱动 JAR。"
        case .oracle: "导入支持 Java 21 的 Oracle Thin JDBC 驱动 JAR（无需钱包）。"
        case .clickHouse: "导入 ClickHouse JDBC v2 的 all JAR（包含依赖）。"
        case .dm: "导入支持 Java 21 的达梦 DM8 JDBC 驱动 JAR。"
        case .kingbase: "导入支持 Java 21 的 KingbaseES JDBC 驱动 JAR。"
        default: ""
        }
    }

    var license: String {
        switch self {
        case .postgres: "BSD 2-Clause"
        case .mysql: "GPLv2 + Universal FOSS Exception"
        case .mariadb: "LGPL-2.1-or-later"
        case .sqlite: "Apache-2.0 / SQLite public domain"
        default: ""
        }
    }
    var artifacts: [JDBCArtifact] {
        let slf4j = JDBCArtifact.maven("org/slf4j/slf4j-api/2.0.17/slf4j-api-2.0.17.jar", size: 69_908,
                                      digest: "7b751d952061954d5abfed7181c1f645d336091b679891591d63329c622eb832")
        switch self {
        case .postgres:
            return [
                .maven("org/postgresql/postgresql/42.7.15/postgresql-42.7.15.jar", size: 1_223_422,
                       digest: "9776fca62dfc84f312d5c1aff9791f6f3cf56d518a8eca4a3a8dca7a95ef8881"),
                .maven("org/checkerframework/checker-qual/3.55.1/checker-qual-3.55.1.jar", size: 241_885,
                       digest: "857658c8bdcbff794949a8d9922f88d63ee3751c203c7cd7d21ea97f9e745288"),
            ]
        case .mysql:
            return [
                .maven("com/mysql/mysql-connector-j/9.7.0/mysql-connector-j-9.7.0.jar", size: 2_607_237,
                       digest: "0353648eaa1c91e0f4020c959abf756bc866ffd583df22ae6b6f6e0cbd43eb44"),
                .maven("com/google/protobuf/protobuf-java/4.31.1/protobuf-java-4.31.1.jar", size: 1_873_183,
                       digest: "d60dfe7c68a0d38a248cca96924f289dc7e1966a887ee7cae397701af08575ae"),
            ]
        case .mariadb:
            return [.maven("org/mariadb/jdbc/mariadb-java-client/3.5.8/mariadb-java-client-3.5.8.jar", size: 767_410,
                           digest: "6127dc7858047b3d4482899139640b0e2ab2b8abdeb708cfb8c011117771cddf"), slf4j]
        case .sqlite:
            return [.maven("org/xerial/sqlite-jdbc/3.54.1.0/sqlite-jdbc-3.54.1.0.jar", size: 12_132_578,
                           digest: "f8dce420a6016278497f4f0560f65602b9db858de141b541cf91a4644ebe4639"), slf4j]
        default: return []
        }
    }
}

actor JDBCDriverStore {
    enum Status: Equatable, Sendable {
        case missing, ready, invalid
        var title: String { switch self { case .missing: WorkbenchLocalization.string("未安装"); case .ready: WorkbenchLocalization.string("已安装"); case .invalid: WorkbenchLocalization.string("校验失败") } }
    }

    private struct ImportReceipt: Codable {
        let version: Int
        let engine: JDBCEngine
        let size: Int
        let sha256: String
    }

    private static let maxJarBytes = 128 * 1024 * 1024
    private static let importedJar = "driver.jar"
    private static let importReceipt = "receipt.json"
    private static let badJar = JDBCError(localizing: "不是此数据库可用的 JDBC 驱动 JAR，或该文件超过 128 MiB、包含外部依赖路径。")

    static let runtimeName = "Temurin 21.0.13.1+2"
    private static let runtimeFolder = "jdk-21.0.13.1+2-jre"
    private static let runtime = JDBCArtifact(
        url: URL(string: "https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jre_aarch64_mac_hotspot_21.0.13.1_2.tar.gz")!,
        filename: "temurin21-arm64.tar.gz", size: 47_946_379,
        digest: "848feb1906c7de79de4f8391636042193fbd46eff86e26299506c4656f62c260")

    private let root: URL?
    private var installing = false
    init(root: URL? = nil) { self.root = root }

    static func supportDirectory() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            .appendingPathComponent("com.fastshell.workbench", isDirectory: true)
    }

    private nonisolated func location(_ engine: JDBCEngine?) throws -> URL {
        let base = try root ?? Self.supportDirectory().appendingPathComponent("DatabaseDrivers", isDirectory: true)
        return if let engine { base.appendingPathComponent("\(engine.rawValue.lowercased())-\(engine.version)", isDirectory: true) }
        else { base.appendingPathComponent(Self.runtimeFolder, isDirectory: true) }
    }

    func statuses() throws -> (Status, [JDBCEngine: Status]) {
        try (status(nil), Dictionary(uniqueKeysWithValues: JDBCEngine.allCases.map { ($0, try status($0)) }))
    }

    func status(_ engine: JDBCEngine?) throws -> Status {
        try Self.status(at: location(engine), engine: engine)
    }

    /// A local-only lookup for features sharing the database driver's pinned runtime.
    nonisolated func verifiedJavaExecutable() throws -> URL? {
        let directory = try location(nil)
        guard Self.status(at: directory, engine: nil) == .ready else { return nil }
        return directory.appendingPathComponent("Contents/Home/bin/java")
    }

    private static func status(at directory: URL, engine: JDBCEngine?) -> Status {
        do {
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink == false else { return .invalid }
        } catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) { return .missing }
        catch { return .invalid }
        if let engine {
            if engine.requiresLocalDriver { return verifiedImport(at: directory, engine: engine) ? .ready : .invalid }
            return engine.artifacts.allSatisfy { $0.valid(at: directory.appendingPathComponent($0.filename)) } ? .ready : .invalid
        }
        return Self.verifyRuntime(directory) ? .ready : .invalid
    }

    private static func verifiedImport(at directory: URL, engine: JDBCEngine) -> Bool {
        // The JAR manifest may refer to optional sibling dependencies. No additional files are allowed on this classpath.
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: directory.path),
              Set(contents) == [importedJar, importReceipt] else { return false }
        let fd = open(directory.appendingPathComponent(importReceipt).path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, (1...4096).contains(info.st_size),
              let bytes = try? handle.read(upToCount: 4097), bytes.count == info.st_size,
              let receipt = try? JSONDecoder().decode(ImportReceipt.self, from: bytes),
              receipt.version == 1, receipt.engine == engine, (1...maxJarBytes).contains(receipt.size),
              receipt.sha256.utf8.count == 64, receipt.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return false }
        return JDBCArtifact.matches(directory.appendingPathComponent(importedJar), size: receipt.size, digest: receipt.sha256)
    }

    func importDriver(_ engine: JDBCEngine, from file: URL) throws {
        guard engine.requiresLocalDriver else { throw Self.badJar }
        guard !installing else { throw JDBCError(localizing: "请等待安装完成。") }
        guard try status(engine) == .missing else { throw JDBCError(localizing: "请先移除现有的本地 JDBC 驱动，再导入。") }
        guard let java = try verifiedJavaExecutable() else { throw JDBCError(localizing: "导入 JDBC 驱动前，请先安装共享 Java 运行时。") }
        guard let bridge = Bundle.main.url(forResource: "FastShellJDBC", withExtension: "jar") else {
            throw JDBCError(localizing: "缺少 FastShell JDBC 工作进程。请重新安装应用。")
        }
        guard !bridge.path.contains(":") else { throw JDBCError(localizing: "JDBC 工作进程路径不能包含冒号。") }
        guard file.isFileURL, file.pathExtension.lowercased() == "jar" else { throw Self.badJar }
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Self.badJar }
        let source = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              (1...Int64(Self.maxJarBytes)).contains(info.st_size) else { throw Self.badJar }

        let target = try location(engine)
        let parent = target.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stage = try JDBCScratch(parent: parent, prefix: ".import")
        let directory = stage.url.appendingPathComponent("driver", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let jar = directory.appendingPathComponent(Self.importedJar)
        guard fm.createFile(atPath: jar.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        let dest = try FileHandle(forWritingTo: jar)
        defer { try? dest.close() }
        var size = 0
        var hash = SHA256()
        while let chunk = try source.read(upToCount: 131_072), !chunk.isEmpty {
            try Task.checkCancellation()
            size += chunk.count
            guard size <= info.st_size else { throw Self.badJar }
            try dest.write(contentsOf: chunk)
            hash.update(data: chunk)
        }
        guard size == info.st_size else { throw Self.badJar }
        try dest.synchronize()

        let probe = Process()
        probe.executableURL = java
        probe.currentDirectoryURL = stage.url
        probe.arguments = ["-Xmx128m", "-Djava.io.tmpdir=\(stage.url.path)", "-cp", bridge.path,
                           "fastshell.jdbc.Worker", "--inspect-driver", engine.rawValue, jar.path]
        probe.environment = ["PATH": "/usr/bin:/bin", "HOME": stage.url.path]
        probe.standardInput = FileHandle.nullDevice
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        try probe.run()
        probe.waitUntilExit()
        guard probe.terminationStatus == 0 else { throw Self.badJar }

        let receipt = ImportReceipt(version: 1, engine: engine, size: size,
                                    sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())
        let receiptURL = directory.appendingPathComponent(Self.importReceipt)
        try JSONEncoder().encode(receipt).write(to: receiptURL)
        guard chmod(receiptURL.path, 0o600) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try Task.checkCancellation()
        try fm.moveItem(at: directory, to: target) // Publish both files atomically; never overwrite a driver.
    }

    private static func verifyRuntime(_ path: URL) -> Bool {
        var code: SecStaticCode?, requirement: SecRequirement?
        let rule = "anchor apple generic and certificate leaf[subject.OU] = \"JCDTMS22B4\""
        let flags = SecCSFlags(rawValue: 0)
        let checkFlags = SecCSFlags(rawValue: UInt32(kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode))
        // Pin the vendor on both the complete bundle seal and bin/java, not just the launcher.
        guard SecRequirementCreateWithString(rule as CFString, flags, &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(path as CFURL, flags, &code) == errSecSuccess, let bundle = code,
              SecStaticCodeCheckValidity(bundle, checkFlags, requirement) == errSecSuccess else { return false }
        let home = path.appendingPathComponent("Contents/Home", isDirectory: true)
        guard let release = try? String(contentsOf: home.appendingPathComponent("release"), encoding: .utf8),
              release.split(separator: "\n").contains("JAVA_RUNTIME_VERSION=\"21.0.13.1+2-LTS\"") else { return false }
        guard SecStaticCodeCreateWithPath(home.appendingPathComponent("bin/java") as CFURL, flags, &code) == errSecSuccess,
              let executable = code else { return false }
        return SecStaticCodeCheckValidity(executable, checkFlags, requirement) == errSecSuccess
    }

    func install(_ engine: JDBCEngine?) async throws {
        guard engine?.requiresLocalDriver != true else { throw JDBCError(localizing: "此数据库需要导入本地 JDBC 驱动 JAR。") }
        guard !installing else { throw JDBCError(localizing: "已有驱动正在下载。") }
        installing = true
        defer { installing = false }
        guard try status(engine) != .ready else { return }
        let target = try location(engine)
        let parent = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stage = try JDBCScratch(parent: parent, prefix: ".install")
        let install: URL
        if let engine {
            for artifact in engine.artifacts { try await JDBCDownload.get(artifact, into: stage.url.appendingPathComponent(artifact.filename)) }
            install = stage.url.appendingPathComponent("driver", isDirectory: true)
            try FileManager.default.createDirectory(at: install, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            for artifact in engine.artifacts {
                try FileManager.default.moveItem(at: stage.url.appendingPathComponent(artifact.filename), to: install.appendingPathComponent(artifact.filename))
            }
        } else {
            let archive = stage.url.appendingPathComponent(Self.runtime.filename)
            try await JDBCDownload.get(Self.runtime, into: archive)
            let directory = stage.url
            try await Task.detached(priority: .utility) {
                // The archive has a pinned SHA-256 and no links; extraction occurs in a private directory.
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
                process.arguments = ["-xf", archive.path, "--no-same-owner", "--no-same-permissions", "-C", directory.path]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                process.environment = ["PATH": "/usr/bin:/bin", "COPYFILE_DISABLE": "1"]
                try process.run()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { throw JDBCError(localizing: "无法解压已校验的 Java 运行时。") }
            }.value
            install = stage.url.appendingPathComponent(Self.runtimeFolder, isDirectory: true)
            guard Self.verifyRuntime(install) else { throw JDBCError(localizing: "Java 运行时签名或版本不符。") }
        }
        try Task.checkCancellation()
        if try status(engine) == .missing { try FileManager.default.moveItem(at: install, to: target) }
        else { _ = try FileManager.default.replaceItemAt(target, withItemAt: install, options: .usingNewMetadataOnly) }
    }

    func remove(_ engine: JDBCEngine?) throws {
        guard !installing else { throw JDBCError(localizing: "请等待安装完成。") }
        if try status(engine) != .missing { try FileManager.default.removeItem(at: location(engine)) }
    }

    func executable(for engine: JDBCEngine, bridge: URL? = nil) throws -> JDBCLaunch {
        guard try status(nil) == .ready, try status(engine) == .ready else {
            throw JDBCError(localizing: "Java 运行时或此数据库的 JDBC 驱动未安装或校验失败。请打开「驱动管理」。")
        }
        guard let bridge = bridge ?? Bundle.main.url(forResource: "FastShellJDBC", withExtension: "jar") else {
            throw JDBCError(localizing: "缺少 FastShell JDBC 工作进程。请重新安装应用。")
        }
        let directory = try location(engine)
        let filenames = engine.requiresLocalDriver ? [Self.importedJar] : engine.artifacts.map(\.filename)
        let jars = [bridge] + filenames.map { directory.appendingPathComponent($0) }
        guard jars.allSatisfy({ !$0.path.contains(":") }) else { throw JDBCError(localizing: "JDBC 工作进程路径不能包含冒号。") }
        return JDBCLaunch(java: try location(nil).appendingPathComponent("Contents/Home/bin/java"),
                          classpath: jars.map(\.path).joined(separator: ":"), engine: engine)
    }
}


enum JDBCDownload {
    static func get(_ artifact: JDBCArtifact, into file: URL) async throws {
        guard artifact.url.scheme == "https" else { throw JDBCError(localizing: "驱动下载只允许 HTTPS。") }
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 180
        let delegate = AllowVendorRedirect(runtime: artifact.url.host == "github.com", maximum: artifact.size)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (temp, response) = try await session.download(from: artifact.url)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard (response as? HTTPURLResponse)?.statusCode == 200, artifact.valid(at: temp) else {
            throw JDBCError(localizing: "下载文件与发布清单不一致，未安装任何内容。")
        }
        try FileManager.default.moveItem(at: temp, to: file)
    }
}

private final class AllowVendorRedirect: NSObject, URLSessionDownloadDelegate {
    private let runtime: Bool
    private let maximum: Int
    init(runtime: Bool, maximum: Int) { self.runtime = runtime; self.maximum = maximum }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let allowed = runtime && request.url?.scheme == "https" &&
            request.url?.host.map { ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains($0) } == true
        completionHandler(allowed ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > maximum || totalBytesExpectedToWrite > maximum { downloadTask.cancel() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
