import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct WorkbenchView: View {
    @ObservedObject var model: WorkspaceModel
    let windowID: UUID
    @ObservedObject var content: WorkbenchContentRouter
    @ObservedObject var rdp: RDPSessionModel
    @StateObject private var databaseSession = DatabaseSessionModel()
    @EnvironmentObject private var databases: DatabaseWorkbenchModel
    @StateObject private var vectorDBSession = VectorDBSessionModel()
    @EnvironmentObject private var vectorDBs: VectorDBWorkbenchModel
    @Environment(\.openWindow) private var openWindow
    @State private var connectionFilter: Set<ConnectionFilter> = []
    @State private var driverCategory = DriverCategory.database
    @State private var databaseEdit: JDBCProfile?
    @State private var databaseReset: DatabaseResetRequest?
    @State private var databaseRemoval: JDBCProfile?
    @State private var databaseTreeCollapsed = false
    @State private var vectorDBEdit: VectorDBProfile?
    @State private var vectorDBRemoval: VectorDBProfile?
    @State private var vectorDBTreeCollapsed = false
    @State private var recentCatalogToOpen: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sidebarOpen = true
    @State private var inspectorOpen = true
    @AppStorage("workbench.terminal.toolsEnabled") private var terminalToolsEnabled = true
    @AppStorage("workbench.terminal.sftpEnabled") private var terminalSFTPEnabled = true
    @State private var shellInspectorWidth: CGFloat?
    @State private var sidebarWidth: CGFloat?
    @State private var databaseInspectorWidth: CGFloat?
    @State private var sidebarResizeDrag: CGFloat = 0
    @State private var inspectorDrag: CGFloat = 0
    @State private var panels = SessionPanelCache()
    @State private var toasts = WorkbenchToastCenter()
    @State private var historyToasts = WorkbenchToastCenter()
    @State private var forwarding = false
    @State private var dockerInspectorSession: UInt64?
    // Local tabs belong to this window; saved connection groups share their live state.
    @State private var localGroupOpen = false
    @State private var profiles: [ConnectionProfile] = []
    @State private var serviceProfiles: [ServiceProfile] = []
    private var serviceTabs: [UUID: ServiceWorkbenchTab] { content.services.tabs }
    @State private var serviceEdit: ServiceProfile?
    @State private var serviceRemoval: ServiceProfile?
    @State private var serviceCatalogFailure: String?
    @State private var rdpProfiles: [RDPProfile] = []
    @State private var rdpCatalogFailure: String?
    @State private var rdpEdit: RDPProfile?
    @State private var rdpRemoval: RDPProfile?
    @State private var rdpReplacement: RDPReplacement?
    @State private var groups: [ConnectionGroup] = []
    @State private var sidebarDrag: SidebarMoveDrag?
    @State private var groupEdit: GroupEdit?
    @State private var groupDelete: ConnectionGroup?
    @State private var profileReady = false
    @State private var busy = false
    @State private var catalogRefreshPending = false
    @State private var storageFailure: String?
    @State private var paletteOpen = false
    @State private var migrationOpen = false
    @State private var workspacesOpen = false
    @State private var transfersOpen = false
    @State private var transferSheetSize = CGSize(width: 930, height: 610)
    @State private var previousOutput: SessionTab?
    @State private var query = ""
    @State private var draft: ProfileDraft?
    @State private var pendingDraft: ProfileDraft?
    @State private var pendingConnection: SavedConnection?
    @State private var removeCandidate: ConnectionProfile?
    @State private var previewedProfileID: UUID?
    @State private var inspectedHop: (session: UInt64, index: Int)?
    @State private var forgetCandidate: ConnectionProfile?
    @State private var credentialFailure: String?
    @State private var reconnectCandidate: UInt64?
    @State private var tabCloseRequest: TabCloseRequest?
    @State private var splitFraction: CGFloat = 0.5
    @State private var dividerHovered = false
    @State private var consoleBounds = CGRect.zero
    @GestureState private var tabPointer: TabPointer?
    @FocusState private var focusedProfileID: UUID?
    @FocusState private var focusedRDPProfileID: UUID?
    private var store: ProfileStore { model.store }
    private var tabs: [SessionTab] { model.tabs(in: windowID) }
    private var layout: SessionLayout { model.layout(in: windowID) }
    private var activePage: WorkbenchContent { layout.selectedContent }
    private var selectedID: UInt64? { layout.selectedID }
    private var selected: SessionTab? { model.selected(in: windowID) }

    private let surface = Color(rgb: 0x262628), terminal = Color(nsColor: TerminalSurface.canvas)
    private let raised = Color(rgb: 0x2d2d30), ink = Color(rgb: 0xece9ee)
    private let muted = Color(rgb: 0xb9b5bf), dim = Color(rgb: 0xa8a4af)
    private let hair = Color(rgb: 0x3b3a40), accent = Color(rgb: 0xb8a7d9)
    private let copper = Color(rgb: 0xf39c75), good = Color(rgb: 0x87cbb0)

    var body: some View {
        windowContent
            .alert("删除数据库连接？", isPresented: databaseRemovalPresented, presenting: databaseRemoval) { profile in
                Button("删除", role: .destructive) { Task { await databases.remove(profile) } }
                Button("取消", role: .cancel) {}
            } message: { profile in
                Text("删除「\(profile.name)」的本地配置和加密保存的密码，不会删除数据库或文件。")
            }
            .alert("删除向量数据库连接？", isPresented: Binding(get: { vectorDBRemoval != nil }, set: { if !$0 { vectorDBRemoval = nil } }),
                   presenting: vectorDBRemoval) { profile in
                Button("删除", role: .destructive) { Task { await vectorDBs.remove(profile) } }
                Button("取消", role: .cancel) {}
            } message: { profile in
                Text("删除「\(profile.name)」的本地配置和加密保存的凭据，不会影响远程向量库数据。")
            }
            .alert("结束当前数据库会话？", isPresented: Binding(get: { databaseReset != nil }, set: { if !$0 { databaseReset = nil } }),
                   presenting: databaseReset) { request in
                Button(request.reconnect ? "重新连接" : "断开连接", role: .destructive) { resetDatabase(request) }
                Button("取消", role: .cancel) { }
            } message: { _ in
                Text("会关闭此连接的表格和 SQL 标签页。未保存的 SQL 和未提交的事务不会保留。")
            }
            .alert("切换远程桌面？", isPresented: Binding(get: { rdpReplacement != nil }, set: { if !$0 { rdpReplacement = nil } }),
                   presenting: rdpReplacement) { request in
                Button("断开并打开", role: .destructive) { replaceRDP(request) }
                Button("取消", role: .cancel) {}
            } message: { request in
                Text("此窗口只能打开一个远程桌面标签。打开「\(request.target.name)」将关闭「\(request.current.name)」及其会话。")
            }
            .alert("删除远程桌面连接？", isPresented: Binding(get: { rdpRemoval != nil }, set: { if !$0 { rdpRemoval = nil } }),
                   presenting: rdpRemoval) { profile in
                Button("删除", role: .destructive) { Task { await removeRDP(profile) } }
                Button("取消", role: .cancel) {}
            } message: { profile in
                Text("删除「\(profile.name)」的本地配置，不会断开已打开的远程桌面。")
            }
            .alert("删除已保存的连接？", isPresented: Binding(get: { serviceRemoval != nil }, set: { if !$0 { serviceRemoval = nil } }),
                   presenting: serviceRemoval) { profile in
                Button("删除", role: .destructive) { Task { await removeService(profile) } }
                Button("取消", role: .cancel) {}
            } message: { profile in
                Text("删除「\(profile.name)」的本地配置和加密密码，不会删除远程数据或关闭已打开的会话。")
            }
    }

    private var databaseRemovalPresented: Binding<Bool> {
        Binding(get: { databaseRemoval != nil }, set: { if !$0 { databaseRemoval = nil } })
    }

    private var shellLayout: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let defaultLeft: CGFloat = width <= 850 ? 146 : (width <= 1120 ? 173 : 205)
            let defaultRight: CGFloat = width <= 850 ? 232 : (width <= 1120 ? 271 : 330)
            let stacked = width <= 668
            let database = activePage == .database
            let canResizeRight = database || activePage == .terminal
            let rightPreference = (database ? databaseInspectorWidth : (canResizeRight ? shellInspectorWidth : nil)) ?? defaultRight
            let leftLimits = ShellInspectorGeometry(availableWidth: width, isSplit: layout.isSplit)
            let restingLeft = leftLimits.clampSidebar(sidebarWidth ?? defaultLeft, stacked: stacked)
            let left = leftLimits.clampSidebar(restingLeft + sidebarResizeDrag, stacked: stacked)
            let rightLimits = ShellInspectorGeometry(availableWidth: width - (sidebarOpen ? left : 0), isSplit: layout.isSplit)
            let restingRight = rightLimits.clamp(rightPreference)
            let drawerWidth = canResizeRight ? rightLimits.width(from: restingRight, draggingBy: inspectorDrag) : restingRight
            VStack(spacing: 0) {
                titlebar(left: left, compact: stacked, hostSize: geometry.size)
                rule
                HStack(spacing: 0) {
                    drawer(width: left, open: sidebarOpen, alignment: .trailing) {
                        sidebar.frame(width: left - (sidebarOpen ? ShellInspectorGeometry.divider : 1))
                        if sidebarOpen {
                            WorkbenchPaneDivider(label: "连接列表分隔线", width: left, growsRight: true, drag: $sidebarResizeDrag,
                                                 fill: surface, hair: hair, accent: accent, resize: { delta in
                                sidebarWidth = leftLimits.clampSidebar(restingLeft + delta, stacked: stacked)
                            }, reset: { sidebarWidth = nil })
                        } else { separator }
                    }
                    if stacked {
                        ScrollView {
                            VStack(spacing: 0) {
                                workArea.frame(height: max(380, geometry.size.height - 72))
                                VStack(spacing: 0) {
                                    rule
                                    workInspector.frame(height: 460)
                                }
                                .frame(height: showsInspector ? 461 : 0, alignment: .top)
                                .clipped().allowsHitTesting(showsInspector).accessibilityHidden(!showsInspector)
                            }
                        }
                    } else {
                        workArea.frame(maxWidth: .infinity, maxHeight: .infinity)
                        drawer(width: drawerWidth, open: showsInspector, alignment: .leading) {
                            if canResizeRight && showsInspector {
                                WorkbenchPaneDivider(label: "右栏分隔线", width: drawerWidth, growsRight: false, drag: $inspectorDrag,
                                                     fill: terminal, hair: hair, accent: accent, resize: { delta in
                                    let newWidth = rightLimits.clamp(restingRight + delta)
                                    if database { databaseInspectorWidth = newWidth } else { shellInspectorWidth = newWidth }
                                }, reset: {
                                    if database { databaseInspectorWidth = nil } else { shellInspectorWidth = nil }
                                }).id(activePage)
                            } else { separator }
                            workInspector.frame(width: drawerWidth - (canResizeRight && showsInspector ? ShellInspectorGeometry.divider : 1))
                        }
                    }
                }
                rule
                statusBar
            }
        }
        .overlay(alignment: .topLeading) {
            if let tabPointer, tabDestination(at: tabPointer.location, from: tabPointer.source) != nil {
                Label(tabPointer.title, systemImage: "rectangle.split.2x1")
                    .lineLimit(1).truncationMode(.middle).font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 9).frame(height: 25)
                    .background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 5))
                    .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(accent.opacity(0.65)) }
                    .offset(x: tabPointer.location.x + 10, y: tabPointer.location.y + 9)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .coordinateSpace(name: "workbench-tabs")
        .frame(minWidth: 560, minHeight: 460)
        .background(surface)
        .foregroundStyle(ink)
        .preferredColorScheme(.dark)
        .modifier(WorkbenchToastHost(center: toasts))
    }

    private var shellLifecycle: some View {
        shellLayout
        .task { await reload() }
        .task { await databases.load() }
        .task { await vectorDBs.load() }
        .onChange(of: model.catalogChange) { _, _ in Task { await reload(force: true) } }
        .onChange(of: tabs.filter { $0.profile != nil && $0.phase == .active }.map(\.id)) { _, ids in panels.retain(ids) }
        .onDisappear(perform: cleanupWindowSessions)
        .onChange(of: content.closeRequest) { _, request in
            if let request { closeContent(request.page) }
        }
        .onChange(of: databaseSession.operation) { _, operation in
            guard operation == nil, databaseSession.connected, let name = recentCatalogToOpen else { return }
            recentCatalogToOpen = nil
            if databaseSession.databases.contains(name) {
                databaseSession.chooseDatabase(name)
            } else if let profile = databaseSession.profile {
                model.rememberWorkspace(.database(profile.id))
            }
        }
    }

    private var shell: some View {
        shellLifecycle
        .onChange(of: databaseSession.activeDatabase) { _, name in
            guard let name, let profile = databaseSession.profile, profile.isServer else { return }
            model.rememberWorkspace(.database(profile.id, catalog: name))
        }
        .onChange(of: activePage) { _, page in
            if page == .terminal { refreshTerminalFocus() }
            else { focusedProfileID = nil }
            focusedRDPProfileID = nil
        }
        .onChange(of: rdp.profile?.id) { _, id in
            if id == nil { model.removeContent(.rdp, in: windowID) }
        }
        .onChange(of: layout.isSplit) { _, _ in splitFraction = 0.5 }
        .onChange(of: showingConnectedSSH) { _, connected in
            if connected { previewedProfileID = nil }
        }
        .onChange(of: selectedID) { _, id in
            if id == nil || inspectedHop?.session != id { showSessionDetails() }
            refreshTerminalFocus()
        }
    }

    private var windowSheets: some View {
        shell
        .sheet(isPresented: $paletteOpen, onDismiss: paletteDismissed) { palette }
        .sheet(isPresented: $transfersOpen, onDismiss: refreshTerminalFocus) {
            TransferCenter(queue: model.transfers, compact: transferSheetSize.width < 740) { transfersOpen = false }
                .frame(width: transferSheetSize.width, height: transferSheetSize.height)
        }
        .sheet(isPresented: $migrationOpen) {
            ConnectionMigrationPanel(store: store, groups: groups, didImport: model.catalogDidChange, didImportDatabases: revealGroup)
        }
        .sheet(isPresented: $workspacesOpen) {
            SavedWorkspacesPanel(store: store, capture: { model.workspaceSnapshot(first: windowID) }) { workspace in
                let ids = model.prepareWorkspace(workspace)
                for id in ids { openWindow(id: FastShellApp.workbenchScene, value: id) }
                return !ids.isEmpty
            }
        }
        .sheet(item: $previousOutput, onDismiss: { refreshTerminalFocus() }) { tab in
            if let snapshot = tab.previousTerminal {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("上次终端输出 · 只读").font(.headline)
                        Spacer()
                        WorkbenchAction("关闭", shortcut: .cancelAction) { previousOutput = nil }
                    }.padding(10)
                    rule
                    TerminalHost(terminal: snapshot.view, focused: false, onClipboard: historyToasts.show, onFocus: {})
                }.frame(width: 600, height: 370).background(surface)
                    .modifier(WorkbenchToastHost(center: historyToasts))
            }
        }
        .sheet(item: $draft, onDismiss: { refreshTerminalFocus() }) { initial in
            if initial.editing || !initial.name.isEmpty {
                ProfileEditor(draft: initial, profiles: profiles, groups: groups, save: save)
            } else {
                NewWorkbenchConnection(ssh: initial, profiles: profiles, groups: groups, save: save, saveRDP: saveRDP,
                                       store: store, saveService: saveService,
                                       didSaveDatabase: finishDatabaseEdit, didSaveVectorDB: finishVectorDBEdit)
            }
        }
        .sheet(item: $rdpEdit, onDismiss: refreshTerminalFocus) { profile in
            RDPProfileEditor(initial: profile, groups: groups, store: store,
                             passwordDidChange: { await rdp.refreshPasswordStatus() }, save: saveRDP)
        }
        .sheet(item: $serviceEdit, onDismiss: refreshTerminalFocus) { profile in
            ServiceProfileEditor(kind: profile.kind, initial: profile, groups: groups, store: store, save: saveService)
        }
        .sheet(item: $databaseEdit, onDismiss: refreshTerminalFocus) { profile in
            JDBCConnectionDialog(initial: profile, group: nil, groups: groups, didSave: finishDatabaseEdit)
        }
        .sheet(item: $vectorDBEdit, onDismiss: refreshTerminalFocus) { profile in
            VectorDBConnectionDialog(initial: profile, group: nil, groups: groups, didSave: finishVectorDBEdit)
        }
        .sheet(item: $groupEdit, onDismiss: refreshTerminalFocus) { action in
            ConnectionGroupEditor(edit: action, tree: groupTree) { name, parentID, icon in
                try await saveGroup(name, parentID: parentID, icon: icon, edit: action)
            }
        }
    }

    private var windowContent: some View {
        windowSheets
        .alert("删除分组？", isPresented: Binding(get: { groupDelete != nil }, set: { if !$0 { groupDelete = nil } }),
               presenting: groupDelete) { group in
            Button("删除分组", role: .destructive) { Task { await removeGroup(group) } }
            Button("取消", role: .cancel) {}
        } message: { group in
            Text("删除「\(group.name)」，其中的连接移到「未分组」。不会移除连接配置或断开会话。")
        }
        .alert("删除连接？", isPresented: Binding(get: { removeCandidate != nil }, set: { if !$0 { removeCandidate = nil } }),
               presenting: removeCandidate) { profile in
            Button("删除", role: .destructive) { Task { await remove(profile) } }
            Button("取消", role: .cancel) {}
        } message: { profile in
            Text("删除「\(profile.name)」的本地配置和加密凭据。不会断开已打开的会话、删除原始私钥文件或移除主机信任记录。")
        }
        .alert("移除已保存的密码？", isPresented: Binding(get: { forgetCandidate != nil }, set: { if !$0 { forgetCandidate = nil } }),
               presenting: forgetCandidate) { profile in
            Button("移除密码", role: .destructive) { Task { await forgetPassword(profile) } }
            Button("取消", role: .cancel) {}
        } message: { profile in
            Text("下次连接「\(profile.name)」时需要重新输入密码。")
        }
        .alert("密码操作失败", isPresented: Binding(get: { credentialFailure != nil }, set: { if !$0 { credentialFailure = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(credentialFailure ?? "") }
        .alert("重新连接？", isPresented: Binding(get: { reconnectCandidate != nil }, set: { if !$0 { reconnectCandidate = nil } }),
               presenting: reconnectCandidate) { id in
            Button("重新连接", role: .destructive) { model.reconnect(id) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("会结束当前 Shell、文件传输和端口转发。新连接会重新验钥，不会重放输入或恢复转发。")
        }
        .alert("关闭多个标签？", isPresented: Binding(get: { tabCloseRequest != nil }, set: { if !$0 { tabCloseRequest = nil } }),
               presenting: tabCloseRequest) { request in
            Button("关闭 \(request.ids.count) 个标签", role: .destructive) {
                model.closeTabs(request.ids, in: windowID)
                refreshTerminalFocus()
            }
            Button("取消", role: .cancel) {}
        } message: { request in
            Text("\(request.title)（\(request.ids.count) 个）。所选会话中的 Shell、文件传输和端口转发会结束；不会删除已保存的连接。")
        }
    }

    private var rule: some View { Rectangle().fill(hair).frame(height: 1).accessibilityHidden(true) }
    private var separator: some View { Rectangle().fill(hair).frame(width: 1).accessibilityHidden(true) }

    private func drawer<Content: View>(width: CGFloat, open: Bool, alignment: Alignment,
                                        @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 0, content: content).frame(width: width)
            .frame(width: open ? width : 0, alignment: alignment)
            .clipped().allowsHitTesting(open).accessibilityHidden(!open)
    }

    private func setInspector(_ open: Bool) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { inspectorOpen = open }
    }

    private func setTerminalInspector(tools: Bool? = nil, sftp: Bool? = nil) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            if let tools { terminalToolsEnabled = tools }
            if let sftp { terminalSFTPEnabled = sftp }
            if tools == true || sftp == true { inspectorOpen = true }
        }
    }

    private var terminalInspectorMenu: some View {
        WorkbenchMenuButton(label: "右栏布局", items: {
            [WorkbenchPopupItem("连接工具", icon: "info.circle", checked: terminalToolsEnabled) {
                setTerminalInspector(tools: !terminalToolsEnabled)
            }, WorkbenchPopupItem("SFTP 文件区", icon: "folder", checked: terminalSFTPEnabled) {
                setTerminalInspector(sftp: !terminalSFTPEnabled)
            }, WorkbenchPopupItem("恢复默认布局", icon: "arrow.counterclockwise", separator: true) {
                setTerminalInspector(tools: true, sftp: true)
            }]
        }) {
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                .frame(width: 19, height: 27)
        }
        .buttonStyle(WorkbenchButton(ink: muted))
    }

    private func toggleSidebar() {
        if sidebarOpen { focusedProfileID = nil }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { sidebarOpen.toggle() }
    }

    private func titlebar(left: CGFloat, compact: Bool, hostSize: CGSize) -> some View {
        HStack(spacing: 0) {
            workbenchBrand
                .padding(.leading, 9)
                .frame(width: left - 1, alignment: .leading)
            separator
            if layout.isSplit {
                Label("左右分屏", systemImage: "rectangle.split.2x1")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(muted).lineLimit(1)
                    .padding(.horizontal, 10).frame(maxWidth: .infinity, alignment: .leading)
            } else { tabStrip(.left) }
            separator
            HStack(spacing: 4) {
                iconButton("sidebar.left", "显示或隐藏连接列表", active: sidebarOpen, action: toggleSidebar)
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
                iconButton("arrow.up.arrow.down", "传输中心", active: model.transfers.pendingCount > 0) {
                    transferSheetSize = workbenchSheetSize(for: hostSize, minimum: CGSize(width: 524, height: 396),
                                                          maximum: CGSize(width: 930, height: 610))
                    transfersOpen = true
                }
                iconButton("square.stack.3d.up", "保存或打开工作区") { workspacesOpen = true }.disabled(!profileReady || busy)
                iconButton("rectangle.split.2x1", layout.isSplit ? "合并左右窗格 (⌘\\)" : "左右分屏 (⌘\\)", active: layout.isSplit) {
                    model.toggleSplit(in: windowID)
                    refreshTerminalFocus()
                }.disabled(!model.controlsEnabled)
                HStack(spacing: 1) {
                    iconButton("sidebar.right", "显示或隐藏右栏", active: showsInspector) { setInspector(!inspectorOpen) }
                        .disabled(!canToggleInspector)
                    if activePage == .terminal { terminalInspectorMenu }
                }
            }
            .padding(.horizontal, 8)
        }
        .frame(height: 42)
        .background(Color(rgb: 0x2b2b2e))
    }

    @ViewBuilder private func auxiliaryTabs(in pane: SessionPane) -> some View {
        ForEach(layout.auxiliaryTabs(in: pane), id: \.self) { page in
            switch page {
            case .database:
                if let profile = databaseSession.profile {
                    let icon = databases.profiles.first { $0.id == profile.id }?.icon ?? profile.icon
                    contentTab(page, pane: pane, title: profile.name, icon: icon).id(page)
                }
            case .vectorDB:
                if let profile = vectorDBSession.profile {
                    let icon = vectorDBs.profiles.first { $0.id == profile.id }?.icon ?? profile.icon
                    contentTab(page, pane: pane, title: profile.name, icon: icon).id(page)
                }
            case .rdp:
                if let profile = rdp.profile {
                    let icon = rdpProfiles.first { $0.id == profile.id }?.icon ?? profile.icon
                    contentTab(page, pane: pane, title: profile.name, icon: icon).id(page)
                }
            case let .service(id):
                if let tab = serviceTabs[id] {
                    let current = serviceProfiles.first { $0.id == id } ?? tab.profile
                    contentTab(page, pane: pane, title: current.name, icon: current.icon).id(page)
                }
            case let .api(id):
                if let tab = content.apiTabs.tabs[id] { contentTab(page, pane: pane, title: tab.request.name, symbol: "bolt.horizontal.circle").id(page) }
            case .drivers:
                contentTab(page, pane: pane, title: "驱动管理", symbol: "shippingbox").id(page)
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
            iconButton("xmark", "关闭 \(title)", size: 20) { closeContent(page) }
        }
        .font(.system(size: 12))
        .background(visible ? terminal : .clear, in: RoundedRectangle(cornerRadius: 5))
        .overlay(alignment: .top) {
            if visible { Capsule().fill(active ? copper : hair).frame(height: 2).padding(.horizontal, 5).allowsHitTesting(false) }
        }
        .workbenchContextMenu(title) {
            moveActions(from: pane) { moveContent(page, to: $0) } +
                [WorkbenchPopupItem("关闭此标签", icon: "xmark", separator: true) { closeContent(page) }]
        }
    }

    private var canToggleInspector: Bool {
        activePage == .database || activePage == .vectorDB ||
            (activePage == .terminal && (terminalToolsEnabled || terminalSFTPEnabled))
    }

    private var showsInspector: Bool { inspectorOpen && canToggleInspector }
    private var showsTerminalTools: Bool { activePage == .terminal && inspectorOpen && terminalToolsEnabled }
    private var showsTerminalSFTP: Bool { activePage == .terminal && inspectorOpen && terminalSFTPEnabled }

    @ViewBuilder private var workInspector: some View {
        if activePage == .database {
            JDBCObjectInspector(session: databaseSession)
        } else if activePage == .vectorDB {
            VectorDBInspector(session: vectorDBSession)
        } else if activePage == .terminal { inspector }
    }

    private func showContent(_ page: WorkbenchContent) {
        let previousPane = layout.focused
        let previousPage = activePage
        model.showContent(page, in: windowID)
        if previousPane != layout.focused || previousPage != activePage {
            model.focusWorkbenchPane(in: windowID)
        }
    }

    private func showRDP() { showContent(.rdp) }

    private func selectRDP(_ profile: RDPProfile) {
        guard model.controlsEnabled else { return }
        if let current = rdp.profile {
            if current.id == profile.id { showRDP() }
            else { rdpReplacement = RDPReplacement(current: current, target: profile) }
        } else {
            rdp.open(profile)
            showRDP()
        }
    }

    private func replaceRDP(_ request: RDPReplacement) {
        guard model.controlsEnabled, let target = rdpProfiles.first(where: { $0.id == request.target.id }) else { return }
        let currentID = rdp.profile?.id
        if currentID == target.id { showRDP() }
        else if currentID == nil || currentID == request.current.id {
            rdp.open(target)
            showRDP()
        }
    }

    private func selectDatabase(_ profile: JDBCProfile, reopening catalog: String? = nil) {
        let current = databaseSession.profile?.id == profile.id
        guard current || (databaseSession.operation == nil && !databaseSession.hasWriteDraft) else { return }
        if !current { recentCatalogToOpen = profile.isServer ? catalog : nil }
        databaseTreeCollapsed = false
        showContent(.database)
        let activeCatalog = current ? databaseSession.activeDatabase ?? recentCatalogToOpen : recentCatalogToOpen
        model.rememberWorkspace(.database(profile.id, catalog: profile.isServer ? activeCatalog : nil))
        // Selecting a live connection shows it. Only an explicit reconnect applies edited settings.
        guard !current || (!databaseSession.connected && databaseSession.operation == nil && !databaseSession.hasWriteDraft) else { return }
        databaseSession.select(profile, catalog: databases)
    }

    private func finishDatabaseEdit(_ profile: JDBCProfile) {
        revealGroup(profile.groupID)
    }

    private func selectVectorDB(_ profile: VectorDBProfile) {
        let current = vectorDBSession.profile?.id == profile.id
        guard current || vectorDBSession.operation == nil else { return }
        vectorDBTreeCollapsed = false
        showContent(.vectorDB)
        model.rememberWorkspace(.vectorDB(profile.id))
        guard !current || (!vectorDBSession.connected && vectorDBSession.operation == nil) else { return }
        vectorDBSession.select(profile, catalog: vectorDBs)
    }

    private func finishVectorDBEdit(_ profile: VectorDBProfile) {
        revealGroup(profile.groupID)
    }

    private func cleanupWindowSessions() {
        panels.retain([])
        databaseSession.close()
        vectorDBSession.close()
        content.services.closeAll()
    }

    private func requestDatabaseReset(_ profile: JDBCProfile, reconnect: Bool) {
        let request = DatabaseResetRequest(profile: profile, reconnect: reconnect)
        if databaseSession.documents.isEmpty { resetDatabase(request) }
        else { databaseReset = request }
    }

    private func resetDatabase(_ request: DatabaseResetRequest) {
        guard databaseSession.profile?.id == request.profile.id, databaseSession.connected,
              databaseSession.operation == nil, !databaseSession.hasWriteDraft else { return }
        recentCatalogToOpen = request.reconnect && request.profile.isServer ? databaseSession.activeDatabase : nil
        databaseSession.disconnect()
        if request.reconnect {
            databaseTreeCollapsed = false
            databaseSession.select(request.profile, catalog: databases)
        }
    }

    private func showDrivers() { showContent(.drivers) }

    private func showDrivers(_ category: DriverCategory) {
        driverCategory = category
        showDrivers()
    }

    private func selectService(_ profile: ServiceProfile) {
        guard model.controlsEnabled, let current = serviceProfiles.first(where: { $0.id == profile.id }) else { return }
        guard content.services.open(current, using: store) else {
            toasts.show(.init(text: "此窗口最多可打开 12 个 Redis、MQTT 或 Kafka 标签，请先关闭一个。", icon: "exclamationmark.circle"))
            return
        }
        showContent(.service(current.id))
    }

    private func openAPI(_ request: APIRequest = APIRequest()) {
        if content.apiTabs.open(request) { showContent(.api(request.id)) }
        else { toasts.show(.init(text: "每个窗口最多打开 8 个 API 标签，请先关闭一个。", icon: "exclamationmark.circle")) }
    }

    private func closeContent(_ page: WorkbenchContent) {
        switch page {
        case .terminal: return
        case .database:
            recentCatalogToOpen = nil
            databaseSession.close()
        case .vectorDB:
            vectorDBSession.close()
        case .rdp: rdp.close()
        case let .service(id): content.services.close(id)
        case let .api(id): content.apiTabs.close(id)
        case .drivers: break
        }
        model.removeContent(page, in: windowID)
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

    private func tabStrip(_ pane: SessionPane) -> some View {
        let displayed = model.tabs(in: windowID, pane: pane)
        let split = layout.isSplit
        let selectedTab = layout[pane]
        return HStack(spacing: 0) {
            if split {
                Button {
                    focusPane(pane)
                    refreshTerminalFocus()
                } label: {
                    Text(pane.columnTitle).font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6).frame(height: 22)
                }
                .buttonStyle(WorkbenchButton(ink: layout.focused == pane ? copper : muted,
                                             fill: layout.focused == pane ? Color(rgb: 0x3d322e) : .clear))
                .padding(.horizontal, 6)
                .accessibilityLabel("聚焦\(pane.columnTitle)")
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
        .background(Color(rgb: 0x2b2b2e))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(split ? "\(pane.columnTitle)标签栏" : "工作台标签")
    }

    private func scrollToSelection(of pane: SessionPane, shell: UInt64?, using proxy: ScrollViewProxy) {
        let page = layout.content(in: pane)
        if page != .terminal { proxy.scrollTo(page) }
        else if let shell { proxy.scrollTo(shell) }
    }

    private func newLocalTab(in pane: SessionPane) -> some View {
        iconButton("plus", layout.isSplit ? "在\(pane.columnTitle)新建本地终端" : "新建本地终端 (⌘T)", size: 24) {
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
                    ServerIconBadge(preset: tab.profile?.icon)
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
            .accessibilityValue(layout.isSplit ? "\(pane.columnTitle) · \(tab.phase.caption)" : tab.phase.caption)
            iconButton("xmark", "关闭 \(tab.title)", size: 22) { model.close(tab.id) }
                .padding(.trailing, 3).disabled(!model.controlsEnabled)
        }
        .font(.system(size: layout.isSplit ? 12 : 13))
        .background(visible ? terminal : .clear, in: RoundedRectangle(cornerRadius: 5))
        .overlay(alignment: .top) {
            if visible {
                Capsule().fill(active ? copper : hair).frame(height: 2).padding(.horizontal, 5).allowsHitTesting(false)
            }
        }
        .workbenchContextMenu(tab.title) { tabActions(tab, pane: pane) }
    }

    private func moveActions(from pane: SessionPane, move: @escaping (SessionPane) -> Void) -> [WorkbenchPopupItem] {
        [SessionPane.left, .right].map { destination in
            WorkbenchPopupItem(layout.isSplit ? "移到\(destination.columnTitle)" : "拆分到\(destination.columnTitle)",
                               icon: destination == .left ? "rectangle.lefthalf.inset.filled" : "rectangle.righthalf.inset.filled",
                               enabled: model.controlsEnabled && (!layout.isSplit || pane != destination)) { move(destination) }
        }
    }

    private func tabActions(_ tab: SessionTab, pane: SessionPane) -> [WorkbenchPopupItem] {
        let enabled = model.controlsEnabled
        var actions = moveActions(from: pane) { moveTab(tab.id, to: $0) }
        actions.append(WorkbenchPopupItem("关闭此标签", icon: "xmark", enabled: enabled, separator: true) { model.close(tab.id) })
        for scope in [SessionTabCloseScope.left, .right, .others, .all] {
            let title = layout.hasAuxiliaryTabs ? scope.menuTitle.replacingOccurrences(of: "标签", with: "Shell 标签") : scope.menuTitle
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
                if let target = tabDestination(at: value.location, from: pane) { move(target) }
            }
    }

    private func tabDestination(at point: CGPoint, from pane: SessionPane) -> SessionPane? {
        guard consoleBounds.contains(point) else { return nil }
        let x = point.x - consoleBounds.minX
        if !layout.isSplit { return x < consoleBounds.width / 2 ? .left : .right }
        let geometry = TerminalSplitGeometry(width: consoleBounds.width, fraction: splitFraction)
        if x < geometry.left { return pane == .left ? nil : .left }
        if x >= geometry.left + geometry.divider { return pane == .right ? nil : .right }
        return nil
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 3) {
                Text("连接").font(.system(size: 12, weight: .semibold))
                Spacer()
                WorkbenchMenuButton(label: "新建", items: {
                    [WorkbenchPopupItem("新建连接", icon: "server.rack", enabled: profileReady && !busy) { draft = ProfileDraft() },
                     WorkbenchPopupItem("新建 API 请求", icon: "bolt.horizontal.circle") { openAPI() }]
                }) {
                    Image(systemName: "plus").font(.system(size: 13)).frame(width: 24, height: 24)
                }.buttonStyle(WorkbenchButton(ink: accent))
                iconButton("folder.badge.plus", "新建分组", size: 24) { groupEdit = .create(parent: nil) }.disabled(!profileReady || busy)
                iconButton("square.and.arrow.down", "配置导入与导出", size: 24) { migrationOpen = true }.disabled(!profileReady || busy)
                connectionFilterButton
            }.padding(.horizontal, 9).frame(height: 35)
            rule
            ScrollView {
                VStack(spacing: 4) {
                    let localTabs = tabs.filter { $0.profile == nil && $0.restoredEntry?.profileID == nil }
                    groupHeader("此 Mac", count: localTabs.count, open: localGroupOpen) { localGroupOpen.toggle() }
                    if localGroupOpen {
                        ForEach(localTabs) { tab in
                            localRow(tab.title, selected: activePage == .terminal && previewedProfileID == nil && tab.id == selectedID,
                                     phase: tab.phase) { activate(tab.id) }
                                .accessibilityValue(tab.phase.caption)
                        }
                    }
                    let itemsByGroup = Dictionary(grouping: savedConnections.filter(matchesFilter), by: resolvedGroupID)
                    let tree = groupTree
                    ForEach(tree.depthFirst(expanded: { model.expandedConnectionGroups.contains($0) }), id: \.group.id) { entry in
                        profileGroup(entry.group.name, id: entry.group.id, items: itemsByGroup[entry.group.id] ?? [],
                                     editable: entry.group, depth: entry.depth, hasChildren: tree.children[entry.group.id] != nil)
                    }
                    if let ungrouped = itemsByGroup[nil] {
                        profileGroup(ConnectionGroup.ungroupedTitle, id: nil, items: ungrouped)
                    }
                    if let storageFailure {
                        Text(storageFailure).foregroundStyle(muted).frame(maxWidth: .infinity, alignment: .leading)
                    } else if profiles.isEmpty && !profileReady {
                        Text("正在读取连接…").foregroundStyle(dim).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 6)
                    }
                    if let failure = databases.loadingFailure {
                        Text(failure).foregroundStyle(dim).padding(.horizontal, 5)
                    } else if let failure = vectorDBs.loadingFailure {
                        Text(failure).foregroundStyle(dim).padding(.horizontal, 5)
                    } else if !connectionFilter.isEmpty && itemsByGroup.isEmpty {
                        Text("没有符合筛选条件的连接").foregroundStyle(dim).padding(.horizontal, 5)
                    }
                    if let rdpCatalogFailure {
                        Text(rdpCatalogFailure).foregroundStyle(muted).padding(.horizontal, 5)
                    }
                    if let serviceCatalogFailure {
                        Text(serviceCatalogFailure).foregroundStyle(muted).padding(.horizontal, 5)
                    }
                }.font(.system(size: 11)).padding(6)
            }
            .overlayPreferenceValue(DatabaseSidebarSections.self) { sections in
                if activePage == .database { stickyDatabasePath(sections) }
            }
            rule
            HStack(spacing: 6) {
                Text("\(savedConnectionCount) 个已保存连接").lineLimit(1)
                Spacer(minLength: 4)
                Label("顶层", systemImage: "arrow.up.to.line").foregroundStyle(accent).fixedSize()
            }
            .font(.system(size: 11)).foregroundStyle(muted).padding(.horizontal, 9).frame(height: 30)
            .modifier(sidebarDropTarget(nil))
            .help("拖到这里：分组移到顶层，连接移到未分组")
            .accessibilityHint("可将分组移到顶层，或将连接移到未分组")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("已保存的连接")
    }

    private func stickyDatabasePath(_ sections: [DatabaseSidebarSections.Section]) -> some View {
        GeometryReader { proxy in
            let paths = sections.map { ($0, proxy[$0.bounds]) }
            if let (section, frame) = paths.last(where: { $0.1.minY < 0 && $0.1.maxY > 0 }) {
                let height: CGFloat = 27
                Button {
                    guard databaseSession.operation == nil, !databaseSession.hasWriteDraft else { return }
                    databaseSession.chooseDatabase(section.database)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "cylinder").foregroundStyle(good)
                        Text(verbatim: section.connection).foregroundStyle(muted)
                        Text("/").foregroundStyle(dim)
                        Text(verbatim: section.title).fontWeight(.semibold).layoutPriority(1)
                        Spacer(minLength: 0)
                    }
                    .lineLimit(1).truncationMode(.middle).font(.system(size: 11))
                    .padding(.horizontal, 9).frame(height: height - 1).contentShape(Rectangle())
                }
                .buttonStyle(WorkbenchButton(ink: ink, fill: surface))
                .padding(.bottom, 1).background(hair, alignment: .bottom)
                .offset(y: min(0, frame.maxY - height))
                .help("\(section.connection) / \(section.title)")
                .accessibilityLabel("\(section.connection) / \(section.title)")
            }
        }.clipped()
    }

    private var connectionFilterButton: some View {
        WorkbenchMenuButton(label: "筛选连接", items: connectionFilterItems) {
            Image(systemName: connectionFilter.isEmpty ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                .font(.system(size: 11)).frame(width: 24, height: 24)
        }
        .buttonStyle(WorkbenchButton(ink: connectionFilter.isEmpty ? muted : accent,
                                    fill: connectionFilter.isEmpty ? .clear : PanelPalette.selected))
        .accessibilityValue(connectionFilter.isEmpty ? "全部类型" : "已筛选 \(connectionFilter.count) 种类型")
    }

    private func connectionFilterItems() -> [WorkbenchPopupItem] {
        let types: [ConnectionFilter] = [.ssh, .rdp]
            + JDBCEngine.allCases.map(ConnectionFilter.database)
            + VectorDBEngine.allCases.map(ConnectionFilter.vectorDB)
            + ServiceKind.allCases.map(ConnectionFilter.service)
        return [WorkbenchPopupItem("全部连接", icon: "line.3.horizontal.decrease", checked: connectionFilter.isEmpty) {
            connectionFilter = []
        }] + types.map { type in
            WorkbenchPopupItem(type.title, icon: type.symbol, checked: connectionFilter.contains(type), separator: type == .ssh) {
                if connectionFilter.remove(type) == nil { connectionFilter.insert(type) }
            }
        } + [WorkbenchPopupItem("驱动管理", icon: "shippingbox", separator: true, action: showDrivers)]
    }

    private func matchesFilter(_ item: SavedConnection) -> Bool {
        connectionFilter.isEmpty || connectionFilter.contains(item.filter)
    }

    private func resolvedGroupID(_ item: SavedConnection) -> UUID? {
        guard let id = item.groupID, groups.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    private var savedConnectionCount: Int {
        profiles.count + databases.profiles.count + vectorDBs.profiles.count + rdpProfiles.count + serviceProfiles.count
    }

    private var savedConnections: [SavedConnection] {
        let items = profiles.map(SavedConnection.ssh)
            + databases.profiles.map(SavedConnection.database)
            + vectorDBs.profiles.map(SavedConnection.vectorDB)
            + rdpProfiles.map(SavedConnection.rdp)
            + serviceProfiles.map(SavedConnection.service)
        return items.sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
    }

    private func databaseRow(_ profile: JDBCProfile) -> some View {
        let live = databaseSession.profile.flatMap { $0.id == profile.id ? $0 : nil }
        let active = live != nil && activePage == .database
        let opened = live != nil && databaseSession.connected
        return HStack(spacing: 0) {
            if opened {
                DatabaseIconButton(databaseTreeCollapsed ? "chevron.right" : "chevron.down", databaseTreeCollapsed ? "展开连接" : "收起连接") {
                    databaseTreeCollapsed.toggle()
                }
            }
            Button { selectDatabase(profile) } label: {
                HStack(spacing: 7) {
                    ServerIconBadge(preset: profile.icon)
                    Text(verbatim: profile.name).lineLimit(1)
                    Spacer(minLength: 1)
                    if opened { Circle().fill(good).frame(width: 6, height: 6).accessibilityHidden(true) }
                }.padding(.leading, opened ? 0 : 19).padding(.trailing, 6).frame(height: 28).contentShape(Rectangle())
            }.buttonStyle(WorkbenchButton(ink: ink))
        }
        .background(active ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 4))
        .overlay(alignment: .leading) {
            if active { Capsule().fill(accent).frame(width: 2).padding(.vertical, 3).allowsHitTesting(false) }
        }
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityValue(profile.isServer ? "\(profile.engine.title) 服务器" : profile.engine.title)
        .workbenchContextMenu(profile.name) {
            var items = [WorkbenchPopupItem(opened ? "查看连接" : "打开连接", icon: "bolt.horizontal") { selectDatabase(profile) }]
            if opened, let live {
                let idle = databaseSession.operation == nil && !databaseSession.hasWriteDraft
                items.append(WorkbenchPopupItem(live.isServer ? "刷新数据库" : "刷新对象", icon: "arrow.clockwise", enabled: idle) {
                    guard databaseSession.profile?.id == profile.id, databaseSession.connected,
                          databaseSession.operation == nil, !databaseSession.hasWriteDraft else { return }
                    if live.isServer { databaseSession.reloadDatabases() }
                    else if let name = databaseSession.activeDatabase { databaseSession.reloadObjects(in: name) }
                })
                items.append(WorkbenchPopupItem("重新连接", icon: "arrow.triangle.2.circlepath", enabled: idle) {
                    requestDatabaseReset(profile, reconnect: true)
                })
                items.append(WorkbenchPopupItem("断开连接", icon: "stop.circle", enabled: idle) {
                    requestDatabaseReset(profile, reconnect: false)
                })
            }
            items.append(WorkbenchPopupItem("编辑", icon: "pencil") { databaseEdit = profile })
            if profile.engine != .sqlite {
                items.append(WorkbenchPopupItem("复制已保存密码", icon: "doc.on.doc") {
                    Task { await copyStoredPassword { try await databases.savedPassword(for: profile) } }
                })
            }
            items.append(WorkbenchPopupItem("删除…", icon: "trash", destructive: true, separator: true) { databaseRemoval = profile })
            return items
        }
        .help(profile.engine == .sqlite ? "数据库文件：\(profile.database)" : connectionEndpointHelp(host: profile.host, port: profile.port))
    }

    private func vectorDBRow(_ profile: VectorDBProfile) -> some View {
        let live = vectorDBSession.profile.flatMap { $0.id == profile.id ? $0 : nil }
        let active = live != nil && activePage == .vectorDB
        let opened = live != nil && vectorDBSession.connected
        return HStack(spacing: 0) {
            if opened {
                DatabaseIconButton(vectorDBTreeCollapsed ? "chevron.right" : "chevron.down",
                                   vectorDBTreeCollapsed ? "展开连接" : "收起连接") {
                    vectorDBTreeCollapsed.toggle()
                }
            }
            Button { selectVectorDB(profile) } label: {
                HStack(spacing: 7) {
                    ServerIconBadge(preset: profile.icon)
                    Text(verbatim: profile.name).lineLimit(1)
                    Spacer(minLength: 1)
                    if opened { Circle().fill(good).frame(width: 6, height: 6).accessibilityHidden(true) }
                }.padding(.leading, opened ? 0 : 19).padding(.trailing, 6).frame(height: 28).contentShape(Rectangle())
            }.buttonStyle(WorkbenchButton(ink: ink))
        }
        .background(active ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 4))
        .overlay(alignment: .leading) {
            if active { Capsule().fill(accent).frame(width: 2).padding(.vertical, 3).allowsHitTesting(false) }
        }
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityValue("\(profile.engine.title) 向量数据库")
        .workbenchContextMenu(profile.name) {
            var items = [WorkbenchPopupItem(opened ? "查看连接" : "打开连接", icon: "bolt.horizontal") { selectVectorDB(profile) }]
            if opened {
                let idle = vectorDBSession.operation == nil
                items.append(WorkbenchPopupItem("刷新列表", icon: "arrow.clockwise", enabled: idle) {
                    vectorDBSession.reloadDatabases()
                })
                items.append(WorkbenchPopupItem("重新连接", icon: "arrow.triangle.2.circlepath", enabled: idle) {
                    vectorDBSession.disconnect()
                    vectorDBSession.select(profile, catalog: vectorDBs)
                    vectorDBSession.open()
                })
                items.append(WorkbenchPopupItem("断开连接", icon: "stop.circle", enabled: idle) {
                    vectorDBSession.disconnect()
                })
            }
            items.append(WorkbenchPopupItem("编辑", icon: "pencil") { vectorDBEdit = profile })
            items.append(WorkbenchPopupItem("复制已保存凭据", icon: "doc.on.doc") {
                Task { await copyStoredPassword { try await vectorDBs.savedSecret(for: profile) } }
            })
            items.append(WorkbenchPopupItem("删除…", icon: "trash", destructive: true, separator: true) { vectorDBRemoval = profile })
            return items
        }
        .help(profile.address)
    }

    private func rdpRow(_ profile: RDPProfile) -> some View {
        let current = rdp.profile?.id == profile.id
        let active = current && activePage == .rdp
        return HStack(spacing: 7) {
            ServerIconBadge(preset: profile.icon)
            Text(verbatim: profile.name).lineLimit(1)
            Spacer(minLength: 1)
            if current { Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(accent).accessibilityHidden(true) }
        }
        .padding(.leading, 19).padding(.trailing, 6).frame(height: 28)
        .background(active ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 4))
        .overlay {
            if focusedRDPProfileID == profile.id {
                RoundedRectangle(cornerRadius: 4).strokeBorder(accent.opacity(0.72))
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .overlay(alignment: .leading) {
            if active { Capsule().fill(accent).frame(width: 2).padding(.vertical, 3).allowsHitTesting(false) }
        }
        .contentShape(Rectangle())
        .gesture(TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { click in
            focusedRDPProfileID = profile.id
            if case .first = click { selectRDP(profile) }
        })
        .focusable()
        .focused($focusedRDPProfileID, equals: profile.id)
        .focusEffectDisabled()
        .onKeyPress(.return) { selectRDP(profile); return .handled }
        .onKeyPress(.space) { selectRDP(profile); return .handled }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(profile.name)
        .accessibilityValue(current ? "\(profile.address) · \(rdp.phase.caption)" : profile.address)
        .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { selectRDP(profile) }
        .workbenchContextMenu(profile.name) {
            [WorkbenchPopupItem("打开远程桌面", icon: ConnectionFilter.rdp.symbol, enabled: model.controlsEnabled) { selectRDP(profile) },
             WorkbenchPopupItem("编辑", icon: "pencil") { rdpEdit = profile },
             WorkbenchPopupItem("复制已保存密码", icon: "doc.on.doc") {
                 Task { await copyStoredPassword { try await store.readRDPPassword(for: profile) } }
             },
             WorkbenchPopupItem("删除…", icon: "trash", destructive: true, separator: true) { rdpRemoval = profile }]
        }
        .help(connectionEndpointHelp(host: profile.host, port: profile.port))
        .disabled(busy)
    }

    private func serviceRow(_ profile: ServiceProfile) -> some View {
        let page = WorkbenchContent.service(profile.id)
        let opened = serviceTabs[profile.id] != nil
        let active = activePage == page
        return Button { selectService(profile) } label: {
            HStack(spacing: 7) {
                ServerIconBadge(preset: profile.icon)
                Text(verbatim: profile.name).lineLimit(1)
                Spacer(minLength: 1)
                if opened { Circle().fill(accent).frame(width: 6, height: 6).accessibilityHidden(true) }
            }.padding(.leading, 19).padding(.trailing, 6).frame(height: 28).contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchButton(ink: ink, fill: active ? PanelPalette.selected : .clear))
        .overlay(alignment: .leading) {
            if active { Capsule().fill(accent).frame(width: 2).padding(.vertical, 3).allowsHitTesting(false) }
        }
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityValue("\(profile.kind.title) · \(profile.address)")
        .workbenchContextMenu(profile.name) {
            var items = [WorkbenchPopupItem(opened ? "查看标签" : "打开标签", icon: profile.kind.symbol, enabled: model.controlsEnabled) {
                selectService(profile)
            }]
            if opened {
                items.append(WorkbenchPopupItem("关闭标签", icon: "xmark") { closeContent(page) })
            }
            items.append(WorkbenchPopupItem("编辑", icon: "pencil") { serviceEdit = profile })
            items.append(WorkbenchPopupItem("复制已保存密码", icon: "doc.on.doc") {
                Task { await copyStoredPassword { try await store.readServicePassword(for: profile) } }
            })
            items.append(WorkbenchPopupItem("删除…", icon: "trash", destructive: true, separator: true) { serviceRemoval = profile })
            return items
        }
        .help(connectionEndpointHelp(host: profile.host, port: profile.port))
        .disabled(busy)
    }

    private func connectionEndpointHelp(host: String, port: UInt16) -> String {
        "主机：\(host)\n端口：\(port)"
    }

    private var groupTree: ConnectionGroupTree { ConnectionGroupTree(groups) }

    private func groupName(for item: SavedConnection) -> String {
        item.groupID.flatMap { groupTree.path($0) } ?? ConnectionGroup.ungroupedTitle
    }

    private func revealGroup(_ id: UUID?) {
        if let id, let line = groupTree.lineage(id) {
            for group in line { model.setConnectionGroup(group.id, expanded: true) }
        } else { model.setConnectionGroup(nil, expanded: true) }
    }

    @ViewBuilder private func profileGroup(_ title: String, id: UUID?, items: [SavedConnection],
                                           editable: ConnectionGroup? = nil, depth: Int = 0, hasChildren: Bool = false) -> some View {
        let open = model.expandedConnectionGroups.contains(id)
        let leading = CGFloat(depth) * 10
        let header = groupHeader(title, count: items.count, open: open, icon: editable?.icon ?? .folder) {
            model.setConnectionGroup(id, expanded: !open)
        }
        if let editable {
            header.workbenchContextMenu(title) {
                [
                    WorkbenchPopupItem("在此组新建连接", icon: "plus", enabled: !busy) {
                        var connection = ProfileDraft()
                        connection.groupID = editable.id
                        draft = connection
                    },
                    WorkbenchPopupItem("新建子分组", icon: "folder.badge.plus", enabled: !busy && depth + 1 < ConnectionGroup.maxDepth) {
                        groupEdit = .create(parent: editable.id)
                    },
                    WorkbenchPopupItem("编辑分组", icon: "pencil", enabled: !busy) { groupEdit = .edit(editable) },
                    WorkbenchPopupItem("删除分组…", icon: "trash", enabled: !busy && !hasChildren, destructive: true, separator: true) {
                        groupDelete = editable
                    },
                ]
            }
            .modifier(SidebarMoveSource(enabled: profileReady && !busy) { sidebarDragProvider(.group(editable.id)) })
            .modifier(sidebarDropTarget(editable.id))
            .padding(.leading, leading)
        } else { header.modifier(sidebarDropTarget(nil)) }
        if open {
            ForEach(items) { item in
                VStack(spacing: 3) {
                    switch item {
                    case let .ssh(profile):
                        let active = selected?.profile?.id == profile.id
                        let selected = activePage == .terminal && (previewedProfileID.map { $0 == profile.id } ?? active)
                        profileRow(profile, selected: selected, phase: active ? self.selected?.phase : nil)
                            .workbenchContextMenu(profile.name) { profileActions(profile) }
                            .help(connectionEndpointHelp(host: profile.host, port: profile.port)).disabled(busy)
                            .modifier(sidebarConnectionSource(item))
                    case let .database(profile):
                        databaseRow(profile).modifier(sidebarConnectionSource(item))
                        if databaseSession.connected, databaseSession.profile?.id == profile.id, !databaseTreeCollapsed {
                            DatabaseConnectionBranches(session: databaseSession, showWorkspace: { showContent(.database) },
                                                       showInspector: { setInspector(true) }).id(profile.id)
                        }
                    case let .vectorDB(profile):
                        vectorDBRow(profile).modifier(sidebarConnectionSource(item))
                        if vectorDBSession.connected, vectorDBSession.profile?.id == profile.id, !vectorDBTreeCollapsed {
                            VectorDBConnectionBranches(session: vectorDBSession, showWorkspace: { showContent(.vectorDB) },
                                                       showInspector: { setInspector(true) }).id(profile.id)
                        }
                    case let .rdp(profile):
                        rdpRow(profile).modifier(sidebarConnectionSource(item))
                    case let .service(profile):
                        serviceRow(profile).modifier(sidebarConnectionSource(item))
                    }
                }
                .padding(.leading, leading)
            }
        }
    }

    private func sidebarConnectionSource(_ item: SavedConnection) -> SidebarMoveSource {
        SidebarMoveSource(enabled: profileReady && !busy) { sidebarDragProvider(.connection(item.id)) }
    }

    private func sidebarDragProvider(_ item: SidebarMoveDrag.Item) -> NSItemProvider {
        let drag = SidebarMoveDrag(item: item)
        sidebarDrag = drag
        return drag.provider()
    }

    private func sidebarDropTarget(_ groupID: UUID?) -> SidebarMoveTarget {
        SidebarMoveTarget(tint: accent, eligibleDrag: {
            guard let drag = sidebarDrag, canMoveSidebarItem(drag.item, to: groupID) else { return nil }
            return drag
        }) { drag in
            guard sidebarDrag == drag else { return }
            sidebarDrag = nil
            Task { await moveSidebarItem(drag.item, to: groupID) }
        }
    }

    private func canMoveSidebarItem(_ item: SidebarMoveDrag.Item, to groupID: UUID?) -> Bool {
        guard profileReady, !busy, groupID == nil || groups.contains(where: { $0.id == groupID }) else { return false }
        switch item {
        case let .group(id):
            let tree = groupTree
            guard let group = tree.byID[id], group.parentID != groupID else { return false }
            return (try? tree.validateMove(id, to: groupID)) != nil
        case let .connection(id):
            return savedConnections.first(where: { $0.id == id }).map { resolvedGroupID($0) != groupID } ?? false
        }
    }

    private func moveSidebarItem(_ item: SidebarMoveDrag.Item, to groupID: UUID?) async {
        guard canMoveSidebarItem(item, to: groupID) else { return }
        busy = true
        defer { finishCatalogWork() }
        do {
            switch item {
            case let .group(id):
                applyCatalog(try await store.moveGroup(id, to: groupID))
                if let groupID { revealGroup(groupID) }
            case let .connection(id):
                guard let item = savedConnections.first(where: { $0.id == id }) else { return }
                switch item {
                case let .ssh(profile):
                    try await store.moveConnection(profile.id, kind: .ssh, to: groupID)
                    applyCatalog(try await store.catalog())
                case let .rdp(profile):
                    try await store.moveConnection(profile.id, kind: .rdp, to: groupID)
                    rdpProfiles = try await store.rdpProfiles()
                    rdpCatalogFailure = nil
                case let .service(profile):
                    try await store.moveConnection(profile.id, kind: .service, to: groupID)
                    serviceProfiles = try await store.serviceProfiles()
                    serviceCatalogFailure = nil
                case let .database(profile):
                    if let groupID {
                        guard try await store.catalog().groups.contains(where: { $0.id == groupID }) else {
                            throw ProfileValidation(message: "目标分组已不存在。")
                        }
                    }
                    try await databases.moveConnection(profile.id, to: groupID)
                case let .vectorDB(profile):
                    if let groupID {
                        guard try await store.catalog().groups.contains(where: { $0.id == groupID }) else {
                            throw ProfileValidation(message: "目标分组已不存在。")
                        }
                    }
                    try await vectorDBs.moveConnection(profile.id, to: groupID)
                }
                revealGroup(groupID)
            }
            model.catalogDidChange()
        } catch let error as ProfileValidation {
            toasts.show(.init(text: error.message, icon: "exclamationmark.circle"))
        } catch let error as JDBCError {
            toasts.show(.init(text: error.localizedDescription, icon: "exclamationmark.circle"))
        } catch let error as VectorDBError {
            toasts.show(.init(text: error.localizedDescription, icon: "exclamationmark.circle"))
        } catch {
            toasts.show(.init(text: "未能移动，请检查本地连接目录是否可写。", icon: "exclamationmark.circle"))
        }
    }

    private func profileActions(_ profile: ConnectionProfile) -> [WorkbenchPopupItem] {
        let canConnect = !busy && model.sshAvailable && model.controlsEnabled
        return [
            WorkbenchPopupItem("连接", icon: "bolt.horizontal", enabled: canConnect) { connect(profile) },
            WorkbenchPopupItem("在新窗口连接", icon: "macwindow.badge.plus", enabled: canConnect) { connectInNewWindow(profile) },
            WorkbenchPopupItem("查看保存的配置", icon: "info.circle", enabled: !busy && !showingConnectedSSH) { preview(profile) },
            WorkbenchPopupItem("编辑", icon: "pencil", enabled: !busy) { draft = ProfileDraft(profile) },
            WorkbenchPopupItem("复制", icon: "plus.square.on.square", enabled: !busy) { draft = ProfileDraft(profile, copying: true) },
            WorkbenchPopupItem("删除…", icon: "trash", enabled: !busy, destructive: true, separator: true) {
                removeCandidate = profile
            },
        ]
    }

    private func groupHeader(_ title: String, count: Int, open: Bool, icon: ConnectionGroup.Icon = .folder,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .semibold)).frame(width: 10)
                Image(systemName: icon.symbol).font(.system(size: 14)).frame(width: 16).accessibilityHidden(true)
                Text(title).lineLimit(1)
                Spacer(minLength: 3)
                Text("\(count)").font(.system(size: 11, design: .monospaced)).foregroundStyle(dim)
            }.padding(.horizontal, 5).frame(height: 27)
        }
        .buttonStyle(WorkbenchButton(ink: Color(rgb: 0xd7d3df)))
        .accessibilityValue(open ? "已展开" : "已折叠")
    }

    private func localRow(_ title: String, selected: Bool, phase: LocalPhase, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                ServerIconBadge()
                Text(title).lineLimit(1)
                Spacer(minLength: 1)
                phaseMark(phase)
            }.padding(.leading, 19).padding(.trailing, 6).frame(height: 28)
        }
        .buttonStyle(WorkbenchButton(ink: ink, fill: selected ? Color(rgb: 0x38333b) : .clear))
        .overlay(alignment: .leading) {
            if selected { Capsule().fill(copper).frame(width: 2).padding(.vertical, 2).allowsHitTesting(false) }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func profileRow(_ profile: ConnectionProfile, selected: Bool, phase: LocalPhase?) -> some View {
        let canConnect = model.sshAvailable && model.controlsEnabled
        return HStack(spacing: 7) {
            ServerIconBadge(preset: profile.icon)
            Text(profile.name).lineLimit(1)
            Spacer(minLength: 1)
            if let phase { phaseMark(phase) }
        }
        .padding(.leading, 19).padding(.trailing, 6).frame(height: 28)
        .background(selected ? Color(rgb: 0x38333b) : .clear, in: RoundedRectangle(cornerRadius: 5))
        .overlay {
            if focusedProfileID == profile.id {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(accent.opacity(selected ? 0.48 : 0.72), lineWidth: 1)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .overlay(alignment: .leading) {
            if selected { Capsule().fill(copper).frame(width: 2).padding(.vertical, 3).allowsHitTesting(false) }
        }
        .contentShape(Rectangle())
        .gesture(TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { click in
            guard !busy else { return }
            switch click {
            case .first: if canConnect { connect(profile) } else { preview(profile) }
            case .second: preview(profile)
            }
        })
        .focusable()
        .focused($focusedProfileID, equals: profile.id)
        .focusEffectDisabled()
        .onKeyPress(.space) { guard !busy else { return .ignored }; preview(profile); return .handled }
        .onKeyPress(.return) { guard canConnect, !busy else { return .ignored }; connect(profile); return .handled }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(profile.name)
        .accessibilityValue(profile.address)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { if !busy { preview(profile) } }
        .accessibilityAction(named: Text("连接")) { if canConnect && !busy { connect(profile) } }
    }

    private var showingConnectedSSH: Bool { selected?.profile != nil && selected?.phase == .active }

    private var previewedProfile: ConnectionProfile? {
        guard !showingConnectedSSH else { return nil }
        return profiles.first { $0.id == previewedProfileID }
    }

    private func preview(_ profile: ConnectionProfile) {
        showContent(.terminal)
        guard !showingConnectedSSH else { return }
        previewedProfileID = profile.id
        inspectedHop = nil
        if terminalToolsEnabled { setInspector(true) }
        forwarding = false
    }

    private func showSessionDetails() {
        previewedProfileID = nil
        inspectedHop = nil
        forwarding = false
        dockerInspectorSession = nil
    }

    private func inspectHop(_ hop: Int, of session: UInt64) {
        showSessionDetails()
        inspectedHop = (session, hop)
        setTerminalInspector(tools: true)
    }

    private func activate(_ session: UInt64) {
        showSessionDetails()
        model.select(session)
        model.focusWorkbenchPane(in: windowID)
    }

    private func connect(_ profile: ConnectionProfile) {
        showContent(.terminal)
        showSessionDetails()
        model.openSSH(profile, in: windowID)
    }

    private func connectInNewWindow(_ profile: ConnectionProfile) {
        guard model.controlsEnabled, model.sshAvailable else { return }
        openWindow(id: FastShellApp.workbenchScene, value: model.prepareWindow(for: profile))
    }

    private func openLocal() {
        showContent(.terminal)
        showSessionDetails()
        model.openLocal(in: windowID)
    }

    private func focusPane(_ pane: SessionPane) {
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

    private static let paneTabHeight: CGFloat = 36

    private var workArea: some View {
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
                        Text(entry.profileID == nil ? "已恢复标签位置，尚未启动本地 Shell。" : (profile == nil && profileReady ? "此连接配置已不存在。" : "已恢复标签位置，尚未连接服务器。"))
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
                            .accessibilityValue(verified ? "主机已核对" : "主机未核对")
                            .help(tab.route[hop].address)
                        }
                    }
                }.scrollIndicators(.hidden)
            } else {
                Rectangle().fill(accent.opacity(0.48)).frame(width: 15, height: 1).accessibilityHidden(true)
                Text(tab == nil ? "没有会话" : (tab?.phase == .restored ? "待打开的标签" : "本地会话"))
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
                iconButton("magnifyingglass", "在当前终端查找 (⌘F)", size: 24, action: tab.surface.showFind)
            }
        }.font(.system(size: 11)).padding(.horizontal, 11).frame(height: 35)
            .background(Color(rgb: 0x27272a)).accessibilityLabel("会话路径")
    }

    private func emptyTerminal(_ pane: SessionPane) -> some View {
        GeometryReader { geometry in
            if layout.isSplit {
                VStack(spacing: 10) {
                    Image(systemName: pane == .left ? "rectangle.lefthalf.inset.filled" : "rectangle.righthalf.inset.filled")
                        .font(.system(size: 22, weight: .light)).foregroundStyle(accent).accessibilityHidden(true)
                    Text("\(pane.columnTitle)还没有会话").font(.system(size: 15, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("把标签拖到这里，或打开新会话。").font(.system(size: 11)).foregroundStyle(muted)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    if layout.focused == pane { recentWorkspaceAction(in: pane) }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) { emptyPaneActions(pane, compact: true) }
                        VStack(spacing: 6) { emptyPaneActions(pane, compact: true) }
                    }.padding(.top, 3)
                }.multilineTextAlignment(.center).padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                welcome(pane, showSaved: geometry.size.height >= 398)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.horizontal, 20)
            }
        }
    }

    private func welcome(_ pane: SessionPane, showSaved: Bool) -> some View {
        let orderedProfiles = savedConnections.compactMap { item -> ConnectionProfile? in
            if case let .ssh(profile) = item { return profile }; return nil
        }
        return VStack(alignment: .leading, spacing: 14) {
            TerminalWelcomeMark()
            VStack(alignment: .leading, spacing: 6) {
                Text("打开工作区").font(.system(size: 26, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text("打开数据库或 SSH 连接，或在此 Mac 上启动 Shell。")
                    .font(.system(size: 12)).foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
            }
            recentWorkspaceAction(in: pane)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { emptyPaneActions(pane, compact: false) }
                VStack(alignment: .leading, spacing: 6) { emptyPaneActions(pane, compact: false) }
            }
            if showSaved && !orderedProfiles.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("已保存的 SSH 连接").font(.system(size: 10, weight: .semibold)).foregroundStyle(muted)
                        .accessibilityAddTraits(.isHeader).padding(.bottom, 3)
                    ForEach(Array(orderedProfiles.prefix(3))) { profile in
                        Button {
                            focusPane(pane)
                            connect(profile)
                        } label: {
                            HStack(spacing: 8) {
                                ServerIconBadge(preset: profile.icon)
                                Text(verbatim: profile.name).lineLimit(1)
                                Spacer(minLength: 6)
                                Text(verbatim: groupName(for: .ssh(profile))).font(.system(size: 10)).foregroundStyle(muted).lineLimit(1)
                                Image(systemName: "arrow.right").font(.system(size: 9)).foregroundStyle(accent)
                            }.padding(.horizontal, 9).frame(height: 28)
                        }.buttonStyle(WorkbenchButton(ink: ink, fill: surface))
                            .disabled(!model.controlsEnabled || !model.sshAvailable || busy)
                            .accessibilityHint("连接此服务器")
                    }
                }.padding(.top, 4)
            } else {
                Text("⌘⇧K  快速连接     ⌘T  本地终端")
                    .font(.system(size: 10)).foregroundStyle(dim)
            }
        }.frame(maxWidth: 378, alignment: .leading)
    }

    @ViewBuilder private func recentWorkspaceAction(in pane: SessionPane) -> some View {
        // Resolve saved IDs against the current catalogs. Missing profiles leave the normal welcome actions.
        if tabs.isEmpty, databaseSession.profile == nil, vectorDBSession.profile == nil, layout.pane(for: .drivers) == nil,
           let recent = model.recentWorkspace {
            switch recent {
            case .local:
                reopenWorkspaceButton("本地终端", icon: "terminal") {
                    focusPane(pane)
                    openLocal()
                }
            case let .ssh(id):
                if let profile = profiles.first(where: { $0.id == id }) {
                    reopenWorkspaceButton(profile.name, icon: "terminal") {
                        focusPane(pane)
                        model.reopenSavedSSH(id, in: windowID)
                    }.disabled(busy || !model.sshAvailable)
                }
            case let .database(id, catalog):
                if let profile = databases.profiles.first(where: { $0.id == id }) {
                    let name = profile.isServer ? catalog.map { "\(profile.name) › \($0)" } ?? profile.name : profile.name
                    reopenWorkspaceButton(name, icon: profile.engine.symbol) {
                        guard let current = databases.profiles.first(where: { $0.id == id }) else { return }
                        selectDatabase(current, reopening: catalog)
                    }
                }
            case let .vectorDB(id):
                if let profile = vectorDBs.profiles.first(where: { $0.id == id }) {
                    reopenWorkspaceButton(profile.name, icon: profile.engine.symbol) {
                        guard let current = vectorDBs.profiles.first(where: { $0.id == id }) else { return }
                        selectVectorDB(current)
                    }
                }
            }
        }
    }

    private func reopenWorkspaceButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(accent).accessibilityHidden(true)
                Text(verbatim: "重新打开：\(title)").lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Image(systemName: "arrow.right").font(.system(size: 9)).foregroundStyle(accent).accessibilityHidden(true)
            }.font(.system(size: 12, weight: .medium)).padding(.horizontal, 9).frame(height: 33)
        }
        .buttonStyle(WorkbenchButton(ink: ink, fill: PanelPalette.selected))
        .disabled(!model.controlsEnabled)
        .help("上次打开的工作区：\(title)")
    }

    @ViewBuilder private func emptyPaneActions(_ pane: SessionPane, compact: Bool) -> some View {
        let create = !compact && profileReady && savedConnections.isEmpty && storageFailure == nil
        actionButton(create ? "新建连接" : compact ? "连接…" : "快速连接", primary: true) {
            focusPane(pane)
            if create { draft = ProfileDraft() } else { openPalette() }
        }.disabled(create && busy)
        actionButton(compact ? "本地终端" : "新建本地终端") { focusPane(pane); openLocal() }.disabled(!model.controlsEnabled)
    }

    private func sshSetup(_ tab: SessionTab, profile: ConnectionProfile, pane: SessionPane, focused: Bool) -> some View {
        let step = SSHSetupStep(phase: tab.phase)
        let awaitingInput = tab.phase == .awaitingHost || tab.phase == .awaitingPassword
        let running = (step != nil && !awaitingInput) || tab.phase == .closing
        let indicator = step == nil && !running && tab.phase != .cancelled ? PanelPalette.warning : accent
        return VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 9) {
                ServerIconBadge(preset: profile.icon)
                Text(verbatim: profile.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Spacer(minLength: 0)
                if tab.route.count > 1 {
                    Text("第 \(tab.hop + 1) / \(tab.route.count) 跳").monospacedDigit().fixedSize()
                } else {
                    Text("SSH").monospaced().fixedSize()
                }
            }.foregroundStyle(muted)
            VStack(alignment: .leading, spacing: 5) {
                Text(tab.phase == .awaitingPassword ? "登录 SSH" : tab.phase.caption)
                    .font(.system(size: 19, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: profile.address).font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(muted).textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle).help(profile.address)
            }
            if let failure = tab.failure {
                Text(verbatim: "\(failure.stage) · \(failure.hop)").foregroundStyle(PanelPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if running {
                WorkbenchActivityLine()
            } else if step != nil {
                Capsule().fill(indicator.opacity(0.45)).frame(height: 3).accessibilityHidden(true)
            }
            if let step {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) { sshSteps(step, awaitingInput: awaitingInput) }
                    VStack(alignment: .leading, spacing: 6) { sshSteps(step, awaitingInput: awaitingInput) }
                }
            }
            if tab.phase == .awaitingHost, let challenge = tab.challenge, case let .host(key) = challenge.request {
                Text("请通过可信渠道核对此主机的完整指纹。FastShell 不读取系统 known_hosts。").foregroundStyle(muted)
                hostFingerprint("Ed25519", key: key)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { trustActions(challenge) }
                    VStack(alignment: .leading, spacing: 6) { trustActions(challenge) }
                }
            } else if tab.phase == .awaitingPassword, let challenge = tab.challenge {
                PasswordEntry(canRemember: model.canSavePassword(for: profile.id), message: tab.passwordMessage,
                              autoFocus: focused, onFocus: { if layout.focused != pane { focusPane(pane) } },
                              cancel: { model.stop(tab.id) }) { password, remember in
                    model.providePassword(password, for: challenge, remember: remember)
                }.id(challenge.id)
            } else if tab.phase == .savedPasswordRejected {
                actionButton("手动输入密码", primary: true) { model.retryWithPassword(tab.id) }
            } else if case .privateKeyFailed = tab.phase {
                HStack(spacing: 6) {
                    if let stored = profiles.first(where: { $0.id == profile.id }) {
                        actionButton("编辑连接", primary: true) { draft = ProfileDraft(stored) }.disabled(busy)
                    }
                    actionButton("重新连接") { model.reconnect(tab.id) }
                }
            } else if tab.phase.canStop {
                HStack {
                    Spacer(minLength: 0)
                    actionButton("取消连接") { model.stop(tab.id) }
                }.padding(.top, 2)
            } else {
                if let expected = tab.expectedKey, let rejected = tab.rejectedKey {
                    hostFingerprint("已保存", key: expected)
                    hostFingerprint("服务器提供", key: rejected)
                } else if tab.profile != nil, tab.phase != .closing {
                    actionButton("重新连接") { model.reconnect(tab.id) }
                }
            }
        }
        .font(.system(size: 11)).padding(17)
        .frame(maxWidth: 392, alignment: .leading)
        .background(raised, in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(hair).allowsHitTesting(false) }
        .overlay(alignment: .topLeading) {
            Capsule().fill(indicator).frame(width: 24, height: 2).padding(.leading, 17)
                .accessibilityHidden(true).allowsHitTesting(false)
        }
        .padding(.horizontal, 16).padding(.vertical, 20)
    }

    @ViewBuilder private func sshSteps(_ current: SSHSetupStep, awaitingInput: Bool) -> some View {
        ForEach(SSHSetupStep.allCases, id: \.self) { step in
            let done = step.rawValue < current.rawValue
            let status = done ? "已完成" : step == current ? (awaitingInput ? "等待确认" : "进行中") : "未开始"
            Label(step.title, systemImage: done ? "checkmark.circle.fill" : step == current ? "circle.inset.filled" : "circle")
                .font(.system(size: 10, weight: step == current ? .semibold : .regular))
                .foregroundStyle(done ? good : step == current ? ink : dim)
                .fixedSize()
                .accessibilityValue(status)
        }
    }

    @ViewBuilder private func trustActions(_ challenge: SSHChallenge) -> some View {
        actionButton("取消") { model.stop(challenge.session) }
        actionButton("仅本次信任") { model.decideHost(challenge, remember: false) }
        actionButton("保存信任并连接", primary: true) { model.decideHost(challenge, remember: true) }
    }

    private func hostFingerprint(_ title: String, key: SSHHostKey) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).foregroundStyle(muted)
            Text(key.fingerprint).font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var inspector: some View {
        GeometryReader { proxy in
            let remote = selected.flatMap { $0.phase == .active ? $0.profile : nil }
            let remoteID = remote == nil ? nil : selectedID
            let docker = terminalToolsEnabled ? remoteID.map { panels.docker(for: $0) } : nil
            let fraction: CGFloat = remote == nil ? 0.50 : 0.64
            let detailsLimit: CGFloat = remote == nil || forwarding ? 475 : 540
            let detailsHeight = min(proxy.size.height - 126, min(detailsLimit, proxy.size.height * fraction))
            VStack(spacing: 0) {
                if terminalToolsEnabled {
                    terminalTools(remote: remote, remoteID: remoteID, docker: docker,
                                  compactTabs: docker?.socket != nil && proxy.size.width < 284)
                        .frame(height: terminalSFTPEnabled ? max(100, detailsHeight) : nil)
                }
                if terminalToolsEnabled && terminalSFTPEnabled { rule }
                // Keep this view in the same slot so resizing or hiding the tools doesn't reset the browser UI.
                terminalFiles(remote: remote, remoteID: remoteID)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .frame(height: terminalSFTPEnabled ? nil : 0, alignment: .top)
                    .clipped().allowsHitTesting(showsTerminalSFTP).accessibilityHidden(!showsTerminalSFTP)
            }
            .task(id: showsTerminalTools ? remoteID : nil) {
                if showsTerminalTools, let remoteID, let docker {
                    docker.detect(model: model, session: remoteID)
                }
            }
        }
        .font(.system(size: 11)).background(surface)
        .accessibilityElement(children: .contain).accessibilityLabel("终端右栏")
    }

    private func terminalTools(remote: ConnectionProfile?, remoteID: UInt64?, docker: DockerInspectorSession?,
                               compactTabs: Bool) -> some View {
        let showsDocker = remoteID != nil && dockerInspectorSession == remoteID && docker?.socket != nil
        return VStack(spacing: 0) {
            HStack(spacing: 4) {
                inspectorTab("连接详情", symbol: "info.circle", selected: !forwarding && !showsDocker, compact: compactTabs) {
                    forwarding = false; dockerInspectorSession = nil
                }
                inspectorTab("端口转发", symbol: "arrow.left.arrow.right", selected: forwarding, compact: compactTabs) {
                    forwarding = true; dockerInspectorSession = nil
                }
                if let remoteID, docker?.socket != nil {
                    inspectorTab("Docker 容器", symbol: "shippingbox", selected: showsDocker) {
                        forwarding = false; dockerInspectorSession = remoteID
                    }
                }
                Spacer(minLength: 0)
                iconButton("xmark", "隐藏连接工具", size: 24) { setTerminalInspector(tools: false) }
            }.padding(.horizontal, 7).frame(height: 35)
            rule
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if showsDocker, let docker, let session = remoteID, let remote {
                        DockerInspector(model: model, session: session, host: remote.name, docker: docker,
                                        isCurrent: { showsTerminalTools && model.selected(in: windowID)?.id == session && model.hasRemoteSession(session) },
                                        locate: { file in
                                            guard model.selected(in: windowID)?.id == session, model.hasRemoteSession(session) else { return }
                                            setTerminalInspector(sftp: true)
                                            panels.files(for: session).locateComposeFile(file)
                                        }).id(session)
                    } else if forwarding {
                        if let tab = selected, let profile = tab.profile {
                            ForwardingPanel(model: model, session: tab.id, profile: profile, visible: showsTerminalTools)
                                .id(tab.id)
                        } else {
                            Text("端口转发只用于 SSH 会话。").foregroundStyle(muted)
                        }
                    } else if let profile = previewedProfile {
                        SavedProfileDetails(profile: profile, groupName: groupName(for: .ssh(profile)),
                                            visible: showsTerminalTools, credentialVersion: model.passwordChange,
                                            canConnect: model.sshAvailable && model.controlsEnabled && !busy,
                                            plan: { try await store.connectionPlan(for: profile) },
                                            checkPassword: {
                                                let via = try await Array(store.connectionPlan(for: profile).dropLast())
                                                return try await store.containsPassword(for: profile, via: via)
                                            }, readPassword: {
                                                let via = try await Array(store.connectionPlan(for: profile).dropLast())
                                                return try await store.readPassword(for: profile, via: via)
                                            },
                                            connect: { connect(profile) },
                                            edit: { draft = ProfileDraft(profile) },
                                            forget: { forgetCandidate = profile })
                            .id(profile.id)
                    } else if let tab = selected {
                        sessionDetails(tab)
                    } else {
                        Text("连接后在这里查看主机与会话。").foregroundStyle(muted)
                    }
                    if !showsDocker, let remote, let session = remoteID {
                        rule.padding(.vertical, 4)
                        ServerResourcesPanel(model: model, session: session, hostName: remote.name,
                                             visible: showsTerminalTools, sampler: panels.sampler(for: session))
                            .id(session)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(11)
            }
        }
    }

    @ViewBuilder private func terminalFiles(remote: ConnectionProfile?, remoteID: UInt64?) -> some View {
        if let remote, let session = remoteID {
            RemoteFilesPanel(model: model, session: session, hostName: remote.name, profileID: remote.id,
                             visible: showsTerminalSFTP, browser: panels.files(for: session),
                             terminalReport: selected?.surface.directoryReport,
                             terminalDirectory: {
                                 guard let tab = model.selected(in: windowID), tab.id == session else { return nil }
                                 return tab.surface.directoryHint(for: remote.user)
                             }, trackTerminalPrompt: { enabled in
                                 selected?.surface.trackPromptDirectory(for: enabled ? remote.user : nil)
                             })
                .id(session)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                Text("SFTP").font(.system(size: 12, weight: .semibold)).padding(.horizontal, 9).frame(height: 35)
                rule
                Text("连接 SSH 后可浏览远端文件。").foregroundStyle(muted).padding(10)
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder private func sessionDetails(_ tab: SessionTab) -> some View {
        let hop = inspectedHop.flatMap { $0.session == tab.id && tab.route.indices.contains($0.index) ? $0.index : nil }
            ?? tab.route.indices.last
        let endpoint = hop.map { tab.route[$0] }
        HStack(spacing: 7) {
            ServerIconBadge(preset: endpoint?.icon)
            Text(endpoint?.name ?? tab.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
            Spacer(minLength: 0)
            if tab.profile != nil, tab.phase == .active || !tab.phase.canStop && tab.phase != .closing {
                iconButton("arrow.clockwise", "重新连接", size: 24) {
                    if tab.phase == .active { reconnectCandidate = tab.id }
                    else { model.reconnect(tab.id) }
                }.disabled(!model.controlsEnabled)
            }
            if tab.phase.canStop {
                iconButton("stop.circle", tab.profile == nil ? "结束 Shell" : (tab.shellOpened ? "断开连接" : "取消连接"), size: 24) {
                    model.stop(tab.id)
                }.disabled(!model.controlsEnabled)
            }
        }
        let location = endpoint?.address ?? (tab.restoredEntry?.profileID == nil ? "此 Mac" : "已保存的连接")
        Text(verbatim: location).font(.system(size: 11, design: .monospaced)).foregroundStyle(muted)
            .lineLimit(1).truncationMode(.middle).help(location)
        rule.padding(.vertical, 3)
        VStack(alignment: .leading, spacing: 7) {
            if let hop {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    inspectorField("角色") { Text(hop == tab.route.count - 1 ? "最终主机" : "跳板 \(hop + 1)") }
                    inspectorField("主机信任") {
                        if hop == tab.hop && tab.rejectedKey != nil { Text("密钥不符") }
                        else if tab.hopKeys[hop] != nil { Label("已核对", systemImage: "checkmark").foregroundStyle(good) }
                        else { Text("尚未核对") }
                    }
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                inspectorField("会话") { Text(tab.phase.caption) }
                inspectorField("编码") { Text("UTF-8").monospaced() }
            }
            if let failure = tab.failure {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "\(failure.stage) · \(failure.hop)").foregroundStyle(PanelPalette.warning)
                    Text(verbatim: failure.reason).foregroundStyle(muted)
                    if tab.shellOpened { Text("终端中的输出仍可查看。").foregroundStyle(muted) }
                }.fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                if tab.previousTerminal != nil {
                    WorkbenchAction("上次输出", compact: true) { previousOutput = tab }
                }
                if tab.profile != nil, tab.phase == .active {
                    WorkbenchAction("复制 tmux 附着命令", compact: true) {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        if pasteboard.setString("tmux attach-session", forType: .string) {
                            toasts.show(.copied("已复制 tmux 附着命令"))
                        }
                    }.help("粘贴到远端 Shell 后可附着已有 tmux 会话。FastShell 不会代你执行。")
                }
            }
        }
    }

    private func inspectorField<Content: View>(_ label: String, @ViewBuilder value: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(label).foregroundStyle(muted).fixedSize()
            value().lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func inspectorTab(_ title: String, symbol: String, selected: Bool, compact: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if compact { Image(systemName: symbol).frame(minWidth: 14) }
                else { Label(title, systemImage: symbol) }
            }.font(.system(size: 11)).lineLimit(1).padding(.horizontal, 7).frame(height: 25)
        }
        .buttonStyle(WorkbenchButton(ink: selected ? Color(rgb: 0xedc6b4) : muted,
                                     fill: selected ? Color(rgb: 0x3d322e) : .clear))
        .help(title).accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var statusBar: some View {
        HStack(spacing: 7) {
            switch activePage {
            case .terminal: terminalStatus
            case .database:
                Circle().fill(databaseSession.connected ? good : dim).frame(width: 6, height: 6).accessibilityHidden(true)
                Text(databaseSession.operation ?? (databaseSession.connected ? "已连接" : "未连接")).lineLimit(1)
                if let profile = databaseSession.profile {
                    Text(verbatim: profile.engine.title).lineLimit(1)
                    if let title = databaseSession.databaseTitle { Text(verbatim: title).lineLimit(1) }
                }
            case .vectorDB:
                Circle().fill(vectorDBSession.connected ? good : dim).frame(width: 6, height: 6).accessibilityHidden(true)
                Text(vectorDBSession.operation ?? (vectorDBSession.connected ? "已连接" : "未连接")).lineLimit(1)
                if let profile = vectorDBSession.profile {
                    Text(verbatim: profile.engine.title).lineLimit(1)
                    if let title = vectorDBSession.databaseTitle { Text(verbatim: title).lineLimit(1) }
                }
            case .rdp:
                Image(systemName: ConnectionFilter.rdp.symbol).foregroundStyle(accent).accessibilityHidden(true)
                Text(verbatim: rdp.phase.caption).lineLimit(1)
                if let profile = rdp.profile {
                    Text(verbatim: profile.address).font(.system(size: 10, design: .monospaced)).lineLimit(1)
                }
            case let .service(id):
                if let tab = serviceTabs[id] {
                    Image(systemName: tab.profile.kind.symbol).foregroundStyle(accent).accessibilityHidden(true)
                    Text(tab.profile.kind.title).lineLimit(1)
                    Text(verbatim: tab.profile.address).font(.system(size: 10, design: .monospaced)).lineLimit(1)
                }
            case let .api(id):
                Image(systemName: "bolt.horizontal.circle").foregroundStyle(accent).accessibilityHidden(true)
                Text(content.apiTabs.tabs[id]?.running == true ? "API · 请求进行中" : "API 工作台").lineLimit(1)
            case .drivers: Text(databases.installing.map { "正在处理 \($0)" } ?? "驱动管理").lineLimit(1)
            }
            Spacer(minLength: 4)
            separator.frame(height: 12)
            Text("FastShell").font(.system(size: 10)).foregroundStyle(accent)
        }
        .font(.system(size: 11)).foregroundStyle(muted).padding(.horizontal, 9).frame(height: 28)
        .background(Color(rgb: 0x29292c)).accessibilityLabel("会话状态")
    }

    @ViewBuilder private var terminalStatus: some View {
            phaseMark(selected?.phase)
            let caption = selected.map { $0.profile != nil && $0.phase == .active ? "已连接" : $0.phase.caption }
            Text(model.notice(in: windowID) ?? caption ?? "无活动会话").lineLimit(1)
            if let selected {
                Text("\(selected.profile?.address ?? "此 Mac") / UTF-8").font(.system(size: 10, design: .monospaced)).lineLimit(1)
            }
    }

    private var palette: some View {
        let search = ConnectionSearch(query)
        let results = savedConnections.compactMap { item -> (profile: SavedConnection, group: String)? in
            let group = groupName(for: item)
            let fields = [item.name, item.address, group, item.filter.title]
            return search.matches(fields) ? (item, group) : nil
        }
        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("快速连接").font(.system(size: 16, weight: .semibold))
                Spacer()
                iconButton("xmark", "关闭搜索", size: 24) { paletteOpen = false }
            }
            WorkbenchField(label: "搜索已保存的连接", text: $query, placeholder: "搜索主机、名称或分组…",
                           autofocus: true, icon: "magnifyingglass", onSubmit: {
                if let first = results.first { chooseFromPalette(first.profile) }
            })
            HStack {
                Text(search.isEmpty ? "已保存的连接" : "\(results.count) 个匹配连接")
                Spacer()
                if !results.isEmpty {
                    Text(results.first?.profile.filter == .ssh && !model.sshAvailable ? "↵ 编辑第一项" : "↵ 打开第一项")
                }
            }.font(.system(size: 11)).foregroundStyle(muted)
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(results, id: \.profile.id) { result in
                        Button { chooseFromPalette(result.profile) } label: {
                            HStack(spacing: 9) {
                                ServerIconBadge(preset: result.profile.icon)
                                VStack(alignment: .leading, spacing: 4) {
                                    searchLabel(result.profile.name, search: search)
                                        .font(.system(size: 13, weight: .medium)).foregroundStyle(ink)
                                    searchLabel(result.profile.address, search: search)
                                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(muted)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                searchLabel(result.group, search: search)
                                    .font(.system(size: 11)).foregroundStyle(muted)
                                    .multilineTextAlignment(.trailing).frame(maxWidth: 112, alignment: .trailing)
                            }.padding(.horizontal, 9).padding(.vertical, 7).contentShape(Rectangle())
                        }.buttonStyle(WorkbenchButton(ink: ink))
                    }
                    if results.isEmpty {
                        Text(storageFailure ?? (search.isEmpty ? "还没有保存的连接。" : "没有匹配的连接。"))
                            .font(.system(size: 12)).foregroundStyle(muted)
                            .frame(maxWidth: .infinity, minHeight: 78)
                    }
                }.padding(4)
            }.background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
            HStack(spacing: 7) {
                actionButton("新建连接", primary: true) { editFromPalette(nil) }.disabled(!profileReady || busy)
                actionButton("本地终端") { paletteOpen = false; openLocal() }.disabled(!model.controlsEnabled)
            }
        }
        .padding(14).frame(width: 480, height: 338).background(Color(rgb: 0x2c2b30)).foregroundStyle(ink)
    }

    private func searchLabel(_ value: String, search: ConnectionSearch) -> Text {
        var label = AttributedString()
        var start = value.startIndex
        for hit in search.ranges(in: value) {
            label += AttributedString(value[start..<hit.lowerBound])
            var match = AttributedString(value[hit])
            match.backgroundColor = Color(nsColor: WorkbenchSearchAppearance.hit)
            match.foregroundColor = Color(nsColor: WorkbenchSearchAppearance.hitInk)
            label += match
            start = hit.upperBound
        }
        label += AttributedString(value[start...])
        return Text(label)
    }

    private func openPalette() {
        guard draft == nil, groupEdit == nil, rdpEdit == nil, databaseEdit == nil, vectorDBEdit == nil, serviceEdit == nil else { return }
        query = ""
        paletteOpen = true
    }

    private func editFromPalette(_ profile: ConnectionProfile?) {
        guard profileReady, !busy else { return }
        pendingDraft = ProfileDraft(profile)
        paletteOpen = false
    }

    private func chooseFromPalette(_ profile: SavedConnection) {
        if case let .ssh(connection) = profile, !model.sshAvailable { editFromPalette(connection); return }
        pendingConnection = profile
        paletteOpen = false
    }

    private func paletteDismissed() {
        if let pendingConnection {
            self.pendingConnection = nil
            switch pendingConnection {
            case let .ssh(profile): connect(profile)
            case let .database(profile): selectDatabase(profile)
            case let .vectorDB(profile): selectVectorDB(profile)
            case let .rdp(profile): selectRDP(profile)
            case let .service(profile): selectService(profile)
            }
        } else if let pendingDraft {
            draft = pendingDraft
            self.pendingDraft = nil
        } else { refreshTerminalFocus() }
    }

    private func refreshTerminalFocus() { if activePage == .terminal { model.focusTerminal(in: windowID) } }

    private func reload(force: Bool = false) async {
        guard force || !profileReady else { return }
        guard !busy else { catalogRefreshPending = catalogRefreshPending || force; return }
        busy = true
        defer { finishCatalogWork() }
        do { applyCatalog(try await store.catalog()) }
        catch { storageFailure = "无法读取本地连接。原数据库未被替换。" }
        do {
            rdpProfiles = try await store.rdpProfiles()
            rdpCatalogFailure = nil
        } catch { rdpCatalogFailure = "无法读取已保存的远程桌面连接。" }
        do {
            serviceProfiles = try await store.serviceProfiles()
            serviceCatalogFailure = nil
        } catch { serviceCatalogFailure = "无法读取已保存的 Redis、MQTT 或 Kafka 连接。" }
    }

    private func saveService(_ profile: ServiceProfile, _ original: ServiceProfile?,
                             _ password: ProfileStore.ServicePasswordChange) async throws {
        guard !busy else { throw ProfileValidation(message: "正在处理另一项连接操作。") }
        busy = true
        defer { finishCatalogWork() }
        serviceProfiles = try await store.saveServiceProfile(profile, editing: original, password: password)
        revealGroup(serviceProfiles.first { $0.id == profile.id }?.groupID)
        serviceCatalogFailure = nil
        model.catalogDidChange()
    }

    private func removeService(_ profile: ServiceProfile) async {
        guard !busy else { return }
        busy = true
        defer { finishCatalogWork() }
        do {
            serviceProfiles = try await store.deleteServiceProfile(profile)
            serviceCatalogFailure = nil
            model.catalogDidChange()
        } catch let validation as ProfileValidation {
            toasts.show(.init(text: validation.message, icon: "exclamationmark.circle"))
        } catch { serviceCatalogFailure = "未删除连接。请检查本地连接目录是否可写。" }
    }

    private func saveRDP(_ profile: RDPProfile) async throws {
        guard !busy else { throw ProfileValidation(message: "正在处理另一项连接操作。") }
        busy = true
        defer { finishCatalogWork() }
        do {
            rdpProfiles = try await store.saveRDPProfile(profile)
            let savedGroup = rdpProfiles.first { $0.id == profile.id }?.groupID
            revealGroup(savedGroup)
            rdpCatalogFailure = nil
            model.catalogDidChange()
        } catch let validation as ProfileValidation { throw validation }
        catch { throw ProfileValidation(message: "未保存远程桌面连接。请检查本地连接目录是否可写。") }
    }

    private func removeRDP(_ profile: RDPProfile) async {
        guard !busy else { return }
        busy = true
        defer { finishCatalogWork() }
        do {
            rdpProfiles = try await store.deleteRDPProfile(profile.id)
            rdpCatalogFailure = nil
            model.catalogDidChange()
        } catch { rdpCatalogFailure = "未删除远程桌面连接。请检查本地连接目录是否可写。" }
    }

    private func applyCatalog(_ catalog: ConnectionCatalog) {
        profiles = catalog.profiles
        groups = catalog.groups
        if let previewedProfileID, !profiles.contains(where: { $0.id == previewedProfileID }) { showSessionDetails() }
        profileReady = true
        storageFailure = nil
    }

    private func finishCatalogWork() {
        busy = false
        if catalogRefreshPending {
            catalogRefreshPending = false
            Task { await reload(force: true) }
        }
    }

    private func saveGroup(_ name: String, parentID: UUID?, icon: ConnectionGroup.Icon, edit: GroupEdit) async throws {
        guard !busy else { throw ProfileValidation(message: "正在处理另一项连接操作。") }
        busy = true
        defer { finishCatalogWork() }
        do {
            switch edit {
            case .create: applyCatalog(try await store.createGroup(named: name, parentID: parentID, icon: icon))
            case let .edit(group): applyCatalog(try await store.updateGroup(group.id, named: name, parentID: parentID, icon: icon))
            }
            if let parentID { revealGroup(parentID) }
            model.catalogDidChange()
        } catch let validation as ProfileValidation { throw validation }
        catch { throw ProfileValidation(message: "未保存分组。请检查本地数据库是否可写。") }
    }

    private func removeGroup(_ group: ConnectionGroup) async {
        guard !busy else { return }
        busy = true
        defer { finishCatalogWork() }
        do {
            applyCatalog(try await store.deleteGroup(group.id))
            model.setConnectionGroup(group.id, expanded: false)
            model.catalogDidChange()
            await databases.ungroup(group.id)
            await vectorDBs.ungroup(group.id)
        } catch let error as ProfileValidation { storageFailure = error.message }
        catch { storageFailure = "未删除分组。请检查本地数据库是否可写。" }
    }

    private func save(_ profile: ConnectionProfile, credential: ConnectionCredential?) async throws {
        guard !busy else { throw ProfileValidation(message: "正在处理另一项连接操作。") }
        busy = true
        defer { finishCatalogWork() }
        do {
            profiles = try await model.saveConnection(profile, credential: credential)
            revealGroup(resolvedGroupID(.ssh(profile)))
            storageFailure = nil
            model.catalogDidChange()
        }
        catch let validation as ProfileValidation { throw validation }
        catch ProfileStore.PasswordError.keyUnavailable {
            throw ProfileValidation(message: "未保存连接。本机加密密钥不可用，请检查 FastShell 数据目录。")
        }
        catch { throw ProfileValidation(message: "未保存连接。请检查本地数据库是否可写。") }
    }

    private func remove(_ profile: ConnectionProfile) async {
        guard !busy else { return }
        busy = true
        defer { finishCatalogWork() }
        do {
            profiles = try await model.removeProfile(profile.id)
            model.catalogDidChange()
            if previewedProfileID == profile.id { showSessionDetails() }
            storageFailure = nil
        } catch let validation as ProfileValidation {
            storageFailure = validation.message
        } catch {
            storageFailure = "未删除连接配置或其密码。请检查本地数据库是否可写。"
        }
    }

    private func copyStoredPassword(_ read: () async throws -> String?) async {
        do {
            guard let password = try await read() else {
                credentialFailure = "这条连接没有可复制的已保存密码。"
                return
            }
            guard SavedPasswordClipboard.copy(password) else {
                credentialFailure = "未能写入剪贴板。"
                return
            }
            toasts.show(.copied("已复制密码"))
        } catch {
            credentialFailure = "无法读取已保存的密码。请检查本机凭据存储。"
        }
    }

    private func forgetPassword(_ profile: ConnectionProfile) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do { try await model.forgetPassword(for: profile.id) }
        catch { credentialFailure = "无法移除已保存的密码。请检查本地数据库是否可写。" }
    }

    private func iconButton(_ symbol: String, _ title: String, size: CGFloat = 27, active: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size > 24 ? 14 : 11)).frame(width: size, height: size)
        }
        .buttonStyle(WorkbenchButton(ink: active ? accent : muted, fill: active ? Color(rgb: 0x39373f) : .clear))
        .accessibilityLabel(title).accessibilityAddTraits(active ? .isSelected : []).help(title)
    }

    private func actionButton(_ title: String, primary: Bool = false, action: @escaping () -> Void) -> some View {
        WorkbenchAction(title, primary: primary, action: action)
    }

    private func phaseMark(_ phase: LocalPhase?) -> some View {
        Circle().fill(phase?.allowsInput == true ? good : dim).frame(width: 6, height: 6).accessibilityHidden(true)
    }
}

private struct DatabaseResetRequest {
    let profile: JDBCProfile
    let reconnect: Bool
}

private struct RDPReplacement {
    let current: RDPProfile
    let target: RDPProfile
}

private enum ConnectionFilter: Hashable {
    case ssh, database(JDBCEngine), vectorDB(VectorDBEngine), rdp, service(ServiceKind)

    var title: String {
        switch self {
        case .ssh: "SSH 服务器"
        case let .database(engine): engine.title
        case let .vectorDB(engine): "\(engine.title)（向量库）"
        case .rdp: "远程桌面 (RDP)"
        case let .service(kind): kind.title
        }
    }
    var symbol: String {
        switch self {
        case .ssh: "terminal"
        case let .database(engine): engine.symbol
        case let .vectorDB(engine): engine.symbol
        case .rdp: "display"
        case let .service(kind): kind.symbol
        }
    }
}

private struct SidebarMoveDrag: Equatable, Sendable {
    enum Item: Equatable, Sendable { case group(UUID), connection(String) }
    static let type = UTType(exportedAs: "com.fastshell.workbench.sidebar-move", conformingTo: .data)
    let item: Item
    private let token = UUID()
    var data: Data { Data(token.uuidString.utf8) }

    func provider() -> NSItemProvider {
        let provider = NSItemProvider()
        let payload = data
        provider.registerDataRepresentation(forTypeIdentifier: Self.type.identifier, visibility: .ownProcess) { completion in
            completion(payload, nil)
            return nil
        }
        return provider
    }
}

private struct SidebarMoveSource: ViewModifier {
    let enabled: Bool
    let provider: @MainActor () -> NSItemProvider

    func body(content: Content) -> some View {
        if enabled { content.onDrag(provider) }
        else { content }
    }
}

private struct SidebarMoveTarget: ViewModifier {
    let tint: Color
    let eligibleDrag: @MainActor () -> SidebarMoveDrag?
    let move: @MainActor (SidebarMoveDrag) -> Void
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .background(targeted ? tint.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: 5).strokeBorder(tint.opacity(0.85))
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
            .onDrop(of: [SidebarMoveDrag.type], delegate: Target(eligibleDrag: eligibleDrag, move: move, targeted: $targeted))
    }

    @MainActor private struct Target: DropDelegate {
        let eligibleDrag: @MainActor () -> SidebarMoveDrag?
        let move: @MainActor (SidebarMoveDrag) -> Void
        @Binding var targeted: Bool

        func validateDrop(info: DropInfo) -> Bool { eligibleDrag() != nil }
        func dropEntered(info: DropInfo) { targeted = validateDrop(info: info) }
        func dropExited(info: DropInfo) { targeted = false }
        func dropUpdated(info: DropInfo) -> DropProposal? {
            let allowed = validateDrop(info: info)
            if targeted != allowed { targeted = allowed }
            return DropProposal(operation: allowed ? .move : .forbidden)
        }

        func performDrop(info: DropInfo) -> Bool {
            targeted = false
            guard let drag = eligibleDrag(), let provider = info.itemProviders(for: [SidebarMoveDrag.type]).first else { return false }
            let move = move
            provider.loadDataRepresentation(forTypeIdentifier: SidebarMoveDrag.type.identifier) { data, _ in
                guard data == drag.data else { return }
                Task { @MainActor in move(drag) }
            }
            return true
        }
    }
}

private enum SavedConnection: Identifiable {
    case ssh(ConnectionProfile), database(JDBCProfile), vectorDB(VectorDBProfile), rdp(RDPProfile), service(ServiceProfile)

    var id: String {
        switch self {
        case let .ssh(p): "ssh-\(p.id)"
        case let .database(p): "jdbc-\(p.id)"
        case let .vectorDB(p): "vdb-\(p.id)"
        case let .rdp(p): "rdp-\(p.id)"
        case let .service(p): "\(p.kind.rawValue)-\(p.id)"
        }
    }
    var name: String {
        switch self {
        case let .ssh(p): p.name
        case let .database(p): p.name
        case let .vectorDB(p): p.name
        case let .rdp(p): p.name
        case let .service(p): p.name
        }
    }
    var address: String {
        switch self {
        case let .ssh(p): p.address
        case let .database(p): p.address
        case let .vectorDB(p): p.address
        case let .rdp(p): p.address
        case let .service(p): p.address
        }
    }
    var groupID: UUID? {
        switch self {
        case let .ssh(p): p.groupID
        case let .database(p): p.groupID
        case let .vectorDB(p): p.groupID
        case let .rdp(p): p.groupID
        case let .service(p): p.groupID
        }
    }
    var icon: ServerIconPreset {
        switch self {
        case let .ssh(p): p.icon
        case let .database(p): p.icon
        case let .vectorDB(p): p.icon
        case let .rdp(p): p.icon
        case let .service(p): p.icon
        }
    }
    var filter: ConnectionFilter {
        switch self {
        case .ssh: .ssh
        case let .database(p): .database(p.engine)
        case let .vectorDB(p): .vectorDB(p.engine)
        case .rdp: .rdp
        case let .service(p): .service(p.kind)
        }
    }
}

private extension SessionPane {
    var columnTitle: String { self == .left ? "左栏" : "右栏" }
}

private extension SessionTabCloseScope {
    var menuTitle: String {
        switch self {
        case .all: "关闭全部标签"
        case .left: "关闭左侧标签"
        case .right: "关闭右侧标签"
        case .others: "关闭其他标签"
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

private struct TabCloseRequest {
    let title: String
    let ids: [UInt64]
}

struct ShellInspectorGeometry {
    static let divider: CGFloat = 7
    let availableWidth: CGFloat
    let isSplit: Bool

    private static let inspectorMinimum: CGFloat = 232
    private var workAreaReserve: CGFloat { isSplit ? 360 : 290 }

    func clamp(_ width: CGFloat) -> CGFloat {
        let minimum = Self.inspectorMinimum
        return min(max(minimum, width), max(minimum, min(650, availableWidth - workAreaReserve)))
    }

    func clampSidebar(_ width: CGFloat, stacked: Bool) -> CGFloat {
        let minimum: CGFloat = 146
        // Reserve space for a side-by-side inspector even on tabs that don't show one.
        let inspectorReserve = stacked ? 0 : Self.inspectorMinimum
        let maximum = max(minimum, min(560, availableWidth - workAreaReserve - inspectorReserve))
        return min(maximum, max(minimum, width))
    }

    func width(from current: CGFloat, draggingBy translation: CGFloat) -> CGFloat {
        clamp(current - translation)
    }
}

private struct WorkbenchPaneDivider: View {
    let label: String
    let width: CGFloat
    let growsRight: Bool
    @Binding var drag: CGFloat
    let fill: Color
    let hair: Color
    let accent: Color
    let resize: (CGFloat) -> Void
    let reset: () -> Void
    @State private var hovered = false

    var body: some View {
        let highlighted = hovered || drag != 0
        Rectangle().fill(fill)
            .overlay { Rectangle().fill(highlighted ? accent : hair).frame(width: highlighted ? 2 : 1) }
            .frame(width: ShellInspectorGeometry.divider).frame(maxHeight: .infinity)
            .overlay {
                WorkbenchPaneMouseHandle(onHover: { hovered = $0 }, onDrag: { drag = $0 }, onFinish: { translation in
                    resize(growsRight ? translation : -translation)
                    drag = 0
                }, onReset: { drag = 0; reset() })
                .accessibilityHidden(true)
            }
            .onDisappear { hovered = false; drag = 0 }
            .accessibilityElement(children: .ignore).accessibilityLabel(label)
            .accessibilityValue("\(Int(width)) 点")
            .accessibilityHint("左右拖动调整宽度，连按两次恢复默认")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: resize(24)
                case .decrement: resize(-24)
                @unknown default: break
                }
            }
            .accessibilityAction(named: Text("恢复默认宽度"), reset)
    }
}

/// Capture the mouse at the separator even while it moves across a native view.
private struct WorkbenchPaneMouseHandle: NSViewRepresentable {
    var onHover: (Bool) -> Void
    var onDrag: (CGFloat) -> Void
    var onFinish: (CGFloat) -> Void
    var onReset: () -> Void

    func makeNSView(context: Context) -> HitView { HitView() }

    func updateNSView(_ view: HitView, context: Context) {
        view.onHover = onHover
        view.onDrag = onDrag
        view.onFinish = onFinish
        view.onReset = onReset
    }

    final class HitView: NSView {
        var onHover: ((Bool) -> Void)?
        var onDrag: ((CGFloat) -> Void)?
        var onFinish: ((CGFloat) -> Void)?
        var onReset: (() -> Void)?
        private var startX: CGFloat?
        private var dragging = false
        private var tracking: NSTrackingArea?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let tracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                          owner: self, userInfo: nil)
            addTrackingArea(tracking)
            self.tracking = tracking
        }
        override func mouseEntered(with event: NSEvent) { onHover?(true) }
        override func mouseExited(with event: NSEvent) { onHover?(false) }

        override func mouseDown(with event: NSEvent) {
            dragging = false
            if event.clickCount == 2 { startX = nil; onReset?() }
            else { startX = event.locationInWindow.x }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let startX else { return }
            let translation = event.locationInWindow.x - startX
            guard dragging || abs(translation) >= 2 else { return }
            dragging = true
            onDrag?(translation)
        }

        override func mouseUp(with event: NSEvent) {
            defer { startX = nil; dragging = false }
            if dragging, let startX { onFinish?(event.locationInWindow.x - startX) }
        }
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

private struct TabPointer {
    let title: String
    let source: SessionPane
    let location: CGPoint
}

private struct TabDropHighlight: View {
    let pane: SessionPane
    let splitting: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 7)
            .fill(PanelPalette.accent.opacity(0.10))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(PanelPalette.accent, style: StrokeStyle(lineWidth: 1, dash: [5, 4])) }
            .overlay(alignment: .top) {
                Label(splitting ? "拆分到\(pane.columnTitle)" : "移到\(pane.columnTitle)", systemImage: "rectangle.split.2x1")
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(PanelPalette.ink)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(PanelPalette.selected, in: Capsule()).padding(.top, 12)
            }
            .padding(5)
    }
}

private enum SSHSetupStep: Int, CaseIterable {
    case channel, host, login

    init?(phase: LocalPhase) {
        switch phase {
        case .starting, .connecting: self = .channel
        case .checkingHost, .awaitingHost: self = .host
        case .checkingPassword, .awaitingPassword, .checkingKey, .authenticating: self = .login
        default: return nil
        }
    }

    var title: String {
        switch self {
        case .channel: "建立通道"
        case .host: "核对主机"
        case .login: "登录终端"
        }
    }
}

private struct TerminalWelcomeMark: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Circle().fill(PanelPalette.accent).frame(width: 4, height: 4)
                Circle().fill(PanelPalette.track).frame(width: 4, height: 4)
                Circle().fill(PanelPalette.track).frame(width: 4, height: 4)
                Spacer(minLength: 0)
            }.padding(.horizontal, 8).frame(height: 13)
            Rectangle().fill(PanelPalette.track).frame(height: 1)
            Image(systemName: "chevron.right").font(.system(size: 16, weight: .semibold))
                .overlay(alignment: .bottomTrailing) {
                    Rectangle().fill(PanelPalette.accent).frame(width: 10, height: 1).offset(x: 13, y: -1)
                }
                .foregroundStyle(PanelPalette.accent).padding(.leading, 13)
                .frame(maxHeight: .infinity)
        }
        .frame(width: 62, height: 52)
        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(PanelPalette.track) }
        .accessibilityHidden(true)
    }
}


private extension Color {
    init(rgb: UInt32) {
        self.init(red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255,
                  blue: Double(rgb & 255) / 255)
    }
}

private struct SavedProfileDetails: View {
    @Environment(\.workbenchToast) private var toasts
    let profile: ConnectionProfile
    let groupName: String
    let visible: Bool
    let credentialVersion: UUID
    let canConnect: Bool
    let plan: () async throws -> [ConnectionProfile]
    let checkPassword: () async throws -> Bool
    let readPassword: () async throws -> String?
    let connect: () -> Void
    let edit: () -> Void
    let forget: () -> Void
    @State private var passwordStatus: Bool?
    @State private var routeLabel: String?
    @State private var passwordMessage: String?
    @State private var revealedPassword: String?
    @State private var revealRequest: UUID?
    @State private var copyRequest: UUID?

    private struct CredentialIdentity: Equatable {
        let profile: ConnectionProfile
        let version: UUID
    }

    private var credentialIdentity: CredentialIdentity { .init(profile: profile, version: credentialVersion) }
    private let muted = Color(rgb: 0xb9b5bf)

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label { Text(profile.name) } icon: { ServerIconBadge(preset: profile.icon) }
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(Color(rgb: 0xece9ee))
            Text("已保存的连接配置").foregroundStyle(Color(rgb: 0xb9b5bf))
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                field("分组", groupName)
                field("主机", profile.host, monospaced: true)
                field("端口", String(profile.port), monospaced: true)
                field("用户名", profile.user, monospaced: true)
                field("认证方式", profile.authentication.title)
                if let routeLabel { field("路线", routeLabel) }
            }
            if profile.authentication == .password {
                credentialRow
            }
            HStack(spacing: 6) {
                WorkbenchAction("连接", primary: true, action: connect).disabled(!canConnect)
                WorkbenchAction("编辑", action: edit)
                if passwordStatus == true {
                    WorkbenchAction("移除密码", action: forget).help("移除此连接已保存的密码")
                }
            }
        }
        .onChange(of: credentialIdentity) { _, _ in resetCredential() }
        .onChange(of: visible) { _, visible in if !visible { hideSecret() } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in hideSecret() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in hideSecret() }
        .onDisappear { resetCredential() }
        .task(id: credentialIdentity) { await refreshPasswordStatus() }
        .task(id: revealRequest) { if let revealRequest { await revealPassword(revealRequest) } }
        .task(id: copyRequest) { if let copyRequest { await copyPassword(copyRequest) } }
    }

    private var credentialRow: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("密码").foregroundStyle(muted)
            if passwordStatus == true {
                HStack(spacing: 5) {
                    if let revealedPassword {
                        ScrollView(.horizontal) {
                            Text(verbatim: revealedPassword).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        }.scrollIndicators(.hidden).privacySensitive()
                    } else {
                        Text("••••••••").frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityLabel("已隐藏的密码")
                    }
                    credentialButton(revealRequest == nil ? "eye" : "eye.slash",
                                     revealRequest == nil ? "显示密码" : "隐藏密码") {
                        passwordMessage = nil
                        if revealRequest == nil { revealRequest = UUID() }
                        else { hideSecret() }
                    }
                    credentialButton("doc.on.doc", "复制密码") { copyRequest = UUID() }
                }
                .font(.system(size: 11, design: .monospaced))
                .padding(.leading, 8).padding(.trailing, 3).frame(height: 30)
                .background(Color(rgb: 0x212123), in: RoundedRectangle(cornerRadius: 5))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(Color(rgb: 0x4c4854)).allowsHitTesting(false) }
            } else if passwordMessage == nil {
                Text(passwordStatus == false ? "未保存" : "正在读取…").foregroundStyle(muted)
            }
            if let passwordMessage {
                Text(passwordMessage).foregroundStyle(muted)
            }
        }
    }

    private func credentialButton(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11)).frame(width: 24, height: 24)
        }
        .buttonStyle(WorkbenchButton(ink: Color(rgb: 0xb8a7d9)))
        .tint(Color(rgb: 0xb8a7d9)).help(title).accessibilityLabel(title)
    }

    private func refreshPasswordStatus() async {
        do {
            let route = try await plan()
            guard !Task.isCancelled else { return }
            routeLabel = route.count > 1 ? route.map(\.name).joined(separator: " → ") : nil
            guard profile.authentication == .password else { return }
            let exists = try await checkPassword()
            guard !Task.isCancelled else { return }
            passwordStatus = exists
        } catch {
            guard !Task.isCancelled else { return }
            passwordMessage = "无法读取密码记录。"
        }
    }

    private func revealPassword(_ request: UUID) async {
        let password = try? await readPassword()
        guard !Task.isCancelled, revealRequest == request else { return }
        guard let password else {
            passwordMessage = "无法解密密码。请重新登录并保存。"
            revealRequest = nil
            return
        }
        revealedPassword = password
        try? await Task.sleep(for: .seconds(30))
        guard !Task.isCancelled, revealRequest == request else { return }
        revealedPassword = nil
        revealRequest = nil
    }

    private func copyPassword(_ request: UUID) async {
        let password = try? await readPassword()
        guard !Task.isCancelled, copyRequest == request else { return }
        copyRequest = nil
        guard let password else {
            passwordMessage = "无法解密密码。请重新登录并保存。"
            return
        }
        guard SavedPasswordClipboard.copy(password) else {
            passwordMessage = "未能写入剪贴板。"
            return
        }
        passwordMessage = nil
        toasts?.show(.copied("已复制密码"))
    }

    private func hideSecret() {
        revealedPassword = nil
        revealRequest = nil
        copyRequest = nil
    }

    private func resetCredential() {
        hideSecret()
        passwordStatus = nil
        passwordMessage = nil
    }

    private func field(_ label: String, _ value: String, monospaced: Bool = false) -> some View {
        GridRow(alignment: .top) {
            Text(label).foregroundStyle(Color(rgb: 0xb9b5bf)).fixedSize()
            Text(value).font(.system(size: 11, design: monospaced ? .monospaced : .default))
                .textSelection(.enabled)
        }
    }
}

private struct PasswordEntry: View {
    let canRemember: Bool
    let message: String?
    let autoFocus: Bool
    let onFocus: () -> Void
    let cancel: () -> Void
    let submit: (String, Bool) -> Void
    @State private var password = ""
    @State private var remember = false

    private let muted = Color(rgb: 0xb9b5bf)
    private let accent = Color(rgb: 0xb8a7d9)

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            WorkbenchField(label: "SSH 密码", text: $password, placeholder: "输入 SSH 密码", secure: true,
                           autofocus: autoFocus, icon: "lock", onSubmit: send, onFocus: onFocus)
                .accessibilityIdentifier("ssh-password")

            if canRemember {
                Toggle("登录后在本机加密保存密码", isOn: $remember)
                    .toggleStyle(.checkbox).tint(accent).font(.system(size: 11)).foregroundStyle(muted)
            }
            if password.utf8.count > 4096 {
                Text("密码过长，不能发送。").foregroundStyle(Color(rgb: 0xf6a49c))
            } else if let message {
                Text(message).foregroundStyle(Color(rgb: 0xf6a49c))
            }
            WorkbenchFormActions {
                WorkbenchAction("取消连接") { password = ""; cancel() }
                WorkbenchAction("登录", primary: true, action: send).disabled(password.utf8.count > 4096)
            }
        }
        .onDisappear { password = "" }
    }

    private func send() {
        guard password.utf8.count <= 4096 else { return }
        defer { password = "" }
        submit(password, remember)
    }
}

private enum GroupEdit: Identifiable {
    case create(parent: UUID?), edit(ConnectionGroup)

    var group: ConnectionGroup? { if case let .edit(group) = self { return group }; return nil }
    var parent: UUID? {
        switch self { case let .create(parent): parent; case let .edit(group): group.parentID }
    }
    var id: String {
        switch self { case let .create(parent): "new-\(parent?.uuidString ?? "root")"; case let .edit(group): group.id.uuidString }
    }
    var title: String { group != nil ? "编辑分组" : parent == nil ? "新建分组" : "新建子分组" }
}

private struct ConnectionGroupEditor: View {
    @Environment(\.dismiss) private var dismiss
    let edit: GroupEdit
    let tree: ConnectionGroupTree
    let save: (String, UUID?, ConnectionGroup.Icon) async throws -> Void
    @State private var name: String
    @State private var parentID: UUID?
    @State private var icon: ConnectionGroup.Icon
    @State private var saving = false
    @State private var failure: String?
    private var validName: Bool { (try? ConnectionGroup.validatedName(name)) != nil }

    init(edit: GroupEdit, tree: ConnectionGroupTree, save: @escaping (String, UUID?, ConnectionGroup.Icon) async throws -> Void) {
        self.edit = edit
        self.tree = tree
        self.save = save
        _name = State(initialValue: edit.group?.name ?? "")
        _parentID = State(initialValue: edit.parent)
        _icon = State(initialValue: edit.group?.icon ?? .folder)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(edit.title).font(.system(size: 15, weight: .semibold))
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                GridRow {
                    Text("名称")
                    WorkbenchField(label: "分组名称", text: $name, placeholder: "例如：生产环境", autofocus: true, onSubmit: submit)
                }
                GridRow {
                    Text("父分组")
                    WorkbenchDropdown("父分组", selection: $parentID, choices: tree.parentChoices(for: edit.group?.id))
                }
                GridRow {
                    Text("图标")
                    WorkbenchDropdown(label: "分组图标", selection: $icon, choices: ConnectionGroup.Icon.allCases.map { ($0, $0.title) }) {
                        Image(systemName: icon.symbol).foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
                    }
                }
            }.font(.system(size: 12)).disabled(saving)
            if let failure { Text(failure).font(.system(size: 11)).foregroundStyle(Color(rgb: 0xf6a49c)) }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(saving)
                WorkbenchAction(edit.group == nil ? "新建分组" : "保存分组", primary: true,
                                shortcut: .defaultAction, action: submit)
                    .disabled(saving || !validName)
            }
        }
        .padding(16).frame(width: 340).background(Color(rgb: 0x2c2b30))
        .interactiveDismissDisabled(saving)
    }

    private func submit() {
        guard !saving, validName else { return }
        saving = true
        failure = nil
        let input = name, parent = parentID, chosenIcon = icon
        Task {
            defer { saving = false }
            do { try await save(input, parent, chosenIcon); dismiss() }
            catch { failure = error.localizedDescription }
        }
    }
}

private struct NewWorkbenchConnection: View {
    private enum Kind: Hashable {
        case standard(WorkbenchConnectionKind), vectorDB, rdp, service(ServiceKind)
        static let all = WorkbenchConnectionKind.allCases.map(Self.standard) + [.vectorDB, .rdp] + ServiceKind.allCases.map(Self.service)
        var title: String {
            switch self {
            case let .standard(type): type.title
            case .vectorDB: "向量数据库"
            case .rdp: ConnectionFilter.rdp.title
            case let .service(kind): kind.title
            }
        }
        var symbol: String {
            switch self {
            case let .standard(type): type.symbol
            case .vectorDB: "cube.transparent"
            case .rdp: ConnectionFilter.rdp.symbol
            case let .service(kind): kind.symbol
            }
        }
        var caption: String {
            switch self {
            case let .standard(type): type.caption
            case .vectorDB: "连接 Milvus / Qdrant / Weaviate / pgvector / Elasticsearch，浏览并检索向量"
            case .rdp: "查看和操控远程 Windows 桌面"
            case let .service(kind): kind.caption
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var kind: Kind?
    let ssh: ProfileDraft
    let profiles: [ConnectionProfile]
    let groups: [ConnectionGroup]
    let save: (ConnectionProfile, ConnectionCredential?) async throws -> Void
    let saveRDP: (RDPProfile) async throws -> Void
    let store: ProfileStore
    let saveService: (ServiceProfile, ServiceProfile?, ProfileStore.ServicePasswordChange) async throws -> Void
    let didSaveDatabase: @MainActor (JDBCProfile) -> Void
    let didSaveVectorDB: @MainActor (VectorDBProfile) -> Void

    var body: some View {
        switch kind {
        case .standard(.ssh)?:
            ProfileEditor(draft: ssh, profiles: profiles, groups: groups, save: save, chooseKind: { kind = nil })
        case .rdp?:
            RDPProfileEditor(group: ssh.groupID, groups: groups, save: saveRDP, chooseKind: { kind = nil })
        case let .service(service)?:
            ServiceProfileEditor(kind: service, group: ssh.groupID, groups: groups, store: store,
                                 save: saveService, chooseKind: { kind = nil })
        case .standard(.database)?:
            JDBCConnectionDialog(initial: nil, group: ssh.groupID, groups: groups, didSave: didSaveDatabase, chooseKind: { kind = nil })
        case .vectorDB?:
            VectorDBConnectionDialog(initial: nil, group: ssh.groupID, groups: groups, didSave: didSaveVectorDB, chooseKind: { kind = nil })
        case nil:
            VStack(alignment: .leading, spacing: 11) {
                Text("新建连接").font(.system(size: 15, weight: .semibold))
                Text("选择要连接的类型。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                ForEach(Kind.all, id: \.self) { type in
                    Button { kind = type } label: {
                        HStack(spacing: 10) {
                            Image(systemName: type.symbol).font(.system(size: 16)).frame(width: 22)
                                .foregroundStyle(PanelPalette.accent)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(type.title).font(.system(size: 13, weight: .semibold))
                                Text(type.caption).font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(PanelPalette.accent)
                        }.padding(9)
                    }.buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: PanelPalette.listing))
                }
                WorkbenchFormActions { WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() } }
            }.padding(16).frame(width: 440).background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        }
    }
}

private struct RDPProfileEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.workbenchToast) private var toasts
    let groups: [ConnectionGroup]
    let store: ProfileStore?
    let passwordDidChange: (@MainActor () async -> Void)?
    let save: (RDPProfile) async throws -> Void
    let chooseKind: (@MainActor @Sendable () -> Void)?
    private let initial: RDPProfile?
    @State private var name: String
    @State private var host: String
    @State private var port: String
    @State private var user: String
    @State private var domain: String
    @State private var groupID: UUID?
    @State private var icon: ServerIconPreset
    @State private var caPEM: String?
    @State private var strictCA: Bool
    @State private var advanced: Bool
    @State private var choosingCA = false
    @State private var readingCA = false
    @State private var saving = false
    @State private var hasSavedPassword = false
    @State private var confirmPasswordRemoval = false
    @State private var passwordWorking = false
    @State private var failure: String?
    private var working: Bool { saving || readingCA || passwordWorking }

    init(initial: RDPProfile? = nil, group: UUID? = nil, groups: [ConnectionGroup],
         store: ProfileStore? = nil, passwordDidChange: (@MainActor () async -> Void)? = nil,
         save: @escaping (RDPProfile) async throws -> Void, chooseKind: (@MainActor @Sendable () -> Void)? = nil) {
        self.initial = initial
        self.groups = groups
        self.store = store
        self.passwordDidChange = passwordDidChange
        self.save = save
        self.chooseKind = chooseKind
        let groupID = initial?.groupID ?? group
        _name = State(initialValue: initial?.name ?? "")
        _host = State(initialValue: initial?.host ?? "")
        _port = State(initialValue: String(initial?.port ?? RDPProfile.defaultPort))
        _user = State(initialValue: initial?.user ?? "")
        _domain = State(initialValue: initial?.domain ?? "")
        _groupID = State(initialValue: groupID.flatMap { id in groups.contains { $0.id == id } ? id : nil })
        _icon = State(initialValue: initial?.icon ?? .desktop)
        _caPEM = State(initialValue: initial?.caPEM)
        let strictCA = initial?.trustMode == .strictCA
        _strictCA = State(initialValue: strictCA)
        _advanced = State(initialValue: strictCA)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: ConnectionFilter.rdp.symbol).foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
                Text(initial == nil ? "新建远程桌面连接" : "编辑远程桌面连接").font(.system(size: 15, weight: .semibold))
                Spacer()
                if let chooseKind { WorkbenchAction("更换连接类型", compact: true, action: chooseKind).disabled(working) }
            }
            Text(initial == nil ? "可在首次成功登录后加密保存密码。" : "更改将在下次连接时生效。修改主机、端口、用户名或域会移除已保存的密码。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted).fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                GridRow {
                    Text("名称")
                    WorkbenchField(label: "名称", text: $name, placeholder: "例如：办公室电脑", autofocus: true)
                }
                GridRow {
                    Text("分组")
                    WorkbenchDropdown("分组", selection: $groupID, choices: ConnectionGroupTree(groups).choices)
                }
                GridRow {
                    Text("图标")
                    ServerIconPicker(selection: $icon)
                }
                GridRow {
                    Text("主机")
                    WorkbenchField(label: "主机", text: $host, placeholder: "DNS 名称、IPv4 或 IPv6")
                }
                GridRow {
                    Text("端口")
                    WorkbenchField(label: "端口", text: $port, placeholder: String(RDPProfile.defaultPort))
                }
                GridRow {
                    Text("用户名")
                    WorkbenchField(label: "用户名", text: $user, placeholder: "用户名、域\\用户名或用户名@域")
                }
                GridRow {
                    Text("域")
                    WorkbenchField(label: "域", text: $domain, placeholder: "可选；用户名已包含域时留空")
                }
            }.font(.system(size: 12)).disabled(working)
            if initial != nil, hasSavedPassword {
                HStack(spacing: 8) {
                    WorkbenchAction("复制已保存密码", compact: true, action: copyPassword)
                    WorkbenchAction("移除密码…", compact: true) { confirmPasswordRemoval = true }
                }.disabled(working)
            }
            DisclosureGroup(isExpanded: $advanced) {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("严格 CA 验证", isOn: $strictCA).font(.system(size: 12))
                    Text(strictCA
                         ? "验证证书链、有效期和主机名/IP。仅在使用私有 CA 时需要导入 CA 证书。"
                         : "首次连接或证书变化时，手动核对 SHA-256 指纹。已确认的证书无需安装 CA。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    if strictCA {
                        HStack(spacing: 8) {
                            WorkbenchAction(caPEM == nil ? "选择 CA 证书…" : "更换 CA 证书…", compact: true) { choosingCA = true }
                            if caPEM != nil {
                                WorkbenchAction("移除", compact: true) { caPEM = nil; failure = nil }
                            }
                            Spacer(minLength: 0)
                            Text(readingCA ? "正在读取证书…" : caPEM == nil ? "未添加私有 CA" : "已添加 1 张私有 CA 证书")
                                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                        }
                    }
                }.padding(.top, 7).disabled(working)
            } label: {
                Label("服务器证书设置", systemImage: "checkmark.shield")
                    .font(.system(size: 12, weight: .medium))
            }
            if let failure {
                Text(failure).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(working)
                WorkbenchAction("保存连接", primary: true, shortcut: .defaultAction, action: submit).disabled(working)
            }
        }
        .padding(16).frame(width: 440).background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .interactiveDismissDisabled(working)
        .fileImporter(isPresented: $choosingCA, allowedContentTypes: [.item], onCompletion: loadCA)
        .task {
            if let initial, let store { hasSavedPassword = (try? await store.hasRDPPassword(for: initial)) == true }
        }
        .alert("移除已保存的远程桌面密码？", isPresented: $confirmPasswordRemoval) {
            Button("移除密码", role: .destructive, action: removePassword)
            Button("取消", role: .cancel) {}
        } message: {
            Text("下次连接时需要重新输入密码。")
        }
        .onChange(of: groups.map(\.id)) { _, ids in
            if let groupID, !ids.contains(groupID) { self.groupID = nil }
        }
    }

    private func copyPassword() {
        guard let initial, let store, !working else { return }
        passwordWorking = true
        failure = nil
        Task {
            defer { passwordWorking = false }
            do {
                guard let password = try await store.readRDPPassword(for: initial) else {
                    hasSavedPassword = false
                    failure = "这条连接没有可复制的已保存密码。"
                    return
                }
                guard SavedPasswordClipboard.copy(password) else { failure = "未能写入剪贴板。"; return }
                toasts?.show(.copied("已复制密码"))
            } catch { failure = "无法读取已保存的远程桌面密码。" }
        }
    }

    private func removePassword() {
        guard let initial, let store, !working else { return }
        passwordWorking = true
        failure = nil
        Task {
            defer { passwordWorking = false }
            do {
                try await store.removeRDPPassword(for: initial)
                hasSavedPassword = false
                await passwordDidChange?()
            } catch { failure = "无法移除已保存的远程桌面密码。" }
        }
    }

    private func loadCA(_ result: Result<URL, Error>) {
        guard case let .success(url) = result else { failure = "无法打开所选证书。"; return }
        readingCA = true
        failure = nil
        Task {
            defer { readingCA = false }
            do { caPEM = try await Task.detached(priority: .userInitiated) { try RDPPrivateCA.read(url) }.value }
            catch let validation as ProfileValidation { failure = validation.message }
            catch { failure = "无法读取所选证书。请确认文件可读。" }
        }
    }

    private func submit() {
        guard !working, !choosingCA else { return }
        let portText = port.trimmingCharacters(in: .whitespaces)
        guard !portText.isEmpty, portText.utf8.allSatisfy({ (48...57).contains($0) }), let number = UInt16(portText), number > 0 else {
            failure = "端口必须是 1 到 65535 的整数。"
            return
        }
        let profile = RDPProfile(id: initial?.id ?? UUID(), name: name, host: host, port: number, user: user,
                                 domain: domain, groupID: groupID, caPEM: strictCA ? caPEM : nil,
                                 trustMode: strictCA ? .strictCA : .fingerprint, icon: icon)
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do { try await save(profile); dismiss() }
            catch { failure = error.localizedDescription }
        }
    }
}

private struct ProfileEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: ProfileDraft
    let profiles: [ConnectionProfile]
    let groups: [ConnectionGroup]
    let save: (ConnectionProfile, ConnectionCredential?) async throws -> Void
    var chooseKind: (() -> Void)? = nil
    @State private var saving = false
    @State private var failure: String?
    @State private var password = ""
    @State private var passphrase = ""
    @State private var keyFile: URL?
    @State private var choosingKey = false

    private var jumpChoices: [(UUID?, String)] {
        [(nil, "无 · 直连")] + profiles.filter { $0.id != draft.id && $0.authentication.isSupported }
            .sorted { $0.name < $1.name }.map { (Optional($0.id), "\($0.name) · \($0.address)") }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(draft.editing ? "编辑连接" : "新建 SSH 连接").font(.system(size: 15, weight: .semibold))
                Spacer()
                if let chooseKind { WorkbenchAction("更换连接类型", compact: true, action: chooseKind).disabled(saving) }
            }
            Text("连接配置和加密凭据仅保存在此 Mac。保存时不会连接服务器。")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                GridRow {
                    Text("名称")
                    WorkbenchField(label: "名称", text: $draft.name, placeholder: "例如：开发服务器", autofocus: true)
                }
                GridRow {
                    Text("分组")
                    WorkbenchDropdown("分组", selection: $draft.groupID, choices: ConnectionGroupTree(groups).choices)
                }
                GridRow {
                    Text("图标")
                    ServerIconPicker(selection: $draft.icon)
                }
                GridRow {
                    Text("主机")
                    WorkbenchField(label: "主机", text: $draft.host, placeholder: "DNS 名称、IPv4 或 IPv6")
                }
                GridRow {
                    Text("端口")
                    WorkbenchField(label: "端口", text: $draft.port, placeholder: "22")
                }
                GridRow {
                    Text("用户名")
                    WorkbenchField(label: "用户名", text: $draft.user, placeholder: "SSH 用户名")
                }
                GridRow {
                    Text("SSH 跳板")
                    WorkbenchDropdown("SSH 跳板", selection: $draft.jumpID, choices: jumpChoices)
                }
                GridRow {
                    Text("认证方式")
                    WorkbenchDropdown("认证方式", selection: $draft.authentication,
                                      choices: ConnectionProfile.Authentication.allCases.filter(\.isSupported).map { ($0, $0.title) })
                }
                if draft.authentication == .password {
                    GridRow {
                        Text("密码")
                        WorkbenchField(label: "密码", text: $password,
                                       placeholder: draft.editing ? "留空则不更改密码" : "可留空，连接时再输入", secure: true)
                    }
                } else if draft.authentication == .key {
                    GridRow {
                        Text("私钥文件")
                        HStack(spacing: 8) {
                            WorkbenchAction(keyFile == nil ? "选择文件…" : "更换文件…", compact: true) { choosingKey = true }
                            Text(verbatim: keyFile?.lastPathComponent ?? (draft.editing ? "未选择替换文件" : "未选择"))
                                .foregroundStyle(keyFile == nil ? PanelPalette.muted : PanelPalette.ink)
                                .lineLimit(1).truncationMode(.middle).help(keyFile?.lastPathComponent ?? "OpenSSH 私钥文件")
                            Spacer(minLength: 0)
                        }.frame(minHeight: 28)
                    }
                    if keyFile != nil {
                        GridRow {
                            Text("私钥口令")
                            WorkbenchField(label: "私钥口令", text: $passphrase,
                                           placeholder: "仅在私钥有口令时填写", secure: true)
                        }
                    }
                    Text("支持 OpenSSH 格式的 Ed25519、ECDSA 私钥。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
            }.font(.system(size: 12)).disabled(saving)
            if let failure { Text(failure).font(.system(size: 11)).foregroundStyle(Color(rgb: 0xf6a49c)) }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(saving)
                WorkbenchAction("保存连接", primary: true, shortcut: .defaultAction, action: submit).disabled(saving)
            }
        }
        .padding(16).frame(width: 440).background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink).interactiveDismissDisabled(saving)
        .fileImporter(isPresented: $choosingKey, allowedContentTypes: [.item]) { result in
            switch result {
            case let .success(url):
                keyFile = url
                passphrase = ""
                failure = nil
            case .failure:
                failure = "无法打开所选私钥文件。"
            }
        }
        .onChange(of: draft.authentication) {
            password = ""
            keyFile = nil
            passphrase = ""
            failure = nil
        }
    }

    private func submit() {
        guard !saving, !choosingKey else { return }
        do {
            let profile = try draft.validated()
            guard profile.authentication.isSupported else { throw ProfileValidation(message: "请选择密码或私钥文件认证。") }
            let password = password
            let passphrase = passphrase
            let keyFile = keyFile
            guard profile.authentication != .password || password.utf8.count <= 4096 else {
                throw ProfileValidation(message: "密码不能超过 4096 字节。")
            }
            saving = true
            failure = nil
            Task {
                defer { saving = false }
                do {
                    let credential: ConnectionCredential?
                    if profile.authentication == .password {
                        credential = password.isEmpty ? nil : .password(password)
                    } else if let keyFile {
                        credential = try await Task.detached(priority: .userInitiated) {
                            let key = try PrivateKeyCredential.readFile(keyFile, passphrase: passphrase)
                            try CoreBridge.validatePrivateKey(key.key, passphrase: key.passphrase)
                            return ConnectionCredential.privateKey(key)
                        }.value
                    } else {
                        credential = nil // The model accepts this only if the same endpoint already has a key.
                    }
                    try await save(profile, credential)
                    self.password = ""
                    self.passphrase = ""
                    dismiss()
                } catch { failure = error.localizedDescription }
            }
        } catch { failure = error.localizedDescription }
    }
}
