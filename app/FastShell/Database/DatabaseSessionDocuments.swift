import Foundation
import WorkbenchConnectors
import WorkbenchCore

struct DatabaseTreeBranch {
    private(set) var items: [JDBCObject] = []
    private(set) var next: JDBCTreeCursor?
    private(set) var limited = false

    init(_ page: ConnectorPage<JDBCObject, JDBCTreeCursor>) { append(page) }

    mutating func append(_ page: ConnectorPage<JDBCObject, JDBCTreeCursor>) {
        items += page.items
        next = page.next
        limited = page.limited
    }
}

struct DatabaseColumnMeta: Equatable, Sendable {
    let name: String
    let dataType: String
    let nullable: Bool
    let comment: String
}

struct DatabaseTableDocument {
    let object: JDBCRelationIdentity
    var page: JDBCTablePage?
    var columnMeta: [DatabaseColumnMeta] = []
    var foreignKeysByColumn: [String: DatabaseForeignKeyTarget] = [:]
    var primaryKeyColumns: [String] = []
    var request = JDBCTableRequest()
    var previousOffsets: [Int] = []
}

struct DatabaseQueryStatementResult: Identifiable {
    let id = UUID()
    let index: Int
    let sql: String
    var result: TabularResult
    let durationMs: Int64
    var canLoadMore: Bool
}

struct DatabaseQueryExecutionMessage: Identifiable, Equatable {
    let id = UUID()
    let index: Int
    let sql: String
    let summary: String
    let durationMs: Int64
    let isError: Bool
}

struct DatabaseQueryDocument {
    let number: Int
    var savedQueryID: UUID?
    var customTitle: String?
    var sql = ""
    var executedSQL: String?
    var result: TabularResult?
    var statementResults: [DatabaseQueryStatementResult] = []
    var executionMessages: [DatabaseQueryExecutionMessage] = []
    /// `-1` selects the Messages (`消息`) sub-tab; `0..<statementResults.count` selects `结果 N`.
    var activeSubTab: Int = 0
    var autoCommit: Bool = true
    var inTransaction: Bool = false
}

struct DatabaseDocument: Identifiable {
    enum Content {
        case table(DatabaseTableDocument)
        case structure(DatabaseStructureDocument)
        case query(DatabaseQueryDocument)
        case users
    }

    let id = UUID()
    let database: String
    var content: Content

    var title: String { displayTitle(locale: nil) }

    func displayTitle(locale: Locale?) -> String {
        switch content {
        case let .table(table):
            return table.object.name
        case let .structure(structure):
            if structure.isNewTable {
                let title: LocalizedStringResource = "新建表"
                let base = locale.map { WorkbenchLocalization.string(title, locale: $0) } ?? WorkbenchLocalization.string(title)
                return structure.object.name.isEmpty ? base : "\(base) · \(structure.object.name)"
            }
            let suffix: LocalizedStringResource = "结构"
            let label = locale.map { WorkbenchLocalization.string(suffix, locale: $0) } ?? WorkbenchLocalization.string(suffix)
            return "\(structure.object.name) · \(label)"
        case let .query(query):
            if let custom = query.customTitle, !custom.isEmpty {
                return custom
            }
            let title: LocalizedStringResource = "查询 \(query.number)"
            return locale.map { WorkbenchLocalization.string(title, locale: $0) } ?? WorkbenchLocalization.string(title)
        case .users:
            let title: LocalizedStringResource = "用户管理"
            return locale.map { WorkbenchLocalization.string(title, locale: $0) } ?? WorkbenchLocalization.string(title)
        }
    }

    var icon: String {
        switch content {
        case let .table(table): table.object.type.contains("VIEW") ? "eye" : "tablecells"
        case let .structure(structure): structure.isNewTable ? "plus.rectangle.on.rectangle" : "slider.horizontal.3"
        case .query: "chevron.left.forwardslash.chevron.right"
        case .users: "person.2"
        }
    }
}

struct DatabaseEditDraft: Identifiable, Equatable {
    let id = UUID()
    let document: UUID
    let snapshot: UInt32
    let row: Int
    let column: Int
    let field: String
    let original: String?
    var value: String
    var isNull: Bool
    var needsRefresh = false
    let canWrite: Bool
    var replacement: String? { isNull ? nil : value }
    // Swift String equality treats canonically equivalent Unicode as equal; a database value may not.
    var hasChanges: Bool {
        switch (original, replacement) {
        case (nil, nil): false
        case let (old?, new?): !old.utf8.elementsEqual(new.utf8)
        default: true
        }
    }
}

struct DatabaseStagedGridEdit: Identifiable, Equatable, Sendable {
    struct CellCoord: Hashable, Sendable {
        let row: Int
        let column: Int
    }

    let id = UUID()
    let document: UUID
    let snapshot: UInt32
    let coordinates: [CellCoord]
    var value: String
    var isNull: Bool
    var cellOverrides: [CellCoord: String?] = [:]

    func resolvedValue(for coord: CellCoord) -> String? {
        if let specific = cellOverrides[coord] {
            return specific
        }
        return isNull ? nil : value
    }
}

enum DatabaseInsertMode: String, Hashable, Sendable {
    case databaseDefault, value, null

    var title: String {
        switch self {
        case .databaseDefault: WorkbenchLocalization.string("默认值")
        case .value: WorkbenchLocalization.string("输入值")
        case .null: WorkbenchLocalization.string("NULL")
        }
    }
}

struct DatabaseInsertField: Equatable, Sendable {
    var mode: DatabaseInsertMode
    var value = ""

    var isBlankOrDefault: Bool {
        mode == .databaseDefault || (mode == .value && value.isEmpty)
    }
}

struct DatabaseStagedInsertRow: Identifiable, Equatable, Sendable {
    let id: UUID
    var fields: [DatabaseInsertField]

    init(id: UUID = UUID(), fields: [DatabaseInsertField]) {
        self.id = id
        self.fields = fields
    }

    var isUntouchedBlank: Bool {
        fields.allSatisfy(\.isBlankOrDefault)
    }
}

struct DatabaseInsertCellFocus: Equatable, Hashable, Sendable {
    let rowID: UUID
    let column: Int
}

struct DatabaseTableChangeset: Equatable, Sendable {
    let document: UUID
    let snapshot: UInt32
    var cellEdits: [DatabaseStagedGridEdit.CellCoord: String?] = [:]
    var insertedRows: [DatabaseStagedInsertRow] = []
    var deletedRows: Set<Int> = []

    var isEmpty: Bool {
        cellEdits.isEmpty && insertedRows.isEmpty && deletedRows.isEmpty
    }

    var modifiedCellCount: Int {
        cellEdits.keys.filter { !deletedRows.contains($0.row) }.count
    }

    var insertedRowCount: Int { insertedRows.count }
    var deletedRowCount: Int { deletedRows.count }

    var dirtyRows: Set<Int> {
        var out = deletedRows
        for key in cellEdits.keys { out.insert(key.row) }
        return out
    }
}

struct DatabaseRowDraft: Identifiable {
    enum Action {
        case insert([DatabaseInsertField])
        case delete(snapshot: UInt32, rows: [Int])
    }

    let id = UUID()
    let document: UUID
    var action: Action
    var statement: String?
    var needsRefresh = false
}

extension JDBCFilterOperator {
    var title: String {
        switch self {
        case .equal: WorkbenchLocalization.string("等于")
        case .notEqual: WorkbenchLocalization.string("不等于")
        case .less: WorkbenchLocalization.string("小于")
        case .lessOrEqual: WorkbenchLocalization.string("小于等于")
        case .greater: WorkbenchLocalization.string("大于")
        case .greaterOrEqual: WorkbenchLocalization.string("大于等于")
        case .contains: WorkbenchLocalization.string("包含")
        case .startsWith: WorkbenchLocalization.string("开头是")
        case .endsWith: WorkbenchLocalization.string("结尾是")
        case .isNull: WorkbenchLocalization.string("为 NULL")
        case .isNotNull: WorkbenchLocalization.string("不为 NULL")
        case .between: WorkbenchLocalization.string("介于")
        case .doesNotContain: WorkbenchLocalization.string("不包含")
        }
    }
}
