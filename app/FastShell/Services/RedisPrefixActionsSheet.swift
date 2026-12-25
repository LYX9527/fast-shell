import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct RedisPrefixMemoryReport: Equatable, Sendable {
    struct TopKey: Identifiable, Equatable, Sendable {
        var id: String { key }
        let key: String
        let bytes: Int64
    }

    let prefix: String
    let totalMatchedKeys: Int
    let sampledKeys: Int
    let sampledBytes: Int64
    let estimatedTotalBytes: Int64
    let topKeys: [TopKey]
}

enum RedisPrefixBatchAction: Identifiable {
    case memorySample(prefix: String, keys: [Data])
    case batchTTL(prefix: String, keys: [Data])
    case batchUnlink(prefix: String, keys: [Data])
    case exportJSON(prefix: String, keys: [Data])

    var id: String {
        switch self {
        case let .memorySample(p, _): "mem:\(p)"
        case let .batchTTL(p, _): "ttl:\(p)"
        case let .batchUnlink(p, _): "unlink:\(p)"
        case let .exportJSON(p, _): "export:\(p)"
        }
    }

    var prefix: String {
        switch self {
        case let .memorySample(p, _), let .batchTTL(p, _), let .batchUnlink(p, _), let .exportJSON(p, _): p
        }
    }

    var keys: [Data] {
        switch self {
        case let .memorySample(_, k), let .batchTTL(_, k), let .batchUnlink(_, k), let .exportJSON(_, k): k
        }
    }
}

struct RedisPrefixActionSheet: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    let action: RedisPrefixBatchAction
    let session: RedisWorkbenchSession

    @State private var ttlSecondsText = "3600"
    @State private var persistInsteadOfExpire = false
    @State private var working = false
    @State private var errorText: String?
    @State private var memoryReport: RedisPrefixMemoryReport?

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch action {
            case .memorySample: memorySampleView
            case .batchTTL: batchTTLView
            case .batchUnlink: batchUnlinkView
            case .exportJSON: exportJSONView
            }
            if let errorText {
                Text(verbatim: errorText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(PanelPalette.error)
                    .textSelection(.enabled)
            }
        }
        .padding(16)
        .frame(width: 460, alignment: .leading)
        .font(.system(size: 12))
        .foregroundStyle(PanelPalette.ink)
        .background(PanelPalette.surface)
        .task {
            if case .memorySample = action, memoryReport == nil {
                await runMemorySample()
            }
        }
    }

    @ViewBuilder
    private var memorySampleView: some View {
        Text("采样前缀内存占用 (MEMORY USAGE)")
            .font(.system(size: 15, weight: .semibold))
        Text(verbatim: "\(action.prefix):* · \(localized("匹配 \(action.keys.count) 个已加载键"))")
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(PanelPalette.muted)
        if working {
            WorkbenchActivityLine()
            Text("正在执行 MEMORY USAGE 抽样分析…").foregroundStyle(PanelPalette.muted)
        } else if let report = memoryReport {
            let sampledStr = ByteCountFormatter.string(fromByteCount: report.sampledBytes, countStyle: .memory)
            let estStr = ByteCountFormatter.string(fromByteCount: report.estimatedTotalBytes, countStyle: .memory)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("抽样键数").foregroundStyle(PanelPalette.muted)
                    Spacer()
                    Text("\(report.sampledKeys) / \(report.totalMatchedKeys)").font(.system(size: 11.5, design: .monospaced))
                }
                HStack {
                    Text("抽样实测占用").foregroundStyle(PanelPalette.muted)
                    Spacer()
                    Text(verbatim: sampledStr).font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                }
                HStack {
                    Text("预估前缀总内存").foregroundStyle(PanelPalette.muted)
                    Spacer()
                    Text(verbatim: estStr)
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(PanelPalette.accent)
                }
            }
            .padding(10)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))

            if !report.topKeys.isEmpty {
                Text("Top 大键排行").font(.system(size: 12, weight: .semibold))
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(report.topKeys) { item in
                            HStack(spacing: 8) {
                                Text(verbatim: item.key).font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(verbatim: ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .memory))
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(PanelPalette.warning)
                            }
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
                        }
                    }
                }
                .frame(height: min(170, CGFloat(report.topKeys.count) * 28 + 8))
            }
        }
        WorkbenchFormActions {
            WorkbenchAction("重新采样") { Task { await runMemorySample() } }.disabled(working)
            WorkbenchAction("关闭", primary: true, shortcut: .cancelAction) { dismiss() }
        }
    }

    @ViewBuilder
    private var batchTTLView: some View {
        Text("批量修改前缀 TTL").font(.system(size: 15, weight: .semibold))
        Text(verbatim: "\(action.prefix):* · \(localized("共 \(action.keys.count) 个键"))")
            .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(PanelPalette.muted)
        WorkbenchTogglePill("移除过期时间（设为永久 PERSIST）", isOn: $persistInsteadOfExpire)
        if !persistInsteadOfExpire {
            WorkbenchField(label: localized("新 TTL（秒）"), text: $ttlSecondsText, placeholder: localized("正整数秒，例如 3600"))
        }
        if working { WorkbenchActivityLine() }
        WorkbenchFormActions {
            WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(working)
            WorkbenchAction("批量应用 TTL", primary: true) { Task { await applyBatchTTL() } }.disabled(working)
        }
    }

    @ViewBuilder
    private var batchUnlinkView: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(PanelPalette.error)
            Text("批量安全删除前缀 (UNLINK)").font(.system(size: 15, weight: .semibold))
        }
        Text(verbatim: "\(action.prefix):* · \(localized("将非阻塞异步释放 \(action.keys.count) 个键"))")
            .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(PanelPalette.muted)
        Text("使用 Redis UNLINK 异步回收内存，不会像 DEL 大键那样阻塞 Redis 主线程；操作不可撤销。")
            .font(.system(size: 11.5)).foregroundStyle(PanelPalette.warning)
        if working { WorkbenchActivityLine() }
        WorkbenchFormActions {
            WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(working)
            WorkbenchAction("确认批量 UNLINK (\(action.keys.count))", destructive: true) { Task { await applyBatchUnlink() } }.disabled(working)
        }
    }

    @ViewBuilder
    private var exportJSONView: some View {
        Text("导出前缀为 JSON").font(.system(size: 15, weight: .semibold))
        Text(verbatim: "\(action.prefix):* · \(localized("共 \(action.keys.count) 个键"))")
            .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(PanelPalette.muted)
        Text("将读取该命名空间前缀下各键的类型、剩余 TTL 与键值内容，并导出为结构化 JSON 文件。")
            .font(.system(size: 11.5)).foregroundStyle(PanelPalette.muted)
        if working { WorkbenchActivityLine() }
        WorkbenchFormActions {
            WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(working)
            WorkbenchAction("选择保存路径并导出…", primary: true) { Task { await runExportJSON() } }.disabled(working)
        }
    }

    private func runMemorySample() async {
        working = true; errorText = nil
        defer { working = false }
        do { memoryReport = try await session.samplePrefixMemory(prefix: action.prefix, keys: action.keys) }
        catch { errorText = error.localizedDescription }
    }

    private func applyBatchTTL() async {
        let ttl: Int64?
        if persistInsteadOfExpire {
            ttl = nil
        } else {
            guard let parsed = Int64(ttlSecondsText.trimmingCharacters(in: .whitespaces)),
                  (1...31_536_000).contains(parsed) else {
                errorText = localized("请输入 1 至 31,536_000 之间的整数秒。")
                return
            }
            ttl = parsed
        }
        working = true; errorText = nil
        defer { working = false }
        do {
            try await session.batchUpdatePrefixTTL(prefix: action.prefix, keys: action.keys, ttlSeconds: ttl)
            dismiss()
        } catch { errorText = error.localizedDescription }
    }

    private func applyBatchUnlink() async {
        working = true; errorText = nil
        defer { working = false }
        do {
            try await session.batchUnlinkPrefix(prefix: action.prefix, keys: action.keys)
            dismiss()
        } catch { errorText = error.localizedDescription }
    }

    private func runExportJSON() async {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        let safeName = action.prefix.replacingOccurrences(of: ":", with: "_").replacingOccurrences(of: "/", with: "_")
        panel.nameFieldStringValue = "redis-\(safeName).json"
        guard panel.runModal() == .OK, let targetURL = panel.url else { return }
        working = true; errorText = nil
        defer { working = false }
        do {
            let jsonBytes = try await session.exportPrefixAsJSON(prefix: action.prefix, keys: action.keys)
            try jsonBytes.write(to: targetURL, options: .atomic)
            dismiss()
        } catch { errorText = error.localizedDescription }
    }
}
