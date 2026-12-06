import SwiftUI

// MARK: - Collection Data Browser Tab

struct VectorCollectionBrowserView: View {
    @Environment(\.locale) private var locale
    @ObservedObject var session: VectorDBSessionModel
    let document: VectorDBDocument
    let collection: VectorCollectionDocument

    @State private var filterText: String
    @State private var resizedWidths: [Int: CGFloat] = [:]
    @State private var inserting = false
    @State private var confirmingDelete = false

    init(session: VectorDBSessionModel, document: VectorDBDocument, collection: VectorCollectionDocument) {
        self.session = session
        self.document = document
        self.collection = collection
        _filterText = State(initialValue: collection.request.filter)
    }

    private var detail: VectorCollectionDetail? {
        session.collectionDetails[VectorCollectionKey(database: document.database, name: collection.collection)]
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            DatabaseRule()
            filterBar
            DatabaseRule()
            content
            if let window = collection.result?.reachedBrowseWindow {
                Text("已到达 Elasticsearch 的 \(window) 条结果窗口。请缩小过滤范围以继续浏览。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.warning)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).padding(.vertical, 5)
            }
            if let preview = collection.result?.requestPreview {
                VectorRequestPreview(request: preview)
            }
        }
        .background(PanelPalette.listing)
        .sheet(isPresented: $inserting) {
            VectorInsertEntitySheet(engine: session.profile?.engine ?? .milvus, collection: collection.collection,
                                    database: document.database, detail: detail) { json in
                try await session.insertEntities(collection: collection.collection, in: document.database,
                                                 jsonText: json, refreshDocumentID: document.id)
            }
        }
        .alert("删除选中的 \(collection.selectedRows.count) 条记录？", isPresented: $confirmingDelete) {
            Button("删除", role: .destructive) { session.deleteSelectedRows(in: document.id) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将根据主键从 Collection「\(collection.collection)」中删除所选记录，操作不可撤销。")
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Label(collection.collection, systemImage: "square.stack.3d.up")
                .font(.system(size: 12, weight: .semibold)).lineLimit(1)
            if let detail {
                badge(detail.loadStateLabel(locale: locale), color: detail.isLoaded ? PanelPalette.good : PanelPalette.warning)
                if let count = detail.rowCount {
                    Text("\(count) 条").font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                }
            }
            if let result = collection.result {
                Text("本次 \(result.rows.count) 条 · \(result.latencyMs) ms")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            }
            Spacer(minLength: 4)
            WorkbenchAction("向量检索", compact: true) {
                session.createSearch(in: document.database, collection: collection.collection)
            }.disabled(session.operation != nil)
            WorkbenchAction("插入 JSON", compact: true) { inserting = true }
                .disabled(session.operation != nil)
            if canDelete(collection.selectedRows) {
                WorkbenchAction("删除选中 (\(collection.selectedRows.count))", compact: true) {
                    confirmingDelete = true
                }.disabled(session.operation != nil)
            }
            if session.profile?.engine.supportsLoadRelease == true, let detail {
                WorkbenchAction(detail.isLoaded ? "释放内存" : "加载到内存", compact: true) {
                    if detail.isLoaded { session.releaseCollection(collection.collection, in: document.database) }
                    else { session.loadCollection(collection.collection, in: document.database) }
                }.disabled(session.operation != nil)
            }
            DatabaseIconButton("arrow.clockwise", "刷新数据") {
                session.loadCollectionPage(documentID: document.id)
            }.disabled(session.operation != nil)
        }
        .padding(.horizontal, 9).frame(height: 36).background(PanelPalette.surface)
    }

    private var filterBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                filterField.frame(minWidth: 140)
                browseOptions.fixedSize()
                pagination.fixedSize()
            }
            VStack(alignment: .leading, spacing: 6) {
                filterField
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        browseOptions.fixedSize()
                        Spacer(minLength: 0)
                        pagination.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        browseOptions
                        pagination
                    }
                }
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 6).background(PanelPalette.surface)
        .disabled(session.operation != nil)
    }

    private var filterField: some View {
        WorkbenchField(label: WorkbenchLocalization.string("过滤条件", locale: locale), text: $filterText,
                       placeholder: WorkbenchLocalization.string((session.profile?.engine ?? .milvus).filterPlaceholder, locale: locale),
                       icon: "line.3.horizontal.decrease", onSubmit: applyFilter)
    }

    private var browseOptions: some View {
        HStack(spacing: 6) {
            WorkbenchDropdown(WorkbenchLocalization.string("每页条数", locale: locale), selection: Binding(
                get: { collection.request.limit },
                set: { limit in session.updateBrowseRequest(document.id, { $0.limit = limit }) }
            ), choices: [20, 50, 100, 200].map { ($0, WorkbenchLocalization.string("\($0) 条", locale: locale)) })
                .frame(minWidth: 58, maxWidth: 88)
            Toggle("向量列", isOn: Binding(
                get: { collection.request.includeVectors },
                set: { flag in session.updateBrowseRequest(document.id, { $0.includeVectors = flag }) }
            ))
            .toggleStyle(.checkbox).font(.system(size: 11)).fixedSize()
            .help("开启后会返回完整向量列，高维向量可能降低传输速度")
            WorkbenchAction("查询", primary: true, compact: true, action: applyFilter)
        }
    }

    private var pagination: some View {
        HStack(spacing: 2) {
            DatabaseIconButton("chevron.left", "上一页") { session.pageCollection(document.id, forward: false) }
                .disabled(collection.previousOffsets.isEmpty && collection.previousCursors.isEmpty)
            Text(collection.request.cursor != nil || collection.result?.nextCursor != nil
                 ? "第 \(collection.pageIndex) 页"
                 : "偏移 \(collection.request.offset)")
                .font(.system(size: 10, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                .lineLimit(1).frame(minWidth: 52)
            DatabaseIconButton("chevron.right", "下一页") { session.pageCollection(document.id, forward: true) }
                .disabled(collection.result?.hasMore != true)
        }
    }

    private var content: some View {
        VectorDBResultViews.collection(
            result: collection.result,
            rowOffset: collection.request.offset,
            isLoaded: detail?.isLoaded,
            operation: session.operation,
            resizedWidths: $resizedWidths,
            onSelectionChange: { rows in session.updateSelectedRows(rows, documentID: document.id) },
            onDeleteRows: { rows in
                session.updateSelectedRows(rows, documentID: document.id)
                if canDelete(rows) { confirmingDelete = true }
            },
            canDeleteRows: { canDelete($0) }
        )
    }

    private func canDelete(_ rows: [Int]) -> Bool {
        guard session.operation == nil, !rows.isEmpty, detail?.primaryKeyField != nil, let result = collection.result else { return false }
        return rows.allSatisfy { result.rows.indices.contains($0) && result.rows[$0].primaryKeyValue != nil }
    }

    private func applyFilter() {
        session.updateBrowseRequest(document.id, { $0.filter = filterText })
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
    }
}

// MARK: - Vector Similarity Search Tab

struct VectorSearchPaneView: View {
    @Environment(\.locale) private var locale
    @ObservedObject var session: VectorDBSessionModel
    let document: VectorDBDocument
    let search: VectorSearchDocument

    @State private var resizedWidths: [Int: CGFloat] = [:]

    private var availableCollections: [String] {
        session.collectionsByDatabase[document.database] ?? []
    }

    private var detail: VectorCollectionDetail? {
        guard !search.request.collection.isEmpty else { return nil }
        return session.collectionDetails[VectorCollectionKey(database: document.database, name: search.request.collection)]
    }

    private var vectorFields: [VectorFieldSchema] {
        detail?.vectorFields ?? []
    }

    private var selectedFieldSchema: VectorFieldSchema? {
        vectorFields.first(where: { $0.name == search.request.vectorField }) ?? vectorFields.first
    }

    private var inputDimCount: Int? {
        VectorInputParser.countDimensions(search.request.vectorText)
    }

    var body: some View {
        VSplitView {
            editorArea.frame(minHeight: 165, idealHeight: 245, maxHeight: .infinity)
            resultsArea.frame(minHeight: 130, idealHeight: 260, maxHeight: .infinity)
        }
    }

    private var editorArea: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text("Collection").fixedSize()
                    collectionPicker.frame(minWidth: 106, maxWidth: 220)
                    Text("向量字段").fixedSize()
                    fieldPicker.frame(minWidth: 106, maxWidth: 185)
                    metricBadge.fixedSize()
                    Spacer(minLength: 4)
                    searchOptions.fixedSize()
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Collection").lineLimit(1)
                            collectionPicker
                        }.frame(maxWidth: .infinity)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("向量字段").lineLimit(1)
                            fieldPicker
                        }.frame(maxWidth: .infinity)
                    }
                    HStack(spacing: 6) {
                        searchOptions.fixedSize()
                        Spacer(minLength: 0)
                        metricBadge
                    }
                }
            }
            .font(.system(size: 11))
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(PanelPalette.surface)

            DatabaseRule()

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    scalarFilter.frame(minWidth: 140)
                    searchActions.fixedSize()
                }
                VStack(alignment: .trailing, spacing: 6) {
                    scalarFilter
                    searchActions
                }
            }
            .font(.system(size: 11))
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(PanelPalette.surface)

            DatabaseRule()

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("查询向量（JSON 数组或逗号/空格分隔的浮点数）")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted).lineLimit(1)
                    Spacer(minLength: 4)
                    dimensionBadge.fixedSize()
                }.padding(.horizontal, 9).padding(.top, 6)

                TextEditor(text: Binding(
                    get: { search.request.vectorText },
                    set: { value in session.updateSearchRequest(document.id) { $0.vectorText = value } }
                ))
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 6).padding(.bottom, 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(PanelPalette.listing)
        }
        .disabled(session.operation != nil)
    }

    private var collectionPicker: some View {
        WorkbenchDropdown(WorkbenchLocalization.string("Collection", locale: locale), selection: Binding(
            get: { search.request.collection },
            set: { col in session.updateSearchRequest(document.id) { $0.collection = col } }
        ), choices: availableCollections.map { ($0, $0) })
    }

    private var fieldPicker: some View {
        WorkbenchDropdown(WorkbenchLocalization.string("向量字段", locale: locale), selection: Binding(
            get: { search.request.vectorField },
            set: { field in session.updateSearchRequest(document.id) { $0.vectorField = field } }
        ), choices: vectorFields.map { field in
            let dimLabel = field.dimension.map { " (\($0)D)" } ?? ""
            return (field.name, "\(field.name)\(dimLabel)")
        })
    }

    @ViewBuilder private var metricBadge: some View {
        if let field = selectedFieldSchema, let metric = detail?.metricType(for: field.name), !metric.isEmpty {
            Text(verbatim: metric).lineLimit(1)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(PanelPalette.accent)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 4))
        }
    }

    private var searchOptions: some View {
        HStack(spacing: 6) {
            Text("Top-K").foregroundStyle(PanelPalette.muted)
            WorkbenchDropdown(WorkbenchLocalization.string("Top-K", locale: locale), selection: Binding(
                get: { search.request.limit },
                set: { limit in session.updateSearchRequest(document.id) { $0.limit = limit } }
            ), choices: [5, 10, 20, 50, 100].map { ($0, "\($0)") })
                .frame(width: 62)
            Toggle("向量列", isOn: Binding(
                get: { search.request.includeVectors },
                set: { flag in session.updateSearchRequest(document.id) { $0.includeVectors = flag } }
            )).toggleStyle(.checkbox)
        }
    }

    private var scalarFilter: some View {
        WorkbenchField(label: WorkbenchLocalization.string("标量过滤条件", locale: locale), text: Binding(
            get: { search.request.filter },
            set: { value in session.updateSearchRequest(document.id) { $0.filter = value } }
        ), placeholder: WorkbenchLocalization.string((session.profile?.engine ?? .milvus).filterPlaceholder, locale: locale),
           icon: "line.3.horizontal.decrease")
    }

    private var searchActions: some View {
        HStack(spacing: 8) {
            if let expectedDim = selectedFieldSchema?.dimension {
                WorkbenchAction("随机 \(expectedDim)D 向量", compact: true) {
                    let generated = VectorInputParser.randomVector(dimension: expectedDim)
                    session.updateSearchRequest(document.id) { $0.vectorText = generated }
                }
                .help("生成单位归一化随机向量用于快速测试相似度检索")
            }
            WorkbenchAction("执行检索", primary: true, compact: true) {
                session.runSearch(document.id)
            }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(search.request.collection.isEmpty || search.request.vectorText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var resultsArea: some View {
        VectorDBResultViews.search(
            result: search.result,
            resizedWidths: $resizedWidths,
            onSelectionChange: { rows in session.updateSelectedRows(rows, documentID: document.id) }
        )
    }

    @ViewBuilder private var dimensionBadge: some View {
        let expected = selectedFieldSchema?.dimension
        if let actual = inputDimCount {
            let matched = expected == nil || expected == actual
            let text = expected.map { WorkbenchLocalization.string("已输入 \(actual) / \($0) 维", locale: locale) } ?? WorkbenchLocalization.string("已输入 \(actual) 维", locale: locale)
            Text(verbatim: text)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(matched ? PanelPalette.good : PanelPalette.warning)
        } else if let expected {
            Text(verbatim: WorkbenchLocalization.string("目标维度：\(expected)D", locale: locale))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(PanelPalette.muted)
        }
    }

}
