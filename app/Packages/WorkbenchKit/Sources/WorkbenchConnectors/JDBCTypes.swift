import Foundation
import WorkbenchCore

/// A relation's identity within a connection/catalog, independent of current worker handles.
public struct JDBCRelationIdentity: Hashable, Sendable {
    public let catalog: String
    public let schema: String
    public let name: String
    public let type: String

    public static func == (lhs: Self, rhs: Self) -> Bool {
        // Some databases distinguish canonically equivalent Unicode identifiers.
        lhs.catalog.utf8.elementsEqual(rhs.catalog.utf8) && lhs.schema.utf8.elementsEqual(rhs.schema.utf8)
            && lhs.name.utf8.elementsEqual(rhs.name.utf8) && lhs.type.utf8.elementsEqual(rhs.type.utf8)
    }

    public func hash(into hasher: inout Hasher) {
        for field in [catalog, schema, name, type] {
            hasher.combine(field.utf8.count)
            for byte in field.utf8 { hasher.combine(byte) }
        }
    }
}

public struct JDBCObject: Identifiable, Hashable, Sendable {
    /// Session-local ID for worker requests. Use `identity` to resolve the object after refreshing.
    public let id: UInt32
    public let identity: JDBCRelationIdentity
    public let comment: String
    public var catalog: String { identity.catalog }
    public var schema: String { identity.schema }
    public var name: String { identity.name }
    public var type: String { identity.type }
    public var isView: Bool { type.contains("VIEW") }

    public init(id: UInt32, catalog: String, schema: String, name: String, type: String, comment: String = "") {
        self.id = id
        self.identity = JDBCRelationIdentity(catalog: catalog, schema: schema, name: name, type: type)
        self.comment = comment
    }
}

/// Bounded column/key metadata for an ordinary table in the worker's selected MySQL database.
public struct JDBCMySQLAISchema: Sendable {
    public struct Column: Sendable {
        public let name: String
        public let numeric: Bool
        public let primaryPosition: Int // zero means the column is not in the primary key
        /// The MySQL DATA_TYPE token, without modifiers, parameters, or literals.
        public let type: String
        /// A single-line column comment, capped at 512 UTF-8 bytes; empty if absent.
        public let comment: String
        /// Declared ENUM tokens in declaration order for a status/state column; empty if ineligible or unsupported.
        public let declaredStatusValues: [String]
    }
    public struct ForeignKey: Sendable {
        public struct Pair: Sendable {
            public let sourceColumn: String
            public let referencedColumn: String
        }
        public let referencedTable: String
        public let pairs: [Pair]
    }
    public let columns: [Column]
    /// Full primary key width, including columns not returned in `columns`.
    public let primaryArity: Int
    public let foreignKeys: [ForeignKey]
}

public struct JDBCMySQLAIDiscovery: Sendable {
    public struct ColumnHint: Sendable {
        public let table: String
        public let column: String
        public let type: String
        public let key: UInt8 // 0: none, 1: primary, 2: other indexed/key evidence
    }
    public let columns: [ColumnHint]
    public let limited: Bool
}

/// Advisory evidence from a bounded sample. This protocol has no per-row values.
public struct JDBCMySQLAISample: Sendable {
    public struct Column: Sendable {
        public let index: Int
        public let nulls: Int
        public let distinct: Int
        public let numericSigns: UInt8 // bit flags: negative, zero, positive
    }
    public let rows: Int
    /// An extra row was found beyond the analyzed rows and excluded from the summaries.
    public let hasMore: Bool
    public let columns: [Column]
}

public enum JDBCGridLimits {
    public static let cellBytes = 32 * 1024 * 1024
    static let replyBytes = 48 * 1024 * 1024
}

public struct JDBCDDL: Equatable, Sendable {
    public let approximate: Bool
    public let truncated: Bool
    public let text: String
}

public enum JDBCFilterOperator: UInt8, CaseIterable, Identifiable, Sendable {
    case equal, notEqual, less, lessOrEqual, greater, greaterOrEqual
    case contains, startsWith, endsWith, isNull, isNotNull, between, doesNotContain

    public var id: UInt8 { rawValue }
    public var takesValue: Bool { self != .isNull && self != .isNotNull }
}

public struct JDBCFilter: Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var column = 0
    public var operation: JDBCFilterOperator = .equal
    public var value = ""
    public var upperValue = ""

    public init() {}
}

public struct JDBCSort: Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var column: Int
    public var ascending = true

    public init(column: Int, ascending: Bool = true) { (self.column, self.ascending) = (column, ascending) }
}

public struct JDBCTableRequest: Equatable, Sendable {
    public var offset = 0
    public var size = 100
    public var matchAny = false
    public var filters: [JDBCFilter] = []
    public var sorts: [JDBCSort] = []

    public init(size: Int = 100) { self.size = size }
}

public struct JDBCInsertColumn: OptionSet, Sendable {
    public let rawValue: UInt8
    public static let writable = Self(rawValue: 1)
    public static let nullable = Self(rawValue: 2)
    public static let omittable = Self(rawValue: 4)

    public init(rawValue: UInt8) { self.rawValue = rawValue }
}

public struct JDBCInsertValue: Equatable, Sendable {
    public let column: Int
    public let value: String?

    public init(column: Int, value: String?) { (self.column, self.value) = (column, value) }
}

public struct JDBCCellEdit: Equatable, Sendable {
    public let row: Int
    public let column: Int
    public let value: String?

    public init(row: Int, column: Int, value: String?) {
        (self.row, self.column, self.value) = (row, column, value)
    }
}

public struct JDBCTablePage: Sendable {
    public let snapshot: UInt32
    public let editable: [Bool]
    public let editableCells: [Bool]
    public let insertColumns: [JDBCInsertColumn]
    public let deletableRows: [Bool]
    public let sql: String
    public let result: TabularResult

    public func canDelete(rows: [Int]) -> Bool {
        snapshot != 0 && !rows.isEmpty && rows.allSatisfy { deletableRows.indices.contains($0) && deletableRows[$0] }
    }

    public func canEdit(row: Int, column: Int) -> Bool {
        guard snapshot != 0, result.rows.indices.contains(row), editable.indices.contains(column), editable[column] else { return false }
        let index = row * editable.count + column
        return editableCells.indices.contains(index) && editableCells[index]
    }
}
