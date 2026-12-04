/// Persistent connector identity. Display titles and session handles are not identifiers.
public struct ConnectorID: RawRepresentable, Hashable, Codable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

public enum ConnectorSessionError: Error, Equatable, Sendable {
    case closed
}

public protocol ConnectorSession: Sendable {
    /// Release connection resources. The host should cancel its active requests before closing.
    /// Implementations must tolerate repeated close calls and reject subsequent requests.
    func close() async
}

public protocol Connector: Sendable {
    static var id: ConnectorID { get }
    associatedtype Configuration: Sendable
    associatedtype Credential: Sendable
    associatedtype Session: ConnectorSession

    /// Connection configuration and transient credentials are intentionally separate.
    /// The host resolves credentials for this connection; connectors do not receive a vault.
    func connect(_ configuration: Configuration, credential: Credential) async throws -> Session
}

public struct ConnectorRegistry: Sendable {
    public enum RegistrationError: Error, Equatable {
        case duplicate(ConnectorID)
        case unavailable(ConnectorID)
    }

    private let connectors: [ConnectorID: any Connector]

    public init(_ registrations: [any Connector]) throws {
        var connectors: [ConnectorID: any Connector] = [:]
        for connector in registrations {
            let id = type(of: connector).id
            guard connectors[id] == nil else { throw RegistrationError.duplicate(id) }
            connectors[id] = connector
        }
        self.connectors = connectors
    }

    public subscript(id: ConnectorID) -> (any Connector)? { connectors[id] }

    public func require<C: Connector>(_ type: C.Type) throws -> C {
        guard let connector = self[C.id] as? C else { throw RegistrationError.unavailable(C.id) }
        return connector
    }
}
