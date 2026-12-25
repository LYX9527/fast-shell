import SwiftUI

/// Renders results without owning document state or executing queries and writes.
@MainActor
enum VectorDBResultViews {
    @ViewBuilder
    static func collection(result: VectorQueryResult?, rowOffset: Int, isLoaded: Bool?, operation: LocalizedStringResource?,
                           resizedWidths: Binding<[Int: CGFloat]>, onSelectionChange: @escaping ([Int]) -> Void,
                           onDeleteRows: @escaping ([Int]) -> Void, canDeleteRows: @escaping ([Int]) -> Bool) -> some View {
        if let result, !result.columns.isEmpty {
            DatabaseDataGrid(
                result: result.gridResult,
                rowOffset: rowOffset,
                allowsLocalEdits: false,
                onSelectionChange: onSelectionChange,
                onDeleteRows: onDeleteRows,
                canDeleteRows: canDeleteRows,
                resizedWidths: resizedWidths
            )
        } else if let result, result.rows.isEmpty {
            VStack(spacing: 6) {
                Text("没有符合条件的记录。")
                    .font(.system(size: 13, weight: .medium))
                if isLoaded == false {
                    Text("此 Collection 尚未就绪。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.warning)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Text(operation ?? "点击「查询」读取 Collection 数据。")
                .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    static func search(result: VectorQueryResult?, resizedWidths: Binding<[Int: CGFloat]>,
                       onSelectionChange: @escaping ([Int]) -> Void,
                       selectedEntity: VectorEntityRow? = nil,
                       onFindSimilar: ((VectorEntityRow) -> Void)? = nil) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Text("检索结果").fontWeight(.semibold)
                if let result {
                    Text("\(result.rows.count) 条 · \(result.latencyMs) ms")
                        .foregroundStyle(PanelPalette.muted)
                }
                Spacer(minLength: 0)
                if let selectedEntity, let onFindSimilar {
                    WorkbenchAction("以此向量搜相似 (Find Similar)", primary: true, compact: true) {
                        onFindSimilar(selectedEntity)
                    }
                } else {
                    Text("点击行可复用其向量搜相似或在右侧查看完整 JSON").foregroundStyle(PanelPalette.muted)
                }
            }.font(.system(size: 11)).padding(.horizontal, 9).frame(height: 31).background(PanelPalette.surface)
            DatabaseRule()
            if let result, !result.columns.isEmpty {
                DatabaseDataGrid(
                    result: result.gridResult,
                    allowsLocalEdits: false,
                    onSelectionChange: onSelectionChange,
                    resizedWidths: resizedWidths
                )
            } else {
                Text(result != nil ? "未检索到匹配向量。" : "填写查询向量后按 ⌘↵ 或点击「执行检索」。")
                    .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let preview = result?.requestPreview {
                VectorRequestPreview(request: preview)
            }
        }.background(PanelPalette.listing)
    }
}

// MARK: - Expandable REST Request Preview Strip

struct VectorRequestPreview: View {
    let request: String
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DatabaseRule()
            Button { expanded.toggle() } label: {
                HStack(spacing: 7) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold)).frame(width: 10)
                    Text("已执行请求").fontWeight(.semibold).fixedSize()
                    if !expanded {
                        Text(verbatim: String(request.replacingOccurrences(of: "\n", with: " ").prefix(220)))
                            .font(.system(size: 11, design: .monospaced)).lineLimit(1)
                            .foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
                    }
                    Spacer(minLength: 2)
                }.font(.system(size: 11)).padding(.horizontal, 9).frame(height: 27).contentShape(Rectangle())
            }.buttonStyle(WorkbenchButton(ink: PanelPalette.ink))
            if expanded {
                ScrollView([.vertical, .horizontal]) {
                    Text(verbatim: request).font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PanelPalette.accent).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 9).padding(.vertical, 5)
                }.frame(height: 92).background(PanelPalette.listing)
            }
        }.background(PanelPalette.surface)
    }
}
