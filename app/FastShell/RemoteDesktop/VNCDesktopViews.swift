import AppKit
import Carbon.HIToolbox
import QuartzCore
import SwiftUI

// MARK: - Workbench

struct VNCWorkbench: View {
    let session: VNCSession

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    Label("VNC 远程桌面", systemImage: "display").fixedSize()
                    Image(systemName: "display").accessibilityLabel("VNC 远程桌面")
                }.font(.system(size: 12, weight: .semibold))
                Text(verbatim: session.endpoint)
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                    .lineLimit(1).truncationMode(.middle).help(session.endpoint)
                Text("ZRLE")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(PanelPalette.accent)
                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                    .background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 4))
                Spacer(minLength: 0)
                WorkbenchCheckbox("剪贴板同步", isOn: Binding(
                    get: { session.clipboardSyncEnabled },
                    set: { session.clipboardSyncEnabled = $0 }
                ), compact: true)
                if case .connected = session.phase, session.clipboardSyncEnabled {
                    WorkbenchAction("发送剪贴板", compact: true) {
                        session.sendLocalClipboard()
                    }
                }
                switch session.phase {
                case .idle:
                    WorkbenchAction("连接", primary: true, compact: true) { session.connect() }
                case .failed:
                    WorkbenchAction("重新连接", primary: true, compact: true) { session.connect() }
                case .connecting:
                    WorkbenchAction("取消", compact: true) { session.disconnect() }
                case .connected:
                    WorkbenchAction("断开连接", compact: true) { session.disconnect() }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            Group {
                if session.requiresTLS {
                    if case .connected = session.phase {
                        Label("VNC 已使用经验证的 TLS 加密。", systemImage: "lock.shield")
                    } else {
                        Label("VNC 要求 TLS 并验证服务器证书。", systemImage: "lock.shield")
                    }
                } else {
                    Label("VNC 连接未加密。请仅通过可信网络或加密隧道使用。", systemImage: "lock.open")
                }
            }
            .font(.caption).foregroundStyle(session.requiresTLS ? PanelPalette.muted : PanelPalette.warning)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.bottom, 8)
            Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true)
            if let frame = session.frame, let input = session.input {
                VNCDesktopSurface(image: frame, input: input)
                    .onDisappear { input.releaseAll() }
            } else {
                VStack(spacing: 10) {
                    switch session.phase {
                    case .idle:
                        Text("VNC 未连接")
                    case .connecting:
                        ProgressView().controlSize(.small)
                        Text("正在连接 VNC…")
                    case .connected:
                        ProgressView().controlSize(.small)
                        Text("等待远程画面…")
                    case .failed(let failure):
                        Image(systemName: "exclamationmark.circle")
                        Text(failure.caption).textSelection(.enabled)
                    }
                }
                .foregroundStyle(session.phase.isFailure ? PanelPalette.error : PanelPalette.muted)
                .padding(16).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(PanelPalette.listing)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(PanelPalette.ink).background(PanelPalette.surface)
    }
}

// MARK: - Desktop presentation and AppKit focus

private struct VNCDesktopSurface: NSViewRepresentable {
    let image: CGImage
    let input: VNCInput

    func makeNSView(context: Context) -> Desktop { Desktop(frame: .zero) }

    func updateNSView(_ view: Desktop, context: Context) {
        view.setAccessibilityLabel(WorkbenchLocalization.string("VNC 远程桌面", locale: context.environment.locale))
        view.update(image: image, input: input)
    }

    static func dismantleNSView(_ view: Desktop, coordinator: ()) { view.detach() }

    final class Desktop: NSView {
        private let bitmap = CALayer()
        private var image: CGImage?
        private var input: VNCInput?
        private var area: NSTrackingArea?
        private var dragMonitor: Any?
        private var wheelX: CGFloat = 0
        private var wheelY: CGFloat = 0

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.backgroundColor = CGColor(gray: 0, alpha: 1)
            layer?.masksToBounds = true
            bitmap.contentsGravity = .resizeAspect
            layer?.addSublayer(bitmap)
            setAccessibilityElement(true)
            setAccessibilityRole(.image)
        }

        required init?(coder: NSCoder) { nil }
        override var isFlipped: Bool { true }
        override var isOpaque: Bool { true }
        override var acceptsFirstResponder: Bool { input != nil }
        override func menu(for event: NSEvent) -> NSMenu? { nil }

        func update(image: CGImage, input: VNCInput) {
            if self.input !== input { releaseInput(); self.input = input }
            guard self.image !== image else { return }
            self.image = image
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bitmap.contents = image
            CATransaction.commit()
        }

        override func setFrameSize(_ newSize: NSSize) {
            if frame.size != newSize { needsLayout = true }
            super.setFrameSize(newSize)
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bitmap.frame = layer?.bounds ?? bounds
            CATransaction.commit()
        }

        private var focused: Bool {
            guard let window else { return false }
            return input != nil && window.firstResponder === self && window.isKeyWindow && NSApp.isActive &&
                window.attachedSheet == nil && !isHiddenOrHasHiddenAncestor
        }

        func detach() {
            releaseInput()
            input = nil
            image = nil
            bitmap.contents = nil
            NotificationCenter.default.removeObserver(self)
        }

        override func resignFirstResponder() -> Bool {
            releaseInput()
            return super.resignFirstResponder()
        }

        override func viewDidHide() {
            releaseInput()
            super.viewDidHide()
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            releaseInput()
            NotificationCenter.default.removeObserver(self)
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            let center = NotificationCenter.default
            for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification, NSWindow.willBeginSheetNotification] {
                center.addObserver(self, selector: #selector(releaseInput), name: name, object: window)
            }
            center.addObserver(self, selector: #selector(releaseInput), name: NSApplication.didResignActiveNotification, object: NSApp)
        }

        @objc private func releaseInput() {
            input?.releaseAll()
            stopDragMonitor()
            wheelX = 0
            wheelY = 0
        }

        // MARK: Pointer

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let area { removeTrackingArea(area) }
            let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseMoved, .activeInKeyWindow], owner: self)
            addTrackingArea(area)
            self.area = area
        }

        private func pixel(for event: NSEvent, clamp: Bool = false) -> VNCPixel? {
            guard let image, let window, bounds.width > 0, bounds.height > 0 else { return nil }
            let local: NSPoint
            if event.window === window {
                local = event.locationInWindow
            } else {
                let screen = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
                local = window.convertPoint(fromScreen: screen)
            }
            let point = convert(local, from: nil)
            let scale = min(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
            let width = CGFloat(image.width) * scale, height = CGFloat(image.height) * scale
            let rect = CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
            guard point.x.isFinite, point.y.isFinite, scale > 0, clamp || rect.contains(point) else { return nil }
            func coordinate(_ delta: CGFloat, pixels: Int) -> UInt16 { UInt16(min(CGFloat(pixels - 1), max(0, delta / scale))) }
            return VNCPixel(x: coordinate(point.x - rect.minX, pixels: image.width),
                            y: coordinate(point.y - rect.minY, pixels: image.height))
        }

        private static func mask(for event: NSEvent) -> UInt8? {
            switch event.buttonNumber {
            case 0: 1 // left
            case 1: 4 // right
            case 2: 2 // middle
            default: nil
            }
        }

        override func mouseMoved(with event: NSEvent) {
            if focused, let point = pixel(for: event) { input?.move(to: point) }
        }

        override func mouseDown(with event: NSEvent) { press(event) }
        override func rightMouseDown(with event: NSEvent) { press(event) }
        override func otherMouseDown(with event: NSEvent) { press(event) }

        private func press(_ event: NSEvent) {
            guard let mask = Self.mask(for: event), let point = pixel(for: event), let window,
                  window.isKeyWindow, NSApp.isActive, window.attachedSheet == nil,
                  !isHiddenOrHasHiddenAncestor,
                  window.firstResponder === self || window.makeFirstResponder(self), focused else { return }
            syncModifiers(event)
            input?.button(mask, down: true, at: point)
            startDragMonitor()
        }

        override func mouseDragged(with event: NSEvent) { _ = dragOrRelease(event) }
        override func rightMouseDragged(with event: NSEvent) { _ = dragOrRelease(event) }
        override func otherMouseDragged(with event: NSEvent) { _ = dragOrRelease(event) }
        override func mouseUp(with event: NSEvent) { _ = dragOrRelease(event) }
        override func rightMouseUp(with event: NSEvent) { _ = dragOrRelease(event) }
        override func otherMouseUp(with event: NSEvent) { _ = dragOrRelease(event) }

        private func startDragMonitor() {
            guard dragMonitor == nil else { return }
            // Right/other drag and up may be delivered over another workbench control.
            dragMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .rightMouseDragged,
                .otherMouseDragged, .leftMouseUp, .rightMouseUp, .otherMouseUp]) { [weak self] event in
                    let consumed = MainActor.assumeIsolated { self?.dragOrRelease(event) == true }
                    return consumed ? nil : event
            }
        }

        private func stopDragMonitor() {
            if let dragMonitor { NSEvent.removeMonitor(dragMonitor); self.dragMonitor = nil }
        }

        private func dragOrRelease(_ event: NSEvent) -> Bool {
            guard let mask = Self.mask(for: event), let input, input.buttons & mask != 0 else { return false }
            guard focused, let point = pixel(for: event, clamp: true) else { releaseInput(); return true }
            switch event.type {
            case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: input.move(to: point)
            default:
                input.button(mask, down: false, at: point)
                if input.buttons == 0 { stopDragMonitor() }
            }
            return true
        }

        override func scrollWheel(with event: NSEvent) {
            guard focused, let input, let point = pixel(for: event) else { return }
            syncModifiers(event)
            if event.phase.contains(.began) { wheelX = 0; wheelY = 0 }
            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 / 32 : 1
            let x = Self.notches(event.scrollingDeltaX * scale, remainder: &wheelX)
            let y = Self.notches(event.scrollingDeltaY * scale, remainder: &wheelY)
            for _ in 0..<abs(y) { input.scroll(y > 0 ? 8 : 16, at: point) }
            for _ in 0..<abs(x) { input.scroll(x > 0 ? 32 : 64, at: point) }
        }

        private static func notches(_ delta: CGFloat, remainder: inout CGFloat) -> Int {
            guard delta.isFinite else { return 0 }
            let accumulated = min(8, max(-8, delta)) + remainder
            let count = Int(accumulated)
            remainder = accumulated - CGFloat(count)
            return count
        }

        // MARK: Keyboard

        override func keyDown(with event: NSEvent) {
            // Command shortcuts belong to FastShell/macOS, not the remote desktop.
            guard focused, !event.modifierFlags.contains(.command), let symbol = Self.keysym(for: event) else {
                super.keyDown(with: event)
                return
            }
            syncModifiers(event)
            input?.keyDown(code: event.keyCode, symbol: symbol, isRepeat: event.isARepeat)
        }

        override func keyUp(with event: NSEvent) {
            if input?.keyUp(code: event.keyCode) != true { super.keyUp(with: event) }
        }

        override func flagsChanged(with event: NSEvent) {
            guard focused else { super.flagsChanged(with: event); return }
            syncModifiers(event)
            if Int(event.keyCode) == kVK_CapsLock {
                input?.keyDown(code: event.keyCode, symbol: 0xffe5)
                input?.keyUp(code: event.keyCode)
            }
        }

        private func syncModifiers(_ event: NSEvent) {
            guard let input else { return }
            let flags = event.modifierFlags
            let localShortcut = flags.contains(.command)
            for (flag, left, right, leftMask, rightMask, symbol) in Self.modifiers {
                // NX_DEVICE* low bits split the aggregate AppKit modifier by side.
                let active = flags.contains(flag) && !localShortcut
                let rightDown = active && flags.rawValue & rightMask != 0
                let leftDown = active && (flags.rawValue & leftMask != 0 || !rightDown)
                if !leftDown { input.keyUp(code: left) }
                if !rightDown { input.keyUp(code: right) }
                if leftDown { input.keyDown(code: left, symbol: symbol) }
                if rightDown { input.keyDown(code: right, symbol: symbol + 1) }
            }
        }

        private static let modifiers: [(NSEvent.ModifierFlags, UInt16, UInt16, UInt, UInt, UInt32)] = [
            (.shift, UInt16(kVK_Shift), UInt16(kVK_RightShift), 0x0002, 0x0004, 0xffe1),
            (.control, UInt16(kVK_Control), UInt16(kVK_RightControl), 0x0001, 0x2000, 0xffe3),
            (.option, UInt16(kVK_Option), UInt16(kVK_RightOption), 0x0020, 0x0040, 0xffe9),
        ]

        private static let special: [Int: UInt32] = [
            kVK_ANSI_KeypadEnter: 0xff8d, kVK_Return: 0xff0d, kVK_Tab: 0xff09,
            kVK_ForwardDelete: 0xffff, kVK_Delete: 0xff08, kVK_Escape: 0xff1b,
            kVK_PageUp: 0xff55, kVK_PageDown: 0xff56, kVK_Home: 0xff50, kVK_End: 0xff57,
            kVK_LeftArrow: 0xff51, kVK_UpArrow: 0xff52, kVK_RightArrow: 0xff53, kVK_DownArrow: 0xff54,
            kVK_F1: 0xffbe, kVK_F2: 0xffbf, kVK_F3: 0xffc0, kVK_F4: 0xffc1, kVK_F5: 0xffc2,
            kVK_F6: 0xffc3, kVK_F7: 0xffc4, kVK_F8: 0xffc5, kVK_F9: 0xffc6, kVK_F10: 0xffc7,
            kVK_F11: 0xffc8, kVK_F12: 0xffc9, kVK_F13: 0xffca, kVK_F14: 0xffcb, kVK_F15: 0xffcc,
            kVK_F16: 0xffcd, kVK_F17: 0xffce, kVK_F18: 0xffcf, kVK_F19: 0xffd0, kVK_F20: 0xffd1,
            kVK_ANSI_Keypad0: 0xffb0, kVK_ANSI_Keypad1: 0xffb1, kVK_ANSI_Keypad2: 0xffb2,
            kVK_ANSI_Keypad3: 0xffb3, kVK_ANSI_Keypad4: 0xffb4, kVK_ANSI_Keypad5: 0xffb5,
            kVK_ANSI_Keypad6: 0xffb6, kVK_ANSI_Keypad7: 0xffb7, kVK_ANSI_Keypad8: 0xffb8,
            kVK_ANSI_Keypad9: 0xffb9, kVK_ANSI_KeypadDecimal: 0xffae, kVK_ANSI_KeypadPlus: 0xffab,
            kVK_ANSI_KeypadMinus: 0xffad, kVK_ANSI_KeypadMultiply: 0xffaa, kVK_ANSI_KeypadDivide: 0xffaf,
            kVK_ANSI_KeypadEquals: 0xffbd, kVK_ANSI_KeypadClear: 0xff0b,
        ]

        private static func keysym(for event: NSEvent) -> UInt32? {
            if let symbol = special[Int(event.keyCode)] { return symbol }
            guard let characters = event.charactersIgnoringModifiers?.precomposedStringWithCanonicalMapping.unicodeScalars,
                  characters.count == 1, let value = characters.first?.value, value >= 0x20,
                  !(0x7f...0x9f).contains(value), !(0xf700...0xf8ff).contains(value) else { return nil }
            return value <= 0xff ? value : 0x0100_0000 | value
        }
    }
}
