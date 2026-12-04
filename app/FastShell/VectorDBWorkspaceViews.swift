import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Connection Create / Edit Dialog

struct VectorDBConnectionDialog: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: VectorDBWorkbenchModel

    let initial: VectorDBProfile?
    let group: UUID?
    let groups: [ConnectionGroup]
    let didSave: @MainActor (VectorDBProfile) -> Void
    var chooseKind: (@MainActor () -> Void)? = nil

    @State private var id: UUID
    @State private var engine: VectorDBEngine
    @State private var name: String
    @State private var groupID: UUID?
    @State private var icon: ServerIconPreset
    @State private var scheme: VectorDBProfile.Scheme
    @State private var host: String
    @State private var port: String
    @State private var database: String
    @State private var username: String
    @State private var secret = ""
    @State private var remember = true
    @State private var savedSecret = false
    @State private var removeSecret = false
    @State private var trustedCA: Data?
    @State private var pickingCA = false
    @State private var advanced = false
    @State private var fieldsHeight: CGFloat = 310
    @State private var busy = false
    @State private var message: String?
    @State private var success = false

    init(initial: VectorDBProfile?, group: UUID?, groups: [ConnectionGroup],
         didSave: @escaping @MainActor (VectorDBProfile) -> Void,
         chooseKind: (@MainActor () -> Void)? = nil) {
        self.initial = initial
        self.group = group
        self.groups = groups
        self.didSave = didSave
        self.chooseKind = chooseKind
        _id = State(initialValue: initial?.id ?? UUID())
        _engine = State(initialValue: initial?.engine ?? .milvus)
        _name = State(initialValue: initial?.name ?? "")
        let resolvedGroup = initial?.groupID ?? group
        _groupID = State(initialValue: groups.contains { $0.id == resolvedGroup } ? resolvedGroup : nil)
        _icon = State(initialValue: initial?.icon ?? .layers)
        _scheme = State(initialValue: initial?.scheme ?? .http)
        _host = State(initialValue: initial?.host ?? "")
        _port = State(initialValue: initial.map { String($0.port) } ?? "")
        _database = State(initialValue: initial?.database ?? "")
        _username = State(initialValue: initial?.username ?? "")
        _trustedCA = State(initialValue: initial?.trustedCA)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(initial == nil ? "新建向量数据库连接" : "编辑向量数据库连接")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                if let chooseKind {
                    WorkbenchAction("更换连接类型", compact: true, action: chooseKind).disabled(busy)
                }
            }
            Text(engine.connectionHint)
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            ScrollView {
                fields.disabled(busy)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { fieldsHeight = $0 }
            }
            .frame(height: min(400, fieldsHeight))
            .scrollBounceBehavior(.basedOnSize)
            if let message {
                Label(message, systemImage: success ? "checkmark.circle" : "exclamationmark.circle")
                    .foregroundStyle(success ? PanelPalette.good : PanelPalette.error)
                    .font(.system(size: 11))
                    .fixedSize(horizontal: false, vertical: true)
            }
            WorkbenchFormActions {
                WorkbenchAction("测试连接", action: test).disabled(busy)
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                WorkbenchAction("保存连接", primary: true, shortcut: .defaultAction, action: save).disabled(busy)
            }
            if busy { WorkbenchActivityLine() }
        }
        .padding(16).frame(width: 452)
        .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .interactiveDismissDisabled(busy)
        .fileImporter(isPresented: $pickingCA, allowedContentTypes: [.data]) { outcome in
            guard case let .success(file) = outcome else { return }
            selectCA(file)
        }
        .onChange(of: engine) { _, _ in
            if initial == nil {
                port = ""
                username = ""
                database = ""
                message = nil
            }
        }
        .onChange(of: host) { _, newValue in
            guard let parsed = VectorDBProfile.parsePastedEndpoint(newValue) else { return }
            if let parsedScheme = parsed.scheme { scheme = parsedScheme }
            else if engine == .pgvector { scheme = .https }
            host = parsed.host
            if let parsedPort = parsed.port {
                port = parsedPort
            } else if parsed.scheme == .https {
                port = String(engine.defaultTLSPort)
            }
            if engine.supportsDatabases, let parsedDB = parsed.database, database.isEmpty {
                database = parsedDB
            }
            if engine.supportsUsername, let parsedUser = parsed.username, username.isEmpty {
                username = parsedUser
            }
        }
        .onChange(of: groups.map(\.id)) { _, ids in
            if let groupID, !ids.contains(groupID) { self.groupID = nil }
        }
        .onChange(of: [name, host, port, database, username, scheme.rawValue, secret]) { message = nil }
        .task {
            guard let initial else { return }
            do {
                let exists = try await model.hasSecret(for: initial)
                if !Task.isCancelled { savedSecret = exists }
            } catch {
                guard !Task.isCancelled, !busy, message == nil else { return }
                success = false
                message = "无法检查此连接是否已保存凭据。"
            }
        }
    }

    private var fields: some View {
        VStack(spacing: 9) {
            field("引擎类型") {
                WorkbenchDropdown(label: "引擎类型", selection: $engine, choices: VectorDBEngine.allCases.map { ($0, $0.title) }) {
                    Image(systemName: engine.symbol).foregroundStyle(PanelPalette.accent)
                }.disabled(initial != nil)
            }
            field("名称") {
                WorkbenchField(label: "名称", text: $name, placeholder: "选填，默认使用主机地址", autofocus: true)
            }
            field("分组") {
                WorkbenchDropdown("分组", selection: $groupID, choices: ConnectionGroupTree(groups).choices)
            }
            field("图标") { ServerIconPicker(selection: $icon) }
            field("协议") {
                WorkbenchDropdown("协议", selection: $scheme, choices: VectorDBProfile.Scheme.allCases.map { ($0, $0.title(for: engine)) })
            }
            field("主机") {
                WorkbenchField(label: "主机", text: $host, placeholder: "主机名、IP，或直接粘贴完整 Endpoint URL")
            }
            field("端口") {
                WorkbenchField(label: "端口", text: $port,
                               placeholder: scheme.isTLS && engine.defaultTLSPort != engine.defaultPort
                                   ? "\(engine.defaultTLSPort) 或 \(engine.defaultPort)"
                                   : String(engine.defaultPort))
            }
            if engine.supportsUsername {
                field("用户名") {
                    WorkbenchField(label: "用户名", text: $username, placeholder: engine.usernamePlaceholder)
                }
            }
            field(engine.secretLabel) {
                HStack(spacing: 6) {
                    WorkbenchField(label: engine.secretLabel, text: $secret,
                                   placeholder: usesSavedSecret ? "已保存，留空继续使用" : engine.secretPlaceholder,
                                   secure: true)
                    if savedSecret {
                        WorkbenchAction("复制已保存凭据", compact: true, action: copySavedSecret)
                            .fixedSize()
                            .help("复制此连接原先保存的 Token 或密码。")
                    }
                }
            }
            if !secret.isEmpty || !usesSavedSecret {
                field(nil) { Toggle("加密保存凭据", isOn: $remember).toggleStyle(.checkbox) }
            }
            if scheme != .https {
                field(nil) {
                    Text(scheme == .httpsInsecure ? "不会验证服务器证书。建议导入自定义 CA 并开启校验。" : "当前连接不加密，请勿在不受信的网络发送凭据。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            field(nil) {
                WorkbenchAction(advanced ? "收起高级设置" : "高级设置…", compact: true) { advanced.toggle() }
            }
            if advanced { advancedFields }
        }.font(.system(size: 12))
    }

    private var advancedFields: some View {
        Group {
            if engine.supportsDatabases {
                field("数据库") {
                    WorkbenchField(label: "数据库（选填）", text: $database,
                                   placeholder: "留空列出全部数据库，或指定如 \(engine.defaultDatabase)")
                }
            }
            if scheme == .https {
                field("自定义 CA") { caFields }
            }
            if usesSavedSecret && secret.isEmpty {
                field(nil) { Toggle("保存时移除已保存的凭据", isOn: $removeSecret).toggleStyle(.checkbox) }
            }
        }
    }

    private var caFields: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                WorkbenchAction(trustedCA == nil ? "选择 CA…" : "更换 CA…", compact: true) { pickingCA = true }
                if trustedCA != nil {
                    WorkbenchAction("移除", compact: true) { trustedCA = nil }
                }
            }
            if let trustedCA {
                Text(verbatim: "SHA-256  \(JDBCCertificate.fingerprint(trustedCA))")
                    .font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
            }
            Text(trustedCA == nil ? "可留空，使用系统信任库。支持单张 PEM 或 DER 格式 CA 证书。"
                 : "仅信任此连接指定的 CA，仍校验证书与主机名匹配。")
                .font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
        }.foregroundStyle(PanelPalette.muted)
    }

    private var usesSavedSecret: Bool {
        guard savedSecret, let initial, let current = try? form() else { return false }
        return current.sharesCredentialScope(with: initial)
    }

    private func field<Content: View>(_ title: String?, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 11) {
            Text(title ?? "").frame(width: 78, alignment: .leading).padding(.top, 6).accessibilityHidden(true)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func selectCA(_ url: URL) {
        busy = true
        message = nil
        success = false
        Task {
            defer { busy = false }
            do {
                trustedCA = try await Task.detached(priority: .userInitiated) {
                    try JDBCCertificate.read(readSelectedConnectionFile(url, cap: JDBCCertificate.maxFileBytes))
                }.value
            } catch {
                message = (error as? LocalizedError)?.errorDescription ?? "无法读取 CA 证书文件。"
            }
        }
    }

    private func form() throws -> VectorDBProfile {
        let fallbackHost = ProfileDraft.normalizedHost(host.trimmingCharacters(in: .whitespaces)) ?? engine.title
        let title = name.trimmingCharacters(in: .whitespaces).isEmpty ? fallbackHost : name
        let trimmedPort = port.trimmingCharacters(in: .whitespaces)
        let resolvedPort = trimmedPort.isEmpty ? String(scheme.isTLS ? engine.defaultTLSPort : engine.defaultPort) : trimmedPort
        return try VectorDBProfile.validate(
            id: id, name: title, engine: engine, scheme: scheme, host: host, port: resolvedPort,
            database: database, username: username, groupID: groupID,
            trustedCA: scheme == .https ? trustedCA : nil, icon: icon
        )
    }

    private func copySavedSecret() {
        guard !busy, savedSecret, let initial else { return }
        message = nil
        success = false
        busy = true
        Task {
            defer { busy = false }
            do {
                guard let saved = try await model.savedSecret(for: initial) else {
                    savedSecret = false
                    message = "此连接没有可复制的已保存凭据。"
                    return
                }
                guard SavedPasswordClipboard.copy(saved) else {
                    message = "未能写入剪贴板。"
                    return
                }
                message = "已将保存的凭据复制到剪贴板。"
                success = true
            } catch {
                message = (error as? LocalizedError)?.errorDescription ?? "无法读取已保存的凭据。"
            }
        }
    }

    private func test() {
        perform { profile in
            try await model.test(profile, enteredSecret: secret, savedProfile: initial)
            message = "连接成功。"
            success = true
        }
    }

    private func save() {
        perform { profile in
            try await model.save(profile, secret: remember && !secret.isEmpty ? secret : nil,
                                 removeSecret: (!secret.isEmpty && !remember) || (secret.isEmpty && usesSavedSecret && removeSecret))
            secret = ""
            didSave(profile)
            dismiss()
        }
    }

    private func perform(_ work: @escaping @MainActor (VectorDBProfile) async throws -> Void) {
        guard !busy else { return }
        message = nil
        success = false
        do {
            let profile = try form()
            busy = true
            Task {
                defer { busy = false }
                do { try await work(profile) }
                catch { message = (error as? LocalizedError)?.errorDescription ?? "向量库操作未完成。" }
            }
        } catch { message = error.localizedDescription }
    }
}

// MARK: - Main VectorDB Workspace

struct VectorDBWorkspace: View {
    @EnvironmentObject private var catalog: VectorDBWorkbenchModel
    @ObservedObject var session: VectorDBSessionModel

    @State private var secret = ""
    @State private var hasStoredSecret = false
    @State private var creatingCollection = false

    var body: some View {
        VStack(spacing: 0) {
            if let profile = session.profile {
                header(profile)
                DatabaseRule()
                if session.connected { documents }
                else { disconnected(profile) }
                if let failure = session.failure {
                    statusLine(failure, icon: "exclamationmark.circle", color: PanelPalette.error)
                } else if let notice = session.notice {
                    statusLine(notice, icon: "checkmark.circle", color: PanelPalette.good)
                }
                if session.operation != nil { WorkbenchActivityLine() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .sheet(isPresented: $creatingCollection) {
            if let profile = session.profile, let db = session.activeDatabase ?? session.databases.first {
                VectorCreateCollectionSheet(engine: profile.engine, database: db) { req in
                    try await session.createCollection(req)
                }
            }
        }
        .task(id: session.profile) {
            secret = ""
            hasStoredSecret = false
            if let profile = session.profile {
                let stored = (try? await catalog.hasSecret(for: profile)) == true
                if !Task.isCancelled { hasStoredSecret = stored }
            }
        }
    }

    private func header(_ profile: VectorDBProfile) -> some View {
        HStack(spacing: 8) {
            Image(systemName: profile.engine.symbol).font(.system(size: 14)).foregroundStyle(PanelPalette.accent)
            Text(verbatim: profile.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
            if profile.engine.supportsDatabases, let database = session.databaseTitle, database != profile.name {
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(PanelPalette.muted)
                Text(verbatim: database).font(.system(size: 12)).lineLimit(1)
            }
            Spacer(minLength: 4)
            if session.connected, session.activeDatabase != nil {
                WorkbenchAction("新建 Collection", compact: true) { creatingCollection = true }
                    .disabled(session.operation != nil)
            }
            if session.operation != nil {
                WorkbenchAction("取消并断开", compact: true, action: session.cancel)
            } else if session.connected {
                WorkbenchAction("断开", compact: true, action: session.disconnect)
            }
        }.padding(.horizontal, 10).frame(height: 39).help(profile.address)
    }

    private func disconnected(_ profile: VectorDBProfile) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            if let operation = session.operation {
                Label(operation, systemImage: "ellipsis.circle")
            } else {
                Label(session.failure == nil ? "未连接" : "连接未就绪", systemImage: "bolt.slash")
                Text(verbatim: "\(profile.engine.title) · \(profile.address)")
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                WorkbenchField(label: profile.engine.secretLabel, text: $secret,
                               placeholder: hasStoredSecret ? "已保存，留空继续使用" : profile.engine.secretPlaceholder,
                               secure: true)
                WorkbenchAction("打开连接", primary: true, shortcut: .defaultAction) {
                    session.open(enteredSecret: secret)
                    secret = ""
                }
            }
        }
        .font(.system(size: 13)).frame(maxWidth: 370, alignment: .leading).padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var documents: some View {
        VStack(spacing: 0) {
            documentBar
            DatabaseRule()
            if let document = session.activeDocument {
                switch document.content {
                case let .collection(col):
                    VectorCollectionBrowserView(session: session, document: document, collection: col).id(document.id)
                case let .search(search):
                    VectorSearchPaneView(session: session, document: document, search: search).id(document.id)
                }
            } else {
                emptyWorkbench
            }
        }
    }

    private var documentBar: some View {
        HStack(spacing: 8) {
            Button { session.createSearch() } label: {
                Label("新建向量检索", systemImage: "sparkle.magnifyingglass").font(.system(size: 11, weight: .medium))
                    .fixedSize().padding(.horizontal, 8).frame(height: 25)
            }
            .buttonStyle(WorkbenchButton(ink: PanelPalette.accent, fill: PanelPalette.selected))
            .disabled(!session.canCreateSearch)
            .help(session.activeDatabase == nil ? "先在左侧选择数据库" : "在当前数据库新建 ANN 向量检索")
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(session.documents) { document in
                            documentTab(document).id(document.id)
                        }
                    }.frame(minHeight: 32)
                }.scrollIndicators(.hidden)
                    .onChange(of: session.activeDocumentID) { _, id in if let id { proxy.scrollTo(id) } }
            }
        }.padding(.horizontal, 9).frame(height: 35)
    }

    private func documentTab(_ document: VectorDBDocument) -> some View {
        let selected = session.activeDocumentID == document.id
        return HStack(spacing: 1) {
            Button { session.activateDocument(document.id) } label: {
                Label(document.title, systemImage: document.icon).font(.system(size: 11, weight: .medium))
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 160)
                    .padding(.leading, 8).padding(.trailing, 4).frame(height: 28)
            }.buttonStyle(WorkbenchButton(ink: selected ? PanelPalette.ink : PanelPalette.muted))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help("\(document.database) · \(document.title)")
            DatabaseIconButton("xmark", "关闭 \(document.title)") { session.closeDocument(document.id) }
        }
        .background(selected ? PanelPalette.listing : .clear, in: RoundedRectangle(cornerRadius: 4))
        .overlay(alignment: .bottom) {
            if selected { Rectangle().fill(PanelPalette.accent).frame(height: 1).allowsHitTesting(false) }
        }
        .disabled(session.operation != nil)
    }

    private var emptyWorkbench: some View {
        VStack(spacing: 9) {
            Image(systemName: "cube.transparent").font(.system(size: 26, weight: .light)).foregroundStyle(PanelPalette.accent)
            Text(session.activeDatabase ?? "向量库工作区")
                .font(.system(size: 16, weight: .semibold)).lineLimit(1)
            Text(session.databases.isEmpty
                 ? "此连接没有可打开的数据库。"
                 : "双击左侧 Collection 浏览数据，或点击上方「新建向量检索」进行相似度查询。")
                .font(.system(size: 12)).foregroundStyle(PanelPalette.muted).multilineTextAlignment(.center)
            if session.canCreateSearch {
                HStack(spacing: 8) {
                    WorkbenchAction("新建向量检索", primary: true) { session.createSearch() }
                    WorkbenchAction("新建 Collection") { creatingCollection = true }
                }.padding(.top, 4)
            }
        }.padding(18).frame(maxWidth: .infinity, maxHeight: .infinity).background(PanelPalette.listing)
    }

    private func statusLine(_ message: String, icon: String, color: Color) -> some View {
        VStack(spacing: 0) {
            DatabaseRule()
            Label(message, systemImage: icon).font(.system(size: 11)).foregroundStyle(color)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).padding(.vertical, 6)
        }
    }
}

// MARK: - Collection Data Browser Tab

private struct VectorCollectionBrowserView: View {
    @ObservedObject var session: VectorDBSessionModel
    let document: VectorDBDocument
    let collection: VectorCollectionDocument

    @State private var filterText: String
    @State private var resizedWidths: [Int: CGFloat] = [:]
    @State private var inserting = false
    @State private var confirmingDelete = false

    init(session: VectorDBSessionModel, document: VectorDBDocument, collection: VectorCollectionDocument) {
        self.session = session
        self.document = document
        self.collection = collection
        _filterText = State(initialValue: collection.request.filter)
    }

    private var detail: VectorCollectionDetail? {
        session.collectionDetails[VectorCollectionKey(database: document.database, name: collection.collection)]
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            DatabaseRule()
            filterBar
            DatabaseRule()
            content
            if let preview = collection.result?.requestPreview {
                VectorRequestPreview(request: preview)
            }
        }
        .background(PanelPalette.listing)
        .sheet(isPresented: $inserting) {
            VectorInsertEntitySheet(engine: session.profile?.engine ?? .milvus, collection: collection.collection,
                                    database: document.database, detail: detail) { json in
                try await session.insertEntities(collection: collection.collection, in: document.database,
                                                 jsonText: json, refreshDocumentID: document.id)
            }
        }
        .alert("删除选中的 \(collection.selectedRows.count) 条记录？", isPresented: $confirmingDelete) {
            Button("删除", role: .destructive) { session.deleteSelectedRows(in: document.id) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将根据主键从 Collection「\(collection.collection)」中删除所选记录，操作不可撤销。")
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Label(collection.collection, systemImage: "square.stack.3d.up")
                .font(.system(size: 12, weight: .semibold)).lineLimit(1)
            if let detail {
                badge(detail.loadStateLabel, color: detail.isLoaded ? PanelPalette.good : PanelPalette.warning)
                if let count = detail.rowCount {
                    Text("\(count) 条").font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                }
            }
            if let result = collection.result {
                Text("本次 \(result.rows.count) 条 · \(result.latencyMs) ms")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            }
            Spacer(minLength: 4)
            WorkbenchAction("向量检索", compact: true) {
                session.createSearch(in: document.database, collection: collection.collection)
            }.disabled(session.operation != nil)
            WorkbenchAction("插入 JSON", compact: true) { inserting = true }
                .disabled(session.operation != nil)
            if canDelete(collection.selectedRows) {
                WorkbenchAction("删除选中 (\(collection.selectedRows.count))", compact: true) {
                    confirmingDelete = true
                }.disabled(session.operation != nil)
            }
            if session.profile?.engine.supportsLoadRelease == true, let detail {
                WorkbenchAction(detail.isLoaded ? "释放内存" : "加载到内存", compact: true) {
                    if detail.isLoaded { session.releaseCollection(collection.collection, in: document.database) }
                    else { session.loadCollection(collection.collection, in: document.database) }
                }.disabled(session.operation != nil)
            }
            DatabaseIconButton("arrow.clockwise", "刷新数据") {
                session.loadCollectionPage(documentID: document.id)
            }.disabled(session.operation != nil)
        }
        .padding(.horizontal, 9).frame(height: 36).background(PanelPalette.surface)
    }

    private var filterBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                filterField.frame(minWidth: 140)
                browseOptions.fixedSize()
                pagination.fixedSize()
            }
            VStack(alignment: .leading, spacing: 6) {
                filterField
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        browseOptions.fixedSize()
                        Spacer(minLength: 0)
                        pagination.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        browseOptions
                        pagination
                    }
                }
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 6).background(PanelPalette.surface)
        .disabled(session.operation != nil)
    }

    private var filterField: some View {
        WorkbenchField(label: "过滤条件", text: $filterText,
                       placeholder: (session.profile?.engine ?? .milvus).filterPlaceholder,
                       icon: "line.3.horizontal.decrease", onSubmit: applyFilter)
    }

    private var browseOptions: some View {
        HStack(spacing: 6) {
            WorkbenchDropdown("每页条数", selection: Binding(
                get: { collection.request.limit },
                set: { limit in session.updateBrowseRequest(document.id, { $0.limit = limit }) }
            ), choices: [20, 50, 100, 200].map { ($0, "\($0) 条") })
                .frame(minWidth: 58, maxWidth: 88)
            Toggle("向量列", isOn: Binding(
                get: { collection.request.includeVectors },
                set: { flag in session.updateBrowseRequest(document.id, { $0.includeVectors = flag }) }
            ))
            .toggleStyle(.checkbox).font(.system(size: 11)).fixedSize()
            .help("开启后会返回完整向量列，高维向量可能降低传输速度")
            WorkbenchAction("查询", primary: true, compact: true, action: applyFilter)
        }
    }

    private var pagination: some View {
        HStack(spacing: 2) {
            DatabaseIconButton("chevron.left", "上一页") { session.pageCollection(document.id, forward: false) }
                .disabled(collection.previousOffsets.isEmpty && collection.previousCursors.isEmpty)
            Text(collection.request.cursor != nil || collection.result?.nextCursor != nil
                 ? "第 \(collection.pageIndex) 页"
                 : "偏移 \(collection.request.offset)")
                .font(.system(size: 10, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                .lineLimit(1).frame(minWidth: 52)
            DatabaseIconButton("chevron.right", "下一页") { session.pageCollection(document.id, forward: true) }
                .disabled(collection.result?.hasMore != true)
        }
    }

    @ViewBuilder private var content: some View {
        if let result = collection.result, !result.columns.isEmpty {
            DatabaseDataGrid(
                result: result.gridResult,
                rowOffset: collection.request.offset,
                allowsLocalEdits: false,
                onSelectionChange: { rows in session.updateSelectedRows(rows, documentID: document.id) },
                onDeleteRows: { rows in
                    session.updateSelectedRows(rows, documentID: document.id)
                    if canDelete(rows) { confirmingDelete = true }
                },
                canDeleteRows: { canDelete($0) },
                resizedWidths: $resizedWidths
            )
        } else if let result = collection.result, result.rows.isEmpty {
            VStack(spacing: 6) {
                Text("没有符合条件的记录。")
                    .font(.system(size: 13, weight: .medium))
                if detail?.isLoaded == false {
                    Text("此 Collection 尚未就绪。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.warning)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Text(session.operation ?? "点击「查询」读取 Collection 数据。")
                .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func canDelete(_ rows: [Int]) -> Bool {
        guard session.operation == nil, !rows.isEmpty, detail?.primaryKeyField != nil, let result = collection.result else { return false }
        return rows.allSatisfy { result.rows.indices.contains($0) && result.rows[$0].primaryKeyValue != nil }
    }

    private func applyFilter() {
        session.updateBrowseRequest(document.id, { $0.filter = filterText })
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
    }
}

// MARK: - Vector Similarity Search Tab

private struct VectorSearchPaneView: View {
    @ObservedObject var session: VectorDBSessionModel
    let document: VectorDBDocument
    let search: VectorSearchDocument

    @State private var resizedWidths: [Int: CGFloat] = [:]

    private var availableCollections: [String] {
        session.collectionsByDatabase[document.database] ?? []
    }

    private var detail: VectorCollectionDetail? {
        guard !search.request.collection.isEmpty else { return nil }
        return session.collectionDetails[VectorCollectionKey(database: document.database, name: search.request.collection)]
    }

    private var vectorFields: [VectorFieldSchema] {
        detail?.vectorFields ?? []
    }

    private var selectedFieldSchema: VectorFieldSchema? {
        vectorFields.first(where: { $0.name == search.request.vectorField }) ?? vectorFields.first
    }

    private var inputDimCount: Int? {
        VectorInputParser.countDimensions(search.request.vectorText)
    }

    var body: some View {
        VSplitView {
            editorArea.frame(minHeight: 165, idealHeight: 245, maxHeight: .infinity)
            resultsArea.frame(minHeight: 130, idealHeight: 260, maxHeight: .infinity)
        }
    }

    private var editorArea: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text("Collection").fixedSize()
                    collectionPicker.frame(minWidth: 106, maxWidth: 220)
                    Text("向量字段").fixedSize()
                    fieldPicker.frame(minWidth: 106, maxWidth: 185)
                    metricBadge.fixedSize()
                    Spacer(minLength: 4)
                    searchOptions.fixedSize()
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Collection").lineLimit(1)
                            collectionPicker
                        }.frame(maxWidth: .infinity)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("向量字段").lineLimit(1)
                            fieldPicker
                        }.frame(maxWidth: .infinity)
                    }
                    HStack(spacing: 6) {
                        searchOptions.fixedSize()
                        Spacer(minLength: 0)
                        metricBadge
                    }
                }
            }
            .font(.system(size: 11))
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(PanelPalette.surface)

            DatabaseRule()

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    scalarFilter.frame(minWidth: 140)
                    searchActions.fixedSize()
                }
                VStack(alignment: .trailing, spacing: 6) {
                    scalarFilter
                    searchActions
                }
            }
            .font(.system(size: 11))
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(PanelPalette.surface)

            DatabaseRule()

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("查询向量（JSON 数组或逗号/空格分隔的浮点数）")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted).lineLimit(1)
                    Spacer(minLength: 4)
                    dimensionBadge.fixedSize()
                }.padding(.horizontal, 9).padding(.top, 6)

                TextEditor(text: Binding(
                    get: { search.request.vectorText },
                    set: { value in session.updateSearchRequest(document.id) { $0.vectorText = value } }
                ))
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 6).padding(.bottom, 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(PanelPalette.listing)
        }
        .disabled(session.operation != nil)
    }

    private var collectionPicker: some View {
        WorkbenchDropdown("Collection", selection: Binding(
            get: { search.request.collection },
            set: { col in session.updateSearchRequest(document.id) { $0.collection = col } }
        ), choices: availableCollections.map { ($0, $0) })
    }

    private var fieldPicker: some View {
        WorkbenchDropdown("向量字段", selection: Binding(
            get: { search.request.vectorField },
            set: { field in session.updateSearchRequest(document.id) { $0.vectorField = field } }
        ), choices: vectorFields.map { field in
            let dimLabel = field.dimension.map { " (\($0)D)" } ?? ""
            return (field.name, "\(field.name)\(dimLabel)")
        })
    }

    @ViewBuilder private var metricBadge: some View {
        if let field = selectedFieldSchema, let metric = detail?.metricType(for: field.name), !metric.isEmpty {
            Text(verbatim: metric).lineLimit(1)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(PanelPalette.accent)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 4))
        }
    }

    private var searchOptions: some View {
        HStack(spacing: 6) {
            Text("Top-K").foregroundStyle(PanelPalette.muted)
            WorkbenchDropdown("Top-K", selection: Binding(
                get: { search.request.limit },
                set: { limit in session.updateSearchRequest(document.id) { $0.limit = limit } }
            ), choices: [5, 10, 20, 50, 100].map { ($0, "\($0)") })
                .frame(width: 62)
            Toggle("向量列", isOn: Binding(
                get: { search.request.includeVectors },
                set: { flag in session.updateSearchRequest(document.id) { $0.includeVectors = flag } }
            )).toggleStyle(.checkbox)
        }
    }

    private var scalarFilter: some View {
        WorkbenchField(label: "标量过滤条件", text: Binding(
            get: { search.request.filter },
            set: { value in session.updateSearchRequest(document.id) { $0.filter = value } }
        ), placeholder: (session.profile?.engine ?? .milvus).filterPlaceholder,
           icon: "line.3.horizontal.decrease")
    }

    private var searchActions: some View {
        HStack(spacing: 8) {
            if let expectedDim = selectedFieldSchema?.dimension {
                WorkbenchAction("随机 \(expectedDim)D 向量", compact: true) {
                    let generated = VectorInputParser.randomVector(dimension: expectedDim)
                    session.updateSearchRequest(document.id) { $0.vectorText = generated }
                }
                .help("生成单位归一化随机向量用于快速测试相似度检索")
            }
            WorkbenchAction("执行检索", primary: true, compact: true) {
                session.runSearch(document.id)
            }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(search.request.collection.isEmpty || search.request.vectorText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    @ViewBuilder private var dimensionBadge: some View {
        let expected = selectedFieldSchema?.dimension
        if let actual = inputDimCount {
            let matched = expected == nil || expected == actual
            let text = expected.map { "已输入 \(actual) / \($0) 维" } ?? "已输入 \(actual) 维"
            Text(verbatim: text)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(matched ? PanelPalette.good : PanelPalette.warning)
        } else if let expected {
            Text(verbatim: "目标维度：\(expected)D")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(PanelPalette.muted)
        }
    }

    private var resultsArea: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Text("检索结果").fontWeight(.semibold)
                if let result = search.result {
                    Text("\(result.rows.count) 条 · \(result.latencyMs) ms")
                        .foregroundStyle(PanelPalette.muted)
                }
                Spacer(minLength: 0)
                Text("点击行可在右侧查看完整 JSON").foregroundStyle(PanelPalette.muted)
            }.font(.system(size: 11)).padding(.horizontal, 9).frame(height: 29).background(PanelPalette.surface)
            DatabaseRule()
            if let result = search.result, !result.columns.isEmpty {
                DatabaseDataGrid(
                    result: result.gridResult,
                    allowsLocalEdits: false,
                    onSelectionChange: { rows in session.updateSelectedRows(rows, documentID: document.id) },
                    resizedWidths: $resizedWidths
                )
            } else {
                Text(search.result != nil ? "未检索到匹配向量。" : "填写查询向量后按 ⌘↵ 或点击「执行检索」。")
                    .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let preview = search.result?.requestPreview {
                VectorRequestPreview(request: preview)
            }
        }.background(PanelPalette.listing)
    }
}

// MARK: - Sidebar Connection Tree Branches

struct VectorDBConnectionBranches: View {
    @ObservedObject var session: VectorDBSessionModel
    let showWorkspace: () -> Void
    let showInspector: () -> Void
    @State private var dropCandidate: (database: String, collection: String)?

    private var supportsDatabases: Bool { session.profile?.engine.supportsDatabases ?? true }
    private var supportsLoadRelease: Bool { session.profile?.engine.supportsLoadRelease ?? true }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 1) {
            if supportsDatabases {
                ForEach(session.databases, id: \.self) { db in
                    databaseRow(db)
                    if session.expandedDatabases.contains(db), let cols = session.collectionsByDatabase[db] {
                        if cols.isEmpty {
                            hint("暂无 Collection", depth: 2)
                        } else {
                            ForEach(cols, id: \.self) { col in
                                collectionRow(col, in: db, indent: 36)
                            }
                        }
                    }
                }
                if session.databases.isEmpty {
                    hint("没有可打开的数据库", depth: 1)
                }
            } else if let db = session.databases.first {
                let cols = session.collectionsByDatabase[db] ?? []
                if cols.isEmpty {
                    hint("暂无 Collection", depth: 1)
                } else {
                    ForEach(cols, id: \.self) { col in
                        collectionRow(col, in: db, indent: 22)
                    }
                }
            }
        }
        .disabled(session.operation != nil)
        .accessibilityElement(children: .contain).accessibilityLabel("向量库对象树")
        .alert("删除 Collection？", isPresented: Binding(get: { dropCandidate != nil }, set: { if !$0 { dropCandidate = nil } }),
               presenting: dropCandidate) { target in
            Button("删除", role: .destructive) {
                session.dropCollection(target.collection, in: target.database)
            }
            Button("取消", role: .cancel) {}
        } message: { target in
            Text("将永久删除数据库「\(target.database)」中的 Collection「\(target.collection)」及其全部向量数据。")
        }
    }

    private func databaseRow(_ name: String) -> some View {
        let expanded = session.expandedDatabases.contains(name)
        return HStack(spacing: 1) {
            Button {
                showWorkspace()
                session.toggleDatabase(name)
            } label: {
                chevron(expanded).frame(width: 14, height: 24)
            }
            .buttonStyle(WorkbenchButton(ink: PanelPalette.muted))
            .accessibilityLabel(expanded ? "收起数据库" : "展开数据库")
            Button {
                showWorkspace()
                session.chooseDatabase(name)
            } label: {
                treeLabel(name, icon: "cylinder", indent: 0, tint: PanelPalette.good)
            }
            .buttonStyle(WorkbenchButton(ink: PanelPalette.ink,
                                         fill: session.activeDatabase == name ? PanelPalette.selected : .clear))
            .help(name)
        }
        .padding(.leading, 18).padding(.trailing, 2)
        .workbenchContextMenu(name) {
            [
                WorkbenchPopupItem("刷新 Collection 列表", icon: "arrow.clockwise") {
                    session.reloadCollections(in: name)
                },
                WorkbenchPopupItem("新建向量检索", icon: "sparkle.magnifyingglass") {
                    showWorkspace()
                    session.createSearch(in: name)
                },
            ]
        }
    }

    private func collectionRow(_ name: String, in database: String, indent: CGFloat = 36) -> some View {
        let key = VectorCollectionKey(database: database, name: name)
        let selected = session.inspectedCollection == key
        let open: @MainActor @Sendable () -> Void = {
            showWorkspace()
            session.openCollection(name, in: database)
        }
        let inspect: @MainActor @Sendable () -> Void = {
            showWorkspace()
            showInspector()
            session.inspectCollection(name, in: database)
        }
        let detail = session.collectionDetails[key]
        return treeLabel(name, icon: "square.stack.3d.up", indent: indent, tint: PanelPalette.accent)
            .foregroundStyle(selected ? PanelPalette.ink : PanelPalette.muted)
            .background(selected ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
            .gesture(TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { value in
                switch value {
                case .first: open()
                case .second: inspect()
                }
            })
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { open() }
            .help("双击浏览「\(name)」数据")
            .workbenchContextMenu(name) {
                var items = [
                    WorkbenchPopupItem("浏览数据", icon: "tablecells", action: open),
                    WorkbenchPopupItem("新建向量检索", icon: "sparkle.magnifyingglass") {
                        showWorkspace()
                        session.createSearch(in: database, collection: name)
                    },
                    WorkbenchPopupItem("查看 Schema 与索引", icon: "list.bullet", action: inspect),
                    WorkbenchPopupItem("刷新元数据", icon: "arrow.clockwise") {
                        showInspector()
                        session.inspectCollection(name, in: database, forceRefresh: true)
                    },
                ]
                if supportsLoadRelease {
                    if detail?.isLoaded == true {
                        items.append(WorkbenchPopupItem("释放内存", icon: "eject", separator: true) {
                            session.releaseCollection(name, in: database)
                        })
                    } else {
                        items.append(WorkbenchPopupItem("加载到内存", icon: "arrow.down.circle", separator: true) {
                            session.loadCollection(name, in: database)
                        })
                    }
                }
                items.append(WorkbenchPopupItem("删除 Collection…", icon: "trash", destructive: true, separator: true) {
                    dropCandidate = (database, name)
                })
                return items
            }
    }

    private func chevron(_ open: Bool) -> some View {
        Image(systemName: open ? "chevron.down" : "chevron.right")
            .font(.system(size: 8, weight: .semibold)).frame(width: 10)
    }

    private func treeLabel(_ title: String, icon: String, indent: CGFloat, tint: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).foregroundStyle(tint).frame(width: 14).accessibilityHidden(true)
            Text(verbatim: title).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 2)
        }.padding(.leading, indent).padding(.trailing, 4).frame(height: 24).contentShape(Rectangle())
    }

    private func hint(_ title: String, depth: Int) -> some View {
        Text(title).font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
            .padding(.leading, CGFloat(17 + depth * 12)).padding(.vertical, 3)
    }
}

// MARK: - Right-Side Inspector

struct VectorDBInspector: View {
    private enum Mode: Hashable { case schema, indexes, entity, json }

    @ObservedObject var session: VectorDBSessionModel
    @State private var mode: Mode = .schema

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: session.inspectedDetail == nil ? "cube.transparent" : "sidebar.right")
                    .foregroundStyle(PanelPalette.accent)
                Text(session.inspectedDetail == nil ? "连接信息" : "Collection 详情")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if let key = session.inspectedCollection {
                    DatabaseIconButton("arrow.clockwise", "刷新元数据") {
                        session.inspectCollection(key.name, in: key.database, forceRefresh: true)
                    }.disabled(session.operation != nil)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).frame(height: 36)
            DatabaseRule()
            if let detail = session.inspectedDetail {
                collectionHeader(detail)
                DatabaseRule()
                switch mode {
                case .schema: schemaBody(detail)
                case .indexes: indexBody(detail)
                case .entity: entityBody
                case .json: rawJSONBody(detail)
                }
            } else {
                connectionDetails
            }
        }
        .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .onChange(of: session.selectedEntity?.id) { _, newID in
            if newID != nil { mode = .entity }
        }
        .onChange(of: session.inspectedCollection) { _, _ in
            if mode == .entity { mode = .schema }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func collectionHeader(_ detail: VectorCollectionDetail) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(verbatim: detail.name).font(.system(size: 13, weight: .semibold)).lineLimit(2).help(detail.name)
                Spacer()
                Text(verbatim: detail.loadStateLabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(detail.isLoaded ? PanelPalette.good : PanelPalette.warning)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background((detail.isLoaded ? PanelPalette.good : PanelPalette.warning).opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 3))
            }
            HStack(spacing: 10) {
                if let count = detail.rowCount {
                    Text("\(count) 条").font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                }
                if let shards = detail.shardsNum {
                    Text("\(shards) 分片").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
                if detail.enableDynamicField {
                    Text("动态字段").font(.system(size: 10)).foregroundStyle(PanelPalette.accent)
                }
            }
            if !detail.description.isEmpty {
                Text(verbatim: detail.description).font(.system(size: 11)).foregroundStyle(PanelPalette.muted).lineLimit(3)
            }
            HStack(spacing: 4) {
                tabButton("字段", active: mode == .schema) { mode = .schema }
                tabButton("索引", active: mode == .indexes) { mode = .indexes }
                tabButton("记录", active: mode == .entity) { mode = .entity }
                tabButton("JSON", active: mode == .json) { mode = .json }
            }
        }.padding(9)
    }

    private func schemaBody(_ detail: VectorCollectionDetail) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(detail.fields.indices, id: \.self) { index in
                    let field = detail.fields[index]
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(verbatim: field.name)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            Spacer(minLength: 2)
                            if field.isPrimary {
                                pill(field.autoID ? "PK · AUTO" : "PK", color: PanelPalette.good)
                            }
                            if let dim = field.dimension {
                                pill("\(dim)D", color: PanelPalette.accent)
                            }
                        }
                        HStack(spacing: 6) {
                            Text(verbatim: field.dataType)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(field.isVector ? PanelPalette.accent : PanelPalette.muted)
                            if let maxLen = field.maxLength {
                                Text("max=\(maxLen)").font(.system(size: 10, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                            }
                        }
                        if !field.description.isEmpty {
                            Text(verbatim: field.description).font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                        }
                    }
                    .padding(.horizontal, 9).padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(index.isMultiple(of: 2) ? PanelPalette.listing : PanelPalette.surface)
                }
            }
        }.background(PanelPalette.listing)
    }

    private func indexBody(_ detail: VectorCollectionDetail) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if detail.indexes.isEmpty {
                    Text("未检测到索引信息。").font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                } else {
                    ForEach(detail.indexes) { idx in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(verbatim: idx.fieldName.isEmpty ? idx.indexName : idx.fieldName)
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                Spacer()
                                if !idx.metricType.isEmpty { pill(idx.metricType, color: PanelPalette.accent) }
                            }
                            if !idx.indexType.isEmpty {
                                Text("索引类型：\(idx.indexType)").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                            }
                            if !idx.indexName.isEmpty {
                                Text("索引名：\(idx.indexName)").font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                            }
                            ForEach(idx.params.keys.sorted(), id: \.self) { key in
                                Text("\(key): \(idx.params[key] ?? "")")
                                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                            }
                        }
                        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 5))
                    }
                }
                if !detail.partitions.isEmpty {
                    Text("分区（\(detail.partitions.count)）").font(.system(size: 11, weight: .semibold)).foregroundStyle(PanelPalette.muted)
                    ForEach(detail.partitions, id: \.self) { part in
                        Label(part, systemImage: "square.split.2x2")
                            .font(.system(size: 11, design: .monospaced))
                    }
                }
            }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
        }.background(PanelPalette.listing)
    }

    @ViewBuilder private var entityBody: some View {
        if let entity = session.selectedEntity {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let distance = entity.distance {
                        HStack {
                            Text("相似度 / 距离").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                            Spacer()
                            Text(verbatim: String(format: "%.6f", distance))
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(PanelPalette.good)
                        }
                    }
                    Text(verbatim: entity.rawJSON)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.padding(9)
            }.background(PanelPalette.listing)
        } else {
            Text("在数据或检索结果表格中选中一行，即可在此查看完整 Payload 与向量 JSON。")
                .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                .padding(9).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(PanelPalette.listing)
        }
    }

    private func rawJSONBody(_ detail: VectorCollectionDetail) -> some View {
        ScrollView {
            Text(verbatim: detail.rawJSON)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
        }.background(PanelPalette.listing)
    }

    private var connectionDetails: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                if let profile = session.profile {
                    info("引擎", profile.engine.title)
                    info("名称", profile.name)
                    info("地址", profile.address)
                    info("协议", profile.scheme.title(for: profile.engine))
                    if !profile.username.isEmpty { info("用户名", profile.username) }
                    if let db = session.databaseTitle { info("当前数据库", db) }
                    if session.connected {
                        Text("点击左侧 Collection 查看字段 Schema、向量维度和索引详情。")
                            .font(.system(size: 12)).foregroundStyle(PanelPalette.muted).padding(.top, 4)
                    }
                }
            }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func info(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            Text(verbatim: value).font(.system(size: 12)).textSelection(.enabled)
        }
    }

    private func pill(_ text: String, color: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 9, weight: .medium, design: .monospaced))
            .foregroundStyle(color)
            .fixedSize()
            .padding(.horizontal, 4).padding(.vertical, 2)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
    }

    private func tabButton(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: .medium)).lineLimit(1)
                .padding(.horizontal, 7).frame(height: 24).contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchButton(ink: active ? PanelPalette.ink : PanelPalette.muted,
                                     fill: active ? PanelPalette.selected : .clear))
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

// MARK: - Expandable REST Request Preview Strip

private struct VectorRequestPreview: View {
    let request: String
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DatabaseRule()
            Button { expanded.toggle() } label: {
                HStack(spacing: 7) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold)).frame(width: 10)
                    Text("已执行请求").fontWeight(.semibold).fixedSize()
                    if !expanded {
                        Text(verbatim: String(request.replacingOccurrences(of: "\n", with: " ").prefix(220)))
                            .font(.system(size: 11, design: .monospaced)).lineLimit(1)
                            .foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
                    }
                    Spacer(minLength: 2)
                }.font(.system(size: 11)).padding(.horizontal, 9).frame(height: 27).contentShape(Rectangle())
            }.buttonStyle(WorkbenchButton(ink: PanelPalette.ink))
            if expanded {
                ScrollView([.vertical, .horizontal]) {
                    Text(verbatim: request).font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PanelPalette.accent).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 9).padding(.vertical, 5)
                }.frame(height: 92).background(PanelPalette.listing)
            }
        }.background(PanelPalette.surface)
    }
}

// MARK: - Quick Create Collection Sheet

private struct VectorCreateCollectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let engine: VectorDBEngine
    let database: String
    let create: (VectorCreateCollectionRequest) async throws -> Void

    @State private var name = ""
    @State private var dimension = "1536"
    @State private var metricType: String
    @State private var primaryField = "id"
    @State private var vectorField: String
    @State private var idType = "Int64"
    @State private var autoID = true
    @State private var dynamicField = true
    @State private var busy = false
    @State private var error: String?

    init(engine: VectorDBEngine, database: String, create: @escaping (VectorCreateCollectionRequest) async throws -> Void) {
        self.engine = engine
        self.database = database
        self.create = create
        _metricType = State(initialValue: engine.metricChoices.first?.0 ?? "COSINE")
        _vectorField = State(initialValue: engine == .milvus ? "vector" : (engine == .pgvector || engine == .elasticsearch) ? "embedding" : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(engine.supportsDatabases ? "新建 Collection（\(database)）" : engine == .elasticsearch ? "新建 Elasticsearch 索引" : "新建 \(engine.title) Collection")
                .font(.system(size: 15, weight: .semibold))
            Text(engine == .milvus
                 ? "使用 Milvus 快速建表接口，自动创建主键、向量字段及默认索引。"
                 : engine == .qdrant
                     ? "通过 Qdrant REST 接口创建 Collection，并配置向量维度与距离度量。"
                     : engine == .pgvector
                         ? "自动启用 pgvector 扩展，创建含主键、content、metadata JSONB 与向量列的表并建立 HNSW 索引。"
                         : engine == .elasticsearch
                             ? "创建含 dense_vector、text 与 metadata 映射的 Elasticsearch 索引（名称需为小写）。"
                             : "通过 Weaviate Schema 接口创建 Collection（向量维度在首次写入时自动推断）。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            VStack(spacing: 8) {
                row("名称") {
                    WorkbenchField(label: "Collection 名称", text: $name,
                                   placeholder: engine == .weaviate ? "例如 Article（首字母需大写）" : "例如 documents",
                                   autofocus: true)
                }
                if engine != .weaviate {
                    row("向量维度") { WorkbenchField(label: "维度", text: $dimension, placeholder: "例如 1536 / 768 / 1024") }
                }
                row("距离度量") {
                    WorkbenchDropdown("距离度量", selection: $metricType, choices: engine.metricChoices)
                }
                if engine == .milvus || engine == .pgvector {
                    row("主键字段") { WorkbenchField(label: "主键字段名", text: $primaryField, placeholder: "id") }
                    row("主键类型") {
                        WorkbenchDropdown("主键类型", selection: $idType, choices: [("Int64", "Int64"), ("VarChar", "VarChar")])
                    }
                    row("向量字段") { WorkbenchField(label: "向量字段名", text: $vectorField, placeholder: engine == .pgvector ? "embedding" : "vector") }
                    row(nil) {
                        HStack(spacing: 14) {
                            Toggle("自动生成主键 (AutoID)", isOn: $autoID).toggleStyle(.checkbox)
                            if engine == .milvus {
                                Toggle("启用动态字段", isOn: $dynamicField).toggleStyle(.checkbox)
                            }
                        }
                    }
                } else if engine == .elasticsearch {
                    row("向量字段") {
                        WorkbenchField(label: "dense_vector 字段名", text: $vectorField, placeholder: "embedding")
                    }
                } else {
                    row("命名向量") {
                        WorkbenchField(label: "命名向量（选填）", text: $vectorField, placeholder: "留空使用默认未命名向量，或填名称如 text")
                    }
                }
            }.font(.system(size: 12)).disabled(busy)
            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                WorkbenchAction("创建", primary: true, shortcut: .defaultAction, action: submit).disabled(busy)
            }
            if busy { WorkbenchActivityLine() }
        }
        .padding(16).frame(width: 440)
        .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .interactiveDismissDisabled(busy)
    }

    private func row<Content: View>(_ label: String?, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(label ?? "").frame(width: 66, alignment: .leading).padding(.top, 6).accessibilityHidden(true)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func submit() {
        error = nil
        let dim: Int
        if engine == .weaviate {
            dim = 0
        } else {
            guard let parsed = Int(dimension.trimmingCharacters(in: .whitespaces)), (1...32_768).contains(parsed) else {
                error = "请输入有效的向量维度（1 到 32768）。"
                return
            }
            dim = parsed
        }
        let req = VectorCreateCollectionRequest(
            database: database,
            collectionName: name,
            dimension: dim,
            metricType: metricType,
            primaryFieldName: primaryField,
            vectorFieldName: vectorField,
            idType: idType,
            autoID: autoID,
            enableDynamicField: dynamicField
        )
        busy = true
        Task {
            defer { busy = false }
            do {
                try await create(req)
                dismiss()
            } catch {
                self.error = (error as? LocalizedError)?.errorDescription ?? "创建 Collection 失败。"
            }
        }
    }
}

// MARK: - Insert JSON Entity Sheet

private struct VectorInsertEntitySheet: View {
    @Environment(\.dismiss) private var dismiss
    let engine: VectorDBEngine
    let collection: String
    let database: String
    let detail: VectorCollectionDetail?
    let insert: (String) async throws -> Void

    @State private var jsonText: String
    @State private var busy = false
    @State private var error: String?

    init(engine: VectorDBEngine, collection: String, database: String, detail: VectorCollectionDetail?,
         insert: @escaping (String) async throws -> Void) {
        self.engine = engine
        self.collection = collection
        self.database = database
        self.detail = detail
        self.insert = insert
        _jsonText = State(initialValue: Self.templateJSON(for: detail, engine: engine))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("插入数据到「\(collection)」").font(.system(size: 15, weight: .semibold))
                Spacer()
                if let vec = detail?.vectorFields.first, let dim = vec.dimension {
                    WorkbenchAction("填入随机 \(dim)D 模板", compact: true) {
                        jsonText = Self.templateJSON(for: detail, engine: engine, randomVector: true)
                    }.disabled(busy)
                }
            }
            Text(engine == .qdrant ? "输入 JSON 对象或数组。指定已有 ID 会覆盖对应 Point；省略 ID 则创建新 Point。" : "输入单个 JSON 对象 `{...}` 或对象数组 `[{...}]`。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            TextEditor(text: $jsonText)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(height: 240)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                .disabled(busy)
            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                WorkbenchAction("插入", primary: true, action: submit).disabled(busy)
            }
            if busy { WorkbenchActivityLine() }
        }
        .padding(16).frame(width: 520)
        .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .interactiveDismissDisabled(busy)
    }

    private func submit() {
        error = nil
        busy = true
        let payload = jsonText
        Task {
            defer { busy = false }
            do {
                try await insert(payload)
                dismiss()
            } catch {
                self.error = (error as? LocalizedError)?.errorDescription ?? "插入数据失败。"
            }
        }
    }

    private static func templateJSON(for detail: VectorCollectionDetail?, engine: VectorDBEngine, randomVector: Bool = false) -> String {
        if engine == .elasticsearch {
            let firstVec = detail?.vectorFields.first
            let vecName = firstVec?.name ?? "embedding"
            let dim = firstVec?.dimension ?? 4
            let vecStr = randomVector
                ? VectorInputParser.randomVector(dimension: dim)
                : "[\(Array(repeating: "0.1", count: min(dim, 4)).joined(separator: ", "))]"
            return "[\n  {\n    \"_id\": \"doc-1\",\n    \"text\": \"sample\",\n    \"\(vecName)\": \(vecStr)\n  }\n]"
        }
        if engine == .weaviate {
            let firstVec = detail?.vectorFields.first
            let dim = firstVec?.dimension ?? 4
            let vecStr = randomVector
                ? VectorInputParser.randomVector(dimension: dim)
                : "[\(Array(repeating: "0.1", count: min(dim, 4)).joined(separator: ", "))]"
            let vecLine: String
            if let name = firstVec?.name, name != WeaviateClient.unnamedVectorField {
                vecLine = "    \"vectors\": { \"\(name)\": \(vecStr) }"
            } else {
                vecLine = "    \"vector\": \(vecStr)"
            }
            let propLines = (detail?.scalarFields ?? [])
                .filter { !$0.isPrimary }
                .prefix(4)
                .map { "      \"\($0.name)\": \"\"" }
            let propsBlock = propLines.isEmpty ? "      \"text\": \"sample\"" : propLines.joined(separator: ",\n")
            return "[\n  {\n    \"properties\": {\n\(propsBlock)\n    },\n\(vecLine)\n  }\n]"
        }
        if engine == .qdrant {
            let firstVec = detail?.vectorFields.first
            let dim = firstVec?.dimension ?? 4
            let vecStr = randomVector
                ? VectorInputParser.randomVector(dimension: dim)
                : "[\(Array(repeating: "0.0", count: min(dim, 4)).joined(separator: ", "))]"
            let vectorFieldLine: String
            if let name = firstVec?.name, name != QdrantClient.unnamedVectorField {
                vectorFieldLine = "    \"vector\": { \"\(name)\": \(vecStr) }"
            } else {
                vectorFieldLine = "    \"vector\": \(vecStr)"
            }
            return "[\n  {\n\(vectorFieldLine),\n    \"payload\": {\n      \"text\": \"sample\"\n    }\n  }\n]"
        }
        guard let detail, !detail.fields.isEmpty else {
            return "[\n  {\n    \"vector\": [0.1, 0.2, 0.3],\n    \"text\": \"sample\"\n  }\n]"
        }
        var lines: [String] = []
        for field in detail.fields {
            if field.isPrimary && field.autoID { continue }
            if field.isVector {
                let dim = field.dimension ?? 4
                let vec: String
                if randomVector {
                    vec = VectorInputParser.randomVector(dimension: dim)
                } else {
                    let preview = Array(repeating: "0.0", count: min(dim, 4)).joined(separator: ", ")
                    vec = dim <= 4 ? "[\(preview)]" : "[\(preview)]"
                }
                lines.append("    \"\(field.name)\": \(vec)")
            } else if field.dataType.lowercased().contains("int") {
                lines.append("    \"\(field.name)\": 1")
            } else if field.dataType.lowercased().contains("float") || field.dataType.lowercased().contains("double") {
                lines.append("    \"\(field.name)\": 0.0")
            } else if field.dataType.lowercased().contains("bool") {
                lines.append("    \"\(field.name)\": true")
            } else if field.dataType.lowercased().contains("json") {
                lines.append("    \"\(field.name)\": {}")
            } else {
                lines.append("    \"\(field.name)\": \"\"")
            }
        }
        return "[\n  {\n\(lines.joined(separator: ",\n"))\n  }\n]"
    }
}
