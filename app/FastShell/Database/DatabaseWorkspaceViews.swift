import SwiftUI
import WorkbenchConnectors
import WorkbenchCore

struct JDBCWorkspace: View {
    @Environment(\.locale) private var locale
    @EnvironmentObject private var catalog: DatabaseWorkbenchModel
    @ObservedObject var session: DatabaseSessionModel
    let showDrivers: @MainActor () -> Void
    @State private var password = ""
    @State private var hasStoredPassword = false

    var body: some View {
        VStack(spacing: 0) {
            if let profile = session.profile {
                header(profile)
                DatabaseRule()
                if session.connected { documents }
                else { disconnected(profile) }
                if let failure = session.failure {
                    statusLine(failure, icon: "exclamationmark.circle", color: PanelPalette.error)
                } else if let notice = session.notice {
                    statusLine(notice, icon: "checkmark.circle", color: PanelPalette.good)
                }
                if session.operation != nil { WorkbenchActivityLine() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .sheet(item: $session.activeCatalogModal) { modal in
            DatabaseCatalogSheetView(session: session, modal: modal)
        }
        .sheet(item: $session.activeTableModal) { modal in
            DatabaseTableSheetView(session: session, modal: modal)
        }
        .task(id: session.profile) {
            password = ""
            hasStoredPassword = false
            if let profile = session.profile {
                let stored = (try? await catalog.hasPassword(for: profile)) == true
                if !Task.isCancelled { hasStoredPassword = stored }
            }
        }
    }

    private func header(_ profile: JDBCProfile) -> some View {
        HStack(spacing: 8) {
            Image(systemName: profile.engine.symbol).font(.system(size: 14)).foregroundStyle(PanelPalette.accent)
            Text(verbatim: profile.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
            if let database = session.databaseTitle, database != profile.name {
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(PanelPalette.muted)
                Text(verbatim: database).font(.system(size: 12)).lineLimit(1)
            }
            if let sshName = catalog.sshHostName(for: profile.sshProfileID) {
                Label(sshName, systemImage: "lock.shield")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(PanelPalette.accent)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(PanelPalette.selected, in: Capsule())
                    .help("通过 SSH 主机「\(sshName)」隧道转发")
            }
            Spacer(minLength: 4)
            if profile.engine == .sqlite && session.connected && session.operation == nil {
                WorkbenchAction(session.sqliteReadWrite ? "读写模式 · 切回只读" : "只读保护 · 解锁读写",
                                compact: true, action: session.toggleSQLiteReadWrite)
                    .disabled(session.hasWriteDraft)
            }
            if session.connected {
                if DatabaseAdminSQL.supportsCatalogCRUD(profile.engine) {
                    WorkbenchAction("新建数据库", compact: true) {
                        session.activeCatalogModal = .create
                    }
                    .disabled(!session.canRunAdminOperations)
                }
                if DatabaseUserSQL.supportsUserManagement(profile.engine) {
                    WorkbenchAction("用户管理", compact: true, action: session.openUsersManager)
                        .disabled(!session.canRunAdminOperations)
                }
            }
            if session.canCancelQuery { WorkbenchAction("取消查询", compact: true, action: session.cancel) }
            else if session.operation != nil { WorkbenchAction("取消并断开", compact: true, action: session.cancel) }
            else if session.connected { WorkbenchAction("断开", compact: true, action: session.disconnect) }
            WorkbenchAction("插件管理", compact: true, action: showDrivers)
        }.padding(.horizontal, 10).frame(height: 39).help(profile.address)
    }

    private func disconnected(_ profile: JDBCProfile) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            if let operation = session.operation {
                Label { Text(operation) } icon: { Image(systemName: "ellipsis.circle") }
            }
            else if !catalog.ready(profile.engine) {
                if let installing = catalog.installing {
                    Label("正在安装 \(installing)…", systemImage: "arrow.down.circle")
                        .foregroundStyle(PanelPalette.accent)
                    WorkbenchActivityLine()
                } else {
                    Label("未安装关系型数据库插件，安装后即可连接 \(profile.engine.title)。",
                          systemImage: "arrow.down.circle")
                        .fixedSize(horizontal: false, vertical: true)
                    if let driverFailure = catalog.driverFailure {
                        Text(driverFailure).font(.system(size: 12)).foregroundStyle(PanelPalette.error)
                    }
                    HStack(spacing: 8) {
                        WorkbenchAction("安装插件并连接", primary: true) {
                            let pwd = password
                            password = ""
                            Task {
                                if await catalog.installSQLPlugin() {
                                    session.open(enteredPassword: pwd)
                                }
                            }
                        }
                        WorkbenchAction("插件管理", compact: true, action: showDrivers)
                    }
                }
            } else {
                Label(session.failure == nil ? "未连接" : "连接未就绪", systemImage: "bolt.slash")
                if profile.engine != .sqlite {
                    WorkbenchField(label: WorkbenchLocalization.string("密码", locale: locale), text: $password,
                                   placeholder: hasStoredPassword ? WorkbenchLocalization.string("已保存，留空继续使用", locale: locale) : WorkbenchLocalization.string("输入数据库密码", locale: locale), secure: true)
                }
                WorkbenchAction("打开连接", primary: true, shortcut: .defaultAction) {
                    session.open(enteredPassword: password)
                    password = ""
                }
            }
        }.font(.system(size: 13)).frame(maxWidth: 380, alignment: .leading).padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var documents: some View {
        VStack(spacing: 0) {
            documentBar
            DatabaseRule()
            if let document = session.activeDocument {
                switch document.content {
                case let .table(table):
                    DatabaseTableBrowser(session: session, document: document, table: table).id(document.id)
                case let .query(query):
                    queryPane(document, query: query).id(document.id)
                case .users:
                    DatabaseUsersBrowser(session: session).id(document.id)
                }
            } else { emptyWorkbench }
        }
    }

    private var documentBar: some View {
        let sqliteLocked = session.profile?.engine == .sqlite && !session.sqliteReadWrite
        return HStack(spacing: 6) {
            Button { session.createQuery() } label: {
                Label("新建查询", systemImage: "plus").font(.system(size: 11, weight: .medium))
                    .fixedSize().padding(.horizontal, 8).frame(height: 25)
            }
            .buttonStyle(WorkbenchButton(ink: PanelPalette.accent, fill: PanelPalette.selected))
            .disabled(!session.canCreateQuery || session.hasWriteDraft)
            .help(session.activeDatabase == nil ? "先在左侧选择数据库" : "在当前数据库新建 SQL 查询")

            Button {
                if let db = session.activeDatabase {
                    session.activeTableModal = .create(database: db)
                }
            } label: {
                Label("新建表", systemImage: "tablecells").font(.system(size: 11, weight: .medium))
                    .fixedSize().padding(.horizontal, 8).frame(height: 25)
            }
            .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: PanelPalette.listing))
            .disabled(!session.canCreateQuery || session.hasWriteDraft || sqliteLocked)
            .help(session.activeDatabase == nil ? "先在左侧选择数据库" : (sqliteLocked ? "请先解锁 SQLite 读写模式" : "在当前数据库可视化新建数据表"))

            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(session.documents) { document in documentTab(document).id(document.id) }
                    }.frame(minHeight: 32)
                }.scrollIndicators(.hidden)
                    .onChange(of: session.activeDocumentID) { _, id in if let id { proxy.scrollTo(id) } }
            }
        }.padding(.horizontal, 9).frame(height: 35)
    }

    private func documentTab(_ document: DatabaseDocument) -> some View {
        let selected = session.activeDocumentID == document.id
        let isUsers: Bool = if case .users = document.content { true } else { false }
        let tabHelp = isUsers || document.database.isEmpty
            ? document.displayTitle(locale: locale)
            : "\(session.databaseLabel(document.database)) · \(document.displayTitle(locale: locale))"
        return HStack(spacing: 1) {
            Button { session.activateDocument(document.id) } label: {
                Label(document.displayTitle(locale: locale), systemImage: document.icon).font(.system(size: 11, weight: .medium))
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 145).padding(.leading, 8).padding(.trailing, 4).frame(height: 28)
            }.buttonStyle(WorkbenchButton(ink: selected ? PanelPalette.ink : PanelPalette.muted))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(tabHelp)
            DatabaseIconButton("xmark", "关闭 \(document.displayTitle(locale: locale))") { session.closeDocument(document.id) }
        }
        .background(selected ? PanelPalette.listing : .clear, in: RoundedRectangle(cornerRadius: 4))
        .overlay(alignment: .bottom) {
            if selected { Rectangle().fill(PanelPalette.accent).frame(height: 1).allowsHitTesting(false) }
        }
        .disabled(session.operation != nil || session.hasWriteDraft)
    }

    private var emptyWorkbench: some View {
        let sqliteLocked = session.profile?.engine == .sqlite && !session.sqliteReadWrite
        return VStack(spacing: 10) {
            Image(systemName: session.databases.isEmpty ? "cylinder" : "tablecells").font(.system(size: 26, weight: .light)).foregroundStyle(PanelPalette.accent)
            Text(session.activeDatabase.map(session.databaseLabel) ?? WorkbenchLocalization.string("数据库工作区", locale: locale))
                .font(.system(size: 16, weight: .semibold)).lineLimit(1)
            Text(session.databases.isEmpty ? "此连接没有可打开的数据库。" : session.activeDatabase == nil ? "在左侧展开一个数据库。" : "双击左侧表或视图查看数据，或者新建查询与数据表。")
                .font(.system(size: 12)).foregroundStyle(PanelPalette.muted).multilineTextAlignment(.center)
            if let activeDB = session.activeDatabase, session.canRunAdminOperations {
                HStack(spacing: 8) {
                    WorkbenchAction("新建查询", primary: true, compact: true) {
                        session.createQuery(in: activeDB)
                    }
                    WorkbenchAction("新建数据表…", compact: true) {
                        session.activeTableModal = .create(database: activeDB)
                    }
                    .disabled(sqliteLocked)
                }
                .padding(.top, 2)
            }
        }.padding(18).frame(maxWidth: .infinity, maxHeight: .infinity).background(PanelPalette.listing)
    }

    private func queryPane(_ document: DatabaseDocument, query: DatabaseQueryDocument) -> some View {
        let text = Binding(get: { query.sql }, set: { session.setSQL($0, document: document.id) })
        let engine = session.profile?.engine
        let dialect: DatabaseSQLDialect = switch engine {
        case .postgres, .kingbase: .postgres
        case .mysql: .mysql
        case .mariadb: .mariadb
        default: .sqlite
        }
        let relations = (session.branches[document.database]?.items ?? []).map { item in
            let qualifier = engine == .sqlite ? "main" : item.schema.isEmpty ? item.catalog : item.schema
            return DatabaseSQLRelation(object: item, qualifier: qualifier.isEmpty ? nil : qualifier)
        }
        let aiDialect = DatabaseSQLDialect.forAI(engine)
        let revision = session.completionRevision(in: document.database)
        let aiScope = session.aiScope(for: document)
        return VSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Label(session.databaseLabel(document.database), systemImage: "cylinder").lineLimit(1)
                    if engine == .sqlite {
                        Text(session.profile?.sqliteWritable == true ? "读写" : "只读")
                            .foregroundStyle(session.profile?.sqliteWritable == true ? PanelPalette.warning : PanelPalette.muted)
                            .lineLimit(1)
                    } else if engine == .clickHouse {
                        Text("SQL 按账号权限执行").foregroundStyle(PanelPalette.muted).lineLimit(1)
                            .help("分析型列存表格浏览器为只读；运行 SQL 仍可写入或修改结构，取决于数据库账号权限。")
                    }
                    Spacer(minLength: 2)
                    Text("选中语句 · ⌘↵").foregroundStyle(PanelPalette.muted).lineLimit(1)
                    DatabaseAISQLAction(dialect: aiDialect, scope: aiScope,
                                        connectionTitle: session.profile?.name ?? "", databaseTitle: session.databaseLabel(document.database),
                                        current: { session.permitsAI($0) }, open: { try await session.openAIAccess($0) },
                                        insert: { proposal, scope in
                                            session.permitsAI(scope) && session.insertAIDraft(proposal, document: scope.document, database: scope.database, revision: scope.revision)
                                        })
                        .id(revision)
                    WorkbenchAction("运行 SQL", primary: true, compact: true) { session.run(query.sql, document: document.id) }
                        .disabled(session.operation != nil || query.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }.font(.system(size: 11)).padding(.horizontal, 9).frame(height: 34)
                DatabaseRule()
                DatabaseSQLEditor(sql: text, dialect: dialect, relations: relations,
                                  metadataRevision: session.completionRevision(in: document.database),
                                  loadColumns: { await session.sqlColumns(for: $0, in: document.database) },
                                  onRun: { session.run($0, document: document.id) })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }.frame(minHeight: 115, idealHeight: 220, maxHeight: .infinity)
            VStack(spacing: 0) {
                DatabaseQueryResults(result: query.result)
                if let sql = query.executedSQL { DatabaseSQLPreview(sql: sql) }
            }.frame(minHeight: 105, idealHeight: 225, maxHeight: .infinity)
        }
    }

    private func statusLine(_ message: String, icon: String, color: Color) -> some View {
        VStack(spacing: 0) {
            DatabaseRule()
            Label(message, systemImage: icon).font(.system(size: 11)).foregroundStyle(color)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).padding(.vertical, 6)
        }
    }
}

struct DatabaseSidebarSections: PreferenceKey {
    struct Section {
        let profileID: UUID
        let connection: String
        let database: String
        let title: String
        let bounds: Anchor<CGRect>
    }

    static var defaultValue: [Section] { [] }
    static func reduce(value: inout [Section], nextValue: () -> [Section]) { value += nextValue() }
}

struct DatabaseConnectionBranches: View {
    @Environment(\.locale) private var locale
    @ObservedObject var session: DatabaseSessionModel
    let showWorkspace: () -> Void
    let showInspector: () -> Void
    @State private var folded: Set<Folder> = []
    @State private var objectFilter: [String: String] = [:]

    private struct Folder: Hashable { let database: String; let views: Bool }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 1) {
            ForEach(session.databases, id: \.self) { name in
                if session.expandedDatabases.contains(name), let branch = session.branches[name], let profile = session.profile {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        databaseRow(name)
                        if branch.items.count >= 8 || !(objectFilter[name] ?? "").isEmpty {
                            filterBar(for: name)
                        }
                        folder(name, branch: branch, views: false)
                        folder(name, branch: branch, views: true)
                        if branch.next != nil { loadMore("加载更多对象", depth: 2) { session.loadMoreObjects(in: name) } }
                        if branch.limited { hint("已达到对象列表上限，仍有对象未显示。", depth: 2) }
                    }
                    .anchorPreference(key: DatabaseSidebarSections.self, value: .bounds) {
                        [.init(profileID: profile.id, connection: profile.name, database: name, title: session.databaseLabel(name), bounds: $0)]
                    }
                } else { databaseRow(name) }
            }
            if session.databases.isEmpty { hint("没有可打开的库", depth: 1) }
            if session.databaseCursor != nil { loadMore("加载更多数据库", depth: 1, action: session.loadMoreDatabases) }
            if session.databasesLimited { hint("已达到数据库列表上限，仍有数据库未显示。", depth: 1) }
        }
        .disabled(session.operation != nil || session.hasWriteDraft)
        .accessibilityElement(children: .contain).accessibilityLabel("数据库对象树")
    }

    private func databaseRow(_ name: String) -> some View {
        let expanded = session.expandedDatabases.contains(name)
        return HStack(spacing: 1) {
            Button {
                showWorkspace()
                session.toggleDatabase(name)
            } label: { chevron(expanded).frame(width: 14, height: 24) }
                .buttonStyle(WorkbenchButton(ink: PanelPalette.muted))
                .accessibilityLabel(expanded ? "收起数据库" : "展开数据库")
            Button {
                showWorkspace()
                session.chooseDatabase(name)
            } label: {
                treeLabel(session.databaseLabel(name), icon: "cylinder", indent: 0, tint: PanelPalette.good)
            }.buttonStyle(WorkbenchButton(ink: PanelPalette.ink,
                                          fill: session.activeDatabase == name ? PanelPalette.selected : .clear))
                .help(session.databaseLabel(name))
        }.padding(.leading, 18).padding(.trailing, 2)
            .workbenchContextMenu(session.databaseLabel(name)) {
                let engine = session.profile?.engine
                let sqliteLocked = engine == .sqlite && !session.sqliteReadWrite
                var items: [WorkbenchPopupItem] = [
                    WorkbenchPopupItem(WorkbenchLocalization.string("打开数据库", locale: locale), icon: "cylinder") { showWorkspace(); session.chooseDatabase(name) },
                    WorkbenchPopupItem(WorkbenchLocalization.string("新建查询", locale: locale), icon: "plus", enabled: session.branches[name] != nil) { showWorkspace(); session.createQuery(in: name) },
                    WorkbenchPopupItem(WorkbenchLocalization.string("新建表…", locale: locale), icon: "tablecells", enabled: session.branches[name] != nil && session.canRunAdminOperations && !sqliteLocked) {
                        showWorkspace()
                        session.activeTableModal = .create(database: name)
                    },
                    WorkbenchPopupItem(WorkbenchLocalization.string("刷新对象", locale: locale), icon: "arrow.clockwise", enabled: session.branches[name] != nil) { session.reloadObjects(in: name) }
                ]
                if let engine, DatabaseAdminSQL.supportsCatalogCRUD(engine) {
                    items.append(WorkbenchPopupItem(
                        WorkbenchLocalization.string("编辑数据库…", locale: locale),
                        icon: "slider.horizontal.3",
                        enabled: session.canRunAdminOperations,
                        separator: true
                    ) {
                        session.activeCatalogModal = .edit(name)
                    })
                    items.append(WorkbenchPopupItem(
                        WorkbenchLocalization.string("删除数据库…", locale: locale),
                        icon: "trash",
                        enabled: session.canRunAdminOperations && !DatabaseAdminSQL.isProtectedCatalog(name),
                        destructive: true
                    ) {
                        session.activeCatalogModal = .drop(name)
                    })
                }
                items.append(WorkbenchPopupItem(
                    WorkbenchLocalization.string("关闭此库和标签", locale: locale),
                    icon: "xmark",
                    enabled: session.profile?.isServer == true && session.branches[name] != nil,
                    separator: true
                ) {
                    session.closeDatabase(name)
                })
                return items
            }
    }

    private func filterBar(for database: String) -> some View {
        let query = Binding<String>(
            get: { objectFilter[database] ?? "" },
            set: { objectFilter[database] = $0 }
        )
        return HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
            TextField(WorkbenchLocalization.string("筛选表或视图…", locale: locale), text: query)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
            if !(objectFilter[database] ?? "").isEmpty {
                DatabaseIconButton("xmark.circle.fill", "清除筛选") {
                    objectFilter[database] = nil
                }
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 22)
        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 4))
        .padding(.leading, 33)
        .padding(.trailing, 6)
        .padding(.vertical, 2)
    }

    @ViewBuilder private func folder(_ database: String, branch: DatabaseTreeBranch, views: Bool) -> some View {
        let allOfKind = branch.items.filter { $0.isView == views }
        let keyword = (objectFilter[database] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let items = keyword.isEmpty ? allOfKind : allOfKind.filter {
            $0.name.lowercased().contains(keyword) || $0.schema.lowercased().contains(keyword) || $0.comment.lowercased().contains(keyword)
        }
        if !items.isEmpty || (!views && keyword.isEmpty) {
            let key = Folder(database: database, views: views)
            let open = !folded.contains(key)
            let sqliteLocked = session.profile?.engine == .sqlite && !session.sqliteReadWrite
            Button {
                if folded.remove(key) == nil { folded.insert(key) }
            } label: {
                HStack(spacing: 5) {
                    chevron(open)
                    Image(systemName: views ? "eye" : "tablecells").foregroundStyle(PanelPalette.accent).frame(width: 14)
                    Text(views ? "视图" : "表").lineLimit(1)
                    Spacer(minLength: 2)
                    Text("\(items.count)").font(.system(size: 9, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                }.padding(.leading, 33).padding(.trailing, 6).frame(height: 24).contentShape(Rectangle())
            }
            .buttonStyle(WorkbenchButton(ink: PanelPalette.muted))
            .workbenchContextMenu(views ? WorkbenchLocalization.string("视图", locale: locale) : WorkbenchLocalization.string("表", locale: locale)) {
                var menu: [WorkbenchPopupItem] = []
                if !views {
                    menu.append(WorkbenchPopupItem(
                        WorkbenchLocalization.string("新建表…", locale: locale),
                        icon: "plus",
                        enabled: session.canRunAdminOperations && !sqliteLocked
                    ) {
                        showWorkspace()
                        session.activeTableModal = .create(database: database)
                    })
                }
                menu.append(WorkbenchPopupItem(
                    WorkbenchLocalization.string("刷新对象", locale: locale),
                    icon: "arrow.clockwise",
                    enabled: session.canRunAdminOperations
                ) {
                    session.reloadObjects(in: database)
                })
                return menu
            }
            if open { ForEach(items, id: \.id) { objectRow($0, database: database) } }
        }
    }

    private func objectRow(_ item: JDBCObject, database: String) -> some View {
        let title = item.schema.isEmpty || item.schema == "public" ? item.name : "\(item.schema).\(item.name)"
        let selected = session.inspectedDatabase == database && session.object == item
        let open: @MainActor @Sendable () -> Void = { showWorkspace(); session.openTable(item, in: database) }
        let inspect: @MainActor @Sendable () -> Void = { showWorkspace(); showInspector(); session.inspect(item, in: database) }
        let inspectDDL: @MainActor @Sendable () -> Void = { showWorkspace(); showInspector(); session.inspectDDL(item, in: database) }
        return treeLabel(title, icon: item.isView ? "eye" : "tablecells", indent: 47, tint: PanelPalette.accent)
            .foregroundStyle(selected ? PanelPalette.ink : PanelPalette.muted)
            .background(selected ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
            .gesture(TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { value in
                switch value { case .first: open(); case .second: inspect() }
            })
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { open() }
            .help(item.comment.isEmpty ? title : "\(title)\n\(item.comment)")
            .workbenchContextMenu(title) {
                let eng = session.profile?.engine
                let canMutate = session.canRunAdminOperations && !(eng == .sqlite && !session.sqliteReadWrite)
                var items: [WorkbenchPopupItem] = [
                    WorkbenchPopupItem(WorkbenchLocalization.string("打开数据", locale: locale), icon: "tablecells", action: open),
                    WorkbenchPopupItem(WorkbenchLocalization.string("查看列结构", locale: locale), icon: "list.bullet", action: inspect),
                    WorkbenchPopupItem(WorkbenchLocalization.string("查看 DDL", locale: locale), icon: "doc.text", action: inspectDDL)
                ]
                if !item.isView {
                    items.append(WorkbenchPopupItem(
                        WorkbenchLocalization.string("新增字段…", locale: locale),
                        icon: "plus",
                        enabled: canMutate,
                        separator: true
                    ) {
                        session.activeTableModal = .addColumn(database: database, object: item)
                    })
                    items.append(WorkbenchPopupItem(
                        WorkbenchLocalization.string("重命名表…", locale: locale),
                        icon: "pencil",
                        enabled: canMutate
                    ) {
                        session.activeTableModal = .rename(database: database, object: item)
                    })
                    if eng != .sqlite && eng != .sqlServer {
                        items.append(WorkbenchPopupItem(
                            WorkbenchLocalization.string("修改表备注…", locale: locale),
                            icon: "text.bubble",
                            enabled: canMutate
                        ) {
                            session.activeTableModal = .editComment(database: database, object: item)
                        })
                    }
                    items.append(WorkbenchPopupItem(
                        WorkbenchLocalization.string("复制表…", locale: locale),
                        icon: "doc.on.doc",
                        enabled: canMutate
                    ) {
                        session.activeTableModal = .duplicate(database: database, object: item)
                    })
                    items.append(WorkbenchPopupItem(
                        WorkbenchLocalization.string("清空表数据…", locale: locale),
                        icon: "eraser",
                        enabled: canMutate,
                        destructive: true,
                        separator: true
                    ) {
                        session.activeTableModal = .truncate(database: database, object: item)
                    })
                    items.append(WorkbenchPopupItem(
                        WorkbenchLocalization.string("删除表…", locale: locale),
                        icon: "trash",
                        enabled: canMutate,
                        destructive: true
                    ) {
                        session.activeTableModal = .drop(database: database, object: item)
                    })
                } else {
                    items.append(WorkbenchPopupItem(
                        WorkbenchLocalization.string("删除视图…", locale: locale),
                        icon: "trash",
                        enabled: canMutate,
                        destructive: true,
                        separator: true
                    ) {
                        session.activeTableModal = .drop(database: database, object: item)
                    })
                }
                return items
            }
    }

    private func chevron(_ open: Bool) -> some View {
        Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .semibold)).frame(width: 10)
    }

    private func treeLabel(_ title: String, icon: String, indent: CGFloat, tint: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).foregroundStyle(tint).frame(width: 14).accessibilityHidden(true)
            Text(verbatim: title).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 2)
        }.padding(.leading, indent).padding(.trailing, 4).frame(height: 24).contentShape(Rectangle())
    }

    private func loadMore(_ title: LocalizedStringResource, depth: Int, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label { Text(title) } icon: { Image(systemName: "plus.circle") }
                .font(.system(size: 11)).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, CGFloat(17 + depth * 12)).frame(minHeight: 24).contentShape(Rectangle())
        }.buttonStyle(WorkbenchButton(ink: PanelPalette.accent))
    }

    private func hint(_ title: LocalizedStringResource, depth: Int) -> some View {
        Text(title).font(.system(size: 10)).foregroundStyle(PanelPalette.muted).padding(.leading, CGFloat(17 + depth * 12)).padding(.vertical, 3)
    }
}

struct DatabaseIconButton: View {
    let symbol: String
    let title: LocalizedStringResource
    let action: () -> Void

    init(_ symbol: String, _ title: LocalizedStringResource, action: @escaping () -> Void) {
        self.symbol = symbol
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 10, weight: .medium)).frame(width: 23, height: 23).contentShape(Rectangle())
        }.buttonStyle(WorkbenchButton(ink: PanelPalette.muted)).help(Text(title)).accessibilityLabel(Text(title))
    }
}

/// A compact strip that keeps the actual statement attached to its result.
struct DatabaseSQLPreview: View {
    let sql: String
    var parameterized = false
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DatabaseRule()
            Button { expanded.toggle() } label: {
                HStack(spacing: 7) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold)).frame(width: 10)
                    Text("已执行 SQL").fontWeight(.semibold).fixedSize()
                    if parameterized { Text("参数绑定").foregroundStyle(PanelPalette.muted).fixedSize() }
                    if !expanded {
                        Text(verbatim: String(sql.prefix(320)))
                            .font(.system(size: 11, design: .monospaced)).lineLimit(1).foregroundStyle(PanelPalette.accent)
                            .accessibilityHidden(true)
                    }
                    Spacer(minLength: 2)
                }.font(.system(size: 11)).padding(.horizontal, 9).frame(height: 27).contentShape(Rectangle())
            }.buttonStyle(WorkbenchButton(ink: PanelPalette.ink))
                .accessibilityHint(expanded ? "收起语句" : "展开并查看语句")
            if expanded {
                ScrollView([.vertical, .horizontal]) {
                    Text(verbatim: sql).font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PanelPalette.accent).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 9).padding(.vertical, 5)
                }.frame(height: 76).background(PanelPalette.listing)
            }
        }.background(PanelPalette.surface)
    }
}

struct DatabaseQueryResults: View {
    let result: TabularResult?
    var allowsLocalEdits = true
    @State private var resizedWidths: [Int: CGFloat] = [:]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Text("查询结果").fontWeight(.semibold)
                if let result {
                    if !result.columns.isEmpty {
                        Text(result.truncated ? "仅显示前 \(result.rows.count) 行" : "\(result.rows.count) 行")
                            .foregroundStyle(PanelPalette.muted)
                    }
                }
                Spacer(minLength: 0)
            }.font(.system(size: 11)).padding(.horizontal, 9).frame(height: 29)
            DatabaseRule()
            if let result, !result.columns.isEmpty { DatabaseDataGrid(result: result, allowsLocalEdits: allowsLocalEdits, resizedWidths: $resizedWidths) }
            else {
                Text(result.map { $0.updates >= 0 ? "操作完成，影响 \($0.updates) 行" : "操作完成，没有返回结果集" } ?? "运行 SQL 后在此查看结果。")
                    .font(.system(size: 12)).foregroundStyle(PanelPalette.muted).padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.background(PanelPalette.listing)
    }
}
