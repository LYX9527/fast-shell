import AppKit
import SwiftUI
import UniformTypeIdentifiers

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
    @State private var bodyPreview = APIResponseBodyPreview()
    @State private var foldDocument: APIJSONFoldDocument?
    @State private var foldProjection: APIJSONFoldDocument.Projection?
    @State private var foldedLines: Set<Int> = []
    @Environment(\.workbenchToast) private var toasts

    init(session: APISession, library: APILibrary = .shared, open: @escaping (APIRequest) -> Void) {
        self.session = session; self.library = library; self.open = open
        _section = State(initialValue: session.request.bodyKind == .none ? .query : .body)
    }

    enum Section: String, CaseIterable { case query = "参数", headers = "请求头", authentication = "认证", body = "请求体", rules = "断言", options = "选项" }
    enum ResponseTab: String, CaseIterable { case body = "正文", headers = "响应头", cookies = "Cookie", checks = "检查结果" }
    enum PreviewStyle: String, CaseIterable { case formatted = "格式化", raw = "原文", tree = "折叠树" }
    private enum Sheet: String, Identifiable { case paste, environments, authSecret, oauth, runner, certificate, library, save; var id: Self { self } }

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
        .sheet(item: $sheet, onDismiss: { fileImportText = "" }) { active in sheets(active).preferredColorScheme(.dark) }
        .alert("API 工作台", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好", role: .cancel) { failure = nil }
        } message: { Text(failure ?? "") }
        .confirmationDialog("运行「\(runTarget?.name ?? "")」中的所有请求？", isPresented: Binding(get: { runTarget != nil }, set: { if !$0 { runTarget = nil } }), titleVisibility: .visible, presenting: runTarget) { target in
            Button("运行集合") { sheet = .runner; session.run(target, in: library) }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("按集合顺序发送实际请求，包含写操作。请先确认目标环境。网络错误或断言失败后停止。") }
        .onChange(of: session.response?.id, initial: true) {
            foldedLines = []
            refreshPreview()
        }
        .onChange(of: previewStyle) { refreshPreview() }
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
                guard value.utf8.count <= 512 * 1024 else { failure = "剪贴板内容超过 512 KiB。"; return }
                fileImportText = value; sheet = .paste
            }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            Spacer(minLength: 2)
            WorkbenchDropdown("协议模式", selection: $streamMode, choices: [(false, "HTTP"), (true, "WebSocket / SSE")]).frame(maxWidth: 140)
            WorkbenchMenuButton(label: "请求操作", items: {
                [WorkbenchPopupItem("导入 Postman 集合…", icon: "square.and.arrow.down") { importFile() },
                 WorkbenchPopupItem("复制脱敏 cURL", icon: "doc.on.doc") {
                     attempt { try copy(APIInterchange.copyCurl(session.request, inheritedAuth: library.request(session.request.id)?.1)) }
                 },
                 WorkbenchPopupItem("复制为新请求", icon: "plus.square.on.square") {
                    var request = session.request; request.id = UUID(); request.name += " 副本"; open(request)
                 },
                 WorkbenchPopupItem("环境管理…", icon: "switch.2") { sheet = .environments }]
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
            WorkbenchDropdown("HTTP 方法", selection: $session.request.method,
                choices: Array(Set(["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", session.request.method])).sorted().map { ($0, $0) })
                .frame(width: 80).disabled(session.request.bodyKind == .graphQL)
            WorkbenchField(label: "请求地址", text: $session.request.url, placeholder: "https://{{host}}/api/…")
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
            WorkbenchDropdown("认证方式", selection: $session.request.auth.kind, choices: APIAuthKind.allCases.map { ($0, $0.title) })
            if session.request.auth.kind == .basic {
                WorkbenchField(label: "用户名", text: $session.request.auth.username, placeholder: "Basic 用户名")
            }
            if session.request.auth.kind == .apiKey {
                WorkbenchField(label: "API Key 名称", text: $session.request.auth.key, placeholder: "如 X-API-Key")
                WorkbenchDropdown("API Key 位置", selection: $session.request.auth.inQuery, choices: [(false, "请求头"), (true, "查询参数")])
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

    private func jsonTools(label: String, text: Binding<String>) -> some View {
        HStack(spacing: 7) {
            Text(label).foregroundStyle(PanelPalette.muted)
            if let bodyFormatError {
                Text(bodyFormatError).foregroundStyle(PanelPalette.warning).lineLimit(1).help(bodyFormatError)
            }
            Spacer(minLength: 0)
            WorkbenchAction("格式化", compact: true) {
                do { text.wrappedValue = try APIJSONFormatting.pretty(text.wrappedValue); bodyFormatError = nil }
                catch { bodyFormatError = APISession.message(error) }
            }.disabled(text.wrappedValue.isEmpty)
        }.onChange(of: text.wrappedValue) { bodyFormatError = nil }
    }

    private var automaticHeaders: [APITransport.Header] {
        let names = Set(session.request.headers.filter(\.enabled).map { $0.key.trimmingCharacters(in: .whitespaces).lowercased() })
        var values: [APITransport.Header] = [.init(name: "Host", value: "从请求地址计算")]
        values += APITransport.defaultHeaders.filter { !names.contains($0.name.lowercased()) }
        values += [.init(name: "Accept-Encoding", value: "由系统按支持的压缩格式协商"),
                   .init(name: "Connection", value: "由系统按 HTTP 协议管理")]
        if !names.contains("content-type"), let type = APITransport.bodyMediaType(for: session.request.bodyKind) {
            values.append(.init(name: "Content-Type", value: type))
        }
        return values
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 9) {
            WorkbenchDropdown("超时", selection: $session.request.timeout, choices: [5, 15, 30, 60, 120].map { (Double($0), "\($0) 秒") })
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
                WorkbenchField(label: "搜索响应", text: $search, placeholder: "搜索正文", icon: "magnifyingglass").frame(maxWidth: 200)
                WorkbenchDropdown("正文视图", selection: $previewStyle, choices: PreviewStyle.allCases.map { ($0, $0.rawValue) }).frame(maxWidth: 88)
                if let document = foldDocument, !document.blocks.isEmpty, search.isEmpty {
                    WorkbenchMenuButton(label: "JSON 折叠", items: {
                        [WorkbenchPopupItem("折叠全部", icon: "chevron.right") { setFolded(Set(document.blocks.keys)) },
                         WorkbenchPopupItem("展开全部", icon: "chevron.down") { setFolded([]) }]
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
                    Text(verbatim: lines.isEmpty ? (search.isEmpty ? "无文本预览，可另存二进制响应。" : "没有匹配的行。") : lines)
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
                if !session.extractedKeys.isEmpty { Text("已验证提取：\(session.extractedKeys.joined(separator: "、"))") }
            }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func strip<T: Hashable & RawRepresentable>(_ choices: [T], selected: Binding<T>) -> some View where T.RawValue == String {
        ScrollView(.horizontal) {
            HStack(spacing: 2) {
                ForEach(choices, id: \.self) { option in
                    Button { selected.wrappedValue = option } label: {
                        Text(option.rawValue).padding(.horizontal, 8).frame(height: 24)
                            .background(selected.wrappedValue == option ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(selected.wrappedValue == option ? PanelPalette.accent : PanelPalette.muted)
                    }.buttonStyle(.plain).accessibilityAddTraits(selected.wrappedValue == option ? .isSelected : [])
                }
            }.padding(.horizontal, 7).padding(.bottom, 3)
        }.scrollIndicators(.hidden).background(PanelPalette.surface)
    }

    @ViewBuilder private func sheets(_ active: Sheet) -> some View {
        switch active {
        case .paste: APIPasteSheet(initial: fileImportText) { preview in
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
            toasts?.show(.init(text: "已保存 API 请求", icon: "checkmark.circle"))
        }
        }
    }

    private func importFile() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]; panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        attempt {
            let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
            let data = try file.read(upToCount: 512 * 1024 + 1) ?? Data()
            guard data.count <= 512 * 1024, let text = String(data: data, encoding: .utf8) else { throw APIProblem("仅支持 512 KiB 内的 UTF-8 集合文件。") }
            // The paste sheet owns the preview state; a file import never modifies the collection before acceptance.
            fileImportText = text
            sheet = .paste
        }
    }
    @State private var fileImportText = ""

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
        foldProjection = foldDocument?.project(lines)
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
            foldProjection = document.project(foldedLines)
        } else if previewStyle == .tree, preview.isFormattedJSON,
                  let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            var budget = 1_000
            jsonTree = APIJSONNode.build(json, name: "根", depth: 0, budget: &budget)
        }
    }
    private func attempt(_ operation: () throws -> Void) { do { try operation() } catch { failure = APISession.message(error) } }
    private func copy(_ text: String) throws {
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else { throw APIProblem("无法写入剪贴板。") }
        toasts?.show(.init(text: "已复制", icon: "doc.on.doc"))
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
    static func build(_ value: Any, name: String, depth: Int, budget: inout Int) -> Self? {
        guard budget > 0 else { return nil }
        budget -= 1
        let name = String(name.prefix(180))
        if let map = value as? [String: Any] {
            var children: [Self] = []
            if depth < 20 {
                for key in map.keys.sorted() {
                    guard let value = map[key], let node = build(value, name: key, depth: depth + 1, budget: &budget) else { break }
                    children.append(node)
                }
            }
            if children.count < map.count { children.append(.init(label: "其余条目请在正文中查看", children: nil)) }
            return .init(label: "\(name)  {\(map.count)}", children: children.isEmpty ? nil : children)
        }
        if let array = value as? [Any] {
            var children: [Self] = []
            if depth < 20 {
                for (index, value) in array.enumerated() {
                    guard let node = build(value, name: "[\(index)]", depth: depth + 1, budget: &budget) else { break }
                    children.append(node)
                }
            }
            if children.count < array.count { children.append(.init(label: "其余条目请在正文中查看", children: nil)) }
            return .init(label: "\(name)  [\(array.count)]", children: children.isEmpty ? nil : children)
        }
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])) ?? Data()
        return .init(label: "\(name): \(String(String(decoding: data, as: UTF8.self).prefix(360)))", children: nil)
    }
}

struct APITextInput: View {
    @Binding var text: String
    let label: String
    var body: some View {
        TextEditor(text: $text).font(.system(size: 12, design: .monospaced)).scrollContentBackground(.hidden)
            .padding(5).background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 5))
            .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track).allowsHitTesting(false) }
            .accessibilityLabel(label)
    }
}

private final class APICodeTextView: NSTextView {
    var unfoldedText: String?
    var toggleFold: ((Bool?) -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .option, .shift, .control]) == [.command, .option],
           let key = event.charactersIgnoringModifiers, key == "[" || key == "]",
           toggleFold?(key == "[") == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func copy(_ sender: Any?) {
        if let unfoldedText, selectedRange() == NSRange(location: 0, length: textStorage?.length ?? 0) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(unfoldedText, forType: .string)
        } else { super.copy(sender) }
    }
}

private struct APICodeEditor: NSViewRepresentable {
    @Binding var text: String
    let syntax: SFTPTextSyntax
    let label: String
    var readOnly = false
    var folding: WorkbenchLineGutter.Folding?
    var unfoldedText: String?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let input = APICodeTextView(usingTextLayoutManager: false)
        input.layoutManager?.allowsNonContiguousLayout = true
        input.isEditable = !readOnly
        input.isSelectable = true
        input.isRichText = false
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.isAutomaticTextReplacementEnabled = false
        input.isAutomaticLinkDetectionEnabled = false
        input.isContinuousSpellCheckingEnabled = false
        input.allowsUndo = !readOnly
        input.isVerticallyResizable = true
        input.autoresizingMask = [.width]
        input.textContainer?.widthTracksTextView = true
        input.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        input.textContainerInset = NSSize(width: 6, height: 7)
        input.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        input.textColor = NSColor(PanelPalette.ink)
        input.insertionPointColor = NSColor(PanelPalette.ink)
        input.backgroundColor = NSColor(PanelPalette.listing)
        input.setAccessibilityLabel(label)
        scroll.documentView = input
        let gutter = WorkbenchLineGutter(scroll: scroll, text: input)
        scroll.verticalRulerView = gutter
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        if readOnly { gutter.activeLine = -1 }
        context.coordinator.attach(input: input, scroll: scroll, gutter: gutter)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let input = scroll.documentView as? APICodeTextView else { return }
        let coordinator = context.coordinator
        coordinator.text = readOnly ? nil : $text
        let syntaxChanged = coordinator.syntax != syntax
        let foldingChanged = coordinator.configure(folding: folding, input: input)
        coordinator.syntax = syntax
        input.unfoldedText = unfoldedText
        input.setAccessibilityLabel(label)
        if input.string != text {
            let selection = input.selectedRange()
            let origin = scroll.contentView.bounds.origin
            input.string = text
            coordinator.undo.removeAllActions()
            input.setSelectedRange(NSRange(location: min(selection.location, input.textStorage?.length ?? 0), length: 0))
            if folding != nil, origin.y > 0 {
                let clip = scroll.contentView
                clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
                scroll.reflectScrolledClipView(clip)
            }
            coordinator.decorate(input)
        } else if syntaxChanged || foldingChanged { coordinator.decorate(input) }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>?
        var syntax: SFTPTextSyntax?
        let undo = UndoManager()
        private weak var input: NSTextView?
        private weak var scroll: NSScrollView?
        private weak var gutter: WorkbenchLineGutter?
        private var analysis: Task<Void, Never>?
        private var tokens: [SFTPTextSyntax.Token] = []
        private var painted: NSRange?

        func attach(input: NSTextView, scroll: NSScrollView, gutter: WorkbenchLineGutter) {
            self.input = input; self.scroll = scroll; self.gutter = gutter
            input.delegate = self
            let clip = scroll.contentView
            clip.postsBoundsChangedNotifications = true
            clip.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged), name: NSView.boundsDidChangeNotification, object: clip)
            NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged), name: NSView.frameDidChangeNotification, object: clip)
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            analysis?.cancel()
            input?.delegate = nil
        }

        func configure(folding: WorkbenchLineGutter.Folding?, input: APICodeTextView) -> Bool {
            let changed = (gutter?.folding != nil) != (folding != nil)
            gutter?.folding = folding
            if changed {
                if folding != nil {
                    input.toggleFold = { [weak gutter, weak input] collapse in
                        guard let input else { return false }
                        return gutter?.toggleFold(atCharacter: input.selectedRange().location, collapse: collapse) ?? false
                    }
                    input.setAccessibilityHelp("点击行号旁的箭头折叠或展开当前 JSON 块。也可按 ⌥⌘[ 或 ⌥⌘]。")
                    input.setAccessibilityCustomActions([
                        NSAccessibilityCustomAction(name: "切换当前 JSON 块") { [weak input] in input?.toggleFold?(nil) ?? false }
                    ])
                } else {
                    input.toggleFold = nil
                    input.setAccessibilityHelp(nil)
                    input.setAccessibilityCustomActions(nil)
                }
            }
            return changed
        }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        func textDidChange(_ notification: Notification) {
            guard let input, let text else { return }
            text.wrappedValue = input.string
            decorate(input)
        }

        func decorate(_ input: NSTextView) {
            analysis?.cancel()
            tokens = []
            let length = input.textStorage?.length ?? 0
            if painted != nil {
                input.layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: length))
                painted = nil
            }
            guard length <= 2 * 1024 * 1024 else { gutter?.clearLines(); return }
            let source = input.string
            let syntax = self.syntax ?? .plain
            let literalLineBreaks = gutter?.folding != nil
            analysis = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
                let worker = Task.detached(priority: .userInitiated) {
                    let lines = literalLineBreaks ? SFTPTextLines(lfSeparated: source) : SFTPTextLines(source)
                    return (lines, syntax.tokens(in: source))
                }
                let (lines, tokens) = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                guard let self, !Task.isCancelled else { return }
                self.tokens = tokens
                self.gutter?.setLines(lines, firstLine: 1, total: lines.starts.count, lastPage: true)
                self.viewportChanged()
            }
        }

        @objc private func viewportChanged() {
            gutter?.needsDisplay = true
            guard !tokens.isEmpty, let input, let scroll, let layout = input.layoutManager,
                  let container = input.textContainer, let length = input.textStorage?.length else { return }
            let visible = scroll.documentVisibleRect.offsetBy(dx: -input.textContainerOrigin.x, dy: -input.textContainerOrigin.y)
            guard visible.width > 0, visible.height > 0 else { return }
            let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
            guard glyphs.length > 0 else { return }
            let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            if let painted, painted.location <= characters.location, NSMaxRange(painted) >= NSMaxRange(characters) { return }
            if let painted { layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: painted) }
            let start = max(0, characters.location - 1024)
            let end = min(length, NSMaxRange(characters) + 1024)
            let range = NSRange(location: start, length: end - start)
            painted = range
            var low = 0, high = tokens.count
            while low < high {
                let mid = low + (high - low) / 2
                if NSMaxRange(tokens[mid].range) <= start { low = mid + 1 } else { high = mid }
            }
            while low < tokens.count, tokens[low].range.location < end {
                let token = tokens[low]
                layout.addTemporaryAttribute(.foregroundColor, value: Self.color(token.role), forCharacterRange: NSIntersectionRange(range, token.range))
                low += 1
            }
        }

        private static func color(_ role: SFTPTextSyntax.ColorRole) -> NSColor {
            switch role {
            case .key, .section, .keyword: NSColor(PanelPalette.accent)
            case .string: NSColor(PanelPalette.good)
            case .number: NSColor(PanelPalette.warning)
            case .comment: NSColor(PanelPalette.muted)
            }
        }
    }
}

private struct APIFieldRows: View {
    let label: String
    @Binding var items: [APIField]
    var files = false
    var automatic: [APITransport.Header] = []
    @State private var showAutomatic = true
    @State private var draft = APIField()
    private let limit = 256

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(label).fontWeight(.semibold)
                Spacer(minLength: 0)
                if !automatic.isEmpty {
                    WorkbenchAction(showAutomatic ? "隐藏自动请求头" : "显示自动请求头 (\(automatic.count))", compact: true) {
                        showAutomatic.toggle()
                    }
                }
            }
            LazyVStack(spacing: 0) {
                columns {
                    Color.clear
                } key: {
                    Text("名称")
                } value: {
                    Text("值")
                } note: {
                    Text("说明")
                } action: {
                    Color.clear
                }.fontWeight(.medium).foregroundStyle(PanelPalette.muted).background(PanelPalette.surface)
                rule
                if showAutomatic {
                    ForEach(automatic, id: \.name) { header in
                        columns {
                            Image(systemName: "checkmark").accessibilityHidden(true)
                        } key: {
                            Text(verbatim: header.name).lineLimit(1).textSelection(.enabled)
                        } value: {
                            Text(verbatim: header.value).lineLimit(1).help(header.value).textSelection(.enabled)
                        } note: {
                            Text("自动生成").lineLimit(1)
                        } action: {
                            Color.clear
                        }.foregroundStyle(PanelPalette.muted)
                        rule
                    }
                }
                ForEach(items + (items.count < limit ? [draft] : [])) { row in
                    editRow(row, item: binding(for: row), adding: row.id == draft.id)
                    if row.id != draft.id { rule }
                }
            }.background(PanelPalette.listing)
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track).allowsHitTesting(false) }
            if items.count >= limit { Text("最多可编辑 256 行；可删除不用的字段。").foregroundStyle(PanelPalette.muted) }
        }
    }

    private var rule: some View { Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true) }

    private func columns<Check: View, Key: View, Value: View, Note: View, Action: View>(
        @ViewBuilder check: () -> Check, @ViewBuilder key: () -> Key, @ViewBuilder value: () -> Value,
        @ViewBuilder note: () -> Note, @ViewBuilder action: () -> Action
    ) -> some View {
        APITableRowLayout {
            ZStack { check() }
            cell(key())
            cell(value())
            cell(note())
            ZStack { action() }
        }
    }

    private func cell<Content: View>(_ content: Content) -> some View {
        content.padding(.horizontal, 7).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .overlay(alignment: .leading) { Rectangle().fill(PanelPalette.track).frame(width: 1).allowsHitTesting(false) }
    }

    private func editRow(_ row: APIField, item: Binding<APIField>, adding: Bool) -> some View {
        columns {
            if !adding {
                Toggle("启用\(row.key.isEmpty ? "字段" : row.key)", isOn: item.enabled)
                    .labelsHidden().toggleStyle(.checkbox).controlSize(.small).tint(PanelPalette.accent)
            } else { Image(systemName: "plus").foregroundStyle(PanelPalette.muted).accessibilityHidden(true) }
        } key: {
            APITableInput(label: "名称", text: item.key)
        } value: {
            HStack(spacing: 4) {
                if files, let path = row.filePath {
                    Text(verbatim: URL(fileURLWithPath: path).lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Button("移除文件", systemImage: "xmark") { item.wrappedValue.filePath = nil }
                        .labelStyle(.iconOnly).buttonStyle(.plain).help("移除文件")
                } else {
                    APITableInput(label: "值", text: item.value)
                    if files {
                        Button("选择文件", systemImage: "paperclip") {
                            let panel = NSOpenPanel(); panel.allowsMultipleSelection = false
                            panel.canChooseDirectories = false; panel.resolvesAliases = false
                            if panel.runModal() == .OK, let url = panel.url {
                                var updated = item.wrappedValue
                                updated.filePath = url.path; updated.enabled = true
                                item.wrappedValue = updated
                            }
                        }.labelStyle(.iconOnly).buttonStyle(.plain).help("选择文件")
                    }
                }
            }
        } note: {
            APITableInput(label: "说明", text: Binding(get: { item.wrappedValue.note ?? "" }, set: {
                item.wrappedValue.note = $0.isEmpty ? nil : $0
            }))
        } action: {
            if !adding {
                Button("删除字段", systemImage: "trash") { items.removeAll { $0.id == row.id } }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(PanelPalette.muted).help("删除字段")
            }
        }.foregroundStyle(row.enabled ? PanelPalette.ink : PanelPalette.muted)
    }

    private func binding(for row: APIField) -> Binding<APIField> {
        Binding {
            items.first { $0.id == row.id } ?? (draft.id == row.id ? draft : row)
        } set: { updated in
            if let index = items.firstIndex(where: { $0.id == row.id }) {
                items[index] = updated
            } else if draft.id == row.id, items.count < limit {
                if updated.isEmpty && updated.note == nil { draft = updated }
                else { items.append(updated); draft = APIField() }
            }
        }
    }
}

/// All rows share the same column geometry; placeholder text never moves the dividers.
private struct APITableRowLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 360, height: 28)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let edge = min(28, bounds.width / 5)
        let field = (bounds.width - 2 * edge) / 3
        var x = bounds.minX
        for (index, view) in subviews.enumerated() {
            let isEdge = index == 0 || index == 4
            let width = isEdge ? edge : field
            view.place(at: CGPoint(x: isEdge ? x + width / 2 : x, y: bounds.midY),
                       anchor: isEdge ? .center : .leading, proposal: .init(width: width, height: bounds.height))
            x += width
        }
    }
}

private struct APITableInput: View {
    let label: String
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        TextField(label, text: $text, prompt: Text(label).foregroundStyle(PanelPalette.muted.opacity(0.7)))
            .textFieldStyle(.plain).focused($focused).padding(.vertical, 4)
            .overlay(alignment: .bottom) {
                Rectangle().fill(focused ? PanelPalette.accent : .clear).frame(height: 1).allowsHitTesting(false)
            }
    }
}
