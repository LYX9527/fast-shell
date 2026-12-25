import AppKit
import FastShellCore
import SwiftUI

// Workbench neutrals for all chrome; blue identifies operations inside Docker.
enum DockerUI {
    static let ink = PanelPalette.info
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
        let viewer = DockerLogsWindow(parent: parent, target: target, windowID: windowID, model: self) { [weak self, weak bridge] streaming in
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
    let windowID: UUID
    private weak var model: WorkspaceModel?
    private(set) var window: NSWindow?
    private let display: DockerLogsDisplay
    private var onClose: ((Bool) -> Void)?
    var streaming: Bool { display.phase.canStop }

    init(parent: UInt64, target: DockerChannelTarget, windowID: UUID = WorkspaceModel.primaryWindowID,
         model: WorkspaceModel? = nil, onClose: @escaping (Bool) -> Void) {
        self.parent = parent
        self.target = target
        self.windowID = windowID
        self.model = model
        self.display = DockerLogsDisplay(entityActions: { [weak model] selected in
            model?.crossPaneEntityActions(rawText: selected, sourceKind: .docker, in: windowID) ?? []
        })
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

@MainActor
private final class DockerLogMenuBox: NSObject {
    let action: @MainActor () -> Void
    init(_ action: @escaping @MainActor () -> Void) { self.action = action }
    @objc func invoke(_ sender: NSMenuItem) { action() }
}

private final class DockerLogsTextView: NSTextView {
    var entityActions: ((String) -> [WorkbenchPopupItem])?
    private var boxes: [DockerLogMenuBox] = []

    override func menu(for event: NSEvent) -> NSMenu? {
        let base = super.menu(for: event)
        boxes.removeAll()
        let range = selectedRange()
        guard let entityActions, range.length > 0,
              let len = textStorage?.length, NSMaxRange(range) <= len else { return base }
        let selected = (string as NSString).substring(with: range)
        let items = entityActions(selected)
        guard !items.isEmpty else { return base }
        let menu = base ?? NSMenu()
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        for (i, item) in items.enumerated() {
            if i > 0 && item.separator { menu.addItem(.separator()) }
            let box = DockerLogMenuBox(item.action)
            boxes.append(box)
            let mi = NSMenuItem(title: item.title, action: #selector(DockerLogMenuBox.invoke(_:)), keyEquivalent: "")
            mi.target = box
            mi.isEnabled = item.enabled
            if let icon = item.icon { mi.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) }
            menu.addItem(mi)
        }
        return menu
    }
}

@MainActor @Observable
private final class DockerLogsDisplay {
    let scroll: NSScrollView
    let editor: NSTextView
    var phase: LocalPhase = .starting
    private(set) var truncated = false
    private(set) var matchRanges: [NSRange] = []
    private(set) var currentMatchIndex: Int = 0
    var searchQuery: String = "" {
        didSet { recomputeMatches(jumpToFirst: true) }
    }
    @ObservationIgnored private var decoder = DockerLogDecoder()

    init(entityActions: ((String) -> [WorkbenchPopupItem])? = nil) {
        scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        let tv = DockerLogsTextView(usingTextLayoutManager: false)
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        tv.entityActions = entityActions
        scroll.documentView = tv
        editor = tv
        scroll.drawsBackground = true
        scroll.backgroundColor = PanelPalette.Native.listing
        scroll.borderType = .noBorder
        editor.backgroundColor = scroll.backgroundColor
        editor.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        editor.textColor = PanelPalette.Native.ink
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
            .foregroundColor: PanelPalette.Native.ink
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
        if !searchQuery.isEmpty { recomputeMatches(jumpToFirst: false) }
        if follow { jumpToEnd() }
    }

    func jumpToEnd() {
        if let length = editor.textStorage?.length { editor.scrollRangeToVisible(NSRange(location: length, length: 0)) }
    }

    func stepMatch(forward: Bool) {
        guard !matchRanges.isEmpty else { return }
        if forward {
            currentMatchIndex = (currentMatchIndex + 1) % matchRanges.count
        } else {
            currentMatchIndex = (currentMatchIndex - 1 + matchRanges.count) % matchRanges.count
        }
        revealCurrentMatch()
    }

    private func recomputeMatches(jumpToFirst: Bool) {
        let needle = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else {
            matchRanges = []
            currentMatchIndex = 0
            return
        }
        let source = editor.string as NSString
        var found: [NSRange] = []
        var searchRange = NSRange(location: 0, length: source.length)
        while searchRange.length > 0 && found.count < 2000 {
            let hit = source.range(of: needle, options: [.caseInsensitive], range: searchRange)
            if hit.location == NSNotFound { break }
            found.append(hit)
            let nextStart = NSMaxRange(hit)
            searchRange = NSRange(location: nextStart, length: source.length - nextStart)
        }
        matchRanges = found
        if found.isEmpty {
            currentMatchIndex = 0
        } else if jumpToFirst || currentMatchIndex >= found.count {
            currentMatchIndex = 0
            revealCurrentMatch()
        }
    }

    private func revealCurrentMatch() {
        guard matchRanges.indices.contains(currentMatchIndex) else { return }
        let range = matchRanges[currentMatchIndex]
        editor.setSelectedRange(range)
        editor.scrollRangeToVisible(range)
        editor.showFindIndicator(for: range)
    }
}

private struct DockerLogsContent: View {
    @Environment(\.locale) private var locale
    let target: DockerChannelTarget
    @Bindable var display: DockerLogsDisplay

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                DockerActionIcon(kind: .logs).foregroundStyle(DockerUI.ink)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: target.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(PanelPalette.ink)
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: "\(target.host) / \(target.shortID)")
                        .font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                }.lineLimit(1).truncationMode(.middle).help("\(target.host) / \(target.containerID)")
                Spacer(minLength: 6)
                WorkbenchField(
                    label: WorkbenchLocalization.string("搜索日志", locale: locale),
                    text: $display.searchQuery,
                    placeholder: WorkbenchLocalization.string("搜索日志关键字…", locale: locale),
                    icon: "magnifyingglass",
                    onSubmit: { display.stepMatch(forward: true) }
                ).frame(width: 190)
                if !display.searchQuery.isEmpty {
                    Text(verbatim: display.matchRanges.isEmpty ? "0/0" : "\(display.currentMatchIndex + 1)/\(display.matchRanges.count)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted)
                    PanelIconButton("chevron.up", "上一处匹配") { display.stepMatch(forward: false) }
                        .disabled(display.matchRanges.isEmpty)
                    PanelIconButton("chevron.down", "下一处匹配") { display.stepMatch(forward: true) }
                        .disabled(display.matchRanges.isEmpty)
                }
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
        }.background(PanelPalette.surface)
    }
}

private struct DockerLogTextView: NSViewRepresentable {
    let scroll: NSScrollView
    func makeNSView(context: Context) -> NSScrollView { scroll }
    func updateNSView(_ view: NSScrollView, context: Context) {}
}
