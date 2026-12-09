import AppKit
import Darwin
import FastShellCore
import Observation
import SwiftUI

@MainActor
struct LocalSFTPFilePane: View {
    @Bindable var browser: LocalSFTPBrowser
    let hidesHiddenFiles: Bool
    let canUpload: Bool
    let canChoose: Bool
    let canDrop: Bool
    let upload: @MainActor ([LocalSFTPEntry]) -> Void
    let chooseFolder: @MainActor () -> Void
    let dragStore: SFTPDragStore
    let acceptDownload: @MainActor ([NSItemProvider]) -> Bool

    var canBrowse: Bool { canChoose && !browser.loading }
    private var entries: [LocalSFTPEntry] { browser.visibleEntries(hidingHidden: hidesHiddenFiles) }
    private var selectedFiles: [LocalSFTPEntry] {
        entries.filter { $0.isTransferable && browser.selection.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            FilePaneToolbar(title: WorkbenchLocalization.string("本机"), subtitle: "此 Mac", symbol: "laptopcomputer") {
                PanelIconButton("folder", "选择本机目录", action: chooseFolder).disabled(!canBrowse)
                PanelIconButton("checklist", browser.selection.isBatch ? "退出本机批量选择" : "批量选取本机文件") {
                    if browser.selection.isBatch { browser.selection.clear() } else { browser.selection.startBatch() }
                }.disabled(!canBrowse || (!browser.selection.isBatch && !entries.contains(where: \.isTransferable)))
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 2) {
                    PanelIconButton("arrow.up", "本机上一级目录") {
                        if let parent = browser.parent { browser.open(parent) }
                    }.disabled(!canBrowse || browser.parent == nil)
                    PanelIconButton("house", "返回本机个人目录") { browser.home() }.disabled(!canBrowse)
                    PanelIconButton("arrow.clockwise", "刷新本机目录") { browser.refresh() }.disabled(!canBrowse)
                    FilePathLabel(path: browser.folder?.path ?? WorkbenchLocalization.string("未打开本机目录"))
                }.padding(.horizontal, 9).frame(height: 33)
                HStack(spacing: 6) {
                    WorkbenchField(label: WorkbenchLocalization.string("筛选本机文件"), text: $browser.query,
                                   placeholder: WorkbenchLocalization.string("筛选文件名"), icon: "magnifyingglass")
                    let files = selectedFiles
                    WorkbenchAction(files.count > 1 ? "上传 \(files.count) 项 →" : "上传到服务器 →", compact: true) { upload(files) }
                        .disabled(!canUpload || !canBrowse || files.isEmpty)
                }.padding(.horizontal, 11).padding(.vertical, 6)
                FileTableHead()
                VStack(alignment: .leading, spacing: 3) {
                    if let failure = browser.failure {
                        PanelNote(failure, color: PanelPalette.warning).padding(7)
                    }
                    localContents
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(4).background(PanelPalette.listing)
            }.modifier(SFTPDropZone(enabled: canDrop && canBrowse, direction: .download,
                                    types: [SFTPDragStore.Kind.remote.type], accept: acceptDownload))
        }.background(PanelPalette.surface)
            .accessibilityElement(children: .contain).accessibilityLabel("本机文件")
            .onDisappear { browser.cancelLoading() }
    }

    @ViewBuilder private var localContents: some View {
        if browser.loading {
            HStack {
                PanelNote("正在读取本机目录…")
                Spacer()
                WorkbenchAction("取消读取", compact: true, action: browser.cancelLoading)
            }.padding(7)
        } else {
            if browser.limited {
                PanelNote("目录较大：仅扫描 \(LocalSFTPBrowser.scanLimit) 项。排序和筛选仅适用于已读取的条目。", color: PanelPalette.warning)
                    .padding(7)
            }
            if entries.isEmpty {
                if browser.failure == nil {
                    if browser.folder == nil {
                        PanelNote("未打开本机目录").padding(7)
                    } else if browser.limited {
                        PanelNote("已加载的条目中没有匹配的文件。").padding(7)
                    } else {
                        PanelNote(browser.query.isEmpty ? "没有可显示的条目。" : "没有匹配的文件。").padding(7)
                    }
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(entries) { entry in localRow(entry) }
                    }.padding(4)
                }.accessibilityLabel("本机文件列表")
            }
        }
    }

    @ViewBuilder private func localRow(_ entry: LocalSFTPEntry) -> some View {
        let selected = browser.selection.contains(entry.id)
        let label = FileTableRow(name: entry.name, kind: entry.kind, size: entry.size, modified: entry.modified,
                                 marked: browser.selection.isBatch && entry.isTransferable ? selected : nil)
        if entry.kind == .folder {
            let canSend = canBrowse && canUpload && SFTPPathSafety.isSafeName(entry.name)
            Button { browser.open(entry.url) } label: { label }
                .buttonStyle(PanelRowStyle(selected: false, wide: true)).disabled(!canBrowse)
                .accessibilityHint("打开本机文件夹，右键可上传文件夹")
                .modifier(SFTPDragSource(enabled: canSend, provider: {
                    guard let folder = browser.destination else { return NSItemProvider() }
                    return dragStore.provider(for: .local(folder: folder, files: [entry.id]))
                }))
                .workbenchContextMenu(entry.name) {
                    [WorkbenchPopupItem(WorkbenchLocalization.string("上传文件夹到服务器当前目录"), icon: "arrow.up.to.line", enabled: canSend) {
                        upload([entry])
                    }]
                }
        } else if entry.isTransferable {
            Button { browser.selection.select(entry.id) } label: { label }
                .buttonStyle(PanelRowStyle(selected: selected, wide: true)).disabled(!canBrowse)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .modifier(SFTPDragSource(enabled: canBrowse && canUpload, provider: {
                    guard canBrowse, canUpload, let folder = browser.destination else { return NSItemProvider() }
                    let ids = browser.selection.isBatch && selected ? selectedFiles.map(\.id) : [entry.id]
                    return dragStore.provider(for: .local(folder: folder, files: ids))
                }))
                .workbenchContextMenu(entry.name) {
                    [WorkbenchPopupItem(WorkbenchLocalization.string("上传到服务器当前目录"), icon: "arrow.up.to.line", enabled: canBrowse && canUpload) {
                        upload([entry])
                    }]
                }
        } else {
            label.padding(.horizontal, 5).frame(minHeight: 28)
                .foregroundStyle(PanelPalette.muted)
                .help(entry.kind == .link ? "不跟随本机符号链接" : "不支持传输此条目")
        }
    }
}

struct FilePaneToolbar<Actions: View>: View {
    let title: String
    let subtitle: LocalizedStringResource
    let symbol: String
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(PanelPalette.accent)
                .frame(width: 26, height: 26).background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 6))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader)
                Text(subtitle).font(.system(size: 10)).foregroundStyle(PanelPalette.muted).lineLimit(1)
            }
            Spacer(minLength: 0)
            HStack(spacing: 0) { actions }
        }.padding(.horizontal, 11).frame(height: 44)
    }
}
