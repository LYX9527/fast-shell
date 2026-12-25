import Foundation
import SwiftUI
import WorkbenchUI

enum CrossStackCopilotContextBuilder {
    struct Snapshot: Sendable {
        var apiSummary: String?
        var terminalErrorSummary: String?
        var databaseDDLSummary: String?

        var isEmpty: Bool {
            apiSummary == nil && terminalErrorSummary == nil && databaseDDLSummary == nil
        }

        var badgeParts: [String] {
            var out: [String] = []
            if apiSummary != nil { out.append("API 失败请求") }
            if terminalErrorSummary != nil { out.append("终端最近报错") }
            if databaseDDLSummary != nil { out.append("数据库表 DDL") }
            return out
        }

        func formattedPromptBlock() -> String {
            var sections: [String] = ["[跨分屏联合排障上下文（敏感凭据已本机自动脱敏）]"]
            if let apiSummary {
                sections.append("--- 最近失败 API 请求/响应 ---\n\(apiSummary)")
            }
            if let terminalErrorSummary {
                sections.append("--- 分屏终端最近输出/报错 ---\n\(terminalErrorSummary)")
            }
            if let databaseDDLSummary {
                sections.append("--- 当前活跃数据库表 DDL ---\n\(databaseDDLSummary)")
            }
            return sections.joined(separator: "\n\n")
        }
    }

    static func redactSensitiveText(_ raw: String, maxChars: Int = 2400) -> String {
        var text = String(raw.prefix(maxChars * 2))
        let replacements: [(String, String)] = [
            (#"(?i)(authorization|x-api-key|api-key|cookie|set-cookie|x-auth-token)\s*[:=]\s*([^\r\n"']+)"#, "$1: [REDACTED]"),
            (#"(?i)(password|passwd|secret|access_token|refresh_token|client_secret|bearer)\s*[:=]\s*["']?([^\s"',}&\r\n]+)["']?"#, "$1=[REDACTED]"),
            (#"eyJ[A-Za-z0-9_-]{12,}\.[A-Za-z0-9_-]{12,}\.[A-Za-z0-9_-]{12,}"#, "[REDACTED_JWT]"),
            (#"\b(?:sk|pk|rk|ghp|gho|xoxb|pcsk)-[A-Za-z0-9_-]{16,}\b"#, "[REDACTED_KEY]")
        ]
        for (pattern, template) in replacements {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(text.startIndex..., in: text)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
            }
        }
        if text.count > maxChars {
            text = String(text.prefix(maxChars)) + "\n…(truncated)"
        }
        return text
    }

    @MainActor
    static func collect(from workspace: WorkspaceModel, preferredSurface: TerminalSurface?) async -> Snapshot {
        var snapshot = Snapshot()

        // 1. Latest failed API exchange (status >= 400 or transport failure)
        if let failed = APISession.latestFailedExchange {
            let safeURL = redactSensitiveText(failed.displayRoute, maxChars: 300)
            let safeReq = redactSensitiveText(failed.redactedRequestSummary, maxChars: 600)
            let safePreview = redactSensitiveText(failed.redactedResponsePreview, maxChars: 1200)
            snapshot.apiSummary = """
            \(failed.method) \(safeURL)
            Status: HTTP \(failed.statusCode) (\(failed.elapsedMs) ms)
            Request Summary: \(safeReq)
            Response Excerpt:
            \(safePreview.isEmpty ? "(empty body)" : safePreview)
            """
        }

        // 2. Visible terminal error excerpt
        let windowID = workspace.activeKeyWindowID() ?? workspace.windows.keys.first
        if let surface = preferredSurface {
            if let viewport = surface.captureAssistantExcerptText() {
                snapshot.terminalErrorSummary = extractErrorLines(from: viewport)
            }
        } else if let windowID {
            let tabs = workspace.tabs(in: windowID)
            if let activeShell = tabs.first(where: { $0.shellOpened }),
               let viewport = activeShell.surface.captureAssistantExcerptText() {
                snapshot.terminalErrorSummary = extractErrorLines(from: viewport)
            }
        }

        // 3. Active or split-pane connected Database table DDL
        if let windowID {
            let connections = workspace.connectionSessions(in: windowID)
            for (_, dbSession) in connections.databases where dbSession.connected {
                if let ddl = await dbSession.activeTableDDLForCopilot(), !ddl.isEmpty {
                    snapshot.databaseDDLSummary = redactSensitiveText(ddl, maxChars: 2400)
                    break
                }
            }
        }

        return snapshot
    }

    private static func extractErrorLines(from rawViewport: String) -> String? {
        let lines = rawViewport
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        let errorKeywords = ["error", "exception", "panic", "fatal", "failed", "traceback", "denied", "refused", "timeout", "500", "502", "503", "504", "报错", "失败"]
        let matched = lines.suffix(80).filter { line in
            let lower = line.lowercased()
            return errorKeywords.contains { lower.contains($0) }
        }
        let chosen = matched.isEmpty ? Array(lines.suffix(20)) : Array(matched.suffix(25))
        return redactSensitiveText(chosen.joined(separator: "\n"), maxChars: 1600)
    }
}

extension TerminalSurface {
    func captureAssistantExcerptText() -> String? {
        assistantExcerpt(preferSelection: false)
    }
}

struct CrossStackCopilotContextBar: View {
    @Environment(\.locale) private var locale
    let surface: TerminalSurface
    let assistant: TerminalAssistantSession

    @State private var busy = false
    @State private var attachedBadges: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button {
                    attachCrossStackContext()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "rectangle.3.group.bubble.left")
                            .font(.system(size: 10.5))
                        Text("附带跨分屏排障上下文")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                }
                .buttonStyle(WorkbenchButton(
                    ink: PanelPalette.accent,
                    fill: PanelPalette.selected
                ))
                .disabled(busy || assistant.isBusy)
                .help("一键提取并脱敏：最近失败 API 响应 + 终端报错输出 + 当前分屏数据库表 DDL")

                if busy {
                    ProgressView().controlSize(.mini)
                } else if !attachedBadges.isEmpty {
                    Text(verbatim: attachedBadges.joined(separator: " + "))
                        .font(.system(size: 10))
                        .foregroundStyle(PanelPalette.good)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func attachCrossStackContext() {
        guard let workspace = APICrossStackContextRegistry.workspace ?? CloudSyncCoordinator.shared.workspace else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            let snap = await CrossStackCopilotContextBuilder.collect(from: workspace, preferredSurface: surface)
            if snap.isEmpty {
                attachedBadges = [WorkbenchLocalization.string("当前无失败 API 或打开的表 DDL", locale: locale)]
                return
            }
            attachedBadges = snap.badgeParts
            let block = snap.formattedPromptBlock()
            let existing = assistant.question.trimmingCharacters(in: .whitespacesAndNewlines)
            if existing.isEmpty {
                assistant.question = "\(WorkbenchLocalization.string("请结合以下跨栈上下文联合诊断故障根因并给出修复方案：", locale: locale))\n\n\(block)"
            } else {
                assistant.question = "\(existing)\n\n\(block)"
            }
        }
    }
}
