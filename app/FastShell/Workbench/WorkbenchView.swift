import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkbenchUI

struct WorkbenchView: View {
    @ObservedObject var model: WorkspaceModel
    let windowID: UUID
    @ObservedObject var content: WorkbenchContentRouter
    @ObservedObject var connections: WorkbenchWindowConnections
    @EnvironmentObject var databases: DatabaseWorkbenchModel
    @EnvironmentObject var vectorDBs: VectorDBWorkbenchModel
    @Environment(\.openWindow) var openWindow
    @Environment(\.locale) private var interfaceLocale

    func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: interfaceLocale)
    }

    @State var connectionFilter: Set<ConnectionFilter> = []
    @State var driverCategory = DriverCategory.database
    @State var databaseEdit: JDBCProfile?
    @State var databaseReset: DatabaseResetRequest?
    @State var databaseRemoval: JDBCProfile?
    @State var collapsedDatabaseTrees: Set<UUID> = []
    @State var vectorDBEdit: VectorDBProfile?
    @State var vectorDBRemoval: VectorDBProfile?
    @State var collapsedVectorDBTrees: Set<UUID> = []
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @State var sidebarOpen = true
    @State var inspectorOpen = true
    @AppStorage("workbench.terminal.toolsEnabled") var terminalToolsEnabled = true
    @AppStorage("workbench.terminal.sftpEnabled") var terminalSFTPEnabled = true
    @State private var shellInspectorWidth: CGFloat?
    @State private var sidebarWidth: CGFloat?
    @State private var databaseInspectorWidth: CGFloat?
    @State private var sidebarResizeDrag: CGFloat = 0
    @State private var inspectorDrag: CGFloat = 0
    @State var panels = SessionPanelCache()
    var toasts: WorkbenchToastCenter { content.toasts }
    @State private var historyToasts = WorkbenchToastCenter()
    @State var forwarding = false
    @State var dockerInspectorSession: UInt64?
    // Local tabs belong to this window; saved connection groups share their live state.
    @State var localGroupOpen = false
    @State var profiles: [ConnectionProfile] = []
    @State var serviceProfiles: [ServiceProfile] = []
    @State var externalProfiles: [ExternalConnectionProfile] = []
    @State var externalEdit: ExternalConnectionProfile?
    @State var externalRemoval: ExternalConnectionProfile?
    @State var externalCatalogFailure: String?
    @State var nativeDesktops: [UUID: NativeDesktopSession] = [:]
    @State var nativeConnecting: Set<UUID> = []
    var serviceTabs: [UUID: ServiceWorkbenchTab] { content.services.tabs }
    @State var serviceEdit: ServiceProfile?
    @State var serviceRemoval: ServiceProfile?
    @State var serviceCatalogFailure: String?
    @State var rdpProfiles: [RDPProfile] = []
    @State var rdpCatalogFailure: String?
    @State var rdpEdit: RDPProfile?
    @State var rdpRemoval: RDPProfile?
    @State var groups: [ConnectionGroup] = []
    @State var sidebarDrag: SidebarMoveDrag?
    @State var groupEdit: GroupEdit?
    @State var groupDelete: ConnectionGroup?
    @State var profileReady = false
    @State var busy = false
    @State var catalogRefreshPending = false
    @State var storageFailure: String?
    @State var paletteOpen = false
    @State var migrationOpen = false
    @State var workspacesOpen = false
    @State var transfersOpen = false
    @State var transferSheetSize = CGSize(width: 930, height: 610)
    @State var previousOutput: SessionTab?
    @State var query = ""
    @State var draft: ProfileDraft?
    @State var pendingDraft: ProfileDraft?
    @State var pendingConnection: SavedConnection?
    @State var removeCandidate: ConnectionProfile?
    @State var previewedProfileID: UUID?
    @State var inspectedHop: (session: UInt64, index: Int)?
    @State var forgetCandidate: ConnectionProfile?
    @State var credentialFailure: String?
    @State var reconnectCandidate: UInt64?
    @State var tabCloseRequest: TabCloseRequest?
    @State var splitFraction: CGFloat = 0.5
    @State var dividerHovered = false
    @State var rowSplitFraction: CGFloat = 0.5
    @State var rowDividerHovered = false
    @State var terminalToolsOpen = false
    @State private var terminalToolSession: UInt64?
    @State var consoleBounds = CGRect.zero
    @GestureState var tabPointer: TabPointer?
    @FocusState var focusedProfileID: UUID?
    @FocusState var focusedRDPProfileID: UUID?
    var store: ProfileStore { model.store }
    var tabs: [SessionTab] { model.tabs(in: windowID) }
    var layout: SessionLayout { model.layout(in: windowID) }
    var activePage: WorkbenchContent { layout.selectedContent }
    var selectedID: UInt64? { layout.selectedID }
    var selected: SessionTab? { model.selected(in: windowID) }
    var canUseTerminalTools: Bool { activePage == .terminal && selected?.isConnectedRemoteTerminal == true }
    var showsTerminalToolsDrawer: Bool { terminalToolsOpen && canUseTerminalTools }

    let surface = PanelPalette.surface
    let raised = PanelPalette.raised, ink = PanelPalette.ink
    let muted = PanelPalette.muted, dim = PanelPalette.dim
    let hair = PanelPalette.track, accent = PanelPalette.accent
    let copper = PanelPalette.copper, good = PanelPalette.good

    init(model: WorkspaceModel, windowID: UUID, content: WorkbenchContentRouter, connections: WorkbenchWindowConnections) {
        self.model = model
        self.windowID = windowID
        self.content = content
        self.connections = connections
    }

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
                Button(request.reconnect ? localized("重新连接") : localized("断开连接"), role: .destructive) { resetDatabase(request) }
                Button("取消", role: .cancel) { }
            } message: { _ in
                Text("会关闭此连接的表格和 SQL 标签页。未保存的 SQL 和未提交的事务不会保留。")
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
            let database = activePage.isDatabase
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
                            WorkbenchPaneDivider(label: localized("连接列表分隔线"), width: left, growsRight: true, drag: $sidebarResizeDrag,
                                                 fill: surface, hair: hair, accent: accent, resize: { delta in
                                sidebarWidth = leftLimits.clampSidebar(restingLeft + delta, stacked: stacked)
                            }, reset: { sidebarWidth = nil })
                        } else { separator }
                    }
                    if stacked {
                        ScrollView {
                            VStack(spacing: 0) {
                                commandWorkspace.frame(height: max(380, geometry.size.height - 72))
                                VStack(spacing: 0) {
                                    rule
                                    workInspector.frame(height: 460)
                                }
                                .frame(height: showsInspector ? 461 : 0, alignment: .top)
                                .clipped().allowsHitTesting(showsInspector).accessibilityHidden(!showsInspector)
                            }
                        }
                    } else {
                        commandWorkspace.frame(maxWidth: .infinity, maxHeight: .infinity)
                        drawer(width: drawerWidth, open: showsInspector, alignment: .leading) {
                            if canResizeRight && showsInspector {
                                WorkbenchPaneDivider(label: localized("右栏分隔线"), width: drawerWidth, growsRight: false, drag: $inspectorDrag,
                                                     fill: surface, hair: hair, accent: accent, resize: { delta in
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
            if let tabPointer, let target = tabDestination(at: tabPointer.location, from: tabPointer.source) {
                Label(tabPointer.title, systemImage: target.createsGrid || layout.isGrid ? "rectangle.split.2x2" : "rectangle.split.2x1")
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
        .modifier(WorkbenchToastHost(center: toasts))
    }

    private var commandWorkspace: some View {
        GeometryReader { geometry in
            let drawerOpen = showsTerminalToolsDrawer
            VStack(spacing: 0) {
                workArea.frame(maxWidth: .infinity, maxHeight: .infinity)
                // The drawer has its own viewport; the terminal above remains visible and usable.
                TerminalOperations(model: model, windowID: windowID,
                    sessionID: activePage == .terminal ? selectedID : nil, recordingSession: terminalToolSession,
                    isOpen: drawerOpen, close: toggleTerminalTools)
                    .frame(height: drawerOpen ? min(270, max(132, geometry.size.height * 0.45)) : 0, alignment: .bottom)
                    .clipped().opacity(drawerOpen ? 1 : 0)
                    .disabled(!drawerOpen).allowsHitTesting(drawerOpen).accessibilityHidden(!drawerOpen)
            }
        }
    }

    func toggleTerminalTools() {
        if showsTerminalToolsDrawer {
            withAnimation(WorkbenchMotion.panel(reduceMotion: reduceMotion)) { terminalToolsOpen = false }
            terminalToolSession = nil
            refreshTerminalFocus()
        } else if canUseTerminalTools {
            openTerminalTools()
        }
    }

    func openTerminalTools(recording: UInt64? = nil) {
        if let recording {
            guard tabs.contains(where: { $0.id == recording && $0.isConnectedRemoteTerminal }) else { return }
            activate(recording)
        } else {
            guard canUseTerminalTools else { return }
        }
        terminalToolSession = recording
        withAnimation(WorkbenchMotion.panel(reduceMotion: reduceMotion)) { terminalToolsOpen = true }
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
    }

    var shell: some View {
        shellLifecycle
        .onChange(of: activePage) { _, page in
            if page == .terminal { refreshTerminalFocus() }
            else {
                focusedProfileID = nil
                terminalToolsOpen = false
                terminalToolSession = nil
            }
            focusedRDPProfileID = nil
        }
        .onChange(of: canUseTerminalTools) { _, allowed in
            if !allowed && terminalToolsOpen {
                terminalToolsOpen = false
                terminalToolSession = nil
            }
        }
        .onChange(of: layout.isSplit) { _, _ in splitFraction = 0.5 }
        .onChange(of: layout.isGrid) { _, _ in rowSplitFraction = 0.5 }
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
        .focusedSceneValue(\.terminalToolsAction, { (action: TerminalToolsAction) in
            switch action {
            case .tools: toggleTerminalTools()
            case .newConnection:
                if profileReady && !busy && draft == nil && externalEdit == nil { draft = ProfileDraft() }
            }
        })
        .sheet(item: $externalEdit, onDismiss: refreshTerminalFocus) { profile in
            ExternalConnectionEditor(kind: profile.kind, original: profile, sshProfiles: profiles, groups: groups, store: store, save: saveExternal)
        }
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
                                       store: store, saveService: saveService, saveExternal: saveExternal,
                                       didSaveDatabase: finishDatabaseEdit, didSaveVectorDB: finishVectorDBEdit)
            }
        }
        .sheet(item: $rdpEdit, onDismiss: refreshTerminalFocus) { profile in
            RDPProfileEditor(initial: profile, groups: groups, store: store,
                             passwordDidChange: { await model.refreshRDPPasswordStatus(profile.id) }, save: saveRDP)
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
        .alert("删除已保存的连接？", isPresented: Binding(get: { externalRemoval != nil }, set: { if !$0 { externalRemoval = nil } }),
               presenting: externalRemoval) { profile in
            Button("删除", role: .destructive) { Task { await removeExternal(profile) } }
            Button("取消", role: .cancel) {}
        } message: { profile in
            Text("删除「\(profile.name)」的本地配置和加密密码，不会删除远程数据或关闭已打开的会话。")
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

    var rule: some View { Rectangle().fill(hair).frame(height: 1).accessibilityHidden(true) }
    var separator: some View { Rectangle().fill(hair).frame(width: 1).accessibilityHidden(true) }

    private func drawer<Content: View>(width: CGFloat, open: Bool, alignment: Alignment,
                                        @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 0, content: content).frame(width: width)
            .frame(width: open ? width : 0, alignment: alignment)
            .clipped().allowsHitTesting(open).accessibilityHidden(!open)
    }
    private var statusBar: some View {
        HStack(spacing: 7) {
            switch activePage {
            case .terminal: terminalStatus
            case let .database(id):
                if let session = connections.databases[id] {
                    Circle().fill(session.connected ? good : dim).frame(width: 6, height: 6).accessibilityHidden(true)
                    Text(session.operation ?? (session.connected ? "已连接" : "未连接")).lineLimit(1)
                    if let profile = session.profile { Text(verbatim: profile.engine.title).lineLimit(1) }
                    if let title = session.databaseTitle { Text(verbatim: title).lineLimit(1) }
                }
            case let .vectorDB(id):
                if let session = connections.vectors[id] {
                    Circle().fill(session.connected ? good : dim).frame(width: 6, height: 6).accessibilityHidden(true)
                    Text(session.operation ?? (session.connected ? "已连接" : "未连接")).lineLimit(1)
                    if let profile = session.profile { Text(verbatim: profile.engine.title).lineLimit(1) }
                    if let title = session.databaseTitle { Text(verbatim: title).lineLimit(1) }
                }
            case let .rdp(id):
                if let session = connections.rdp[id] {
                    Image(systemName: ConnectionFilter.rdp.symbol).foregroundStyle(accent).accessibilityHidden(true)
                    Text(session.phase.captionResource).lineLimit(1)
                    if let profile = session.profile {
                        Text(verbatim: profile.address).font(.system(size: 10, design: .monospaced)).lineLimit(1)
                    }
                }
            case let .vnc(id):
                if let desktop = nativeDesktops[id] {
                    Image(systemName: "display").foregroundStyle(accent).accessibilityHidden(true)
                    Text(verbatim: "VNC / \(desktop.profile.address)").lineLimit(1)
                }
            case let .service(id):
                if let tab = serviceTabs[id] {
                    Image(systemName: tab.profile.kind.symbol).foregroundStyle(accent).accessibilityHidden(true)
                    Text(tab.profile.kind.title).lineLimit(1)
                    Text(verbatim: tab.profile.address).font(.system(size: 10, design: .monospaced)).lineLimit(1)
                }
            case let .api(id):
                Image(systemName: "bolt.horizontal.circle").foregroundStyle(accent).accessibilityHidden(true)
                Text(content.apiTabs.tabs[id]?.running == true ? localized("API · 请求进行中") : localized("API 工作台")).lineLimit(1)
            case .drivers: Text(databases.installing.map { localized("正在处理 \($0)") } ?? localized("插件管理")).lineLimit(1)
            }
            Spacer(minLength: 4)
            if let recording = tabs.first(where: { $0.surface.recordingStatus.isRecording }) {
                Button {
                    openTerminalTools(recording: recording.id)
                } label: {
                    Label("终端录制", systemImage: "record.circle").lineLimit(1)
                }.buttonStyle(.plain).foregroundStyle(PanelPalette.warning)
            }
            separator.frame(height: 12)
            Text("FastShell").font(.system(size: 10)).foregroundStyle(accent)
        }
        .font(.system(size: 11)).foregroundStyle(muted).padding(.horizontal, 9).frame(height: 28)
        .background(PanelPalette.toolbar).accessibilityLabel("会话状态")
    }

    @ViewBuilder private var terminalStatus: some View {
            phaseMark(selected?.phase)
            let caption = selected.map { $0.profile != nil && $0.phase == .active ? localized("已连接") : $0.phase.caption }
            Text(model.notice(in: windowID) ?? caption ?? localized("无活动会话")).lineLimit(1)
            if let selected {
                let endpoint = selected.profile?.address ?? (selected.externalProfile?.address ?? localized("此 Mac"))
                Text("\(endpoint) / UTF-8").font(.system(size: 10, design: .monospaced)).lineLimit(1)
            }
    }
    func iconButton(_ symbol: String, _ title: String, size: CGFloat = 27, active: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size > 24 ? 14 : 11)).frame(width: size, height: size)
        }
        .buttonStyle(WorkbenchButton(ink: active ? accent : muted, fill: active ? PanelPalette.selected : .clear))
        .accessibilityLabel(title).accessibilityAddTraits(active ? .isSelected : []).help(title)
    }

    func actionButton(_ title: String, primary: Bool = false, action: @escaping () -> Void) -> some View {
        WorkbenchAction(verbatim: title, primary: primary, action: action)
    }

    func phaseMark(_ phase: LocalPhase?) -> some View {
        Circle().fill(phase?.allowsInput == true ? good : dim).frame(width: 6, height: 6).accessibilityHidden(true)
    }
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
