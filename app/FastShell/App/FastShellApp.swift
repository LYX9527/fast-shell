import AppKit
import SwiftUI
import WorkbenchUI

@MainActor
final class WorkbenchContentRouter: ObservableObject {
    struct CloseRequest: Equatable {
        let page: WorkbenchContent
        let id = UUID()
    }

    @Published private(set) var closeRequest: CloseRequest?
    let services = ServiceWorkbenchTabs()
    let apiTabs = APITabs()
    let toasts = WorkbenchToastCenter()
    private let areas = NSMapTable<NSString, NSView>(keyOptions: .strongMemory, valueOptions: .weakMemory)

    func close(_ page: WorkbenchContent) { closeRequest = CloseRequest(page: page) }

    func register(_ view: NSView, in pane: SessionPane) {
        areas.setObject(view, forKey: pane.rawValue as NSString)
    }

    func pane(containing responder: NSResponder?, in window: NSWindow) -> SessionPane? {
        let field = responder as? NSTextView
        let owner = (field?.isFieldEditor == true ? field?.delegate as? NSView : nil) ?? responder as? NSView
        guard let owner, owner.window === window, !owner.isHiddenOrHasHiddenAncestor else { return nil }
        let rect = owner.convert(owner.bounds, to: nil)
        let center = NSPoint(x: rect.midX, y: rect.midY)
        return SessionPane.allCases.first { pane in
            guard let area = areas.object(forKey: pane.rawValue as NSString),
                  area.window === window, !area.isHiddenOrHasHiddenAncestor else { return false }
            let frame = area.convert(area.bounds, to: nil)
            return frame.width >= rect.width && frame.height >= rect.height && frame.contains(center)
        }
    }
}

@MainActor
final class FastShellAppDelegate: NSObject, NSApplicationDelegate {
    weak var workspace: WorkspaceModel?
    private struct Registration {
        let id: UUID
        weak var content: WorkbenchContentRouter?
    }
    private var windows: [ObjectIdentifier: Registration] = [:]
    private var retiringServices: [UUID: Task<Void, Never>] = [:]
    private var keyMonitor: Any?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        if let app = notification.object as? NSApplication { WorkbenchAppearanceStore.shared.apply(to: app) }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(windowWillClose(_:)),
                           name: NSWindow.willCloseNotification, object: nil)
        center.addObserver(self, selector: #selector(windowDidBecomeKey(_:)),
                           name: NSWindow.didBecomeKeyNotification, object: nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        LocalDiagnostics.note(.runtime(component: .app, phase: .launch, outcome: .succeeded))
        if let icon = FastShellBrand.icon { NSApp.applicationIconImage = icon }
        let updater = AppUpdateCoordinator.shared
        updater.deliverReminder = { [weak self] release in
            guard let window = NSApp.keyWindow, window.attachedSheet == nil,
                  let content = self?.windows[ObjectIdentifier(window)]?.content else { return false }
            let text = WorkbenchLocalization.string("FastShell \(release.version.text) 可用")
            content.toasts.show(.init(text: text, icon: "arrow.down.circle"))
            return true
        }
        updater.start()
        Task.detached(priority: .utility) { LocalPasswordKey.migrateLegacyCatalogs() }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.routeKey(event) ?? false }
            return consumed ? nil : event
        }
    }

    private func routeKey(_ event: NSEvent) -> Bool {
        guard let window = NSApp.keyWindow, event.window === window, window.attachedSheet == nil,
              let workspace, let registration = windows[ObjectIdentifier(window)] else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .shift, .control])
        let close = modifiers == .command && event.charactersIgnoringModifiers?.lowercased() == "w"
        let id = registration.id
        // AppKit keyboard traversal can focus a terminal without a mouse click.
        let layout = workspace.layout(in: id)
        if let terminal = window.firstResponder as? ShellTerminalView,
           let tab = workspace.tabs(in: id).first(where: { $0.surface.view === terminal }),
           let pane = layout.pane(showing: tab.id), layout.content(in: pane) == .terminal {
            workspace.focus(pane, in: id)
        } else if let pane = registration.content?.pane(containing: window.firstResponder, in: window) {
            workspace.focus(pane, in: id)
        }
        let page = workspace.layout(in: id).selectedContent
        if page != .terminal {
            if case let .rdp(profileID) = page, modifiers == [.control, .command],
               event.charactersIgnoringModifiers?.lowercased() == "f",
               let rdp = workspace.rdpSession(profileID, in: id), rdp.phase == .active {
                if !event.isARepeat { rdp.toggleFullScreen() }
                return true
            }
            if close { registration.content?.close(page); return true }
            return false
        }
        if let terminal = window.firstResponder as? ShellTerminalView,
           workspace.selected(in: id)?.surface.view === terminal, terminal.consumeReconnectKey(event) {
            return true
        }
        guard close else { return false }
        // Cmd-W closes the focused tab, never an unrelated split pane or background tab.
        guard let tab = workspace.selected(in: id) else { return workspace.layout(in: id).tabCount > 0 }
        workspace.close(tab.id)
        workspace.focusTerminal(in: id)
        return true
    }

    func register(_ window: NSWindow, id: UUID, content: WorkbenchContentRouter) {
        window.tabbingMode = .disallowed
        windows[ObjectIdentifier(window)] = Registration(id: id, content: content)
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let registration = windows.removeValue(forKey: ObjectIdentifier(window)) else { return }
        registration.content?.apiTabs.closeAll()
        if let pending = registration.content?.services.closeAll(), !pending.isEmpty {
            let id = registration.id
            retiringServices[id] = Task { [weak self] in
                for task in pending { await task.value }
                self?.retiringServices.removeValue(forKey: id)
            }
        }
        workspace?.closeWindow(registration.id)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let updater = AppUpdateCoordinator.shared
        if updater.isReplacingApplication { return .terminateCancel }
        if updater.deferTerminationWhileStaging({ [weak self] in
            guard let self else { sender.reply(toApplicationShouldTerminate: true); return }
            let reply = self.terminateWorkspaces(sender)
            if reply != .terminateLater { sender.reply(toApplicationShouldTerminate: reply == .terminateNow) }
        }) { return .terminateLater }
        return terminateWorkspaces(sender)
    }

    private func terminateWorkspaces(_ sender: NSApplication) -> NSApplication.TerminateReply {
        workspace?.closeAllConnections()
        let network = windows.values.flatMap { $0.content?.services.closeAll() ?? [] } + Array(retiringServices.values)
        let finish = {
            if network.isEmpty {
                RDPWorkers.shared.whenIdle { sender.reply(toApplicationShouldTerminate: true) }
            } else {
                Task { @MainActor in
                    for task in network { await task.value }
                    RDPWorkers.shared.whenIdle { sender.reply(toApplicationShouldTerminate: true) }
                }
            }
        }
        if workspace?.beginShutdown(finish) == true { return .terminateLater }
        guard RDPWorkers.shared.hasPending || !network.isEmpty else { return .terminateNow }
        finish()
        return .terminateLater
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        AppUpdateCoordinator.shared.becameActive()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        AppUpdateCoordinator.shared.becameActive()
    }

    func applicationWillTerminate(_ notification: Notification) {
        MCPGatewayStore.shared.stopBridge()
        AppUpdateCoordinator.shared.stop()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        NotificationCenter.default.removeObserver(self)
    }
}

private struct WorkbenchWindowAnchor: NSViewRepresentable {
    let onAttach: (NSWindow) -> Void

    final class Anchor: NSView {
        var onAttach: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onAttach?(window) }
        }
    }

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.onAttach = onAttach
        return view
    }

    func updateNSView(_ view: Anchor, context: Context) { view.onAttach = onAttach }
}

private struct WorkbenchRoot: View {
    @ObservedObject var workspace: WorkspaceModel
    let delegate: FastShellAppDelegate
    @State private var windowID: UUID
    @StateObject private var content = WorkbenchContentRouter()
    @StateObject private var connections: WorkbenchWindowConnections

    init(workspace: WorkspaceModel, delegate: FastShellAppDelegate, windowID: UUID) {
        self.workspace = workspace
        self.delegate = delegate
        // SwiftUI can re-evaluate the scene's default value while the existing window is alive.
        // Keep its original registration and pane identity for that window's lifetime.
        _windowID = State(initialValue: windowID)
        _connections = StateObject(wrappedValue: workspace.connectionSessions(in: windowID))
    }

    var body: some View {
        WorkbenchView(model: workspace, windowID: windowID, content: content, connections: connections)
            .focusedSceneValue(\.workbenchWindow, windowID)
            .background(WorkbenchWindowAnchor {
                workspace.attachTransferWindow($0, id: windowID)
                connections.attachWindow($0)
                delegate.register($0, id: windowID, content: content)
            })
            .onAppear {
                delegate.workspace = workspace
                workspace.registerContentRouter(content, for: windowID)
                workspace.showWindow(windowID)
            }
    }
}

private struct WorkbenchWindowFocus: FocusedValueKey { typealias Value = UUID }

enum TerminalToolsAction { case tools, newConnection, commandPalette }
private struct TerminalToolsFocus: FocusedValueKey { typealias Value = (TerminalToolsAction) -> Void }

extension FocusedValues {
    var terminalToolsAction: ((TerminalToolsAction) -> Void)? {
        get { self[TerminalToolsFocus.self] }
        set { self[TerminalToolsFocus.self] = newValue }
    }
}

private extension FocusedValues {
    var workbenchWindow: UUID? {
        get { self[WorkbenchWindowFocus.self] }
        set { self[WorkbenchWindowFocus.self] = newValue }
    }
}

extension WorkspaceModel {
    func focusWorkbenchPane(in windowID: UUID) {
        clearWorkbenchResponder()
        focusTerminal(in: windowID)
    }

    func clearWorkbenchResponder() {
        if let window = NSApp.keyWindow, window.attachedSheet == nil { _ = window.makeFirstResponder(nil) }
    }

    func focusTerminal(in windowID: UUID) {
        guard layout(in: windowID).selectedContent == .terminal,
              let window = NSApp.keyWindow, window.attachedSheet == nil else { return }
        if let terminal = selected(in: windowID)?.surface.view, terminal.window === window {
            if window.firstResponder !== terminal { _ = window.makeFirstResponder(terminal) }
        } else if let terminal = window.firstResponder as? ShellTerminalView,
                  tabs(in: windowID).contains(where: { $0.surface.view === terminal }) {
            // An empty pane or SSH setup must not leave the other shell receiving keys.
            _ = window.makeFirstResponder(nil)
        }
    }
}

private struct WorkbenchCommands: Commands {
    @ObservedObject var workspace: WorkspaceModel
    @ObservedObject var settings: TerminalSettingsStore
    @ObservedObject private var updater = AppUpdateCoordinator.shared
    @FocusedValue(\.workbenchWindow) private var windowID
    @FocusedValue(\.terminalToolsAction) private var terminalToolsAction
    @Environment(\.openWindow) private var openWindow

    private func focus(_ pane: SessionPane) {
        guard let windowID else { return }
        workspace.focus(pane, in: windowID)
        workspace.focusWorkbenchPane(in: windowID)
    }

    private func label(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, language: settings.current.language)
    }

    private func shortcut(_ binding: WorkbenchBinding) -> KeyboardShortcut? {
        settings.current.shortcut(for: binding)?.keyboardShortcut
    }

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button(label("关于 FastShell"), action: FastShellBrand.showAbout)
            Button(label("检查更新…")) {
                TerminalSettingsWindow.show(settings, section: .updates)
                updater.refresh()
            }
            Toggle(label("自动检查更新"), isOn: $updater.automaticChecks)
        }
        CommandGroup(replacing: .appSettings) {
            Button(label("设置…")) { TerminalSettingsWindow.show(settings) }
                .keyboardShortcut(",", modifiers: .command)
        }
        CommandGroup(replacing: .newItem) {
            Button(label("新建窗口")) { openWindow(id: FastShellApp.workbenchScene, value: UUID()) }
                .keyboardShortcut(shortcut(.newWindow))
                .disabled(!workspace.controlsEnabled)
            Button(label("新建本地终端")) {
                if let windowID {
                    workspace.showContent(.terminal, in: windowID)
                    workspace.focusWorkbenchPane(in: windowID)
                    workspace.openLocal(in: windowID)
                }
            }
            .keyboardShortcut(shortcut(.newLocalTerminal))
            .disabled(windowID == nil || !workspace.controlsEnabled)
            Button(label("新建连接…")) { terminalToolsAction?(.newConnection) }
                .disabled(terminalToolsAction == nil || !workspace.controlsEnabled)
            Divider()
            Button(label("全局命令面板…")) { terminalToolsAction?(.commandPalette) }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(terminalToolsAction == nil)
        }
        CommandMenu(label("会话")) {
            let layout = windowID.map { workspace.layout(in: $0) }
            let selected = windowID.flatMap { workspace.selected(in: $0) }
            let tabCount = layout?.tabCount ?? 0
            let canOpenTerminalTools = layout?.selectedContent == .terminal && selected?.isConnectedRemoteTerminal == true
            if canOpenTerminalTools {
                Button(label("终端工具…")) { terminalToolsAction?(.tools) }
                    .disabled(terminalToolsAction == nil)
            }
            Menu(label("命令导航")) {
                Button(label("跳到上一条命令")) { selected?.surface.jumpToPrompt(previous: true) }
                Button(label("跳到下一条命令")) { selected?.surface.jumpToPrompt(previous: false) }
                Button(label("选择当前命令输出")) { selected?.surface.selectCommandOutput() }
            }.disabled(layout?.selectedContent != .terminal || selected?.shellOpened != true)
            Divider()
            Button(label("在当前终端查找")) {
                if let windowID { workspace.selected(in: windowID)?.surface.showFind() }
            }
            .keyboardShortcut(shortcut(.findInTerminal))
            .disabled(layout?.selectedContent != .terminal || selected?.shellOpened != true)
            Button(label(layout?.isHorizontalSplit == true ? "合并左右窗格" : "左右分屏")) {
                if let windowID {
                    workspace.toggleSplit(in: windowID)
                    workspace.focusTerminal(in: windowID)
                }
            }
            .keyboardShortcut(shortcut(.toggleSplit))
            .disabled(windowID == nil || !workspace.controlsEnabled)
            Button(label(layout?.isVerticalSplit == true ? "合并上下窗格" : "上下分屏")) {
                if let windowID {
                    workspace.toggleVerticalSplit(in: windowID)
                    workspace.focusTerminal(in: windowID)
                }
            }
            .disabled(windowID == nil || !workspace.controlsEnabled)
            Button(label(layout?.isVerticalSplit == true ? "聚焦上侧窗格" : "聚焦左侧窗格")) { focus(.left) }
                .keyboardShortcut(shortcut(.focusLeft))
                .disabled(layout?.isSplit != true || !workspace.controlsEnabled)
            Button(label(layout?.isVerticalSplit == true ? "聚焦下侧窗格" : "聚焦右侧窗格")) { focus(.right) }
                .keyboardShortcut(shortcut(.focusRight))
                .disabled(layout?.isSplit != true || !workspace.controlsEnabled)
            Divider()
            ForEach(1...9, id: \.self) { number in
                Button(label("切换到第 \(number) 个标签")) {
                    if let windowID {
                        workspace.select(number: number, in: windowID)
                        workspace.focusWorkbenchPane(in: windowID)
                    }
                }
                .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
                .disabled(tabCount < number)
            }
        }
    }
}

@main
@MainActor
struct FastShellApp: App {
    nonisolated static let workbenchScene = "workbench"
    @NSApplicationDelegateAdaptor(FastShellAppDelegate.self) private var delegate
    @StateObject private var workspace: WorkspaceModel
    @StateObject private var databases = DatabaseWorkbenchModel()
    @StateObject private var vectorDBs = VectorDBWorkbenchModel()
    @ObservedObject private var settings: TerminalSettingsStore

    init() {
        Self.migrateLegacyPreferencesIfNeeded()
        _workspace = StateObject(wrappedValue: WorkspaceModel(preferences: .standard))
        settings = TerminalSettingsStore.shared
    }

    private static func migrateLegacyPreferencesIfNeeded() {
        let migrationFlag = "fastshell.migrated-legacy-defaults.v1"
        let standard = UserDefaults.standard
        guard !standard.bool(forKey: migrationFlag) else { return }
        defer { standard.set(true, forKey: migrationFlag) }
        guard Bundle.main.bundleIdentifier != "com.fastshell.workbench",
              let legacy = UserDefaults(suiteName: "com.fastshell.workbench") else { return }
        let legacyValues = legacy.persistentDomain(forName: "com.fastshell.workbench") ?? [:]
        for (key, value) in legacyValues where standard.object(forKey: key) == nil {
            standard.set(value, forKey: key)
        }
    }

    var body: some Scene {
        WindowGroup("FastShell", id: Self.workbenchScene, for: UUID.self) { $windowID in
            WorkbenchRoot(workspace: workspace, delegate: delegate, windowID: windowID)
                .environmentObject(workspace)
                .environmentObject(databases)
                .environmentObject(vectorDBs)
                .workbenchLocale(settings)
                .task {
                    databases.bindSSHWorkspace(workspace)
                    SSHTunnelBroker.shared.bind(workspace)
                    CloudSyncCoordinator.shared.bind(workspace: workspace, databases: databases, vectorDBs: vectorDBs)
                    APICrossStackContextRegistry.workspace = workspace
                    APICrossStackContextRegistry.databases = databases
                    MCPGatewayStore.shared.bind(workspace: workspace, databases: databases, vectorDBs: vectorDBs)
                }
        } defaultValue: {
            UUID()
        }
        .defaultSize(width: 1_200, height: 750)
        .windowStyle(.hiddenTitleBar)
        .commands { WorkbenchCommands(workspace: workspace, settings: settings) }
    }
}

@MainActor
enum TerminalSettingsWindow {
    private static let window = WorkbenchPanelWindow()
    private static let navigation = TerminalSettingsView.Navigation()

    static func show(_ store: TerminalSettingsStore, section: TerminalSettingsView.Section? = nil) {
        if let section { navigation.section = section }
        let height: CGFloat = navigation.section == .updates ? 630 : 483
        window.show(title: "FastShell 设置", icon: "slider.horizontal.3", size: NSSize(width: 860, height: height),
                    minimum: NSSize(width: 630, height: 441), settings: store) {
            TerminalSettingsView(store: store, navigation: navigation)
        }
    }
}
