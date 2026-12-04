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
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @AppStorage("workbench.terminal.snippets.v1") private var snippetsData = Data()
    @State private var section: Section = .snippets
    @State private var title = ""
    @State private var command = ""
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

    private enum Section { case snippets, broadcast, recording }
    private struct Broadcast {
        let ids: Set<UInt64>
        let names: [String]
        let command: String
    }

    private var active: [SessionTab] { model.tabs(in: windowID).filter { $0.phase.allowsInput && $0.shellOpened } }
    private var session: SessionTab? { model.tabs(in: windowID).first { $0.id == sessionID } }
    private var ssh: [SessionTab] { active.filter { $0.profile != nil } }
    private var snippets: [TerminalSnippet] {
        guard snippetsData.count <= 512 * 1024 else { return [] }
        return (try? JSONDecoder().decode([TerminalSnippet].self, from: snippetsData)) ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("终端工具").font(.headline)
                Spacer()
                WorkbenchAction("关闭", shortcut: .cancelAction) { dismiss() }
            }
            Picker("终端工具", selection: $section) {
                Text("命令片段").tag(Section.snippets)
                Text("广播输入").tag(Section.broadcast)
                Text("录制与回放").tag(Section.recording)
            }.pickerStyle(.segmented).labelsHidden()
            PanelRule()
            Group {
                switch section {
                case .snippets: snippetPanel
                case .broadcast: broadcastPanel
                case .recording: recordingPanel
                }
            }.frame(maxHeight: .infinity, alignment: .topLeading)
            if let notice { Text(verbatim: notice).font(.system(size: 11)).foregroundStyle(PanelPalette.accent) }
        }
        .padding(14).frame(width: 570, height: 415)
        .font(.system(size: 12)).background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .onAppear { if session?.surface.recordingStatus.isRecording == true { section = .recording } }
        .onChange(of: section) { notice = nil }
        .alert("将命令发送到所选 SSH 会话？", isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
               presenting: confirmation) { draft in
            Button("发送并回车") {
                let count = model.dispatchTerminalText(draft.command, to: draft.ids, in: windowID, submit: true)
                notice = local("已提交到 \(count) / \(draft.ids.count) 个会话；不代表命令执行成功。")
                confirmation = nil
            }
            Button("取消", role: .cancel) {}
        } message: { draft in
            Text(verbatim: draft.names.joined(separator: " · ") + "\n\n" + draft.command)
        }
        .alert("开始录制终端输出？", isPresented: $confirmingRecord) {
            Button("开始录制") {
                guard let session, session.phase.allowsInput else { return }
                guard !model.tabs.contains(where: { $0.surface.recordingStatus.isRecording }) else {
                    notice = local("另一个会话正在录制，请先停止它。")
                    return
                }
                session.surface.startRecording()
                model.objectWillChange.send()
                recording = nil
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("从现在开始录制，不包含已有屏幕内容。输出可能含回显的命令或敏感数据；只有手动导出才会写入文件。")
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
        VStack(alignment: .leading, spacing: 8) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(snippets) { item in
                        Button {
                            editing = item.id
                            title = item.title
                            command = item.command
                        } label: {
                            HStack {
                                Text(verbatim: item.title).lineLimit(1)
                                Spacer()
                                Text(verbatim: item.command).font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(PanelPalette.muted).lineLimit(1)
                            }.padding(6).contentShape(Rectangle())
                        }.buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: editing == item.id ? PanelPalette.selected : .clear))
                    }
                }.padding(3)
            }.frame(maxHeight: .infinity)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
            WorkbenchField(label: local("片段名称"), text: $title, placeholder: local("片段名称"))
            WorkbenchField(label: local("命令"), text: $command, placeholder: local("输入一行命令"))
            Text("片段保存在本机，不要保存密码、令牌或私钥。插入不会自动回车。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            HStack {
                WorkbenchAction("新建") { resetSnippet() }
                WorkbenchAction("保存") { saveSnippet() }.disabled(!validSnippet)
                WorkbenchAction("删除") { removeSnippet() }.disabled(editing == nil)
                Spacer()
                WorkbenchAction("插入终端") {
                    guard let sessionID else { return }
                    if model.dispatchTerminalText(command, to: [sessionID], in: windowID, submit: false) == 1 { dismiss() }
                    else { notice = local("终端不可写，未发送。") }
                }.disabled(!validCommand || !active.contains(where: { $0.id == sessionID }))
            }
        }
    }

    private var broadcastPanel: some View {
        let selected = ssh.filter { targets.contains($0.id) }
        return VStack(alignment: .leading, spacing: 8) {
            Text("仅发送到本窗口勾选的已连接 SSH 会话。不会镜像键盘、密码或终端事件。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(ssh) { tab in
                        Toggle(isOn: Binding(get: { targets.contains(tab.id) }, set: {
                            if $0 { targets.insert(tab.id) } else { targets.remove(tab.id) }
                        })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: tab.title).lineLimit(1)
                                if let profile = tab.profile { Text(verbatim: profile.address).font(.caption).foregroundStyle(PanelPalette.muted) }
                            }
                        }
                    }
                    if ssh.isEmpty { Text("本窗口没有已连接的 SSH 会话。").foregroundStyle(PanelPalette.muted) }
                }.padding(8)
            }.frame(maxHeight: .infinity)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
            WorkbenchField(label: local("命令"), text: $command, placeholder: local("输入一行命令"))
            HStack {
                Text("已选择 \(selected.count) 个会话").foregroundStyle(PanelPalette.muted)
                Spacer()
                WorkbenchAction("检查并发送", primary: true) {
                    confirmation = Broadcast(ids: Set(selected.map(\.id)), names: selected.map {
                        if let profile = $0.profile { return "\($0.title) · \(profile.address)" }
                        return $0.title
                    }, command: command)
                }.disabled(selected.isEmpty || !validCommand)
            }
        }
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

    private var validCommand: Bool { TerminalCommandText.accepts(command) }
    private var validSnippet: Bool {
        validCommand && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && title.utf8.count <= 192
            && (editing != nil || snippets.count < 48)
    }

    private func resetSnippet() { editing = nil; title = ""; command = "" }
    private func saveSnippet() {
        guard validSnippet else { return }
        let item = TerminalSnippet(id: editing ?? UUID(), title: title, command: command)
        var items = snippets
        if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = item }
        else { items.append(item) }
        if let encoded = try? JSONEncoder().encode(items) { snippetsData = encoded; editing = item.id }
    }
    private func removeSnippet() {
        guard let editing, let encoded = try? JSONEncoder().encode(snippets.filter { $0.id != editing }) else { return }
        snippetsData = encoded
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
                Picker("回放速度", selection: $speed) {
                    Text(verbatim: "1×").tag(1)
                    Text(verbatim: "4×").tag(4)
                }.pickerStyle(.segmented).frame(width: 98).disabled(playback != nil)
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
