import Foundation
import WorkbenchCore

// MARK: - Op 38: Fetch Full LOB

public struct JDBCFetchFullLobRequest: Codable, Equatable, Sendable {
    public var database: String
    public var schema: String
    public var table: String
    public var column: String
    public var pkColumns: [String]
    public var pkValues: [String]

    public init(database: String = "", schema: String = "", table: String, column: String,
                pkColumns: [String], pkValues: [String]) {
        self.database = database
        self.schema = schema
        self.table = table
        self.column = column
        self.pkColumns = pkColumns
        self.pkValues = pkValues
    }
}

public struct JDBCFetchFullLobResponse: Codable, Equatable, Sendable {
    public let isNull: Bool
    public let byteLength: Int
    public let mime: String
    public let encoding: String // "utf8" | "base64"
    public let data: String

    public init(isNull: Bool, byteLength: Int, mime: String, encoding: String, data: String) {
        self.isNull = isNull
        self.byteLength = byteLength
        self.mime = mime
        self.encoding = encoding
        self.data = data
    }

    public var decodedBytes: Data? {
        if isNull { return nil }
        if encoding == "base64" {
            return Data(base64Encoded: data)
        }
        return Data(data.utf8)
    }
}

// MARK: - Op 39: List Extended Objects

public struct JDBCListExtendedObjectsRequest: Codable, Equatable, Sendable {
    public var database: String
    public var schema: String
    public var kind: String
    public var refreshMatView: String

    public init(database: String = "", schema: String = "", kind: String = "all", refreshMatView: String = "") {
        self.database = database
        self.schema = schema
        self.kind = kind
        self.refreshMatView = refreshMatView
    }
}

public struct JDBCExtendedObjectItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String { "\(schema).\(kind).\(name)" }
    public let name: String
    public let schema: String
    public let kind: String // "function" | "procedure" | "trigger" | "sequence" | "matview"
    public let detail: String
    public let definition: String

    public init(name: String, schema: String, kind: String, detail: String, definition: String) {
        self.name = name
        self.schema = schema
        self.kind = kind
        self.detail = detail
        self.definition = definition
    }
}

public struct JDBCListExtendedObjectsResponse: Codable, Equatable, Sendable {
    public let objects: [JDBCExtendedObjectItem]
    public let refreshed: String?

    public init(objects: [JDBCExtendedObjectItem], refreshed: String? = nil) {
        self.objects = objects
        self.refreshed = refreshed
    }
}

// MARK: - Op 40: Explain Query Plan

public struct JDBCExplainQueryRequest: Codable, Equatable, Sendable {
    public var database: String
    public var sql: String

    public init(database: String = "", sql: String) {
        self.database = database
        self.sql = sql
    }
}

public struct JDBCExplainPlanNode: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let operation: String
    public let objectName: String
    public let scanType: String
    public let rows: Int64
    public let cost: Double
    public let filtered: Double
    public let isHotspot: Bool
    public let extra: String
    public let suggestion: String
    public let children: [JDBCExplainPlanNode]

    public init(id: String, operation: String, objectName: String, scanType: String,
                rows: Int64, cost: Double, filtered: Double, isHotspot: Bool,
                extra: String, suggestion: String, children: [JDBCExplainPlanNode]) {
        self.id = id
        self.operation = operation
        self.objectName = objectName
        self.scanType = scanType
        self.rows = rows
        self.cost = cost
        self.filtered = filtered
        self.isHotspot = isHotspot
        self.extra = extra
        self.suggestion = suggestion
        self.children = children
    }
}

public struct JDBCExplainQueryResponse: Codable, Equatable, Sendable {
    public let dialect: String
    public let rawText: String
    public let totalCost: Double
    public let hasFullTableScan: Bool
    public let warnings: [String]
    public let nodes: [JDBCExplainPlanNode]

    public init(dialect: String, rawText: String, totalCost: Double, hasFullTableScan: Bool,
                warnings: [String], nodes: [JDBCExplainPlanNode]) {
        self.dialect = dialect
        self.rawText = rawText
        self.totalCost = totalCost
        self.hasFullTableScan = hasFullTableScan
        self.warnings = warnings
        self.nodes = nodes
    }
}

// MARK: - Op 41: Full Database Multi-Table SQL Dump

public struct JDBCDumpDatabaseRequest: Codable, Equatable, Sendable {
    public var database: String
    public var schema: String
    public var tables: [String]?
    public var includeDrop: Bool
    public var includeData: Bool
    public var outputPath: String

    public init(database: String = "", schema: String = "", tables: [String]? = nil,
                includeDrop: Bool = true, includeData: Bool = true, outputPath: String) {
        self.database = database
        self.schema = schema
        self.tables = tables
        self.includeDrop = includeDrop
        self.includeData = includeData
        self.outputPath = outputPath
    }
}

public struct JDBCDumpDatabaseResponse: Codable, Equatable, Sendable {
    public let tablesDumped: Int
    public let rowsDumped: Int64
    public let bytesWritten: Int64
    public let outputPath: String

    public init(tablesDumped: Int, rowsDumped: Int64, bytesWritten: Int64, outputPath: String) {
        self.tablesDumped = tablesDumped
        self.rowsDumped = rowsDumped
        self.bytesWritten = bytesWritten
        self.outputPath = outputPath
    }
}

// MARK: - Op 42: Cross-Environment Schema Diff & Sync

public struct JDBCDiffTargetConn: Codable, Equatable, Sendable {
    public var dialect: String
    public var host: String
    public var port: UInt16
    public var user: String
    public var password: String
    public var database: String
    public var tlsMode: UInt8
    public var caPem: String?
    public var tlsServerName: String?
    public var socks5Proxy: String?

    public init(dialect: String, host: String, port: UInt16, user: String, password: String,
                database: String, tlsMode: UInt8, caPem: String? = nil,
                tlsServerName: String? = nil, socks5Proxy: String? = nil) {
        self.dialect = dialect
        self.host = host
        self.port = port
        self.user = user
        self.password = password
        self.database = database
        self.tlsMode = tlsMode
        self.caPem = caPem
        self.tlsServerName = tlsServerName
        self.socks5Proxy = socks5Proxy
    }
}

public struct JDBCDiffSchemasRequest: Codable, Equatable, Sendable {
    public var sourceDatabase: String
    public var sourceSchema: String
    public var targetConn: JDBCDiffTargetConn?
    public var targetDatabase: String
    public var targetSchema: String

    public init(sourceDatabase: String = "", sourceSchema: String = "",
                targetConn: JDBCDiffTargetConn? = nil,
                targetDatabase: String = "", targetSchema: String = "") {
        self.sourceDatabase = sourceDatabase
        self.sourceSchema = sourceSchema
        self.targetConn = targetConn
        self.targetDatabase = targetDatabase
        self.targetSchema = targetSchema
    }
}

public struct JDBCColumnDiffItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let sourceType: String
    public let targetType: String
    public let sourceNullable: Bool
    public let targetNullable: Bool
    public let sourceDefault: String?
    public let targetDefault: String?
}

public struct JDBCIndexDiffItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let source: JDBCTableIndexStructure
    public let target: JDBCTableIndexStructure
}

public struct JDBCForeignKeyDiffItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let source: JDBCTableForeignKeyStructure
    public let target: JDBCTableForeignKeyStructure
}

public struct JDBCModifiedTableDiff: Codable, Equatable, Identifiable, Sendable {
    public var id: String { table }
    public let table: String
    public let addedColumns: [JDBCTableColumnStructure]
    public let removedColumns: [JDBCTableColumnStructure]
    public let modifiedColumns: [JDBCColumnDiffItem]
    public let addedIndexes: [JDBCTableIndexStructure]
    public let removedIndexes: [JDBCTableIndexStructure]
    public let modifiedIndexes: [JDBCIndexDiffItem]
    public let addedForeignKeys: [JDBCTableForeignKeyStructure]
    public let removedForeignKeys: [JDBCTableForeignKeyStructure]
    public let modifiedForeignKeys: [JDBCForeignKeyDiffItem]
}

public struct JDBCDiffSchemasResponse: Codable, Equatable, Sendable {
    public let sourceDialect: String
    public let targetDialect: String
    public let onlyInSource: [String]
    public let onlyInTarget: [String]
    public let modifiedTables: [JDBCModifiedTableDiff]
    public let forwardSql: String
    public let rollbackSql: String

    public init(sourceDialect: String, targetDialect: String, onlyInSource: [String],
                onlyInTarget: [String], modifiedTables: [JDBCModifiedTableDiff],
                forwardSql: String, rollbackSql: String) {
        self.sourceDialect = sourceDialect
        self.targetDialect = targetDialect
        self.onlyInSource = onlyInSource
        self.onlyInTarget = onlyInTarget
        self.modifiedTables = modifiedTables
        self.forwardSql = forwardSql
        self.rollbackSql = rollbackSql
    }
}
