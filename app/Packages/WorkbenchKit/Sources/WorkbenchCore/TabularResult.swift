import Foundation

public struct TabularCell: Sendable {
    public enum Kind: UInt8, Sendable { case text, number, null, blob, oversized }
    public let kind: Kind
    public let value: String

    public init(kind: Kind, value: String) { (self.kind, self.value) = (kind, value) }
}

public struct TabularResult: Sendable {
    public let id = UUID()
    public let columns: [String]
    public let rows: [[TabularCell]]
    public let truncated: Bool
    public let updates: Int64

    public init(columns: [String], rows: [[TabularCell]], truncated: Bool, updates: Int64) {
        (self.columns, self.rows, self.truncated, self.updates) = (columns, rows, truncated, updates)
    }
}
