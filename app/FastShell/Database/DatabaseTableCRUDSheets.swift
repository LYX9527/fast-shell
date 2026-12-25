import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchCore
import WorkbenchUI

// MARK: - 2. Table CRUD & Visual Create Table Designer

struct DatabaseTableSheetView: View {
    let session: DatabaseSessionModel
    let modal: DatabaseTableModal

    var body: some View {
        switch modal {
        case let .create(database):
            CreateTableDesignerDialog(session: session, database: database)
        case let .addColumn(database, object):
            QuickColumnAlterDialog(session: session, database: database, object: object, mode: .add)
        case let .renameColumn(database, object, columnName):
            QuickColumnAlterDialog(session: session, database: database, object: object, mode: .rename(columnName))
        case let .dropColumn(database, object, columnName):
            QuickColumnAlterDialog(session: session, database: database, object: object, mode: .drop(columnName))
        case let .rename(database, object):
            TableMaintenanceDialog(session: session, database: database, object: object, action: .rename)
        case let .editComment(database, object):
            TableMaintenanceDialog(session: session, database: database, object: object, action: .comment)
        case let .duplicate(database, object):
            TableMaintenanceDialog(session: session, database: database, object: object, action: .duplicate)
        case let .truncate(database, object):
            TableMaintenanceDialog(session: session, database: database, object: object, action: .truncate)
        case let .drop(database, object):
            TableMaintenanceDialog(session: session, database: database, object: object, action: .drop)
        }
    }
}

private struct DraftTableColumn: Identifiable, Equatable {
    let id = UUID()
    var name: String
    var type: String
    var isPrimaryKey: Bool = false
    var isAutoIncrement: Bool = false
    var isNullable: Bool = true
    var defaultSQL: String = ""
    var comment: String = ""
}

private struct CreateTableDesignerDialog: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: DatabaseSessionModel
    let database: String

    @State private var tableName = ""
    @State private var schemaName: String
    @State private var tableComment = ""
    @State private var columns: [DraftTableColumn]
    @State private var busy = false
    @State private var errorMessage: String?

    private var engine: JDBCEngine { session.profile?.engine ?? .mysql }

    init(session: DatabaseSessionModel, database: String) {
        self.session = session
        self.database = database
        let eng = session.profile?.engine ?? .mysql
        _schemaName = State(initialValue: DatabaseAdminSQL.defaultSchema(for: eng, fallbackDatabase: database))
        let defaultIDType: String = switch eng {
        case .postgres, .kingbase: "bigserial"
        case .sqlite: "INTEGER"
        case .oracle, .dm: "NUMBER(19)"
        case .clickHouse: "UInt64"
        default: "bigint"
        }
        _columns = State(initialValue: [
            DraftTableColumn(
                name: "id",
                type: defaultIDType,
                isPrimaryKey: true,
                isAutoIncrement: eng != .postgres && eng != .kingbase && eng != .clickHouse,
                isNullable: false,
                comment: "ID"
            ),
            DraftTableColumn(
                name: "name",
                type: eng == .sqlite ? "TEXT" : (eng == .clickHouse ? "String" : (eng == .oracle || eng == .dm ? "VARCHAR2(128)" : (eng == .sqlServer ? "nvarchar(128)" : "varchar(128)"))),
                isPrimaryKey: false,
                isAutoIncrement: false,
                isNullable: false
            )
        ])
    }

    private var usesSchemaField: Bool {
        [.postgres, .kingbase, .sqlServer].contains(engine)
    }

    private var generatedStatements: [String]? {
        let tbl = tableName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DatabaseAdminSQL.validIdentifier(tbl), !columns.isEmpty else { return nil }
        let sch = schemaName.trimmingCharacters(in: .whitespacesAndNewlines)
        if usesSchemaField && !DatabaseAdminSQL.validIdentifier(sch) { return nil }

        var seenNames = Set<String>()
        for col in columns {
            let cn = col.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard DatabaseAdminSQL.validIdentifier(cn),
                  DatabaseAdminSQL.validTypeToken(col.type),
                  DatabaseAdminSQL.validDefaultExpression(col.defaultSQL),
                  seenNames.insert(cn.lowercased()).inserted else {
                return nil
            }
        }

        let qualified = DatabaseAdminSQL.qualifiedRelation(database: database, schema: sch, name: tbl, engine: engine)
        let pkCols = columns.filter(\.isPrimaryKey)
        let singleSQLiteAutoPK = engine == .sqlite && pkCols.count == 1 && pkCols[0].isAutoIncrement && pkCols[0].type.uppercased() == "INTEGER"

        var colDefs: [String] = []
        var postStatements: [String] = []

        for col in columns {
            let cn = col.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let qCol = DatabaseAdminSQL.quoteIdent(cn, engine: engine)
            let typ = col.type.trimmingCharacters(in: .whitespacesAndNewlines)
            var parts = [qCol, typ]

            if singleSQLiteAutoPK && col.isPrimaryKey {
                parts.append("PRIMARY KEY AUTOINCREMENT")
            } else {
                if col.isAutoIncrement {
                    switch engine {
                    case .mysql, .mariadb:
                        break // appended after NOT NULL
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
                if !col.isNullable || col.isPrimaryKey {
                    if engine != .clickHouse {
                        parts.append("NOT NULL")
                    }
                }
                let def = col.defaultSQL.trimmingCharacters(in: .whitespacesAndNewlines)
                if !def.isEmpty && !col.isAutoIncrement {
                    parts.append("DEFAULT \(def)")
                }
                if col.isAutoIncrement && (engine == .mysql || engine == .mariadb) {
                    parts.append("AUTO_INCREMENT")
                }
            }

            let cmt = col.comment.trimmingCharacters(in: .whitespacesAndNewlines)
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
            let pkList = pkCols.map { DatabaseAdminSQL.quoteIdent($0.name.trimmingCharacters(in: .whitespacesAndNewlines), engine: engine) }.joined(separator: ", ")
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
                : "(" + pkCols.map { DatabaseAdminSQL.quoteIdent($0.name.trimmingCharacters(in: .whitespacesAndNewlines), engine: engine) }.joined(separator: ", ") + ")"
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

        return [createSQL] + postStatements
    }

    var body: some View {
        let statements = generatedStatements
        let typeChoices = DatabaseAdminSQL.commonTypes(for: engine)
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("新建数据表").font(.system(size: 15, weight: .semibold))
                    Text("目标数据库：\(session.databaseLabel(database))（\(engine.title)）")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
                Spacer()
                WorkbenchAction("添加字段", compact: true) {
                    let fallbackType = typeChoices.first(where: { $0.lowercased().contains("char") || $0 == "TEXT" || $0 == "String" }) ?? "varchar(64)"
                    columns.append(DraftTableColumn(name: "col_\(columns.count + 1)", type: fallbackType))
                }
            }

            HStack(spacing: 10) {
                if usesSchemaField {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("模式 (Schema)").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                        WorkbenchField(
                            label: WorkbenchLocalization.string("模式", locale: locale),
                            text: $schemaName,
                            placeholder: "public"
                        ).frame(width: 120)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("表名").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    WorkbenchField(
                        label: WorkbenchLocalization.string("表名", locale: locale),
                        text: $tableName,
                        placeholder: WorkbenchLocalization.string("例如 user_orders", locale: locale),
                        autofocus: true
                    )
                }
                if engine != .sqlite && engine != .sqlServer {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("表备注（可选）").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                        WorkbenchField(
                            label: WorkbenchLocalization.string("表备注", locale: locale),
                            text: $tableComment,
                            placeholder: WorkbenchLocalization.string("表用途说明", locale: locale)
                        )
                    }
                }
            }

            // Column headers & rows
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Text("字段名").frame(width: 126, alignment: .leading)
                    Text("数据类型").frame(width: 162, alignment: .leading)
                    Text("主键").frame(width: 34)
                    Text("自增").frame(width: 34)
                    Text("可空").frame(width: 34)
                    Text("默认值").frame(width: 104, alignment: .leading)
                    Text("备注").frame(maxWidth: .infinity, alignment: .leading)
                    Spacer().frame(width: 66)
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(PanelPalette.muted)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(PanelPalette.selected)

                ScrollView {
                    VStack(spacing: 1) {
                        ForEach($columns) { $col in
                            columnEditorRow(column: $col, typeChoices: typeChoices)
                        }
                    }
                }
                .frame(minHeight: 150, maxHeight: 230)
                .background(PanelPalette.listing)
            }
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track) }

            VStack(alignment: .leading, spacing: 4) {
                Text("实时建表 DDL 预览").font(.system(size: 11, weight: .medium)).foregroundStyle(PanelPalette.muted)
                ScrollView {
                    Text(verbatim: statements.map { $0.map { $0 + ";" }.joined(separator: "\n") } ?? "-- 请填写有效的表名与字段名")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(statements != nil ? PanelPalette.accent : PanelPalette.muted)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(height: 105)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.error)
                    .fixedSize(horizontal: false, vertical: true)
            }

            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                WorkbenchAction("创建数据表", primary: true, shortcut: .defaultAction) {
                    guard let statements else { return }
                    let createdTable = tableName.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        busy = true
                        errorMessage = nil
                        defer { busy = false }
                        do {
                            try await session.executeTableDDL(in: database, statements: statements, openTableNamed: createdTable)
                            dismiss()
                        } catch let error as JDBCError {
                            errorMessage = error.workbenchDescription()
                        } catch {
                            errorMessage = WorkbenchLocalization.string("建表失败，请检查字段类型、约束或账户权限。", locale: locale)
                        }
                    }
                }
                .disabled(busy || statements == nil)
            }
        }
        .padding(16)
        .frame(width: 740)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
    }

    private func columnEditorRow(column: Binding<DraftTableColumn>, typeChoices: [String]) -> some View {
        let id = column.wrappedValue.id
        let idx = columns.firstIndex { $0.id == id } ?? 0
        return HStack(spacing: 6) {
            WorkbenchField(
                label: WorkbenchLocalization.string("字段名", locale: locale),
                text: column.name,
                placeholder: "column"
            ).frame(width: 126)

            HStack(spacing: 2) {
                WorkbenchField(
                    label: WorkbenchLocalization.string("数据类型", locale: locale),
                    text: column.type,
                    placeholder: "varchar(64)"
                )
                WorkbenchMenuButton(label: WorkbenchLocalization.string("常用类型", locale: locale), items: {
                    typeChoices.map { choice in
                        WorkbenchPopupItem(choice, checked: column.wrappedValue.type.caseInsensitiveCompare(choice) == .orderedSame) {
                            column.wrappedValue.type = choice
                        }
                    }
                }) {
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).frame(width: 20, height: 22)
                }
                .buttonStyle(WorkbenchButton(ink: PanelPalette.muted))
            }
            .frame(width: 162)

            WorkbenchCheckbox(isOn: Binding(
                get: { column.wrappedValue.isPrimaryKey },
                set: { isPK in
                    column.wrappedValue.isPrimaryKey = isPK
                    if isPK { column.wrappedValue.isNullable = false }
                }
            ))
            .frame(width: 34)

            WorkbenchCheckbox(isOn: column.isAutoIncrement)
                .frame(width: 34)
                .disabled(engine == .clickHouse)

            WorkbenchCheckbox(isOn: column.isNullable)
                .frame(width: 34)
                .disabled(column.wrappedValue.isPrimaryKey)

            WorkbenchField(
                label: WorkbenchLocalization.string("默认值", locale: locale),
                text: column.defaultSQL,
                placeholder: "NULL / 0"
            ).frame(width: 104)

            WorkbenchField(
                label: WorkbenchLocalization.string("字段备注", locale: locale),
                text: column.comment,
                placeholder: WorkbenchLocalization.string("可选", locale: locale)
            ).frame(maxWidth: .infinity)

            HStack(spacing: 1) {
                DatabaseIconButton("arrow.up", "上移字段") {
                    guard idx > 0 else { return }
                    columns.swapAt(idx, idx - 1)
                }.disabled(idx == 0)
                DatabaseIconButton("arrow.down", "下移字段") {
                    guard idx + 1 < columns.count else { return }
                    columns.swapAt(idx, idx + 1)
                }.disabled(idx + 1 >= columns.count)
                DatabaseIconButton("trash", "移除字段") {
                    guard columns.count > 1 else { return }
                    columns.removeAll { $0.id == id }
                }.disabled(columns.count <= 1)
            }
            .frame(width: 66)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(idx.isMultiple(of: 2) ? PanelPalette.surface : PanelPalette.listing)
    }
}

// MARK: - 3. Universal Column Add / Rename / Drop Dialog (All 9 Engines)

private struct QuickColumnAlterDialog: View {
    enum Mode {
        case add
        case rename(String)
        case drop(String)
    }

    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: DatabaseSessionModel
    let database: String
    let object: JDBCObject
    let mode: Mode

    @State private var name = ""
    @State private var type = ""
    @State private var nullable = true
    @State private var defaultSQL = ""
    @State private var comment = ""
    @State private var busy = false
    @State private var errorMessage: String?

    private var engine: JDBCEngine { session.profile?.engine ?? .mysql }

    private var statements: [String]? {
        let qualified = DatabaseAdminSQL.qualifiedObject(object, database: database, engine: engine)
        switch mode {
        case .add:
            let colName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard DatabaseAdminSQL.validIdentifier(colName),
                  DatabaseAdminSQL.validTypeToken(type),
                  DatabaseAdminSQL.validDefaultExpression(defaultSQL) else { return nil }
            let qCol = DatabaseAdminSQL.quoteIdent(colName, engine: engine)
            let typ = type.trimmingCharacters(in: .whitespacesAndNewlines)
            let def = defaultSQL.trimmingCharacters(in: .whitespacesAndNewlines)
            let cmt = comment.trimmingCharacters(in: .whitespacesAndNewlines)
            var clause = "\(qCol) \(typ)"
            if !nullable && engine != .clickHouse {
                clause += " NOT NULL"
            }
            if !def.isEmpty {
                clause += " DEFAULT \(def)"
            }
            var out: [String] = []
            switch engine {
            case .mysql, .mariadb, .clickHouse:
                if !cmt.isEmpty {
                    clause += " COMMENT \(DatabaseAdminSQL.quoteLiteral(cmt, engine: engine))"
                }
                out.append("ALTER TABLE \(qualified) ADD COLUMN \(clause)")
            case .sqlServer:
                out.append("ALTER TABLE \(qualified) ADD \(clause)")
            case .oracle, .dm:
                out.append("ALTER TABLE \(qualified) ADD (\(clause))")
                if !cmt.isEmpty {
                    out.append("COMMENT ON COLUMN \(qualified).\(qCol) IS \(DatabaseAdminSQL.quoteLiteral(cmt, engine: engine))")
                }
            case .postgres, .kingbase, .sqlite:
                out.append("ALTER TABLE \(qualified) ADD COLUMN \(clause)")
                if !cmt.isEmpty && engine != .sqlite {
                    out.append("COMMENT ON COLUMN \(qualified).\(qCol) IS \(DatabaseAdminSQL.quoteLiteral(cmt, engine: engine))")
                }
            }
            return out

        case let .rename(oldName):
            let newCol = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard DatabaseAdminSQL.validIdentifier(newCol), newCol != oldName else { return nil }
            if engine == .sqlServer {
                let sch = object.schema.isEmpty ? "dbo" : object.schema
                let target = "\(sch).\(object.name).\(oldName)"
                return ["EXEC sp_rename \(DatabaseAdminSQL.quoteLiteral(target, engine: engine)), \(DatabaseAdminSQL.quoteLiteral(newCol, engine: engine)), 'COLUMN'"]
            }
            let qOld = DatabaseAdminSQL.quoteIdent(oldName, engine: engine)
            let qNew = DatabaseAdminSQL.quoteIdent(newCol, engine: engine)
            return ["ALTER TABLE \(qualified) RENAME COLUMN \(qOld) TO \(qNew)"]

        case let .drop(colName):
            let qCol = DatabaseAdminSQL.quoteIdent(colName, engine: engine)
            return ["ALTER TABLE \(qualified) DROP COLUMN \(qCol)"]
        }
    }

    var body: some View {
        let sqls = statements
        let typeChoices = DatabaseAdminSQL.commonTypes(for: engine)
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 15, weight: .semibold))
            Text(verbatim: object.name).font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)

            switch mode {
            case .add:
                VStack(alignment: .leading, spacing: 4) {
                    Text("字段名").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    WorkbenchField(label: WorkbenchLocalization.string("字段名", locale: locale), text: $name, placeholder: "status", autofocus: true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("数据类型").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    HStack(spacing: 4) {
                        WorkbenchField(label: WorkbenchLocalization.string("数据类型", locale: locale), text: $type, placeholder: typeChoices.first ?? "varchar(64)")
                        WorkbenchMenuButton(label: WorkbenchLocalization.string("常用类型", locale: locale), items: {
                            typeChoices.map { c in WorkbenchPopupItem(c) { type = c } }
                        }) {
                            Image(systemName: "chevron.down").font(.system(size: 10)).frame(width: 24, height: 24)
                        }.buttonStyle(WorkbenchButton(ink: PanelPalette.muted))
                    }
                }
                WorkbenchCheckbox("允许 NULL", isOn: $nullable)
                VStack(alignment: .leading, spacing: 4) {
                    Text("默认值（可选）").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    WorkbenchField(label: WorkbenchLocalization.string("默认值", locale: locale), text: $defaultSQL, placeholder: "留空无默认值")
                }
                if engine != .sqlite && engine != .sqlServer {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("字段备注（可选）").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                        WorkbenchField(label: WorkbenchLocalization.string("字段备注", locale: locale), text: $comment, placeholder: "留空无备注")
                    }
                }
            case let .rename(oldName):
                VStack(alignment: .leading, spacing: 4) {
                    Text("原字段名：\(oldName)").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    WorkbenchField(label: WorkbenchLocalization.string("新字段名", locale: locale), text: $name, placeholder: oldName, autofocus: true)
                }
            case let .drop(colName):
                Label("删除字段「\(colName)」将永久清除该列的所有数据，请核对 SQL 后确认。", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let sqls {
                Text(verbatim: sqls.map { $0 + ";" }.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(PanelPalette.accent)
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            }

            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                WorkbenchAction(isDestructive ? "确认删除字段" : "执行变更", primary: true, shortcut: .defaultAction) {
                    guard let sqls else { return }
                    Task {
                        busy = true
                        errorMessage = nil
                        defer { busy = false }
                        do {
                            try await session.executeTableDDL(in: database, statements: sqls, refreshObjectNamed: object.name)
                            dismiss()
                        } catch let error as JDBCError {
                            errorMessage = error.workbenchDescription()
                        } catch {
                            errorMessage = WorkbenchLocalization.string("表结构变更失败，请检查语法、约束或权限。", locale: locale)
                        }
                    }
                }.disabled(busy || sqls == nil)
            }
        }
        .padding(16)
        .frame(width: 480)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .onAppear {
            if case .add = mode, type.isEmpty {
                type = typeChoices.first(where: { $0.lowercased().contains("char") || $0 == "TEXT" || $0 == "String" }) ?? "varchar(64)"
            } else if case let .rename(old) = mode {
                name = old
            }
        }
    }

    private var isDestructive: Bool {
        if case .drop = mode { return true }
        return false
    }

    private var title: LocalizedStringResource {
        switch mode {
        case .add: "新增表字段"
        case .rename: "重命名字段"
        case .drop: "删除表字段"
        }
    }
}

// MARK: - 4. Table Rename / Comment / Duplicate / Truncate / Drop Dialog

private struct TableMaintenanceDialog: View {
    enum Action {
        case rename, comment, duplicate, truncate, drop
    }

    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: DatabaseSessionModel
    let database: String
    let object: JDBCObject
    let action: Action

    @State private var inputText = ""
    @State private var copyWithData = true
    @State private var busy = false
    @State private var errorMessage: String?

    private var engine: JDBCEngine { session.profile?.engine ?? .mysql }

    private var statements: [String]? {
        let src = DatabaseAdminSQL.qualifiedObject(object, database: database, engine: engine)
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)

        switch action {
        case .rename:
            guard DatabaseAdminSQL.validIdentifier(trimmed), trimmed != object.name else { return nil }
            let qNew = DatabaseAdminSQL.quoteIdent(trimmed, engine: engine)
            switch engine {
            case .mysql, .mariadb:
                let dst = DatabaseAdminSQL.qualifiedRelation(database: object.catalog.isEmpty ? database : object.catalog, schema: "", name: trimmed, engine: engine)
                return ["RENAME TABLE \(src) TO \(dst)"]
            case .clickHouse:
                let dst = DatabaseAdminSQL.qualifiedRelation(database: object.catalog.isEmpty ? database : object.catalog, schema: "", name: trimmed, engine: engine)
                return ["RENAME TABLE \(src) TO \(dst)"]
            case .sqlServer:
                let sch = object.schema.isEmpty ? "dbo" : object.schema
                return ["EXEC sp_rename \(DatabaseAdminSQL.quoteLiteral("\(sch).\(object.name)", engine: engine)), \(DatabaseAdminSQL.quoteLiteral(trimmed, engine: engine))"]
            case .postgres, .kingbase, .sqlite, .oracle, .dm:
                return ["ALTER TABLE \(src) RENAME TO \(qNew)"]
            }

        case .comment:
            guard !trimmed.contains("\0"), trimmed.utf8.count <= 2048 else { return nil }
            let lit = DatabaseAdminSQL.quoteLiteral(trimmed, engine: engine)
            switch engine {
            case .mysql, .mariadb:
                return ["ALTER TABLE \(src) COMMENT = \(lit)"]
            case .clickHouse:
                return ["ALTER TABLE \(src) MODIFY COMMENT \(lit)"]
            case .postgres, .kingbase, .oracle, .dm:
                return ["COMMENT ON TABLE \(src) IS \(lit)"]
            case .sqlite, .sqlServer:
                return nil
            }

        case .duplicate:
            guard DatabaseAdminSQL.validIdentifier(trimmed), trimmed != object.name else { return nil }
            let dst = DatabaseAdminSQL.qualifiedRelation(
                database: object.catalog.isEmpty ? database : object.catalog,
                schema: object.schema,
                name: trimmed,
                engine: engine
            )
            switch engine {
            case .mysql, .mariadb, .clickHouse:
                var sqls = ["CREATE TABLE \(dst) LIKE \(src)"]
                if copyWithData {
                    sqls.append("INSERT INTO \(dst) SELECT * FROM \(src)")
                }
                return sqls
            case .postgres, .kingbase:
                var sqls = ["CREATE TABLE \(dst) (LIKE \(src) INCLUDING ALL)"]
                if copyWithData {
                    sqls.append("INSERT INTO \(dst) SELECT * FROM \(src)")
                }
                return sqls
            case .sqlServer:
                let cond = copyWithData ? "" : " WHERE 1 = 0"
                return ["SELECT * INTO \(dst) FROM \(src)\(cond)"]
            case .sqlite, .oracle, .dm:
                let cond = copyWithData ? "" : " WHERE 1 = 0"
                return ["CREATE TABLE \(dst) AS SELECT * FROM \(src)\(cond)"]
            }

        case .truncate:
            if engine == .sqlite {
                return ["DELETE FROM \(src)"]
            }
            return ["TRUNCATE TABLE \(src)"]

        case .drop:
            let kind = object.isView ? "VIEW" : "TABLE"
            return ["DROP \(kind) \(src)"]
        }
    }

    var body: some View {
        let sqls = statements
        let destructive = action == .truncate || action == .drop
        VStack(alignment: .leading, spacing: 12) {
            Text(dialogTitle).font(.system(size: 15, weight: .semibold))
                .foregroundStyle(destructive ? PanelPalette.error : PanelPalette.ink)

            switch action {
            case .rename:
                VStack(alignment: .leading, spacing: 4) {
                    Text("新表名").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    WorkbenchField(label: WorkbenchLocalization.string("新表名", locale: locale), text: $inputText, placeholder: object.name, autofocus: true)
                }
            case .comment:
                VStack(alignment: .leading, spacing: 4) {
                    Text("表备注").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    WorkbenchField(label: WorkbenchLocalization.string("表备注", locale: locale), text: $inputText, placeholder: WorkbenchLocalization.string("输入表备注说明", locale: locale), autofocus: true)
                }
            case .duplicate:
                VStack(alignment: .leading, spacing: 4) {
                    Text("新表名称").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    WorkbenchField(label: WorkbenchLocalization.string("新表名称", locale: locale), text: $inputText, placeholder: "\(object.name)_copy", autofocus: true)
                }
                WorkbenchCheckbox("同时复制全部表数据（取消勾选则仅复制表结构）", isOn: $copyWithData)
            case .truncate:
                Label("清空表「\(object.name)」将永久移除表内全部数据行（保留表结构），此操作不可撤销。", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            case .drop:
                Label(object.isView ? "确定要永久删除视图「\(object.name)」吗？" : "确定要永久删除数据表「\(object.name)」及其全部数据吗？此操作不可撤销。",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let sqls {
                ScrollView {
                    Text(verbatim: sqls.map { $0 + ";" }.joined(separator: "\n"))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PanelPalette.accent)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(minHeight: 46, maxHeight: 110)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            }

            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                if destructive {
                    Button {
                        guard let sqls else { return }
                        Task { await perform(sqls) }
                    } label: {
                        Text(action == .drop ? (object.isView ? "确认删除视图" : "确认删除表") : "确认清空数据")
                            .fontWeight(.semibold).padding(.horizontal, 10).frame(height: 26)
                    }
                    .buttonStyle(WorkbenchButton(ink: PanelPalette.error, fill: PanelPalette.hover))
                    .disabled(busy || sqls == nil)
                } else {
                    WorkbenchAction("确认执行", primary: true, shortcut: .defaultAction) {
                        guard let sqls else { return }
                        Task { await perform(sqls) }
                    }
                    .disabled(busy || sqls == nil)
                }
            }
        }
        .padding(16)
        .frame(width: 480)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .onAppear {
            switch action {
            case .rename: inputText = object.name
            case .comment: inputText = object.comment
            case .duplicate: inputText = "\(object.name)_copy"
            case .truncate, .drop: break
            }
        }
    }

    private var dialogTitle: String {
        switch action {
        case .rename: WorkbenchLocalization.string("重命名表「\(object.name)」", locale: locale)
        case .comment: WorkbenchLocalization.string("编辑表备注「\(object.name)」", locale: locale)
        case .duplicate: WorkbenchLocalization.string("复制表「\(object.name)」", locale: locale)
        case .truncate: WorkbenchLocalization.string("清空表「\(object.name)」数据", locale: locale)
        case .drop: object.isView
            ? WorkbenchLocalization.string("删除视图「\(object.name)」", locale: locale)
            : WorkbenchLocalization.string("删除数据表「\(object.name)」", locale: locale)
        }
    }

    private func perform(_ sqls: [String]) async {
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
            switch action {
            case .drop:
                try await session.dropRelation(in: database, object: object, statements: sqls)
            case .rename:
                try await session.renameRelation(in: database, object: object, newName: trimmed, statements: sqls)
            case .duplicate:
                try await session.executeTableDDL(in: database, statements: sqls, openTableNamed: trimmed)
            case .comment, .truncate:
                try await session.executeTableDDL(in: database, statements: sqls, refreshObjectNamed: object.name)
            }
            dismiss()
        } catch let error as JDBCError {
            errorMessage = error.workbenchDescription()
        } catch {
            errorMessage = WorkbenchLocalization.string("操作未成功执行，请检查权限或外键关联约束。", locale: locale)
        }
    }
}
