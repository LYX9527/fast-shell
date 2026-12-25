import AppKit
import Darwin
import SwiftUI
import UniformTypeIdentifiers
import WorkbenchConnectors

extension OpenSSHConfigImport.Preview {
    func archive(selecting selected: Set<String>, localUser: String) throws -> ConnectionArchive {
        let byAlias = Dictionary(uniqueKeysWithValues: hosts.filter(\.canImport).map { ($0.alias, $0) })
        struct RouteKey: Hashable { let alias: String; let predecessor: UUID? }
        var built: [RouteKey: UUID] = [:]
        var result: [ConnectionProfile] = []

        func build(_ alias: String, predecessor: UUID?, resolving: Set<String>) throws -> UUID {
            let missing = ProfileValidation(message: WorkbenchLocalization.string("跳板引用缺失、存在循环或无法静态迁移。"))
            guard let host = byAlias[alias], !resolving.contains(alias), resolving.count <= 3 else { throw missing }
            var jump = predecessor
            if jump == nil {
                for item in host.jumpAliases {
                    jump = try build(item, predecessor: jump, resolving: resolving.union([alias]))
                }
            } else if !host.jumpAliases.isEmpty { throw missing }
            let key = RouteKey(alias: alias, predecessor: jump)
            if let id = built[key] { return id }
            var draft = ProfileDraft()
            draft.name = predecessor == nil ? host.alias : WorkbenchLocalization.string("\(host.alias)（跳板）")
            draft.host = host.hostname
            draft.user = host.user ?? localUser
            draft.port = String(host.port)
            draft.jumpID = jump
            draft.authentication = host.identityFiles.contains { $0.lowercased() != "none" } ? .key : .password
            let profile = try draft.validated()
            built[key] = profile.id
            result.append(profile)
            return profile.id
        }
        for host in hosts where selected.contains(host.id) { _ = try build(host.alias, predecessor: nil, resolving: []) }
        return ConnectionArchive(profiles: result)
    }
}

private struct ConnectionsDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json, .data] }
    let data: Data
    init(_ data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents, bytes.count <= EncryptedBackupArchive.maxEnvelopeBytes else {
            throw CocoaError(.fileReadCorruptFile)
        }
        data = bytes
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

@MainActor
struct ConnectionMigrationPanel: View {
    private enum Source: Equatable, Sendable {
        case openSSH, openSSHIncludes, fastShell, navicat
        case competitor(CompetitorImportSource)
        case fsbackup

        var cap: Int {
            switch self {
            case .openSSH, .openSSHIncludes: OpenSSHConfigImport.maxInputBytes
            case .fastShell: ConnectionArchive.maxBytes
            case .navicat: NavicatConfigImport.maxBytes
            case .competitor: CompetitorMigrationImporters.maxInputBytes
            case .fsbackup: EncryptedBackupArchive.maxEnvelopeBytes
            }
        }

        var fileTypes: [UTType] {
            switch self {
            case .openSSH, .openSSHIncludes: [.item]
            case .fastShell: [.json]
            case .navicat: [UTType(filenameExtension: "ncx") ?? .data]
            case .competitor: [.item]
            case .fsbackup: [UTType(filenameExtension: "fsbackup") ?? .data, .json, .item]
            }
        }

        var allowsMultiple: Bool {
            switch self {
            case .openSSHIncludes, .competitor: true
            default: false
            }
        }
    }
    let store: ProfileStore
    let groups: [ConnectionGroup]
    let didImport: () -> Void
    let didImportDatabases: (UUID?) -> Void
    @EnvironmentObject private var databases: DatabaseWorkbenchModel
    @EnvironmentObject private var vectorDBs: VectorDBWorkbenchModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var source = Source.openSSH
    @State private var picking = false
    @State private var exporting = false
    @State private var document: ConnectionsDocument?
    @State private var preview: OpenSSHConfigImport.Preview?
    @State private var sshRoot: Data?
    @State private var archive: ConnectionArchive?
    @State private var ncx: [NavicatConfigImport.Entry]?
    @State private var selectedNCX: Set<Int> = []
    @State private var saveNCXPasswords = true
    @State private var competitorEntries: [CompetitorImportedEntry]?
    @State private var selectedCompetitors: Set<UUID> = []
    @State private var pendingFSBackupBytes: Data?
    @State private var showingExportEncryptedPrompt = false
    @State private var backupMasterPassword = ""
    @State private var exportingEncrypted = false
    @State private var destinationGroup: UUID?
    @State private var importSummaryText: String?
    @State private var selected: Set<String> = []
    @State private var dropTargeted = false
    @State private var busy = false
    @State private var message: String?
    private let localUser = NSUserName()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("配置导入、竞品一键搬家与加密备份").font(.title3.weight(.semibold))
            Text("支持 OpenSSH、Navicat、Xshell、FinalShell、Termius、SecureCRT、DBeaver、AnotherRDM 一键搬家，以及与 Windows 互通的 FSBK1 全量加密备份 (.fsbackup)。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            HStack(spacing: 6) {
                WorkbenchAction("OpenSSH…", compact: true) { choose(.openSSH) }
                WorkbenchAction("Navicat NCX…", compact: true) { choose(.navicat) }
                WorkbenchMenuButton(label: WorkbenchLocalization.string("竞品一键搬家…", locale: locale), items: {
                    CompetitorImportSource.allCases.map { src in
                        WorkbenchPopupItem(src.title, icon: "arrow.right.doc.on.clipboard") {
                            choose(.competitor(src))
                        }
                    }
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: "shippingbox.and.arrow.backward").font(.system(size: 11))
                        Text("竞品搬家…").font(.system(size: 11.5, weight: .medium))
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                    }
                    .padding(.horizontal, 8).frame(height: 25)
                }
                .buttonStyle(WorkbenchButton(ink: PanelPalette.accent, fill: PanelPalette.listing))
                WorkbenchAction("FastShell JSON…", compact: true) { choose(.fastShell) }
                Spacer(minLength: 0)
                WorkbenchMenuButton(label: WorkbenchLocalization.string("备份与导出", locale: locale), items: {
                    [
                        WorkbenchPopupItem(WorkbenchLocalization.string("导出 FSBK1 全量加密备份 (.fsbackup)…", locale: locale), icon: "lock.shield") {
                            resetPreviewStates()
                            showingExportEncryptedPrompt = true
                        },
                        WorkbenchPopupItem(WorkbenchLocalization.string("恢复 FSBK1 全量加密备份 (.fsbackup)…", locale: locale), icon: "arrow.counterclockwise.icloud") {
                            choose(.fsbackup)
                        },
                        WorkbenchPopupItem(WorkbenchLocalization.string("导出无凭据连接配置 (.json)…", locale: locale), icon: "square.and.arrow.up", separator: true) {
                            export()
                        }
                    ]
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: "lock.doc").font(.system(size: 11))
                        Text("加密备份 / 导出…").font(.system(size: 11.5, weight: .medium))
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                    }
                    .padding(.horizontal, 8).frame(height: 25)
                }
                .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: PanelPalette.listing))
            }.disabled(busy)
            if showingExportEncryptedPrompt {
                encryptedBackupPromptSection(isRestore: false)
            } else if pendingFSBackupBytes != nil {
                encryptedBackupPromptSection(isRestore: true)
            } else if let preview {
                WorkbenchAction("选择 Include 文件…", compact: true) { choose(.openSSHIncludes) }
                    .disabled(busy || sshRoot == nil)
                note("仅支持无条件的字面绝对路径。请一次选齐所有 Include 文件；不会自动读取其他路径。")
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(preview.warnings.enumerated()), id: \.offset) { _, text in note(verbatim: text, warning: true) }
                        if preview.hosts.isEmpty { note("此文件没有可预览的静态主机别名。") }
                        ForEach(preview.hosts) { row($0) }
                    }.padding(10)
                }.frame(minHeight: 220, maxHeight: 340)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                note("已选 \(selected.count) 项。导入会同时包含必要的跳板；现有连接不会被覆盖。")
            } else if let archive {
                archivePreview(archive)
            } else if let ncx {
                navicatPreview(ncx)
            } else if let competitorEntries {
                competitorPreview(competitorEntries)
            } else if let importSummaryText {
                note(verbatim: importSummaryText).frame(maxWidth: .infinity, minHeight: 100, alignment: .leading)
                    .accessibilityAddTraits(.updatesFrequently)
            } else {
                migrationDropZone
            }
            if let message { note(verbatim: message, warning: true).accessibilityAddTraits(.updatesFrequently) }
            WorkbenchFormActions {
                WorkbenchAction("关闭", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                if showingExportEncryptedPrompt {
                    WorkbenchAction(busy ? "加密中…" : "生成加密备份…", primary: true) {
                        exportEncryptedFSBackup()
                    }.disabled(busy || backupMasterPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } else if pendingFSBackupBytes != nil {
                    WorkbenchAction(busy ? "解密恢复中…" : "解密并合并恢复", primary: true) {
                        restoreEncryptedFSBackup()
                    }.disabled(busy || backupMasterPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } else if competitorEntries != nil {
                    WorkbenchAction(busy ? "搬家中…" : "确认导入", primary: true) {
                        importCompetitors()
                    }.disabled(busy || selectedCompetitors.isEmpty)
                } else if preview != nil || archive != nil || ncx != nil {
                    WorkbenchAction(busy ? "处理中…" : "确认导入", primary: true) {
                        if ncx == nil { performImport() } else { importNavicat() }
                    }.disabled(busy || (ncx != nil ? selectedNCX.isEmpty : archive == nil && selected.isEmpty))
                }
            }
        }.padding(18).frame(width: 640)
            .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
            .interactiveDismissDisabled(busy)
            .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
                handleDroppedFileProviders(providers)
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: source.fileTypes,
                          allowsMultipleSelection: source.allowsMultiple) { result in
                let kind = source
                switch result {
                case let .success(urls):
                    if kind == .openSSHIncludes { readIncludes(urls) }
                    else if case let .competitor(compSource) = kind { readCompetitorFiles(urls, source: compSource) }
                    else if let url = urls.first { read(url, as: kind) }
                case .failure: message = WorkbenchLocalization.string("未能打开所选文件。", locale: locale)
                }
            }
            .fileExporter(
                isPresented: $exporting,
                document: document,
                contentType: exportingEncrypted ? (UTType(filenameExtension: "fsbackup") ?? .data) : .json,
                defaultFilename: exportingEncrypted ? "FastShell-vault.fsbackup" : "FastShell-connections"
            ) { result in
                if case .failure = result { message = WorkbenchLocalization.string("未能写入导出文件。", locale: locale) }
                document = nil
                exportingEncrypted = false
            }
    }

    private var migrationDropZone: some View {
        VStack(spacing: 8) {
            Image(systemName: dropTargeted ? "tray.and.arrow.down.fill" : "square.and.arrow.down.on.square")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(dropTargeted ? PanelPalette.copper : PanelPalette.accent)
            Text("拖入配置文件或整个配置文件夹即可自动嗅探识别")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(PanelPalette.ink)
            Text("自动识别：FSBK1 (.fsbackup) · FastShell (.json) · Navicat (.ncx) · OpenSSH (config) · FinalShell 目录 (含密码解密) · DBeaver 目录 (含 credentials-config.json 解密) · Termius · SecureCRT (.ini/.xml) · Xshell (.xsh) · AnotherRDM (JSON/Base64)")
                .font(.system(size: 10.5))
                .foregroundStyle(PanelPalette.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(maxWidth: .infinity, minHeight: 132)
        .background(
            dropTargeted ? PanelPalette.selected : PanelPalette.listing,
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    dropTargeted ? PanelPalette.copper : PanelPalette.edge,
                    style: StrokeStyle(lineWidth: dropTargeted ? 1.5 : 1, dash: [5, 4])
                )
        }
    }

    private func handleDroppedFileProviders(_ providers: [NSItemProvider]) -> Bool {
        guard !busy, !providers.isEmpty else { return false }
        Task {
            var urls: [URL] = []
            for provider in providers.prefix(64) {
                if let item = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier),
                   let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    urls.append(url)
                } else if let url = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? URL {
                    urls.append(url)
                }
            }
            guard !urls.isEmpty else { return }
            autoSniffDroppedURLs(urls)
        }
        return true
    }

    private func autoSniffDroppedURLs(_ urls: [URL]) {
        busy = true
        resetPreviewStates()
        let user = localUser
        Task {
            defer { busy = false }
            do {
                let detected = try await Task.detached(priority: .userInitiated) {
                    try CompetitorMigrationImporters.autoDetectAndParseDroppedURLs(urls, localUser: user)
                }.value
                switch detected {
                case let .fsbackup(bytes):
                    pendingFSBackupBytes = bytes
                case let .navicat(entries):
                    ncx = entries
                    selectedNCX = Set(entries.filter { $0.profile != nil }.map(\.id))
                case let .fastShellArchive(arch):
                    archive = arch
                case let .openSSH(rootBytes, parsed):
                    sshRoot = rootBytes
                    preview = parsed
                    selected = Set(parsed.hosts.filter(\.canImport).map(\.id))
                case let .competitors(items):
                    competitorEntries = items
                    selectedCompetitors = Set(items.map(\.id))
                }
            } catch {
                message = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("无法识别拖入的文件或目录。", locale: locale)
            }
        }
    }

    private func archivePreview(_ archive: ConnectionArchive) -> some View {
        let lines = archive.previewLines
        return VStack(alignment: .leading, spacing: 8) {
            Text("FastShell 配置 · 版本 \(archive.version)").font(.headline)
            note("\(archive.totalConnectionCount) 个连接 · \(archive.groups.count) 个分组 · \(archive.forwards.count) 个转发模板")
            let breakdown = archiveModuleBreakdown(archive)
            if !breakdown.isEmpty {
                note(verbatim: breakdown)
            }
            if archive.skippedCrossPlatformCount > 0 {
                note("已自动跳过 \(archive.skippedCrossPlatformCount) 个与当前系统路径或设备不兼容的条目。", warning: true)
            }
            note("按新连接合并导入；同名分组自动复用，完全重复的连接将自动跳过。不连接服务器，也不启动端口转发。")
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(lines) { line in
                        Text(verbatim: "[\(line.category)] \(line.name) · \(line.address)")
                            .font(.system(size: 11)).lineLimit(1)
                    }
                }
            }.frame(maxHeight: 185)
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
    }

    private func archiveModuleBreakdown(_ archive: ConnectionArchive) -> String {
        var parts: [String] = []
        if !archive.profiles.isEmpty { parts.append("SSH \(archive.profiles.count)") }
        if !archive.databases.isEmpty { parts.append("\(WorkbenchLocalization.string("数据库", locale: locale)) \(archive.databases.count)") }
        if !archive.services.isEmpty { parts.append("\(WorkbenchLocalization.string("中间件", locale: locale)) \(archive.services.count)") }
        if !archive.vectorDBs.isEmpty { parts.append("\(WorkbenchLocalization.string("向量数据库", locale: locale)) \(archive.vectorDBs.count)") }
        if !archive.rdpProfiles.isEmpty { parts.append("RDP \(archive.rdpProfiles.count)") }
        if !archive.externalProfiles.isEmpty { parts.append("\(WorkbenchLocalization.string("扩展终端/桌面", locale: locale)) \(archive.externalProfiles.count)") }
        return parts.joined(separator: " · ")
    }

    private func navicatPreview(_ entries: [NavicatConfigImport.Entry]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    if entries.isEmpty { note("没有可预览的连接条目。") }
                    ForEach(entries) { entry in navicatRow(entry) }
                }.padding(9)
            }.frame(minHeight: 170, maxHeight: 300)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            HStack(spacing: 8) {
                Text("导入到分组").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                WorkbenchDropdown(WorkbenchLocalization.string("导入到分组", locale: locale), selection: $destinationGroup,
                                  choices: ConnectionGroupTree(groups).choices)
                    .frame(maxWidth: 190)
                Spacer()
                Text("已选 \(selectedNCX.count) 项").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            }
            WorkbenchCheckbox("将文件中兼容的密码加密保存在本机", isOn: $saveNCXPasswords)
                .disabled(!entries.contains { $0.profile != nil && $0.hasPassword })
            note("兼容 Navicat 12/15+ 格式（含 PostgreSQL、MySQL、MariaDB、SQLite、SQL Server、Oracle 及 SSH 隧道）。")
        }.disabled(busy)
    }

    private func navicatRow(_ entry: NavicatConfigImport.Entry) -> some View {
        HStack(alignment: .top, spacing: 8) {
            WorkbenchCheckbox(isOn: Binding(get: { selectedNCX.contains(entry.id) }, set: { value in
                if value { selectedNCX.insert(entry.id) } else { selectedNCX.remove(entry.id) }
            })).accessibilityLabel(Text(verbatim: entry.name)).disabled(entry.profile == nil)
            Image(systemName: entry.profile?.engine.symbol ?? "exclamationmark.circle")
                .foregroundStyle(entry.profile == nil ? PanelPalette.warning : PanelPalette.accent).frame(width: 17)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(verbatim: entry.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 0)
                    Text(verbatim: entry.kind).font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
                if let profile = entry.profile {
                    note(verbatim: profile.address)
                    if let tunnel = entry.sshTunnel {
                        note("SSH 隧道：\(tunnel.endpointSummary)")
                    }
                    if profile.engine != .sqlite { note(entry.hasPassword ? "文件包含密码" : "文件未包含密码") }
                }
                if let warning = entry.warning { note(verbatim: warning, warning: true) }
            }
        }.padding(7).background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 5))
    }

    private func row(_ host: OpenSSHConfigImport.Host) -> some View {
        HStack(alignment: .top, spacing: 8) {
            WorkbenchCheckbox(isOn: Binding(get: { selected.contains(host.id) }, set: { value in
                if value { selected.insert(host.id) } else { selected.remove(host.id) }
            })).accessibilityLabel(Text(verbatim: host.alias)).disabled(!host.canImport || busy)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(verbatim: host.alias).font(.system(size: 12, weight: .semibold))
                    Spacer()
                    note(host.canImport ? "可导入" : "无法迁移", warning: !host.canImport)
                }
                let address = "\(host.user ?? localUser) @ \(host.hostname) : \(host.port)"
                if host.user == nil {
                    note("\(address)  ·  本机用户名")
                } else {
                    note(verbatim: address)
                }
                if !host.identityFiles.isEmpty { note("身份文件：\(host.identityFiles.joined(separator: " · "))") }
                if !host.jumpAliases.isEmpty { note("ProxyJump：\(host.jumpAliases.joined(separator: " → "))") }
                ForEach(Array(host.warnings.enumerated()), id: \.offset) { _, warning in note(verbatim: warning, warning: true) }
            }
        }.padding(7).background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 5))
    }

    private func note(_ resource: LocalizedStringResource, warning: Bool = false) -> some View {
        styledNote(Text(resource), warning: warning)
    }

    private func note(verbatim text: String, warning: Bool = false) -> some View {
        styledNote(Text(verbatim: text), warning: warning)
    }

    private func styledNote(_ text: Text, warning: Bool) -> some View {
        text.font(.system(size: 11)).foregroundStyle(warning ? PanelPalette.warning : PanelPalette.muted)
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }

    private func choose(_ kind: Source) { source = kind; picking = true }

    private func resetPreviewStates() {
        message = nil
        preview = nil
        sshRoot = nil
        archive = nil
        ncx = nil
        competitorEntries = nil
        pendingFSBackupBytes = nil
        showingExportEncryptedPrompt = false
        importSummaryText = nil
        selected = []
        selectedNCX = []
        selectedCompetitors = []
        saveNCXPasswords = true
        destinationGroup = nil
    }

    private func encryptedBackupPromptSection(isRestore: Bool) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: "lock.shield.fill").foregroundStyle(PanelPalette.accent)
                Text(isRestore ? "恢复 FSBK1 全量加密备份 (.fsbackup)" : "导出 FSBK1 全量加密备份 (.fsbackup)")
                    .font(.system(size: 13, weight: .semibold))
            }
            note(isRestore
                 ? "请输入备份文件的主密码。解密后将以无损合并方式恢复连接、分组、加密密码、SSH 密钥保险库、命令片段、已存 SQL 与环境等级（与 Windows 端备份格式 100% 兼容）。"
                 : "使用 Argon2id + AES-256-GCM 零知识加密打包全模块连接、保存的密码、SSH 密钥保险库、命令片段、已存 SQL 与环境等级。请妥善保管主密码。")
            WorkbenchField(
                label: WorkbenchLocalization.string("备份主密码", locale: locale),
                text: $backupMasterPassword,
                placeholder: WorkbenchLocalization.string("输入加密主密码…", locale: locale),
                secure: true
            )
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
    }

    private func competitorPreview(_ entries: [CompetitorImportedEntry]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    if entries.isEmpty { note("未在所选文件中识别到可迁移的连接条目。") }
                    ForEach(entries) { entry in
                        HStack(spacing: 8) {
                            WorkbenchCheckbox(isOn: Binding(
                                get: { selectedCompetitors.contains(entry.id) },
                                set: { v in if v { selectedCompetitors.insert(entry.id) } else { selectedCompetitors.remove(entry.id) } }
                            )).accessibilityLabel(Text(verbatim: entry.name))
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(verbatim: entry.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                                    Spacer()
                                    Text(verbatim: entry.categoryLabel).font(.system(size: 10.5)).foregroundStyle(PanelPalette.accent)
                                }
                                note(verbatim: entry.endpointSummary)
                            }
                        }
                        .padding(7)
                        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 5))
                    }
                }.padding(9)
            }
            .frame(minHeight: 170, maxHeight: 300)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))

            HStack(spacing: 8) {
                Text("导入到分组").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                WorkbenchDropdown(WorkbenchLocalization.string("导入到分组", locale: locale), selection: $destinationGroup,
                                  choices: ConnectionGroupTree(groups).choices)
                    .frame(maxWidth: 190)
                Spacer()
                Text("已选 \(selectedCompetitors.count) / \(entries.count) 项")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            }
        }.disabled(busy)
    }

    private func read(_ url: URL, as kind: Source) {
        busy = true
        resetPreviewStates()
        Task {
            defer { busy = false }
            do {
                if kind == .fsbackup {
                    let bytes = try await Task.detached(priority: .userInitiated) {
                        try readSelectedConnectionFile(url, cap: EncryptedBackupArchive.maxEnvelopeBytes)
                    }.value
                    pendingFSBackupBytes = bytes
                    return
                }
                if kind == .navicat {
                    guard url.pathExtension.caseInsensitiveCompare("ncx") == .orderedSame else { throw ProfileValidation(message: WorkbenchLocalization.string("请选择 Navicat 导出的 .ncx 文件。", locale: locale)) }
                    let entries = try await Task.detached(priority: .userInitiated) {
                        try NavicatConfigImport.parse(readSelectedConnectionFile(url, cap: NavicatConfigImport.maxBytes))
                    }.value
                    ncx = entries
                    selectedNCX = Set(entries.filter { $0.profile != nil }.map(\.id))
                    return
                }
                let data = try await Task.detached(priority: .userInitiated) { try readSelectedConnectionFile(url, cap: kind.cap) }.value
                switch kind {
                case .openSSH:
                    let parsed = try await Task.detached(priority: .userInitiated) { try OpenSSHConfigImport.parse(data) }.value
                    sshRoot = data
                    preview = parsed
                    selected = Set(parsed.hosts.filter(\.canImport).map(\.id))
                case .fastShell: archive = try ConnectionArchive.decode(data)
                case .navicat, .openSSHIncludes, .competitor, .fsbackup: break
                }
            } catch { message = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("无法读取配置文件。", locale: locale) }
        }
    }

    private func readCompetitorFiles(_ urls: [URL], source compSource: CompetitorImportSource) {
        guard !urls.isEmpty else { return }
        busy = true
        resetPreviewStates()
        let user = localUser
        Task {
            defer { busy = false }
            do {
                let parsed = try await Task.detached(priority: .userInitiated) {
                    var all: [CompetitorImportedEntry] = []
                    for url in urls.prefix(128) {
                        let data = try readSelectedConnectionFile(url, cap: CompetitorMigrationImporters.maxInputBytes)
                        let items = try CompetitorMigrationImporters.parse(data, fileName: url.lastPathComponent, fileURL: url, as: compSource, localUser: user)
                        all.append(contentsOf: items)
                    }
                    return all
                }.value
                competitorEntries = parsed
                selectedCompetitors = Set(parsed.map(\.id))
            } catch {
                message = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("未能解析所选竞品配置文件。", locale: locale)
            }
        }
    }

    private func importCompetitors() {
        guard let competitorEntries, !selectedCompetitors.isEmpty, !busy else { return }
        let chosen = competitorEntries.filter { selectedCompetitors.contains($0.id) }
        let group = groups.contains { $0.id == destinationGroup } ? destinationGroup : nil
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                await databases.load()
                var existingSSH = try await store.profiles()
                var importedCount = 0

                func resolveOrCreateSSHTunnel(_ tunnel: CompetitorSSHTunnel?, labelName: String) async throws -> UUID? {
                    guard let tunnel else { return nil }
                    if let hit = existingSSH.first(where: {
                        $0.host.caseInsensitiveCompare(tunnel.host) == .orderedSame && $0.port == tunnel.port && $0.user == tunnel.user
                    }) {
                        return hit.id
                    }
                    var draft = ProfileDraft()
                    draft.name = String("\(labelName) · SSH".prefix(80))
                    draft.host = tunnel.host
                    draft.port = String(tunnel.port)
                    draft.user = tunnel.user.isEmpty ? localUser : tunnel.user
                    draft.groupID = group
                    draft.icon = .bastion
                    draft.authentication = .password
                    let sshProf = try draft.validated()
                    let cred: ConnectionCredential? = tunnel.password.flatMap { $0.isEmpty ? nil : .password($0) }
                    existingSSH = try await store.save(sshProf, credential: cred)
                    return sshProf.id
                }

                var dbBatch: [NewJDBCConnection] = []
                var groupCache = (try? await store.catalog().groups) ?? groups
                func ensureGroupPath(_ segments: [String], baseParent: UUID?) async -> UUID? {
                    var parent = baseParent
                    for seg in segments.prefix(ConnectionGroup.maxDepth - 1) {
                        guard let clean = try? ConnectionGroup.validatedName(seg) else { continue }
                        if let existing = groupCache.first(where: { $0.parentID == parent && $0.name == clean }) {
                            parent = existing.id
                        } else if let cat = try? await store.createGroup(named: clean, parentID: parent, icon: .folder) {
                            groupCache = cat.groups
                            parent = groupCache.first(where: { $0.parentID == parent && $0.name == clean })?.id ?? parent
                        }
                    }
                    return parent
                }

                for entry in chosen {
                    let targetGroup = entry.groupPath.isEmpty ? group : await ensureGroupPath(entry.groupPath, baseParent: group)
                    switch entry.payload {
                    case let .ssh(prof, pw):
                        let withGroup = ConnectionProfile(
                            id: prof.id, name: prof.name, host: prof.host, port: prof.port,
                            user: prof.user, authentication: prof.authentication,
                            jumpID: prof.jumpID, groupID: targetGroup, icon: prof.icon
                        )
                        existingSSH = try await store.save(withGroup, credential: pw.map { .password($0) })
                        importedCount += 1
                    case let .telnet(ext):
                        var copy = ext
                        copy.groupID = targetGroup
                        try await store.saveExternal(copy, replacing: nil, password: .keep)
                        importedCount += 1
                    case let .database(dbProf, dbPw, tunnel):
                        let sshID = try await resolveOrCreateSSHTunnel(tunnel, labelName: dbProf.name)
                        let reimported = dbProf.reimported(id: UUID(), groupID: targetGroup, sshProfileID: sshID)
                        dbBatch.append(NewJDBCConnection(profile: reimported, password: dbPw))
                        importedCount += 1
                    case let .redis(svcProf, pw, tunnel):
                        let sshID = try await resolveOrCreateSSHTunnel(tunnel, labelName: svcProf.name)
                        var copy = svcProf
                        copy.groupID = targetGroup
                        copy.sshProfileID = sshID
                        let pwChange: ProfileStore.ServicePasswordChange = (pw?.isEmpty == false) ? .replace(pw!) : .keep
                        _ = try await store.saveServiceProfile(copy, editing: nil, password: pwChange)
                        importedCount += 1
                    }
                }
                if !dbBatch.isEmpty {
                    try await databases.importConnections(dbBatch)
                }
                await databases.refreshSSHHosts()
                didImport()
                didImportDatabases(group)
                self.competitorEntries = nil
                self.selectedCompetitors = []
                importSummaryText = WorkbenchLocalization.string("已成功从竞品配置迁移 \(importedCount) 个连接。", locale: locale)
            } catch {
                message = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("竞品配置迁移失败。", locale: locale)
            }
        }
    }

    private func exportEncryptedFSBackup() {
        let pw = backupMasterPassword
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                let encryptedData = try await EncryptedBackupArchive.exportBackupBytes(
                    masterPassword: pw, store: store, databases: databases, vectorDBs: vectorDBs
                )
                showingExportEncryptedPrompt = false
                backupMasterPassword = ""
                exportingEncrypted = true
                document = ConnectionsDocument(encryptedData)
                exporting = true
            } catch {
                message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func restoreEncryptedFSBackup() {
        guard let bytes = pendingFSBackupBytes else { return }
        let pw = backupMasterPassword
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                let summary = try await EncryptedBackupArchive.restoreBackupBytes(
                    bytes, masterPassword: pw, store: store, databases: databases, vectorDBs: vectorDBs
                )
                pendingFSBackupBytes = nil
                backupMasterPassword = ""
                didImport()
                importSummaryText = WorkbenchLocalization.string(
                    "FSBK1 加密备份恢复完成：新增 \(summary.connectionsImported) 个连接、\(summary.secretsRestored) 项加密凭据、\(summary.snippetsRestored) 条命令片段、\(summary.savedQueriesRestored) 条 SQL 查询、\(summary.sshKeysRestored) 把 SSH 密钥（自动跳过 \(summary.skippedDuplicates) 个重复项）。",
                    locale: locale
                )
            } catch {
                message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func readIncludes(_ urls: [URL]) {
        guard !busy, let sshRoot, !urls.isEmpty else { return }
        guard urls.count <= OpenSSHConfigImport.maxIncludeFiles else {
            message = WorkbenchLocalization.string("最多可选择 16 个 Include 文件。", locale: locale)
            return
        }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                let parsed = try await Task.detached(priority: .userInitiated) {
                    var remaining = OpenSSHConfigImport.maxInputBytes - sshRoot.count
                    var files: [String: Data] = [:]
                    for url in urls where files[url.path] == nil {
                        let bytes = try readSelectedConnectionFile(url, cap: remaining)
                        remaining -= bytes.count
                        files[url.path] = bytes
                    }
                    return try OpenSSHConfigImport.parse(sshRoot, selectedIncludes: files)
                }.value
                preview = parsed
                selected = Set(parsed.hosts.filter(\.canImport).map(\.id))
            } catch {
                message = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("无法读取配置文件。", locale: locale)
            }
        }
    }

    private func performImport() {
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                guard let input = try archive ?? preview?.archive(selecting: selected, localUser: localUser) else { return }
                await databases.load()
                await vectorDBs.load()
                var report = try await store.importConnectionArchive(input)

                // Import Database connections with group & SSH tunnel ID remapping + duplicate skipping.
                if !input.databases.isEmpty {
                    var knownDBs = databases.profiles
                    var dbAdditions: [NewJDBCConnection] = []
                    for incomingDB in input.databases {
                        if incomingDB.engine == .sqlite && !incomingDB.database.hasPrefix("/") {
                            report.skippedIncompatible += 1
                            continue
                        }
                        let mappedGroup = incomingDB.groupID.flatMap { report.groupIDMap[$0] }
                        let mappedSSH = incomingDB.sshProfileID.flatMap { report.sshIDMap[$0] }
                        let candidate = incomingDB.reimported(id: UUID(), groupID: mappedGroup, sshProfileID: mappedSSH)
                        if let dup = knownDBs.first(where: {
                            $0.engine == candidate.engine
                                && $0.name == candidate.name
                                && $0.host.caseInsensitiveCompare(candidate.host) == .orderedSame
                                && $0.port == candidate.port
                                && $0.database == candidate.database
                                && $0.user == candidate.user
                                && $0.groupID == candidate.groupID
                                && $0.sshProfileID == candidate.sshProfileID
                        }) {
                            report.profileIDMap[incomingDB.id] = dup.id
                            report.skippedDuplicates += 1
                        } else {
                            knownDBs.append(candidate)
                            report.profileIDMap[incomingDB.id] = candidate.id
                            dbAdditions.append(NewJDBCConnection(profile: candidate, password: nil))
                        }
                    }
                    if !dbAdditions.isEmpty {
                        try await databases.importConnections(dbAdditions)
                        report.importedDatabases = dbAdditions.count
                    }
                }

                // Import VectorDB connections with group ID remapping + duplicate skipping.
                if !input.vectorDBs.isEmpty {
                    var knownVectorDBs = vectorDBs.profiles
                    var vdbAdditions: [VectorDBProfile] = []
                    for incomingVDB in input.vectorDBs {
                        let mappedGroup = incomingVDB.groupID.flatMap { report.groupIDMap[$0] }
                        let candidate = incomingVDB.reimported(id: UUID(), groupID: mappedGroup)
                        if let dup = knownVectorDBs.first(where: {
                            $0.engine == candidate.engine
                                && $0.scheme == candidate.scheme
                                && $0.name == candidate.name
                                && $0.host.caseInsensitiveCompare(candidate.host) == .orderedSame
                                && $0.port == candidate.port
                                && $0.database == candidate.database
                                && $0.username == candidate.username
                                && $0.groupID == candidate.groupID
                        }) {
                            report.profileIDMap[incomingVDB.id] = dup.id
                            report.skippedDuplicates += 1
                        } else {
                            knownVectorDBs.append(candidate)
                            report.profileIDMap[incomingVDB.id] = candidate.id
                            vdbAdditions.append(candidate)
                        }
                    }
                    if !vdbAdditions.isEmpty {
                        try await vectorDBs.importConnections(vdbAdditions)
                        report.importedVectorDBs = vdbAdditions.count
                    }
                }

                input.applyRestoredMetadata(groupIDMap: report.groupIDMap, profileIDMap: report.profileIDMap)
                await databases.refreshSSHHosts()
                didImport()
                preview = nil
                sshRoot = nil
                archive = nil
                selected = []
                importSummaryText = formatArchiveImportSummary(report)
            } catch { message = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("未能导入。没有修改现有配置。", locale: locale) }
        }
    }

    private func formatArchiveImportSummary(_ report: ProfileStore.ArchiveImportReport) -> String {
        var sentences: [String] = [
            WorkbenchLocalization.string("已导入 \(report.totalImportedConnections) 个连接。", locale: locale)
        ]
        if report.importedForwards > 0 {
            sentences.append(WorkbenchLocalization.string("导入 \(report.importedForwards) 个端口转发模板。", locale: locale))
        }
        if report.createdGroups > 0 || report.reusedGroups > 0 {
            sentences.append(WorkbenchLocalization.string("新建 \(report.createdGroups) 个分组，复用 \(report.reusedGroups) 个同名分组。", locale: locale))
        }
        if report.skippedDuplicates > 0 {
            sentences.append(WorkbenchLocalization.string("自动跳过 \(report.skippedDuplicates) 个重复条目。", locale: locale))
        }
        if report.skippedIncompatible > 0 {
            sentences.append(WorkbenchLocalization.string("跳过 \(report.skippedIncompatible) 个与当前系统不兼容的本机路径或设备条目。", locale: locale))
        }
        return sentences.joined(separator: " ")
    }

    private func importNavicat() {
        guard let ncx, !selectedNCX.isEmpty, !busy else { return }
        let selected = selectedNCX
        let savePasswords = saveNCXPasswords
        let group = groups.contains { $0.id == destinationGroup } ? destinationGroup : nil
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                struct SSHMatchKey: Hashable {
                    let host: String
                    let port: UInt16
                    let user: String
                }
                var existingSSH = try await store.profiles()
                var sshIndex: [SSHMatchKey: UUID] = [:]
                for ssh in existingSSH {
                    let key = SSHMatchKey(host: ssh.host.lowercased(), port: ssh.port, user: ssh.user)
                    if sshIndex[key] == nil { sshIndex[key] = ssh.id }
                }

                var boundSSHIDs: [Int: UUID] = [:]
                var createdSSHCount = 0
                var reusedSSHCount = 0
                var savedSSHPasswords = 0
                var failedSSHPasswords = 0

                for entry in ncx where selected.contains(entry.id) {
                    guard entry.profile != nil, let tunnel = entry.sshTunnel else { continue }
                    let key = SSHMatchKey(host: tunnel.host.lowercased(), port: tunnel.port, user: tunnel.user)
                    if let matchedID = sshIndex[key] {
                        boundSSHIDs[entry.id] = matchedID
                        reusedSSHCount += 1
                        continue
                    }

                    var sshPassword: String?
                    if savePasswords && tunnel.hasPassword {
                        if let decoded = try? tunnel.importedPassword(), !decoded.isEmpty {
                            sshPassword = decoded
                        } else {
                            failedSSHPasswords += 1
                        }
                    }

                    var draft = ProfileDraft()
                    let rawTitle = WorkbenchLocalization.string("\(entry.name) · SSH 隧道", locale: locale)
                    draft.name = String(rawTitle.prefix(80))
                    draft.host = tunnel.host
                    draft.port = String(tunnel.port)
                    draft.user = tunnel.user
                    draft.groupID = group
                    draft.icon = .bastion
                    draft.authentication = (sshPassword == nil && tunnel.prefersAgent) ? .agent : .password
                    let sshProfile = try draft.validated()
                    let credential: ConnectionCredential? = sshPassword.map { .password($0) }
                    existingSSH = try await store.save(sshProfile, credential: credential)
                    if credential != nil { savedSSHPasswords += 1 }
                    sshIndex[key] = sshProfile.id
                    boundSSHIDs[entry.id] = sshProfile.id
                    createdSSHCount += 1
                }

                let prepared = await Task.detached(priority: .userInitiated) {
                    NavicatConfigImport.prepareImport(ncx, selecting: selected, group: group,
                                                      savePasswords: savePasswords, sshProfileIDs: boundSSHIDs)
                }.value
                try await databases.importConnections(prepared.connections)
                if createdSSHCount > 0 {
                    await databases.refreshSSHHosts()
                    didImport()
                }
                self.ncx = nil
                selectedNCX = []
                let totalSavedPasswords = prepared.savedPasswords + savedSSHPasswords
                let totalFailedPasswords = prepared.failedPasswords + failedSSHPasswords
                var summaryParts = [
                    WorkbenchLocalization.string("已导入 \(prepared.connections.count) 个数据库连接；已加密保存 \(totalSavedPasswords) 个密码。", locale: locale)
                ]
                if createdSSHCount > 0 || reusedSSHCount > 0 {
                    summaryParts.append(
                        WorkbenchLocalization.string("SSH 隧道：新建 \(createdSSHCount) 个主机配置，复用 \(reusedSSHCount) 个现有主机。", locale: locale)
                    )
                }
                importSummaryText = summaryParts.joined(separator: " ")
                if totalFailedPasswords > 0 {
                    message = WorkbenchLocalization.string("其中 \(totalFailedPasswords) 个密码无法解密，连接已导入，请重新输入密码。", locale: locale)
                }
                didImportDatabases(group)
            } catch { message = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("未能导入。没有修改现有配置。", locale: locale) }
        }
    }

    private func export() {
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                await databases.load()
                await vectorDBs.load()
                let base = try await store.exportConnections()
                let full = base.withAdditionalModules(databases: databases.profiles, vectorDBs: vectorDBs.profiles)
                let data = try full.encodeFile()
                document = ConnectionsDocument(data)
                exporting = true
            } catch { message = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("未能导出连接配置。", locale: locale) }
        }
    }
}

func readSelectedConnectionFile(_ url: URL, cap: Int) throws -> Data {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    let problem = ProfileValidation(message: WorkbenchLocalization.string("请选择大小合适的本机普通文件。不跟随符号链接。"))
    guard url.isFileURL else { throw problem }
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw problem }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= cap else { throw problem }
    var bytes = Data()
    while bytes.count <= cap {
        guard let chunk = try file.read(upToCount: min(64 * 1024, cap + 1 - bytes.count)), !chunk.isEmpty else { return bytes }
        bytes.append(chunk)
    }
    throw problem
}
