/// The next cursor belongs to the producing session and must be passed back unchanged.
/// `limited` means the connector omitted results without offering a continuation.
public struct ConnectorPage<Item: Sendable, Cursor: Sendable>: Sendable {
    public let items: [Item]
    public let next: Cursor?
    public let limited: Bool

    public init(items: [Item], next: Cursor? = nil, limited: Bool = false) {
        self.items = items
        self.next = next
        self.limited = limited
    }
}

public protocol ObjectTreeSession: ConnectorSession {
    associatedtype TreeRequest: Sendable
    associatedtype TreeItem: Sendable
    associatedtype TreeCursor: Sendable
    func listObjects(_ request: TreeRequest, after cursor: TreeCursor?) async throws -> ConnectorPage<TreeItem, TreeCursor>
}

public protocol QuerySession: ConnectorSession {
    associatedtype Query: Sendable
    associatedtype QueryResult: Sendable
    /// May change remote state (for example, user-authored SQL). Not a read-only guarantee.
    func executeQuery(_ query: Query) async throws -> QueryResult
}

public protocol ObjectDetailSession: ConnectorSession {
    associatedtype DetailRequest: Sendable
    associatedtype Detail: Sendable
    func readDetail(_ request: DetailRequest) async throws -> Detail
}

public enum ConnectorOperationEffect: Sendable {
    case readOnly, modifies, destructive, unknown
}

public protocol ConnectorOperation: Sendable {
    /// For host presentation and confirmation, not an access-control boundary.
    var effect: ConnectorOperationEffect { get }
}

public protocol OperationSession: ConnectorSession {
    associatedtype Operation: ConnectorOperation
    associatedtype OperationResult: Sendable
    /// The host must obtain any required user confirmation before calling this method.
    func performOperation(_ operation: Operation) async throws -> OperationResult
}

public protocol OperationPreviewSession: OperationSession {
    associatedtype OperationPreview: Sendable
    /// Inspect a proposed operation without applying its mutation.
    func previewOperation(_ operation: Operation) async throws -> OperationPreview
}
