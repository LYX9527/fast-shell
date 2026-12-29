import Foundation
import SwiftUI
import WorkbenchUI

enum KafkaAdminSheetKind: Identifiable {
    case resetOffsets(group: String, topics: [String])
    case alterConfigs(topic: String, existing: [(key: String, value: String)])
    case createPartitions(topic: String, currentCount: Int)

    var id: String {
        switch self {
        case let .resetOffsets(group, _): "reset:\(group)"
        case let .alterConfigs(topic, _): "configs:\(topic)"
        case let .createPartitions(topic, _): "parts:\(topic)"
        }
    }
}

struct KafkaAdminSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    let kind: KafkaAdminSheetKind
    let session: KafkaWorkbenchSession

    var body: some View {
        switch kind {
        case let .resetOffsets(group, topics):
            KafkaResetGroupOffsetsSheet(group: group, topics: topics, session: session, onClose: { dismiss() })
        case let .alterConfigs(topic, existing):
            KafkaAlterTopicConfigsSheet(topic: topic, existing: existing, session: session, onClose: { dismiss() })
        case let .createPartitions(topic, currentCount):
            KafkaCreatePartitionsSheet(topic: topic, currentCount: currentCount, session: session, onClose: { dismiss() })
        }
    }
}

private struct KafkaResetGroupOffsetsSheet: View {
    @Environment(\.locale) private var locale
    let group: String
    let topics: [String]
    let session: KafkaWorkbenchSession
    let onClose: () -> Void

    @State private var topic = ""
    @State private var partitionsCSV = ""
    @State private var mode: KafkaStart = .earliest
    @State private var offsetText = "0"
    @State private var targetDate = Date()
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            KafkaWorkbenchChrome.heading(WorkbenchLocalization.string("重置消费组偏移量 (resetGroupOffsets)", locale: locale))
            Text(verbatim: "\(WorkbenchLocalization.string("目标消费组：", locale: locale))\(group)")
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))

            if session.isProductionEnvironment {
                HStack(alignment: .top, spacing: 6) {
                    WorkbenchSVGIcon("triangle-alert", size: 13)
                        .padding(.top, 1)
                    Text("当前 Kafka 连接处于 PROD 生产环境，重置偏移量将改变消费组位点，请确认无活跃消费者正在运行！")
                }
                .font(.system(size: 11))
                .foregroundStyle(PanelPalette.error)
            } else {
                KafkaWorkbenchChrome.hint(WorkbenchLocalization.string("提示：仅当消费组无活跃消费者成员（Empty 状态）时可安全提交重置。", locale: locale))
            }

            if topics.isEmpty {
                WorkbenchField(
                    label: WorkbenchLocalization.string("目标主题 (Topic)", locale: locale),
                    text: $topic,
                    placeholder: "app.events"
                )
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("目标主题 (Topic)").font(.system(size: 11, weight: .medium))
                    WorkbenchDropdown(
                        WorkbenchLocalization.string("目标主题", locale: locale),
                        selection: $topic,
                        choices: topics.map { ($0, $0) }
                    )
                }
            }

            WorkbenchField(
                label: WorkbenchLocalization.string("指定分区（逗号分隔，留空表示该主题全部分区）", locale: locale),
                text: $partitionsCSV,
                placeholder: WorkbenchLocalization.string("留空重置全部分区，或如 0,1,2", locale: locale)
            )

            VStack(alignment: .leading, spacing: 4) {
                Text("重置策略").font(.system(size: 11, weight: .medium))
                WorkbenchDropdown(
                    WorkbenchLocalization.string("重置策略", locale: locale),
                    selection: $mode,
                    choices: KafkaStart.allCases.map { ($0, WorkbenchLocalization.string($0.title, locale: locale)) }
                )
            }

            if mode == .offset {
                WorkbenchField(
                    label: WorkbenchLocalization.string("目标偏移量 (Offset)", locale: locale),
                    text: $offsetText,
                    placeholder: "0"
                )
            } else if mode == .time {
                DatePicker(
                    "目标时间点",
                    selection: $targetDate,
                    displayedComponents: [.date, .hourAndMinute]
                )
                .controlSize(.small)
            }

            if let errorMessage {
                Text(verbatim: errorMessage).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            }

            HStack {
                Spacer()
                WorkbenchAction("取消", compact: true, action: onClose)
                WorkbenchAction("确认重置位点", primary: true, compact: true) {
                    submit()
                }
                .disabled(topic.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 460)
        .font(.system(size: 11.5))
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .onAppear {
            if topic.isEmpty { topic = topics.first ?? "" }
        }
    }

    private func submit() {
        let cleanTopic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTopic.isEmpty else { return }
        let pointStr: String
        switch mode {
        case .earliest, .latest:
            pointStr = ""
        case .offset:
            guard let v = Int64(offsetText.trimmingCharacters(in: .whitespaces)), v >= 0 else {
                errorMessage = WorkbenchLocalization.string("请输入有效的非负整数偏移量。", locale: locale)
                return
            }
            pointStr = String(v)
        case .time:
            pointStr = String(max(0, Int64(targetDate.timeIntervalSince1970 * 1000)))
        }
        let write = KafkaWrite(
            cluster: session.clusterID,
            endpoint: session.bootstrap,
            target: "\(group) / \(cleanTopic)",
            context: session.context,
            selection: session.selectionContext,
            summary: WorkbenchLocalization.string("重置消费组偏移量 (\(mode.rawValue))", locale: locale),
            mutation: .resetGroupOffsets(
                group: group,
                topic: cleanTopic,
                partitionsCSV: partitionsCSV.trimmingCharacters(in: .whitespaces),
                mode: mode.rawValue,
                point: pointStr
            )
        )
        session.write(write)
        onClose()
    }
}

private struct KafkaAlterTopicConfigsSheet: View {
    struct ConfigDraftRow: Identifiable {
        let id = UUID()
        var key: String
        var value: String
        var resetToDefault: Bool = false
    }

    @Environment(\.locale) private var locale
    let topic: String
    let existing: [(key: String, value: String)]
    let session: KafkaWorkbenchSession
    let onClose: () -> Void

    @State private var rows: [ConfigDraftRow] = []
    @State private var errorMessage: String?

    private static let presets = [
        ("retention.ms", "604800000"),
        ("cleanup.policy", "delete"),
        ("max.message.bytes", "1048588"),
        ("min.insync.replicas", "1")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            KafkaWorkbenchChrome.heading(WorkbenchLocalization.string("修改主题动态配置 (alterTopicConfigs)", locale: locale))
            Text(verbatim: "\(WorkbenchLocalization.string("目标主题：", locale: locale))\(topic)")
                .font(.system(size: 11.5, design: .monospaced))

            HStack(spacing: 6) {
                Text("快捷添加：").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                ForEach(Self.presets, id: \.0) { preset in
                    WorkbenchAction(LocalizedStringResource(stringLiteral: preset.0), compact: true) {
                        if !rows.contains(where: { $0.key == preset.0 }) {
                            let currentVal = existing.first(where: { $0.key == preset.0 })?.value ?? preset.1
                            rows.append(ConfigDraftRow(key: preset.0, value: currentVal))
                        }
                    }
                }
                Spacer()
                WorkbenchAction("+ 自定义项", compact: true) {
                    rows.append(ConfigDraftRow(key: "", value: ""))
                }
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach($rows) { $row in
                        HStack(spacing: 6) {
                            WorkbenchField(label: "config.key", text: $row.key, placeholder: "config.key")
                                .font(.system(size: 11, design: .monospaced))
                                .frame(width: 195)
                            if row.resetToDefault {
                                Text("恢复 Broker 默认值")
                                    .font(.system(size: 11))
                                    .foregroundStyle(PanelPalette.warning)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                WorkbenchField(label: "value", text: $row.value, placeholder: "value")
                                    .font(.system(size: 11, design: .monospaced))
                            }
                            WorkbenchCheckbox("恢复默认", isOn: $row.resetToDefault, compact: true)
                            Button {
                                let targetID = row.id
                                rows.removeAll { $0.id == targetID }
                            } label: {
                                Image(systemName: "minus.circle").foregroundStyle(PanelPalette.muted)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(8)
            }
            .frame(height: 190)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))

            if let errorMessage {
                Text(verbatim: errorMessage).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            }

            HStack {
                Spacer()
                WorkbenchAction("取消", compact: true, action: onClose)
                WorkbenchAction("应用配置变更", primary: true, compact: true) {
                    submit()
                }
                .disabled(rows.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 560)
        .font(.system(size: 11.5))
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .onAppear {
            if rows.isEmpty {
                let commonKeys: Set<String> = ["retention.ms", "retention.bytes", "cleanup.policy", "max.message.bytes", "min.insync.replicas"]
                let seed = existing.filter { commonKeys.contains($0.key) }.map { ConfigDraftRow(key: $0.key, value: $0.value) }
                rows = seed.isEmpty ? [ConfigDraftRow(key: "retention.ms", value: "604800000")] : seed
            }
        }
    }

    private func submit() {
        struct WireItem: Encodable {
            let key: String
            let value: String?
            let delete: Bool
        }
        let valid = rows.filter { !$0.key.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !valid.isEmpty else {
            errorMessage = WorkbenchLocalization.string("请至少填写一项有效的配置键名。", locale: locale)
            return
        }
        let items = valid.map { r in
            WireItem(
                key: r.key.trimmingCharacters(in: .whitespaces),
                value: r.resetToDefault ? nil : r.value,
                delete: r.resetToDefault
            )
        }
        guard let encoded = try? JSONEncoder().encode(items) else { return }
        let jsonStr = String(decoding: encoded, as: UTF8.self)
        let write = KafkaWrite(
            cluster: session.clusterID,
            endpoint: session.bootstrap,
            target: topic,
            context: session.context,
            selection: session.selectionContext,
            summary: WorkbenchLocalization.string("修改 \(items.count) 项主题配置", locale: locale),
            mutation: .alterTopicConfigs(topic: topic, configsJSON: jsonStr)
        )
        session.write(write)
        onClose()
    }
}

private struct KafkaCreatePartitionsSheet: View {
    @Environment(\.locale) private var locale
    let topic: String
    let currentCount: Int
    let session: KafkaWorkbenchSession
    let onClose: () -> Void

    @State private var targetTotalText = ""
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            KafkaWorkbenchChrome.heading(WorkbenchLocalization.string("主题分区扩容 (createPartitions)", locale: locale))
            Text(verbatim: "\(WorkbenchLocalization.string("目标主题：", locale: locale))\(topic)（\(WorkbenchLocalization.string("当前分区数：", locale: locale))\(currentCount)）")
                .font(.system(size: 11.5, design: .monospaced))

            WorkbenchField(
                label: WorkbenchLocalization.string("扩容后的总分区数（必须大于 \(currentCount)，最大 1000）", locale: locale),
                text: $targetTotalText,
                placeholder: "\(currentCount + 1)"
            )

            KafkaWorkbenchChrome.hint(WorkbenchLocalization.string("注意：Kafka 分区只能扩容不能缩容，扩容后按 Key 哈希路由的消息分布可能发生变化。", locale: locale))

            if let errorMessage {
                Text(verbatim: errorMessage).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            }

            HStack {
                Spacer()
                WorkbenchAction("取消", compact: true, action: onClose)
                WorkbenchAction("确认扩容分区", primary: true, compact: true) {
                    guard let total = Int32(targetTotalText.trimmingCharacters(in: .whitespaces)),
                          Int(total) > currentCount, total <= 1000 else {
                        errorMessage = WorkbenchLocalization.string("目标总分区数必须是 \(currentCount + 1) 到 1000 之间的整数。", locale: locale)
                        return
                    }
                    let write = KafkaWrite(
                        cluster: session.clusterID,
                        endpoint: session.bootstrap,
                        target: topic,
                        context: session.context,
                        selection: session.selectionContext,
                        summary: WorkbenchLocalization.string("分区从 \(currentCount) 扩容至 \(total)", locale: locale),
                        mutation: .createPartitions(topic: topic, totalPartitions: total)
                    )
                    session.write(write)
                    onClose()
                }
            }
        }
        .padding(16)
        .frame(width: 440)
        .font(.system(size: 11.5))
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .onAppear {
            targetTotalText = String(max(currentCount + 1, 2))
        }
    }
}
