import SwiftUI

@MainActor
struct MQTTWorkbench: View {
    @Environment(\.locale) private var locale

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    let session: MQTTWorkbenchSession
    @FocusState private var payloadFocused: Bool
    @State private var historyEncoding = HistoryEncoding.automatic
    @State private var historyDirection = HistoryDirection.all
    @State private var historyTopic = ""
    @State private var historyPayload = ""
    @State private var expandedHistory: Set<UUID> = []
    @State private var showUserProperties = false
    @State private var showTopicTree = true

    private var canAct: Bool { session.phase == .connected && session.canChangeSubscriptions }
    private var filteredHistory: [MQTTHistoryItem] {
        session.history.filter { item in
            guard historyDirection == .all || item.incoming == (historyDirection == .incoming) else { return false }
            guard historyTopic.isEmpty || item.topic.range(of: historyTopic, options: .literal) != nil else { return false }
            return historyPayload.isEmpty || (!item.payload.isEmpty && historyEncoding.render(item, empty: localized("空负载")).localizedCaseInsensitiveContains(historyPayload))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let details = session.connectionDetails {
                        let client = session.connectedClientID
                        Text(verbatim: localized(details) + (client.isEmpty ? "" : " / \(client)"))
                            .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                            .textSelection(.enabled)
                    } else if session.phase == .disconnected {
                        Text("保存的订阅仅在手动连接 Broker 成功后恢复。")
                            .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 16) {
                            publishPanel.frame(minWidth: 300, maxWidth: .infinity, alignment: .leading)
                            subscribePanel.frame(minWidth: 265, maxWidth: .infinity, alignment: .leading)
                        }
                        VStack(alignment: .leading, spacing: 14) {
                            publishPanel
                            rule
                            subscribePanel
                        }
                    }
                    rule
                    if !session.history.isEmpty {
                        MQTTTelemetrySparklineView(history: session.history, topicFilter: historyTopic)
                        if showTopicTree {
                            MQTTTopicHierarchyTreeView(history: session.history, selectedTopicFilter: $historyTopic)
                        }
                        rule
                    }
                    historyPanel
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !session.notice.isEmpty {
                rule
                Label(session.notice, systemImage: session.hasError ? "exclamationmark.circle" : session.busy ? "ellipsis.circle" : "checkmark.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(session.hasError ? PanelPalette.error : PanelPalette.muted)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
    }

    private var publishPanel: some View {
        @Bindable var session = session
        return VStack(alignment: .leading, spacing: 8) {
            sectionTitle(localized("发布消息"))
            WorkbenchField(label: localized("发布主题"), text: $session.publishTopic, placeholder: localized("主题，例如 sensors/room1"))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    publishQoS($session.publishQoS).frame(width: 86)
                    publishEncoding($session.encoding).frame(width: 86)
                    retainToggle($session.retain).fixedSize()
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        publishQoS($session.publishQoS)
                        publishEncoding($session.encoding)
                    }
                    retainToggle($session.retain)
                }
            }
            TextEditor(text: $session.publishPayload)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .focused($payloadFocused)
                .frame(height: 86)
                .padding(3)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(payloadFocused ? PanelPalette.accent : PanelPalette.track).allowsHitTesting(false) }
                .overlay(alignment: .topLeading) {
                    if session.publishPayload.isEmpty {
                        Text("负载（可留空）").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                            .padding(.horizontal, 9).padding(.vertical, 7).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .accessibilityLabel("发布负载")

            if session.activeVersion == .v5 {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        WorkbenchTogglePill("MQTT 5.0 用户属性 (User Properties)", isOn: $showUserProperties)
                        Spacer()
                        if showUserProperties {
                            WorkbenchAction("+ 属性", compact: true) {
                                session.publishUserProperties.append(MQTTUserProperty())
                            }
                        }
                    }
                    if showUserProperties {
                        ForEach($session.publishUserProperties) { $prop in
                            HStack(spacing: 6) {
                                WorkbenchField(label: localized("属性名"), text: $prop.key, placeholder: "trace-id")
                                    .frame(width: 120)
                                WorkbenchField(label: localized("属性值"), text: $prop.value, placeholder: "value")
                                Button {
                                    let pid = prop.id
                                    session.publishUserProperties.removeAll { $0.id == pid }
                                } label: {
                                    Image(systemName: "minus.circle").foregroundStyle(PanelPalette.muted)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                WorkbenchAction("发布", primary: true) { Task { await session.publish() } }
                    .disabled(!canAct || session.publishTopic.isEmpty)
                WorkbenchDropdown(
                    label: localized("定时发布周期"),
                    selection: $session.periodicIntervalSeconds,
                    choices: [
                        (1.0, localized("每 1 秒")),
                        (2.0, localized("每 2 秒")),
                        (5.0, localized("每 5 秒")),
                        (10.0, localized("每 10 秒"))
                    ]
                ) { EmptyView() }
                .frame(width: 96)
                .disabled(session.periodicPublishing)
                WorkbenchAction(
                    session.periodicPublishing ? "停止定时 (\(session.periodicSentCount))" : "定时发布",
                    destructive: session.periodicPublishing,
                    compact: true
                ) {
                    session.togglePeriodicPublish()
                }
                .disabled(session.phase != .connected || (!session.periodicPublishing && session.publishTopic.isEmpty))
            }
        }
    }

    private func publishQoS(_ selection: Binding<UInt8>) -> some View {
        qosDropdown(localized("发布 QoS"), selection: selection, maximum: session.maxPublishQoS)
    }

    private func publishEncoding(_ selection: Binding<MQTTPayloadEncoding>) -> some View {
        WorkbenchDropdown(label: localized("发布负载编码"), selection: selection,
                          choices: MQTTPayloadEncoding.allCases.map { ($0, localized($0.title)) }) { EmptyView() }
    }

    private func retainToggle(_ selection: Binding<Bool>) -> some View {
        WorkbenchTogglePill("保留消息", isOn: selection)
            .disabled(!session.canRetain)
            .help(session.canRetain ? "让服务器保留此主题的最后一条消息；发布空负载可清除保留消息" : "服务器不支持保留消息")
    }

    private var subscribePanel: some View {
        @Bindable var session = session
        let rows = session.subscriptionRows
        return VStack(alignment: .leading, spacing: 8) {
            sectionTitle(localized("订阅主题"))
            WorkbenchField(label: localized("主题筛选器"), text: $session.subscribeFilter, placeholder: localized("筛选器，例如 sensors/+ 或 sensors/#"))
            HStack(spacing: 8) {
                qosDropdown(localized("订阅 QoS"), selection: $session.subscribeQoS, maximum: 2).frame(width: 86)
                WorkbenchAction("订阅并保存", primary: true) { Task { await session.subscribe() } }
                    .disabled(!canAct || session.subscribeFilter.isEmpty)
            }
            if rows.isEmpty {
                Text("当前没有订阅。").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            HStack(spacing: 6) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: row.filter)
                                        .font(.system(size: 11, design: .monospaced)).lineLimit(1)
                                        .truncationMode(.middle).help(row.filter).textSelection(.enabled)
                                    let status = subscriptionStatus(row)
                                    Text(verbatim: status).font(.system(size: 10)).lineLimit(1).help(status)
                                        .foregroundStyle(row.pending == nil ? PanelPalette.muted : PanelPalette.warning)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                WorkbenchAction(row.activeQoS == nil ? "移除保存" : "取消订阅", compact: true) {
                                    Task { await session.unsubscribe(row.filter) }
                                }.disabled(!session.canChangeSubscriptions || (row.activeQoS == nil && row.savedQoS == nil))
                            }
                            .padding(.horizontal, 6)
                            .frame(height: 36)
                            rule
                        }
                    }
                }
                .frame(height: min(4, CGFloat(rows.count)) * 37)
                .background(PanelPalette.listing)
            }
        }
    }

    private func subscriptionStatus(_ row: MQTTSubscriptionRow) -> String {
        [row.savedQoS.map { localized("已保存 QoS \($0)") },
         row.activeQoS.map { localized("已生效 QoS \($0)") }, row.pending.map { localized($0.title) }]
            .compactMap { $0 }.joined(separator: "  /  ")
    }

    private var historyPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionTitle(localized("消息记录"))
                Spacer(minLength: 4)
                if !session.history.isEmpty {
                    WorkbenchTogglePill("主题树", isOn: $showTopicTree)
                    WorkbenchDropdown(label: localized("预览负载编码"), selection: $historyEncoding,
                                      choices: HistoryEncoding.allCases.map { ($0, localized($0.title)) }) { EmptyView() }
                        .frame(width: 96)
                    WorkbenchAction("清空记录", compact: true, action: session.clearHistory)
                }
            }
            if session.history.isEmpty {
                Text(session.phase == .connected ? "发布或订阅主题后，在这里查看消息。" : "连接 Broker 后，在这里查看收发消息。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted).padding(.vertical, 4)
            } else {
                historyFilters
                let matches = filteredHistory
                if matches.isEmpty {
                    Text("没有消息符合当前筛选条件。").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                } else {
                    // An independently bounded viewport keeps off-screen log rows out of layout.
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(matches) { item in
                                historyRow(item)
                                rule
                            }
                        }
                    }
                    .frame(height: 300)
                    .accessibilityLabel("消息记录")
                    .background(PanelPalette.listing)
                    .tint(PanelPalette.accent)
                }
            }
        }
        .onChange(of: session.history.last?.id) {
            if !expandedHistory.isEmpty { expandedHistory.formIntersection(session.history.map(\.id)) }
        }
    }

    private var historyFilters: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                historyDirectionPicker
                historyTopicField.frame(minWidth: 100)
                historyPayloadField.frame(minWidth: 120)
            }
            VStack(alignment: .leading, spacing: 6) {
                historyDirectionPicker
                historyTopicField
                historyPayloadField
            }
        }
    }

    private var historyDirectionPicker: some View {
        WorkbenchDropdown(label: localized("消息方向"), selection: $historyDirection,
                          choices: HistoryDirection.allCases.map { ($0, localized($0.title)) }) { EmptyView() }
            .frame(width: 86)
    }

    private var historyTopicField: some View {
        WorkbenchField(label: localized("筛选记录主题"), text: $historyTopic, placeholder: localized("按主题筛选"))
    }

    private var historyPayloadField: some View {
        WorkbenchField(label: localized("筛选记录负载预览"), text: $historyPayload, placeholder: localized("按负载预览筛选"))
            .help("在所选编码的负载预览中查找；每条消息最多保留前 64 KiB")
    }

    private func historyRow(_ item: MQTTHistoryItem) -> some View {
        DisclosureGroup(isExpanded: Binding(get: { expandedHistory.contains(item.id) }, set: {
            if $0 { expandedHistory.insert(item.id) } else { expandedHistory.remove(item.id) }
        })) {
            if expandedHistory.contains(item.id) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(verbatim: item.topic).textSelection(.enabled)
                        if historyEncoding == .automatic, item.formattedJSON != nil {
                            Text("JSON")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(PanelPalette.accent)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(PanelPalette.selected, in: Capsule())
                        }
                    }
                    if !item.userProperties.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(item.userProperties) { prop in
                                HStack(spacing: 6) {
                                    Text(verbatim: prop.key)
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(PanelPalette.accent)
                                    Text(verbatim: "=")
                                        .foregroundStyle(PanelPalette.muted)
                                    Text(verbatim: prop.value)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(PanelPalette.ink)
                                }
                            }
                        }
                        .padding(5)
                        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 4))
                    }
                    Text(verbatim: historyEncoding.render(item, empty: localized("空负载")))
                        .foregroundStyle(PanelPalette.ink).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if item.payload.count < item.byteCount {
                        Text("仅显示前 \(item.payload.count) 字节").foregroundStyle(PanelPalette.warning)
                    }
                }
                .font(.system(size: 11, design: .monospaced)).padding(.vertical, 5)
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(item.incoming ? "接收" : "发出")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(item.incoming ? PanelPalette.good : PanelPalette.accent)
                    Text(verbatim: item.topic).font(.system(size: 11, design: .monospaced))
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(item.time, style: .time).font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                }
                Text(item.retain
                     ? "QoS \(item.qos)  /  \(item.byteCount) 字节  /  保留\(item.userProperties.isEmpty ? "" : "  /  \(item.userProperties.count) 属性")"
                     : "QoS \(item.qos)  /  \(item.byteCount) 字节\(item.userProperties.isEmpty ? "" : "  /  \(item.userProperties.count) 属性")")
                    .font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
            }
            .lineLimit(1)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
    }

    private func qosDropdown(_ label: String, selection: Binding<UInt8>, maximum: UInt8) -> some View {
        WorkbenchDropdown(label: label, selection: selection,
                          choices: (0...maximum).map { ($0, localized("QoS \($0)")) }) { EmptyView() }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
    }

    private var rule: some View {
        Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true)
    }

    private enum HistoryDirection: CaseIterable {
        case all, incoming, outgoing

        var title: LocalizedStringResource {
            switch self {
            case .all: "全部方向"
            case .incoming: "接收"
            case .outgoing: "发出"
            }
        }
    }

    private enum HistoryEncoding: CaseIterable {
        case automatic, raw, hex, base64

        var title: LocalizedStringResource {
            switch self {
            case .automatic: "自动美化"
            case .raw: "原文"
            case .hex: "Hex"
            case .base64: "Base64"
            }
        }

        func render(_ item: MQTTHistoryItem, empty: @autoclosure () -> String) -> String {
            guard !item.payload.isEmpty else { return empty() }
            switch self {
            case .automatic: return item.formattedJSON ?? item.preview
            case .raw: return item.preview
            case .hex: return item.payload.map { String(format: "%02X", $0) }.joined(separator: " ")
            case .base64: return item.payload.base64EncodedString()
            }
        }
    }
}
