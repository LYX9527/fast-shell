import AppKit
import SwiftUI
import WorkbenchUI

@MainActor
struct SFTPEditorFindReplaceBar: View {
    @ObservedObject var editor: SFTPTextEditor
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.accent)
                WorkbenchField(
                    label: WorkbenchLocalization.string("查找文本", locale: locale),
                    text: $editor.findQuery,
                    placeholder: WorkbenchLocalization.string("在当前文档中查找…", locale: locale),
                    autofocus: true,
                    onSubmit: { editor.findNext(forward: true) }
                )
                .frame(minWidth: 160, maxWidth: 260)
                WorkbenchCheckbox("区分大小写", isOn: $editor.findCaseSensitive, compact: true)
                WorkbenchAction("上一处", compact: true) { editor.findNext(forward: false) }
                    .disabled(editor.findQuery.isEmpty)
                WorkbenchAction("下一处", compact: true) { editor.findNext(forward: true) }
                    .disabled(editor.findQuery.isEmpty)
                Text(verbatim: editor.findMatchSummary)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted)
                    .frame(minWidth: 64, alignment: .trailing)
                Spacer(minLength: 4)
                PanelIconButton("xmark", "关闭查找栏") { editor.showingFindBar = false }
            }
            HStack(spacing: 6) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.muted)
                WorkbenchField(
                    label: WorkbenchLocalization.string("替换为", locale: locale),
                    text: $editor.replaceQuery,
                    placeholder: WorkbenchLocalization.string("替换为…", locale: locale),
                    onSubmit: { editor.replaceCurrentMatch() }
                )
                .frame(minWidth: 160, maxWidth: 260)
                WorkbenchAction("替换当前", compact: true) { editor.replaceCurrentMatch() }
                    .disabled(editor.findQuery.isEmpty || editor.busy)
                WorkbenchAction("全部替换", compact: true) { editor.replaceAllMatches() }
                    .disabled(editor.findQuery.isEmpty || editor.busy)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(PanelPalette.toolbar)
        .onChange(of: editor.findQuery) { _, _ in editor.refreshFindCount() }
        .onChange(of: editor.findCaseSensitive) { _, _ in editor.refreshFindCount() }
    }
}

struct SFTPUnifiedDiffLine: Identifiable, Sendable {
    enum Kind: Sendable {
        case context
        case removed
        case added
    }

    let id: Int
    let kind: Kind
    let oldLineNumber: Int?
    let newLineNumber: Int?
    let text: String
}

enum SFTPUnifiedDiffBuilder {
    /// Builds a bounded line-by-line unified diff preview for pre-save inspection.
    static func build(original: String, modified: String, maxPreviewLines: Int = 1_200) -> (lines: [SFTPUnifiedDiffLine], additions: Int, deletions: Int, truncated: Bool) {
        let oldLines = original.components(separatedBy: "\n")
        let newLines = modified.components(separatedBy: "\n")
        if oldLines == newLines {
            return ([], 0, 0, false)
        }

        // Fast prefix/suffix anchor + Myers/LCS window on changed core (capped for instant UI responsiveness).
        var prefix = 0
        let minCount = min(oldLines.count, newLines.count)
        while prefix < minCount && oldLines[prefix] == newLines[prefix] {
            prefix += 1
        }
        var oldEnd = oldLines.count
        var newEnd = newLines.count
        while oldEnd > prefix && newEnd > prefix && oldLines[oldEnd - 1] == newLines[newEnd - 1] {
            oldEnd -= 1
            newEnd -= 1
        }

        var output: [SFTPUnifiedDiffLine] = []
        var nextID = 0
        var addedCount = 0
        var removedCount = 0

        let ctxBeforeStart = max(0, prefix - 3)
        for idx in ctxBeforeStart..<prefix {
            output.append(SFTPUnifiedDiffLine(id: nextID, kind: .context, oldLineNumber: idx + 1, newLineNumber: idx + 1, text: oldLines[idx]))
            nextID += 1
        }

        let oldMid = Array(oldLines[prefix..<oldEnd])
        let newMid = Array(newLines[prefix..<newEnd])

        if oldMid.count * newMid.count <= 160_000 {
            let n = oldMid.count, m = newMid.count
            var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
            if n > 0 && m > 0 {
                for i in stride(from: n - 1, through: 0, by: -1) {
                    for j in stride(from: m - 1, through: 0, by: -1) {
                        if oldMid[i] == newMid[j] {
                            dp[i][j] = dp[i + 1][j + 1] + 1
                        } else {
                            dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                        }
                    }
                }
            }
            var i = 0, j = 0
            while i < n || j < m {
                if i < n && j < m && oldMid[i] == newMid[j] {
                    output.append(SFTPUnifiedDiffLine(id: nextID, kind: .context, oldLineNumber: prefix + i + 1, newLineNumber: prefix + j + 1, text: oldMid[i]))
                    i += 1; j += 1
                } else if j < m && (i == n || dp[i][j + 1] >= dp[i + 1][j]) {
                    output.append(SFTPUnifiedDiffLine(id: nextID, kind: .added, oldLineNumber: nil, newLineNumber: prefix + j + 1, text: newMid[j]))
                    addedCount += 1; j += 1
                } else if i < n {
                    output.append(SFTPUnifiedDiffLine(id: nextID, kind: .removed, oldLineNumber: prefix + i + 1, newLineNumber: nil, text: oldMid[i]))
                    removedCount += 1; i += 1
                }
                nextID += 1
            }
        } else {
            for (offset, line) in oldMid.enumerated() {
                output.append(SFTPUnifiedDiffLine(id: nextID, kind: .removed, oldLineNumber: prefix + offset + 1, newLineNumber: nil, text: line))
                removedCount += 1; nextID += 1
            }
            for (offset, line) in newMid.enumerated() {
                output.append(SFTPUnifiedDiffLine(id: nextID, kind: .added, oldLineNumber: nil, newLineNumber: prefix + offset + 1, text: line))
                addedCount += 1; nextID += 1
            }
        }

        let ctxAfterEnd = min(oldLines.count, oldEnd + 3)
        for offset in 0..<(ctxAfterEnd - oldEnd) {
            output.append(SFTPUnifiedDiffLine(
                id: nextID,
                kind: .context,
                oldLineNumber: oldEnd + offset + 1,
                newLineNumber: newEnd + offset + 1,
                text: oldLines[oldEnd + offset]
            ))
            nextID += 1
        }

        let truncated = output.count > maxPreviewLines
        let capped = truncated ? Array(output.prefix(maxPreviewLines)) : output
        return (capped, addedCount, removedCount, truncated)
    }
}

@MainActor
struct SFTPPreSaveDiffSheet: View {
    @Environment(\.dismiss) private var dismiss
    let path: String
    let originalText: String
    let currentText: String
    let onConfirmSave: () -> Void

    private var diff: (lines: [SFTPUnifiedDiffLine], additions: Int, deletions: Int, truncated: Bool) {
        SFTPUnifiedDiffBuilder.build(original: originalText, modified: currentText)
    }

    var body: some View {
        let computed = diff
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.left.arrow.right.doc.vertical")
                    .foregroundStyle(PanelPalette.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("保存前变更对比 (Pre-Save Diff)")
                        .font(.system(size: 14, weight: .semibold))
                    Text(verbatim: path)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Text(verbatim: "+\(computed.additions)")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(PanelPalette.good)
                Text(verbatim: "-\(computed.deletions)")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(PanelPalette.error)
            }

            PanelRule()

            if computed.lines.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 22))
                        .foregroundStyle(PanelPalette.good)
                    Text("当前内容与远端基线完全一致，无任何差异。")
                        .font(.system(size: 12))
                        .foregroundStyle(PanelPalette.muted)
                }
                .frame(maxWidth: .infinity, minHeight: 240)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(computed.lines) { item in
                            HStack(spacing: 6) {
                                Text(verbatim: item.oldLineNumber.map(String.init) ?? "")
                                    .frame(width: 38, alignment: .trailing)
                                Text(verbatim: item.newLineNumber.map(String.init) ?? "")
                                    .frame(width: 38, alignment: .trailing)
                                Text(verbatim: item.kind == .added ? "+" : (item.kind == .removed ? "-" : " "))
                                    .fontWeight(.bold)
                                    .frame(width: 12)
                                Text(verbatim: item.text)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(
                                item.kind == .added ? PanelPalette.good :
                                    (item.kind == .removed ? PanelPalette.error : PanelPalette.ink.opacity(0.85))
                            )
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(
                                item.kind == .added ? PanelPalette.good.opacity(0.11) :
                                    (item.kind == .removed ? PanelPalette.error.opacity(0.11) : Color.clear)
                            )
                        }
                    }
                }
                .frame(minHeight: 300, maxHeight: 420)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
            }

            if computed.truncated {
                Text("差异较长，仅预览前 1,200 行变更。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(PanelPalette.muted)
            }

            WorkbenchFormActions {
                WorkbenchAction("关闭预览", shortcut: .cancelAction) { dismiss() }
                if !computed.lines.isEmpty {
                    WorkbenchAction("确认保存并上传", primary: true, shortcut: .defaultAction) {
                        dismiss()
                        onConfirmSave()
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 680)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
    }
}
