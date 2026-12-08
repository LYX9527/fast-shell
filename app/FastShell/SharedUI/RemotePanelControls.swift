import AppKit
import Observation
import SwiftUI

/// Linear, byte-proportional fill. An unknown total keeps the track empty.
struct FileTransferMeter: View {
    let fraction: Double?

    var body: some View {
        GeometryReader { geometry in
            Rectangle().fill(PanelPalette.track)
                .overlay(alignment: .leading) {
                    Rectangle().fill(PanelPalette.accent)
                        .frame(width: geometry.size.width * (fraction ?? 0))
                }
                .clipShape(Capsule())
        }
        .frame(height: 5)
        .transaction { $0.disablesAnimations = true; $0.animation = nil }
    }
}

enum PanelPalette {
    static let surface = rgb(0x262628)
    static let listing = rgb(0x212125)
    static let ink = rgb(0xece9ee)
    static let muted = rgb(0xb9b5bf)
    static let track = rgb(0x3b3a40)
    static let accent = rgb(0xb8a7d9)
    static let selected = rgb(0x3b334b)
    static let hover = rgb(0x35343a)
    static let good = rgb(0x87cbb0)
    static let warning = rgb(0xf2cb8e)
    static let error = rgb(0xf6a49c)

    private static func rgb(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255)
    }
}

struct PanelRule: View {
    var body: some View { Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true) }
}

struct PanelNote: View {
    private let message: WorkbenchDisplayText
    let color: Color
    init(_ message: LocalizedStringResource, color: Color = PanelPalette.muted) {
        self.message = .resource(message); self.color = color
    }
    init(verbatim message: String, color: Color = PanelPalette.muted) {
        self.message = .verbatim(message); self.color = color
    }
    var body: some View {
        message.text.font(.system(size: 10)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }
}

struct PanelIconButton: View {
    let symbol: String
    private let title: WorkbenchDisplayText
    let action: @MainActor () -> Void
    init(_ symbol: String, _ title: LocalizedStringResource, action: @escaping @MainActor () -> Void) {
        self.symbol = symbol
        self.title = .resource(title)
        self.action = action
    }
    init(_ symbol: String, verbatim title: String, action: @escaping @MainActor () -> Void) {
        self.symbol = symbol
        self.title = .verbatim(title)
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11)).frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).controlSize(.small).foregroundStyle(PanelPalette.accent)
        .padding(2).help(title.text).accessibilityLabel(title.text)
    }
}

struct PanelRowStyle: ButtonStyle {
    let selected: Bool
    var wide = false
    @Environment(\.isEnabled) var enabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.padding(.horizontal, 5).frame(minHeight: wide ? 28 : 23).contentShape(Rectangle())
            .background(selected || (enabled && (hovering || configuration.isPressed)) ? PanelPalette.selected : .clear,
                        in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(enabled ? PanelPalette.ink : PanelPalette.muted)
            .onHover { hovering = $0 }
    }
}

@MainActor @Observable
final class PanelWindow {
    weak var value: NSWindow?
}

/// Tracks the hosting window rather than NSApp.keyWindow, which can belong to another workspace.
struct PanelWindowProbe: NSViewRepresentable {
    let report: @MainActor (NSWindow?, Bool) -> Void

    func makeNSView(context: Context) -> Probe { Probe(frame: .zero) }
    func updateNSView(_ view: Probe, context: Context) { view.report = report }

    final class Probe: NSView {
        var report: (@MainActor (NSWindow?, Bool) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let notifications = NotificationCenter.default
            notifications.removeObserver(self)
            if let window {
                for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                             NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                             NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
                    let source: AnyObject = (name == NSApplication.didBecomeActiveNotification || name == NSApplication.didResignActiveNotification)
                        ? NSApplication.shared : window
                    notifications.addObserver(self, selector: #selector(activityChanged(_:)), name: name, object: source)
                }
            }
            // Attachment can happen during a SwiftUI update; defer its first state report.
            Task { @MainActor [weak self] in self?.reportActivity() }
        }

        @objc private func activityChanged(_ notification: Notification) {
            if notification.name == NSWindow.didResignKeyNotification || notification.name == NSWindow.didMiniaturizeNotification ||
                notification.name == NSApplication.didResignActiveNotification {
                report?(window, false)
            } else { reportActivity() }
        }

        private func reportActivity() {
            report?(window, window?.isKeyWindow == true && window?.isMiniaturized == false && NSApp.isActive)
        }
    }
}
