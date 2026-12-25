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
