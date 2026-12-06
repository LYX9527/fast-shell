import SwiftUI

@MainActor
struct ForwardingPanel: View {
    @ObservedObject var model: WorkspaceModel
    let session: UInt64
    let profile: ConnectionProfile
    let visible: Bool

    @Environment(\.openURL) private var openURL
    @Environment(\.locale) private var locale
    @State private var editor: ForwardDraft?
    @State private var presets: [ForwardPreset] = []
    @State private var deletion: ForwardPreset?
    @State private var feedback: String?

    private var connected: Bool { model.hasRemoteSession(session) }
    private var rules: [LiveForward] { model.liveForwards[session] ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Text("SSH 端口转发").font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button { editor = ForwardDraft() } label: { Label("新增", systemImage: "plus") }
                    .controlSize(.small).disabled(!connected)
            }
            if connected {
                if rules.isEmpty { Text("没有运行中的转发").foregroundStyle(PanelPalette.muted) }
                ForEach(rules) { rule in ruleRow(rule) }
            } else {
                Text("连接 SSH 后才能启动转发。").foregroundStyle(PanelPalette.muted)
            }
            if !presets.isEmpty {
                Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true)
                Text("已保存的模板").font(.system(size: 11, weight: .semibold)).accessibilityAddTraits(.isHeader)
                ForEach(presets) { preset in presetRow(preset) }
            }
            if let feedback { Label(feedback, systemImage: "exclamationmark.circle").foregroundStyle(PanelPalette.warning) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.system(size: 11))
        .foregroundStyle(PanelPalette.ink)
        .task { await reloadPresets() }
        .task(id: visible) {
            guard visible else { return }
            while !Task.isCancelled {
                model.refreshForwards(session)
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
        .sheet(item: $editor) { draft in
            ForwardEditor(draft: draft, target: profile.name, start: { settings, mode in
                try model.startForward(session, ipv6: settings.ipv6, localPort: settings.localPort,
                                       remotePort: settings.remotePort, label: settings.name.isEmpty ? nil : settings.name, mode: mode)
            }, save: { settings in
                try await model.store.saveForwardPreset(settings, for: profile.id)
            })
        }
        .onChange(of: editor?.id) { _, value in
            if value == nil { Task { await reloadPresets() } }
        }
        .alert("删除转发模板？", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
               presenting: deletion) { preset in
            Button("删除", role: .destructive) { Task { await remove(preset) } }
            Button("取消", role: .cancel) {}
        } message: { preset in
            Text("删除「\(preset.name)」不会停止已运行的转发。")
        }
    }

    private func ruleRow(_ rule: LiveForward) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let label = rule.label { Text(verbatim: label).fontWeight(.medium).lineLimit(1) }
            switch rule.mode {
            case .local:
                HStack(spacing: 6) {
                    address("本机", rule.localAddress)
                    Spacer(minLength: 0)
                    WorkbenchAction("浏览器打开", compact: true) { openInBrowser(rule.id) }
                        .fixedSize()
                        .disabled(rule.browserURL == nil)
                        .help("在默认浏览器中打开 http://\(rule.localAddress)")
                        .accessibilityLabel("在浏览器打开 \(rule.localAddress)")
                }
                HStack(spacing: 6) {
                    Text("目标").foregroundStyle(PanelPalette.muted)
                    Text(verbatim: profile.name).lineLimit(1).help(profile.name)
                    Spacer(minLength: 0)
                    address("远端端口", String(rule.remotePort)).fixedSize()
                }
            case .remote:
                if rule.remotePort > 0 { address("远端监听", rule.remoteAddress) }
                address("本机目标", rule.localAddress)
            case .dynamic:
                address("SOCKS5 代理", rule.localAddress)
            }
            HStack(spacing: 4) {
                if rule.stopping {
                    Label("正在停止", systemImage: "hourglass").foregroundStyle(PanelPalette.muted)
                } else if rule.mode == .remote && rule.remotePort == 0 {
                    if rule.lastError == 0 {
                        Label("等待 SSH 服务器确认", systemImage: "hourglass").foregroundStyle(PanelPalette.muted)
                    }
                } else {
                    Label("监听中 · \(rule.connections) 个连接", systemImage: "circle.fill")
                        .labelStyle(.titleAndIcon).foregroundStyle(PanelPalette.good)
                }
                Spacer(minLength: 0)
                WorkbenchAction("停止", compact: true) {
                    do { try model.stopForward(session, rule.id); feedback = nil }
                    catch { feedback = error.localizedDescription }
                }.disabled(rule.stopping)
                    .accessibilityLabel("停止 \(rule.localAddress) 的转发")
            }
            if let message = forwardError(rule.lastError, mode: rule.mode) {
                Label(message, systemImage: "exclamationmark.circle")
                    .foregroundStyle(PanelPalette.warning).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(7)
        .background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 5))
        .accessibilityElement(children: .contain)
    }

    private func address(_ label: LocalizedStringKey, _ endpoint: String) -> some View {
        HStack(spacing: 5) {
            Text(label).foregroundStyle(PanelPalette.muted)
            Text(verbatim: endpoint).monospaced().lineLimit(1).truncationMode(.middle).help(endpoint)
        }
    }

    private func openInBrowser(_ id: LiveForward.ID) {
        model.refreshForwards(session)
        guard connected, let url = rules.first(where: { $0.id == id })?.browserURL else {
            feedback = WorkbenchLocalization.string("此转发已停止，无法打开本机端口。", locale: locale)
            return
        }
        feedback = nil
        openURL(url) { accepted in
            if !accepted { feedback = WorkbenchLocalization.string("无法用默认浏览器打开本机端口。", locale: locale) }
        }
    }

    private func presetRow(_ preset: ForwardPreset) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: preset.name).lineLimit(1).help(preset.name)
            Spacer(minLength: 0)
            WorkbenchAction("填入", compact: true) { editor = ForwardDraft(preset) }.disabled(!connected)
                .accessibilityLabel("填入模板 \(preset.name)")
            Button { deletion = preset } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless).help("删除模板")
                .accessibilityLabel("删除模板 \(preset.name)")
        }.controlSize(.small)
    }

    private func reloadPresets() async {
        do { presets = try await model.store.forwardPresets(for: profile.id) }
        catch { feedback = WorkbenchLocalization.string("无法读取本机转发模板。", locale: locale) }
    }

    private func remove(_ preset: ForwardPreset) async {
        do {
            try await model.store.removeForwardPreset(preset.id, for: profile.id)
            feedback = nil
            await reloadPresets()
        } catch { feedback = error.localizedDescription }
    }

    private func forwardError(_ code: Int32, mode: ForwardMode) -> LocalizedStringKey? {
        switch code {
        case 0: nil
        case 1 where mode == .remote: "无法连接本机目标端口。请检查本机服务是否运行。"
        case 1: "无法连接远端端口。请检查服务是否运行及 SSH 转发权限。"
        case 2: "上次打开目标超时。"
        case 3: "上次连接因空闲超时或 I/O 错误关闭。"
        case 4: "本机监听出现错误。"
        case 5: "SSH 服务器拒绝远端监听。请检查转发权限或更换端口。"
        default: "上次转发连接失败。"
        }
    }
}

private struct ForwardDraft: Identifiable {
    var id = UUID()
    var name = ""
    var mode: ForwardMode = .local
    var ipv6 = false
    var localPort = ""
    var remotePort = ""
    private(set) var usedCustomHost = false

    init() {}
    init(_ preset: ForwardPreset) {
        id = preset.id
        name = preset.name
        ipv6 = preset.ipv6
        localPort = preset.localPort == 0 ? "" : String(preset.localPort)
        remotePort = String(preset.remotePort)
        usedCustomHost = preset.host.lowercased() != ForwardPreset.sessionHost
    }

    var validated: ForwardPreset? {
        let localText = localPort.trimmingCharacters(in: .whitespaces)
        let remoteText = remotePort.trimmingCharacters(in: .whitespaces)
        guard let local = localText.isEmpty ? 0 : Self.port(localText),
              mode != .remote || local > 0 else { return nil }
        let remote: UInt16
        switch mode {
        case .dynamic: remote = 0
        case .remote:
            guard let port = remoteText.isEmpty ? 0 : Self.port(remoteText) else { return nil }
            remote = port
        case .local:
            guard let port = Self.port(remoteText), port > 0 else { return nil }
            remote = port
        }
        return ForwardPreset(id: id, name: name.trimmingCharacters(in: .whitespacesAndNewlines), ipv6: ipv6,
                             localPort: local, host: ForwardPreset.sessionHost, remotePort: remote)
    }

    private static func port(_ text: String) -> UInt16? {
        guard text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return UInt16(text)
    }
}

@MainActor
private struct ForwardEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State var draft: ForwardDraft
    let target: String
    let start: (ForwardPreset, ForwardMode) throws -> LiveForward
    let save: (ForwardPreset) async throws -> Void
    @State private var busy = false
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("SSH 端口转发").font(.headline)
            Picker("转发类型", selection: $draft.mode) {
                Text("本地 (-L)").tag(ForwardMode.local)
                Text("远端 (-R)").tag(ForwardMode.remote)
                Text("动态 (-D)").tag(ForwardMode.dynamic)
            }.pickerStyle(.segmented).disabled(busy)
            Label {
                Text("目标：\(target)").lineLimit(1).help(target)
            } icon: {
                Image(systemName: "server.rack").foregroundStyle(PanelPalette.accent)
            }
            .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                if draft.mode != .dynamic {
                    GridRow {
                        Text(draft.mode == .remote ? "远端监听端口" as LocalizedStringKey : "远端端口")
                        WorkbenchField(label: draft.mode == .remote
                                       ? WorkbenchLocalization.string("远端监听端口", locale: locale)
                                       : WorkbenchLocalization.string("远端端口", locale: locale),
                                       text: $draft.remotePort, placeholder: draft.mode == .remote
                                       ? WorkbenchLocalization.string("留空自动分配", locale: locale) : "1–65535", autofocus: true)
                    }
                }
                GridRow {
                    Text(draft.mode == .remote ? "回环地址族" as LocalizedStringKey : "本机地址")
                    WorkbenchDropdown(draft.mode == .remote ? WorkbenchLocalization.string("回环地址族", locale: locale)
                                      : WorkbenchLocalization.string("本机地址", locale: locale),
                                      selection: $draft.ipv6, choices: [(false, "127.0.0.1"), (true, "::1")])
                }
                GridRow {
                    Text(draft.mode == .remote ? "本机目标端口" as LocalizedStringKey : "本机端口")
                    WorkbenchField(label: draft.mode == .remote ? WorkbenchLocalization.string("本机目标端口", locale: locale)
                                   : WorkbenchLocalization.string("本机端口", locale: locale), text: $draft.localPort,
                                   placeholder: draft.mode == .remote ? "1–65535" : WorkbenchLocalization.string("留空自动分配", locale: locale))
                }
                if draft.mode == .local {
                    GridRow {
                        Text("模板名称")
                        WorkbenchField(label: WorkbenchLocalization.string("模板名称", locale: locale), text: $draft.name,
                                       placeholder: WorkbenchLocalization.string("可选，仅保存模板时需要", locale: locale))
                    }
                }
            }.font(.system(size: 12)).disabled(busy)
            if draft.usedCustomHost {
                Text("此旧模板只填入端口设置，不沿用原目标地址。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Label(safetyNote, systemImage: "info.circle")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted).fixedSize(horizontal: false, vertical: true)
            if let errorText {
                Label(errorText, systemImage: "exclamationmark.circle").foregroundStyle(PanelPalette.warning)
            }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                if draft.mode == .local {
                    WorkbenchAction("保存模板") { submit(saveOnly: true) }
                        .disabled(busy || draft.validated?.name.isEmpty != false)
                        .help("仅保存配置，不启动监听。")
                }
                WorkbenchAction("启动转发", primary: true) { submit(saveOnly: false) }.disabled(busy || draft.validated == nil)
            }
        }
        .padding(16).frame(width: 400)
        .foregroundStyle(PanelPalette.ink).background(PanelPalette.surface)
        .interactiveDismissDisabled(busy)
    }

    private var safetyNote: LocalizedStringKey {
        switch draft.mode {
        case .local: "端口只在本机回环监听。同一台 Mac 上的其他进程也能访问，远端服务仍需鉴权。"
        case .remote: "只请求在远端回环监听，但 SSH 服务器可以扩大监听范围。请仅在受信任的服务器上转发有鉴权的本机服务。"
        case .dynamic: "无鉴权的 SOCKS5 仅在本机回环监听。其他本机进程可通过 SSH 服务器访问目标；仅支持 TCP。"
        }
    }

    private func submit(saveOnly: Bool) {
        guard !busy, !saveOnly || draft.mode == .local, let settings = draft.validated else { return }
        if saveOnly {
            busy = true
            Task {
                defer { busy = false }
                do { try await save(settings); dismiss() }
                catch { errorText = error.localizedDescription }
            }
        } else {
            do { _ = try start(settings, draft.mode); dismiss() }
            catch { errorText = error.localizedDescription }
        }
    }
}
