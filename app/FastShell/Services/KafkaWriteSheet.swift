import Foundation
import SwiftUI

struct KafkaWriteDraft: Identifiable {
    let id = UUID()
    let kind: KafkaWrite.Kind
    let cluster: String
    let endpoint: String
    let name: String
    let context: UUID
    let selection: UUID
    let partitions: [(String, String)]
}

@MainActor
struct KafkaWriteSheet: View {
    @Environment(\.locale) private var locale

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    let draft: KafkaWriteDraft
    let dismiss: () -> Void
    let submit: (KafkaWrite) -> Void
    @State private var name = ""
    @State private var partitions = "1"
    @State private var replicas = "1"
    @State private var partition = ""
    @State private var keyNull = true
    @State private var key = ""
    @State private var keyEncoding = KafkaInputEncoding.utf8
    @State private var valueNull = false
    @State private var value = ""
    @State private var valueEncoding = KafkaInputEncoding.utf8
    @State private var customHeaders: [KafkaProducerHeader] = []
    @State private var pending: KafkaWrite?
    @State private var validation: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            KafkaWorkbenchChrome.heading(localized(draft.kind.title))
            if let pending {
                confirmation(pending)
            } else if draft.kind.destructive {
                confirmation(makeWrite(target: draft.name, summary: draft.kind == .deleteTopic ? localized("目标主题") : localized("目标消费组"),
                                       mutation: draft.kind == .deleteTopic ? .deleteTopic(draft.name) : .deleteGroup(draft.name)))
            } else {
                KafkaWorkbenchChrome.hint(localized("目标集群：\(draft.cluster.isEmpty ? draft.endpoint : draft.cluster)"))
                if draft.kind == .create { createForm }
                else { publishForm }
                if let validation {
                    Label(validation, systemImage: "exclamationmark.circle").foregroundStyle(PanelPalette.error)
                }
                HStack {
                    Spacer()
                    WorkbenchAction("取消", compact: true, shortcut: .cancelAction) { dismiss() }
                    WorkbenchAction("核对目标…", primary: true, compact: true, action: prepare)
                }
            }
        }
        .padding(16).frame(width: 460, alignment: .leading).font(.system(size: 11))
        .foregroundStyle(PanelPalette.ink).background(PanelPalette.surface).tint(PanelPalette.accent)
    }

    private var createForm: some View {
        VStack(alignment: .leading, spacing: 7) {
            KafkaWorkbenchChrome.hint(localized("主题名称"))
            WorkbenchField(label: localized("新主题名称"), text: $name, placeholder: localized("例如 app.events"), autofocus: true)
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    KafkaWorkbenchChrome.hint(localized("分区数"))
                    WorkbenchField(label: localized("分区数"), text: $partitions, placeholder: "1")
                }
                VStack(alignment: .leading, spacing: 4) {
                    KafkaWorkbenchChrome.hint(localized("副本因子"))
                    WorkbenchField(label: localized("副本因子"), text: $replicas, placeholder: "1")
                }
            }
        }
    }

    private var publishForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: localized("主题：\(draft.name)")).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
            WorkbenchDropdown(localized("发布分区"), selection: $partition,
                              choices: [("", localized("由生产者选择分区"))] + draft.partitions.filter { !$0.0.isEmpty })
                .frame(maxWidth: 200)
            input(localized("键"), null: $keyNull, text: $key, format: $keyEncoding)
            input(localized("值"), null: $valueNull, text: $value, format: $valueEncoding)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    KafkaWorkbenchChrome.heading(localized("自定义消息头 (Headers)"))
                    Spacer()
                    WorkbenchAction("+ 添加消息头", compact: true) {
                        customHeaders.append(KafkaProducerHeader())
                    }
                }
                if !customHeaders.isEmpty {
                    ForEach($customHeaders) { $hdr in
                        HStack(spacing: 6) {
                            WorkbenchField(label: localized("Header Key"), text: $hdr.key, placeholder: "Header Key")
                                .frame(width: 145)
                            WorkbenchField(label: localized("Header Value"), text: $hdr.value, placeholder: "Header Value")
                            WorkbenchDropdown("编码", selection: $hdr.encoding, choices: [
                                ("utf-8", "UTF-8"),
                                ("base64", "Base64"),
                                ("hex", "Hex"),
                                ("null", "null")
                            ])
                            .frame(width: 82)
                            Button {
                                let hid = hdr.id
                                customHeaders.removeAll { $0.id == hid }
                            } label: {
                                Image(systemName: "minus.circle").foregroundStyle(PanelPalette.muted)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            KafkaWorkbenchChrome.hint(localized("null 不等于零字节。向压缩主题发布带键的 null 值可能写入墓碑消息。"))
        }
    }

    private func input(_ label: String, null: Binding<Bool>, text: Binding<String>, format: Binding<KafkaInputEncoding>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                KafkaWorkbenchChrome.heading(label)
                WorkbenchTogglePill(verbatim: "\(label)\(localized("为 null"))", isOn: null)
                Spacer()
                if !null.wrappedValue {
                    WorkbenchDropdown(localized("\(label)的输入格式"), selection: format,
                                      choices: KafkaInputEncoding.allCases.map { ($0, localized($0.title)) }).frame(width: 100)
                }
            }
            if !null.wrappedValue {
                TextEditor(text: text).font(.system(size: 11, design: .monospaced)).scrollContentBackground(.hidden)
                    .padding(4).frame(height: 72).background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
                    .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(PanelPalette.track) }
                    .accessibilityLabel("消息\(label)")
            }
        }
    }

    private func confirmation(_ request: KafkaWrite) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("核对写入目标", systemImage: "exclamationmark.triangle").foregroundStyle(PanelPalette.warning)
            Text("\(request.summary)：\(request.target)").font(.system(size: 11, weight: .medium, design: .monospaced))
                .textSelection(.enabled)
            if !request.cluster.isEmpty { KafkaWorkbenchChrome.hint(localized("集群 ID：\(request.cluster)")) }
            KafkaWorkbenchChrome.hint(localized("引导地址：\(request.endpoint)"))
            KafkaWorkbenchChrome.hint(localized("\(localized(request.warning)) 不会自动重试。"))
            HStack {
                if !draft.kind.destructive {
                    WorkbenchAction("返回编辑", compact: true) { pending = nil }
                }
                Spacer()
                WorkbenchAction("取消", compact: true, shortcut: .cancelAction) { dismiss() }
                if draft.kind.destructive {
                    WorkbenchAction("确认\(localized(request.kind.title))", destructive: true, compact: true) { submit(request) }
                } else {
                    WorkbenchAction("确认\(localized(request.kind.title))", primary: true, compact: true) { submit(request) }
                }
            }
        }
    }

    private func prepare() {
        validation = nil
        switch draft.kind {
        case .resetOffsets, .alterConfigs, .createPartitions:
            return
        case .create:
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...249).contains(name.utf8.count), name != ".", name != "..",
                  name.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }) else {
                validation = localized("请输入 1–249 个 ASCII 字母、数字、点、短横线或下划线。名称不能为 . 或 ..。")
                return
            }
            guard let partitionCount = Int32(partitions), partitionCount > 0,
                  let replicaCount = Int16(replicas), replicaCount > 0 else {
                validation = localized("分区数和副本因子必须是有效的正整数。")
                return
            }
            pending = makeWrite(target: name, summary: localized("\(partitionCount) 个分区，副本因子 \(replicaCount)；目标主题"),
                                mutation: .createTopic(name, partitions: partitionCount, replicas: replicaCount))
        case .publish:
            guard let keyBytes = keyNull ? Data() : keyEncoding.bytes(key),
                  let valueBytes = valueNull ? Data() : valueEncoding.bytes(value) else {
                validation = localized("键或值不是有效的所选编码。Hex 必须包含完整字节，Base64 必须有效。")
                return
            }
            let limit = 256 * 1_024
            guard keyBytes.count + valueBytes.count <= limit else {
                validation = localized("键和值合计最多 256 KiB。")
                return
            }
            let partitionDescription = partition.isEmpty ? localized("由生产者选择分区") : localized("分区 \(partition)")
            let keySize = keyNull ? "null" : localized("\(keyBytes.count) 字节")
            let valueSize = valueNull ? "null" : localized("\(valueBytes.count) 字节")
            let validHeaders = customHeaders.filter { !$0.key.trimmingCharacters(in: .whitespaces).isEmpty }
            let headersJSON: String?
            if validHeaders.isEmpty {
                headersJSON = nil
            } else {
                struct WireHdr: Encodable { let key: String; let value: String?; let encoding: String }
                let wireItems = validHeaders.map { h in
                    WireHdr(key: h.key.trimmingCharacters(in: .whitespaces), value: h.encoding == "null" ? nil : h.value, encoding: h.encoding)
                }
                guard let encoded = try? JSONEncoder().encode(wireItems) else {
                    validation = localized("消息头序列化失败。")
                    return
                }
                headersJSON = String(decoding: encoded, as: UTF8.self)
            }
            pending = makeWrite(target: draft.name,
                                summary: localized("\(partitionDescription)，键 \(keySize)，值 \(valueSize)\(validHeaders.isEmpty ? "" : "，\(validHeaders.count) 个 Header")；目标主题"),
                                mutation: .publish(draft.name, partition: partition, key: keyNull ? nil : keyBytes,
                                                   value: valueNull ? nil : valueBytes, headersJSON: headersJSON))
        case .deleteTopic, .deleteGroup: break
        }
    }

    private func makeWrite(target: String, summary: String, mutation: KafkaWorkbenchCommands.Mutation) -> KafkaWrite {
        .init(cluster: draft.cluster, endpoint: draft.endpoint, target: target,
              context: draft.context, selection: draft.selection, summary: summary, mutation: mutation)
    }
}

private enum KafkaInputEncoding: String, CaseIterable {
    case utf8 = "UTF-8", hex = "Hex", base64 = "Base64"

    var title: LocalizedStringResource {
        switch self {
        case .utf8: "UTF-8"
        case .hex: "Hex"
        case .base64: "Base64"
        }
    }

    func bytes(_ input: String) -> Data? {
        switch self {
        case .utf8: return Data(input.utf8)
        case .base64: return Data(base64Encoded: input.filter { !$0.isWhitespace })
        case .hex:
            let symbols = input.utf8.filter { ![9, 10, 13, 32].contains($0) }
            guard symbols.count.isMultiple(of: 2) else { return nil }
            var result = Data()
            result.reserveCapacity(symbols.count / 2)
            for index in stride(from: 0, to: symbols.count, by: 2) {
                guard let high = Self.nibble(symbols[index]), let low = Self.nibble(symbols[index + 1]) else { return nil }
                result.append((high << 4) | low)
            }
            return result
        }
    }

    private static func nibble(_ value: UInt8) -> UInt8? {
        switch value {
        case 48...57: value - 48
        case 65...70: value - 55
        case 97...102: value - 87
        default: nil
        }
    }
}
