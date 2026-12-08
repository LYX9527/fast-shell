import AppKit
import SwiftUI

struct DatabaseAISQLAction: View {
    let dialect: DatabaseSQLDialect?
    let scope: DatabaseAITaskScope?
    let connectionTitle: String
    let databaseTitle: String
    let current: (DatabaseAITaskScope) -> Bool
    let open: (DatabaseAITaskScope) async throws -> DatabaseAIAccess
    let insert: (DatabaseAISQLProposal, DatabaseAITaskScope) -> Bool
    @State private var presented: DatabaseAITaskScope?

    var body: some View {
        WorkbenchAction("AI 生成 SQL", compact: true) { presented = scope }
            .disabled(scope == nil)
            .help(dialect == nil ? "AI SQL 暂仅支持 SQLite、PostgreSQL、MySQL 和 MariaDB。" : "输入业务需求，发现表结构并生成 SQL。")
            .accessibilityIdentifier("database-ai-sql")
            .sheet(item: $presented) { scope in
                DatabaseAISQLPanel(scope: scope, connectionTitle: connectionTitle, databaseTitle: databaseTitle,
                                   current: { current(scope) }, open: { try await open(scope) }, insert: { insert($0, scope) })
            }
    }
}

struct DatabaseAISQLPanel: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: AIServiceStore = .shared
    let scope: DatabaseAITaskScope
    let connectionTitle: String
    let databaseTitle: String
    let current: () -> Bool
    let open: () async throws -> DatabaseAIAccess
    let insert: (DatabaseAISQLProposal) -> Bool

    private struct Result {
        let id: UUID
        let output: DatabaseAIOutput
        let target: AIGenerationTarget
    }
    @State private var task = ""
    @State private var table: DatabaseAITable?
    @State private var columns: Set<Data> = []
    @State private var lockTable = false
    @State private var includeComments = false
    @State private var allowRead = true
    @State private var allowSampling = true
    @State private var result: Result?
    @State private var stages: [DatabaseAIAuditStep] = []
    @State private var processExpanded = false
    @State private var job: Task<Void, Never>?
    @State private var runID: UUID?
    @State private var message: LocalizedStringResource?
    @State private var serviceIssue: AIServiceError?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
                Text("数据库助手").font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                WorkbenchAction(job == nil ? "关闭" : "取消", compact: true) {
                    if job == nil { dismiss() } else { cancel(); message = "已取消任务。已发送的请求无法撤回。" }
                }.accessibilityIdentifier("database-ai-close")
            }
            HStack(spacing: 8) {
                Image(systemName: "cylinder").accessibilityHidden(true)
                Text(verbatim: "\(connectionTitle) / \(databaseTitle)").lineLimit(1)
                    .help(Text(verbatim: "\(connectionTitle) / \(databaseTitle)"))
                Spacer(minLength: 4)
                Text(verbatim: scope.dialect.rawValue).foregroundStyle(PanelPalette.accent)
            }.foregroundStyle(PanelPalette.muted).accessibilityIdentifier("database-ai-scope")
            PanelRule()
            if !current() {
                PanelNote(DatabaseAIError.scopeChanged.label, color: PanelPalette.warning)
            } else {
                inputPane
                if job != nil || result != nil || message != nil || serviceIssue != nil {
                    PanelRule()
                    ViewThatFits(in: .vertical) {
                        responsePane.fixedSize(horizontal: false, vertical: true)
                        ScrollView { responsePane }
                    }.frame(maxHeight: 345, alignment: .topLeading)
                }
            }
        }
        .font(.system(size: 12)).foregroundStyle(PanelPalette.ink).tint(PanelPalette.accent)
        .padding(16).frame(width: 610, alignment: .leading).background(PanelPalette.surface)
        .onChange(of: store.configurationRevision) { reset(message: "默认服务或模型设置已更改，可重新生成。") }
        .onChange(of: current()) { _, valid in if !valid { reset() } }
        .onChange(of: task) { clearResponse() }
        .onChange(of: table) { if table == nil { lockTable = false }; clearResponse() }
        .onChange(of: columns) { clearResponse() }
        .onChange(of: lockTable) { clearResponse() }
        .onChange(of: includeComments) { clearResponse() }
        .onChange(of: allowRead) { clearResponse() }
        .onChange(of: allowSampling) { clearResponse() }
        .onDisappear { cancel() }
    }

    private var inputPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("业务需求").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            TextEditor(text: $task).scrollContentBackground(.hidden).frame(height: 74)
                .disabled(job != nil).background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
                .accessibilityLabel("业务需求").accessibilityIdentifier("database-ai-prompt")
            PanelNote("例如：近一个月运行成功的模型方案列表。")
            DatabaseAIScopePicker(table: $table, columns: $columns, enabled: job == nil,
                                  current: current, open: open)
            if table != nil {
                Toggle("只查已选表，不寻找关联表", isOn: $lockTable).toggleStyle(.checkbox)
                    .disabled(job != nil).accessibilityIdentifier("database-ai-lock-table")
            }
            if scope.dialect != .sqlite {
                Toggle("向模型提供有限的表列注释", isOn: $includeComments).toggleStyle(.checkbox)
                    .disabled(job != nil).accessibilityIdentifier("database-ai-include-comments")
            }
            if scope.dialect == .sqlite && !DatabaseAIAgent.asksForView(task) {
                Toggle("允许本任务运行一条只读查询", isOn: $allowRead)
                    .toggleStyle(.checkbox).disabled(job != nil).accessibilityIdentifier("database-ai-allow-read")
            } else {
                PanelNote(capabilityNote)
            }
            if scope.dialect == .mysql {
                Toggle("允许按需只读分析数据", isOn: $allowSampling)
                    .toggleStyle(.checkbox).disabled(job != nil).accessibilityIdentifier("database-ai-allow-sampling")
                PanelNote("模型可按需检查相关字段、加深分析。原始行和精确统计留在本机；模型仅收到 NULL、取值变化和正负等定性结果。")
            }
            switch store.generationReadiness {
            case let .blocked(blocker):
                PanelNote(blocker.label, color: PanelPalette.warning).accessibilityIdentifier("database-ai-readiness")
                openAISettings
            case let .ready(target):
                PanelNote("发送需求、方言及相关表列结构；启用只读分析时可发送定性结果。不发送数据行、精确统计、旧 SQL、地址或凭据。注释默认不发送。")
                HStack(spacing: 8) {
                    Image(target.profile.provider.icon).resizable().scaledToFit().frame(width: 17, height: 17).accessibilityHidden(true)
                    Text(verbatim: "\(target.profile.name) / \(target.profile.model)").foregroundStyle(PanelPalette.muted).lineLimit(1)
                        .help(Text(verbatim: target.profile.endpoint?.absoluteString ?? ""))
                    Spacer(minLength: 4)
                    WorkbenchAction("生成", primary: true, compact: true, action: send)
                        .disabled(job != nil || !AIReviewedText.accepts(task)).accessibilityIdentifier("database-ai-send")
                }
            }
        }
    }

    private var capabilityNote: LocalizedStringResource {
        switch scope.dialect {
        case .sqlite: "SQL 查询只读；创建视图只生成草稿。"
        case .mysql: "MySQL 支持同库联表草稿，不执行生成的查询或 DDL。"
        case .postgres, .mariadb: "此数据库仅生成单表 SQL 草稿，不运行查询或 DDL。"
        }
    }

    private var responsePane: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !stages.isEmpty { processPane }
            if job != nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("助手正在处理任务")
                }.accessibilityIdentifier("database-ai-progress")
            }
            if let message { PanelNote(message, color: PanelPalette.warning).accessibilityIdentifier("database-ai-message") }
            if let issue = serviceIssue {
                PanelNote(issue.label, color: PanelPalette.warning).accessibilityIdentifier("database-ai-service-error")
                if issue == .forbidden { PanelNote("能够获取模型列表，不代表当前账号可以用此模型生成。请检查模型权限。") }
                if issue == .malformed { PanelNote("请检查服务地址、所选协议和模型是否支持生成；能获取模型列表不代表生成接口可用。") }
                if issue.needsSettings || issue == .malformed { openAISettings }
            }
            if let result, store.permitsGeneration(result.target) { resultPane(result) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func resultPane(_ result: Result) -> some View {
        let output = result.output
        return VStack(alignment: .leading, spacing: 8) {
            if let result = output.result {
                PanelNote("结果仅在本机显示，未发送给模型服务。")
                DatabaseQueryResults(result: result, allowsLocalEdits: false).id(result.id).frame(height: 172)
                    .accessibilityIdentifier("database-ai-results")
            } else if output.proposal.isView {
                PanelNote("CREATE VIEW 仅为草稿，未执行。请先审阅，再用有相应权限的查询编辑器手动执行。")
            } else if output.samplingPerformed {
                PanelNote("生成的 SQL 未执行。助手只做了本地只读采样。")
            } else if scope.dialect == .mysql {
                PanelNote("已生成草稿，未执行生成的 SQL。")
            } else {
                PanelNote("本任务只生成了草稿，未运行 SQL。")
            }
            ForEach(Array(output.sampleWarnings.enumerated()), id: \.offset) { _, warning in
                PanelNote(warning.label, color: PanelPalette.warning)
            }
            if output.joinsRequireReview {
                PanelNote("此草稿含未声明外键的候选关联。运行前请核对 JOIN 条件。", color: PanelPalette.warning)
                    .accessibilityIdentifier("database-ai-join-review")
            }
            Text(output.draftOnly ? "SQL 草稿" : "已运行的只读 SQL").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            codeBlock(output.proposal.sql, height: 102).accessibilityIdentifier("database-ai-sql-text")
            HStack(spacing: 6) {
                Spacer()
                WorkbenchAction("复制 SQL", compact: true) {
                    guard self.result?.id == result.id, current(), store.permitsGeneration(result.target) else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(output.proposal.sql, forType: .string)
                }.accessibilityIdentifier("database-ai-copy")
                WorkbenchAction("插入编辑器", primary: true, compact: true) {
                    guard self.result?.id == result.id, current(), store.permitsGeneration(result.target), insert(output.proposal) else {
                        reset(message: DatabaseAIError.scopeChanged.label); return
                    }
                    dismiss()
                }.help("追加到编辑器末尾，不会执行。")
                    .accessibilityIdentifier("database-ai-insert")
            }
        }
    }

    private var processPane: some View {
        VStack(alignment: .leading, spacing: 5) {
            DatabaseAIDisclosure(title: "运行过程", expanded: $processExpanded)
                .accessibilityIdentifier("database-ai-process")
            if processExpanded {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(stages) { step in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Image(systemName: stepIcon(step.status)).accessibilityHidden(true)
                                Text(step.stage.label).fontWeight(.medium)
                                Spacer(minLength: 4)
                                Text(step.status.label)
                            }.foregroundStyle(step.status == .failed ? PanelPalette.warning : PanelPalette.accent)
                            ForEach(Array(step.details.enumerated()), id: \.offset) { _, text in
                                PanelNote(text).fixedSize(horizontal: false, vertical: true)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.padding(7).background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
            } else if let stage = stages.last {
                HStack(spacing: 5) {
                    Image(systemName: stepIcon(stage.status)).accessibilityHidden(true)
                    Text(stage.stage.label)
                    Text(stage.status.label)
                }.font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            }
        }.accessibilityIdentifier("database-ai-stages")
    }

    private func stepIcon(_ status: DatabaseAIAuditStep.Status) -> String {
        switch status {
        case .running: "circle.dotted"
        case .succeeded: "checkmark"
        case .failed: "exclamationmark.circle"
        case .skipped: "minus.circle"
        case .cancelled: "stop.circle"
        }
    }

    private func record(_ step: DatabaseAIAuditStep) {
        if let index = stages.firstIndex(where: { $0.id == step.id }) { stages[index] = step }
        else if stages.count < 40 { stages.append(step) }
    }

    private var openAISettings: some View {
        WorkbenchAction("打开 AI 设置", primary: true, compact: true) {
            TerminalSettingsWindow.show(.shared, section: .ai)
        }.accessibilityIdentifier("database-ai-open-settings")
    }

    private func codeBlock(_ value: String, height: CGFloat) -> some View {
        ScrollView {
            Text(verbatim: value).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(height: height).background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
    }

    private func send() {
        guard job == nil, current(), AIReviewedText.accepts(task), let target = store.generationTarget() else { return }
        clearResponse()
        let narrowing = DatabaseAINarrowing(selection: table, columns: columns, locked: lockTable)
        let id = UUID()
        runID = id
        let read = scope.dialect == .sqlite && allowRead && !DatabaseAIAgent.asksForView(task)
        let agent = DatabaseAIAgent(dialect: scope.dialect, task: task, narrowing: narrowing, allowRead: read,
            includeComments: includeComments, allowSampling: allowSampling,
            current: { runID == id && current() && store.permitsGeneration(target) }, audit: { step in
                guard runID == id else { return }
                record(step)
            }, service: "\(target.profile.name) / \(target.profile.model)", model: { instructions, input in
                try await store.generate(target, instructions: instructions, reviewedText: input,
                                         structuredJSON: true, outputBudget: .sqlPlan)
            })
        job = Task {
            defer { if runID == id { runID = nil; job = nil } }
            do {
                let value = try await withThrowingTaskGroup(of: DatabaseAIOutput.self) { group in
                    group.addTask {
                        try await self.run(agent)
                    }
                    group.addTask {
                        try await Task.sleep(for: DatabaseAIAgent.deadline)
                        throw DatabaseAIError.budget
                    }
                    defer { group.cancelAll() }
                    guard let first = try await group.next() else { throw CancellationError() }
                    return first
                }
                guard agent.current(), !Task.isCancelled else { return }
                result = .init(id: id, output: value, target: target)
                LocalDiagnostics.note(.runtime(component: .sqlAI, phase: .generation, outcome: .succeeded))
            } catch {
                guard runID == id, !Task.isCancelled, !(error is CancellationError) else {
                    LocalDiagnostics.note(.runtime(component: .sqlAI, phase: .generation, outcome: .cancelled)); return
                }
                LocalDiagnostics.note(.runtime(component: .sqlAI, phase: .generation, outcome: .failed))
                if let issue = error as? AIServiceError { serviceIssue = issue }
                else { message = DatabaseAIAgent.failureLabel(error) }
                if let index = stages.lastIndex(where: { $0.status == .running }) {
                    stages[index].status = .failed
                    stages[index].details.append(DatabaseAIAgent.failureLabel(error))
                }
            }
        }
    }

    @MainActor private func run(_ agent: DatabaseAIAgent) async throws -> DatabaseAIOutput {
        var connection = DatabaseAIAuditStep(stage: .connect)
        agent.audit(connection)
        let access: DatabaseAIAccess
        do {
            access = try await open()
            connection.status = .succeeded
            agent.audit(connection)
        } catch {
            connection.status = error is CancellationError ? .cancelled : .failed
            if !(error is CancellationError) { connection.details.append(DatabaseAIAgent.failureLabel(error)) }
            agent.audit(connection)
            throw error
        }
        do {
            let result = try await agent.run(access)
            await access.close()
            return result
        } catch {
            await access.close()
            throw error
        }
    }

    private func cancel() {
        runID = nil; job?.cancel(); job = nil
        for i in stages.indices where stages[i].status == .running { stages[i].status = .cancelled }
    }
    private func clearResponse() {
        guard job == nil else { return }
        result = nil; message = nil; serviceIssue = nil; stages = []
    }
    private func reset(message: LocalizedStringResource? = nil) {
        let hadResponse = job != nil || result != nil || serviceIssue != nil
        cancel()
        clearResponse()
        self.message = hadResponse ? message : nil
    }
}

private struct DatabaseAIDisclosure: View {
    let title: LocalizedStringResource
    @Binding var expanded: Bool
    @FocusState private var focused: Bool

    var body: some View {
        Button { expanded.toggle() } label: {
            HStack(spacing: 7) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold)).frame(width: 12).accessibilityHidden(true)
                Text(title).fontWeight(.medium)
                Spacer(minLength: 0)
            }.padding(.horizontal, 7).frame(maxWidth: .infinity, minHeight: 26).contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: PanelPalette.listing))
        .focusable().focused($focused).focusEffectDisabled()
        .onKeyPress(.space) { expanded.toggle(); return .handled }
        .onKeyPress(.return) { expanded.toggle(); return .handled }
        .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(focused ? PanelPalette.accent : .clear).allowsHitTesting(false) }
        .accessibilityValue(Text(expanded ? "已展开" : "已折叠"))
    }
}

private struct DatabaseAIScopePicker: View {
    @Environment(\.locale) private var locale
    @Binding var table: DatabaseAITable?
    @Binding var columns: Set<Data>
    let enabled: Bool
    let current: () -> Bool
    let open: () async throws -> DatabaseAIAccess
    @State private var expanded = false
    @State private var term = ""
    @State private var offset = 0
    @State private var page: DatabaseAIBrowsePage?
    @State private var pageKey: BrowseKey?
    @State private var columnShape: DatabaseAITableShape?
    @State private var browseError = false
    @State private var columnsError = false
    @State private var retry = UUID()

    private struct BrowseKey: Equatable {
        let term: String
        let offset: Int
        let retry: UUID
    }
    private struct ColumnsKey: Equatable { let table: DatabaseAITable; let retry: UUID }
    private var browseKey: BrowseKey? {
        guard expanded, enabled, current() else { return nil }
        let term = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AIEndpoint.isSafeLabel(term, max: 128) else { return nil }
        return .init(term: term, offset: offset, retry: retry)
    }
    private var columnsKey: ColumnsKey? {
        guard expanded, enabled, current(), let table else { return nil }
        return .init(table: table, retry: retry)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DatabaseAIDisclosure(title: "指定优先参考的表和列（可选）", expanded: $expanded)
                .accessibilityIdentifier("database-ai-narrow")
            if !expanded, let table {
                Text("首选表：\(table.name)").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            }
            if expanded {
                HStack(alignment: .top, spacing: 10) {
                    tablePane.frame(maxWidth: .infinity, alignment: .topLeading)
                    columnPane.frame(maxWidth: .infinity, alignment: .topLeading)
                }.disabled(!enabled)
                PanelNote("选表只提供线索；除非限制为已选表，助手仍可发现同库关联表。")
            }
        }
        .onChange(of: term) { offset = 0 }
        .task(id: browseKey) { if let key = browseKey, pageKey != key { await loadPage(key) } }
        .task(id: columnsKey) {
            if let key = columnsKey, columnShape?.table != key.table { await loadColumns(key) }
        }
    }

    private var tablePane: some View {
        VStack(alignment: .leading, spacing: 5) {
            WorkbenchField(label: local("搜索表名或注释"), text: $term, placeholder: local("搜索表名或注释"), icon: "magnifyingglass")
                .accessibilityIdentifier("database-ai-table-search")
            if browseError {
                PanelNote("无法读取表目录。", color: PanelPalette.warning)
                WorkbenchAction("重试", compact: true) { retry = UUID() }
            } else if let page, pageKey == browseKey || !enabled {
                if page.tables.isEmpty {
                    PanelNote(page.limited ? "在已扫描的目录范围内没有匹配表。" : "没有匹配的表。")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(page.tables, id: \.id) { item in
                                let selected = sameTable(table, item)
                                Button { select(item) } label: {
                                    HStack {
                                        Image(systemName: selected ? "checkmark.circle.fill" : "tablecells").accessibilityHidden(true)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(verbatim: item.name).lineLimit(1)
                                            if let comment = item.comment {
                                                Text(verbatim: comment).font(.system(size: 10)).foregroundStyle(PanelPalette.muted).lineLimit(1)
                                            }
                                        }
                                        Spacer(minLength: 0)
                                    }.padding(.horizontal, 5).frame(minHeight: 20).contentShape(Rectangle())
                                }.buttonStyle(WorkbenchButton(ink: selected ? PanelPalette.accent : PanelPalette.ink,
                                                              fill: selected ? PanelPalette.selected : .clear))
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                                    .accessibilityIdentifier("database-ai-table-option")
                            }
                        }
                    }.frame(height: 84).background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
                }
                HStack {
                    WorkbenchAction("上一页", compact: true) { offset = max(0, offset - DatabaseAIBrowsePage.size) }.disabled(offset == 0)
                    WorkbenchAction("下一页", compact: true) { if let next = page.next { offset = next } }.disabled(page.next == nil)
                }
                if page.limited { PanelNote("目录有范围上限。可输入更具体的表名搜索。") }
            } else if enabled && browseKey == nil {
                PanelNote("请输入较短的表名。")
            } else {
                ProgressView().controlSize(.small).accessibilityLabel("正在读取表目录")
            }
        }
    }

    private var columnPane: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                if let table { Text(verbatim: table.name).fontWeight(.medium).lineLimit(1) }
                else { Text("列范围").fontWeight(.medium) }
                if table != nil {
                    Spacer()
                    WorkbenchAction("清除选择", compact: true) { select(nil) }.accessibilityIdentifier("database-ai-clear-selection")
                }
            }
            if let table {
                if let columnShape, sameTable(columnShape.table, table) {
                    if columnShape.columns.isEmpty { PanelNote("这张表没有可选列。") }
                    else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 3) {
                                ForEach(columnShape.columns, id: \.id) { column in
                                    let bytes = Data(column.name.utf8)
                                    Toggle(isOn: Binding(get: { columns.contains(bytes) }, set: { selected in
                                        if selected && columns.count < DatabaseAINarrowing.maxColumns { columns.insert(bytes) }
                                        else if !selected { columns.remove(bytes) }
                                    })) { Text(verbatim: column.name).lineLimit(1) }
                                    .toggleStyle(.checkbox)
                                    .disabled(!columns.contains(bytes) && columns.count >= DatabaseAINarrowing.maxColumns)
                                    .accessibilityIdentifier("database-ai-column-option")
                                }
                            }.padding(5)
                        }.frame(height: 84).background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
                        PanelNote(columns.isEmpty ? "不勾选时可使用此表的所有可用列。" : "已选 \(columns.count) 列（最多 16 列）。")
                    }
                } else if columnsError {
                    PanelNote("无法读取此表的列。", color: PanelPalette.warning)
                    WorkbenchAction("重试", compact: true) { retry = UUID() }
                } else { ProgressView().controlSize(.small).accessibilityLabel("正在读取列") }
            } else { PanelNote("选中一张表后，可勾选要使用的列。") }
        }
    }

    private func sameTable(_ a: DatabaseAITable?, _ b: DatabaseAITable) -> Bool {
        a?.name.utf8.elementsEqual(b.name.utf8) == true && a?.namespace.utf8.elementsEqual(b.namespace.utf8) == true
    }
    private func select(_ item: DatabaseAITable?) {
        if let item, sameTable(table, item) { return }
        table = item; columns = []; columnShape = nil; columnsError = false
    }
    private func loadPage(_ key: BrowseKey) async {
        browseError = false
        do {
            try await Task.sleep(for: .milliseconds(key.term.isEmpty ? 0 : 250))
            let result = try await usingMetadata { try await $0.browseTables(matching: key.term, offset: key.offset) }
            guard browseKey == key else { return }
            page = result; pageKey = key
        } catch is CancellationError {} catch { if !Task.isCancelled, browseKey == key { browseError = true } }
    }
    private func loadColumns(_ key: ColumnsKey) async {
        columnsError = false
        do {
            let result = try await usingMetadata { access in
                let exact = try await access.search([], key.table.name)
                guard let table = exact.tables.first(where: { sameTable($0, key.table) }) else { throw DatabaseAIError.noMetadata }
                return try await access.describe(table)
            }
            guard columnsKey == key else { return }
            columns.formIntersection(Set(result.columns.map { Data($0.name.utf8) }))
            columnShape = .init(table: key.table, columns: result.columns, foreignKeys: [])
        } catch is CancellationError {} catch { if !Task.isCancelled, columnsKey == key { columnsError = true } }
    }
    private func usingMetadata<T>(_ operation: (DatabaseAIAccess) async throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard current(), enabled else { throw CancellationError() }
        let access = try await open()
        do {
            let result = try await operation(access)
            await access.close()
            try Task.checkCancellation()
            guard current() else { throw CancellationError() }
            return result
        } catch {
            await access.close()
            throw error
        }
    }
    private func local(_ key: LocalizedStringResource) -> String { WorkbenchLocalization.string(key, locale: locale) }
}

private extension AIServiceError {
    var needsSettings: Bool {
        switch self {
        case .invalidProfile, .invalidEndpoint, .invalidKey, .noKey, .vault, .unauthorized, .forbidden: true
        default: false
        }
    }
}
