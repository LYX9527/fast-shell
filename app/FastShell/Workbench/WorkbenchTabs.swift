import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension WorkbenchView {
    func titlebar(left: CGFloat, compact: Bool, hostSize: CGSize) -> some View {
        HStack(spacing: 0) {
            workbenchBrand
                .padding(.leading, 9)
                .frame(width: left - 1, alignment: .leading)
            separator
            if layout.isSplit {
                Label(layout.isGrid ? localized("网格分屏") : localized("左右分屏"),
                      systemImage: layout.isGrid ? "rectangle.split.2x2" : "rectangle.split.2x1")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(muted).lineLimit(1)
                    .padding(.horizontal, 10).frame(maxWidth: .infinity, alignment: .leading)
            } else { tabStrip(.left) }
            separator
            HStack(spacing: 4) {
                iconButton("sidebar.left", localized("显示或隐藏连接列表"), active: sidebarOpen, action: toggleSidebar)
                Button(action: openPalette) {
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass").font(.system(size: 14))
                        if !compact { Text("连接…").font(.system(size: 13)) }
                    }
                    .padding(.horizontal, 8).frame(height: 28)
                }
                .buttonStyle(WorkbenchButton(ink: accent))
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .accessibilityLabel("快速连接")
                .help("快速连接 (⌘⇧K)")
                if canUseTerminalTools {
                    Button(action: toggleTerminalTools) {
                        HStack(spacing: 5) {
                            Image(systemName: "rectangle.bottomthird.inset.filled").font(.system(size: 13))
                            Text("终端工具").font(.system(size: 12, weight: .medium)).lineLimit(1).fixedSize()
                        }.padding(.horizontal, compact ? 6 : 8).frame(height: 28)
                    }
                    .buttonStyle(WorkbenchButton(ink: accent, fill: showsTerminalToolsDrawer ? PanelPalette.selected : .clear))
                    .accessibilityLabel("终端工具")
                    .accessibilityAddTraits(showsTerminalToolsDrawer ? .isSelected : [])
                    .help("终端工具")
                }
                iconButton("arrow.up.arrow.down", localized("传输中心"), active: model.transfers.pendingCount > 0) {
                    transferSheetSize = workbenchSheetSize(for: hostSize, minimum: CGSize(width: 524, height: 396),
                                                          maximum: CGSize(width: 930, height: 610))
                    transfersOpen = true
                }
                iconButton("square.stack.3d.up", localized("保存或打开工作区")) { workspacesOpen = true }.disabled(!profileReady || busy)
                iconButton("rectangle.split.2x1", localized(layout.isGrid ? "合并所有窗格" : (layout.isSplit ? "合并左右窗格" : "左右分屏")),
                           active: layout.isSplit && !layout.isGrid) {
                    model.toggleSplit(in: windowID)
                    model.focusWorkbenchPane(in: windowID)
                }.disabled(!model.controlsEnabled)
                iconButton("rectangle.split.2x2", localized(layout.isGrid ? "返回左右分屏" : "网格分屏"), active: layout.isGrid) {
                    if layout.isGrid { model.disableGrid(in: windowID) }
                    else { model.enableGrid(in: windowID) }
                    model.focusWorkbenchPane(in: windowID)
                }.disabled(!model.controlsEnabled)
                HStack(spacing: 1) {
                    iconButton("sidebar.right", localized("显示或隐藏右栏"), active: showsInspector) { setInspector(!inspectorOpen) }
                        .disabled(!canToggleInspector)
                    if activePage == .terminal { terminalInspectorMenu }
                }
            }
            .padding(.horizontal, 8)
        }
        .frame(height: 42)
        .background(PanelPalette.toolbar)
    }

    @ViewBuilder private func auxiliaryTabs(in pane: SessionPane) -> some View {
        ForEach(layout.auxiliaryTabs(in: pane), id: \.self) { page in
            switch page {
            case let .database(id):
                if let profile = connections.databases[id]?.profile {
                    let icon = databases.profiles.first { $0.id == profile.id }?.icon ?? profile.icon
                    contentTab(page, pane: pane, title: profile.name, icon: icon).id(page)
                }
            case let .vectorDB(id):
                if let profile = connections.vectors[id]?.profile {
                    let icon = vectorDBs.profiles.first { $0.id == profile.id }?.icon ?? profile.icon
                    contentTab(page, pane: pane, title: profile.name, icon: icon).id(page)
                }
            case let .rdp(id):
                if let profile = connections.rdp[id]?.profile {
                    let icon = rdpProfiles.first { $0.id == profile.id }?.icon ?? profile.icon
                    contentTab(page, pane: pane, title: profile.name, icon: icon).id(page)
                }
            case let .service(id):
                if let tab = serviceTabs[id] {
                    let current = serviceProfiles.first { $0.id == id } ?? tab.profile
                    contentTab(page, pane: pane, title: current.name, icon: current.icon).id(page)
                }
            case let .vnc(id):
                if let desktop = nativeDesktops[id] {
                    let profile = externalProfiles.first { $0.id == id } ?? desktop.profile
                    contentTab(page, pane: pane, title: profile.name, icon: profile.icon).id(page)
                }
            case let .api(id):
                if let tab = content.apiTabs.tabs[id] { contentTab(page, pane: pane, title: tab.request.name, symbol: "bolt.horizontal.circle").id(page) }
            case .drivers:
                contentTab(page, pane: pane, title: localized("插件管理"), symbol: "shippingbox").id(page)
            case .terminal: EmptyView()
            }
        }
    }

    private func contentTab(_ page: WorkbenchContent, pane: SessionPane, title: String,
                            icon: ServerIconPreset? = nil, symbol: String = "terminal") -> some View {
        let visible = layout.content(in: pane) == page
        let active = visible && layout.focused == pane
        return HStack(spacing: 1) {
            Button { showContent(page) } label: {
                HStack(spacing: 5) {
                    if let icon { ServerIconBadge(preset: icon) }
                    else { Image(systemName: symbol).accessibilityHidden(true) }
                    Text(verbatim: title).lineLimit(1).truncationMode(.middle)
                }.frame(maxWidth: 135).padding(.leading, 7).padding(.trailing, 3)
                    .frame(height: layout.isSplit ? 31 : 37).contentShape(Rectangle())
            }
            .buttonStyle(WorkbenchButton(ink: visible ? ink : muted))
            .simultaneousGesture(tabDrag(title: title, from: pane) { moveContent(page, to: $0) })
            .accessibilityAddTraits(visible ? .isSelected : []).help(title)
            iconButton("xmark", localized("关闭 \(title)"), size: 20) { closeContent(page) }
        }
        .font(.system(size: 12))
        .background(visible ? surface : .clear, in: RoundedRectangle(cornerRadius: 5))
        .overlay(alignment: .top) {
            if visible { Capsule().fill(active ? copper : hair).frame(height: 2).padding(.horizontal, 5).allowsHitTesting(false) }
        }
        .workbenchContextMenu(title) {
            moveActions(from: pane) { moveContent(page, to: $0) } +
                [WorkbenchPopupItem(localized("关闭此标签"), icon: "xmark", separator: true) { closeContent(page) }]
        }
    }
    private var workbenchBrand: some View {
        let size: CGFloat = 26
        return HStack(spacing: 8) {
            Group {
                if let icon = FastShellBrand.icon {
                    Image(nsImage: icon).resizable().scaledToFit()
                } else {
                    Image(systemName: "terminal.fill").font(.system(size: size - 4)).foregroundStyle(accent)
                }
            }.frame(width: size, height: size).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("FastShell").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text("连接工作台").font(.system(size: 9, weight: .medium)).foregroundStyle(muted).lineLimit(1)
            }
        }.accessibilityElement(children: .combine)
    }

    func tabStrip(_ pane: SessionPane) -> some View {
        let displayed = model.tabs(in: windowID, pane: pane)
        let split = layout.isSplit
        let selectedTab = layout[pane]
        let title = layout.title(for: pane)
        return HStack(spacing: 0) {
            if split {
                Button {
                    focusPane(pane)
                    refreshTerminalFocus()
                } label: {
                    Text(verbatim: title).font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6).frame(height: 22)
                }
                .buttonStyle(WorkbenchButton(ink: layout.focused == pane ? copper : muted,
                                             fill: layout.focused == pane ? PanelPalette.copperFill : .clear))
                .padding(.horizontal, 6)
                .accessibilityLabel("聚焦\(title)")
                .accessibilityAddTraits(layout.focused == pane ? .isSelected : [])
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 3) {
                        ForEach(displayed) { tab in tabCell(tab, pane: pane).id(tab.id) }
                        auxiliaryTabs(in: pane)
                        if !split { newLocalTab(in: pane) }
                    }
                    .padding(.horizontal, split ? 2 : 5).padding(.top, 4)
                }
                .scrollIndicators(.hidden)
                .onAppear { scrollToSelection(of: pane, shell: selectedTab, using: proxy) }
                .onChange(of: selectedTab) { scrollToSelection(of: pane, shell: selectedTab, using: proxy) }
                .onChange(of: layout.content(in: pane)) { scrollToSelection(of: pane, shell: selectedTab, using: proxy) }
            }
            if split { newLocalTab(in: pane).padding(.horizontal, 4) }
        }
        .frame(height: split ? Self.paneTabHeight : 42)
        .background(PanelPalette.toolbar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(split ? localized("\(title)标签栏") : localized("工作台标签"))
    }

    private func scrollToSelection(of pane: SessionPane, shell: UInt64?, using proxy: ScrollViewProxy) {
        let page = layout.content(in: pane)
        if page != .terminal { proxy.scrollTo(page) }
        else if let shell { proxy.scrollTo(shell) }
    }

    private func newLocalTab(in pane: SessionPane) -> some View {
        iconButton("plus", layout.isSplit ? localized("在\(layout.title(for: pane))新建本地终端") : localized("新建本地终端 (⌘T)"), size: 24) {
            focusPane(pane)
            openLocal()
        }.disabled(!model.controlsEnabled)
    }

    private func tabCell(_ tab: SessionTab, pane: SessionPane) -> some View {
        let visible = layout.content(in: pane) == .terminal && layout[pane] == tab.id
        let active = visible && layout.focused == pane
        return HStack(spacing: 2) {
            Button { activate(tab.id) } label: {
                HStack(spacing: 7) {
                    if tab.dockerTarget != nil { DockerActionIcon(kind: .exec).foregroundStyle(DockerUI.ink) }
                    else { ServerIconBadge(preset: tab.profile?.icon) }
                    Text(tab.title).lineLimit(1).truncationMode(.middle).frame(maxWidth: 148)
                    phaseMark(tab.phase)
                }
                .padding(.leading, 7).padding(.trailing, 4).frame(height: layout.isSplit ? 31 : 37)
                .contentShape(Rectangle())
            }
            .buttonStyle(WorkbenchButton(ink: active || visible ? ink : muted))
            .simultaneousGesture(tabDrag(title: tab.title, from: pane) { moveTab(tab.id, to: $0) })
            .help(tab.title)
            .accessibilityAddTraits(visible ? .isSelected : [])
            .accessibilityValue(layout.isSplit ? "\(layout.title(for: pane)) · \(tab.phase.caption)" : tab.phase.caption)
            iconButton("xmark", localized("关闭 \(tab.title)"), size: 22) { model.close(tab.id) }
                .padding(.trailing, 3).disabled(!model.controlsEnabled)
        }
        .font(.system(size: layout.isSplit ? 12 : 13))
        .background(visible ? surface : .clear, in: RoundedRectangle(cornerRadius: 5))
        .overlay(alignment: .top) {
            if visible {
                Capsule().fill(active ? (tab.dockerTarget == nil ? copper : DockerUI.ink) : hair)
                    .frame(height: 2).padding(.horizontal, 5).allowsHitTesting(false)
            }
        }
        .workbenchContextMenu(tab.title) { tabActions(tab, pane: pane) }
    }

    private func moveActions(from pane: SessionPane, move: @escaping (SessionPane) -> Void) -> [WorkbenchPopupItem] {
        let destinations: [SessionPane] = layout.isSplit ? layout.activePanes : [.left, .right]
        return destinations.map { destination in
            let title = layout.title(for: destination)
            let icon = layout.isGrid ? "rectangle.split.2x2" : (destination == .left ? "rectangle.lefthalf.inset.filled" : "rectangle.righthalf.inset.filled")
            return WorkbenchPopupItem(layout.isSplit ? localized("移到\(title)") : localized("拆分到\(title)"),
                                      icon: icon, enabled: model.controlsEnabled && (!layout.isSplit || pane != destination)) { move(destination) }
        }
    }

    private func tabActions(_ tab: SessionTab, pane: SessionPane) -> [WorkbenchPopupItem] {
        let enabled = model.controlsEnabled
        var actions = moveActions(from: pane) { moveTab(tab.id, to: $0) }
        actions.append(WorkbenchPopupItem(localized("关闭此标签"), icon: "xmark", enabled: enabled, separator: true) { model.close(tab.id) })
        for scope in [SessionTabCloseScope.left, .right, .others, .all] {
            let title = localized(scope.menuTitle(shellOnly: layout.hasAuxiliaryTabs))
            let ids = model.tabIDs(toClose: scope, relativeTo: tab.id, in: windowID)
            actions.append(WorkbenchPopupItem(title + "…", icon: scope.menuIcon, enabled: enabled && !ids.isEmpty,
                                              destructive: true) {
                let current = model.tabIDs(toClose: scope, relativeTo: tab.id, in: windowID)
                if !current.isEmpty { tabCloseRequest = TabCloseRequest(title: title, ids: current) }
            })
        }
        return actions
    }

    private func moveTab(_ id: UInt64, to pane: SessionPane) {
        guard model.controlsEnabled, tabs.contains(where: { $0.id == id }) else { return }
        showSessionDetails()
        model.moveTab(id, to: pane, in: windowID)
        model.focusWorkbenchPane(in: windowID)
    }

    private func moveContent(_ page: WorkbenchContent, to pane: SessionPane) {
        guard model.controlsEnabled else { return }
        model.moveContent(page, to: pane, in: windowID)
        model.focusWorkbenchPane(in: windowID)
    }

    private func tabDrag(title: String, from pane: SessionPane, move: @escaping (SessionPane) -> Void) -> some Gesture {
        // This gesture is scoped to the originating window and never uses the system pasteboard.
        DragGesture(minimumDistance: 8, coordinateSpace: .named("workbench-tabs"))
            .updating($tabPointer) { value, pointer, _ in
                if model.controlsEnabled { pointer = TabPointer(title: title, source: pane, location: value.location) }
            }
            .onEnded { value in
                // A cancelled gesture resets tabPointer without ever committing the preview.
                if let target = tabDestination(at: value.location, from: pane) { move(target.pane) }
            }
    }
}

extension SessionLayout {
    func title(for pane: SessionPane) -> String {
        switch pane {
        case .left: WorkbenchLocalization.string(isGrid ? "左上" : "左栏")
        case .right: WorkbenchLocalization.string(isGrid ? "右上" : "右栏")
        case .bottomLeft: WorkbenchLocalization.string("左下")
        case .bottomRight: WorkbenchLocalization.string("右下")
        }
    }
}

private extension SessionTabCloseScope {
    func menuTitle(shellOnly: Bool) -> LocalizedStringResource {
        switch (self, shellOnly) {
        case (.all, false): "关闭全部标签"
        case (.left, false): "关闭左侧标签"
        case (.right, false): "关闭右侧标签"
        case (.others, false): "关闭其他标签"
        case (.all, true): "关闭全部 Shell 标签"
        case (.left, true): "关闭左侧 Shell 标签"
        case (.right, true): "关闭右侧 Shell 标签"
        case (.others, true): "关闭其他 Shell 标签"
        }
    }

    var menuIcon: String {
        switch self {
        case .all: "xmark.rectangle"
        case .left: "arrow.left.to.line"
        case .right: "arrow.right.to.line"
        case .others: "rectangle.on.rectangle.slash"
        }
    }
}

struct TabCloseRequest {
    let title: String
    let ids: [UInt64]
}
struct TabPointer {
    let title: String
    let source: SessionPane
    let location: CGPoint
}
