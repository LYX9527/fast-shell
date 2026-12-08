import AppKit
import SwiftUI

/// Own one instance per independent workbench window. Reopening brings that window forward and keeps its draft.
@MainActor
final class WorkbenchPanelWindow {
    private var window: NSWindow?

    func show<Content: View>(title: LocalizedStringResource, icon: String,
                             size: NSSize, minimum: NSSize, settings: TerminalSettingsStore,
                             @ViewBuilder content: () -> Content) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let panel = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.tabbingMode = .disallowed
        panel.isMovableByWindowBackground = false
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.titlebarSeparatorStyle = .none
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = NSColor(PanelPalette.surface)
        panel.title = WorkbenchLocalization.string(title, language: settings.current.language)
        panel.contentView = NSHostingView(rootView: WorkbenchPanelChrome(window: panel, title: title, icon: icon, content: content())
            .workbenchLocale(settings).environment(\.colorScheme, .dark))
        panel.contentMinSize = minimum
        panel.setContentSize(size)
        panel.center()
        window = panel
        panel.makeKeyAndOrderFront(nil)
    }
}

private struct WorkbenchPanelChrome<Content: View>: View {
    weak var window: NSWindow?
    let title: LocalizedStringResource
    let icon: String
    let content: Content
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: 0) {
            WorkbenchPanelDragRegion()
                .accessibilityHidden(true)
                .frame(height: 35)
                .overlay(alignment: .leading) {
                    Label { Text(title).lineLimit(1) } icon: {
                        Image(systemName: icon).foregroundStyle(PanelPalette.accent)
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(PanelPalette.ink)
                    .padding(.leading, 85).padding(.trailing, 14)
                    .allowsHitTesting(false)
                    .accessibilityAddTraits(.isHeader)
                }
                .background(PanelPalette.listing)
            PanelRule()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(PanelPalette.surface)
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: locale, initial: true) {
            window?.title = WorkbenchLocalization.string(title, locale: locale)
        }
    }
}

private struct WorkbenchPanelDragRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {}

    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            if event.clickCount == 2 {
                let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick")
                switch action {
                case "Minimize": window.miniaturize(nil)
                case "None": break
                default: window.zoom(nil)
                }
            } else {
                window.performDrag(with: event)
            }
        }
    }
}
