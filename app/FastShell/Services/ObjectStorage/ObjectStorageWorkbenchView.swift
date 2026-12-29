import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkbenchUI

struct ObjectStorageWorkbenchView: View {
    @Environment(\.locale) private var locale
    @Bindable var session: ObjectStorageWorkbenchSession

    @State private var pickingUploadFiles = false
    @State private var dropTargeted = false
    @State private var creatingFolder = false
    @State private var newFolderName = ""
    @State private var deletingEntry: ObjectStorageEntry?

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    var body: some View {
        VStack(spacing: 0) {
            statusBanners

            if !session.ready {
                ContentUnavailableView(
                    localized("对象存储未连接"),
                    systemImage: "externaldrive.fill.badge.icloud",
                    description: Text("点击右上角“连接”浏览 Amazon S3 / 阿里云 OSS / 腾讯云 COS / MinIO / Cloudflare R2 存储桶与对象。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    bucketSidebar
                        .frame(minWidth: 190, idealWidth: 225, maxWidth: 300)

                    objectBrowserPane
                        .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)

                    if session.selectedEntry != nil {
                        ObjectStorageInspectorPane(session: session, onDownload: promptSaveObject)
                            .frame(minWidth: 290, idealWidth: 340, maxWidth: 460)
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $pickingUploadFiles,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true,
            onCompletion: { result in
                if case let .success(urls) = result {
                    Task { await session.uploadFiles(urls: urls) }
                }
            }
        )
        .sheet(isPresented: $creatingFolder) {
            VStack(alignment: .leading, spacing: 10) {
                Text("新建对象目录前缀").font(.system(size: 14, weight: .semibold))
                WorkbenchField(label: localized("目录名称"), text: $newFolderName, placeholder: localized("例如：exports-2026"), autofocus: true)
                WorkbenchFormActions {
                    WorkbenchAction("取消", shortcut: .cancelAction) { creatingFolder = false }
                    WorkbenchAction("创建目录", primary: true, shortcut: .defaultAction) {
                        let target = newFolderName
                        newFolderName = ""
                        creatingFolder = false
                        Task { await session.createFolder(name: target) }
                    }
                }
            }
            .padding(16)
            .frame(width: 360)
            .background(PanelPalette.surface)
        }
        .sheet(item: $deletingEntry) { entry in
            WorkbenchConfirmSheet(
                title: localized("确认删除对象？"),
                message: localized("即将从 Bucket \(session.selectedBucket) 中永久删除 \(entry.key)。"),
                confirmTitle: localized("永久删除"),
                destructive: true,
                onConfirm: {
                    deletingEntry = nil
                    Task { await session.deleteEntry(entry) }
                },
                onCancel: { deletingEntry = nil }
            )
        }
    }

    @ViewBuilder
    private var statusBanners: some View {
        if let err = session.errorMessage {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(PanelPalette.error)
                Text(err).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
                Spacer()
                WorkbenchAction("关闭", compact: true) { session.errorMessage = nil }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(PanelPalette.error.opacity(0.08))
            Divider().overlay(PanelPalette.track)
        } else if let banner = session.statusBanner {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(PanelPalette.good)
                Text(banner).font(.system(size: 11)).foregroundStyle(PanelPalette.ink)
                Spacer()
                WorkbenchAction("知道了", compact: true) { session.statusBanner = nil }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(PanelPalette.good.opacity(0.08))
            Divider().overlay(PanelPalette.track)
        }
    }

    private var bucketSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("存储桶 (Buckets)").font(.system(size: 11, weight: .semibold)).foregroundStyle(PanelPalette.muted)
                Spacer()
                WorkbenchAction("刷新", systemImage: "arrow.clockwise", compact: true) {
                    Task { await session.reloadBuckets() }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            Divider().overlay(PanelPalette.track)

            HStack(spacing: 6) {
                WorkbenchField(
                    label: localized("指定 Bucket"),
                    text: $session.manualBucketInput,
                    placeholder: localized("输入或跳转 Bucket…")
                )
                WorkbenchAction("打开", compact: true) {
                    let b = session.manualBucketInput
                    session.manualBucketInput = ""
                    Task { await session.selectBucket(b) }
                }
                .disabled(session.manualBucketInput.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(8)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(session.buckets) { bucket in
                        let isSelected = session.selectedBucket == bucket.name
                        Button {
                            Task { await session.selectBucket(bucket.name) }
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "archivebox.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(isSelected ? PanelPalette.accent : PanelPalette.muted)
                                Text(verbatim: bucket.name)
                                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                                    .lineLimit(1)
                                Spacer()
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(isSelected ? PanelPalette.accent.opacity(0.14) : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 10)
            }
        }
        .background(PanelPalette.raised)
    }

    private var objectBrowserPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if !session.currentPrefix.isEmpty {
                    WorkbenchAction("上级", systemImage: "chevron.left", compact: true) {
                        Task { await session.navigateUp() }
                    }
                }
                Button {
                    Task { await session.navigateToPrefix("") }
                } label: {
                    Text(verbatim: session.selectedBucket.isEmpty ? "—" : session.selectedBucket)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(PanelPalette.accent)
                }
                .buttonStyle(.plain)

                ForEach(session.breadcrumbSegments, id: \.prefix) { seg in
                    Text(verbatim: "/").foregroundStyle(PanelPalette.muted)
                    Button {
                        Task { await session.navigateToPrefix(seg.prefix) }
                    } label: {
                        Text(verbatim: seg.title)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(PanelPalette.ink)
                    }
                    .buttonStyle(.plain)
                }

                Spacer()
                WorkbenchField(label: localized("过滤"), text: $session.filterText, placeholder: localized("过滤当前前缀…"))
                    .frame(width: 150)
                WorkbenchAction("新建目录", systemImage: "folder.badge.plus", compact: true) {
                    creatingFolder = true
                }
                .disabled(session.selectedBucket.isEmpty)

                if let prog = session.uploadProgressText, session.uploading {
                    Text(verbatim: prog)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(PanelPalette.accent)
                        .lineLimit(1)
                        .frame(maxWidth: 220)
                }

                WorkbenchAction(
                    session.uploading ? "上传中…" : "上传文件",
                    systemImage: "arrow.up.doc",
                    primary: true,
                    compact: true
                ) {
                    pickingUploadFiles = true
                }
                .disabled(session.selectedBucket.isEmpty || session.uploading)

                WorkbenchAction("刷新", systemImage: "arrow.clockwise", compact: true) {
                    Task { await session.reloadObjects() }
                }
                .disabled(session.selectedBucket.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider().overlay(PanelPalette.track)

            ZStack {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        let needle = session.filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let visible = session.entries.filter {
                            needle.isEmpty || $0.displayName.lowercased().contains(needle)
                        }
                        ForEach(visible) { entry in
                            objectRow(entry)
                            Divider().overlay(PanelPalette.track.opacity(0.5))
                        }
                        if session.canLoadMore {
                            HStack(spacing: 10) {
                                Text("已加载 \(session.entries.count) 个对象，服务端仍有更多内容")
                                    .font(.system(size: 11))
                                    .foregroundStyle(PanelPalette.muted)
                                Spacer()
                                WorkbenchAction(
                                    session.loadingMore ? "正在加载更多…" : "加载更多",
                                    systemImage: "arrow.down.circle",
                                    primary: true,
                                    compact: true
                                ) {
                                    Task { await session.loadMoreObjects() }
                                }
                                .disabled(session.loadingMore || session.busy)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(PanelPalette.raised)
                        } else if !session.entries.isEmpty {
                            Text("共 \(session.entries.count) 项")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(PanelPalette.muted)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                        }
                        if visible.isEmpty && !session.busy {
                            Text("当前目录为空，支持将本地文件直接拖拽至此处上传。")
                                .font(.system(size: 11.5))
                                .foregroundStyle(PanelPalette.muted)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.top, 48)
                        }
                    }
                }

                if dropTargeted {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(PanelPalette.accent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        .background(PanelPalette.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                        .overlay {
                            Label("松开鼠标上传到 \(session.selectedBucket)/\(session.currentPrefix)", systemImage: "icloud.and.arrow.up.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(PanelPalette.accent)
                        }
                        .padding(10)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
                handleDroppedProviders(providers)
            }
        }
    }

    @ViewBuilder
    private func objectRow(_ entry: ObjectStorageEntry) -> some View {
        let isSelected = session.selectedEntry?.id == entry.id
        HStack(spacing: 10) {
            Image(systemName: entry.isFolder ? "folder.fill" : "doc.fill")
                .font(.system(size: 12))
                .foregroundStyle(entry.isFolder ? PanelPalette.accent : PanelPalette.muted)
                .frame(width: 16)

            Text(verbatim: entry.displayName)
                .font(.system(size: 11.5, weight: entry.isFolder ? .medium : .regular, design: .monospaced))
                .lineLimit(1)

            Spacer()

            Text(verbatim: entry.formattedSize)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(PanelPalette.muted)
                .frame(width: 78, alignment: .trailing)

            if !entry.isFolder {
                if entry.isFederatedSQLQueryable {
                    WorkbenchAction("用联邦 SQL (DuckDB) 查询", systemImage: "cylinder.split.1x2", compact: true) {
                        Task { await session.mountEntryInFederatedSQL(entry) }
                    }
                    .disabled(session.busy)
                }
                WorkbenchAction("下载", compact: true) { promptSaveObject(entry) }
                WorkbenchAction("删除", destructive: true, compact: true) { deletingEntry = entry }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(isSelected ? PanelPalette.accent.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            Task { await session.selectEntry(entry) }
        }
    }

    private func promptSaveObject(_ entry: ObjectStorageEntry) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (entry.displayName as NSString).lastPathComponent
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let dest = panel.url {
            Task { await session.downloadEntry(entry, destinationURL: dest) }
        }
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        guard !session.selectedBucket.isEmpty, !providers.isEmpty else { return false }
        Task {
            var urls: [URL] = []
            for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                if let item = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier),
                   let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    urls.append(url)
                } else if let url = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? URL {
                    urls.append(url)
                }
            }
            if !urls.isEmpty {
                await session.uploadFiles(urls: urls)
            }
        }
        return true
    }
}
