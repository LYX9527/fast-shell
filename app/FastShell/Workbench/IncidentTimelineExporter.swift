import AppKit
import Combine
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import WorkbenchUI

struct IncidentEvidenceItem: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var timestamp = Date()
    var source: String
    var title: String
    var snippet: String
    var note: String = ""
}

struct IncidentRedactionOptions: Equatable, Sendable {
    var maskTokensAndKeys = true
    var maskPasswordsAndURIs = true
    var maskIPv4Addresses = false
    var maskEmails = false
}

enum IncidentZeroTrustRedactor {
    private static func buildRules() -> [(flag: KeyPath<IncidentRedactionOptions, Bool>, regex: NSRegularExpression, replacement: String)] {
        var list: [(KeyPath<IncidentRedactionOptions, Bool>, NSRegularExpression, String)] = []
        func add(_ flag: KeyPath<IncidentRedactionOptions, Bool>, _ pattern: String, _ rep: String, options: NSRegularExpression.Options = []) {
            if let rx = try? NSRegularExpression(pattern: pattern, options: options) {
                list.append((flag, rx, rep))
            }
        }
        // JWT & Bearer tokens
        add(\.maskTokensAndKeys, #"(?i)(Bearer\s+)[A-Za-z0-9\-._~+/]+=*"#, "$1[REDACTED_TOKEN]")
        add(\.maskTokensAndKeys, #"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b"#, "[REDACTED_JWT]")
        // Cloud & API keys (OpenAI, AWS, GitHub, Slack, generic sk-/pk-)
        add(\.maskTokensAndKeys, #"\b(?:sk|pk|rk)-[A-Za-z0-9_-]{16,}\b"#, "[REDACTED_API_KEY]")
        add(\.maskTokensAndKeys, #"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#, "[REDACTED_AWS_KEY]")
        add(\.maskTokensAndKeys, #"\bgh[pousr]_[A-Za-z0-9]{24,}\b"#, "[REDACTED_GH_TOKEN]")
        // Password / secret / token key-value pairs & URI credentials
        add(\.maskPasswordsAndURIs, #"(?i)\b(password|passwd|pwd|secret|api[_-]?key|access[_-]?token|auth[_-]?token|client[_-]?secret)\s*([:=])\s*([^\s"',;}\]]+)"#, "$1$2[REDACTED_SECRET]")
        add(\.maskPasswordsAndURIs, #"([a-zA-Z][a-zA-Z0-9+.-]*://[^/\s:@]+:)([^@\s/]+)(@)"#, "$1[REDACTED_PASSWORD]$3")
        // Optional IPv4 masking
        add(\.maskIPv4Addresses, #"\b(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}\b"#, "[REDACTED_IP]")
        // Optional Email masking
        add(\.maskEmails, #"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#, "[REDACTED_EMAIL]")
        return list
    }

    static func redact(_ input: String, options: IncidentRedactionOptions) -> (text: String, replacements: Int) {
        let rules = buildRules()
        var current = input
        var total = 0
        for rule in rules where options[keyPath: rule.flag] {
            let range = NSRange(current.startIndex..., in: current)
            let matches = rule.regex.numberOfMatches(in: current, range: range)
            if matches > 0 {
                total += matches
                current = rule.regex.stringByReplacingMatches(in: current, range: range, withTemplate: rule.replacement)
            }
        }
        return (current, total)
    }
}

@MainActor
final class IncidentTimelineStore: ObservableObject {
    static let shared = IncidentTimelineStore()
    private static let storageKey = "workbench.incident.timeline.v1"

    @Published var incidentTitle: String = WorkbenchLocalization.string("线上故障排查与复盘报告")
    @Published var incidentSummary: String = ""
    @Published private(set) var items: [IncidentEvidenceItem] = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([IncidentEvidenceItem].self, from: data) {
            items = decoded
        }
    }

    func pin(source: String, title: String, snippet: String, note: String = "") {
        let cleanSnippet = String(snippet.trimmingCharacters(in: .whitespacesAndNewlines).prefix(16_384))
        guard !cleanSnippet.isEmpty else { return }
        let entry = IncidentEvidenceItem(
            source: source,
            title: title,
            snippet: cleanSnippet,
            note: note
        )
        items.append(entry)
        persist()
    }

    func updateNote(_ note: String, for id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].note = note
        persist()
    }

    func move(from index: Int, offset: Int) {
        let target = index + offset
        guard items.indices.contains(index), items.indices.contains(target) else { return }
        items.swapAt(index, target)
        persist()
    }

    func remove(id: UUID) {
        items.removeAll { $0.id == id }
        persist()
    }

    func clearAll() {
        items.removeAll()
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    func renderMarkdown(options: IncidentRedactionOptions) -> (markdown: String, redactions: Int) {
        var count = 0
        var out: [String] = []
        let titleRedacted = IncidentZeroTrustRedactor.redact(incidentTitle, options: options)
        count += titleRedacted.replacements
        out.append("# \(titleRedacted.text)")
        out.append("")
        out.append("- **Generated At**: \(Date().ISO8601Format())")
        out.append("- **Evidence Entries**: \(items.count)")
        out.append("")
        if !incidentSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let sum = IncidentZeroTrustRedactor.redact(incidentSummary, options: options)
            count += sum.replacements
            out.append("## Executive Summary")
            out.append(sum.text)
            out.append("")
        }
        out.append("## Incident Timeline")
        out.append("")
        for (idx, item) in items.enumerated() {
            let t = IncidentZeroTrustRedactor.redact(item.title, options: options)
            let s = IncidentZeroTrustRedactor.redact(item.snippet, options: options)
            let n = IncidentZeroTrustRedactor.redact(item.note, options: options)
            count += t.replacements + s.replacements + n.replacements
            let stamp = item.timestamp.formatted(.dateTime.year().month().day().hour().minute().second())
            out.append("### \(idx + 1). [\(stamp)] [\(item.source)] \(t.text)")
            if !n.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append("> \(n.text)")
                out.append("")
            }
            out.append("```text")
            out.append(s.text)
            out.append("```")
            out.append("")
        }
        return (out.joined(separator: "\n"), count)
    }

    func renderStandaloneHTML(options: IncidentRedactionOptions) -> String {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
        }
        let titleText = esc(IncidentZeroTrustRedactor.redact(incidentTitle, options: options).text)
        let summaryText = esc(IncidentZeroTrustRedactor.redact(incidentSummary, options: options).text)
        var cards = ""
        for (idx, item) in items.enumerated() {
            let stamp = esc(item.timestamp.formatted(.dateTime.year().month().day().hour().minute().second()))
            let src = esc(item.source)
            let head = esc(IncidentZeroTrustRedactor.redact(item.title, options: options).text)
            let note = esc(IncidentZeroTrustRedactor.redact(item.note, options: options).text)
            let code = esc(IncidentZeroTrustRedactor.redact(item.snippet, options: options).text)
            let noteBlock = note.isEmpty ? "" : "<p class=\"note\">\(note)</p>"
            cards += """
            <section class="card">
              <div class="meta"><span class="badge">#\(idx + 1) · \(src)</span><span class="time">\(stamp)</span></div>
              <h3>\(head)</h3>
              \(noteBlock)
              <pre><code>\(code)</code></pre>
            </section>
            """
        }
        let summaryBlock = summaryText.isEmpty ? "" : "<section class=\"summary\"><h2>Summary</h2><p>\(summaryText)</p></section>"
        return """
        <!doctype html>
        <html lang="zh-Hans"><head><meta charset="utf-8"><title>\(titleText)</title>
        <style>
        body{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;background:#16151a;color:#ece9ee;max-width:960px;margin:32px auto;padding:0 20px;line-height:1.55}
        h1{font-size:22px;margin-bottom:6px} .sub{color:#9e97a8;font-size:12px;margin-bottom:22px}
        .summary,.card{background:#211f26;border:1px solid #383342;border-radius:8px;padding:14px 16px;margin-bottom:14px}
        .meta{display:flex;justify-content:space-between;font-size:12px;margin-bottom:6px}
        .badge{background:#473861;color:#e3d4ff;padding:2px 8px;border-radius:99px;font-weight:600}
        .time{color:#9e97a8;font-family:ui-monospace,monospace}
        h3{font-size:14px;margin:4px 0 8px 0} .note{color:#d8b78e;font-size:13px;margin:4px 0 8px 0}
        pre{background:#141318;border:1px solid #2e2a36;border-radius:6px;padding:10px;overflow-x:auto;font-size:12px;margin:0}
        </style></head><body>
        <h1>\(titleText)</h1>
        <div class="sub">FastShell Zero-Trust Redacted Postmortem · \(esc(Date().ISO8601Format())) · \(items.count) items</div>
        \(summaryBlock)
        \(cards)
        </body></html>
        """
    }
}

@MainActor
struct IncidentTimelineExporterSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @ObservedObject private var store = IncidentTimelineStore.shared
    @State private var options = IncidentRedactionOptions()
    @State private var showingPreview = false
    @State private var confirmClear = false
    @State private var statusBanner: String?

    private enum Mode: String, CaseIterable {
        case timeline, preview
        var title: LocalizedStringResource { self == .timeline ? "证据时间线" : "零信任脱敏预览" }
    }
    @State private var mode: Mode = .timeline

    var body: some View {
        let rendered = store.renderMarkdown(options: options)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "timeline.selection").foregroundStyle(PanelPalette.copper)
                VStack(alignment: .leading, spacing: 2) {
                    Text("事故时间线书签与零信任脱敏导出").font(.system(size: 15, weight: .semibold))
                    Text("汇集终端、SFTP 实时日志、SQL 查询与网络诊断证据，自动脱敏密钥/口令后导出 Markdown 或独立 HTML 复盘报告。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
                Spacer()
                if !store.items.isEmpty {
                    WorkbenchAction("清空时间线…", compact: true) { confirmClear = true }
                }
            }

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 7) {
                GridRow {
                    Text("报告标题").font(.system(size: 11.5, weight: .medium))
                    WorkbenchField(
                        label: WorkbenchLocalization.string("报告标题", locale: locale),
                        text: $store.incidentTitle,
                        placeholder: WorkbenchLocalization.string("例如：2026-12-25 支付网关超时排障复盘", locale: locale)
                    )
                }
                GridRow {
                    Text("故障摘要").font(.system(size: 11.5, weight: .medium))
                    WorkbenchField(
                        label: WorkbenchLocalization.string("故障摘要", locale: locale),
                        text: $store.incidentSummary,
                        placeholder: WorkbenchLocalization.string("根因概述、影响面与恢复措施（选填）", locale: locale)
                    )
                }
            }

            HStack(spacing: 12) {
                Text("零信任自动脱敏：").font(.system(size: 11, weight: .semibold)).foregroundStyle(PanelPalette.muted)
                WorkbenchCheckbox("Token / JWT / API Key", isOn: $options.maskTokensAndKeys, compact: true)
                WorkbenchCheckbox("密码与连接串凭据", isOn: $options.maskPasswordsAndURIs, compact: true)
                WorkbenchCheckbox("IPv4 地址", isOn: $options.maskIPv4Addresses, compact: true)
                WorkbenchCheckbox("邮箱地址", isOn: $options.maskEmails, compact: true)
                Spacer()
                Text("已自动拦截 \(rendered.redactions) 处敏感信息")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(rendered.redactions > 0 ? PanelPalette.good : PanelPalette.muted)
            }

            WorkbenchSegmentedTabs(
                selection: $mode,
                items: Mode.allCases.map { ($0, WorkbenchLocalization.string($0.title, locale: locale)) }
            )

            if mode == .timeline {
                timelineList
            } else {
                ScrollView {
                    Text(verbatim: rendered.markdown)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(minHeight: 280, maxHeight: 360)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
            }

            if let statusBanner {
                Text(verbatim: statusBanner)
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.good)
            }

            WorkbenchFormActions {
                WorkbenchAction("复制脱敏 Markdown") {
                    NSPasteboard.general.clearContents()
                    _ = NSPasteboard.general.setString(rendered.markdown, forType: .string)
                    statusBanner = WorkbenchLocalization.string("已复制脱敏 Markdown 报告到剪贴板。", locale: locale)
                }.disabled(store.items.isEmpty)
                WorkbenchAction("导出 Markdown (.md)…") {
                    exportFile(contents: rendered.markdown, defaultExt: "md")
                }.disabled(store.items.isEmpty)
                WorkbenchAction("导出独立 HTML (.html)…", primary: true) {
                    exportFile(contents: store.renderStandaloneHTML(options: options), defaultExt: "html")
                }.disabled(store.items.isEmpty)
                WorkbenchAction("关闭", shortcut: .cancelAction) { dismiss() }
            }
        }
        .padding(16)
        .frame(width: 760)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .workbenchConfirm(
            title: WorkbenchLocalization.string("清空全部事故时间线证据？", locale: locale),
            isPresented: $confirmClear,
            message: WorkbenchLocalization.string("此操作将移除当前固定的 \(store.items.count) 条证据片段。", locale: locale),
            confirmTitle: WorkbenchLocalization.string("清空", locale: locale),
            cancelTitle: WorkbenchLocalization.string("取消", locale: locale),
            destructive: true
        ) {
            store.clearAll()
        }
    }

    @ViewBuilder private var timelineList: some View {
        if store.items.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "pin.slash").font(.system(size: 24)).foregroundStyle(PanelPalette.muted)
                Text("当前暂无固定的排障证据").font(.system(size: 13, weight: .semibold))
                Text("可在终端选中文本右键「固定到事故时间线」、SFTP 实时流式日志、运维中心或 SQL 结果中一键固定关键证据。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }
            .frame(maxWidth: .infinity, minHeight: 280)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(store.items.enumerated()), id: \.element.id) { idx, item in
                        let redactedSnippet = IncidentZeroTrustRedactor.redact(item.snippet, options: options).text
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Text(verbatim: "#\(idx + 1) · \(item.source)")
                                    .font(.system(size: 10, weight: .bold))
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(PanelPalette.selected, in: Capsule())
                                    .foregroundStyle(PanelPalette.accent)
                                Text(verbatim: item.title)
                                    .font(.system(size: 12, weight: .semibold))
                                    .lineLimit(1)
                                Spacer()
                                Text(verbatim: item.timestamp.formatted(.dateTime.hour().minute().second()))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(PanelPalette.muted)
                                PanelIconButton("chevron.up", "上移") { store.move(from: idx, offset: -1) }
                                    .disabled(idx == 0)
                                PanelIconButton("chevron.down", "下移") { store.move(from: idx, offset: 1) }
                                    .disabled(idx + 1 == store.items.count)
                                PanelIconButton("trash", "移除此证据") { store.remove(id: item.id) }
                            }
                            WorkbenchField(
                                label: WorkbenchLocalization.string("排障批注", locale: locale),
                                text: Binding(
                                    get: { item.note },
                                    set: { store.updateNote($0, for: item.id) }
                                ),
                                placeholder: WorkbenchLocalization.string("添加排障批注说明（选填）…", locale: locale)
                            )
                            Text(verbatim: redactedSnippet)
                                .font(.system(size: 11, design: .monospaced))
                                .lineLimit(6)
                                .textSelection(.enabled)
                                .padding(7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 4))
                        }
                        .padding(9)
                        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
                    }
                }.padding(6)
            }
            .frame(minHeight: 280, maxHeight: 360)
        }
    }

    private func exportFile(contents: String, defaultExt: String) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "fastshell-postmortem-\(Int(Date().timeIntervalSince1970)).\(defaultExt)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(contents.utf8).write(to: url, options: .atomic)
            statusBanner = WorkbenchLocalization.string("已导出脱敏复盘报告：\(url.lastPathComponent)", locale: locale)
        } catch {
            statusBanner = error.localizedDescription
        }
    }
}
