import AppKit
import SwiftUI
import UniformTypeIdentifiers

private struct TerminalSnippet: Codable, Identifiable {
    var id = UUID()
    var title: String
    var command: String
}

struct TerminalOperations: View {
    @ObservedObject var model: WorkspaceModel
    let windowID: UUID
    let sessionID: UInt64?
    let recordingSession: UInt64?
    let isOpen: Bool
    let close: () -> Void
    @Environment(\.locale) private var locale
    @Environment(\.workbenchToast) private var toasts
    @ObservedObject private var snippetStore = TerminalSnippetStore.shared
    @State private var section: Section = .snippets
    @State private var title = ""
    @State private var command = ""
    @State private var broadcastCommand = ""
    @State private var liveKeyboardSync = false
    @State private var pendingParamFill: (title: String, template: String, placeholders: [TerminalSnippetTemplate.Placeholder])?
    @State private var pendingProdCommand: (command: String, reason: String, targetIDs: Set<UInt64>, submit: Bool)?
    @State private var editing: UUID?
    @State private var targets: Set<UInt64> = []
    @State private var confirmation: Broadcast?
    @State private var notice: String?
    @State private var confirmingRecord = false
    @State private var recording: TerminalRecording?
    @State private var replay: TerminalRecording?
    @State private var opening = false
    @State private var exporting = false
    @State private var exportDocument: RecordingDocument?

    private enum Section: CaseIterable {
        case snippets, broadcast, recording
        var title: LocalizedStringResource {
            switch self { case .snippets: "命令片段"; case .broadcast: "广播输入"; case .recording: "录制与回放" }
        }
        var icon: String {
            switch self { case .snippets: "text.alignleft"; case .broadcast: "arrow.branch"; case .recording: "record.circle" }
        }
    }
    private struct Broadcast {
        let ids: Set<UInt64>
        let names: [String]
        let command: String
    }

    private var active: [SessionTab] { model.tabs(in: windowID).filter { $0.phase.allowsInput && $0.shellOpened } }
    private var session: SessionTab? { model.tabs(in: windowID).first { $0.id == (recordingSession ?? sessionID) } }
    private var ssh: [SessionTab] { active.filter { $0.profile != nil } }
    private var snippets: [TerminalSnippetItem] { snippetStore.items }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 3) {
                ForEach(Section.allCases, id: \.self) { item in
                    TerminalToolChoice(title: local(item.title), icon: item.icon, selected: section == item) { section = item }
                }
                Spacer(minLength: 4)
                if let sessionID, active.contains(where: { $0.id == sessionID }) {
                    WorkbenchAction("流式传文件到当前目录…", compact: true) {
                        TerminalStreamUploader.chooseAndStream(sessionID: sessionID, in: windowID, model: model, toasts: toasts, locale: locale)
                    }
                }
                Button(action: close) {
                    Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold)).frame(width: 26, height: 25)
                }.buttonStyle(WorkbenchButton(ink: PanelPalette.muted))
                    .accessibilityLabel("收起终端工具").help("收起终端工具")
            }.padding(.horizontal, 9).frame(height: 34)
            PanelRule()
            Group {
                switch section {
                case .snippets: snippetPanel
                case .broadcast: broadcastPanel
                case .recording: recordingPanel
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, 10).padding(.vertical, 7)
            if let notice {
                Text(verbatim: notice).font(.system(size: 11)).foregroundStyle(PanelPalette.accent)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.bottom, 5)
            }
        }
        .font(.system(size: 12)).background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .overlay(alignment: .top) { PanelRule() }
        .accessibilityElement(children: .contain).accessibilityLabel("终端工具")
        .onChange(of: isOpen) { _, open in if !open { confirmation = nil; notice = nil } }
        .onChange(of: recordingSession) { _, id in if id != nil { section = .recording } }
        .onChange(of: section) { notice = nil; confirmation = nil }
        .onChange(of: ssh.map(\.id)) { _, ids in
            targets.formIntersection(ids)
            if liveKeyboardSync {
                model.setLiveBroadcastTargets(targets, in: windowID)
            }
        }
        .sheet(isPresented: Binding(get: { pendingParamFill != nil }, set: { if !$0 { pendingParamFill = nil } })) {
            if let fill = pendingParamFill {
                TerminalSnippetParameterSheet(
                    snippetTitle: fill.title,
                    template: fill.template,
                    placeholders: fill.placeholders
                ) { rendered in
                    pendingParamFill = nil
                    if let sessionID {
                        performSafeDispatch(rendered, to: [sessionID], submit: false)
                    }
                }
            }
        }
        .workbenchConfirm(
            item: $pendingProdCommand,
            title: { _ in local("生产环境高危终端指令确认") },
            message: { req in "\(req.reason)\n\n\(local("即将向 PROD 生产环境会话发送："))\n\(req.command)" },
            confirmTitle: { _ in local("确认发送到生产主机") },
            cancelTitle: local("取消"),
            destructive: true
        ) { req in
            let count = model.dispatchTerminalText(req.command, to: req.targetIDs, in: windowID, submit: req.submit)
            if req.submit {
                notice = local("已提交到 \(count) / \(req.targetIDs.count) 个会话；不代表命令执行成功。")
                if count > 0 { broadcastCommand = "" }
                confirmation = nil
            } else if count == 1 {
                model.focusTerminal(in: windowID)
            }
        }
        .workbenchConfirm(
            title: local("开始录制终端输出？"),
            isPresented: $confirmingRecord,
            message: local("从现在开始录制，不包含已有屏幕内容。输出可能含回显的命令或敏感数据；只有手动导出才会写入文件。"),
            confirmTitle: local("开始录制"),
            cancelTitle: local("取消"),
            destructive: false
        ) {
            guard let session, session.phase.allowsInput else { return }
            guard !model.tabs.contains(where: { $0.surface.recordingStatus.isRecording }) else {
                notice = local("另一个会话正在录制，请先停止它。")
                return
            }
            session.surface.startRecording()
            model.objectWillChange.send()
            recording = nil
        }
        .fileImporter(isPresented: $opening, allowedContentTypes: [.data]) { result in
            guard let url = try? result.get() else { return }
            Task {
                do {
                    let loaded = try await Task.detached(priority: .userInitiated) {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        return try TerminalRecording.read(from: url)
                    }.value
                    replay = loaded
                } catch { notice = local("无法打开录制：文件无效或超过大小限制。") }
            }
        }
        .fileExporter(isPresented: $exporting, document: exportDocument, contentType: .data, defaultFilename: "FastShell.fsrec") { result in
            if case .failure = result { notice = local("无法保存录制。") }
        }
        .onChange(of: exporting) { _, isExporting in if !isExporting { exportDocument = nil } }
    }

    private var snippetPanel: some View {
        HStack(spacing: 10) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(snippets) { item in
                        Button {
                            editing = item.id
                            title = item.title
                            command = item.command
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: item.title).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                                Text(verbatim: item.command).font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(PanelPalette.muted).lineLimit(1)
                            }.padding(6).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: editing == item.id ? PanelPalette.selected : .clear))
                            .accessibilityAddTraits(editing == item.id ? .isSelected : [])
                    }
                    if snippets.isEmpty {
                        Label("还没有命令片段", systemImage: "text.alignleft")
                            .font(.system(size: 11)).foregroundStyle(PanelPalette.muted).padding(8)
                    }
                }.padding(3)
            }.frame(minWidth: 82, idealWidth: 168, maxWidth: 194, maxHeight: .infinity)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            VStack(alignment: .leading, spacing: 6) {
                WorkbenchField(label: local("片段名称"), text: $title, placeholder: local("片段名称"))
                TextEditor(text: $command)
                    .font(.system(size: 11.5, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .frame(minHeight: 54, maxHeight: 84)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                    .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track) }
                Text("支持多行命令与 {{参数}} / {{参数=默认值}} 占位符。插入不会自动回车。")
                    .font(.system(size: 10)).foregroundStyle(PanelPalette.muted).lineLimit(2)
                Spacer(minLength: 0)
                HStack(spacing: 5) {
                    WorkbenchAction("新建", compact: true) { resetSnippet() }
                    WorkbenchAction("保存", compact: true) { saveSnippet() }.disabled(!validSnippet)
                    WorkbenchAction("删除", compact: true) { removeSnippet() }.disabled(editing == nil)
                    Spacer(minLength: 0)
                    WorkbenchAction("插入终端", primary: true, compact: true) {
                        triggerSnippetInsertion()
                    }.disabled(!validCommand || !active.contains(where: { $0.id == sessionID && $0.supportsCommandInsertion }))
                }
            }.frame(maxWidth: .infinity)
        }
    }

    private func targetName(_ tab: SessionTab, ordinal: Int) -> String {
        let layout = model.layout(in: windowID)
        let pane = layout.pane(containing: tab.id)
        let position = pane.map { layout.title(for: $0) } ?? ""
        return "\(tab.title) · \(position) #\(ordinal + 1)"
    }

    private var broadcastPanel: some View {
        let choices = Array(ssh.enumerated())
        let selected = choices.filter { targets.contains($0.element.id) }
        return VStack(alignment: .leading, spacing: 6) {
            if let draft = confirmation {
                ScrollView {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("将命令发送到所选 SSH 会话？").font(.system(size: 12, weight: .semibold))
                        ForEach(Array(draft.names.enumerated()), id: \.offset) { _, name in
                            Text(verbatim: name).font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                        }
                        Text(verbatim: draft.command).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    }.padding(7).frame(maxWidth: .infinity, alignment: .leading)
                }.background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                HStack(spacing: 6) {
                    Spacer()
                    WorkbenchAction("取消", compact: true) { confirmation = nil }
                    WorkbenchAction("发送并回车", primary: true, compact: true) {
                        performSafeDispatch(draft.command, to: draft.ids, submit: true)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    WorkbenchCheckbox("实时键盘同步广播模式（至少勾选 2 个会话）", isOn: $liveKeyboardSync, compact: true)
                        .onChange(of: liveKeyboardSync) { _, enabled in
                            model.setLiveBroadcastTargets(enabled ? targets : [], in: windowID)
                        }
                    Spacer(minLength: 0)
                    if model.liveBroadcastTargets[windowID]?.count ?? 0 >= 2 {
                        Text("实时同步开启中").font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Color(red: 0.98, green: 0.54, blue: 0.12))
                    }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(choices, id: \.element.id) { ordinal, tab in
                            let picked = targets.contains(tab.id)
                            let isProdTab = tab.profile.map {
                                EnvironmentContextStore.shared.effectiveTier(connectionID: $0.id, groupID: $0.groupID) == .prod
                            } ?? false
                            Button {
                                if picked { targets.remove(tab.id) } else { targets.insert(tab.id) }
                                if liveKeyboardSync {
                                    model.setLiveBroadcastTargets(targets, in: windowID)
                                }
                            } label: {
                                HStack(spacing: 7) {
                                    RoundedRectangle(cornerRadius: 3).strokeBorder(picked ? PanelPalette.accent : PanelPalette.muted.opacity(0.55))
                                        .background(picked ? PanelPalette.accent.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 3))
                                        .overlay { if picked { Image(systemName: "checkmark").font(.system(size: 8, weight: .bold)).foregroundStyle(PanelPalette.accent) } }
                                        .frame(width: 14, height: 14).accessibilityHidden(true)
                                    if isProdTab {
                                        EnvironmentBadge(tier: .prod, compact: true)
                                    }
                                    Text(verbatim: targetName(tab, ordinal: ordinal))
                                        .foregroundStyle(isProdTab ? EnvironmentTier.prod.color : PanelPalette.ink)
                                        .lineLimit(1)
                                    Spacer(minLength: 3)
                                    if let profile = tab.profile {
                                        Text(verbatim: profile.address).font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(PanelPalette.muted).lineLimit(1).truncationMode(.middle)
                                    }
                                }.padding(.horizontal, 7).frame(height: 24).contentShape(Rectangle())
                            }.buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: picked ? PanelPalette.selected : .clear))
                                .accessibilityAddTraits(picked ? .isSelected : [])
                        }
                        if choices.isEmpty { Text("本窗口没有已连接的 SSH 会话。").foregroundStyle(PanelPalette.muted).padding(7) }
                    }.padding(3)
                }.frame(maxHeight: .infinity).background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                HStack(spacing: 6) {
                    WorkbenchField(label: local("命令"), text: $broadcastCommand, placeholder: local("输入一行命令"),
                                   autofocus: isOpen, onSubmit: checkBroadcast)
                    WorkbenchAction("检查并发送", primary: true, compact: true, action: checkBroadcast)
                        .disabled(selected.isEmpty || !TerminalCommandText.accepts(broadcastCommand))
                }
                Text("已选择 \(selected.count) 个会话").font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                    .help("仅发送到本窗口勾选的已连接 SSH 会话。不会镜像键盘、密码或终端事件。")
            }
        }
    }

    private func checkBroadcast() {
        let selected = ssh.enumerated().filter { targets.contains($0.element.id) }
        guard !selected.isEmpty, TerminalCommandText.accepts(broadcastCommand) else { return }
        notice = nil
        confirmation = Broadcast(ids: Set(selected.map { $0.element.id }), names: selected.map { ordinal, tab in
            "\(targetName(tab, ordinal: ordinal)) · \(tab.profile?.address ?? "")"
        }, command: broadcastCommand)
    }

    private var recordingPanel: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            VStack(alignment: .leading, spacing: 8) {
                if let replay {
                    TerminalReplayView(recording: replay)
                    WorkbenchAction("关闭回放") { self.replay = nil }
                } else {
                    Text("录制只捕获终端输出，不会保存密码输入或连接配置。回放不会连接主机，也不会执行命令。")
                        .foregroundStyle(PanelPalette.muted)
                    if let session {
                        Text(verbatim: session.title).font(.headline)
                        let status = session.surface.recordingStatus
                        if status.isRecording {
                            Label("正在录制 · \(status.bytes) 字节", systemImage: "record.circle").foregroundStyle(PanelPalette.warning)
                            if status.truncated { Text("已达录制限制，额外输出未保留。").foregroundStyle(PanelPalette.warning) }
                            WorkbenchAction("停止录制") {
                                recording = session.surface.stopRecording()
                                model.objectWillChange.send()
                            }
                        } else {
                            WorkbenchAction("开始录制") { confirmingRecord = true }.disabled(!session.phase.allowsInput)
                        }
                    }
                    if let recording {
                        if recording.truncated { Text("已达录制限制，额外输出未保留。").foregroundStyle(PanelPalette.warning) }
                        HStack {
                            WorkbenchAction("回放录制") { replay = recording }.disabled(recording.frames.isEmpty)
                            WorkbenchAction("导出录制") {
                                Task {
                                    let data = await Task.detached { recording.encoded() }.value
                                    exportDocument = RecordingDocument(data: data)
                                    exporting = true
                                }
                            }.disabled(recording.frames.isEmpty)
                        }
                    }
                    WorkbenchAction("打开录制文件…") { opening = true }
                    Text("每次最多 8 MiB 或两小时。请在关闭此工具前导出要保留的录制。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
            }
        }
    }

    private var validCommand: Bool { TerminalCommandText.acceptsMultiline(command) }
    private var validSnippet: Bool {
        validCommand && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && title.utf8.count <= 192
    }

    private func triggerSnippetInsertion() {
        guard let sessionID else { return }
        let placeholders = TerminalSnippetTemplate.placeholders(in: command)
        if !placeholders.isEmpty {
            pendingParamFill = (title.isEmpty ? local("命令片段") : title, command, placeholders)
            return
        }
        performSafeDispatch(command, to: [sessionID], submit: false)
    }

    private func performSafeDispatch(_ text: String, to targetIDs: Set<UInt64>, submit: Bool) {
        let hitsProd = model.tabs.contains { tab in
            guard targetIDs.contains(tab.id), let profile = tab.profile else { return false }
            return EnvironmentContextStore.shared.effectiveTier(connectionID: profile.id, groupID: profile.groupID) == .prod
        }
        if hitsProd, let reason = ProductionSafetyGuard.classifySSHCommand(text, locale: locale) {
            pendingProdCommand = (text, reason, targetIDs, submit)
            return
        }
        let count = model.dispatchTerminalText(text, to: targetIDs, in: windowID, submit: submit)
        if submit {
            notice = local("已提交到 \(count) / \(targetIDs.count) 个会话；不代表命令执行成功。")
            if count > 0 { broadcastCommand = "" }
            confirmation = nil
        } else if count == 1 {
            model.focusTerminal(in: windowID)
        } else {
            notice = local("终端不可写，未发送。")
        }
    }

    private func resetSnippet() { editing = nil; title = ""; command = "" }
    private func saveSnippet() {
        guard validSnippet else { return }
        let item = TerminalSnippetItem(id: editing ?? UUID(), title: title, command: command)
        snippetStore.save(item)
        editing = item.id
    }
    private func removeSnippet() {
        guard let editing else { return }
        snippetStore.remove(id: editing)
        resetSnippet()
    }
    private func local(_ resource: LocalizedStringResource) -> String { WorkbenchLocalization.string(resource, locale: locale) }
}

private struct RecordingDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.data]
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { throw TerminalRecording.FormatError.invalid }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

private struct TerminalReplayView: View {
    let recording: TerminalRecording
    @State private var surface = TerminalSurface()
    @State private var playback: Task<Void, Never>?
    @State private var speed = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                WorkbenchAction("从头回放") { play() }
                WorkbenchAction("停止") { playback?.cancel(); playback = nil }.disabled(playback == nil)
                HStack(spacing: 2) {
                    ForEach([1, 4], id: \.self) { rate in
                        TerminalToolChoice(title: "\(rate)×", icon: "", selected: speed == rate) { speed = rate }
                    }
                }.accessibilityLabel("回放速度").disabled(playback != nil)
            }
            TerminalHost(terminal: surface.view, focused: false, onClipboard: nil, onFocus: {})
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onDisappear { playback?.cancel() }
    }

    private func play() {
        playback?.cancel()
        let destination = TerminalSurface()
        destination.view.acceptsShellInput = false
        surface = destination
        let speed = Double(speed)
        playback = Task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            destination.view.resize(cols: Int(recording.columns), rows: Int(recording.rows))
            let clock = ContinuousClock()
            let started = clock.now
            let offset = recording.frames.first?.time ?? 0
            for frame in recording.frames {
                do { try await clock.sleep(until: started.advanced(by: .milliseconds(Double(frame.time - offset) / speed))) }
                catch { return }
                guard !Task.isCancelled else { return }
                destination.feed(Array(frame.bytes))
            }
            playback = nil
        }
    }
}

private struct TerminalToolChoice: View {
    let title: String
    let icon: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if !icon.isEmpty { Image(systemName: icon).accessibilityHidden(true) }
                Text(verbatim: title).lineLimit(1)
            }.font(.system(size: 11, weight: selected ? .semibold : .medium))
                .padding(.horizontal, 7).frame(height: 24)
                .overlay(alignment: .bottom) {
                    if selected { Capsule().fill(PanelPalette.accent).frame(height: 2).padding(.horizontal, 6).allowsHitTesting(false) }
                }.contentShape(Rectangle())
        }.buttonStyle(WorkbenchButton(ink: selected ? PanelPalette.ink : PanelPalette.muted, fill: selected ? PanelPalette.selected : .clear))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
