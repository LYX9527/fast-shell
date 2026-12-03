import AppKit
import Observation
import SwiftUI

@MainActor
enum FastShellBrand {
    static let icon: NSImage? = {
        // Read the packaged artwork directly; the running app's system icon can still be the placeholder.
        let bundle = Bundle.main
        let file = bundle.object(forInfoDictionaryKey: "CFBundleIconFile") as? String ?? "AppIcon"
        let name = file.hasSuffix(".icns") ? String(file.dropLast(5)) : file
        return bundle.url(forResource: name, withExtension: "icns").flatMap { NSImage(contentsOf: $0) }
    }()

    static func showAbout() {
        let github = "https://github.com/LYX9527"
        let email = "fp4u5h7k@gmail.com"
        let centered = NSMutableParagraphStyle()
        centered.alignment = .center
        centered.lineSpacing = 3
        let credits = NSMutableAttributedString(string: "一个不止 Shell 的 Shell 工具\n\n", attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
        ])
        credits.append(aboutLink(github, destination: github, iconName: "AboutGitHub"))
        credits.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 11)]))
        credits.append(aboutLink(email, destination: "mailto:\(email)", iconName: "AboutMail"))
        credits.addAttribute(.paragraphStyle, value: centered, range: NSRange(location: 0, length: credits.length))
        var options: [NSApplication.AboutPanelOptionKey: Any] = [.credits: credits]
        if let icon { options[.applicationIcon] = icon }
        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    private static func aboutLink(_ title: String, destination: String, iconName: String) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: 11)
        let line = NSMutableAttributedString()
        if let icon = NSImage(named: iconName) {
            let attachment = NSTextAttachment()
            attachment.image = icon
            attachment.bounds = CGRect(x: 0, y: -2, width: 13, height: 13)
            line.append(NSAttributedString(attachment: attachment))
            line.append(NSAttributedString(string: "\u{00a0}\u{00a0}"))
        }
        line.append(NSAttributedString(string: title))
        let range = NSRange(location: 0, length: line.length)
        line.addAttribute(.font, value: font, range: range)
        if let url = URL(string: destination) { line.addAttribute(.link, value: url, range: range) }
        return line
    }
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

@MainActor
enum SavedPasswordClipboard {
    static func copy(_ password: String, to board: NSPasteboard = .general) -> Bool {
        let item = NSPasteboardItem()
        item.setString(password, forType: .string)
        item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        board.prepareForNewContents(with: .currentHostOnly)
        guard board.writeObjects([item]) else { return false }
        let change = board.changeCount
        Task { @MainActor in
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            if board.changeCount == change { board.clearContents() }
        }
        return true
    }
}

struct WorkbenchToast: Identifiable {
    let id = UUID()
    let text: String
    let icon: String

    static func copied(_ text: String = "已复制到剪贴板") -> Self { .init(text: text, icon: "doc.on.doc") }
    static func pasted(_ text: String = "已粘贴到终端") -> Self { .init(text: text, icon: "clipboard") }
}

@Observable @MainActor final class WorkbenchToastCenter {
    private(set) var current: WorkbenchToast?

    func show(_ toast: WorkbenchToast) { current = toast }
    func expire(_ id: UUID) {
        if current?.id == id { current = nil }
    }
}

private struct WorkbenchToastKey: EnvironmentKey {
    static let defaultValue: WorkbenchToastCenter? = nil
}

extension EnvironmentValues {
    var workbenchToast: WorkbenchToastCenter? {
        get { self[WorkbenchToastKey.self] }
        set { self[WorkbenchToastKey.self] = newValue }
    }
}

struct WorkbenchToastHost: ViewModifier {
    let center: WorkbenchToastCenter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.environment(\.workbenchToast, center)
            .overlay(alignment: .top) {
                ZStack {
                    if let toast = center.current {
                        Label(toast.text, systemImage: toast.icon)
                            .font(.system(size: 12, weight: .semibold))
                            .labelStyle(.titleAndIcon).foregroundStyle(PanelPalette.ink)
                            .padding(.horizontal, 13).padding(.vertical, 8)
                            .background(Color(nsColor: WorkbenchSearchAppearance.color(0x352e3d)), in: Capsule())
                            .overlay { Capsule().strokeBorder(PanelPalette.accent.opacity(0.65)) }
                            .accessibilityIdentifier("workbench-toast")
                            .transition(.opacity)
                    }
                }
                .padding(.top, 12)
                .allowsHitTesting(false)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: center.current?.id)
                .task(id: center.current?.id) { @MainActor in
                    guard let toast = center.current else { return }
                    NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                         userInfo: [.announcement: toast.text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
                    do { try await Task.sleep(for: .seconds(1.75)) } catch { return }
                    center.expire(toast.id)
                }
                .onDisappear {
                    if let toast = center.current { center.expire(toast.id) }
                }
            }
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

struct WorkbenchDropdown<Value: Hashable, Leading: View>: View {
    let label: String
    @Binding var selection: Value
    let choices: [(Value, String)]
    @ViewBuilder var leading: () -> Leading
    @FocusState private var focused: Bool
    @State private var popup = WorkbenchPopup()
    @Environment(\.isEnabled) private var enabled

    private var title: String { choices.first(where: { $0.0 == selection })?.1 ?? "未选择" }

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 7) {
                leading()
                Text(verbatim: title).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                Image(systemName: popup.isOpen ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
            }
            .modifier(WorkbenchControlChrome(focused: focused || popup.isOpen))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).focused($focused).focusEffectDisabled().disabled(choices.isEmpty)
        .background(PopupAnchor(popup: popup))
        .onDisappear { popup.dismiss() }
        .onChange(of: enabled) { _, active in if !active { popup.dismiss() } }
        .onChange(of: choices.map(\.0)) { popup.dismiss() }
        .onChange(of: choices.map(\.1)) { popup.dismiss() }
        .accessibilityLabel(label).accessibilityValue(title)
    }

    private func toggle() {
        if popup.isOpen { popup.dismiss(); return }
        popup.show(title: nil, items: choices.map { value, caption in
            WorkbenchPopupItem(caption, checked: value == selection) { selection = value }
        })
    }
}

struct WorkbenchMenuButton<Label: View>: View {
    let label: String
    let items: () -> [WorkbenchPopupItem]
    @ViewBuilder var content: () -> Label
    @State private var popup = WorkbenchPopup()

    var body: some View {
        Button {
            if popup.isOpen { popup.dismiss() }
            else { popup.show(title: nil, items: items()) }
        } label: { content() }
        .background(PopupAnchor(popup: popup))
        .onDisappear { popup.dismiss() }
        .help(label).accessibilityLabel(label)
    }
}

extension WorkbenchDropdown where Leading == EmptyView {
    init(_ label: String, selection: Binding<Value>, choices: [(Value, String)]) {
        self.init(label: label, selection: selection, choices: choices, leading: { EmptyView() })
    }
}

struct ServerIconBadge: View {
    var preset: ServerIconPreset? = nil

    private var palette: (ink: Color, fill: Color) {
        switch preset {
        case .terminal: (rgb(0xffc7aa), rgb(0x473732))
        case .bastion: (rgb(0xd1bbf0), PanelPalette.selected)
        case .database: (rgb(0xa1dac7), rgb(0x2d443e))
        case .server: (rgb(0xaed1f4), rgb(0x303e50))
        case .some: (PanelPalette.accent, PanelPalette.selected)
        case nil: (rgb(0xd8d5de), rgb(0x38383e))
        }
    }

    private func rgb(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
              blue: Double(hex & 255) / 255)
    }

    var body: some View {
        ServerIconGlyph(preset: preset ?? .terminal, size: 13)
            .foregroundStyle(palette.ink)
            .frame(width: 17, height: 17)
            .background(palette.fill, in: RoundedRectangle(cornerRadius: 4))
            .accessibilityHidden(true)
    }
}

private struct ServerIconGlyph: View {
    let preset: ServerIconPreset
    let size: CGFloat

    var body: some View {
        (preset == .desktop ? Image(systemName: "display") : Image(preset.assetName)).renderingMode(.template)
            .resizable().scaledToFit().frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct ServerIconPicker: View {
    @Binding var selection: ServerIconPreset
    @FocusState private var focused: Bool
    @State private var presented = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 7) {
                ServerIconBadge(preset: selection)
                Text(selection.title)
                Spacer(minLength: 6)
                Image(systemName: presented ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
            }
            .modifier(WorkbenchControlChrome(focused: focused || presented))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).focused($focused).focusEffectDisabled()
        .onKeyPress(.return) { toggle(); return .handled }
        .accessibilityLabel("连接图标").accessibilityValue(selection.title)
        .accessibilityIdentifier("profile-icon-picker")
        .popover(isPresented: $presented) {
            ServerIconTray(selection: $selection) {
                presented = false
                focused = true
            }
        }
        .onChange(of: enabled) { _, active in if !active { presented = false } }
    }

    private func toggle() {
        guard enabled else { return }
        focused = true
        presented.toggle()
    }
}

private struct ServerIconTray: View {
    @Binding var selection: ServerIconPreset
    let close: @MainActor () -> Void
    @FocusState private var focused: ServerIconPreset?
    @State private var keyboardCell: ServerIconPreset?
    private let presets = ServerIconPreset.allCases
    private let columns = 5

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                ServerIconBadge(preset: selection)
                VStack(alignment: .leading, spacing: 1) {
                    Text("侧栏预览").font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                    Text(selection.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(PanelPalette.ink)
                }
                .accessibilityElement(children: .combine)
                Spacer()
                WorkbenchAction("完成", compact: true, action: close)
            }
            .padding(.horizontal, 1)

            // Thin shared rails make the options read as one palette, not separate cards.
            Grid(horizontalSpacing: 1, verticalSpacing: 1) {
                ForEach(0..<((presets.count + columns - 1) / columns), id: \.self) { row in
                    GridRow {
                        ForEach(presets.dropFirst(row * columns).prefix(columns), id: \.self) { preset in
                            cell(preset)
                        }
                    }
                }
            }
            .padding(1).background(PanelPalette.track)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .accessibilityElement(children: .contain).accessibilityLabel("连接图标")
        }
        .padding(12).fixedSize().background(PanelPalette.surface)
        .defaultFocus($focused, selection)
        .onAppear { keyboardCell = selection }
        .background(IconTrayKeys(handle: handleKey))
        .onExitCommand(perform: close)
    }

    private func cell(_ preset: ServerIconPreset) -> some View {
        let selected = selection == preset
        return Button { selection = preset; keyboardCell = preset } label: {
            VStack(spacing: 4) {
                ServerIconGlyph(preset: preset, size: 22)
                Text(preset.title).font(.system(size: 11, weight: selected ? .semibold : .regular))
            }
            .foregroundStyle(selected ? PanelPalette.ink : PanelPalette.muted)
            .frame(width: 64, height: 54)
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark").font(.system(size: 8, weight: .bold))
                        .foregroundStyle(PanelPalette.accent)
                        .padding(5).accessibilityHidden(true).allowsHitTesting(false)
                }
            }
        }
        .buttonStyle(ServerIconCellStyle(selected: selected, focused: (keyboardCell ?? focused) == preset))
        .focusable().focused($focused, equals: preset).focusEffectDisabled()
        .accessibilityLabel(preset.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("profile-icon-\(preset.rawValue)")
    }

    private func handleKey(_ key: UInt16) -> Bool {
        switch key {
        case 53: close(); return true // Escape
        case 36, 49, 76: // Return, Space, keypad Enter
            guard let target = keyboardCell ?? focused else { return false }
            selection = target
            return true
        case 48: // Let native focus navigation handle Tab.
            keyboardCell = nil
            return false
        case 123...126:
            guard let index = presets.firstIndex(of: keyboardCell ?? focused ?? selection) else { return false }
            let next: Int
            switch key {
            case 123 where index % columns > 0: next = index - 1
            case 124 where index % columns < columns - 1: next = index + 1
            case 125: next = index + columns
            case 126: next = index - columns
            default: return true
            }
            if presets.indices.contains(next) { keyboardCell = presets[next] }
            return true
        default: return false
        }
    }
}

/// Keep grid navigation scoped to the popover's window, not the editor behind it.
private struct IconTrayKeys: NSViewRepresentable {
    let handle: @MainActor (UInt16) -> Bool

    func makeNSView(context: Context) -> Probe { Probe(frame: .zero) }
    func updateNSView(_ view: Probe, context: Context) { view.handle = handle }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.stop() }

    final class Probe: NSView {
        var handle: (@MainActor (UInt16) -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let handled = MainActor.assumeIsolated {
                    guard let self, let window = self.window, window.isVisible, event.window === window,
                          event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return false }
                    if event.modifierFlags.contains(.shift), event.keyCode != 48 { return false }
                    return self.handle?(event.keyCode) == true
                }
                return handled ? nil : event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

private struct ServerIconCellStyle: ButtonStyle {
    let selected: Bool
    let focused: Bool
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(selected ? PanelPalette.selected : hovering || configuration.isPressed
                        ? PanelPalette.track : Color(nsColor: TerminalControlSurface.field))
            .overlay {
                Rectangle().strokeBorder(focused ? PanelPalette.ink : selected ? PanelPalette.accent : .clear,
                                         lineWidth: focused ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

private struct WorkbenchControlChrome: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    let focused: Bool

    func body(content: Content) -> some View {
        content
            .font(.system(size: 12)).foregroundStyle(PanelPalette.ink).tint(PanelPalette.accent)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 28)
            .background(Color(nsColor: TerminalControlSurface.field), in: RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5).strokeBorder(focused ? PanelPalette.accent : PanelPalette.track)
                    .allowsHitTesting(false)
            }
            .opacity(enabled ? 1 : 0.55)
    }
}

private enum TerminalControlSurface {
    static let field = NSColor(srgbRed: 33 / 255.0, green: 33 / 255.0, blue: 37 / 255.0, alpha: 1)
}

struct WorkbenchAction: View {
    let title: String
    let primary: Bool
    let compact: Bool
    let shortcut: KeyboardShortcut?
    let action: @MainActor () -> Void
    @FocusState private var focused: Bool

    init(_ title: String, primary: Bool = false, compact: Bool = false,
         shortcut: KeyboardShortcut? = nil, action: @escaping @MainActor () -> Void) {
        self.title = title
        self.primary = primary
        self.compact = compact
        self.shortcut = shortcut
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: compact ? 11 : 12, weight: primary ? .semibold : .medium))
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

struct WorkbenchPopupItem {
    let title: String
    let icon: String?
    let enabled: Bool
    let checked: Bool
    let destructive: Bool
    let separator: Bool
    let shortcutHint: String?
    let action: @MainActor () -> Void

    init(_ title: String, icon: String? = nil, enabled: Bool = true, checked: Bool = false,
         destructive: Bool = false, separator: Bool = false, shortcutHint: String? = nil,
         action: @escaping @MainActor () -> Void) {
        self.title = title
        self.icon = icon
        self.enabled = enabled
        self.checked = checked
        self.destructive = destructive
        self.separator = separator
        self.shortcutHint = shortcutHint
        self.action = action
    }
}

extension View {
    func workbenchContextMenu(_ title: String, items: @escaping () -> [WorkbenchPopupItem]) -> some View {
        workbenchContextMenu { _ in (title, items()) }
    }

    /// `location` is in the decorated view, or nil for the accessibility action.
    func workbenchContextMenu(at menu: @escaping (CGPoint?) -> (String, [WorkbenchPopupItem])) -> some View {
        modifier(WorkbenchContextMenu(menu: menu))
    }
}

private struct WorkbenchContextMenu: ViewModifier {
    let menu: (CGPoint?) -> (String, [WorkbenchPopupItem])
    @State private var popup = WorkbenchPopup()

    func body(content: Content) -> some View {
        content.overlay {
            PopupAnchor(popup: popup, onContextClick: { point, local in
                let (title, items) = menu(local)
                popup.show(title: title, items: items, at: point)
            })
            .accessibilityHidden(true)
        }
        .accessibilityAction(named: Text("显示操作菜单")) {
            let (title, items) = menu(nil)
            popup.show(title: title, items: items)
        }
        .onDisappear { popup.dismiss() }
    }
}

/// An AppKit anchor for the SwiftUI popup. Normal clicks and scrolling pass through to the row.
private struct PopupAnchor: NSViewRepresentable {
    let popup: WorkbenchPopup
    var onContextClick: ((NSPoint, NSPoint) -> Void)? = nil

    func makeNSView(context: Context) -> Anchor { Anchor(frame: .zero) }

    func updateNSView(_ view: Anchor, context: Context) {
        view.popup = popup
        view.onContextClick = onContextClick
        popup.anchor = view
    }

    static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        if let popup = view.popup, popup.anchor === view {
            popup.dismiss()
            popup.anchor = nil
        }
        view.onContextClick = nil
    }

    final class Anchor: NSView {
        weak var popup: WorkbenchPopup?
        var onContextClick: ((NSPoint, NSPoint) -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard onContextClick != nil, let event = NSApp.currentEvent,
                  event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)),
                  bounds.contains(convert(point, from: superview)) else { return nil }
            return self
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
            guard let event, onContextClick != nil else { return false }
            return event.type == .rightMouseDown || event.modifierFlags.contains(.control)
        }

        override func rightMouseDown(with event: NSEvent) { presentMenu(event) }
        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) { presentMenu(event) }
            else { super.mouseDown(with: event) }
        }

        private func presentMenu(_ event: NSEvent) {
            let point = event.locationInWindow
            onContextClick?(point, convert(point, from: nil))
        }
    }
}

@MainActor @Observable
private final class PopupCursor {
    var index: Int?
}

/// Child panels keep the popup above scroll and sheet boundaries without moving terminal or form focus.
@MainActor @Observable
final class WorkbenchPopup: NSObject {
    private static weak var active: WorkbenchPopup?
    @ObservationIgnored weak var anchor: NSView?
    @ObservationIgnored private var panel: NSPanel?
    @ObservationIgnored private var monitor: Any?
    private(set) var isOpen = false

    func show(title: String?, items: [WorkbenchPopupItem], at location: NSPoint? = nil) {
        guard !items.isEmpty, let anchor, let owner = anchor.window else { return }
        Self.active?.dismiss()
        let anchorRect = owner.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let origin = location.map { owner.convertPoint(toScreen: $0) } ?? NSPoint(x: anchorRect.minX, y: anchorRect.minY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(origin) }) ?? owner.screen else { return }
        let visible = screen.visibleFrame.insetBy(dx: 6, dy: 6)
        let width = min(visible.width, location == nil && title == nil ? max(150, anchorRect.width) : 218)
        let idealHeight = CGFloat(12 + (title == nil ? 0 : 27) + items.count * 27 + items.filter(\.separator).count * 7)
        let aboveY = location == nil ? anchorRect.maxY : origin.y
        let below = max(0, origin.y - visible.minY - 4)
        let above = max(0, visible.maxY - aboveY - 4)
        let preferredHeight = min(327, idealHeight)
        let opensBelow = below >= preferredHeight || below >= above
        let height = min(preferredHeight, opensBelow ? below : above)
        guard width > 0, height > 12 else { return }
        let x = min(max(visible.minX, origin.x), visible.maxX - width)
        let y = opensBelow ? origin.y - height - 4 : aboveY + 4
        let panel = NSPanel(contentRect: NSRect(x: x, y: y, width: width, height: height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.isExcludedFromWindowsMenu = true
        panel.title = "FastShell 操作菜单"
        let cursor = PopupCursor()
        if title == nil { cursor.index = items.firstIndex(where: \.checked) }
        let choose: @MainActor (Int) -> Void = { [weak self] index in
            guard let self, self.isOpen, items.indices.contains(index), items[index].enabled else { return }
            self.dismiss()
            items[index].action()
        }
        panel.contentView = PopupHostingView(rootView: WorkbenchPopupContents(
            title: title, items: items, cursor: cursor, width: width, height: height, choose: choose))
        self.panel = panel
        Self.active = self
        isOpen = true
        owner.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)

        let nc = NotificationCenter.default
        for name in [NSWindow.willCloseNotification, NSWindow.didResignKeyNotification, NSWindow.didMoveNotification,
                     NSWindow.didResizeNotification, NSWindow.didMiniaturizeNotification, NSWindow.willBeginSheetNotification] {
            nc.addObserver(self, selector: #selector(dismissForNotification(_:)), name: name, object: owner)
        }
        nc.addObserver(self, selector: #selector(dismissForNotification(_:)),
                       name: NSApplication.didResignActiveNotification, object: NSApp)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]) {
            [weak self, weak panel, weak owner, weak anchor] event in
            let consumed = MainActor.assumeIsolated {
                guard let self, let panel, self.isOpen else { return false }
                if event.type == .keyDown {
                    return self.handleKey(event, cursor: cursor, items: items, choose: choose)
                }
                if event.window !== panel {
                    // A second click on a dropdown trigger should toggle it closed, not reopen it.
                    let isTrigger = title == nil && event.type == .leftMouseDown && event.window === owner &&
                        anchor.map { $0.bounds.contains($0.convert(event.locationInWindow, from: nil)) } == true
                    if !isTrigger { self.dismiss() }
                }
                return false
            }
            return consumed ? nil : event
        }
    }

    func dismiss() {
        guard let panel else { return }
        isOpen = false
        if Self.active === self { Self.active = nil }
        self.panel = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        NotificationCenter.default.removeObserver(self)
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        panel.contentView = nil
    }

    @objc private func dismissForNotification(_ note: Notification) { dismiss() }

    private func handleKey(_ event: NSEvent, cursor: PopupCursor, items: [WorkbenchPopupItem],
                           choose: (Int) -> Void) -> Bool {
        if event.modifierFlags.contains(.command) || event.keyCode == 48 { dismiss(); return false }
        let available = items.indices.filter { items[$0].enabled }
        switch event.keyCode {
        case 53: dismiss()
        case 125, 126:
            if let first = available.first, let last = available.last {
                if let index = cursor.index, let current = available.firstIndex(of: index) {
                    cursor.index = available[(current + (event.keyCode == 125 ? 1 : available.count - 1)) % available.count]
                } else { cursor.index = event.keyCode == 125 ? first : last }
            }
        case 36, 49, 76:
            if let index = cursor.index ?? available.first { choose(index) }
        default: break // Do not deliver typed commands to an underlying terminal while a menu is open.
        }
        return true
    }
}

private final class PopupHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct WorkbenchPopupContents: View {
    let title: String?
    let items: [WorkbenchPopupItem]
    let cursor: PopupCursor
    let width: CGFloat
    let height: CGFloat
    let choose: (Int) -> Void
    private let fill = Color(red: 45 / 255, green: 43 / 255, blue: 49 / 255)
    private let edge = Color(red: 81 / 255, green: 75 / 255, blue: 88 / 255)

    var body: some View {
        VStack(spacing: 0) {
            if let title {
                Text(verbatim: title).font(.system(size: 10, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(PanelPalette.muted).padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, minHeight: 23, maxHeight: 23, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                Rectangle().fill(PanelPalette.track).frame(height: 1).padding(.horizontal, 4).padding(.bottom, 3)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(items.indices, id: \.self) { index in
                            let item = items[index]
                            if item.separator {
                                Rectangle().fill(PanelPalette.track).frame(height: 1).padding(.vertical, 3).padding(.horizontal, 4)
                            }
                            row(item, index: index).id(index)
                        }
                    }
                }.scrollIndicators(.hidden)
                .onAppear { if let index = cursor.index { proxy.scrollTo(index) } }
                .onChange(of: cursor.index) { _, index in if let index { proxy.scrollTo(index) } }
            }
        }
        .padding(6)
        .frame(width: width, height: height, alignment: .top)
        .background(fill, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(edge).allowsHitTesting(false) }
        .preferredColorScheme(.dark)
    }

    private func row(_ item: WorkbenchPopupItem, index: Int) -> some View {
        Button { choose(index) } label: {
            HStack(spacing: 8) {
                if let icon = item.icon {
                    Image(systemName: icon).font(.system(size: 11)).frame(width: 15).accessibilityHidden(true)
                        .foregroundStyle(item.destructive ? PanelPalette.error : PanelPalette.accent)
                }
                Text(verbatim: item.title).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if item.checked {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
                } else if let shortcut = item.shortcutHint {
                    Text(verbatim: shortcut).font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted).fixedSize().accessibilityHidden(true)
                }
            }
            .font(.system(size: 12, weight: item.checked ? .semibold : .regular))
            .foregroundStyle(item.destructive ? PanelPalette.error : PanelPalette.ink)
            .opacity(item.enabled ? 1 : 0.43)
            .padding(.horizontal, 8).frame(height: 27).contentShape(Rectangle())
            .background(cursor.index == index && item.enabled ? PanelPalette.selected : .clear,
                        in: RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain).disabled(!item.enabled)
        .accessibilityAddTraits(item.checked ? .isSelected : [])
        .onHover { inside in
            if inside && item.enabled { cursor.index = index }
            else if cursor.index == index { cursor.index = nil }
        }
    }
}
