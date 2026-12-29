import AppKit
import Observation
import SwiftUI

struct WorkbenchDropdown<Value: Hashable, Leading: View>: View {
    let label: String
    @Binding var selection: Value
    let choices: [(Value, String)]
    @ViewBuilder var leading: () -> Leading
    @FocusState private var focused: Bool
    @State private var popup = WorkbenchPopup()
    @Environment(\.isEnabled) private var enabled
    @Environment(\.locale) private var locale

    private var title: String {
        choices.first(where: { $0.0 == selection })?.1 ?? WorkbenchLocalization.string("未选择", locale: locale)
    }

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
        .onChange(of: locale) { popup.dismiss() }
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
    @Environment(\.locale) private var locale
    @State private var popup = WorkbenchPopup()

    var body: some View {
        Button {
            if popup.isOpen { popup.dismiss() }
            else { popup.show(title: nil, items: items()) }
        } label: { content() }
        .background(PopupAnchor(popup: popup))
        .onDisappear { popup.dismiss() }
        .onChange(of: locale) { popup.dismiss() }
        .help(label).accessibilityLabel(label)
    }
}

extension WorkbenchDropdown where Leading == EmptyView {
    init(_ label: String, selection: Binding<Value>, choices: [(Value, String)]) {
        self.init(label: label, selection: selection, choices: choices, leading: { EmptyView() })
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
    @Environment(\.locale) private var locale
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
        .onChange(of: locale) { popup.dismiss() }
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
        view.contextClick.stop()
    }

    final class Anchor: NSView {
        weak var popup: WorkbenchPopup?
        var onContextClick: ((NSPoint, NSPoint) -> Void)?
        let contextClick = WorkbenchContextClick()

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard onContextClick != nil, let event = NSApp.currentEvent, event.window === window,
                  WorkbenchContextClick.Press.Button(event) != nil,
                  bounds.intersection(visibleRect).contains(convert(point, from: superview)) else { return nil }
            return self
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
            guard let event, onContextClick != nil else { return false }
            return WorkbenchContextClick.Press.Button(event) != nil
        }

        override func rightMouseDown(with event: NSEvent) { trackContextClick(event) }
        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) { trackContextClick(event) }
            else { super.mouseDown(with: event) }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if window !== newWindow { contextClick.stop() }
            super.viewWillMove(toWindow: newWindow)
        }

        private func trackContextClick(_ event: NSEvent) {
            contextClick.start(event, in: self) { [weak self] point in
                guard let self else { return }
                self.onContextClick?(point, self.convert(point, from: nil))
            }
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
        let minimumWidth = location == nil && title == nil ? max(150, anchorRect.width) : 218
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let shortcutFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
        let contentWidth = items.map { item in
            let label = (item.title as NSString).size(withAttributes: [.font: font]).width
            let trailing = item.checked ? 12 : item.shortcutHint.map {
                ($0 as NSString).size(withAttributes: [.font: shortcutFont]).width
            } ?? 0
            return label + trailing + (item.icon == nil ? 0 : 23) + 48
        }.max() ?? 0
        let width = min(visible.width, max(minimumWidth, min(380, ceil(contentWidth))))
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
        panel.title = WorkbenchLocalization.string("FastShell 操作菜单")
        let cursor = PopupCursor()
        if title == nil { cursor.index = items.firstIndex(where: \.checked) }
        let choose: @MainActor (Int) -> Void = { [weak self] index in
            guard let self, self.isOpen, items.indices.contains(index), items[index].enabled else { return }
            self.dismiss()
            items[index].action()
        }
        panel.contentView = PopupHostingView(rootView: WorkbenchPopupContents(
            title: title, items: items, cursor: cursor, width: width, height: height, choose: choose).workbenchLocale())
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
                    if items.count > 24 {
                        LazyVStack(spacing: 0) {
                            menuRows
                        }
                    } else {
                        VStack(spacing: 0) {
                            menuRows
                        }
                    }
                }.scrollIndicators(.hidden)
                .onAppear { if let index = cursor.index { proxy.scrollTo(index) } }
                .onChange(of: cursor.index) { _, index in if let index { proxy.scrollTo(index) } }
            }
        }
        .padding(6)
        .frame(width: width, height: height, alignment: .top)
        .background(PanelPalette.popup, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(PanelPalette.edge).allowsHitTesting(false) }
    }

    @ViewBuilder
    private var menuRows: some View {
        let activeIndex = cursor.index
        ForEach(items.indices, id: \.self) { index in
            let item = items[index]
            if item.separator {
                Rectangle().fill(PanelPalette.track).frame(height: 1).padding(.vertical, 3).padding(.horizontal, 4)
            }
            PopupMenuItemRow(
                item: item,
                index: index,
                isHighlighted: activeIndex == index && item.enabled,
                choose: choose,
                onHoverChange: { inside in
                    if inside && item.enabled { cursor.index = index }
                    else if cursor.index == index { cursor.index = nil }
                }
            )
            .equatable()
            .id(index)
        }
    }
}

private struct PopupMenuItemRow: View, Equatable {
    let item: WorkbenchPopupItem
    let index: Int
    let isHighlighted: Bool
    let choose: (Int) -> Void
    let onHoverChange: (Bool) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.index == rhs.index
            && lhs.isHighlighted == rhs.isHighlighted
            && lhs.item.title == rhs.item.title
            && lhs.item.icon == rhs.item.icon
            && lhs.item.enabled == rhs.item.enabled
            && lhs.item.checked == rhs.item.checked
            && lhs.item.destructive == rhs.item.destructive
            && lhs.item.shortcutHint == rhs.item.shortcutHint
    }

    var body: some View {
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
            .background(isHighlighted ? PanelPalette.selected : .clear,
                        in: RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain).disabled(!item.enabled)
        .accessibilityAddTraits(item.checked ? .isSelected : [])
        .onHover(perform: onHoverChange)
    }
}
