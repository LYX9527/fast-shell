import AppKit
import Foundation
import SwiftUI

@MainActor
struct KafkaRecordInspector: View {
    @Environment(\.locale) private var locale

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    let session: KafkaWorkbenchSession
    let record: KafkaRecord
    let valuePreviewHeight: CGFloat
    @State private var keyFormat = KafkaPayload.automatic
    @State private var valueFormat = KafkaPayload.automatic
    @State private var copyNote: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            KafkaWorkbenchChrome.heading(localized("分区 \(record.id.partition) / 偏移量 \(record.id.offset)"))
                .monospacedDigit()
            KafkaWorkbenchChrome.hint(localized("时间：\(record.timestamp?.formatted(date: .numeric, time: .standard) ?? localized("未知"))"))
            payload(localized("键"), bytes: record.key, format: $keyFormat, maxPreviewHeight: 142)
            payload(localized("值"), bytes: record.value, format: $valueFormat, maxPreviewHeight: valuePreviewHeight)
            if let copyNote {
                Label(copyNote, systemImage: "info.circle").foregroundStyle(PanelPalette.accent)
            }
            KafkaWorkbenchChrome.heading(localized("消息头"))
            if record.headers.isEmpty { KafkaWorkbenchChrome.hint(localized("没有消息头。")) }
            else { block(record.headers, height: 119) }
            schemaInspector
        }
    }

    private func payload(_ name: String, bytes: Data?, format: Binding<KafkaPayload>, maxPreviewHeight: CGFloat) -> some View {
        let selectedFormat = format.wrappedValue
        let json = (selectedFormat == .automatic || selectedFormat == .json) ? bytes.flatMap(KafkaPayloadJSON.format) : nil
        let resolved: KafkaPayload
        if selectedFormat == .automatic {
            if json != nil { resolved = .json }
            else if let bytes, String(data: bytes, encoding: .utf8) == nil { resolved = .hex }
            else { resolved = .utf8 }
        } else { resolved = selectedFormat }
        let preview = resolved == .json ? json : bytes.flatMap { resolved.string($0, preview: true) }
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                KafkaWorkbenchChrome.heading(name)
                KafkaWorkbenchChrome.hint(bytes.map { localized("\($0.count) 字节") } ?? localized("null"))
                if bytes != nil && selectedFormat == .automatic { KafkaWorkbenchChrome.hint(localized(resolved.title)) }
                Spacer(minLength: 0)
                if let bytes {
                    WorkbenchDropdown(localized("\(name)的显示格式"), selection: format, choices: KafkaPayload.allCases.map { ($0, localized($0.title)) })
                        .frame(width: 83)
                    WorkbenchAction("复制\(name)", compact: true) {
                        guard let string = resolved == .json ? json : resolved.string(bytes) else { return }
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        let copied = pasteboard.setString(string, forType: .string)
                        copyNote = copied ? localized("已复制\(name)（\(localized(resolved.title))）。") : localized("无法写入剪贴板。")
                    }.disabled(preview == nil)
                }
            }
            if let bytes {
                if let preview {
                    if resolved == .json { jsonBlock(preview, height: maxPreviewHeight) }
                    else { block(preview.isEmpty ? localized("（空数据）") : preview, height: maxPreviewHeight) }
                    if resolved != .json, bytes.count > 16 * 1_024 {
                        KafkaWorkbenchChrome.hint(localized("仅预览前 16 KiB；复制时使用所选格式的完整内容。"))
                    }
                } else {
                    KafkaWorkbenchChrome.hint(selectedFormat == .json && bytes.count > 128 * 1_024
                         ? localized("超过 128 KiB 的内容不进行 JSON 格式化。可切换到 UTF-8、Hex 或 Base64。")
                         : localized("无法按 \(localized(selectedFormat.title)) 显示；可切换到 Hex 或 Base64。"))
                }
            }
        }
    }

    @ViewBuilder private var schemaInspector: some View {
        let key = KafkaRecord.schemaID(in: record.key), value = KafkaRecord.schemaID(in: record.value)
        if key != nil || value != nil {
            KafkaWorkbenchChrome.rule
            KafkaWorkbenchChrome.heading(localized("Schema Registry"))
            KafkaWorkbenchChrome.hint(localized("Confluent 前缀中的 ID 仅为候选；查询只会发送 ID，不会发送消息内容。"))
            if !session.registryConfigured { KafkaWorkbenchChrome.hint(localized("在连接配置中单独设置 Schema Registry URL 后，才能查询。")) }
            HStack(spacing: 7) {
                if let key {
                    schemaButton(key, caption: value == key ? localized("查询键和值") : localized("查询键"))
                }
                if let value, value != key { schemaButton(value, caption: localized("查询值")) }
            }
            if session.schemaLoading { WorkbenchActivityLine(height: 2) }
            if let schema = session.schema, let id = session.schemaRequestedID {
                KafkaWorkbenchChrome.hint(localized("架构 ID \(id)（未对键或值进行反序列化）"))
                block(schema, height: 190)
            }
        }
    }

    private func schemaButton(_ id: UInt32, caption: String) -> some View {
        WorkbenchAction("\(caption) #\(id)", compact: true) { session.loadSchema(id, record: record.id) }
            .disabled(!session.registryConfigured || session.schemaLoading)
    }

    private static let jsonToken = try? NSRegularExpression(
        pattern: #""(?:\\.|[^"\\])*"|\b(?:true|false|null)\b|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?"#)

    private func jsonLine(_ line: String) -> AttributedString {
        var result = AttributedString()
        var end = line.startIndex
        for match in Self.jsonToken?.matches(in: line, range: NSRange(line.startIndex..., in: line)) ?? [] {
            guard let range = Range(match.range, in: line) else { continue }
            result += AttributedString(String(line[end..<range.lowerBound]))
            var token = AttributedString(String(line[range]))
            if line[range].first == "\"" {
                token.foregroundColor = line[range.upperBound...].first == ":" ? PanelPalette.accent : PanelPalette.good
            } else {
                token.foregroundColor = PanelPalette.warning
            }
            result += token
            end = range.upperBound
        }
        result += AttributedString(String(line[end...]))
        return result
    }

    private func jsonBlock(_ text: String, height: CGFloat) -> some View {
        let lines = text.split(separator: "\n", maxSplits: 2_000, omittingEmptySubsequences: false)
        return VStack(alignment: .leading, spacing: 4) {
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(0..<min(lines.count, 2_000), id: \.self) { index in
                        HStack(spacing: 10) {
                            Text("\(index + 1)").foregroundStyle(PanelPalette.muted)
                                .frame(width: 32, alignment: .trailing).accessibilityHidden(true)
                            Text(jsonLine(String(lines[index]))).fixedSize(horizontal: true, vertical: false)
                                .textSelection(.enabled)
                        }.frame(height: 16, alignment: .leading)
                    }
                }.padding(.vertical, 6).padding(.trailing, 8)
            }.font(.system(size: 11, design: .monospaced))
                .frame(height: min(height, 12 + CGFloat(lines.count) * 16))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
            if lines.count > 2_000 { KafkaWorkbenchChrome.hint(localized("仅显示前 2,000 行；可复制完整的格式化 JSON。")) }
        }
    }

    private func block(_ text: String, height: CGFloat) -> some View {
        ScrollView {
            Text(verbatim: text).font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(7)
        }.frame(height: min(height, max(36, CGFloat(text.prefix(800).filter { $0 == "\n" }.count) * 15 + (text.count > 120 ? 94 : 36))))
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
    }
}

private enum KafkaPayload: CaseIterable {
    case automatic, utf8, json, hex, base64

    var title: LocalizedStringResource {
        switch self {
        case .automatic: "自动"
        case .utf8: "UTF-8"
        case .json: "JSON"
        case .hex: "Hex"
        case .base64: "Base64"
        }
    }


    func string(_ data: Data, preview: Bool = false) -> String? {
        let limit = 16 * 1_024
        let bytes = preview ? Data(data.prefix(limit)) : data
        switch self {
        case .automatic:
            return KafkaPayloadJSON.format(data) ?? Self.utf8.string(data, preview: preview) ?? Self.hex.string(data, preview: preview)
        case .utf8:
            if preview, bytes.count < data.count {
                guard String(data: data, encoding: .utf8) != nil else { return nil }
                for drop in 0...3 {
                    if let value = String(data: bytes.dropLast(drop), encoding: .utf8) { return value }
                }
                return nil
            }
            return String(data: bytes, encoding: .utf8)
        case .json: return KafkaPayloadJSON.format(data)
        case .hex:
            let digits = Array("0123456789abcdef".utf8)
            var hex: [UInt8] = []
            hex.reserveCapacity(bytes.count * 2)
            for byte in bytes {
                hex.append(digits[Int(byte >> 4)])
                hex.append(digits[Int(byte & 0x0f)])
            }
            return String(decoding: hex, as: UTF8.self)
        case .base64: return bytes.base64EncodedString()
        }
    }
}
