import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchCore
import WorkbenchUI

// MARK: - Safe Multi-Dialect SQL Builder for Admin & Schema CRUD

enum DatabaseAdminSQL {
    private static let protectedCatalogs: Set<String> = [
        "information_schema", "performance_schema", "mysql", "sys",
        "postgres", "template0", "template1", "kingbase", "security",
        "master", "model", "msdb", "tempdb", "system"
    ]

    static func supportsCatalogCRUD(_ engine: JDBCEngine) -> Bool {
        switch engine {
        case .mysql, .mariadb, .postgres, .kingbase, .sqlServer, .clickHouse, .dm:
            true
        case .sqlite, .oracle:
            false
        }
    }

    static func isProtectedCatalog(_ name: String) -> Bool {
        protectedCatalogs.contains(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    static func validIdentifier(_ name: String, maxBytes: Int = 128) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxBytes, !trimmed.contains("\0") else { return false }
        return trimmed.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }

    static func validTypeToken(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 160,
              !trimmed.contains(";"), !trimmed.contains("--"), !trimmed.contains("/*"),
              !trimmed.contains("\0"), !trimmed.contains(where: \.isNewline) else { return false }
        return trimmed.range(of: #"^[A-Za-z_][A-Za-z0-9_ ]*(\([0-9 ,]+\))?([ A-Za-z0-9_]*)(\[\])?$"#,
                             options: .regularExpression) != nil
    }

    static func validDefaultExpression(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        guard trimmed.utf8.count <= 512, !trimmed.contains(";"), !trimmed.contains("--"),
              !trimmed.contains("/*"), !trimmed.contains("\0"), !trimmed.contains(where: \.isNewline) else {
            return false
        }
        return true
    }

    static func quoteIdent(_ name: String, engine: JDBCEngine) -> String {
        switch engine {
        case .mysql, .mariadb, .clickHouse:
            return "`" + name.replacingOccurrences(of: "`", with: "``") + "`"
        case .sqlServer:
            return "[" + name.replacingOccurrences(of: "]", with: "]]") + "]"
        case .postgres, .kingbase, .sqlite, .oracle, .dm:
            return "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
    }

    static func quoteLiteral(_ text: String, engine: JDBCEngine) -> String {
        switch engine {
        case .postgres, .kingbase:
            let esc = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "''")
            return "E'\(esc)'"
        case .mysql, .mariadb, .clickHouse:
            let esc = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "''")
            return "'\(esc)'"
        case .sqlite, .sqlServer, .oracle, .dm:
            let esc = text.replacingOccurrences(of: "'", with: "''")
            return "'\(esc)'"
        }
    }

    static func qualifiedRelation(database: String, schema: String, name: String, engine: JDBCEngine) -> String {
        switch engine {
        case .sqlite:
            return "\"main\"." + quoteIdent(name, engine: engine)
        case .mysql, .mariadb, .clickHouse:
            return database.isEmpty ? quoteIdent(name, engine: engine) : "\(quoteIdent(database, engine: engine)).\(quoteIdent(name, engine: engine))"
        case .postgres, .kingbase, .sqlServer, .oracle, .dm:
            let effectiveSchema = schema.isEmpty ? defaultSchema(for: engine, fallbackDatabase: database) : schema
            return effectiveSchema.isEmpty ? quoteIdent(name, engine: engine) : "\(quoteIdent(effectiveSchema, engine: engine)).\(quoteIdent(name, engine: engine))"
        }
    }

    static func qualifiedObject(_ item: JDBCObject, database: String, engine: JDBCEngine) -> String {
        switch engine {
        case .sqlite:
            return "\"main\"." + quoteIdent(item.name, engine: engine)
        case .mysql, .mariadb, .clickHouse:
            let cat = item.catalog.isEmpty ? database : item.catalog
            return qualifiedRelation(database: cat, schema: "", name: item.name, engine: engine)
        case .postgres, .kingbase, .sqlServer, .oracle, .dm:
            return qualifiedRelation(database: database, schema: item.schema, name: item.name, engine: engine)
        }
    }

    static func defaultSchema(for engine: JDBCEngine, fallbackDatabase: String = "") -> String {
        switch engine {
        case .postgres, .kingbase: "public"
        case .sqlServer: "dbo"
        case .oracle, .dm: fallbackDatabase
        default: ""
        }
    }

    static func commonTypes(for engine: JDBCEngine) -> [String] {
        switch engine {
        case .mysql, .mariadb:
            ["bigint", "int", "varchar(64)", "varchar(255)", "decimal(10,2)", "tinyint(1)", "datetime", "timestamp", "date", "text", "longtext", "json", "blob"]
        case .postgres, .kingbase:
            ["bigserial", "bigint", "integer", "varchar(64)", "varchar(255)", "text", "numeric(10,2)", "boolean", "timestamptz", "timestamp", "date", "jsonb", "uuid", "bytea"]
        case .sqlite:
            ["INTEGER", "TEXT", "REAL", "NUMERIC", "BLOB"]
        case .sqlServer:
            ["bigint", "int", "nvarchar(64)", "nvarchar(255)", "nvarchar(max)", "decimal(10,2)", "bit", "datetime2", "date", "uniqueidentifier", "varbinary(max)"]
        case .oracle, .dm:
            ["NUMBER(19)", "NUMBER(10)", "NUMBER(10,2)", "VARCHAR2(64)", "VARCHAR2(255)", "CLOB", "TIMESTAMP", "DATE", "BLOB"]
        case .clickHouse:
            ["UInt64", "Int64", "Int32", "String", "Float64", "Decimal(10,2)", "DateTime", "Date", "UUID"]
        }
    }

    static func mysqlCharsets() -> [(charset: String, collations: [String])] {
        [
            ("utf8mb4", ["utf8mb4_0900_ai_ci", "utf8mb4_general_ci", "utf8mb4_unicode_ci", "utf8mb4_bin"]),
            ("utf8mb3", ["utf8mb3_general_ci", "utf8mb3_unicode_ci", "utf8mb3_bin"]),
            ("gb18030", ["gb18030_chinese_ci", "gb18030_bin"]),
            ("gbk", ["gbk_chinese_ci", "gbk_bin"]),
            ("latin1", ["latin1_swedish_ci", "latin1_bin"]),
            ("ascii", ["ascii_general_ci", "ascii_bin"])
        ]
    }
}

// MARK: - Modal Sheet Models

enum DatabaseCatalogModal: Identifiable {
    case create
    case edit(String)
    case drop(String)

    var id: String {
        switch self {
        case .create: "create-db"
        case let .edit(name): "edit-db-\(name)"
        case let .drop(name): "drop-db-\(name)"
        }
    }
}

enum DatabaseTableModal: Identifiable {
    case create(database: String)
    case addColumn(database: String, object: JDBCObject)
    case renameColumn(database: String, object: JDBCObject, columnName: String)
    case dropColumn(database: String, object: JDBCObject, columnName: String)
    case rename(database: String, object: JDBCObject)
    case editComment(database: String, object: JDBCObject)
    case duplicate(database: String, object: JDBCObject)
    case truncate(database: String, object: JDBCObject)
    case drop(database: String, object: JDBCObject)

    var id: String {
        switch self {
        case let .create(db): "create-tbl-\(db)"
        case let .addColumn(db, obj): "add-col-\(db)-\(obj.id)"
        case let .renameColumn(db, obj, col): "ren-col-\(db)-\(obj.id)-\(col)"
        case let .dropColumn(db, obj, col): "drop-col-\(db)-\(obj.id)-\(col)"
        case let .rename(db, obj): "ren-tbl-\(db)-\(obj.id)"
        case let .editComment(db, obj): "cmt-tbl-\(db)-\(obj.id)"
        case let .duplicate(db, obj): "dup-tbl-\(db)-\(obj.id)"
        case let .truncate(db, obj): "trunc-tbl-\(db)-\(obj.id)"
        case let .drop(db, obj): "drop-tbl-\(db)-\(obj.id)"
        }
    }
}

// MARK: - 1. Database (Catalog / Schema) CRUD Dialogs

struct DatabaseCatalogSheetView: View {
    let session: DatabaseSessionModel
    let modal: DatabaseCatalogModal

    var body: some View {
        switch modal {
        case .create:
            CreateCatalogDialog(session: session)
        case let .edit(name):
            EditCatalogDialog(session: session, databaseName: name)
        case let .drop(name):
            DropCatalogDialog(session: session, databaseName: name)
        }
    }
}

private struct CreateCatalogDialog: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: DatabaseSessionModel

    @State private var name = ""
    @State private var charset = "utf8mb4"
    @State private var collation = "utf8mb4_0900_ai_ci"
    @State private var pgEncoding = "UTF8"
    @State private var owner = ""
    @State private var sqlServerCollation = ""
    @State private var comment = ""
    @State private var busy = false
    @State private var errorMessage: String?

    private var engine: JDBCEngine { session.profile?.engine ?? .mysql }

    private var availableCollations: [String] {
        let base = DatabaseAdminSQL.mysqlCharsets().first { $0.charset == charset }?.collations ?? []
        if engine == .mariadb {
            return base.filter { !$0.contains("0900") }
        }
        return base
    }

    private var generatedSQL: String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DatabaseAdminSQL.validIdentifier(trimmed, maxBytes: 64) else { return nil }
        let qName = DatabaseAdminSQL.quoteIdent(trimmed, engine: engine)
        switch engine {
        case .mysql, .mariadb:
            var sql = "CREATE DATABASE \(qName) CHARACTER SET \(charset)"
            if !collation.isEmpty && availableCollations.contains(collation) {
                sql += " COLLATE \(collation)"
            }
            return sql
        case .postgres, .kingbase:
            var sql = "CREATE DATABASE \(qName) WITH ENCODING \(DatabaseAdminSQL.quoteLiteral(pgEncoding, engine: engine))"
            let trimmedOwner = owner.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedOwner.isEmpty {
                guard DatabaseAdminSQL.validIdentifier(trimmedOwner, maxBytes: 63) else { return nil }
                sql += " OWNER \(DatabaseAdminSQL.quoteIdent(trimmedOwner, engine: engine))"
            }
            return sql
        case .sqlServer:
            var sql = "CREATE DATABASE \(qName)"
            let col = sqlServerCollation.trimmingCharacters(in: .whitespacesAndNewlines)
            if !col.isEmpty {
                guard col.range(of: #"^[A-Za-z0-9_]+$"#, options: .regularExpression) != nil else { return nil }
                sql += " COLLATE \(col)"
            }
            return sql
        case .clickHouse:
            var sql = "CREATE DATABASE \(qName)"
            let cmt = comment.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cmt.isEmpty {
                sql += " COMMENT \(DatabaseAdminSQL.quoteLiteral(cmt, engine: engine))"
            }
            return sql
        case .dm:
            return "CREATE SCHEMA \(qName)"
        case .sqlite, .oracle:
            return nil
        }
    }

    var body: some View {
        let sql = generatedSQL
        VStack(alignment: .leading, spacing: 12) {
            Text(engine == .dm ? "新建模式 (Schema)" : "新建数据库").font(.system(size: 15, weight: .semibold))

            VStack(alignment: .leading, spacing: 4) {
                Text(engine == .dm ? "模式名称" : "数据库名称").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                WorkbenchField(
                    label: WorkbenchLocalization.string("数据库名称", locale: locale),
                    text: $name,
                    placeholder: WorkbenchLocalization.string("例如 app_production", locale: locale),
                    autofocus: true
                )
            }

            if engine == .mysql || engine == .mariadb {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("字符集").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                        WorkbenchDropdown(
                            WorkbenchLocalization.string("字符集", locale: locale),
                            selection: $charset,
                            choices: DatabaseAdminSQL.mysqlCharsets().map { ($0.charset, $0.charset) }
                        )
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("排序规则").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                        WorkbenchDropdown(
                            WorkbenchLocalization.string("排序规则", locale: locale),
                            selection: $collation,
                            choices: availableCollations.map { ($0, $0) }
                        )
                    }
                }
                .onAppear {
                    if !availableCollations.contains(collation), let first = availableCollations.first {
                        collation = first
                    }
                }
                .onChange(of: charset) { _, _ in
                    if let first = availableCollations.first { collation = first }
                }
            } else if engine == .postgres || engine == .kingbase {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("字符编码").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                        WorkbenchDropdown(
                            WorkbenchLocalization.string("字符编码", locale: locale),
                            selection: $pgEncoding,
                            choices: ["UTF8", "SQL_ASCII", "LATIN1", "EUC_CN", "GB18030"].map { ($0, $0) }
                        )
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("所有者（可选）").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                        WorkbenchField(
                            label: WorkbenchLocalization.string("所有者", locale: locale),
                            text: $owner,
                            placeholder: WorkbenchLocalization.string("留空使用当前登录用户", locale: locale)
                        )
                    }
                }
            } else if engine == .sqlServer {
                VStack(alignment: .leading, spacing: 4) {
                    Text("排序规则（可选）").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    WorkbenchField(
                        label: WorkbenchLocalization.string("排序规则", locale: locale),
                        text: $sqlServerCollation,
                        placeholder: WorkbenchLocalization.string("留空使用实例默认，例如 Chinese_PRC_CI_AS", locale: locale)
                    )
                }
            } else if engine == .clickHouse {
                VStack(alignment: .leading, spacing: 4) {
                    Text("数据库备注（可选）").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    WorkbenchField(
                        label: WorkbenchLocalization.string("数据库备注", locale: locale),
                        text: $comment,
                        placeholder: WorkbenchLocalization.string("留空无备注", locale: locale)
                    )
                }
            }

            if let sql {
                VStack(alignment: .leading, spacing: 4) {
                    Text("SQL 预览").font(.system(size: 11, weight: .medium)).foregroundStyle(PanelPalette.muted)
                    Text(verbatim: sql + ";")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PanelPalette.accent)
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                }
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.error)
                    .fixedSize(horizontal: false, vertical: true)
            }

            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                WorkbenchAction("创建并打开", primary: true, shortcut: .defaultAction) {
                    guard let sql else { return }
                    let createdName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        busy = true
                        errorMessage = nil
                        defer { busy = false }
                        do {
                            try await session.createCatalog(name: createdName, sql: sql)
                            dismiss()
                        } catch let error as JDBCError {
                            errorMessage = error.workbenchDescription()
                        } catch {
                            errorMessage = WorkbenchLocalization.string("创建数据库失败，请检查账号权限。", locale: locale)
                        }
                    }
                }.disabled(busy || sql == nil)
            }
        }
        .padding(16)
        .frame(width: 480)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
    }
}

private struct EditCatalogDialog: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: DatabaseSessionModel
    let databaseName: String

    @State private var charset = "utf8mb4"
    @State private var collation = "utf8mb4_0900_ai_ci"
    @State private var newName: String
    @State private var metadataSummary: String?
    @State private var busy = false
    @State private var errorMessage: String?

    init(session: DatabaseSessionModel, databaseName: String) {
        self.session = session
        self.databaseName = databaseName
        _newName = State(initialValue: databaseName)
    }

    private var engine: JDBCEngine { session.profile?.engine ?? .mysql }
    private var isMySQLFamily: Bool { engine == .mysql || engine == .mariadb }
    private var supportsRename: Bool { [.postgres, .kingbase, .sqlServer, .clickHouse].contains(engine) }

    private var availableCollations: [String] {
        let base = DatabaseAdminSQL.mysqlCharsets().first { $0.charset == charset }?.collations ?? [collation]
        let list = engine == .mariadb ? base.filter { !$0.contains("0900") } : base
        return list.contains(collation) ? list : ([collation] + list).filter { !$0.isEmpty }
    }

    private var generatedSQL: String? {
        if isMySQLFamily {
            guard !DatabaseAdminSQL.isProtectedCatalog(databaseName) else { return nil }
            let qDB = DatabaseAdminSQL.quoteIdent(databaseName, engine: engine)
            return "ALTER DATABASE \(qDB) CHARACTER SET \(charset) COLLATE \(collation)"
        }
        if supportsRename {
            let target = newName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !DatabaseAdminSQL.isProtectedCatalog(databaseName),
                  DatabaseAdminSQL.validIdentifier(target, maxBytes: 63),
                  target != databaseName else { return nil }
            let qOld = DatabaseAdminSQL.quoteIdent(databaseName, engine: engine)
            let qNew = DatabaseAdminSQL.quoteIdent(target, engine: engine)
            switch engine {
            case .postgres, .kingbase:
                return "ALTER DATABASE \(qOld) RENAME TO \(qNew)"
            case .sqlServer:
                return "ALTER DATABASE \(qOld) MODIFY NAME = \(qNew)"
            case .clickHouse:
                return "RENAME DATABASE \(qOld) TO \(qNew)"
            default:
                return nil
            }
        }
        return nil
    }

    var body: some View {
        let sql = generatedSQL
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("数据库属性与编辑").font(.system(size: 15, weight: .semibold))
                Text(verbatim: databaseName).font(.system(size: 12, design: .monospaced)).foregroundStyle(PanelPalette.accent)
            }

            if let metadataSummary {
                Text(verbatim: metadataSummary)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            }

            if DatabaseAdminSQL.isProtectedCatalog(databaseName) {
                Label("系统内置数据库受保护，仅支持查看属性，不支持直接修改。", systemImage: "lock.shield")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.warning)
            } else if isMySQLFamily {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("默认字符集").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                        WorkbenchDropdown(
                            WorkbenchLocalization.string("字符集", locale: locale),
                            selection: $charset,
                            choices: DatabaseAdminSQL.mysqlCharsets().map { ($0.charset, $0.charset) }
                        )
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("默认排序规则").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                        WorkbenchDropdown(
                            WorkbenchLocalization.string("排序规则", locale: locale),
                            selection: $collation,
                            choices: availableCollations.map { ($0, $0) }
                        )
                    }
                }
                .onChange(of: charset) { _, newCS in
                    let cols = DatabaseAdminSQL.mysqlCharsets().first { $0.charset == newCS }?.collations ?? []
                    let filtered = engine == .mariadb ? cols.filter { !$0.contains("0900") } : cols
                    if let first = filtered.first { collation = first }
                }
            } else if supportsRename {
                VStack(alignment: .leading, spacing: 4) {
                    Text("重命名数据库").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    WorkbenchField(
                        label: WorkbenchLocalization.string("新数据库名称", locale: locale),
                        text: $newName,
                        placeholder: WorkbenchLocalization.string("输入新的数据库名称", locale: locale),
                        autofocus: true
                    )
                }
            }

            if let sql {
                VStack(alignment: .leading, spacing: 4) {
                    Text("SQL 预览").font(.system(size: 11, weight: .medium)).foregroundStyle(PanelPalette.muted)
                    Text(verbatim: sql + ";")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PanelPalette.accent)
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                }
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            }

            WorkbenchFormActions {
                WorkbenchAction("关闭", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                if !DatabaseAdminSQL.isProtectedCatalog(databaseName) && (isMySQLFamily || supportsRename) {
                    WorkbenchAction("保存修改", primary: true, shortcut: .defaultAction) {
                        guard let sql else { return }
                        let renamedTo = supportsRename ? newName.trimmingCharacters(in: .whitespacesAndNewlines) : nil
                        Task {
                            busy = true
                            errorMessage = nil
                            defer { busy = false }
                            do {
                                try await session.alterCatalog(originalName: databaseName, renamedTo: renamedTo, sql: sql)
                                dismiss()
                            } catch let error as JDBCError {
                                errorMessage = error.workbenchDescription()
                            } catch {
                                errorMessage = WorkbenchLocalization.string("修改数据库失败，请检查权限或是否有其他活跃会话占用。", locale: locale)
                            }
                        }
                    }.disabled(busy || sql == nil)
                }
            }
        }
        .padding(16)
        .frame(width: 480)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .task {
            if let info = await session.inspectCatalogProperties(databaseName) {
                metadataSummary = info.summary
                if let cs = info.charset, !cs.isEmpty { charset = cs }
                if let col = info.collation, !col.isEmpty { collation = col }
            }
        }
    }
}

private struct DropCatalogDialog: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: DatabaseSessionModel
    let databaseName: String

    @State private var confirmationInput = ""
    @State private var busy = false
    @State private var errorMessage: String?

    private var engine: JDBCEngine { session.profile?.engine ?? .mysql }

    private var dropSQL: String {
        let q = DatabaseAdminSQL.quoteIdent(databaseName, engine: engine)
        if engine == .dm {
            return "DROP SCHEMA \(q) CASCADE"
        }
        return "DROP DATABASE \(q)"
    }

    var body: some View {
        let matched = confirmationInput.trimmingCharacters(in: .whitespacesAndNewlines) == databaseName
        VStack(alignment: .leading, spacing: 12) {
            Text(engine == .dm ? "删除模式「\(databaseName)」？" : "删除数据库「\(databaseName)」？")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(PanelPalette.error)

            Label("此操作不可撤销！该数据库下的所有数据表、视图及全部业务数据都会被永久清除。", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.warning)
                .fixedSize(horizontal: false, vertical: true)

            Text(verbatim: dropSQL + ";")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(PanelPalette.accent)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))

            VStack(alignment: .leading, spacing: 4) {
                Text("请输入数据库名称「\(databaseName)」以确认删除").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                WorkbenchField(
                    label: WorkbenchLocalization.string("确认数据库名称", locale: locale),
                    text: $confirmationInput,
                    placeholder: databaseName,
                    autofocus: true
                )
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            }

            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                Button {
                    Task {
                        busy = true
                        errorMessage = nil
                        defer { busy = false }
                        do {
                            try await session.dropCatalog(name: databaseName, sql: dropSQL)
                            dismiss()
                        } catch let error as JDBCError {
                            errorMessage = error.workbenchDescription()
                        } catch {
                            errorMessage = WorkbenchLocalization.string("删除数据库失败，请检查权限或断开其他客户端占用的连接。", locale: locale)
                        }
                    }
                } label: {
                    Text("确认永久删除").fontWeight(.semibold).padding(.horizontal, 10).frame(height: 26)
                }
                .buttonStyle(WorkbenchButton(ink: PanelPalette.error, fill: PanelPalette.hover))
                .disabled(busy || !matched || DatabaseAdminSQL.isProtectedCatalog(databaseName))
            }
        }
        .padding(16)
        .frame(width: 480)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
    }
}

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

            Toggle("", isOn: Binding(
                get: { column.wrappedValue.isPrimaryKey },
                set: { isPK in
                    column.wrappedValue.isPrimaryKey = isPK
                    if isPK { column.wrappedValue.isNullable = false }
                }
            ))
            .labelsHidden().toggleStyle(.checkbox).frame(width: 34)

            Toggle("", isOn: column.isAutoIncrement)
                .labelsHidden().toggleStyle(.checkbox).frame(width: 34)
                .disabled(engine == .clickHouse)

            Toggle("", isOn: column.isNullable)
                .labelsHidden().toggleStyle(.checkbox).frame(width: 34)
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
                Toggle("允许 NULL", isOn: $nullable).toggleStyle(.checkbox).font(.system(size: 12))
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
                Toggle("同时复制全部表数据（取消勾选则仅复制表结构）", isOn: $copyWithData)
                    .toggleStyle(.checkbox).font(.system(size: 12))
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

// MARK: - DatabaseSessionModel Execution Extensions for Catalog & Table CRUD

struct DatabaseCatalogProperties {
    let charset: String?
    let collation: String?
    let summary: String
}

extension DatabaseSessionModel {
    func inspectCatalogProperties(_ databaseName: String) async -> DatabaseCatalogProperties? {
        guard let engine = profile?.engine else { return nil }
        guard let worker = try? await openDedicatedWorker(for: nil) else { return nil }
        defer { Task { await worker.close() } }
        let lit = DatabaseAdminSQL.quoteLiteral(databaseName, engine: engine)
        switch engine {
        case .mysql, .mariadb:
            guard let res = try? await worker.executeQuery(
                "SELECT DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = \(lit)"
            ), let first = res.rows.first, first.count >= 2 else { return nil }
            let cs = first[0].value
            let col = first[1].value
            let countRes = try? await worker.executeQuery(
                "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = \(lit)"
            )
            let tblCount = countRes?.rows.first?.first?.value ?? "-"
            return DatabaseCatalogProperties(
                charset: cs,
                collation: col,
                summary: "Charset: \(cs)   Collation: \(col)   Objects: \(tblCount)"
            )
        case .postgres, .kingbase:
            guard let res = try? await worker.executeQuery(
                "SELECT pg_catalog.pg_encoding_to_char(encoding), datcollate, pg_catalog.pg_size_pretty(pg_catalog.pg_database_size(datname)) FROM pg_catalog.pg_database WHERE datname = \(lit)"
            ), let first = res.rows.first, first.count >= 3 else { return nil }
            return DatabaseCatalogProperties(
                charset: first[0].value,
                collation: first[1].value,
                summary: "Encoding: \(first[0].value)   Collate: \(first[1].value)   Size: \(first[2].value)"
            )
        default:
            return nil
        }
    }

    func createCatalog(name: String, sql: String) async throws {
        let executor = try await openDedicatedWorker(for: nil)
        do {
            _ = try await executor.executeQuery(sql)
            await executor.close()
        } catch {
            await executor.close()
            throw error
        }
        await refreshCatalogListAndSelect(name)
        notice = WorkbenchLocalization.string("已创建数据库「\(name)」。")
    }

    func alterCatalog(originalName: String, renamedTo: String?, sql: String) async throws {
        if let renamedTo, renamedTo != originalName, branches[originalName] != nil {
            closeDatabase(originalName)
        }
        let executor = try await openDedicatedWorker(for: nil)
        do {
            _ = try await executor.executeQuery(sql)
            await executor.close()
        } catch {
            await executor.close()
            throw error
        }
        await refreshCatalogListAndSelect(renamedTo ?? originalName)
        notice = WorkbenchLocalization.string("已更新数据库配置。")
    }

    func dropCatalog(name: String, sql: String) async throws {
        guard !DatabaseAdminSQL.isProtectedCatalog(name) else {
            throw JDBCError(localizing: "系统数据库受保护，不能删除。")
        }
        if branches[name] != nil {
            closeDatabase(name)
        }
        let executor = try await openDedicatedWorker(for: nil)
        do {
            _ = try await executor.executeQuery(sql)
            await executor.close()
        } catch {
            await executor.close()
            throw error
        }
        await refreshCatalogListAndSelect(nil)
        notice = WorkbenchLocalization.string("已删除数据库「\(name)」。")
    }

    private func refreshCatalogListAndSelect(_ selectName: String?) async {
        if let serverWorker = try? await openDedicatedWorker(for: nil) {
            if var page = try? await serverWorker.databases() {
                var names = page.items
                while (names.count < databases.count || (selectName != nil && !names.contains(selectName!))),
                      let cursor = page.next,
                      let nextPage = try? await serverWorker.databases(after: cursor) {
                    page = nextPage
                    names += nextPage.items
                }
                applyRefreshedCatalogs(names: names, next: page.next, limited: page.limited)
            }
            await serverWorker.close()
        }
        if let selectName, databases.contains(selectName) {
            chooseDatabase(selectName)
        }
    }

    func executeTableDDL(in database: String, statements: [String], openTableNamed: String? = nil, refreshObjectNamed: String? = nil) async throws {
        let executor = try await openDedicatedWorker(for: database)
        do {
            for sql in statements {
                _ = try await executor.executeQuery(sql)
            }
            await executor.close()
        } catch {
            await executor.close()
            throw error
        }
        try await reloadDatabaseBranchSynchronously(in: database)
        if let openTableNamed, let created = branches[database]?.items.first(where: { $0.name.caseInsensitiveCompare(openTableNamed) == .orderedSame }) {
            openTable(created, in: database)
            notice = WorkbenchLocalization.string("已创建并打开数据表「\(created.name)」。")
        } else if let refreshObjectNamed {
            if let item = branches[database]?.items.first(where: { $0.name == refreshObjectNamed }) {
                inspect(item, in: database)
            }
            if let active = activeDocument, active.database == database, case .table = active.content {
                refreshTable(active.id)
            }
            notice = WorkbenchLocalization.string("表操作已完成。")
        }
    }

    func renameRelation(in database: String, object: JDBCObject, newName: String, statements: [String]) async throws {
        // Close open tab for old identity before renaming
        closeDocumentsForRelation(object.identity, in: database)
        try await executeTableDDL(in: database, statements: statements, openTableNamed: newName)
        notice = WorkbenchLocalization.string("已重命名为「\(newName)」。")
    }

    func dropRelation(in database: String, object: JDBCObject, statements: [String]) async throws {
        closeDocumentsForRelation(object.identity, in: database)
        let executor = try await openDedicatedWorker(for: database)
        do {
            for sql in statements {
                _ = try await executor.executeQuery(sql)
            }
            await executor.close()
        } catch {
            await executor.close()
            throw error
        }
        try await reloadDatabaseBranchSynchronously(in: database)
        notice = WorkbenchLocalization.string("已删除「\(object.name)」。")
    }
}
