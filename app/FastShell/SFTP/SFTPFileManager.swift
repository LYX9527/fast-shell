import AppKit
import Darwin
import FastShellCore
import Observation
import SwiftUI
import WorkbenchUI

@MainActor
enum SFTPFastFormat {
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    private static let compactDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    private static let wideDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    static func fileSize(_ bytes: UInt64?) -> String? {
        bytes.map { byteFormatter.string(fromByteCount: Int64(clamping: $0)) }
    }

    static func compactDate(_ date: Date?) -> String {
        date.map { compactDateFormatter.string(from: $0) } ?? "—"
    }

    static func wideDate(_ date: Date?) -> String {
        date.map { wideDateFormatter.string(from: $0) } ?? "—"
    }
}

struct FilePathLabel: View {
    let path: String
    var editable = false

    var body: some View {
        HStack(spacing: 5) {
            Text(verbatim: path).font(.system(size: 10, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            if editable { Image(systemName: "pencil").font(.system(size: 9)).accessibilityHidden(true) }
        }
        .foregroundStyle(PanelPalette.muted).padding(.horizontal, 7).frame(height: 23)
        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4)).help(path)
    }
}

private enum FileTableWidth: EnvironmentKey { static let defaultValue = true }

private extension EnvironmentValues {
    var fileTableWide: Bool {
        get { self[FileTableWidth.self] }
        set { self[FileTableWidth.self] = newValue }
    }
}

private enum FileColumns {
    static let permissions: CGFloat = 112
    static let date: CGFloat = 105
    static let size: CGFloat = 67
    static let kind: CGFloat = 44
    static let spacing: CGFloat = 7
}

struct FileTableHead: View {
    @Environment(\.fileTableWide) var wide

    var body: some View {
        VStack(spacing: 0) {
            PanelRule()
            HStack(spacing: FileColumns.spacing) {
                Text("名称").frame(maxWidth: .infinity, alignment: .leading)
                if wide { Text("权限").frame(width: FileColumns.permissions, alignment: .leading) }
                if wide { Text("修改日期").frame(width: FileColumns.date, alignment: .leading) }
                Text("大小").frame(width: FileColumns.size, alignment: .trailing)
                if wide { Text("类型").frame(width: FileColumns.kind, alignment: .leading).padding(.leading, 6) }
            }.padding(.horizontal, 13).frame(height: 26)
                .font(.system(size: 10, weight: .semibold)).foregroundStyle(PanelPalette.muted)
            PanelRule()
        }.background(PanelPalette.track.opacity(0.28)).accessibilityHidden(true)
    }
}

struct FileTableRow: View {
    @Environment(\.fileTableWide) var wide
    let name: String
    let kind: RemoteEntry.Kind
    let size: UInt64?
    let modified: Date?
    var permissions: String? = nil
    var marked: Bool?
    var metadataHelp: String?

    var body: some View {
        HStack(spacing: FileColumns.spacing) {
            HStack(spacing: 6) {
                if let marked {
                    Image(systemName: marked ? "checkmark.square.fill" : "square")
                        .foregroundStyle(marked ? PanelPalette.accent : PanelPalette.muted).accessibilityHidden(true)
                }
                Image(systemName: kind.symbol).foregroundStyle(kind == .folder ? PanelPalette.accent : PanelPalette.muted)
                    .frame(width: 14).accessibilityHidden(true)
                Text(verbatim: name).lineLimit(1).truncationMode(.middle).help(metadataHelp ?? name)
            }.frame(maxWidth: .infinity, alignment: .leading)
            if wide {
                Text(verbatim: permissions ?? "—")
                    .font(.system(size: 10, design: .monospaced))
                    .frame(width: FileColumns.permissions, alignment: .leading)
                    .foregroundStyle(PanelPalette.muted)
            }
            if wide {
                Text(verbatim: SFTPFastFormat.wideDate(modified))
                    .frame(width: FileColumns.date, alignment: .leading).monospacedDigit().foregroundStyle(PanelPalette.muted)
            }
            Text(verbatim: SFTPFastFormat.fileSize(size) ?? "—")
                .frame(width: FileColumns.size, alignment: .trailing).monospacedDigit().foregroundStyle(PanelPalette.muted)
            if wide {
                Text(typeName).frame(width: FileColumns.kind, alignment: .leading).padding(.leading, 6)
                    .foregroundStyle(PanelPalette.muted)
            }
        }.lineLimit(1).accessibilityElement(children: .combine)
            .accessibilityLabel("\(name)，\(WorkbenchLocalization.string(kind.caption))")
            .accessibilityValue(size.map { Text("\($0) 字节") } ?? Text(verbatim: ""))
    }

    private var typeName: String {
        switch kind {
        case .folder: WorkbenchLocalization.string("文件夹")
        case .file:
            if let dot = name.lastIndex(of: "."), dot != name.startIndex, name.index(after: dot) != name.endIndex {
                String(name[name.index(after: dot)...])
            } else { WorkbenchLocalization.string("普通文件") }
        case .link: WorkbenchLocalization.string("链接")
        case .unknown: WorkbenchLocalization.string("其他")
        }
    }
}

extension RemoteFilesPanel {
    var expandedBrowser: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "rectangle.split.2x1").font(.system(size: 15)).foregroundStyle(PanelPalette.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("SFTP 文件管理器").font(.system(size: 15, weight: .semibold))
                    Text("在本机与当前 SSH 会话之间传输文件").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
                Spacer(minLength: 8)
                WorkbenchAction("关闭", shortcut: .cancelAction) { expanded = false }
                    .disabled(work != nil || chooser != nil || edit != nil || enteringPath || deleteAlert != nil)
            }.padding(.horizontal, 14).frame(height: 56)
            PanelRule()
            HStack(spacing: 0) {
                LocalSFTPFilePane(browser: local, hidesHiddenFiles: hidesHiddenFiles,
                                  canUpload: canSelectFiles, canChoose: work == nil && activeWindow != nil,
                                  canDrop: canDownloadInExpanded, upload: sendLocalFiles, chooseFolder: chooseLocalFolder,
                                  dragStore: browser.dragStore, acceptDownload: acceptDownloadDrop)
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                Rectangle().fill(PanelPalette.track).frame(width: 1).accessibilityHidden(true)
                expandedRemotePane.frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            }.frame(maxHeight: .infinity)
            PanelRule()
            HStack(alignment: .center, spacing: 10) {
                if work == nil && !transferActive && feedback == nil && connected && chooser == nil {
                    PanelNote("文件和文件夹可在双栏间拖放，也可从访达上传。文件夹不会合并。")
                } else {
                    footer.frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer(minLength: 0)
            }.padding(.horizontal, 13).padding(.vertical, 8).frame(minHeight: 36)
        }
        .frame(width: expandedSize.width, height: expandedSize.height)
        .font(.system(size: 11)).foregroundStyle(PanelPalette.ink).background(PanelPalette.surface)
        .environment(\.fileTableWide, expandedSize.width >= 770)
        .background(PanelWindowProbe { host, _ in expandedWindow.value = host })
        .modifier(WorkbenchToastHost(center: expandedToasts))
        .sheet(item: editBinding(inExpanded: true)) { editing in nameSheet(editing) }
        .sheet(item: chmodBinding(inExpanded: true)) { entry in chmodSheet(entry) }
        .sheet(isPresented: pathBinding(inExpanded: true)) { pathSheet }
        .interactiveDismissDisabled()
        .onChange(of: remoteFilter) { selection.clearItems() }
        .accessibilityElement(children: .contain).accessibilityLabel("SFTP 文件管理器")
    }

    var sftpDisplayOptions: some View {
        WorkbenchMenuButton(label: WorkbenchLocalization.string("SFTP 显示选项"), items: {
            [WorkbenchPopupItem(WorkbenchLocalization.string("隐藏文件和文件夹"), icon: "eye.slash", checked: hidesHiddenFiles) {
                hidesHiddenFiles.toggle()
            }]
        }) {
            Image(systemName: "eye").font(.system(size: 11)).frame(width: 24, height: 24)
                .contentShape(Rectangle()).accessibilityHidden(true)
        }
        .buttonStyle(.borderless).controlSize(.small).foregroundStyle(PanelPalette.accent).padding(2)
    }

    private var expandedRemotePane: some View {
        VStack(alignment: .leading, spacing: 0) {
            FilePaneToolbar(title: hostName, subtitle: "服务器", symbol: "server.rack") {
                terminalDirectoryControl(inExpanded: true)
                sftpDisplayOptions
                PanelIconButton("folder.badge.plus", "新建远端文件夹") { editName(.mkdir) }.disabled(!canMutate)
                PanelIconButton("checklist", selection.isBatch ? "退出远端批量选择" : "批量选取远端文件") {
                    if selection.isBatch { selection.clear() } else { selection.startBatch() }
                }.disabled(!canSelectFiles || (!selection.isBatch && !visibleRemoteEntries.contains(where: { $0.kind == .file })))
            }.zIndex(1)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 2) {
                    PanelIconButton("arrow.up", "远端上一级目录") {
                        if let parent = directory?.parent { begin(.list(parent)) }
                    }.disabled(!fileIdle || directory?.parent == nil)
                    PanelIconButton("house", "返回远端起始目录") { begin(.list("")) }.disabled(!fileIdle)
                    PanelIconButton("arrow.clockwise", "刷新远端目录") { begin(.list(directory?.path ?? "")) }.disabled(!fileIdle)
                    Button {
                        enteringExplicitPath = true
                        manualPath = directory?.path ?? ""
                        enteringPath = true
                    } label: {
                        FilePathLabel(path: directory?.path ?? WorkbenchLocalization.string("未打开远端目录"), editable: true)
                    }.buttonStyle(.plain).disabled(!fileIdle).help("输入远端绝对路径")
                        .accessibilityHint("输入远端绝对路径")
                }.padding(.horizontal, 9).frame(height: 33)
                HStack(spacing: 6) {
                    WorkbenchField(label: WorkbenchLocalization.string("筛选远端文件"), text: $remoteFilter,
                                   placeholder: WorkbenchLocalization.string("筛选文件名"), icon: "magnifyingglass")
                    WorkbenchAction(downloadTitle, compact: true) { chooseDownload(selectedFiles) }
                        .disabled(!canDownloadInExpanded || selectedFiles.isEmpty)
                }.padding(.horizontal, 11).padding(.vertical, 6)
                FileTableHead()
                expandedRemoteContents
                paginationBar
            }.modifier(uploadZone(expanded: true))
        }.background(PanelPalette.surface)
            .overlayPreferenceValue(TerminalDirectoryAnchor.self) { followOverlay($0, inExpanded: true) }
            .accessibilityElement(children: .contain).accessibilityLabel("服务器文件")
    }

    var canDownloadInExpanded: Bool { canSelectFiles && local.destination != nil }

    private var downloadTitle: LocalizedStringResource {
        let count = selectedFiles.count
        return count > 1 ? "下载 \(count) 项 ←" : "下载到本机 ←"
    }

    @ViewBuilder private var expandedRemoteContents: some View {
        let visible = visibleRemoteEntries
        let entries = remoteFilter.isEmpty ? visible : visible.filter { fileFilterMatches($0.name, query: remoteFilter) }
        Group {
            if !connected {
                PanelNote("SSH 会话已断开。")
            } else if directory == nil {
                directoryPlaceholder
            } else if entries.isEmpty {
                if directory?.cursor != nil {
                    PanelNote("已加载的条目中没有匹配的文件。")
                } else {
                    PanelNote(remoteFilter.isEmpty ? "没有可显示的条目。" : "没有匹配的文件。")
                }
            } else {
                ScrollView {
                    if let directory {
                        LazyVStack(spacing: 1) {
                            ForEach(entries) { entry in
                                if entry.kind == .folder { expandedFolderRow(entry, in: directory) }
                                else { fileRow(entry, in: directory, wide: true) }
                            }
                        }.padding(4)
                    }
                }.accessibilityLabel("远端文件列表")
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(4).background(PanelPalette.listing)
    }

    private func expandedFolderRow(_ entry: RemoteEntry, in directory: RemoteDirectory) -> some View {
        let canDownload = canDownloadInExpanded && SFTPPathSafety.isSafeAbsolutePath(directory.child(entry.name))
        return HStack(spacing: 2) {
            fileRow(entry, in: directory, wide: true)
                .modifier(SFTPDragSource(enabled: canDownload, provider: {
                    browser.dragStore.provider(for: .remote(path: directory.path, files: [entry.id]))
                }))
            PanelIconButton("arrow.down.to.line", "下载文件夹 \(entry.name)") { chooseDownload([entry]) }
                .disabled(!canDownload)
        }
    }

    private func chooseLocalFolder() {
        guard work == nil, chooser == nil, let host = activeWindow else { return }
        let panel = NSOpenPanel()
        panel.title = WorkbenchLocalization.string("选择本机目录")
        panel.prompt = WorkbenchLocalization.string("打开")
        panel.directoryURL = local.destination
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.resolvesAliases = false
        choose(panel, in: host) { urls in
            if let folder = urls.first { local.open(folder) }
        }
    }

    private func sendLocalFiles(_ files: [LocalSFTPEntry]) {
        guard expanded, canSelectFiles, let directory, !files.isEmpty else { return }
        prepareSelectedUpload(files.map(\.url), to: directory)
    }

    func uploadZone(expanded inSheet: Bool) -> SFTPDropZone {
        SFTPDropZone(enabled: canSelectFiles && expanded == inSheet, direction: .upload,
                     types: inSheet ? [SFTPDragStore.Kind.local.type, SFTPFileDrop.fileType] : [SFTPFileDrop.fileType],
                     accept: { acceptUploadDrop($0, inSheet: inSheet) })
    }
}
