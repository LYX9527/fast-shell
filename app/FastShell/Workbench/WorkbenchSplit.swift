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
            let geometry = paneGeometry(for: size)
            ZStack(alignment: .topLeading) {
                ForEach(layout.activePanes, id: \.self) { pane in
                    let frame = geometry.frame(for: pane)
                    paneChrome(pane)
                        .frame(width: frame.width, height: frame.height)
                        .clipped().offset(x: frame.minX, y: frame.minY)
                }
                if let rows = geometry.rows {
                    splitDivider(rows, vertical: false, length: size.width)
                        .offset(y: rows.first)
                }
                if let columns = geometry.columns {
                    splitDivider(columns, vertical: true, length: size.height)
                        .offset(x: columns.first)
                }

                connectionOverlays(in: geometry)
                if let pane = layout.pane(for: .drivers), layout.content(in: pane) == .drivers {
                    paneOverlay(.drivers, geometry: geometry) {
                        DriverCenter(category: $driverCategory, back: { closeContent(.drivers) })
                    }
                }
                ForEach(serviceTabs.keys.sorted { $0.uuidString < $1.uuidString }, id: \.self) { id in
                    if let tab = serviceTabs[id] {
                        let page = WorkbenchContent.service(id)
                        paneOverlay(page, geometry: geometry) {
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
                        paneOverlay(.api(id), geometry: geometry) {
                            APIWorkbench(session: tab, open: { openAPI($0) })
                        }
                    }
                }
                ForEach(nativeDesktops.keys.sorted { $0.uuidString < $1.uuidString }, id: \.self) { id in
                    let page = WorkbenchContent.vnc(id)
                    if let desktop = nativeDesktops[id], let pane = layout.pane(for: page), layout.content(in: pane) == page {
                        paneOverlay(page, geometry: geometry) { VNCWorkbench(session: desktop.session) }
                    }
                }
                tabDropPreview(in: geometry)
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .coordinateSpace(name: "terminal-split")
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("workbench-tabs")) } action: { consoleBounds = $0 }
        .background(surface).clipped()
    }

    private func connectionOverlays(in geometry: WorkbenchPaneGeometry) -> some View {
        // Moving a connection changes its frame, not the identity of its view or transport.
        ForEach(layout.activePanes.flatMap { layout.auxiliaryTabs(in: $0) }, id: \.self) { page in
            switch page {
            case let .database(id):
                if let session = connections.databases[id] {
                    paneOverlay(page, geometry: geometry) {
                        JDBCWorkspace(session: session, showDrivers: { showDrivers(.database) })
                            .id(ObjectIdentifier(session))
                    }
                }
            case let .vectorDB(id):
                if let session = connections.vectors[id] {
                    paneOverlay(page, geometry: geometry) {
                        VectorDBWorkspace(session: session).id(ObjectIdentifier(session))
                    }
                }
            case let .rdp(id):
                // Disappearing clears login input and stops polling desktop frames, not connection state.
                if let session = connections.rdp[id], let pane = layout.pane(for: page), layout.content(in: pane) == page {
                    paneOverlay(page, geometry: geometry) {
                        RDPWorkbench(session: session).id(ObjectIdentifier(session))
                    }
                }
            default: EmptyView()
            }
        }
    }

    func paneGeometry(for size: CGSize) -> WorkbenchPaneGeometry {
        WorkbenchPaneGeometry(size: size, split: layout.isSplit, grid: layout.isGrid,
                              columnFraction: splitFraction, rowFraction: rowSplitFraction)
    }

    func tabDestination(at point: CGPoint, from pane: SessionPane) -> WorkbenchTabDropTarget? {
        guard model.controlsEnabled, consoleBounds.contains(point) else { return nil }
        let local = CGPoint(x: point.x - consoleBounds.minX, y: point.y - consoleBounds.minY)
        return paneGeometry(for: consoleBounds.size).tabDropTarget(at: local, from: pane)
    }

    @ViewBuilder private func tabDropPreview(in geometry: WorkbenchPaneGeometry) -> some View {
        if let pointer = tabPointer, let destination = tabDestination(at: pointer.location, from: pointer.source) {
            let proposed = destination.createsGrid ? geometry.gridPreview : geometry
            ZStack(alignment: .topLeading) {
                if destination.createsGrid {
                    ForEach(SessionPane.allCases.filter { $0 != destination.pane }, id: \.self) { pane in
                        let cell = proposed.frame(for: pane)
                        RoundedRectangle(cornerRadius: 7)
                            .fill(PanelPalette.hover.opacity(0.24))
                            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(muted.opacity(0.45)) }
                            .padding(5).frame(width: cell.width, height: cell.height).clipped()
                            .offset(x: cell.minX, y: cell.minY)
                    }
                }
                let target = proposed.dropFrame(for: destination.pane)
                TabDropHighlight(title: layout.title(for: destination.pane),
                                 splitting: !layout.isSplit || destination.createsGrid, grid: proposed.rows != nil)
                    .frame(width: target.width, height: target.height).clipped()
                    .offset(x: target.minX, y: target.minY)
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func paneOverlay<Body: View>(_ page: WorkbenchContent, geometry: WorkbenchPaneGeometry,
                                         @ViewBuilder body: () -> Body) -> some View {
        let pane = layout.pane(for: page)
        let visible = pane.map { layout.content(in: $0) == page } ?? false
        let bounds = geometry.frame(for: pane ?? .left)
        let inset = layout.isSplit ? min(bounds.height, Self.paneTabHeight + 1) : 0
        return body().frame(width: bounds.width, height: bounds.height - inset).clipped()
            .offset(x: bounds.minX, y: bounds.minY + inset)
            .opacity(visible ? 1 : 0).allowsHitTesting(visible).disabled(!visible)
            .accessibilityHidden(!visible)
    }

    private func paneChrome(_ pane: SessionPane) -> some View {
        VStack(spacing: 0) {
            if layout.isSplit {
                tabStrip(pane)
                Rectangle().fill(layout.focused == pane ? copper : hair).frame(height: 1).accessibilityHidden(true)
            }
            if layout.content(in: pane) == .terminal {
                terminalPane(pane)
            } else {
                surface
                    .background(WorkbenchPaneProbe(pane: pane, router: content) { activatePaneFromClick(pane, window: $0) })
                    .accessibilityHidden(true)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func splitDivider(_ axis: WorkbenchSplitAxis, vertical: Bool, length: CGFloat) -> some View {
        let hovered = vertical ? $dividerHovered : $rowDividerHovered
        let fraction = vertical ? $splitFraction : $rowSplitFraction
        let line: CGFloat = hovered.wrappedValue ? 2 : 1
        let percent = Double(axis.fraction(for: axis.first)).formatted(.percent.precision(.fractionLength(0)))
        return Rectangle().fill(surface)
            .overlay {
                Rectangle().fill(hovered.wrappedValue ? accent : hair)
                    .frame(width: vertical ? line : nil, height: vertical ? nil : line)
            }
            .frame(width: vertical ? axis.divider : length, height: vertical ? length : axis.divider)
            .contentShape(Rectangle())
            .onHover { inside in
                hovered.wrappedValue = inside
                updateSplitCursor()
            }
            .onDisappear {
                if hovered.wrappedValue { hovered.wrappedValue = false; updateSplitCursor() }
            }
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("terminal-split")).onChanged { value in
                let position = vertical ? value.location.x : value.location.y
                fraction.wrappedValue = axis.fraction(for: position - axis.divider / 2)
            })
            .onTapGesture(count: 2) { fraction.wrappedValue = 0.5 }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(vertical ? Text("分屏分隔线") : Text("网格行分隔线"))
            .accessibilityValue(vertical ? Text("左栏 \(percent)") : Text("上排 \(percent)"))
            .accessibilityHint(vertical ? Text("可调整左右栏宽度，连按两次恢复等宽") : Text("可调整上下排高度，连按两次恢复等高"))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: fraction.wrappedValue = axis.fraction(for: axis.first + axis.contentLength * 0.10)
                case .decrement: fraction.wrappedValue = axis.fraction(for: axis.first - axis.contentLength * 0.10)
                @unknown default: break
                }
            }
            .accessibilityAction(named: vertical ? Text("恢复等宽") : Text("恢复等高")) { fraction.wrappedValue = 0.5 }
    }

    private func updateSplitCursor() {
        if dividerHovered { NSCursor.resizeLeftRight.set() }
        else if rowDividerHovered { NSCursor.resizeUpDown.set() }
        else { NSCursor.arrow.set() }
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
                } else if !tab.shellOpened, let profile = tab.profile ?? tab.route.last {
                    GeometryReader { geometry in
                        ScrollView {
                            let current = tab.route.indices.contains(tab.hop) ? tab.route[tab.hop] : profile
                            sshSetup(tab, profile: current, pane: pane, focused: focused)
                                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                        }
                    }
                    .background {
                        TerminalHost(terminal: tab.surface.view, focused: false, onFocus: {})
                            .opacity(0)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    .id(tab.id)
                    .simultaneousGesture(TapGesture().onEnded { focusPane(pane) })
                } else {
                    if tab.phase.allowsInput {
                        let transport = assistantTransport(tab)
                        let platform: TerminalAIPlatform = switch transport {
                        case .local: .localMac
                        case .ssh: .remote(panels.sampler(for: tab.id).facts)
                        default: .unknown
                        }
                        let tools: TerminalAssistantTools? = switch transport {
                        case .ssh: .remote(model: model, session: tab.id, profile: tab.profile)
                        case .local: .local(model: model, session: tab.id)
                        default: nil
                        }
                        let sshTarget = tab.profile.map { profile in
                            let host = profile.host.contains(":") ? "[\(profile.host)]" : profile.host
                            return "\(profile.user)@\(host):\(profile.port)"
                        }
                        TerminalAssistantDock(surface: tab.surface, title: tab.title, sshTarget: sshTarget,
                                              platform: platform, transport: transport, focused: focused, tools: tools,
                                              historyScope: assistantHistoryScope(tab, transport: transport)) {
                            terminalCanvas(tab, pane: pane, focused: focused)
                        }.id(ObjectIdentifier(tab.surface))
                    } else {
                        terminalCanvas(tab, pane: pane, focused: focused)
                    }
                }
            } else {
                emptyTerminal(pane)
            }
        }
        .background(surface)
    }

    private func assistantHistoryScope(_ tab: SessionTab, transport: TerminalAssistantTransport) -> TerminalAssistantHistoryScope {
        var identity = [transport.rawValue]
        if let docker = tab.dockerTarget {
            identity += [docker.host, String(describing: docker.socket), docker.containerID]
        } else if let external = tab.externalProfile {
            identity += [external.id.uuidString, external.host, String(external.port), external.user, external.device,
                         external.moshJumpID?.uuidString ?? ""]
        } else if let profile = tab.profile {
            let route = tab.route.isEmpty ? [profile] : tab.route
            for hop in route {
                identity += [hop.id.uuidString, hop.host, String(hop.port), hop.user]
            }
        } else {
            identity.append(NSUserName())
        }
        return .init(identity: identity, title: tab.title)
    }

    private func assistantTransport(_ tab: SessionTab) -> TerminalAssistantTransport {
        if tab.dockerTarget != nil { return .docker }
        switch tab.externalProfile?.kind {
        case .serial: return .serial
        case .mosh: return .mosh
        case .telnet: return .telnet
        case .vnc, nil: return tab.profile == nil ? .local : .ssh
        }
    }

    private func terminalCanvas(_ tab: SessionTab, pane: SessionPane, focused: Bool) -> some View {
        TerminalHost(terminal: tab.surface.view, focused: focused, onClipboard: toasts.show) {
            let current = model.layout(in: windowID)
            guard current[pane] == tab.id, current.focused != pane || previewedProfileID != nil else { return }
            showSessionDetails()
            model.focus(pane, in: windowID)
        }
        .id(tab.id)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sessionRoute(_ tab: SessionTab?, pane: SessionPane, focused: Bool) -> some View {
        HStack(spacing: 8) {
            Label("此 Mac", systemImage: "terminal").foregroundStyle(muted).fixedSize()
            if let tab, let target = tab.dockerTarget {
                Rectangle().fill(DockerUI.ink.opacity(0.45)).frame(width: 15, height: 1).accessibilityHidden(true)
                DockerActionIcon(kind: .exec).foregroundStyle(DockerUI.ink)
                Text(verbatim: "\(target.host) / \(target.name)")
                    .foregroundStyle(ink).lineLimit(1).truncationMode(.middle).help("\(target.host) / \(target.containerID)")
                Spacer(minLength: 0)
                if tab.phase != .active {
                    Text(verbatim: tab.phase.caption)
                        .foregroundStyle(tab.phase.canStop ? muted : PanelPalette.warning).lineLimit(1).layoutPriority(1)
                }
            } else if let tab, !tab.isMosh, !tab.route.isEmpty {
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
                            .buttonStyle(WorkbenchButton(ink: verified ? good : muted, fill: PanelPalette.action))
                            .accessibilityValue(verified ? localized("主机已核对") : localized("主机未核对"))
                            .help(tab.route[hop].address)
                        }
                    }
                }.scrollIndicators(.hidden)
            } else {
                Rectangle().fill(accent.opacity(0.48)).frame(width: 15, height: 1).accessibilityHidden(true)
                if let tab, let profile = tab.externalProfile {
                    Label {
                        Text(verbatim: tab.phase == .starting ? tab.phase.caption : tab.title).lineLimit(1)
                    } icon: {
                        Image(systemName: profile.kind.symbol)
                    }.foregroundStyle(muted).help(profile.address)
                } else {
                    Text(tab == nil ? localized("没有会话") : (tab?.phase == .restored ? localized("待打开的标签") : localized("本地会话")))
                        .foregroundStyle(muted).lineLimit(1)
                }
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
                if tab.phase.allowsInput {
                    iconButton("sparkles", localized("终端助手"), size: 24, action: tab.surface.openShellAI)
                        .accessibilityIdentifier("terminal-assistant-open")
                }
                if tab.isMosh && !tab.phase.canStop {
                    iconButton("arrow.clockwise", localized("重新连接"), size: 24) { model.reconnect(tab.id) }
                        .disabled(!model.controlsEnabled)
                }
                iconButton("magnifyingglass", localized("在当前终端查找 (⌘F)"), size: 24, action: tab.surface.showFind)
            }
        }.font(.system(size: 11)).padding(.horizontal, 11).frame(height: 35)
            .background(PanelPalette.toolbar).accessibilityLabel("会话路径")
    }
}

struct WorkbenchTabDropTarget {
    let pane: SessionPane
    let createsGrid: Bool
}

/// Rendered panes, auxiliary overlays and drag targets all use the same geometry.
struct WorkbenchPaneGeometry {
    let size: CGSize
    let columns: WorkbenchSplitAxis?
    let rows: WorkbenchSplitAxis?

    init(size: CGSize, split: Bool, grid: Bool, columnFraction: CGFloat, rowFraction: CGFloat) {
        self.init(size: size,
                  columns: split ? Self.columnAxis(size.width, fraction: columnFraction) : nil,
                  rows: grid ? Self.rowAxis(size.height, fraction: rowFraction) : nil)
    }

    private init(size: CGSize, columns: WorkbenchSplitAxis?, rows: WorkbenchSplitAxis?) {
        self.size = size
        self.columns = columns
        self.rows = rows
    }

    private static func columnAxis(_ width: CGFloat, fraction: CGFloat) -> WorkbenchSplitAxis {
        WorkbenchSplitAxis(length: width, fraction: fraction, preferredMinimum: 176)
    }

    private static func rowAxis(_ height: CGFloat, fraction: CGFloat) -> WorkbenchSplitAxis {
        WorkbenchSplitAxis(length: height, fraction: fraction, preferredMinimum: 154)
    }

    var gridPreview: Self {
        // A new split starts at 50%; a dual canvas keeps its current columns.
        Self(size: size, columns: columns ?? Self.columnAxis(size.width, fraction: 0.5),
             rows: rows ?? Self.rowAxis(size.height, fraction: 0.5))
    }

    func tabDropTarget(at point: CGPoint, from source: SessionPane) -> WorkbenchTabDropTarget? {
        guard CGRect(origin: .zero, size: size).contains(point) else { return nil }
        if rows == nil {
            let proposed = gridPreview
            if let rows = proposed.rows, let columns = proposed.columns,
               rows.contentLength > 0, columns.contentLength > 0, point.y >= rows.first {
                // The proposed row and column dividers are not drop zones.
                return [SessionPane.bottomLeft, .bottomRight]
                    .first { proposed.frame(for: $0).contains(point) }
                    .map { WorkbenchTabDropTarget(pane: $0, createsGrid: true) }
            }
        }
        if columns == nil {
            let pane: SessionPane = point.x < size.width / 2 ? .left : .right
            return WorkbenchTabDropTarget(pane: pane, createsGrid: false)
        }
        let panes: [SessionPane] = rows == nil ? [.left, .right] : SessionPane.allCases
        return panes.first { $0 != source && frame(for: $0).contains(point) }
            .map { WorkbenchTabDropTarget(pane: $0, createsGrid: false) }
    }

    func frame(for pane: SessionPane) -> CGRect {
        let trailing = pane == .right || pane == .bottomRight
        let bottom = pane == .bottomLeft || pane == .bottomRight
        let x = trailing ? columns.map { $0.first + $0.divider } ?? 0 : 0
        let y = bottom ? rows.map { $0.first + $0.divider } ?? 0 : 0
        let width = columns.map { trailing ? $0.second : $0.first } ?? size.width
        let height = rows.map { bottom ? $0.second : $0.first } ?? size.height
        return CGRect(x: x, y: y, width: width, height: height)
    }

    func dropFrame(for pane: SessionPane) -> CGRect {
        guard columns == nil else { return frame(for: pane) }
        // Single-pane dragging previews a side-by-side split.
        let half = size.width / 2
        return CGRect(x: pane == .left ? 0 : half, y: 0, width: half, height: size.height)
    }
}

/// Explicit widths and heights keep the PTY's intrinsic size from biasing the split.
struct WorkbenchSplitAxis {
    let contentLength: CGFloat
    let divider: CGFloat
    let minimum: CGFloat
    let first: CGFloat
    var second: CGFloat { contentLength - first }

    init(length: CGFloat, fraction: CGFloat, preferredMinimum: CGFloat) {
        divider = min(9, max(0, length))
        contentLength = max(0, length - divider)
        minimum = min(preferredMinimum, contentLength * 0.45)
        first = min(contentLength - minimum, max(minimum, contentLength * fraction))
    }

    func fraction(for requestedFirst: CGFloat) -> CGFloat {
        guard contentLength > 0 else { return 0.5 }
        return min(contentLength - minimum, max(minimum, requestedFirst)) / contentLength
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
    let title: String
    let splitting: Bool
    let grid: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 7)
            .fill(PanelPalette.accent.opacity(0.10))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(PanelPalette.accent, style: StrokeStyle(lineWidth: 1, dash: [5, 4])) }
            .overlay(alignment: .top) {
                Label {
                    Text(splitting ? "拆分到\(title)" : "移到\(title)")
                } icon: {
                    Image(systemName: grid ? "rectangle.split.2x2" : "rectangle.split.2x1")
                }
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(PanelPalette.ink)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(PanelPalette.selected, in: Capsule()).padding(.top, 12)
            }
            .padding(5)
    }
}
