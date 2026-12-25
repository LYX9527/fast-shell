import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchCore
import WorkbenchUI

// MARK: - Create User / Change Password / Grant Privileges / Drop User Dialogs

struct CreateDatabaseUserDialog: View {
    enum GrantPreset: String, CaseIterable {
        case none
        case readOnly
        case readWrite
        case fullAdmin
    }

    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: DatabaseSessionModel
    let onComplete: (String) async -> Void

    @State private var username = ""
    @State private var host = "%"
    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var grantPreset: GrantPreset = .readWrite
    @State private var targetCatalog = "*"
    @State private var withGrantOption = false
    @State private var pgSuperuser = false
    @State private var pgCreateDB = false
    @State private var pgCreateRole = false
    @State private var busy = false
    @State private var errorMessage: String?

    private var engine: JDBCEngine { session.profile?.engine ?? .mysql }

    private func buildStatements(masked: Bool) -> [String]? {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DatabaseAdminSQL.validIdentifier(user, maxBytes: 64) else { return nil }
        if (engine == .mysql || engine == .mariadb) && (h.isEmpty || h.contains("\0") || h.utf8.count > 255) {
            return nil
        }
        if !password.isEmpty && password != confirmPassword { return nil }
        let secret = masked ? "********" : password
        let secretLit = DatabaseAdminSQL.quoteLiteral(secret, engine: engine)
        var sqls: [String] = []

        switch engine {
        case .mysql, .mariadb:
            let principal = DatabaseUserSQL.mysqlPrincipal(user: user, host: h, engine: engine)
            if password.isEmpty {
                sqls.append("CREATE USER \(principal)")
            } else {
                sqls.append("CREATE USER \(principal) IDENTIFIED BY \(secretLit)")
            }
            if grantPreset != .none {
                let privs: String = switch grantPreset {
                case .none: ""
                case .readOnly: "SELECT, SHOW VIEW"
                case .readWrite: "SELECT, INSERT, UPDATE, DELETE, CREATE VIEW, SHOW VIEW, EXECUTE"
                case .fullAdmin: "ALL PRIVILEGES"
                }
                let scope = targetCatalog == "*"
                    ? "*.*"
                    : "\(DatabaseAdminSQL.quoteIdent(targetCatalog, engine: engine)).*"
                var grant = "GRANT \(privs) ON \(scope) TO \(principal)"
                if withGrantOption { grant += " WITH GRANT OPTION" }
                sqls.append(grant)
            }

        case .postgres, .kingbase:
            let role = DatabaseAdminSQL.quoteIdent(user, engine: engine)
            var attrs = ["LOGIN"]
            if pgSuperuser { attrs.append("SUPERUSER") }
            if pgCreateDB { attrs.append("CREATEDB") }
            if pgCreateRole { attrs.append("CREATEROLE") }
            if !password.isEmpty {
                attrs.append("PASSWORD \(secretLit)")
            }
            sqls.append("CREATE ROLE \(role) WITH " + attrs.joined(separator: " "))
            if grantPreset != .none && targetCatalog != "*" {
                let qDB = DatabaseAdminSQL.quoteIdent(targetCatalog, engine: engine)
                switch grantPreset {
                case .readOnly, .readWrite:
                    sqls.append("GRANT CONNECT ON DATABASE \(qDB) TO \(role)")
                case .fullAdmin:
                    sqls.append("GRANT ALL PRIVILEGES ON DATABASE \(qDB) TO \(role)")
                case .none:
                    break
                }
            }

        case .sqlServer:
            guard !password.isEmpty else { return nil }
            let login = DatabaseAdminSQL.quoteIdent(user, engine: engine)
            sqls.append("CREATE LOGIN \(login) WITH PASSWORD = \(secretLit)")

        case .oracle, .dm:
            guard !password.isEmpty else { return nil }
            let u = DatabaseAdminSQL.quoteIdent(user, engine: engine)
            sqls.append("CREATE USER \(u) IDENTIFIED BY \(secretLit)")
            if grantPreset != .none {
                sqls.append(grantPreset == .fullAdmin ? "GRANT DBA TO \(u)" : "GRANT CONNECT, RESOURCE TO \(u)")
            }

        case .clickHouse:
            let u = DatabaseAdminSQL.quoteIdent(user, engine: engine)
            if password.isEmpty {
                sqls.append("CREATE USER \(u) IDENTIFIED WITH no_password")
            } else {
                sqls.append("CREATE USER \(u) IDENTIFIED WITH sha256_password BY \(secretLit)")
            }
            if grantPreset != .none {
                let scope = targetCatalog == "*" ? "*.*" : "\(DatabaseAdminSQL.quoteIdent(targetCatalog, engine: engine)).*"
                let priv = grantPreset == .readOnly ? "SELECT" : "ALL"
                sqls.append("GRANT \(priv) ON \(scope) TO \(u)")
            }

        case .sqlite:
            return nil
        }

        return sqls
    }

    var body: some View {
        let preview = buildStatements(masked: true)
        let catalogChoices: [(String, String)] = [("*", WorkbenchLocalization.string("全部数据库 (*.*)", locale: locale))]
            + session.databases.map { ($0, $0) }
        VStack(alignment: .leading, spacing: 11) {
            Text("新建数据库用户").font(.system(size: 15, weight: .semibold))

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("用户名").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    WorkbenchField(
                        label: WorkbenchLocalization.string("用户名", locale: locale),
                        text: $username,
                        placeholder: "app_reader",
                        autofocus: true
                    )
                }
                if engine == .mysql || engine == .mariadb {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("允许连接主机").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                        HStack(spacing: 3) {
                            WorkbenchField(label: WorkbenchLocalization.string("允许主机", locale: locale), text: $host, placeholder: "%")
                            WorkbenchMenuButton(label: WorkbenchLocalization.string("常用主机", locale: locale), items: {
                                ["%", "localhost", "127.0.0.1", "192.168.%"].map { preset in
                                    WorkbenchPopupItem(preset) { host = preset }
                                }
                            }) {
                                Image(systemName: "chevron.down").font(.system(size: 9)).frame(width: 22, height: 22)
                            }.buttonStyle(WorkbenchButton(ink: PanelPalette.muted))
                        }.frame(width: 160)
                    }
                }
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("登录密码").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    WorkbenchField(
                        label: WorkbenchLocalization.string("登录密码", locale: locale),
                        text: $password,
                        placeholder: WorkbenchLocalization.string("输入密码", locale: locale),
                        secure: true
                    )
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("确认密码").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    WorkbenchField(
                        label: WorkbenchLocalization.string("确认密码", locale: locale),
                        text: $confirmPassword,
                        placeholder: WorkbenchLocalization.string("再次输入密码", locale: locale),
                        secure: true
                    )
                }
            }
            if !password.isEmpty && !confirmPassword.isEmpty && password != confirmPassword {
                Text("两次输入的密码不一致。").font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            }

            if engine == .postgres || engine == .kingbase {
                HStack(spacing: 14) {
                    WorkbenchCheckbox("允许建库 (CREATEDB)", isOn: $pgCreateDB)
                    WorkbenchCheckbox("允许管理角色 (CREATEROLE)", isOn: $pgCreateRole)
                    WorkbenchCheckbox("超级用户 (SUPERUSER)", isOn: $pgSuperuser)
                }
            }

            if engine != .sqlServer {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("初始权限模板").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                        WorkbenchDropdown(
                            WorkbenchLocalization.string("初始权限模板", locale: locale),
                            selection: $grantPreset,
                            choices: [
                                (.none, WorkbenchLocalization.string("仅创建账号（暂不授权）", locale: locale)),
                                (.readOnly, WorkbenchLocalization.string("只读查询权限", locale: locale)),
                                (.readWrite, WorkbenchLocalization.string("业务读写权限", locale: locale)),
                                (.fullAdmin, WorkbenchLocalization.string("全部管理权限", locale: locale))
                            ]
                        )
                    }
                    if (engine == .mysql || engine == .mariadb || engine == .postgres || engine == .kingbase || engine == .clickHouse) && grantPreset != .none {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("授权作用范围").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                            WorkbenchDropdown(
                                WorkbenchLocalization.string("授权作用范围", locale: locale),
                                selection: $targetCatalog,
                                choices: catalogChoices
                            )
                        }
                    }
                }
                if (engine == .mysql || engine == .mariadb) && grantPreset != .none {
                    WorkbenchCheckbox("允许该用户将权限转授他人 (WITH GRANT OPTION)", isOn: $withGrantOption)
                }
            }

            if let preview {
                VStack(alignment: .leading, spacing: 4) {
                    Text("SQL 预览（密码已脱敏显示）").font(.system(size: 11, weight: .medium)).foregroundStyle(PanelPalette.muted)
                    ScrollView {
                        Text(verbatim: preview.map { $0 + ";" }.joined(separator: "\n"))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(PanelPalette.accent)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(minHeight: 54, maxHeight: 110)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                }
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            }

            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                WorkbenchAction("创建用户", primary: true, shortcut: .defaultAction) {
                    guard let realSQLs = buildStatements(masked: false) else { return }
                    let u = username.trimmingCharacters(in: .whitespacesAndNewlines)
                    let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
                    let createdID = (engine == .mysql || engine == .mariadb) ? "\(u)@\(h)" : u
                    Task {
                        busy = true
                        errorMessage = nil
                        defer { busy = false }
                        do {
                            try await session.executeAdminStatements(realSQLs)
                            await onComplete(createdID)
                            dismiss()
                        } catch let error as JDBCError {
                            errorMessage = error.workbenchDescription()
                        } catch {
                            errorMessage = WorkbenchLocalization.string("创建用户失败，请检查密码复杂度策略或管理员权限。", locale: locale)
                        }
                    }
                }
                .disabled(busy || preview == nil)
            }
        }
        .padding(16)
        .frame(width: 540)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .onAppear {
            if let active = session.activeDatabase, !active.isEmpty {
                targetCatalog = active
            }
        }
    }
}

struct ChangeUserPasswordDialog: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: DatabaseSessionModel
    let user: DatabaseUserRecord
    let onComplete: () async -> Void

    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var busy = false
    @State private var errorMessage: String?

    private var engine: JDBCEngine { session.profile?.engine ?? .mysql }

    private func buildSQL(masked: Bool) -> String? {
        guard !password.isEmpty, password == confirmPassword else { return nil }
        let lit = DatabaseAdminSQL.quoteLiteral(masked ? "********" : password, engine: engine)
        let principal = DatabaseUserSQL.principal(user: user.username, host: user.host, engine: engine)
        switch engine {
        case .mysql, .mariadb, .oracle, .dm:
            return "ALTER USER \(principal) IDENTIFIED BY \(lit)"
        case .postgres, .kingbase:
            return "ALTER ROLE \(principal) WITH PASSWORD \(lit)"
        case .sqlServer:
            return "ALTER LOGIN \(principal) WITH PASSWORD = \(lit)"
        case .clickHouse:
            return "ALTER USER \(principal) IDENTIFIED WITH sha256_password BY \(lit)"
        case .sqlite:
            return nil
        }
    }

    var body: some View {
        let preview = buildSQL(masked: true)
        VStack(alignment: .leading, spacing: 12) {
            Text("修改用户密码").font(.system(size: 15, weight: .semibold))
            Text(verbatim: user.displayIdentity).font(.system(size: 12, design: .monospaced)).foregroundStyle(PanelPalette.accent)

            VStack(alignment: .leading, spacing: 4) {
                Text("新密码").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                WorkbenchField(label: WorkbenchLocalization.string("新密码", locale: locale), text: $password, placeholder: WorkbenchLocalization.string("输入新密码", locale: locale), secure: true, autofocus: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("确认新密码").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                WorkbenchField(label: WorkbenchLocalization.string("确认新密码", locale: locale), text: $confirmPassword, placeholder: WorkbenchLocalization.string("再次输入新密码", locale: locale), secure: true)
            }
            if !password.isEmpty && !confirmPassword.isEmpty && password != confirmPassword {
                Text("两次输入的密码不一致。").font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            }

            if let preview {
                Text(verbatim: preview + ";")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(PanelPalette.accent)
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
                WorkbenchAction("保存新密码", primary: true, shortcut: .defaultAction) {
                    guard let realSQL = buildSQL(masked: false) else { return }
                    Task {
                        busy = true
                        errorMessage = nil
                        defer { busy = false }
                        do {
                            try await session.executeAdminStatements([realSQL])
                            await onComplete()
                            dismiss()
                        } catch let error as JDBCError {
                            errorMessage = error.workbenchDescription()
                        } catch {
                            errorMessage = WorkbenchLocalization.string("修改密码失败，请检查密码策略或管理员权限。", locale: locale)
                        }
                    }
                }.disabled(busy || preview == nil)
            }
        }
        .padding(16)
        .frame(width: 440)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
    }
}

struct GrantUserPrivilegesDialog: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: DatabaseSessionModel
    let user: DatabaseUserRecord
    let onComplete: () async -> Void

    @State private var isRevoke = false
    @State private var targetCatalog = "*"
    @State private var allPrivileges = false
    @State private var selectedPrivileges: Set<String> = ["SELECT", "INSERT", "UPDATE", "DELETE"]
    @State private var busy = false
    @State private var errorMessage: String?

    private var engine: JDBCEngine { session.profile?.engine ?? .mysql }

    private var availablePrivileges: [String] {
        switch engine {
        case .mysql, .mariadb:
            DatabaseUserSQL.mysqlPrivilegeItems
        case .postgres, .kingbase:
            ["CONNECT", "TEMPORARY", "CREATE"]
        case .clickHouse:
            ["SELECT", "INSERT", "ALTER", "CREATE", "DROP"]
        default:
            ["CONNECT", "RESOURCE", "DBA"]
        }
    }

    private var generatedSQL: String? {
        let principal = DatabaseUserSQL.principal(user: user.username, host: user.host, engine: engine)
        let privList = allPrivileges
            ? "ALL PRIVILEGES"
            : availablePrivileges.filter { selectedPrivileges.contains($0) }.joined(separator: ", ")
        guard !privList.isEmpty else { return nil }

        switch engine {
        case .mysql, .mariadb, .clickHouse:
            let scope = targetCatalog == "*"
                ? "*.*"
                : "\(DatabaseAdminSQL.quoteIdent(targetCatalog, engine: engine)).*"
            return isRevoke
                ? "REVOKE \(privList) ON \(scope) FROM \(principal)"
                : "GRANT \(privList) ON \(scope) TO \(principal)"

        case .postgres, .kingbase:
            guard targetCatalog != "*" else { return nil }
            let qDB = DatabaseAdminSQL.quoteIdent(targetCatalog, engine: engine)
            return isRevoke
                ? "REVOKE \(privList) ON DATABASE \(qDB) FROM \(principal)"
                : "GRANT \(privList) ON DATABASE \(qDB) TO \(principal)"

        case .oracle, .dm:
            let roles = allPrivileges ? "DBA" : privList
            return isRevoke
                ? "REVOKE \(roles) FROM \(principal)"
                : "GRANT \(roles) TO \(principal)"

        case .sqlServer, .sqlite:
            return nil
        }
    }

    var body: some View {
        let sql = generatedSQL
        let catalogChoices: [(String, String)] = (engine == .postgres || engine == .kingbase)
            ? session.databases.map { ($0, $0) }
            : ([("*", WorkbenchLocalization.string("全部数据库 (*.*)", locale: locale))] + session.databases.map { ($0, $0) })

        VStack(alignment: .leading, spacing: 11) {
            Text("用户权限变更").font(.system(size: 15, weight: .semibold))
            Text(verbatim: user.displayIdentity).font(.system(size: 12, design: .monospaced)).foregroundStyle(PanelPalette.accent)

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("操作类型").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    WorkbenchDropdown(
                        WorkbenchLocalization.string("操作类型", locale: locale),
                        selection: $isRevoke,
                        choices: [
                            (false, WorkbenchLocalization.string("授予权限 (GRANT)", locale: locale)),
                            (true, WorkbenchLocalization.string("回收权限 (REVOKE)", locale: locale))
                        ]
                    )
                }
                if !catalogChoices.isEmpty && engine != .oracle && engine != .dm {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("目标数据库").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                        WorkbenchDropdown(
                            WorkbenchLocalization.string("目标数据库", locale: locale),
                            selection: $targetCatalog,
                            choices: catalogChoices
                        )
                    }
                }
            }

            WorkbenchCheckbox("全部权限 (ALL PRIVILEGES)", isOn: $allPrivileges)

            if !allPrivileges {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), alignment: .leading)], spacing: 6) {
                    ForEach(availablePrivileges, id: \.self) { item in
                        WorkbenchCheckbox(verbatim: item, isOn: Binding(
                            get: { selectedPrivileges.contains(item) },
                            set: { on in
                                if on { selectedPrivileges.insert(item) }
                                else { selectedPrivileges.remove(item) }
                            }
                        ), compact: true)
                    }
                }
                .padding(8)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            }

            if let sql {
                Text(verbatim: sql + ";")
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
                WorkbenchAction(isRevoke ? "执行回收" : "执行授权", primary: true, shortcut: .defaultAction) {
                    guard let sql else { return }
                    Task {
                        busy = true
                        errorMessage = nil
                        defer { busy = false }
                        do {
                            try await session.executeAdminStatements([sql])
                            await onComplete()
                            dismiss()
                        } catch let error as JDBCError {
                            errorMessage = error.workbenchDescription()
                        } catch {
                            errorMessage = WorkbenchLocalization.string("权限变更未成功执行，请检查当前账号是否具备 GRANT OPTION。", locale: locale)
                        }
                    }
                }.disabled(busy || sql == nil)
            }
        }
        .padding(16)
        .frame(width: 520)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .onAppear {
            if let active = session.activeDatabase, !active.isEmpty {
                targetCatalog = active
            } else if (engine == .postgres || engine == .kingbase), let first = session.databases.first {
                targetCatalog = first
            }
            selectedPrivileges = Set(availablePrivileges.prefix(4))
        }
    }
}

struct DropDatabaseUserDialog: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: DatabaseSessionModel
    let user: DatabaseUserRecord
    let onComplete: () async -> Void

    @State private var busy = false
    @State private var errorMessage: String?

    private var engine: JDBCEngine { session.profile?.engine ?? .mysql }

    private var dropSQL: String {
        let principal = DatabaseUserSQL.principal(user: user.username, host: user.host, engine: engine)
        switch engine {
        case .postgres, .kingbase:
            return "DROP ROLE \(principal)"
        case .sqlServer:
            return "DROP LOGIN \(principal)"
        case .oracle, .dm:
            return "DROP USER \(principal) CASCADE"
        default:
            return "DROP USER \(principal)"
        }
    }

    var body: some View {
        let isCurrentUser = session.profile?.user.caseInsensitiveCompare(user.username) == .orderedSame
        VStack(alignment: .leading, spacing: 12) {
            Text("删除数据库用户「\(user.displayIdentity)」？")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(PanelPalette.error)

            Label(
                isCurrentUser
                    ? "该账号与当前连接使用的用户名相同，删除后当前会话可能会立即失效。"
                    : "删除该用户后，使用此凭据的服务将无法再连接数据库。",
                systemImage: "exclamationmark.triangle.fill"
            )
            .font(.system(size: 11)).foregroundStyle(PanelPalette.warning)
            .fixedSize(horizontal: false, vertical: true)

            Text(verbatim: dropSQL + ";")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(PanelPalette.accent)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))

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
                            try await session.executeAdminStatements([dropSQL])
                            await onComplete()
                            dismiss()
                        } catch let error as JDBCError {
                            errorMessage = error.workbenchDescription()
                        } catch {
                            errorMessage = WorkbenchLocalization.string("删除用户失败，若用户仍拥有数据库对象请先转移或清理归属对象。", locale: locale)
                        }
                    }
                } label: {
                    Text("确认删除用户").fontWeight(.semibold).padding(.horizontal, 10).frame(height: 26)
                }
                .buttonStyle(WorkbenchButton(ink: PanelPalette.error, fill: PanelPalette.hover))
                .disabled(busy)
            }
        }
        .padding(16)
        .frame(width: 460)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
    }
}
