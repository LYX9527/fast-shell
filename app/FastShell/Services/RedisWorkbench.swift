import Foundation
import SwiftUI

private enum RedisInputMode: String, CaseIterable, Identifiable {
    case utf8 = "UTF-8", base64 = "Base64"

    var title: LocalizedStringResource {
        switch self {
        case .utf8: "UTF-8"
        case .base64: "Base64"
        }
    }
    var id: Self { self }

    func decode(_ input: String) throws -> Data {
        let bytes: Data
        switch self {
        case .utf8:
            guard input.utf8.count <= RedisLimits.argument else { throw RedisFailure.limit }
            bytes = Data(input.utf8)
        case .base64:
            guard input.utf8.count <= 4 * ((RedisLimits.argument + 2) / 3),
                  let decoded = Data(base64Encoded: input) else {
                throw RedisFailure.invalidInput(WorkbenchLocalization.string("请输入有效的 Base64（不要包含空格或换行）。"))
            }
            bytes = decoded
        }
        guard bytes.count <= RedisLimits.argument else { throw RedisFailure.limit }
        return bytes
    }
}

@MainActor struct RedisWorkbench: View {
    enum PageTab: String, CaseIterable {
        case keys
        case pubsub
        case slowlog
    }

    @Environment(\.locale) private var locale
    @EnvironmentObject private var workspace: WorkspaceModel

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    let session: RedisWorkbenchSession
    @StateObject private var pubSubController = RedisPubSubController()
    @State private var activePageTab: PageTab = .keys
    @State private var useTreeMode = true
    @State private var decompressPreview = true
    @State private var msgpackPreview = true
    @State private var pattern = ""
    @State private var patternMode = RedisInputMode.utf8
    @State private var databaseInput = ""
    @State private var showDatabaseInput = false
    @State private var showOverview = true
    @State private var showConsole = false
    @State private var commandLine = ""
    @State private var pendingCommand: ConsoleRequest?
    @State private var prefixAction: RedisPrefixBatchAction?

    private struct ConsoleRequest: Identifiable {
        let id = UUID()
        let command: RedisConsoleCommand
        let context: UUID
        let destination: String
        var prodHazard: String? = nil
    }
    @State private var entryIndex: Int?
    @State private var streamFieldIndex = 0
    @State private var entryBase64 = false
    @State private var entryFormatJSON = true
    @State private var showField = false
    @State private var contentOffset = 0
    @State private var edit: RedisEditContext?

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let error = session.error {
                        Label { Text(verbatim: error) } icon: { Image(systemName: "exclamationmark.circle") }
                            .foregroundStyle(PanelPalette.error).textSelection(.enabled)
                    }
                    if let message = session.message { Text(verbatim: message).foregroundStyle(PanelPalette.good) }
                    if session.ready {
                        databaseToolbar
                        if activePageTab == .pubsub {
                            RedisPubSubSection(session: session, controller: pubSubController)
                        } else if activePageTab == .slowlog {
                            RedisSlowlogSection(session: session)
                        } else if geometry.size.width >= 720 {
                            HStack(alignment: .top, spacing: 12) {
                                browser.frame(width: min(360, geometry.size.width * 0.40))
                                inspector.frame(maxWidth: .infinity)
                            }
                        } else {
                            browser
                            inspector
                        }
                        Divider().overlay(PanelPalette.track)
                        overviewPanel
                        Divider().overlay(PanelPalette.track)
                        consolePanel
                    } else if session.busy {
                        ProgressView().controlSize(.small).accessibilityLabel("正在连接 Redis")
                    } else {
                        Text("连接后可选择数据库、浏览键和查看实例状态。")
                            .foregroundStyle(PanelPalette.muted)
                    }
                }.padding(14)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(PanelPalette.ink)
        .background(PanelPalette.surface)
        .onChange(of: session.context) { _, _ in
            pattern = ""; patternMode = .utf8; entryIndex = nil; edit = nil
            commandLine = ""; pendingCommand = nil
            databaseInput = ""; showDatabaseInput = false
        }
        .onChange(of: session.inspectionRevision) { _, _ in entryIndex = nil; resetViewer() }
        .onChange(of: session.externalPatternRevision) { _, _ in
            if let ext = session.externalPatternText {
                patternMode = .utf8
                pattern = ext
            }
        }
        .onChange(of: streamFieldIndex) { _, _ in contentOffset = 0 }
        .onChange(of: showField) { _, _ in contentOffset = 0 }
        .sheet(item: $edit) { edit in
            RedisEditSheet(target: edit) { mutation in
                self.edit = nil
                Task { await session.apply(mutation, in: edit.context, revision: edit.revision) }
            }
        }
        .sheet(item: $prefixAction) { action in
            RedisPrefixActionSheet(action: action, session: session)
        }
        .sheet(item: $pendingCommand) { request in
            WorkbenchConfirmSheet(
                title: localized("执行 Redis 写入？"),
                message: localized("目标：\(request.destination)\n命令：\(RedisDisplay.text(Data(request.command.source.utf8), limit: 500, multiline: true))\n\(request.prodHazard.map { "[PROD] " + $0 + "\n" } ?? "")此命令会更改数据，执行后不会自动撤销或重试。"),
                confirmTitle: localized("执行写入"),
                destructive: true,
                onConfirm: {
                    let req = request
                    pendingCommand = nil
                    Task { await session.run(req.command, in: req.context, confirmed: true) }
                },
                onCancel: { pendingCommand = nil }
            )
        }
    }

    private var databaseToolbar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                heading(localized("数据库"))
                if session.isClusterMode {
                    Text("Cluster 固定 DB 0")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted)
                        .padding(.horizontal, 9)
                        .frame(height: 28)
                        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track) }
                        .help(localized("Redis Cluster 模式仅支持 DB 0，不可切换 SELECT 数据库"))
                } else {
                    WorkbenchDropdown(localized("当前 Redis 数据库"), selection: Binding(get: { session.database }, set: { switchDatabase($0) }),
                                      choices: session.databaseIDs.map { ($0, databaseCaption($0)) })
                        .frame(minWidth: 110, idealWidth: 158, maxWidth: 170)
                        .disabled(session.busy)
                    WorkbenchAction(showDatabaseInput ? "收起" : "按编号选择", compact: true) { showDatabaseInput.toggle() }
                        .disabled(session.busy).fixedSize()
                }
                Divider().frame(height: 16)
                pageTabChip("键空间", tab: .keys)
                pageTabChip("Pub/Sub 订阅", tab: .pubsub)
                pageTabChip("Slowlog 慢日志", tab: .slowlog)
                Spacer(minLength: 0)
                if session.isClusterMode || (session.profile?.redis?.topology != nil && session.profile?.redis?.topology != .standalone) {
                    Text(session.isClusterMode || session.profile?.redis?.topology == .cluster ? "Cluster 多分片路由" : "Sentinel 主节点")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(PanelPalette.accent)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(PanelPalette.selected, in: Capsule())
                }
                if session.busy { ProgressView().controlSize(.small).accessibilityLabel("正在等待 Redis") }
            }
            if showDatabaseInput && !session.isClusterMode {
                HStack {
                    WorkbenchField(label: localized("Redis 数据库编号"), text: $databaseInput, placeholder: localized("数据库编号，例如 2"),
                                   onSubmit: selectEnteredDatabase)
                        .frame(maxWidth: 205)
                    WorkbenchAction("切换", compact: true, action: selectEnteredDatabase).fixedSize()
                }.disabled(session.busy)
            }
            if let overview = session.overview,
               (overview.databaseCount ?? 33) > 32 || (overview.keyCounts?.count ?? 0) > 64 {
                Text(overview.databaseCount == nil ? "列表显示已发现的数据库；未列出的库可按编号选择。" : "部分数据库未列出；可按编号选择。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            }
        }
    }

    private func databaseCaption(_ id: Int) -> String {
        let count = session.keyCount(in: id).map { localized("\($0.formatted()) 个键") } ?? localized("键数未知")
        return localized("DB \(id)   \(count)")
    }

    private func selectEnteredDatabase() {
        let input = databaseInput.trimmingCharacters(in: .whitespaces)
        guard !input.isEmpty, input.utf8.allSatisfy({ (48...57).contains($0) }),
              let id = Int(input), (0...65_535).contains(id) else {
            session.inputError(RedisFailure.database)
            return
        }
        switchDatabase(id)
    }

    private func switchDatabase(_ id: Int) {
        guard !session.busy else { return }
        Task { await session.selectDatabase(id) }
    }

    private func pageTabChip(_ title: LocalizedStringResource, tab: PageTab) -> some View {
        Button { activePageTab = tab } label: {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 9)
                .frame(height: 24)
        }
        .buttonStyle(WorkbenchButton(
            ink: activePageTab == tab ? PanelPalette.accent : PanelPalette.muted,
            fill: activePageTab == tab ? PanelPalette.selected : PanelPalette.listing
        ))
    }

    private var browser: some View {
        let displayedKeys = session.accumulatedKeys.isEmpty ? (session.page?.items ?? []) : session.accumulatedKeys
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                heading(localized("键浏览"))
                Spacer()
                Button { useTreeMode.toggle() } label: {
                    Label(useTreeMode ? "树形 (: /)" : "平铺列表", systemImage: useTreeMode ? "list.bullet.indent" : "list.bullet")
                        .font(.system(size: 10.5, weight: .medium))
                        .padding(.horizontal, 7).frame(height: 22)
                }
                .buttonStyle(WorkbenchButton(ink: PanelPalette.accent, fill: PanelPalette.selected))
                WorkbenchAction("新建键", compact: true) { begin(.create) }.disabled(session.busy)
            }
            HStack {
                WorkbenchField(label: localized("键名或 MATCH 模式"), text: $pattern, placeholder: localized("键名或 MATCH 模式（如 cache:*）"),
                               onSubmit: { startScan(next: false, append: false) })
                WorkbenchDropdown(localized("键编码"), selection: $patternMode, choices: RedisInputMode.allCases.map { ($0, localized($0.title)) })
                    .frame(width: 94)
            }
            HStack(spacing: 6) {
                WorkbenchAction("开始扫描", primary: true, compact: true) { startScan(next: false, append: false) }
                WorkbenchAction("读取确切键", compact: true) { openExactKey() }
                if session.page?.next != nil {
                    WorkbenchAction("加载更多（追加）", compact: true) { startScan(next: true, append: true) }
                        .disabled((try? scanFilter()) != session.scanPattern)
                    WorkbenchAction("下一批（替换）", compact: true) { startScan(next: true, append: false) }
                        .disabled((try? scanFilter()) != session.scanPattern)
                }
            }.disabled(session.busy)
            if let page = session.page {
                Text(page.next == nil ? "已加载 \(displayedKeys.count) 个键 · 游标归零" : "已加载 \(displayedKeys.count) 个键 · 游标 \(page.next?.position ?? 0)")
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                if displayedKeys.isEmpty {
                    Text(page.next == nil ? "本批没有匹配键。" : "本批为空；可点击加载更多继续扫描。")
                        .foregroundStyle(PanelPalette.muted)
                } else if useTreeMode {
                    RedisNamespaceTreeView(
                        keys: displayedKeys,
                        selectedKey: session.selectedKey,
                        disabled: session.busy,
                        onSelectKey: { key in Task { await session.inspect(key) } },
                        onPrefixAction: { action in prefixAction = action },
                        smartEntityActions: { raw in
                            workspace.crossPaneEntityActions(rawText: raw, sourceKind: .redis, locale: locale)
                        }
                    )
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(displayedKeys, id: \.self) { key in
                                let keyText = String(data: key, encoding: .utf8) ?? key.base64EncodedString()
                                Button { Task { await session.inspect(key) } } label: {
                                    Text(verbatim: RedisDisplay.text(key, limit: 96))
                                        .font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                                        .padding(.horizontal, 8).frame(minHeight: 25)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(WorkbenchButton(ink: PanelPalette.ink,
                                                              fill: session.selectedKey == key ? PanelPalette.selected : .clear))
                                .accessibilityAddTraits(session.selectedKey == key ? .isSelected : [])
                                .workbenchContextMenu(keyText) {
                                    workspace.crossPaneEntityActions(rawText: keyText, sourceKind: .redis, locale: locale)
                                }
                            }
                        }.padding(4)
                    }.frame(height: min(262, CGFloat(displayedKeys.count) * 26 + 8))
                        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                        .disabled(session.busy)
                }
                Text("扫描不是快照；点击「加载更多（追加）」可持续向树形命名空间追加后续批次的键。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            } else {
                Text("按批扫描，或输入确切键名直接读取（留空可读取空键名）。")
                    .foregroundStyle(PanelPalette.muted)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var inspector: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                heading(localized("键检查"))
                Spacer()
                if let key = session.selectedKey {
                    WorkbenchAction("重新读取", compact: true) { Task { await session.inspect(key) } }
                        .disabled(session.busy)
                }
            }
            if let key = session.selectedKey {
                Text(verbatim: RedisDisplay.text(key, limit: 192))
                    .font(.system(size: 12, weight: .medium, design: .monospaced)).textSelection(.enabled)
                if let value = session.inspection {
                    if value.type == "none" {
                        Text("此键不存在。可以新建一个键或重新读取。")
                            .foregroundStyle(PanelPalette.muted)
                    } else {
                        inspectionDetails(value, key: key)
                    }
                } else {
                    Text("重新读取以查看当前类型、有效期与值。")
                        .foregroundStyle(PanelPalette.muted)
                }
            } else {
                Text("选择键后查看类型、有效期与内容。")
                    .foregroundStyle(PanelPalette.muted)
            }
        }.padding(10).frame(maxWidth: .infinity, alignment: .topLeading)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
    }

    private func inspectionDetails(_ value: RedisInspection, key: Data) -> some View {
        let type = RedisKeyType(rawValue: value.type)
        let selected = selectedEntry
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: value.type).font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(PanelPalette.accent)
                Text(value.ttl < 0 ? "永久" : "有效期 \(value.ttl) ms")
                if let size = value.size {
                    Text(type == .string ? "\(size) 字节" : "\(size) 项")
                }
            }.foregroundStyle(PanelPalette.muted)
            HStack {
                if value.next != nil || value.nextStreamID != nil {
                    WorkbenchAction("下一批值", compact: true) { Task { await session.inspect(key, next: true) } }
                }
                WorkbenchMenuButton(label: localized("管理键…"), items: {
                    var items: [WorkbenchPopupItem] = []
                    if let type {
                        items.append(WorkbenchPopupItem(localized("\(localized(RedisEditAction.put.title(for: type)))…"), icon: "plus") { begin(.put) })
                    }
                    if type == .list {
                        items.append(WorkbenchPopupItem(localized("替换所选位置…"), icon: "pencil", enabled: selected?.index != nil) { begin(.replaceListItem) })
                        items.append(WorkbenchPopupItem(localized("移除末项…"), icon: "minus.circle", destructive: true) { begin(.pop) })
                    }
                    if type == .hash || type == .set || type == .zset || type == .stream {
                        items.append(WorkbenchPopupItem(localized("移除所选条目…"), icon: "minus.circle", enabled: selected != nil, destructive: true) { begin(.removeEntry) })
                    }
                    items.append(WorkbenchPopupItem(localized("重命名…"), icon: "character.cursor.ibeam", separator: !items.isEmpty) { begin(.rename) })
                    items.append(WorkbenchPopupItem(localized("设置有效期…"), icon: "timer") { begin(.expire) })
                    if value.ttl >= 0 {
                        items.append(WorkbenchPopupItem(localized("移除有效期…"), icon: "infinity") { begin(.persist) })
                    }
                    items.append(WorkbenchPopupItem(localized("删除键…"), icon: "trash", destructive: true) { begin(.delete) })
                    return items
                }) {
                    HStack(spacing: 5) {
                        Text("管理键…").font(.system(size: 11, weight: .medium))
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(PanelPalette.accent)
                    }
                    .padding(.horizontal, 8)
                    .frame(minHeight: 23)
                    .background(PanelPalette.action, in: RoundedRectangle(cornerRadius: 5))
                    .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.muted.opacity(0.25)).allowsHitTesting(false) }
                }
                .buttonStyle(.plain)
                .fixedSize()
            }.disabled(session.busy)
            if type == .stream {
                RedisStreamGroupsView(
                    groups: session.streamGroups,
                    loading: session.streamGroupsLoading,
                    onRefresh: { Task { await session.refreshStreamConsumerGroups() } }
                )
            }
            if type == nil {
                if value.type == "ReJSON-RL", let entry = value.entries.first {
                    byteViewer(entry.value, total: value.size, offset: 0)
                } else {
                    Text("此类型仅显示元数据；不能查看或修改其内容。")
                        .foregroundStyle(PanelPalette.muted)
                }
            } else if type == .string, let entry = value.entries.first {
                byteViewer(entry.value, total: value.size, offset: entry.index ?? 0)
            } else if value.entries.isEmpty {
                Text(value.next == nil ? "本批没有条目。" : "本批为空；可继续下一批值。")
                    .foregroundStyle(PanelPalette.muted)
            } else {
                entryList(value.entries)
                if let selected {
                    entryDetails(selected)
                } else {
                    Text("选择条目可查看其字节。").foregroundStyle(PanelPalette.muted)
                }
            }
        }
    }

    private func entryList(_ entries: [RedisEntry]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(entries.indices, id: \.self) { index in
                    let entry = entries[index]
                    Button { entryIndex = index; resetViewer() } label: {
                        HStack(spacing: 7) {
                            if let offset = entry.index { Text("[\(offset)]").foregroundStyle(PanelPalette.accent) }
                            Text(verbatim: entry.streamID ?? RedisDisplay.text(entry.field ?? entry.value, limit: 72)).lineLimit(1)
                            Spacer(minLength: 3)
                            if let score = entry.score { Text(verbatim: score).foregroundStyle(PanelPalette.accent) }
                        }.font(.system(size: 11, design: .monospaced)).padding(5)
                    }
                    .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: entryIndex == index ? PanelPalette.selected : .clear))
                    .accessibilityAddTraits(entryIndex == index ? .isSelected : [])
                }
            }
        }.frame(height: CGFloat(min(7, entries.count) * 25))
    }

    private func resetViewer() {
        streamFieldIndex = 0
        entryBase64 = false
        showField = false
        contentOffset = 0
    }

    @ViewBuilder private func entryDetails(_ entry: RedisEntry) -> some View {
        if let id = entry.streamID {
            Text("ID: \(id)").font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
            HStack {
                WorkbenchAction("上一字段", compact: true) { streamFieldIndex -= 1 }.disabled(streamFieldIndex == 0)
                Text("字段 \(streamFieldIndex + 1) / \(entry.streamFields.count)")
                WorkbenchAction("下一字段", compact: true) { streamFieldIndex += 1 }
                    .disabled(streamFieldIndex >= entry.streamFields.count - 1)
            }
            if entry.streamFields.indices.contains(streamFieldIndex) { fieldViewer(entry.streamFields[streamFieldIndex]) }
        } else { fieldViewer(entry) }
    }

    @ViewBuilder private func fieldViewer(_ entry: RedisEntry) -> some View {
        if let field = entry.field {
            WorkbenchTogglePill("查看字段名（关闭则查看值）", isOn: $showField)
            byteViewer(showField ? field : entry.value)
        } else { byteViewer(entry.value) }
    }

    private func byteViewer(_ bytes: Data, total: Int64? = nil, offset: UInt64 = 0) -> some View {
        let isCompletePayload = offset == 0 && (total == nil || total == Int64(bytes.count)) && bytes.count <= 512 * 1024
        let decompressed = isCompletePayload ? RedisCompressionPreview.tryDecompress(bytes) : nil
        let effectiveBytes = (!entryBase64 && decompressPreview && decompressed != nil) ? decompressed!.data : bytes
        let decodedMsgPackJSON: String? = (!entryBase64 && isCompletePayload)
            ? RedisMsgPackPreview.tryDecodeToPrettyJSON(effectiveBytes)
            : nil
        let showingMsgPack = msgpackPreview && decodedMsgPackJSON != nil && !entryBase64
        let start = min(contentOffset, effectiveBytes.count)
        let page = Data(effectiveBytes.dropFirst(start).prefix(RedisLimits.stringPreview))
        let length = (decompressed != nil && decompressPreview && !entryBase64) ? Int64(effectiveBytes.count) : (total ?? Int64(bytes.count))
        let formattedJSON: String? = (!entryBase64 && isCompletePayload && !showingMsgPack)
            ? String(data: effectiveBytes, encoding: .utf8).flatMap { try? APIJSONFormatting.pretty($0) }
            : nil
        let showingJSON = (entryFormatJSON && formattedJSON != nil && !entryBase64) || showingMsgPack
        let activeFormattedText = showingMsgPack ? decodedMsgPackJSON : formattedJSON
        let compNote = (decompressed != nil && decompressPreview && !entryBase64)
            ? " · \(decompressed!.format) 解压 (\(bytes.count) B → \(effectiveBytes.count) B)"
            : ""
        let formatBadge = showingMsgPack ? " · MsgPack → JSON" : (showingJSON ? " · JSON" : "")
        let label = showingJSON
            ? localized("\(bytes.count) 字节\(compNote)\(formatBadge)")
            : (length > page.count
                ? localized("偏移 \(offset + UInt64(start))，本批 \(page.count) / \(length) 字节\(compNote)")
                : localized("\(page.count) 字节\(compNote)"))
        let renderedText: String = if entryBase64 {
            Data(bytes.prefix(RedisLimits.stringPreview)).base64EncodedString()
        } else if let activeFormattedText, showingJSON {
            activeFormattedText
        } else {
            RedisDisplay.text(page, limit: page.count, multiline: true)
        }
        let viewerHeight: CGFloat = if showingJSON, let activeFormattedText {
            min(220, max(72, CGFloat(activeFormattedText.split(separator: "\n", omittingEmptySubsequences: false).count) * 16 + 14))
        } else {
            page.count > 180 ? 128 : 54
        }
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(verbatim: label)
                Spacer()
                if let decompressed {
                    WorkbenchTogglePill(verbatim: "\(decompressed.format) 自动解压", isOn: $decompressPreview)
                        .disabled(entryBase64)
                }
                if decodedMsgPackJSON != nil {
                    WorkbenchTogglePill("MsgPack 解码", isOn: $msgpackPreview)
                        .disabled(entryBase64)
                }
                WorkbenchTogglePill("JSON 格式化", isOn: $entryFormatJSON)
                    .disabled(entryBase64 || formattedJSON == nil)
                WorkbenchTogglePill("Base64", isOn: $entryBase64)
            }.foregroundStyle(PanelPalette.muted)
            if !showingJSON && effectiveBytes.count > RedisLimits.stringPreview {
                HStack {
                    WorkbenchAction("上一段", compact: true) { contentOffset = max(0, start - RedisLimits.stringPreview) }
                        .disabled(start == 0)
                    WorkbenchAction("下一段", compact: true) { contentOffset = start + page.count }
                        .disabled(start + page.count >= effectiveBytes.count)
                }
            }
            ScrollView {
                Text(verbatim: renderedText)
                    .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                    .workbenchContextMenu(localized("Redis 值操作")) {
                        var items: [WorkbenchPopupItem] = [
                            WorkbenchPopupItem(localized("复制当前展示内容"), icon: "doc.on.doc") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(renderedText, forType: .string)
                            }
                        ]
                        items.append(contentsOf: workspace.crossPaneEntityActions(rawText: renderedText, sourceKind: .redis, locale: locale))
                        return items
                    }
            }.frame(height: viewerHeight)
        }
    }

    private var overviewPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                DisclosureGroup(isExpanded: $showOverview) { EmptyView() } label: { heading(localized("实例概览")) }
                    .fixedSize()
                Spacer(minLength: 5)
                if let overview = session.overview {
                    Text(overview.updated, format: .dateTime.hour().minute().second())
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                        .help("上次读取实例指标的时间")
                }
                WorkbenchAction("刷新", compact: true) { Task { await session.refresh() } }
                    .disabled(session.busy).accessibilityLabel("刷新实例概览")
            }
            if showOverview {
                if let details = session.overview {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 225), spacing: 12, alignment: .topLeading)], spacing: 12) {
                        metrics(localized("服务器"), [
                            (localized("Redis 版本"), details.server["redis_version"]), (localized("操作系统"), details.server["os"]),
                            (localized("架构位数"), details.server["arch_bits"]), (localized("进程 ID"), details.server["process_id"]),
                            (localized("运行时间"), number(details.server["uptime_in_seconds"]).map { localized("\($0) 秒") })
                        ])
                        metrics(localized("内存"), [
                            (localized("当前使用"), details.memory["used_memory_human"]), (localized("峰值"), details.memory["used_memory_peak_human"]),
                            (localized("常驻内存"), details.memory["used_memory_rss_human"]),
                            (localized("Lua 内存"), details.memory["used_memory_lua_human"] ??
                             bytes(details.memory["used_memory_vm_eval"] ?? details.memory["used_memory_lua"]))
                        ])
                        metrics(localized("状态"), [
                            (localized("当前客户端"), number(details.status["connected_clients"])),
                            (localized("累计连接"), number(details.status["total_connections_received"])),
                            (localized("累计命令"), number(details.status["total_commands_processed"])),
                            (localized("每秒命令"), number(details.status["instantaneous_ops_per_sec"])),
                            (localized("拒绝连接"), number(details.status["rejected_connections"]))
                        ])
                    }
                    if details.server.isEmpty || details.memory.isEmpty || details.status.isEmpty {
                        Text("— 表示实例未返回该指标；可检查 INFO 权限后刷新。")
                            .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    }
                } else {
                    Text(session.busy ? "正在读取实例指标…" : "刷新以读取服务器、内存与状态。")
                        .foregroundStyle(PanelPalette.muted)
                }
            }
        }
    }

    private func metrics(_ label: String, _ rows: [(String, String?)]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            heading(label)
            Divider().overlay(PanelPalette.track)
            ForEach(rows.indices, id: \.self) { index in
                let (title, value) = rows[index]
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(title).foregroundStyle(PanelPalette.muted).fixedSize()
                    Spacer(minLength: 0)
                    Text(verbatim: value.map { RedisDisplay.text(Data($0.utf8), limit: 250, multiline: true) } ?? "—")
                        .font(.system(size: 11, design: .monospaced)).multilineTextAlignment(.trailing)
                        .lineLimit(2).textSelection(.enabled).help(value ?? localized("未返回"))
                }
            }
        }.padding(10).frame(maxWidth: .infinity, alignment: .topLeading)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
    }

    private func number(_ raw: String?) -> String? { raw.flatMap { Int64($0)?.formatted() } }

    private func bytes(_ raw: String?) -> String? {
        raw.flatMap { Int64($0) }.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .memory) }
    }

    private var consolePanel: some View {
        DisclosureGroup("命令控制台", isExpanded: $showConsole) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "terminal")
                            .font(.system(size: 11))
                            .foregroundStyle(PanelPalette.muted)
                        RedisHistoryCommandField(
                            text: $commandLine,
                            placeholder: localized("例如 GET \"demo key\" / XINFO GROUPS mystream / JSON.GET doc:1（支持 ↑ / ↓ 历史记录）"),
                            history: session.commandHistory,
                            onSubmit: runConsoleCommand
                        )
                    }
                    .modifier(WorkbenchControlChrome(focused: false))
                    WorkbenchAction("运行", compact: true, action: runConsoleCommand).fixedSize()
                }.disabled(session.busy)
                Text("在 DB \(session.database) 执行一条数据或诊断命令（↑/↓ 切换历史记录）。带空格的参数用双引号；写入需确认。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                if let output = session.consoleOutput {
                    ScrollView([.vertical, .horizontal]) {
                        Text(verbatim: output).font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled).padding(7)
                    }.frame(maxWidth: .infinity, alignment: .leading).frame(height: 150)
                        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                }
            }.padding(.top, 7)
        }
    }

    private func runConsoleCommand() {
        guard session.ready, !session.busy, let profile = session.profile else { return }
        do {
            let command = try RedisConsoleCommand(commandLine)
            let context = session.context
            let tier = EnvironmentContextStore.shared.effectiveTier(connectionID: profile.id, groupID: profile.groupID)
            let hazard = (tier == .prod) ? ProductionSafetyGuard.classifyRedisCommand(command.tokens, locale: locale) : nil
            if command.writesData || hazard != nil {
                pendingCommand = .init(
                    command: command,
                    context: context,
                    destination: "\(profile.name) (\(profile.endpoint)) / DB \(session.database)",
                    prodHazard: hazard
                )
            } else {
                Task { await session.run(command, in: context) }
            }
        } catch { session.inputError(error) }
    }

    private var selectedEntry: RedisEntry? {
        guard let entryIndex, let entries = session.inspection?.entries, entries.indices.contains(entryIndex) else { return nil }
        return entries[entryIndex]
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
    }

    private func scanFilter() throws -> Data? { pattern.isEmpty ? nil : try patternMode.decode(pattern) }

    private func startScan(next: Bool, append: Bool = false) {
        do {
            let filter = try scanFilter()
            Task { await session.scan(filter, next: next, append: append) }
        } catch { session.inputError(error) }
    }

    private func openExactKey() {
        do {
            let key = try patternMode.decode(pattern)
            Task { await session.inspect(key) }
        } catch { session.inputError(error) }
    }

    private func begin(_ action: RedisEditAction) {
        guard session.ready, !session.busy, let profile = session.profile else { return }
        edit = .init(context: session.context, revision: action == .create ? nil : session.inspectionRevision,
                     destination: "\(profile.name) / DB \(session.database)", action: action,
                     key: session.selectedKey, type: session.inspection?.type, entry: selectedEntry)
    }
}

private enum RedisEditAction {
    case create, put, replaceListItem, removeEntry, pop, delete, rename, expire, persist

    func title(for type: RedisKeyType?) -> LocalizedStringResource {
        switch self {
        case .create: "新建键"
        case .put:
            switch type {
            case .list: "追加到末尾"
            case .stream: "追加 Stream 条目"
            case .string: "替换值"
            default: "添加或更新条目"
            }
        case .replaceListItem: "替换所选位置"
        case .removeEntry: "移除所选条目"
        case .pop: "移除列表末项"
        case .delete: "删除键"
        case .rename: "重命名键"
        case .expire: "设置有效期"
        case .persist: "移除有效期"
        }
    }

    var destructive: Bool { self != .create }
}

private struct RedisEditContext: Identifiable {
    let id = UUID()
    let context: UUID
    let revision: UUID?
    let destination: String
    let action: RedisEditAction
    let key: Data?
    let type: String?
    let entry: RedisEntry?
}

private struct RedisEditSheet: View {
    @Environment(\.locale) private var locale

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    let target: RedisEditContext
    let execute: @MainActor (RedisMutation) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var type = RedisKeyType.string
    @State private var mode = RedisInputMode.utf8
    @State private var keyText = ""
    @State private var field = ""
    @State private var value = ""
    @State private var score = ""
    @State private var ttl = ""
    @State private var pending: RedisMutation?
    @State private var summary = ""
    @State private var error: String?

    private var existingType: RedisKeyType? { target.type.flatMap(RedisKeyType.init(rawValue:)) }
    private var editType: RedisKeyType? { target.action == .create ? type : existingType }
    private var title: String { localized(target.action.title(for: existingType)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 17, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text(verbatim: target.destination).foregroundStyle(PanelPalette.muted)
            if let pending {
                Text(verbatim: summary).textSelection(.enabled)
                if let plan = try? pending.plan(), plan.command.dropFirst().contains(where: { $0.count > 96 }) {
                    DisclosureGroup("查看完整命令参数（Base64）") {
                        ScrollView([.vertical, .horizontal]) {
                            Text(verbatim: plan.command.dropFirst().enumerated().map { index, bytes in
                                "[\(index + 1)] \(bytes.base64EncodedString())"
                            }.joined(separator: "\n"))
                            .font(.system(size: 11, design: .monospaced)).textSelection(.enabled).padding(4)
                        }.frame(height: 86)
                    }
                }
                Text("确认后仅发送一次操作。Redis 不会保留撤销记录。")
                    .foregroundStyle(PanelPalette.muted)
                HStack {
                    Spacer()
                    WorkbenchAction("返回编辑") { self.pending = nil }
                    WorkbenchAction(verbatim: "确认\(title)", primary: !target.action.destructive, destructive: target.action.destructive) { execute(pending) }
                }
            } else {
                editor
                if let error { Text(verbatim: error).foregroundStyle(PanelPalette.error) }
                HStack {
                    Spacer()
                    WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }
                    WorkbenchAction("查看确认", primary: true) { review() }
                }
            }
        }.frame(width: 430, alignment: .leading).padding(16)
            .font(.system(size: 12)).foregroundStyle(PanelPalette.ink).background(PanelPalette.surface)
    }

    @ViewBuilder private var editor: some View {
        if target.action != .create, let key = target.key {
            Text("目标键：\(RedisDisplay.text(key, limit: 128))").textSelection(.enabled)
        }
        if target.action == .create || target.action == .put || target.action == .replaceListItem || target.action == .rename {
            HStack(spacing: 8) {
                Text("输入编码").foregroundStyle(PanelPalette.muted)
                WorkbenchSegmentedTabs(
                    selection: $mode,
                    items: RedisInputMode.allCases.map { ($0, localized($0.title)) },
                    expand: false
                )
            }
        }
        if target.action == .create {
            WorkbenchField(label: localized("键名"), text: $keyText, placeholder: localized("键名（可为空）"))
            HStack(spacing: 8) {
                Text("键类型").foregroundStyle(PanelPalette.muted)
                WorkbenchDropdown(
                    localized("键类型"),
                    selection: $type,
                    choices: RedisKeyType.allCases.map { ($0, $0.rawValue) }
                ).frame(width: 140)
            }
        }
        switch target.action {
        case .create, .put, .replaceListItem:
            if editType == .hash || editType == .stream { WorkbenchField(label: localized("字段"), text: $field, placeholder: localized("字段（可为空）")) }
            if editType == .stream { Text("追加一个字段和值，由 Redis 生成条目 ID；已有条目不可编辑。").foregroundStyle(PanelPalette.muted) }
            if let index = target.entry?.index, target.action == .replaceListItem { Text("列表位置：\(index)") }
            Text(editType == .set || editType == .zset ? "成员（可为空）" : "值（可为空）")
            TextEditor(text: $value).font(.system(size: 12, design: .monospaced)).frame(height: 72)
                .accessibilityLabel(editType == .set || editType == .zset ? "成员" : "值")
            if editType == .zset { WorkbenchField(label: localized("分数"), text: $score, placeholder: localized("分数（如 1.5）")) }
            if target.action == .put, let entry = target.entry, editType == .hash || editType == .zset || editType == .set {
                WorkbenchAction("载入所选条目的 Base64", compact: true) { load(entry) }
            }
        case .rename:
            WorkbenchField(label: localized("新键名"), text: $keyText, placeholder: localized("新键名（不覆盖现有键）"))
        case .expire:
            WorkbenchField(label: localized("有效期"), text: $ttl, placeholder: localized("有效期（秒，最多一年）"))
        case .removeEntry:
            if let entry = target.entry {
                Text("将移除 \(entry.streamID ?? RedisDisplay.text(entry.field ?? entry.value, limit: 128))")
            }
        case .pop:
            Text("将移除执行时列表的最后一项。移除最后一项会删除此键。")
        case .delete:
            Text("将删除整个键及其所有内容。")
        case .persist:
            Text("此键将不再自动过期。")
        }
    }

    private func load(_ entry: RedisEntry) {
        guard entry.value.count <= RedisLimits.argument, (entry.field?.count ?? 0) <= RedisLimits.argument else {
            error = localized("所选条目太大，无法载入编辑器。")
            return
        }
        error = nil
        mode = .base64
        field = entry.field?.base64EncodedString() ?? ""
        value = entry.value.base64EncodedString()
        score = entry.score ?? ""
    }

    private func review() {
        do {
            let mutation = try makeMutation()
            let plan = try mutation.plan()
            _ = try RedisRESPDecoder.request(plan.command)
            let key = RedisDisplay.text(plan.key, limit: 128)
            let args = plan.command.dropFirst(2).map { RedisDisplay.text($0, limit: 96) }
            let command = String(decoding: plan.command[0], as: UTF8.self)
            summary = localized("\(title)\n目标键：\(key)\n命令：\(command)") + (args.isEmpty ? "" : "  " + args.joined(separator: "  "))
            pending = mutation
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func makeMutation() throws -> RedisMutation {
        if target.action == .create { return .create(try mode.decode(keyText), try makeEntry(type)) }
        guard let key = target.key, let type = target.type else { throw RedisFailure.changed }
        switch target.action {
        case .create: throw RedisFailure.shape
        case .put:
            guard let existingType else { throw RedisFailure.changed }
            return .put(key, try makeEntry(existingType))
        case .replaceListItem:
            guard let entry = target.entry, let index = entry.index else { throw RedisFailure.changed }
            return .listReplace(key, index, expected: entry.value, replacement: try mode.decode(value))
        case .removeEntry:
            guard let entry = target.entry else { throw RedisFailure.changed }
            switch existingType {
            case .hash:
                guard let field = entry.field else { throw RedisFailure.shape }
                return .removeHashField(key, field)
            case .set: return .removeSetMember(key, entry.value)
            case .zset: return .removeZSetMember(key, entry.value)
            case .stream:
                guard let id = entry.streamID else { throw RedisFailure.shape }
                return .removeStreamEntry(key, id)
            default: throw RedisFailure.changed
            }
        case .pop: return .popListEnd(key)
        case .delete: return .delete(key, type)
        case .rename:
            let destination = try mode.decode(keyText)
            guard destination != key else { throw RedisFailure.invalidInput(localized("新键名不能与当前键名相同。")) }
            return .rename(key, type, destination)
        case .expire:
            guard ttl.utf8.count <= 8, let seconds = Int64(ttl) else { throw RedisFailure.invalidInput(localized("请输入整数秒。")) }
            return .expire(key, type, seconds)
        case .persist: return .expire(key, type, nil)
        }
    }

    private func makeEntry(_ type: RedisKeyType) throws -> RedisMutation.Entry {
        let value = try mode.decode(value)
        switch type {
        case .string: return .string(value)
        case .hash: return .hash(field: try mode.decode(field), value: value)
        case .list: return .list(value)
        case .set: return .set(value)
        case .zset: return .zset(member: value, score: score)
        case .stream: return .stream(field: try mode.decode(field), value: value)
        }
    }
}
