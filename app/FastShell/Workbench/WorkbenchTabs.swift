import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension WorkbenchView {
    func titlebar(left: CGFloat, compact: Bool, hostSize: CGSize) -> some View {
        let collapsePills = compact || hostSize.width < 940
        return HStack(spacing: 0) {
            workbenchBrand
                .padding(.leading, 9)
                .frame(width: left - 1, alignment: .leading)
            separator
            if layout.isSplit {
                let preset = layout.currentPreset
                let splitTitle = preset.map { localized($0.titleResource) } ?? localized("多窗格分屏 (\(layout.activePanes.count))")
                let splitSymbol = preset?.symbol ?? "rectangle.split.3x1"
                Label(splitTitle, systemImage: splitSymbol)
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(muted).lineLimit(1)
                    .padding(.horizontal, 10).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                tabStrip(.left)
            }
            separator
            HStack(spacing: 3) {
                iconButton("sidebar.left", localized("显示或隐藏连接列表"), active: sidebarOpen, action: toggleSidebar)
                TopBarEnvironmentSwitcherView(apiTabs: content.apiTabs, groups: groups, compact: collapsePills)
                Button(action: openPalette) {
                    HStack(spacing: 4) {
                        Image(systemName: "magnifyingglass").font(.system(size: 13.5))
                        if !collapsePills {
                            Text("命令…").font(.system(size: 12.5)).lineLimit(1)
                        }
                    }
                    .padding(.horizontal, collapsePills ? 6 : 8).frame(height: 28)
                }
                .buttonStyle(WorkbenchButton(ink: accent))
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .accessibilityLabel("全局命令面板")
                .help("全局命令面板 (⌘K / ⌘⇧K)")

                if canUseTerminalTools {
                    Button(action: toggleTerminalTools) {
                        HStack(spacing: 4) {
                            Image(systemName: "rectangle.bottomthird.inset.filled").font(.system(size: 13))
                            if !collapsePills {
                                Text("终端工具").font(.system(size: 12, weight: .medium)).lineLimit(1)
                            }
                        }
                        .padding(.horizontal, collapsePills ? 6 : 8).frame(height: 28)
                    }
                    .buttonStyle(WorkbenchButton(ink: accent, fill: showsTerminalToolsDrawer ? PanelPalette.selected : .clear))
                    .accessibilityLabel("终端工具")
                    .accessibilityAddTraits(showsTerminalToolsDrawer ? .isSelected : [])
                    .help("终端工具")
                }

                iconButton("network", localized("双视角网络与证书链诊断"), active: netDiagOpen) {
                    netDiagOpen = true
                }
                iconButton("timeline.selection", localized("事故时间线与脱敏复盘导出"), active: IncidentTimelineStore.shared.items.count > 0) {
                    incidentTimelineOpen = true
                }
                iconButton("arrow.up.arrow.down", localized("传输中心"), active: model.transfers.pendingCount > 0) {
                    transferSheetSize = workbenchSheetSize(for: hostSize, minimum: CGSize(width: 524, height: 396),
                                                          maximum: CGSize(width: 930, height: 610))
                    transfersOpen = true
                }
                iconButton("square.stack.3d.up", localized("保存或打开工作区")) { workspacesOpen = true }
                    .disabled(!profileReady || busy)

                layoutGalleryButton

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

    private var layoutGalleryButton: some View {
        let currentSymbol = layout.currentPreset?.symbol ?? (layout.isSplit ? "rectangle.split.3x1" : "rectangle.split.2x1")
        return Button {
            layoutGalleryOpen.toggle()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: currentSymbol).font(.system(size: 13))
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
            .padding(.horizontal, 6).frame(height: 27)
        }
        .buttonStyle(WorkbenchButton(ink: layout.isSplit ? accent : muted, fill: layout.isSplit ? PanelPalette.selected : .clear))
        .disabled(!model.controlsEnabled)
        .help(localized("分屏布局画廊"))
        .accessibilityLabel(localized("分屏布局画廊"))
        .popover(isPresented: $layoutGalleryOpen, arrowEdge: .bottom) {
            WorkbenchLayoutGalleryPopover(
                currentPreset: layout.currentPreset,
                canSplitFocusedPane: layout.activePanes.count < SessionPane.allCases.count,
                canCloseFocusedPane: layout.isSplit,
                onSelectPreset: { preset in
                    layoutGalleryOpen = false
                    model.applySplitPreset(preset, in: windowID)
                    model.focusWorkbenchPane(in: windowID)
                },
                onSplitFocused: { axis in
                    layoutGalleryOpen = false
                    model.splitPane(layout.focused, axis: axis, in: windowID)
                    model.focusWorkbenchPane(in: windowID)
                },
                onCloseFocused: {
                    layoutGalleryOpen = false
                    model.closeSplitPane(layout.focused, in: windowID)
                    model.focusWorkbenchPane(in: windowID)
                }
            )
        }
    }

    private var workbenchBrand: some View {
        let size: CGFloat = 24
        return HStack(spacing: 7) {
            Group {
                if let icon = FastShellBrand.icon {
                    Image(nsImage: icon).resizable().scaledToFit()
                } else {
                    Image(systemName: "terminal.fill").font(.system(size: size - 4)).foregroundStyle(accent)
                }
            }.frame(width: size, height: size).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("FastShell").font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                Text("连接工作台").font(.system(size: 9, weight: .medium)).foregroundStyle(muted).lineLimit(1)
            }
        }.accessibilityElement(children: .combine)
    }

    func tabStrip(_ pane: SessionPane) -> some View {
        let shellByID = Dictionary(uniqueKeysWithValues: model.tabs(in: windowID, pane: pane).map { ($0.id, $0) })
        let unifiedItems = layout.unifiedTabs(in: pane)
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
                .padding(.horizontal, 5)
                .accessibilityLabel("聚焦\(title)")
                .accessibilityAddTraits(layout.focused == pane ? .isSelected : [])
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 3) {
                        ForEach(unifiedItems, id: \.self) { item in
                            unifiedTabView(item, shellByID: shellByID, pane: pane, allInPane: unifiedItems)
                                .id(item)
                        }
                        if !split { newLocalTab(in: pane) }
                    }
                    .padding(.horizontal, split ? 2 : 5).padding(.top, 4)
                }
                .scrollIndicators(.hidden)
                .onAppear { scrollToSelection(of: pane, shell: selectedTab, using: proxy) }
                .onChange(of: selectedTab) { scrollToSelection(of: pane, shell: selectedTab, using: proxy) }
                .onChange(of: layout.content(in: pane)) { scrollToSelection(of: pane, shell: selectedTab, using: proxy) }
            }
            if split {
                HStack(spacing: 2) {
                    if layout.activePanes.count < SessionPane.allCases.count {
                        iconButton("rectangle.split.2x1", localized("向右分屏"), size: 21) {
                            model.splitPane(pane, axis: .horizontal, in: windowID)
                        }
                        iconButton("rectangle.split.1x2", localized("向下分屏"), size: 21) {
                            model.splitPane(pane, axis: .vertical, in: windowID)
                        }
                    }
                    newLocalTab(in: pane)
                }
                .padding(.horizontal, 4)
            }
        }
        .frame(height: split ? Self.paneTabHeight : 42)
        .background(PanelPalette.toolbar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(split ? localized("\(title)标签栏") : localized("工作台标签"))
    }

    @ViewBuilder
    private func unifiedTabView(
        _ item: UnifiedPaneTabItem,
        shellByID: [UInt64: SessionTab],
        pane: SessionPane,
        allInPane: [UnifiedPaneTabItem]
    ) -> some View {
        switch item {
        case let .shell(id):
            if let tab = shellByID[id] {
                tabCell(tab, pane: pane, item: item, allInPane: allInPane)
            }
        case let .auxiliary(page):
            auxiliaryTabCell(page, pane: pane, item: item, allInPane: allInPane)
        }
    }

    @ViewBuilder
    private func auxiliaryTabCell(
        _ page: WorkbenchContent,
        pane: SessionPane,
        item: UnifiedPaneTabItem,
        allInPane: [UnifiedPaneTabItem]
    ) -> some View {
        switch page {
        case let .database(id):
            if let profile = connections.databases[id]?.profile {
                let realID = connections.resolvedProfileID(forTab: id)
                let icon = databases.profiles.first { $0.id == realID }?.icon ?? profile.icon
                let ordinal = connections.ordinal(forTab: id)
                contentTab(page, pane: pane, title: profile.name, ordinalBadge: ordinal, icon: icon, item: item, allInPane: allInPane)
            }
        case let .vectorDB(id):
            if let profile = connections.vectors[id]?.profile {
                let icon = vectorDBs.profiles.first { $0.id == profile.id }?.icon ?? profile.icon
                contentTab(page, pane: pane, title: profile.name, icon: icon, item: item, allInPane: allInPane)
            }
        case let .rdp(id):
            if let profile = connections.rdp[id]?.profile {
                let icon = rdpProfiles.first { $0.id == profile.id }?.icon ?? profile.icon
                contentTab(page, pane: pane, title: profile.name, icon: icon, item: item, allInPane: allInPane)
            }
        case let .service(id):
            if let tab = serviceTabs[id] {
                let realID = connections.resolvedProfileID(forTab: id)
                let current = serviceProfiles.first { $0.id == realID } ?? tab.profile
                let ordinal = connections.ordinal(forTab: id)
                contentTab(page, pane: pane, title: current.name, ordinalBadge: ordinal, icon: current.icon, item: item, allInPane: allInPane)
            }
        case let .vnc(id):
            if let desktop = nativeDesktops[id] {
                let profile = externalProfiles.first { $0.id == id } ?? desktop.profile
                contentTab(page, pane: pane, title: profile.name, icon: profile.icon, item: item, allInPane: allInPane)
            }
        case let .api(id):
            if let tab = content.apiTabs.tabs[id] {
                contentTab(page, pane: pane, title: tab.request.name, symbol: "bolt.horizontal.circle", item: item, allInPane: allInPane)
            }
        case .drivers:
            contentTab(page, pane: pane, title: localized("插件管理"), symbol: "shippingbox", item: item, allInPane: allInPane)
        case .terminal:
            EmptyView()
        }
    }

    private func contentTab(
        _ page: WorkbenchContent,
        pane: SessionPane,
        title: String,
        ordinalBadge: Int? = nil,
        icon: ServerIconPreset? = nil,
        symbol: String = "terminal",
        item: UnifiedPaneTabItem,
        allInPane: [UnifiedPaneTabItem]
    ) -> some View {
        let visible = layout.content(in: pane) == page
        let active = visible && layout.focused == pane
        return HStack(spacing: 1) {
            Button { showContent(page) } label: {
                HStack(spacing: 5) {
                    if let icon { ServerIconBadge(preset: icon) }
                    else { Image(systemName: symbol).accessibilityHidden(true) }
                    Text(verbatim: title).lineLimit(1).truncationMode(.middle)
                    if let ordinalBadge {
                        secondaryOrdinalBadge(ordinalBadge)
                    }
                }
                .frame(maxWidth: 148).padding(.leading, 7).padding(.trailing, 3)
                .frame(height: layout.isSplit ? 31 : 37).contentShape(Rectangle())
            }
            .buttonStyle(WorkbenchButton(ink: visible ? ink : muted))
            .simultaneousGesture(tabDrag(title: title, item: item, allInPane: allInPane, from: pane) { moveContent(page, to: $0) })
            .accessibilityAddTraits(visible ? .isSelected : []).help(title)
            iconButton("xmark", localized("关闭 \(title)"), size: 20) { closeContent(page) }
        }
        .font(.system(size: 12))
        .background(visible ? surface : .clear, in: RoundedRectangle(cornerRadius: 5))
        .overlay(alignment: .top) {
            if visible { Capsule().fill(active ? copper : hair).frame(height: 2).padding(.horizontal, 5).allowsHitTesting(false) }
        }
        .workbenchContextMenu(title) {
            var actions = reorderAndWindowActions(item: item, allInPane: allInPane, pane: pane) {
                if let newWin = model.detachAuxiliaryTabToNewWindow(page, from: windowID) {
                    openWindow(id: FastShellApp.workbenchScene, value: newWin)
                }
            }
            actions += moveActions(from: pane) { moveContent(page, to: $0) }
            actions.append(WorkbenchPopupItem(localized("关闭此标签"), icon: "xmark", separator: true) { closeContent(page) })
            return actions
        }
    }

    private func secondaryOrdinalBadge(_ ordinal: Int) -> some View {
        Text(verbatim: "#\(ordinal)")
            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
            .foregroundStyle(accent)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 3.5))
            .fixedSize()
    }

    private func scrollToSelection(of pane: SessionPane, shell: UInt64?, using proxy: ScrollViewProxy) {
        let page = layout.content(in: pane)
        if page != .terminal { proxy.scrollTo(UnifiedPaneTabItem.auxiliary(page)) }
        else if let shell { proxy.scrollTo(UnifiedPaneTabItem.shell(shell)) }
    }

    private func newLocalTab(in pane: SessionPane) -> some View {
        iconButton("plus", layout.isSplit ? localized("在\(layout.title(for: pane))新建本地终端") : localized("新建本地终端 (⌘T)"), size: 24) {
            focusPane(pane)
            openLocal()
        }.disabled(!model.controlsEnabled)
    }

    private func tabCell(
        _ tab: SessionTab,
        pane: SessionPane,
        item: UnifiedPaneTabItem,
        allInPane: [UnifiedPaneTabItem]
    ) -> some View {
        let visible = layout.content(in: pane) == .terminal && layout[pane] == tab.id
        let active = visible && layout.focused == pane
        return HStack(spacing: 2) {
            Button { activate(tab.id) } label: {
                HStack(spacing: 7) {
                    if tab.dockerTarget != nil { DockerActionIcon(kind: .exec).foregroundStyle(DockerUI.ink) }
                    else { ServerIconBadge(preset: tab.profile?.icon ?? tab.externalProfile?.icon ?? tab.restoredEntry?.badgeIcon) }
                    Text(tab.title).lineLimit(1).truncationMode(.middle).frame(maxWidth: 148)
                    phaseMark(tab.phase)
                }
                .padding(.leading, 7).padding(.trailing, 4).frame(height: layout.isSplit ? 31 : 37)
                .contentShape(Rectangle())
            }
            .buttonStyle(WorkbenchButton(ink: active || visible ? ink : muted))
            .simultaneousGesture(tabDrag(title: tab.title, item: item, allInPane: allInPane, from: pane) { moveTab(tab.id, to: $0) })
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
        .workbenchContextMenu(tab.title) { tabActions(tab, pane: pane, item: item, allInPane: allInPane) }
    }

    private func reorderAndWindowActions(
        item: UnifiedPaneTabItem,
        allInPane: [UnifiedPaneTabItem],
        pane: SessionPane,
        detachToNewWindow: @escaping @MainActor () -> Void
    ) -> [WorkbenchPopupItem] {
        let idx = allInPane.firstIndex(of: item) ?? 0
        let canMoveLeft = model.controlsEnabled && idx > 0
        let canMoveRight = model.controlsEnabled && idx + 1 < allInPane.count
        let canDetach = model.controlsEnabled && (layout.tabCount > 1 || model.windows.count > 1)
        return [
            WorkbenchPopupItem(localized("移到新窗口"), icon: "macwindow.badge.plus", enabled: canDetach) {
                detachToNewWindow()
            },
            WorkbenchPopupItem(localized("左移标签"), icon: "arrow.left", enabled: canMoveLeft, separator: true) {
                guard idx > 0 else { return }
                model.reorderPaneTab(item, before: allInPane[idx - 1], in: pane, window: windowID)
            },
            WorkbenchPopupItem(localized("右移标签"), icon: "arrow.right", enabled: canMoveRight) {
                guard idx + 1 < allInPane.count else { return }
                let afterTarget = (idx + 2 < allInPane.count) ? allInPane[idx + 2] : nil
                model.reorderPaneTab(item, before: afterTarget, in: pane, window: windowID)
            }
        ]
    }

    private func moveActions(from pane: SessionPane, move: @escaping (SessionPane) -> Void) -> [WorkbenchPopupItem] {
        let destinations: [SessionPane] = layout.isSplit ? layout.activePanes : [.left, .right]
        var items = destinations.map { destination in
            let title = layout.title(for: destination)
            return WorkbenchPopupItem(
                layout.isSplit ? localized("移到\(title)") : localized("拆分到\(title)"),
                icon: "rectangle.split.2x1",
                enabled: model.controlsEnabled && (!layout.isSplit || pane != destination)
            ) { move(destination) }
        }
        if layout.activePanes.count < SessionPane.allCases.count {
            items.append(WorkbenchPopupItem(localized("向右新建分屏窗格"), icon: "rectangle.righthalf.inset.filled", enabled: model.controlsEnabled, separator: true) {
                if let created = model.windows[windowID]?.activePanes.count, created < SessionPane.allCases.count {
                    model.splitPane(pane, axis: .horizontal, in: windowID)
                    if let target = model.windows[windowID]?.focused { move(target) }
                }
            })
            items.append(WorkbenchPopupItem(localized("向下新建分屏窗格"), icon: "rectangle.bottomhalf.inset.filled", enabled: model.controlsEnabled) {
                model.splitPane(pane, axis: .vertical, in: windowID)
                if let target = model.windows[windowID]?.focused { move(target) }
            })
        }
        return items
    }

    private func tabActions(
        _ tab: SessionTab,
        pane: SessionPane,
        item: UnifiedPaneTabItem,
        allInPane: [UnifiedPaneTabItem]
    ) -> [WorkbenchPopupItem] {
        let enabled = model.controlsEnabled
        var actions = reorderAndWindowActions(item: item, allInPane: allInPane, pane: pane) {
            if let newWin = model.detachShellTabToNewWindow(tab.id) {
                openWindow(id: FastShellApp.workbenchScene, value: newWin)
            }
        }
        actions += moveActions(from: pane) { moveTab(tab.id, to: $0) }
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

    private func tabDrag(
        title: String,
        item: UnifiedPaneTabItem,
        allInPane: [UnifiedPaneTabItem],
        from pane: SessionPane,
        move: @escaping (SessionPane) -> Void
    ) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .named("workbench-tabs"))
            .updating($tabPointer) { value, pointer, _ in
                if model.controlsEnabled { pointer = TabPointer(title: title, source: pane, location: value.location) }
            }
            .onEnded { value in
                if let target = tabDestination(at: value.location, from: pane) {
                    move(target.pane)
                    return
                }
                // Horizontal in-bar drag-to-reorder across mixed tab types when dropped within the strip!
                let dx = value.translation.width
                let dy = abs(value.translation.height)
                guard dy < 44, abs(dx) >= 48, let curIndex = allInPane.firstIndex(of: item) else { return }
                let stepEstimate = Int((dx / 118.0).rounded())
                guard stepEstimate != 0 else { return }
                let targetIndex = min(max(0, curIndex + stepEstimate), allInPane.count - 1)
                guard targetIndex != curIndex else { return }
                if targetIndex < curIndex {
                    model.reorderPaneTab(item, before: allInPane[targetIndex], in: pane, window: windowID)
                } else {
                    let beforeItem = (targetIndex + 1 < allInPane.count) ? allInPane[targetIndex + 1] : nil
                    model.reorderPaneTab(item, before: beforeItem, in: pane, window: windowID)
                }
            }
    }
}

private struct WorkbenchLayoutGalleryPopover: View {
    @Environment(\.locale) private var locale
    let currentPreset: WorkbenchSplitPreset?
    let canSplitFocusedPane: Bool
    let canCloseFocusedPane: Bool
    let onSelectPreset: @MainActor (WorkbenchSplitPreset) -> Void
    let onSplitFocused: @MainActor (SplitAxis) -> Void
    let onCloseFocused: @MainActor () -> Void

    private let columns = [GridItem(.flexible(), spacing: 7), GridItem(.flexible(), spacing: 7)]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("分屏布局画廊")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(PanelPalette.ink)

            LazyVGrid(columns: columns, spacing: 7) {
                ForEach(WorkbenchSplitPreset.allCases) { preset in
                    let active = currentPreset == preset
                    Button {
                        onSelectPreset(preset)
                    } label: {
                        VStack(spacing: 5) {
                            SplitPresetDiagram(preset: preset, active: active)
                                .frame(height: 30)
                            Text(preset.titleResource)
                                .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                                .lineLimit(1)
                        }
                        .padding(7)
                        .frame(maxWidth: .infinity)
                        .background(active ? PanelPalette.selected : PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(active ? PanelPalette.accent : PanelPalette.track, lineWidth: 1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            PanelRule()

            HStack(spacing: 6) {
                WorkbenchAction("向右拆分当前窗格", compact: true) { onSplitFocused(.horizontal) }
                    .disabled(!canSplitFocusedPane)
                WorkbenchAction("向下拆分当前窗格", compact: true) { onSplitFocused(.vertical) }
                    .disabled(!canSplitFocusedPane)
            }
            if canCloseFocusedPane {
                WorkbenchAction("关闭当前分屏窗格", destructive: true, compact: true) { onCloseFocused() }
            }
        }
        .padding(12)
        .frame(width: 286)
        .background(PanelPalette.popup)
        .foregroundStyle(PanelPalette.ink)
    }
}

private struct SplitPresetDiagram: View {
    let preset: WorkbenchSplitPreset
    let active: Bool

    private var stroke: Color { active ? PanelPalette.accent : PanelPalette.muted }
    private var fill: Color { active ? PanelPalette.accent.opacity(0.18) : PanelPalette.surface }

    private var box: some View {
        RoundedRectangle(cornerRadius: 2.5)
            .fill(fill)
            .overlay { RoundedRectangle(cornerRadius: 2.5).strokeBorder(stroke, lineWidth: 1) }
    }

    var body: some View {
        switch preset {
        case .single:
            box
        case .sideBySide:
            HStack(spacing: 2.5) { box; box }
        case .stacked:
            VStack(spacing: 2.5) { box; box }
        case .leftOneRightTwo:
            HStack(spacing: 2.5) {
                box
                VStack(spacing: 2.5) { box; box }
            }
        case .leftTwoRightOne:
            HStack(spacing: 2.5) {
                VStack(spacing: 2.5) { box; box }
                box
            }
        case .grid2x2:
            VStack(spacing: 2.5) {
                HStack(spacing: 2.5) { box; box }
                HStack(spacing: 2.5) { box; box }
            }
        }
    }
}

extension SessionLayout {
    func title(for pane: SessionPane) -> String {
        switch currentPreset {
        case .leftOneRightTwo:
            switch pane {
            case .left: return WorkbenchLocalization.string("左栏")
            case .right: return WorkbenchLocalization.string("右上")
            case .bottomRight: return WorkbenchLocalization.string("右下")
            default: break
            }
        case .leftTwoRightOne:
            switch pane {
            case .left: return WorkbenchLocalization.string("左上")
            case .bottomLeft: return WorkbenchLocalization.string("左下")
            case .right: return WorkbenchLocalization.string("右栏")
            default: break
            }
        default:
            break
        }
        switch pane {
        case .left: return WorkbenchLocalization.string(isGrid ? "左上" : (isVerticalSplit ? "上栏" : "左栏"))
        case .right: return WorkbenchLocalization.string(isGrid ? "右上" : (isVerticalSplit ? "下栏" : "右栏"))
        case .bottomLeft: return WorkbenchLocalization.string("左下")
        case .bottomRight: return WorkbenchLocalization.string("右下")
        case .extra1: return WorkbenchLocalization.string("分屏 5")
        case .extra2: return WorkbenchLocalization.string("分屏 6")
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
