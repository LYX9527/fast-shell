import Foundation
import Observation
import SwiftUI

@Observable @MainActor final class RedisWorkbenchSession {
    private(set) var profile: ServiceProfile?
    private(set) var context = UUID()
    private(set) var ready = false
    private(set) var busy = false
    private(set) var error: String?
    private(set) var message: String?
    private(set) var page: RedisScanPage?
    private(set) var scanPattern: Data?
    private(set) var selectedKey: Data?
    private(set) var inspection: RedisInspection?
    private(set) var inspectionRevision = UUID()
    private(set) var consoleOutput: String?
    private(set) var database = 0
    private(set) var overview: RedisOverview?
    private var recentDatabases: [Int] = []
    @ObservationIgnored private var client: RedisClient?

    var databaseIDs: [Int] {
        let common = 0..<min(32, overview?.databaseCount ?? 1)
        let reported = (overview?.keyCounts?.keys.sorted() ?? []).prefix(64)
        return Set(common).union(reported).union(recentDatabases).union([database]).sorted()
    }

    func keyCount(in id: Int) -> Int64? {
        if let count = overview?.keyCounts?[id] { return count }
        if overview?.countedDatabase == id { return overview?.activeKeyCount }
        if let overview, overview.keyCounts != nil,
           id == database || recentDatabases.contains(id) || overview.databaseCount.map({ id < $0 }) == true { return 0 }
        return nil
    }

    func connect(_ profile: ServiceProfile, password: String?) async {
        disconnect()
        let client = RedisClient(profile)
        self.client = client
        self.profile = profile
        await perform(requiresReady: false) { client in
            try await client.open(user: profile.user, password: password)
            try Task.checkCancellation()
            guard self.client === client else { return }
            self.ready = true
        }
        guard self.client === client, ready, !Task.isCancelled else { return }
        await refresh()
    }

    func disconnect() {
        client?.cancel()
        client = nil
        profile = nil
        ready = false
        busy = false
        error = nil
        message = nil
        database = 0
        overview = nil
        recentDatabases = []
        clearDatabaseContext()
    }

    func selectDatabase(_ id: Int) async {
        guard id != database else { return }
        await perform { client in
            try await client.selectDatabase(id)
            guard self.client === client else { return }
            self.database = id
            self.recentDatabases.removeAll { $0 == id }
            self.recentDatabases.insert(id, at: 0)
            if self.recentDatabases.count > 16 { self.recentDatabases.removeLast() }
            self.clearDatabaseContext()
        }
    }

    func refresh() async {
        await perform { client in
            let overview = try await client.overview()
            guard self.client === client else { return }
            self.overview = overview
        }
    }

    func scan(_ pattern: Data?, next: Bool) async {
        let cursor: UInt64
        if next {
            guard let page, page.cursor != 0, pattern == scanPattern else { return }
            cursor = page.cursor
        } else { cursor = 0 }
        await perform { client in
            let page = try await client.scan(cursor: cursor, pattern: pattern)
            guard self.client === client else { return }
            self.page = page
            self.scanPattern = pattern
        }
    }

    func inspect(_ key: Data, next: Bool = false) async {
        let position: UInt64
        let streamID: String?
        let expectedType: String?
        if next {
            guard key == selectedKey, let inspection, inspection.next != nil || inspection.nextStreamID != nil else { return }
            position = inspection.next ?? 0
            streamID = inspection.nextStreamID
            expectedType = inspection.type
        } else {
            position = 0
            streamID = nil
            expectedType = nil
        }
        await perform { client in
            self.selectedKey = key
            if !next { self.clearInspection() }
            do {
                let inspection = try await client.inspect(key, position: position, afterStreamID: streamID, expectedType: expectedType)
                guard self.client === client else { return }
                self.inspection = inspection
                self.inspectionRevision = UUID()
            } catch {
                if self.client === client { self.clearInspection() }
                throw error
            }
        }
    }

    func run(_ command: RedisConsoleCommand, in context: UUID, confirmed: Bool = false) async {
        guard context == self.context, !command.writesData || confirmed else { return }
        await perform(writing: command.writesData) { client in
            self.consoleOutput = nil
            if command.writesData { self.clearBrowser() }
            let reply = try await client.run(command)
            guard self.client === client else { return }
            let line = RedisByteDisplay.text(Data(command.source.utf8), limit: 8_192, multiline: true)
            self.consoleOutput = "> \(line)\n\(Self.formatConsole(reply))"
        }
    }

    func apply(_ mutation: RedisMutation, in context: UUID, revision: UUID?) async {
        guard context == self.context, ready else { return }
        guard revision == nil || revision == inspectionRevision else { inputError(RedisFailure.changed); return }
        await perform(writing: true) { client in
            self.clearInspection()
            let reply = try await client.mutate(mutation)
            guard self.client === client else { return }
            // SCAN is not a snapshot; restart after changing the keyspace or content.
            self.page = nil
            switch mutation {
            case .delete: self.selectedKey = nil
            case .rename(_, _, let key), .create(let key, _): self.selectedKey = key
            default: break
            }
            if let count = reply.integer { self.message = "Redis 已执行操作，返回整数 \(count)。请重新读取以确认当前状态。" }
            else if reply == .bulk(nil) { self.message = "Redis 没有返回可移除的值。请重新读取。" }
            else { self.message = "Redis 已执行操作。请重新读取以确认当前状态。" }
        }
    }

    func inputError(_ error: Error) { self.error = error.localizedDescription; message = nil }

    private func clearInspection() {
        inspection = nil
        inspectionRevision = UUID()
    }

    private func clearBrowser() {
        page = nil
        scanPattern = nil
        selectedKey = nil
        clearInspection()
    }

    private func clearDatabaseContext() {
        context = UUID()
        clearBrowser()
        consoleOutput = nil
    }

    private func perform(writing: Bool = false, requiresReady: Bool = true, _ action: (RedisClient) async throws -> Void) async {
        guard !busy, !requiresReady || ready, let client else { return }
        busy = true
        error = nil
        message = nil
        defer { if self.client === client { busy = false } }
        do { try await action(client) }
        catch {
            guard self.client === client else { return }
            let connected = await client.isConnected
            guard self.client === client else { return }
            ready = connected
            if !connected {
                overview = nil
                database = 0
                recentDatabases = []
                clearDatabaseContext()
            }
            let description = error is CancellationError ? "Redis 操作已取消。" : error.localizedDescription
            self.error = writing && !connected ? description + " 写入结果可能未知；重连后先检查数据，不要直接重试。" : description
        }
    }

    private static func formatConsole(_ reply: RedisReply) -> String {
        var output = "", remaining = 12_288, abbreviated = false
        func append(_ text: String) {
            let prefix = text.prefix(remaining)
            remaining -= prefix.count
            abbreviated = abbreviated || prefix.endIndex != text.endIndex
            output += prefix
        }
        func format(_ value: RedisReply, indent: String) {
            guard remaining > 0 else { abbreviated = true; return }
            switch value {
            case let .integer(count): append(String(count))
            case let .simple(line): append(RedisByteDisplay.text(line, limit: 4_096, multiline: true))
            case let .bulk(.some(bytes)):
                append(RedisByteDisplay.text(bytes, limit: 12_288, multiline: indent.isEmpty))
            case .bulk(nil), .array(nil): append("(nil)")
            case .error: append("（Redis 返回错误）")
            case let .array(.some(items)):
                if items.isEmpty { append("（空数组）") }
                for (index, item) in items.enumerated() {
                    guard remaining > 0 else { abbreviated = true; break }
                    append("\(index == 0 ? "" : "\n" + indent)\(index + 1)) ")
                    format(item, indent: indent + "   ")
                }
            }
        }
        format(reply, indent: "")
        return output + (abbreviated ? "\n…（显示已截断）" : "")
    }
}

private enum RedisInputMode: String, CaseIterable, Identifiable {
    case utf8 = "UTF-8", base64 = "Base64"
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
                throw RedisFailure.invalidInput("请输入有效的 Base64（不要包含空格或换行）。")
            }
            bytes = decoded
        }
        guard bytes.count <= RedisLimits.argument else { throw RedisFailure.limit }
        return bytes
    }
}

private enum RedisByteDisplay {
    static func text(_ bytes: Data, limit: Int, multiline: Bool = false) -> String {
        let prefix = Data(bytes.prefix(limit))
        let source = String(data: prefix, encoding: .utf8)
        let result: String
        if let source {
            var escaped = ""
            for scalar in source.unicodeScalars {
                switch scalar.value {
                case 10: escaped += multiline ? "\n" : "\\n"
                case 13: if !multiline { escaped += "\\r" }
                case 9: escaped += multiline ? "\t" : "\\t"
                case 92: escaped += "\\\\"
                case 34: escaped += multiline ? "\"" : "\\\""
                default:
                    if [.control, .format, .lineSeparator, .paragraphSeparator].contains(scalar.properties.generalCategory) {
                        escaped += "\\u{\(String(scalar.value, radix: 16))}"
                    } else { escaped.unicodeScalars.append(scalar) }
                }
            }
            result = multiline ? escaped : "\"\(escaped)\""
        } else {
            result = "Base64: \(prefix.base64EncodedString())"
        }
        return result + (prefix.count < bytes.count ? " …（\(bytes.count) 字节）" : "")
    }
}

@MainActor struct RedisWorkbench: View {
    let session: RedisWorkbenchSession
    @State private var pattern = ""
    @State private var patternMode = RedisInputMode.utf8
    @State private var databaseInput = ""
    @State private var showDatabaseInput = false
    @State private var showOverview = true
    @State private var showConsole = false
    @State private var commandLine = ""
    @State private var pendingCommand: ConsoleRequest?

    private struct ConsoleRequest {
        let command: RedisConsoleCommand
        let context: UUID
        let destination: String
    }
    @State private var entryIndex: Int?
    @State private var streamFieldIndex = 0
    @State private var entryBase64 = false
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
                        if geometry.size.width >= 720 {
                            HStack(alignment: .top, spacing: 12) {
                                browser.frame(width: min(340, geometry.size.width * 0.39))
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
        .onChange(of: streamFieldIndex) { _, _ in contentOffset = 0 }
        .onChange(of: showField) { _, _ in contentOffset = 0 }
        .sheet(item: $edit) { edit in
            RedisEditSheet(target: edit) { mutation in
                self.edit = nil
                Task { await session.apply(mutation, in: edit.context, revision: edit.revision) }
            }
        }
        .alert("执行 Redis 写入？", isPresented: Binding(get: { pendingCommand != nil }, set: { if !$0 { pendingCommand = nil } }),
               presenting: pendingCommand) { request in
            Button("取消", role: .cancel) {}
            Button("执行写入", role: .destructive) {
                pendingCommand = nil
                Task { await session.run(request.command, in: request.context, confirmed: true) }
            }
        } message: { request in
            Text(verbatim: "目标：\(request.destination)\n命令：\(RedisByteDisplay.text(Data(request.command.source.utf8), limit: 500, multiline: true))\n此命令会更改数据，执行后不会自动撤销或重试。")
        }
    }

    private var databaseToolbar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                heading("数据库")
                WorkbenchDropdown("当前 Redis 数据库", selection: Binding(get: { session.database }, set: { switchDatabase($0) }),
                                  choices: session.databaseIDs.map { ($0, databaseCaption($0)) })
                    .frame(minWidth: 110, idealWidth: 158, maxWidth: 170)
                    .disabled(session.busy)
                WorkbenchAction(showDatabaseInput ? "收起" : "按编号选择", compact: true) { showDatabaseInput.toggle() }
                    .disabled(session.busy).fixedSize()
                Spacer(minLength: 0)
                if session.busy { ProgressView().controlSize(.small).accessibilityLabel("正在等待 Redis") }
            }
            if showDatabaseInput {
                HStack {
                    WorkbenchField(label: "Redis 数据库编号", text: $databaseInput, placeholder: "数据库编号，例如 2",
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
        let count = session.keyCount(in: id).map { "\($0.formatted()) 个键" } ?? "键数未知"
        return "DB \(id)   \(count)"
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

    private var browser: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                heading("键浏览")
                Spacer()
                WorkbenchAction("新建键", compact: true) { begin(.create) }.disabled(session.busy)
            }
            HStack {
                WorkbenchField(label: "键名或 MATCH 模式", text: $pattern, placeholder: "键名或 MATCH 模式（如 cache:*）",
                               onSubmit: { startScan(next: false) })
                WorkbenchDropdown("键编码", selection: $patternMode, choices: RedisInputMode.allCases.map { ($0, $0.rawValue) })
                    .frame(width: 94)
            }
            HStack {
                WorkbenchAction("开始扫描", primary: true, compact: true) { startScan(next: false) }
                WorkbenchAction("读取确切键", compact: true) { openExactKey() }
                if let page = session.page, page.cursor != 0 {
                    WorkbenchAction("下一批", compact: true) { startScan(next: true) }
                        .disabled((try? scanFilter()) != session.scanPattern)
                }
            }.disabled(session.busy)
            if let page = session.page {
                Text(page.cursor == 0 ? "\(page.keys.count) 个键 · 游标归零" : "\(page.keys.count) 个键 · 游标 \(page.cursor)")
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                if page.keys.isEmpty {
                    Text(page.cursor == 0 ? "本批没有匹配键。" : "本批为空；可继续下一批。")
                        .foregroundStyle(PanelPalette.muted)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(page.keys, id: \.self) { key in
                                Button { Task { await session.inspect(key) } } label: {
                                    Text(verbatim: RedisByteDisplay.text(key, limit: 96))
                                        .font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                                        .padding(.horizontal, 8).frame(minHeight: 25)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(WorkbenchButton(ink: PanelPalette.ink,
                                                              fill: session.selectedKey == key ? PanelPalette.selected : .clear))
                                .accessibilityAddTraits(session.selectedKey == key ? .isSelected : [])
                            }
                        }.padding(4)
                    }.frame(height: min(262, CGFloat(page.keys.count) * 26 + 8))
                        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                        .disabled(session.busy)
                }
                Text("扫描不是快照；不同批次可能重复或漏掉正在变化的键。")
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
                heading("键检查")
                Spacer()
                if let key = session.selectedKey {
                    WorkbenchAction("重新读取", compact: true) { Task { await session.inspect(key) } }
                        .disabled(session.busy)
                }
            }
            if let key = session.selectedKey {
                Text(verbatim: RedisByteDisplay.text(key, limit: 192))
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
                Menu("管理键…") {
                    if let type {
                        Button(RedisEditAction.put.title(for: type) + "…") { begin(.put) }
                    }
                    if type == .list {
                        Button("替换所选位置…") { begin(.replaceListItem) }.disabled(selected?.index == nil)
                        Button("移除末项…", role: .destructive) { begin(.pop) }
                    }
                    if type == .hash || type == .set || type == .zset || type == .stream {
                        Button("移除所选条目…", role: .destructive) { begin(.removeEntry) }.disabled(selected == nil)
                    }
                    Divider()
                    Button("重命名…") { begin(.rename) }
                    Button("设置有效期…") { begin(.expire) }
                    if value.ttl >= 0 { Button("移除有效期…") { begin(.persist) } }
                    Button("删除键…", role: .destructive) { begin(.delete) }
                }.fixedSize()
            }.disabled(session.busy)
            if type == nil {
                Text("此类型仅显示元数据；不能查看或修改其内容。")
                    .foregroundStyle(PanelPalette.muted)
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
                            Text(verbatim: entry.streamID ?? RedisByteDisplay.text(entry.field ?? entry.value, limit: 72)).lineLimit(1)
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
            Text(verbatim: "ID: \(id)").font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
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
            Toggle("查看字段名（关闭则查看值）", isOn: $showField).toggleStyle(.checkbox)
            byteViewer(showField ? field : entry.value)
        } else { byteViewer(entry.value) }
    }

    private func byteViewer(_ bytes: Data, total: Int64? = nil, offset: UInt64 = 0) -> some View {
        let start = min(contentOffset, bytes.count)
        let page = Data(bytes.dropFirst(start).prefix(RedisLimits.stringPreview))
        let length = total ?? Int64(bytes.count)
        let label = length > page.count
            ? "偏移 \(offset + UInt64(start))，本批 \(page.count) / \(length) 字节" : "\(page.count) 字节"
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(verbatim: label)
                Spacer()
                Toggle("Base64", isOn: $entryBase64).toggleStyle(.checkbox)
            }.foregroundStyle(PanelPalette.muted)
            if bytes.count > RedisLimits.stringPreview {
                HStack {
                    WorkbenchAction("上一段", compact: true) { contentOffset = max(0, start - RedisLimits.stringPreview) }
                        .disabled(start == 0)
                    WorkbenchAction("下一段", compact: true) { contentOffset = start + page.count }
                        .disabled(start + page.count >= bytes.count)
                }
            }
            ScrollView {
                Text(verbatim: entryBase64 ? page.base64EncodedString() : RedisByteDisplay.text(page, limit: page.count))
                    .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }.frame(height: page.count > 180 ? 114 : 43)
        }
    }

    private var overviewPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                DisclosureGroup(isExpanded: $showOverview) { EmptyView() } label: { heading("实例概览") }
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
                        metrics("服务器", [
                            ("Redis 版本", details.server["redis_version"]), ("操作系统", details.server["os"]),
                            ("架构位数", details.server["arch_bits"]), ("进程 ID", details.server["process_id"]),
                            ("运行时间", number(details.server["uptime_in_seconds"]).map { "\($0) 秒" })
                        ])
                        metrics("内存", [
                            ("当前使用", details.memory["used_memory_human"]), ("峰值", details.memory["used_memory_peak_human"]),
                            ("常驻内存", details.memory["used_memory_rss_human"]),
                            ("Lua 内存", details.memory["used_memory_lua_human"] ??
                             bytes(details.memory["used_memory_vm_eval"] ?? details.memory["used_memory_lua"]))
                        ])
                        metrics("状态", [
                            ("当前客户端", number(details.status["connected_clients"])),
                            ("累计连接", number(details.status["total_connections_received"])),
                            ("累计命令", number(details.status["total_commands_processed"])),
                            ("每秒命令", number(details.status["instantaneous_ops_per_sec"])),
                            ("拒绝连接", number(details.status["rejected_connections"]))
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
                    Text(verbatim: value.map { RedisByteDisplay.text(Data($0.utf8), limit: 250, multiline: true) } ?? "—")
                        .font(.system(size: 11, design: .monospaced)).multilineTextAlignment(.trailing)
                        .lineLimit(2).textSelection(.enabled).help(value ?? "未返回")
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
                HStack {
                    WorkbenchField(label: "Redis 命令", text: $commandLine, placeholder: "例如 GET \"demo key\"",
                                   onSubmit: runConsoleCommand)
                    WorkbenchAction("运行", compact: true, action: runConsoleCommand).fixedSize()
                }.disabled(session.busy)
                Text("在 DB \(session.database) 执行一条数据或诊断命令。带空格的参数用双引号；写入需确认。")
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
            if command.writesData {
                pendingCommand = .init(command: command, context: context,
                                       destination: "\(profile.name) (\(profile.endpoint)) / DB \(session.database)")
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

    private func startScan(next: Bool) {
        do {
            let filter = try scanFilter()
            Task { await session.scan(filter, next: next) }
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

    func title(for type: RedisKeyType?) -> String {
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
    private var title: String { target.action.title(for: existingType) }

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
                    Button("确认\(title)", role: target.action.destructive ? .destructive : nil) { execute(pending) }
                        .keyboardShortcut(nil)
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
            Text(verbatim: "目标键：" + RedisByteDisplay.text(key, limit: 128)).textSelection(.enabled)
        }
        if target.action == .create || target.action == .put || target.action == .replaceListItem || target.action == .rename {
            Picker("输入编码", selection: $mode) {
                ForEach(RedisInputMode.allCases) { Text($0.rawValue).tag($0) }
            }.fixedSize()
        }
        if target.action == .create {
            WorkbenchField(label: "键名", text: $keyText, placeholder: "键名（可为空）")
            Picker("键类型", selection: $type) { ForEach(RedisKeyType.allCases) { Text($0.rawValue).tag($0) } }.fixedSize()
        }
        switch target.action {
        case .create, .put, .replaceListItem:
            if editType == .hash || editType == .stream { WorkbenchField(label: "字段", text: $field, placeholder: "字段（可为空）") }
            if editType == .stream { Text("追加一个字段和值，由 Redis 生成条目 ID；已有条目不可编辑。").foregroundStyle(PanelPalette.muted) }
            if let index = target.entry?.index, target.action == .replaceListItem { Text("列表位置：\(index)") }
            Text(editType == .set || editType == .zset ? "成员（可为空）" : "值（可为空）")
            TextEditor(text: $value).font(.system(size: 12, design: .monospaced)).frame(height: 72)
                .accessibilityLabel(editType == .set || editType == .zset ? "成员" : "值")
            if editType == .zset { WorkbenchField(label: "分数", text: $score, placeholder: "分数（如 1.5）") }
            if target.action == .put, let entry = target.entry, editType == .hash || editType == .zset || editType == .set {
                WorkbenchAction("载入所选条目的 Base64", compact: true) { load(entry) }
            }
        case .rename:
            WorkbenchField(label: "新键名", text: $keyText, placeholder: "新键名（不覆盖现有键）")
        case .expire:
            WorkbenchField(label: "有效期", text: $ttl, placeholder: "有效期（秒，最多一年）")
        case .removeEntry:
            if let entry = target.entry {
                Text(verbatim: "将移除 " + (entry.streamID ?? RedisByteDisplay.text(entry.field ?? entry.value, limit: 128)))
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
            error = "所选条目太大，无法载入编辑器。"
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
            let key = RedisByteDisplay.text(plan.key, limit: 128)
            let args = plan.command.dropFirst(2).map { RedisByteDisplay.text($0, limit: 96) }
            let command = String(decoding: plan.command[0], as: UTF8.self)
            summary = "\(title)\n目标键：\(key)\n命令：\(command)" + (args.isEmpty ? "" : "  " + args.joined(separator: "  "))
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
            guard destination != key else { throw RedisFailure.invalidInput("新键名不能与当前键名相同。") }
            return .rename(key, type, destination)
        case .expire:
            guard ttl.utf8.count <= 8, let seconds = Int64(ttl) else { throw RedisFailure.invalidInput("请输入整数秒。") }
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
