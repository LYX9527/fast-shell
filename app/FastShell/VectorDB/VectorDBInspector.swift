import SwiftUI

// MARK: - Right-Side Inspector

struct VectorDBInspector: View {
    @Environment(\.locale) private var locale
    private enum Mode: Hashable { case schema, indexes, entity, json }

    @ObservedObject var session: VectorDBSessionModel
    @State private var mode: Mode = .schema

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: session.inspectedDetail == nil ? "cube.transparent" : "sidebar.right")
                    .foregroundStyle(PanelPalette.accent)
                Text(session.inspectedDetail == nil ? "连接信息" : "Collection 详情")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if let key = session.inspectedCollection {
                    DatabaseIconButton("arrow.clockwise", "刷新元数据") {
                        session.inspectCollection(key.name, in: key.database, forceRefresh: true)
                    }.disabled(session.operation != nil)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).frame(height: 36)
            DatabaseRule()
            if let detail = session.inspectedDetail {
                collectionHeader(detail)
                DatabaseRule()
                switch mode {
                case .schema: schemaBody(detail)
                case .indexes: indexBody(detail)
                case .entity: entityBody
                case .json: rawJSONBody(detail)
                }
            } else {
                connectionDetails
            }
        }
        .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .onChange(of: session.selectedEntity?.id) { _, newID in
            if newID != nil { mode = .entity }
        }
        .onChange(of: session.inspectedCollection) { _, _ in
            if mode == .entity { mode = .schema }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func collectionHeader(_ detail: VectorCollectionDetail) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(verbatim: detail.name).font(.system(size: 13, weight: .semibold)).lineLimit(2).help(detail.name)
                Spacer()
                Text(verbatim: detail.loadStateLabel(locale: locale))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(detail.isLoaded ? PanelPalette.good : PanelPalette.warning)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background((detail.isLoaded ? PanelPalette.good : PanelPalette.warning).opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 3))
            }
            HStack(spacing: 10) {
                if let count = detail.rowCount {
                    Text("\(count) 条").font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                }
                if let shards = detail.shardsNum {
                    Text("\(shards) 分片").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
                if detail.enableDynamicField {
                    Text("动态字段").font(.system(size: 10)).foregroundStyle(PanelPalette.accent)
                }
            }
            if !detail.description.isEmpty {
                Text(verbatim: detail.description).font(.system(size: 11)).foregroundStyle(PanelPalette.muted).lineLimit(3)
            }
            HStack(spacing: 4) {
                tabButton("字段", active: mode == .schema) { mode = .schema }
                tabButton("索引", active: mode == .indexes) { mode = .indexes }
                tabButton("记录", active: mode == .entity) { mode = .entity }
                tabButton("JSON", active: mode == .json) { mode = .json }
            }
        }.padding(9)
    }

    private func schemaBody(_ detail: VectorCollectionDetail) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(detail.fields.indices, id: \.self) { index in
                    let field = detail.fields[index]
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(verbatim: field.name)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            Spacer(minLength: 2)
                            if field.isPrimary {
                                pill(field.autoID ? "PK · AUTO" : "PK", color: PanelPalette.good)
                            }
                            if let dim = field.dimension {
                                pill("\(dim)D", color: PanelPalette.accent)
                            }
                        }
                        HStack(spacing: 6) {
                            Text(verbatim: field.dataType)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(field.isVector ? PanelPalette.accent : PanelPalette.muted)
                            if let maxLen = field.maxLength {
                                Text("max=\(maxLen)").font(.system(size: 10, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                            }
                        }
                        if !field.description.isEmpty {
                            Text(verbatim: field.description).font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                        }
                    }
                    .padding(.horizontal, 9).padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(index.isMultiple(of: 2) ? PanelPalette.listing : PanelPalette.surface)
                }
            }
        }.background(PanelPalette.listing)
    }

    private func indexBody(_ detail: VectorCollectionDetail) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if detail.indexes.isEmpty {
                    Text("未检测到索引信息。").font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                } else {
                    ForEach(detail.indexes) { idx in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(verbatim: idx.fieldName.isEmpty ? idx.indexName : idx.fieldName)
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                Spacer()
                                if !idx.metricType.isEmpty { pill(idx.metricType, color: PanelPalette.accent) }
                            }
                            if !idx.indexType.isEmpty {
                                Text("索引类型：\(idx.indexType)").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                            }
                            if !idx.indexName.isEmpty {
                                Text("索引名：\(idx.indexName)").font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                            }
                            ForEach(idx.params.keys.sorted(), id: \.self) { key in
                                Text("\(key): \(idx.params[key] ?? "")")
                                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                            }
                        }
                        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 5))
                    }
                }
                if !detail.partitions.isEmpty {
                    Text("分区（\(detail.partitions.count)）").font(.system(size: 11, weight: .semibold)).foregroundStyle(PanelPalette.muted)
                    ForEach(detail.partitions, id: \.self) { part in
                        Label(part, systemImage: "square.split.2x2")
                            .font(.system(size: 11, design: .monospaced))
                    }
                }
            }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
        }.background(PanelPalette.listing)
    }

    @ViewBuilder private var entityBody: some View {
        if let entity = session.selectedEntity {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let key = session.inspectedCollection {
                        WorkbenchAction("以此向量搜相似 (Find Similar)", primary: true, compact: true) {
                            session.findSimilar(from: entity, in: key.database, collection: key.name)
                        }
                        .disabled(session.operation != nil)
                    }
                    if let distance = entity.distance {
                        HStack {
                            Text("相似度 / 距离").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                            Spacer()
                            Text(verbatim: String(format: "%.6f", distance))
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(PanelPalette.good)
                        }
                    }
                    Text(verbatim: entity.rawJSON)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.padding(9)
            }.background(PanelPalette.listing)
        } else {
            Text("在数据或检索结果表格中选中一行，即可在此查看完整 Payload 与向量 JSON。")
                .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                .padding(9).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(PanelPalette.listing)
        }
    }

    private func rawJSONBody(_ detail: VectorCollectionDetail) -> some View {
        ScrollView {
            Text(verbatim: detail.rawJSON)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
        }.background(PanelPalette.listing)
    }

    private var connectionDetails: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                if let profile = session.profile {
                    info("引擎", profile.engine.title)
                    info("名称", profile.name)
                    info("地址", profile.address)
                    info("协议", profile.scheme.title(for: profile.engine))
                    if !profile.username.isEmpty { info("用户名", profile.username) }
                    if let db = session.databaseTitle { info("当前数据库", db) }
                    if session.connected {
                        Text("点击左侧 Collection 查看字段 Schema、向量维度和索引详情。")
                            .font(.system(size: 12)).foregroundStyle(PanelPalette.muted).padding(.top, 4)
                    }
                }
            }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func info(_ label: LocalizedStringResource, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            Text(verbatim: value).font(.system(size: 12)).textSelection(.enabled)
        }
    }

    private func pill(_ text: String, color: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 9, weight: .medium, design: .monospaced))
            .foregroundStyle(color)
            .fixedSize()
            .padding(.horizontal, 4).padding(.vertical, 2)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
    }

    private func tabButton(_ title: LocalizedStringResource, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: .medium)).lineLimit(1)
                .padding(.horizontal, 7).frame(height: 24).contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchButton(ink: active ? PanelPalette.ink : PanelPalette.muted,
                                     fill: active ? PanelPalette.selected : .clear))
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}
