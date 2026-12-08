import AppKit
import Carbon.HIToolbox
import QuartzCore
import SwiftUI

enum RDPInput: Sendable {
    case mouseMove(UInt16, UInt16)
    case mouseButton(UInt16, UInt16, UInt8, Bool)
    case wheel(UInt16, UInt16, Int16, Bool)
    case scanCode(UInt16, Bool)
    case unicode(UInt16, Bool)
    case releaseAll
}

enum RDPClipboardAction { case copyInWindows, observeCopy, observeClick, pasteInWindows }
enum RDPClipboardScope { case foreground, background, revoked }

struct RDPDesktopView: NSViewRepresentable {
    let currentFrame: () -> CGImage?
    let send: (RDPInput) -> Void
    var clipboard: (RDPClipboardAction) -> Void = { _ in }
    var scopeChanged: (RDPClipboardScope) -> Void = { _ in }
    var focusOnAttach = false

    func makeNSView(context: Context) -> DesktopView {
        let view = DesktopView(frame: .zero)
        view.setAccessibilityLabel(WorkbenchLocalization.string("远程桌面", locale: context.environment.locale))
        view.bind(currentFrame: currentFrame, send: send, clipboard: clipboard,
                  scopeChanged: scopeChanged, focusOnAttach: focusOnAttach)
        return view
    }

    func updateNSView(_ view: DesktopView, context: Context) {
        view.setAccessibilityLabel(WorkbenchLocalization.string("远程桌面", locale: context.environment.locale))
        view.bind(currentFrame: currentFrame, send: send, clipboard: clipboard,
                  scopeChanged: scopeChanged, focusOnAttach: focusOnAttach)
    }

    static func dismantleNSView(_ view: DesktopView, coordinator: ()) {
        view.detach()
    }

    // AppKit delivers text input on the main thread, but the Objective-C protocol is unannotated.
    @MainActor
    final class DesktopView: NSView, @preconcurrency NSTextInputClient {
        private struct DesktopGeometry {
            let rect: NSRect
            let size: CGSize

            init?(bounds: NSRect, width: Int, height: Int) {
                guard bounds.width > 0, bounds.height > 0, width > 0, height > 0 else { return nil }
                size = CGSize(width: width, height: height)
                let scale = min(bounds.width / size.width, bounds.height / size.height)
                let fitted = CGSize(width: size.width * scale, height: size.height * scale)
                rect = NSRect(x: bounds.minX, y: bounds.minY,
                              width: fitted.width, height: fitted.height)
            }

            func pixel(at point: NSPoint, clamped: Bool) -> Pixel? {
                guard clamped || rect.contains(point) else { return nil }
                // rect and the event are in AppKit points, even on a Retina screen.
                // The flipped view puts both the image and RDP input origin at the top left.
                func coordinate(_ fraction: CGFloat, extent: CGFloat) -> UInt16 {
                    UInt16(clamping: Int(min(extent - 1, max(0, fraction * extent))))
                }
                return Pixel(x: coordinate((point.x - rect.minX) / rect.width, extent: size.width),
                             y: coordinate((point.y - rect.minY) / rect.height, extent: size.height))
            }
        }

        private struct Pixel: Equatable { let x: UInt16; let y: UInt16 }
        private enum KeyRoute { case scan(UInt16), textInput }
        private enum TextHandling { case none, command, text }

        private var image: CGImage?
        private var currentFrame: (() -> CGImage?)?
        private var refreshLink: CADisplayLink?
        private let bitmapLayer = CALayer()
        private let compositionLayer = CALayer()
        private let compositionText = CATextLayer()
        private var send: ((RDPInput) -> Void)?
        private var clipboard: ((RDPClipboardAction) -> Void)?
        private var scopeChanged: ((RDPClipboardScope) -> Void)?
        private var focusOnAttach = false
        private var mouseTracking: NSTrackingArea?
        private var dragMonitor: Any?
        private var heldButtons: Set<UInt8> = []
        private var lastPointer: Pixel?
        private var contextMenuOpenedAt: TimeInterval?
        private var verticalRemainder: CGFloat = 0
        private var horizontalRemainder: CGFloat = 0
        private var ownsInput = false
        private var heldKeys: [UInt16: KeyRoute] = [:]
        private var physicalModifiers: Set<UInt16> = []
        private var sentModifiers: Set<UInt16> = []
        private lazy var textContext = NSTextInputContext(client: self)
        private var marked = NSAttributedString(string: "")
        private var selection = NSRange(location: 0, length: 0)
        private var textHandling: TextHandling?
        private var discardingComposition = false

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            // A dedicated, clipped AppKit layer keeps this opaque black canvas out of
            // SwiftUI's shared drawing surface (where it used to cover the toolbar).
            wantsLayer = true
            layer?.backgroundColor = CGColor(gray: 0, alpha: 1)
            layer?.masksToBounds = true
            bitmapLayer.contentsGravity = .resize
            bitmapLayer.magnificationFilter = .linear
            bitmapLayer.minificationFilter = .linear
            bitmapLayer.isOpaque = true
            layer?.addSublayer(bitmapLayer)
            compositionLayer.backgroundColor = CGColor(gray: 0.12, alpha: 0.95)
            compositionLayer.cornerRadius = 4
            compositionLayer.masksToBounds = true
            compositionLayer.isHidden = true
            compositionLayer.addSublayer(compositionText)
            layer?.addSublayer(compositionLayer)
        }

        required init?(coder: NSCoder) { nil }

        override var isFlipped: Bool { true }
        override var isOpaque: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        override var inputContext: NSTextInputContext? { textContext }

        private var geometry: DesktopGeometry? {
            guard let image else { return nil }
            return DesktopGeometry(bounds: bounds, width: image.width, height: image.height)
        }

        private var canSendInput: Bool {
            guard send != nil, image != nil, let window else { return false }
            return NSApp.isActive && window.isKeyWindow && window.attachedSheet == nil && !isHiddenOrHasHiddenAncestor
        }

        private var hasInputFocus: Bool { canSendInput && window?.firstResponder === self }

        func bind(currentFrame: @escaping () -> CGImage?, send: @escaping (RDPInput) -> Void,
                  clipboard: @escaping (RDPClipboardAction) -> Void = { _ in },
                  scopeChanged: @escaping (RDPClipboardScope) -> Void = { _ in }, focusOnAttach: Bool = false) {
            self.currentFrame = currentFrame
            self.send = send
            self.clipboard = clipboard
            self.scopeChanged = scopeChanged
            self.focusOnAttach = focusOnAttach
            startDisplayLink()
        }

        private func startDisplayLink() {
            guard refreshLink == nil, window != nil, !isHiddenOrHasHiddenAncestor, currentFrame != nil else { return }
            let link = displayLink(target: self, selector: #selector(displayTick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            refreshLink = link
        }

        private func stopDisplayLink() {
            refreshLink?.invalidate()
            refreshLink = nil
        }

        @objc private func displayTick(_ link: CADisplayLink) {
            guard let image = currentFrame?(), self.image !== image else { return }
            let sameSize = self.image?.width == image.width && self.image?.height == image.height
            self.image = image
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bitmapLayer.contents = image
            if !sameSize {
                lastPointer = nil
                bitmapLayer.frame = layerRect(geometry?.rect ?? .zero)
            }
            CATransaction.commit()
            if !sameSize { updateComposition() }
        }

        func detach() {
            stopDisplayLink()
            finishInput()
            scopeChanged?(.revoked)
            currentFrame = nil
            send = nil
            clipboard = nil
            scopeChanged = nil
            image = nil
            bitmapLayer.contents = nil
            NotificationCenter.default.removeObserver(self)
        }

        private func layerRect(_ rect: CGRect) -> CGRect {
            guard layer?.isGeometryFlipped != true else { return rect }
            return CGRect(x: rect.minX, y: bounds.minY + bounds.maxY - rect.maxY, width: rect.width, height: rect.height)
        }

        override func setFrameSize(_ newSize: NSSize) {
            let changed = frame.size != newSize
            super.setFrameSize(newSize)
            if changed { needsLayout = true }
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bitmapLayer.frame = layerRect(geometry?.rect ?? .zero)
            CATransaction.commit()
            updateComposition()
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            updateComposition()
        }

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted && canSendInput { ownsInput = true }
            return accepted
        }

        override func resignFirstResponder() -> Bool {
            finishInput()
            return super.resignFirstResponder()
        }

        override func viewDidHide() {
            stopDisplayLink()
            finishInput()
            scopeChanged?(.revoked)
            super.viewDidHide()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            startDisplayLink()
            reportScope()
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if window !== newWindow {
                stopDisplayLink()
                finishInput()
                scopeChanged?(.revoked)
                NotificationCenter.default.removeObserver(self)
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            startDisplayLink()
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(lostInput(_:)), name: NSWindow.didResignKeyNotification, object: window)
            center.addObserver(self, selector: #selector(lostInput(_:)), name: NSWindow.willCloseNotification, object: window)
            center.addObserver(self, selector: #selector(lostInput(_:)), name: NSWindow.willBeginSheetNotification, object: window)
            center.addObserver(self, selector: #selector(lostInput(_:)), name: NSApplication.didResignActiveNotification, object: NSApp)
            center.addObserver(self, selector: #selector(scopeRestored(_:)), name: NSWindow.didBecomeKeyNotification, object: window)
            center.addObserver(self, selector: #selector(scopeRestored(_:)), name: NSWindow.didEndSheetNotification, object: window)
            center.addObserver(self, selector: #selector(scopeRestored(_:)), name: NSApplication.didBecomeActiveNotification, object: NSApp)
            if focusOnAttach {
                window.initialFirstResponder = self
                if window.isKeyWindow { window.makeFirstResponder(self) }
            }
            reportScope()
        }

        @objc private func lostInput(_ notification: Notification) {
            finishInput()
            let focusChange = notification.name == NSWindow.didResignKeyNotification
                || notification.name == NSApplication.didResignActiveNotification
            scopeChanged?(focusChange ? .background : .revoked)
        }

        @objc private func scopeRestored(_ notification: Notification) { reportScope() }

        private func reportScope() {
            if window?.isKeyWindow == true && NSApp.isActive && window?.attachedSheet == nil && !isHiddenOrHasHiddenAncestor {
                scopeChanged?(.foreground)
            }
        }

        private func finishInput() {
            let shouldRelease = ownsInput
            ownsInput = false
            heldButtons.removeAll()
            heldKeys.removeAll()
            physicalModifiers.removeAll()
            sentModifiers.removeAll()
            lastPointer = nil
            contextMenuOpenedAt = nil
            verticalRemainder = 0
            horizontalRemainder = 0
            stopDragMonitor()
            if shouldRelease || hasMarkedText() { discardComposition() }
            if shouldRelease { send?(.releaseAll) }
        }

        // MARK: - Pointer

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let mouseTracking { removeTrackingArea(mouseTracking) }
            let tracking = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                          owner: self, userInfo: nil)
            addTrackingArea(tracking)
            mouseTracking = tracking
        }

        private func pixel(for event: NSEvent, clamped: Bool = false) -> Pixel? {
            guard let window else { return nil }
            let location: NSPoint
            if event.window === window {
                location = event.locationInWindow
            } else {
                let screenPoint = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
                location = window.convertPoint(fromScreen: screenPoint)
            }
            return geometry?.pixel(at: convert(location, from: nil), clamped: clamped)
        }

        private func movePointer(to pixel: Pixel) {
            guard lastPointer != pixel else { return }
            lastPointer = pixel
            send?(.mouseMove(pixel.x, pixel.y))
        }

        override func mouseMoved(with event: NSEvent) {
            if canSendInput, let pixel = pixel(for: event) { movePointer(to: pixel) }
        }

        override func menu(for event: NSEvent) -> NSMenu? { nil }
        override func mouseDown(with event: NSEvent) { press(1, event) }
        override func rightMouseDown(with event: NSEvent) { press(2, event) }
        override func otherMouseDown(with event: NSEvent) {
            if event.buttonNumber == 2 { press(3, event) }
            else { super.otherMouseDown(with: event) }
        }

        private func press(_ button: UInt8, _ event: NSEvent) {
            guard canSendInput, let pixel = pixel(for: event), let window,
                  window.firstResponder === self || window.makeFirstResponder(self) else { return }
            guard heldButtons.insert(button).inserted else { return }
            ownsInput = true
            startDragMonitor()
            if hasMarkedText() { discardComposition() }
            preparePhysicalInput(event)
            lastPointer = pixel
            let now = ProcessInfo.processInfo.systemUptime
            if button == 2 {
                contextMenuOpenedAt = now
            } else {
                if button == 1, let opened = contextMenuOpenedAt, now - opened < 8 {
                    clipboard?(.observeClick)
                }
                contextMenuOpenedAt = nil
            }
            send?(.mouseButton(pixel.x, pixel.y, button, true))
        }

        private func startDragMonitor() {
            guard dragMonitor == nil else { return }
            // AppKit can hit-test right/other mouse events to a different view. Capture only
            // drag/up events for buttons pressed here, including over the bars/outside our window.
            dragMonitor = NSEvent.addLocalMonitorForEvents(matching: [
                .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                .leftMouseUp, .rightMouseUp, .otherMouseUp,
            ]) { [weak self] event in
                let captured = MainActor.assumeIsolated { self?.handleDragOrRelease(event) == true }
                return captured ? nil : event
            }
        }

        private func stopDragMonitor() {
            if let dragMonitor {
                self.dragMonitor = nil
                NSEvent.removeMonitor(dragMonitor)
            }
        }

        private func handleDragOrRelease(_ event: NSEvent) -> Bool {
            guard (0...2).contains(event.buttonNumber) else { return false }
            let button = UInt8(event.buttonNumber + 1)
            guard heldButtons.contains(button) else { return false }
            guard hasInputFocus else { finishInput(); return true }
            switch event.type {
            case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                if let pixel = pixel(for: event, clamped: true) { movePointer(to: pixel) }
            default:
                let position = pixel(for: event, clamped: true) ?? lastPointer
                heldButtons.remove(button)
                if heldButtons.isEmpty { stopDragMonitor() }
                if let position {
                    lastPointer = position
                    send?(.mouseButton(position.x, position.y, button, false))
                } else {
                    finishInput()
                }
            }
            return true
        }

        override func scrollWheel(with event: NSEvent) {
            guard canSendInput, let pixel = pixel(for: event) else { return }
            if hasInputFocus { preparePhysicalInput(event) }
            movePointer(to: pixel)
            if event.phase.contains(.began) { verticalRemainder = 0; horizontalRemainder = 0 }
            // One RDP wheel notch is 120 units. Trackpads report points rather than notches.
            let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 3 : 120
            let vertical = Self.wheelDelta(event.scrollingDeltaY * multiplier, remainder: &verticalRemainder)
            // macOS reports content movement; a positive Windows horizontal wheel scrolls right.
            let horizontal = Self.wheelDelta(-event.scrollingDeltaX * multiplier, remainder: &horizontalRemainder)
            sendWheel(vertical, at: pixel, horizontal: false)
            sendWheel(horizontal, at: pixel, horizontal: true)
        }

        private static func wheelDelta(_ delta: CGFloat, remainder: inout CGFloat) -> Int {
            guard delta.isFinite else { return 0 }
            let value = min(1200, max(-1200, delta)) + remainder
            let whole = Int(value)
            remainder = value - CGFloat(whole)
            return whole
        }

        private func sendWheel(_ delta: Int, at pixel: Pixel, horizontal: Bool) {
            var remaining = delta
            while remaining != 0 {
                // RDP puts the signed delta in a nine-bit field.
                let chunk = min(240, max(-240, remaining))
                send?(.wheel(pixel.x, pixel.y, Int16(chunk), horizontal))
                remaining -= chunk
            }
        }

        // MARK: - Physical keyboard and local IME routing

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard hasInputFocus, clipboard != nil else { return super.performKeyEquivalent(with: event) }
            let flags = event.modifierFlags.intersection([.command, .control, .shift, .option])
            let key = event.charactersIgnoringModifiers?.lowercased()
            let action: RDPClipboardAction
            switch (flags, key) {
            case (.command, "c"): action = .copyInWindows
            case (.command, "v"), (.control, "v"): action = .pasteInWindows
            default: return super.performKeyEquivalent(with: event)
            }
            if !event.isARepeat { invokeClipboard(action) }
            return true
        }

        @objc func copy(_ sender: Any?) { invokeClipboard(.copyInWindows) }
        @objc func paste(_ sender: Any?) { invokeClipboard(.pasteInWindows) }

        private func invokeClipboard(_ action: RDPClipboardAction) {
            guard hasInputFocus, let clipboard else { return }
            if hasMarkedText() { discardComposition() }
            syncRemoteModifiers(to: [])
            clipboard(action)
        }

        override func keyDown(with event: NSEvent) {
            // Leave AppKit's key-equivalent, menu and responder handling intact (including Cmd-W).
            guard hasInputFocus, !event.modifierFlags.contains(.command) else { super.keyDown(with: event); return }
            ownsInput = true
            let key = event.keyCode
            guard event.isARepeat || heldKeys[key] == nil else { return }
            contextMenuOpenedAt = nil
            let flags = event.modifierFlags.intersection([.command, .control, .shift, .option])
            if flags == .control, key == 9, clipboard != nil { // Ctrl+V is not always a key equivalent.
                if !event.isARepeat { invokeClipboard(.pasteInWindows) }
                return
            }
            if flags == .control, (key == 8 || key == 7), !event.isARepeat { // Ctrl+C / Ctrl+X
                clipboard?(.observeCopy)
            }
            if event.isARepeat {
                // A repeat without its initial down belongs to another responder/shortcut.
                switch heldKeys[key] {
                case .scan(let code):
                    preparePhysicalInput(event)
                    send?(.scanCode(code, true))
                case .textInput:
                    if hasMarkedText() || usesInputMethod { _ = handleTextEvent(event) }
                case nil: break
                }
                return
            }

            let composing = hasMarkedText()
            let bypassIME = !event.modifierFlags.intersection([.control, .option]).isEmpty
            if composing || (!bypassIME && usesInputMethod) {
                let (consumed, handling) = handleTextEvent(event)
                if composing || handling == .text || (consumed && handling != .command) {
                    syncRemoteModifiers(to: [])
                    heldKeys[key] = .textInput
                    return
                }
            }
            guard let code = Self.scanCodes[key] else { super.keyDown(with: event); return }
            heldKeys[key] = .scan(code)
            preparePhysicalInput(event)
            send?(.scanCode(code, true))
        }

        override func keyUp(with event: NSEvent) {
            guard let route = heldKeys.removeValue(forKey: event.keyCode) else { super.keyUp(with: event); return }
            switch route {
            case .scan(let code): send?(.scanCode(code, false))
            case .textInput:
                // The input context can commit printable text even for a key-up event.
                // The matching down (or repeat) already handled it, so consume the
                // release without asking the context to interpret the character again.
                break
            }
        }

        override func flagsChanged(with event: NSEvent) {
            guard hasInputFocus else { super.flagsChanged(with: event); return }
            ownsInput = true
            updatePhysicalModifiers(event)
            if event.modifierFlags.contains(.command) || event.keyCode == 0x36 || event.keyCode == 0x37 {
                // Don't reassert a modifier from a local shortcut just because Command came up.
                syncRemoteModifiers(to: [])
                super.flagsChanged(with: event)
            } else if hasMarkedText() || usesInputMethod {
                // Shift can be a local mode toggle. Don't send new modifier downs until
                // a physical shortcut or pointer action actually needs them.
                syncRemoteModifiers(to: sentModifiers.intersection(physicalModifiers))
                _ = handleTextEvent(event)
            } else {
                syncRemoteModifiers(to: physicalModifiers)
                if event.keyCode == 0x39 { // macOS reports a toggle rather than a normal press/up pair.
                    send?(.scanCode(0x3A, true))
                    send?(.scanCode(0x3A, false))
                }
            }
        }

        private func preparePhysicalInput(_ event: NSEvent) {
            ownsInput = true
            updatePhysicalModifiers(event)
            syncRemoteModifiers(to: event.modifierFlags.contains(.command) ? [] : physicalModifiers)
        }

        private func syncRemoteModifiers(to desired: Set<UInt16>) {
            let released = sentModifiers.subtracting(desired).sorted()
            let pressed = desired.subtracting(sentModifiers).sorted()
            sentModifiers = desired
            for code in released { send?(.scanCode(code, false)) }
            for code in pressed { send?(.scanCode(code, true)) }
        }

        private func updatePhysicalModifiers(_ event: NSEvent) {
            // AppKit's high bits are aggregate; the low NX_DEVICE* bits distinguish sides.
            let flags = event.modifierFlags
            let groups: [(NSEvent.ModifierFlags, Int, UInt16, UInt16, Int, UInt16, UInt16)] = [
                (.shift,   0x0002, 0x38, 0x2A,   0x0004, 0x3C, 0x36),
                (.control, 0x0001, 0x3B, 0x1D,   0x2000, 0x3E, 0xE01D),
                (.option,  0x0020, 0x3A, 0x38,   0x0040, 0x3D, 0xE038),
            ]
            var updated: Set<UInt16> = []
            for (flag, leftMask, leftKey, leftScan, rightMask, rightKey, rightScan) in groups where flags.contains(flag) {
                let left = flags.rawValue & UInt(leftMask) != 0
                let right = flags.rawValue & UInt(rightMask) != 0
                if left || right {
                    if left { updated.insert(leftScan) }
                    if right { updated.insert(rightScan) }
                } else {
                    // Some synthesized events carry only device-independent flags.
                    var group = physicalModifiers.intersection([leftScan, rightScan])
                    if event.type == .flagsChanged && (event.keyCode == leftKey || event.keyCode == rightKey) {
                        let changed = event.keyCode == leftKey ? leftScan : rightScan
                        if group.count == 2 { group.remove(changed) }
                        else { group.insert(changed) }
                    }
                    updated.formUnion(group.isEmpty ? [leftScan] : group)
                }
            }
            physicalModifiers = updated
        }

        private var usesInputMethod: Bool {
            // Input source IDs vary by vendor and language, and some IMEs are ASCII-capable.
            guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
                  let value = TISGetInputSourceProperty(source, kTISPropertyInputSourceType) else { return false }
            let type = Unmanaged<CFString>.fromOpaque(value).takeUnretainedValue()
            return CFEqual(type, kTISTypeKeyboardInputMode) || CFEqual(type, kTISTypeKeyboardInputMethodWithoutModes)
                || CFEqual(type, kTISTypeKeyboardInputMethodModeEnabled)
        }

        private func handleTextEvent(_ event: NSEvent) -> (Bool, TextHandling) {
            textHandling = TextHandling.none
            let consumed = textContext.handleEvent(event)
            let handling = textHandling ?? .none
            textHandling = nil
            return (consumed, handling)
        }

        // Mac virtual key position -> Windows Set-1 make code. E0 is kept in the high byte.
        private static let scanCodes: [UInt16: UInt16] = [
            // ANSI and the extra ISO key, by physical row.
            0x32: 0x29, 0x12: 0x02, 0x13: 0x03, 0x14: 0x04, 0x15: 0x05, 0x17: 0x06, 0x16: 0x07,
            0x1A: 0x08, 0x1C: 0x09, 0x19: 0x0A, 0x1D: 0x0B, 0x1B: 0x0C, 0x18: 0x0D, 0x33: 0x0E,
            0x30: 0x0F, 0x0C: 0x10, 0x0D: 0x11, 0x0E: 0x12, 0x0F: 0x13, 0x11: 0x14, 0x10: 0x15,
            0x20: 0x16, 0x22: 0x17, 0x1F: 0x18, 0x23: 0x19, 0x21: 0x1A, 0x1E: 0x1B, 0x2A: 0x2B,
            0x00: 0x1E, 0x01: 0x1F, 0x02: 0x20, 0x03: 0x21, 0x05: 0x22, 0x04: 0x23, 0x26: 0x24,
            0x28: 0x25, 0x25: 0x26, 0x29: 0x27, 0x27: 0x28, 0x24: 0x1C,
            0x0A: 0x56, 0x06: 0x2C, 0x07: 0x2D, 0x08: 0x2E, 0x09: 0x2F, 0x0B: 0x30, 0x2D: 0x31,
            0x2E: 0x32, 0x2B: 0x33, 0x2F: 0x34, 0x2C: 0x35, 0x31: 0x39,
            // Escape, function and navigation keys.
            0x35: 0x01, 0x7A: 0x3B, 0x78: 0x3C, 0x63: 0x3D, 0x76: 0x3E, 0x60: 0x3F, 0x61: 0x40,
            0x62: 0x41, 0x64: 0x42, 0x65: 0x43, 0x6D: 0x44, 0x67: 0x57, 0x6F: 0x58,
            0x69: 0x64, 0x6B: 0x65, 0x71: 0x66, 0x6A: 0x67, 0x40: 0x68, 0x4F: 0x69, 0x50: 0x6A, 0x5A: 0x6B,
            0x72: 0xE052, 0x75: 0xE053, 0x73: 0xE047, 0x77: 0xE04F, 0x74: 0xE049, 0x79: 0xE051,
            0x7B: 0xE04B, 0x7C: 0xE04D, 0x7D: 0xE050, 0x7E: 0xE048,
            // Numeric keypad; keypad Enter and divide differ from the main keyboard keys.
            0x47: 0x45, 0x52: 0x52, 0x53: 0x4F, 0x54: 0x50, 0x55: 0x51, 0x56: 0x4B, 0x57: 0x4C,
            0x58: 0x4D, 0x59: 0x47, 0x5B: 0x48, 0x5C: 0x49, 0x41: 0x53, 0x45: 0x4E, 0x4E: 0x4A,
            0x43: 0x37, 0x4B: 0xE035, 0x4C: 0xE01C,
        ]

        // MARK: - NSTextInputClient

        private func discardComposition() {
            discardingComposition = true
            unmarkText()
            textContext.discardMarkedText()
            discardingComposition = false
        }

        func insertText(_ string: Any, replacementRange: NSRange) {
            guard hasInputFocus, !discardingComposition else { return }
            let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
            // If AppKit represents a plain Tab/Return as text, keep it a physical key.
            if !hasMarkedText(), textHandling != nil, !text.isEmpty,
               text.utf16.allSatisfy({ $0 < 0x20 || $0 == 0x7F }) {
                textHandling = .command
                return
            }
            if textHandling != nil { textHandling = .text }
            unmarkText()
            guard !text.isEmpty else { return }
            ownsInput = true
            syncRemoteModifiers(to: [])
            for codeUnit in text.utf16 {
                send?(.unicode(codeUnit, true))
                send?(.unicode(codeUnit, false))
            }
        }

        func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
            guard hasInputFocus, !discardingComposition else { return }
            if textHandling != nil { textHandling = .text }
            marked = (string as? NSAttributedString) ?? NSAttributedString(string: (string as? String) ?? "")
            selection = boundedRange(selectedRange)
            updateComposition()
        }

        func unmarkText() {
            guard hasMarkedText() else { return }
            if textHandling != nil { textHandling = .text }
            marked = NSAttributedString(string: "")
            selection = NSRange(location: 0, length: 0)
            updateComposition()
        }

        func hasMarkedText() -> Bool { marked.length > 0 }
        func markedRange() -> NSRange { NSRange(location: hasMarkedText() ? 0 : NSNotFound, length: marked.length) }
        func selectedRange() -> NSRange { selection }
        func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

        override func doCommand(by selector: Selector) {
            if let handling = textHandling {
                if handling == .none { textHandling = .command }
            } else {
                super.doCommand(by: selector)
            }
        }

        private func boundedRange(_ range: NSRange) -> NSRange {
            let start = max(0, min(range.location, marked.length))
            return NSRange(location: start, length: max(0, min(range.length, marked.length - start)))
        }

        func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
            let range = boundedRange(range)
            guard range.length > 0 else { return nil }
            actualRange?.pointee = range
            return marked.attributedSubstring(from: range)
        }

        private static let compositionAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.white,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]

        private var compositionRect: NSRect? {
            guard let rect = geometry?.rect, rect.width > 16, rect.height > 32 else { return nil }
            let width = max(16, ceil((marked.string as NSString).size(withAttributes: Self.compositionAttributes).width) + 12)
            return NSRect(x: rect.minX + 8, y: rect.maxY - 32, width: min(rect.width - 16, width), height: 24)
        }

        private func updateComposition() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            guard hasMarkedText(), let rect = compositionRect else {
                compositionLayer.isHidden = true
                compositionText.string = nil
                return
            }
            compositionLayer.isHidden = false
            compositionLayer.frame = layerRect(rect)
            compositionText.frame = CGRect(x: 6, y: 3, width: rect.width - 12, height: rect.height - 6)
            compositionText.contentsScale = window?.backingScaleFactor ?? 1
            compositionText.string = NSAttributedString(string: marked.string, attributes: Self.compositionAttributes)
            textContext.invalidateCharacterCoordinates()
        }

        func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
            guard let window else { return .zero }
            let bounded = boundedRange(range)
            actualRange?.pointee = bounded
            let rect = compositionRect ?? NSRect(x: bounds.minX, y: bounds.minY, width: 1, height: 1)
            return window.convertToScreen(convert(rect, to: nil))
        }

        func characterIndex(for point: NSPoint) -> Int {
            guard let window, let rect = compositionRect, hasMarkedText(),
                  rect.contains(convert(window.convertPoint(fromScreen: point), from: nil)) else { return NSNotFound }
            return selection.location
        }
    }
}
