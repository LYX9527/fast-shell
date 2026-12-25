import Foundation
import SwiftUI

// MARK: - Collapsible MQTT Topic Hierarchy Tree

struct MQTTTopicTreeRow: Identifiable, Equatable {
    let id: String
    let fullPath: String
    let segment: String
    let depth: Int
    let hasChildren: Bool
    let expanded: Bool
    let messageCount: Int
    let latestPreview: String?
}

enum MQTTTopicTreeBuilder {
    private final class Node {
        let segment: String
        let fullPath: String
        var childrenOrder: [String] = []
        var children: [String: Node] = [:]
        var totalMessages = 0
        var latestPreview: String?

        init(segment: String, fullPath: String) {
            self.segment = segment
            self.fullPath = fullPath
        }
    }

    static func buildRows(from history: [MQTTHistoryItem], collapsed: Set<String>) -> [MQTTTopicTreeRow] {
        let root = Node(segment: "", fullPath: "")
        // Iterate from newest to oldest so the first hit per leaf captures latestPreview
        for item in history {
            let parts = item.topic.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard !parts.isEmpty else { continue }
            var cur = root
            var running = ""
            for (idx, part) in parts.enumerated() {
                let displaySeg = part.isEmpty ? "(empty)" : part
                running = idx == 0 ? part : "\(running)/\(part)"
                let child: Node
                if let existing = cur.children[displaySeg] {
                    child = existing
                } else {
                    let created = Node(segment: displaySeg, fullPath: running)
                    cur.children[displaySeg] = created
                    cur.childrenOrder.append(displaySeg)
                    child = created
                }
                child.totalMessages += 1
                if idx == parts.count - 1 && child.latestPreview == nil {
                    let preview = item.preview.replacingOccurrences(of: "\n", with: " ")
                    child.latestPreview = String(preview.prefix(48))
                }
                cur = child
            }
        }

        var rows: [MQTTTopicTreeRow] = []
        func flatten(_ node: Node, depth: Int) {
            for seg in node.childrenOrder {
                guard let child = node.children[seg] else { continue }
                let hasKids = !child.childrenOrder.isEmpty
                let isExpanded = !collapsed.contains(child.fullPath)
                rows.append(MQTTTopicTreeRow(
                    id: child.fullPath,
                    fullPath: child.fullPath,
                    segment: child.segment,
                    depth: depth,
                    hasChildren: hasKids,
                    expanded: isExpanded,
                    messageCount: child.totalMessages,
                    latestPreview: child.latestPreview
                ))
                if hasKids && isExpanded {
                    flatten(child, depth: depth + 1)
                }
            }
        }
        flatten(root, depth: 0)
        return rows
    }
}

struct MQTTTopicHierarchyTreeView: View {
    let history: [MQTTHistoryItem]
    @Binding var selectedTopicFilter: String
    @State private var collapsed: Set<String> = []

    var body: some View {
        let rows = MQTTTopicTreeBuilder.buildRows(from: history, collapsed: collapsed)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("主题层级树 (Topic Hierarchy)", systemImage: "list.bullet.indent")
                    .font(.system(size: 11.5, weight: .semibold))
                Spacer()
                if !selectedTopicFilter.isEmpty {
                    WorkbenchAction("清除筛选 (\(selectedTopicFilter))", compact: true) {
                        selectedTopicFilter = ""
                    }
                }
            }
            if rows.isEmpty {
                Text("收到或发出消息后自动生成可折叠主题树。")
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.muted)
                    .padding(.vertical, 6)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(rows) { row in
                            let isSelected = selectedTopicFilter == row.fullPath
                            HStack(spacing: 5) {
                                if row.hasChildren {
                                    Button {
                                        if collapsed.contains(row.fullPath) { collapsed.remove(row.fullPath) }
                                        else { collapsed.insert(row.fullPath) }
                                    } label: {
                                        Image(systemName: row.expanded ? "chevron.down" : "chevron.right")
                                            .font(.system(size: 8.5, weight: .bold))
                                            .foregroundStyle(PanelPalette.muted)
                                            .frame(width: 14, height: 20)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                } else {
                                    Spacer().frame(width: 14)
                                }

                                Button {
                                    selectedTopicFilter = isSelected ? "" : row.fullPath
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: row.hasChildren ? "folder" : "dot.radiowaves.right")
                                            .font(.system(size: 10))
                                            .foregroundStyle(isSelected ? PanelPalette.accent : PanelPalette.muted)
                                        Text(verbatim: row.segment)
                                            .font(.system(size: 11, weight: isSelected ? .semibold : .regular, design: .monospaced))
                                            .lineLimit(1)
                                        if let latest = row.latestPreview {
                                            Text(verbatim: latest)
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(PanelPalette.muted)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                        }
                                        Spacer(minLength: 4)
                                        Text("\(row.messageCount)")
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(PanelPalette.accent)
                                            .padding(.horizontal, 5).padding(.vertical, 1)
                                            .background(PanelPalette.surface, in: Capsule())
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.leading, CGFloat(4 + row.depth * 14))
                            .padding(.trailing, 6)
                            .background(
                                isSelected ? PanelPalette.selected : .clear,
                                in: RoundedRectangle(cornerRadius: 4)
                            )
                        }
                    }
                    .padding(4)
                }
                .frame(height: min(175, max(78, CGFloat(rows.count) * 24 + 10)))
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            }
        }
    }
}

// MARK: - Live Numeric JSON Telemetry Sparkline Chart

struct MQTTTelemetryPoint: Identifiable, Equatable {
    let id: UUID
    let timestamp: Date
    let value: Double
}

enum MQTTTelemetryExtractor {
    static func extractSeries(from history: [MQTTHistoryItem], topicFilter: String) -> [String: [MQTTTelemetryPoint]] {
        let matching = history
            .filter { topicFilter.isEmpty || $0.topic.hasPrefix(topicFilter) }
            .prefix(80)
            .reversed() // chronological oldest -> newest

        var series: [String: [MQTTTelemetryPoint]] = [:]
        for item in matching {
            guard let text = item.utf8Text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                continue
            }
            if let scalar = Double(text), scalar.isFinite {
                series["value", default: []].append(MQTTTelemetryPoint(id: item.id, timestamp: item.time, value: scalar))
                continue
            }
            guard text.hasPrefix("{"),
                  let obj = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
                continue
            }
            collectNumericFields(from: obj, prefix: "", timestamp: item.time, id: item.id, into: &series)
        }
        return series.filter { $0.value.count >= 2 }
    }

    private static func collectNumericFields(
        from dict: [String: Any],
        prefix: String,
        timestamp: Date,
        id: UUID,
        into series: inout [String: [MQTTTelemetryPoint]],
        depth: Int = 0
    ) {
        guard depth <= 2 else { return }
        for key in dict.keys.sorted() {
            let val = dict[key]
            let path = prefix.isEmpty ? key : "\(prefix).\(key)"
            if let num = val as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
                let d = num.doubleValue
                if d.isFinite {
                    series[path, default: []].append(MQTTTelemetryPoint(id: id, timestamp: timestamp, value: d))
                }
            } else if let sub = val as? [String: Any] {
                collectNumericFields(from: sub, prefix: path, timestamp: timestamp, id: id, into: &series, depth: depth + 1)
            }
        }
    }
}

struct MQTTTelemetrySparklineView: View {
    let history: [MQTTHistoryItem]
    let topicFilter: String
    @State private var selectedMetric: String = ""

    var body: some View {
        let allSeries = MQTTTelemetryExtractor.extractSeries(from: history, topicFilter: topicFilter)
        let keys = allSeries.keys.sorted()
        let activeKey = keys.contains(selectedMetric) ? selectedMetric : (keys.first ?? "")
        let points = allSeries[activeKey] ?? []

        if !points.isEmpty {
            let values = points.map(\.value)
            let minV = values.min() ?? 0
            let maxV = values.max() ?? 0
            let latestV = values.last ?? 0

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Label("实时遥测波形 (Telemetry Sparkline)", systemImage: "waveform.path.ecg")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(PanelPalette.accent)
                    if keys.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                ForEach(keys, id: \.self) { k in
                                    Button {
                                        selectedMetric = k
                                    } label: {
                                        Text(verbatim: k)
                                            .font(.system(size: 10, weight: k == activeKey ? .semibold : .regular, design: .monospaced))
                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(k == activeKey ? PanelPalette.selected : PanelPalette.surface, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    } else {
                        Text(verbatim: activeKey)
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(PanelPalette.good)
                    }
                    Spacer()
                    Text(verbatim: String(format: "最新 %.3g  ·  最小 %.3g  ·  最大 %.3g  (%d 样本)", latestV, minV, maxV, points.count))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted)
                }

                Canvas { context, size in
                    guard points.count >= 2, size.width > 8, size.height > 8 else { return }
                    let span = max(maxV - minV, 1e-9)
                    let stepX = size.width / CGFloat(points.count - 1)

                    var linePath = Path()
                    for (idx, pt) in points.enumerated() {
                        let x = CGFloat(idx) * stepX
                        let normY = (pt.value - minV) / span
                        let y = size.height - 4 - CGFloat(normY) * (size.height - 8)
                        if idx == 0 { linePath.move(to: CGPoint(x: x, y: y)) }
                        else { linePath.addLine(to: CGPoint(x: x, y: y)) }
                    }

                    var fillPath = linePath
                    fillPath.addLine(to: CGPoint(x: size.width, y: size.height))
                    fillPath.addLine(to: CGPoint(x: 0, y: size.height))
                    fillPath.closeSubpath()

                    context.fill(
                        fillPath,
                        with: .linearGradient(
                            Gradient(colors: [PanelPalette.accent.opacity(0.24), PanelPalette.accent.opacity(0.02)]),
                            startPoint: .zero,
                            endPoint: CGPoint(x: 0, y: size.height)
                        )
                    )
                    context.stroke(linePath, with: .color(PanelPalette.accent), lineWidth: 1.75)
                }
                .frame(height: 64)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track) }
            }
        }
    }
}
