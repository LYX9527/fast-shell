import AppKit
import SwiftUI

@MainActor
func configureSFTPTextChrome(_ window: NSWindow) {
    // Leave the titled frame in place: AppKit owns the outer rim, corner mask,
    // shadow and resize hit testing, including their changes across macOS versions.
    window.styleMask.formUnion([.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView])
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.titlebarSeparatorStyle = .none
    window.appearance = NSAppearance(named: .darkAqua)
    window.backgroundColor = NSColor(PanelPalette.surface)
    window.hasShadow = true
    window.isMovableByWindowBackground = false

    for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
        window.standardWindowButton(button)?.isHidden = true
    }
}

@MainActor
struct SFTPTextWindowChrome<Content: View>: View {
    @MainActor
    private final class WindowReference {
        weak var window: NSWindow?

        init(_ window: NSWindow) { self.window = window }
    }

    @Environment(\.displayScale) private var displayScale
    @Environment(\.locale) private var locale
    private let windowReference: WindowReference
    private let fileName: String
    private let content: Content

    init(window: NSWindow, fileName: String, @ViewBuilder content: () -> Content) {
        windowReference = WindowReference(window)
        self.fileName = fileName
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            titleStrip
            Rectangle().fill(PanelPalette.track)
                .frame(height: 1 / displayScale)
                .accessibilityHidden(true)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(PanelPalette.surface)
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: locale, initial: true) {
            windowReference.window?.title = WorkbenchLocalization.string("远端文本编辑 — \(fileName)", locale: locale)
        }
    }

    private var titleStrip: some View {
        SFTPTextTitleDragRegion()
            .accessibilityHidden(true)
            .frame(maxWidth: .infinity)
            .frame(height: 36)
            .overlay {
                HStack(spacing: 8) {
                    Text(verbatim: fileName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(PanelPalette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                        .allowsHitTesting(false)
                    HStack(spacing: 2) {
                        windowButton("最小化窗口", symbol: "minus") { $0.miniaturize(nil) }
                        windowButton("缩放窗口", symbol: "rectangle") { $0.zoom(nil) }
                        windowButton("关闭窗口", symbol: "xmark", tint: PanelPalette.error) { $0.performClose(nil) }
                    }
                    .fixedSize()
                }
                .padding(.leading, 16)
                .padding(.trailing, 10)
            }
            .background(PanelPalette.listing)
    }

    private func windowButton(
        _ label: LocalizedStringKey,
        symbol: String,
        tint: Color = PanelPalette.ink,
        action: @escaping @MainActor (NSWindow) -> Void
    ) -> some View {
        Button {
            if let window = windowReference.window { action(window) }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
        }
        .buttonStyle(SFTPTextChromeButtonStyle(tint: tint))
        .accessibilityLabel(Text(label))
        .help(Text(label))
    }
}

private struct SFTPTextChromeButtonStyle: ButtonStyle {
    let tint: Color
    @Environment(\.isFocused) private var isFocused
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: 28, height: 26)
            .foregroundStyle(hovering || configuration.isPressed ? tint : PanelPalette.muted)
            .background(configuration.isPressed ? PanelPalette.track : hovering ? PanelPalette.hover : .clear,
                        in: RoundedRectangle(cornerRadius: 4))
            .overlay {
                if isFocused {
                    RoundedRectangle(cornerRadius: 4).strokeBorder(PanelPalette.accent)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

private struct SFTPTextTitleDragRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView { DragView(frame: .zero) }
    func updateNSView(_ view: DragView, context: Context) {}

    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window, window.isMovable else { return }
            switch event.clickCount {
            case 1: window.performDrag(with: event)
            case 2: window.zoom(nil)
            default: break
            }
        }
    }
}
