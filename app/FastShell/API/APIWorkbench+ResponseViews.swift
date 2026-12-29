import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkbenchConnectors
import WorkbenchUI

extension APIWorkbench {
    var responseEditor: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Text("响应").fontWeight(.semibold)
                Spacer()
                if session.running { ProgressView().controlSize(.small).accessibilityLabel("正在发送请求") }
                if let response = session.response {
                    if response.routedViaSSHTunnel {
                        Text("SSH 隧道")
                            .font(.system(size: 9.5, weight: .semibold))
                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                            .foregroundStyle(PanelPalette.accent)
                            .background(PanelPalette.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 3.5))
                    }
                    let status = response.statusCode
                    let reason = status == 200 ? "OK" : HTTPURLResponse.localizedString(forStatusCode: status)
                    Label("\(status) \(reason)", systemImage: status >= 400 ? "exclamationmark.circle" : "circle.fill")
                        .foregroundStyle(response.statusCode >= 400 ? PanelPalette.error : PanelPalette.good).lineLimit(1)
                    if status >= 400 {
                        WorkbenchAction("AI 跨栈诊断", systemImage: "sparkles", primary: true, compact: true) {
                            sheet = .aiDiagnosis
                        }
                    }
                    if session.responseHistory.count >= 2 {
                        WorkbenchAction("历史 Diff", systemImage: "arrow.left.arrow.right", compact: true) {
                            sheet = .historyDiff
                        }
                    }
                    Button {
                        showTimingPopover.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "clock").font(.system(size: 10))
                            Text("\(Int(response.elapsed * 1000)) ms · \(ByteCountFormatter.string(fromByteCount: Int64(response.receivedBytes), countStyle: .file))")
                        }
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted).lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .help("点击查看分阶段耗时明细")
                    .popover(isPresented: $showTimingPopover, arrowEdge: .bottom) {
                        timingBreakdownView(response.timing, viaTunnel: response.routedViaSSHTunnel)
                    }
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

    private func fullCopyableResponseText(_ response: APITransport.Response) -> String {
        if !bodyPreview.text.isEmpty {
            return bodyPreview.text
        }
        guard !response.body.isEmpty, !response.body.contains(0) else { return "" }
        return String(data: response.body, encoding: .utf8) ?? String(decoding: response.body, as: UTF8.self)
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
                let canCopyFullText = !response.body.isEmpty && (!bodyPreview.text.isEmpty || !response.body.contains(0))
                WorkbenchAction("复制", compact: true) {
                    attempt { try copy(fullCopyableResponseText(response)) }
                }.disabled(!canCopyFullText)
                WorkbenchAction("另存…", compact: true) { attempt { try saveFile(response.body, name: "response.bin") } }.disabled(response.reachedDownloadLimit)
                WorkbenchAction("挂载至联邦 SQL (DuckDB)", systemImage: "cylinder.split.1x2", compact: true) {
                    FederatedFileSQLCoordinator.shared.mountAPIResponse(
                        requestName: session.request.name,
                        method: session.request.method,
                        urlString: session.request.url,
                        bodyData: response.body
                    )
                }.disabled(response.body.isEmpty)
                if formattingPreview {
                    ProgressView().controlSize(.small)
                }
                Spacer(minLength: 0)
            }.padding(.horizontal, 7).padding(.top, 4)
            if response.reachedDownloadLimit {
                Text("响应达到 256 MiB 下载上限，无法另存为完整文件。")
                    .foregroundStyle(PanelPalette.muted).padding(.horizontal, 9)
            }
            if formattingPreview && bodyPreview.text.isEmpty && jsonTreeBox == nil {
                VStack(spacing: 8) {
                    Spacer()
                    ProgressView().controlSize(.small)
                    Text("正在解析完整响应正文…").foregroundStyle(PanelPalette.muted)
                    Spacer()
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if previewStyle == .tree, let jsonTreeBox {
                APIJSONLazyTreeView(
                    rootBox: jsonTreeBox,
                    searchQuery: search,
                    locale: locale,
                    entityActions: entityActions
                )
                .id(response.id)
            } else if bodyPreview.isFormattedJSON && search.isEmpty {
                APICodeEditor(text: .constant(foldProjection?.text ?? bodyPreview.text), syntax: .json,
                              label: "格式化 JSON 响应", readOnly: true, folding: foldControls,
                              unfoldedText: foldedLines.isEmpty ? nil : bodyPreview.text,
                              entityActions: entityActions)
                    .id(response.id)
            } else {
                let lines = search.isEmpty
                    ? bodyPreview.text
                    : bodyPreview.text.split(separator: "\n", omittingEmptySubsequences: false)
                        .filter { $0.localizedStandardContains(search) }
                        .joined(separator: "\n")
                if lines.isEmpty {
                    ScrollView([.vertical, .horizontal]) {
                        Text(verbatim: localized(search.isEmpty ? "无文本预览，可另存二进制响应。" : "没有匹配的行。"))
                            .font(.system(size: 11, design: .monospaced)).textSelection(.enabled).padding(8)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                } else {
                    APICodeEditor(text: .constant(lines), syntax: bodyPreview.isFormattedJSON ? .json : .plain,
                                  label: "响应正文", readOnly: true, entityActions: entityActions)
                        .id("\(response.id)-\(previewStyle.rawValue)-\(search)")
                }
            }
        }
    }

    private func headers(_ values: [APITransport.Header]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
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
                    if let envName = session.updatedEnvironmentName {
                        Text("已提取并写入环境「\(envName)」：\(keys)")
                    } else {
                        Text("已验证提取：\(keys)")
                    }
                }
            }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    func strip<T: Hashable & Titled>(_ choices: [T], selected: Binding<T>) -> some View {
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

    @ViewBuilder func sheets(_ active: Sheet) -> some View {
        switch active {
        case .paste(let input, _): APIPasteSheet(input: input) { preview in
            if !preview.isCollection, let first = preview.collection.requests.first {
                if session.request.url.isEmpty && !session.isDirty && library.request(session.request.id) == nil {
                    var incoming = first; incoming.id = session.request.id
                    session.replaceBaselineAndRequest(incoming)
                    section = first.bodyKind == .none ? .query : .body
                } else if session.isDirty && !session.request.url.isEmpty {
                    pendingOverwriteCurl = first
                } else {
                    open(first)
                    section = first.bodyKind == .none ? .query : .body
                }
            } else { try library.importCollection(preview.collection) }
        }
        case .openAPIMerge:
            APIOpenAPIMergeSheet(library: library, activeEnvironmentID: $session.environmentID) { msg in
                toasts?.show(.init(text: msg, icon: "checkmark.seal.fill"))
            }
        case .codeGen:
            APICodeGeneratorSheet(
                request: session.request,
                inheritedAuth: library.request(session.request.id)?.1,
                environmentVariables: (try? library.environment(session.environmentID)?.resolved()) ?? [:]
            )
        case .historyDiff:
            APIResponseDiffSheet(snapshots: session.responseHistory)
        case .aiDiagnosis:
            APIAIDiagnosisSheet(session: session, library: library)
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
            session.markSaved()
            toasts?.show(.init(text: localized("已保存 API 请求"), icon: "checkmark.circle"))
        }
        }
    }

    func importFile() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]; panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        attempt {
            // Present the parsed preview and the sheet together. No UI state is read by the importer.
            sheet = .paste(.postman(try APIPostmanAdapter.previewFile(url)))
        }
    }

    private func importOpenAPIFile() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]; panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        attempt {
            sheet = .paste(.postman(try APIOpenAPIAdapter.previewFile(url)))
        }
    }

    private func timingBreakdownView(_ timing: HTTPTransport.TimingBreakdown, viaTunnel: Bool) -> some View {
        let phases: [(LocalizedStringResource, Double?, Color)] = [
            ("DNS 解析", timing.dnsMs, .teal),
            ("TCP 握手", timing.tcpMs, .blue),
            ("TLS 握手", timing.tlsMs, .purple),
            ("首字节等待 (TTFB)", timing.ttfbMs, .orange),
            ("内容下载", timing.downloadMs, .green)
        ]
        let total = max(0.1, timing.totalMs)
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("响应分阶段耗时").font(.system(size: 12, weight: .semibold))
                Spacer()
                if viaTunnel {
                    Text("SSH 隧道直连").font(.system(size: 10)).foregroundStyle(PanelPalette.accent)
                }
            }
            ForEach(Array(phases.enumerated()), id: \.offset) { _, item in
                let ms = item.1
                HStack(spacing: 8) {
                    Text(item.0).frame(width: 106, alignment: .leading).foregroundStyle(PanelPalette.muted)
                    GeometryReader { geo in
                        let frac = min(1.0, max(0.03, (ms ?? 0) / total))
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 2.5).fill(PanelPalette.track)
                            if ms != nil {
                                RoundedRectangle(cornerRadius: 2.5).fill(item.2).frame(width: geo.size.width * frac)
                            }
                        }
                    }.frame(width: 96, height: 7)
                    Text(verbatim: ms.map { String(format: "%.1f ms", $0) } ?? "—")
                        .font(.system(size: 11, design: .monospaced))
                        .frame(width: 66, alignment: .trailing)
                }
            }
            Divider()
            HStack {
                Text("总耗时").fontWeight(.semibold)
                Spacer()
                Text(verbatim: String(format: "%.1f ms", timing.totalMs))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
            }
        }
        .font(.system(size: 11))
        .padding(12)
        .frame(width: 308)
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

    func refreshPreview() {
        previewTask?.cancel()
        previewTask = nil
        jsonTreeBox = nil
        foldDocument = nil
        foldProjection = nil
        guard let result = session.response else {
            formattingPreview = false
            bodyPreview = APIResponseBodyPreview()
            return
        }
        let targetID = result.id
        let data = result.previewData
        let truncated = result.previewIsTruncated
        let style = previewStyle
        let currentLocale = locale
        let currentFolded = foldedLines
        formattingPreview = true

        previewTask = Task { @MainActor in
            let computed = await Task.detached(priority: .userInitiated) {
                () -> (APIResponseBodyPreview, APIJSONFoldDocument?, APIJSONFoldDocument.Projection?, APIImmutableJSONBox?)? in
                guard !Task.isCancelled else { return nil }
                let preview = APIResponseBodyPreview(data: data, truncated: truncated, formatsJSON: style != .raw)
                guard !Task.isCancelled else { return nil }
                var doc: APIJSONFoldDocument? = nil
                var proj: APIJSONFoldDocument.Projection? = nil
                var treeBox: APIImmutableJSONBox? = nil
                if style == .formatted, preview.isFormattedJSON {
                    let built = APIJSONFoldDocument(preview.text)
                    guard !Task.isCancelled else { return nil }
                    doc = built
                    proj = built.project(currentFolded, locale: currentLocale)
                } else if style == .tree,
                          let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
                    guard !Task.isCancelled else { return nil }
                    treeBox = APIImmutableJSONBox(json)
                }
                return (preview, doc, proj, treeBox)
            }.value

            guard !Task.isCancelled,
                  let computed,
                  session.response?.id == targetID,
                  previewStyle == style else { return }
            bodyPreview = computed.0
            foldDocument = computed.1
            foldProjection = computed.2
            jsonTreeBox = computed.3
            formattingPreview = false
        }
    }
    func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    func attempt(_ operation: () throws -> Void) { do { try operation() } catch { failure = APISession.message(error, locale: locale) } }
    func copy(_ text: String) throws {
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else { throw APIProblem(localized: "无法写入剪贴板。") }
        toasts?.show(.init(text: localized("已复制"), icon: "doc.on.doc"))
    }
    func saveFile(_ data: Data, name: String) throws {
        let panel = NSSavePanel(); panel.nameFieldStringValue = name
        if panel.runModal() == .OK, let url = panel.url { try data.write(to: url, options: .atomic) }
    }
}

/// Thread-safe immutable wrapper for `JSONSerialization.jsonObject` output transferred from `Task.detached`.
final class APIImmutableJSONBox: @unchecked Sendable {
    let value: Any
    init(_ value: Any) {
        self.value = value
    }
}

/// Lazy, paginated JSON tree viewer using `LazyVStack` so multi-megabyte JSON responses (1.8 MB ~ 50 MB+)
/// expand and scroll smoothly without any `budget = 1_000` node truncation.
private struct APIJSONLazyTreeView: View {
    let rootBox: APIImmutableJSONBox
    let searchQuery: String
    let locale: Locale
    let entityActions: ((String) -> [WorkbenchPopupItem])?

    private static let defaultPageSize = 200
    private static let loadMoreStep = 500

    @State private var expandedPaths: Set<String> = ["$"]
    @State private var pageLimits: [String: Int] = [:]

    private enum FlatRowKind {
        case container(path: String, label: String, countSummary: String, expanded: Bool)
        case scalar(id: String, keyLabel: String, valueText: String, rawScalar: String?)
        case loadMore(parentPath: String, shown: Int, total: Int)
    }

    private struct FlatRow: Identifiable {
        let id: String
        let depth: Int
        let kind: FlatRowKind
    }

    var body: some View {
        let rows = buildVisibleRows()
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
                if rows.isEmpty {
                    Text(WorkbenchLocalization.string("没有匹配的节点。", locale: locale))
                        .foregroundStyle(PanelPalette.muted)
                        .padding(8)
                } else {
                    ForEach(rows) { row in
                        rowView(row)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
        .font(.system(size: 11, design: .monospaced))
        .onAppear {
            initializeDefaultExpansion()
        }
    }

    private func initializeDefaultExpansion() {
        var initial: Set<String> = ["$"]
        if let dict = rootBox.value as? [String: Any], dict.count <= 24 {
            for key in dict.keys {
                initial.insert("$.\(key)")
            }
        }
        expandedPaths = initial
    }

    @ViewBuilder
    private func rowView(_ row: FlatRow) -> some View {
        let indent = CGFloat(row.depth) * 14
        switch row.kind {
        case let .container(path, label, countSummary, expanded):
            Button {
                if expandedPaths.contains(path) {
                    expandedPaths.remove(path)
                } else {
                    expandedPaths.insert(path)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(PanelPalette.muted)
                        .frame(width: 12)
                    Text(verbatim: label)
                        .foregroundStyle(PanelPalette.accent)
                    Text(verbatim: countSummary)
                        .foregroundStyle(PanelPalette.muted)
                }
                .padding(.leading, indent)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

        case let .scalar(_, keyLabel, valueText, rawScalar):
            HStack(spacing: 4) {
                Spacer().frame(width: 12)
                Text(verbatim: "\(keyLabel): \(valueText)")
                    .textSelection(.enabled)
                    .workbenchContextMenu(rawScalar ?? valueText) {
                        entityActions?(rawScalar ?? valueText) ?? []
                    }
            }
            .padding(.leading, indent)

        case let .loadMore(parentPath, shown, total):
            HStack(spacing: 8) {
                Spacer().frame(width: 12)
                WorkbenchAction("加载更多条目（已显示 \(shown) / \(total)）", compact: true) {
                    pageLimits[parentPath] = min(total, shown + Self.loadMoreStep)
                }
                if total - shown > Self.loadMoreStep {
                    WorkbenchAction("显示全部 (\(total))", compact: true) {
                        pageLimits[parentPath] = total
                    }
                }
            }
            .padding(.leading, indent)
            .padding(.vertical, 2)
        }
    }

    private func buildVisibleRows() -> [FlatRow] {
        var rows: [FlatRow] = []
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let rootName = WorkbenchLocalization.string("根", locale: locale)
        appendNode(
            value: rootBox.value,
            name: rootName,
            path: "$",
            depth: 0,
            query: trimmedQuery,
            into: &rows
        )
        return rows
    }

    private func appendNode(
        value: Any,
        name: String,
        path: String,
        depth: Int,
        query: String,
        into rows: inout [FlatRow]
    ) {
        let displayKey = String(name.prefix(240))
        if let dict = value as? [String: Any] {
            let sortedKeys = dict.keys.sorted()
            if !query.isEmpty {
                var matchedChildren: [FlatRow] = []
                for key in sortedKeys where depth < 48 {
                    if let child = dict[key] {
                        appendNode(value: child, name: key, path: "\(path).\(key)", depth: depth + 1, query: query, into: &matchedChildren)
                    }
                }
                let selfMatches = displayKey.localizedStandardContains(query)
                guard selfMatches || !matchedChildren.isEmpty else { return }
                rows.append(FlatRow(
                    id: path,
                    depth: depth,
                    kind: .container(path: path, label: displayKey, countSummary: "{\(dict.count)}", expanded: true)
                ))
                rows.append(contentsOf: matchedChildren)
                return
            }

            let isExpanded = expandedPaths.contains(path)
            rows.append(FlatRow(
                id: path,
                depth: depth,
                kind: .container(path: path, label: displayKey, countSummary: "{\(dict.count)}", expanded: isExpanded)
            ))
            guard isExpanded, depth < 64 else { return }
            let limit = pageLimits[path] ?? Self.defaultPageSize
            let sliceCount = min(sortedKeys.count, limit)
            for idx in 0..<sliceCount {
                let key = sortedKeys[idx]
                if let child = dict[key] {
                    appendNode(value: child, name: key, path: "\(path).\(key)", depth: depth + 1, query: "", into: &rows)
                }
            }
            if sliceCount < sortedKeys.count {
                rows.append(FlatRow(
                    id: "\(path)#more",
                    depth: depth + 1,
                    kind: .loadMore(parentPath: path, shown: sliceCount, total: sortedKeys.count)
                ))
            }
            return
        }

        if let arr = value as? [Any] {
            if !query.isEmpty {
                let scanCap = min(arr.count, 5_000)
                var matchedChildren: [FlatRow] = []
                for idx in 0..<scanCap where depth < 48 {
                    appendNode(value: arr[idx], name: "[\(idx)]", path: "\(path)[\(idx)]", depth: depth + 1, query: query, into: &matchedChildren)
                }
                let selfMatches = displayKey.localizedStandardContains(query)
                guard selfMatches || !matchedChildren.isEmpty else { return }
                rows.append(FlatRow(
                    id: path,
                    depth: depth,
                    kind: .container(path: path, label: displayKey, countSummary: "[\(arr.count)]", expanded: true)
                ))
                rows.append(contentsOf: matchedChildren)
                return
            }

            let isExpanded = expandedPaths.contains(path)
            rows.append(FlatRow(
                id: path,
                depth: depth,
                kind: .container(path: path, label: displayKey, countSummary: "[\(arr.count)]", expanded: isExpanded)
            ))
            guard isExpanded, depth < 64 else { return }
            let limit = pageLimits[path] ?? Self.defaultPageSize
            let sliceCount = min(arr.count, limit)
            for idx in 0..<sliceCount {
                appendNode(value: arr[idx], name: "[\(idx)]", path: "\(path)[\(idx)]", depth: depth + 1, query: "", into: &rows)
            }
            if sliceCount < arr.count {
                rows.append(FlatRow(
                    id: "\(path)#more",
                    depth: depth + 1,
                    kind: .loadMore(parentPath: path, shown: sliceCount, total: arr.count)
                ))
            }
            return
        }

        let (formattedScalar, rawScalar) = Self.formatScalar(value)
        if !query.isEmpty {
            guard displayKey.localizedStandardContains(query) || formattedScalar.localizedStandardContains(query) else {
                return
            }
        }
        rows.append(FlatRow(
            id: path,
            depth: depth,
            kind: .scalar(id: path, keyLabel: displayKey, valueText: formattedScalar, rawScalar: rawScalar)
        ))
    }

    private static func formatScalar(_ value: Any) -> (display: String, raw: String?) {
        if let str = value as? String {
            let escaped = str
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: "\r", with: "\\r")
                .replacingOccurrences(of: "\t", with: "\\t")
            return ("\"\(escaped)\"", str)
        }
        if value is NSNull {
            return ("null", nil)
        }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                let b = num.boolValue ? "true" : "false"
                return (b, b)
            }
            let s = num.stringValue
            return (s, s)
        }
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])) ?? Data()
        return (String(decoding: data, as: UTF8.self), nil)
    }
}
