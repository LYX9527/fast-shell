import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchUI

@MainActor
struct DatabaseStructureColumnEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @ObservedObject var session: DatabaseSessionModel
    let documentID: UUID
    let database: String
    let structure: JDBCTableStructure
    let original: JDBCTableColumnStructure

    @State private var name: String
    @State private var dataType: String
    @State private var nullable: Bool
    @State private var defaultValue: String
    @State private var comment: String
    @State private var working = false
    @State private var errorMessage: String?

    init(session: DatabaseSessionModel, documentID: UUID, database: String,
         structure: JDBCTableStructure, original: JDBCTableColumnStructure) {
        self.session = session
        self.documentID = documentID
        self.database = database
        self.structure = structure
        self.original = original
        _name = State(initialValue: original.name)
        _dataType = State(initialValue: original.dataType)
        _nullable = State(initialValue: original.nullable)
        _defaultValue = State(initialValue: original.defaultValue ?? "")
        _comment = State(initialValue: original.comment)
    }

    private var engine: JDBCEngine { session.profile?.engine ?? .mysql }

    private var generatedStatements: [String] {
        Self.buildAlterColumnStatements(
            engine: engine,
            database: database,
            schema: structure.schema,
            table: structure.table,
            original: original,
            newName: name.trimmingCharacters(in: .whitespaces),
            newType: dataType.trimmingCharacters(in: .whitespaces),
            newNullable: nullable,
            newDefault: defaultValue.trimmingCharacters(in: .whitespaces),
            newComment: comment.trimmingCharacters(in: .whitespaces)
        )
    }

    var body: some View {
        let stmts = generatedStatements
        VStack(alignment: .leading, spacing: 10) {
            Text("编辑表字段 · \(original.name)")
                .font(.system(size: 15, weight: .semibold))

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("字段名称")
                    WorkbenchField(label: WorkbenchLocalization.string("字段名称", locale: locale), text: $name, autofocus: true)
                }
                GridRow {
                    Text("数据类型")
                    HStack(spacing: 6) {
                        WorkbenchField(label: WorkbenchLocalization.string("数据类型", locale: locale), text: $dataType)
                        WorkbenchMenuButton(label: WorkbenchLocalization.string("常用类型", locale: locale), items: {
                            DatabaseAdminSQL.commonTypes(for: engine).map { t in
                                WorkbenchPopupItem(t, icon: "number") { dataType = t }
                            }
                        }) {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 26, height: 26)
                                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
                        }
                        .buttonStyle(.plain)
                    }
                    .disabled(engine == .sqlite)
                }
                if engine != .sqlite {
                    GridRow {
                        Text("允许为空")
                        WorkbenchCheckbox("允许 NULL", isOn: $nullable, compact: true)
                            .disabled(original.isPrimaryKey)
                    }
                    GridRow {
                        Text("默认值表达式")
                        WorkbenchField(
                            label: WorkbenchLocalization.string("默认值表达式", locale: locale),
                            text: $defaultValue,
                            placeholder: WorkbenchLocalization.string("留空表示无默认值（字符串请加单引号）", locale: locale)
                        )
                    }
                    if engine != .sqlServer {
                        GridRow {
                            Text("字段注释")
                            WorkbenchField(
                                label: WorkbenchLocalization.string("字段注释", locale: locale),
                                text: $comment,
                                placeholder: WorkbenchLocalization.string("选填注释", locale: locale)
                            )
                        }
                    }
                }
            }
            .font(.system(size: 12))
            .disabled(working)

            Text("将执行的 DDL 预览").font(.system(size: 11, weight: .semibold)).foregroundStyle(PanelPalette.muted)
            ScrollView {
                Text(verbatim: stmts.isEmpty ? WorkbenchLocalization.string("-- 未检测到字段属性变更", locale: locale) : stmts.map { $0 + ";" }.joined(separator: "\n"))
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(height: 86)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track) }

            if let errorMessage {
                Text(verbatim: errorMessage).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            }

            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(working)
                WorkbenchAction(working ? "正在执行…" : "应用 ALTER TABLE", primary: true, shortcut: .defaultAction) {
                    applyChanges(stmts)
                }
                .disabled(working || stmts.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 500)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
    }

    private func applyChanges(_ stmts: [String]) {
        guard !stmts.isEmpty, session.checkWritableOrFail() else { return }
        let combined = stmts.joined(separator: ";\n")
        guard session.confirmProdMutationIfNeeded(actionDescription: "ALTER TABLE \(structure.table) COLUMN \(original.name)", sql: combined) else {
            return
        }
        working = true
        errorMessage = nil
        Task {
            defer { working = false }
            do {
                let worker = try await session.openDedicatedWorker(for: database)
                defer { Task { await worker.close() } }
                for sql in stmts {
                    _ = try await worker.executeQuery(sql)
                }
                session.reloadStructureDocument(documentID)
                dismiss()
            } catch {
                errorMessage = (error as? JDBCError)?.workbenchDescription(locale: locale) ?? error.localizedDescription
            }
        }
    }

    static func buildDropColumnStatement(engine: JDBCEngine, database: String, schema: String, table: String, column: String) -> String {
        let rel = DatabaseAdminSQL.qualifiedRelation(database: database, schema: schema, name: table, engine: engine)
        let col = DatabaseAdminSQL.quoteIdent(column, engine: engine)
        return "ALTER TABLE \(rel) DROP COLUMN \(col)"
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
        let origDef = (original.defaultValue ?? "").trimmingCharacters(in: .whitespaces)
        let renamed = newName != original.name
        let typeChanged = newType != original.dataType
        let nullChanged = newNullable != original.nullable
        let defChanged = newDefault != origDef
        let cmtChanged = newComment != original.comment

        if engine == .sqlite {
            return renamed ? ["ALTER TABLE \(rel) RENAME COLUMN \(oldCol) TO \(nextCol)"] : []
        }

        switch engine {
        case .mysql, .mariadb:
            guard renamed || typeChanged || nullChanged || defChanged || cmtChanged else { return [] }
            var spec = "\(newType) \(newNullable ? "NULL" : "NOT NULL")"
            if original.isAutoIncrement { spec += " AUTO_INCREMENT" }
            if !newDefault.isEmpty { spec += " DEFAULT \(newDefault)" }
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
}
