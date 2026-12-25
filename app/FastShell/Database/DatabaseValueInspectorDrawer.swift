import AppKit
import Foundation
import PDFKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchCore
import WorkbenchUI

struct DatabaseForeignKeyTarget: Equatable, Sendable {
    let sourceColumns: [String]
    let refSchema: String
    let refTable: String
    let refColumns: [String]

    var refColumn: String { refColumns.first ?? "" }
    var isComposite: Bool { sourceColumns.count > 1 && sourceColumns.count == refColumns.count }

    init(sourceColumns: [String] = [], refSchema: String, refTable: String, refColumns: [String]) {
        self.sourceColumns = sourceColumns
        self.refSchema = refSchema
        self.refTable = refTable
        self.refColumns = refColumns
    }

    init(refSchema: String, refTable: String, refColumn: String) {
        self.sourceColumns = []
        self.refSchema = refSchema
        self.refTable = refTable
        self.refColumns = [refColumn]
    }
}

struct DatabaseInspectedCell: Equatable {
    let columnName: String
    let dataType: String
    let rowNumber: Int
    let cell: TabularCell
    var foreignKey: DatabaseForeignKeyTarget?
    var fkFilterPairs: [(columnName: String, value: String)] = []
    var rowIndex: Int? = nil
    var columnIndex: Int? = nil
    var pkColumns: [String] = []
    var pkValues: [String] = []
    var canWriteBack = false

    static func == (lhs: DatabaseInspectedCell, rhs: DatabaseInspectedCell) -> Bool {
        lhs.columnName == rhs.columnName
            && lhs.dataType == rhs.dataType
            && lhs.rowNumber == rhs.rowNumber
            && lhs.cell.kind == rhs.cell.kind
            && lhs.cell.value == rhs.cell.value
            && lhs.foreignKey == rhs.foreignKey
            && lhs.rowIndex == rhs.rowIndex
            && lhs.columnIndex == rhs.columnIndex
            && lhs.canWriteBack == rhs.canWriteBack
    }
}

struct DatabaseValueInspectorDrawer: View {
    enum Mode: String, CaseIterable {
        case raw
        case edit
        case mediaPreview
        case jsonPretty
        case jsonTree
    }

    @Environment(\.locale) private var locale
    let inspected: DatabaseInspectedCell
    let onClose: () -> Void
    var onJumpForeignKey: ((DatabaseForeignKeyTarget, [(columnName: String, value: String)]) -> Void)? = nil
    var onWriteBack: ((Int, Int, String?, Bool) -> Void)? = nil
    var onFetchFullLob: ((DatabaseInspectedCell) async throws -> JDBCFetchFullLobResponse)? = nil

    @State private var mode: Mode = .raw
    @State private var editBuffer: String = ""
    @State private var editIsNull: Bool = false
    @State private var fullLob: JDBCFetchFullLobResponse?
    @State private var loadingLob = false
    @State private var lobError: String?

    private var effectiveTextValue: String {
        if let fullLob, !fullLob.isNull, fullLob.encoding == "utf8" {
            return fullLob.data
        }
        return inspected.cell.value
    }

    private var effectiveBinaryData: Data? {
        if let fullLob, let bytes = fullLob.decodedBytes, !bytes.isEmpty {
            return bytes
        }
        if inspected.cell.kind == .blob {
            return Self.decodeHexData(inspected.cell.value)
        }
        return nil
    }

    private var previewNSImage: NSImage? {
        guard let bytes = effectiveBinaryData, bytes.count >= 8 else { return nil }
        if let img = NSImage(data: bytes), img.size.width > 0 {
            return img
        }
        if bytes.starts(with: [0x25, 0x50, 0x44, 0x46, 0x2D]),
           let pdf = PDFDocument(data: bytes),
           let page = pdf.page(at: 0) {
            return page.thumbnail(of: NSSize(width: 560, height: 740), for: .mediaBox)
        }
        return nil
    }

    private var isDateOrTimeColumn: Bool {
        let lower = inspected.dataType.lowercased()
        return lower.contains("date") || lower.contains("time")
    }

    private var canLoadFullLob: Bool {
        onFetchFullLob != nil
            && !inspected.pkColumns.isEmpty
            && (inspected.cell.kind == .oversized || inspected.cell.kind == .blob || inspected.cell.value.utf8.count >= 16_384)
            && fullLob == nil
    }

    private var rawText: String {
        if let fullLob {
            if fullLob.isNull { return "NULL" }
            if fullLob.encoding == "utf8" { return fullLob.data }
            return "[BLOB \(fullLob.byteLength) B · \(fullLob.mime)]"
        }
        return switch inspected.cell.kind {
        case .null: "NULL"
        case .blob: "0x" + inspected.cell.value
        default: inspected.cell.value
        }
    }

    private var parsedJSON: Any? {
        guard inspected.cell.kind == .text || inspected.cell.kind == .oversized || fullLob?.encoding == "utf8" else { return nil }
        let trimmed = effectiveTextValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) ||
              (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")) else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: [])
    }

    private var prettyJSONText: String? {
        guard parsedJSON != nil else { return nil }
        return try? APIJSONFormatting.pretty(effectiveTextValue)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "doc.text.magnifyingglass").foregroundStyle(PanelPalette.accent)
                Text(verbatim: inspected.columnName)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                if !inspected.dataType.isEmpty {
                    Text(verbatim: inspected.dataType)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(PanelPalette.accent)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(PanelPalette.selected, in: Capsule())
                }
                Spacer(minLength: 4)
                Text("#\(inspected.rowNumber)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted)
                DatabaseIconButton("xmark", "关闭值查看器", action: onClose)
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(PanelPalette.surface)

            DatabaseRule()

            HStack(spacing: 6) {
                modeChip("原始值", target: .raw)
                if inspected.canWriteBack && onWriteBack != nil {
                    modeChip("编辑写回", target: .edit)
                }
                if previewNSImage != nil {
                    modeChip("媒体预览", target: .mediaPreview)
                }
                if prettyJSONText != nil {
                    modeChip("JSON 高亮", target: .jsonPretty)
                    modeChip("JSON 树形", target: .jsonTree)
                }
                Spacer(minLength: 2)
                let byteCount = fullLob?.byteLength ?? (effectiveBinaryData?.count ?? effectiveTextValue.utf8.count)
                Text("\(byteCount) B")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted)
            }
            .padding(.horizontal, 10)
            .frame(height: 29)
            .background(PanelPalette.surface)

            if canLoadFullLob || loadingLob || lobError != nil {
                DatabaseRule()
                HStack(spacing: 6) {
                    if loadingLob {
                        WorkbenchActivityLine().frame(width: 48)
                        Text("正在流式拉取完整大字段…").font(.system(size: 10.5)).foregroundStyle(PanelPalette.muted)
                    } else if let lobError {
                        Text(verbatim: lobError).font(.system(size: 10.5)).foregroundStyle(PanelPalette.error).lineLimit(1)
                    } else {
                        Text("当前为截断预览片段").font(.system(size: 10.5)).foregroundStyle(PanelPalette.warning)
                    }
                    Spacer()
                    if canLoadFullLob && !loadingLob {
                        WorkbenchAction("加载完整大字段", primary: true, compact: true) {
                            loadFullLob()
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(PanelPalette.warning.opacity(0.09))
            }

            DatabaseRule()

            Group {
                if mode == .edit, inspected.canWriteBack, let rowIdx = inspected.rowIndex, let colIdx = inspected.columnIndex {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            WorkbenchCheckbox("设为 NULL", isOn: $editIsNull, compact: true)
                            if isDateOrTimeColumn {
                                WorkbenchAction("填入 NOW()", compact: true) {
                                    editIsNull = false
                                    editBuffer = Self.currentTimestampLiteral(for: inspected.dataType)
                                }
                            }
                            if prettyJSONText != nil {
                                WorkbenchAction("美化 JSON", compact: true) {
                                    if let pretty = try? APIJSONFormatting.pretty(editBuffer) {
                                        editBuffer = pretty
                                    }
                                }
                            }
                            Spacer()
                            WorkbenchAction("写回单元格", primary: true, compact: true) {
                                onWriteBack?(rowIdx, colIdx, editIsNull ? nil : editBuffer, editIsNull)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, 8)

                        TextEditor(text: $editBuffer)
                            .font(.system(size: 11.5, design: .monospaced))
                            .scrollContentBackground(.hidden)
                            .disabled(editIsNull)
                            .opacity(editIsNull ? 0.45 : 1.0)
                            .padding(8)
                    }
                } else if mode == .mediaPreview, let img = previewNSImage {
                    ScrollView {
                        VStack(spacing: 8) {
                            Image(nsImage: img)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: 380, maxHeight: 380)
                                .padding(8)
                                .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 6))
                            if let bytes = effectiveBinaryData {
                                WorkbenchAction("导出原始二进制文件…", compact: true) {
                                    exportBinary(bytes)
                                }
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity)
                    }
                } else if inspected.cell.kind == .null && fullLob == nil {
                    Text("NULL")
                        .font(.system(size: 12, design: .monospaced).italic())
                        .foregroundStyle(PanelPalette.muted)
                        .padding(12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else if mode == .jsonPretty, let prettyJSONText {
                    ScrollView([.vertical, .horizontal]) {
                        Text(Self.highlightedJSON(prettyJSONText))
                            .font(.system(size: 11.5, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else if mode == .jsonTree, let parsedJSON {
                    ScrollView {
                        JSONTreeNodeView(label: "root", value: parsedJSON, depth: 0)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    ScrollView {
                        Text(verbatim: rawText)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(PanelPalette.ink)
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(PanelPalette.listing)

            DatabaseRule()

            HStack(spacing: 6) {
                WorkbenchAction("复制原值", compact: true) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(rawText, forType: .string)
                }
                if let prettyJSONText {
                    WorkbenchAction("复制格式化 JSON", compact: true) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(prettyJSONText, forType: .string)
                    }
                }
                if let bytes = effectiveBinaryData, mode != .mediaPreview {
                    WorkbenchAction("导出二进制…", compact: true) {
                        exportBinary(bytes)
                    }
                }
                Spacer()
                if let fk = inspected.foreignKey, inspected.cell.kind != .null, let onJumpForeignKey {
                    let pairs = inspected.fkFilterPairs.isEmpty
                        ? [(columnName: fk.refColumn, value: inspected.cell.value)]
                        : inspected.fkFilterPairs
                    WorkbenchAction("跳转父表 \(fk.refTable) ↗", primary: true, compact: true) {
                        onJumpForeignKey(fk, pairs)
                    }
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 33)
            .background(PanelPalette.surface)
        }
        .frame(minWidth: 280, idealWidth: 340, maxWidth: 460)
        .onChange(of: inspected, initial: true) { _, next in
            fullLob = nil
            lobError = nil
            editIsNull = next.cell.kind == .null
            editBuffer = next.cell.kind == .null ? "" : next.cell.value
            if previewNSImage != nil {
                mode = .mediaPreview
            } else if prettyJSONText != nil {
                mode = .jsonPretty
            } else {
                mode = .raw
            }
        }
    }

    private func loadFullLob() {
        guard let onFetchFullLob, !loadingLob else { return }
        loadingLob = true
        lobError = nil
        Task {
            defer { loadingLob = false }
            do {
                let res = try await onFetchFullLob(inspected)
                fullLob = res
                if !res.isNull && res.encoding == "utf8" {
                    editBuffer = res.data
                    editIsNull = false
                }
                if previewNSImage != nil {
                    mode = .mediaPreview
                } else if prettyJSONText != nil {
                    mode = .jsonPretty
                }
            } catch {
                lobError = (error as? JDBCError)?.workbenchDescription(locale: locale) ?? error.localizedDescription
            }
        }
    }

    private func exportBinary(_ bytes: Data) {
        let panel = NSSavePanel()
        let ext: String = {
            if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
            if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
            if bytes.starts(with: [0x25, 0x50, 0x44, 0x46]) { return "pdf" }
            if bytes.count >= 12, bytes[8..<12].elementsEqual([0x57, 0x45, 0x42, 0x50]) { return "webp" }
            return "bin"
        }()
        panel.nameFieldStringValue = "\(inspected.columnName)-row\(inspected.rowNumber).\(ext)"
        if panel.runModal() == .OK, let url = panel.url {
            try? bytes.write(to: url, options: .atomic)
        }
    }

    static func currentTimestampLiteral(for dataType: String) -> String {
        let lower = dataType.lowercased()
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        if lower == "date" {
            df.dateFormat = "yyyy-MM-dd"
        } else if lower.hasPrefix("time") && !lower.contains("stamp") {
            df.dateFormat = "HH:mm:ss"
        } else {
            df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        }
        return df.string(from: Date())
    }

    private static func decodeHexData(_ rawHex: String) -> Data? {
        var clean = rawHex.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("0x") || clean.hasPrefix("0X") { clean = String(clean.dropFirst(2)) }
        guard !clean.isEmpty, clean.count.isMultiple(of: 2) else { return nil }
        var out = Data(capacity: clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let b = UInt8(clean[idx..<next], radix: 16) else { return nil }
            out.append(b)
            idx = next
        }
        return out
    }

    private func modeChip(_ title: LocalizedStringResource, target: Mode) -> some View {
        Button { mode = target } label: {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .padding(.horizontal, 7)
                .frame(height: 21)
        }
        .buttonStyle(WorkbenchButton(
            ink: mode == target ? PanelPalette.accent : PanelPalette.muted,
            fill: mode == target ? PanelPalette.selected : .clear
        ))
    }

    static func highlightedJSON(_ pretty: String) -> AttributedString {
        var attributed = AttributedString(pretty)
        attributed.foregroundColor = PanelPalette.ink
        guard let keyRegex = try? NSRegularExpression(pattern: #""([^"\\]|\\.)*"\s*:"#),
              let strRegex = try? NSRegularExpression(pattern: #":\s*"([^"\\]|\\.)*""#),
              let numBoolRegex = try? NSRegularExpression(pattern: #":\s*(-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?|true|false|null)"#) else {
            return attributed
        }
        let ns = pretty as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        for match in numBoolRegex.matches(in: pretty, range: fullRange) {
            if let r = Range(match.range(at: 1), in: pretty),
               let ar = Range(r, in: attributed) {
                attributed[ar].foregroundColor = PanelPalette.warning
            }
        }
        for match in strRegex.matches(in: pretty, range: fullRange) {
            if let r = Range(match.range, in: pretty),
               let ar = Range(r, in: attributed) {
                attributed[ar].foregroundColor = PanelPalette.good
            }
        }
        for match in keyRegex.matches(in: pretty, range: fullRange) {
            if let r = Range(match.range, in: pretty),
               let ar = Range(r, in: attributed) {
                attributed[ar].foregroundColor = PanelPalette.accent
            }
        }
        return attributed
    }
}

private struct JSONTreeNodeView: View {
    let label: String
    let value: Any
    let depth: Int
    @State private var expanded = true

    var body: some View {
        if let dict = value as? [String: Any] {
            VStack(alignment: .leading, spacing: 3) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(PanelPalette.muted)
                        Text(verbatim: label).font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(PanelPalette.accent)
                        Text(verbatim: "{\(dict.count)}").font(.system(size: 10, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                    }
                }
                .buttonStyle(.plain)
                if expanded && depth < 12 {
                    ForEach(dict.keys.sorted(), id: \.self) { k in
                        if let child = dict[k] {
                            JSONTreeNodeView(label: k, value: child, depth: depth + 1)
                                .padding(.leading, 14)
                        }
                    }
                }
            }
        } else if let array = value as? [Any] {
            VStack(alignment: .leading, spacing: 3) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(PanelPalette.muted)
                        Text(verbatim: label).font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(PanelPalette.accent)
                        Text(verbatim: "[\(array.count)]").font(.system(size: 10, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                    }
                }
                .buttonStyle(.plain)
                if expanded && depth < 12 {
                    ForEach(Array(array.prefix(200).enumerated()), id: \.offset) { idx, child in
                        JSONTreeNodeView(label: "[\(idx)]", value: child, depth: depth + 1)
                            .padding(.leading, 14)
                    }
                }
            }
        } else {
            HStack(alignment: .top, spacing: 6) {
                Text(verbatim: "\(label):")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(PanelPalette.accent)
                Text(verbatim: scalarDisplay(value))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(scalarColor(value))
                    .textSelection(.enabled)
            }
            .padding(.leading, 12)
        }
    }

    private func scalarDisplay(_ val: Any) -> String {
        if val is NSNull { return "null" }
        if let str = val as? String { return "\"\(str)\"" }
        if let num = val as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue ? "true" : "false"
            }
            return num.stringValue
        }
        return String(describing: val)
    }

    private func scalarColor(_ val: Any) -> Color {
        if val is NSNull { return PanelPalette.muted }
        if val is String { return PanelPalette.good }
        return PanelPalette.warning
    }
}

struct DatabaseSessionMonitorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @ObservedObject var session: DatabaseSessionModel

    @State private var processes: [JDBCProcessItem] = []
    @State private var searchText = ""
    @State private var loading = false
    @State private var errorMessage: String?

    private var filtered: [JDBCProcessItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return processes }
        return processes.filter {
            $0.id.lowercased().contains(q) ||
            $0.user.lowercased().contains(q) ||
            $0.database.lowercased().contains(q) ||
            $0.state.lowercased().contains(q) ||
            $0.sql.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label("数据库会话与慢查询监控", systemImage: "waveform.path.ecg")
                    .font(.system(size: 14, weight: .semibold))
                if loading { ProgressView().controlSize(.small) }
                Spacer()
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    TextField(WorkbenchLocalization.string("筛选会话 ID、用户、库或 SQL…", locale: locale), text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                }
                .padding(.horizontal, 8)
                .frame(width: 240, height: 26)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                WorkbenchAction("刷新", compact: true) { Task { await reload() } }
                    .disabled(loading)
                WorkbenchAction("关闭", compact: true) { dismiss() }
            }

            if let errorMessage {
                Text(verbatim: errorMessage)
                    .font(.system(size: 11.5))
                    .foregroundStyle(PanelPalette.error)
            }

            DatabaseRule()

            if filtered.isEmpty && !loading {
                Text("当前没有活跃的数据库会话或匹配记录。")
                    .font(.system(size: 12))
                    .foregroundStyle(PanelPalette.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(filtered) { item in
                            let isSlow = item.timeSeconds >= 5 && !item.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 8) {
                                    Text(verbatim: "#\(item.id)")
                                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                                        .foregroundStyle(isSlow ? PanelPalette.error : PanelPalette.accent)
                                    Text(verbatim: "\(item.user)@\(item.host.isEmpty ? "local" : item.host)")
                                        .font(.system(size: 11, design: .monospaced))
                                    if !item.database.isEmpty {
                                        Text(verbatim: item.database)
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(PanelPalette.muted)
                                    }
                                    Text(verbatim: item.state.isEmpty ? item.command : "\(item.command) · \(item.state)")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(PanelPalette.muted)
                                    Spacer()
                                    Text("\(item.timeSeconds)s")
                                        .font(.system(size: 11, weight: isSlow ? .bold : .regular, design: .monospaced))
                                        .foregroundStyle(isSlow ? PanelPalette.error : PanelPalette.muted)
                                    WorkbenchAction("终止查询", compact: true) {
                                        Task { await kill(item.id, queryOnly: true) }
                                    }
                                    .disabled(session.isClientReadOnlyLocked)
                                    WorkbenchAction("断开连接", compact: true) {
                                        Task { await kill(item.id, queryOnly: false) }
                                    }
                                    .disabled(session.isClientReadOnlyLocked)
                                }
                                if !item.sql.isEmpty {
                                    Text(verbatim: item.sql)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(PanelPalette.ink)
                                        .lineLimit(3)
                                        .textSelection(.enabled)
                                }
                            }
                            .padding(9)
                            .background(isSlow ? PanelPalette.error.opacity(0.10) : PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 740, height: 480)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .task { await reload() }
    }

    private func reload() async {
        loading = true
        errorMessage = nil
        defer { loading = false }
        do {
            let worker = try await session.openDedicatedWorker(for: session.activeDatabase)
            defer { Task { await worker.close() } }
            processes = try await worker.processList()
        } catch {
            errorMessage = (error as? JDBCError)?.workbenchDescription() ?? error.localizedDescription
        }
    }

    private func kill(_ id: String, queryOnly: Bool) async {
        let desc = queryOnly
            ? WorkbenchLocalization.string("终止生产数据库查询 #\(id)", locale: locale)
            : WorkbenchLocalization.string("强制断开生产数据库会话 #\(id)", locale: locale)
        guard session.confirmProdMutationIfNeeded(actionDescription: desc) else { return }
        do {
            let worker = try await session.openDedicatedWorker(for: session.activeDatabase)
            defer { Task { await worker.close() } }
            _ = try await worker.killProcess(id: id, queryOnly: queryOnly)
            await reload()
        } catch {
            errorMessage = (error as? JDBCError)?.workbenchDescription() ?? error.localizedDescription
        }
    }
}
