import Foundation
import WorkbenchCore

public enum JDBCEngine: String, Identifiable, CaseIterable, Codable, Sendable {
    case postgres = "POSTGRES", mysql = "MYSQL", mariadb = "MARIADB", sqlite = "SQLITE"
    case sqlServer = "SQLSERVER", oracle = "ORACLE", clickHouse = "CLICKHOUSE", dm = "DM", kingbase = "KINGBASE"
    public var id: Self { self }

    /// Built-in engines run natively inside FastShell with zero plugin download.
    public var isBuiltInNative: Bool {
        self == .sqlite || self == .clickHouse
    }

    /// Legacy manual JAR import is deprecated; all engines use built-in native code or managed native plugins.
    public var requiresLocalDriver: Bool { false }

    public var requiresCatalogOnConnect: Bool {
        switch self {
        case .oracle, .clickHouse: true
        default: false
        }
    }

    public var acceptsCustomCA: Bool { self != .sqlite && self != .dm }

    public var defaultTLS: JDBCTLS {
        switch self {
        case .sqlite, .clickHouse: .verify
        default: .automatic
        }
    }

    public var loopbackOnly: Bool { false }

    public var connectionTLSModes: [JDBCTLS] {
        switch self {
        case .sqlite: [.verify]
        case .clickHouse: [.verify, .local]
        case .mysql: [.automatic, .verify, .encryptOnly, .local]
        case .dm: [.automatic, .local]
        default: [.automatic, .verify, .local]
        }
    }
}

public enum JDBCTLS: Int, Codable, CaseIterable, Sendable {
    case verify = 1, local = 2, encryptOnly = 3, automatic = 4
}

public struct JDBCError: LocalizedError, Sendable {
    private let message: String?
    public let localizationResource: LocalizedStringResource?
    public let requiresEditRefresh: Bool
    public let isConnectionLost: Bool

    public var errorDescription: String? {
        localizationResource.map { String(localized: $0) } ?? message
    }

    public init(_ message: String, requiresEditRefresh: Bool = false, isConnectionLost: Bool = false) {
        self.message = message
        self.localizationResource = nil
        self.requiresEditRefresh = requiresEditRefresh
        self.isConnectionLost = isConnectionLost
    }

    public init(localizing resource: LocalizedStringResource, requiresEditRefresh: Bool = false, isConnectionLost: Bool = false) {
        self.message = nil
        self.localizationResource = resource
        self.requiresEditRefresh = requiresEditRefresh
        self.isConnectionLost = isConnectionLost
    }
}

public struct JDBCLaunch: Hashable, Sendable {
    public enum Mode: Hashable, Sendable {
        case builtIn
        case plugin(executable: URL)
    }

    public let mode: Mode
    public let engine: JDBCEngine

    public init(mode: Mode, engine: JDBCEngine) {
        self.mode = mode
        self.engine = engine
    }

    public static func builtIn(_ engine: JDBCEngine) -> Self {
        Self(mode: .builtIn, engine: engine)
    }

    public static func plugin(executable: URL, engine: JDBCEngine) -> Self {
        Self(mode: .plugin(executable: executable), engine: engine)
    }
}

public struct JDBCConnection: Sendable {
    public static let maximumCABytes = 16 * 1024
    public let launch: JDBCLaunch
    public let engine: JDBCEngine
    public let host: String
    public let port: UInt16
    public let database: String
    public let user: String
    public let tls: JDBCTLS
    public let trustedCA: Data?
    public let tlsServerName: String?
    public let socks5Proxy: String?
    public let readWrite: Bool
    public let onClose: (@Sendable () -> Void)?

    public init(launch: JDBCLaunch, engine: JDBCEngine, host: String, port: UInt16, database: String,
                user: String, tls: JDBCTLS, trustedCA: Data?, tlsServerName: String? = nil,
                socks5Proxy: String? = nil, readWrite: Bool = false, onClose: (@Sendable () -> Void)? = nil) {
        (self.launch, self.engine, self.host, self.port) = (launch, engine, host, port)
        (self.database, self.user, self.tls, self.trustedCA) = (database, user, tls, trustedCA)
        self.tlsServerName = tlsServerName
        self.socks5Proxy = socks5Proxy
        self.readWrite = readWrite
        self.onClose = onClose
    }
}

public struct JDBCConnector: Connector {
    public static let id = ConnectorID(rawValue: "fastshell.jdbc")
    public init() {}

    public func connect(_ configuration: JDBCConnection, credential: String) async throws -> JDBCSession {
        let session = JDBCSession(configuration.launch)
        do {
            try await session.open(configuration, password: credential)
            try Task.checkCancellation()
            return session
        } catch {
            await session.close()
            throw error
        }
    }
}
