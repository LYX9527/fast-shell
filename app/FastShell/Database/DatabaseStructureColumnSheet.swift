import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchUI

// MARK: - Inline Structure Designer Draft Models & Multi-Dialect DDL Builder

enum StructureColumnField: Int, CaseIterable, Hashable, Sendable {
    case name = 0
    case dataType = 1
    case nullable = 2
    case defaultValue = 3
    case comment = 4

    func next(reverse: Bool, skipNullable: Bool, skipComment: Bool) -> StructureColumnField? {
        let allowed = Self.allCases.filter { field in
            if field == .nullable && skipNullable { return false }
            if field == .comment && skipComment { return false }
            return true
        }
        guard let idx = allowed.firstIndex(of: self) else { return nil }
        let nextIdx = reverse ? idx - 1 : idx + 1
        guard allowed.indices.contains(nextIdx) else { return nil }
        return allowed[nextIdx]
    }
}

struct StructureCellFocus: Equatable, Hashable, Sendable {
    let rowID: UUID
    let field: StructureColumnField
}

struct StructureColumnDraft: Identifiable, Equatable, Sendable {
    let id: UUID
    var original: JDBCTableColumnStructure?
    var isNew: Bool
    var markedForDrop: Bool = false

    var name: String
    var dataType: String
    var isPrimaryKey: Bool
    var isAutoIncrement: Bool
    var nullable: Bool
    var defaultValue: String
    var comment: String

    init(from col: JDBCTableColumnStructure) {
        self.id = UUID()
        self.original = col
        self.isNew = false
        self.markedForDrop = false
        self.name = col.name
        self.dataType = col.dataType
        self.isPrimaryKey = col.isPrimaryKey
        self.isAutoIncrement = col.isAutoIncrement
        self.nullable = col.nullable
        self.defaultValue = col.defaultValue ?? ""
        self.comment = col.comment
    }

    init(
        id: UUID = UUID(),
        isNew: Bool = true,
        name: String,
        dataType: String,
        isPrimaryKey: Bool = false,
        isAutoIncrement: Bool = false,
        nullable: Bool = true,
        defaultValue: String = "",
        comment: String = ""
    ) {
        self.id = id
        self.original = nil
        self.isNew = isNew
        self.markedForDrop = false
        self.name = name
        self.dataType = dataType
        self.isPrimaryKey = isPrimaryKey
        self.isAutoIncrement = isAutoIncrement
        self.nullable = isPrimaryKey ? false : nullable
        self.defaultValue = defaultValue
        self.comment = comment
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedType: String { dataType.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedDefault: String { defaultValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedComment: String { comment.trimmingCharacters(in: .whitespacesAndNewlines) }

    var isBlankUntouchedNewRow: Bool {
        isNew && trimmedName.isEmpty && trimmedDefault.isEmpty && trimmedComment.isEmpty && !isPrimaryKey && !isAutoIncrement
    }

    func isFieldModified(_ field: StructureColumnField) -> Bool {
        if isNew { return true }
        guard let orig = original else { return false }
        let origDef = (orig.defaultValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch field {
        case .name: return trimmedName != orig.name
        case .dataType: return trimmedType != orig.dataType
        case .nullable: return nullable != orig.nullable
        case .defaultValue: return trimmedDefault != origDef
        case .comment: return trimmedComment != orig.comment.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    var isKeyOrAutoModified: Bool {
        if isNew { return isPrimaryKey || isAutoIncrement }
        guard let orig = original else { return false }
        return isPrimaryKey != orig.isPrimaryKey || isAutoIncrement != orig.isAutoIncrement
    }

    var hasModifications: Bool {
        if markedForDrop { return true }
        if isNew { return !trimmedName.isEmpty || !trimmedDefault.isEmpty || !trimmedComment.isEmpty }
        return StructureColumnField.allCases.contains(where: isFieldModified) || isKeyOrAutoModified
    }

    mutating func revertToOriginal() {
        markedForDrop = false
        guard let orig = original else { return }
        name = orig.name
        dataType = orig.dataType
        isPrimaryKey = orig.isPrimaryKey
        isAutoIncrement = orig.isAutoIncrement
        nullable = orig.nullable
        defaultValue = orig.defaultValue ?? ""
        comment = orig.comment
    }
}

struct StructureIndexDraft: Identifiable, Equatable, Sendable {
    let id: UUID
    var original: JDBCTableIndexStructure?
    var isNew: Bool
    var markedForDrop: Bool = false

    var name: String
    var unique: Bool
    var primary: Bool
    var method: String
    var columns: [String]

    init(from idx: JDBCTableIndexStructure) {
        self.id = UUID()
        self.original = idx
        self.isNew = false
        self.name = idx.name
        self.unique = idx.unique
        self.primary = idx.primary
        self.method = idx.method
        self.columns = idx.columns
    }

    init(id: UUID = UUID(), name: String, unique: Bool = false, method: String = "BTREE", columns: [String] = []) {
        self.id = id
        self.original = nil
        self.isNew = true
        self.name = name
        self.unique = unique
        self.primary = false
        self.method = method
        self.columns = columns
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var isValidNew: Bool {
        isNew && DatabaseAdminSQL.validIdentifier(trimmedName) && !columns.isEmpty
    }
}

struct StructureForeignKeyDraft: Identifiable, Equatable, Sendable {
    let id: UUID
    var original: JDBCTableForeignKeyStructure?
    var isNew: Bool
    var markedForDrop: Bool = false

    var name: String
    var sourceColumn: String
    var refSchema: String
    var refTable: String
    var refColumn: String
    var onUpdate: String
    var onDelete: String

    init(from fk: JDBCTableForeignKeyStructure) {
        self.id = UUID()
        self.original = fk
        self.isNew = false
        self.name = fk.name
        self.sourceColumn = fk.columns.first ?? ""
        self.refSchema = fk.refSchema
        self.refTable = fk.refTable
        self.refColumn = fk.refColumns.first ?? "id"
        self.onUpdate = fk.onUpdate
        self.onDelete = fk.onDelete
    }

    init(
        name: String,
        sourceColumn: String,
        refSchema: String,
        refTable: String,
        refColumn: String = "id",
        onUpdate: String = "NO ACTION",
        onDelete: String = "NO ACTION"
    ) {
        self.id = UUID()
        self.original = nil
        self.isNew = true
        self.name = name
        self.sourceColumn = sourceColumn
        self.refSchema = refSchema
        self.refTable = refTable
        self.refColumn = refColumn
        self.onUpdate = onUpdate
        self.onDelete = onDelete
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedRefTable: String { refTable.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedRefColumn: String { refColumn.trimmingCharacters(in: .whitespacesAndNewlines) }

    var isValidNew: Bool {
        isNew &&
            DatabaseAdminSQL.validIdentifier(trimmedName) &&
            !sourceColumn.isEmpty &&
            DatabaseAdminSQL.validIdentifier(trimmedRefTable) &&
            DatabaseAdminSQL.validIdentifier(trimmedRefColumn)
    }
}

// MARK: - AppKit Borderless Inline Cell Responders (`Tab` / `Shift+Tab` / `Enter` / `Esc`)

struct StructureInlineTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let monospaced: Bool
    let fontWeight: NSFont.Weight
    let textColor: NSColor
    let editable: Bool
    let onConfirm: () -> Void
    let onCancel: () -> Void
    let onTab: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = AutoFocusField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = monospaced
            ? .monospacedSystemFont(ofSize: 11, weight: fontWeight)
            : .systemFont(ofSize: 11, weight: fontWeight)
        field.textColor = textColor
        field.placeholderString = placeholder
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        nsView.placeholderString = placeholder
        nsView.isEditable = editable
        nsView.textColor = textColor
        if nsView.currentEditor() == nil && nsView.stringValue != text {
            nsView.stringValue = text
        } else if nsView.stringValue != text && ((nsView.currentEditor() as? NSTextView)?.hasMarkedText() != true) {
            nsView.stringValue = text
        }
    }

    private final class AutoFocusField: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self, let win = self.window else { return }
                win.makeFirstResponder(self)
                if let editor = self.currentEditor() {
                    editor.selectedRange = NSRange(location: (self.stringValue as NSString).length, length: 0)
                }
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: StructureInlineTextField
        init(parent: StructureInlineTextField) { self.parent = parent }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() { return false }
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onConfirm()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            case #selector(NSResponder.insertTab(_:)):
                parent.onTab(false)
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                parent.onTab(true)
                return true
            default:
                return false
            }
        }
    }
}

/// Invisible AppKit key responder mounted when `可空` cell holds keyboard Tab focus (`Space` toggles, `Tab` advances).
struct StructureNullableKeyResponder: NSViewRepresentable {
    let onToggle: () -> Void
    let onConfirm: () -> Void
    let onCancel: () -> Void
    let onTab: (Bool) -> Void

    func makeNSView(context: Context) -> KeyStopView {
        let v = KeyStopView()
        v.onToggle = onToggle
        v.onConfirm = onConfirm
        v.onCancel = onCancel
        v.onTab = onTab
        return v
    }

    func updateNSView(_ nsView: KeyStopView, context: Context) {
        nsView.onToggle = onToggle
        nsView.onConfirm = onConfirm
        nsView.onCancel = onCancel
        nsView.onTab = onTab
        if let win = nsView.window, win.firstResponder !== nsView {
            DispatchQueue.main.async { [weak nsView] in
                guard let nsView, let w = nsView.window else { return }
                w.makeFirstResponder(nsView)
            }
        }
    }

    final class KeyStopView: NSView {
        var onToggle: (() -> Void)?
        var onConfirm: (() -> Void)?
        var onCancel: (() -> Void)?
        var onTab: ((Bool) -> Void)?

        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self, let win = self.window else { return }
                win.makeFirstResponder(self)
            }
        }

        override func keyDown(with event: NSEvent) {
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            switch event.keyCode {
            case 49: // Space
                onToggle?()
            case 36, 76: // Return / Enter
                onConfirm?()
            case 53: // Escape
                onCancel?()
            case 48: // Tab
                onTab?(flags.contains(.shift))
            default:
                super.keyDown(with: event)
            }
        }
    }
}

// MARK: - Multi-Dialect Structure DDL Builder

@MainActor
enum DatabaseStructureColumnEditSheet {
    static func defaultStarterColumns(for engine: JDBCEngine) -> [StructureColumnDraft] {
        let defaultIDType: String = switch engine {
        case .postgres, .kingbase: "bigserial"
        case .sqlite: "INTEGER"
        case .oracle, .dm: "NUMBER(19)"
        case .clickHouse: "UInt64"
        default: "bigint"
        }
        let defaultTextType: String = switch engine {
        case .sqlite: "TEXT"
        case .clickHouse: "String"
        case .oracle, .dm: "VARCHAR2(128)"
        case .sqlServer: "nvarchar(128)"
        default: "varchar(128)"
        }
        return [
            StructureColumnDraft(
                name: "id",
                dataType: defaultIDType,
                isPrimaryKey: true,
                isAutoIncrement: engine != .postgres && engine != .kingbase && engine != .clickHouse,
                nullable: false,
                comment: "ID"
            ),
            StructureColumnDraft(
                name: "name",
                dataType: defaultTextType,
                isPrimaryKey: false,
                isAutoIncrement: false,
                nullable: false,
                comment: ""
            )
        ]
    }

    static func defaultNewColumn(for engine: JDBCEngine, suggestedIndex: Int, autoName: Bool = false) -> StructureColumnDraft {
        let choices = DatabaseAdminSQL.commonTypes(for: engine)
        let fallbackType = choices.first(where: {
            $0.lowercased().contains("255") || $0.lowercased().contains("char") || $0 == "TEXT" || $0 == "String"
        }) ?? "varchar(255)"
        return StructureColumnDraft(
            name: autoName ? "column_\(suggestedIndex)" : "",
            dataType: fallbackType,
            isPrimaryKey: false,
            isAutoIncrement: false,
            nullable: true,
            defaultValue: "",
            comment: ""
        )
    }

    static func buildDropColumnStatement(engine: JDBCEngine, database: String, schema: String, table: String, column: String) -> String {
        let rel = DatabaseAdminSQL.qualifiedRelation(database: database, schema: schema, name: table, engine: engine)
        let col = DatabaseAdminSQL.quoteIdent(column, engine: engine)
        return "ALTER TABLE \(rel) DROP COLUMN \(col)"
    }

    static func buildAddColumnStatements(
        engine: JDBCEngine,
        database: String,
        schema: String,
        table: String,
        draft: StructureColumnDraft
    ) -> [String] {
        let colName = draft.trimmedName
        let colType = draft.trimmedType
        let defExpr = draft.trimmedDefault
        let cmt = draft.trimmedComment
        guard DatabaseAdminSQL.validIdentifier(colName),
              DatabaseAdminSQL.validTypeToken(colType),
              DatabaseAdminSQL.validDefaultExpression(defExpr) else {
            return []
        }
        let rel = DatabaseAdminSQL.qualifiedRelation(database: database, schema: schema, name: table, engine: engine)
        let qCol = DatabaseAdminSQL.quoteIdent(colName, engine: engine)
        var clause = "\(qCol) \(colType)"
        if (!draft.nullable || draft.isPrimaryKey) && engine != .clickHouse {
            clause += " NOT NULL"
        }
        if !defExpr.isEmpty && !draft.isAutoIncrement {
            clause += " DEFAULT \(defExpr)"
        }
        if draft.isAutoIncrement && (engine == .mysql || engine == .mariadb) {
            clause += " AUTO_INCREMENT"
        }
        if draft.isPrimaryKey && engine != .clickHouse {
            clause += " PRIMARY KEY"
        }

        var out: [String] = []
        switch engine {
        case .mysql, .mariadb, .clickHouse:
            if !cmt.isEmpty {
                clause += " COMMENT \(DatabaseAdminSQL.quoteLiteral(cmt, engine: engine))"
            }
            out.append("ALTER TABLE \(rel) ADD COLUMN \(clause)")
        case .sqlServer:
            out.append("ALTER TABLE \(rel) ADD \(clause)")
        case .oracle, .dm:
            out.append("ALTER TABLE \(rel) ADD (\(clause))")
            if !cmt.isEmpty {
                out.append("COMMENT ON COLUMN \(rel).\(qCol) IS \(DatabaseAdminSQL.quoteLiteral(cmt, engine: engine))")
            }
        case .postgres, .kingbase, .sqlite:
            out.append("ALTER TABLE \(rel) ADD COLUMN \(clause)")
            if !cmt.isEmpty && engine != .sqlite {
                out.append("COMMENT ON COLUMN \(rel).\(qCol) IS \(DatabaseAdminSQL.quoteLiteral(cmt, engine: engine))")
            }
        }
        return out
    }

    static func buildAlterColumnStatements(
        engine: JDBCEngine,
        database: String,
        schema: String,
        table: String,
        original: JDBCTableColumnStructure,
        newName: String,
        newType: String,
        newNullable: Bool,
        newAutoIncrement: Bool? = nil,
        newDefault: String,
        newComment: String
    ) -> [String] {
        guard DatabaseAdminSQL.validIdentifier(newName),
              DatabaseAdminSQL.validTypeToken(newType),
              DatabaseAdminSQL.validDefaultExpression(newDefault) else {
            return []
        }
        let rel = DatabaseAdminSQL.qualifiedRelation(database: database, schema: schema, name: table, engine: engine)
        let oldCol = DatabaseAdminSQL.quoteIdent(original.name, engine: engine)
        let nextCol = DatabaseAdminSQL.quoteIdent(newName, engine: engine)
        let origDef = (original.defaultValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let origCmt = original.comment.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetAuto = newAutoIncrement ?? original.isAutoIncrement

        let renamed = newName != original.name
        let typeChanged = newType != original.dataType
        let nullChanged = newNullable != original.nullable
        let autoChanged = targetAuto != original.isAutoIncrement
        let defChanged = newDefault != origDef
        let cmtChanged = newComment != origCmt

        if engine == .sqlite {
            return renamed ? ["ALTER TABLE \(rel) RENAME COLUMN \(oldCol) TO \(nextCol)"] : []
        }

        switch engine {
        case .mysql, .mariadb:
            guard renamed || typeChanged || nullChanged || autoChanged || defChanged || cmtChanged else { return [] }
            var spec = "\(newType) \(newNullable ? "NULL" : "NOT NULL")"
            if targetAuto { spec += " AUTO_INCREMENT" }
            if !newDefault.isEmpty && !targetAuto { spec += " DEFAULT \(newDefault)" }
            if !newComment.isEmpty || cmtChanged {
                spec += " COMMENT \(DatabaseAdminSQL.quoteLiteral(newComment, engine: engine))"
            }
            if renamed {
                return ["ALTER TABLE \(rel) CHANGE COLUMN \(oldCol) \(nextCol) \(spec)"]
            }
            return ["ALTER TABLE \(rel) MODIFY COLUMN \(nextCol) \(spec)"]

        case .postgres, .kingbase:
            var out: [String] = []
            if renamed {
                out.append("ALTER TABLE \(rel) RENAME COLUMN \(oldCol) TO \(nextCol)")
            }
            if typeChanged {
                out.append("ALTER TABLE \(rel) ALTER COLUMN \(nextCol) TYPE \(newType)")
            }
            if nullChanged {
                out.append("ALTER TABLE \(rel) ALTER COLUMN \(nextCol) \(newNullable ? "DROP NOT NULL" : "SET NOT NULL")")
            }
            if defChanged {
                out.append(newDefault.isEmpty
                    ? "ALTER TABLE \(rel) ALTER COLUMN \(nextCol) DROP DEFAULT"
                    : "ALTER TABLE \(rel) ALTER COLUMN \(nextCol) SET DEFAULT \(newDefault)")
            }
            if cmtChanged {
                out.append("COMMENT ON COLUMN \(rel).\(nextCol) IS \(DatabaseAdminSQL.quoteLiteral(newComment, engine: engine))")
            }
            return out

        case .sqlServer:
            var out: [String] = []
            if renamed {
                let targetPath = schema.isEmpty ? "\(table).\(original.name)" : "\(schema).\(table).\(original.name)"
                out.append("EXEC sp_rename \(DatabaseAdminSQL.quoteLiteral(targetPath, engine: engine)), \(DatabaseAdminSQL.quoteLiteral(newName, engine: engine)), 'COLUMN'")
            }
            if typeChanged || nullChanged {
                out.append("ALTER TABLE \(rel) ALTER COLUMN \(nextCol) \(newType) \(newNullable ? "NULL" : "NOT NULL")")
            }
            return out

        default: // Oracle / DM
            var out: [String] = []
            if renamed {
                out.append("ALTER TABLE \(rel) RENAME COLUMN \(oldCol) TO \(nextCol)")
            }
            if typeChanged || nullChanged || defChanged {
                var spec = newType
                if defChanged && !newDefault.isEmpty { spec += " DEFAULT \(newDefault)" }
                if nullChanged { spec += newNullable ? " NULL" : " NOT NULL" }
                out.append("ALTER TABLE \(rel) MODIFY (\(nextCol) \(spec))")
            }
            if cmtChanged {
                out.append("COMMENT ON COLUMN \(rel).\(nextCol) IS \(DatabaseAdminSQL.quoteLiteral(newComment, engine: engine))")
            }
            return out
        }
    }

    static func buildCreateIndexPreview(
        engine: JDBCEngine,
        database: String,
        schema: String,
        table: String,
        index: StructureIndexDraft
    ) -> String? {
        guard index.isValidNew else { return nil }
        let rel = DatabaseAdminSQL.qualifiedRelation(database: database, schema: schema, name: table, engine: engine)
        let qIdx = DatabaseAdminSQL.quoteIdent(index.trimmedName, engine: engine)
        let cols = index.columns.map { DatabaseAdminSQL.quoteIdent($0, engine: engine) }.joined(separator: ", ")
        let uniqueToken = index.unique ? "UNIQUE " : ""
        let method = index.method.trimmingCharacters(in: .whitespacesAndNewlines)
        if !method.isEmpty && (engine == .mysql || engine == .mariadb || engine == .postgres || engine == .kingbase) {
            if engine == .postgres || engine == .kingbase {
                return "CREATE \(uniqueToken)INDEX \(qIdx) ON \(rel) USING \(method) (\(cols))"
            }
            return "CREATE \(uniqueToken)INDEX \(qIdx) ON \(rel) (\(cols)) USING \(method)"
        }
        return "CREATE \(uniqueToken)INDEX \(qIdx) ON \(rel) (\(cols))"
    }

    static func buildDropIndexPreview(
        engine: JDBCEngine,
        database: String,
        schema: String,
        table: String,
        indexName: String
    ) -> String {
        let rel = DatabaseAdminSQL.qualifiedRelation(database: database, schema: schema, name: table, engine: engine)
        let qIdx = DatabaseAdminSQL.quoteIdent(indexName, engine: engine)
        switch engine {
        case .mysql, .mariadb, .sqlServer:
            return "DROP INDEX \(qIdx) ON \(rel)"
        case .postgres, .kingbase, .oracle, .dm:
            let sch = schema.isEmpty ? DatabaseAdminSQL.defaultSchema(for: engine, fallbackDatabase: database) : schema
            let qualIdx = sch.isEmpty ? qIdx : "\(DatabaseAdminSQL.quoteIdent(sch, engine: engine)).\(qIdx)"
            return "DROP INDEX \(qualIdx)"
        default:
            return "DROP INDEX \(qIdx)"
        }
    }

    static func buildCreateTableStatements(
        engine: JDBCEngine,
        database: String,
        schema: String,
        tableName: String,
        tableComment: String,
        columns: [StructureColumnDraft],
        indexes: [StructureIndexDraft]
    ) -> [String]? {
        let tbl = tableName.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeCols = columns.filter { !$0.markedForDrop && !$0.isBlankUntouchedNewRow }
        guard DatabaseAdminSQL.validIdentifier(tbl), !activeCols.isEmpty else { return nil }
        let sch = schema.trimmingCharacters(in: .whitespacesAndNewlines)
        if [.postgres, .kingbase, .sqlServer].contains(engine) && !DatabaseAdminSQL.validIdentifier(sch) {
            return nil
        }

        var seenNames = Set<String>()
        for col in activeCols {
            let cn = col.trimmedName
            guard DatabaseAdminSQL.validIdentifier(cn),
                  DatabaseAdminSQL.validTypeToken(col.trimmedType),
                  DatabaseAdminSQL.validDefaultExpression(col.trimmedDefault),
                  seenNames.insert(cn.lowercased()).inserted else {
                return nil
            }
        }

        let qualified = DatabaseAdminSQL.qualifiedRelation(database: database, schema: sch, name: tbl, engine: engine)
        let pkCols = activeCols.filter(\.isPrimaryKey)
        let singleSQLiteAutoPK = engine == .sqlite && pkCols.count == 1 && pkCols[0].isAutoIncrement && pkCols[0].trimmedType.uppercased() == "INTEGER"

        var colDefs: [String] = []
        var postStatements: [String] = []

        for col in activeCols {
            let qCol = DatabaseAdminSQL.quoteIdent(col.trimmedName, engine: engine)
            let typ = col.trimmedType
            var parts = [qCol, typ]

            if singleSQLiteAutoPK && col.isPrimaryKey {
                parts.append("PRIMARY KEY AUTOINCREMENT")
            } else {
                if col.isAutoIncrement {
                    switch engine {
                    case .mysql, .mariadb:
                        break
                    case .sqlServer:
                        parts.append("IDENTITY(1,1)")
                    case .oracle, .dm:
                        parts.append("GENERATED BY DEFAULT AS IDENTITY")
                    case .postgres, .kingbase:
                        if !typ.lowercased().contains("serial") {
                            parts.append("GENERATED BY DEFAULT AS IDENTITY")
                        }
                    default:
                        break
                    }
                }
                if (!col.nullable || col.isPrimaryKey) && engine != .clickHouse {
                    parts.append("NOT NULL")
                }
                let def = col.trimmedDefault
                if !def.isEmpty && !col.isAutoIncrement {
                    parts.append("DEFAULT \(def)")
                }
                if col.isAutoIncrement && (engine == .mysql || engine == .mariadb) {
                    parts.append("AUTO_INCREMENT")
                }
            }

            let cmt = col.trimmedComment
            if !cmt.isEmpty {
                switch engine {
                case .mysql, .mariadb, .clickHouse:
                    parts.append("COMMENT \(DatabaseAdminSQL.quoteLiteral(cmt, engine: engine))")
                case .postgres, .kingbase, .oracle, .dm:
                    postStatements.append("COMMENT ON COLUMN \(qualified).\(qCol) IS \(DatabaseAdminSQL.quoteLiteral(cmt, engine: engine))")
                default:
                    break
                }
            }
            colDefs.append("  " + parts.joined(separator: " "))
        }

        if !pkCols.isEmpty && !singleSQLiteAutoPK && engine != .clickHouse {
            let pkList = pkCols.map { DatabaseAdminSQL.quoteIdent($0.trimmedName, engine: engine) }.joined(separator: ", ")
            colDefs.append("  PRIMARY KEY (\(pkList))")
        }

        var createSQL = "CREATE TABLE \(qualified) (\n" + colDefs.joined(separator: ",\n") + "\n)"
        let tblCmt = tableComment.trimmingCharacters(in: .whitespacesAndNewlines)

        switch engine {
        case .mysql, .mariadb:
            createSQL += " ENGINE=InnoDB DEFAULT CHARSET=utf8mb4"
            if !tblCmt.isEmpty {
                createSQL += " COMMENT=\(DatabaseAdminSQL.quoteLiteral(tblCmt, engine: engine))"
            }
        case .clickHouse:
            let orderCols = pkCols.isEmpty
                ? "tuple()"
                : "(" + pkCols.map { DatabaseAdminSQL.quoteIdent($0.trimmedName, engine: engine) }.joined(separator: ", ") + ")"
            createSQL += " ENGINE = MergeTree ORDER BY \(orderCols)"
            if !tblCmt.isEmpty {
                createSQL += " COMMENT \(DatabaseAdminSQL.quoteLiteral(tblCmt, engine: engine))"
            }
        case .postgres, .kingbase, .oracle, .dm:
            if !tblCmt.isEmpty {
                postStatements.insert("COMMENT ON TABLE \(qualified) IS \(DatabaseAdminSQL.quoteLiteral(tblCmt, engine: engine))", at: 0)
            }
        default:
            break
        }

        for idx in indexes where !idx.markedForDrop && idx.isValidNew {
            if let idxSQL = buildCreateIndexPreview(engine: engine, database: database, schema: sch, table: tbl, index: idx) {
                postStatements.append(idxSQL)
            }
        }

        return [createSQL] + postStatements
    }
}
