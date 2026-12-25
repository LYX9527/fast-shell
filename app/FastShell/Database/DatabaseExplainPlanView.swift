import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchUI

@MainActor
struct DatabaseExplainPlanSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    let sql: String
    let plan: JDBCExplainQueryResponse

    private enum ViewMode: String, CaseIterable {
        case visual, raw
        var title: LocalizedStringResource { self == .visual ? "可视化算子树" : "原始 EXPLAIN 文本" }
    }
    @State private var mode: ViewMode = .visual
    @State private var statusNote: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted").font(.system(size: 16)).foregroundStyle(PanelPalette.accent)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("可视化 SQL 执行计划分析 (EXPLAIN)").font(.system(size: 15, weight: .semibold))
                        Text(verbatim: plan.dialect)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(PanelPalette.selected, in: Capsule())
                            .foregroundStyle(PanelPalette.accent)
                        if plan.hasFullTableScan {
                            Text("检测到全表扫描热点")
                                .font(.system(size: 10, weight: .bold))
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(PanelPalette.error.opacity(0.16), in: Capsule())
                                .foregroundStyle(PanelPalette.error)
                        } else {
                            Text("索引路径正常")
                                .font(.system(size: 10, weight: .bold))
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(PanelPalette.good.opacity(0.16), in: Capsule())
                                .foregroundStyle(PanelPalette.good)
                        }
                    }
                    Text(verbatim: String(sql.replacingOccurrences(of: "\n", with: " ").prefix(120)))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted)
                        .lineLimit(1)
                }
                Spacer()
                if plan.totalCost > 0 {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text("预估总代价 (Total Cost)").font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                        Text(verbatim: String(format: "%.2f", plan.totalCost))
                            .font(.system(size: 13, weight: .bold, design: .monospaced))
                            .foregroundStyle(PanelPalette.accent)
                    }
                }
            }

            if !plan.warnings.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(plan.warnings, id: \.self) { warn in
                        Label(warn, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(PanelPalette.warning)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(PanelPalette.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }

            WorkbenchSegmentedTabs(
                selection: $mode,
                items: ViewMode.allCases.map { ($0, WorkbenchLocalization.string($0.title, locale: locale)) }
            )

            if mode == .visual {
                if plan.nodes.isEmpty {
                    ScrollView {
                        Text(verbatim: plan.rawText)
                            .font(.system(size: 11.5, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                    }
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(plan.nodes) { node in
                                ExplainPlanNodeCard(node: node, maxCost: max(plan.totalCost, 1), depth: 0)
                            }
                        }
                        .padding(8)
                    }
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
                }
            } else {
                ScrollView {
                    Text(verbatim: plan.rawText)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
            }

            if let statusNote {
                Text(verbatim: statusNote).font(.system(size: 11)).foregroundStyle(PanelPalette.good)
            }

            WorkbenchFormActions {
                WorkbenchAction("固定执行计划到事故时间线", compact: true) {
                    IncidentTimelineStore.shared.pin(
                        source: "SQL EXPLAIN (\(plan.dialect))",
                        title: String(sql.replacingOccurrences(of: "\n", with: " ").prefix(72)),
                        snippet: "SQL:\n\(sql)\n\nEXPLAIN:\n\(plan.rawText)"
                    )
                    statusNote = WorkbenchLocalization.string("已固定本次 EXPLAIN 执行计划到事故时间线。", locale: locale)
                }
                WorkbenchAction("复制原始计划", compact: true) {
                    NSPasteboard.general.clearContents()
                    _ = NSPasteboard.general.setString(plan.rawText, forType: .string)
                    statusNote = WorkbenchLocalization.string("已复制 EXPLAIN 原始文本。", locale: locale)
                }
                WorkbenchAction("关闭", primary: true, shortcut: .cancelAction) { dismiss() }
            }
        }
        .padding(16)
        .frame(width: 820, height: 540)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
    }
}

private struct ExplainPlanNodeCard: View {
    let node: JDBCExplainPlanNode
    let maxCost: Double
    let depth: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    if depth > 0 {
                        Text(verbatim: "↳")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundStyle(PanelPalette.muted)
                    }
                    Text(verbatim: node.operation)
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                    if !node.objectName.isEmpty {
                        Text(verbatim: "ON \(node.objectName)")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(PanelPalette.accent)
                    }
                    if !node.scanType.isEmpty {
                        let color = node.isHotspot ? PanelPalette.error : PanelPalette.good
                        Text(verbatim: node.scanType)
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .foregroundStyle(color)
                            .background(color.opacity(0.15), in: Capsule())
                    }
                    Spacer()
                    if node.rows > 0 {
                        Text(verbatim: "rows ≈ \(node.rows)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(PanelPalette.muted)
                    }
                    if node.cost > 0 {
                        Text(verbatim: String(format: "cost %.2f", node.cost))
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(node.isHotspot ? PanelPalette.error : PanelPalette.accent)
                    }
                }
                if node.cost > 0 && maxCost > 0 {
                    GeometryReader { geo in
                        let ratio = min(1.0, max(0.03, node.cost / maxCost))
                        Capsule().fill(PanelPalette.track)
                            .overlay(alignment: .leading) {
                                Capsule()
                                    .fill(node.isHotspot ? PanelPalette.error : PanelPalette.accent)
                                    .frame(width: geo.size.width * ratio)
                            }
                    }
                    .frame(height: 4)
                }
                if !node.extra.isEmpty {
                    Text(verbatim: node.extra)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted)
                }
                if !node.suggestion.isEmpty {
                    Label(node.suggestion, systemImage: "lightbulb.fill")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(PanelPalette.warning)
                }
            }
            .padding(9)
            .background(node.isHotspot ? PanelPalette.error.opacity(0.09) : PanelPalette.surface, in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(node.isHotspot ? PanelPalette.error.opacity(0.45) : PanelPalette.track)
            }

            if !node.children.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(node.children) { child in
                        ExplainPlanNodeCard(node: child, maxCost: maxCost, depth: depth + 1)
                    }
                }
                .padding(.leading, 18)
            }
        }
    }
}
