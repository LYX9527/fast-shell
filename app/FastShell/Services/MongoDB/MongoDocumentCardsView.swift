import SwiftUI
import WorkbenchUI

struct MongoPluginInstallCard: View {
    let installing: Bool
    let onInstall: () -> Void
    let onImportArchive: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "puzzlepiece.extension.fill")
                .font(.system(size: 30))
                .foregroundStyle(PanelPalette.accent)
            Text("需要 MongoDB 原生驱动插件 (mongo.fsplugin)")
                .font(.system(size: 14, weight: .semibold))
            Text(NativePluginID.mongo.summaryDetail)
                .font(.system(size: 11))
                .foregroundStyle(PanelPalette.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
            HStack(spacing: 10) {
                WorkbenchAction(
                    installing ? "正在下载并校验…" : "一键下载安装插件",
                    systemImage: "arrow.down.circle.fill",
                    primary: true,
                    action: onInstall
                )
                .disabled(installing)

                WorkbenchAction("导入离线插件包…", systemImage: "square.and.arrow.down", action: onImportArchive)
                    .disabled(installing)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct MongoDocumentTreeCard: View {
    let row: MongoDocumentRow
    let isExpanded: Bool
    let onToggleExpand: () -> Void
    let onEdit: () -> Void
    let onCopy: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button(action: onToggleExpand) {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(PanelPalette.muted)
                        Text(verbatim: "_id: \(row.idDisplay)")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(PanelPalette.accent)
                    }
                }
                .buttonStyle(.plain)

                Spacer()
                WorkbenchAction("复制 JSON", compact: true, action: onCopy)
                WorkbenchAction("编辑", compact: true, action: onEdit)
                WorkbenchAction("删除", destructive: true, compact: true, action: onDelete)
            }

            let visibleNodes = isExpanded ? row.treeNodes : Array(row.treeNodes.prefix(6))
            VStack(alignment: .leading, spacing: 3) {
                ForEach(visibleNodes) { node in
                    MongoTreeNodeRow(node: node, depth: 0)
                }
                if !isExpanded && row.treeNodes.count > 6 {
                    Button(action: onToggleExpand) {
                        Text("展开其余 \(row.treeNodes.count - 6) 个字段…")
                            .font(.system(size: 10.5))
                            .foregroundStyle(PanelPalette.accent)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(PanelPalette.raised)
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(PanelPalette.border, lineWidth: 1)
                )
        )
    }
}

private struct MongoTreeNodeRow: View {
    let node: MongoDocumentTreeNode
    let depth: Int
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if !node.children.isEmpty {
                    Button { expanded.toggle() } label: {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(PanelPalette.muted)
                            .frame(width: 10)
                    }
                    .buttonStyle(.plain)
                } else {
                    Spacer().frame(width: 10)
                }

                Text(verbatim: node.key)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(PanelPalette.ink)
                Text(verbatim: node.typeBadge)
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(PanelPalette.track, in: RoundedRectangle(cornerRadius: 3))
                    .foregroundStyle(PanelPalette.muted)
                Text(verbatim: node.valuePreview)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted)
                    .lineLimit(1)
                    .textSelection(.enabled)
            }
            .padding(.leading, CGFloat(depth * 14))

            if expanded {
                ForEach(node.children) { child in
                    MongoTreeNodeRow(node: child, depth: depth + 1)
                }
            }
        }
    }
}

struct MongoDocumentEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    @State private var jsonText: String
    let confirmLabel: LocalizedStringResource
    let onSave: (String) async -> Bool
    @State private var saving = false

    init(
        title: String,
        initialJSON: String,
        confirmLabel: LocalizedStringResource,
        onSave: @escaping (String) async -> Bool
    ) {
        self.title = title
        _jsonText = State(initialValue: initialJSON)
        self.confirmLabel = confirmLabel
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: title).font(.system(size: 14, weight: .semibold))
            Text("支持标准 JSON 与 MongoDB Relaxed EJSON（如 {\"$oid\": \"...\"}, {\"$date\": \"...\"}）。")
                .font(.system(size: 11))
                .foregroundStyle(PanelPalette.muted)

            TextEditor(text: $jsonText)
                .font(.system(size: 11.5, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(PanelPalette.raised)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.border, lineWidth: 1))
                )

            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(saving)
                WorkbenchAction(confirmLabel, primary: true, shortcut: .defaultAction) {
                    saving = true
                    Task {
                        let ok = await onSave(jsonText)
                        saving = false
                        if ok { dismiss() }
                    }
                }
                .disabled(saving)
            }
        }
        .padding(16)
        .frame(width: 560, height: 420)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
    }
}
