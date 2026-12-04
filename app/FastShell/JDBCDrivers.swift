import CryptoKit
import Darwin
import Foundation
import Security

struct JDBCError: LocalizedError, Sendable {
    let errorDescription: String?
    let requiresEditRefresh: Bool
    init(_ message: String, requiresEditRefresh: Bool = false) {
        errorDescription = message
        self.requiresEditRefresh = requiresEditRefresh
    }
}

struct JDBCArtifact: Sendable {
    let url: URL
    let filename: String
    let size: Int
    let digest: String

    static func maven(_ path: String, size: Int, digest: String) -> Self {
        .init(url: URL(string: "https://repo.maven.apache.org/maven2/\(path)")!,
              filename: String(path.split(separator: "/").last!), size: size, digest: digest)
    }

    func valid(at path: URL) -> Bool {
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

/// Only engines verified against isolated databases appear in the product registry.
enum JDBCEngine: String, Identifiable, CaseIterable, Codable, Sendable {
    case postgres = "POSTGRES", mysql = "MYSQL", mariadb = "MARIADB", sqlite = "SQLITE"
    var id: Self { self }
    var title: String { switch self { case .postgres: "PostgreSQL"; case .mysql: "MySQL"; case .mariadb: "MariaDB"; case .sqlite: "SQLite" } }
    var symbol: String { switch self { case .postgres: "cylinder.split.1x2"; case .mysql: "cylinder"; case .mariadb: "externaldrive"; case .sqlite: "cylinder.fill" } }
    var port: UInt16? { switch self { case .postgres: 5432; case .mysql, .mariadb: 3306; case .sqlite: nil } }
    var version: String { switch self { case .postgres: "42.7.15"; case .mysql: "9.7.0"; case .mariadb: "3.5.8"; case .sqlite: "3.54.1.0" } }
    var license: String {
        switch self {
        case .postgres: "BSD 2-Clause"
        case .mysql: "GPLv2 + Universal FOSS Exception"
        case .mariadb: "LGPL-2.1-or-later"
        case .sqlite: "Apache-2.0 / SQLite public domain"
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
        }
    }
}

actor JDBCDriverStore {
    enum Status: Equatable, Sendable {
        case missing, ready, invalid
        var title: String { switch self { case .missing: "未安装"; case .ready: "已安装"; case .invalid: "校验失败" } }
    }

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
            return engine.artifacts.allSatisfy { $0.valid(at: directory.appendingPathComponent($0.filename)) } ? .ready : .invalid
        }
        return Self.verifyRuntime(directory) ? .ready : .invalid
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
        guard !installing else { throw JDBCError("已有驱动正在下载。") }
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
                guard process.terminationStatus == 0 else { throw JDBCError("无法解压已校验的 Java 运行时。") }
            }.value
            install = stage.url.appendingPathComponent(Self.runtimeFolder, isDirectory: true)
            guard Self.verifyRuntime(install) else { throw JDBCError("Java 运行时签名或版本不符。") }
        }
        try Task.checkCancellation()
        if try status(engine) == .missing { try FileManager.default.moveItem(at: install, to: target) }
        else { _ = try FileManager.default.replaceItemAt(target, withItemAt: install, options: .usingNewMetadataOnly) }
    }

    func remove(_ engine: JDBCEngine?) throws {
        guard !installing else { throw JDBCError("请等待安装完成。") }
        if try status(engine) != .missing { try FileManager.default.removeItem(at: location(engine)) }
    }

    func executable(for engine: JDBCEngine, bridge: URL? = nil) throws -> JDBCLaunch {
        guard try status(nil) == .ready, try status(engine) == .ready else {
            throw JDBCError("Java 运行时或此数据库的 JDBC 驱动未安装或校验失败。请打开「驱动管理」。")
        }
        guard let bridge = bridge ?? Bundle.main.url(forResource: "FastShellJDBC", withExtension: "jar") else {
            throw JDBCError("缺少 FastShell JDBC 工作进程。请重新安装应用。")
        }
        let directory = try location(engine)
        let jars = [bridge] + engine.artifacts.map { directory.appendingPathComponent($0.filename) }
        guard jars.allSatisfy({ !$0.path.contains(":") }) else { throw JDBCError("JDBC 工作进程路径不能包含冒号。") }
        return JDBCLaunch(java: try location(nil).appendingPathComponent("Contents/Home/bin/java"),
                          classpath: jars.map(\.path).joined(separator: ":"), engine: engine)
    }
}

struct JDBCLaunch: Sendable {
    let java: URL
    let classpath: String
    let engine: JDBCEngine
}

final class JDBCScratch: @unchecked Sendable {
    let url: URL
    init(parent: URL = FileManager.default.temporaryDirectory, prefix: String = "fastshell-jdbc") throws {
        var bytes = Array(parent.appendingPathComponent(prefix + ".XXXXXX").path.utf8CString)
        guard let path = mkdtemp(&bytes) else { throw JDBCError("无法建立私有临时目录。") }
        url = URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}

enum JDBCDownload {
    static func get(_ artifact: JDBCArtifact, into file: URL) async throws {
        guard artifact.url.scheme == "https" else { throw JDBCError("驱动下载只允许 HTTPS。") }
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
            throw JDBCError("下载文件与发布清单不一致，未安装任何内容。")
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
