import AppKit
import SwiftUI
import WorkbenchUI

@MainActor
final class TerminalContainer: NSView {
    private weak var mounted: ShellTerminalView?
    private var wantsTerminalFocus = false
    private(set) var isMounting = false
    var onTerminalFocus: (() -> Void)?

    func update(_ terminal: ShellTerminalView, focused: Bool, onClipboard: ((WorkbenchToast) -> Void)?,
                entityActions: ((String) -> [WorkbenchPopupItem])? = nil, onFocus: @escaping () -> Void) {
        let changed = mounted !== terminal || focused != wantsTerminalFocus
        onTerminalFocus = onFocus
        wantsTerminalFocus = focused
        mount(terminal)
        terminal.onClipboard = onClipboard
        terminal.onEntityActions = entityActions
        if changed && focused { requestFocus() }
    }

    var hasValidTerminalGeometry: Bool {
        guard window != nil, !isMounting, let mounted,
              bounds.width > 24, bounds.height > 19 else { return false }
        return abs(mounted.frame.width - (bounds.width - 24)) <= 1
            && abs(mounted.frame.height - (bounds.height - 19)) <= 1
    }

    override func layout() {
        super.layout()
        if let mounted, !mounted.inLiveResize, hasValidTerminalGeometry {
            mounted.onGeometrySync?()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, bounds.width > 24, bounds.height > 19 {
            layoutSubtreeIfNeeded()
            mounted?.onGeometrySync?()
        }
        if wantsTerminalFocus { requestFocus() }
    }

    private func requestFocus() {
        DispatchQueue.main.async { [weak self] in
            guard let self, wantsTerminalFocus, let terminal = mounted, let window,
                  window.isKeyWindow, window.attachedSheet == nil, terminal.window === window,
                  window.firstResponder !== terminal else { return }
            window.makeFirstResponder(terminal)
        }
    }

    func matchCanvas(to view: ShellTerminalView) {
        layer?.backgroundColor = view.nativeBackgroundColor.cgColor
    }

    private func mount(_ view: ShellTerminalView) {
        guard mounted !== view || view.superview !== self else { return }
        unmount()
        view.removeFromSuperview()
        view.translatesAutoresizingMaskIntoConstraints = false
        isMounting = true
        addSubview(view)
        matchCanvas(to: view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 15),
            view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            view.topAnchor.constraint(equalTo: topAnchor, constant: 11),
            view.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
        isMounting = false
        mounted = view
        if window != nil, bounds.width > 24, bounds.height > 19 {
            layoutSubtreeIfNeeded()
            view.onGeometrySync?()
        }
        view.onFocus = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, let mounted, let window = mounted.window, window.firstResponder === mounted else { return }
                onTerminalFocus?()
            }
        }
    }

    func unmount() {
        if let mounted, mounted.superview === self {
            mounted.onFocus = nil
            mounted.onClipboard = nil
            mounted.onEntityActions = nil
            mounted.removeFromSuperview()
        }
        mounted = nil
    }
}

struct TerminalHost: NSViewRepresentable {
    let terminal: ShellTerminalView
    let focused: Bool
    var onClipboard: ((WorkbenchToast) -> Void)? = nil
    var entityActions: ((String) -> [WorkbenchPopupItem])? = nil
    let onFocus: () -> Void

    func makeNSView(context: Context) -> TerminalContainer {
        let container = TerminalContainer()
        container.wantsLayer = true
        container.update(terminal, focused: focused, onClipboard: onClipboard, entityActions: entityActions, onFocus: onFocus)
        return container
    }

    func updateNSView(_ view: TerminalContainer, context: Context) {
        view.update(terminal, focused: focused, onClipboard: onClipboard, entityActions: entityActions, onFocus: onFocus)
    }

    static func dismantleNSView(_ view: TerminalContainer, coordinator: ()) { view.unmount() }
}
