import AppKit
import Foundation
import SwiftUI

@MainActor
struct KafkaRecordInspector: View {
    @Environment(\.locale) private var locale
    @EnvironmentObject private var workspace: WorkspaceModel

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    let session: KafkaWorkbenchSession
    let record: KafkaRecord
    let valuePreviewHeight: CGFloat
    var onReplay: (() -> Void)? = nil
    @State private var keyFormat = KafkaPayload.automatic
    @State private var valueFormat = KafkaPayload.automatic
    @State private var copyNote: String?

    var body: some View {
        let smartCandidate = record.decodedJSON
            ?? record.decompressedValue
            ?? record.value.flatMap { String(data: $0, encoding: .utf8) }
            ?? record.key.flatMap { String(data: $0, encoding: .utf8) }
            ?? ""
        let smartItems = smartCandidate.isEmpty ? [] : workspace.crossPaneEntityActions(rawText: smartCandidate, sourceKind: .kafka, locale: locale)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                KafkaWorkbenchChrome.heading(localized("分区 \(record.id.partition) / 偏移量 \(record.id.offset)"))
                    .monospacedDigit()
                if let comp = record.compression, !comp.isEmpty {
                    Text(verbatim: comp.uppercased())
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(PanelPalette.warning)
                        .padding(.horizontal, 6).padding(.vertical, 1.5)
                        .background(PanelPalette.warning.opacity(0.16), in: Capsule())
                }
                Spacer()
                if let onReplay {
                    WorkbenchAction("重发 / 转发至 Topic (DLQ Replay)", primary: true, compact: true, action: onReplay)
                }
                if !smartItems.isEmpty {
                    WorkbenchMenuButton(label: localized("跨栈联动跳转…"), items: { smartItems }) {
                        HStack(spacing: 5) {
                            Text("跨栈联动跳转…").font(.system(size: 11, weight: .medium))
                            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(PanelPalette.accent)
                        }
                        .padding(.horizontal, 8)
                        .frame(minHeight: 23)
                        .background(PanelPalette.action, in: RoundedRectangle(cornerRadius: 5))
                        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.muted.opacity(0.25)).allowsHitTesting(false) }
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }
            }
            KafkaWorkbenchChrome.hint(localized("时间：\(record.timestamp?.formatted(date: .numeric, time: .standard) ?? localized("未知"))"))
            if let decoded = record.decodedJSON, !decoded.isEmpty {
                decodedSchemaPayloadSection(decoded)
            }
            if let decomp = record.decompressedValue, !decomp.isEmpty, record.decodedJSON == nil {
                decompressedPayloadSection(decomp, compression: record.compression ?? "GZIP")
            }
            payload(localized("键"), bytes: record.key, format: $keyFormat, maxPreviewHeight: 142)
            payload(localized("值"), bytes: record.value, format: $valueFormat, maxPreviewHeight: valuePreviewHeight)
            if let copyNote {
                Label(copyNote, systemImage: "info.circle").foregroundStyle(PanelPalette.accent)
            }
            headersSection
            schemaInspector
        }
    }

    @ViewBuilder
    private func decompressedPayloadSection(_ decompressed: String, compression: String) -> some View {
        let prettyJSON = KafkaPayloadJSON.format(Data(decompressed.utf8))
        let display = prettyJSON ?? decompressed
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                KafkaWorkbenchChrome.heading(localized("\(compression.uppercased()) 解压后消息体"))
                Text(verbatim: compression.uppercased())
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(PanelPalette.warning)
                    .padding(.horizontal, 6).padding(.vertical, 1.5)
                    .background(PanelPalette.warning.opacity(0.15), in: Capsule())
                Spacer()
                WorkbenchAction("复制解压内容", compact: true) {
                    KafkaSelectablePreview.copyPlainText(display)
                    copyNote = localized("已复制 \(compression.uppercased()) 解压后的消息体。")
                }
            }
            if prettyJSON != nil {
                jsonBlock(display, height: valuePreviewHeight)
            } else {
                block(display, height: valuePreviewHeight)
            }
        }
    }

    @ViewBuilder
    private func decodedSchemaPayloadSection(_ decoded: String) -> some View {
        let pretty = KafkaPayloadJSON.format(Data(decoded.utf8)) ?? decoded
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                KafkaWorkbenchChrome.heading(localized("Avro / Protobuf 反序列化 JSON"))
                if let fmt = record.schemaFormat {
                    Text(verbatim: fmt)
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(PanelPalette.good)
                        .padding(.horizontal, 6).padding(.vertical, 1.5)
                        .background(PanelPalette.good.opacity(0.15), in: Capsule())
                }
                if let sid = record.decodedSchemaID {
                    KafkaWorkbenchChrome.hint("Schema #\(sid)")
                }
                Spacer()
                WorkbenchAction("复制 JSON", compact: true) {
                    KafkaSelectablePreview.copyPlainText(pretty)
                    copyNote = localized("已复制反序列化 JSON。")
                }
            }
            jsonBlock(pretty, height: valuePreviewHeight)
        }
    }

    @ViewBuilder
    private var headersSection: some View {
        KafkaWorkbenchChrome.heading(localized("消息头 (\(record.headersList.count))"))
        if !record.headersList.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(record.headersList.enumerated()), id: \.offset) { idx, hdr in
                    HStack(alignment: .top, spacing: 8) {
                        Text(verbatim: hdr.key)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(PanelPalette.accent)
                            .frame(width: 140, alignment: .leading)
                            .textSelection(.enabled)
                        Text(verbatim: hdr.isNull == true ? "null" : (hdr.valueUtf8.isEmpty ? "(empty)" : hdr.valueUtf8))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(hdr.isNull == true ? PanelPalette.muted : PanelPalette.ink)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                        WorkbenchAction("复制", compact: true) {
                            KafkaSelectablePreview.copyPlainText(hdr.valueUtf8)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(idx.isMultiple(of: 2) ? PanelPalette.listing : PanelPalette.surface)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(PanelPalette.track) }
        } else if record.headers.isEmpty {
            KafkaWorkbenchChrome.hint(localized("没有消息头。"))
        } else {
            block(record.headers, height: 119)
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

    private func jsonBlock(_ text: String, height: CGFloat) -> some View {
        let lines = text.split(separator: "\n", maxSplits: 2_000, omittingEmptySubsequences: false)
        let shown = min(lines.count, 2_000)
        return VStack(alignment: .leading, spacing: 4) {
            KafkaSelectablePreview(text: lines.count == shown ? text : lines.prefix(shown).joined(separator: "\n"), json: true)
                .frame(height: min(height, 12 + CGFloat(shown) * 16))
                .clipShape(RoundedRectangle(cornerRadius: 4))
            if lines.count > shown { KafkaWorkbenchChrome.hint(localized("仅显示前 2,000 行；可复制完整的格式化 JSON。")) }
        }
    }

    private func block(_ text: String, height: CGFloat) -> some View {
        KafkaSelectablePreview(text: text, json: false)
            .frame(height: min(height, max(36, CGFloat(text.prefix(800).filter { $0 == "\n" }.count) * 15 + (text.count > 120 ? 94 : 36))))
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

/// A single native text surface lets selection cross line boundaries. The gutter is
/// separate, so copying never includes line numbers or UI decoration.
struct KafkaSelectablePreview: NSViewRepresentable {
    let text: String
    let json: Bool
    var pasteboard: NSPasteboard? = nil

    private static let jsonToken = try? NSRegularExpression(
        pattern: #""(?:\\.|[^"\\])*"|\b(?:true|false|null)\b|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?"#)

    func makeNSView(context: Context) -> NSScrollView {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        layout.allowsNonContiguousLayout = true
        storage.addLayoutManager(layout)
        let unlimited = CGFloat.greatestFiniteMagnitude
        let container = NSTextContainer(containerSize: NSSize(width: json ? unlimited : 1, height: unlimited))
        container.widthTracksTextView = !json
        layout.addTextContainer(container)
        let editor = PreviewTextView(frame: .zero, textContainer: container)
        editor.isRichText = false
        editor.isEditable = false
        editor.isSelectable = true
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = json
        editor.autoresizingMask = json ? [] : [.width]
        editor.maxSize = NSSize(width: unlimited, height: unlimited)
        editor.textContainerInset = NSSize(width: 7, height: 6)
        editor.backgroundColor = PanelPalette.Native.listing
        let scroll = NSScrollView()
        scroll.backgroundColor = editor.backgroundColor
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = json
        scroll.autohidesScrollers = true
        scroll.documentView = editor
        if json {
            scroll.verticalRulerView = WorkbenchLineGutter(scroll: scroll, text: editor)
            scroll.hasVerticalRuler = true
            scroll.rulersVisible = true
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? PreviewTextView else { return }
        editor.pasteboard = pasteboard
        guard editor.string != text else { return }
        editor.string = text
        editor.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        editor.textColor = PanelPalette.Native.ink
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        guard json else { return }
        let lines = SFTPTextLines(lfSeparated: text)
        (scroll.verticalRulerView as? WorkbenchLineGutter)?.setLines(lines, firstLine: 1, total: lines.starts.count, lastPage: true)
        let ns = text as NSString
        Self.jsonToken?.enumerateMatches(in: text, range: NSRange(location: 0, length: ns.length)) { match, _, _ in
            guard let range = match?.range else { return }
            let end = NSMaxRange(range)
            let color = ns.character(at: range.location) == 34
                ? (end < ns.length && ns.character(at: end) == 58 ? PanelPalette.Native.accent : PanelPalette.Native.good)
                : PanelPalette.Native.warning
            editor.layoutManager?.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: range)
        }
    }

    private final class PreviewTextView: NSTextView {
        var pasteboard: NSPasteboard?

        override func copy(_ sender: Any?) {
            let source = string as NSString
            let ranges = selectedRanges.map(\.rangeValue).filter { $0.length > 0 && NSMaxRange($0) <= source.length }
            guard !ranges.isEmpty else { return }
            KafkaSelectablePreview.copyPlainText(ranges.map { source.substring(with: $0) }.joined(separator: "\n"),
                                                 to: pasteboard ?? .general)
        }
    }

    static func copyPlainText(_ value: String, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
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
