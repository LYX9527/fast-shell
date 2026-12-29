import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchCore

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
    @ObservedObject private var savedQueriesStore = DatabaseSavedQueriesStore.shared
    @State private var folded: Set<Folder> = []
    @State private var unfoldedExtras: Set<ExtraFolder> = []
    @State private var objectFilter: [String: String] = [:]

    private struct Folder: Hashable { let database: String; let views: Bool }
    private struct ExtraFolder: Hashable { let database: String; let kind: String }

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
                        savedQueriesFolder(name)
                        extendedObjectsFolder(name)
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
                    WorkbenchPopupItem(WorkbenchLocalization.string("新建表", locale: locale), icon: "tablecells", enabled: session.branches[name] != nil && session.canRunAdminOperations && !sqliteLocked) {
                        showWorkspace()
                        session.openCreateTableDesigner(in: name)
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
                        WorkbenchLocalization.string("新建表", locale: locale),
                        icon: "plus",
                        enabled: session.canRunAdminOperations && !sqliteLocked
                    ) {
                        showWorkspace()
                        session.openCreateTableDesigner(in: database)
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
                let canMutate = session.canRunAdminOperations && !session.isClientReadOnlyLocked && !(eng == .sqlite && !session.sqliteReadWrite)
                var items: [WorkbenchPopupItem] = [
                    WorkbenchPopupItem(WorkbenchLocalization.string("打开数据", locale: locale), icon: "tablecells", action: open),
                    WorkbenchPopupItem(WorkbenchLocalization.string("查看列结构", locale: locale), icon: "list.bullet", action: inspect),
                    WorkbenchPopupItem(WorkbenchLocalization.string("查看 DDL", locale: locale), icon: "doc.text", action: inspectDDL)
                ]
                if !item.isView {
                    items.append(WorkbenchPopupItem(
                        WorkbenchLocalization.string("设计表结构（字段/索引/外键）", locale: locale),
                        icon: "slider.horizontal.3"
                    ) {
                        showWorkspace()
                        session.openTableStructure(item, in: database)
                    })
                }
                items.append(WorkbenchPopupItem(
                    WorkbenchLocalization.string("流式导出数据…", locale: locale),
                    icon: "square.and.arrow.up",
                    separator: true
                ) {
                    showWorkspace()
                    session.activeTransferModal = .exportTable(database: database, schema: item.schema, table: item.name)
                })
                if !item.isView {
                    items.append(WorkbenchPopupItem(
                        WorkbenchLocalization.string("导入 CSV / JSON…", locale: locale),
                        icon: "square.and.arrow.down",
                        enabled: canMutate
                    ) {
                        showWorkspace()
                        session.activeTransferModal = .importTable(database: database, schema: item.schema, table: item.name)
                    })
                }
                if !item.isView {
                    items.append(WorkbenchPopupItem(
                        WorkbenchLocalization.string("新增字段", locale: locale),
                        icon: "plus",
                        enabled: canMutate,
                        separator: true
                    ) {
                        showWorkspace()
                        session.openTableStructure(item, in: database, appendNewColumn: true)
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

    @ViewBuilder private func savedQueriesFolder(_ database: String) -> some View {
        let queries = savedQueriesStore.savedQueries.filter { item in
            if let cid = item.connectionID, cid != session.profile?.id { return false }
            if !item.database.isEmpty && item.database != database { return false }
            return true
        }
        let key = ExtraFolder(database: database, kind: "queries")
        let open = unfoldedExtras.contains(key)
        Button {
            if unfoldedExtras.remove(key) == nil { unfoldedExtras.insert(key) }
        } label: {
            HStack(spacing: 5) {
                chevron(open)
                Image(systemName: "bookmark").foregroundStyle(PanelPalette.copper).frame(width: 14)
                Text("查询 (Queries)").lineLimit(1)
                Spacer(minLength: 2)
                Text("\(queries.count)").font(.system(size: 9, design: .monospaced)).foregroundStyle(PanelPalette.muted)
            }.padding(.leading, 33).padding(.trailing, 6).frame(height: 24).contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchButton(ink: PanelPalette.muted))
        .workbenchContextMenu(WorkbenchLocalization.string("查询 (Queries)", locale: locale)) {
            [
                WorkbenchPopupItem(WorkbenchLocalization.string("新建查询", locale: locale), icon: "plus") {
                    showWorkspace()
                    session.createQuery(in: database)
                },
                WorkbenchPopupItem(WorkbenchLocalization.string("管理全部已存查询与历史…", locale: locale), icon: "clock.arrow.circlepath") {
                    session.showSavedQueriesSheet = true
                }
            ]
        }
        if open {
            if queries.isEmpty {
                hint("暂无已存查询（在查询页按 ⌘S 保存）", depth: 3)
            } else {
                ForEach(queries) { sq in
                    Button {
                        showWorkspace()
                        session.openSQLInQueryTab(sq.sql, title: sq.title, savedQueryID: sq.id, in: database, createNew: true)
                    } label: {
                        treeLabel(sq.title, icon: "chevron.left.forwardslash.chevron.right", indent: 47, tint: PanelPalette.copper)
                    }
                    .buttonStyle(WorkbenchButton(ink: PanelPalette.muted))
                    .workbenchContextMenu(sq.title) {
                        [
                            WorkbenchPopupItem(WorkbenchLocalization.string("打开查询", locale: locale), icon: "play") {
                                showWorkspace()
                                session.openSQLInQueryTab(sq.sql, title: sq.title, savedQueryID: sq.id, in: database, createNew: true)
                            },
                            WorkbenchPopupItem(WorkbenchLocalization.string("删除已存查询", locale: locale), icon: "trash", destructive: true) {
                                savedQueriesStore.deleteSavedQuery(sq.id)
                            }
                        ]
                    }
                }
            }
        }
    }

    @ViewBuilder private func extendedObjectsFolder(_ database: String) -> some View {
        let key = ExtraFolder(database: database, kind: "extended")
        let open = unfoldedExtras.contains(key)
        let objects = session.extendedObjectsByDB[database] ?? []
        let loading = session.loadingExtendedObjectsDBs.contains(database)
        Button {
            if unfoldedExtras.remove(key) == nil {
                unfoldedExtras.insert(key)
                if session.extendedObjectsByDB[database] == nil {
                    session.loadExtendedObjects(in: database)
                }
            }
        } label: {
            HStack(spacing: 5) {
                chevron(open)
                Image(systemName: "function").foregroundStyle(PanelPalette.accent).frame(width: 14)
                Text("函数 / 触发器 / 序列 / 物化视图").lineLimit(1)
                Spacer(minLength: 2)
                if session.extendedObjectsByDB[database] != nil {
                    Text("\(objects.count)").font(.system(size: 9, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                }
            }.padding(.leading, 33).padding(.trailing, 6).frame(height: 24).contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchButton(ink: PanelPalette.muted))
        .workbenchContextMenu(WorkbenchLocalization.string("扩展对象", locale: locale)) {
            [
                WorkbenchPopupItem(WorkbenchLocalization.string("刷新扩展对象", locale: locale), icon: "arrow.clockwise") {
                    session.loadExtendedObjects(in: database)
                }
            ]
        }
        if open {
            if loading && objects.isEmpty {
                hint("正在读取函数、过程、触发器、序列与物化视图…", depth: 3)
            } else if objects.isEmpty {
                hint("当前库未定义函数、触发器、序列或物化视图", depth: 3)
            } else {
                ForEach(objects) { extObj in
                    let icon: String = switch extObj.kind {
                    case "function", "procedure": "function"
                    case "trigger": "bolt.horizontal"
                    case "sequence": "number.square"
                    case "matview": "square.stack.3d.up"
                    default: "cube"
                    }
                    Button {
                        showWorkspace()
                        let ddl = extObj.definition.isEmpty ? "-- \(extObj.kind.uppercased()) \(extObj.name)\n-- \(extObj.detail)" : extObj.definition
                        session.openSQLInQueryTab(ddl, title: "\(extObj.name) (\(extObj.kind))", in: database, createNew: true)
                    } label: {
                        treeLabel("\(extObj.name) · \(extObj.kind)", icon: icon, indent: 47, tint: PanelPalette.accent)
                    }
                    .buttonStyle(WorkbenchButton(ink: PanelPalette.muted))
                    .help(extObj.detail.isEmpty ? extObj.name : "\(extObj.name) — \(extObj.detail)")
                    .workbenchContextMenu(extObj.name) {
                        var menu: [WorkbenchPopupItem] = [
                            WorkbenchPopupItem(WorkbenchLocalization.string("在查询页查看定义 DDL", locale: locale), icon: "doc.text") {
                                showWorkspace()
                                let ddl = extObj.definition.isEmpty ? "-- \(extObj.kind.uppercased()) \(extObj.name)" : extObj.definition
                                session.openSQLInQueryTab(ddl, title: "\(extObj.name) (\(extObj.kind))", in: database, createNew: true)
                            }
                        ]
                        if extObj.kind == "matview" {
                            menu.append(WorkbenchPopupItem(
                                WorkbenchLocalization.string("刷新物化视图 (REFRESH)", locale: locale),
                                icon: "arrow.clockwise",
                                enabled: !session.isClientReadOnlyLocked
                            ) {
                                session.loadExtendedObjects(in: database, refreshMatView: extObj.name)
                            })
                        }
                        return menu
                    }
                }
            }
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

struct DatabaseMultiQueryResultsView: View {
    @ObservedObject var session: DatabaseSessionModel
    let documentID: UUID
    let database: String
    let query: DatabaseQueryDocument
    var smartEntityActions: ((String) -> [WorkbenchPopupItem])? = nil
    @State private var resizedWidths: [UUID: [Int: CGFloat]] = [:]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if !query.executionMessages.isEmpty || query.statementResults.count > 1 {
                    subTabChip("消息 (\(query.executionMessages.count))", active: query.activeSubTab == -1) {
                        session.setQueryActiveSubTab(-1, document: documentID)
                    }
                }
                ForEach(Array(query.statementResults.enumerated()), id: \.element.id) { idx, stmt in
                    subTabChip("结果 \(idx + 1) (\(stmt.result.rows.count))", active: query.activeSubTab == idx) {
                        session.setQueryActiveSubTab(idx, document: documentID)
                    }
                }
                if query.statementResults.isEmpty && query.executionMessages.isEmpty {
                    Text("查询结果").fontWeight(.semibold)
                }
                Spacer(minLength: 4)
                if query.activeSubTab >= 0, query.statementResults.indices.contains(query.activeSubTab) {
                    let activeStmt = query.statementResults[query.activeSubTab]
                    Text("\(activeStmt.durationMs) ms")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted)
                    if activeStmt.canLoadMore {
                        WorkbenchAction("继续加载 1000 行", compact: true) {
                            session.loadMoreQueryRows(documentID: documentID, resultIndex: query.activeSubTab)
                        }
                        .disabled(session.operation != nil)
                    }
                    WorkbenchAction("流式导出…", compact: true) {
                        session.activeTransferModal = .exportSQL(database: database, sql: activeStmt.sql)
                    }
                    .disabled(session.operation != nil)
                    if !activeStmt.result.columns.isEmpty {
                        WorkbenchAction("送入联邦 SQL (DuckDB)", systemImage: "cylinder.split.1x2", compact: true) {
                            let profName = session.profile?.name ?? database
                            let hint = query.customTitle ?? "query_\(query.activeSubTab + 1)"
                            FederatedFileSQLCoordinator.shared.mountDatabaseResult(
                                nameHint: hint,
                                displaySource: "\(profName) · \(database)",
                                result: activeStmt.result
                            )
                        }
                    }
                }
            }
            .font(.system(size: 11))
            .padding(.horizontal, 9)
            .frame(height: 30)

            DatabaseRule()

            if query.activeSubTab == -1 && !query.executionMessages.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(query.executionMessages) { msg in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Image(systemName: msg.isError ? "xmark.octagon.fill" : "checkmark.circle.fill")
                                        .foregroundStyle(msg.isError ? PanelPalette.error : PanelPalette.good)
                                    Text("#\(msg.index) · \(msg.summary)")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(msg.isError ? PanelPalette.error : PanelPalette.ink)
                                    Spacer()
                                    Text("\(msg.durationMs) ms")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(PanelPalette.muted)
                                }
                                Text(verbatim: msg.sql)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(PanelPalette.muted)
                                    .lineLimit(2)
                            }
                            .padding(8)
                            .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                    .padding(10)
                }
            } else if query.activeSubTab >= 0, query.statementResults.indices.contains(query.activeSubTab) {
                let activeStmt = query.statementResults[query.activeSubTab]
                let widthBinding = Binding<[Int: CGFloat]>(
                    get: { resizedWidths[activeStmt.id] ?? [:] },
                    set: { resizedWidths[activeStmt.id] = $0 }
                )
                DatabaseDataGrid(
                    result: activeStmt.result,
                    engine: session.profile?.engine,
                    onInspectCell: { inspected, forceOpen in
                        session.inspectedCell = inspected
                        if forceOpen { session.showValueInspector = true }
                    },
                    smartEntityActions: smartEntityActions,
                    allowsLocalEdits: true,
                    executedQuerySQL: activeStmt.sql,
                    onApplyQueryResultSQL: { statements, onSuccess in
                        session.applyQueryResultInlineUpdates(
                            statements: statements,
                            database: database,
                            documentID: documentID,
                            rerunSQL: query.executedSQL ?? activeStmt.sql,
                            onSuccess: onSuccess
                        )
                    },
                    resizedWidths: widthBinding
                )
            } else {
                Text("运行 SQL（支持分号分隔的多条语句顺序执行）后在此查看结果。")
                    .font(.system(size: 12))
                    .foregroundStyle(PanelPalette.muted)
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(PanelPalette.listing)
    }

    private func subTabChip(_ title: LocalizedStringResource, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 8)
                .frame(height: 22)
        }
        .buttonStyle(WorkbenchButton(
            ink: active ? PanelPalette.accent : PanelPalette.muted,
            fill: active ? PanelPalette.selected : .clear
        ))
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
                if let result, !result.columns.isEmpty {
                    WorkbenchAction("送入联邦 SQL (DuckDB)", systemImage: "cylinder.split.1x2", compact: true) {
                        FederatedFileSQLCoordinator.shared.mountDatabaseResult(
                            nameHint: "query_result",
                            displaySource: "SQL Query Result",
                            result: result
                        )
                    }
                }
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
