import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkbenchConnectors
import WorkbenchUI

@MainActor
struct APIWorkbench: View {
    @Bindable var session: APISession
    let open: (APIRequest) -> Void
    let library: APILibrary
    let entityActions: ((String) -> [WorkbenchPopupItem])?
    enum ProtocolMode: String, CaseIterable, Identifiable {
        case http
        case grpc
        case stream

        var id: String { rawValue }
        var titleResource: LocalizedStringResource {
            switch self {
            case .http: "HTTP"
            case .grpc: "gRPC"
            case .stream: "WS / SSE"
            }
        }
    }

    @State var section = Section.query
    @State var responseTab = ResponseTab.body
    @State var protocolMode = ProtocolMode.http
    @State var showLibrary = true
    @State var requestFraction = 0.48
    @GestureState private var dragOffset: CGFloat = 0
    @State var sheet: Sheet?
    @State var failure: String?
    @State var previewStyle = PreviewStyle.formatted
    @State var jsonTreeBox: APIImmutableJSONBox?
    @State var search = ""
    @State var runTarget: APICollection?
    @State var confirmRawCurl = false
    @State var confirmProdWrite = false
    @State var pendingOverwriteCurl: APIRequest?
    @State var showTimingPopover = false
    @State var choosingCustomCA = false
    @ObservedObject private var tunnelBroker = SSHTunnelBroker.shared
    @State var bodyPreview = APIResponseBodyPreview()
    @State var foldDocument: APIJSONFoldDocument?
    @State var foldProjection: APIJSONFoldDocument.Projection?
    @State var foldedLines: Set<Int> = []
    @State var previewTask: Task<Void, Never>?
    @State var formattingPreview = false
    @Environment(\.locale) var locale
    @Environment(\.workbenchToast) var toasts

    init(session: APISession, library: APILibrary = .shared, open: @escaping (APIRequest) -> Void,
         entityActions: ((String) -> [WorkbenchPopupItem])? = nil) {
        self.session = session; self.library = library; self.open = open; self.entityActions = entityActions
        _section = State(initialValue: session.request.bodyKind == .none ? .query : .body)
        _protocolMode = State(initialValue: ProtocolMode(rawValue: session.request.protocolModeRaw ?? "") ?? .http)
    }

    protocol Titled { var title: LocalizedStringResource { get } }

    enum Section: CaseIterable, Titled {
        case query, headers, authentication, body, rules, options

        var title: LocalizedStringResource {
            switch self {
            case .query: "参数"
            case .headers: "请求头"
            case .authentication: "认证"
            case .body: "请求体"
            case .rules: "断言"
            case .options: "选项"
            }
        }
    }
    enum ResponseTab: CaseIterable, Titled {
        case body, headers, cookies, checks

        var title: LocalizedStringResource {
            switch self {
            case .body: "正文"
            case .headers: "响应头"
            case .cookies: "Cookie"
            case .checks: "检查结果"
            }
        }
    }
    enum PreviewStyle: String, CaseIterable, Titled {
        case formatted, raw, tree

        var title: LocalizedStringResource {
            switch self {
            case .formatted: "格式化视图"
            case .raw: "原文"
            case .tree: "折叠树"
            }
        }
    }
    enum Sheet: Identifiable {
        case paste(APIPasteSheet.Input, id: UUID = UUID())
        case openAPIMerge, codeGen, historyDiff, aiDiagnosis
        case environments, authSecret, oauth, runner, certificate, library, save

        var id: String {
            switch self {
            case .paste(_, let id): "paste-\(id)"
            case .openAPIMerge: "openAPIMerge"
            case .codeGen: "codeGen"
            case .historyDiff: "historyDiff"
            case .aiDiagnosis: "aiDiagnosis"
            case .environments: "environments"
            case .authSecret: "authSecret"
            case .oauth: "oauth"
            case .runner: "runner"
            case .certificate: "certificate"
            case .library: "library"
            case .save: "save"
            }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                if showLibrary && geometry.size.width >= 700 {
                    libraryView.frame(width: 208)
                    Rectangle().fill(PanelPalette.track).frame(width: 1)
                }
                VStack(spacing: 0) {
                    toolbar(narrow: geometry.size.width < 700)
                    Divider()
                    if let failure {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(PanelPalette.error)
                            Text(failure).font(.system(size: 11)).foregroundStyle(PanelPalette.error).lineLimit(2)
                            Spacer()
                            WorkbenchAction("关闭", compact: true) { self.failure = nil }
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(PanelPalette.error.opacity(0.08))
                        Divider()
                    }
                    ZStack {
                        httpWorkspace
                            .opacity(protocolMode == .http ? 1 : 0)
                            .allowsHitTesting(protocolMode == .http)
                            .accessibilityHidden(protocolMode != .http)
                        if protocolMode == .grpc {
                            GRPCWorkbenchView(session: session, library: library)
                        } else if protocolMode == .stream {
                            APIStreamsPage(apiSession: session, library: library)
                        }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .environmentSafetyChrome(activeEnvironmentTier)
        .font(.system(size: 12)).foregroundStyle(PanelPalette.ink).background(PanelPalette.surface)
        .fileImporter(isPresented: $choosingCustomCA, allowedContentTypes: [.item]) { result in
            if case let .success(url) = result {
                do { session.request.customCAPEM = try RDPPrivateCA.read(url) }
                catch { failure = error.localizedDescription }
            }
        }
        .sheet(isPresented: $confirmProdWrite) {
            WorkbenchConfirmSheet(
                title: localized("生产环境写请求确认"),
                message: localized("当前处于 PROD 生产环境，即将向服务器发送 \(session.request.method) 变更请求。请核对地址与参数。"),
                confirmTitle: localized("确认发送"),
                destructive: true,
                onConfirm: {
                    confirmProdWrite = false
                    session.send(in: library)
                },
                onCancel: { confirmProdWrite = false }
            )
        }
        .sheet(item: $sheet) { active in sheets(active) }
        .sheet(isPresented: Binding(get: { runTarget != nil }, set: { if !$0 { runTarget = nil } })) {
            if let target = runTarget {
                WorkbenchConfirmSheet(
                    title: localized("运行集合中的所有请求？"),
                    message: localized("将按「\(target.name)」顺序发送实际请求（含写操作）。网络错误或断言失败后自动停止。"),
                    confirmTitle: localized("运行集合"),
                    destructive: false,
                    onConfirm: {
                        runTarget = nil
                        sheet = .runner
                        session.run(target, in: library)
                    },
                    onCancel: { runTarget = nil }
                )
            }
        }
        .sheet(isPresented: $confirmRawCurl) {
            WorkbenchConfirmSheet(
                title: localized("复制原始请求头？"),
                message: localized("原始请求头可能含令牌或 Cookie。复制会将其明文放入剪贴板，不会读取钥匙串或执行命令。"),
                confirmTitle: localized("复制 cURL"),
                destructive: false,
                onConfirm: {
                    confirmRawCurl = false
                    attempt { try copy(APIInterchange.copyCurl(session.request, inheritedAuth: library.request(session.request.id)?.1, preservingHeaders: true)) }
                },
                onCancel: { confirmRawCurl = false }
            )
        }
        .sheet(isPresented: Binding(get: { pendingOverwriteCurl != nil }, set: { if !$0 { pendingOverwriteCurl = nil } })) {
            if let incoming = pendingOverwriteCurl {
                WorkbenchConfirmSheet(
                    title: localized("覆盖当前未保存的请求？"),
                    message: localized("当前标签页「\(session.request.name)」存在未保存修改（*）。确认覆盖当前标签，或取消后在新标签页中打开。"),
                    confirmTitle: localized("覆盖当前标签"),
                    destructive: true,
                    onConfirm: {
                        var copyReq = APIQueryURLSync.normalizeRequest(incoming)
                        copyReq.id = session.request.id
                        session.request = copyReq
                        section = incoming.bodyKind == .none ? .query : .body
                        pendingOverwriteCurl = nil
                    },
                    onCancel: {
                        open(incoming)
                        pendingOverwriteCurl = nil
                    }
                )
            }
        }
        .onChange(of: protocolMode) { _, mode in
            session.request.protocolModeRaw = mode == .http ? nil : mode.rawValue
        }
        .onChange(of: session.request.id, initial: true) {
            let normalized = APIQueryURLSync.normalizeRequest(session.request)
            if normalized != session.request {
                if !session.isDirty {
                    session.replaceBaselineAndRequest(normalized)
                } else {
                    session.request = normalized
                }
            }
        }
        .onChange(of: session.response?.id, initial: true) {
            foldedLines = []
            bodyPreview = APIResponseBodyPreview()
            refreshPreview()
        }
        .onChange(of: previewStyle) { refreshPreview() }
        .onChange(of: locale) { refreshPreview() }
        .onDisappear {
            previewTask?.cancel()
            previewTask = nil
        }
    }

    var libraryView: some View {
        APILibrarySidebar(library: library, activeID: session.request.id, isActiveDirty: session.isDirty, open: open,
                          export: { collection in attempt { try saveFile(APIInterchange.exportPostman(collection), name: "FastShell.postman_collection.json") } },
                          run: { if !session.running { runTarget = $0 } })
    }

    private func toolbar(narrow: Bool) -> some View {
        HStack(spacing: 6) {
            WorkbenchAction("集合", compact: true) {
                if narrow { sheet = .library } else { showLibrary.toggle() }
            }
            Text(verbatim: session.displayTitle)
                .font(.system(size: 11.5, weight: session.isDirty ? .semibold : .medium))
                .foregroundStyle(session.isDirty ? PanelPalette.warning : PanelPalette.muted)
                .lineLimit(1)
                .frame(maxWidth: 130, alignment: .leading)
                .help(session.isDirty ? localized("当前请求有未保存修改 (*)") : session.request.name)
            WorkbenchAction("粘贴导入", compact: true) {
                let value = NSPasteboard.general.string(forType: .string) ?? ""
                guard value.utf8.count <= 512 * 1024 else { failure = localized("剪贴板内容超过 512 KiB。"); return }
                sheet = .paste(.clipboard(value))
            }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            Spacer(minLength: 2)
            if protocolMode != .stream {
                if let tier = activeEnvironmentTier {
                    EnvironmentBadge(tier: tier, compact: true)
                }
                let envChoices: [(UUID?, String)] = [(nil, localized("无环境"))]
                    + library.environments.map { (Optional($0.id), $0.name) }
                WorkbenchDropdown(localized("环境"), selection: $session.environmentID, choices: envChoices)
                    .frame(maxWidth: 124)
            }
            WorkbenchSegmentedTabs(selection: $protocolMode, items: ProtocolMode.allCases) { mode in
                localized(mode.titleResource)
            }
            .fixedSize()

            if protocolMode == .http {
                WorkbenchAction("代码", systemImage: "chevron.left.forwardslash.chevron.right", compact: true) {
                    sheet = .codeGen
                }
                .help("生成 Go / Python / TypeScript / Rust / Java / cURL 客户端代码")
            }

            WorkbenchMenuButton(label: localized("请求操作"), items: {
                [WorkbenchPopupItem(localized("导入 / 合并 OpenAPI (YAML / JSON / URL)…"), icon: "doc.badge.gearshape") { sheet = .openAPIMerge },
                 WorkbenchPopupItem(localized("导入 Postman 集合…"), icon: "square.and.arrow.down") { importFile() },
                 WorkbenchPopupItem(localized("生成多语言客户端代码…"), icon: "chevron.left.forwardslash.chevron.right") { sheet = .codeGen },
                 WorkbenchPopupItem(localized("复制脱敏 cURL"), icon: "doc.on.doc") {
                     attempt { try copy(APIInterchange.copyCurl(session.request, inheritedAuth: library.request(session.request.id)?.1)) }
                 },
                 WorkbenchPopupItem(localized("复制含原始请求头的 cURL…"), icon: "doc.on.clipboard") { confirmRawCurl = true },
                 WorkbenchPopupItem(localized("响应历史 JSON Diff…"), icon: "arrow.left.arrow.right.square") { sheet = .historyDiff },
                 WorkbenchPopupItem(localized("复制为新请求"), icon: "plus.square.on.square") {
                     var request = session.request
                     request.id = UUID()
                     request.name = localized("\(request.name) 副本")
                     open(request)
                 },
                 WorkbenchPopupItem(localized("环境管理…"), icon: "switch.2") { sheet = .environments }]
            }) {
                Image(systemName: "ellipsis").frame(width: 25, height: 23).background(PanelPalette.track, in: RoundedRectangle(cornerRadius: 5))
            }.buttonStyle(.plain)
        }.padding(.horizontal, 9).frame(height: 37)
    }

    private var httpWorkspace: some View {
        VStack(spacing: 0) {
            requestBar
            Divider()
            GeometryReader { geometry in
                let height = max(0, geometry.size.height - 7)
                let minimum = min(112, height / 2)
                let first = min(height - minimum, max(minimum, height * requestFraction + dragOffset))
                VStack(spacing: 0) {
                    requestEditor.frame(height: first).clipped()
                    Rectangle().fill(PanelPalette.track).frame(height: 1).padding(.vertical, 3)
                        .contentShape(Rectangle())
                        .gesture(DragGesture(coordinateSpace: .global).updating($dragOffset) { value, state, _ in state = value.translation.height }
                            .onEnded { value in if height > 0 { requestFraction = min(0.8, max(0.2, requestFraction + value.translation.height / height)) } })
                        .accessibilityLabel("调整请求区高度")
                        .accessibilityAdjustableAction { direction in
                            switch direction { case .increment: requestFraction = min(0.8, requestFraction + 0.05)
                            case .decrement: requestFraction = max(0.2, requestFraction - 0.05); @unknown default: break }
                        }
                    responseEditor.frame(height: max(0, height - first)).clipped()
                }
            }
        }
    }

    private var urlInputBinding: Binding<String> {
        Binding(
            get: { session.request.url },
            set: { nextURL in
                guard session.request.url != nextURL else { return }
                session.request.url = nextURL
                session.request.query = APIQueryURLSync.mergeURLIntoQuery(
                    url: nextURL,
                    existingQuery: session.request.query
                )
            }
        )
    }

    private var queryRowsBinding: Binding<[APIField]> {
        Binding(
            get: { session.request.query },
            set: { nextQuery in
                guard session.request.query != nextQuery else { return }
                session.request.query = nextQuery
                session.request.url = APIQueryURLSync.applyQueryToURL(
                    currentURL: session.request.url,
                    query: nextQuery
                )
            }
        )
    }

    private var requestBar: some View {
        HStack(spacing: 6) {
            WorkbenchDropdown(localized("HTTP 方法"), selection: $session.request.method,
                choices: Array(Set(["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", session.request.method])).sorted().map { ($0, $0) })
                .frame(width: 80).disabled(session.request.bodyKind == .graphQL)
            WorkbenchField(label: localized("请求地址"), text: urlInputBinding, placeholder: "https://{{host}}/api/…")
                .font(.system(size: 12, design: .monospaced)).frame(minWidth: 40)
            if session.request.url.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("http://") {
                Image(systemName: "lock.open").foregroundStyle(PanelPalette.warning)
                    .help("明文 HTTP：请求和响应不会加密。")
                    .accessibilityLabel("明文 HTTP")
            }
            WorkbenchAction(session.isDirty ? "保存 *" : "保存", compact: true) { sheet = .save }
                .keyboardShortcut("s", modifiers: [.command])
                .disabled(session.running)
            WorkbenchAction(session.running ? "取消" : "发送", primary: true, compact: true) {
                if session.running {
                    session.cancel()
                } else if activeEnvironmentTier == .prod && ProductionSafetyGuard.isMutatingHTTPMethod(session.request.method) {
                    confirmProdWrite = true
                } else {
                    session.send(in: library)
                }
            }.keyboardShortcut(.return, modifiers: [.command]).disabled(!session.running && APIQueryURLSync.baseURLIsBlank(session.request.url))
        }.padding(8)
    }

    private var requestEditor: some View {
        VStack(alignment: .leading, spacing: 0) {
            strip(Section.allCases, selected: $section)
            if section == .body {
                bodyEditor.padding(9).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        switch section {
                        case .query: APIFieldRows(label: "查询参数", items: queryRowsBinding)
                        case .headers: APIFieldRows(label: "请求头", items: $session.request.headers, automatic: automaticHeaders)
                        case .authentication: authEditor
                        case .rules: APIRulesEditor(assertions: $session.request.assertions, extractions: $session.request.extractions, crossStackAssertions: $session.request.crossStackAssertions)
                        case .options: options
                        case .body: EmptyView()
                        }
                    }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }.background(PanelPalette.listing)
    }

    private var authEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            WorkbenchDropdown(localized("认证方式"), selection: $session.request.auth.kind, choices: APIAuthKind.allCases.map { ($0, localized($0.title)) })
            if session.request.auth.kind == .basic {
                WorkbenchField(label: localized("用户名"), text: $session.request.auth.username, placeholder: localized("Basic 用户名"))
            }
            if session.request.auth.kind == .apiKey {
                WorkbenchField(label: localized("API Key 名称"), text: $session.request.auth.key, placeholder: localized("如 X-API-Key"))
                WorkbenchDropdown(localized("API Key 位置"), selection: $session.request.auth.inQuery, choices: [(false, localized("请求头")), (true, localized("查询参数"))])
            }
            HStack {
                if [.basic, .bearer, .apiKey].contains(session.request.auth.kind) {
                    WorkbenchAction(session.request.auth.secretID == nil ? "设置凭据…" : "管理凭据…", compact: true) { sheet = .authSecret }
                }
                WorkbenchAction("OAuth 2.0 / PKCE…", compact: true) { sheet = .oauth }
            }
            Text("认证值仅保存在系统钥匙串。")
                .foregroundStyle(PanelPalette.muted).font(.system(size: 11))
            APIPreRequestAuthEditor(
                config: Binding(
                    get: { session.request.preRequestAuth ?? APIPreRequestAuthConfig() },
                    set: { session.request.preRequestAuth = $0.mode == .none ? nil : $0 }
                ),
                library: library,
                currentRequestID: session.request.id
            )
        }
    }

    private var bodyEditor: some View {
        VStack(alignment: .leading, spacing: 7) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(APIBodyKind.allCases, id: \.self) { kind in
                        let selected = session.request.bodyKind == kind
                        Button {
                            session.request.bodyKind = kind
                            bodyFormatError = nil
                            if kind == .graphQL { session.request.method = "POST" }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: selected ? "largecircle.fill.circle" : "circle").accessibilityHidden(true)
                                Text(kind.title).fixedSize()
                            }.padding(.horizontal, 6).frame(height: 25)
                        }.buttonStyle(.plain)
                            .background(selected ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(selected ? PanelPalette.accent : PanelPalette.muted)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }.padding(.horizontal, 2)
            }.scrollIndicators(.hidden).fixedSize(horizontal: false, vertical: true)
            switch session.request.bodyKind {
            case .none:
                Text("此请求不发送正文。").foregroundStyle(PanelPalette.muted)
            case .form, .multipart:
                ScrollView {
                    APIFieldRows(label: "表单字段", items: $session.request.form, files: session.request.bodyKind == .multipart)
                }
            case .json:
                jsonTools(label: "JSON 正文", text: $session.request.body)
                APICodeEditor(text: $session.request.body, syntax: .json, label: "JSON 正文")
            case .text:
                APICodeEditor(text: $session.request.body, syntax: .plain, label: "文本正文")
            case .graphQL:
                APICodeEditor(text: $session.request.body, syntax: .graphQL, label: "GraphQL 查询")
                jsonTools(label: "JSON 变量", text: $session.request.graphQLVariables)
                APICodeEditor(text: $session.request.graphQLVariables, syntax: .json, label: "GraphQL JSON 变量")
                    .frame(maxHeight: 110)
            }
        }.onChange(of: session.request.bodyKind) { bodyFormatError = nil }
    }

    @State var bodyFormatError: String?

    private func jsonTools(label: LocalizedStringResource, text: Binding<String>) -> some View {
        HStack(spacing: 7) {
            Text(label).foregroundStyle(PanelPalette.muted)
            if let bodyFormatError {
                Text(bodyFormatError).foregroundStyle(PanelPalette.warning).lineLimit(1).help(bodyFormatError)
            }
            Spacer(minLength: 0)
            WorkbenchAction("格式化", compact: true) {
                do { text.wrappedValue = try APIJSONFormatting.pretty(text.wrappedValue); bodyFormatError = nil }
                catch { bodyFormatError = APISession.message(error, locale: locale) }
            }.disabled(text.wrappedValue.isEmpty)
        }.onChange(of: text.wrappedValue) { bodyFormatError = nil }
    }

    private var hasEffectiveRequestBody: Bool {
        guard session.request.method.uppercased() != "HEAD" else { return false }
        switch session.request.bodyKind {
        case .none:
            return false
        case .json:
            return !session.request.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .text, .graphQL:
            return !session.request.body.isEmpty
        case .form, .multipart:
            return session.request.form.contains { $0.enabled && !$0.isEmpty }
        }
    }

    private var automaticHeaders: [APITransport.Header] {
        let names = Set(session.request.headers.filter(\.enabled).map { $0.key.trimmingCharacters(in: .whitespaces).lowercased() })
        var values: [APITransport.Header] = [.init(name: "Host", value: localized("从请求地址计算"))]
        values += APITransport.defaultHeaders.filter { !names.contains($0.name.lowercased()) }
        values += [.init(name: "Accept-Encoding", value: localized("由系统按支持的压缩格式协商")),
                   .init(name: "Connection", value: localized("由系统按 HTTP 协议管理"))]
        if hasEffectiveRequestBody, !names.contains("content-type"), let type = APITransport.bodyMediaType(for: session.request.bodyKind) {
            values.append(.init(name: "Content-Type", value: type))
        }
        return values
    }

    private var activeEnvironmentTier: EnvironmentTier? {
        guard let env = library.environment(session.environmentID) else { return nil }
        if let tier = env.environmentTier { return tier }
        let lower = env.name.lowercased()
        if lower == "生产" || lower == "prod" || lower == "production" { return .prod }
        return nil
    }

    private var options: some View {
        let envSSH = library.environment(session.environmentID)?.sshProfileID
        let envSSHTitle = envSSH.flatMap { tunnelBroker.sshProfileName(for: $0) }
        let noneLabel = envSSHTitle.map { localized("继承环境隧道（\($0)）") } ?? localized("不使用（直连）")
        return VStack(alignment: .leading, spacing: 9) {
            WorkbenchDropdown(localized("超时"), selection: $session.request.timeout, choices: [5, 15, 30, 60, 120].map { (Double($0), localized("\($0) 秒")) })
            HStack(spacing: 8) {
                Text("通过 SSH 主机路由").foregroundStyle(PanelPalette.ink)
                WorkbenchDropdown(
                    localized("通过 SSH 主机路由"),
                    selection: $session.request.sshProfileID,
                    choices: tunnelBroker.sshChoices(
                        noneLabel: noneLabel,
                        currentID: session.request.sshProfileID,
                        missingLabel: localized("绑定的 SSH 主机不存在")
                    )
                )
            }
            if session.request.sshProfileID != nil || envSSH != nil {
                Text("已启用 SSH 隧道直连：将在 SSH 本地随机转发端口上建立连接，同时自动保留原始 HTTPS SNI 与 Host 请求头。")
                    .foregroundStyle(PanelPalette.accent).font(.system(size: 11))
            }
            HStack(spacing: 8) {
                WorkbenchTogglePill(title: "跟随同源重定向", isOn: $session.request.followsRedirects)
                WorkbenchTogglePill(title: "保留 Cookie 会话", isOn: $session.useCookies)
                WorkbenchTogglePill(title: "跳过 TLS 证书校验 (-k)", isOn: $session.request.insecureSkipTLSVerify)
            }
            if session.request.insecureSkipTLSVerify {
                Label("已跳过服务端 TLS 证书校验，仅建议在内网自签名联调时临时启用。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(PanelPalette.warning).font(.system(size: 11))
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Text("自定义 CA PEM").fontWeight(.medium)
                    WorkbenchAction("从证书文件载入…", compact: true) { choosingCustomCA = true }.disabled(session.running)
                    if session.request.customCAPEM?.isEmpty == false {
                        WorkbenchAction("清除自定义 CA", compact: true) { session.request.customCAPEM = nil }.disabled(session.running)
                    }
                }
                APITextInput(
                    text: Binding(
                        get: { session.request.customCAPEM ?? "" },
                        set: { session.request.customCAPEM = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
                    ),
                    label: "自定义 CA PEM"
                ).frame(height: 68)
            }
            HStack {
                WorkbenchAction("清除会话 Cookie", compact: true) { session.clearCookies() }.disabled(session.running)
                WorkbenchAction(session.clientIdentity == nil ? "选择客户端证书…" : "管理客户端证书…", compact: true) { sheet = .certificate }.disabled(session.running)
            }
            Text("内置动态变量：{{$timestamp}}、{{$isoTimestamp}}、{{$uuid}}、{{$randomInt}}。Cookie 和客户端证书仅在当前标签使用。")
                .foregroundStyle(PanelPalette.muted).font(.system(size: 11))
        }.task { await tunnelBroker.refreshSSHProfiles() }
    }

}
