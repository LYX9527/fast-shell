import AppKit
import SwiftUI

@MainActor
final class RDPDesktopWindow: NSObject, NSWindowDelegate {
    private let revokeClipboard: () -> Void
    private let setFullScreen: (Bool) -> Void
    private weak var window: NSWindow?
    private var detachedWindow: RDPDetachedWindow?
    private var fullScreenTransition: Task<Void, Never>?
    private var enteringFullScreen = false
    private var exitingFullScreen = false
    private var closeAfterEntering = false

    init(revokeClipboard: @escaping () -> Void, setFullScreen: @escaping (Bool) -> Void) {
        self.revokeClipboard = revokeClipboard
        self.setFullScreen = setFullScreen
    }

    var hasDetachedWindow: Bool { detachedWindow != nil }

    func allowsClipboard(detached: Bool) -> Bool {
        let target = detached ? detachedWindow : window
        return !exitingFullScreen && NSApp.isActive && target?.isKeyWindow == true && target?.attachedSheet == nil
    }

    func attachWindow(_ window: NSWindow) { self.window = window }

    func enter<Content: View>(title: String, content: () -> Content) {
        guard detachedWindow == nil, let window else { return }
        let detached = RDPDetachedWindow(contentRect: window.contentRect(forFrameRect: window.frame),
                                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        detached.title = title
        detached.tabbingMode = .disallowed
        detached.collectionBehavior = [.fullScreenPrimary]
        detached.isReleasedWhenClosed = false
        detached.backgroundColor = .black
        detached.delegate = self
        detached.exit = { [weak self] in self?.leaveFullScreen() }
        detachedWindow = detached
        enteringFullScreen = true
        revokeClipboard()
        setFullScreen(true)
        detached.contentView = NSHostingView(rootView: content().workbenchLocale())
        detached.makeKeyAndOrderFront(nil)
        detached.toggleFullScreen(nil)
        watchFullScreenTransition(detached)
    }

    func showFullScreenWindow() { detachedWindow?.makeKeyAndOrderFront(nil) }

    func leaveFullScreen() {
        guard let detachedWindow, !exitingFullScreen else { return }
        if enteringFullScreen { closeAfterEntering = true; return }
        revokeClipboard()
        if detachedWindow.styleMask.contains(.fullScreen) {
            exitingFullScreen = true
            detachedWindow.toggleFullScreen(nil)
            watchFullScreenTransition(detachedWindow)
        } else {
            closeDetached(restoreFocus: true)
        }
    }

    private func watchFullScreenTransition(_ detached: NSWindow) {
        fullScreenTransition?.cancel()
        fullScreenTransition = Task { [weak self, weak detached] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard let self, let detached, detachedWindow === detached else { return }
            if enteringFullScreen && detached.styleMask.contains(.fullScreen) {
                windowDidEnterFullScreen(Notification(name: NSWindow.didEnterFullScreenNotification, object: detached))
            } else {
                closeDetached(restoreFocus: true)
            }
        }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        guard let target = notification.object as? NSWindow, target === detachedWindow else { return }
        fullScreenTransition?.cancel()
        fullScreenTransition = nil
        enteringFullScreen = false
        if closeAfterEntering { leaveFullScreen() }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard let target = notification.object as? NSWindow, target === detachedWindow else { return }
        closeDetached(restoreFocus: true)
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        if window === detachedWindow { closeDetached(restoreFocus: true) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === detachedWindow else { return true }
        leaveFullScreen()
        return false
    }

    func closeDetached(restoreFocus: Bool) {
        guard let detached = detachedWindow else { return }
        let restore = restoreFocus && NSApp.isActive && (NSApp.keyWindow == nil || NSApp.keyWindow === detached)
        fullScreenTransition?.cancel()
        fullScreenTransition = nil
        enteringFullScreen = false
        exitingFullScreen = false
        closeAfterEntering = false
        revokeClipboard()
        detachedWindow = nil
        detached.delegate = nil
        detached.contentView = nil
        detached.close()
        setFullScreen(false)
        if restore { window?.makeKeyAndOrderFront(nil) }
    }
}

@MainActor
private final class RDPDetachedWindow: NSWindow {
    var exit: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .shift, .option])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if (flags == [.command, .control] && key == "f") || (flags == .command && key == "w") {
            if !event.isARepeat { exit?() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
