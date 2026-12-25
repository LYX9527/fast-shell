import AppKit
import Security
import SwiftUI
import WorkbenchConnectors

@MainActor
struct APILibrarySidebar: View {
    @APIViewLocalization private var localized
    let library: APILibrary
    let activeID: UUID
    var isActiveDirty: Bool = false
    let open: (APIRequest) -> Void
    let export: (APICollection) -> Void
    let run: (APICollection) -> Void
    @State private var history = false
    @State private var query = ""
    @State private var historyPage = 0
    @State private var unavailableHistory = false
    private let historyPageSize = 20
    @State private var edit: APICollection?
    @State private var collapsed: Set<UUID> = []
    @State private var failure: String?
    @State private var pendingRemove: Removal?

    private enum Removal {
        case request(APIRequest), group(APICollection)
        var title: LocalizedStringResource {
            switch self {
            case .request: "确定删除此已保存请求？"
            case .group(let group): "删除「\(group.name)」整组？"
            }
        }
    }

    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 5) {
                WorkbenchAction("集合", primary: !history, compact: true) { history = false }
                WorkbenchAction("历史", primary: history, compact: true) { history = true }
                Spacer(minLength: 0)
                if !history {
                    WorkbenchAction("＋", compact: true) { open(APIRequest()) }
                        .help("新建 API 请求")
                        .accessibilityLabel("新建 API 请求")
                    WorkbenchAction("新建组", systemImage: "folder.badge.plus", compact: true) { edit = .init(name: "") }
                        .help("新建 API 集合")
                        .accessibilityLabel("新建 API 集合")
                } else {
                    WorkbenchAction("清空", compact: true) { clearingHistory = true }.disabled(library.history.isEmpty)
                }
            }
            WorkbenchField(label: localized("搜索 API"), text: $query, placeholder: localized(history ? "搜索方法或主机" : "搜索请求"), icon: "magnifyingglass")
            if let failure = library.failure { Text(failure).foregroundStyle(PanelPalette.warning) }
            if let failure {
                HStack(spacing: 5) {
                    Text(failure).font(.system(size: 10.5)).foregroundStyle(PanelPalette.error).lineLimit(2)
                    Spacer(minLength: 0)
                    WorkbenchAction("关闭", compact: true) { self.failure = nil }
                }
            }
            if unavailableHistory {
                HStack(spacing: 5) {
                    Text("此记录只保留请求摘要，本机没有可恢复的草稿。").font(.system(size: 10.5)).foregroundStyle(PanelPalette.warning).lineLimit(2)
                    Spacer(minLength: 0)
                    WorkbenchAction("知道了", compact: true) { unavailableHistory = false }
                }
            }
            if history { historyContents }
            else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(visibleCollectionRows) { row in
                            switch row {
                            case let .collection(collection, depth): collectionHeading(collection, depth: depth)
                            case let .request(request, depth): requestRow(request, depth: depth)
                            }
                        }
                    }
                }
            }
        }.padding(7).background(PanelPalette.surface)
        .sheet(item: $edit) { value in APICollectionSheet(library: library, value: value) }
        .sheet(isPresented: Binding(get: { pendingRemove != nil }, set: { if !$0 { pendingRemove = nil } })) {
            if let removal = pendingRemove {
                WorkbenchConfirmSheet(
                    title: localized(removal.title),
                    message: {
                        if case .group = removal {
                            return localized("将删除此组内的所有已保存请求和子文件夹。已打开的标签和 API 历史不会被清除。")
                        }
                        return localized("删除后无法从本地集合恢复该请求。")
                    }(),
                    confirmTitle: localized("删除"),
                    destructive: true,
                    onConfirm: {
                        pendingRemove = nil
                        remove(removal)
                    },
                    onCancel: { pendingRemove = nil }
                )
            }
        }
        .sheet(isPresented: $clearingHistory) {
            WorkbenchConfirmSheet(
                title: localized("清空本地 API 历史？"),
                message: localized("将清除所有本地请求摘要与近期内存草稿。"),
                confirmTitle: localized("清空"),
                destructive: true,
                onConfirm: {
                    clearingHistory = false
                    attempt { try library.clearHistory() }
                },
                onCancel: { clearingHistory = false }
            )
        }
        .onChange(of: history) { query = ""; historyPage = 0 }
        .onChange(of: query) { historyPage = 0 }
        .onChange(of: library.history.first?.id) { historyPage = 0 }
        .onChange(of: localized.locale) { historyPage = 0 }
    }
    @State private var clearingHistory = false

    private var historyContents: some View {
        let entries = library.history.filter {
            matches($0.method + " " + $0.displayLabel(locale: localized.locale))
        }
        let pageCount = max(1, (entries.count + historyPageSize - 1) / historyPageSize)
        let page = min(historyPage, pageCount - 1)
        return VStack(spacing: 5) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(entries.dropFirst(page * historyPageSize).prefix(historyPageSize)) { entry in
                        historyRow(entry)
                    }
                    if entries.isEmpty { Text("没有匹配的历史记录。").foregroundStyle(PanelPalette.muted).padding(5) }
                }
            }.id(page)
            if pageCount > 1 {
                HStack(spacing: 4) {
                    WorkbenchAction("上一页", compact: true) { historyPage = page - 1 }.disabled(page == 0)
                    Spacer(minLength: 0)
                    Text("\(page + 1) / \(pageCount)").monospacedDigit().foregroundStyle(PanelPalette.muted)
                    Spacer(minLength: 0)
                    WorkbenchAction("下一页", compact: true) { historyPage = page + 1 }.disabled(page + 1 >= pageCount)
                }
            }
        }
    }

    private func historyRow(_ entry: APIHistoryEntry) -> some View {
        let label = entry.displayLabel(locale: localized.locale)
        let source: LocalizedStringResource = switch library.historySource(entry) {
        case .draft: "恢复为新草稿"
        case .saved: "打开已保存版本的副本"
        case .unavailable: "仅摘要，无法恢复"
        }
        return Button {
            if let draft = library.restore(entry) { open(draft) }
            else { unavailableHistory = true }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "\(entry.method)  \(label)").lineLimit(1).truncationMode(.middle)
                Text("\(entry.status) · \(entry.date.formatted(.dateTime.month().day().hour().minute().locale(localized.locale)))")
                    .foregroundStyle(PanelPalette.muted)
                Text(source).font(.system(size: 10)).foregroundStyle(PanelPalette.muted).lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(5).contentShape(Rectangle())
        }.buttonStyle(.plain).help(Text(source))
    }

    private enum CollectionRow: Identifiable {
        case collection(APICollection, Int), request(APIRequest, Int)
        var id: UUID {
            switch self {
            case let .collection(collection, _): collection.id
            case let .request(request, _): request.id
            }
        }
    }

    private var visibleCollectionRows: [CollectionRow] {
        var rows: [CollectionRow] = []
        func append(_ collection: APICollection, depth: Int) {
            rows.append(.collection(collection, depth))
            guard !collapsed.contains(collection.id) || !query.isEmpty else { return }
            for request in collection.requests where matches(request.name + " " + request.method + " " + request.url) {
                rows.append(.request(request, depth))
            }
            if depth < 12 {
                for folder in collection.folders { append(folder, depth: depth + 1) }
            }
        }
        for collection in library.collections { append(collection, depth: 0) }
        return rows
    }

    private func collectionHeading(_ collection: APICollection, depth: Int) -> some View {
        WorkbenchDisclosureRow(title: collection.name, isExpanded: !collapsed.contains(collection.id) || !query.isEmpty,
                               locksExpansion: !query.isEmpty, menuLabel: localized("集合操作"), toggle: {
            if !collapsed.insert(collection.id).inserted { collapsed.remove(collection.id) }
        }, items: {
            [WorkbenchPopupItem(localized("名称、文件夹与认证…"), icon: "pencil") { edit = collection },
             WorkbenchPopupItem(localized("运行集合…"), icon: "play") { run(collection) },
             WorkbenchPopupItem(localized("导出脱敏 Postman 集合…"), icon: "square.and.arrow.up") { export(collection) },
             WorkbenchPopupItem(localized("删除整组…"), icon: "trash", destructive: true, separator: true) { pendingRemove = .group(collection) }]
        })
        .padding(.leading, 2 + CGFloat(depth) * 7)
    }

    private func requestRow(_ request: APIRequest, depth: Int) -> some View {
        let isActive = activeID == request.id
        return Button { open(request) } label: {
            HStack(spacing: 4) {
                Text(verbatim: request.method).font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(PanelPalette.accent).lineLimit(1).frame(width: 35, alignment: .leading)
                Text(verbatim: (isActive && isActiveDirty) ? "* \(request.name)" : request.name).lineLimit(1)
                Spacer(minLength: 0)
            }.padding(4).background(isActive ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(isActive ? .isSelected : [])
            .workbenchContextMenu(request.name) {
                [WorkbenchPopupItem(localized("打开请求"), icon: "arrow.up.right.square") { open(request) },
                 WorkbenchPopupItem(localized("删除已保存请求…"), icon: "trash", destructive: true) { pendingRemove = .request(request) }]
            }.padding(.leading, 2 + CGFloat(depth) * 7)
    }

    private func remove(_ removal: Removal) {
        attempt {
            switch removal {
            case .request(let request): try library.remove(request.id)
            case .group(let group):
                try library.removeCollection(group.id)
                collapsed.remove(group.id)
            }
        }
    }

    private func matches(_ value: String) -> Bool { query.isEmpty || value.localizedStandardContains(query) }
    private func attempt(_ action: () throws -> Void) { do { try action() } catch { failure = APISession.message(error, locale: localized.locale) } }
}

struct APISheetFrame<Body: View, Actions: View>: View {
    let title: LocalizedStringResource
    let note: LocalizedStringResource
    var width: CGFloat = 530
    @ViewBuilder var content: Body
    @ViewBuilder var actions: Actions
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.system(size: 16, weight: .semibold))
            Text(note).font(.system(size: 11)).foregroundStyle(PanelPalette.muted).fixedSize(horizontal: false, vertical: true)
            content
            Divider()
            HStack(spacing: 7) { Spacer(minLength: 0); actions }
        }.padding(14).frame(width: width).font(.system(size: 12)).foregroundStyle(PanelPalette.ink).background(PanelPalette.surface)
    }
}

@MainActor
struct APIPasteSheet: View {
    @APIViewLocalization private var localized
    struct Import {
        let collection: APICollection
        let isCollection: Bool
    }
    enum Input {
        case clipboard(String)
        case postman(APIInterchange.Preview)
    }
    private let fromFile: Bool
    let accept: (Import) throws -> Void
    @State private var text = ""
    @State private var preview: APIInterchange.Preview?
    @State private var failure: String?
    @State private var isCollection = false
    @State private var isCurl = false
    @State private var revealHeaders = false
    @Environment(\.dismiss) private var dismiss

    init(input: Input, accept: @escaping (Import) throws -> Void) {
        self.accept = accept
        switch input {
        case .clipboard(let value):
            fromFile = false
            _text = State(initialValue: value)
        case .postman(let parsed):
            fromFile = true
            _preview = State(initialValue: parsed)
            _isCollection = State(initialValue: true)
        }
    }

    var body: some View {
        APISheetFrame(title: "导入 API 请求", note: fromFile
                      ? "请核对集合预览。确认后保存到本机，不会发送任何请求。"
                      : "在浏览器网络面板复制为 cURL 或 PowerShell，再点击下方按钮；也可粘贴 Postman Collection v2.1。导入不会执行命令、脚本或请求。") {
            if let preview {
                let requests = preview.collection.flattened().map(\.0)
                HStack { Text(verbatim: preview.collection.name).fontWeight(.semibold); Spacer(); Text("\(requests.count) 个请求") }
                if isCollection, !requests.isEmpty {
                    Label("受支持的请求头、参数和正文会保留原值。导入后将在此 Mac 上以明文保存，其中可能含有凭据。", systemImage: "exclamationmark.circle")
                        .foregroundStyle(PanelPalette.warning).fixedSize(horizontal: false, vertical: true)
                }
                if isCurl, let request = requests.first, !request.headers.isEmpty {
                    WorkbenchTogglePill(title: "显示 \(request.headers.count) 条请求头的原始值", isOn: $revealHeaders)
                    Text("请求头已保留在草稿中，其中可能包含凭据。请在发送或复制前检查。")
                        .foregroundStyle(PanelPalette.muted)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(requests.prefix(12)) { request in
                            HStack { Text(request.method).foregroundStyle(PanelPalette.accent); Text(verbatim: request.url).lineLimit(1).truncationMode(.middle) }
                        }
                        if isCurl, let request = requests.first {
                            ForEach(request.headers) { header in
                                HStack(alignment: .firstTextBaseline, spacing: 5) {
                                    Text(verbatim: header.key).fontWeight(.medium)
                                    if header.suppressesHeader == true { Text("cURL 请求头抑制").foregroundStyle(PanelPalette.muted) }
                                    else if revealHeaders { Text(verbatim: header.value).textSelection(.enabled) }
                                }
                            }
                        }
                        ForEach(preview.warnings) { warning in
                            Label("\(warning.path)：\(localized(warning.message))", systemImage: "exclamationmark.circle").foregroundStyle(PanelPalette.warning)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 163)
            } else {
                APITextInput(text: $text, label: "粘贴命令或集合 JSON").frame(height: 165)
            }
            if let failure { Text(failure).foregroundStyle(PanelPalette.error) }
        } actions: {
            WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }
            if let preview {
                if !fromFile { WorkbenchAction("重新粘贴") { self.preview = nil; failure = nil; text = "" } }
                WorkbenchAction(isCollection ? "导入集合" : "打开请求", primary: true) {
                    do { try accept(.init(collection: preview.collection, isCollection: isCollection)); dismiss() }
                    catch { failure = APISession.message(error, locale: localized.locale) }
                }
            } else {
                WorkbenchAction("解析输入", action: parse).disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                WorkbenchAction("从剪贴板解析", primary: true) {
                    guard let value = NSPasteboard.general.string(forType: .string) else { failure = localized("剪贴板中没有文本。"); return }
                    text = value; parse()
                }
            }
        }.onAppear { if !fromFile, preview == nil, !text.isEmpty { parse() } }
    }
    private func parse() {
        do {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.utf8.count <= 512 * 1024 else { throw APIProblem(localized: "只支持 512 KiB 内的导入文本。") }
            isCollection = value.hasPrefix("{")
            isCurl = value.lowercased().hasPrefix("curl")
            revealHeaders = false
            if isCollection { preview = try APIInterchange.importPostman(Data(value.utf8)) }
            else if isCurl { preview = try APIInterchange.importCurl(value) }
            else { preview = try APIInterchange.importPowerShell(value) }
            failure = nil; text = ""
        } catch { failure = APISession.message(error, locale: localized.locale) }
    }
}

@MainActor
struct APISaveSheet: View {
    @APIViewLocalization private var localized
    let library: APILibrary
    let request: APIRequest
    let saved: (String, UUID?) -> Void
    @State private var name: String
    @State private var environmentID: UUID?
    @State private var destination: UUID?
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    init(library: APILibrary, request: APIRequest, environmentID: UUID?, saved: @escaping (String, UUID?) -> Void) {
        self.library = library; self.request = request; self.saved = saved
        _name = State(initialValue: request.name)
        _environmentID = State(initialValue: library.environment(environmentID)?.id)
    }

    var body: some View {
        APISheetFrame(title: "保存请求", note: "请求保存在此 Mac。直接填写的值以明文保存，选中的上传文件不会随请求保存。", width: 440) {
            Text("请求名称").foregroundStyle(PanelPalette.muted)
            WorkbenchField(label: localized("请求名称"), text: $name, placeholder: localized("未命名请求"), autofocus: true)
            Text("保存位置").foregroundStyle(PanelPalette.muted)
            WorkbenchDropdown(localized("保存到集合"), selection: $destination,
                              choices: [(nil, localized("原位置或默认集合"))] + library.collections.flatMap { folders($0) })
            Text("请求环境").foregroundStyle(PanelPalette.muted)
            WorkbenchDropdown(localized("请求环境"), selection: $environmentID,
                              choices: [(nil, localized("无环境"))] + library.environments.map { (Optional($0.id), $0.name) })
            if APILibrary.containsRecognizablePrivateData(request, inheritedAuth: library.request(request.id)?.1 ?? .init()) {
                Label("此请求可能包含凭据或其他隐私信息。仍可保存，也可以改用钥匙串环境变量。", systemImage: "exclamationmark.circle")
                    .foregroundStyle(PanelPalette.warning).fixedSize(horizontal: false, vertical: true)
            }
            if let failure { Text(failure).foregroundStyle(PanelPalette.error) }
        } actions: {
            WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }
            WorkbenchAction("保存", primary: true, shortcut: .defaultAction) {
                do {
                    var result = request
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    result.name = trimmed.isEmpty ? localized("未命名请求") : String(trimmed.prefix(128))
                    result.environmentID = environmentID
                    try library.save(result, collection: destination)
                    saved(result.name, environmentID)
                    dismiss()
                } catch { failure = APISession.message(error, locale: localized.locale) }
            }
        }
    }
    private func folders(_ collection: APICollection, prefix: String = "") -> [(UUID?, String)] {
        let title = prefix + collection.name
        return [(collection.id, title)] + collection.folders.flatMap { folders($0, prefix: title + " / ") }
    }
}

@MainActor
struct APICollectionSheet: View {
    @APIViewLocalization private var localized
    let library: APILibrary
    @State var value: APICollection
    @State private var folder = ""
    @State private var credentials = false
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss
    private var isExisting: Bool { library.collection(value.id) != nil }

    var body: some View {
        APISheetFrame(title: isExisting ? "集合与文件夹" : "新建 API 集合", note: "请求选择继承时，使用所在集合或文件夹的默认认证。", width: 455) {
            WorkbenchField(label: localized("集合名称"), text: $value.name, placeholder: localized("例如 订单服务"))
            WorkbenchField(label: localized("添加子文件夹"), text: $folder, placeholder: localized("可选，例如 订单查询"))
            WorkbenchDropdown(localized("默认认证"), selection: $value.auth.kind, choices: APIAuthKind.allCases.map { ($0, localized($0.title)) })
            if value.auth.kind == .basic { WorkbenchField(label: localized("用户名"), text: $value.auth.username, placeholder: localized("Basic 用户名")) }
            if value.auth.kind == .apiKey {
                WorkbenchField(label: localized("API Key 名称"), text: $value.auth.key, placeholder: localized("如 X-API-Key"))
                WorkbenchDropdown(localized("API Key 位置"), selection: $value.auth.inQuery, choices: [(false, localized("请求头")), (true, localized("查询参数"))])
            }
            if [.basic, .bearer, .apiKey].contains(value.auth.kind) { WorkbenchAction("管理凭据…") { credentials = true } }
            if let failure { Text(failure).foregroundStyle(PanelPalette.error) }
        } actions: {
            WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }
            WorkbenchAction("保存", primary: true, shortcut: .defaultAction) {
                do {
                    value.name = String(value.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
                    let name = String(folder.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
                    if !name.isEmpty { value.folders.append(.init(name: name, auth: .init(kind: .inherit))) }
                    if isExisting { try library.saveCollectionDetails(value) }
                    else { try library.importCollection(value) }
                    dismiss()
                } catch { failure = APISession.message(error, locale: localized.locale) }
            }.disabled(value.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }.sheet(isPresented: $credentials) { APICredentialSheet(secretID: $value.auth.secretID) }
    }
}

@MainActor
struct APICredentialSheet: View {
    @APIViewLocalization private var localized
    @Binding var secretID: UUID?
    @State private var value = ""
    @State private var failure: String?
    @State private var copied = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        APISheetFrame(title: "API 凭据", note: "保存在此 Mac 的系统钥匙串；不随集合或请求历史导出。", width: 430) {
            WorkbenchField(label: localized("凭据值"), text: $value, placeholder: localized("输入新凭据"), secure: true, autofocus: true)
            if let failure { Text(failure).foregroundStyle(PanelPalette.error) }
            if copied { Text("已复制到剪贴板。").foregroundStyle(PanelPalette.good) }
        } actions: {
            if let secretID {
                WorkbenchAction("复制已保存凭据", compact: true) {
                    do {
                        guard let secret = try APISecrets.read(secretID) else { throw APIProblem(localized: "此凭据不在钥匙串中。") }
                        NSPasteboard.general.clearContents(); copied = NSPasteboard.general.setString(secret, forType: .string)
                    } catch { failure = APISession.message(error, locale: localized.locale) }
                }
            }
            WorkbenchAction("关闭", shortcut: .cancelAction) { dismiss() }
            WorkbenchAction("保存", primary: true) {
                do {
                    let id = secretID ?? UUID(); try APISecrets.put(value, at: id); secretID = id; value = ""; dismiss()
                } catch { failure = APISession.message(error, locale: localized.locale) }
            }.disabled(value.isEmpty)
        }
    }
}

@MainActor
struct APIEnvironmentSheet: View {
    @APIViewLocalization private var localized
    let library: APILibrary
    @Binding var active: UUID?
    @State private var selected: UUID?
    @State private var draft = APIEnvironment(name: "")
    @State private var pendingSecrets: [UUID: String] = [:]
    @State private var failure: String?
    @ObservedObject private var tunnelBroker = SSHTunnelBroker.shared
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        APISheetFrame(title: "API 环境", note: "用 {{变量}} 引用值（内置动态变量：{{$timestamp}}、{{$isoTimestamp}}、{{$uuid}}、{{$randomInt}}）。勾选密钥后，值只写入钥匙串。", width: 560) {
            WorkbenchDropdown(localized("编辑环境"), selection: $selected,
                              choices: [(nil, localized("新建环境"))] + library.environments.map { (Optional($0.id), $0.name) })
            HStack(spacing: 8) {
                WorkbenchField(label: localized("环境名称"), text: $draft.name, placeholder: localized("例如 生产 / 开发"))
                EnvironmentTierDropdown(selection: $draft.environmentTier, allowInheritLabel: false)
                    .frame(width: 170)
            }
            HStack(spacing: 8) {
                Text("默认 SSH 隧道").foregroundStyle(PanelPalette.muted)
                WorkbenchDropdown(
                    localized("默认 SSH 隧道"),
                    selection: $draft.sshProfileID,
                    choices: tunnelBroker.sshChoices(
                        noneLabel: localized("不使用（直连）"),
                        currentID: draft.sshProfileID,
                        missingLabel: localized("绑定的 SSH 主机不存在")
                    )
                )
            }
            ScrollView {
                VStack(spacing: 5) {
                    ForEach($draft.variables) { $item in
                        HStack(spacing: 5) {
                            WorkbenchCheckToggleButton(isOn: $item.enabled, accessibilityLabel: "启用")
                            WorkbenchField(label: localized("变量名"), text: $item.key, placeholder: "base_url")
                            if item.secret {
                                WorkbenchField(label: localized("密钥值"), text: Binding(get: { pendingSecrets[item.id] ?? "" }, set: { pendingSecrets[item.id] = $0 }), placeholder: localized("留空不更换"), secure: true)
                            } else { WorkbenchField(label: localized("变量值"), text: $item.value, placeholder: localized("变量值")) }
                            WorkbenchTogglePill(title: "密钥", isOn: $item.secret)
                                .onChange(of: item.secret) { _, enabling in if enabling { pendingSecrets[item.id] = item.value }; item.value = "" }
                            Button { draft.variables.removeAll { $0.id == item.id } } label: { Image(systemName: "xmark.circle") }
                                .buttonStyle(.plain).accessibilityLabel("移除变量")
                        }
                    }
                }
            }.frame(height: 180)
            WorkbenchAction("添加变量", compact: true) { draft.variables.append(.init()) }.disabled(draft.variables.count >= 100)
            if let failure { Text(failure).foregroundStyle(PanelPalette.error) }
        } actions: {
            WorkbenchAction("关闭", shortcut: .cancelAction) { dismiss() }
            WorkbenchAction("保存并选择", primary: true) {
                do {
                    let names = draft.variables.filter { $0.enabled && !$0.key.isEmpty }.map(\.key)
                    guard Set(names).count == names.count, names.allSatisfy({ $0.range(of: #"^[A-Za-z_][A-Za-z0-9_.-]{0,63}$"#, options: .regularExpression) != nil }) else {
                        throw APIProblem(localized: "请填写不重复的变量名（字母或下划线开头，最多 64 字符）。")
                    }
                    draft.name = String(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
                    for item in draft.variables where item.secret {
                        if let value = pendingSecrets[item.id], !value.isEmpty { try APISecrets.put(value, at: item.id) }
                    }
                    try library.saveEnvironment(draft); active = draft.id; dismiss()
                } catch { failure = APISession.message(error, locale: localized.locale) }
            }.disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }.onAppear {
            Task { await tunnelBroker.refreshSSHProfiles() }
            selected = active; reload(selected)
        }.onChange(of: selected) { _, id in reload(id) }
    }
    private func reload(_ id: UUID?) { draft = library.environment(id) ?? .init(name: ""); pendingSecrets = [:]; failure = nil }
}

struct APIVerdictList: View {
    @APIViewLocalization private var localized
    let verdicts: [APIVerdict]
    var body: some View {
        ForEach(Array(verdicts.enumerated()), id: \.offset) { _, verdict in
            Label("\(verdict.passed ? localized("通过") : localized("失败")) · \(localized(verdict.label))",
                  systemImage: verdict.passed ? "checkmark.circle" : "xmark.circle")
                .foregroundStyle(verdict.passed ? PanelPalette.good : PanelPalette.error)
        }
    }
}

@MainActor
struct APIRunSheet: View {
    @APIViewLocalization private var localized
    let session: APISession
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        APISheetFrame(title: "集合运行结果", note: "顺序执行；提取值只在本次运行内可用。实际响应值不会写入运行日志。") {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(session.runRows) { row in
                        VStack(alignment: .leading, spacing: 4) {
                            Label("\(row.name) · \(row.caption)", systemImage: row.passed ? "checkmark.circle" : "xmark.circle")
                                .fontWeight(.semibold)
                            APIVerdictList(verdicts: row.verdicts)
                        }
                    }
                    if session.running { ProgressView().controlSize(.small) }
                    if let note = session.notice { Text(note).foregroundStyle(PanelPalette.warning) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 242)
        } actions: {
            if session.running { WorkbenchAction("停止运行") { session.cancel() } }
            WorkbenchAction("关闭") { dismiss() }.disabled(session.running)
        }.interactiveDismissDisabled(session.running)
    }
}

@MainActor
struct APICertificateSheet: View {
    @APIViewLocalization private var localized
    private struct Identity: Identifiable {
        let id = UUID()
        let name: String
        let value: SecIdentity
    }
    let session: APISession
    let library: APILibrary
    @State private var list: [Identity] = []
    @State private var selected: UUID?
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        APISheetFrame(title: "客户端证书", note: "选择已通过「钥匙串访问」导入的证书及私钥。仅为此标签当前 HTTPS 来源提供证书，切换环境或主机后需重新选择。", width: 485) {
            WorkbenchDropdown(localized("证书"), selection: $selected, choices: [(nil, localized("选择证书"))] + list.map { (Optional($0.id), $0.name) })
            if let failure { Text(failure).foregroundStyle(PanelPalette.error) }
            if list.isEmpty { Text("没有读取到包含私钥的证书。") .foregroundStyle(PanelPalette.muted) }
        } actions: {
            if session.clientIdentity != nil { WorkbenchAction("移除证书") { session.clearIdentity(); dismiss() } }
            WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }
            WorkbenchAction("使用证书", primary: true) {
                guard let identity = list.first(where: { $0.id == selected }) else { return }
                do { try session.setIdentity(APITransport.ClientIdentity(identity.value), in: library); dismiss() }
                catch { failure = APISession.message(error, locale: localized.locale) }
            }.disabled(selected == nil)
        }.onAppear(perform: load)
    }
    private func load() {
        var result: CFTypeRef?
        let query: [String: Any] = [kSecClass as String: kSecClassIdentity, kSecMatchLimit as String: kSecMatchLimitAll, kSecReturnRef as String: true]
        let status = KeychainInteraction.serialized { SecItemCopyMatching(query as CFDictionary, &result) }
        guard status == errSecSuccess || status == errSecItemNotFound else { failure = localized("无法读取钥匙串证书。"); return }
        list = (result as? [SecIdentity] ?? []).prefix(100).compactMap { identity in
            var certificate: SecCertificate?
            guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else { return nil }
            return Identity(name: (SecCertificateCopySubjectSummary(certificate) as String?) ?? localized("客户端证书"), value: identity)
        }
    }
}
