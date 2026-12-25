import Foundation
import WorkbenchCore

public enum JDBCTxAction: String, Codable, Sendable {
    case begin
    case commit
    case rollback
    case status
}

public enum JDBCExportFormat: String, CaseIterable, Codable, Identifiable, Sendable {
    case csv
    case xlsx
    case json
    case ndjson
    case sql

    public var id: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .csv: "csv"
        case .xlsx: "xlsx"
        case .json: "json"
        case .ndjson: "ndjson"
        case .sql: "sql"
        }
    }
}

public struct JDBCExportRequest: Codable, Equatable, Sendable {
    public var destPath: String
    public var format: String
    public var tableSchema: String?
    public var tableName: String?
    public var sql: String?
    public var maxRows: UInt64?

    public init(destPath: String, format: JDBCExportFormat, tableSchema: String? = nil,
                tableName: String? = nil, sql: String? = nil, maxRows: UInt64? = nil) {
        self.destPath = destPath
        self.format = format.rawValue
        self.tableSchema = tableSchema
        self.tableName = tableName
        self.sql = sql
        self.maxRows = maxRows
    }
}

public struct JDBCExportResponse: Codable, Equatable, Sendable {
    public let rowsExported: Int64
    public let bytesWritten: Int64

    public init(rowsExported: Int64, bytesWritten: Int64) {
        self.rowsExported = rowsExported
        self.bytesWritten = bytesWritten
    }
}

public struct JDBCRunSQLFileRequest: Codable, Equatable, Sendable {
    public let filePath: String
    public let continueOnError: Bool

    public init(filePath: String, continueOnError: Bool) {
        self.filePath = filePath
        self.continueOnError = continueOnError
    }
}

public struct JDBCRunSQLFileResponse: Codable, Equatable, Sendable {
    public let totalStatements: Int
    public let succeeded: Int
    public let failed: Int
    public let durationMs: Int64
    public let errors: [String]

    public init(totalStatements: Int, succeeded: Int, failed: Int, durationMs: Int64, errors: [String]) {
        self.totalStatements = totalStatements
        self.succeeded = succeeded
        self.failed = failed
        self.durationMs = durationMs
        self.errors = errors
    }
}

public enum JDBCImportFormat: String, CaseIterable, Codable, Identifiable, Sendable {
    case csv
    case json

    public var id: String { rawValue }
}

public struct JDBCImportRequest: Codable, Equatable, Sendable {
    public var filePath: String
    public var format: String
    public var schema: String
    public var table: String
    public var hasHeader: Bool
    public var nullTokens: [String]?

    public init(filePath: String, format: JDBCImportFormat, schema: String, table: String,
                hasHeader: Bool = true, nullTokens: [String]? = nil) {
        self.filePath = filePath
        self.format = format.rawValue
        self.schema = schema
        self.table = table
        self.hasHeader = hasHeader
        self.nullTokens = nullTokens
    }
}

public struct JDBCImportResponse: Codable, Equatable, Sendable {
    public let rowsImported: Int64

    public init(rowsImported: Int64) {
        self.rowsImported = rowsImported
    }
}

public struct JDBCTableColumnStructure: Codable, Equatable, Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let dataType: String
    public let nullable: Bool
    public let isPrimaryKey: Bool
    public let isAutoIncrement: Bool
    public let defaultValue: String?
    public let comment: String

    public init(name: String, dataType: String, nullable: Bool, isPrimaryKey: Bool,
                isAutoIncrement: Bool, defaultValue: String?, comment: String) {
        self.name = name
        self.dataType = dataType
        self.nullable = nullable
        self.isPrimaryKey = isPrimaryKey
        self.isAutoIncrement = isAutoIncrement
        self.defaultValue = defaultValue
        self.comment = comment
    }
}

public struct JDBCTableIndexStructure: Codable, Equatable, Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let unique: Bool
    public let primary: Bool
    public let method: String
    public let columns: [String]
    public let comment: String

    public init(name: String, unique: Bool, primary: Bool, method: String, columns: [String], comment: String = "") {
        self.name = name
        self.unique = unique
        self.primary = primary
        self.method = method
        self.columns = columns
        self.comment = comment
    }
}

public struct JDBCTableForeignKeyStructure: Codable, Equatable, Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let columns: [String]
    public let refSchema: String
    public let refTable: String
    public let refColumns: [String]
    public let onUpdate: String
    public let onDelete: String

    public init(name: String, columns: [String], refSchema: String, refTable: String,
                refColumns: [String], onUpdate: String = "NO ACTION", onDelete: String = "NO ACTION") {
        self.name = name
        self.columns = columns
        self.refSchema = refSchema
        self.refTable = refTable
        self.refColumns = refColumns
        self.onUpdate = onUpdate
        self.onDelete = onDelete
    }
}

public struct JDBCTableStructure: Codable, Equatable, Sendable {
    public let catalog: String
    public let schema: String
    public let table: String
    public let columns: [JDBCTableColumnStructure]
    public let indexes: [JDBCTableIndexStructure]
    public let foreignKeys: [JDBCTableForeignKeyStructure]

    public init(catalog: String, schema: String, table: String,
                columns: [JDBCTableColumnStructure], indexes: [JDBCTableIndexStructure],
                foreignKeys: [JDBCTableForeignKeyStructure]) {
        self.catalog = catalog
        self.schema = schema
        self.table = table
        self.columns = columns
        self.indexes = indexes
        self.foreignKeys = foreignKeys
    }
}

public struct JDBCManageIndexSpec: Codable, Equatable, Sendable {
    public var name: String
    public var unique: Bool
    public var method: String
    public var columns: [String]

    public init(name: String, unique: Bool, method: String = "", columns: [String]) {
        self.name = name
        self.unique = unique
        self.method = method
        self.columns = columns
    }
}

public struct JDBCManageForeignKeySpec: Codable, Equatable, Sendable {
    public var name: String
    public var columns: [String]
    public var refSchema: String
    public var refTable: String
    public var refColumns: [String]
    public var onUpdate: String
    public var onDelete: String

    public init(name: String, columns: [String], refSchema: String, refTable: String,
                refColumns: [String], onUpdate: String = "NO ACTION", onDelete: String = "NO ACTION") {
        self.name = name
        self.columns = columns
        self.refSchema = refSchema
        self.refTable = refTable
        self.refColumns = refColumns
        self.onUpdate = onUpdate
        self.onDelete = onDelete
    }
}

public struct JDBCManageIndexOrFKRequest: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable {
        case createIndex
        case dropIndex
        case createForeignKey
        case dropForeignKey
    }

    public var schema: String
    public var table: String
    public var action: String
    public var apply: Bool
    public var index: JDBCManageIndexSpec?
    public var foreignKey: JDBCManageForeignKeySpec?

    public init(schema: String, table: String, action: Action, apply: Bool,
                index: JDBCManageIndexSpec? = nil, foreignKey: JDBCManageForeignKeySpec? = nil) {
        self.schema = schema
        self.table = table
        self.action = action.rawValue
        self.apply = apply
        self.index = index
        self.foreignKey = foreignKey
    }
}

public struct JDBCProcessItem: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let user: String
    public let host: String
    public let database: String
    public let command: String
    public let state: String
    public let timeSeconds: Int64
    public let sql: String

    public init(id: String, user: String, host: String, database: String,
                command: String, state: String, timeSeconds: Int64, sql: String) {
        self.id = id
        self.user = user
        self.host = host
        self.database = database
        self.command = command
        self.state = state
        self.timeSeconds = timeSeconds
        self.sql = sql
    }
}

public struct JDBCKillProcessResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let id: String
    public let queryOnly: Bool

    public init(ok: Bool, id: String, queryOnly: Bool) {
        self.ok = ok
        self.id = id
        self.queryOnly = queryOnly
    }
}

public struct JDBCUniversalAIColumn: Codable, Equatable, Sendable {
    public let name: String
    public let dataType: String
    public let nullable: Bool
    public let isPrimaryKey: Bool
    public let comment: String
}

public struct JDBCUniversalAIForeignKey: Codable, Equatable, Sendable {
    public let name: String
    public let columns: [String]
    public let refSchema: String
    public let refTable: String
    public let refColumns: [String]
}

public struct JDBCUniversalAITable: Codable, Equatable, Sendable {
    public let schema: String
    public let name: String
    public let type: String
    public let comment: String
    public let columns: [JDBCUniversalAIColumn]
    public let foreignKeys: [JDBCUniversalAIForeignKey]
}

public struct JDBCUniversalAISchema: Codable, Equatable, Sendable {
    public let engine: String
    public let database: String
    public let truncated: Bool
    public let tables: [JDBCUniversalAITable]
}

public struct JDBCUniversalAIColumnSampleStats: Codable, Equatable, Sendable {
    public let totalRows: Int64
    public let nullCount: Int64
    public let distinctCount: Int64
    public let hasEmptyString: Bool
}

public struct JDBCUniversalAISample: Codable, Equatable, Sendable {
    public let schema: String
    public let table: String
    public let sampleLimit: Int
    public let totalRows: Int64
    public let skippedColumns: [String]
    public let columns: [String: JDBCUniversalAIColumnSampleStats]
}
