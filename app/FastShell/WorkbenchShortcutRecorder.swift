import AppKit
import SwiftUI

/// A click-to-record control for the existing portable workbench shortcut format.
struct WorkbenchShortcutRecorder: View {
    let title: LocalizedStringResource
    let shortcut: WorkbenchShortcut?
    let isRecording: Bool
    let toggleRecording: () -> Void
    let cancel: () -> Void
    let record: (NSEvent) -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        Button(action: toggleRecording) {
            HStack(spacing: 4) {
                if isRecording {
                    Text("按下组合键…").fontWeight(.medium).foregroundStyle(PanelPalette.accent)
                } else if let shortcut, !shortcut.keycaps.isEmpty {
                    ForEach(Array(shortcut.keycaps.enumerated()), id: \.offset) { _, cap in
                        Text(verbatim: cap.glyph)
                            .font(.system(size: 13, weight: .medium))
                            .frame(minWidth: 22, minHeight: 22)
                            .background(PanelPalette.surface, in: .rect(cornerRadius: 4))
                            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(PanelPalette.muted.opacity(0.26)) }
                    }
                } else {
                    Text("已停用").foregroundStyle(PanelPalette.muted)
                }
                Spacer(minLength: 4)
                Image(systemName: isRecording ? "record.circle" : "pencil")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isRecording ? PanelPalette.accent : PanelPalette.muted)
            }
            .accessibilityHidden(true)
            .padding(.horizontal, 7).frame(height: 32)
            .background(PanelPalette.listing, in: .rect(cornerRadius: 5))
            .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(isRecording ? PanelPalette.accent : PanelPalette.track) }
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchButton(ink: PanelPalette.ink))
        .accessibilityLabel(Text(title))
        .accessibilityValue(accessibleValue)
        .accessibilityHint(Text("录制快捷键；按 Esc 取消。"))
        .help(Text("录制快捷键；按 Esc 取消。"))
        .background {
            if isRecording { ShortcutKeyCapture(cancel: cancel, record: record) }
        }
    }

    private var accessibleValue: Text {
        if isRecording { return Text("按下组合键…") }
        guard let shortcut, !shortcut.keycaps.isEmpty else { return Text("已停用") }
        return Text(verbatim: shortcut.keycaps.map { cap in
            cap.spokenName.map { WorkbenchLocalization.string($0, locale: locale) } ?? cap.glyph
        }.joined(separator: ", "))
    }
}

extension WorkbenchShortcut {
    /// Interpret the current keyboard layout without Shift/Option changing the base character.
    init?(recording event: NSEvent) {
        let flags = event.modifierFlags
        let modifiers: [(NSEvent.ModifierFlags, String)] = [(.command, "cmd"), (.control, "ctrl"),
                                                            (.option, "opt"), (.shift, "shift")]
        let neutral = event.characters(byApplyingModifiers: [])
        let base = neutral.flatMap { $0.isEmpty ? nil : $0 } ?? event.charactersIgnoringModifiers ?? ""
        let named = [" ": "space", "\\": "backslash", "-": "minus", "=": "equals", ".": "period", ",": "comma"]
        let key: String
        switch event.keyCode {
        // AppKit's character translation can omit virtual arrow keys.
        case 123: key = "left"
        case 124: key = "right"
        case 125: key = "down"
        case 126: key = "up"
        default:
            if let name = named[base] { key = name }
            else {
                // A single event cannot supply separators or a disabled binding.
                guard base.utf8.count == 1 else { return nil }
                key = base.lowercased()
            }
        }
        self.init((modifiers.compactMap { flags.contains($0.0) ? $0.1 : nil } + [key]).joined(separator: "+"))
    }
}

/// Only listens for events in the key window for the lifetime of the active recorder.
private struct ShortcutKeyCapture: NSViewRepresentable {
    let cancel: () -> Void
    let record: (NSEvent) -> Void

    func makeNSView(context: Context) -> CaptureView {
        let view = CaptureView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: CaptureView, context: Context) {
        view.cancel = cancel
        view.record = record
    }

    static func dismantleNSView(_ view: CaptureView, coordinator: ()) { view.stop() }

    final class CaptureView: NSView {
        var cancel: (() -> Void)?
        var record: ((NSEvent) -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            stop()
            super.viewWillMove(toWindow: newWindow)
            guard let newWindow else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(resigned),
                                                   name: NSWindow.didResignKeyNotification, object: newWindow)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
                let consumed = MainActor.assumeIsolated { self?.consume(event) ?? false }
                return consumed ? nil : event
            }
        }

        private func consume(_ event: NSEvent) -> Bool {
            guard let window, event.window === window, window.isKeyWindow, window.attachedSheet == nil else { return false }
            if event.type != .keyDown {
                if !bounds.contains(convert(event.locationInWindow, from: nil)) { stop(); cancel?() }
                return false
            }
            switch event.keyCode {
            case 53: // Escape cancels without editing.
                stop(); cancel?()
                return true
            case 48 where !event.modifierFlags.contains(.command): // Leave Tab available for focus traversal.
                stop(); cancel?()
                return false
            default:
                if !event.isARepeat { record?(event) }
                return true
            }
        }

        @objc private func resigned() { stop(); cancel?() }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            NotificationCenter.default.removeObserver(self)
        }
    }
}
