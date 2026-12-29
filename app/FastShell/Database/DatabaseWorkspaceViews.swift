import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchCore

struct JDBCWorkspace: View {
    @Environment(\.locale) private var locale
    @EnvironmentObject private var catalog: DatabaseWorkbenchModel
    @EnvironmentObject private var workspace: WorkspaceModel
    @ObservedObject var session: DatabaseSessionModel
    let showDrivers: @MainActor () -> Void
    @State private var password = ""
    @State private var hasStoredPassword = false

    var body: some View {
        VStack(spacing: 0) {
            if let profile = session.profile {
                header(profile)
                DatabaseRule()
                if session.connected, let txDoc = session.activeUncommittedTransactionDocument {
                    uncommittedTransactionBanner(txDoc)
                    DatabaseRule()
                }
                if session.connected, let failure = session.failure {
                    errorBanner(failure)
                    DatabaseRule()
                }
                if session.connected { documents }
                else { disconnected(profile) }
                if let notice = session.notice {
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
        .sheet(item: $session.activeTransferModal) { modal in
            DatabaseTransferSheetView(session: session, modal: modal)
        }
        .sheet(isPresented: $session.showSessionMonitor) {
            DatabaseSessionMonitorSheet(session: session)
        }
        .sheet(isPresented: $session.showFileSQLModal) {
            DatabaseFileSQLSheet(workspace: workspace)
        }
        .sheet(isPresented: Binding(
            get: { session.explainPlanModal != nil },
            set: { if !$0 { session.explainPlanModal = nil } }
        )) {
            if let item = session.explainPlanModal {
                DatabaseExplainPlanSheet(sql: item.sql, plan: item.plan)
            }
        }
        .sheet(isPresented: Binding(
            get: { session.dumpModalDatabase != nil },
            set: { if !$0 { session.dumpModalDatabase = nil } }
        )) {
            if let db = session.dumpModalDatabase {
                DatabaseDumpSheet(session: session, database: db)
            }
        }
        .sheet(isPresented: Binding(
            get: { session.schemaDiffModalDatabase != nil },
            set: { if !$0 { session.schemaDiffModalDatabase = nil } }
        )) {
            if let db = session.schemaDiffModalDatabase {
                DatabaseSchemaDiffWizard(session: session, catalog: catalog, sourceDatabase: db)
            }
        }
        .workbenchConfirm(
            item: $session.pendingDatabaseSwitchAfterTx,
            title: { _ in WorkbenchLocalization.string("当前存在未提交的手动事务", locale: locale) },
            message: { target in WorkbenchLocalization.string("切换数据库到「\(target)」前，建议先提交 (Commit) 或回滚 (Rollback) 当前查询页的手动事务。确定仍要直接切换库吗？", locale: locale) },
            confirmTitle: { target in WorkbenchLocalization.string("仍切换到 \(target)", locale: locale) },
            cancelTitle: WorkbenchLocalization.string("留在当前库", locale: locale),
            destructive: false
        ) { target in
            session.chooseDatabase(target, bypassTxGuard: true)
        }
        .sheet(isPresented: $session.showSavedQueriesSheet) {
            DatabaseSavedQueriesBrowserSheet { sql, saved, inNewTab in
                session.openSQLInQueryTab(
                    sql,
                    title: saved?.title,
                    savedQueryID: saved?.id,
                    in: session.activeDatabase,
                    createNew: inNewTab
                )
            }
        }
        .sheet(isPresented: Binding(
            get: { session.saveQueryPromptDocumentID != nil },
            set: { if !$0 { session.saveQueryPromptDocumentID = nil } }
        )) {
            if let docID = session.saveQueryPromptDocumentID,
               let doc = session.documents.first(where: { $0.id == docID }),
               case let .query(q) = doc.content {
                DatabaseSaveQueryPromptSheet(
                    initialTitle: q.customTitle ?? DatabaseSavedQueriesStore.suggestedTitle(from: q.sql),
                    sqlPreview: q.sql
                ) { title in
                    session.saveQueryDocument(docID, title: title)
                }
            }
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

    private func uncommittedTransactionBanner(_ txDoc: DatabaseDocument) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(PanelPalette.warning)
            Text("手动事务未提交 · \(txDoc.displayTitle(locale: locale))（未提交前长持行锁，请及时处理）")
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
            Spacer(minLength: 6)
            WorkbenchAction("提交 (Commit)", systemImage: "checkmark", primary: true, compact: true) {
                session.commitQueryTransaction(documentID: txDoc.id)
            }
            .disabled(session.operation != nil)
            WorkbenchAction("回滚 (Rollback)", systemImage: "arrow.uturn.backward", compact: true) {
                session.rollbackQueryTransaction(documentID: txDoc.id)
            }
            .disabled(session.operation != nil)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(PanelPalette.warning.opacity(0.16))
    }

    /// 550px Decluttered Golden Toolbar: 4 core controls (`DB Selector [+新建库]`, `只读`, `手动事务`, `[工具]`).
    private func header(_ profile: JDBCProfile) -> some View {
        let activeQueryDoc: (id: UUID, query: DatabaseQueryDocument)? = {
            if let doc = session.activeDocument, case let .query(q) = doc.content { return (doc.id, q) }
            return nil
        }()
        return HStack(spacing: 7) {
            Image(systemName: profile.engine.symbol).font(.system(size: 13.5)).foregroundStyle(PanelPalette.accent)

            // 1. DB Selector (+ New Database)
            if session.connected && !session.databases.isEmpty {
                WorkbenchMenuButton(label: WorkbenchLocalization.string("切换数据库", locale: locale), items: {
                    var list: [WorkbenchPopupItem] = session.databases.map { dbName in
                        WorkbenchPopupItem(
                            session.databaseLabel(dbName),
                            icon: session.activeDatabase == dbName ? "checkmark.circle.fill" : "cylinder"
                        ) {
                            session.chooseDatabase(dbName)
                        }
                    }
                    if DatabaseAdminSQL.supportsCatalogCRUD(profile.engine) {
                        list.append(WorkbenchPopupItem(
                            WorkbenchLocalization.string("＋ 新建数据库…", locale: locale),
                            icon: "plus.circle",
                            enabled: session.canRunAdminOperations && !session.isClientReadOnlyLocked,
                            separator: true
                        ) {
                            session.activeCatalogModal = .create
                        })
                    }
                    return list
                }) {
                    HStack(spacing: 5) {
                        Text(verbatim: session.databaseTitle ?? profile.name)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(PanelPalette.muted)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
            } else {
                Text(verbatim: profile.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
            }

            if let sshName = catalog.sshHostName(for: profile.sshProfileID) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 10.5))
                    .foregroundStyle(PanelPalette.accent)
                    .help("通过 SSH 主机「\(sshName)」隧道转发")
            }

            Spacer(minLength: 4)

            // 2. Read-Only Safety Lock
            if session.connected && session.operation == nil {
                Button {
                    session.toggleClientReadOnlyLock()
                } label: {
                    Label(
                        session.isClientReadOnlyLocked ? "只读" : "读写",
                        systemImage: session.isClientReadOnlyLocked ? "lock.fill" : "lock.open"
                    )
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                }
                .buttonStyle(WorkbenchButton(
                    ink: session.isClientReadOnlyLocked ? PanelPalette.good : PanelPalette.warning,
                    fill: session.isClientReadOnlyLocked ? PanelPalette.good.opacity(0.14) : PanelPalette.warning.opacity(0.14)
                ))
                .disabled(session.hasWriteDraft)
                .help("客户端只读安全锁（PROD 连接默认开启）")
            }

            // 3. Manual Transaction Toggle
            if session.connected, profile.engine != .clickHouse {
                let manualActive = activeQueryDoc?.query.autoCommit == false
                Button {
                    if let qdoc = activeQueryDoc {
                        session.toggleQueryAutoCommit(documentID: qdoc.id)
                    } else if let db = session.activeDatabase {
                        session.createQuery(in: db)
                        if let created = session.activeDocument {
                            session.toggleQueryAutoCommit(documentID: created.id)
                        }
                    }
                } label: {
                    Label(
                        manualActive ? "手动事务" : "自动提交",
                        systemImage: manualActive ? "bolt.fill" : "bolt.badge.checkmark"
                    )
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                }
                .buttonStyle(WorkbenchButton(
                    ink: manualActive ? PanelPalette.warning : PanelPalette.muted,
                    fill: manualActive ? PanelPalette.warning.opacity(0.15) : PanelPalette.listing
                ))
                .disabled(session.operation != nil || session.isClientReadOnlyLocked)
            }

            // 4. Unified Tools Menu (`[工具 ▾]`)
            if session.canCancelQuery || session.operation != nil {
                WorkbenchAction("取消", compact: true, action: session.cancel)
            } else {
                WorkbenchMenuButton(label: WorkbenchLocalization.string("数据库工具菜单", locale: locale), items: {
                    var items: [WorkbenchPopupItem] = []
                    if session.connected, let db = session.activeDatabase ?? session.databases.first {
                        items.append(WorkbenchPopupItem(
                            WorkbenchLocalization.string("整库多表转储 SQL Dump…", locale: locale),
                            icon: "externaldrive.badge.arrow.down",
                            enabled: profile.engine != .clickHouse
                        ) {
                            session.dumpModalDatabase = db
                        })
                        items.append(WorkbenchPopupItem(
                            WorkbenchLocalization.string("跨环境 Schema 结构对比与同步…", locale: locale),
                            icon: "arrow.triangle.swap",
                            enabled: profile.engine != .sqlite && profile.engine != .clickHouse
                        ) {
                            session.schemaDiffModalDatabase = db
                        })
                        items.append(WorkbenchPopupItem(
                            WorkbenchLocalization.string("运行 .sql 脚本文件…", locale: locale),
                            icon: "play.rectangle",
                            enabled: session.canRunAdminOperations && !session.isClientReadOnlyLocked
                        ) {
                            session.activeTransferModal = .runSQLFile(database: db)
                        })
                    }
                    items.append(WorkbenchPopupItem(
                        WorkbenchLocalization.string("联邦 SQL 分析台 (DuckDB · Parquet / Excel / S3 / API)…", locale: locale),
                        icon: "cylinder.split.1x2",
                        separator: !items.isEmpty
                    ) {
                        FederatedFileSQLCoordinator.shared.present()
                    })
                    if session.connected {
                        items.append(WorkbenchPopupItem(
                            WorkbenchLocalization.string("查询历史与已存查询…", locale: locale),
                            icon: "clock.arrow.circlepath"
                        ) {
                            session.showSavedQueriesSheet = true
                        })
                        if profile.engine != .sqlite {
                            items.append(WorkbenchPopupItem(
                                WorkbenchLocalization.string("会话与慢查询监控…", locale: locale),
                                icon: "waveform.path.ecg"
                            ) {
                                session.showSessionMonitor = true
                            })
                        }
                        if DatabaseUserSQL.supportsUserManagement(profile.engine) {
                            items.append(WorkbenchPopupItem(
                                WorkbenchLocalization.string("用户与权限管理", locale: locale),
                                icon: "person.2",
                                enabled: session.canRunAdminOperations
                            ) {
                                session.openUsersManager()
                            })
                        }
                    }
                    items.append(WorkbenchPopupItem(
                        WorkbenchLocalization.string("插件管理", locale: locale),
                        icon: "puzzlepiece.extension",
                        separator: true
                    ) {
                        showDrivers()
                    })
                    if session.connected {
                        items.append(WorkbenchPopupItem(
                            WorkbenchLocalization.string("断开数据库连接", locale: locale),
                            icon: "bolt.slash",
                            destructive: true
                        ) {
                            session.disconnect()
                        })
                    }
                    return items
                }) {
                    HStack(spacing: 4) {
                        Text("工具")
                        Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .bold))
                    }
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
            }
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
                Label(session.failure == nil ? "未连接" : "连接已断开或连接失败", systemImage: session.failure == nil ? "bolt.slash" : "exclamationmark.triangle.fill")
                    .foregroundStyle(session.failure == nil ? PanelPalette.ink : PanelPalette.error)
                    .font(.system(size: 14, weight: .semibold))
                if let failure = session.failure {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.octagon.fill")
                            .foregroundStyle(PanelPalette.error)
                            .font(.system(size: 13))
                            .padding(.top, 1)
                        Text(verbatim: failure)
                            .font(.system(size: 12))
                            .foregroundStyle(PanelPalette.ink)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(PanelPalette.error.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(PanelPalette.error.opacity(0.45), lineWidth: 1)
                    }
                }
                if profile.engine != .sqlite {
                    WorkbenchField(label: WorkbenchLocalization.string("密码", locale: locale), text: $password,
                                   placeholder: hasStoredPassword ? WorkbenchLocalization.string("已保存，留空继续使用", locale: locale) : WorkbenchLocalization.string("输入数据库密码", locale: locale), secure: true)
                }
                WorkbenchAction(session.failure == nil ? "打开连接" : "重新连接", primary: true, shortcut: .defaultAction) {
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
                case let .structure(structureDoc):
                    DatabaseStructureDesignerView(session: session, document: document, structureDoc: structureDoc).id(document.id)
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
                    session.openCreateTableDesigner(in: db)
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
                    WorkbenchAction("新建数据表", compact: true) {
                        session.openCreateTableDesigner(in: activeDB)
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
        let dialect: DatabaseSQLDialect = DatabaseSQLDialect.forAI(engine) ?? .sqlite
        let relations = (session.branches[document.database]?.items ?? []).map { item in
            let qualifier = engine == .sqlite ? "main" : item.schema.isEmpty ? item.catalog : item.schema
            return DatabaseSQLRelation(object: item, qualifier: qualifier.isEmpty ? nil : qualifier)
        }
        let aiDialect = DatabaseSQLDialect.forAI(engine)
        let revision = session.completionRevision(in: document.database)
        let aiScope = session.aiScope(for: document)
        return VSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 7) {
                    Label(session.databaseLabel(document.database), systemImage: "cylinder").lineLimit(1)
                    if engine != .clickHouse {
                        Button {
                            session.toggleQueryAutoCommit(documentID: document.id)
                        } label: {
                            Label(
                                query.autoCommit ? "Auto-Commit" : (query.inTransaction ? "手动事务 · 进行中" : "手动事务"),
                                systemImage: query.autoCommit ? "bolt.badge.checkmark" : "arrow.triangle.branch"
                            )
                            .padding(.horizontal, 7).frame(height: 23)
                        }
                        .buttonStyle(WorkbenchButton(
                            ink: query.autoCommit ? PanelPalette.muted : PanelPalette.warning,
                            fill: query.autoCommit ? PanelPalette.listing : PanelPalette.warning.opacity(0.14)
                        ))
                        .disabled(session.operation != nil || session.isClientReadOnlyLocked)

                        if !query.autoCommit {
                            WorkbenchAction("Commit", compact: true) {
                                session.commitQueryTransaction(documentID: document.id)
                            }
                            .disabled(session.operation != nil)
                            WorkbenchAction("Rollback", compact: true) {
                                session.rollbackQueryTransaction(documentID: document.id)
                            }
                            .disabled(session.operation != nil)
                        }
                    }
                    Spacer(minLength: 2)
                    WorkbenchAction("格式化", compact: true) {
                        session.setSQL(DatabaseSQLFormatter.format(query.sql), document: document.id)
                    }
                    .disabled(query.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("一键美化格式化 SQL 语句")
                    WorkbenchAction("EXPLAIN", compact: true) {
                        session.runExplainPlan(query.sql, database: document.database)
                    }
                    .disabled(session.operation != nil || query.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("可视化分析 SQL 执行计划树与全表扫描热点")
                    WorkbenchAction("保存查询", compact: true, shortcut: KeyboardShortcut("s", modifiers: .command)) {
                        session.saveQueryPromptDocumentID = document.id
                    }
                    .disabled(query.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button {
                        session.showValueInspector.toggle()
                    } label: {
                        Image(systemName: "sidebar.right")
                            .frame(width: 24, height: 23)
                    }
                    .buttonStyle(WorkbenchButton(
                        ink: session.showValueInspector ? PanelPalette.accent : PanelPalette.muted,
                        fill: session.showValueInspector ? PanelPalette.selected : .clear
                    ))
                    .help("切换单元格值查看器抽屉")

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
            HSplitView {
                VStack(spacing: 0) {
                    DatabaseMultiQueryResultsView(
                        session: session,
                        documentID: document.id,
                        database: document.database,
                        query: query,
                        smartEntityActions: { raw in
                            workspace.crossPaneEntityActions(rawText: raw, sourceKind: .database, locale: locale)
                        }
                    )
                    if let sql = query.executedSQL { DatabaseSQLPreview(sql: sql) }
                }
                if session.showValueInspector, let inspected = session.inspectedCell {
                    DatabaseValueInspectorDrawer(
                        inspected: inspected,
                        onClose: { session.showValueInspector = false }
                    )
                }
            }.frame(minHeight: 105, idealHeight: 225, maxHeight: .infinity)
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(PanelPalette.error)
            Text(verbatim: message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(PanelPalette.ink)
                .textSelection(.enabled)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(message, forType: .string)
            } label: {
                Text("复制").font(.system(size: 11)).padding(.horizontal, 6).frame(height: 22)
            }
            .buttonStyle(WorkbenchButton(ink: PanelPalette.muted, fill: PanelPalette.surface))
            DatabaseIconButton("xmark", "关闭错误提示") {
                session.dismissFailure()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(PanelPalette.error.opacity(0.14))
    }

    private func statusLine(_ message: String, icon: String, color: Color) -> some View {
        VStack(spacing: 0) {
            DatabaseRule()
            Label(message, systemImage: icon).font(.system(size: 11)).foregroundStyle(color)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).padding(.vertical, 6)
        }
    }
}
