import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct KafkaLocalSchemaSheet: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    let session: KafkaWorkbenchSession

    @State private var config: KafkaLocalSchemaConfig
    @State private var importingFile = false
    @State private var statusMessage: String?

    init(session: KafkaWorkbenchSession) {
        self.session = session
        _config = State(initialValue: session.localSchema)
    }

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    private var discoveredProtoMessages: [String] {
        guard config.kind == .protobuf else { return [] }
        let text = config.schemaText
        var pkg = ""
        if let pkgRegex = try? NSRegularExpression(pattern: #"(?m)^\s*package\s+([A-Za-z0-9_.]+)\s*;"#),
           let m = pkgRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let r = Range(m.range(at: 1), in: text) {
            pkg = String(text[r])
        }
        guard let msgRegex = try? NSRegularExpression(pattern: #"(?m)^\s*message\s+([A-Za-z_][A-Za-z0-9_]*)\b"#) else {
            return []
        }
        var names: [String] = []
        for match in msgRegex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            if let r = Range(match.range(at: 1), in: text) {
                let shortName = String(text[r])
                let fullName = pkg.isEmpty ? shortName : "\(pkg).\(shortName)"
                if !names.contains(fullName) { names.append(fullName) }
            }
        }
        return names
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Image(systemName: "doc.badge.gearshape").foregroundStyle(PanelPalette.accent)
                KafkaWorkbenchChrome.heading(localized("附加本地 Protobuf (.proto) / Avro (.avsc) Schema"))
                Spacer()
                WorkbenchAction("选择文件…", compact: true) { importingFile = true }
            }
            KafkaWorkbenchChrome.hint(localized("无需部署外部 Schema Registry，即可对当前 Topic 消息、流式检索结果与选中记录实时反序列化为 JSON。"))

            WorkbenchSegmentedTabs(
                selection: $config.kind,
                items: KafkaLocalSchemaConfig.Kind.allCases.map { ($0, localized($0.titleResource)) }
            )

            if config.kind != .none {
                if config.kind == .protobuf {
                    HStack(spacing: 8) {
                        Text("目标 Message 类型").foregroundStyle(PanelPalette.muted)
                        WorkbenchField(
                            label: localized("Protobuf Message 类型"),
                            text: $config.protobufMessageType,
                            placeholder: localized("例如 orders.v1.OrderCreated（留空取首个 message）")
                        )
                        if !discoveredProtoMessages.isEmpty {
                            WorkbenchMenuButton(label: localized("识别到的 Message"), items: {
                                discoveredProtoMessages.map { msg in
                                    WorkbenchPopupItem(msg, checked: config.protobufMessageType == msg) {
                                        config.protobufMessageType = msg
                                    }
                                }
                            }) {
                                HStack(spacing: 4) {
                                    Text("选择 Message").font(.system(size: 11, weight: .medium))
                                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(PanelPalette.accent)
                                }
                                .padding(.horizontal, 8).frame(height: 27)
                                .background(PanelPalette.action, in: RoundedRectangle(cornerRadius: 5))
                                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track) }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Text(config.kind == .protobuf ? "粘贴 .proto 定义内容" : "粘贴 .avsc JSON Schema 内容")
                    .foregroundStyle(PanelPalette.muted)
                TextEditor(text: $config.schemaText)
                    .font(.system(size: 11.5, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(6).frame(height: 210)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                    .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track) }
            }

            if let statusMessage { Text(verbatim: statusMessage).font(.system(size: 11)).foregroundStyle(PanelPalette.error) }

            WorkbenchFormActions {
                if session.localSchema.isActive {
                    WorkbenchAction("清除本地 Schema", destructive: true) {
                        session.applyLocalSchema(KafkaLocalSchemaConfig())
                        dismiss()
                    }
                }
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }
                WorkbenchAction("应用并即时解码", primary: true) {
                    if config.kind != .none && config.schemaText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        statusMessage = localized("请粘贴或选择有效的 Schema 内容。")
                        return
                    }
                    if config.kind == .protobuf && config.protobufMessageType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       let first = discoveredProtoMessages.first {
                        config.protobufMessageType = first
                    }
                    session.applyLocalSchema(config)
                    dismiss()
                }
            }
        }
        .padding(16).frame(width: 540, alignment: .leading).font(.system(size: 11.5))
        .foregroundStyle(PanelPalette.ink).background(PanelPalette.surface)
        .fileImporter(isPresented: $importingFile, allowedContentTypes: [.item]) { result in
            guard case let .success(url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url), data.count <= 512 * 1024,
                  let text = String(data: data, encoding: .utf8) else {
                statusMessage = localized("无法读取 Schema 文件（须为 512 KiB 内的 UTF-8 文本）。")
                return
            }
            let ext = url.pathExtension.lowercased()
            config.kind = (ext == "avsc" || text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{")) ? .avro : .protobuf
            config.schemaText = text
            if config.kind == .protobuf, let first = discoveredProtoMessages.first {
                config.protobufMessageType = first
            }
            statusMessage = nil
        }
    }
}

struct KafkaBackendSearchSheet: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    let session: KafkaWorkbenchSession
    let topic: String
    let partitionChoices: [(String, String)]

    @State private var partition = ""
    @State private var query = ""
    @State private var useRegex = false
    @State private var useStartTime = false
    @State private var startTime = Date().addingTimeInterval(-3600)
    @State private var useEndTime = false
    @State private var endTime = Date()
    @State private var maxScan = 10_000
    @State private var maxMatches = 200
    @State private var searching = false
    @State private var searchError: String?
    @State private var result: KafkaSearchResult?

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "sparkle.magnifyingglass").foregroundStyle(PanelPalette.accent)
                KafkaWorkbenchChrome.heading(localized("服务端流式时间区间与关键词检索 · \(topic)"))
                Spacer()
                if session.localSchema.isActive {
                    Text(verbatim: "Schema: \(session.localSchema.kind.rawValue.uppercased())")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(PanelPalette.good)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(PanelPalette.good.opacity(0.14), in: Capsule())
                }
            }
            KafkaWorkbenchChrome.hint(localized("由 Go 消费引擎在后台并行流式扫描各分区（自动解压 Gzip 并匹配反序列化 JSON、Key、Value 与消息头），不阻塞 UI。"))

            HStack(spacing: 8) {
                WorkbenchField(
                    label: localized("检索关键词或正则表达式"),
                    text: $query,
                    placeholder: localized("输入订单号、TraceID 或 JSON 字段内容（留空按时间区间提取）"),
                    icon: "magnifyingglass",
                    onSubmit: runSearch
                )
                WorkbenchTogglePill("正则 (Regex)", isOn: $useRegex)
            }

            HStack(spacing: 8) {
                WorkbenchDropdown(localized("分区范围"), selection: $partition, choices: partitionChoices).frame(width: 120)
                WorkbenchDropdown(
                    localized("最大扫描条数"),
                    selection: $maxScan,
                    choices: [(2_000, localized("扫描 2,000 条")), (10_000, localized("扫描 10,000 条")), (50_000, localized("扫描 50,000 条"))]
                ).frame(width: 138)
                WorkbenchDropdown(
                    localized("最多返回命中"),
                    selection: $maxMatches,
                    choices: [(50, localized("命中 50 条")), (200, localized("命中 200 条")), (500, localized("命中 500 条"))]
                ).frame(width: 126)
                Spacer()
                WorkbenchAction(searching ? "正在流式检索…" : "开始检索", primary: true, compact: true, action: runSearch)
                    .disabled(searching)
            }

            HStack(spacing: 12) {
                WorkbenchTogglePill("限定起始时间", isOn: $useStartTime)
                if useStartTime { DatePicker("", selection: $startTime, displayedComponents: [.date, .hourAndMinute]).labelsHidden().controlSize(.small) }
                WorkbenchTogglePill("限定截止时间", isOn: $useEndTime)
                if useEndTime { DatePicker("", selection: $endTime, displayedComponents: [.date, .hourAndMinute]).labelsHidden().controlSize(.small) }
            }

            if searching { WorkbenchActivityLine() }
            if let searchError { Text(verbatim: searchError).foregroundStyle(PanelPalette.error) }

            if let result {
                HStack(spacing: 8) {
                    Text("已扫描 \(result.scannedCount) 条 · 命中 \(result.matches.count) 条 · 耗时 \(result.durationMs) ms\(result.truncated ? "（达到上限已截断）" : "")")
                        .font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(PanelPalette.accent)
                    Spacer()
                    if !result.matches.isEmpty {
                        WorkbenchAction("将命中结果载入主列表", compact: true) {
                            session.adoptSearchedRecords(result.matches)
                            dismiss()
                        }
                    }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(result.matches) { rec in
                            Button {
                                session.adoptSearchedRecords(result.matches, selecting: rec)
                                dismiss()
                            } label: {
                                HStack(spacing: 8) {
                                    Text("P\(rec.id.partition)/\(rec.id.offset)").font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(PanelPalette.accent)
                                    if let comp = rec.compression, !comp.isEmpty {
                                        Text(verbatim: comp.uppercased()).font(.system(size: 9, weight: .bold, design: .monospaced))
                                            .foregroundStyle(PanelPalette.warning).padding(.horizontal, 4).padding(.vertical, 1)
                                            .background(PanelPalette.warning.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
                                    }
                                    Text(verbatim: rec.decodedJSON ?? rec.decompressedValue ?? (rec.value.flatMap { String(data: $0.prefix(120), encoding: .utf8) } ?? ""))
                                        .font(.system(size: 11, design: .monospaced)).lineLimit(1).foregroundStyle(PanelPalette.ink)
                                    Spacer()
                                    Text(verbatim: rec.timestamp?.formatted(date: .omitted, time: .standard) ?? "—")
                                        .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                                }
                                .padding(.horizontal, 8).padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: PanelPalette.surface))
                        }
                    }.padding(4)
                }.frame(height: 220).background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            }

            WorkbenchFormActions {
                WorkbenchAction("关闭", shortcut: .cancelAction) { dismiss() }
            }
        }
        .padding(16).frame(width: 640, alignment: .leading).font(.system(size: 11.5))
        .foregroundStyle(PanelPalette.ink).background(PanelPalette.surface)
    }

    private func runSearch() {
        guard !searching else { return }
        if useStartTime && useEndTime && endTime < startTime {
            searchError = localized("截止时间不能早于起始时间。")
            return
        }
        searching = true; searchError = nil
        let partOpt = partition.isEmpty ? nil : Int32(partition)
        let startMs = useStartTime ? Int64(startTime.timeIntervalSince1970 * 1000) : nil
        let endMs = useEndTime ? Int64(endTime.timeIntervalSince1970 * 1000) : nil
        Task { @MainActor in
            defer { searching = false }
            do {
                result = try await session.searchRecordsOnBackend(
                    topic: topic, partition: partOpt, startTimestampMs: startMs, endTimestampMs: endMs,
                    query: query, regex: useRegex, maxScan: maxScan, maxMatches: maxMatches
                )
            } catch { searchError = error.localizedDescription }
        }
    }
}
