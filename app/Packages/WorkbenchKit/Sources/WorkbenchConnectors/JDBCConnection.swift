import Foundation
import WorkbenchCore

public enum JDBCEngine: String, Identifiable, CaseIterable, Codable, Sendable {
    case postgres = "POSTGRES", mysql = "MYSQL", mariadb = "MARIADB", sqlite = "SQLITE"
    case sqlServer = "SQLSERVER", oracle = "ORACLE", clickHouse = "CLICKHOUSE", dm = "DM", kingbase = "KINGBASE"
    public var id: Self { self }

    public var requiresLocalDriver: Bool {
        switch self {
        case .sqlServer, .oracle, .clickHouse, .dm, .kingbase: true
        default: false
        }
    }

    public var acceptsCustomCA: Bool { self != .sqlite && !requiresLocalDriver }

    public var defaultTLS: JDBCTLS { requiresLocalDriver ? (loopbackOnly ? .local : .verify) : .automatic }
    public var loopbackOnly: Bool { self == .dm || self == .kingbase }

    public var connectionTLSModes: [JDBCTLS] {
        if loopbackOnly { return [.local] }
        if requiresLocalDriver { return [.verify, .local] }
        if self == .mysql { return [.automatic, .verify, .encryptOnly, .local] }
        return [.automatic, .verify, .local]
    }
}

public enum JDBCTLS: Int, Codable, CaseIterable, Sendable {
    case verify = 1, local = 2, encryptOnly = 3, automatic = 4
}

public struct JDBCError: LocalizedError, Sendable {
    private let message: String?
    public let localizationResource: LocalizedStringResource?
    public let requiresEditRefresh: Bool

    public var errorDescription: String? {
        localizationResource.map { String(localized: $0) } ?? message
    }

    public init(_ message: String, requiresEditRefresh: Bool = false) {
        self.message = message
        self.localizationResource = nil
        self.requiresEditRefresh = requiresEditRefresh
    }

    public init(localizing resource: LocalizedStringResource, requiresEditRefresh: Bool = false) {
        self.message = nil
        self.localizationResource = resource
        self.requiresEditRefresh = requiresEditRefresh
    }
}

public struct JDBCLaunch: Hashable, Sendable {
    let java: URL
    let classpath: String
    let engine: JDBCEngine

    public init(java: URL, classpath: String, engine: JDBCEngine) {
        (self.java, self.classpath, self.engine) = (java, classpath, engine)
    }
}

public struct JDBCConnection: Sendable {
    public static let maximumCABytes = 16 * 1024
    let launch: JDBCLaunch
    let engine: JDBCEngine
    let host: String
    let port: UInt16
    let database: String
    let user: String
    let tls: JDBCTLS
    let trustedCA: Data?

    public init(launch: JDBCLaunch, engine: JDBCEngine, host: String, port: UInt16, database: String,
                user: String, tls: JDBCTLS, trustedCA: Data?) {
        (self.launch, self.engine, self.host, self.port) = (launch, engine, host, port)
        (self.database, self.user, self.tls, self.trustedCA) = (database, user, tls, trustedCA)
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
