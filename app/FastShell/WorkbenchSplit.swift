import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension WorkbenchView {
    func focusPane(_ pane: SessionPane) {
        showSessionDetails()
        guard layout.focused != pane else { return }
        model.focus(pane, in: windowID)
        model.focusWorkbenchPane(in: windowID)
    }

    private func activatePaneFromClick(_ pane: SessionPane, window: NSWindow) {
        guard layout.focused != pane else { return }
        _ = window.makeFirstResponder(nil)
        showSessionDetails()
        model.focus(pane, in: windowID)
    }

    static let paneTabHeight: CGFloat = 36

    var workArea: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let split = layout.isSplit
            let geometry = TerminalSplitGeometry(width: size.width, fraction: splitFraction)
            let leftWidth = split ? geometry.left : size.width
            let inset = split ? Self.paneTabHeight + 1 : 0
            let height = max(0, size.height - inset)
            let left = CGRect(x: 0, y: inset, width: leftWidth, height: height)
            let right = CGRect(x: geometry.left + geometry.divider, y: inset, width: geometry.right, height: height)
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    paneChrome(.left, width: leftWidth)
                    if split {
                        splitDivider(geometry)
                        paneChrome(.right, width: geometry.right)
                    }
                }.coordinateSpace(name: "terminal-split")

                // Keep a single, stable view per auxiliary type. Moving a tab changes
                // its frame, not its identity or the underlying transport/documents.
                if databaseSession.profile != nil {
                    paneOverlay(.database, left: left, right: right) {
                        JDBCWorkspace(session: databaseSession, showDrivers: { showDrivers(.database) })
                    }
                }
                if vectorDBSession.profile != nil {
                    paneOverlay(.vectorDB, left: left, right: right) {
                        VectorDBWorkspace(session: vectorDBSession)
                    }
                }
                if visiblePane(for: .drivers) != nil {
                    paneOverlay(.drivers, left: left, right: right) {
                        DriverCenter(category: $driverCategory, back: { closeContent(.drivers) })
                    }
                }
                if rdp.profile != nil, visiblePane(for: .rdp) != nil {
                    paneOverlay(.rdp, left: left, right: right) { RDPWorkbench(session: rdp) }
                }
                ForEach(serviceTabs.keys.sorted { $0.uuidString < $1.uuidString }, id: \.self) { id in
                    if let tab = serviceTabs[id] {
                        let page = WorkbenchContent.service(id)
                        paneOverlay(page, left: left, right: right) {
                            ServiceWorkbenchPage(tab: tab, savedProfile: serviceProfiles.first { $0.id == id },
                                                 disconnecting: content.services.isDisconnecting(id), connect: {
                                guard model.controlsEnabled, let profile = serviceProfiles.first(where: { $0.id == id }) else { return }
                                content.services.connect(profile, using: store, drivers: databases)
                            }, disconnect: {
                                content.services.disconnect(id)
                            }, showKafkaDrivers: { showDrivers(.messaging) }).id(ObjectIdentifier(tab))
                        }
                    }
                }
                ForEach(content.apiTabs.tabs.keys.sorted { $0.uuidString < $1.uuidString }, id: \.self) { id in
                    if let tab = content.apiTabs.tabs[id] {
                        paneOverlay(.api(id), left: left, right: right) {
                            APIWorkbench(session: tab, open: { openAPI($0) })
                        }
                    }
                }
                if let pointer = tabPointer, let destination = tabDestination(at: pointer.location, from: pointer.source) {
                    let width = split ? (destination == .left ? geometry.left : geometry.right) : size.width / 2
                    let offset = destination == .left ? 0 : size.width - width
                    TabDropHighlight(pane: destination, splitting: !split)
                        .frame(width: width, height: size.height).offset(x: offset)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("workbench-tabs")) } action: { consoleBounds = $0 }
        .background(terminal).clipped()
    }

    private func visiblePane(for page: WorkbenchContent) -> SessionPane? {
        guard let pane = layout.pane(for: page), layout.content(in: pane) == page else { return nil }
        return pane
    }

    private func paneOverlay<Body: View>(_ page: WorkbenchContent, left: CGRect, right: CGRect,
                                         @ViewBuilder body: () -> Body) -> some View {
        let pane = visiblePane(for: page)
        let frame = pane == .right ? right : left
        return body().frame(width: frame.width, height: frame.height).clipped()
            .offset(x: frame.minX, y: frame.minY)
            .opacity(pane == nil ? 0 : 1).allowsHitTesting(pane != nil).disabled(pane == nil)
            .accessibilityHidden(pane == nil)
    }

    private func paneChrome(_ pane: SessionPane, width: CGFloat) -> some View {
        VStack(spacing: 0) {
            if layout.isSplit {
                tabStrip(pane)
                Rectangle().fill(layout.focused == pane ? copper : hair).frame(height: 1).accessibilityHidden(true)
            }
            if layout.content(in: pane) == .terminal {
                terminalPane(pane)
            } else {
                terminal
                    .background(WorkbenchPaneProbe(pane: pane, router: content) { activatePaneFromClick(pane, window: $0) })
                    .accessibilityHidden(true)
            }
        }.frame(width: width).frame(maxHeight: .infinity).clipped()
    }

    private func splitDivider(_ geometry: TerminalSplitGeometry) -> some View {
        Rectangle().fill(terminal)
            .overlay { Rectangle().fill(dividerHovered ? accent : hair).frame(width: dividerHovered ? 2 : 1) }
            .frame(width: geometry.divider).frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onHover { inside in
                dividerHovered = inside
                if inside { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
            }
            .onDisappear {
                if dividerHovered { NSCursor.arrow.set(); dividerHovered = false }
            }
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("terminal-split")).onChanged { value in
                splitFraction = geometry.fraction(for: value.location.x - geometry.divider / 2)
            })
            .onTapGesture(count: 2) { splitFraction = 0.5 }
            .accessibilityElement(children: .ignore).accessibilityLabel("分屏分隔线")
            .accessibilityValue("左栏 \(Double(geometry.fraction(for: geometry.left)).formatted(.percent.precision(.fractionLength(0))))")
            .accessibilityHint("可调整左右栏宽度，连按两次恢复等宽")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: splitFraction = geometry.fraction(for: geometry.left + geometry.contentWidth * 0.10)
                case .decrement: splitFraction = geometry.fraction(for: geometry.left - geometry.contentWidth * 0.10)
                @unknown default: break
                }
            }
            .accessibilityAction(named: Text("恢复等宽")) { splitFraction = 0.5 }
    }

    private func terminalPane(_ pane: SessionPane) -> some View {
        let tab = model.tab(in: windowID, pane: pane)
        let focused = layout.focused == pane
        return VStack(spacing: 0) {
            if tab != nil || layout.isSplit {
                sessionRoute(tab, pane: pane, focused: focused)
                Rectangle().fill(layout.isSplit && focused ? copper : hair).frame(height: 1).accessibilityHidden(true)
            }
            if let tab {
                if let entry = tab.restoredEntry {
                    let profile = profiles.first { $0.id == entry.profileID }
                    VStack(spacing: 9) {
                        Image(systemName: entry.profileID == nil ? "terminal" : "server.rack")
                            .font(.system(size: 23, weight: .light)).foregroundStyle(accent).accessibilityHidden(true)
                        Text(verbatim: profile?.name ?? entry.title).font(.system(size: 16, weight: .semibold))
                        Text(entry.profileID == nil ? localized("已恢复标签位置，尚未启动本地 Shell。") : (profile == nil && profileReady ? localized("此连接配置已不存在。") : localized("已恢复标签位置，尚未连接服务器。")))
                            .font(.system(size: 11)).foregroundStyle(muted).multilineTextAlignment(.center)
                        if let profile {
                            Text(verbatim: profile.address).font(.system(size: 11, design: .monospaced)).foregroundStyle(muted)
                        }
                        WorkbenchAction(entry.profileID == nil ? "启动本地终端" : "确认并连接", primary: true) {
                            focusPane(pane)
                            model.openRestored(tab.id)
                        }.disabled(!model.controlsEnabled || (entry.profileID != nil && (profile == nil || !model.sshAvailable)))
                    }.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .simultaneousGesture(TapGesture().onEnded { focusPane(pane) })
                } else if let profile = tab.profile, !tab.shellOpened {
                    GeometryReader { geometry in
                        ScrollView {
                            let current = tab.route.indices.contains(tab.hop) ? tab.route[tab.hop] : profile
                            sshSetup(tab, profile: current, pane: pane, focused: focused)
                                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                        }
                    }
                    .id(tab.id)
                    .simultaneousGesture(TapGesture().onEnded { focusPane(pane) })
                } else {
                    TerminalHost(terminal: tab.surface.view, focused: focused, onClipboard: toasts.show) {
                        let current = model.layout(in: windowID)
                        guard current[pane] == tab.id, current.focused != pane || previewedProfileID != nil else { return }
                        showSessionDetails()
                        model.focus(pane, in: windowID)
                    }
                    .id(tab.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                emptyTerminal(pane)
            }
        }
        .background(terminal)
    }

    private func sessionRoute(_ tab: SessionTab?, pane: SessionPane, focused: Bool) -> some View {
        HStack(spacing: 8) {
            Label("此 Mac", systemImage: "terminal").foregroundStyle(muted).fixedSize()
            if let tab, !tab.route.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 5) {
                        ForEach(tab.route.indices, id: \.self) { hop in
                            Rectangle().fill(accent.opacity(0.48)).frame(width: 16, height: 1).accessibilityHidden(true)
                            let verified = tab.hopKeys[hop] != nil && !(tab.hop == hop && tab.rejectedKey != nil)
                            Button { focusPane(pane); inspectHop(hop, of: tab.id) } label: {
                                Label(tab.route[hop].name, systemImage: verified ? "checkmark" : "lock")
                                    .font(.system(size: 11, weight: .medium)).lineLimit(1)
                                    .padding(.horizontal, 6).frame(height: 21)
                            }
                            .buttonStyle(WorkbenchButton(ink: verified ? good : muted, fill: Color(rgb: 0x34313a)))
                            .accessibilityValue(verified ? localized("主机已核对") : localized("主机未核对"))
                            .help(tab.route[hop].address)
                        }
                    }
                }.scrollIndicators(.hidden)
            } else {
                Rectangle().fill(accent.opacity(0.48)).frame(width: 15, height: 1).accessibilityHidden(true)
                Text(tab == nil ? localized("没有会话") : (tab?.phase == .restored ? localized("待打开的标签") : localized("本地会话")))
                    .foregroundStyle(muted).lineLimit(1)
                Spacer(minLength: 0)
            }
            if let tab, tab.canReconnectFromInput {
                ViewThatFits(in: .horizontal) {
                    Label("输入或按回车重连", systemImage: "arrow.clockwise").fixedSize()
                    Image(systemName: "arrow.clockwise")
                }
                .foregroundStyle(PanelPalette.warning)
                .accessibilityLabel("在终端输入或按回车重连")
                .help("在终端输入或按回车重连。触发重连的输入不会发送；连接后请重新输入命令。")
            }
            if let tab, tab.shellOpened, focused {
                iconButton("magnifyingglass", localized("在当前终端查找 (⌘F)"), size: 24, action: tab.surface.showFind)
            }
        }.font(.system(size: 11)).padding(.horizontal, 11).frame(height: 35)
            .background(Color(rgb: 0x27272a)).accessibilityLabel("会话路径")
    }
}

/// All pane widths are explicit, so the PTY's intrinsic size cannot bias the initial split.
struct TerminalSplitGeometry {
    let contentWidth: CGFloat
    let divider: CGFloat
    let minimum: CGFloat
    let left: CGFloat
    var right: CGFloat { contentWidth - left }

    init(width: CGFloat, fraction: CGFloat) {
        divider = min(9, max(0, width))
        contentWidth = max(0, width - divider)
        minimum = min(176, contentWidth * 0.45)
        left = min(contentWidth - minimum, max(minimum, contentWidth * fraction))
    }

    func fraction(for requestedLeft: CGFloat) -> CGFloat {
        guard contentWidth > 0 else { return 0.5 }
        return min(contentWidth - minimum, max(minimum, requestedLeft)) / contentWidth
    }
}

/// Watch clicks in a pane without swallowing AppKit editor or remote-desktop input.
private struct WorkbenchPaneProbe: NSViewRepresentable {
    let pane: SessionPane
    let router: WorkbenchContentRouter
    let activate: (NSWindow) -> Void

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        updateNSView(view, context: context)
        view.monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak view] event in
            MainActor.assumeIsolated {
                if let view, let window = view.window, event.window === window, window.attachedSheet == nil,
                   !view.isHiddenOrHasHiddenAncestor,
                   view.bounds.contains(view.convert(event.locationInWindow, from: nil)) {
                    view.activate?(window)
                }
            }
            return event
        }
        return view
    }

    func updateNSView(_ view: Probe, context: Context) {
        view.activate = activate
        router.register(view, in: pane)
    }

    static func dismantleNSView(_ view: Probe, coordinator: ()) {
        if let monitor = view.monitor { NSEvent.removeMonitor(monitor) }
        view.monitor = nil
        view.activate = nil
    }

    final class Probe: NSView {
        var monitor: Any?
        var activate: ((NSWindow) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
private struct TabDropHighlight: View {
    let pane: SessionPane
    let splitting: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 7)
            .fill(PanelPalette.accent.opacity(0.10))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(PanelPalette.accent, style: StrokeStyle(lineWidth: 1, dash: [5, 4])) }
            .overlay(alignment: .top) {
                Label {
                    Text(splitting ? "拆分到\(pane.columnTitle)" : "移到\(pane.columnTitle)")
                } icon: {
                    Image(systemName: "rectangle.split.2x1")
                }
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(PanelPalette.ink)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(PanelPalette.selected, in: Capsule()).padding(.top, 12)
            }
            .padding(5)
    }
}
