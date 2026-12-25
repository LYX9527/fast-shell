import AppKit
import SwiftUI
import WorkbenchUI

@MainActor
struct APIAIDiagnosisSheet: View {
    @APIViewLocalization private var localized
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var aiStore = AIServiceStore.shared

    let session: APISession
    let library: APILibrary

    @State private var reviewedContextText: String = ""
    @State private var diagnosisOutput: String = ""
    @State private var diagnosing = false
    @State private var errorMessage: String?

    var body: some View {
        APISheetFrame(
            title: "AI 跨栈故障根因诊断 (4xx / 5xx)",
            note: "自动汇编已脱敏的 HTTP 请求/错误响应，以及当前分屏关联的数据库、Redis、Kafka 或 K8s 上下文。您可以在发送给 AI 服务前审阅并编辑下方上下文。",
            width: 660
        ) {
            VStack(alignment: .leading, spacing: 6) {
                Text("待发送的跨栈诊断上下文（已自动脱敏凭据）")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PanelPalette.muted)
                APITextInput(text: $reviewedContextText, label: "跨栈诊断上下文")
                    .frame(height: 155)
            }

            switch aiStore.generationReadiness {
            case let .blocked(reason):
                Label(blockerMessage(reason), systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(PanelPalette.warning)
            case let .ready(target):
                HStack(spacing: 6) {
                    Image(systemName: "sparkles").foregroundStyle(PanelPalette.accent)
                    Text(verbatim: "\(target.profile.name) · \(target.profile.model)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted)
                    Spacer()
                }
            }

            if let errorMessage {
                Text(errorMessage).font(.system(size: 11.5)).foregroundStyle(PanelPalette.error)
            }

            if !diagnosisOutput.isEmpty || diagnosing {
                Divider()
                HStack {
                    Text("AI 根因分析与修复建议").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    if diagnosing { ProgressView().controlSize(.small) }
                    if !diagnosisOutput.isEmpty {
                        WorkbenchAction("复制结论", compact: true) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(diagnosisOutput, forType: .string)
                        }
                    }
                }
                ScrollView {
                    Text(verbatim: diagnosisOutput.isEmpty ? localized("正在结合请求响应与跨栈工作台上下文进行诊断…") : diagnosisOutput)
                        .font(.system(size: 12))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(height: 200)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
            }
        } actions: {
            WorkbenchAction("关闭", shortcut: .cancelAction) { dismiss() }
            WorkbenchAction(
                diagnosing ? "诊断中…" : "开始 AI 跨栈诊断",
                systemImage: "sparkles",
                primary: true
            ) {
                Task { await runDiagnosis() }
            }
            .disabled(diagnosing || aiStore.generationTarget() == nil || reviewedContextText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .onAppear {
            reviewedContextText = buildRedactedCrossStackContext()
        }
    }

    private func blockerMessage(_ blocker: AIGenerationBlocker) -> String {
        switch blocker {
        case .unreadable:
            return localized("AI 服务配置无法读取，请在设置中检查 AI 服务。")
        case .disabled:
            return localized("AI 辅助功能当前未开启，请先在设置 → AI 服务中启用并配置默认模型。")
        case .missingDefault:
            return localized("尚未选择默认 AI 服务模型，请在设置 → AI 服务中指定默认配置。")
        case .invalidEndpoint:
            return localized("默认 AI 服务的 Endpoint 地址无效。")
        case let .missingKey(name):
            return localized("AI 服务「\(name)」缺少 API Key，请在设置中填入。")
        case let .missingModel(name):
            return localized("AI 服务「\(name)」尚未填写模型名称。")
        }
    }

    private func buildRedactedCrossStackContext() -> String {
        var lines: [String] = []
        let req = session.request
        let inherited = library.request(req.id)?.1
        let safeCurl = (try? APIInterchange.copyCurl(req, inheritedAuth: inherited, preservingHeaders: false))
            ?? "\(req.method) \(req.url)"

        lines.append("### 1. HTTP Request")
        lines.append(String(safeCurl.prefix(2500)))

        if let resp = session.response {
            lines.append("\n### 2. HTTP Error Response")
            lines.append("Status: HTTP \(resp.statusCode) (\(Int(resp.elapsed * 1000)) ms, Tunnel: \(resp.routedViaSSHTunnel ? "SSH/K8s" : "Direct"))")
            let respHeaders = resp.headers
                .filter { !APILibrary.sensitive($0.name) }
                .prefix(15)
                .map { "\($0.name): \($0.value)" }
                .joined(separator: "\n")
            if !respHeaders.isEmpty {
                lines.append("Headers:\n\(respHeaders)")
            }
            let rawBody = String(decoding: resp.previewData.prefix(4096), as: UTF8.self)
            lines.append("Body:\n\(redactSecrets(rawBody))")
        }

        if !session.verdicts.isEmpty {
            let failedChecks = session.verdicts.filter { !$0.passed }.map { localized($0.label) }
            if !failedChecks.isEmpty {
                lines.append("\n### 3. Failed Assertions")
                lines.append(failedChecks.joined(separator: "\n"))
            }
        }

        // Assemble live split-pane / cross-stack context (SQL DBs, Redis, Kafka, K8s)
        var stackLines: [String] = []
        for dbSession in APICrossStackContextRegistry.activeDatabaseSessions().prefix(3) {
            if let prof = dbSession.profile {
                stackLines.append("- Active SQL DB: \(prof.name) (\(prof.engine.title), catalog: \(dbSession.activeDatabase ?? "default"))")
            }
        }
        if let tabs = APICrossStackContextRegistry.serviceTabsProvider?() {
            for tab in tabs where tab.connected {
                stackLines.append("- Active Service: \(tab.profile.kind.title) · \(tab.profile.name) (\(tab.profile.address))")
            }
        }
        if !stackLines.isEmpty {
            lines.append("\n### 4. Connected Split-Pane / Cross-Stack Context")
            lines.append(stackLines.joined(separator: "\n"))
        }

        return String(lines.joined(separator: "\n").prefix(14_000))
    }

    private func redactSecrets(_ text: String) -> String {
        let pattern = #"(?i)("?(?:token|access_token|refresh_token|password|secret|api_key|apikey|authorization)"?\s*:\s*")([^"]+)(")"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1[REDACTED]$3")
    }

    private func runDiagnosis() async {
        guard let target = aiStore.generationTarget() else { return }
        diagnosing = true
        errorMessage = nil
        defer { diagnosing = false }

        let systemInstructions = """
        你是资深全栈与云原生架构排障专家。请结合给定的 HTTP 4xx/5xx 请求、响应正文、断言失败项以及工作台已连接的数据库/缓存/中间件上下文：
        1. 精准定位导致本次 4xx/5xx 失败的最可能根因（网关鉴权、路由/隧道、Schema 参数校验、下游 SQL/Redis 依赖或服务端异常）；
        2. 给出立即可执行的验证步骤（例如需要在旁侧 SQL/Redis/K8s 标签页执行的只读排查语句或请求修正方案）；
        3. 回答保持精炼、结构清晰，使用与用户界面一致的中文。
        """

        do {
            let trimmedInput = String(reviewedContextText.prefix(15_000))
            diagnosisOutput = try await aiStore.generate(
                target,
                instructions: systemInstructions,
                reviewedText: trimmedInput,
                structuredJSON: false,
                outputBudget: .commandReview
            )
        } catch {
            errorMessage = localized("AI 诊断请求未完成，请检查模型配置、API Key 或网络连接。")
        }
    }
}
