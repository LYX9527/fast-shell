import AppKit
import SwiftUI

@MainActor
final class FastShellAppDelegate: NSObject, NSApplicationDelegate {
    weak var workspace: WorkspaceModel?
    private var windowIDs: [ObjectIdentifier: UUID] = [:]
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
              let workspace, let id = windowIDs[ObjectIdentifier(window)] else { return false }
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
        let modifiers = event.modifierFlags.intersection([.command, .option, .shift, .control])
        guard modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "w" else { return false }
        // Cmd-W closes the focused tab, never an unrelated split pane or background tab.
        guard let tab = workspace.selected(in: id) else { return !workspace.tabs(in: id).isEmpty }
        workspace.close(tab.id)
        workspace.focusTerminal(in: id)
        return true
    }

    func register(_ window: NSWindow, id: UUID) {
        window.tabbingMode = .disallowed
        windowIDs[ObjectIdentifier(window)] = id
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = windowIDs.removeValue(forKey: ObjectIdentifier(window)) else { return }
        workspace?.closeWindow(id)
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

private struct WorkbenchWindowFocus: FocusedValueKey { typealias Value = UUID }

private extension FocusedValues {
    var workbenchWindow: UUID? {
        get { self[WorkbenchWindowFocus.self] }
        set { self[WorkbenchWindowFocus.self] = newValue }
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
            Button("新建本地终端") { if let windowID { workspace.openLocal(in: windowID) } }
                .keyboardShortcut("t", modifiers: .command)
                .disabled(windowID == nil || !workspace.controlsEnabled)
        }
        CommandMenu("会话") {
            Button("传输中心") { openWindow(id: FastShellApp.transferScene) }
                .keyboardShortcut("j", modifiers: [.command, .shift])
            Divider()
            let layout = windowID.map { workspace.layout(in: $0) }
            let selected = windowID.flatMap { workspace.selected(in: $0) }
            let tabCount = windowID.map { workspace.tabs(in: $0).count } ?? 0
            Button("在当前终端查找") {
                if let windowID { workspace.selected(in: windowID)?.surface.showFind() }
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(selected?.shellOpened != true)
            Button(layout?.isSplit == true ? "合并终端分屏" : "左右分屏") {
                if let windowID {
                    workspace.toggleSplit(in: windowID)
                    workspace.focusTerminal(in: windowID)
                }
            }
            .keyboardShortcut("\\", modifiers: .command)
            .disabled(windowID == nil || !workspace.controlsEnabled)
            Button("聚焦左侧窗格") { focus(.left) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                .disabled(layout?.isSplit != true)
            Button("聚焦右侧窗格") { focus(.right) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                .disabled(layout?.isSplit != true)
            Divider()
            ForEach(1...9, id: \.self) { number in
                Button("切换到第 \(number) 个标签") {
                    if let windowID {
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
    nonisolated static let transferScene = "transfers"
    @NSApplicationDelegateAdaptor(FastShellAppDelegate.self) private var delegate
    @StateObject private var workspace = WorkspaceModel()

    var body: some Scene {
        WindowGroup("FastShell", id: Self.workbenchScene, for: UUID.self) { $windowID in
            WorkbenchView(model: workspace, windowID: windowID)
                .focusedSceneValue(\.workbenchWindow, windowID)
                .background(WorkbenchWindowAnchor { delegate.register($0, id: windowID) })
                .onAppear {
                    delegate.workspace = workspace
                    workspace.showWindow(windowID)
                }
        } defaultValue: {
            UUID()
        }
        .defaultSize(width: 1_200, height: 750)
        .windowStyle(.hiddenTitleBar)
        .commands { WorkbenchCommands(workspace: workspace) }

        Window("传输中心", id: Self.transferScene) {
            TransferCenter(queue: workspace.transfers)
        }
        .defaultSize(width: 930, height: 610)
        .windowResizability(.contentMinSize)
    }
}
