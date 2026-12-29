import SwiftUI
import WorkbenchUI

struct MongoAggregationPipelineView: View {
    @Environment(\.locale) private var locale
    @Bindable var session: MongoWorkbenchSession
    @State private var newOperator: String = "$match"
    @State private var expandedSampleStageIndices: Set<Int> = []

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    WorkbenchDropdown(
                        localized("聚合阶段算子"),
                        selection: $newOperator,
                        choices: MongoAggregateStageDraft.supportedOperators.map { ($0, $0) }
                    )
                    .frame(width: 130)

                    WorkbenchAction("添加阶段", systemImage: "plus", compact: true) {
                        session.pipelineStages.append(
                            MongoAggregateStageDraft(
                                operatorName: newOperator,
                                bodyJSON: MongoAggregateStageDraft.template(for: newOperator)
                            )
                        )
                    }

                    Spacer()

                    WorkbenchAction(
                        session.runningAggregation ? "执行中…" : "运行管道",
                        systemImage: "play.fill",
                        primary: true,
                        compact: true
                    ) {
                        Task { await session.runAggregation() }
                    }
                    .disabled(session.selectedCollection == nil || session.runningAggregation)
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        let activeIDs = session.pipelineStages.filter(\.enabled).map(\.id)
                        ForEach($session.pipelineStages) { $stage in
                            let metric: MongoAggregateStageMetric? = {
                                guard stage.enabled, let activeIndex = activeIDs.firstIndex(of: stage.id) else { return nil }
                                return session.stageMetrics.first(where: { $0.index == activeIndex })
                            }()
                            stageCard(stage: $stage, metric: metric)
                        }
                    }
                    .padding(12)
                }
            }
            .frame(minWidth: 320, idealWidth: 400)

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("管道输出结果 (\(session.aggregateDocuments.count) 条)")
                        .font(.system(size: 11.5, weight: .semibold))
                    Spacer()
                    if !session.aggregateDocuments.isEmpty {
                        let coll = session.selectedCollection ?? "agg"
                        WorkbenchAction("送入联邦 SQL (DuckDB)", systemImage: "cylinder.split.1x2", compact: true) {
                            FederatedFileSQLCoordinator.shared.mountMongoJSONDocuments(
                                collectionName: "\(coll)_agg",
                                displaySource: "MongoDB Agg · \(session.selectedDatabase).\(coll)",
                                prettyJSONDocuments: session.aggregateDocuments.map(\.prettyJSON)
                            )
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider().overlay(PanelPalette.track)

                if session.aggregateDocuments.isEmpty {
                    ContentUnavailableView(
                        localized("尚无聚合结果"),
                        systemImage: "slider.horizontal.below.square.filled.and.square",
                        description: Text("编排左侧 $match / $group / $lookup 等阶段并点击“运行管道”，即可实时查看每个阶段的输出行数与最终结果。")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(session.aggregateDocuments) { doc in
                                Text(verbatim: doc.prettyJSON)
                                    .font(.system(size: 11, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(9)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7)
                                            .fill(PanelPalette.raised)
                                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(PanelPalette.border, lineWidth: 1))
                                    )
                            }
                        }
                        .padding(12)
                    }
                }
            }
            .frame(minWidth: 280)
        }
    }

    @ViewBuilder
    private func stageCard(stage: Binding<MongoAggregateStageDraft>, metric: MongoAggregateStageMetric?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                WorkbenchTogglePill(title: "启用", isOn: stage.enabled)
                WorkbenchDropdown(
                    localized("算子"),
                    selection: stage.operatorName,
                    choices: MongoAggregateStageDraft.supportedOperators.map { ($0, $0) }
                )
                .frame(width: 120)

                if let metric {
                    Text("输出 \(metric.count) 条 · \(metric.durationMs) ms")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(PanelPalette.good.opacity(0.15), in: Capsule())
                        .foregroundStyle(PanelPalette.good)
                }
                Spacer()
                WorkbenchAction("移除", destructive: true, compact: true) {
                    session.pipelineStages.removeAll { $0.id == stage.wrappedValue.id }
                }
            }

            TextEditor(text: stage.bodyJSON)
                .font(.system(size: 11, design: .monospaced))
                .scrollContentBackground(.hidden)
                .frame(height: 82)
                .padding(6)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(PanelPalette.surface)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.border, lineWidth: 1))
                )

            if let metric, !metric.samplePrettyJSONs.isEmpty {
                let sampleOpen = expandedSampleStageIndices.contains(metric.index)
                Button {
                    if sampleOpen { expandedSampleStageIndices.remove(metric.index) }
                    else { expandedSampleStageIndices.insert(metric.index) }
                } label: {
                    Text(sampleOpen ? "收起本阶段样本预览" : "查看本阶段前 \(metric.samplePrettyJSONs.count) 条中间样本…")
                        .font(.system(size: 10.5))
                        .foregroundStyle(PanelPalette.accent)
                }
                .buttonStyle(.plain)

                if sampleOpen {
                    ForEach(Array(metric.samplePrettyJSONs.enumerated()), id: \.offset) { _, sample in
                        Text(verbatim: sample)
                            .font(.system(size: 10, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 5).fill(PanelPalette.surface))
                    }
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(PanelPalette.raised)
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(PanelPalette.border, lineWidth: 1))
        )
    }
}

struct MongoIndexManagerView: View {
    @Bindable var session: MongoWorkbenchSession
    @State private var showingCreateSheet = false
    @State private var droppingIndexName: String?
    @State private var newKeysJSON = "{ \"createdAt\": -1 }"
    @State private var newIndexName = ""
    @State private var newUnique = false
    @State private var newSparse = false
    @State private var newTTLText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("集合索引 (\(session.indexes.count))").font(.system(size: 12, weight: .semibold))
                Spacer()
                WorkbenchAction("刷新", systemImage: "arrow.clockwise", compact: true) {
                    Task { await session.reloadIndexes() }
                }
                WorkbenchAction("新建索引", systemImage: "plus", primary: true, compact: true) {
                    showingCreateSheet = true
                }
                .disabled(session.selectedCollection == nil)
            }
            .padding(12)
            Divider().overlay(PanelPalette.track)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(session.indexes) { idx in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(verbatim: idx.name)
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    if idx.unique {
                                        Text("UNIQUE").font(.system(size: 9, weight: .bold))
                                            .padding(.horizontal, 5).padding(.vertical, 1)
                                            .background(PanelPalette.accent.opacity(0.16), in: Capsule())
                                            .foregroundStyle(PanelPalette.accent)
                                    }
                                    if idx.sparse {
                                        Text("SPARSE").font(.system(size: 9, weight: .bold))
                                            .padding(.horizontal, 5).padding(.vertical, 1)
                                            .background(PanelPalette.track, in: Capsule())
                                    }
                                    if let ttl = idx.expireAfterSeconds {
                                        Text(verbatim: "TTL \(ttl)s").font(.system(size: 9, weight: .bold))
                                            .padding(.horizontal, 5).padding(.vertical, 1)
                                            .background(PanelPalette.warning.opacity(0.16), in: Capsule())
                                            .foregroundStyle(PanelPalette.warning)
                                    }
                                }
                                Text(verbatim: idx.keyJSON)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(PanelPalette.muted)
                                    .textSelection(.enabled)
                            }
                            Spacer()
                            if idx.name != "_id_" {
                                WorkbenchAction("删除索引", destructive: true, compact: true) {
                                    droppingIndexName = idx.name
                                }
                            }
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 7).fill(PanelPalette.raised))
                    }
                }
                .padding(12)
            }
        }
        .sheet(isPresented: $showingCreateSheet) {
            VStack(alignment: .leading, spacing: 10) {
                Text("新建 MongoDB 索引").font(.system(size: 14, weight: .semibold))
                WorkbenchField(label: "Keys", text: $newKeysJSON, placeholder: "{ \"email\": 1 }")
                WorkbenchField(label: "Name", text: $newIndexName, placeholder: "索引名称（可选，留空自动生成）")
                HStack(spacing: 10) {
                    WorkbenchTogglePill(title: "唯一索引 (Unique)", isOn: $newUnique)
                    WorkbenchTogglePill(title: "稀疏索引 (Sparse)", isOn: $newSparse)
                }
                WorkbenchField(label: "TTL", text: $newTTLText, placeholder: "TTL 过期秒数（可选，如 86400）")
                WorkbenchFormActions {
                    WorkbenchAction("取消", shortcut: .cancelAction) { showingCreateSheet = false }
                    WorkbenchAction("创建索引", primary: true, shortcut: .defaultAction) {
                        let ttl = Int64(newTTLText.trimmingCharacters(in: .whitespaces))
                        Task {
                            let ok = await session.createIndex(
                                keysJSON: newKeysJSON,
                                name: newIndexName,
                                unique: newUnique,
                                sparse: newSparse,
                                ttlSeconds: ttl
                            )
                            if ok { showingCreateSheet = false }
                        }
                    }
                }
            }
            .padding(16)
            .frame(width: 440)
            .background(PanelPalette.surface)
        }
        .sheet(isPresented: Binding(get: { droppingIndexName != nil }, set: { if !$0 { droppingIndexName = nil } })) {
            WorkbenchConfirmSheet(
                title: WorkbenchLocalization.string("确认删除索引？"),
                message: WorkbenchLocalization.string("即将删除索引 \(droppingIndexName ?? "")。"),
                confirmTitle: WorkbenchLocalization.string("删除索引"),
                destructive: true,
                onConfirm: {
                    let target = droppingIndexName
                    droppingIndexName = nil
                    if let target { Task { await session.dropIndex(name: target) } }
                },
                onCancel: { droppingIndexName = nil }
            )
        }
    }
}

struct MongoCommandConsoleView: View {
    @Bindable var session: MongoWorkbenchSession

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("在数据库 \(session.selectedDatabase) 上运行 runCommand (EJSON)")
                    .font(.system(size: 11.5, weight: .semibold))
                Spacer()
                WorkbenchAction("执行命令", systemImage: "play.fill", primary: true, compact: true) {
                    Task { await session.executeRunCommand() }
                }
            }
            TextEditor(text: $session.commandText)
                .font(.system(size: 11.5, design: .monospaced))
                .scrollContentBackground(.hidden)
                .frame(height: 110)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(PanelPalette.raised))

            ScrollView {
                Text(verbatim: session.commandOutput.isEmpty ? "{}" : session.commandOutput)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(PanelPalette.raised))
        }
        .padding(12)
    }
}
