import AppKit
import SwiftUI

enum WorkbenchContent: Hashable {
    case terminal, database, databaseEditor, drivers
}

@MainActor
final class WorkbenchContentRouter: ObservableObject {
    @Published var page: WorkbenchContent = .terminal
    @Published private(set) var closeRequest = UUID()

    func closeVisibleContent() -> Bool {
        guard page != .terminal else { return false }
        closeRequest = UUID()
        return true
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
    private var keyMonitor: Any?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let icon = FastShellBrand.icon { NSApp.applicationIconImage = icon }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.routeKey(event) ?? false }
            return consumed ? nil : event
        }
    }

    private func routeKey(_ event: NSEvent) -> Bool {
        guard let window = NSApp.keyWindow, window.attachedSheet == nil,
              let workspace, let registration = windows[ObjectIdentifier(window)] else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .shift, .control])
        let close = modifiers == .command && event.charactersIgnoringModifiers?.lowercased() == "w"
        if let router = registration.content, router.page != .terminal {
            return close && router.closeVisibleContent()
        }
        let id = registration.id
        // AppKit keyboard traversal can focus a terminal without a mouse click.
        let layout = workspace.layout(in: id)
        if let terminal = window.firstResponder as? ShellTerminalView,
           workspace.selected(in: id)?.surface.view !== terminal,
           let tab = workspace.tabs(in: id).first(where: { $0.surface.view === terminal }),
           layout.pane(showing: tab.id) != nil {
            workspace.select(tab.id)
        }
        if let terminal = window.firstResponder as? ShellTerminalView, terminal.consumeReconnectKey(event) {
            return true
        }
        guard close else { return false }
        // Cmd-W closes the focused tab, never an unrelated split pane or background tab.
        guard let tab = workspace.selected(in: id) else { return !workspace.tabs(in: id).isEmpty }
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
        workspace?.closeWindow(registration.id)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let workspace, workspace.beginShutdown({ sender.reply(toApplicationShouldTerminate: true) }) else {
            return .terminateNow
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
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
    let windowID: UUID
    @StateObject private var content = WorkbenchContentRouter()

    var body: some View {
        WorkbenchView(model: workspace, windowID: windowID, content: content)
            .focusedSceneValue(\.workbenchWindow, windowID)
            .focusedSceneValue(\.workbenchContent, content.page)
            .focusedSceneObject(content)
            .background(WorkbenchWindowAnchor { delegate.register($0, id: windowID, content: content) })
            .onAppear {
                delegate.workspace = workspace
                workspace.showWindow(windowID)
            }
    }
}

private struct WorkbenchWindowFocus: FocusedValueKey { typealias Value = UUID }
private struct WorkbenchContentFocus: FocusedValueKey { typealias Value = WorkbenchContent }

private extension FocusedValues {
    var workbenchWindow: UUID? {
        get { self[WorkbenchWindowFocus.self] }
        set { self[WorkbenchWindowFocus.self] = newValue }
    }
    var workbenchContent: WorkbenchContent? {
        get { self[WorkbenchContentFocus.self] }
        set { self[WorkbenchContentFocus.self] = newValue }
    }
}

extension WorkspaceModel {
    func focusTerminal(in windowID: UUID) {
        guard let window = NSApp.keyWindow, window.attachedSheet == nil else { return }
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
    @FocusedValue(\.workbenchWindow) private var windowID
    @FocusedValue(\.workbenchContent) private var content
    @FocusedObject private var router: WorkbenchContentRouter?
    @Environment(\.openWindow) private var openWindow

    private func focus(_ pane: SessionPane) {
        guard let windowID else { return }
        workspace.focus(pane, in: windowID)
        workspace.focusTerminal(in: windowID)
    }

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("关于 FastShell", action: FastShellBrand.showAbout)
        }
        CommandGroup(replacing: .newItem) {
            Button("新建窗口") { openWindow(id: FastShellApp.workbenchScene, value: UUID()) }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(!workspace.controlsEnabled)
            Button("新建本地终端") {
                if let windowID {
                    router?.page = .terminal
                    workspace.openLocal(in: windowID)
                }
            }
            .keyboardShortcut("t", modifiers: .command)
            .disabled(windowID == nil || !workspace.controlsEnabled)
        }
        CommandMenu("会话") {
            let layout = windowID.map { workspace.layout(in: $0) }
            let selected = windowID.flatMap { workspace.selected(in: $0) }
            let tabCount = windowID.map { workspace.tabs(in: $0).count } ?? 0
            Button("在当前终端查找") {
                if let windowID { workspace.selected(in: windowID)?.surface.showFind() }
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(content != .terminal || selected?.shellOpened != true)
            Button(layout?.isSplit == true ? "合并终端分屏" : "左右分屏") {
                if let windowID {
                    workspace.toggleSplit(in: windowID)
                    workspace.focusTerminal(in: windowID)
                }
            }
            .keyboardShortcut("\\", modifiers: .command)
            .disabled(content != .terminal || windowID == nil || !workspace.controlsEnabled)
            Button("聚焦左侧窗格") { focus(.left) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                .disabled(content != .terminal || layout?.isSplit != true)
            Button("聚焦右侧窗格") { focus(.right) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                .disabled(content != .terminal || layout?.isSplit != true)
            Divider()
            ForEach(1...9, id: \.self) { number in
                Button("切换到第 \(number) 个标签") {
                    if let windowID {
                        router?.page = .terminal
                        workspace.select(number: number, in: windowID)
                        workspace.focusTerminal(in: windowID)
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
    @StateObject private var workspace = WorkspaceModel(preferences: .standard)
    @StateObject private var databases = DatabaseWorkbenchModel()

    var body: some Scene {
        WindowGroup("FastShell", id: Self.workbenchScene, for: UUID.self) { $windowID in
            WorkbenchRoot(workspace: workspace, delegate: delegate, windowID: windowID)
                .environmentObject(databases)
        } defaultValue: {
            UUID()
        }
        .defaultSize(width: 1_200, height: 750)
        .windowStyle(.hiddenTitleBar)
        .commands { WorkbenchCommands(workspace: workspace) }
    }
}
