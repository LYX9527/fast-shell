import AppKit
import Darwin
import FastShellCore
import Observation
import SwiftUI
import WorkbenchUI

func workbenchSheetSize(for host: CGSize, minimum: CGSize, maximum: CGSize) -> CGSize {
    CGSize(width: min(maximum.width, max(minimum.width, host.width - 32)),
           height: min(maximum.height, max(minimum.height, host.height - 36)))
}

@MainActor
struct RemoteFilesPanel: View {
    @ObservedObject var model: WorkspaceModel
    let session: UInt64
    let hostName: String
    let profileID: UUID
    let visible: Bool
    let browser: RemoteFilesSession
    let terminalReport: TerminalDirectoryReport?
    let terminalDirectory: @MainActor () -> String?
    let trackTerminalPrompt: @MainActor (Bool) -> Void

    @Environment(\.workbenchToast) private var windowToasts
    @State var expandedToasts = WorkbenchToastCenter()
    var toasts: WorkbenchToastCenter? { expanded ? expandedToasts : windowToasts }
    @State var deleteAlert: NSAlert?
    @State private var appeared = false
    @State var edit: NameEdit?
    @State var chmodEntry: RemoteEntry?
    @State var name = ""
    @State var enteringPath = false
    @State var manualPath = ""
    @State var chooser: NSOpenPanel?
    @State var window = PanelWindow()
    @State var expandedWindow = PanelWindow()
    @State var expanded = false
    @State var expandedSize = CGSize(width: 940, height: 580)
    @State var remoteFilter = ""
    @AppStorage("workbench.sftp.hideHiddenFiles") var hidesHiddenFiles = false
    @State var enteringExplicitPath = false
    @State var pendingDrop: UUID?
    @State private var followAnchorHovered = false
    @State private var expandedFollowAnchorHovered = false
    @State private var logStreamPath: String?

    var directory: RemoteDirectory? { browser.directory }
    var work: FileWork? { browser.work }
    var cancelling: Bool { browser.cancelling }
    var reloading: Bool { browser.reloading }
    var needsRefresh: Bool { browser.needsRefresh }
    var local: LocalSFTPBrowser { browser.local }
    var clipboard: SFTPRemoteClipboard? {
        get { browser.clipboard }
        nonmutating set { browser.clipboard = newValue }
    }
    var selection: SFTPSelection {
        get { browser.selection }
        nonmutating set { browser.selection = newValue }
    }
    var feedback: FileFeedback? {
        get { browser.feedback }
        nonmutating set { browser.feedback = newValue }
    }
    var transferStatus: FileTransferStatus? {
        get { browser.transferStatus }
        nonmutating set { browser.transferStatus = newValue }
    }

    var activeWindow: NSWindow? { expanded ? expandedWindow.value : window.value }
    var connected: Bool { model.hasRemoteSession(session) }
    var available: Bool { appeared && visible && connected }
    var idle: Bool { available && work == nil && edit == nil && chmodEntry == nil && !enteringPath && chooser == nil && deleteAlert == nil }
    var transferActive: Bool { model.transfers.activeSessions.contains(session) }
    var fileIdle: Bool { idle && !transferActive }
    var canSelectFiles: Bool { idle && directory != nil && !needsRefresh }
    var canMutate: Bool { fileIdle && canSelectFiles }
    var visibleRemoteEntries: [RemoteEntry] { directory?.visibleEntries(hidingHidden: hidesHiddenFiles) ?? [] }
    var selectedFiles: [RemoteEntry] {
        visibleRemoteEntries.filter { $0.kind == .file && selection.contains($0.id) }
    }
    var clipboardForSession: SFTPRemoteClipboard? { clipboard?.session == session ? clipboard : nil }
    var canPaste: Bool { directory.map { canPaste(in: $0.path) } == true }

    func canPaste(in path: String) -> Bool {
        canMutate && clipboardForSession?.canPaste(in: path, session: session) == true
    }
    static func canBrowse(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        if trimmed == "~" || (trimmed.hasPrefix("~/") && RemoteEntry.isSafeText(String(trimmed.dropFirst(1)))) {
            return true
        }
        return path.utf8.first == 47 && RemoteEntry.isSafeText(path)
    }

    func resolveBrowseTarget(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespaces)
        if trimmed == "~" {
            return browser.remoteHomeDirectory ?? ""
        }
        if trimmed.hasPrefix("~/") {
            let suffix = String(trimmed.dropFirst(2))
            if let home = browser.remoteHomeDirectory, !home.isEmpty {
                return home == "/" ? "/\(suffix)" : "\(home)/\(suffix)"
            }
            return suffix
        }
        return rawPath
    }

    var followsTerminal: Binding<Bool> {
        Binding(get: { browser.followsTerminal }, set: { browser.followsTerminal = $0 })
    }

    func terminalDirectoryControl(inExpanded: Bool = false) -> some View {
        TerminalDirectoryControl(canJump: fileIdle, following: followsTerminal, jump: jumpToTerminalDirectory) { inside in
            if inExpanded { expandedFollowAnchorHovered = inside }
            else { followAnchorHovered = inside }
        }
    }

    func followOverlay(_ anchor: Anchor<CGRect>?, inExpanded: Bool) -> some View {
        GeometryReader { proxy in
            if let anchor {
                let button = proxy[anchor]
                let width = min(186, max(0, proxy.size.width - 12))
                let x = min(max(6, button.midX - width / 2), max(6, proxy.size.width - width - 6))
                TerminalDirectoryFollowCard(anchorHovered: inExpanded ? expandedFollowAnchorHovered : followAnchorHovered,
                                            following: followsTerminal, width: width)
                    .offset(x: x, y: button.maxY + 2)
            }
        }
    }

    private func jumpToTerminalDirectory() {
        guard fileIdle else { return }
        if let path = terminalDirectory(), Self.canBrowse(path) {
            begin(.list(path))
        } else {
            enteringExplicitPath = false
            manualPath = ""
            enteringPath = true
        }
    }

    var pathSheet: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("前往远端目录").font(.headline)
            Text(enteringExplicitPath ? "输入服务器上的绝对路径。" : "未识别到终端目录。可将终端里 pwd 显示的绝对路径粘贴到这里。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            WorkbenchField(label: WorkbenchLocalization.string("远端目录"), text: $manualPath, placeholder: "/path/to/folder 或 ~/logs", autofocus: true)
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { enteringPath = false }
                WorkbenchAction("前往", primary: true, shortcut: .defaultAction) {
                    guard !transferActive, Self.canBrowse(manualPath) else { return }
                    let resolved = resolveBrowseTarget(manualPath)
                    enteringPath = false
                    begin(.list(resolved))
                }.disabled(transferActive || !Self.canBrowse(manualPath))
            }
        }.padding(16).frame(width: 360).background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, 8).frame(minHeight: 34).zIndex(1)
            PanelRule()
            VStack(alignment: .leading, spacing: 0) {
                location.padding(.horizontal, 8).frame(minHeight: 30)
                PanelRule()
                if selection.isBatch {
                    batchTools.padding(.horizontal, 8).padding(.vertical, 4)
                    PanelRule()
                }
                contents.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                paginationBar
            }.modifier(uploadZone(expanded: false))
            PanelRule()
            footer.padding(.horizontal, 8).padding(.vertical, 6).frame(minHeight: 32)
        }
        .foregroundStyle(PanelPalette.ink)
        .background(PanelPalette.surface)
        .background(PanelWindowProbe { host, _ in window.value = host })
        .overlayPreferenceValue(TerminalDirectoryAnchor.self) { followOverlay($0, inExpanded: false) }
        .onAppear { appeared = true; reconcile() }
        .onDisappear { appeared = false; reconcile() }
        .onChange(of: visible) { reconcile() }
        .onChange(of: connected) { reconcile() }
        .onChange(of: fileIdle) { reconcile() }
        .onChange(of: browser.needsTransferRefresh) { reconcile() }
        .onChange(of: terminalReport) { reconcile() }
        .onChange(of: browser.composeRequest?.token) { reconcile() }
        .onChange(of: hidesHiddenFiles) { _, hiding in
            if hiding {
                selection.clearItems()
                local.selection.clearItems()
                if let located = browser.located, !visibleRemoteEntries.contains(where: { $0.id == located.entry }) {
                    browser.located = nil
                }
            }
        }
        .onChange(of: browser.followsTerminal) { _, enabled in
            trackTerminalPrompt(enabled)
            reconcile()
        }
        .onChange(of: pendingDrop) { reconcile() }
        .sheet(item: editBinding(inExpanded: false)) { editing in nameSheet(editing) }
        .sheet(item: chmodBinding(inExpanded: false)) { entry in chmodSheet(entry) }
        .sheet(isPresented: pathBinding(inExpanded: false)) { pathSheet }
        .sheet(isPresented: $expanded, onDismiss: {
            expandedWindow.value = nil
            resetDrop()
        }) { expandedBrowser }
        .sheet(isPresented: Binding(get: { logStreamPath != nil }, set: { if !$0 { logStreamPath = nil } })) {
            if let path = logStreamPath {
                StructuredLogStreamView(model: model, session: session, hostName: hostName, initialPath: path)
            }
        }
        .onChange(of: expanded) { followAnchorHovered = false; expandedFollowAnchorHovered = false }
        .accessibilityElement(children: .contain)
    }

    func editBinding(inExpanded: Bool) -> Binding<NameEdit?> {
        Binding(get: { expanded == inExpanded ? edit : nil }, set: { if expanded == inExpanded { edit = $0 } })
    }

    func chmodBinding(inExpanded: Bool) -> Binding<RemoteEntry?> {
        Binding(get: { expanded == inExpanded ? chmodEntry : nil }, set: { if expanded == inExpanded { chmodEntry = $0 } })
    }

    func chmodSheet(_ entry: RemoteEntry) -> some View {
        let fullPath = directory?.child(entry.name) ?? entry.name
        return SFTPChmodSheet(entry: entry, fullPath: fullPath) { modeOctal in
            chmodEntry = nil
            guard available, !transferActive, let directory else { return }
            let target = directory.child(entry.name)
            guard RemoteEntry.isSafeText(target) else { return }
            begin(.chmod(target, modeOctal))
        }
    }

    func pathBinding(inExpanded: Bool) -> Binding<Bool> {
        Binding(get: { expanded == inExpanded && enteringPath }, set: { if expanded == inExpanded { enteringPath = $0 } })
    }

    private var header: some View {
        HStack(spacing: 2) {
            Text("SFTP").font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text(verbatim: hostName).font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                .lineLimit(1).truncationMode(.middle).help(hostName)
            Spacer(minLength: 0)
            terminalDirectoryControl()
            PanelIconButton("text.line.last.and.arrowtriangle.forward", "实时流式日志分析 (Tail -f)") {
                if let firstSel = selectedFiles.first, let directory {
                    logStreamPath = directory.child(firstSel.name)
                } else {
                    logStreamPath = "/var/log/syslog"
                }
            }.disabled(!connected)
            PanelIconButton("folder.badge.plus", "新建文件夹") { editName(.mkdir) }.disabled(!canMutate)
            PanelIconButton("arrow.up.to.line", "上传文件（可多选）") { chooseUpload() }.disabled(!canSelectFiles || window.value == nil)
            if !selection.isBatch {
                PanelIconButton("arrow.down.to.line", "下载所选文件") {
                    if let selected = selectedFiles.first { chooseDownload([selected]) }
                }.disabled(!canSelectFiles || selectedFiles.isEmpty || window.value == nil)
                PanelIconButton("checklist", "批量下载") { selection.startBatch() }
                    .disabled(!canSelectFiles || !visibleRemoteEntries.contains(where: { $0.kind == .file }))
            }
            sftpDisplayOptions
            PanelIconButton("arrow.up.left.and.arrow.down.right", "打开放大版 SFTP 文件管理器", action: openExpanded)
                .disabled(!idle || window.value == nil)
        }
    }

    private func openExpanded() {
        guard idle, let host = window.value else { return }
        let hostSize = host.contentView?.bounds.size ?? host.frame.size
        expandedSize = workbenchSheetSize(for: hostSize, minimum: CGSize(width: 524, height: 396),
                                          maximum: CGSize(width: 1120, height: 690))
        remoteFilter = ""
        resetDrop()
        expanded = true
        local.refreshIfNeeded()
    }

    var location: some View {
        HStack(spacing: 2) {
            PanelIconButton("arrow.up", "上一级目录") {
                if let parent = directory?.parent { begin(.list(parent)) }
            }.disabled(!fileIdle || directory?.parent == nil)
            PanelIconButton("house", "返回远端起始目录") { begin(.list("")) }.disabled(!fileIdle)
            PanelIconButton("arrow.clockwise", "刷新目录") { begin(.list(directory?.path ?? "")) }.disabled(!fileIdle)
            if clipboardForSession != nil {
                PanelIconButton("clipboard", "粘贴到当前目录") { pasteFiles() }.disabled(!canPaste)
            }
            let path = directory?.path
            Text(verbatim: displayPath)
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                .lineLimit(1).truncationMode(.middle).padding(.leading, 4)
                .help(displayPath)
                .workbenchContextMenu(path ?? WorkbenchLocalization.string("远端目录")) {
                    guard let path else { return [] }
                    return [
                        WorkbenchPopupItem(WorkbenchLocalization.string("复制路径"), icon: "link") { copyPath(path) },
                        WorkbenchPopupItem(WorkbenchLocalization.string("粘贴到当前目录"), icon: "clipboard", enabled: canPaste) { pasteFiles() },
                    ]
                }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder var paginationBar: some View {
        if let directory, directory.cursor != nil {
            PanelRule()
            HStack(spacing: 6) {
                PanelNote(browser.pageInterrupted ? "目录只加载了一部分" : "已加载 \(directory.entries.count) 项 · 部分列表")
                Spacer(minLength: 2)
                if browser.pageInterrupted {
                    WorkbenchAction("重新读取", compact: true) { begin(.list(directory.path)) }.disabled(!fileIdle)
                } else if directory.allowsAnotherPage {
                    WorkbenchAction("加载更多", compact: true) { begin(.nextPage) }.disabled(!fileIdle || needsRefresh)
                } else {
                    PanelNote("已达缓存上限", color: PanelPalette.warning)
                }
            }.padding(.horizontal, 8).padding(.vertical, 4)
        }
    }

    private var displayPath: String {
        if let directory { return directory.path }
        if case let .list(target)? = work { return target.isEmpty ? WorkbenchLocalization.string("远端起始目录") : target }
        return WorkbenchLocalization.string("未打开远端目录")
    }

    private var batchTools: some View {
        let entries = selectedFiles
        let canAct = canMutate && !entries.isEmpty
        return HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                Text("批量选择 · 已勾选 \(entries.count) 项").font(.system(size: 11, weight: .semibold))
                PanelNote("请勾选要下载的文件。")
            }
            Spacer(minLength: 3)
            PanelIconButton("arrow.down.to.line", "下载勾选的文件") { chooseDownload(entries) }
                .disabled(!canSelectFiles || entries.isEmpty || window.value == nil)
            PanelIconButton("plus.square.on.square", "复制勾选的文件") { copyFiles(entries) }.disabled(!canAct)
            PanelIconButton("trash", "删除勾选的文件") { confirmDelete(entries) }.disabled(!canAct || window.value == nil)
            PanelIconButton("xmark", "退出批量选择并清空勾选") { selection.clear() }.disabled(!idle)
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var contents: some View {
        if !connected {
            PanelNote("SSH 连接就绪后可浏览远端文件。").padding(9)
        } else if let directory {
            let entries = visibleRemoteEntries
            if entries.isEmpty {
                PanelNote(directory.cursor == nil ? "没有可显示的条目。" : "这批没有可显示的条目，可继续加载。").padding(9)
            } else {
                GeometryReader { proxy in
                    ScrollViewReader { scroll in
                        ScrollView {
                            LazyVStack(spacing: 1) {
                                ForEach(entries) { entry in fileRow(entry, in: directory, listWidth: proxy.size.width) }
                            }.padding(4)
                        }.accessibilityLabel("远端文件")
                        .onChange(of: browser.located?.token, initial: true) { _, _ in
                            if let located = browser.located { scroll.scrollTo(located.entry, anchor: .center) }
                        }
                    }
                }
            }
        } else {
            directoryPlaceholder
        }
    }

    var directoryPlaceholder: some View {
        let loading = work?.isListing == true
        return VStack(spacing: 6) {
            Image(systemName: loading ? "folder" : "folder.badge.questionmark")
                .font(.system(size: 15, weight: .medium)).foregroundStyle(PanelPalette.accent)
                .frame(width: 30, height: 30)
                .background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 7))
                .accessibilityHidden(true)
            Text(loading ? (cancelling ? "正在取消…" : "正在读取目录") : "未打开远端目录")
                .font(.system(size: 11, weight: .semibold))
            if loading && !cancelling {
                WorkbenchActivityLine().frame(width: 73).padding(.top, 2)
                PanelNote("可先切换到其他会话。")
            } else if !loading && feedback != nil {
                WorkbenchAction("重试", compact: true) { begin(.list(browser.lastListPath)) }.disabled(!fileIdle)
            }
        }
        .multilineTextAlignment(.center).padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func fileRow(_ entry: RemoteEntry, in directory: RemoteDirectory, wide: Bool = false, listWidth: CGFloat = 0) -> some View {
        fileRowContent(entry, in: directory, wide: wide, listWidth: listWidth).help(entry.metadataHelp)
    }

    @ViewBuilder private func fileRowContent(_ entry: RemoteEntry, in directory: RemoteDirectory, wide: Bool, listWidth: CGFloat) -> some View {
        switch entry.kind {
        case .folder:
            let path = directory.child(entry.name)
            Button { begin(.list(path)) } label: { rowLabel(entry, wide: wide, listWidth: listWidth) }
                .buttonStyle(PanelRowStyle(selected: false, wide: wide)).disabled(!fileIdle || !Self.canBrowse(path))
                .accessibilityHint("打开此文件夹。右键查看文件夹操作。")
                .workbenchContextMenu(entry.name) {
                    [
                        WorkbenchPopupItem(WorkbenchLocalization.string("打开文件夹"), icon: "folder", enabled: fileIdle && Self.canBrowse(path)) { begin(.list(path)) },
                        WorkbenchPopupItem(WorkbenchLocalization.string(wide ? "下载到本机当前目录" : "下载"), icon: "arrow.down.to.line",
                                           enabled: wide ? canDownloadInExpanded : canSelectFiles && activeWindow != nil) { chooseDownload([entry]) },
                        WorkbenchPopupItem(WorkbenchLocalization.string("重命名"), icon: "pencil", enabled: canMutate) { editName(.rename(entry)) },
                        WorkbenchPopupItem(WorkbenchLocalization.string("修改权限…"), icon: "lock.shield", enabled: canMutate) { chmodEntry = entry },
                        WorkbenchPopupItem(WorkbenchLocalization.string("复制路径"), icon: "link", enabled: available && Self.canBrowse(path)) { copyPath(path) },
                        WorkbenchPopupItem(WorkbenchLocalization.string("粘贴到此文件夹"), icon: "clipboard", enabled: canPaste(in: path)) { pasteFiles(in: path) },
                        WorkbenchPopupItem(WorkbenchLocalization.string("删除…"), icon: "trash", enabled: canMutate && activeWindow != nil,
                                           destructive: true, separator: true) { confirmDelete([entry]) },
                    ]
                }
        case .file:
            let selected = selection.contains(entry.id)
            let canEditText = canMutate && !selection.isBatch
            let editText: @MainActor @Sendable () -> Void = { begin(.editText(name: entry.name, path: directory.child(entry.name))) }
            Button { browser.located = nil; selection.select(entry.id) } label: {
                HStack(spacing: 5) {
                    if selection.isBatch {
                        Image(systemName: selected ? "checkmark.square.fill" : "square")
                            .font(.system(size: 11)).foregroundStyle(selected ? PanelPalette.accent : PanelPalette.muted)
                            .accessibilityHidden(true)
                    }
                    rowLabel(entry, wide: wide, listWidth: listWidth)
                }
            }
            .buttonStyle(PanelRowStyle(selected: selected, wide: wide))
            .disabled(!canSelectFiles)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityHint(selection.isBatch ? "切换此文件的勾选状态" :
                "单击选择，双击尝试以文本打开。")
            .simultaneousGesture(TapGesture(count: 2).onEnded { editText() }, including: canEditText ? .all : .none)
            .modifier(SFTPDragSource(enabled: wide && canDownloadInExpanded, provider: {
                guard canDownloadInExpanded else { return NSItemProvider() }
                let ids = selection.isBatch && selection.contains(entry.id) ? selectedFiles.map(\.id) : [entry.id]
                return browser.dragStore.provider(for: .remote(path: directory.path, files: ids))
            }))
            .workbenchContextMenu(entry.name) {
                [
                    WorkbenchPopupItem(WorkbenchLocalization.string("以文本打开"), icon: "square.and.pencil", enabled: canEditText, action: editText),
                    WorkbenchPopupItem(WorkbenchLocalization.string("实时流式日志分析 (Tail -f)…"), icon: "text.line.last.and.arrowtriangle.forward", enabled: connected) {
                        logStreamPath = directory.child(entry.name)
                    },
                ] + [
                    WorkbenchPopupItem(WorkbenchLocalization.string(wide ? "下载到本机当前目录" : "下载"), icon: "arrow.down.to.line",
                                       enabled: wide ? canDownloadInExpanded : canSelectFiles && activeWindow != nil) { chooseDownload([entry]) },
                    WorkbenchPopupItem(WorkbenchLocalization.string("重命名"), icon: "pencil", enabled: canMutate) { editName(.rename(entry)) },
                    WorkbenchPopupItem(WorkbenchLocalization.string("修改权限…"), icon: "lock.shield", enabled: canMutate) { chmodEntry = entry },
                    WorkbenchPopupItem(WorkbenchLocalization.string("复制"), icon: "plus.square.on.square", enabled: canMutate) { copyFiles([entry]) },
                    WorkbenchPopupItem(WorkbenchLocalization.string("复制路径"), icon: "link", enabled: available) { copyPath(directory.child(entry.name)) },
                    WorkbenchPopupItem(WorkbenchLocalization.string("粘贴到当前目录"), icon: "clipboard", enabled: canPaste) { pasteFiles() },
                    WorkbenchPopupItem(WorkbenchLocalization.string("删除…"), icon: "trash", enabled: canMutate && activeWindow != nil,
                                       destructive: true, separator: true) { confirmDelete([entry]) },
                ]
            }
        case .link, .unknown:
            let located = browser.located?.entry == entry.id
            rowLabel(entry, wide: wide, listWidth: listWidth).padding(.horizontal, 5).frame(minHeight: wide ? 28 : 23)
                .foregroundStyle(PanelPalette.muted)
                .background(located ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 4))
                .accessibilityAddTraits(located ? .isSelected : [])
        }
    }

    @ViewBuilder private func rowLabel(_ entry: RemoteEntry, wide: Bool, listWidth: CGFloat) -> some View {
        if wide {
            FileTableRow(name: entry.name, kind: entry.kind, size: entry.size, modified: entry.modified,
                         permissions: entry.permissionsText, metadataHelp: entry.metadataHelp)
        } else {
            compactRowLabel(entry, listWidth: listWidth)
        }
    }

    private func compactRowLabel(_ entry: RemoteEntry, listWidth: CGFloat) -> some View {
        HStack(spacing: 6) {
            Image(systemName: entry.kind.symbol)
                .foregroundStyle(entry.kind == .folder ? PanelPalette.accent : PanelPalette.muted)
                .frame(width: 13).accessibilityHidden(true)
            Text(verbatim: entry.name).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            if listWidth >= 245, let shortPerm = entry.shortPermissionsText {
                fileMetadata(shortPerm, width: 66)
            }
            if listWidth >= 305 {
                fileMetadata(entry.modified?.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute()) ?? "—", width: 92)
            }
            if listWidth >= 396 {
                fileMetadata(entry.ownerText ?? "—", width: 84)
            }
            fileMetadata(entry.kind == .file ? entry.size.map {
                ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file)
            } ?? "—" : "", width: 65, alignment: .trailing)
            if entry.kind == .folder {
                Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(PanelPalette.muted)
                    .accessibilityHidden(true)
            }
        }
        .font(.system(size: 11)).frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine).accessibilityLabel("\(entry.name)，\(WorkbenchLocalization.string(entry.kind.caption))")
        .accessibilityValue(Text(verbatim: entry.fileAttributes))
    }

    private func fileMetadata(_ text: String, width: CGFloat, alignment: Alignment = .leading) -> some View {
        Text(verbatim: text).font(.system(size: 10)).monospacedDigit().foregroundStyle(PanelPalette.muted)
            .lineLimit(1).frame(width: width, alignment: alignment)
    }

    @ViewBuilder var footer: some View {
        if let work {
            if let status = transferStatus, let (activity, count) = work.transferDisplay, !reloading {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        let title: LocalizedStringResource = if cancelling { "正在停止传输…" }
                            else if work.isTextEdit { activity }
                            else { "\(WorkbenchLocalization.string(activity)) \(status.index + 1) / \(count)" }
                        PanelNote(title)
                        Spacer(minLength: 0)
                        cancelButton
                    }
                    Text(verbatim: status.name).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                        .help(status.name)
                    FileTransferMeter(fraction: status.fraction).accessibilityHidden(true)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        PanelNote(verbatim: status.detail)
                        if let percent = status.percent {
                            Spacer(minLength: 0)
                            Text(verbatim: percent).font(.system(size: 10, weight: .semibold))
                                .fixedSize().foregroundStyle(PanelPalette.ink)
                        }
                    }
                    .monospacedDigit()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("当前文件传输进度")
                    .accessibilityValue(status.percent.map { Text("\($0)，\(status.detail)") } ?? Text(verbatim: status.detail))
                }
            } else if directory == nil && work.isListing {
                HStack {
                    Spacer(minLength: 0)
                    cancelButton
                }
            } else {
                HStack(spacing: 6) {
                    if !cancelling { WorkbenchActivityLine().frame(width: 27) }
                    PanelNote(cancelling ? "正在取消…" : (reloading ? "正在刷新目录…" : (browser.textStage ?? work.activity)))
                    Spacer(minLength: 0)
                    cancelButton
                }
            }
        } else if chooser != nil {
            PanelNote("等待选择本机文件或目录。")
        } else if !connected {
            PanelNote("未连接")
        } else if let feedback {
            PanelNote(verbatim: feedback.message, color: feedback.color)
        } else if transferActive {
            PanelNote("本会话正在传输文件")
        } else if let clipboard = clipboardForSession {
            PanelNote(canPaste ? "已复制 \(clipboard.names.count) 个文件，可粘贴到此目录。" : "已复制 \(clipboard.names.count) 个文件。打开另一个目录以粘贴。")
        } else {
            PanelNote("右键点击普通文件可查看操作。")
        }
    }

    private var cancelButton: some View {
        WorkbenchAction("取消", compact: true) { cancelWork() }.disabled(cancelling)
    }

    func editName(_ editing: NameEdit) {
        guard canMutate else { return }
        name = editing.entry?.name ?? ""
        edit = editing
    }

    func nameSheet(_ editing: NameEdit) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(editing.title).font(.headline)
            let label = WorkbenchLocalization.string(editing.entry == nil ? "文件夹名称" : (editing.entry?.kind == .folder ? "新文件夹名称" : "新文件名"))
            WorkbenchField(label: label, text: $name, placeholder: label, autofocus: true)
            Text("只输入名称，不要输入路径。不会覆盖现有条目。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { edit = nil }
                WorkbenchAction(editing.entry == nil ? "新建" : "重命名", primary: true, shortcut: .defaultAction) {
                    guard available, !transferActive, let directory else { return }
                    let destination = directory.child(name)
                    guard RemoteEntry.isSafeName(name), destination.utf8.count <= 4096 else { return }
                    edit = nil
                    if let entry = editing.entry { begin(.rename(directory.child(entry.name), destination)) }
                    else { begin(.mkdir(destination)) }
                }
                .disabled(transferActive || !RemoteEntry.isSafeName(name) || directory.map { $0.child(name).utf8.count > 4096 } != false ||
                          editing.entry.map { $0.name.utf8.elementsEqual(name.utf8) } == true)
            }
        }.padding(16).frame(width: 340).background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
    }
}
