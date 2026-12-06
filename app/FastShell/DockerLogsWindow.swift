import AppKit
import FastShellCore
import SwiftUI

// Workbench neutrals for all chrome; blue identifies operations inside Docker.
enum DockerUI {
    static let ink = Color(rgb: 0x97bfd9)
}

@MainActor
struct DockerActionIcon: View {
    enum Kind: String { case logs = "DockerLogs", exec = "DockerExec" }
    let kind: Kind
    var body: some View {
        Image(kind.rawValue).renderingMode(.template).resizable().scaledToFit()
            .frame(width: 14, height: 14).accessibilityHidden(true)
    }
}

enum DockerChannelNotice {
    static func admission(_ status: Int32, interactive: Bool) -> String {
        if status == FS_LIMIT { return WorkbenchLocalization.string("会话已达上限，关闭一个标签后重试。") }
        return WorkbenchLocalization.string(interactive ? "无法打开容器终端。" : "无法打开 Docker 日志。")
    }
}

extension WorkspaceModel {
    func openDockerLogs(_ target: DockerChannelTarget, parent: UInt64, in windowID: UUID) {
        guard controlsEnabled, selected(in: windowID)?.id == parent, hasRemoteSession(parent), let bridge else { return }
        if let existing = dockerLogWindows.values.first(where: {
            $0.parent == parent && $0.target.containerID == target.containerID && $0.target.socket == target.socket && $0.streaming
        }), let window = existing.window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return
        }
        let opened = bridge.openDocker(parent, container: target.containerID, socket: target.socket.rawValue, interactive: false)
        guard opened.status == FS_OK else {
            windowNotices[windowID] = DockerChannelNotice.admission(opened.status, interactive: false)
            return
        }
        let id = opened.session
        let viewer = DockerLogsWindow(parent: parent, target: target) { [weak self, weak bridge] streaming in
            if streaming { bridge?.close(id) }
            self?.dockerLogWindows.removeValue(forKey: id)
        }
        let occupiedFrames = dockerLogWindows.values.compactMap { $0.window?.frame }
        dockerLogWindows[id] = viewer
        viewer.present(avoiding: occupiedFrames)
    }
}

@MainActor
final class DockerLogsWindow: NSObject, NSWindowDelegate {
    let parent: UInt64
    let target: DockerChannelTarget
    private(set) var window: NSWindow?
    private let display = DockerLogsDisplay()
    private var onClose: ((Bool) -> Void)?
    var streaming: Bool { display.phase.canStop }

    init(parent: UInt64, target: DockerChannelTarget, onClose: @escaping (Bool) -> Void) {
        self.parent = parent
        self.target = target
        self.onClose = onClose
    }

    func present(avoiding occupiedFrames: [NSRect]) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 510),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        configureEditorWindowChrome(window)
        window.contentMinSize = NSSize(width: 420, height: 230)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        let name = target.name
        window.contentView = NSHostingView(rootView: EditorWindowChrome(window: window, title: { locale in
            WorkbenchLocalization.string("Docker 日志：\(name)", locale: locale)
        }) {
            DockerLogsContent(target: target, display: display)
        }.workbenchLocale())
        window.initialFirstResponder = display.editor
        window.center()
        if let screen = window.screen ?? NSScreen.main {
            window.setFrameOrigin(Self.availableFrame(centered: window.frame, in: screen.visibleFrame,
                                                       avoiding: occupiedFrames).origin)
        }
        self.window = window
        window.makeKeyAndOrderFront(nil)
    }

    static func availableFrame(centered: NSRect, in visibleFrame: NSRect, avoiding occupied: [NSRect]) -> NSRect {
        func titleIsClear(_ frame: NSRect) -> Bool {
            !occupied.contains { abs($0.minX - frame.minX) < 12 && abs($0.maxY - frame.maxY) < 36 }
        }
        if titleIsClear(centered) { return centered }

        // Prefer a downward cascade, exposing the previous title bar. Try other
        // directions at screen edges without moving any already-open windows.
        let directions: [(CGFloat, CGFloat)] = [(24, -40), (-24, 40), (0, -40), (0, 40), (24, 0), (-24, 0)]
        for step in 1...occupied.count {
            for (x, y) in directions {
                let candidate = centered.offsetBy(dx: x * CGFloat(step), dy: y * CGFloat(step))
                if visibleFrame.contains(candidate), titleIsClear(candidate) { return candidate }
            }
        }
        return centered
    }

    func windowWillClose(_ notification: Notification) {
        let close = onClose
        onClose = nil
        window = nil
        close?(streaming)
    }

    func receive(_ event: CoreEvent) {
        switch event.kind {
        case FS_EVENT_STARTED: display.phase = .active
        case FS_EVENT_OUTPUT: display.append(event.bytes)
        case FS_EVENT_CANCELLED: finish(.cancelled)
        case FS_EVENT_EXITED: finish(.exited(event.value, event.signal))
        case FS_EVENT_FAILED: finish(.failed(event.value))
        default: break
        }
    }

    func engineStopped() { if streaming { finish(.failed(FS_FAILURE_INTERNAL)) } }

    private func finish(_ phase: LocalPhase) {
        display.append([], final: true)
        display.phase = phase
    }
}

@MainActor @Observable
private final class DockerLogsDisplay {
    let scroll: NSScrollView
    let editor: NSTextView
    var phase: LocalPhase = .starting
    private(set) var truncated = false
    @ObservationIgnored private var decoder = DockerLogDecoder()

    init() {
        scroll = NSTextView.scrollableTextView()
        editor = scroll.documentView as! NSTextView // AppKit's factory installs a text view.
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor(PanelPalette.listing)
        scroll.borderType = .noBorder
        editor.backgroundColor = scroll.backgroundColor
        editor.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        editor.textColor = NSColor(PanelPalette.ink)
        editor.textContainerInset = NSSize(width: 12, height: 9)
        editor.isEditable = false
        editor.isSelectable = true
        editor.isRichText = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.usesFindBar = true
        editor.setAccessibilityLabel(WorkbenchLocalization.string("Docker 日志"))
    }

    func append(_ bytes: [UInt8], final: Bool = false) {
        let text = decoder.decode(bytes, final: final)
        guard !text.isEmpty, let storage = editor.textStorage else { return }
        let follow = scroll.documentVisibleRect.maxY >= editor.bounds.maxY - 12
        storage.beginEditing()
        storage.append(NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor(PanelPalette.ink)
        ]))
        let excess = storage.length - 512 * 1024 // UTF-16 units, independent of incoming chunk sizes.
        if excess > 0 {
            let utf16 = storage.string as NSString
            var cut = excess
            // Prefer trimming whole lines, but bound the search for logs without newlines.
            let newline = utf16.range(of: "\n", options: [], range: NSRange(location: cut, length: min(4096, utf16.length - cut)))
            if newline.location != NSNotFound { cut = NSMaxRange(newline) }
            else { cut = utf16.rangeOfComposedCharacterSequence(at: cut - 1).upperBound }
            storage.deleteCharacters(in: NSRange(location: 0, length: cut))
            truncated = true
        }
        storage.endEditing()
        if follow { jumpToEnd() }
    }

    func jumpToEnd() {
        if let length = editor.textStorage?.length { editor.scrollRangeToVisible(NSRange(location: length, length: 0)) }
    }
}

private struct DockerLogsContent: View {
    let target: DockerChannelTarget
    let display: DockerLogsDisplay

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                DockerActionIcon(kind: .logs).foregroundStyle(DockerUI.ink)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: target.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(PanelPalette.ink)
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: "\(target.host) / \(target.shortID)")
                        .font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                }.lineLimit(1).truncationMode(.middle).help("\(target.host) / \(target.containerID)")
                Spacer(minLength: 6)
                WorkbenchAction("跳到最新日志", compact: true) { display.jumpToEnd() }.fixedSize()
            }.padding(.horizontal, 13).frame(height: 46)
            PanelRule()
            DockerLogTextView(scroll: display.scroll)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            PanelRule()
            HStack(spacing: 6) {
                Circle().fill(display.phase == .active ? DockerUI.ink : PanelPalette.muted).frame(width: 5, height: 5)
                    .accessibilityHidden(true)
                switch display.phase {
                case .starting: Text("正在打开 Docker 日志…")
                case .active: Text("实时跟踪日志")
                case .exited(0, 0): Text("日志流已结束")
                case .failed(FS_FAILURE_SSH_SHELL_REJECTED): Text("无法打开 Docker 日志。").foregroundStyle(PanelPalette.error)
                case .failed: Text(verbatim: display.phase.caption).foregroundStyle(PanelPalette.error)
                default: Text(verbatim: display.phase.caption)
                }
                Spacer(minLength: 4)
                if display.truncated { Text("较早的日志已截断") }
            }.font(.system(size: 10)).foregroundStyle(PanelPalette.muted).lineLimit(1)
                .padding(.horizontal, 13).frame(height: 26)
        }.background(PanelPalette.surface).preferredColorScheme(.dark)
    }
}

private struct DockerLogTextView: NSViewRepresentable {
    let scroll: NSScrollView
    func makeNSView(context: Context) -> NSScrollView { scroll }
    func updateNSView(_ view: NSScrollView, context: Context) {}
}
