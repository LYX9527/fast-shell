import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkbenchUI

struct MongoWorkbenchView: View {
    @Environment(\.locale) private var locale
    @Bindable var session: MongoWorkbenchSession

    @State private var importingPluginArchive = false
    @State private var showingInsertSheet = false
    @State private var editingRow: MongoDocumentRow?
    @State private var deletingRow: MongoDocumentRow?
    @State private var expandedDocIDs: Set<String> = []

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let err = session.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(PanelPalette.error)
                    Text(err).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
                    Spacer()
                    WorkbenchAction("关闭", compact: true) { session.errorMessage = nil }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(PanelPalette.error.opacity(0.08))
                Divider().overlay(PanelPalette.track)
            } else if let banner = session.statusBanner {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(PanelPalette.good)
                    Text(banner).font(.system(size: 11)).foregroundStyle(PanelPalette.ink)
                    Spacer()
                    WorkbenchAction("知道了", compact: true) { session.statusBanner = nil }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(PanelPalette.good.opacity(0.08))
                Divider().overlay(PanelPalette.track)
            }

            if !session.pluginStatus.isAvailable {
                MongoPluginInstallCard(
                    installing: session.installingPlugin,
                    onInstall: { Task { await session.installPlugin() } },
                    onImportArchive: { importingPluginArchive = true }
                )
            } else if !session.ready {
                ContentUnavailableView(
                    localized("MongoDB 未连接"),
                    systemImage: "cylinder.split.1x2.fill",
                    description: Text("点击右上角“连接”打开数据库与集合树、EJSON 查询、多阶段聚合管道与索引管理器。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    databaseSidebar
                        .frame(minWidth: 220, idealWidth: 256, maxWidth: 340)
                    mainWorkspace
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .task {
            await session.refreshPluginStatus()
        }
        .fileImporter(
            isPresented: $importingPluginArchive,
            allowedContentTypes: [.gzip, .archive, .folder, .item],
            onCompletion: { result in
                if case let .success(url) = result {
                    Task { await session.importPluginArchive(from: url) }
                }
            }
        )
        .sheet(isPresented: $showingInsertSheet) {
            MongoDocumentEditorSheet(
                title: localized("插入新文档 (\(session.selectedDatabase).\(session.selectedCollection ?? ""))"),
                initialJSON: "{\n  \n}",
                confirmLabel: "插入文档"
            ) { json in
                await session.insertDocument(jsonText: json)
            }
        }
        .sheet(item: $editingRow) { row in
            MongoDocumentEditorSheet(
                title: localized("编辑文档 _id: \(row.idDisplay)"),
                initialJSON: row.prettyJSON,
                confirmLabel: "保存修改"
            ) { json in
                await session.updateDocument(originalRow: row, updatedJSON: json)
            }
        }
        .sheet(item: $deletingRow) { row in
            WorkbenchConfirmSheet(
                title: localized("确认删除 MongoDB 文档？"),
                message: localized("即将从 \(session.selectedDatabase).\(session.selectedCollection ?? "") 中永久删除 _id 为 \(row.idDisplay) 的文档。"),
                confirmTitle: localized("确认删除"),
                destructive: true,
                onConfirm: {
                    deletingRow = nil
                    Task { await session.deleteDocument(row) }
                },
                onCancel: { deletingRow = nil }
            )
        }
    }

    private var databaseSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let st = session.serverStatus {
                HStack(spacing: 6) {
                    Text(verbatim: st.topology)
                        .font(.system(size: 9.5, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(PanelPalette.accent.opacity(0.15), in: Capsule())
                        .foregroundStyle(PanelPalette.accent)
                    if !st.version.isEmpty {
                        Text(verbatim: "v\(st.version)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(PanelPalette.muted)
                    }
                    Spacer()
                    WorkbenchAction("刷新", systemImage: "arrow.clockwise", compact: true) {
                        Task { await session.reloadDatabases(autoSelectFirstCollection: false) }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                Divider().overlay(PanelPalette.track)
            }

            WorkbenchField(
                label: localized("筛选库或集合"),
                text: $session.sidebarSearchText,
                placeholder: localized("筛选数据库 / 集合…")
            )
            .padding(8)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    let needle = session.sidebarSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    ForEach(session.databases) { db in
                        let colls = (session.collectionsByDB[db.name] ?? []).filter {
                            needle.isEmpty || db.name.lowercased().contains(needle) || $0.name.lowercased().contains(needle)
                        }
                        if needle.isEmpty || db.name.lowercased().contains(needle) || !colls.isEmpty {
                            databaseRow(db: db, collections: colls)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 10)
            }
        }
        .background(PanelPalette.raised)
    }

    @ViewBuilder
    private func databaseRow(db: MongoDatabaseSummary, collections: [MongoCollectionSummary]) -> some View {
        let isExpanded = session.expandedDatabases.contains(db.name)
        VStack(alignment: .leading, spacing: 2) {
            Button {
                session.selectedDatabase = db.name
                Task { await session.toggleDatabaseExpansion(db.name) }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(PanelPalette.muted)
                        .frame(width: 11)
                    Image(systemName: "cylinder.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(session.selectedDatabase == db.name ? PanelPalette.accent : PanelPalette.muted)
                    Text(verbatim: db.name)
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                    Spacer()
                    Text(verbatim: db.formattedSize)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                ForEach(collections) { coll in
                    let isSelected = session.selectedDatabase == db.name && session.selectedCollection == coll.name
                    Button {
                        Task { await session.selectCollection(db: db.name, collection: coll.name) }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: coll.type == "view" ? "eye" : "doc.on.doc")
                                .font(.system(size: 10))
                                .foregroundStyle(isSelected ? PanelPalette.accent : PanelPalette.muted)
                            Text(verbatim: coll.name)
                                .font(.system(size: 11))
                                .lineLimit(1)
                            Spacer()
                            Text(verbatim: "\(coll.count)")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(PanelPalette.muted)
                            Text(verbatim: coll.formattedStorageSize)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(PanelPalette.muted.opacity(0.85))
                        }
                        .padding(.leading, 20)
                        .padding(.trailing, 6)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(isSelected ? PanelPalette.accent.opacity(0.14) : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var mainWorkspace: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                WorkbenchSegmentedTabs(selection: $session.activeTab, items: MongoWorkbenchSession.WorkspaceTab.allCases) { tab in
                    localized(tab.titleResource)
                }
                Spacer()
                if let coll = session.selectedCollection {
                    Text(verbatim: "\(session.selectedDatabase).\(coll)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .onChange(of: session.activeTab) { _, tab in
                if tab == .indexes {
                    Task { await session.reloadIndexes() }
                }
            }
            Divider().overlay(PanelPalette.track)

            switch session.activeTab {
            case .documents:
                documentsWorkspace
            case .aggregation:
                MongoAggregationPipelineView(session: session)
            case .indexes:
                MongoIndexManagerView(session: session)
            case .command:
                MongoCommandConsoleView(session: session)
            }
        }
    }

    private var documentsWorkspace: some View {
        VStack(spacing: 0) {
            queryToolbar
            Divider().overlay(PanelPalette.track)

            if session.selectedCollection == nil {
                ContentUnavailableView(
                    localized("请选择左侧集合"),
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("选择任意集合以执行 EJSON 查询、树形或表格双视图浏览与内联编辑。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if session.documents.isEmpty && !session.busy {
                ContentUnavailableView(
                    localized("当前查询无匹配文档"),
                    systemImage: "tray",
                    description: Text("可调整上方 EJSON Filter 条件，或点击“+ 插入文档”写入新记录。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                switch session.documentViewMode {
                case .tree:
                    documentTreeList
                case .table:
                    flattenedTableGrid
                }
            }
        }
    }

    private var queryToolbar: some View {
        VStack(spacing: 7) {
            HStack(spacing: 8) {
                Text("Filter").font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                WorkbenchField(label: "Filter", text: $session.filterText, placeholder: "{ \"status\": \"active\" }")
                WorkbenchAction(session.busy ? "查询中…" : "查询", systemImage: "magnifyingglass", primary: true, compact: true) {
                    Task { await session.runFind(resetPaging: true) }
                }
                .disabled(session.selectedCollection == nil || session.busy)

                WorkbenchAction("重置", compact: true) {
                    session.filterText = "{}"
                    session.projectionText = "{}"
                    session.sortText = "{ \"_id\": -1 }"
                    Task { await session.runFind(resetPaging: true) }
                }
                .disabled(session.selectedCollection == nil)
            }

            HStack(spacing: 8) {
                Text("Project").font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                WorkbenchField(label: "Projection", text: $session.projectionText, placeholder: "{ \"field\": 1 }")
                Text("Sort").font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                WorkbenchField(label: "Sort", text: $session.sortText, placeholder: "{ \"_id\": -1 }")

                WorkbenchSegmentedTabs(selection: $session.documentViewMode, items: MongoWorkbenchSession.DocumentViewMode.allCases) { mode in
                    localized(mode.titleResource)
                }
                .fixedSize()

                WorkbenchAction("插入文档", systemImage: "plus", compact: true) {
                    showingInsertSheet = true
                }
                .disabled(session.selectedCollection == nil)

                if !session.documents.isEmpty, let coll = session.selectedCollection {
                    WorkbenchAction("送入联邦 SQL (DuckDB)", systemImage: "cylinder.split.1x2", compact: true) {
                        FederatedFileSQLCoordinator.shared.mountMongoJSONDocuments(
                            collectionName: coll,
                            displaySource: "MongoDB · \(session.selectedDatabase).\(coll)",
                            prettyJSONDocuments: session.documents.map(\.prettyJSON)
                        )
                    }
                }

                paginationControls
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(PanelPalette.raised.opacity(0.6))
    }

    private var paginationControls: some View {
        HStack(spacing: 5) {
            let start = session.totalCount == 0 ? 0 : Int64(session.pageSkip + 1)
            let end = min(Int64(session.pageSkip + session.documents.count), session.totalCount)
            Text(verbatim: "\(start)-\(end) / \(session.totalCount)")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(PanelPalette.muted)
            WorkbenchAction("上一页", compact: true) {
                Task { await session.previousPage() }
            }
            .disabled(session.pageSkip == 0 || session.busy)
            WorkbenchAction("下一页", compact: true) {
                Task { await session.nextPage() }
            }
            .disabled(Int64(session.pageSkip + session.pageLimit) >= session.totalCount || session.busy)
        }
    }

    private var documentTreeList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(session.documents) { row in
                    MongoDocumentTreeCard(
                        row: row,
                        isExpanded: expandedDocIDs.contains(row.id),
                        onToggleExpand: {
                            if expandedDocIDs.contains(row.id) { expandedDocIDs.remove(row.id) }
                            else { expandedDocIDs.insert(row.id) }
                        },
                        onEdit: { editingRow = row },
                        onCopy: {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(row.prettyJSON, forType: .string)
                        },
                        onDelete: { deletingRow = row }
                    )
                }
            }
            .padding(12)
        }
    }

    private var flattenedTableGrid: some View {
        ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(session.columns, id: \.self) { col in
                        Text(verbatim: col)
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(PanelPalette.muted)
                            .lineLimit(1)
                            .frame(width: col == "_id" ? 190 : 150, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                    }
                    Text("操作")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(PanelPalette.muted)
                        .frame(width: 110, alignment: .leading)
                        .padding(.horizontal, 8)
                }
                .background(PanelPalette.raised)
                Divider().overlay(PanelPalette.track)

                ForEach(session.documents) { row in
                    HStack(spacing: 0) {
                        ForEach(session.columns, id: \.self) { col in
                            Text(verbatim: row.flattenedCells[col] ?? "—")
                                .font(.system(size: 11, design: .monospaced))
                                .lineLimit(1)
                                .frame(width: col == "_id" ? 190 : 150, alignment: .leading)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                        }
                        HStack(spacing: 6) {
                            WorkbenchAction("编辑", compact: true) { editingRow = row }
                            WorkbenchAction("删除", destructive: true, compact: true) { deletingRow = row }
                        }
                        .frame(width: 110, alignment: .leading)
                        .padding(.horizontal, 8)
                    }
                    .background(session.selectedDocumentID == row.id ? PanelPalette.accent.opacity(0.1) : Color.clear)
                    .onTapGesture { session.selectedDocumentID = row.id }
                    Divider().overlay(PanelPalette.track.opacity(0.5))
                }
            }
        }
    }
}
