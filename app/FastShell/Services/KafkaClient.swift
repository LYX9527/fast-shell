import Darwin
import Foundation
import os
import WorkbenchConnectors

struct KafkaRow: Sendable {
    let kind: String
    let fields: [Data]

    func text(_ index: Int) -> String {
        guard fields.indices.contains(index) else { return "" }
        return String(decoding: fields[index], as: UTF8.self)
    }
}

actor KafkaDriverStore {
    static let shared = KafkaDriverStore()
    static let title = "Kafka"
    static let version = "4.1.2"

    // Public kafka-clients POM runtime dependencies. LZ4 and Snappy use
    // compatible patched releases; no test or OSGi-only dependencies are installed.
    static let artifacts: [JDBCArtifact] = [
        .maven("org/apache/kafka/kafka-clients/\(version)/kafka-clients-\(version).jar", size: 9_769_826,
               digest: "afe861c05067f4018a3148d73c1ed1e5fc90808757c15b043527d7e535a5d431"),
        .maven("com/github/luben/zstd-jni/1.5.6-10/zstd-jni-1.5.6-10.jar", size: 7_305_999,
               digest: "b6c3237e24b8252a5a9c3a0e1ae30ef8f323412e74bd358548b7a9e527d676df"),
        .maven("at/yawk/lz4/lz4-java/1.15.0/lz4-java-1.15.0.jar", size: 848_523,
               digest: "4f0a8d784f069573b983cb96309d1edf1ecb23e48ff2b39a684c37621407ab19"),
        .maven("org/xerial/snappy/snappy-java/1.1.10.12/snappy-java-1.1.10.12.jar", size: 2_448_671,
               digest: "1c03ce77b3f2e926c25a952612e372404d80bc88c6c8052bede964804fabd732"),
        .maven("org/slf4j/slf4j-api/1.7.36/slf4j-api-1.7.36.jar", size: 41_125,
               digest: "d3ef575e3e4979678dc01bf1dcce51021493b4d11fb7f1be8ad982877c16a1c0"),
    ]

    private let root: URL?
    private let runtime: JDBCDriverStore
    private let bridge: URL?
    private var installing = false
    private var activeRequests = 0

    init(root: URL? = nil, runtime: JDBCDriverStore = JDBCDriverStore(), bridge: URL? = nil) {
        self.root = root
        self.runtime = runtime
        self.bridge = bridge
    }

    /// Checks only the Kafka JARs; the shared runtime has its own entry in Driver Management.
    func status() throws -> JDBCDriverStore.Status {
        let directory = try location()
        do {
            _ = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        } catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) {
            return .missing
        } catch { return .invalid }
        return Self.validArtifacts(at: directory) ? .ready : .invalid
    }

    /// Checks local installer state without contacting Maven, GitHub, or the broker.
    func available() throws -> Bool {
        try status() == .ready && runtime.verifiedJavaExecutable() != nil
    }

    /// The only download entry point; call from an explicit Install action.
    func install() async throws {
        guard !installing else { throw KafkaClientError("Kafka 驱动正在安装。") }
        guard activeRequests == 0 else { throw KafkaClientError("Kafka 仍有操作正在运行，请等待完成后再安装。") }
        installing = true
        defer { installing = false }
        try Task.checkCancellation()
        if try runtime.verifiedJavaExecutable() == nil { try await runtime.install(nil) }
        try Task.checkCancellation()
        let target = try location()
        if Self.validArtifacts(at: target) { return }
        let parent = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard Self.isDirectory(parent) else { throw KafkaClientError("Kafka 驱动目录无效。") }
        let stage = try JDBCScratch(parent: parent, prefix: ".install-kafka")
        let files = stage.url.appendingPathComponent("drivers", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for artifact in Self.artifacts {
            try Task.checkCancellation()
            try await JDBCDownload.get(artifact, into: files.appendingPathComponent(artifact.filename))
        }
        guard Self.validArtifacts(at: files) else { throw KafkaClientError("Kafka 驱动校验失败，未安装。") }
        try Task.checkCancellation()
        // Publish the entire directory at once, including when replacing corrupt contents.
        // A swapped-out directory stays inside the private staging area and is removed with it.
        if renameatx_np(AT_FDCWD, files.path, AT_FDCWD, target.path, UInt32(RENAME_EXCL)) == 0 { return }
        if errno == EEXIST {
            if Self.validArtifacts(at: target) { return }
            if renameatx_np(AT_FDCWD, files.path, AT_FDCWD, target.path, UInt32(RENAME_SWAP)) == 0 { return }
        }
        throw KafkaClientError("无法发布已校验的 Kafka 驱动。")
    }

    /// Remove only the pinned JAR entries. Directory-relative operations do not follow a
    /// linked driver directory or recursively delete anything placed inside it.
    func uninstall() throws {
        guard !installing else { throw KafkaClientError("请等待 Kafka 驱动安装完成。") }
        guard activeRequests == 0 else { throw KafkaClientError("Kafka 仍有操作正在运行，请等待完成后再卸载。") }
        let target = try location()
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let parent: Int32
        if let root {
            parent = open(root.path, flags)
        } else {
            let support = try JDBCDriverStore.supportDirectory()
            let fd = open(support.path, flags)
            if fd == -1 {
                if errno == ENOENT { return }
                throw Self.uninstallFailure
            }
            defer { close(fd) }
            parent = openat(fd, "KafkaDrivers", flags)
        }
        if parent == -1 {
            if errno == ENOENT { return }
            throw Self.uninstallFailure
        }
        defer { close(parent) }
        let folder = target.lastPathComponent
        let directory = openat(parent, folder, flags)
        if directory == -1 {
            if errno == ENOENT { return }
            throw Self.uninstallFailure
        }
        defer { close(directory) }
        let names = Set(Self.artifacts.map(\.filename))
        // Refuse unexpected contents instead of deleting them or reporting a misleading success.
        let actual = try FileManager.default.contentsOfDirectory(atPath: target.path)
        guard actual.allSatisfy(names.contains) else {
            throw KafkaClientError("Kafka 驱动目录含有非托管文件，未卸载。请检查本机驱动目录。")
        }
        for name in actual {
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG || info.st_mode & S_IFMT == S_IFLNK else {
                throw Self.uninstallFailure
            }
        }
        for name in actual where unlinkat(directory, name, 0) != 0 {
            throw Self.uninstallFailure
        }
        guard unlinkat(parent, folder, AT_REMOVEDIR) == 0 else { throw Self.uninstallFailure }
    }

    private static let uninstallFailure = KafkaClientError("未能卸载 Kafka 驱动。请检查本机驱动目录和权限后重试。")

    func withLaunch(_ run: @Sendable (KafkaLaunch) async throws -> [KafkaRow]) async throws -> [KafkaRow] {
        try Task.checkCancellation()
        guard !installing else { throw KafkaClientError("Kafka 驱动正在安装。") }
        let launch = try executable()
        activeRequests += 1
        defer { activeRequests -= 1 }
        return try await run(launch)
    }

    private func executable() throws -> KafkaLaunch {
        let directory = try location()
        guard Self.validArtifacts(at: directory), let java = try runtime.verifiedJavaExecutable() else {
            throw KafkaClientError("Java 运行时或 Kafka 驱动未安装或校验失败。请先安装驱动。")
        }
        guard let worker = bridge ?? Bundle.main.url(forResource: "FastShellKafka", withExtension: "jar"),
              worker.isFileURL,
              let values = try? worker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink == false else {
            throw KafkaClientError("缺少 FastShell Kafka 工作进程。请重新安装应用。")
        }
        let jars = [worker] + Self.artifacts.map { directory.appendingPathComponent($0.filename) }
        guard jars.allSatisfy({ !$0.path.contains(":") }) else {
            throw KafkaClientError("Kafka 工作进程路径不能包含冒号。")
        }
        return KafkaLaunch(java: java, classpath: jars.map(\.path).joined(separator: ":"))
    }

    private func location() throws -> URL {
        let base = try root ?? JDBCDriverStore.supportDirectory().appendingPathComponent("KafkaDrivers", isDirectory: true)
        return base.appendingPathComponent("kafka-\(Self.version)", isDirectory: true)
    }

    private static func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink == false
    }

    private static func validArtifacts(at directory: URL) -> Bool {
        isDirectory(directory.deletingLastPathComponent()) && isDirectory(directory) && artifacts.allSatisfy {
            $0.valid(at: directory.appendingPathComponent($0.filename))
        }
    }
}

struct KafkaClient: Sendable {
    private let connection: KafkaConnection
    private let password: String?
    private let drivers: KafkaDriverStore

    init(connection: KafkaConnection, password: String?, drivers: KafkaDriverStore = .shared) {
        self.connection = connection
        self.password = password
        self.drivers = drivers
    }

    func request(_ operation: String, _ arguments: [Data] = []) async throws -> [KafkaRow] {
        try await drivers.withLaunch { launch in
            try Task.checkCancellation()
            let canceled = OSAllocatedUnfairLock(initialState: false)
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    // Polling a child process must not block Swift's cooperative executor.
                    DispatchQueue.global(qos: .utility).async {
                        do {
                            let rows = try KafkaChild.run(launch, operation: operation, connection: connection,
                                                          password: password, arguments: arguments, canceled: canceled)
                            continuation.resume(returning: rows)
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            } onCancel: {
                canceled.withLock { $0 = true }
            }
        }
    }
}

struct KafkaLaunch: Sendable {
    let java: URL
    let classpath: String
}

private struct KafkaClientError: LocalizedError {
    private let message: LocalizedStringResource
    var errorDescription: String? { WorkbenchLocalization.string(message) }
    init(_ message: LocalizedStringResource) { self.message = message }

    static let requestLimit = Self("Kafka 请求无效或超过大小上限。")
    static let responseLimit = Self("Kafka 结果超过大小上限。请缩小查询范围；如果这是写入操作，请先刷新确认结果。")
    static let transport = Self("Kafka 工作进程未正常完成；如果这是写入操作，请先刷新确认结果，不要直接重试。")
    static let timeout = Self("Kafka 操作超时；如果这是写入操作，请先刷新确认结果，不要直接重试。")

    static func remote(_ code: Data) -> Self {
        // Never display arbitrary worker, broker, TLS, or registry error text.
        switch String(decoding: code, as: UTF8.self) {
        case "INVALID_REQUEST": Self("Kafka 请求无效。")
        case "INVALID_SECURITY": Self("Kafka 连接安全设置无效。")
        case "INVALID_CLIENT_CERT": Self("无法读取 Kafka 客户端证书。请检查 PKCS#12 文件及其密码。")
        case "DRIVER_UNAVAILABLE", "DRIVER_VERSION": Self("Kafka 驱动不可用或版本不符。请重新安装驱动。")
        case "TIMEOUT": timeout
        case "WRITE_OUTCOME_UNKNOWN": Self("无法确认 Kafka 是否已经写入。请先刷新核对结果，不要直接重试。")
        case "AUTHENTICATION_FAILED": Self("Kafka 身份验证失败。请检查账号、密码及认证方式。")
        case "AUTHORIZATION_FAILED": Self("Kafka 账户没有执行此操作所需的权限。")
        case "TLS_FAILED": Self("Kafka TLS 验证失败。请检查证书及代理主机名。")
        case "TOPIC_NOT_FOUND": Self("找不到 Kafka 主题。")
        case "TOPIC_EXISTS": Self("Kafka 主题已存在。")
        case "GROUP_NOT_FOUND": Self("找不到 Kafka 消费者组。")
        case "GROUP_NOT_EMPTY": Self("Kafka 消费者组仍有活动成员。")
        case "INVALID_CONFIGURATION": Self("Kafka 配置无效或不支持。")
        case "RECORD_TOO_LARGE": Self("Kafka 消息超过大小上限。")
        case "OFFSET_OUT_OF_RANGE": Self("Kafka 偏移量不在有效范围内。")
        case "BROKER_UNAVAILABLE": Self("Kafka 代理不可达。请检查地址及端口。")
        case "LIMIT_EXCEEDED": responseLimit
        case "REGISTRY_INVALID_URL": Self("Schema Registry 地址无效。")
        case "REGISTRY_NOT_FOUND": Self("在 Schema Registry 中找不到此项。")
        case "REGISTRY_FAILED": Self("Schema Registry 请求失败。请检查地址、TLS 及访问权限。")
        default: Self("Kafka 操作失败；如果这是写入操作，请先刷新确认结果。")
        }
    }
}

private enum KafkaWire {
    static let inputLimit = 3 * 1024 * 1024
    static let outputLimit = 8 * 1024 * 1024
    private static let rowKinds: Set<String> = ["health", "broker", "topic", "partition", "config", "group", "member",
                                                "offset", "record", "cursor", "produced", "schema", "limited"]

    static func encode(_ operation: String, _ connection: KafkaConnection, _ password: String?, _ arguments: [Data]) throws -> Data {
        guard (1...64).contains(operation.utf8.count),
              operation.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }),
              arguments.count <= 64 else { throw KafkaClientError.requestLimit }
        var bytes = Data(operation.utf8)
        func append(_ field: Data) throws {
            // Reserve one byte each for the tab and the request's trailing LF.
            guard field.count <= inputLimit,
                  4 * ((field.count + 2) / 3) + 2 <= inputLimit - bytes.count else { throw KafkaClientError.requestLimit }
            bytes.append(9)
            bytes.append(field.base64EncodedData())
        }
        for field in [connection.bootstrap, connection.protocolName, connection.mechanismName, connection.username,
                      password ?? "", connection.caPEM ?? "", connection.clientPKCS12 ?? "", connection.schemaRegistry ?? ""] {
            guard field.utf8.count <= inputLimit else { throw KafkaClientError.requestLimit }
            try append(Data(field.utf8))
        }
        for field in arguments { try append(field) }
        bytes.append(10)
        return bytes
    }

    static func decode(_ bytes: Data, operation: String, succeeded: Bool) throws -> [KafkaRow] {
        guard bytes.last == 10 else { throw KafkaClientError.transport }
        let rowLimit = 10_000
        let lines = bytes.dropLast().split(separator: 10, maxSplits: rowLimit + 1, omittingEmptySubsequences: false)
        guard let terminal = lines.last, lines.count <= rowLimit + 1 else { throw KafkaClientError.transport }
        var rows = [KafkaRow]()
        rows.reserveCapacity(lines.count - 1)
        for (index, line) in lines.dropLast().enumerated() {
            let tokens = line.split(separator: 9, maxSplits: 65, omittingEmptySubsequences: false)
            guard let token = tokens.first, tokens.count <= 65, token.count <= 9,
                  let kind = String(data: token, encoding: .ascii), rowKinds.contains(kind) else { throw KafkaClientError.transport }
            if kind == "limited" {
                guard (operation == "topics" || operation == "groups"), tokens.count == 1,
                      index == lines.count - 2 else { throw KafkaClientError.transport }
            }
            rows.append(KafkaRow(kind: kind, fields: try tokens.dropFirst().map(decodeField)))
        }
        if terminal.elementsEqual("OK".utf8), succeeded { return rows }
        let tokens = terminal.split(separator: 9, maxSplits: 2, omittingEmptySubsequences: false)
        if tokens.count == 2, tokens[0].elementsEqual("ERROR".utf8), (1...128).contains(tokens[1].count) {
            throw KafkaClientError.remote(try decodeField(tokens[1]))
        }
        throw KafkaClientError.transport
    }

    private static func decodeField(_ token: Data) throws -> Data {
        guard let decoded = Data(base64Encoded: token), decoded.base64EncodedData() == token else {
            throw KafkaClientError.transport
        }
        return decoded
    }
}

private enum KafkaChild {
    private static let active = OSAllocatedUnfairLock(initialState: 0)

    static func run(_ launch: KafkaLaunch, operation: String, connection: KafkaConnection,
                    password: String?, arguments: [Data], canceled: OSAllocatedUnfairLock<Bool>) throws -> [KafkaRow] {
        func checkCancellation() throws {
            if canceled.withLock({ $0 }) { throw CancellationError() }
        }
        try checkCancellation()
        guard active.withLock({ count in
            guard count < 6 else { return false }
            count += 1
            return true
        }) else { throw KafkaClientError("Kafka 有其他操作正在运行，请等待完成。") }
        defer { active.withLock { $0 -= 1 } }
        var request = try KafkaWire.encode(operation, connection, password, arguments)
        defer { request.resetBytes(in: request.startIndex..<request.endIndex) }
        let scratch = try JDBCScratch(prefix: "fastshell-kafka")
        let input = Pipe(), output = Pipe(), process = Process()
        let writer = input.fileHandleForWriting, reader = output.fileHandleForReading
        let writeFD = writer.fileDescriptor, readFD = reader.fileDescriptor
        defer {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
            try? writer.close()
            try? reader.close()
        }
        guard [writer, reader, input.fileHandleForReading, output.fileHandleForWriting].allSatisfy({
            fcntl($0.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0
        }), fcntl(writeFD, F_SETFL, O_NONBLOCK) == 0, fcntl(writeFD, F_SETNOSIGPIPE, 1) == 0,
            fcntl(readFD, F_SETFL, O_NONBLOCK) == 0 else {
            throw KafkaClientError("无法建立 Kafka 工作进程通道。")
        }
        process.executableURL = launch.java
        process.arguments = ["-Xmx192m", "-XX:MaxDirectMemorySize=64m", "-XX:+DisableAttachMechanism",
                             "-XX:-HeapDumpOnOutOfMemoryError", "-XX:+ExitOnOutOfMemoryError",
                             "-XX:-CreateCoredumpOnCrash", "-XX:ErrorFile=/dev/null", "-Dfile.encoding=UTF-8",
                             "-Djava.io.tmpdir=\(scratch.url.path)", "-Duser.home=\(scratch.url.path)",
                             "-cp", launch.classpath, "fastshell.kafka.Worker"]
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": scratch.url.path, "TMPDIR": scratch.url.path]
        process.currentDirectoryURL = scratch.url
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [scratch] _ in withExtendedLifetime(scratch) {} }
        try checkCancellation()
        let deadline = ContinuousClock.now + .seconds(30)
        do { try process.run() }
        catch { throw KafkaClientError("无法启动已校验的 Java 运行时。") }

        var offset = 0, inputClosed = false, endOfOutput = false, result = Data()
        var buffer = [UInt8](repeating: 0, count: 32_768)
        while true {
            try checkCancellation()
            guard ContinuousClock.now < deadline else { throw KafkaClientError.timeout }
            if endOfOutput && !process.isRunning {
                guard process.terminationReason == .exit else { throw KafkaClientError.transport }
                return try KafkaWire.decode(result, operation: operation,
                                            succeeded: process.terminationStatus == 0 && offset == request.count)
            }
            var fds = [pollfd(fd: endOfOutput ? -1 : readFD, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: inputClosed ? -1 : writeFD, events: Int16(POLLOUT), revents: 0)]
            if poll(&fds, nfds_t(fds.count), 40) < 0 {
                if errno == EINTR { continue }
                throw KafkaClientError.transport
            }
            if fds[0].revents != 0 {
                let count = read(readFD, &buffer, buffer.count)
                if count > 0 {
                    guard count <= KafkaWire.outputLimit - result.count else { throw KafkaClientError.responseLimit }
                    result.append(contentsOf: buffer.prefix(count))
                } else if count == 0 { endOfOutput = true }
                else if errno != EAGAIN && errno != EINTR { throw KafkaClientError.transport }
            }
            if fds[1].revents != 0 {
                let count = request.withUnsafeBytes {
                    write(writeFD, $0.baseAddress!.advanced(by: offset), request.count - offset)
                }
                if count > 0 { offset += count }
                else if count < 0 && errno != EAGAIN && errno != EINTR && errno != EPIPE {
                    throw KafkaClientError.transport
                }
                if offset == request.count || (count < 0 && errno == EPIPE) {
                    inputClosed = true
                    try? writer.close() // EOF delimits the variable-length request.
                }
            }
        }
    }
}
