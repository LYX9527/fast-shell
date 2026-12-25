import Darwin
import Foundation
import WorkbenchConnectors

actor MongoPluginStore {
    static let shared = MongoPluginStore()
    private let driverStore = JDBCDriverStore()

    func status() async -> JDBCDriverStore.Status {
        if let builtIn = Bundle.main.builtInPlugInsURL?.appendingPathComponent(NativePluginID.mongo.bundleFolderName, isDirectory: true),
           NativePluginVerifier.verifiedExecutable(in: builtIn, plugin: .mongo) != nil {
            return .bundled
        }
        return (try? await driverStore.pluginStatus(.mongo)) ?? .missing
    }

    func verifiedExecutable() throws -> URL {
        if let exe = try driverStore.verifiedPluginExecutable(.mongo) {
            return exe
        }
        if let builtIn = Bundle.main.builtInPlugInsURL?.appendingPathComponent(NativePluginID.mongo.bundleFolderName, isDirectory: true),
           let exe = NativePluginVerifier.verifiedExecutable(in: builtIn, plugin: .mongo) {
            return exe
        }
        throw MongoClientError.pluginMissing
    }

    func install() async throws {
        try await driverStore.installPlugin(.mongo)
    }

    func importArchive(from url: URL) async throws {
        try await driverStore.importPluginArchive(.mongo, from: url)
    }
}

struct MongoConnectionConfig: Sendable {
    var uri: String = ""
    var host: String = ""
    var port: Int = 27017
    var username: String = ""
    var password: String = ""
    var database: String = "admin"
    var authSource: String = "admin"
    var authMechanism: String = ""
    var tlsEnabled: Bool = false
    var caPem: String = ""
    var insecureSkipVerify: Bool = false
    var tlsServerName: String = ""
    var socks5Proxy: String = ""
    var directConnection: Bool = true

    init(profile: ServiceProfile, password: String?) {
        let opts = profile.mongo ?? MongoConnectionOptions()
        let rawURI = opts.uri?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.username = profile.user
        self.password = password ?? ""
        self.database = opts.database.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "admin" : opts.database
        self.authSource = opts.authSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "admin" : opts.authSource
        self.authMechanism = opts.authMechanism
        self.tlsEnabled = profile.transport.encrypted || rawURI.hasPrefix("mongodb+srv://")
        self.caPem = profile.caPEM ?? ""
        self.insecureSkipVerify = opts.insecureSkipVerify

        if let tunnel = profile.runtimeTunnel {
            if let socks5 = tunnel.socks5Proxy, !socks5.isEmpty {
                // SSH Dynamic SOCKS5 tunnel: preserve original URI or host:port so ReplicaSet & SRV discovery work seamlessly!
                self.uri = rawURI
                self.host = profile.host
                self.port = Int(profile.port)
                self.socks5Proxy = socks5
                self.tlsServerName = ""
                self.directConnection = rawURI.isEmpty ? opts.directConnection : false
            } else {
                // Local TCP port-forward (e.g. K8sTunnelBroker 127.0.0.1:<localPort>): connect directly to forwarded port
                self.uri = ""
                self.host = tunnel.connectHost
                self.port = Int(tunnel.connectPort)
                self.socks5Proxy = ""
                self.tlsServerName = tunnel.tlsServerName
                self.directConnection = true
            }
        } else {
            self.uri = rawURI
            self.host = profile.host
            self.port = Int(profile.port)
            self.socks5Proxy = ""
            self.tlsServerName = ""
            self.directConnection = rawURI.isEmpty ? opts.directConnection : opts.directConnection
        }
    }

    var wireDictionary: [String: Any] {
        var dict: [String: Any] = [
            "port": port,
            "database": database,
            "authSource": authSource,
            "tlsEnabled": tlsEnabled,
            "insecureSkipVerify": insecureSkipVerify,
            "directConnection": directConnection
        ]
        if !uri.isEmpty { dict["uri"] = uri }
        if !host.isEmpty { dict["host"] = host }
        if !username.isEmpty { dict["username"] = username }
        if !password.isEmpty { dict["password"] = password }
        if !authMechanism.isEmpty { dict["authMechanism"] = authMechanism }
        if !caPem.isEmpty { dict["caPem"] = caPem }
        if !tlsServerName.isEmpty { dict["tlsServerName"] = tlsServerName }
        if !socks5Proxy.isEmpty { dict["socks5Proxy"] = socks5Proxy }
        return dict
    }
}

actor MongoDaemonPool {
    static let shared = MongoDaemonPool()

    private struct WireError: Decodable {
        let code: String?
        let serverCode: Int64?
        let codeName: String?
        let message: String?
    }

    private struct RawReplyHead: Decodable {
        let id: String
        let ok: Bool
        let error: WireError?
    }

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutTask: Task<Void, Never>?
    private var scratch: JDBCScratch?
    private var binaryPath: String?
    private var pending: [String: CheckedContinuation<Data, Error>] = [:]

    func shutdown() {
        stdoutTask?.cancel()
        stdoutTask = nil
        try? stdinHandle?.close()
        stdinHandle = nil
        if let proc = process, proc.isRunning {
            kill(proc.processIdentifier, SIGTERM)
        }
        process = nil
        scratch = nil
        binaryPath = nil
        let waiters = pending
        pending.removeAll()
        for (_, cont) in waiters {
            cont.resume(throwing: MongoClientError.transport(""))
        }
    }

    nonisolated func execute(
        op: String,
        conn: MongoConnectionConfig,
        params: [String: Any]? = nil
    ) async throws -> Any {
        let paramsData: Data? = if let params {
            try JSONSerialization.data(withJSONObject: params)
        } else {
            nil
        }
        let rawReply = try await executeRawLine(op: op, conn: conn, paramsData: paramsData)
        guard let root = try JSONSerialization.jsonObject(with: rawReply) as? [String: Any] else {
            throw MongoClientError.transport("")
        }
        return root["result"] ?? [String: Any]()
    }

    private func executeRawLine(
        op: String,
        conn: MongoConnectionConfig,
        paramsData: Data?
    ) async throws -> Data {
        let executable = try await MongoPluginStore.shared.verifiedExecutable()
        try ensureRunning(executable: executable)

        let reqID = UUID().uuidString
        var envelope: [String: Any] = [
            "id": reqID,
            "op": op,
            "conn": conn.wireDictionary
        ]
        if let paramsData, let decodedParams = try? JSONSerialization.jsonObject(with: paramsData) {
            envelope["params"] = decodedParams
        }
        var lineData = try JSONSerialization.data(withJSONObject: envelope)
        lineData.append(10)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                pending[reqID] = continuation
                guard let writer = stdinHandle else {
                    pending.removeValue(forKey: reqID)
                    continuation.resume(throwing: MongoClientError.transport(""))
                    return
                }
                do {
                    try writer.write(contentsOf: lineData)
                } catch {
                    pending.removeValue(forKey: reqID)
                    shutdown()
                    continuation.resume(throwing: MongoClientError.transport(error.localizedDescription))
                }
            }
        } onCancel: {
            Task { await self.cancelRequest(reqID) }
        }
    }

    private func cancelRequest(_ id: String) {
        if let cont = pending.removeValue(forKey: id) {
            cont.resume(throwing: CancellationError())
        }
    }

    private func ensureRunning(executable: URL) throws {
        if let proc = process, proc.isRunning, binaryPath == executable.path, stdinHandle != nil {
            return
        }
        shutdown()
        let tempScratch = try JDBCScratch(prefix: "fastshell-mongo-daemon")
        let inPipe = Pipe()
        let outPipe = Pipe()
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = ["--daemon"]
        proc.environment = ["PATH": "/usr/bin:/bin", "HOME": tempScratch.url.path, "TMPDIR": tempScratch.url.path]
        proc.currentDirectoryURL = tempScratch.url
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try proc.run()

        self.scratch = tempScratch
        self.process = proc
        self.binaryPath = executable.path
        self.stdinHandle = inPipe.fileHandleForWriting

        let reader = outPipe.fileHandleForReading
        self.stdoutTask = Task.detached(priority: .utility) { [weak self] in
            var buffer = Data()
            while !Task.isCancelled {
                let chunk = (try? reader.availableData) ?? Data()
                if chunk.isEmpty {
                    break
                }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[buffer.startIndex..<nl])
                    buffer.removeSubrange(buffer.startIndex...nl)
                    if !line.isEmpty {
                        await self?.deliverLine(line)
                    }
                }
            }
            await self?.handleEOF()
        }
    }

    private func deliverLine(_ line: Data) {
        guard let head = try? JSONDecoder().decode(RawReplyHead.self, from: line) else { return }
        guard let cont = pending.removeValue(forKey: head.id) else { return }
        if head.ok {
            cont.resume(returning: line)
        } else {
            let code = head.error?.code ?? "MONGO_ERROR"
            let msg = head.error?.message ?? WorkbenchLocalization.string("MongoDB 操作失败。")
            cont.resume(throwing: MongoClientError.server(code: code, serverCode: head.error?.serverCode, message: msg))
        }
    }

    private func handleEOF() {
        let waiters = pending
        pending.removeAll()
        process = nil
        stdinHandle = nil
        for (_, cont) in waiters {
            cont.resume(throwing: MongoClientError.transport(""))
        }
    }
}
