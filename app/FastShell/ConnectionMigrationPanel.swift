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
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data
    init(_ data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents, bytes.count <= ConnectionArchive.maxBytes else {
            throw CocoaError(.fileReadCorruptFile)
        }
        data = bytes
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

@MainActor
struct ConnectionMigrationPanel: View {
    private enum Source: Sendable {
        case openSSH, openSSHIncludes, fastShell, navicat

        var cap: Int {
            switch self {
            case .openSSH, .openSSHIncludes: OpenSSHConfigImport.maxInputBytes
            case .fastShell: ConnectionArchive.maxBytes
            case .navicat: NavicatConfigImport.maxBytes
            }
        }

        var fileTypes: [UTType] {
            switch self {
            case .openSSH, .openSSHIncludes: [.item]
            case .fastShell: [.json]
            case .navicat: [UTType(filenameExtension: "ncx") ?? .data]
            }
        }
    }
    let store: ProfileStore
    let groups: [ConnectionGroup]
    let didImport: () -> Void
    let didImportDatabases: (UUID?) -> Void
    @EnvironmentObject private var databases: DatabaseWorkbenchModel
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
    @State private var destinationGroup: UUID?
    @State private var importSummary: LocalizedStringResource?
    @State private var selected: Set<String> = []
    @State private var busy = false
    @State private var message: String?
    private let localUser = NSUserName()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("配置导入与迁移").font(.title3.weight(.semibold))
            Text("先预览，再确认导入。导入不会连接服务器，导出不包含凭据或主机信任记录。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            HStack(spacing: 7) {
                WorkbenchAction("OpenSSH…", compact: true) { choose(.openSSH) }
                WorkbenchAction("FastShell JSON…", compact: true) { choose(.fastShell) }
                WorkbenchAction("Navicat NCX…", compact: true) { choose(.navicat) }
                Spacer(minLength: 0)
                WorkbenchAction("导出 FastShell 配置…", compact: true) { export() }
            }.disabled(busy)
            if let preview {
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
                VStack(alignment: .leading, spacing: 8) {
                    Text("FastShell 配置 · 版本 \(archive.version)").font(.headline)
                    note("\(archive.profiles.count) 个连接 · \(archive.groups.count) 个分组 · \(archive.forwards.count) 个转发模板")
                    note("按新连接导入；同名分组复用。不连接服务器，也不启动端口转发。")
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(archive.profiles.enumerated()), id: \.offset) { _, item in
                                Text(verbatim: "\(item.name) · \(item.address)").font(.system(size: 11)).lineLimit(1)
                            }
                        }
                    }.frame(maxHeight: 175)
                }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            } else if let ncx {
                navicatPreview(ncx)
            } else if let importSummary {
                note(importSummary).frame(maxWidth: .infinity, minHeight: 100, alignment: .leading)
                    .accessibilityAddTraits(.updatesFrequently)
            } else {
                note("选择 OpenSSH 配置、FastShell 导出的 JSON，或 Navicat 导出的 .ncx 文件。")
                    .frame(maxWidth: .infinity, minHeight: 100, alignment: .leading)
            }
            if let message { note(verbatim: message, warning: true).accessibilityAddTraits(.updatesFrequently) }
            WorkbenchFormActions {
                WorkbenchAction("关闭", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                if preview != nil || archive != nil || ncx != nil {
                    WorkbenchAction(busy ? "处理中…" : "确认导入", primary: true) {
                        if ncx == nil { performImport() } else { importNavicat() }
                    }.disabled(busy || (ncx != nil ? selectedNCX.isEmpty : archive == nil && selected.isEmpty))
                }
            }
        }.padding(18).frame(width: 600)
            .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
            .interactiveDismissDisabled(busy)
            .fileImporter(isPresented: $picking, allowedContentTypes: source.fileTypes,
                          allowsMultipleSelection: source == .openSSHIncludes) { result in
                let kind = source
                switch result {
                case let .success(urls):
                    if kind == .openSSHIncludes { readIncludes(urls) }
                    else if let url = urls.first { read(url, as: kind) }
                case .failure: message = WorkbenchLocalization.string("未能打开所选文件。", locale: locale)
                }
            }
            .fileExporter(isPresented: $exporting, document: document, contentType: .json, defaultFilename: "FastShell-connections") { result in
                if case .failure = result { message = WorkbenchLocalization.string("未能写入导出文件。", locale: locale) }
                document = nil
            }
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
            Toggle("将文件中兼容的密码加密保存在本机", isOn: $saveNCXPasswords).toggleStyle(.checkbox)
                .font(.system(size: 12)).disabled(!entries.contains { $0.profile != nil && $0.hasPassword })
            note("兼容 Navicat 12/15+ 格式。未导出或无法解密的密码需重新输入；普通连接使用默认连接方式。")
        }.disabled(busy)
    }

    private func navicatRow(_ entry: NavicatConfigImport.Entry) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Toggle(isOn: Binding(get: { selectedNCX.contains(entry.id) }, set: { value in
                if value { selectedNCX.insert(entry.id) } else { selectedNCX.remove(entry.id) }
            })) { Text(verbatim: entry.name) }.labelsHidden().toggleStyle(.checkbox).disabled(entry.profile == nil)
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
                    if profile.engine != .sqlite { note(entry.hasPassword ? "文件包含密码" : "文件未包含密码") }
                }
                if let warning = entry.warning { note(verbatim: warning, warning: true) }
            }
        }.padding(7).background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 5))
    }

    private func row(_ host: OpenSSHConfigImport.Host) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Toggle(isOn: Binding(get: { selected.contains(host.id) }, set: { value in
                if value { selected.insert(host.id) } else { selected.remove(host.id) }
            })) { Text(verbatim: host.alias) }.labelsHidden().toggleStyle(.checkbox).disabled(!host.canImport || busy)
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

    private func read(_ url: URL, as kind: Source) {
        busy = true
        message = nil
        preview = nil
        sshRoot = nil
        archive = nil
        ncx = nil
        importSummary = nil
        selected = []
        selectedNCX = []
        saveNCXPasswords = true
        destinationGroup = nil
        Task {
            defer { busy = false }
            do {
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
                case .navicat, .openSSHIncludes: break
                }
            } catch { message = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("无法读取配置文件。", locale: locale) }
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
                _ = try await store.importConnections(input)
                didImport()
                dismiss()
            } catch { message = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("未能导入。没有修改现有配置。", locale: locale) }
        }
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
                let prepared = await Task.detached(priority: .userInitiated) {
                    NavicatConfigImport.prepareImport(ncx, selecting: selected, group: group, savePasswords: savePasswords)
                }.value
                try await databases.importConnections(prepared.connections)
                self.ncx = nil
                selectedNCX = []
                importSummary = "已导入 \(prepared.connections.count) 个数据库连接；已加密保存 \(prepared.savedPasswords) 个密码。"
                if prepared.failedPasswords > 0 {
                    message = WorkbenchLocalization.string("其中 \(prepared.failedPasswords) 个密码无法解密，连接已导入，请重新输入密码。", locale: locale)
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
                let data = try await store.exportConnections().encodeFile()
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
