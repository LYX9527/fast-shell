import AppKit
import SwiftUI

/// Detects Swift structured concurrency `CancellationError` or cancelled URL/task errors so
/// switching tabs or closing sheets while a request is in flight never surfaces as a user-facing error.
nonisolated func isWorkbenchCancellation(_ error: Error) -> Bool {
    if error is CancellationError || Task.isCancelled { return true }
    if let urlErr = error as? URLError, urlErr.code == .cancelled { return true }
    let ns = error as NSError
    return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
}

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
            .background(PanelPalette.field, in: RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5).strokeBorder(focused ? PanelPalette.accent : PanelPalette.track)
                    .allowsHitTesting(false)
            }
            .opacity(enabled ? 1 : 0.55)
    }
}

/// Unified template SVG icon backed by `Assets.xcassets/UIIcon-<name>.imageset`.
struct WorkbenchSVGIcon: View {
    let name: String
    var size: CGFloat = 12

    init(_ name: String, size: CGFloat = 12) {
        self.name = name
        self.size = size
    }

    var body: some View {
        Image("UIIcon-\(name)")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Unified official vendor/product brand SVG icon backed by `Assets.xcassets/BrandIcon-<brand>.imageset`.
struct VendorBrandIcon: View {
    let brand: String
    var size: CGFloat = 15

    init(_ brand: String, size: CGFloat = 15) {
        self.brand = brand
        self.size = size
    }

    var body: some View {
        Image("BrandIcon-\(brand)")
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct WorkbenchAction: View {
    private let title: WorkbenchDisplayText
    let systemImage: String?
    let svgIcon: String?
    let primary: Bool
    let destructive: Bool
    let compact: Bool
    let shortcut: KeyboardShortcut?
    let action: @MainActor () -> Void
    @FocusState private var focused: Bool

    init(_ title: LocalizedStringResource, systemImage: String? = nil, svgIcon: String? = nil, primary: Bool = false, destructive: Bool = false, compact: Bool = false,
         shortcut: KeyboardShortcut? = nil, action: @escaping @MainActor () -> Void) {
        self.init(.resource(title), systemImage: systemImage, svgIcon: svgIcon, primary: primary, destructive: destructive, compact: compact, shortcut: shortcut, action: action)
    }

    init(verbatim title: String, systemImage: String? = nil, svgIcon: String? = nil, primary: Bool = false, destructive: Bool = false, compact: Bool = false,
         shortcut: KeyboardShortcut? = nil, action: @escaping @MainActor () -> Void) {
        self.init(.verbatim(title), systemImage: systemImage, svgIcon: svgIcon, primary: primary, destructive: destructive, compact: compact, shortcut: shortcut, action: action)
    }

    private init(_ title: WorkbenchDisplayText, systemImage: String?, svgIcon: String?, primary: Bool, destructive: Bool, compact: Bool,
                 shortcut: KeyboardShortcut?, action: @escaping @MainActor () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.svgIcon = svgIcon
        self.primary = primary
        self.destructive = destructive
        self.compact = compact
        self.shortcut = shortcut
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let svgIcon {
                    WorkbenchSVGIcon(svgIcon, size: compact ? 11 : 12.5)
                } else if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: compact ? 10 : 11, weight: (primary || destructive) ? .semibold : .medium))
                        .accessibilityHidden(true)
                }
                title.text.font(.system(size: compact ? 11 : 12, weight: (primary || destructive) ? .semibold : .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, compact ? 8 : 12)
            .frame(minWidth: compact ? 0 : 58, minHeight: compact ? 23 : 28)
        }
        .buttonStyle(WorkbenchActionStyle(primary: primary, destructive: destructive, focused: focused))
        .focused($focused).focusEffectDisabled()
        .keyboardShortcut(shortcut)
    }
}

private struct WorkbenchActionStyle: ButtonStyle {
    let primary: Bool
    let destructive: Bool
    let focused: Bool
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 5)
        let fill: Color = destructive
            ? PanelPalette.error.opacity(0.16)
            : (primary ? PanelPalette.primaryAction : PanelPalette.action)
        let highlight: Color = destructive
            ? PanelPalette.error.opacity(0.26)
            : (primary ? PanelPalette.primaryActionHover : PanelPalette.actionHover)
        let border: Color = destructive
            ? PanelPalette.error.opacity(0.55)
            : (primary ? PanelPalette.accent.opacity(0.6) : PanelPalette.muted.opacity(0.25))
        configuration.label
            .foregroundStyle(destructive ? PanelPalette.error : PanelPalette.ink)
            .background(enabled && hovering ? highlight : fill, in: shape)
            .overlay { shape.fill(.black.opacity(configuration.isPressed ? 0.18 : 0)).allowsHitTesting(false) }
            .overlay { shape.strokeBorder(focused && enabled ? PanelPalette.accent : border).allowsHitTesting(false) }
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.52)
            .onHover { hovering = $0 }
    }
}

/// Custom system-themed segmented tab bar replacing macOS native blue `.pickerStyle(.segmented)`.
struct WorkbenchSegmentedTabs<Value: Hashable>: View {
    @Binding var selection: Value
    let items: [(Value, String)]
    var expand: Bool = true
    @Environment(\.isEnabled) private var enabled

    init(selection: Binding<Value>, items: [(Value, String)], expand: Bool = true) {
        self._selection = selection
        self.items = items
        self.expand = expand
    }

    init(selection: Binding<Value>, items: [Value], expand: Bool = true, label: (Value) -> String) {
        self._selection = selection
        self.items = items.map { ($0, label($0)) }
        self.expand = expand
    }

    init(selection: Binding<Value>, options: [Value], expand: Bool = true, label: (Value) -> String) {
        self._selection = selection
        self.items = options.map { ($0, label($0)) }
        self.expand = expand
    }

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                Segment(
                    title: item.1,
                    selected: selection == item.0,
                    expand: expand,
                    enabled: enabled
                ) {
                    selection = item.0
                }
            }
        }
        .padding(2.5)
        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(PanelPalette.track)
                .allowsHitTesting(false)
        }
        .opacity(enabled ? 1 : 0.55)
    }

    private struct Segment: View {
        let title: String
        let selected: Bool
        let expand: Bool
        let enabled: Bool
        let action: () -> Void
        @State private var hovering = false

        var body: some View {
            Button(action: action) {
                Text(verbatim: title)
                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .frame(maxWidth: expand ? .infinity : nil, minHeight: 22)
                    .foregroundStyle(selected ? PanelPalette.ink : (hovering && enabled ? PanelPalette.ink : PanelPalette.muted))
                    .background(
                        selected ? PanelPalette.primaryAction : (hovering && enabled ? PanelPalette.hover : .clear),
                        in: RoundedRectangle(cornerRadius: 4.5)
                    )
                    .overlay {
                        if selected {
                            RoundedRectangle(cornerRadius: 4.5)
                                .strokeBorder(PanelPalette.accent.opacity(0.6))
                                .allowsHitTesting(false)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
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

/// Custom system-themed animated purple-copper pill switch replacing `.toggleStyle(.switch)`.
struct WorkbenchSwitch: View {
    private let title: WorkbenchDisplayText?
    @Binding var isOn: Bool
    var compact: Bool = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    init(_ title: LocalizedStringResource, isOn: Binding<Bool>, compact: Bool = false) {
        self.title = .resource(title)
        self._isOn = isOn
        self.compact = compact
    }

    init(verbatim title: String, isOn: Binding<Bool>, compact: Bool = false) {
        self.title = .verbatim(title)
        self._isOn = isOn
        self.compact = compact
    }

    init(isOn: Binding<Bool>, compact: Bool = false) {
        self.title = nil
        self._isOn = isOn
        self.compact = compact
    }

    var body: some View {
        let trackWidth: CGFloat = compact ? 28 : 34
        let trackHeight: CGFloat = compact ? 16 : 19
        let knobSize: CGFloat = compact ? 12 : 14.5
        let travel = (trackWidth - knobSize) / 2 - 2

        Button {
            withAnimation(WorkbenchMotion.inlineChange(reduceMotion: reduceMotion)) {
                isOn.toggle()
            }
        } label: {
            HStack(spacing: 7) {
                ZStack {
                    Capsule()
                        .fill(
                            isOn
                                ? LinearGradient(
                                    colors: [PanelPalette.accent, PanelPalette.copper],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                                : LinearGradient(
                                    colors: [hovering && enabled ? PanelPalette.hover : PanelPalette.listing],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                        )
                        .frame(width: trackWidth, height: trackHeight)
                        .overlay {
                            Capsule()
                                .strokeBorder(isOn ? PanelPalette.copper.opacity(0.65) : PanelPalette.edge.opacity(0.6), lineWidth: 1)
                        }
                    Circle()
                        .fill(Color.white)
                        .shadow(color: .black.opacity(0.22), radius: 1.2, y: 0.6)
                        .frame(width: knobSize, height: knobSize)
                        .offset(x: isOn ? travel : -travel)
                }
                if let title {
                    title.text
                        .font(.system(size: compact ? 11 : 12, weight: .medium))
                        .foregroundStyle(PanelPalette.ink)
                        .lineLimit(2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.52)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(isOn ? Text("已开启") : Text("已关闭"))
    }
}

/// Custom rounded-square checkmark control replacing native `.toggleStyle(.checkbox)`.
struct WorkbenchCheckbox: View {
    private let title: WorkbenchDisplayText?
    @Binding var isOn: Bool
    var compact: Bool = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    init(_ title: LocalizedStringResource, isOn: Binding<Bool>, compact: Bool = false) {
        self.title = .resource(title)
        self._isOn = isOn
        self.compact = compact
    }

    init(verbatim title: String, isOn: Binding<Bool>, compact: Bool = false) {
        self.title = .verbatim(title)
        self._isOn = isOn
        self.compact = compact
    }

    init(isOn: Binding<Bool>, compact: Bool = false) {
        self.title = nil
        self._isOn = isOn
        self.compact = compact
    }

    var body: some View {
        let boxSize: CGFloat = compact ? 14 : 15.5
        Button {
            withAnimation(WorkbenchMotion.inlineChange(reduceMotion: reduceMotion)) {
                isOn.toggle()
            }
        } label: {
            HStack(spacing: title == nil ? 0 : 7) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(isOn ? PanelPalette.accent : (hovering && enabled ? PanelPalette.hover : PanelPalette.field))
                    .frame(width: boxSize, height: boxSize)
                    .overlay {
                        RoundedRectangle(cornerRadius: 4)
                            .strokeBorder(
                                isOn ? PanelPalette.accent : (hovering && enabled ? PanelPalette.accent.opacity(0.75) : PanelPalette.edge),
                                lineWidth: 1.1
                            )
                    }
                    .overlay {
                        if isOn {
                            Image(systemName: "checkmark")
                                .font(.system(size: compact ? 8.5 : 9.5, weight: .bold))
                                .foregroundStyle(Color.white)
                        }
                    }
                if let title {
                    title.text
                        .font(.system(size: compact ? 11 : 12))
                        .foregroundStyle(PanelPalette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.5)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : [.isButton])
        .accessibilityValue(isOn ? Text("已勾选") : Text("未勾选"))
    }
}
