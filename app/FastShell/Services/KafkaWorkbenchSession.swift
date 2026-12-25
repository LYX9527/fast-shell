import Foundation
import Observation

enum KafkaBrowser: CaseIterable {
    case brokers, topics, groups

    var title: LocalizedStringResource {
        switch self {
        case .brokers: "节点"
        case .topics: "主题"
        case .groups: "消费组"
        }
    }

    var filterTitle: LocalizedStringResource {
        switch self {
        case .brokers: "筛选节点"
        case .topics: "筛选主题"
        case .groups: "筛选消费组"
        }
    }

    var refreshTitle: LocalizedStringResource {
        switch self {
        case .brokers: "刷新节点"
        case .topics: "刷新主题"
        case .groups: "刷新消费组"
        }
    }

    func emptyMessage(filtering: Bool, limited: Bool) -> LocalizedStringResource {
        if limited { return filtering ? "已加载项中没有匹配结果。" : "未加载任何条目。" }
        return switch self {
        case .brokers: filtering ? "没有匹配的节点。" : "没有可显示的节点。"
        case .topics: filtering ? "没有匹配的主题。" : "没有可显示的主题。"
        case .groups: filtering ? "没有匹配的消费组。" : "没有可显示的消费组。"
        }
    }

    var listing: KafkaWorkbenchCommands.Listing {
        switch self {
        case .brokers: .health
        case .topics: .topics
        case .groups: .groups
        }
    }
    var rowKind: String {
        switch self {
        case .brokers: "broker"
        case .topics: "topic"
        case .groups: "group"
        }
    }
}

enum KafkaTopicPage: CaseIterable {
    case messages, partitions, configs, plot

    var title: LocalizedStringResource {
        switch self {
        case .messages: "消息"
        case .partitions: "分区"
        case .configs: "配置"
        case .plot: "图表"
        }
    }
}

private struct KafkaRegistrySchema: Decodable {
    let schema: String
    let schemaType: String?
}

struct KafkaWrite: Identifiable {
    enum Kind {
        case create, deleteTopic, deleteGroup, publish, resetOffsets, alterConfigs, createPartitions

        var title: LocalizedStringResource {
            switch self {
            case .create: "创建主题"
            case .deleteTopic: "删除主题"
            case .deleteGroup: "删除消费组"
            case .publish: "发布消息"
            case .resetOffsets: "重置偏移量"
            case .alterConfigs: "修改主题配置"
            case .createPartitions: "扩容主题分区"
            }
        }
        var destructive: Bool { self == .deleteTopic || self == .deleteGroup || self == .resetOffsets }
    }

    let id = UUID()
    let cluster: String
    let endpoint: String
    let target: String
    let context: UUID
    let selection: UUID
    let summary: String
    let mutation: KafkaWorkbenchCommands.Mutation

    var kind: Kind {
        switch mutation {
        case .createTopic: .create
        case .deleteTopic: .deleteTopic
        case .deleteGroup: .deleteGroup
        case .publish: .publish
        case .resetGroupOffsets: .resetOffsets
        case .alterTopicConfigs: .alterConfigs
        case .createPartitions: .createPartitions
        }
    }

    var warning: LocalizedStringResource {
        switch kind {
        case .deleteTopic: "删除主题将移除其中的数据。"
        case .deleteGroup: "删除消费组将移除该组已提交的偏移量。"
        default: "此操作会写入 Kafka。"
        }
    }
}

@Observable @MainActor
final class KafkaWorkbenchSession {
    private(set) var profile: ServiceProfile?
    private(set) var ready = false

    var isProductionEnvironment: Bool {
        guard let profile else { return false }
        return EnvironmentContextStore.shared.effectiveTier(connectionID: profile.id, groupID: profile.groupID) == .prod
    }
    private var connecting = false
    private(set) var issue: String?
    private(set) var notice: String?
    private(set) var bootstrap = ""
    private(set) var registryConfigured = false
    private(set) var section = KafkaBrowser.brokers
    private(set) var page = KafkaTopicPage.messages
    private(set) var clusterID = ""
    private(set) var controller = ""
    private(set) var entries: [KafkaRow] = []
    private(set) var entriesLimited = false
    private(set) var selection: String?
    private(set) var partitions: [KafkaRow]?
    private(set) var configs: [KafkaRow]?
    private(set) var groupDetails: [KafkaRow]?
    private(set) var records: [KafkaRecord]?
    // Hold at most one inspected snapshot independently of the bounded receive list.
    private(set) var inspectedRecord: KafkaRecord?
    var selectedRecord: KafkaRecord.ID? { inspectedRecord?.id }
    private(set) var localSchema = KafkaLocalSchemaConfig()
    private(set) var schema: String?
    private(set) var schemaRequestedID: UInt32?
    private(set) var fetching = false
    private(set) var schemaLoading = false
    private(set) var listLoading = false
    private(set) var detailLoading = false
    private(set) var writing = false
    private(set) var context = UUID()
    private(set) var selectionContext = UUID()
    private(set) var batch = UUID()

    @ObservationIgnored private var commands: KafkaWorkbenchCommands?
    @ObservationIgnored private var connectionTask: Task<Void, Never>?
    @ObservationIgnored private var listTask: Task<Void, Never>?
    @ObservationIgnored private var detailTask: Task<Void, Never>?
    @ObservationIgnored private var fetchTask: Task<Void, Never>?
    @ObservationIgnored private var schemaTask: Task<Void, Never>?
    @ObservationIgnored private var writeTask: Task<Void, Never>?
    @ObservationIgnored private var listToken = UUID()
    @ObservationIgnored private var detailToken = UUID()
    @ObservationIgnored private var fetchToken = UUID()
    @ObservationIgnored private var schemaToken = UUID()
    private(set) var receiveSettings: KafkaReceiveSettings?
    private(set) var hasReceivePosition = false
    @ObservationIgnored private var cursors: [Int: Int64] = [:]

    func connect(_ profile: ServiceProfile, password: String?) async {
        guard !ready, !connecting, !Task.isCancelled else { return }
        connecting = true
        self.profile = profile
        issue = nil
        let context = context
        let connection = profile.kafkaConnection
        let task = Task { [weak self] in
            do {
                let commands = try await WorkbenchConnectorCatalog.require(KafkaConnector.self).connect(connection, credential: password)
                guard let self, self.context == context, !Task.isCancelled else { commands.close(); return }
                self.applyHealth(commands.initialHealth)
                self.commands = commands
                self.bootstrap = connection.bootstrap
                self.registryConfigured = connection.schemaRegistry?.isEmpty == false
                self.ready = true
            } catch {
                guard let self, self.context == context, !Task.isCancelled else { return }
                self.issue = error.localizedDescription
            }
        }
        connectionTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard self.context == context else { return }
        connecting = false
        connectionTask = nil
    }

    func disconnect() {
        context = UUID()
        connectionTask?.cancel(); connectionTask = nil
        listTask?.cancel(); listTask = nil
        writeTask?.cancel(); writeTask = nil
        clearDetail()
        commands?.close()
        commands = nil
        profile = nil
        ready = false
        connecting = false
        listLoading = false
        writing = false
        issue = nil
        notice = nil
        bootstrap = ""
        registryConfigured = false
        section = .brokers
        entries = []
        entriesLimited = false
        clusterID = ""
        controller = ""
        selection = nil
        localSchema = KafkaLocalSchemaConfig()
    }

    func show(_ section: KafkaBrowser) {
        guard self.section != section else { return }
        self.section = section
        entries = []
        entriesLimited = false
        selection = nil
        issue = nil
        notice = nil
        clearDetail()
        refreshList()
    }

    func refresh() {
        issue = nil
        notice = nil
        refreshList()
        reloadDetail()
    }

    private func applyHealth(_ rows: [KafkaRow]) {
        let health = rows.first { $0.kind == "health" }
        clusterID = health?.text(0) ?? ""
        controller = health?.text(1) ?? ""
        entries = rows.filter { $0.kind == "broker" }.sorted { (Int($0.text(0)) ?? -1) < (Int($1.text(0)) ?? -1) }
    }

    private func refreshList() {
        guard let commands else { return }
        listTask?.cancel()
        let token = UUID(), context = context, section = section
        listToken = token
        listLoading = true
        listTask = Task { [weak self] in
            do {
                let page = try await commands.listObjects(section.listing, after: nil)
                guard let self, self.context == context, self.listToken == token, !Task.isCancelled else { return }
                let rows = page.items
                self.entriesLimited = page.limited
                if section == .brokers {
                    self.applyHealth(rows)
                } else {
                    self.entries = rows.filter { $0.kind == section.rowKind }.sorted { $0.text(0) < $1.text(0) }
                }
                if let selection = self.selection, !self.entries.contains(where: { $0.text(0) == selection }) {
                    self.select(nil)
                }
                self.listLoading = false
            } catch {
                guard let self, self.context == context, self.listToken == token, !Task.isCancelled else { return }
                self.issue = error.localizedDescription
                self.listLoading = false
            }
        }
    }

    func select(_ name: String?) {
        guard selection != name else { return }
        selection = name
        issue = nil
        notice = nil
        clearDetail()
        reloadDetail()
    }

    func showPage(_ page: KafkaTopicPage) {
        guard self.page != page else { return }
        self.page = page
        if page == .configs ? configs == nil : partitions == nil { reloadDetail() }
    }

    private func clearDetail() {
        selectionContext = UUID()
        detailTask?.cancel(); detailTask = nil
        detailLoading = false
        pauseReceive(showNotice: false)
        receiveSettings = nil
        cursors.removeAll()
        hasReceivePosition = false
        clearRecords()
        page = .messages
        partitions = nil
        configs = nil
        groupDetails = nil
    }

    private func reloadDetail() {
        guard let commands, let selection, section != .brokers else { return }
        detailTask?.cancel()
        let token = UUID(), context = selectionContext
        let detail: KafkaWorkbenchCommands.DetailKind = section == .groups ? .group : (page == .configs ? .configs : .partitions)
        detailToken = token
        detailLoading = true
        detailTask = Task { [weak self] in
            do {
                let rows = try await commands.readDetail(.init(kind: detail, name: selection))
                guard let self, self.selectionContext == context, self.detailToken == token, !Task.isCancelled else { return }
                switch detail {
                case .group: self.groupDetails = rows
                case .configs: self.configs = rows.filter { $0.kind == "config" }.sorted { $0.text(0) < $1.text(0) }
                case .partitions:
                    self.partitions = rows.filter { $0.kind == "partition" }
                        .sorted { (Int($0.text(0)) ?? -1) < (Int($1.text(0)) ?? -1) }
                }
                self.detailLoading = false
            } catch {
                guard let self, self.selectionContext == context, self.detailToken == token, !Task.isCancelled else { return }
                self.issue = error.localizedDescription
                self.detailLoading = false
            }
        }
    }

    func startReceive(_ settings: KafkaReceiveSettings) {
        guard commands != nil, section == .topics, selection != nil, !fetching, (1...500).contains(settings.max) else { return }
        receiveSettings = settings
        cursors.removeAll()
        hasReceivePosition = false
        clearRecords()
        records = []
        resumeReceive()
    }

    func resumeReceive() {
        guard let commands, section == .topics, let selection, let settings = receiveSettings, !fetching else { return }
        issue = nil
        notice = nil
        fetching = true
        let token = UUID(), context = selectionContext
        fetchToken = token
        fetchTask = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    guard let cursors = self?.cursors else { return }
                    let currentSchema = self?.localSchema ?? KafkaLocalSchemaConfig()
                    let batch = try await commands.executeQuery(.init(topic: selection, settings: settings, cursors: cursors, localSchema: currentSchema))
                    guard let self, self.selectionContext == context, self.fetchToken == token, !Task.isCancelled else { return }
                    let received = self.applyReceive(batch, limit: settings.max)
                    try await Task.sleep(for: received == 0 ? .seconds(2) : .milliseconds(750))
                }
            } catch {
                guard let self, self.selectionContext == context, self.fetchToken == token, !Task.isCancelled else { return }
                self.issue = WorkbenchLocalization.string("接收已暂停：\(error.localizedDescription)")
                self.fetching = false
                self.fetchTask = nil
            }
        }
    }

    private func applyReceive(_ batch: KafkaWorkbenchCommands.ReceiveBatch, limit: Int) -> Int {
        cursors = batch.cursors
        let fresh = batch.records
        if !hasReceivePosition { hasReceivePosition = true }
        guard !fresh.isEmpty else { return 0 }
        var kept = (records ?? []) + fresh
        var bytes = kept.reduce(0) { $0 + $1.retainedBytes }
        var index = max(0, kept.count - limit)
        bytes -= kept.prefix(index).reduce(0) { $0 + $1.retainedBytes }
        while bytes > 8 * 1_024 * 1_024, index < kept.count {
            bytes -= kept[index].retainedBytes
            index += 1
        }
        if index > 0 { kept.removeFirst(index) }
        records = kept
        return fresh.count
    }

    func pauseReceive(showNotice: Bool = true) {
        fetchToken = UUID()
        fetchTask?.cancel(); fetchTask = nil
        if fetching, showNotice { notice = WorkbenchLocalization.string("已暂停接收。继续时从本标签的分区游标读取。") }
        fetching = false
    }

    private func clearRecords() {
        batch = UUID()
        records = nil
        selectRecord(nil)
    }

    func applyLocalSchema(_ nextSchema: KafkaLocalSchemaConfig) {
        localSchema = nextSchema
        if nextSchema.isActive {
            notice = WorkbenchLocalization.string("已启用本地 \(nextSchema.kind.rawValue.uppercased()) Schema 解码。")
        } else {
            notice = WorkbenchLocalization.string("已清除本地 Schema。")
        }
        guard let commands else { return }
        if let selected = inspectedRecord, let rawVal = selected.value, !rawVal.isEmpty {
            Task { [weak self] in
                guard let self else { return }
                if let decoded = try? await commands.decodePayload(value: rawVal, localSchema: nextSchema) {
                    let updated = selected.withDecodedOverride(
                        decodedJSON: decoded.decodedJSON,
                        schemaFormat: decoded.schemaFormat,
                        compression: decoded.compression,
                        decompressedValue: decoded.decompressedValue
                    )
                    if self.inspectedRecord?.id == selected.id {
                        self.inspectedRecord = updated
                    }
                    if var list = self.records, let idx = list.firstIndex(where: { $0.id == selected.id }) {
                        list[idx] = updated
                        self.records = list
                    }
                }
            }
        }
    }

    func searchRecordsOnBackend(
        topic: String,
        partition: Int32?,
        startTimestampMs: Int64?,
        endTimestampMs: Int64?,
        query: String,
        regex: Bool,
        maxScan: Int,
        maxMatches: Int
    ) async throws -> KafkaSearchResult {
        guard let commands else { throw KafkaClientError("Kafka 尚未连接。") }
        return try await commands.searchRecords(
            topic: topic,
            partition: partition,
            startTimestampMs: startTimestampMs,
            endTimestampMs: endTimestampMs,
            query: query,
            regex: regex,
            maxScan: maxScan,
            maxMatches: maxMatches,
            localSchema: localSchema
        )
    }

    func adoptSearchedRecords(_ matched: [KafkaRecord], selecting selected: KafkaRecord? = nil) {
        pauseReceive(showNotice: false)
        records = matched
        if let selected {
            selectRecord(selected)
        } else if let first = matched.first {
            selectRecord(first)
        }
        notice = WorkbenchLocalization.string("已载入 \(matched.count) 条服务端流式检索记录。")
    }

    func replayRecordToTopic(
        _ record: KafkaRecord,
        targetTopic: String,
        targetPartition: Int32?
    ) async throws {
        guard let commands else { throw KafkaClientError("Kafka 尚未连接。") }
        let res = try await commands.replayRecord(record, targetTopic: targetTopic, targetPartition: targetPartition)
        notice = WorkbenchLocalization.string("已重发记录至 Topic「\(res.topic)」：分区 \(res.partition)，新偏移量 \(res.offset)。")
    }

    func selectRecord(_ record: KafkaRecord?) {
        guard selectedRecord != record?.id else { return }
        inspectedRecord = record
        schemaToken = UUID()
        schemaTask?.cancel(); schemaTask = nil
        schemaLoading = false
        schema = nil
        schemaRequestedID = nil
    }

    func loadSchema(_ id: UInt32, record: KafkaRecord.ID) {
        guard let commands, registryConfigured, selectedRecord == record, !schemaLoading else { return }
        issue = nil
        schema = nil
        schemaRequestedID = id
        schemaLoading = true
        let token = UUID(), batch = batch
        schemaToken = token
        schemaTask = Task { [weak self] in
            do {
                let result = try await commands.schema(id)
                guard let self, self.batch == batch, self.schemaToken == token, !Task.isCancelled else { return }
                self.schema = result.map { response in
                    let data = Data(response.utf8)
                    if let envelope = try? JSONDecoder().decode(KafkaRegistrySchema.self, from: data) {
                        let contents = KafkaPayloadJSON.format(Data(envelope.schema.utf8)) ?? envelope.schema
                        return envelope.schemaType.map { "\($0)\n\n\(contents)" } ?? contents
                    }
                    return KafkaPayloadJSON.format(data) ?? response
                }
                if result == nil { self.issue = WorkbenchLocalization.string("Schema Registry 未返回架构。") }
                self.schemaLoading = false
            } catch {
                guard let self, self.batch == batch, self.schemaToken == token, !Task.isCancelled else { return }
                self.issue = error.localizedDescription
                self.schemaLoading = false
            }
        }
    }

    func write(_ request: KafkaWrite) {
        guard let commands, !writing, context == request.context, selectionContext == request.selection else { return }
        issue = nil
        notice = nil
        writing = true
        writeTask = Task { [weak self] in
            do {
                let rows = try await commands.performOperation(request.mutation)
                guard let self, self.context == request.context, !Task.isCancelled else { return }
                self.writing = false
                let sameSelection = self.selectionContext == request.selection
                switch request.kind {
                case .publish:
                    if let row = rows.first(where: { $0.kind == "produced" }) {
                        self.notice = WorkbenchLocalization.string("已发布到 \(request.target)：分区 \(row.text(0))，偏移量 \(row.text(1))。")
                    } else {
                        self.issue = WorkbenchLocalization.string("未收到 \(request.target) 的发布确认。不会自动重试；请先核对主题中的消息。")
                    }
                case .create:
                    self.notice = WorkbenchLocalization.string("已创建主题 \(request.target)。")
                    if self.section == .topics { self.refreshList() }
                case .deleteTopic, .deleteGroup:
                    if sameSelection { self.select(nil) }
                    self.notice = WorkbenchLocalization.string(request.kind == .deleteTopic
                    ? "已删除主题 \(request.target)。" : "已删除消费组 \(request.target)。")
                    if self.section == (request.kind == .deleteTopic ? .topics : .groups) { self.refreshList() }
                case .resetOffsets:
                    self.notice = WorkbenchLocalization.string("已重置消费组偏移量（\(request.target)）。")
                    self.reloadDetail()
                case .alterConfigs:
                    self.notice = WorkbenchLocalization.string("已更新主题配置（\(request.target)）。")
                    self.configs = nil
                    self.reloadDetail()
                case .createPartitions:
                    self.notice = WorkbenchLocalization.string("已完成主题分区扩容（\(request.target)）。")
                    self.partitions = nil
                    self.reloadDetail()
                }
            } catch {
                guard let self, self.context == request.context, !Task.isCancelled else { return }
                self.writing = false
                let action = WorkbenchLocalization.string(request.kind.title)
            self.issue = WorkbenchLocalization.string("\(action)未确认（\(request.target)）。不会自动重试；请先核对目标状态。\n\(error.localizedDescription)")
            }
        }
    }
}
