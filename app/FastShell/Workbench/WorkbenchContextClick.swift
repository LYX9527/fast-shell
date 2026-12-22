import AppKit

/// A secondary press is only a menu click once it ends on the same visible target.
/// Track in the window's event stream so an up over a different view cannot open its menu.
@MainActor
final class WorkbenchContextClick {
    struct Press {
        enum Button {
            case right, controlLeft

            init?(_ event: NSEvent) {
                switch event.type {
                case .rightMouseDown: self = .right
                case .leftMouseDown where event.modifierFlags.contains(.control): self = .controlLeft
                default: return nil
                }
            }

            var drag: NSEvent.EventType { self == .right ? .rightMouseDragged : .leftMouseDragged }
            var up: NSEvent.EventType { self == .right ? .rightMouseUp : .leftMouseUp }
        }

        enum Decision { case pass, cancel, consume, release, open }

        let button: Button
        let origin: NSPoint
        private var cancelled = false

        init(button: Button, origin: NSPoint) {
            self.button = button
            self.origin = origin
        }

        mutating func handle(_ type: NSEvent.EventType, at point: NSPoint, inWindow: Bool) -> Decision {
            switch type {
            case button.drag:
                // Returning to the original position does not make a drag a click.
                if !inWindow || !isNearOrigin(point) { cancelled = true }
                return inWindow ? .consume : .pass
            case button.up:
                guard inWindow else { return .cancel }
                return !cancelled && isNearOrigin(point) ? .open : .release
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                return .cancel
            case .pressure:
                // Firm pressure is not another click; a secondary click still opens once on release.
                return inWindow ? .consume : .pass
            case .scrollWheel, .magnify, .rotate, .swipe, .keyDown:
                cancelled = true
                return .pass
            default:
                return .pass
            }
        }

        private func isNearOrigin(_ point: NSPoint) -> Bool {
            hypot(point.x - origin.x, point.y - origin.y) <= 4
        }
    }

    private var monitor: Any?

    isolated deinit { stop() }

    func start(_ event: NSEvent, in view: NSView, open: @escaping (NSPoint) -> Void) {
        stop()
        guard let button = Press.Button(event), let window = view.window, window === event.window,
              Self.contains(event.locationInWindow, in: view) else { return }
        // A visible background window can receive a secondary click without activating the app.
        let wasActive = NSApp.isActive
        var press = Press(button: button, origin: event.locationInWindow)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [
            .leftMouseUp, .rightMouseUp, .leftMouseDragged, .rightMouseDragged,
            .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .magnify, .rotate, .swipe, .keyDown, .pressure,
        ]) { [weak self, weak view, weak window] next in
            let consumed = MainActor.assumeIsolated {
                guard let self else { return false }
                guard let view, let window, view.window === window else { self.stop(); return false }
                if next.type == .scrollWheel, next.scrollingDeltaX == 0, next.scrollingDeltaY == 0 {
                    return false
                }
                let point = next.locationInWindow
                switch press.handle(next.type, at: point, inWindow: next.window === window) {
                case .pass: return false
                case .cancel:
                    self.stop()
                    return false
                case .consume: return true
                case .release:
                    self.stop()
                    return false
                case .open:
                    self.stop()
                    if window.isVisible, !wasActive || NSApp.isActive, Self.contains(point, in: view) { open(point) }
                    // Let AppKit deliver the button release so SwiftUI gesture/drag tracking resets.
                    return false
                }
            }
            return consumed ? nil : next
        }
    }

    func stop() {
        if let monitor {
            self.monitor = nil
            NSEvent.removeMonitor(monitor)
        }
    }

    private static func contains(_ point: NSPoint, in view: NSView) -> Bool {
        !view.isHiddenOrHasHiddenAncestor && view.bounds.intersection(view.visibleRect).contains(view.convert(point, from: nil))
    }
}
