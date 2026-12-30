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
    static let version = "1.0.0"

    private let store: JDBCDriverStore
    private let overrideBinary: URL?
    private var installing = false
    private var activeRequests = 0

    init(root: URL? = nil, bundledRoot: URL? = JDBCDriverStore.defaultBundledRoot, overrideBinary: URL? = nil) {
        self.store = JDBCDriverStore(root: root, bundledRoot: bundledRoot)
        self.overrideBinary = overrideBinary
    }

    func status() async throws -> JDBCDriverStore.Status {
        if let overrideBinary {
            return FileManager.default.isExecutableFile(atPath: overrideBinary.path) ? .ready : .invalid
        }
        return try await store.pluginStatus(.kafka)
    }

    func available() async throws -> Bool {
        try await status().isAvailable
    }

    func install() async throws {
        guard !installing else { throw KafkaClientError("Kafka 插件正在安装。") }
        guard activeRequests == 0 else { throw KafkaClientError("Kafka 仍有操作正在运行，请等待完成后再安装。") }
        installing = true
        defer { installing = false }
        try Task.checkCancellation()
        await KafkaDaemonPool.shared.shutdown()
        do {
            try await store.installPlugin(.kafka)
        } catch let error as JDBCError {
            throw KafkaClientError(error.localizationResource ?? "未能安装 Kafka 插件。请检查网络连接与本机存储空间。")
        }
    }

    func importArchive(from sourceURL: URL) async throws {
        guard !installing else { throw KafkaClientError("Kafka 插件正在安装。") }
        guard activeRequests == 0 else { throw KafkaClientError("Kafka 仍有操作正在运行，请等待完成后再安装。") }
        installing = true
        defer { installing = false }
        try Task.checkCancellation()
        await KafkaDaemonPool.shared.shutdown()
        do {
            try await store.importPluginArchive(.kafka, from: sourceURL)
        } catch let error as JDBCError {
            throw KafkaClientError(error.localizationResource ?? "未能导入 Kafka 插件包。")
        }
    }

    func uninstall() async throws {
        guard !installing else { throw KafkaClientError("请等待 Kafka 插件安装完成。") }
        guard activeRequests == 0 else { throw KafkaClientError("Kafka 仍有操作正在运行，请等待完成后再卸载。") }
        await KafkaDaemonPool.shared.shutdown()
        do {
            try await store.removePlugin(.kafka)
        } catch let error as JDBCError {
            throw KafkaClientError(error.localizationResource ?? "未能卸载 Kafka 插件。请检查本机插件目录和权限。")
        }
    }

    func withLaunch<T: Sendable>(_ run: @Sendable (KafkaLaunch) async throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard !installing else { throw KafkaClientError("Kafka 插件正在安装。") }
        let launch = try executable()
        activeRequests += 1
        defer { activeRequests -= 1 }
        return try await run(launch)
    }

    private func executable() throws -> KafkaLaunch {
        if let overrideBinary {
            guard FileManager.default.isExecutableFile(atPath: overrideBinary.path) else {
                throw KafkaClientError("Kafka 插件不可用。")
            }
            return KafkaLaunch(executable: overrideBinary)
        }
        guard let binary = try store.verifiedPluginExecutable(.kafka) else {
            throw KafkaClientError("Kafka 插件未安装或校验未通过，请先安装插件。")
        }
        return KafkaLaunch(executable: binary)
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

    func requestDaemonJSON(_ operation: String, paramsData: Data) async throws -> Data {
        try await drivers.withLaunch { launch in
            try Task.checkCancellation()
            return try await KafkaDaemonPool.shared.executeDaemonJSON(
                executable: launch.executable,
                operation: operation,
                connection: connection,
                password: password,
                paramsData: paramsData
            )
        }
    }

    func request(_ operation: String, _ arguments: [Data] = []) async throws -> [KafkaRow] {
        try await drivers.withLaunch { launch in
            try Task.checkCancellation()
            do {
                return try await KafkaDaemonPool.shared.execute(
                    executable: launch.executable,
                    operation: operation,
                    connection: connection,
                    password: password,
                    arguments: arguments
                )
            } catch let err as KafkaClientError where err.isTransportFallbackEligible {
                let canceled = OSAllocatedUnfairLock(initialState: false)
                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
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
}

struct KafkaLaunch: Sendable {
    let executable: URL
}

struct KafkaClientError: LocalizedError {
    private let message: LocalizedStringResource
    let isTransportFallbackEligible: Bool
    var errorDescription: String? { WorkbenchLocalization.string(message) }
    init(_ message: LocalizedStringResource, fallbackEligible: Bool = false) {
        self.message = message
        self.isTransportFallbackEligible = fallbackEligible
    }

    static let requestLimit = Self("Kafka 请求无效或超过大小上限。")
    static let responseLimit = Self("Kafka 结果超过大小上限。请缩小查询范围；如果这是写入操作，请先刷新确认结果。")
    static let transport = Self("Kafka 插件进程未正常完成；如果这是写入操作，请先刷新确认结果，不要直接重试。", fallbackEligible: true)
    static let timeout = Self("Kafka 操作超时；如果这是写入操作，请先刷新确认结果，不要直接重试。")

    static func remote(_ code: Data) -> Self {
        switch String(decoding: code, as: UTF8.self) {
        case "INVALID_REQUEST": Self("Kafka 请求无效。")
        case "INVALID_SECURITY": Self("Kafka 连接安全设置无效。")
        case "INVALID_CLIENT_CERT": Self("无法读取 Kafka 客户端证书。请检查 PKCS#12 文件及其密码。")
        case "DRIVER_UNAVAILABLE", "DRIVER_VERSION": Self("Kafka 插件不可用或版本不符。请重新安装插件。")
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
            throw KafkaClientError("无法建立 Kafka 插件进程通道。")
        }
        process.executableURL = launch.executable
        process.arguments = []
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": scratch.url.path, "TMPDIR": scratch.url.path]
        process.currentDirectoryURL = scratch.url
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [scratch] _ in withExtendedLifetime(scratch) {} }
        try checkCancellation()
        let deadline = ContinuousClock.now + .seconds(30)
        do { try process.run() }
        catch { throw KafkaClientError("无法启动已安装的 Kafka 插件。") }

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
                let count = request.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                    write(writeFD, raw.baseAddress!.advanced(by: offset), request.count - offset)
                }
                if count > 0 { offset += count }
                else if count < 0 && errno != EAGAIN && errno != EINTR && errno != EPIPE {
                    throw KafkaClientError.transport
                }
                if offset == request.count || (count < 0 && errno == EPIPE) {
                    inputClosed = true
                    try? writer.close()
                }
            }
        }
    }
}
