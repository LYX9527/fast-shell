import FastShellCore
import Foundation
import WorkbenchConnectors
import WorkbenchCore

enum WorkbenchConnectorCatalog {
    private static let builtIn = Result {
        try ConnectorRegistry([
            JDBCConnector(), HTTPConnector(), VectorConnector(), RedisConnector(), KafkaConnector(), MQTTConnector(),
            RDPConnector(), LocalTerminalConnector(), SSHTerminalConnector(), MoshTerminalConnector(), DockerConnector(), SFTPConnector()
        ])
    }

    static func require<C: Connector>(_ type: C.Type) throws -> C { try builtIn.get().require(type) }
}

// Existing workbench presentation types stay in the host. These adapters unwrap the SDK's
// typed responses without interpreting worker handles as durable object identifiers.
extension JDBCSession {
    func databases(after cursor: JDBCTreeCursor? = nil) async throws -> ConnectorPage<String, JDBCTreeCursor> {
        let page = try listObjects(.catalogs, after: cursor)
        return .init(items: try page.items.map {
            guard case .catalog(let name) = $0 else { throw JDBCError(WorkbenchLocalization.string("数据库对象类型无效。")) }
            return name
        }, next: page.next, limited: page.limited)
    }

    func objects(after cursor: JDBCTreeCursor? = nil) async throws -> ConnectorPage<JDBCObject, JDBCTreeCursor> {
        let page = try listObjects(.relations, after: cursor)
        return .init(items: try page.items.map {
            guard case .relation(let relation) = $0 else { throw JDBCError(WorkbenchLocalization.string("数据库对象类型无效。")) }
            return relation
        }, next: page.next, limited: page.limited)
    }

    func columns(of object: UInt32) async throws -> TabularResult {
        guard case .columns(let result) = try readDetail(.columns(object)) else {
            throw JDBCError(WorkbenchLocalization.string("数据库对象类型无效。"))
        }
        return result
    }

    func definition(of object: UInt32) async throws -> JDBCDDL {
        guard case .definition(let ddl) = try readDetail(.definition(object)) else {
            throw JDBCError(WorkbenchLocalization.string("数据库对象类型无效。"))
        }
        return ddl
    }
}

struct TerminalAdmissionError: Error { let status: Int32 }

struct LocalTerminalConnector: Connector {
    static let id = ConnectorID(rawValue: "terminal.local")
    typealias Configuration = (bridge: CoreBridge, size: TerminalSize, shell: String?)

    @MainActor func connect(_ configuration: Configuration, credential: Void) throws -> TerminalConnectorSession {
        let opened = configuration.bridge.open(configuration.size, shell: configuration.shell)
        guard opened.status == FS_OK else { throw TerminalAdmissionError(status: opened.status) }
        return TerminalConnectorSession(opened.session, bridge: configuration.bridge)
    }
}

struct SSHTerminalConnector: Connector {
    static let id = ConnectorID(rawValue: "terminal.ssh")
    typealias Configuration = (bridge: CoreBridge, route: [ConnectionProfile], size: TerminalSize)

    // Starts an SSH challenge flow. The host still verifies each host key and submits
    // proof or credentials only for the specific native session and challenge.
    @MainActor func connect(_ configuration: Configuration, credential: Void) throws -> TerminalConnectorSession {
        let meta = ConnectionMetadataStore.shared
        let firstHopOpts = configuration.route.first.map { meta.sshPreHopOptions(for: $0.id) } ?? SSHPreHopOptions()
        let finalHopOpts = configuration.route.last.map { meta.sshPreHopOptions(for: $0.id) } ?? SSHPreHopOptions()
        let firstProxy = firstHopOpts.proxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalProxy = finalHopOpts.proxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let proxyURL = !firstProxy.isEmpty ? firstProxy : finalProxy
        let agentForwarding = finalHopOpts.agentForwarding || firstHopOpts.agentForwarding
        let opened = configuration.bridge.openSSH(
            route: configuration.route,
            size: configuration.size,
            proxyURL: proxyURL.isEmpty ? nil : proxyURL,
            agentForwarding: agentForwarding
        )
        guard opened.status == FS_OK else { throw TerminalAdmissionError(status: opened.status) }
        return TerminalConnectorSession(opened.session, bridge: configuration.bridge)
    }
}

struct MoshTerminalConnector: Connector {
    static let id = ConnectorID(rawValue: "terminal.mosh")
    typealias Configuration = (bridge: CoreBridge, route: [ConnectionProfile], size: TerminalSize)

    @MainActor func connect(_ configuration: Configuration, credential: Void) throws -> TerminalConnectorSession {
        // Only use the client sealed inside this application bundle. Never search PATH or run a wrapper.
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/mosh-client", isDirectory: false)
        let attributes = try? helper.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard attributes?.isRegularFile == true, attributes?.isSymbolicLink == false,
              FileManager.default.isExecutableFile(atPath: helper.path) else { throw TerminalAdmissionError(status: FS_UNAVAILABLE) }
        let opened = configuration.bridge.openMosh(route: configuration.route, bundledClient: helper, size: configuration.size)
        guard opened.status == FS_OK else { throw TerminalAdmissionError(status: opened.status) }
        return TerminalConnectorSession(opened.session, bridge: configuration.bridge)
    }
}

@MainActor final class TerminalConnectorSession: OperationSession {
    struct Input: ConnectorOperation {
        let bytes: [UInt8]
        var effect: ConnectorOperationEffect { .unknown }
    }

    let id: UInt64
    private weak var bridge: CoreBridge?
    private(set) var started = false

    init(_ id: UInt64, bridge: CoreBridge) { self.id = id; self.bridge = bridge }

    func markStarted() { started = bridge != nil }
    func markEnded() { bridge = nil; started = false }

    // Synchronous on MainActor to preserve keystroke order and native backpressure.
    // FS_WOULD_BLOCK is not retried by the adapter: the workspace owns pending input.
    func performOperation(_ operation: Input) throws -> Int32 {
        guard let bridge, started else { throw ConnectorSessionError.closed }
        return bridge.write(id, operation.bytes)
    }

    func resize(_ size: TerminalSize) { bridge?.resize(id, size) }

    func close() {
        bridge?.close(id)
        markEnded()
    }
}

// Borrow the authenticated SSH Files lane. Closing an adapter must not disconnect the terminal.
struct SFTPConnector: Connector {
    static let id = ConnectorID(rawValue: "sftp")
    typealias Configuration = (model: WorkspaceModel, sshSession: UInt64, queued: Bool)

    @MainActor func connect(_ configuration: Configuration, credential: Void) throws -> SFTPConnectorSession {
        guard configuration.model.hasRemoteSession(configuration.sshSession) else {
            throw WorkspaceModel.ToolFailure(message: WorkbenchLocalization.string("SSH 会话未连接。"))
        }
        return SFTPConnectorSession(model: configuration.model, id: configuration.sshSession, queued: configuration.queued)
    }
}

@MainActor final class SFTPConnectorSession: QuerySession, OperationSession {
    enum Download: Sendable {
        case stream, snapshot, fresh, checked(String), resume(String), probe
    }

    enum FileCommand: Sendable {
        case download(Download)
        case upload(pipelined: Bool, overwrite: Bool = false, resume: Bool = false, stageToken: String? = nil)
        case replaceEdit(baseline: String)

        var wire: (operation: Int32, options: String) {
            switch self {
            case .download(.stream): return (4, "")
            case .download(.snapshot): return (4, "snapshot-v1")
            case .download(.fresh): return (4, "fresh-v1")
            case let .download(.checked(identity)): return (4, "download-v1:\(identity)")
            case let .download(.resume(identity)): return (4, "resume-v1:\(identity)")
            case .download(.probe): return (10, "")
            case let .upload(pipelined, overwrite, resume, stageToken):
                if resume {
                    let base = overwrite
                        ? (pipelined ? "pipeline-resume-overwrite-v1" : "resume-overwrite-v1")
                        : (pipelined ? "pipeline-resume-v1" : "resume-v1")
                    return (5, stageToken.map { "\(base):\($0)" } ?? base)
                } else if let stageToken {
                    let base = overwrite
                        ? (pipelined ? "pipeline-stage-overwrite-v1" : "stage-overwrite-v1")
                        : (pipelined ? "pipeline-stage-v1" : "stage-v1")
                    return (5, "\(base):\(stageToken)")
                } else {
                    return (5, overwrite ? (pipelined ? "pipeline-overwrite-v1" : "overwrite-v1") : (pipelined ? "pipeline-v1" : ""))
                }
            case let .replaceEdit(baseline): return (11, baseline)
            }
        }
    }

    struct Operation: ConnectorOperation {
        enum Request: Sendable {
            case directory(SFTPDirectoryService.Mutation)
            case file(FileCommand, path: String, descriptor: Int32)
        }
        let request: Request
        let progress: (@MainActor @Sendable (SSHTransferProgress) -> Void)?

        init(_ mutation: SFTPDirectoryService.Mutation, progress: (@MainActor @Sendable (SSHTransferProgress) -> Void)? = nil) {
            self.request = .directory(mutation)
            self.progress = progress
        }

        init(_ file: FileCommand, path: String, descriptor: Int32,
             progress: (@MainActor @Sendable (SSHTransferProgress) -> Void)? = nil) {
            self.request = .file(file, path: path, descriptor: descriptor)
            self.progress = progress
        }

        var effect: ConnectorOperationEffect {
            switch request {
            case .directory(.remove), .file(.replaceEdit, _, _): .destructive
            case let .file(.upload(_, overwrite, _, _), _, _) where overwrite: .destructive
            case .file(.download, _, _): .readOnly
            default: .modifies
            }
        }
    }

    enum Receipt: Sendable {
        case completed
        /// A server may omit the SFTP v3 attributes needed to verify a resume.
        case snapshot(String?)
    }

    private weak var model: WorkspaceModel?
    private let id: UInt64
    private let queued: Bool

    init(model: WorkspaceModel, id: UInt64, queued: Bool) {
        self.model = model
        self.id = id
        self.queued = queued
    }

    /// The host keeps folder traversal and conflict decisions separate from the native lane.
    /// Each request still checks that this adapter is open before borrowing the lane.
    var directoryAccess: SFTPDirectoryService {
        SFTPDirectoryService(readBytes: { request in
            guard let model = self.model else { throw ConnectorSessionError.closed }
            return try await model.sftpDirectoryService(for: self.id, queued: self.queued).readBytes(request)
        }, applyMutation: { request, progress in
            guard let model = self.model else { throw ConnectorSessionError.closed }
            try await model.sftpDirectoryService(for: self.id, queued: self.queued).mutate(request, progress: progress)
        })
    }

    // Return the full native page, including its canonical remote pathname and continuation.
    func executeQuery(_ request: SFTPDirectoryService.Listing) async throws -> RemoteDirectory {
        let page = try await directoryAccess.page(request)
        guard model != nil else { throw ConnectorSessionError.closed }
        return page
    }

    @discardableResult
    func performOperation(_ operation: Operation) async throws -> Receipt {
        guard let model else { throw ConnectorSessionError.closed }
        switch operation.request {
        case let .directory(mutation):
            try await directoryAccess.mutate(mutation, progress: operation.progress)
            return .completed
        case let .file(command, path, descriptor):
            let wire = command.wire
            let run: @MainActor () async throws -> [UInt8] = {
                try await model.sshTool(self.id, operation: wire.operation, path: path, other: wire.options,
                                        fd: descriptor, progress: operation.progress)
            }
            let bytes = try await (queued ? model.waitForFileLane(run) : run())
            if case .download(.snapshot) = command {
                if bytes.isEmpty { return .snapshot(nil) }
                guard bytes.count == 32 else { throw TransferIssue(WorkbenchLocalization.string("服务器返回了无效的下载标识。")) }
                return .snapshot(bytes.map { String(format: "%02x", $0) }.joined())
            }
            return .completed
        }
    }

    func close() { model = nil }
}
