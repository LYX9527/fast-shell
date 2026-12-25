import AppKit
import SwiftUI

/// Custom themed button-based toggle pill replacing native `.toggleStyle(.checkbox)` and `.toggleStyle(.switch)`.
struct WorkbenchTogglePill: View {
    private let title: WorkbenchToggleLabel
    @Binding var isOn: Bool
    var compact: Bool = true
    var icon: String? = nil
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    private enum WorkbenchToggleLabel {
        case resource(LocalizedStringResource)
        case verbatim(String)

        @ViewBuilder
        var view: some View {
            switch self {
            case let .resource(res):
                Text(res)
            case let .verbatim(str):
                Text(verbatim: str)
            }
        }
    }

    init(_ title: LocalizedStringResource, isOn: Binding<Bool>, compact: Bool = true, icon: String? = nil) {
        self.title = .resource(title)
        self._isOn = isOn
        self.compact = compact
        self.icon = icon
    }

    init(title: LocalizedStringResource, isOn: Binding<Bool>, compact: Bool = true, icon: String? = nil) {
        self.title = .resource(title)
        self._isOn = isOn
        self.compact = compact
        self.icon = icon
    }

    @_disfavoredOverload
    init(title: String, isOn: Binding<Bool>, compact: Bool = true, icon: String? = nil) {
        self.title = .verbatim(title)
        self._isOn = isOn
        self.compact = compact
        self.icon = icon
    }

    init(verbatim title: String, isOn: Binding<Bool>, compact: Bool = true, icon: String? = nil) {
        self.title = .verbatim(title)
        self._isOn = isOn
        self.compact = compact
        self.icon = icon
    }

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: compact ? 10.5 : 11.5, weight: .semibold))
                    .foregroundStyle(isOn ? PanelPalette.accent : PanelPalette.muted)
                    .accessibilityHidden(true)
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: compact ? 10 : 11))
                        .foregroundStyle(isOn ? PanelPalette.accent : PanelPalette.muted)
                        .accessibilityHidden(true)
                }
                title.view
                    .font(.system(size: compact ? 11 : 12, weight: isOn ? .semibold : .medium))
                    .foregroundStyle(isOn ? PanelPalette.ink : PanelPalette.muted)
                    .lineLimit(1)
            }
            .padding(.horizontal, compact ? 8 : 10)
            .frame(minHeight: compact ? 23 : 27)
            .background(
                isOn
                    ? PanelPalette.selected
                    : (hovering && enabled ? PanelPalette.hover : PanelPalette.listing),
                in: RoundedRectangle(cornerRadius: 5)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(isOn ? PanelPalette.accent.opacity(0.6) : PanelPalette.track)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.52)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Compact icon-only toggle cell for dense field grids (e.g. enabled row check).
struct WorkbenchCheckToggleButton: View {
    let accessibilityTitle: String
    @Binding var isOn: Bool
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    init(accessibilityTitle: String, isOn: Binding<Bool>) {
        self.accessibilityTitle = accessibilityTitle
        self._isOn = isOn
    }

    init(isOn: Binding<Bool>, accessibilityLabel: String) {
        self.accessibilityTitle = accessibilityLabel
        self._isOn = isOn
    }

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            Image(systemName: isOn ? "checkmark.square.fill" : "square")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isOn ? PanelPalette.accent : (hovering && enabled ? PanelPalette.ink : PanelPalette.muted))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.52)
        .onHover { hovering = $0 }
        .accessibilityLabel(accessibilityTitle)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

