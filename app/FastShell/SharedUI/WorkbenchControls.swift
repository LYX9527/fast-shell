import AppKit
import SwiftUI

struct WorkbenchButton: ButtonStyle {
    var ink: Color
    var fill: Color = .clear
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        Face(label: configuration.label, ink: ink, fill: fill, pressed: configuration.isPressed, enabled: enabled)
    }

    private struct Face<Label: View>: View {
        let label: Label
        let ink: Color
        let fill: Color
        let pressed: Bool
        let enabled: Bool
        @State private var hovering = false

        var body: some View {
            label.foregroundStyle(ink)
                .background(enabled && (hovering || pressed) ? PanelPalette.hover : fill,
                            in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
                .opacity(enabled ? 1 : 0.57)
                .onHover { hovering = $0 }
        }
    }
}

/// Shared motion for user-initiated workbench panels. Never animate terminal output or dragging.
enum WorkbenchMotion {
    static func panel(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.18)
    }

    static func inlineChange(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.12)
    }

    static func dock(from edge: Edge, reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .identity : .move(edge: edge).combined(with: .opacity)
    }

    static func inline(reduceMotion: Bool) -> AnyTransition { reduceMotion ? .identity : .opacity }
}

/// An activity indicator, not a measurement of how much work has completed.
struct WorkbenchActivityLine: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var height: CGFloat = 3

    var body: some View {
        Group {
            if reduceMotion {
                track(position: 0.5)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 24)) { context in
                    let cycle = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.1)
                    track(position: (1 - cos(cycle * (2 * .pi / 2.1))) / 2)
                }
            }
        }.frame(height: height).accessibilityHidden(true)
    }

    private func track(position: Double) -> some View {
        GeometryReader { geometry in
            let mark = geometry.size.width * 0.27
            Capsule().fill(PanelPalette.track)
                .overlay(alignment: .leading) {
                    Capsule().fill(PanelPalette.accent).frame(width: mark)
                        .offset(x: (geometry.size.width - mark) * position)
                }
        }
    }
}

/// The strongest search hit uses the same color in connection results and the terminal.
@MainActor enum WorkbenchSearchAppearance {
    static let hit = color(0xf0af8b)
    static let hitInk = color(0x241a18)

    static func color(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
}

/// Native text editing with the shared workbench control size.
struct WorkbenchField: View {
    let label: String
    @Binding var text: String
    var placeholder: String = ""
    var secure = false
    var autofocus = false
    var icon: String? = nil
    var onSubmit: (() -> Void)? = nil
    var onFocus: (() -> Void)? = nil
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 7) {
            if let icon {
                Image(systemName: icon).foregroundStyle(PanelPalette.muted).accessibilityHidden(true)
            }
            Group {
                if secure { SecureField(label, text: $text, prompt: hint) }
                else { TextField(label, text: $text, prompt: hint) }
            }
            .textFieldStyle(.plain).focused($focused).focusEffectDisabled()
            .onSubmit { onSubmit?() }
        }
        .modifier(WorkbenchControlChrome(focused: focused))
        .onAppear { if autofocus { focused = true } }
        .onChange(of: autofocus) { _, active in if active { focused = true } }
        .onChange(of: focused) { _, active in if active { onFocus?() } }
    }

    private var hint: Text { Text(placeholder).foregroundStyle(PanelPalette.muted) }
}

struct WorkbenchControlChrome: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    let focused: Bool

    func body(content: Content) -> some View {
        content
            .font(.system(size: 12)).foregroundStyle(PanelPalette.ink).tint(PanelPalette.accent)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 28)
            .background(Color(nsColor: WorkbenchControlSurface.field), in: RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5).strokeBorder(focused ? PanelPalette.accent : PanelPalette.track)
                    .allowsHitTesting(false)
            }
            .opacity(enabled ? 1 : 0.55)
    }
}

enum WorkbenchControlSurface {
    static let field = NSColor(srgbRed: 33 / 255.0, green: 33 / 255.0, blue: 37 / 255.0, alpha: 1)
}

struct WorkbenchAction: View {
    private let title: WorkbenchDisplayText
    let primary: Bool
    let compact: Bool
    let shortcut: KeyboardShortcut?
    let action: @MainActor () -> Void
    @FocusState private var focused: Bool

    init(_ title: LocalizedStringResource, primary: Bool = false, compact: Bool = false,
         shortcut: KeyboardShortcut? = nil, action: @escaping @MainActor () -> Void) {
        self.init(.resource(title), primary: primary, compact: compact, shortcut: shortcut, action: action)
    }

    init(verbatim title: String, primary: Bool = false, compact: Bool = false,
         shortcut: KeyboardShortcut? = nil, action: @escaping @MainActor () -> Void) {
        self.init(.verbatim(title), primary: primary, compact: compact, shortcut: shortcut, action: action)
    }

    private init(_ title: WorkbenchDisplayText, primary: Bool, compact: Bool,
                 shortcut: KeyboardShortcut?, action: @escaping @MainActor () -> Void) {
        self.title = title
        self.primary = primary
        self.compact = compact
        self.shortcut = shortcut
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            title.text.font(.system(size: compact ? 11 : 12, weight: primary ? .semibold : .medium))
                .padding(.horizontal, compact ? 8 : 12)
                .frame(minWidth: compact ? 0 : 58, minHeight: compact ? 23 : 28)
        }
        .buttonStyle(WorkbenchActionStyle(primary: primary, focused: focused))
        .focused($focused).focusEffectDisabled()
        .keyboardShortcut(shortcut)
    }
}

private struct WorkbenchActionStyle: ButtonStyle {
    let primary: Bool
    let focused: Bool
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 5)
        let fill = primary ? Color(red: 82 / 255, green: 66 / 255, blue: 97 / 255)
                           : Color(red: 47 / 255, green: 45 / 255, blue: 52 / 255)
        let highlight = primary ? Color(red: 105 / 255, green: 86 / 255, blue: 124 / 255)
                                : Color(red: 64 / 255, green: 60 / 255, blue: 72 / 255)
        let border = primary ? PanelPalette.accent.opacity(0.6) : PanelPalette.muted.opacity(0.25)
        configuration.label
            .foregroundStyle(PanelPalette.ink)
            .background(enabled && hovering ? highlight : fill, in: shape)
            .overlay { shape.fill(.black.opacity(configuration.isPressed ? 0.18 : 0)).allowsHitTesting(false) }
            .overlay { shape.strokeBorder(focused && enabled ? PanelPalette.accent : border).allowsHitTesting(false) }
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.52)
            .onHover { hovering = $0 }
    }
}

struct WorkbenchFormActions<Actions: View>: View {
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        VStack(spacing: 9) {
            Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                actions()
            }
        }
    }
}
