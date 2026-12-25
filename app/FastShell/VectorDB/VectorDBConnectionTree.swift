import SwiftUI

// MARK: - Sidebar Connection Tree Branches

struct VectorDBConnectionBranches: View {
    @Environment(\.locale) private var locale
    @ObservedObject var session: VectorDBSessionModel
    let showWorkspace: () -> Void
    let showInspector: () -> Void
    @State private var dropCandidate: (database: String, collection: String)?

    private var supportsDatabases: Bool { session.profile?.engine.supportsDatabases ?? true }
    private var supportsLoadRelease: Bool { session.profile?.engine.supportsLoadRelease ?? true }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 1) {
            if supportsDatabases {
                ForEach(session.databases, id: \.self) { db in
                    databaseRow(db)
                    if session.expandedDatabases.contains(db), let cols = session.collectionsByDatabase[db] {
                        if cols.isEmpty {
                            hint("暂无 Collection", depth: 2)
                        } else {
                            ForEach(cols, id: \.self) { col in
                                collectionRow(col, in: db, indent: 36)
                            }
                        }
                    }
                }
                if session.databases.isEmpty {
                    hint("没有可打开的数据库", depth: 1)
                }
            } else if let db = session.databases.first {
                let cols = session.collectionsByDatabase[db] ?? []
                if cols.isEmpty {
                    hint("暂无 Collection", depth: 1)
                } else {
                    ForEach(cols, id: \.self) { col in
                        collectionRow(col, in: db, indent: 22)
                    }
                }
            }
        }
        .disabled(session.operation != nil)
        .accessibilityElement(children: .contain).accessibilityLabel("向量库对象树")
        .workbenchConfirm(
            item: $dropCandidate,
            title: { _ in WorkbenchLocalization.string("删除 Collection？") },
            message: { target in
                WorkbenchLocalization.string("将永久删除数据库「\(target.database)」中的 Collection「\(target.collection)」及其全部向量数据。")
            },
            confirmTitle: { _ in WorkbenchLocalization.string("删除") },
            destructive: true,
            onConfirm: { target in
                session.dropCollection(target.collection, in: target.database)
            }
        )
    }

    private func databaseRow(_ name: String) -> some View {
        let expanded = session.expandedDatabases.contains(name)
        return HStack(spacing: 1) {
            Button {
                showWorkspace()
                session.toggleDatabase(name)
            } label: {
                chevron(expanded).frame(width: 14, height: 24)
            }
            .buttonStyle(WorkbenchButton(ink: PanelPalette.muted))
            .accessibilityLabel(expanded ? "收起数据库" : "展开数据库")
            Button {
                showWorkspace()
                session.chooseDatabase(name)
            } label: {
                treeLabel(name, icon: "cylinder", indent: 0, tint: PanelPalette.good)
            }
            .buttonStyle(WorkbenchButton(ink: PanelPalette.ink,
                                         fill: session.activeDatabase == name ? PanelPalette.selected : .clear))
            .help(name)
        }
        .padding(.leading, 18).padding(.trailing, 2)
        .workbenchContextMenu(name) {
            [
                WorkbenchPopupItem(WorkbenchLocalization.string("刷新 Collection 列表", locale: locale), icon: "arrow.clockwise") {
                    session.reloadCollections(in: name)
                },
                WorkbenchPopupItem(WorkbenchLocalization.string("新建向量检索", locale: locale), icon: "sparkle.magnifyingglass") {
                    showWorkspace()
                    session.createSearch(in: name)
                },
            ]
        }
    }

    private func collectionRow(_ name: String, in database: String, indent: CGFloat = 36) -> some View {
        let key = VectorCollectionKey(database: database, name: name)
        let selected = session.inspectedCollection == key
        let open: @MainActor @Sendable () -> Void = {
            showWorkspace()
            session.openCollection(name, in: database)
        }
        let inspect: @MainActor @Sendable () -> Void = {
            showWorkspace()
            showInspector()
            session.inspectCollection(name, in: database)
        }
        let detail = session.collectionDetails[key]
        return treeLabel(name, icon: "square.stack.3d.up", indent: indent, tint: PanelPalette.accent)
            .foregroundStyle(selected ? PanelPalette.ink : PanelPalette.muted)
            .background(selected ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
            .gesture(TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { value in
                switch value {
                case .first: open()
                case .second: inspect()
                }
            })
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { open() }
            .help("双击浏览「\(name)」数据")
            .workbenchContextMenu(name) {
                var items = [
                    WorkbenchPopupItem(WorkbenchLocalization.string("浏览数据", locale: locale), icon: "tablecells", action: open),
                    WorkbenchPopupItem(WorkbenchLocalization.string("新建向量检索", locale: locale), icon: "sparkle.magnifyingglass") {
                        showWorkspace()
                        session.createSearch(in: database, collection: name)
                    },
                    WorkbenchPopupItem(WorkbenchLocalization.string("查看 Schema 与索引", locale: locale), icon: "list.bullet", action: inspect),
                    WorkbenchPopupItem(WorkbenchLocalization.string("刷新元数据", locale: locale), icon: "arrow.clockwise") {
                        showInspector()
                        session.inspectCollection(name, in: database, forceRefresh: true)
                    },
                ]
                if supportsLoadRelease {
                    if detail?.isLoaded == true {
                        items.append(WorkbenchPopupItem(WorkbenchLocalization.string("释放内存", locale: locale), icon: "eject", separator: true) {
                            session.releaseCollection(name, in: database)
                        })
                    } else {
                        items.append(WorkbenchPopupItem(WorkbenchLocalization.string("加载到内存", locale: locale), icon: "arrow.down.circle", separator: true) {
                            session.loadCollection(name, in: database)
                        })
                    }
                }
                items.append(WorkbenchPopupItem(WorkbenchLocalization.string("删除 Collection…", locale: locale), icon: "trash", destructive: true, separator: true) {
                    dropCandidate = (database, name)
                })
                return items
            }
    }

    private func chevron(_ open: Bool) -> some View {
        Image(systemName: open ? "chevron.down" : "chevron.right")
            .font(.system(size: 8, weight: .semibold)).frame(width: 10)
    }

    private func treeLabel(_ title: String, icon: String, indent: CGFloat, tint: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).foregroundStyle(tint).frame(width: 14).accessibilityHidden(true)
            Text(verbatim: title).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 2)
        }.padding(.leading, indent).padding(.trailing, 4).frame(height: 24).contentShape(Rectangle())
    }

    private func hint(_ title: LocalizedStringResource, depth: Int) -> some View {
        Text(title).font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
            .padding(.leading, CGFloat(17 + depth * 12)).padding(.vertical, 3)
    }
}
