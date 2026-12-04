import AppKit
import SwiftUI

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
                Text(selection.titleResource)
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
        .accessibilityLabel("连接图标").accessibilityValue(Text(selection.titleResource))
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
                    Text(selection.titleResource).font(.system(size: 12, weight: .semibold)).foregroundStyle(PanelPalette.ink)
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
                Text(preset.titleResource).font(.system(size: 11, weight: selected ? .semibold : .regular))
                    .lineLimit(2).multilineTextAlignment(.center)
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
        .accessibilityLabel(Text(preset.titleResource))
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
                        ? PanelPalette.track : Color(nsColor: WorkbenchControlSurface.field))
            .overlay {
                Rectangle().strokeBorder(focused ? PanelPalette.ink : selected ? PanelPalette.accent : .clear,
                                         lineWidth: focused ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}
