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
    @State private var section = Section.query
    @State private var responseTab = ResponseTab.body
    @State private var streamMode = false
    @State private var showLibrary = true
    @State private var requestFraction = 0.48
    @GestureState private var dragOffset: CGFloat = 0
    @State private var sheet: Sheet?
    @State private var failure: String?
    @State private var previewStyle = PreviewStyle.formatted
    @State private var jsonTree: APIJSONNode?
    @State private var search = ""
    @State private var runTarget: APICollection?
    @State private var confirmRawCurl = false
    @State private var bodyPreview = APIResponseBodyPreview()
    @State private var foldDocument: APIJSONFoldDocument?
    @State private var foldProjection: APIJSONFoldDocument.Projection?
    @State private var foldedLines: Set<Int> = []
    @Environment(\.locale) private var locale
    @Environment(\.workbenchToast) private var toasts

    init(session: APISession, library: APILibrary = .shared, open: @escaping (APIRequest) -> Void) {
        self.session = session; self.library = library; self.open = open
        _section = State(initialValue: session.request.bodyKind == .none ? .query : .body)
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
    enum PreviewStyle: CaseIterable, Titled {
        case formatted, raw, tree

        var title: LocalizedStringResource {
            switch self {
            case .formatted: "格式化视图"
            case .raw: "原文"
            case .tree: "折叠树"
            }
        }
    }
    private enum Sheet: Identifiable {
        case paste(APIPasteSheet.Input, id: UUID = UUID())
        case environments, authSecret, oauth, runner, certificate, library, save

        var id: String {
            switch self {
            case .paste(_, let id): "paste-\(id)"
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
                    libraryView.frame(width: 201)
                    Rectangle().fill(PanelPalette.track).frame(width: 1)
                }
                VStack(spacing: 0) {
                    toolbar(narrow: geometry.size.width < 700)
                    Divider()
                    ZStack {
                        httpWorkspace.opacity(streamMode ? 0 : 1).allowsHitTesting(!streamMode).accessibilityHidden(streamMode)
                        if streamMode { APIStreamsPage() }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .font(.system(size: 12)).foregroundStyle(PanelPalette.ink).background(PanelPalette.surface)
        .sheet(item: $sheet) { active in sheets(active).preferredColorScheme(.dark) }
        .alert("API 工作台", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好", role: .cancel) { failure = nil }
        } message: { Text(failure ?? "") }
        .confirmationDialog("运行「\(runTarget?.name ?? "")」中的所有请求？", isPresented: Binding(get: { runTarget != nil }, set: { if !$0 { runTarget = nil } }), titleVisibility: .visible, presenting: runTarget) { target in
            Button("运行集合") { sheet = .runner; session.run(target, in: library) }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("按集合顺序发送实际请求，包含写操作。请先确认目标环境。网络错误或断言失败后停止。") }
        .confirmationDialog("复制原始请求头？", isPresented: $confirmRawCurl, titleVisibility: .visible) {
            Button("复制 cURL 与原始请求头") {
                attempt { try copy(APIInterchange.copyCurl(session.request, inheritedAuth: library.request(session.request.id)?.1, preservingHeaders: true)) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("原始请求头可能含令牌或 Cookie。复制会将其明文放入剪贴板，不会读取钥匙串或执行命令。URL、参数和正文仍按脱敏规则处理。")
        }
        .onChange(of: session.response?.id, initial: true) {
            foldedLines = []
            refreshPreview()
        }
        .onChange(of: previewStyle) { refreshPreview() }
        .onChange(of: locale) { refreshPreview() }
    }

    private var libraryView: some View {
        APILibrarySidebar(library: library, activeID: session.request.id, open: open,
                          export: { collection in attempt { try saveFile(APIInterchange.exportPostman(collection), name: "FastShell.postman_collection.json") } },
                          run: { if !session.running { runTarget = $0 } })
    }

    private func toolbar(narrow: Bool) -> some View {
        HStack(spacing: 6) {
            WorkbenchAction("集合", compact: true) {
                if narrow { sheet = .library } else { showLibrary.toggle() }
            }
            WorkbenchAction("粘贴导入", compact: true) {
                let value = NSPasteboard.general.string(forType: .string) ?? ""
                guard value.utf8.count <= 512 * 1024 else { failure = localized("剪贴板内容超过 512 KiB。"); return }
                sheet = .paste(.clipboard(value))
            }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            Spacer(minLength: 2)
            WorkbenchDropdown(localized("协议模式"), selection: $streamMode, choices: [(false, localized("HTTP")), (true, localized("WebSocket / SSE"))]).frame(maxWidth: 140)
            WorkbenchMenuButton(label: localized("请求操作"), items: {
                [WorkbenchPopupItem(localized("导入 Postman 集合…"), icon: "square.and.arrow.down") { importFile() },
                 WorkbenchPopupItem(localized("复制脱敏 cURL"), icon: "doc.on.doc") {
                     attempt { try copy(APIInterchange.copyCurl(session.request, inheritedAuth: library.request(session.request.id)?.1)) }
                 },
                 WorkbenchPopupItem(localized("复制含原始请求头的 cURL…"), icon: "doc.on.clipboard") { confirmRawCurl = true },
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

    private var requestBar: some View {
        HStack(spacing: 6) {
            WorkbenchDropdown(localized("HTTP 方法"), selection: $session.request.method,
                choices: Array(Set(["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", session.request.method])).sorted().map { ($0, $0) })
                .frame(width: 80).disabled(session.request.bodyKind == .graphQL)
            WorkbenchField(label: localized("请求地址"), text: $session.request.url, placeholder: "https://{{host}}/api/…")
                .font(.system(size: 12, design: .monospaced)).frame(minWidth: 40)
            if session.request.url.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("http://") {
                Image(systemName: "lock.open").foregroundStyle(PanelPalette.warning)
                    .help("明文 HTTP：请求和响应不会加密。")
                    .accessibilityLabel("明文 HTTP")
            }
            WorkbenchAction("保存", compact: true) { sheet = .save }.disabled(session.running)
            WorkbenchAction(session.running ? "取消" : "发送", primary: true, compact: true) {
                if session.running { session.cancel() } else { session.send(in: library) }
            }.keyboardShortcut(.return, modifiers: [.command]).disabled(!session.running && session.request.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
                        case .query: APIFieldRows(label: "查询参数", items: $session.request.query)
                        case .headers: APIFieldRows(label: "请求头", items: $session.request.headers, automatic: automaticHeaders)
                        case .authentication: authEditor
                        case .rules: APIRulesEditor(assertions: $session.request.assertions, extractions: $session.request.extractions)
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
            Text("认证值仅保存在系统钥匙串。OAuth 授权完成后作为 Bearer 使用，不自动刷新。")
                .foregroundStyle(PanelPalette.muted).font(.system(size: 11))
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

    @State private var bodyFormatError: String?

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

    private var automaticHeaders: [APITransport.Header] {
        let names = Set(session.request.headers.filter(\.enabled).map { $0.key.trimmingCharacters(in: .whitespaces).lowercased() })
        var values: [APITransport.Header] = [.init(name: "Host", value: localized("从请求地址计算"))]
        values += APITransport.defaultHeaders.filter { !names.contains($0.name.lowercased()) }
        values += [.init(name: "Accept-Encoding", value: localized("由系统按支持的压缩格式协商")),
                   .init(name: "Connection", value: localized("由系统按 HTTP 协议管理"))]
        if !names.contains("content-type"), let type = APITransport.bodyMediaType(for: session.request.bodyKind) {
            values.append(.init(name: "Content-Type", value: type))
        }
        return values
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 9) {
            WorkbenchDropdown(localized("超时"), selection: $session.request.timeout, choices: [5, 15, 30, 60, 120].map { (Double($0), localized("\($0) 秒")) })
            Toggle("跟随同源重定向", isOn: $session.request.followsRedirects).toggleStyle(.checkbox)
            Toggle("保留此标签的 Cookie 会话", isOn: $session.useCookies).toggleStyle(.checkbox)
            HStack {
                WorkbenchAction("清除会话 Cookie", compact: true) { session.clearCookies() }.disabled(session.running)
                WorkbenchAction(session.clientIdentity == nil ? "选择客户端证书…" : "管理客户端证书…", compact: true) { sheet = .certificate }.disabled(session.running)
            }
            Text("Cookie 和客户端证书仅在当前标签使用，关闭标签即清除。TLS 使用系统证书验证。")
                .foregroundStyle(PanelPalette.muted).font(.system(size: 11))
        }
    }

    private var responseEditor: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Text("响应").fontWeight(.semibold)
                Spacer()
                if session.running { ProgressView().controlSize(.small).accessibilityLabel("正在发送请求") }
                if let response = session.response {
                    let status = response.statusCode
                    let reason = status == 200 ? "OK" : HTTPURLResponse.localizedString(forStatusCode: status)
                    Label("\(status) \(reason)", systemImage: status >= 400 ? "exclamationmark.circle" : "circle.fill")
                        .foregroundStyle(response.statusCode >= 400 ? PanelPalette.error : PanelPalette.good).lineLimit(1)
                    Text("\(Int(response.elapsed * 1000)) ms · \(ByteCountFormatter.string(fromByteCount: Int64(response.receivedBytes), countStyle: .file))")
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted).lineLimit(1)
                }
            }.padding(.horizontal, 9).frame(height: 27)
            if let note = session.notice { Text(note).foregroundStyle(PanelPalette.warning).padding(.horizontal, 9).padding(.bottom, 4).lineLimit(3) }
            if let response = session.response {
                if response.redirectWasBlocked { Text("已拦截重定向；未向新地址发送原请求。") .foregroundStyle(PanelPalette.warning).padding(.horizontal, 9) }
                strip(ResponseTab.allCases, selected: $responseTab)
                switch responseTab {
                case .body: responseBody(response)
                case .headers: headers(response.headers.filter { $0.name.caseInsensitiveCompare("Set-Cookie") != .orderedSame })
                case .cookies: headers(response.headers.filter { $0.name.caseInsensitiveCompare("Set-Cookie") == .orderedSame })
                case .checks: results
                }
            } else if session.notice == nil {
                Spacer()
                Text(session.running ? "正在等待服务器响应…" : "发送请求后在这里查看响应。")
                    .foregroundStyle(PanelPalette.muted).frame(maxWidth: .infinity)
                Spacer()
            } else {
                Spacer()
            }
        }.background(PanelPalette.listing)
    }

    private func responseBody(_ response: APITransport.Response) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                WorkbenchField(label: localized("搜索响应"), text: $search, placeholder: localized("搜索正文"), icon: "magnifyingglass").frame(maxWidth: 200)
                WorkbenchDropdown(localized("正文视图"), selection: $previewStyle, choices: PreviewStyle.allCases.map { ($0, localized($0.title)) }).frame(maxWidth: 88)
                if let document = foldDocument, !document.blocks.isEmpty, search.isEmpty {
                    WorkbenchMenuButton(label: localized("JSON 折叠"), items: {
                        [WorkbenchPopupItem(localized("折叠全部"), icon: "chevron.right") { setFolded(Set(document.blocks.keys)) },
                         WorkbenchPopupItem(localized("展开全部"), icon: "chevron.down") { setFolded([]) }]
                    }) {
                        Label("折叠", systemImage: "chevron.up.chevron.down").labelStyle(.iconOnly)
                            .frame(width: 26, height: 23).background(PanelPalette.track, in: RoundedRectangle(cornerRadius: 5))
                    }.buttonStyle(.plain).help("折叠或展开全部 JSON 块")
                }
                WorkbenchAction("复制", compact: true) { attempt { try copy(bodyPreview.text) } }.disabled(bodyPreview.text.isEmpty)
                WorkbenchAction("另存…", compact: true) { attempt { try saveFile(response.body, name: "response.bin") } }.disabled(response.reachedDownloadLimit)
                Spacer(minLength: 0)
            }.padding(.horizontal, 7).padding(.top, 4)
            if response.previewIsTruncated || response.reachedDownloadLimit {
                Text(response.reachedDownloadLimit ? "响应达到 16 MiB 下载上限，无法另存为完整文件。" : "仅预览前 256 KiB，另存可获取完整响应。")
                    .foregroundStyle(PanelPalette.muted).padding(.horizontal, 9)
            }
            if previewStyle == .tree, search.isEmpty, let jsonTree {
                ScrollView {
                    VStack(alignment: .leading) { OutlineGroup([jsonTree], children: \.children) { node in
                        Text(verbatim: node.label).textSelection(.enabled)
                    } }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }.font(.system(size: 11, design: .monospaced))
            } else if bodyPreview.isFormattedJSON && search.isEmpty {
                APICodeEditor(text: .constant(foldProjection?.text ?? bodyPreview.text), syntax: .json,
                              label: "格式化 JSON 响应", readOnly: true, folding: foldControls,
                              unfoldedText: foldedLines.isEmpty ? nil : bodyPreview.text)
                    .id(response.id)
            } else {
                ScrollView([.vertical, .horizontal]) {
                    let lines = search.isEmpty ? bodyPreview.text : bodyPreview.text.split(separator: "\n", omittingEmptySubsequences: false).filter { $0.localizedStandardContains(search) }.joined(separator: "\n")
                    Text(verbatim: lines.isEmpty ? (localized(search.isEmpty ? "无文本预览，可另存二进制响应。" : "没有匹配的行。")) : lines)
                        .font(.system(size: 11, design: .monospaced)).textSelection(.enabled).padding(8)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
        }
    }

    private func headers(_ values: [APITransport.Header]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                if values.isEmpty { Text("没有可显示的条目。") .foregroundStyle(PanelPalette.muted) }
                ForEach(Array(values.enumerated()), id: \.offset) { _, header in
                    Text(verbatim: "\(header.name): \(header.value)").textSelection(.enabled)
                }
            }.font(.system(size: 11, design: .monospaced)).padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var results: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 5) {
                if session.verdicts.isEmpty { Text("没有断言。") .foregroundStyle(PanelPalette.muted) }
                APIVerdictList(verdicts: session.verdicts)
                if !session.extractedKeys.isEmpty {
                    let keys = session.extractedKeys.formatted(.list(type: .and).locale(locale))
                    Text("已验证提取：\(keys)")
                }
            }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func strip<T: Hashable & Titled>(_ choices: [T], selected: Binding<T>) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 2) {
                ForEach(choices, id: \.self) { option in
                    Button { selected.wrappedValue = option } label: {
                        Text(option.title).padding(.horizontal, 8).frame(height: 24)
                            .background(selected.wrappedValue == option ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(selected.wrappedValue == option ? PanelPalette.accent : PanelPalette.muted)
                    }.buttonStyle(.plain).accessibilityAddTraits(selected.wrappedValue == option ? .isSelected : [])
                }
            }.padding(.horizontal, 7).padding(.bottom, 3)
        }.scrollIndicators(.hidden).background(PanelPalette.surface)
    }

    @ViewBuilder private func sheets(_ active: Sheet) -> some View {
        switch active {
        case .paste(let input, _): APIPasteSheet(input: input) { preview in
            if !preview.isCollection, let first = preview.collection.requests.first {
                if session.request.url.isEmpty && library.request(session.request.id) == nil {
                    var incoming = first; incoming.id = session.request.id; session.request = incoming
                } else { open(first) }
                section = first.bodyKind == .none ? .query : .body
            } else { try library.importCollection(preview.collection) }
        }
        case .environments: APIEnvironmentSheet(library: library, active: $session.environmentID)
        case .authSecret: APICredentialSheet(secretID: $session.request.auth.secretID)
        case .oauth: APIOAuthSheet { token in
            let id = session.request.auth.secretID ?? UUID()
            try APISecrets.put(token, at: id)
            session.request.auth = .init(kind: .bearer, secretID: id)
        }
        case .runner: APIRunSheet(session: session)
        case .certificate: APICertificateSheet(session: session, library: library)
        case .library: VStack(spacing: 0) {
            HStack { Text("API 集合").font(.headline); Spacer(); WorkbenchAction("关闭") { sheet = nil } }.padding(10)
            libraryView
        }.frame(width: 360, height: 495).background(PanelPalette.surface)
        case .save: APISaveSheet(library: library, request: session.request, environmentID: session.environmentID) { name, environmentID in
            session.request.name = name
            session.request.environmentID = environmentID
            session.environmentID = environmentID
            toasts?.show(.init(text: localized("已保存 API 请求"), icon: "checkmark.circle"))
        }
        }
    }

    private func importFile() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]; panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        attempt {
            // Present the parsed preview and the sheet together. No UI state is read by the importer.
            sheet = .paste(.postman(try APIPostmanAdapter.previewFile(url)))
        }
    }

    private var foldControls: WorkbenchLineGutter.Folding? {
        guard let document = foldDocument, !document.blocks.isEmpty else { return nil }
        let folded = foldedLines
        return .init(sourceLineCount: document.lineCount, sourceLines: foldProjection?.sourceLines,
                     isFolded: { document.blocks[$0] == nil ? nil : folded.contains($0) },
                     toggle: { line in
                         var next = foldedLines
                         if !next.insert(line).inserted { next.remove(line) }
                         setFolded(next)
                     })
    }

    private func setFolded(_ lines: Set<Int>) {
        foldedLines = lines
        foldProjection = foldDocument?.project(lines, locale: locale)
    }

    private func refreshPreview() {
        jsonTree = nil
        foldDocument = nil
        foldProjection = nil
        guard let result = session.response else { bodyPreview = APIResponseBodyPreview(); return }
        let data = result.previewData
        let preview = APIResponseBodyPreview(data: data, truncated: result.previewIsTruncated, formatsJSON: previewStyle != .raw)
        bodyPreview = preview
        if previewStyle == .formatted, preview.isFormattedJSON {
            let document = APIJSONFoldDocument(preview.text)
            foldDocument = document
            foldProjection = document.project(foldedLines, locale: locale)
        } else if previewStyle == .tree, preview.isFormattedJSON,
                  let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            var budget = 1_000
            jsonTree = APIJSONNode.build(json, name: localized("根"), depth: 0, budget: &budget, locale: locale)
        }
    }
    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    private func attempt(_ operation: () throws -> Void) { do { try operation() } catch { failure = APISession.message(error, locale: locale) } }
    private func copy(_ text: String) throws {
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else { throw APIProblem(localized: "无法写入剪贴板。") }
        toasts?.show(.init(text: localized("已复制"), icon: "doc.on.doc"))
    }
    private func saveFile(_ data: Data, name: String) throws {
        let panel = NSSavePanel(); panel.nameFieldStringValue = name
        if panel.runModal() == .OK, let url = panel.url { try data.write(to: url, options: .atomic) }
    }
}

private struct APIJSONNode: Identifiable {
    let id = UUID()
    let label: String
    let children: [Self]?
    static func build(_ value: Any, name: String, depth: Int, budget: inout Int, locale: Locale) -> Self? {
        guard budget > 0 else { return nil }
        budget -= 1
        let name = String(name.prefix(180))
        if let map = value as? [String: Any] {
            var children: [Self] = []
            if depth < 20 {
                for key in map.keys.sorted() {
                    guard let value = map[key], let node = build(value, name: key, depth: depth + 1, budget: &budget, locale: locale) else { break }
                    children.append(node)
                }
            }
            if children.count < map.count { children.append(.init(label: WorkbenchLocalization.string("其余条目请在正文中查看", locale: locale), children: nil)) }
            return .init(label: "\(name)  {\(map.count)}", children: children.isEmpty ? nil : children)
        }
        if let array = value as? [Any] {
            var children: [Self] = []
            if depth < 20 {
                for (index, value) in array.enumerated() {
                    guard let node = build(value, name: "[\(index)]", depth: depth + 1, budget: &budget, locale: locale) else { break }
                    children.append(node)
                }
            }
            if children.count < array.count { children.append(.init(label: WorkbenchLocalization.string("其余条目请在正文中查看", locale: locale), children: nil)) }
            return .init(label: "\(name)  [\(array.count)]", children: children.isEmpty ? nil : children)
        }
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])) ?? Data()
        return .init(label: "\(name): \(String(String(decoding: data, as: UTF8.self).prefix(360)))", children: nil)
    }
}
