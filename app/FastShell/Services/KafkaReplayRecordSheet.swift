import Foundation
import SwiftUI

struct KafkaReplayRecordSheet: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    let session: KafkaWorkbenchSession
    let sourceTopic: String
    let record: KafkaRecord

    @State private var targetTopic: String
    @State private var targetPartitionText: String = ""
    @State private var replaying = false
    @State private var errorMessage: String?

    init(session: KafkaWorkbenchSession, sourceTopic: String, record: KafkaRecord) {
        self.session = session
        self.sourceTopic = sourceTopic
        self.record = record
        _targetTopic = State(initialValue: sourceTopic)
    }

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    private var knownTopics: [String] {
        let fromEntries = session.entries
            .filter { $0.kind == "topic" && $0.text(1) != "true" }
            .map { $0.text(0) }
        return Array(Set([sourceTopic] + fromEntries)).filter { !$0.isEmpty }.sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Image(systemName: "arrowshape.turn.up.right.circle.fill").foregroundStyle(PanelPalette.accent)
                KafkaWorkbenchChrome.heading(localized("重发 / 转发至 Topic (DLQ Replay)"))
            }
            KafkaWorkbenchChrome.hint(localized("无损保留原记录的原始二进制 Key、Value 及全部 \(record.headersList.count) 个消息头（适合死信队列 DLQ 一键回放或跨 Topic 转发）。"))

            HStack(spacing: 8) {
                Text("源记录").foregroundStyle(PanelPalette.muted).frame(width: 74, alignment: .leading)
                Text(verbatim: "\(sourceTopic) · P\(record.id.partition) / Offset \(record.id.offset)")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
            }

            HStack(spacing: 8) {
                Text("目标 Topic").foregroundStyle(PanelPalette.muted).frame(width: 74, alignment: .leading)
                WorkbenchField(
                    label: localized("目标 Topic 名称"),
                    text: $targetTopic,
                    placeholder: localized("输入或选择目标 Topic")
                )
                if !knownTopics.isEmpty {
                    WorkbenchMenuButton(label: localized("选择集群 Topic"), items: {
                        knownTopics.map { t in
                            WorkbenchPopupItem(t, checked: targetTopic == t) {
                                targetTopic = t
                            }
                        }
                    }) {
                        HStack(spacing: 4) {
                            Text("选择 Topic").font(.system(size: 11, weight: .medium))
                            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(PanelPalette.accent)
                        }
                        .padding(.horizontal, 8).frame(height: 27)
                        .background(PanelPalette.action, in: RoundedRectangle(cornerRadius: 5))
                        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track) }
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 8) {
                Text("目标分区").foregroundStyle(PanelPalette.muted).frame(width: 74, alignment: .leading)
                WorkbenchField(
                    label: localized("可选目标分区号"),
                    text: $targetPartitionText,
                    placeholder: localized("留空则按 Key Hash 自动路由分区")
                )
            }

            HStack(spacing: 12) {
                Text("Key: \(record.key.map { "\($0.count) B" } ?? "null")")
                Text("Value: \(record.value.map { "\($0.count) B" } ?? "null")")
                Text("Headers: \(record.headersList.count)")
                if let comp = record.compression, !comp.isEmpty {
                    Text(verbatim: comp.uppercased()).foregroundStyle(PanelPalette.warning)
                }
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(PanelPalette.muted)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))

            if replaying { WorkbenchActivityLine() }
            if let errorMessage {
                Text(verbatim: errorMessage).foregroundStyle(PanelPalette.error)
            }

            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(replaying)
                WorkbenchAction(
                    replaying ? "正在投递…" : "确认重发至 Topic",
                    primary: !session.isProductionEnvironment,
                    destructive: session.isProductionEnvironment
                ) {
                    executeReplay()
                }
                .disabled(replaying || targetTopic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 490, alignment: .leading)
        .font(.system(size: 11.5))
        .foregroundStyle(PanelPalette.ink)
        .background(PanelPalette.surface)
    }

    private func executeReplay() {
        let dest = targetTopic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dest.isEmpty else { return }
        let partTrim = targetPartitionText.trimmingCharacters(in: .whitespacesAndNewlines)
        var targetPart: Int32? = nil
        if !partTrim.isEmpty {
            guard let parsed = Int32(partTrim), parsed >= 0 else {
                errorMessage = localized("目标分区号必须是非负整数，或留空自动路由。")
                return
            }
            targetPart = parsed
        }
        replaying = true
        errorMessage = nil
        Task { @MainActor in
            defer { replaying = false }
            do {
                try await session.replayRecordToTopic(record, targetTopic: dest, targetPartition: targetPart)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
