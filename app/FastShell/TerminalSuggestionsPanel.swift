import AppKit
import SwiftUI

/// Status and suggestions only; the SwiftTerm view keeps keyboard focus and owns all ordinary input.
struct NativeTerminalSuggestionOverlay: View {
    let surface: TerminalSurface
    @ObservedObject var suggestions: NativeTerminalSuggestions
    @ObservedObject var aiServices = AIServiceStore.shared
    @ObservedObject private var privateInput = TerminalPrivateInput.shared
    @Environment(\.locale) private var locale
    var platform: TerminalAIPlatform = .unknown
    @State private var unableToFill = false
    @State private var troubleshooting: TroubleshootingPresentation?
    @State private var troubleshootingJob: Task<Void, Never>?

    private struct TroubleshootingPresentation {
        let id = UUID()
        let frame: CGRect
        var phase: TerminalTroubleshootingPanel.Phase
    }

    private var draftPresentation: Binding<NativeTerminalSuggestions.Review?> {
        Binding(get: { suggestions.review }, set: { if $0 == nil { suggestions.dismissReview() } })
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if let annotation = suggestions.annotation {
                TerminalAnnotationLayout(right: reservingHelp(annotation.right), below: annotation.below.map(reservingHelp)) {
                    TerminalErrorAnnotation(surface: surface, suggestions: suggestions, annotation: annotation, aiServices: aiServices)
                        .id(annotation.diagnostic.id)
                }
                .clipped()
            }
            if !privateInput.isLocked, let anchor = suggestions.troubleshootingAnchor {
                TerminalHelpPlacement(frame: anchor.frame) {
                    helpButton(anchor)
                }
            }
            promptHint
            if !privateInput.isLocked, let troubleshooting {
                TerminalTroubleshootingPlacement(frame: troubleshooting.frame) {
                    TerminalTroubleshootingPanel(phase: troubleshooting.phase) {
                        clearTroubleshooting()
                        focusTerminal()
                    }
                }
                .id(troubleshooting.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .onChange(of: suggestions.candidate) { unableToFill = false }
        .onChange(of: aiServices.configurationRevision) {
            guard troubleshooting?.phase.category != nil else { return }
            troubleshootingJob?.cancel()
            troubleshootingJob = nil
            troubleshooting?.phase = .stopped
        }
        .onChange(of: privateInput.isLocked) { _, locked in
            guard locked else { return }
            clearTroubleshooting()
            surface.hoveringTroubleshootingButton(false)
        }
        .onDisappear {
            suggestions.leavePane()
            clearTroubleshooting()
            surface.hoveringTroubleshootingButton(false)
        }
        .sheet(item: draftPresentation, onDismiss: focusTerminal) { review in
            NativeTerminalAIReview(store: aiServices, review: review, platform: platform, canInsert: {
                surface.canInsertShellAI(review)
            }, insert: { surface.insertShellAIDraft($0, review: review) }, copy: surface.copyShellDraft)
        }
    }

    private func reservingHelp(_ region: CGRect) -> CGRect {
        guard !privateInput.isLocked, let help = suggestions.troubleshootingAnchor?.frame,
              region.maxY > help.minY, region.minY < help.maxY else { return region }
        return CGRect(x: region.minX, y: region.minY, width: max(0, help.minX - region.minX - 4), height: region.height)
    }

    private func helpButton(_ anchor: NativeTerminalSuggestions.TroubleshootingAnchor) -> some View {
        Button {
            startTroubleshooting(for: anchor)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: anchor.status == 0 ? "sparkles" : "exclamationmark.circle")
                    .foregroundStyle(anchor.status == 0 ? PanelPalette.accent : PanelPalette.warning)
                    .accessibilityHidden(true)
                Text("帮我解决").lineLimit(1)
            }
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 5)
            .frame(height: max(12, min(18, anchor.frame.height)))
        }
        .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: PanelPalette.selected))
        .help(Text(TerminalTroubleshootingPanel.disclosure))
        .accessibilityHint(Text(TerminalTroubleshootingPanel.disclosure))
        .accessibilityIdentifier("native-shell-context-help")
        .disabled(troubleshootingJob != nil)
        .onHover { surface.hoveringTroubleshootingButton($0) }
    }

    private func startTroubleshooting(for anchor: NativeTerminalSuggestions.TroubleshootingAnchor) {
        guard troubleshootingJob == nil, !privateInput.isLocked else { return }
        let anchorID = anchor.id
        guard let category = surface.troubleshootingCategory(for: anchorID) else {
            troubleshooting = .init(frame: anchor.frame, phase: .stale)
            return
        }
        guard let target = aiServices.generationTarget() else {
            troubleshooting = .init(frame: anchor.frame, phase: .unavailable)
            return
        }
        let request = TerminalTroubleshootingRequest(category: category,
            language: locale.language.languageCode?.identifier == "zh" ? .simplifiedChinese : .english)
        let presentation = TroubleshootingPresentation(frame: anchor.frame, phase: .loading(category))
        troubleshooting = presentation

        // Start only from the chip's action, never from view appearance or an observed state change.
        troubleshootingJob = Task {
            defer { if troubleshooting?.id == presentation.id { troubleshootingJob = nil } }
            guard !Task.isCancelled, !privateInput.isLocked, troubleshooting?.id == presentation.id else { return }
            guard aiServices.permitsGeneration(target) else {
                troubleshooting?.phase = .stopped
                return
            }
            guard surface.troubleshootingCategory(for: anchorID) == request.category else {
                troubleshooting?.phase = .stale
                return
            }
            do {
                let reply = try await aiServices.generate(target, instructions: request.instructions, reviewedText: request.payload)
                try Task.checkCancellation()
                guard troubleshooting?.id == presentation.id, !privateInput.isLocked else { return }
                guard aiServices.permitsGeneration(target) else { troubleshooting?.phase = .stopped; return }
                if let text = TerminalTroubleshootingRequest.boundedAdvice(reply) {
                    troubleshooting?.phase = .answer(category, text)
                } else {
                    troubleshooting?.phase = .failed(category)
                }
            } catch {
                guard !Task.isCancelled, troubleshooting?.id == presentation.id, !privateInput.isLocked else { return }
                troubleshooting?.phase = aiServices.permitsGeneration(target) ? .failed(category) : .stopped
            }
        }
    }

    private func clearTroubleshooting() {
        troubleshootingJob?.cancel()
        troubleshootingJob = nil
        troubleshooting = nil
    }

    // This is status and prefix completion, not a second editable field. Error
    // actions live on their own output line, never in this transient prompt hint.
    private var promptHint: some View {
        VStack(alignment: .leading, spacing: 0) {
            if privateInputIsPaused {
                PanelNote("本地 AI 输入已暂停。按 Esc 取消后返回终端。", color: PanelPalette.warning)
                    .accessibilityIdentifier("native-shell-private-input-paused")
                    .allowsHitTesting(false)
            } else if let capture = suggestions.capture {
                let halves = (String(capture.text.prefix(capture.offset)), String(capture.text.dropFirst(capture.offset)))
                HStack(spacing: 5) {
                    Text("本地 AI").foregroundStyle(PanelPalette.accent)
                    Text(verbatim: "/ai \(halves.0)│\(halves.1)").monospaced().lineLimit(1).truncationMode(.head)
                    Text("↩ 生成 · Esc 取消").foregroundStyle(PanelPalette.muted).fixedSize()
                }.accessibilityIdentifier("native-shell-ai-entry").allowsHitTesting(false)
            } else if !suggestions.clipPrefix.isEmpty {
                Text(verbatim: suggestions.clipPrefix).monospaced().allowsHitTesting(false)
                    .accessibilityIdentifier("native-shell-local-prefix")
            } else if unableToFill || suggestions.lostLocalInput {
                PanelNote("提示符已更改，未填入草稿。", color: PanelPalette.warning).allowsHitTesting(false)
            } else if suggestions.insertedAI {
                PanelNote("已填入终端，未运行。请核对后再手动按回车。").allowsHitTesting(false)
                    .accessibilityIdentifier("native-shell-ai-inserted")
            } else if let candidate = suggestions.candidate {
                Button {
                    unableToFill = !surface.insertShellSuggestion(candidate)
                    if !unableToFill { focusTerminal() }
                } label: {
                    HStack(spacing: 5) {
                        Text("本机补全").foregroundStyle(PanelPalette.accent)
                        Text(verbatim: candidate.command).monospaced().lineLimit(1)
                    }.padding(.horizontal, 5).frame(minHeight: 21)
                }
                .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: PanelPalette.listing))
                .accessibilityHint("填入命令行，不运行").accessibilityIdentifier("native-shell-suggestion")
            }
        }
        .font(.system(size: 11)).foregroundStyle(PanelPalette.ink)
        .padding(.horizontal, showsHint ? 5 : 0).padding(.vertical, showsHint ? 3 : 0)
        .background(showsHint ? PanelPalette.surface : Color.clear, in: RoundedRectangle(cornerRadius: 4))
        .padding(showsHint ? 6 : 0)
    }

    private var privateInputIsPaused: Bool { privateInput.isLocked && !privateInput.canEdit(suggestions) }

    private var showsHint: Bool {
        privateInputIsPaused || suggestions.capture != nil || !suggestions.clipPrefix.isEmpty || unableToFill
            || suggestions.lostLocalInput || suggestions.insertedAI || suggestions.candidate != nil
    }

    private func focusTerminal() {
        guard let window = surface.view.window, window.isKeyWindow, window.attachedSheet == nil else { return }
        window.makeFirstResponder(surface.view)
    }
}

/// Just the chip is hit-testable; the rest of the terminal remains selectable.
private struct TerminalHelpPlacement: Layout {
    let frame: CGRect

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: .init(x: bounds.minX + frame.maxX, y: bounds.minY + frame.midY),
                              anchor: .trailing, proposal: .init(width: frame.width, height: frame.height))
    }
}

/// Anchor at the clicked row, not at the current pointer. The panel stays
/// reachable after the user leaves the chip to read or select its text.
private struct TerminalTroubleshootingPlacement: Layout {
    let frame: CGRect

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let inset: CGFloat = 6
        let width = min(364, max(0, bounds.width - 2 * inset))
        let height = min(208, max(0, bounds.height - 2 * inset))
        let left = max(bounds.minX + inset, min(bounds.maxX - inset - width, bounds.minX + frame.maxX - width))
        let below = bounds.minY + frame.maxY + inset
        let above = bounds.minY + frame.minY - inset - height
        let useBelow = below + height <= bounds.maxY - inset || above < bounds.minY + inset
        let top = max(bounds.minY + inset, min(bounds.maxY - inset - height, useBelow ? below : above))
        subviews.first?.place(at: .init(x: left, y: top), anchor: .topLeading, proposal: .init(width: width, height: height))
    }
}

private struct TerminalTroubleshootingPanel: View {
    static let disclosure: LocalizedStringResource = "仅向当前 AI 服务发送预设分类和固定指令，不发送命令、输出或退出码。"

    enum Phase {
        case stale, unavailable, stopped
        case loading(TerminalTroubleshootingCategory)
        case failed(TerminalTroubleshootingCategory)
        case answer(TerminalTroubleshootingCategory, String)

        var category: TerminalTroubleshootingCategory? {
            switch self {
            case .loading(let category), .failed(let category), .answer(let category, _): category
            case .stale, .unavailable, .stopped: nil
            }
        }
    }

    let phase: Phase
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text("终端排障").font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                PanelIconButton("xmark", "关闭", action: close)
                    .accessibilityIdentifier("native-shell-context-close")
            }
            .padding(.leading, 10).padding(.trailing, 3)
            PanelRule()
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    if let category = phase.category {
                        Text(categoryLabel(category)).fontWeight(.semibold)
                            .accessibilityIdentifier("native-shell-context-category")
                        PanelNote(Self.disclosure)
                    }
                    status
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(PanelPalette.ink)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(PanelPalette.surface)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("native-shell-context-panel")
    }

    @ViewBuilder private var status: some View {
        switch phase {
        case .stale:
            PanelNote("这条命令的排障分类已不可用，未发送请求。", color: PanelPalette.warning)
                .accessibilityIdentifier("native-shell-context-stale")
        case .unavailable:
            PanelNote("AI 尚未就绪，未发送请求。请在「设置 → AI」检查默认服务。", color: PanelPalette.warning)
                .accessibilityIdentifier("native-shell-context-unavailable")
        case .stopped:
            PanelNote("AI 设置已更改，排障已停止。", color: PanelPalette.warning)
                .accessibilityIdentifier("native-shell-context-stopped")
        case .failed:
            PanelNote("AI 分析失败", color: PanelPalette.warning)
                .accessibilityIdentifier("native-shell-context-failed")
        case .loading:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("AI 分析中…")
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("native-shell-context-loading")
        case .answer(_, let text):
            Text(verbatim: text).textSelection(.enabled)
                .accessibilityIdentifier("native-shell-context-result")
            PanelNote("AI 只提供排障建议，不会执行命令。")
        }
    }

    private func categoryLabel(_ category: TerminalTroubleshootingCategory) -> LocalizedStringResource {
        switch category {
        case .successfulExit: "命令正常退出"
        case .unknownFailure: "命令失败，原因未知"
        case .verifiedError(.commandNotFound): "命令未找到"
        case .verifiedError(.directoryNotFound): "目录不存在"
        case .verifiedError(.listingPathNotFound): "列表路径不存在"
        }
    }
}

/// The unused portion of the canvas has no view or gesture intercepting terminal input.
struct TerminalAnnotationLayout: Layout {
    let right: CGRect
    let below: CGRect?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let annotation = subviews.first else { return }
        let ideal = annotation.sizeThatFits(.unspecified)
        let minimum = annotation.sizeThatFits(.init(width: 0, height: nil)).width
        let target = frame(ideal: ideal, minimumWidth: minimum)
        guard let target else {
            annotation.place(at: CGPoint(x: bounds.minX - ideal.width - 1, y: bounds.minY), anchor: .topLeading, proposal: .unspecified)
            return
        }
        annotation.place(at: CGPoint(x: bounds.minX + target.minX, y: bounds.minY + target.midY), anchor: .leading,
                         proposal: .init(width: target.width, height: ideal.height))
    }

    func frame(ideal: CGSize, minimumWidth: CGFloat) -> CGRect? {
        if right.width >= ideal.width, right.height + 2 >= ideal.height {
            return CGRect(x: right.minX, y: right.minY, width: ideal.width, height: right.height)
        }
        if let below, below.width >= minimumWidth, below.height >= ideal.height {
            return CGRect(x: below.minX, y: below.minY, width: min(ideal.width, below.width), height: ideal.height)
        }
        if right.width >= minimumWidth, right.height >= ideal.height {
            return CGRect(x: right.minX, y: right.minY, width: min(ideal.width, right.width), height: right.height)
        }
        return nil
    }
}

private struct TerminalErrorAnnotation: View {
    let surface: TerminalSurface
    @ObservedObject var suggestions: NativeTerminalSuggestions
    let annotation: NativeTerminalSuggestions.Annotation
    @ObservedObject var aiServices: AIServiceStore
    @State private var fillFailed = false
    @State private var automatic: AutomaticState?
    private var badgeHeight: CGFloat { min(18, annotation.right.height) }

    private enum Analysis { case working, result(TerminalErrorAIRecipe), none, limited, failed }
    private struct AutomaticState {
        let approvalID: UUID
        let analysis: Analysis
    }
    private var analysis: Analysis? {
        guard let automatic, aiServices.terminalErrorApproval?.id == automatic.approvalID else { return nil }
        return automatic.analysis
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            badge(compact: false).fixedSize(horizontal: true, vertical: false)
            badge(compact: true)
        }
        .font(.system(size: min(10, max(8, badgeHeight - 4)), weight: .medium))
        .padding(.horizontal, 5).frame(height: badgeHeight)
        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 4))
        .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(PanelPalette.track).allowsHitTesting(false) }
        .accessibilityElement(children: .contain).accessibilityIdentifier("native-shell-error-annotation")
        .onChange(of: annotation.canFill) { _, canFill in if canFill { fillFailed = false } }
        .task(id: aiServices.terminalErrorApproval?.id) { await analyze() }
    }

    private func analyze() async {
        let error = annotation.diagnostic
        guard !Task.isCancelled, let approval = aiServices.terminalErrorApproval,
              let category = error.evidence.analysisCategory, surface.view.window?.isKeyWindow == true,
              annotation.canFill, surface.bashEchoIsCurrent(), surface.isVisibleDiagnostic(error),
              suggestions.beginAutomaticError(error) else { return }
        automatic = .init(approvalID: approval.id, analysis: .working)
        let result: Analysis
        do {
            if let recipe = try await aiServices.analyzeTerminalError(category, approval: approval) { result = .result(recipe) }
            else { result = .none }
        } catch is CancellationError { return }
        catch is TerminalErrorAILimit { result = .limited }
        catch { result = .failed }
        guard !Task.isCancelled, surface.isVisibleDiagnostic(error), aiServices.permitsTerminalErrors(approval) else { return }
        automatic = .init(approvalID: approval.id, analysis: result)
    }

    private var recipe: TerminalErrorAIRecipe? {
        if case let .result(recipe) = analysis { return recipe }
        return nil
    }

    private func badge(compact: Bool) -> some View {
        let error = annotation.diagnostic
        let recipe = recipe
        let replacement = error.evidence.replacement ?? recipe?.command
        return HStack(spacing: 4) {
            Capsule().fill(PanelPalette.warning).frame(width: 2, height: 9).accessibilityHidden(true)
            if let recipe {
                let title: LocalizedStringResource = "AI 排障"
                if !compact { Text(title).foregroundStyle(PanelPalette.accent) }
                Text(verbatim: recipe.command).monospaced().lineLimit(1).truncationMode(.middle)
                    .help("这是排障草稿，不是对原命令的修正。")
                    .accessibilityLabel(Text(title)).accessibilityValue(Text(verbatim: recipe.command))
                    .accessibilityIdentifier("native-shell-error-ai-result")
            } else {
                caption(error.evidence, compact: compact)
                if let analysis { analysisStatus(analysis, compact: compact) }
            }
            if let replacement {
                if annotation.canFill && !fillFailed {
                    action("填入", icon: compact ? "checkmark" : nil, promoted: true) {
                        guard recipe == nil || self.recipe == recipe else { return }
                        fillFailed = !surface.fillShellDiagnostic(error, recipe: recipe)
                    }.accessibilityIdentifier("native-shell-error-accept").accessibilityHint("填入命令行，不运行")
                } else {
                    action("复制", icon: compact ? "doc.on.doc" : nil, promoted: true) {
                        guard surface.isVisibleDiagnostic(error), recipe == nil || self.recipe == recipe else { return }
                        surface.copyShellDraft(replacement)
                    }.help("当前提示符不可安全填入；可复制建议。")
                        .accessibilityIdentifier("native-shell-error-copy")
                }
            }
            action(replacement == nil ? "关闭" : "否", icon: compact ? "xmark" : nil) { suggestions.dismissDiagnostic(error) }
                .accessibilityIdentifier("native-shell-error-dismiss")
        }
    }

    @ViewBuilder private func analysisStatus(_ status: Analysis, compact: Bool) -> some View {
        let info: (LocalizedStringResource, String) = switch status {
        case .working: ("AI 分析中…", "sparkles")
        case .none, .result: ("AI 暂无建议", "sparkles")
        case .limited: ("AI 已限流", "clock")
        case .failed: ("AI 分析失败", "exclamationmark.circle")
        }
        Group {
            if compact { Image(systemName: info.1).accessibilityLabel(Text(info.0)) }
            else { Text(info.0) }
        }.foregroundStyle(PanelPalette.muted).help(Text(info.0)).accessibilityIdentifier("native-shell-error-ai-status")
    }

    @ViewBuilder private func caption(_ evidence: TerminalErrorEvidence, compact: Bool) -> some View {
        if evidence.kind == .missingPath {
            if !compact || evidence.replacement == nil { Text("路径不存在").foregroundStyle(PanelPalette.warning) }
            if let replacement = evidence.replacement {
                let name = String(replacement.split(separator: "/").last ?? "")
                Text(verbatim: compact ? name : replacement).monospaced().lineLimit(1).truncationMode(.middle)
                    .frame(minWidth: compact ? 18 : nil).foregroundStyle(PanelPalette.ink).help(replacement)
                    .accessibilityLabel("路径不存在").accessibilityValue(Text(verbatim: replacement))
            }
        } else if let replacement = evidence.replacement {
            if compact {
                Text(verbatim: replacement).monospaced().lineLimit(1).truncationMode(.middle)
                    .frame(minWidth: 20).foregroundStyle(PanelPalette.ink).help(replacement)
            } else {
                Text("是否修正为 \(Text(verbatim: replacement).monospaced())？").foregroundStyle(PanelPalette.ink)
            }
        } else {
            Text("命令未找到").foregroundStyle(PanelPalette.warning)
        }
    }

    private func action(_ label: LocalizedStringResource, icon: String?, promoted: Bool = false,
                        help: LocalizedStringResource? = nil, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Group {
                if let icon { Image(systemName: icon).frame(width: 13) }
                else { Text(label).padding(.horizontal, 2) }
            }.frame(height: max(1, badgeHeight - 3)).fixedSize()
        }
        .buttonStyle(WorkbenchButton(ink: promoted ? PanelPalette.accent : PanelPalette.muted,
                                     fill: promoted ? PanelPalette.selected : PanelPalette.surface))
        .accessibilityLabel(Text(label)).help(Text(help ?? label))
    }
}

struct NativeTerminalSetup: View {
    @ObservedObject var suggestions: NativeTerminalSuggestions
    let setEnabled: (Bool) -> Void
    @State private var presented = false

    var body: some View {
        Button { presented.toggle() } label: {
            Image(systemName: "text.insert")
                .foregroundStyle(suggestions.connected ? PanelPalette.accent : PanelPalette.muted)
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel("Bash 提示符建议").accessibilityIdentifier("native-shell-setup")
        .help(suggestions.connected ? "此 Bash 会话已启用建议" :
              (suggestions.awaitingFirstPrompt ? "尚未核验 Bash 提示符" : "重新打开会话以启用 Bash 建议"))
        .popover(isPresented: $presented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 9) {
                Text("Bash 提示符建议").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                if suggestions.connected {
                    PanelNote("此 Bash 会话已启用建议。直接在终端键入 /ai；不会自动运行建议。")
                    WorkbenchAction("关闭此会话的建议", compact: true) { presented = false; setEnabled(false) }
                } else if suggestions.awaitingFirstPrompt {
                    PanelNote("尚未核验 Bash 提示符。终端仍正常工作，建议和 /ai 不会接管输入。")
                    WorkbenchAction("关闭此会话的建议", compact: true) { presented = false; setEnabled(false) }
                } else {
                    PanelNote("要重新打开这个标签页以启用 Bash 建议吗？当前 Shell、前台任务和转发会断开。SSH 会重新连接并按现有规则验证主机和身份。")
                    PanelNote("新会话启动交互式 Bash 并读取登录配置，不会修改配置文件或向终端输入脚本。核验提示符后才启用建议和 /ai。")
                    HStack {
                        WorkbenchAction("否", compact: true) { presented = false }
                            .accessibilityIdentifier("native-shell-setup-no")
                        WorkbenchAction("是", primary: true, compact: true) { presented = false; setEnabled(true) }
                            .accessibilityIdentifier("native-shell-setup-yes")
                    }
                }
            }
            .padding(12).frame(width: 320, alignment: .leading).font(.system(size: 12))
            .foregroundStyle(PanelPalette.ink).background(PanelPalette.surface)
        }
    }
}

private struct NativeTerminalAIReview: View {
    @ObservedObject var store: AIServiceStore
    let review: NativeTerminalSuggestions.Review
    let platform: TerminalAIPlatform
    let canInsert: () -> Bool
    let insert: (String) -> Bool
    let copy: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var text: String
    @State private var target: AIGenerationTarget?
    @State private var job: Task<Void, Never>?
    @State private var commands: [String]?
    @State private var error: AIServiceError?
    @State private var stale = false
    @State private var isCaddy = false
    @State private var startedFromPrompt = false

    init(store: AIServiceStore, review: NativeTerminalSuggestions.Review, platform: TerminalAIPlatform,
         canInsert: @escaping () -> Bool, insert: @escaping (String) -> Bool, copy: @escaping (String) -> Void) {
        self.store = store; self.review = review; self.platform = platform
        self.canInsert = canInsert; self.insert = insert; self.copy = copy
        _text = State(initialValue: review.prompt)
        _target = State(initialValue: store.generationTarget())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(commands == nil ? "审阅 AI 请求" : "AI 命令建议").font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                WorkbenchAction(job == nil ? "关闭" : "取消", compact: true) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            PanelRule()
            Text("当前终端环境：\(platform.displaySummary)").foregroundStyle(PanelPalette.muted)
            if let target {
                if isCaddy {
                    PanelNote("由本机生成，未请求模型。")
                } else {
                    Text(verbatim: "\(target.profile.name) · \(target.profile.model)").fontWeight(.semibold)
                    if let endpoint = target.profile.endpoint {
                        Text(verbatim: endpoint.absoluteString).font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(PanelPalette.muted).textSelection(.enabled)
                    }
                }
                if let commands {
                    if isCaddy {
                        if commands.contains(where: { $0.hasSuffix(" install caddy") }) {
                            PanelNote("安装草稿使用当前软件源；软件源版本可能不是 Caddy 上游最新版。请先检查可用版本。")
                        } else {
                            PanelNote("无法确认安装环境，未提供安装命令。")
                        }
                        Link("Caddy 官方安装说明", destination: TerminalAICaddyInstall.documentationURL)
                    } else if commands.isEmpty { PanelNote("没有适用的只读命令建议。") }
                    ForEach(commands, id: \.self) { command in
                        HStack(spacing: 8) {
                            Text(verbatim: command).monospaced().textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            WorkbenchAction("复制", compact: true) { copy(command) }
                                .accessibilityIdentifier("native-shell-ai-copy")
                            if canInsert() {
                                WorkbenchAction("填入终端", compact: true) {
                                    guard store.permitsGeneration(target), insert(command) else { stale = true; return }
                                    LocalDiagnostics.note(.usage(feature: .terminalDraft, action: .adopted))
                                }.accessibilityIdentifier("native-shell-ai-candidate").accessibilityHint("填入命令行，不运行")
                            }
                        }
                    }
                    if !commands.isEmpty { PanelNote(canInsert() ? "点选只填入当前终端，不执行。" : "当前提示符未核验；可以复制草稿，不会发往终端。") }
                } else {
                    PanelNote("生成只使用你的需求和上方系统信息，不发送终端输出、历史、主机名或环境变量。")
                    TextEditor(text: $text).font(.system(size: 12)).focused($focused).onAppear { focused = true }
                        .scrollContentBackground(.hidden).frame(height: 86)
                        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
                        .disabled(job != nil).accessibilityLabel("要发送的需求").accessibilityIdentifier("native-shell-ai-review-text")
                    HStack {
                        PanelNote("例如：帮我安装最新的 Caddy。")
                        Spacer(minLength: 6)
                        if job != nil { ProgressView().controlSize(.small).accessibilityLabel("正在生成命令建议…") }
                        WorkbenchAction("发送并生成", primary: true, compact: true) { generate(target) }
                            .disabled(job != nil || !TerminalAIDraftRequest.accepts(text) || stale)
                            .accessibilityIdentifier("native-shell-ai-send")
                    }
                }
            } else {
                PanelNote("请开启 AI，并为默认服务保存所需密钥和模型 ID。仅测试连接不会启用生成。")
                WorkbenchAction("打开 AI 设置", primary: true, compact: true) {
                    dismiss()
                    DispatchQueue.main.async { TerminalSettingsWindow.show(.shared, section: .ai) }
                }
            }
            if stale { PanelNote("提示符或 AI 设置已更改。请重新审阅请求。", color: PanelPalette.warning) }
            if let error { PanelNote(error.label, color: PanelPalette.warning) }
        }
        .padding(16).frame(width: 500, alignment: .leading).font(.system(size: 12)).foregroundStyle(PanelPalette.ink)
        .background(PanelPalette.surface)
        .onAppear {
            guard !startedFromPrompt, let target, TerminalAIDraftRequest.accepts(review.prompt) else { return }
            startedFromPrompt = true
            generate(target)
        }
        .onChange(of: store.configurationRevision) { job?.cancel(); dismiss() }
        .onDisappear { job?.cancel() }
    }

    private func generate(_ target: AIGenerationTarget) {
        guard job == nil, store.permitsGeneration(target), TerminalAIDraftRequest.accepts(text) else { stale = true; return }
        let approved = TerminalAIDraftRequest(profile: target.profile, revision: target.revision, text: text, platform: platform)
        isCaddy = TerminalAICaddyInstall.drafts(for: text, platform: platform) != nil
        error = nil
        job = Task {
            defer { if !Task.isCancelled { job = nil } }
            do {
                let drafts = try await store.generateTerminalDrafts(approved)
                try Task.checkCancellation()
                guard store.permitsGeneration(target) else { return }
                commands = drafts
                LocalDiagnostics.note(.runtime(component: .terminalAI, phase: .generation, outcome: .succeeded))
            } catch {
                guard !(error is CancellationError), !Task.isCancelled, store.permitsGeneration(target) else {
                    LocalDiagnostics.note(.runtime(component: .terminalAI, phase: .generation, outcome: .cancelled))
                    return
                }
                self.error = error as? AIServiceError ?? .network
                LocalDiagnostics.note(.runtime(component: .terminalAI, phase: .generation, outcome: .failed))
            }
        }
    }
}
