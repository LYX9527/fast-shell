import AppKit
import Darwin
import Foundation
import SwiftUI
import WorkbenchConnectors
import WorkbenchUI

extension ObjectStorageEntry {
    /// True when the S3 / OSS object is an analytical dataset directly queryable by Federated DuckDB.
    var isFederatedSQLQueryable: Bool {
        guard !isFolder else { return false }
        let lower = key.lowercased()
        return [
            ".parquet", ".pq", ".csv", ".tsv", ".tab",
            ".json", ".jsonl", ".ndjson",
            ".xlsx", ".xls", ".xlsm", ".xlsb", ".ods"
        ].contains { lower.hasSuffix($0) }
    }
}

extension ObjectStorageWorkbenchSession {
    /// Downloads an S3 / OSS object through the active profile (preserving SigV4 & SSH/K8s tunnels)
    /// into a temporary file and mounts it into `FederatedFileSQLCoordinator.shared` as `s3_<name>`.
    func mountEntryInFederatedSQL(_ entry: ObjectStorageEntry) async {
        guard !selectedBucket.isEmpty, !entry.isFolder else { return }
        let bucketName = selectedBucket
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastshell-duckdb-s3", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        let ext = URL(fileURLWithPath: entry.key).pathExtension
        let safeFile = ext.isEmpty ? "\(UUID().uuidString).dat" : "\(UUID().uuidString).\(ext)"
        let stagedURL = dir.appendingPathComponent(safeFile)

        await downloadEntry(entry, destinationURL: stagedURL)
        guard FileManager.default.fileExists(atPath: stagedURL.path) else { return }

        let stem = URL(fileURLWithPath: entry.displayName).deletingPathExtension().lastPathComponent
        let preferred = "s3_\(stem.isEmpty ? "object" : stem)"
        let display = "s3://\(bucketName)/\(entry.key)"
        FederatedFileSQLCoordinator.shared.mountStagedRemoteFile(
            stagedURL: stagedURL,
            preferredAlias: preferred,
            sourceKind: "s3",
            displaySource: display
        )
        statusBanner = WorkbenchLocalization.string("已将 \(display) 送入联邦 SQL (DuckDB)。")
    }
}

/// Inline S3 / OSS Profile & Bucket Object Browser inside the Federated SQL (DuckDB) panel.
/// Supports selecting any saved ObjectStorage profile (including SSH & K8s tunnels!) and mounting objects as `s3_<name>`.
@MainActor
struct FileSQLS3ObjectPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    var store: ProfileStore? = nil

    @State private var s3Profiles: [ServiceProfile] = []
    @State private var selectedProfileID: UUID?
    @State private var buckets: [ObjectStorageBucketItem] = []
    @State private var selectedBucket: String = ""
    @State private var prefix: String = ""
    @State private var entries: [ObjectStorageEntry] = []
    @State private var loading = false
    @State private var errorMessage: String?

    @State private var activeClient: ObjectStorageClient?
    @State private var tunnelCleanup: (@Sendable () -> Void)?

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "externaldrive.fill.badge.icloud").foregroundStyle(PanelPalette.accent)
                Text("从 S3 / OSS 对象存储挂载至联邦 SQL (DuckDB)")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                WorkbenchAction("关闭", shortcut: .cancelAction) {
                    cleanupTunnel()
                    dismiss()
                }
            }

            if s3Profiles.isEmpty && !loading {
                Text("尚未配置对象存储 (S3 / 阿里云 OSS / 腾讯云 COS / MinIO / R2) 连接。请先在左侧服务列表新建对象存储连接。")
                    .font(.system(size: 12))
                    .foregroundStyle(PanelPalette.muted)
                    .padding(.vertical, 24)
            } else {
                HStack(spacing: 8) {
                    WorkbenchDropdown(
                        localized("S3 连接"),
                        selection: $selectedProfileID,
                        choices: s3Profiles.map { (Optional($0.id), $0.name) }
                    )
                    .frame(width: 220)
                    .onChange(of: selectedProfileID) { _, nextID in
                        if let nextID, let prof = s3Profiles.first(where: { $0.id == nextID }) {
                            Task { await connectProfile(prof) }
                        }
                    }

                    if !buckets.isEmpty {
                        WorkbenchDropdown(
                            localized("Bucket"),
                            selection: $selectedBucket,
                            choices: buckets.map { ($0.name, $0.name) }
                        )
                        .frame(width: 200)
                        .onChange(of: selectedBucket) { _, nextB in
                            prefix = ""
                            Task { await loadObjects(bucket: nextB, prefix: "") }
                        }
                    }

                    if !prefix.isEmpty {
                        WorkbenchAction("上级目录", systemImage: "chevron.left", compact: true) {
                            let parts = prefix.split(separator: "/", omittingEmptySubsequences: true)
                            let parent = parts.count >= 2 ? parts.dropLast().joined(separator: "/") + "/" : ""
                            prefix = parent
                            Task { await loadObjects(bucket: selectedBucket, prefix: parent) }
                        }
                    }

                    Text(verbatim: prefix.isEmpty ? "/" : "/\(prefix)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted)
                        .lineLimit(1)

                    Spacer()
                    if loading {
                        ProgressView().controlSize(.small)
                    }
                }

                if let errorMessage {
                    Text(verbatim: errorMessage)
                        .font(.system(size: 11))
                        .foregroundStyle(PanelPalette.error)
                }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(entries) { entry in
                            HStack(spacing: 8) {
                                Image(systemName: entry.isFolder ? "folder.fill" : "doc.text.fill")
                                    .foregroundStyle(entry.isFolder ? PanelPalette.accent : PanelPalette.muted)
                                    .frame(width: 16)
                                Text(verbatim: entry.displayName)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .lineLimit(1)
                                Spacer()
                                Text(verbatim: entry.formattedSize)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(PanelPalette.muted)
                                if entry.isFolder {
                                    WorkbenchAction("进入", compact: true) {
                                        prefix = entry.key
                                        Task { await loadObjects(bucket: selectedBucket, prefix: entry.key) }
                                    }
                                } else {
                                    WorkbenchAction(
                                        "挂载至 DuckDB",
                                        systemImage: "cylinder.split.1x2",
                                        primary: entry.isFederatedSQLQueryable,
                                        compact: true
                                    ) {
                                        Task { await mountS3Entry(entry) }
                                    }
                                    .disabled(loading)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            Divider().overlay(PanelPalette.track.opacity(0.5))
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(PanelPalette.track) }
            }
        }
        .padding(16)
        .frame(width: 720, height: 460)
        .background(PanelPalette.surface)
        .task {
            await loadSavedS3Profiles()
        }
        .onDisappear {
            cleanupTunnel()
        }
    }

    private func cleanupTunnel() {
        tunnelCleanup?()
        tunnelCleanup = nil
    }

    private func loadSavedS3Profiles() async {
        guard let store else { return }
        loading = true
        defer { loading = false }
        do {
            let all = try await store.serviceProfiles()
            let filtered = all.filter { $0.kind == .objectStorage }
            s3Profiles = filtered
            if let first = filtered.first {
                selectedProfileID = first.id
                await connectProfile(first)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func connectProfile(_ profile: ServiceProfile) async {
        guard let store else { return }
        cleanupTunnel()
        loading = true
        errorMessage = nil
        entries = []
        buckets = []
        do {
            let password = try await store.readServicePassword(for: profile)
            var effective = profile
            if let sshID = profile.sshProfileID {
                let lease = try await SSHTunnelBroker.shared.acquire(
                    sshProfileID: sshID,
                    remoteHost: profile.host,
                    remotePort: profile.port,
                    label: "FileSQL S3 · \(profile.name)"
                )
                tunnelCleanup = { lease.release() }
                effective.runtimeTunnel = .init(
                    connectHost: "127.0.0.1",
                    connectPort: lease.localPort,
                    tlsServerName: profile.host
                )
            } else if let k8sTarget = profile.k8sTunnel,
                      !k8sTarget.targetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let k8sLease = try await K8sTunnelBroker.shared.acquire(target: k8sTarget, using: store)
                tunnelCleanup = { k8sLease.release() }
                effective.runtimeTunnel = .init(
                    connectHost: "127.0.0.1",
                    connectPort: k8sLease.localPort,
                    tlsServerName: profile.host
                )
            }

            let client = try ObjectStorageClient(profile: effective, secretAccessKey: password)
            let defaultBucket = (profile.objectStorage?.defaultBucket ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var discovered: [ObjectStorageBucketItem] = []
            do {
                discovered = try await client.listBuckets()
            } catch {
                if defaultBucket.isEmpty { throw error }
                discovered = [ObjectStorageBucketItem(name: defaultBucket, creationDate: "")]
            }
            if !defaultBucket.isEmpty, !discovered.contains(where: { $0.name == defaultBucket }) {
                discovered.insert(ObjectStorageBucketItem(name: defaultBucket, creationDate: ""), at: 0)
            }
            activeClient = client
            buckets = discovered
            let initialBucket = !defaultBucket.isEmpty ? defaultBucket : (discovered.first?.name ?? "")
            selectedBucket = initialBucket
            prefix = ""
            loading = false
            if !initialBucket.isEmpty {
                await loadObjects(bucket: initialBucket, prefix: "")
            }
        } catch {
            loading = false
            errorMessage = error.localizedDescription
        }
    }

    private func loadObjects(bucket: String, prefix: String) async {
        guard let activeClient, !bucket.isEmpty else { return }
        loading = true
        errorMessage = nil
        do {
            let res = try await activeClient.listObjectsV2(bucket: bucket, prefix: prefix)
            entries = res.entries
            loading = false
        } catch {
            loading = false
            errorMessage = error.localizedDescription
        }
    }

    private func mountS3Entry(_ entry: ObjectStorageEntry) async {
        guard let activeClient, !selectedBucket.isEmpty else { return }
        loading = true
        errorMessage = nil
        do {
            let (data, _) = try await activeClient.getObject(bucket: selectedBucket, key: entry.key, rangeBytes: nil)
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("fastshell-duckdb-s3", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let ext = URL(fileURLWithPath: entry.key).pathExtension
            let fname = ext.isEmpty ? "\(UUID().uuidString).dat" : "\(UUID().uuidString).\(ext)"
            let stagedURL = dir.appendingPathComponent(fname)
            try data.write(to: stagedURL, options: .atomic)

            let stem = URL(fileURLWithPath: entry.displayName).deletingPathExtension().lastPathComponent
            let preferred = "s3_\(stem.isEmpty ? "object" : stem)"
            let display = "s3://\(selectedBucket)/\(entry.key)"
            loading = false
            cleanupTunnel()
            dismiss()
            FederatedFileSQLCoordinator.shared.mountStagedRemoteFile(
                stagedURL: stagedURL,
                preferredAlias: preferred,
                sourceKind: "s3",
                displaySource: display
            )
        } catch {
            loading = false
            errorMessage = error.localizedDescription
        }
    }
}

/// Inline SFTP Remote File Puller inside the Federated SQL (DuckDB) panel.
@MainActor
struct FileSQLSFTPPullSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    let workspace: WorkspaceModel

    @State private var selectedSessionID: UInt64?
    @State private var remotePath: String = ""
    @State private var pulling = false
    @State private var errorMessage: String?

    private var activeRemoteTabs: [SessionTab] {
        workspace.tabs.filter { $0.isConnectedRemoteTerminal }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "server.rack").foregroundStyle(PanelPalette.accent)
                Text("从已连接 SFTP 会话拉取远端数据文件")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
            }

            if activeRemoteTabs.isEmpty {
                Text("当前没有已连接的远程 SSH / SFTP 会话。请先打开一个 SSH 主机连接。")
                    .font(.system(size: 12))
                    .foregroundStyle(PanelPalette.muted)
                    .padding(.vertical, 12)
            } else {
                WorkbenchDropdown(
                    WorkbenchLocalization.string("SSH 会话", locale: locale),
                    selection: $selectedSessionID,
                    choices: activeRemoteTabs.map { (Optional($0.id), "\($0.title) (#\($0.id))") }
                )
                WorkbenchField(
                    label: WorkbenchLocalization.string("远端绝对路径", locale: locale),
                    text: $remotePath,
                    placeholder: "/var/log/events.parquet 或 /data/report.xlsx",
                    autofocus: true
                )
            }

            if let errorMessage {
                Text(verbatim: errorMessage).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            }

            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }
                if !activeRemoteTabs.isEmpty {
                    WorkbenchAction(
                        pulling ? "正在拉取…" : "拉取并挂载至 DuckDB",
                        primary: true,
                        shortcut: .defaultAction
                    ) {
                        Task { await pullAndMount() }
                    }
                    .disabled(pulling || selectedSessionID == nil || remotePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(16)
        .frame(width: 480)
        .background(PanelPalette.surface)
        .onAppear {
            if selectedSessionID == nil {
                selectedSessionID = activeRemoteTabs.first?.id
            }
        }
    }

    private func pullAndMount() async {
        guard let sid = selectedSessionID else { return }
        let cleanRemote = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SFTPPathSafety.isSafeAbsolutePath(cleanRemote) else {
            errorMessage = WorkbenchLocalization.string("请输入以 / 开头的有效远端文件绝对路径。")
            return
        }
        pulling = true
        errorMessage = nil
        do {
            let connector = try workspace.openSFTPConnector(for: sid, queued: true)
            defer { connector.close() }

            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("fastshell-duckdb-sftp", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let remoteURL = URL(fileURLWithPath: cleanRemote)
            let ext = remoteURL.pathExtension
            let stagedURL = dir.appendingPathComponent(
                ext.isEmpty ? "\(UUID().uuidString).dat" : "\(UUID().uuidString).\(ext)"
            )
            FileManager.default.createFile(atPath: stagedURL.path, contents: nil)
            let fd = Darwin.open(stagedURL.path, O_RDWR | O_TRUNC, 0o600)
            guard fd >= 0 else {
                throw DatabaseFileSQLEngine.EngineError(message: WorkbenchLocalization.string("无法创建本机临时文件用于 SFTP 拉取。"))
            }
            do {
                try await connector.performOperation(.init(.download(.stream), path: cleanRemote, descriptor: fd))
                Darwin.close(fd)
            } catch {
                Darwin.close(fd)
                try? FileManager.default.removeItem(at: stagedURL)
                throw error
            }

            let stem = remoteURL.deletingPathExtension().lastPathComponent
            let hostTitle = activeRemoteTabs.first(where: { $0.id == sid })?.title ?? "SFTP"
            pulling = false
            dismiss()
            FederatedFileSQLCoordinator.shared.mountStagedRemoteFile(
                stagedURL: stagedURL,
                preferredAlias: stem.isEmpty ? "sftp_dataset" : stem,
                sourceKind: "sftp",
                displaySource: "\(hostTitle):\(cleanRemote)"
            )
        } catch {
            pulling = false
            errorMessage = error.localizedDescription
        }
    }
}
