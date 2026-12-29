import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchCore
import WorkbenchUI

struct DatabaseUserRecord: Identifiable, Hashable, Sendable {
    let username: String
    let host: String
    let locked: Bool
    let isSuper: Bool
    let detail: String

    var id: String { host.isEmpty ? username : "\(username)@\(host)" }
    var displayIdentity: String { host.isEmpty ? username : "\(username)@\(host)" }
}

enum DatabaseUserSQL {
    static func supportsUserManagement(_ engine: JDBCEngine) -> Bool {
        engine != .sqlite
    }

    static func mysqlPrincipal(user: String, host: String, engine: JDBCEngine) -> String {
        let h = host.isEmpty ? "%" : host
        return "\(DatabaseAdminSQL.quoteLiteral(user, engine: engine))@\(DatabaseAdminSQL.quoteLiteral(h, engine: engine))"
    }

    static func principal(user: String, host: String, engine: JDBCEngine) -> String {
        switch engine {
        case .mysql, .mariadb:
            return mysqlPrincipal(user: user, host: host, engine: engine)
        default:
            return DatabaseAdminSQL.quoteIdent(user, engine: engine)
        }
    }

    static let mysqlPrivilegeItems: [String] = [
        "SELECT", "INSERT", "UPDATE", "DELETE",
        "CREATE", "ALTER", "DROP", "INDEX",
        "REFERENCES", "CREATE VIEW", "SHOW VIEW", "EXECUTE"
    ]
}

// MARK: - Main User Management Document View

struct DatabaseUsersBrowser: View {
    private enum Modal: Identifiable {
        case create
        case password(DatabaseUserRecord)
        case grant(DatabaseUserRecord)
        case drop(DatabaseUserRecord)

        var id: String {
            switch self {
            case .create: "create-user"
            case let .password(u): "pwd-\(u.id)"
            case let .grant(u): "grant-\(u.id)"
            case let .drop(u): "drop-\(u.id)"
            }
        }
    }

    @Environment(\.locale) private var locale
    @ObservedObject var session: DatabaseSessionModel

    @State private var users: [DatabaseUserRecord] = []
    @State private var selectedID: String?
    @State private var filterText = ""
    @State private var grants: [String] = []
    @State private var loadingUsers = false
    @State private var loadingGrants = false
    @State private var limitedPrivilegeBanner: String?
    @State private var errorMessage: String?
    @State private var modal: Modal?

    private var engine: JDBCEngine { session.profile?.engine ?? .mysql }

    private var filteredUsers: [DatabaseUserRecord] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return users }
        return users.filter {
            $0.username.lowercased().contains(q) || $0.host.lowercased().contains(q) || $0.detail.lowercased().contains(q)
        }
    }

    private var selectedUser: DatabaseUserRecord? {
        guard let selectedID else { return filteredUsers.first }
        return users.first { $0.id == selectedID }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            DatabaseRule()
            if let limitedPrivilegeBanner {
                Label(limitedPrivilegeBanner, systemImage: "info.circle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(PanelPalette.surface)
                DatabaseRule()
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.error)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(PanelPalette.surface)
                DatabaseRule()
            }
            HSplitView {
                userListPane
                    .frame(minWidth: 260, idealWidth: 340, maxWidth: 480)
                userDetailPane
                    .frame(minWidth: 300, maxWidth: .infinity)
            }
        }
        .background(PanelPalette.listing)
        .task { await reloadUsers() }
        .onChange(of: selectedUser?.id) { _, _ in
            Task { await reloadGrants() }
        }
        .sheet(item: $modal) { active in
            switch active {
            case .create:
                CreateDatabaseUserDialog(session: session) { createdID in
                    await reloadUsers(selecting: createdID)
                }
            case let .password(record):
                ChangeUserPasswordDialog(session: session, user: record) {
                    await reloadUsers(selecting: record.id)
                }
            case let .grant(record):
                GrantUserPrivilegesDialog(session: session, user: record) {
                    await reloadGrants()
                }
            case let .drop(record):
                DropDatabaseUserDialog(session: session, user: record) {
                    await reloadUsers()
                }
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Image(systemName: "person.2").foregroundStyle(PanelPalette.accent)
            Text("数据库用户与权限管理").fontWeight(.semibold)
            Text("(\(users.count))").foregroundStyle(PanelPalette.muted)
            Spacer(minLength: 8)
            WorkbenchField(
                label: WorkbenchLocalization.string("搜索用户", locale: locale),
                text: $filterText,
                placeholder: WorkbenchLocalization.string("搜索用户名或主机…", locale: locale)
            )
            .frame(width: 210)
            WorkbenchAction("新建用户…", primary: true, compact: true) {
                modal = .create
            }
            .disabled(loadingUsers || session.operation != nil)
            DatabaseIconButton("arrow.clockwise", "刷新用户列表") {
                Task { await reloadUsers(selecting: selectedID) }
            }
            .disabled(loadingUsers)
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(PanelPalette.surface)
    }

    private var userListPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("账号 / 角色").frame(maxWidth: .infinity, alignment: .leading)
                if engine == .mysql || engine == .mariadb {
                    Text("允许主机").frame(width: 92, alignment: .leading)
                }
                Text("状态").frame(width: 62, alignment: .trailing)
            }
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(PanelPalette.muted)
            .padding(.horizontal, 10)
            .frame(height: 25)
            .background(PanelPalette.surface)

            DatabaseRule()

            if loadingUsers && users.isEmpty {
                Text("正在读取数据库用户…")
                    .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredUsers.isEmpty {
                Text("没有匹配的数据库用户。")
                    .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(filteredUsers.enumerated()), id: \.element.id) { idx, item in
                            userRow(item, index: idx)
                        }
                    }
                }
            }
        }
        .background(PanelPalette.listing)
    }

    private func userRow(_ item: DatabaseUserRecord, index: Int) -> some View {
        let active = selectedUser?.id == item.id
        return Button {
            selectedID = item.id
        } label: {
            HStack(spacing: 6) {
                Image(systemName: item.isSuper ? "crown" : (item.locked ? "lock" : "person"))
                    .font(.system(size: 11))
                    .foregroundStyle(item.locked ? PanelPalette.warning : (item.isSuper ? PanelPalette.copper : PanelPalette.accent))
                    .frame(width: 15)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.username)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                    if !item.detail.isEmpty {
                        Text(verbatim: item.detail)
                            .font(.system(size: 9))
                            .foregroundStyle(PanelPalette.muted)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if engine == .mysql || engine == .mariadb {
                    Text(verbatim: item.host)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted)
                        .lineLimit(1)
                        .frame(width: 92, alignment: .leading)
                }

                Text(item.locked ? "已锁定" : "正常")
                    .font(.system(size: 10))
                    .foregroundStyle(item.locked ? PanelPalette.warning : PanelPalette.good)
                    .frame(width: 62, alignment: .trailing)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchButton(
            ink: PanelPalette.ink,
            fill: active ? PanelPalette.selected : (index.isMultiple(of: 2) ? PanelPalette.listing : PanelPalette.surface)
        ))
        .workbenchContextMenu(item.displayIdentity) {
            [
                WorkbenchPopupItem(WorkbenchLocalization.string("修改密码…", locale: locale), icon: "key") { modal = .password(item) },
                WorkbenchPopupItem(WorkbenchLocalization.string("权限授权…", locale: locale), icon: "checkmark.shield") { modal = .grant(item) },
                WorkbenchPopupItem(
                    item.locked ? WorkbenchLocalization.string("解锁账号", locale: locale) : WorkbenchLocalization.string("锁定账号", locale: locale),
                    icon: item.locked ? "lock.open" : "lock",
                    enabled: supportsAccountLock
                ) {
                    Task { await toggleLock(for: item) }
                },
                WorkbenchPopupItem(WorkbenchLocalization.string("删除用户…", locale: locale), icon: "trash", destructive: true, separator: true) {
                    modal = .drop(item)
                }
            ]
        }
    }

    private var supportsAccountLock: Bool {
        switch engine {
        case .mysql, .mariadb, .postgres, .kingbase, .sqlServer, .oracle, .dm: true
        case .clickHouse, .sqlite: false
        }
    }

    @ViewBuilder private var userDetailPane: some View {
        if let user = selectedUser {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: user.displayIdentity)
                            .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        Text(user.locked ? "状态：已锁定（禁止登录）" : "状态：正常可用")
                            .font(.system(size: 11))
                            .foregroundStyle(user.locked ? PanelPalette.warning : PanelPalette.muted)
                    }
                    Spacer()
                    WorkbenchAction("修改密码…", compact: true) { modal = .password(user) }
                    WorkbenchAction("权限授权…", compact: true) { modal = .grant(user) }
                    if supportsAccountLock {
                        WorkbenchAction(user.locked ? "解锁账号" : "锁定账号", compact: true) {
                            Task { await toggleLock(for: user) }
                        }
                    }
                    Button {
                        modal = .drop(user)
                    } label: {
                        Text("删除用户…").font(.system(size: 11, weight: .medium)).padding(.horizontal, 8).frame(height: 24)
                    }
                    .buttonStyle(WorkbenchButton(ink: PanelPalette.error, fill: PanelPalette.hover))
                }
                .padding(12)
                .background(PanelPalette.surface)

                DatabaseRule()

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("已授予权限与角色语句").font(.system(size: 11, weight: .semibold)).foregroundStyle(PanelPalette.muted)
                        Spacer()
                        if loadingGrants {
                            Text("正在读取…").font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                        }
                    }
                    .padding(.horizontal, 12).padding(.top, 10)

                    if grants.isEmpty && !loadingGrants {
                        Text("暂无可显示的权限明细，或当前登录账号无权查看该用户的授权表。")
                            .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                        Spacer()
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(grants.enumerated()), id: \.offset) { _, line in
                                    Text(verbatim: line)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(PanelPalette.accent)
                                        .textSelection(.enabled)
                                        .padding(8)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 5))
                                }
                            }
                            .padding(.horizontal, 12).padding(.bottom, 12)
                        }
                    }
                }
            }
            .background(PanelPalette.listing)
        } else {
            Text("在左侧选择一个数据库用户以查看或管理其权限。")
                .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func reloadUsers(selecting preferredID: String? = nil) async {
        loadingUsers = true
        errorMessage = nil
        limitedPrivilegeBanner = nil
        defer { loadingUsers = false }
        do {
            let (loaded, limitedNote) = try await session.fetchDatabaseUsers()
            users = loaded
            limitedPrivilegeBanner = limitedNote
            if let preferredID, loaded.contains(where: { $0.id == preferredID }) {
                selectedID = preferredID
            } else if let current = selectedID, loaded.contains(where: { $0.id == current }) {
                selectedID = current
            } else {
                selectedID = loaded.first?.id
            }
            await reloadGrants()
        } catch let error as JDBCError {
            errorMessage = error.workbenchDescription()
        } catch {
            errorMessage = WorkbenchLocalization.string("读取数据库用户列表失败，请检查管理员权限。", locale: locale)
        }
    }

    private func reloadGrants() async {
        guard let user = selectedUser else {
            grants = []
            return
        }
        loadingGrants = true
        defer { loadingGrants = false }
        grants = await session.fetchUserGrants(for: user)
    }

    private func toggleLock(for user: DatabaseUserRecord) async {
        errorMessage = nil
        do {
            try await session.setAccountLocked(user: user, locked: !user.locked)
            await reloadUsers(selecting: user.id)
        } catch let error as JDBCError {
            errorMessage = error.workbenchDescription()
        } catch {
            errorMessage = WorkbenchLocalization.string("更新账号锁定状态失败，请检查管理员权限。", locale: locale)
        }
    }
}

// MARK: - DatabaseSessionModel User Management Operations

extension DatabaseSessionModel {
    func fetchDatabaseUsers() async throws -> ([DatabaseUserRecord], String?) {
        guard let engine = profile?.engine, DatabaseUserSQL.supportsUserManagement(engine) else {
            return ([], nil)
        }
        let worker = try await openDedicatedWorker(for: activeDatabase)
        defer { Task { await worker.close() } }

        switch engine {
        case .mysql, .mariadb:
            if let res = try? await worker.executeQuery(
                "SELECT User, Host, COALESCE(account_locked, 'N'), COALESCE(Super_priv, 'N'), COALESCE(plugin, '') FROM mysql.user ORDER BY User, Host"
            ) {
                return (res.rows.map { r in
                    DatabaseUserRecord(
                        username: r[0].value,
                        host: r[1].value,
                        locked: r[2].value.uppercased() == "Y",
                        isSuper: r[3].value.uppercased() == "Y",
                        detail: r[4].value
                    )
                }, nil)
            }
            if let res = try? await worker.executeQuery(
                "SELECT User, Host, 'N', COALESCE(Super_priv, 'N'), COALESCE(plugin, '') FROM mysql.user ORDER BY User, Host"
            ) {
                return (res.rows.map { r in
                    DatabaseUserRecord(
                        username: r[0].value,
                        host: r[1].value,
                        locked: false,
                        isSuper: r[3].value.uppercased() == "Y",
                        detail: r[4].value
                    )
                }, nil)
            }
            let cur = try await worker.executeQuery(
                "SELECT SUBSTRING_INDEX(CURRENT_USER(), '@', 1), SUBSTRING_INDEX(CURRENT_USER(), '@', -1)"
            )
            let records = cur.rows.map { r in
                DatabaseUserRecord(username: r[0].value, host: r.count > 1 ? r[1].value : "%", locked: false, isSuper: false, detail: "current_user")
            }
            return (records, WorkbenchLocalization.string("当前账号无 mysql.user 系统表读取权限，仅显示当前登录用户。"))

        case .postgres, .kingbase:
            let res = try await worker.executeQuery("""
                SELECT rolname,
                       CASE WHEN rolcanlogin THEN 'N' ELSE 'Y' END,
                       CASE WHEN rolsuper THEN 'Y' ELSE 'N' END,
                       CONCAT_WS(', ',
                           CASE WHEN rolsuper THEN 'SUPERUSER' END,
                           CASE WHEN rolcreatedb THEN 'CREATEDB' END,
                           CASE WHEN rolcreaterole THEN 'CREATEROLE' END,
                           CASE WHEN rolcanlogin THEN 'LOGIN' ELSE 'NOLOGIN' END
                       )
                FROM pg_catalog.pg_roles
                WHERE rolname NOT LIKE 'pg_%'
                ORDER BY rolname
                """)
            return (res.rows.map { r in
                DatabaseUserRecord(
                    username: r[0].value,
                    host: "",
                    locked: r[1].value == "Y",
                    isSuper: r[2].value == "Y",
                    detail: r[3].value
                )
            }, nil)

        case .sqlServer:
            if let res = try? await worker.executeQuery(
                "SELECT name, CASE WHEN is_disabled = 1 THEN 'Y' ELSE 'N' END, type_desc FROM sys.sql_logins ORDER BY name"
            ) {
                return (res.rows.map { r in
                    DatabaseUserRecord(username: r[0].value, host: "", locked: r[1].value == "Y", isSuper: r[0].value.lowercased() == "sa", detail: r[2].value)
                }, nil)
            }
            let res = try await worker.executeQuery(
                "SELECT name, 'N', type_desc FROM sys.database_principals WHERE type IN ('S', 'U') ORDER BY name"
            )
            return (res.rows.map { r in
                DatabaseUserRecord(username: r[0].value, host: "", locked: false, isSuper: false, detail: r[2].value)
            }, nil)

        case .oracle, .dm:
            if let res = try? await worker.executeQuery(
                "SELECT USERNAME, ACCOUNT_STATUS, DEFAULT_TABLESPACE FROM DBA_USERS ORDER BY USERNAME"
            ) {
                return (res.rows.map { r in
                    DatabaseUserRecord(
                        username: r[0].value,
                        host: "",
                        locked: r[1].value.uppercased().contains("LOCK"),
                        isSuper: ["SYS", "SYSTEM", "SYSDBA"].contains(r[0].value.uppercased()),
                        detail: "\(r[1].value) · \(r[2].value)"
                    )
                }, nil)
            }
            let res = try await worker.executeQuery("SELECT USERNAME FROM ALL_USERS ORDER BY USERNAME")
            return (res.rows.map { r in
                DatabaseUserRecord(username: r[0].value, host: "", locked: false, isSuper: false, detail: "")
            }, WorkbenchLocalization.string("当前账号无 DBA_USERS 权限，显示 ALL_USERS 可见用户名单。"))

        case .clickHouse:
            let res = try await worker.executeQuery("SELECT name, storage FROM system.users ORDER BY name")
            return (res.rows.map { r in
                DatabaseUserRecord(username: r[0].value, host: "", locked: false, isSuper: r[0].value == "default", detail: r.count > 1 ? r[1].value : "")
            }, nil)

        case .sqlite:
            return ([], nil)
        }
    }

    func fetchUserGrants(for user: DatabaseUserRecord) async -> [String] {
        guard let engine = profile?.engine,
              let worker = try? await openDedicatedWorker(for: activeDatabase) else { return [] }
        defer { Task { await worker.close() } }

        switch engine {
        case .mysql, .mariadb:
            let principal = DatabaseUserSQL.mysqlPrincipal(user: user.username, host: user.host, engine: engine)
            if let res = try? await worker.executeQuery("SHOW GRANTS FOR \(principal)") {
                return res.rows.compactMap { $0.first?.value }.map { $0 + ";" }
            }
            return []

        case .clickHouse:
            let principal = DatabaseAdminSQL.quoteIdent(user.username, engine: engine)
            if let res = try? await worker.executeQuery("SHOW GRANTS FOR \(principal)") {
                return res.rows.compactMap { $0.first?.value }.map { $0 + ";" }
            }
            return []

        case .postgres, .kingbase:
            let lit = DatabaseAdminSQL.quoteLiteral(user.username, engine: engine)
            var lines: [String] = []
            if !user.detail.isEmpty {
                lines.append("-- Role attributes: \(user.detail)")
            }
            if let rolesRes = try? await worker.executeQuery("""
                SELECT r.rolname
                FROM pg_catalog.pg_auth_members m
                JOIN pg_catalog.pg_roles r ON r.oid = m.roleid
                JOIN pg_catalog.pg_roles u ON u.oid = m.member
                WHERE u.rolname = \(lit)
                ORDER BY r.rolname
                """) {
                for row in rolesRes.rows where !row.isEmpty {
                    lines.append("GRANT \(DatabaseAdminSQL.quoteIdent(row[0].value, engine: engine)) TO \(DatabaseAdminSQL.quoteIdent(user.username, engine: engine));")
                }
            }
            if let tblRes = try? await worker.executeQuery("""
                SELECT table_schema, table_name, string_agg(privilege_type, ', ' ORDER BY privilege_type)
                FROM information_schema.role_table_grants
                WHERE grantee = \(lit)
                GROUP BY table_schema, table_name
                ORDER BY table_schema, table_name
                LIMIT 50
                """) {
                for r in tblRes.rows where r.count >= 3 {
                    let tbl = "\(DatabaseAdminSQL.quoteIdent(r[0].value, engine: engine)).\(DatabaseAdminSQL.quoteIdent(r[1].value, engine: engine))"
                    lines.append("GRANT \(r[2].value) ON TABLE \(tbl) TO \(DatabaseAdminSQL.quoteIdent(user.username, engine: engine));")
                }
            }
            return lines

        default:
            return user.detail.isEmpty ? [] : ["-- \(user.detail)"]
        }
    }

    func setAccountLocked(user: DatabaseUserRecord, locked: Bool) async throws {
        guard let engine = profile?.engine else { return }
        let principal = DatabaseUserSQL.principal(user: user.username, host: user.host, engine: engine)
        let sql: String
        switch engine {
        case .mysql, .mariadb:
            sql = "ALTER USER \(principal) ACCOUNT \(locked ? "LOCK" : "UNLOCK")"
        case .postgres, .kingbase:
            sql = "ALTER ROLE \(principal) WITH \(locked ? "NOLOGIN" : "LOGIN")"
        case .sqlServer:
            sql = "ALTER LOGIN \(principal) \(locked ? "DISABLE" : "ENABLE")"
        case .oracle, .dm:
            sql = "ALTER USER \(principal) ACCOUNT \(locked ? "LOCK" : "UNLOCK")"
        case .clickHouse, .sqlite:
            return
        }
        try await executeAdminStatements([sql])
        notice = WorkbenchLocalization.string(locked ? "已锁定用户「\(user.displayIdentity)」。" : "已解锁用户「\(user.displayIdentity)」。")
    }

    func executeAdminStatements(_ statements: [String]) async throws {
        let executor = try await openDedicatedWorker(for: activeDatabase)
        do {
            for sql in statements {
                _ = try await executor.executeQuery(sql)
            }
            await executor.close()
        } catch {
            await executor.close()
            throw error
        }
    }
}
