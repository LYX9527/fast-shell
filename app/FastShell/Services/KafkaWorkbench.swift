import Foundation
import SwiftUI

@MainActor
struct KafkaWorkbench: View {
    @Environment(\.locale) private var locale

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    @EnvironmentObject private var drivers: DatabaseWorkbenchModel
    let session: KafkaWorkbenchSession
    let showDrivers: @MainActor () -> Void
    @State private var browseFilter = ""
    @State private var recordFilter = ""
    @State private var messageFilter = KafkaMessageFilter()
    @State private var showMessageFilter = false
    @State private var partition = ""
    @State private var start = KafkaStart.earliest
    @State private var since = Date()
    @State private var offset = "0"
    @State private var maximum = "100"
    @State private var draft: KafkaWriteDraft?
    @State private var adminSheet: KafkaAdminSheetKind?
    @State private var showingLocalSchemaSheet = false
    @State private var showingBackendSearchSheet = false
    @State private var replayTargetRecord: KafkaRecord?
    @State private var messageListFraction = KafkaMessageSplit.initialFraction
    @State private var messageDividerHovered = false
    @State private var messageDividerDelta: CGFloat = 0

    private static let detailPadding: CGFloat = 12

    private var isMessagePage: Bool {
        session.section == .topics && session.selection != nil && session.page == .messages
    }

    var body: some View {
        VStack(spacing: 0) {
            if !session.ready {
                offline
            } else {
                status
                GeometryReader { geometry in
                    if geometry.size.width >= 725 {
                        HStack(spacing: 0) {
                            browser.frame(width: min(265, max(222, geometry.size.width * 0.28)))
                            Rectangle().fill(PanelPalette.track).frame(width: 1).accessibilityHidden(true)
                            detail(allowMessageSplit: true)
                        }
                    } else {
                        VStack(spacing: 0) {
                            browser.frame(height: min(220, max(114, geometry.size.height * 0.34)))
                            KafkaWorkbenchChrome.rule
                            detail(allowMessageSplit: false)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .font(.system(size: 11)).foregroundStyle(PanelPalette.ink)
        .background(PanelPalette.surface)
        .tint(PanelPalette.accent)
        .task { await drivers.refreshKafkaComponents() }
        .onChange(of: session.section) { _, _ in browseFilter = "" }
        .onChange(of: session.selectionContext) { _, _ in
            partition = ""; start = .earliest; since = Date(); offset = "0"; recordFilter = ""
            messageFilter = KafkaMessageFilter()
            showMessageFilter = false
            draft = nil
        }
        .onChange(of: session.batch) { _, _ in recordFilter = "" }
        .onChange(of: partitionChoices.map(\.0)) { _, ids in
            if !ids.contains(partition) { partition = "" }
        }
        .sheet(item: $draft) { draft in
            KafkaWriteSheet(draft: draft, dismiss: { self.draft = nil }) { request in
                self.draft = nil
                session.write(request)
            }
        }
        .sheet(item: $adminSheet) { sheet in
            KafkaAdminSheetView(kind: sheet, session: session)
        }
        .sheet(isPresented: $showingLocalSchemaSheet) {
            KafkaLocalSchemaSheet(session: session)
        }
        .sheet(isPresented: $showingBackendSearchSheet) {
            if let topic = session.selection {
                KafkaBackendSearchSheet(session: session, topic: topic, partitionChoices: partitionChoices)
            }
        }
        .sheet(item: $replayTargetRecord) { rec in
            if let topic = session.selection {
                KafkaReplayRecordSheet(session: session, sourceTopic: topic, record: rec)
            }
        }
    }

    private var offline: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                KafkaWorkbenchChrome.heading(localized("Kafka 工作台"))
                Text("连接后可浏览节点、主题和消费组。消息读取不加入消费组，也不会提交偏移量。")
                    .foregroundStyle(PanelPalette.muted)
                status
                if drivers.kafkaBusy {
                    Label("正在安装插件…", systemImage: "arrow.down.circle").foregroundStyle(PanelPalette.accent)
                    WorkbenchActivityLine()
                } else if drivers.kafkaReady {
                    Label("插件已加载", systemImage: "checkmark.circle").foregroundStyle(PanelPalette.good)
                } else if drivers.kafkaDriver == nil {
                    Label("正在检查插件状态…", systemImage: "ellipsis.circle").foregroundStyle(PanelPalette.muted)
                } else {
                    Label("未安装 Kafka 插件，安装后即可连接。", systemImage: "arrow.down.circle").foregroundStyle(PanelPalette.warning)
                    if let err = drivers.driverFailure {
                        Text(err).foregroundStyle(PanelPalette.error)
                    }
                }
                HStack(spacing: 8) {
                    if !drivers.kafkaReady && !drivers.kafkaBusy {
                        WorkbenchAction("安装插件", primary: true, compact: true) {
                            Task { _ = await drivers.installKafkaDriver() }
                        }
                    }
                    WorkbenchAction("插件管理", compact: true, action: showDrivers)
                }
            }.frame(maxWidth: 600, alignment: .leading).padding(14)
        }
    }

    @ViewBuilder private var status: some View {
        if let issue = session.issue {
            statusLine(issue, symbol: "exclamationmark.circle", color: PanelPalette.error)
        } else if let notice = session.notice {
            statusLine(notice, symbol: "info.circle", color: PanelPalette.accent)
        } else if session.writing {
            statusLine(localized("正在等待 Kafka 确认写入…"), symbol: "ellipsis.circle", color: PanelPalette.warning)
        }
    }

    private func statusLine(_ text: String, symbol: String, color: Color) -> some View {
        Label { Text(verbatim: text).textSelection(.enabled) } icon: { Image(systemName: symbol) }
            .foregroundStyle(color).frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 7).background(PanelPalette.listing)
    }

    private var browser: some View {
        VStack(spacing: 7) {
            WorkbenchSegmentedTabs(
                selection: Binding(get: { session.section }, set: { session.show($0) }),
                items: KafkaBrowser.allCases.map { ($0, localized($0.title)) }
            )
            HStack(spacing: 4) {
                let filterLabel = localized(session.section.filterTitle)
                WorkbenchField(label: filterLabel, text: $browseFilter, placeholder: filterLabel, icon: "magnifyingglass")
                iconButton("arrow.clockwise", localized(session.section.refreshTitle), action: session.refresh)
                if session.section == .topics {
                    iconButton("plus", localized("创建主题")) { openDraft(.create) }.disabled(session.writing)
                }
                if session.section != .brokers {
                    iconButton("trash", session.section == .topics ? localized("删除所选主题") : localized("删除所选消费组")) {
                        openDraft(session.section == .topics ? .deleteTopic : .deleteGroup)
                    }.disabled(session.selection == nil || session.writing || internalTopic)
                }
            }
            if session.listLoading { WorkbenchActivityLine(height: 2).accessibilityLabel("正在加载列表") }
            if session.entriesLimited {
                Label("列表不完整；仅筛选已加载项。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(PanelPalette.warning).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            entryList
        }
        .padding(9).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(PanelPalette.listing)
    }

    private var entryList: some View {
        let filter = browseFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = session.entries.filter { row in
            filter.isEmpty || row.text(0).localizedStandardContains(filter) || entrySubtitle(row).localizedStandardContains(filter)
        }
        return ScrollView {
            if rows.isEmpty, !session.listLoading {
                let message = session.section.emptyMessage(filtering: !filter.isEmpty, limited: session.entriesLimited)
                KafkaWorkbenchChrome.hint(localized(message)).padding(6)
            } else {
                LazyVStack(spacing: 2) {
                    ForEach(rows, id: \.entryID) { row in
                        let name = row.text(0), selected = session.selection == name
                        Button { session.select(selected ? nil : name) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: session.section == .brokers ? localized("Broker \(name)") : name)
                                    .font(.system(size: 11, weight: selected ? .semibold : .regular, design: .monospaced))
                                    .lineLimit(1).truncationMode(.middle)
                                let subtitle = entrySubtitle(row)
                                if !subtitle.isEmpty {
                                    Text(verbatim: subtitle).font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                            }
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .frame(maxWidth: .infinity, minHeight: 25, alignment: .leading)
                        }
                        .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: selected ? PanelPalette.selected : .clear))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .help(name)
                    }
                }
            }
        }
    }

    private func entrySubtitle(_ row: KafkaRow) -> String {
        switch session.section {
        case .brokers: "\(row.text(1)):\(row.text(2))"
        case .topics: row.text(1) == "true" ? localized("内部主题") : ""
        case .groups: row.text(1)
        }
    }

    private var internalTopic: Bool {
        session.section == .topics && session.entries.contains { $0.text(0) == session.selection && $0.text(1) == "true" }
    }

    @ViewBuilder private func detail(allowMessageSplit: Bool) -> some View {
        if isMessagePage, let name = session.selection {
            GeometryReader { geometry in
                if allowMessageSplit,
                   geometry.size.width >= KafkaMessageSplit.minimumWidth + 2 * Self.detailPadding,
                   geometry.size.height >= 320 {
                    VStack(alignment: .leading, spacing: 9) {
                        topicHeader(name)
                        messageToolbar
                        KafkaWorkbenchChrome.rule
                        messageSplit
                    }.padding(Self.detailPadding)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 9) {
                            topicHeader(name)
                            messageToolbar
                            KafkaWorkbenchChrome.rule
                            compactMessageResults
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(Self.detailPadding)
                    }
                }
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    switch session.section {
                    case .brokers: brokerDetails
                    case .topics:
                        if let selection = session.selection { topicDetails(selection) }
                        else { KafkaWorkbenchChrome.hint(localized("选择主题后，可读取消息并查看分区和配置。")) }
                    case .groups:
                        if let selection = session.selection { consumerGroupDetails(selection) }
                        else { KafkaWorkbenchChrome.hint(localized("选择消费组后，可查看成员和已提交偏移量。")) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(Self.detailPadding)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var brokerDetails: some View {
        VStack(alignment: .leading, spacing: 10) {
            KafkaWorkbenchChrome.heading(localized("集群状态"))
            Label("已读取集群元数据", systemImage: "checkmark.circle").foregroundStyle(PanelPalette.good)
            valueLine(localized("集群 ID"), session.clusterID)
            valueLine(localized("控制器 ID"), session.controller)
            valueLine(localized("引导地址"), session.bootstrap)
            valueLine(localized("已发现节点"), String(session.entries.count))
            KafkaWorkbenchChrome.rule
            if let row = session.entries.first(where: { $0.text(0) == session.selection }) {
                KafkaWorkbenchChrome.heading(localized("Broker \(row.text(0))"))
                valueLine(localized("主机"), row.text(1))
                valueLine(localized("端口"), row.text(2))
                valueLine(localized("机架"), row.text(3))
            } else {
                KafkaWorkbenchChrome.heading(localized("节点"))
                dataTable([(localized("ID"), 54), (localized("主机"), 165), (localized("端口"), 70), (localized("机架"), 105)], rows: session.entries.map { row in
                    (0..<4).map { row.text($0) }
                })
            }
        }
    }

    private func topicHeader(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                KafkaWorkbenchChrome.heading(name).lineLimit(1).truncationMode(.middle).help(name)
                Spacer(minLength: 4)
                WorkbenchAction(
                    session.localSchema.isActive
                        ? "本地 Schema (\(session.localSchema.kind.rawValue.uppercased()))"
                        : "本地 Schema (.proto/.avsc)…",
                    compact: true
                ) {
                    showingLocalSchemaSheet = true
                }
                WorkbenchAction("服务端流式检索…", compact: true) {
                    showingBackendSearchSheet = true
                }
                if internalTopic {
                    Label("内部主题", systemImage: "lock").foregroundStyle(PanelPalette.muted)
                } else {
                    WorkbenchAction("发布消息…", compact: true) { openDraft(.publish) }.disabled(session.writing)
                }
            }
            WorkbenchSegmentedTabs(
                selection: Binding(get: { session.page }, set: { session.showPage($0) }),
                items: KafkaTopicPage.allCases.map { ($0, localized($0.title)) }
            )
            if session.detailLoading { WorkbenchActivityLine(height: 2) }
        }
    }

    private func topicDetails(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            topicHeader(name)
            switch session.page {
            case .messages: EmptyView() // The message page lays out and scrolls its own content.
            case .partitions: partitionDetails
            case .configs: configDetails
            case .plot: plot
            }
        }
    }

    private var partitionChoices: [(String, String)] {
        [("", localized("所有分区"))] + (session.partitions ?? []).map { ($0.text(0), localized("分区 \($0.text(0))")) }
    }

    private var requestLimit: Int? {
        guard let count = Int(maximum.trimmingCharacters(in: .whitespaces)), (1...500).contains(count) else { return nil }
        return count
    }

    private var requestPosition: String? {
        switch start {
        case .earliest, .latest: return ""
        case .time: return String(Int64(since.timeIntervalSince1970 * 1000))
        case .offset:
            guard let number = Int64(offset.trimmingCharacters(in: .whitespaces)), number >= 0 else { return nil }
            return String(number)
        }
    }

    private var messageToolbar: some View {
        VStack(alignment: .leading, spacing: 7) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .bottom, spacing: 6) { fetchFields; receiveControls }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .bottom, spacing: 6) { partitionInput; startInput; countInput }
                    receiveControls
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if start == .time {
                HStack(spacing: 5) {
                    DatePicker("起始日期时间", selection: $since, in: Date(timeIntervalSince1970: 0)...Date.distantFuture,
                               displayedComponents: [.date, .hourAndMinute]).controlSize(.small).disabled(session.fetching)
                    KafkaWorkbenchChrome.hint(TimeZone.current.abbreviation(for: since) ?? localized("本地时间"))
                }
            }
            if start == .offset {
                WorkbenchField(label: localized("起始偏移量"), text: $offset, placeholder: localized("非负偏移量"))
                    .frame(maxWidth: 182).disabled(session.fetching)
            }
            KafkaWorkbenchChrome.hint(fetchHint)
            if session.fetching {
                Label(session.hasReceivePosition ? "正在接收新消息" : "正在定位起点",
                      systemImage: "dot.radiowaves.left.and.right").foregroundStyle(PanelPalette.good)
            } else if session.receiveSettings != nil {
                Label("已暂停", systemImage: "pause.circle").foregroundStyle(PanelPalette.warning)
            }
        }
    }

    private var fetchHint: String {
        if requestLimit == nil { return localized("消息保留上限为 1–500 条。") }
        if requestPosition == nil { return localized("请输入有效的非负偏移量。") }
        if start == .latest { return localized("从各分区当前末尾开始，只接收之后的新消息；不提交偏移量。") }
        if start == .offset && partition.isEmpty { return localized("每个分区从同一偏移量起接收；不提交偏移量。") }
        return localized("只在当前标签保留最近 \(requestLimit ?? 0) 条（最多 8 MiB），不加入消费组或提交偏移量。")
    }

    @ViewBuilder private var fetchFields: some View { partitionInput; startInput; countInput }

    private var partitionInput: some View {
        VStack(alignment: .leading, spacing: 4) {
            KafkaWorkbenchChrome.hint(localized("分区"))
            WorkbenchDropdown(localized("读取分区"), selection: $partition, choices: partitionChoices)
        }.frame(idealWidth: 108).disabled(session.fetching)
    }

    private var startInput: some View {
        VStack(alignment: .leading, spacing: 4) {
            KafkaWorkbenchChrome.hint(localized("起点"))
            WorkbenchDropdown(localized("读取起点"), selection: $start, choices: KafkaStart.allCases.map { ($0, localized($0.title)) })
        }.frame(idealWidth: 103).disabled(session.fetching)
    }

    private var countInput: some View {
        VStack(alignment: .leading, spacing: 4) {
            KafkaWorkbenchChrome.hint(localized("保留上限"))
            WorkbenchField(label: localized("保留上限 1–500 条"), text: $maximum, placeholder: "100")
        }.frame(width: 72).disabled(session.fetching)
    }

    private var receiveControls: some View {
        let settings = requestLimit.flatMap { count in
            requestPosition.map { KafkaReceiveSettings(partition: partition, start: start, position: $0, max: count) }
        }
        let canResume = session.receiveSettings != nil && session.receiveSettings == settings
        return HStack(spacing: 5) {
            WorkbenchAction(canResume ? "继续接收" : "开始接收", primary: true, compact: true) {
                if canResume { session.resumeReceive() }
                else if let settings { session.startReceive(settings) }
            }.disabled(session.fetching || settings == nil)
            WorkbenchAction("暂停", compact: true) { session.pauseReceive() }.disabled(!session.fetching || !session.hasReceivePosition)
            if canResume {
                WorkbenchAction("从起点重读", compact: true) {
                    if let settings { session.startReceive(settings) }
                }.disabled(session.fetching)
                .help("清除当前列表，按选定起点重新接收。")
            }
            filterButton
        }
    }

    private var filterButton: some View {
        WorkbenchAction(messageFilter.active ? "筛选已启用" : "筛选", compact: true) { showMessageFilter.toggle() }
            .popover(isPresented: $showMessageFilter, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 9) {
                    KafkaWorkbenchChrome.heading(localized("筛选消息"))
                    WorkbenchTogglePill("启用键 / 值筛选", isOn: $messageFilter.enabled)
                    WorkbenchDropdown(localized("匹配方式"), selection: $messageFilter.mode,
                                      choices: KafkaMessageMatch.allCases.map { ($0, localized($0.title)) })
                    WorkbenchField(label: localized("匹配键"), text: $messageFilter.key, placeholder: localized("键（可选）"))
                    WorkbenchField(label: localized("匹配值"), text: $messageFilter.value, placeholder: localized("值（可选）"))
                    KafkaWorkbenchChrome.hint(localized("仅筛选本标签已接收的 UTF-8 消息，区分大小写。填写两项时需同时匹配。"))
                    HStack {
                        WorkbenchAction("清除", compact: true) { messageFilter = KafkaMessageFilter() }
                        Spacer()
                        WorkbenchAction("完成", primary: true, compact: true) { showMessageFilter = false }
                    }
                }.padding(12).frame(width: 280)
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.ink).background(PanelPalette.surface)
            }
    }

    private struct MessageResults {
        let records: [KafkaRecord]
        let matches: [KafkaRecord]
        let filtering: Bool
    }

    private var messageResults: MessageResults {
        let records = session.records ?? []
        let term = recordFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtering = !term.isEmpty || messageFilter.active
        return MessageResults(records: records,
                              matches: filtering ? records.filter { messageFilter.matches($0) && $0.matches(term) } : records,
                              filtering: filtering)
    }

    private var messageSplit: some View {
        let results = messageResults
        return GeometryReader { geometry in
            let split = KafkaMessageSplit(width: geometry.size.width)
            let startingWidth = split.clampedListWidth(split.availableWidth * messageListFraction)
            let leftWidth = split.clampedListWidth(startingWidth + messageDividerDelta)
            HStack(spacing: 0) {
                messageListPane(results, expanded: true)
                    .padding(.trailing, 8).frame(width: leftWidth)
                    .frame(maxHeight: .infinity, alignment: .topLeading).clipped()
                KafkaMessageDivider(split: split, leftWidth: leftWidth, fraction: $messageListFraction,
                                    hovered: $messageDividerHovered, delta: $messageDividerDelta)
                ScrollView {
                    messageInspector(results, valuePreviewHeight: max(244, geometry.size.height - 158))
                        .padding(.leading, 8).padding(.bottom, 4)
                }.frame(width: split.availableWidth - leftWidth)
                    .frame(maxHeight: .infinity, alignment: .topLeading).clipped()
            }
        }
    }

    private var compactMessageResults: some View {
        let results = messageResults
        return VStack(alignment: .leading, spacing: 10) {
            messageListPane(results, expanded: false)
            KafkaWorkbenchChrome.rule
            messageInspector(results, valuePreviewHeight: 244)
        }
    }

    private func messageListPane(_ results: MessageResults, expanded: Bool) -> some View {
        let records = results.records, matches = results.matches
        return VStack(alignment: .leading, spacing: 7) {
            KafkaWorkbenchChrome.heading(localized("消息列表"))
            WorkbenchField(label: localized("筛选已读取的消息"), text: $recordFilter,
                           placeholder: localized("筛选偏移量、键、值或消息头"), icon: "magnifyingglass")
            KafkaWorkbenchChrome.hint(results.filtering ? localized("匹配 \(matches.count) / \(records.count) 条") : localized("当前保留 \(records.count) 条"))
            if !matches.isEmpty {
                if expanded { recordList(matches).frame(maxHeight: .infinity) }
                else { recordList(matches).frame(height: min(194, CGFloat(matches.count) * 27 + 8)) }
            } else if records.isEmpty {
                KafkaWorkbenchChrome.hint(session.receiveSettings == nil ? localized("选择起点后，点击「开始接收」。") : localized("尚未收到消息。"))
            } else {
                KafkaWorkbenchChrome.hint(localized("没有匹配消息。清除筛选条件可查看当前保留的消息。"))
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func messageInspector(_ results: MessageResults, valuePreviewHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                KafkaWorkbenchChrome.heading(localized("消息详情"))
                Spacer(minLength: 4)
                if session.inspectedRecord != nil {
                    WorkbenchAction("关闭详情", compact: true) { session.selectRecord(nil) }
                }
            }
            if let selected = session.inspectedRecord {
                if !results.records.contains(where: { $0.id == selected.id }) {
                    KafkaWorkbenchChrome.hint(localized("这条消息已滚出列表，详情仍保留。"))
                } else if results.filtering && !results.matches.contains(where: { $0.id == selected.id }) {
                    KafkaWorkbenchChrome.hint(localized("当前筛选隐藏了这条消息，详情仍保留。"))
                }
                KafkaRecordInspector(
                    session: session,
                    record: selected,
                    valuePreviewHeight: valuePreviewHeight,
                    onReplay: { replayTargetRecord = selected }
                ).id(selected.id)
            } else {
                KafkaWorkbenchChrome.hint(localized("从消息列表选择一条记录，即可查看键、值和消息头。"))
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func recordList(_ records: [KafkaRecord]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(records) { record in
                    let selected = record.id == session.selectedRecord
                    Button { session.selectRecord(record) } label: {
                        HStack(spacing: 9) {
                            Text("P\(record.id.partition) / \(record.id.offset)")
                                .font(.system(size: 11, weight: .medium, design: .monospaced)).lineLimit(1)
                            if let comp = record.compression, !comp.isEmpty {
                                Text(verbatim: comp.uppercased())
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(PanelPalette.warning)
                                    .padding(.horizontal, 4).padding(.vertical, 1)
                                    .background(PanelPalette.warning.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
                            }
                            if let fmt = record.schemaFormat {
                                Text(verbatim: fmt)
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(PanelPalette.good)
                                    .padding(.horizontal, 4).padding(.vertical, 1)
                                    .background(PanelPalette.good.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
                            }
                            Text(verbatim: record.decodedJSON ?? record.decompressedValue ?? preview(record.key ?? record.value))
                                .lineLimit(1).foregroundStyle(PanelPalette.muted)
                            Spacer(minLength: 0)
                            Text(verbatim: record.timestamp?.formatted(date: .omitted, time: .standard) ?? "—")
                                .foregroundStyle(PanelPalette.muted).monospacedDigit().lineLimit(1)
                        }.padding(.horizontal, 7).frame(minHeight: 25).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: selected ? PanelPalette.selected : .clear))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityHint("查看分区 \(record.id.partition)、偏移量 \(record.id.offset) 的消息")
                }
            }.padding(4)
        }.background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
    }

    private func preview(_ data: Data?) -> String {
        guard let data else { return "null" }
        if data.isEmpty { return localized("空数据") }
        let prefix = data.prefix(100)
        for drop in 0...min(3, prefix.count - 1) {
            if let text = String(data: prefix.dropLast(drop), encoding: .utf8) {
                return text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
                    + (prefix.count < data.count ? "…" : "")
            }
            if prefix.count == data.count { break }
        }
        return localized("二进制，\(data.count) 字节")
    }

    @ViewBuilder private var partitionDetails: some View {
        if let rows = session.partitions {
            HStack {
                KafkaWorkbenchChrome.hint(localized("末尾偏移量是下一条消息的位置；与起始偏移量的差值不等于消息数。"))
                Spacer()
                if !internalTopic, let topic = session.selection {
                    WorkbenchAction("分区扩容…", compact: true) {
                        adminSheet = .createPartitions(topic: topic, currentCount: rows.count)
                    }
                    .disabled(session.writing)
                }
            }
            dataTable([(localized("分区"), 48), (localized("Leader"), 60), (localized("副本"), 90), (localized("ISR"), 80), (localized("起始偏移量"), 105), (localized("末尾偏移量"), 105)],
                      rows: rows.map { row in (0..<6).map { row.text($0) } })
        } else if !session.detailLoading { KafkaWorkbenchChrome.hint(localized("未加载分区。可使用刷新按钮重试。")) }
    }

    @ViewBuilder private var configDetails: some View {
        if let rows = session.configs {
            if !internalTopic, let topic = session.selection {
                HStack {
                    KafkaWorkbenchChrome.hint(localized("可动态覆盖主题级配置项（如保留时长、清理策略等）。"))
                    Spacer()
                    WorkbenchAction("修改主题配置…", compact: true) {
                        let pairs = rows.filter { $0.text(3) != "true" }.map { (key: $0.text(0), value: $0.text(1)) }
                        adminSheet = .alterConfigs(topic: topic, existing: pairs)
                    }
                    .disabled(session.writing)
                }
            }
            dataTable([(localized("名称"), 225), (localized("值"), 180), (localized("来源"), 145)], rows: rows.map { row in
                [row.text(0), row.text(3) == "true" ? localized("已隐藏（敏感）") : row.text(1), row.text(2)]
            })
        } else if !session.detailLoading { KafkaWorkbenchChrome.hint(localized("未加载配置。可使用刷新按钮重试。")) }
    }

    @ViewBuilder private func consumerGroupDetails(_ name: String) -> some View {
        HStack {
            KafkaWorkbenchChrome.heading(name)
            Spacer()
            WorkbenchAction("重置偏移量…", compact: true) {
                let offsetTopics = Array(Set((session.groupDetails ?? []).filter { $0.kind == "offset" }.map { $0.text(0) })).sorted()
                adminSheet = .resetOffsets(group: name, topics: offsetTopics)
            }
            .disabled(session.writing)
        }
        if let state = session.entries.first(where: { $0.text(0) == name })?.text(1), !state.isEmpty {
            Label { Text(verbatim: state) } icon: { Image(systemName: "person.2") }.foregroundStyle(PanelPalette.muted)
        }
        if session.detailLoading { WorkbenchActivityLine(height: 2) }
        if let rows = session.groupDetails {
            KafkaWorkbenchChrome.heading(localized("已提交偏移量"))
            dataTable([(localized("主题"), 175), (localized("分区"), 48), (localized("已提交"), 82), (localized("末尾"), 82), (localized("Lag"), 82)],
                      rows: rows.filter { $0.kind == "offset" }.map { row in (0..<5).map { row.text($0) } })
            KafkaWorkbenchChrome.hint(localized("Lag 为末尾与已提交偏移量的差值；未知值显示为破折号。"))
            KafkaWorkbenchChrome.rule
            let members = rows.filter { $0.kind == "member" }
            KafkaWorkbenchChrome.heading(localized("活跃成员（\(members.count)）"))
            dataTable([(localized("成员 ID"), 200), (localized("客户端 ID"), 145), (localized("主机"), 99), (localized("分配分区"), 160)],
                      rows: members.map { row in (0..<4).map { row.text($0) } })
        } else if !session.detailLoading { KafkaWorkbenchChrome.hint(localized("未加载消费组详情。可使用刷新按钮重试。")) }
    }

    @ViewBuilder private var plot: some View {
        KafkaWorkbenchChrome.heading(localized("当前消息分布"))
        if let records = session.records, !records.isEmpty {
            let counts = Dictionary(grouping: records, by: { $0.id.partition }).mapValues(\.count)
            let largest = max(1, counts.values.max() ?? 1)
            KafkaWorkbenchChrome.hint(localized("按分区统计当前保留的 \(records.count) 条消息；不是主题的全部消息。"))
            VStack(spacing: 0) {
                ForEach(counts.keys.sorted(), id: \.self) { partition in
                    let count = counts[partition, default: 0]
                    HStack(spacing: 10) {
                        Text("分区 \(partition)").frame(width: 59, alignment: .leading)
                        GeometryReader { geometry in
                            RoundedRectangle(cornerRadius: 3).fill(PanelPalette.track)
                                .overlay(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: 3).fill(PanelPalette.accent)
                                        .frame(width: geometry.size.width * CGFloat(count) / CGFloat(largest))
                                }
                        }.frame(height: 6).accessibilityHidden(true)
                        Text("\(count) 条").frame(width: 45, alignment: .trailing)
                    }
                    .font(.system(size: 11, design: .monospaced)).padding(.horizontal, 9).frame(minHeight: 27)
                    .accessibilityElement(children: .combine).help("分区 \(partition)：当前保留 \(count) 条消息")
                }
            }.background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
        } else {
            KafkaWorkbenchChrome.hint(localized("在消息页开始接收后，即可查看按分区统计的消息数。"))
        }
    }

    private func valueLine(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(name).foregroundStyle(PanelPalette.muted).frame(width: 72, alignment: .leading)
            Text(verbatim: value.isEmpty ? "—" : value).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
        }
    }

    @ViewBuilder private func dataTable(_ headers: [(String, CGFloat)], rows: [[String]]) -> some View {
        if rows.isEmpty { KafkaWorkbenchChrome.hint(localized("没有数据。")) }
        else {
            ScrollView(.horizontal) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 9) {
                        ForEach(headers.indices, id: \.self) { index in
                            Text(headers[index].0).frame(width: headers[index].1, alignment: .leading)
                                .fontWeight(.semibold).foregroundStyle(PanelPalette.muted)
                        }
                    }.padding(7)
                    KafkaWorkbenchChrome.rule
                    ForEach(rows.indices, id: \.self) { index in
                        HStack(alignment: .top, spacing: 9) {
                            ForEach(headers.indices, id: \.self) { column in
                                let value = rows[index][column]
                                Text(verbatim: value.isEmpty ? "—" : value)
                                    .font(.system(size: 11, design: .monospaced)).lineLimit(2)
                                    .frame(width: headers[column].1, alignment: .leading)
                                    .help(value).textSelection(.enabled)
                                    .workbenchContextMenu(headers[column].0) {
                                        [WorkbenchPopupItem(localized("复制单元格"), icon: "doc.on.doc") {
                                            KafkaSelectablePreview.copyPlainText(value)
                                        }]
                                    }
                            }
                        }.padding(7)
                        if index != rows.count - 1 { KafkaWorkbenchChrome.rule }
                    }
                }.fixedSize(horizontal: true, vertical: false)
            }
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
        }
    }

    private func openDraft(_ kind: KafkaWrite.Kind) {
        guard session.ready, !session.writing, kind == .create || session.selection != nil else { return }
        draft = KafkaWriteDraft(kind: kind, cluster: session.clusterID, endpoint: session.bootstrap, name: session.selection ?? "",
                                context: session.context, selection: session.selectionContext, partitions: partitionChoices)
    }

    private func iconButton(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 11, weight: .medium)).frame(width: 24, height: 24)
        }.buttonStyle(WorkbenchButton(ink: PanelPalette.accent)).help(title).accessibilityLabel(title)
    }
}

private extension KafkaRow {
    var entryID: String { text(0) }
}

private enum KafkaMessageMatch: CaseIterable {
    case contains, equals, startsWith, endsWith

    var title: LocalizedStringResource {
        switch self {
        case .contains: "包含"
        case .equals: "等于"
        case .startsWith: "开头是"
        case .endsWith: "结尾是"
        }
    }

    func matches(_ text: String, _ pattern: String) -> Bool {
        switch self {
        case .contains: text.contains(pattern)
        case .equals: text == pattern
        case .startsWith: text.hasPrefix(pattern)
        case .endsWith: text.hasSuffix(pattern)
        }
    }
}

private struct KafkaMessageFilter: Equatable {
    var enabled = false
    var mode = KafkaMessageMatch.contains
    var key = ""
    var value = ""

    var active: Bool { enabled && (!key.isEmpty || !value.isEmpty) }

    func matches(_ record: KafkaRecord) -> Bool {
        guard active else { return true }
        func match(_ bytes: Data?, pattern: String) -> Bool {
            guard !pattern.isEmpty else { return true }
            guard let bytes, let text = String(data: bytes, encoding: .utf8) else { return false }
            return mode.matches(text, pattern)
        }
        return match(record.key, pattern: key) && match(record.value, pattern: value)
    }
}

private extension KafkaRecord {
    func matches(_ term: String) -> Bool {
        term.isEmpty || String(id.offset).contains(term) || String(id.partition).contains(term)
            || headers.localizedStandardContains(term)
            || decodedJSON?.localizedStandardContains(term) == true
            || decompressedValue?.localizedStandardContains(term) == true
            || timestamp?.formatted(date: .numeric, time: .standard).localizedStandardContains(term) == true
            || [key, value].contains { bytes in
                bytes.flatMap { String(data: $0, encoding: .utf8) }?.localizedStandardContains(term) == true
            }
    }
}

@MainActor
enum KafkaWorkbenchChrome {
    static var rule: some View {
        Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true)
    }

    static func heading(_ text: String) -> some View {
        Text(verbatim: text).font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
    }

    static func hint(_ text: String) -> some View {
        Text(verbatim: text).foregroundStyle(PanelPalette.muted).fixedSize(horizontal: false, vertical: true)
    }
}
