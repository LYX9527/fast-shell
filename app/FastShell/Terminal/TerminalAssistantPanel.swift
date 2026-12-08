import SwiftUI

/// Kept beside the current terminal. The assistant never owns the PTY or a transport handle.
struct TerminalAssistantDock<Console: View>: View {
    let surface: TerminalSurface
    let title: String
    let sshTarget: String?
    let platform: TerminalAIPlatform
    let transport: TerminalAssistantTransport
    let focused: Bool
    let tools: TerminalAssistantTools?
    @ViewBuilder let console: () -> Console
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let visible = focused && surface.assistant.isPresented
        GeometryReader { geometry in
            let side = geometry.size.width >= 580
            let layout = side ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                console().frame(maxWidth: .infinity, maxHeight: .infinity)
                if visible {
                    TerminalAssistantPanel(surface: surface, assistant: surface.assistant, title: title, sshTarget: sshTarget,
                                           platform: platform, transport: transport, tools: tools)
                        .overlay(alignment: side ? .leading : .top) {
                            Rectangle().fill(PanelPalette.track)
                                .frame(width: side ? 1 : nil, height: side ? nil : 1)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                        .frame(width: side ? min(370, geometry.size.width * 0.42) : nil,
                               height: side ? nil : min(370, geometry.size.height * 0.68))
                        .transition(WorkbenchMotion.dock(from: side ? .trailing : .bottom, reduceMotion: reduceMotion))
                }
            }
            .clipped()
            .animation(WorkbenchMotion.panel(reduceMotion: reduceMotion), value: visible)
        }
        .onChange(of: focused) { _, focused in if !focused { surface.assistant.suspend() } }
        .onChange(of: tools?.isAvailable()) { _, available in if available != true { surface.assistant.suspend() } }
        .onChange(of: tools?.scope) { surface.assistant.suspend() }
        .onDisappear { surface.assistant.close() }
    }
}

private struct TerminalAssistantPanel: View {
    let surface: TerminalSurface
    let assistant: TerminalAssistantSession
    let title: String
    let sshTarget: String?
    let platform: TerminalAIPlatform
    let transport: TerminalAssistantTransport
    let tools: TerminalAssistantTools?
    @ObservedObject private var store = AIServiceStore.shared
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showExcerpt = true
    @State private var captureUnavailable = false
    @State private var followsTail = true
    @State private var composing = false
    @State private var composerFocusRequest = UUID()

    var body: some View {
        GeometryReader { geometry in
            if geometry.size.height < 290 {
                ScrollView { content(compact: true) }
            } else {
                content(compact: false)
            }
        }
        .font(.system(size: 11)).foregroundStyle(PanelPalette.ink)
        .background(PanelPalette.surface)
        .accessibilityIdentifier("terminal-assistant-panel")
        .onChange(of: reduceMotion, initial: true) { _, reduce in assistant.reduceMotion = reduce }
        .onChange(of: store.configurationRevision) { assistant.reset() }
    }

    private func content(compact: Bool) -> some View {
        VStack(spacing: 0) {
            header
            PanelRule()
            transcript.frame(height: compact ? 100 : nil)
            PanelRule()
            if let turn = assistant.turns.last, let action = turn.action, assistant.isAwaitingApproval {
                approvalCard(action, turn: turn)
                    .transition(WorkbenchMotion.inline(reduceMotion: reduceMotion))
            }
            composer
        }
        .animation(WorkbenchMotion.inlineChange(reduceMotion: reduceMotion), value: assistant.isAwaitingApproval)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: "sparkles").foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
                Text("终端助手").font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                PanelIconButton("plus", "新对话") { assistant.reset(); composerFocusRequest = UUID() }
                    .accessibilityIdentifier("terminal-assistant-new")
                PanelIconButton("xmark", "关闭") { assistant.close(); focusTerminal() }
                    .accessibilityIdentifier("terminal-assistant-close")
            }
            HStack(spacing: 5) {
                Image(systemName: transport.symbol).accessibilityHidden(true)
                if transport == .local {
                    Text("本地终端").fixedSize()
                } else {
                    Text(verbatim: transport.rawValue).fixedSize()
                }
                Text(verbatim: title).lineLimit(1).truncationMode(.middle)
                Text(verbatim: platform.displaySummary).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }.foregroundStyle(PanelPalette.muted)
        }.padding(.horizontal, 10).padding(.vertical, 7)
    }

    private var transcript: some View {
        GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if assistant.turns.isEmpty {
                            PanelNote("描述你遇到的问题。助手会提出检查，在获准后执行，并根据结果继续排查。")
                        }
                        ForEach(assistant.turns) { turn in turnView(turn) }
                        Color.clear.frame(height: 1).id("end").accessibilityHidden(true)
                            .background {
                                GeometryReader { end in
                                    Color.clear.preference(key: TerminalTranscriptTail.self,
                                                           value: end.frame(in: .named("terminal-assistant-scroll")).maxY)
                                }
                            }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }
                .coordinateSpace(name: "terminal-assistant-scroll")
                .onPreferenceChange(TerminalTranscriptTail.self) { bottom in
                    followsTail = bottom.map { $0 <= viewport.size.height + 48 } ?? false
                }
                .onChange(of: assistant.turns.last?.id) { proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: assistant.turns.last?.answer) {
                    if followsTail { proxy.scrollTo("end", anchor: .bottom) }
                }
                .onChange(of: assistant.isBusy) {
                    if followsTail { proxy.scrollTo("end", anchor: .bottom) }
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(PanelPalette.listing)
    }

    private func turnView(_ turn: TerminalAssistantSession.Turn) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if let question = turn.question {
                Text(verbatim: question).textSelection(.enabled)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 4))
            } else {
                PanelNote("第 \(turn.step) 步")
            }
            if turn.usedExcerpt { PanelNote("此步发送了已附加或共享的左侧终端片段。") }
            if !turn.answer.isEmpty {
                WorkbenchMarkdown(source: turn.answer).equatable()
            }
            if let failure = turn.failure { PanelNote(failure.label, color: PanelPalette.warning) }
            if turn.retrying { PanelNote("正在重试分析…") }
            if assistant.canRetryAnalysis(turn) {
                WorkbenchAction("重试分析", compact: true) { assistant.retryAnalysis(turn.id, using: store) }
                    .accessibilityIdentifier("terminal-assistant-retry-analysis")
            }
            if turn.cancelled { PanelNote("本轮已取消。") }
            if turn.answer.isEmpty, turn.failure == nil, !turn.cancelled {
                WorkbenchActivityLine().accessibilityLabel("AI 分析中…")
            }
            ForEach(turn.drafts, id: \.self) { command in commandView(command) }
            if let action = turn.action, let state = turn.actionState {
                actionStatus(action, state: state, review: turn.review)
            }
            if assistant.canContinue(turn) {
                if assistant.excerpt != nil || assistant.sharesTerminalViewport {
                    PanelNote("继续时也会发送已附加或共享的左侧终端片段。", color: PanelPalette.warning)
                }
                WorkbenchAction("继续分析", compact: true) {
                    assistant.continueInvestigation(turn.id, visibleTerminal: sharedViewport(), using: store)
                }.accessibilityIdentifier("terminal-assistant-continue")
            }
        }.accessibilityElement(children: .contain)
    }

    private func commandView(_ command: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            PanelNote("命令草稿 · 未执行")
            Text(verbatim: command).monospaced().textSelection(.enabled)
            HStack {
                Spacer(minLength: 0)
                WorkbenchAction("复制", compact: true) { surface.copyAssistantCommand(command) }
            }
        }.padding(7).background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 4))
    }

    private func approvalCard(_ action: TerminalAssistantAction, turn: TerminalAssistantSession.Turn) -> some View {
        let accent = turn.approvalRequirement == .reviewer ? PanelPalette.warning : PanelPalette.accent
        return VStack(alignment: .leading, spacing: 6) {
            Label { Text(action.title).fontWeight(.semibold) } icon: {
                Image(systemName: "hand.raised").foregroundStyle(accent).accessibilityHidden(true)
            }.accessibilityAddTraits(.isHeader)
            if let sshTarget {
                Text("待审批 · 当前 SSH：\(sshTarget)").foregroundStyle(PanelPalette.muted).textSelection(.enabled)
            } else {
                Text("待审批 · 本机 Mac").foregroundStyle(PanelPalette.muted)
            }
            if let command = action.command, let review = turn.review {
                Text(verbatim: command.display).monospaced().textSelection(.enabled)
                PanelNote(verbatim: command.purpose)
                switch turn.approvalRequirement {
                case .reviewer:
                    PanelNote("审查 Agent 要求确认", color: PanelPalette.warning)
                    PanelNote(verbatim: review.reason, color: PanelPalette.warning)
                case .manualMode:
                    PanelNote("审查未发现额外风险；当前模式要求逐项确认。")
                case .executionScope:
                    PanelNote("审查未发现额外风险；此命令不在当前连接的自动执行范围内。")
                case nil: EmptyView()
                }
                PanelNote(transport == .ssh ? "在 SSH 默认目录单独执行，不继承左侧终端的目录或输入。" : "在本机用户主目录单独执行，不继承左侧终端的目录或输入。")
                PanelNote("执行后会把本条命令的退出码和有限输出发给当前 AI 服务。输出可能含敏感信息。")
            } else {
                PanelNote("只读检查，结果留在本机，不发送给 AI。")
            }
            HStack(spacing: 6) {
                WorkbenchAction("拒绝", compact: true) { assistant.deny(turn.id) }
                    .accessibilityIdentifier("terminal-assistant-deny")
                WorkbenchAction(action.command == nil ? "允许一次" : "执行并分析", primary: true, compact: true) {
                    assistant.approve(turn.id, forConnection: false, using: store)
                }.accessibilityIdentifier("terminal-assistant-allow")
            }
            if action == .listRunningContainers, assistant.mode != .connectionReadOnly {
                WorkbenchAction("本连接允许此项检查", compact: true) {
                    assistant.approve(turn.id, forConnection: true, using: store)
                }.accessibilityIdentifier("terminal-assistant-allow-connection")
                PanelNote("关闭助手、切换连接或新建对话后需重新授权。")
            }
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(PanelPalette.listing)
        .overlay(alignment: .leading) {
            Rectangle().fill(accent).frame(width: 2).allowsHitTesting(false)
        }
        .padding(.horizontal, 8).padding(.top, 7)
        .accessibilityIdentifier("terminal-assistant-approval")
    }

    @ViewBuilder private func actionStatus(_ action: TerminalAssistantAction, state: TerminalAssistantSession.ActionState,
                                           review: TerminalCommandReview?) -> some View {
        switch state {
        case .reviewing:
            PanelNote("正在独立审查命令…")
            WorkbenchActivityLine().accessibilityLabel("正在独立审查命令…")
        case .awaitingApproval: PanelNote("等待批准", color: PanelPalette.warning)
        case .running:
            PanelNote("正在执行该步骤…")
            WorkbenchActivityLine().accessibilityLabel("正在执行该步骤…")
        case .denied: PanelNote("未授权，未执行检查。")
        case .unavailable: PanelNote("连接或配置已变化，检查已失效。", color: PanelPalette.warning)
        case .failed: PanelNote("执行未返回可验证的结果。可能是连接中断、超时或输出超限；不自动重试。", color: PanelPalette.warning)
        case .reviewUnavailable(let error):
            PanelNote("未得到有效的审查结果，命令未执行。", color: PanelPalette.warning)
            PanelNote(error.label, color: PanelPalette.warning)
            if let command = action.command {
                Text(verbatim: command.display).monospaced().textSelection(.enabled)
            }
        case .blocked:
            PanelNote("审查未通过，命令未执行。", color: PanelPalette.warning)
            if let review { PanelNote(verbatim: review.reason, color: PanelPalette.warning) }
        case .containers(let result): TerminalDockerResultCard(action: action, result: result)
        case .result(let result): TerminalCommandResultCard(action: action, result: result)
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let excerpt = assistant.excerpt { excerptPreview(excerpt) }
            if captureUnavailable { PanelNote("当前接收不到可用的终端片段。", color: PanelPalette.warning) }
            if let target = store.generationTarget() {
                Text(verbatim: "\(target.profile.name) · \(target.profile.model)")
                    .foregroundStyle(PanelPalette.muted).lineLimit(1)
                if assistant.mode == .automaticReadOnly {
                    PanelNote("发送后，符合条件的只读检查会自动运行，有限输出用于后续分析。")
                } else {
                    PanelNote("发送问题、系统概况和最近对话。终端内容只在你附加或启用共享后发送。")
                }
                WorkbenchPromptEditor(text: Binding(get: { assistant.question }, set: { assistant.question = $0 }),
                                      focusRequest: composerFocusRequest, label: localized("询问当前终端"),
                                      identifier: "terminal-assistant-question", shortcutHelp: localized("回车发送，Shift + 回车换行"),
                                      onFocusChange: { composing = $0 }, onSubmit: send)
                    .frame(height: 44)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
                    .overlay { RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(composing ? PanelPalette.accent : PanelPalette.track).allowsHitTesting(false) }
                HStack(spacing: 5) {
                    modeMenu
                    viewportSharingIcon
                    Spacer(minLength: 2)
                    PanelIconButton("paperclip", "附加终端片段", action: attach)
                        .disabled(assistant.isBusy)
                        .accessibilityIdentifier("terminal-assistant-attach")
                    if assistant.isWorking {
                        WorkbenchAction("取消", compact: true) { assistant.stop() }
                    } else {
                        WorkbenchAction("发送", primary: true, compact: true, action: send)
                            .disabled(!canSend)
                            .help(Text("回车发送，Shift + 回车换行"))
                            .accessibilityIdentifier("terminal-assistant-send")
                    }
                }
            } else {
                PanelNote("请开启 AI，并为默认服务保存所需密钥和模型 ID。仅测试连接不会启用生成。")
                WorkbenchAction("打开 AI 设置", primary: true, compact: true) { TerminalSettingsWindow.show(.shared, section: .ai) }
            }
        }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var modeMenu: some View {
        WorkbenchMenuButton(label: WorkbenchLocalization.string("审批模式", locale: locale), items: {
            [TerminalAssistantMode.suggestions, .ask, .automaticReadOnly, .connectionReadOnly].map { mode in
                WorkbenchPopupItem(localized(mode.title), icon: mode.icon, enabled: mode != .connectionReadOnly,
                                   checked: mode == assistant.mode) { assistant.setApprovalMode(mode) }
            }
        }) {
            HStack(spacing: 4) {
                Image(systemName: assistant.mode.icon)
                Text(assistant.mode.title).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }.padding(.horizontal, 6).frame(height: 23)
        }
        .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: PanelPalette.listing))
        .accessibilityValue(Text(assistant.mode.title))
        .accessibilityIdentifier("terminal-assistant-mode")
        .disabled(assistant.isBusy)
    }

    private func localized(_ resource: LocalizedStringResource) -> String {
        var resource = resource
        resource.locale = locale
        return String(localized: resource)
    }

    private func excerptPreview(_ excerpt: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                WorkbenchAction(showExcerpt ? "收起终端片段" : "审阅终端片段", compact: true) { showExcerpt.toggle() }
                Spacer(minLength: 0)
                PanelIconButton("xmark", "移除终端片段") { assistant.attach(nil) }
            }
            if showExcerpt {
                ScrollView {
                    Text(verbatim: excerpt).monospaced().textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(5)
                }.frame(maxHeight: 76).background(PanelPalette.listing).accessibilityIdentifier("terminal-assistant-excerpt")
                PanelNote("发送前请核对片段内容；其中可能含有敏感信息。", color: PanelPalette.warning)
            }
        }
    }

    private func attach() {
        assistant.attach(surface.assistantExcerpt())
        showExcerpt = true
        captureUnavailable = assistant.excerpt == nil
    }

    private var canSend: Bool { !assistant.isBusy && AIReviewedText.accepts(assistant.question) }

    private func send() {
        guard canSend, store.generationTarget() != nil else { return }
        captureUnavailable = false
        assistant.send(platform: platform, transport: transport, tools: tools, visibleTerminal: sharedViewport(),
                       chinese: locale.language.languageCode?.identifier == "zh", using: store)
    }

    private var viewportSharingIcon: some View {
        let sharing = assistant.sharesTerminalViewport
        return PanelIconButton(sharing ? "terminal.fill" : "terminal", "是否开启共享控制台") {
            assistant.setViewportSharing(!sharing, using: store)
        }
        .background(sharing ? PanelPalette.selected : Color.clear, in: RoundedRectangle(cornerRadius: 4))
        .opacity(sharing ? 1 : 0.55)
        .accessibilityAddTraits(sharing ? .isSelected : [])
        .accessibilityIdentifier(sharing ? "terminal-assistant-stop-sharing" : "terminal-assistant-share-viewport")
        .disabled(assistant.isBusy && !sharing)
    }

    private func sharedViewport() -> String? {
        assistant.sharesTerminalViewport ? surface.assistantExcerpt(preferSelection: false) : nil
    }

    private func focusTerminal() {
        if let window = surface.view.window, window.isKeyWindow, window.attachedSheet == nil {
            window.makeFirstResponder(surface.view)
        }
    }
}

private enum TerminalTranscriptTail: PreferenceKey {
    static let defaultValue: CGFloat? = nil
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) { value = nextValue() ?? value }
}

private struct TerminalDockerResultCard: View {
    let action: TerminalAssistantAction
    let result: TerminalAssistantTools.RunningContainers
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label { Text(action.title).fontWeight(.semibold) } icon: {
                Image(systemName: "checkmark.circle").foregroundStyle(PanelPalette.good).accessibilityHidden(true)
            }
            if result.limited {
                PanelNote("扫描达到上限，以下仅为已扫描到的结果。", color: PanelPalette.warning)
            }
            if result.rows.isEmpty {
                PanelNote(result.limited ? "已扫描的部分未发现运行中的容器。" : "未发现运行中的容器。")
            } else {
                PanelNote("已列出 \(result.rows.count) 个运行中的容器。")
                ForEach(result.rows.prefix(expanded ? result.rows.count : 5)) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: row.name).monospaced().textSelection(.enabled)
                        if !row.status.isEmpty { PanelNote(verbatim: row.status) }
                    }
                }
                if result.rows.count > 5 {
                    WorkbenchAction(expanded ? "收起容器列表" : "展开容器列表", compact: true) { expanded.toggle() }
                }
            }
        }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 5))
            .accessibilityIdentifier("terminal-assistant-docker-result")
    }
}


private struct TerminalCommandResultCard: View {
    let action: TerminalAssistantAction
    let result: TerminalCommandResult
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "terminal").font(.system(size: 11, weight: .medium))
                    .foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
                Text("已执行命令").font(.system(size: 11, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Text("退出码：\(Int(result.exitStatus))").font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(result.exitStatus == 0 ? PanelPalette.good : PanelPalette.warning)
            }
            if let command = action.command {
                Text(verbatim: command.display).font(.system(size: 11, weight: .medium, design: .monospaced))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .padding(7).frame(maxWidth: .infinity, alignment: .leading)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
            }
            if result.stdoutLimited || result.stderrLimited {
                PanelNote("命令输出超过捕获上限，后续分析只能使用已保留的部分。", color: PanelPalette.warning)
            }
            if result.stdout.isEmpty && result.stderr.isEmpty {
                PanelNote("命令没有输出。")
            } else {
                WorkbenchAction(expanded ? "收起命令输出" : "查看命令输出", compact: true) { expanded.toggle() }
                if expanded {
                    if !result.stdout.isEmpty { output("标准输出", result.stdout) }
                    if !result.stderr.isEmpty { output("标准错误", result.stderr) }
                }
            }
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 5))
        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track).allowsHitTesting(false) }
        .accessibilityIdentifier("terminal-assistant-command-result")
    }

    private func output(_ label: LocalizedStringResource, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            PanelNote(label)
            ScrollView {
                Text(verbatim: text).monospaced().textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 145)
        }
    }
}
