import AppKit
import Darwin
import FastShellCore
import Observation
import SwiftUI

struct TerminalDirectoryAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

struct TerminalDirectoryControl: View {
    let canJump: Bool
    @Binding var following: Bool
    let jump: @MainActor () -> Void
    let hover: (Bool) -> Void

    var body: some View {
        Button(action: jump) {
            Image(systemName: following ? "arrow.triangle.2.circlepath" : "terminal")
                .font(.system(size: 11)).frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).controlSize(.small).foregroundStyle(PanelPalette.accent)
        .disabled(!canJump)
        .overlay { DirectoryButtonTracking(hover: hover) }
        .anchorPreference(key: TerminalDirectoryAnchor.self, value: .bounds) { $0 }
        .padding(2)
        .accessibilityLabel("跳转到终端当前目录")
        .accessibilityValue(following ? "自动跟随已开启" : "自动跟随已关闭")
        .accessibilityAction(named: Text(following ? "关闭自动跟随" : "开启自动跟随")) { following.toggle() }
    }
}

/// Track the button's visible native bounds, independent of the floating card's layout.
private struct DirectoryButtonTracking: NSViewRepresentable {
    let hover: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView { TrackingView() }
    func updateNSView(_ view: TrackingView, context: Context) { view.hover = hover }

    final class TrackingView: NSView {
        var hover: ((Bool) -> Void)?
        private var area: NSTrackingArea?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            // A SwiftUI host's visibleRect can extend beyond this representable's bounds.
            let rect = bounds.intersection(visibleRect)
            guard area?.rect != rect else { return }
            if let area { removeTrackingArea(area) }
            area = nil
            guard !rect.isEmpty else { return }
            let tracking = NSTrackingArea(rect: rect, options: [.mouseEnteredAndExited, .activeInKeyWindow],
                                          owner: self, userInfo: nil)
            addTrackingArea(tracking)
            area = tracking
        }
        override func mouseEntered(with event: NSEvent) {
            guard bounds.intersection(visibleRect).contains(convert(event.locationInWindow, from: nil)) else { return }
            hover?(true)
        }
        override func mouseExited(with event: NSEvent) { hover?(false) }
    }
}

struct TerminalDirectoryFollowCard: View {
    let anchorHovered: Bool
    @Binding var following: Bool
    let width: CGFloat
    @State private var cardHovered = false
    @State private var revealed = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            if revealed {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("自动跟随终端目录", isOn: $following).toggleStyle(.switch).controlSize(.mini)
                    Text("仅当前 Shell · 无法识别时可手动跳转")
                        .font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                }
                .font(.system(size: 11)).padding(9).frame(width: width, alignment: .leading)
                .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(PanelPalette.track) }
                .shadow(color: .black.opacity(0.35), radius: 7, y: 3)
                .contentShape(Rectangle()).onHover { cardHovered = $0 }
            }
        }
        .task(id: anchorHovered || cardHovered) {
            if anchorHovered || cardHovered { revealed = true }
            else {
                do { try await Task.sleep(for: .milliseconds(140)); revealed = false }
                catch {} // Let the pointer cross the two-point gap into the card.
            }
        }
    }
}
