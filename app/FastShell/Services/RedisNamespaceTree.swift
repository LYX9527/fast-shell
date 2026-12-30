import AppKit
import Foundation
import SwiftUI
import WorkbenchUI
import zlib

enum RedisCompressionPreview {
    struct DecompressedResult: Equatable, Sendable {
        let format: String
        let data: Data
    }

    static let maxOutputBytes = 2 * 1024 * 1024

    static func tryDecompress(_ input: Data) -> DecompressedResult? {
        guard input.count >= 3 else { return nil }
        let b0 = input[input.startIndex]
        let b1 = input[input.index(after: input.startIndex)]

        let format: String
        if b0 == 0x1f && b1 == 0x8b {
            format = "Gzip"
        } else if (b0 == 0x78) && (Int(b0) * 256 + Int(b1)) % 31 == 0 {
            format = "Zlib"
        } else {
            return nil
        }

        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            MAX_WBITS + 32,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { return nil }
        defer { inflateEnd(&stream) }

        var output = Data()
        output.reserveCapacity(min(maxOutputBytes, input.count * 4))
        let chunkSize = 32_768
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let status: Int32 = input.withUnsafeBytes { (rawPtr: UnsafeRawBufferPointer) -> Int32 in
            guard let base = rawPtr.bindMemory(to: Bytef.self).baseAddress else { return Z_DATA_ERROR }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(input.count)

            while true {
                let stepStatus: Int32 = buffer.withUnsafeMutableBufferPointer { outBuf in
                    stream.next_out = outBuf.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    if output.count + produced > maxOutputBytes {
                        return Z_MEM_ERROR
                    }
                    output.append(buffer, count: produced)
                }
                if stepStatus == Z_STREAM_END {
                    return Z_STREAM_END
                }
                if stepStatus != Z_OK {
                    return stepStatus
                }
                if stream.avail_in == 0 && produced == 0 {
                    return Z_DATA_ERROR
                }
            }
        }

        guard status == Z_STREAM_END, !output.isEmpty else { return nil }
        return DecompressedResult(format: format, data: output)
    }
}

struct RedisNamespaceRow: Identifiable, Equatable {
    enum Kind: Equatable {
        case folder(prefix: String, name: String, leafCount: Int, expanded: Bool)
        case leaf(key: Data, label: String)
    }

    let id: String
    let depth: Int
    let kind: Kind
}

enum RedisNamespaceTreeBuilder {
    private final class TrieNode {
        let name: String
        let prefix: String
        var childrenOrder: [String] = []
        var children: [String: TrieNode] = [:]
        var leaves: [(key: Data, label: String)] = []
        var totalLeaves = 0

        init(name: String, prefix: String) {
            self.name = name
            self.prefix = prefix
        }
    }

    static func buildVisibleRows(keys: [Data], collapsedPrefixes: Set<String>) -> [RedisNamespaceRow] {
        let root = TrieNode(name: "", prefix: "")
        for keyData in keys {
            let text = String(data: keyData, encoding: .utf8) ?? keyData.base64EncodedString()
            let segments = splitSegments(text)
            if segments.count <= 1 {
                root.leaves.append((key: keyData, label: text))
                root.totalLeaves += 1
                continue
            }
            var current = root
            current.totalLeaves += 1
            var runningPrefix = ""
            for idx in 0..<(segments.count - 1) {
                let seg = segments[idx]
                runningPrefix = runningPrefix.isEmpty ? seg : "\(runningPrefix):\(seg)"
                if let next = current.children[seg] {
                    next.totalLeaves += 1
                    current = next
                } else {
                    let created = TrieNode(name: seg, prefix: runningPrefix)
                    created.totalLeaves = 1
                    current.children[seg] = created
                    current.childrenOrder.append(seg)
                    current = created
                }
            }
            let leafLabel = segments.last ?? text
            current.leaves.append((key: keyData, label: leafLabel))
        }

        var rows: [RedisNamespaceRow] = []
        rows.reserveCapacity(min(keys.count * 2, 4096))

        func flatten(_ node: TrieNode, depth: Int) {
            for childName in node.childrenOrder {
                guard let child = node.children[childName] else { continue }
                let isExpanded = !collapsedPrefixes.contains(child.prefix)
                rows.append(RedisNamespaceRow(
                    id: "folder:\(child.prefix)",
                    depth: depth,
                    kind: .folder(prefix: child.prefix, name: child.name, leafCount: child.totalLeaves, expanded: isExpanded)
                ))
                if isExpanded {
                    flatten(child, depth: depth + 1)
                }
            }
            for (leafIdx, leaf) in node.leaves.enumerated() {
                rows.append(RedisNamespaceRow(
                    id: "leaf:\(node.prefix)#\(leafIdx):\(leaf.key.hashValue)",
                    depth: depth,
                    kind: .leaf(key: leaf.key, label: leaf.label)
                ))
            }
        }

        flatten(root, depth: 0)
        return rows
    }

    private static func splitSegments(_ key: String) -> [String] {
        guard key.contains(":") || key.contains("/") else { return [key] }
        let parts = key.split(maxSplits: 10, omittingEmptySubsequences: true) { $0 == ":" || $0 == "/" }
        return parts.isEmpty ? [key] : parts.map(String.init)
    }
}

struct RedisNamespaceTreeView: View {
    @Environment(\.locale) private var locale
    let keys: [Data]
    let selectedKey: Data?
    let disabled: Bool
    let onSelectKey: (Data) -> Void
    var onPrefixAction: ((RedisPrefixBatchAction) -> Void)? = nil
    var smartEntityActions: ((String) -> [WorkbenchPopupItem])? = nil

    @State private var collapsedPrefixes: Set<String> = []
    @State private var cachedRows: [RedisNamespaceRow] = []
    @State private var hasBuiltRows = false

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    private func rebuildCachedRows() {
        cachedRows = RedisNamespaceTreeBuilder.buildVisibleRows(keys: keys, collapsedPrefixes: collapsedPrefixes)
        hasBuiltRows = true
    }

    private func keysMatchingPrefix(_ prefix: String) -> [Data] {
        let colonPrefix = Data("\(prefix):".utf8)
        let slashPrefix = Data("\(prefix)/".utf8)
        return keys.filter { $0.starts(with: colonPrefix) || $0.starts(with: slashPrefix) }
    }

    private func folderContextItems(prefix: String) -> [WorkbenchPopupItem] {
        let matched = keysMatchingPrefix(prefix)
        var items: [WorkbenchPopupItem] = [
            WorkbenchPopupItem(localized("复制前缀模式 (\(prefix):*)"), icon: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("\(prefix):*", forType: .string)
            }
        ]
        if let onPrefixAction, !matched.isEmpty {
            items.append(contentsOf: [
                WorkbenchPopupItem(
                    localized("采样前缀内存占用 (MEMORY USAGE)"),
                    icon: "memorychip",
                    separator: true
                ) {
                    onPrefixAction(.memorySample(prefix: prefix, keys: matched))
                },
                WorkbenchPopupItem(
                    localized("批量修改 TTL…"),
                    icon: "timer"
                ) {
                    onPrefixAction(.batchTTL(prefix: prefix, keys: matched))
                },
                WorkbenchPopupItem(
                    localized("导出前缀为 JSON…"),
                    icon: "square.and.arrow.up"
                ) {
                    onPrefixAction(.exportJSON(prefix: prefix, keys: matched))
                },
                WorkbenchPopupItem(
                    localized("批量安全删除 (UNLINK)…"),
                    icon: "trash",
                    destructive: true,
                    separator: true
                ) {
                    onPrefixAction(.batchUnlink(prefix: prefix, keys: matched))
                }
            ])
        }
        return items
    }

    var body: some View {
        let rows = hasBuiltRows ? cachedRows : RedisNamespaceTreeBuilder.buildVisibleRows(keys: keys, collapsedPrefixes: collapsedPrefixes)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(rows) { row in
                    switch row.kind {
                    case let .folder(prefix, name, leafCount, expanded):
                        Button {
                            if collapsedPrefixes.contains(prefix) {
                                collapsedPrefixes.remove(prefix)
                            } else {
                                collapsedPrefixes.insert(prefix)
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(PanelPalette.muted)
                                    .frame(width: 10)
                                Image(systemName: expanded ? "folder.fill" : "folder")
                                    .font(.system(size: 11))
                                    .foregroundStyle(PanelPalette.accent)
                                Text(verbatim: name)
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text("\(leafCount)")
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(PanelPalette.muted)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(PanelPalette.surface, in: Capsule())
                            }
                            .padding(.leading, CGFloat(6 + row.depth * 14))
                            .padding(.trailing, 8)
                            .frame(minHeight: 24)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: .clear))
                        .workbenchContextMenu("\(prefix):*") {
                            folderContextItems(prefix: prefix)
                        }

                    case let .leaf(key, label):
                        RedisNamespaceLeafRowView(
                            key: key,
                            label: label,
                            depth: row.depth,
                            isSelected: selectedKey == key,
                            locale: locale,
                            onSelect: { onSelectKey(key) },
                            smartEntityActions: smartEntityActions
                        )
                        .equatable()
                    }
                }
            }
            .padding(4)
        }
        .frame(height: min(300, max(120, CGFloat(rows.count) * 25 + 8)))
        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
        .disabled(disabled)
        .onAppear { if !hasBuiltRows { rebuildCachedRows() } }
        .onChange(of: keys) { _, _ in rebuildCachedRows() }
        .onChange(of: collapsedPrefixes) { _, _ in rebuildCachedRows() }
    }
}

private struct RedisNamespaceLeafRowView: View, Equatable {
    let key: Data
    let label: String
    let depth: Int
    let isSelected: Bool
    let locale: Locale
    let onSelect: () -> Void
    let smartEntityActions: ((String) -> [WorkbenchPopupItem])?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isSelected == rhs.isSelected
            && lhs.depth == rhs.depth
            && lhs.key == rhs.key
            && lhs.label == rhs.label
    }

    var body: some View {
        let fullKeyString = String(data: key, encoding: .utf8) ?? key.base64EncodedString()
        Button(action: onSelect) {
            HStack(spacing: 5) {
                Image(systemName: "key.horizontal")
                    .font(.system(size: 9.5))
                    .foregroundStyle(isSelected ? PanelPalette.accent : PanelPalette.muted)
                Text(verbatim: label)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 2)
            }
            .padding(.leading, CGFloat(18 + depth * 14))
            .padding(.trailing, 8)
            .frame(minHeight: 24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(WorkbenchButton(
            ink: PanelPalette.ink,
            fill: isSelected ? PanelPalette.selected : .clear
        ))
        .help(fullKeyString)
        .workbenchContextMenu(fullKeyString) {
            var items: [WorkbenchPopupItem] = [
                WorkbenchPopupItem(WorkbenchLocalization.string("复制完整键名", locale: locale), icon: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(fullKeyString, forType: .string)
                }
            ]
            if let smartEntityActions {
                items.append(contentsOf: smartEntityActions(fullKeyString))
            }
            return items
        }
    }
}
