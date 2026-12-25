import AppKit
import SwiftUI

struct DatabaseColumnResizeTarget: View {
    static let hitWidth: CGFloat = 24
    let name: String
    let width: CGFloat
    let boundary: CGFloat
    let hitWidth: CGFloat
    let height: CGFloat
    let resize: (CGFloat) -> Void
    @State private var hovered = false
    @State private var dragging = false

    var body: some View {
        DatabaseColumnResizer(width: width, resize: resize, setHovered: { hovered = $0 }, setDragging: { dragging = $0 })
            .frame(width: hitWidth, height: height)
            .overlay(alignment: .leading) {
                if hovered || dragging {
                    Capsule().fill(PanelPalette.accent)
                        .frame(width: 2, height: dragging ? height : 15)
                        .offset(x: boundary - 2)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("调整 \(name) 列宽")
            .accessibilityValue("\(Int(width)) 点")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: resize(DatabaseColumnResizer.clamp(width + 24))
                case .decrement: resize(DatabaseColumnResizer.clamp(width - 24))
                @unknown default: break
                }
            }
    }
}

private struct DatabaseColumnResizer: NSViewRepresentable {
    let width: CGFloat
    let resize: (CGFloat) -> Void
    let setHovered: (Bool) -> Void
    let setDragging: (Bool) -> Void

    static func clamp(_ width: CGFloat) -> CGFloat { min(16_384, max(36, width.rounded())) }

    func makeNSView(context: Context) -> Handle { Handle(frame: .zero) }

    func updateNSView(_ view: Handle, context: Context) {
        view.width = width
        view.resize = resize
        view.setHovered = setHovered
        view.setDragging = setDragging
    }

    final class Handle: NSView {
        var width: CGFloat = 0
        var resize: ((CGFloat) -> Void)?
        var setHovered: ((Bool) -> Void)?
        var setDragging: ((Bool) -> Void)?
        private var dragStart: (x: CGFloat, width: CGFloat)?
        private var hoverArea: NSTrackingArea?

        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let hoverArea { removeTrackingArea(hoverArea) }
            let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            hoverArea = area
        }

        override func mouseEntered(with event: NSEvent) { setHovered?(true) }
        override func mouseExited(with event: NSEvent) { setHovered?(false) }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, event.type == .leftMouseDown,
                  !event.modifierFlags.contains(.control) else { return nil }
            return bounds.contains(convert(point, from: superview)) ? self : nil
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            dragStart = (event.locationInWindow.x, width)
            setDragging?(true)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let dragStart else { return }
            resize?(DatabaseColumnResizer.clamp(dragStart.width + event.locationInWindow.x - dragStart.x))
        }

        override func mouseUp(with event: NSEvent) {
            if let dragStart, dragStart.x != event.locationInWindow.x { mouseDragged(with: event) }
            dragStart = nil
            setDragging?(false)
        }
    }
}

/// A row-sized pointer target keeps a drag attached to its origin across cell boundaries.
/// It leaves the row rail, menus, wheel events and the inline text field to their own responders.
struct DatabaseGridPointer: NSViewRepresentable {
    typealias Handle = (CGPoint, CGPoint?, Int, Bool) -> Void
    let dataBounds: Range<CGFloat>
    let excluded: Range<CGFloat>?
    var onInteractionEnded: (() -> Void)? = nil
    let handle: Handle

    func makeNSView(context: Context) -> Target { Target(frame: .zero) }
    func updateNSView(_ view: Target, context: Context) {
        view.dataBounds = dataBounds
        view.excluded = excluded
        view.onInteractionEnded = onInteractionEnded
        view.handle = handle
    }

    final class Target: NSView {
        var dataBounds: Range<CGFloat> = 0..<0
        var excluded: Range<CGFloat>?
        var onInteractionEnded: (() -> Void)?
        var handle: Handle?
        private var origin: CGPoint?
        private var extending = false
        private var dragged = false
        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, event.type == .leftMouseDown,
                  !event.modifierFlags.contains(.control) else { return nil }
            let local = convert(point, from: superview)
            return bounds.contains(local) && dataBounds.contains(local.x) && excluded?.contains(local.x) != true ? self : nil
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            origin = event.clickCount == 2 ? nil : point
            extending = event.modifierFlags.contains(.shift)
            dragged = false
            handle?(point, nil, event.clickCount, extending)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let origin else { return }
            let point = convert(event.locationInWindow, from: nil)
            guard dragged || abs(point.x - origin.x) >= 4 || abs(point.y - origin.y) >= 4 else { return }
            dragged = true
            handle?(origin, point, 1, extending)
        }

        override func mouseUp(with event: NSEvent) {
            if dragged { mouseDragged(with: event) }
            origin = nil
            dragged = false
            onInteractionEnded?()
        }
    }
}
